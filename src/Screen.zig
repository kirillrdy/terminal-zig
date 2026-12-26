//! A grid of cells, and the lines which scrolled off its top.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Screen = @This();

gpa: Allocator,
cols: usize,
/// What is visible when not scrolled back. Each has exactly `cols` cells.
lines: []Row,
history: History,
cursor: Cursor = .{},
saved: Cursor = .{},

pub const Color = packed struct(u26) {
    kind: enum(u2) { default, palette, rgb } = .default,
    value: u24 = 0,
};

pub const Underline = enum(u3) { none, single, double, curly, dotted, dashed, _ };

pub const Style = packed struct(u89) {
    fg: Color = .{},
    bg: Color = .{},
    underline_color: Color = .{},
    underline: Underline = .none,
    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    blink: bool = false,
    inverse: bool = false,
    hidden: bool = false,
    strike: bool = false,
    overline: bool = false,
};

pub const Cell = packed struct(u128) {
    /// 0 when nothing was written.
    cp: u21 = 0,
    width: enum(u2) { narrow, wide, tail } = .narrow,
    /// Which of the terminal's clusters combines with `cp`, or 0.
    cluster: u16 = 0,
    style: Style = .{},

    pub fn blank(style: Style) Cell {
        return .{ .style = .{ .bg = style.bg } };
    }

    fn isBlank(c: Cell) bool {
        return @as(u128, @bitCast(c)) == 0;
    }
};

pub const Row = struct {
    cells: []Cell,
    /// Continues on the next row, because the text did not fit.
    wrapped: bool = false,

    /// Without the blank cells at its end.
    fn used(r: Row) []Cell {
        var n = r.cells.len;
        while (n > 0 and r.cells[n - 1].isBlank()) n -= 1;
        return r.cells[0..n];
    }
};

pub const Cursor = struct {
    x: usize = 0,
    y: usize = 0,
    /// The last column was written, so the next character goes on a new line.
    pending_wrap: bool = false,
    style: Style = .{},
    origin: bool = false,
    charsets: [2]Charset = @splat(.ascii),
    charset: u1 = 0,
};

pub const Charset = enum { ascii, graphics, british };

/// A ring of rows, which are as short as their text.
pub const History = struct {
    limit: usize,
    rows: std.ArrayList(Row) = .empty,
    start: usize = 0,
    dropped: usize = 0,

    pub fn len(h: *const History) usize {
        return h.rows.items.len;
    }

    pub fn at(h: *const History, i: usize) *Row {
        const n = h.rows.items.len;
        const k = h.start + i;
        return &h.rows.items[if (k >= n) k - n else k];
    }

    fn push(h: *History, gpa: Allocator, r: Row) !void {
        if (h.limit == 0) return;
        const copy: Row = .{ .cells = try gpa.dupe(Cell, r.used()), .wrapped = r.wrapped };
        errdefer gpa.free(copy.cells);
        if (h.rows.items.len < h.limit) return h.rows.append(gpa, copy);
        const oldest = &h.rows.items[h.start];
        gpa.free(oldest.cells);
        oldest.* = copy;
        h.start = if (h.start + 1 == h.limit) 0 else h.start + 1;
        h.dropped += 1;
    }

    pub fn clear(h: *History, gpa: Allocator) void {
        for (h.rows.items) |r| gpa.free(r.cells);
        h.dropped += h.rows.items.len;
        h.rows.clearRetainingCapacity();
        h.start = 0;
    }
};

pub fn init(gpa: Allocator, cols: usize, rows: usize, history_limit: usize) !Screen {
    return .{ .gpa = gpa, .cols = cols, .lines = try allocLines(gpa, cols, rows), .history = .{ .limit = history_limit } };
}

pub fn deinit(s: *Screen) void {
    freeLines(s.gpa, s.lines);
    s.history.clear(s.gpa);
    s.history.rows.deinit(s.gpa);
}

fn allocLines(gpa: Allocator, cols: usize, rows: usize) ![]Row {
    const lines = try gpa.alloc(Row, rows);
    errdefer gpa.free(lines);
    for (lines, 0..) |*line, i| {
        errdefer for (lines[0..i]) |l| gpa.free(l.cells);
        line.* = .{ .cells = try gpa.alloc(Cell, cols) };
        @memset(line.cells, .{});
    }
    return lines;
}

