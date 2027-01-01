//! OSC 7502: Indexed marks.
//!
//! A program tags a position in the scrollback with a short string and
//! later asks where that tag is, moves the cursor to it, or scrolls the
//! viewport to it. The sequence is `ESC ] 7502 ; <fields> ST`, with
//! positional `;`-separated fields, each starting with one keyword letter:
//!
//! ```
//! ESC ] 7502 ; S ; prompt ST            set a mark at the cursor
//! ESC ] 7502 ; S ; prompt ; -3 ; 1 ST   set a mark at logical line -3, offset 1
//! ESC ] 7502 ; G ; prompt ST            move the cursor to the mark
//! ESC ] 7502 ; G ; prompt ; 4 ST        move the cursor to the mark at offset 4
//! ESC ] 7502 ; Q ; prompt ST            where is the mark (replies to the PTY)
//! ESC ] 7502 ; ? ; 1 ST                 the positionally first mark
//! ESC ] 7502 ; ? ; -1 ST                the positionally last mark
//! ESC ] 7502 ; V ; prompt ST            scroll the mark's line into view (auto)
//! ESC ] 7502 ; V ; prompt ; top ST      scroll the mark's line to the top
//! ESC ] 7502 ; V ; prompt ; 2 ST        scroll the mark's line to viewport row 2
//! ```
//!
//! This parser only splits and validates one sequence. Keeping the marks
//! and replying to queries is up to the code that handles the command. In
//! libghostty-vt that is `Terminal.markCommand`.
//!
//! Contract: `docs/scrollback-editing.md` §4.7 of the webtty tree.

const marked = @This();

const std = @import("std");
const osc = @import("../../osc.zig");
const lib = @import("../../lib.zig");

const assert = @import("../../../quirks.zig").inlineAssert;
const Parser = osc.Parser;
const OSCCommand = osc.Command;
const Terminator = osc.Terminator;

const log = std.log.scoped(.osc_marks);

/// The longest tag, in bytes.
pub const max_tag_bytes = 64;

/// The longest body, everything after `7502;`. This assumes the longer
/// terminator (`ESC \`).
pub const max_body_bytes = 4096 - "\x1b]7502;".len - "\x1b\\".len;

/// The keyword letters, one per field.
pub const Keyword = enum(u8) {
    /// set a mark at the cursor (or at a named position)
    S = 'S',
    /// move the cursor to a mark
    G = 'G',
    /// where is a mark
    Q = 'Q',
    /// interrogate the first or last mark
    interrogate = '?',
    /// scroll the viewport to a mark
    V = 'V',
};

/// A parsed OSC 7502 sequence.
pub const Command = union(enum) {
    pub const C = void;

    /// Set a mark.
    set: Set,

    /// Move the cursor to a mark.
    go: Go,

    /// Ask where a mark is and send the reply to the PTY.
    query: Query,

    /// Ask for the positionally first (`1`) or last (`-1`) mark.
    interrogate: Interrogate,

    /// Scroll the viewport to a mark.
    scroll: Scroll,
};

pub const Set = struct {
    tag: []const u8,

    /// The logical-line address and display-cell offset to set the mark at.
    /// Null when the mark goes at the cursor.
    position: ?Position = null,
};

pub const Go = struct {
    tag: []const u8,

    /// The display-cell offset to go to instead of the mark's own.
    /// 0 means "the mark's own offset".
    offset: usize = 0,
};

pub const Query = struct {
    tag: []const u8,
    terminator: Terminator,
};

pub const Interrogate = struct {
    /// Which mark: `true` is the first (nearest the oldest line), `false`
    /// is the last (nearest the newest active row).
    first: bool,
    terminator: Terminator,
};

pub const Scroll = struct {
    tag: []const u8,
    anchor: Anchor = .auto,
};

/// Where the marked logical line is placed in the viewport.
pub const Anchor = union(enum) {
    /// The marked line's first row becomes the viewport's first row.
    top,
    /// The marked line's last row becomes the viewport's last row.
    bottom,
    /// The marked line's first row becomes this 1-based viewport row.
    line: usize,
    /// Leave the viewport alone when any row of the marked line is visible;
    /// otherwise place the line at the top or bottom edge it lies past.
    auto,
};

