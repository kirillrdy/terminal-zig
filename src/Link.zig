//! An address in the terminal's text, which can be opened.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Screen = @import("Screen.zig");
const Selection = @import("Selection.zig");
const Terminal = @import("Terminal.zig");
const Point = Selection.Point;

const Link = @This();

range: Selection.Range,
url: [:0]const u8,

const schemes = [_][]const u8{ "https://", "http://", "ftp://", "file://", "mailto:" };
/// How many cells to look at in each direction.
const max_distance = 8192;

pub fn deinit(l: Link, gpa: Allocator) void {
    gpa.free(l.url);
}

/// Finds the link which a cell is part of. It may go on over several rows.
pub fn find(gpa: Allocator, t: *Terminal, pointed: Point) !?Link {
    const screen = t.screen();
    const pointed_row = screen.rowAt(pointed.row) orelse return null;
    if (pointed.x >= pointed_row.cells.len or !canContain(pointed_row, pointed.x)) return null;
    var at = pointed;
    if (pointed_row.cells[at.x].width == .tail) at.x -|= 1;

    var p = at;
    for (0..max_distance) |_| {
        const q = previous(screen, p) orelse break;
        if (!canContain(screen.rowAt(q.row).?, q.x)) break;
        p = q;
    }

    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    // Where each byte of the text is.
    var points: std.ArrayList(Point) = .empty;
    defer points.deinit(gpa);
    for (0..2 * max_distance) |_| {
        const row = screen.rowAt(p.row).?;
        if (!canContain(row, p.x)) break;
        const cell = row.cells[p.x];
        if (cell.cp != 0) for ([_][]const u21{ &.{cell.cp}, t.cluster(cell.cluster) }) |characters| for (characters) |c| {
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(c, &buf) catch continue;
            try text.appendSlice(gpa, buf[0..n]);
            try points.appendNTimes(gpa, p, n);
        };
        p = next(screen, p) orelse break;
    }

    var from: usize = 0;
    while (findUrl(text.items, from)) |bytes| : (from = bytes[1]) {
        const range: Selection.Range = .{ .start = points.items[bytes[0]], .end = points.items[bytes[1] - 1] };
        if (at.before(range.start)) return null;
        if (range.end.before(at)) continue;
        return .{ .range = range, .url = try gpa.dupeSentinel(u8, text.items[bytes[0]..bytes[1]], 0) };
    }
    return null;
}

fn previous(screen: *const Screen, p: Point) ?Point {
    if (p.x > 0) return .{ .row = p.row, .x = p.x - 1 };
    if (p.row == 0) return null;
    const row = screen.rowAt(p.row - 1) orelse return null;
    return if (row.wrapped and row.cells.len > 0) .{ .row = p.row - 1, .x = row.cells.len - 1 } else null;
}

fn next(screen: *const Screen, p: Point) ?Point {
    const row = screen.rowAt(p.row).?;
    if (p.x + 1 < row.cells.len) return .{ .row = p.row, .x = p.x + 1 };
    if (!row.wrapped) return null;
    const below = screen.rowAt(p.row + 1) orelse return null;
    return if (below.cells.len > 0) .{ .row = p.row + 1, .x = 0 } else null;
}

fn canContain(row: *const Screen.Row, x: usize) bool {
    const cell = row.cells[x];
    if (cell.width == .tail) return true;
    return switch (cell.cp) {
        // A wide character may have left this one empty when it did not fit.
        0 => row.wrapped and x + 1 == row.cells.len,
        1...' ', '"', '<', '>', '\\', '^', '`', '{', '|', '}', 0x7F...0xA0 => false,
        // Punctuation, lines and symbols, also those in fonts' private areas.
        0x2000...0x2BFF, 0x3000...0x303F, 0xE000...0xF8FF, 0xFE00...0xFFFF, 0xF0000...0x10FFFF => false,
        else => true,
    };
}

