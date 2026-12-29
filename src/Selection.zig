//! Text chosen with the mouse.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Graphics = @import("Graphics.zig");
const Screen = @import("Screen.zig");
const Terminal = @import("Terminal.zig");

const Selection = @This();

anchor: Point,
head: Point,
unit: Unit,

pub const Unit = enum { character, word, line };

/// Rows are numbered as in `Screen.rowAt`.
pub const Point = struct {
    row: usize,
    x: usize,

    pub fn before(a: Point, b: Point) bool {
        return a.row < b.row or a.row == b.row and a.x < b.x;
    }
};

/// Both ends are included.
pub const Range = struct {
    start: Point,
    end: Point,

    /// The columns of a row, up to an excluded end.
    pub fn columns(r: Range, row: usize, cols: usize) [2]usize {
        if (row < r.start.row or row > r.end.row) return .{ 0, 0 };
        return .{
            if (row == r.start.row) r.start.x else 0,
            if (row == r.end.row) @min(r.end.x + 1, cols) else cols,
        };
    }
};

/// Null when nothing is selected, as after a click without a movement.
pub fn range(s: Selection, screen: *const Screen) ?Range {
    if (s.unit == .character and std.meta.eql(s.anchor, s.head)) return null;
    var out: Range = if (s.head.before(s.anchor)) .{ .start = s.head, .end = s.anchor } else .{ .start = s.anchor, .end = s.head };
    if (screen.rowAt(out.end.row) == null) return null;
    out.start.row = @max(out.start.row, screen.history.dropped);
    if (out.end.row < out.start.row) return null;
    switch (s.unit) {
        .character => {},
        .word => {
            const first = screen.rowAt(out.start.row).?.cells;
            while (out.start.x > 0 and isWord(first, out.start.x) and isWord(first, out.start.x - 1)) out.start.x -= 1;
            const last = screen.rowAt(out.end.row).?.cells;
            while (isWord(last, out.end.x) and isWord(last, out.end.x + 1)) out.end.x += 1;
        },
        .line => {
            out.start.x = 0;
            while (out.start.row > screen.history.dropped and screen.rowAt(out.start.row - 1).?.wrapped) out.start.row -= 1;
            while (screen.rowAt(out.end.row).?.wrapped and screen.rowAt(out.end.row + 1) != null) out.end.row += 1;
            out.end.x = screen.cols - 1;
        },
    }
    return out;
}

fn isWord(cells: []const Screen.Cell, x: usize) bool {
    if (x >= cells.len) return false;
    if (cells[x].width == .tail) return true;
    return switch (cells[x].cp) {
        0, ' ', '"', '\'', '`', '(', ')', '[', ']', '{', '}', '<', '>', '|', ',', ';', '│', 0x3000 => false,
        else => true,
    };
}

pub fn text(s: Selection, gpa: Allocator, t: *Terminal) ![]const u8 {
    const screen = t.screen();
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const r = s.range(screen) orelse return out.toOwnedSlice(gpa);
    for (r.start.row..r.end.row + 1) |number| {
        const row = screen.rowAt(number).?;
        const start, const end = r.columns(number, row.cells.len);
        var used = out.items.len;
        if (start < end) for (row.cells[start..end]) |cell| {
            if (cell.width == .tail) continue;
            var buf: [4]u8 = undefined;
            const picture = cell.cp == Graphics.placeholder;
            const cp: u21 = if (cell.cp == 0 or picture) ' ' else cell.cp;
            for ([_][]const u21{ &.{cp}, if (picture) &.{} else t.cluster(cell.cluster) }) |characters| for (characters) |c| {
                const n = std.unicode.utf8Encode(c, &buf) catch continue;
                try out.appendSlice(gpa, buf[0..n]);
            };
            if (cp != ' ') used = out.items.len;
        };
        if (row.wrapped) continue;
        out.shrinkRetainingCapacity(used);
        if (number < r.end.row) try out.append(gpa, '\n');
    }
    return out.toOwnedSlice(gpa);
}

fn expectSelected(expected: []const u8, unit: Unit, from: Point, to: Point) !void {
    const gpa = std.testing.allocator;
    var t: Terminal = try .init(gpa, 8, 4);
    defer t.deinit();
    try t.feed("one two\r\na \"漢字\"  \r\nlong line here");
    const s: Selection = .{ .anchor = from, .head = to, .unit = unit };
    const found = try s.text(gpa, &t);
    defer gpa.free(found);
    try std.testing.expectEqualStrings(expected, found);
}

test text {
    try expectSelected("", .character, .{ .row = 0, .x = 2 }, .{ .row = 0, .x = 2 });
    try expectSelected("e t", .character, .{ .row = 0, .x = 2 }, .{ .row = 0, .x = 4 });
    try expectSelected("two\na", .character, .{ .row = 1, .x = 0 }, .{ .row = 0, .x = 4 });
    try expectSelected("two", .word, .{ .row = 0, .x = 5 }, .{ .row = 0, .x = 5 });
    try expectSelected("漢字", .word, .{ .row = 1, .x = 4 }, .{ .row = 1, .x = 4 });
    try expectSelected("long line here", .line, .{ .row = 3, .x = 1 }, .{ .row = 3, .x = 1 });
}