/// A logical-line address (the `$ H` numbering) and a 1-based display-cell
/// offset within it.
pub const Position = struct {
    line: i16,
    offset: usize = 1,
};

/// Parse OSC 7502. The body is everything after `7502;`.
///
/// Returns null, and leaves the parser invalid, when the body is malformed
/// or exceeds the limits. An unknown keyword or a bad number is a malformed
/// body: the spec says it is ignored, with no mark and no reply.
pub fn parse(parser: *Parser, terminator_ch: ?u8) ?*OSCCommand {
    assert(parser.state == .@"7502");

    const cap = if (parser.capture) |*c| c else {
        parser.state = .invalid;
        return null;
    };

    const data = cap.trailing();
    if (data.len > max_body_bytes) {
        log.warn("OSC 7502 sequence too long len={d}", .{data.len});
        parser.state = .invalid;
        return null;
    }

    const cmd = parseBody(data, .init(terminator_ch)) catch |err| {
        log.warn("invalid OSC 7502 sequence err={}", .{err});
        parser.state = .invalid;
        return null;
    };

    parser.command = .{ .indexed_marks = cmd };
    return &parser.command;
}

const ParseError = error{
    /// No fields at all.
    Empty,
    /// An unknown keyword letter.
    UnknownKeyword,
    /// The tag is absent, too long, or has a byte the tag rules reject.
    InvalidTag,
    /// A numeric field is not a valid unsigned or signed number.
    BadNumber,
    /// More fields than the keyword takes.
    TooManyFields,
    /// An anchor is not `top`, `bottom`, `auto`, or a positive line number.
    BadAnchor,
};

fn parseBody(data: []const u8, terminator: Terminator) ParseError!Command {
    // The fields are `;`-separated and positional. The keyword is the first.
    var it = std.mem.splitScalar(u8, data, ';');
    const key = it.next() orelse return error.Empty;
    if (key.len != 1) return error.UnknownKeyword;

    // Match the keyword by its character value: the enum names (`interrogate`)
    // are not the bytes the sequence carries.
    const keyword: Keyword = switch (key[0]) {
        'S' => .S,
        'G' => .G,
        'Q' => .Q,
        '?' => .interrogate,
        'V' => .V,
        else => return error.UnknownKeyword,
    };

    return switch (keyword) {
        .S => set: {
            const tag = validateTag(it.next() orelse return error.InvalidTag) catch
                return error.InvalidTag;

            // An optional `; <Pr> ; <Pc>` names a position. A lone number is
            // the line, with the offset left at 1.
            const line_str = it.next() orelse break :set .{ .set = .{ .tag = tag } };
            const line = parseSigned(line_str) catch return error.BadNumber;

            var offset: usize = 1;
            if (it.next()) |off_str| {
                offset = parseOffset(off_str) catch return error.BadNumber;
            }
            if (it.next() != null) return error.TooManyFields;

            break :set .{ .set = .{
                .tag = tag,
                .position = .{ .line = line, .offset = offset },
            } };
        },

        .G => go: {
            const tag = validateTag(it.next() orelse return error.InvalidTag) catch
                return error.InvalidTag;

            var offset: usize = 0;
            if (it.next()) |off_str| {
                offset = parseOffset(off_str) catch return error.BadNumber;
            }
            if (it.next() != null) return error.TooManyFields;

            break :go .{ .go = .{ .tag = tag, .offset = offset } };
        },

        .Q => query: {
            const tag = validateTag(it.next() orelse return error.InvalidTag) catch
                return error.InvalidTag;
            if (it.next() != null) return error.TooManyFields;

            break :query .{ .query = .{ .tag = tag, .terminator = terminator } };
        },

        .interrogate => interrogate: {
            const which = it.next() orelse return error.BadNumber;
            const n = parseSigned(which) catch return error.BadNumber;
            if (it.next() != null) return error.TooManyFields;

            // Only `1` (first) and `-1` (last) mean anything; the spec says
            // other numbers are ignored.
            const first = switch (n) {
                1 => true,
                -1 => false,
                else => return error.BadNumber,
            };
            break :interrogate .{ .interrogate = .{
                .first = first,
                .terminator = terminator,
            } };
        },

        .V => scroll: {
            const tag = validateTag(it.next() orelse return error.InvalidTag) catch
                return error.InvalidTag;

            var anchor: Anchor = .auto;
            if (it.next()) |anchor_str| {
                anchor = parseAnchor(anchor_str) catch return error.BadAnchor;
            }
            if (it.next() != null) return error.TooManyFields;

            break :scroll .{ .scroll = .{ .tag = tag, .anchor = anchor } };
        },
    };
}