/// Returns the start and the end of the first one after `from`.
fn findUrl(text: []const u8, from: usize) ?[2]usize {
    for (from..text.len) |start| {
        if (start > 0 and std.ascii.isAlphanumeric(text[start - 1])) continue;
        const scheme = for (schemes) |s| {
            if (std.ascii.startsWithIgnoreCase(text[start..], s)) break s;
        } else continue;
        const end = endOfUrl(text, start);
        if (end > start + scheme.len) return .{ start, end };
    }
    return null;
}

/// Leaves out what belongs to the text around it: brackets which were opened
/// before, and punctuation at the end.
fn endOfUrl(text: []const u8, start: usize) usize {
    const quoted = start > 0 and text[start - 1] == '\'';
    var round: usize = 0;
    var square: usize = 0;
    var end = start;
    while (end < text.len) : (end += 1) switch (text[end]) {
        '(' => round += 1,
        '[' => square += 1,
        ')' => if (round == 0) break else {
            round -= 1;
        },
        ']' => if (square == 0) break else {
            square -= 1;
        },
        '\'' => if (quoted) break,
        else => {},
    };
    while (end > start and std.mem.findScalar(u8, ".,;:!?'*([", text[end - 1]) != null) end -= 1;
    return end;
}

fn expectUrl(expected: ?[]const u8, text: []const u8) !void {
    const found = findUrl(text, 0);
    if (expected) |e| {
        try std.testing.expectEqualStrings(e, text[found.?[0]..found.?[1]]);
    } else try std.testing.expectEqual(null, found);
}

test findUrl {
    try expectUrl("https://a.com/b?c=d&e=f#g", "https://a.com/b?c=d&e=f#g");
    try expectUrl("http://a.com", "(see:http://a.com).");
    try expectUrl("https://a.org/b_(c)", "(https://a.org/b_(c))");
    try expectUrl("https://a.com", "[https://a.com](https://b.com)");
    try expectUrl("http://[::1]:80/", "http://[::1]:80/,");
    try expectUrl("https://a.com", "'https://a.com','https://b.com'");
    try expectUrl("https://a.org/https://b.com", "https://a.org/https://b.com");
    try expectUrl("HTTPS://a.com", "HTTPS://a.com!");
    try expectUrl("mailto:a@b.com", "mailto:a@b.com");
    try expectUrl(null, "https://...");
    try expectUrl(null, "xhttp://a.com");
    try expectUrl(null, "javascript:alert(1)");
}

test find {
    const gpa = std.testing.allocator;
    var t: Terminal = try .init(gpa, 10, 5);
    defer t.deinit();
    // The wide character does not fit at the end of the second row.
    try t.feed("go http://a.com/bc漢/d x\r\nhttp://b.c\r\nnext");
    const expected: Selection.Range = .{ .start = .{ .row = 0, .x = 3 }, .end = .{ .row = 2, .x = 1 } };
    try std.testing.expectEqual(null, try find(gpa, &t, .{ .row = 0, .x = 0 }));
    try std.testing.expectEqual(null, try find(gpa, &t, .{ .row = 0, .x = 2 }));
    for ([_]Point{ .{ .row = 0, .x = 3 }, .{ .row = 1, .x = 4 }, .{ .row = 1, .x = 9 }, .{ .row = 2, .x = 0 } }) |at| {
        const link = (try find(gpa, &t, at)).?;
        defer link.deinit(gpa);
        try std.testing.expectEqualStrings("http://a.com/bc漢/d", link.url);
        try std.testing.expectEqual(expected.start, link.range.start);
    }
    // A line which ended by itself does not go on in the next.
    const second = (try find(gpa, &t, .{ .row = 3, .x = 9 })).?;
    defer second.deinit(gpa);
    try std.testing.expectEqualStrings("http://b.c", second.url);
    try std.testing.expectEqual(null, try find(gpa, &t, .{ .row = 4, .x = 0 }));
    try std.testing.expectEqual(null, try find(gpa, &t, .{ .row = 9, .x = 0 }));
}
