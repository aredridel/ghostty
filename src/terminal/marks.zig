//! Indexed marks: program-named positions in the terminal's scrollback.
//!
//! A program tags a position with `OSC 7502 ; S ; <tag> ST` and later asks
//! where that tag is or moves the cursor to it. A mark is anchored to the
//! cell it was set on through a tracked pin, so it follows the text it marks
//! across scrolling, reflow, line inserts and deletes, and resize.
//!
//! Marks live on the main screen. Each is kept until its line leaves the
//! terminal: pruned from the scrollback (the pin is marked garbage), deleted,
//! or erased. A full reset clears every mark. See `docs/scrollback-editing.md`
//! §4.7 of the webtty tree.

const marks = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const PageList = @import("PageList.zig");

/// One mark: a tag and the tracked pin at the cell it names.
pub const Mark = struct {
    /// The tag bytes, owned. At most `osc_marks_max_tag` long.
    tag: []u8,
    /// The tracked pin at the marked cell, owned by the screen's PageList
    /// as a tracked pin. `garbage` means the row was pruned or reset.
    pin: *PageList.Pin,
};

/// A position in the `$ H` numbering: a logical-line address relative to
/// the scrolling region's top (1 = top line, 0 = the line above it,
/// negative into the scrollback) and a 1-based display-cell offset within
/// the line.
pub const Position = struct {
    line: i16,
    offset: usize,
};

/// The set of live marks. Entries are in no particular order; the position
/// of a mark is its pin, so order is decided when it is asked for.
pub const List = struct {
    items: std.ArrayList(Mark) = .empty,

    pub fn deinit(self: *List, alloc: Allocator) void {
        for (self.items.items) |m| {
            alloc.free(m.tag);
            // The pin is untracked by the caller, which owns the PageList.
        }
        self.items.deinit(alloc);
        self.* = .{};
    }

    /// Find a mark by tag. Returns the index, or null.
    pub fn find(self: *const List, tag: []const u8) ?usize {
        for (self.items.items, 0..) |m, i| {
            if (std.mem.eql(u8, m.tag, tag)) return i;
        }
        return null;
    }
};

/// The longest tag, matching the OSC 7502 parser's limit.
pub const max_tag_bytes = 64;

test "list find" {
    const testing = std.testing;
    var list: List = .{};
    defer list.deinit(testing.allocator);

    try list.items.append(testing.allocator, .{
        .tag = try testing.allocator.dupe(u8, "alpha"),
        .pin = undefined,
    });
    try testing.expectEqual(@as(?usize, 0), list.find("alpha"));
    try testing.expectEqual(@as(?usize, null), list.find("beta"));
}