/// Parse the viewport anchor of a `V` command: `top`, `bottom`, `auto`,
/// or a positive 1-based viewport row.
fn parseAnchor(s: []const u8) error{BadAnchor}!Anchor {
    if (std.mem.eql(u8, s, "top")) return .top;
    if (std.mem.eql(u8, s, "bottom")) return .bottom;
    if (std.mem.eql(u8, s, "auto")) return .auto;
    const n = parseOffset(s) catch return error.BadAnchor;
    if (n == 0) return error.BadAnchor;
    return .{ .line = n };
}

/// Check a tag against the tag rules: 1 to 64 bytes, any byte except a C0
/// control, DEL, and `;` (which separates the fields). The caller already
/// split on `;`, so the separator cannot appear here, but the check is kept
/// so this function is the one place the rule lives.
fn validateTag(tag: []const u8) error{InvalidTag}![]const u8 {
    if (tag.len == 0 or tag.len > max_tag_bytes) return error.InvalidTag;
    for (tag) |c| {
        if (c < 0x20 or c == 0x7f or c == ';') return error.InvalidTag;
    }
    return tag;
}

/// Parse a signed decimal number, as the `$ H` line address is written.
fn parseSigned(s: []const u8) error{BadNumber}!i16 {
    if (s.len == 0) return error.BadNumber;
    const negative = s[0] == '-';
    const digits = if (negative) s[1..] else s;
    if (digits.len == 0) return error.BadNumber;

    var value: i32 = 0;
    for (digits) |c| {
        if (c < '0' or c > '9') return error.BadNumber;
        value = value * 10 + (c - '0');
        if (value > std.math.maxInt(i16) + 1) return error.BadNumber;
    }
    return @intCast(std.math.clamp(
        if (negative) -value else value,
        std.math.minInt(i16),
        std.math.maxInt(i16),
    ));
}

/// Parse a 1-based display-cell offset. Zero and a leading `+` are accepted;
/// anything past the signed range saturates.
fn parseOffset(s: []const u8) error{BadNumber}!usize {
    const digits = if (s.len > 0 and s[0] == '+') s[1..] else s;
    if (digits.len == 0) return error.BadNumber;

    var value: usize = 0;
    for (digits) |c| {
        if (c < '0' or c > '9') return error.BadNumber;
        value = std.math.mul(usize, value, 10) catch return error.BadNumber;
        value = std.math.add(usize, value, c - '0') catch return error.BadNumber;
    }
    return value;
}

test "OSC 7502: set at the cursor" {
    const testing = std.testing;
    var p: Parser = .init(null);

    const input = "7502;S;prompt";
    for (input) |ch| p.next(ch);

    const cmd = p.end(null).?.*;
    try testing.expect(cmd == .indexed_marks);
    try testing.expectEqualStrings("prompt", cmd.indexed_marks.set.tag);
    try testing.expect(cmd.indexed_marks.set.position == null);
}

test "OSC 7502: set at a named position" {
    const testing = std.testing;
    var p: Parser = .init(null);

    const input = "7502;S;prompt;-3;12";
    for (input) |ch| p.next(ch);

    const cmd = p.end(null).?.*;
    try testing.expect(cmd == .indexed_marks);
    const pos = cmd.indexed_marks.set.position.?;
    try testing.expectEqual(@as(i16, -3), pos.line);
    try testing.expectEqual(@as(usize, 12), pos.offset);
}