fn freeLines(gpa: Allocator, lines: []Row) void {
    for (lines) |l| gpa.free(l.cells);
    gpa.free(lines);
}

/// Any row, counted from the oldest which was ever in the history, so that a
/// row keeps its number while it scrolls.
pub fn rowAt(s: *const Screen, number: usize) ?*Row {
    if (number < s.history.dropped) return null;
    const i = number - s.history.dropped;
    if (i < s.history.len()) return s.history.at(i);
    const y = i - s.history.len();
    return if (y < s.lines.len) &s.lines[y] else null;
}

pub fn firstNumber(s: *const Screen) usize {
    return s.history.dropped + s.history.len();
}

/// Moves lines `top` to `bottom`, inclusive, up. Those that leave the top of
/// the screen are remembered.
pub fn scrollUp(s: *Screen, top: usize, bottom: usize, count: usize, style: Style) !void {
    const area = s.lines[top .. bottom + 1];
    const n = @min(count, area.len);
    if (top == 0) for (area[0..n]) |r| try s.history.push(s.gpa, r);
    rotate(area, n);
    for (area[area.len - n ..]) |*r| clearRow(r, style);
}

pub fn scrollDown(s: *Screen, top: usize, bottom: usize, count: usize, style: Style) void {
    const area = s.lines[top .. bottom + 1];
    const n = @min(count, area.len);
    rotate(area, area.len - n);
    for (area[0..n]) |*r| clearRow(r, style);
}

/// Rotates rows. The usual way to do it would touch each of them twice.
pub fn rotate(rows: []Row, count: usize) void {
    if (count == 0 or count == rows.len) return;
    if (count == 1) {
        const first = rows[0];
        @memmove(rows[0 .. rows.len - 1], rows[1..]);
        rows[rows.len - 1] = first;
    } else if (count == rows.len - 1) {
        const last = rows[rows.len - 1];
        @memmove(rows[1..], rows[0 .. rows.len - 1]);
        rows[0] = last;
    } else std.mem.rotate(Row, rows, count);
}

pub fn clearRow(r: *Row, style: Style) void {
    @memset(r.cells, .blank(style));
    r.wrapped = false;
}

/// Overwrites cells with blanks, along with any wide character they cut in half.
pub fn clearCells(r: *Row, start: usize, end: usize, style: Style) void {
    if (start >= end) return;
    splitWide(r, start);
    splitWide(r, end);
    @memset(r.cells[start..end], .blank(style));
    if (end == r.cells.len) r.wrapped = false;
}

/// Makes sure that no wide character lies across the left edge of a column.
pub fn splitWide(r: *Row, x: usize) void {
    if (x == 0 or x >= r.cells.len or r.cells[x].width != .tail) return;
    r.cells[x - 1] = .blank(r.cells[x - 1].style);
    r.cells[x] = .blank(r.cells[x].style);
}

/// Crops or extends without moving text to other lines, for full screen programs.
pub fn resizeCropped(s: *Screen, cols: usize, rows: usize) !void {
    const lines = try allocLines(s.gpa, cols, rows);
    const skip = (s.cursor.y + 1) -| rows;
    for (lines[0..@min(rows, s.lines.len - skip)], s.lines[skip..][0..@min(rows, s.lines.len - skip)]) |*to, from| {
        const n = @min(cols, from.cells.len);
        @memcpy(to.cells[0..n], from.cells[0..n]);
        if (n > 0 and to.cells[n - 1].width == .wide) to.cells[n - 1] = .{};
    }
    freeLines(s.gpa, s.lines);
    s.lines = lines;
    s.cols = cols;
    s.cursor.y -= skip;
    s.clampCursors();
}

fn clampCursors(s: *Screen) void {
    for ([_]*Cursor{ &s.cursor, &s.saved }) |c| {
        if (c.x >= s.cols) c.pending_wrap = false;
        c.x = @min(c.x, s.cols - 1);
        c.y = @min(c.y, s.lines.len - 1);
    }
}