test "OSC 7502: go" {
    const testing = std.testing;
    var p: Parser = .init(null);

    const input = "7502;G;prompt";
    for (input) |ch| p.next(ch);

    const cmd = p.end(null).?.*;
    try testing.expect(cmd == .indexed_marks);
    try testing.expectEqualStrings("prompt", cmd.indexed_marks.go.tag);
    try testing.expectEqual(@as(usize, 0), cmd.indexed_marks.go.offset);
}

test "OSC 7502: go at an explicit offset" {
    const testing = std.testing;
    var p: Parser = .init(null);

    const input = "7502;G;prompt;4";
    for (input) |ch| p.next(ch);

    const cmd = p.end(null).?.*;
    try testing.expectEqual(@as(usize, 4), cmd.indexed_marks.go.offset);
}

test "OSC 7502: query keeps the terminator" {
    const testing = std.testing;
    var p: Parser = .init(null);

    const input = "7502;Q;prompt";
    for (input) |ch| p.next(ch);

    const cmd = p.end(0x07).?.*;
    try testing.expect(cmd == .indexed_marks);
    try testing.expectEqual(osc.Terminator.bel, cmd.indexed_marks.query.terminator);
}

test "OSC 7502: interrogate first and last" {
    const testing = std.testing;
    {
        var p: Parser = .init(null);
        const input = "7502;?;1";
        for (input) |ch| p.next(ch);
        const cmd = p.end(null).?.*;
        try testing.expect(cmd.indexed_marks.interrogate.first);
    }
    {
        var p: Parser = .init(null);
        const input = "7502;?;-1";
        for (input) |ch| p.next(ch);
        const cmd = p.end(null).?.*;
        try testing.expect(!cmd.indexed_marks.interrogate.first);
    }
}

test "OSC 7502: scroll anchor defaults to auto" {
    const testing = std.testing;
    var p: Parser = .init(null);

    const input = "7502;V;prompt";
    for (input) |ch| p.next(ch);

    const cmd = p.end(null).?.*;
    try testing.expect(cmd == .indexed_marks);
    try testing.expectEqualStrings("prompt", cmd.indexed_marks.scroll.tag);
    try testing.expect(cmd.indexed_marks.scroll.anchor == .auto);
}

test "OSC 7502: scroll anchor forms" {
    const testing = std.testing;
    const cases = [_]struct { input: []const u8, anchor: Anchor }{
        .{ .input = "7502;V;prompt;top", .anchor = .top },
        .{ .input = "7502;V;prompt;bottom", .anchor = .bottom },
        .{ .input = "7502;V;prompt;auto", .anchor = .auto },
        .{ .input = "7502;V;prompt;2", .anchor = .{ .line = 2 } },
    };
    for (cases) |case| {
        var p: Parser = .init(null);
        for (case.input) |ch| p.next(ch);
        const cmd = p.end(null).?.*;
        try testing.expectEqualDeep(case.anchor, cmd.indexed_marks.scroll.anchor);
    }
}

test "OSC 7502: malformed bodies are ignored" {
    const testing = std.testing;
    const cases = [_][]const u8{
        "7502",
        "7502;",
        "7502;X;tag",
        "7502;S",
        "7502;S;",
        "7502;S;;1",
        "7502;S;tag;abc",
        "7502;S;tag;1;2;3",
        "7502;G;tag;notanumber",
        "7502;?;2",
        "7502;?;0",
        "7502;Q;tag;extra",
        "7502;V",
        "7502;V;",
        "7502;V;tag;middle",
        "7502;V;tag;0",
        "7502;V;tag;-1",
        "7502;V;tag;1;2",
        // A tag over 64 bytes.
        "7502;S;xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx",
        // A C0 control in a tag.
        "7502;S;a\x1b",
    };
    for (cases) |input| {
        var p: Parser = .init(null);
        for (input) |ch| p.next(ch);
        try testing.expect(p.end(null) == null);
    }
}

test "OSC 7502: a 64-byte tag is accepted" {
    const testing = std.testing;
    var p: Parser = .init(null);

    const tag = "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx";
    const input = "7502;S;" ++ tag;
    for (input) |ch| p.next(ch);

    const cmd = p.end(null).?.*;
    try testing.expectEqualStrings(tag, cmd.indexed_marks.set.tag);
}