/// Breaks all lines again to fit the new width. Updates `marks`, which are
/// numbers of rows.
pub fn resize(s: *Screen, cols: usize, rows: usize, marks: []const *usize) !void {
    var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena_state.deinit();
    var wrapper: Wrapper = .{ .arena = arena_state.allocator(), .cols = cols };

    var last = s.cursor.y;
    for (s.lines, 0..) |l, y| if (l.used().len > 0) {
        last = @max(last, y);
    };
    const was_full = last + 1 == s.lines.len;
    var top: usize = 0;
    var cursor: ?[2]usize = null;
    // Where each row starts now.
    const starts = try wrapper.arena.alloc(usize, s.history.len() + last + 1);
    for (0..s.history.len()) |i| {
        starts[i] = wrapper.rows.items.len;
        _ = try wrapper.add(s.history.at(i).*, null);
    }
    for (s.lines[0 .. last + 1], 0..) |l, y| {
        if (y == 0) top = wrapper.rows.items.len;
        starts[s.history.len() + y] = wrapper.rows.items.len;
        if (y == s.cursor.y) {
            cursor = try wrapper.add(l, s.cursor.x + @intFromBool(s.cursor.pending_wrap));
        } else _ = try wrapper.add(l, null);
    }
    try wrapper.finish();

    const all = wrapper.rows.items;
    top = if (was_full) all.len -| rows else @max(@min(top, all.len), all.len -| rows);
    top = @min(top, cursor.?[1]);

    const lines = try allocLines(s.gpa, cols, rows);
    errdefer freeLines(s.gpa, lines);
    var history: History = .{ .limit = s.history.limit, .dropped = s.history.dropped };
    errdefer {
        history.clear(s.gpa);
        history.rows.deinit(s.gpa);
    }
    for (all[0..top]) |r| try history.push(s.gpa, r);
    for (all[top..][0..@min(rows, all.len - top)], lines[0..@min(rows, all.len - top)]) |from, *to| {
        @memcpy(to.cells[0..from.cells.len], from.cells);
        to.wrapped = from.wrapped;
    }

    for (marks) |mark| {
        const i = mark.* -| s.history.dropped;
        const known = @min(i, starts.len - 1);
        mark.* = s.history.dropped + starts[known] + (i - known);
    }
    s.history.clear(s.gpa);
    s.history.rows.deinit(s.gpa);
    s.history = history;
    freeLines(s.gpa, s.lines);
    s.lines = lines;
    s.cols = cols;
    s.cursor.x = cursor.?[0];
    s.cursor.y = cursor.?[1] - top;
    s.cursor.pending_wrap = s.cursor.x == cols;
    s.clampCursors();
    s.cursor.pending_wrap = s.cursor.pending_wrap or cursor.?[0] == cols;
}

const Wrapper = struct {
    arena: Allocator,
    cols: usize,
    rows: std.ArrayList(Row) = .empty,
    current: std.ArrayList(Cell) = .empty,
    unfinished: bool = false,

    /// Returns where a column of the row went.
    fn add(w: *Wrapper, r: Row, column: ?usize) !?[2]usize {
        const text = if (r.wrapped) r.cells else r.used();
        const len = @max(text.len, @min(column orelse 0, r.cells.len));
        var found: ?[2]usize = null;
        w.unfinished = true;
        for (r.cells[0..len], 0..) |cell, x| {
            // A wide character may have left this one empty when it did not fit.
            const filler = r.wrapped and x + 1 == r.cells.len and cell.isBlank();
            const size: usize = if (cell.width == .wide) 2 else 1;
            if (cell.width != .tail and !filler and w.current.items.len + size > w.cols) try w.end(true);
            if (column == x) found = .{ w.current.items.len, w.rows.items.len };
            if (cell.width == .tail or filler) continue;
            if (size > w.cols) continue;
            try w.current.append(w.arena, cell);
            if (size == 2) {
                var tail = cell;
                tail.cp = 0;
                tail.cluster = 0;
                tail.width = .tail;
                try w.current.append(w.arena, tail);
            }
        }
        if (column != null and found == null) found = .{ w.current.items.len, w.rows.items.len };
        if (!r.wrapped) try w.end(false);
        return found;
    }

    fn end(w: *Wrapper, wrapped: bool) !void {
        try w.rows.append(w.arena, .{ .cells = try w.arena.dupe(Cell, w.current.items), .wrapped = wrapped });
        w.current.clearRetainingCapacity();
        w.unfinished = wrapped;
    }

    fn finish(w: *Wrapper) !void {
        if (w.unfinished) try w.end(false);
    }
};
