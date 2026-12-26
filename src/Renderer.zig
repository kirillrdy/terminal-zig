//! Draws the terminal into the pixels of a window. Every row has a hash of
//! all that it shows, and only rows whose hash changed are drawn again.

const std = @import("std");
const Allocator = std.mem.Allocator;
const config = @import("config.zig");
const Buffer = @import("wayland.zig").Buffer;
const Library = @import("font/Library.zig");
const Screen = @import("Screen.zig");
const Selection = @import("Selection.zig");
const Tab = @import("Tab.zig");
const Terminal = @import("Terminal.zig");
const unicode = @import("unicode.zig");
const Cell = Screen.Cell;

const Renderer = @This();

gpa: Allocator,
library: *Library,
/// In pixels.
padding: usize = 0,
/// Of the tabs above the terminal, or 0 to hide them.
bar_height: usize = 0,
bar: std.ArrayList(Cell) = .empty,
/// Hashes of what the window shows now.
shown: std.ArrayList(u64) = .empty,

pub const View = struct {
    focused: bool,
    selection: ?Selection.Range,
    tabs: []const *Tab,
    active: usize,
};

const Cursor = struct {
    x: usize,
    shape: enum { block, hollow, underline, bar },
};

/// How a row looks apart from its cells. Compared by its bytes.
const RowState = extern struct {
    cursor_x: u32 = std.math.maxInt(u32),
    cursor_shape: u32 = 0,
    selection_start: u32 = 0,
    selection_end: u32 = 0,
};

pub fn deinit(r: *Renderer) void {
    r.shown.deinit(r.gpa);
    r.bar.deinit(r.gpa);
}

/// Returns the first and last row of pixels to update, or null if there is
/// nothing new.
pub fn draw(r: *Renderer, t: *Terminal, b: *Buffer, view: View) !?[2]usize {
    const metrics = r.library.metrics;
    const screen = t.screen();
    const count = screen.lines.len;

    const looks = .{ t.colors, t.modes.reverse_screen, metrics, r.padding, r.bar_height, view.tabs[view.active].id, b.width, b.height, screen.cols, count };
    var hasher: std.hash.Wyhash = .init(0);
    std.hash.autoHashStrat(&hasher, looks, .Deep);
    const seed = hasher.final();

    // The first hash is for the margins, and the second for the tabs.
    if (b.rows.items.len != count + 2 or b.rows.items[0] != seed) {
        try b.rows.resize(r.gpa, count + 2);
        @memset(b.rows.items, 0);
        b.rows.items[0] = seed;
        @memset(b.pixels(), if (t.modes.reverse_screen) t.colors.fg else t.colors.bg);
    }
    var top: usize = std.math.maxInt(usize);
    var bottom: usize = 0;
    if (r.shown.items.len != count + 2 or r.shown.items[0] != seed) {
        try r.shown.resize(r.gpa, count + 2);
        @memset(r.shown.items, 0);
        r.shown.items[0] = seed;
        top = 0;
        bottom = b.height;
    }

    if (r.bar_height > 0) {
        try r.layOutBar(t, view, screen.cols);
        const hash = std.hash.Wyhash.hash(seed, std.mem.sliceAsBytes(r.bar.items));
        if (b.rows.items[1] != hash) {
            try r.drawBar(t, b, view);
            b.rows.items[1] = hash;
        }
        if (r.shown.items[1] != hash) {
            r.shown.items[1] = hash;
            top = 0;
            bottom = @max(bottom, r.bar_height);
        }
    }
    for (0..count) |y| {
        const row = t.visibleRow(y);
        const cursor = cursorIn(t, y, view.focused);
        const selected: [2]usize = if (view.selection) |s| s.columns(t.rowNumber(y), screen.cols) else .{ 0, 0 };
        var state: RowState = .{ .selection_start = @intCast(selected[0]), .selection_end = @intCast(selected[1]) };
        if (cursor) |c| {
            state.cursor_x = @intCast(c.x);
            state.cursor_shape = @backingInt(c.shape);
        }
        var h: std.hash.Wyhash = .init(seed);
        h.update(std.mem.asBytes(&state));
        h.update(std.mem.sliceAsBytes(row.cells));
        const hash = h.final();

        const start = r.bar_height + r.padding + y * metrics.height;
        if (b.rows.items[y + 2] != hash) {
            try r.drawRow(t, b, row.cells, start, cursor, selected);
            b.rows.items[y + 2] = hash;
        }
        if (r.shown.items[y + 2] != hash) {
            r.shown.items[y + 2] = hash;
            top = @min(top, start);
            bottom = @max(bottom, start + metrics.height);
        }
    }
    bottom = @min(bottom, b.height);
    return if (top < bottom) .{ top, bottom } else null;
}

/// The first column of a tab, all of which are equally wide.
fn tabStart(i: usize, cols: usize, count: usize) usize {
    return i * cols / count;
}

pub fn tabAt(x: usize, cols: usize, count: usize) usize {
    var i = count - 1;
    while (tabStart(i, cols, count) > x) i -= 1;
    return i;
}

fn barColor(t: *const Terminal) u24 {
    return mix(t.colors.bg, t.colors.fg, 36);
}

/// Puts the titles into a row of cells.
fn layOutBar(r: *Renderer, t: *const Terminal, view: View, cols: usize) !void {
    try r.bar.resize(r.gpa, cols);
    for (view.tabs, 0..) |tab, i| {
        const active = i == view.active;
        const style: Screen.Style = .{
            .fg = .{ .kind = .rgb, .value = t.colors.fg },
            .bg = .{ .kind = .rgb, .value = if (active) t.colors.bg else barColor(t) },
            .bold = active,
            .dim = !active,
        };
        const cells = r.bar.items[tabStart(i, cols, view.tabs.len)..tabStart(i + 1, cols, view.tabs.len)];
        @memset(cells, .{ .style = style });
        if (cells.len < 3) continue;
        layOutTitle(cells[1 .. cells.len - 1], tab.terminal.title.items, style);
    }
}

/// In the middle, or cut off with an ellipsis.
fn layOutTitle(cells: []Cell, title: []const u8, style: Screen.Style) void {
    const view = std.unicode.Utf8View.init(title) catch return;
    var total: usize = 0;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| total += widthInTitle(cp);
    const room = if (total > cells.len) cells.len - 1 else cells.len;
    var x = (cells.len -| total) / 2;
    it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        const width = widthInTitle(cp);
        if (width == 0) continue;
        if (x + width > room) break;
        cells[x] = .{ .cp = cp, .width = if (width == 2) .wide else .narrow, .style = style };
        if (width == 2) cells[x + 1] = .{ .width = .tail, .style = style };
        x += width;
    }
    if (total > cells.len) cells[x] = .{ .cp = '…', .style = style };
}

fn widthInTitle(cp: u21) usize {
    return if (cp < 0x20 or cp >= 0x7F and cp < 0xA0) 0 else unicode.width(cp);
}

fn drawBar(r: *Renderer, t: *Terminal, b: *Buffer, view: View) !void {
    const metrics = r.library.metrics;
    const canvas: Canvas = .{ .pixels = b.pixels(), .width = b.width, .top = 0, .bottom = @min(r.bar_height, b.height) };
    canvas.fill(0, 0, b.width, r.bar_height, barColor(t));
    const cols = r.bar.items.len;
    // The outer tabs reach the edges of the window.
    const last = view.active + 1 == view.tabs.len;
    const left = if (view.active == 0) 0 else r.padding + tabStart(view.active, cols, view.tabs.len) * metrics.width;
    const right = if (last) b.width else r.padding + tabStart(view.active + 1, cols, view.tabs.len) * metrics.width;
    canvas.fill(left, 0, right, r.bar_height, t.colors.bg);
    try r.drawRow(t, b, r.bar.items, r.padding / 2, null, .{ 0, 0 });
}

fn cursorIn(t: *Terminal, y: usize, focused: bool) ?Cursor {
    const c = t.screen().cursor;
    if (!t.modes.cursor_visible or c.y + t.scrolled != y) return null;
    const cells = t.visibleRow(y).cells;
    return .{
        .x = if (c.x > 0 and cells[c.x].width == .tail) c.x - 1 else c.x,
        .shape = if (!focused) .hollow else switch (t.cursor_shape) {
            .block => .block,
            .underline => .underline,
            .bar => .bar,
        },
    };
}

const Look = struct { fg: u24, bg: u24 };

fn look(t: *const Terminal, style: Screen.Style, selected: bool, under_cursor: bool) Look {
    const default: Look = if (t.modes.reverse_screen) .{ .fg = t.colors.bg, .bg = t.colors.fg } else .{ .fg = t.colors.fg, .bg = t.colors.bg };
    var fg = resolve(t, style.fg, default.fg);
    var bg = resolve(t, style.bg, default.bg);
    if (style.inverse) std.mem.swap(u24, &fg, &bg);
    if (style.dim) fg = mix(bg, fg, 140);
    if (selected) bg = config.selection_background;
    if (under_cursor) {
        fg = bg;
        bg = t.colors.cursor orelse default.fg;
        // Keep it visible on cells of the same colour.
        if (fg == bg) fg = default.bg;
    }
    if (style.hidden) fg = bg;
    return .{ .fg = fg, .bg = bg };
}

fn resolve(t: *const Terminal, color: Screen.Color, default: u24) u24 {
    return switch (color.kind) {
        .default => default,
        .palette => t.colors.palette[@as(u8, @truncate(color.value))],
        .rgb => color.value,
    };
}

fn drawRow(r: *Renderer, t: *Terminal, b: *Buffer, cells: []const Cell, top: usize, cursor: ?Cursor, selected: [2]usize) !void {
    const metrics = r.library.metrics;
    const canvas: Canvas = .{ .pixels = b.pixels(), .width = b.width, .top = top, .bottom = @min(top + metrics.height, b.height) };
    if (canvas.top >= canvas.bottom) return;
    const cols = t.screen().cols;
    const blank: Cell = .{};

    // Rows in the history end with their text.
    for (0..cols) |x| {
        const cell = if (x < cells.len) cells[x] else blank;
        const colors = look(t, cell.style, x >= selected[0] and x < selected[1], covers(cursor, cells, x));
        const left = r.padding + x * metrics.width;
        canvas.fill(left, top, left + metrics.width, top + metrics.height, colors.bg);
    }
    for (cells[0..@min(cells.len, cols)], 0..) |cell, x| {
        if (cell.width == .tail) continue;
        const style = cell.style;
        const colors = look(t, style, x >= selected[0] and x < selected[1], covers(cursor, cells, x));
        const left = r.padding + x * metrics.width;
        const right = left + metrics.width * @as(usize, if (cell.width == .wide) 2 else 1);
        if (cell.cp > ' ' and !style.hidden) {
            const glyph = try r.library.glyph(.{
                .cp = cell.cp,
                .cluster = if (cell.cluster == 0) 0 else @truncate(std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(t.cluster(cell.cluster)))),
                .bold = style.bold,
                .italic = style.italic,
                .wide = cell.width == .wide,
            }, t.cluster(cell.cluster));
            canvas.drawGlyph(glyph, left, top, colors.fg);
        }
        if (style.underline != .none) {
            const color = resolve(t, style.underline_color, colors.fg);
            canvas.underline(style.underline, left, right, top + metrics.underline, metrics.line, color);
        }
        if (style.strike) canvas.fill(left, top + metrics.strike, right, top + metrics.strike + metrics.line, colors.fg);
        if (style.overline) canvas.fill(left, top, right, top + metrics.line, colors.fg);
    }
    const c = cursor orelse return;
    const color = t.colors.cursor orelse if (t.modes.reverse_screen) t.colors.bg else t.colors.fg;
    const left = r.padding + c.x * metrics.width;
    const wide = c.x < cells.len and cells[c.x].width == .wide;
    const right = left + metrics.width * @as(usize, if (wide) 2 else 1);
    const end = top + metrics.height;
    const line = metrics.line;
    switch (c.shape) {
        .block => {},
        .bar => canvas.fill(left, top, left + @max(line, metrics.width / 6), end, color),
        .underline => canvas.fill(left, end - @max(line, metrics.height / 10), right, end, color),
        .hollow => {
            canvas.fill(left, top, right, top + line, color);
            canvas.fill(left, end - line, right, end, color);
            canvas.fill(left, top, left + line, end, color);
            canvas.fill(right - line, top, right, end, color);
        },
    }
}

fn covers(cursor: ?Cursor, cells: []const Cell, x: usize) bool {
    const c = cursor orelse return false;
    if (c.shape != .block) return false;
    return x == c.x or x == c.x + 1 and x < cells.len and cells[x].width == .tail;
}

/// One row of cells in a buffer. Nothing is drawn outside of it.
const Canvas = struct {
    pixels: []u32,
    width: usize,
    top: usize,
    bottom: usize,

    fn fill(c: Canvas, left: usize, top: usize, right: usize, bottom: usize, color: u24) void {
        const start = @min(left, c.width);
        const end = @min(right, c.width);
        for (@min(top, c.bottom)..@min(bottom, c.bottom)) |y| @memset(c.pixels[y * c.width ..][start..end], color);
    }

    fn drawGlyph(c: Canvas, glyph: *const Library.Glyph, cell_left: usize, cell_top: usize, color: u24) void {
        const m = glyph.mask;
        const left = @as(isize, @intCast(cell_left)) + m.left;
        const top = @as(isize, @intCast(cell_top)) + m.top;
        const skip_x: usize = @intCast(@max(0, -left));
        const skip_y: usize = @intCast(@max(0, @as(isize, @intCast(c.top)) - top));
        const end_x: usize = @intCast(std.math.clamp(@as(isize, @intCast(c.width)) - left, 0, @as(isize, @intCast(m.width))));
        const end_y: usize = @intCast(std.math.clamp(@as(isize, @intCast(c.bottom)) - top, 0, @as(isize, @intCast(m.height))));
        if (skip_x >= end_x) return;
        for (@min(skip_y, end_y)..end_y) |gy| {
            const y: usize = @intCast(top + @as(isize, @intCast(gy)));
            const x: usize = @intCast(left + @as(isize, @intCast(skip_x)));
            const out = c.pixels[y * c.width + x ..][0 .. end_x - skip_x];
            if (glyph.picture) |picture| {
                for (out, picture[gy * m.width ..][skip_x..end_x]) |*to, p| to.* = over(@truncate(to.*), p);
            } else {
                for (out, m.coverage[gy * m.width ..][skip_x..end_x]) |*to, a| {
                    if (a == 255) to.* = color else if (a != 0) to.* = mix(@truncate(to.*), color, a);
                }
            }
        }
    }

    fn underline(c: Canvas, kind: Screen.Underline, left: usize, right: usize, top: usize, line: usize, color: u24) void {
        switch (kind) {
            .none => {},
            .double => {
                const second = @min(top + line * 2, c.bottom - line);
                c.fill(left, second, right, second + line, color);
                c.fill(left, second -| line * 2, right, second -| line, color);
            },
            .curly => {
                // A wave as long as the cell, which fits below the text.
                const height = @max(2, line * 2);
                const base = @min(top, c.bottom -| (height + line));
                const length: f32 = @floatFromInt(right - left);
                const rise = @as(f32, @floatFromInt(height)) / 2;
                const half = @as(f32, @floatFromInt(line)) / 2;
                for (left..@min(right, c.width)) |x| {
                    const phase = (@as(f32, @floatFromInt(x - left)) + 0.5) / length * std.math.tau;
                    const middle = half + (1 - @cos(phase)) * rise;
                    // Taller where it is steep, to look equally thick everywhere.
                    const slope = @sin(phase) * rise * std.math.tau / length;
                    const reach = half * @sqrt(1 + slope * slope);
                    for (base..@min(base + height + line, c.bottom)) |y| {
                        const above: f32 = @floatFromInt(y - base);
                        const covered = @min(above + 1, middle + reach) - @max(above, middle - reach);
                        if (covered <= 0) continue;
                        const pixel = &c.pixels[y * c.width + x];
                        pixel.* = mix(@truncate(pixel.*), color, @intFromFloat(@round(covered * 255)));
                    }
                }
            },
            .dotted, .dashed => {
                const step = if (kind == .dotted) line * 2 else @max(2, (right - left) / 2);
                const length = if (kind == .dotted) line else @max(1, step * 2 / 3);
                var x = left;
                while (x < right) : (x += step) c.fill(x, top, @min(x + length, right), top + line, color);
            },
            else => c.fill(left, top, right, top + line, color),
        }
    }
};

fn mix(under: u24, color: u24, alpha: u8) u24 {
    // Two channels at a time, with room for the products between them.
    const a: u32 = @as(u32, alpha) + (alpha >> 7);
    const red_blue = ((under & 0xFF00FF) * (256 - a) + (color & 0xFF00FF) * a) >> 8 & 0xFF00FF;
    const green = (@as(u32, under & 0xFF00) * (256 - a) + @as(u32, color & 0xFF00) * a) >> 8 & 0xFF00;
    return @truncate(red_blue | green);
}

/// Draws a pixel with premultiplied alpha over another.
fn over(under: u24, p: [4]u8) u24 {
    const covered = mix(under, 0, p[3]);
    var out: u24 = 0;
    for (0..3) |i| {
        const shift: u5 = @intCast(16 - i * 8);
        out |= @as(u24, @as(u8, @truncate(covered >> shift)) +| p[i]) << shift;
    }
    return out;
}

test layOutTitle {
    for ([_]struct { []const u8, []const u21 }{
        .{ "ab", &.{ 0, 'a', 'b', 0, 0 } },
        .{ "abcde", &.{ 'a', 'b', 'c', 'd', 'e' } },
        .{ "abcdef", &.{ 'a', 'b', 'c', 'd', '…' } },
        .{ "a漢字b", &.{ 'a', '漢', 0, '…', 0 } },
    }) |case| {
        var cells: [5]Cell = @splat(.{});
        layOutTitle(&cells, case[0], .{});
        for (cells, case[1]) |cell, cp| try std.testing.expectEqual(cp, cell.cp);
    }
}

test tabAt {
    for ([_]usize{ 1, 2, 3, 7, 30 }) |count| for (0..20) |x| {
        const i = tabAt(x, 20, count);
        try std.testing.expect(x >= tabStart(i, 20, count) and x < tabStart(i + 1, 20, count));
    };
}

test mix {
    try std.testing.expectEqual(0x123456, mix(0x123456, 0xFFFFFF, 0));
    try std.testing.expectEqual(0xFEDCBA, mix(0x123456, 0xFEDCBA, 255));
    try std.testing.expectEqual(0x808080, mix(0, 0xFFFFFF, 128));
}

test "curly underlines are equally thick everywhere and stay inside the row" {
    for ([_][2]usize{ .{ 10, 1 }, .{ 19, 2 }, .{ 38, 3 } }) |case| {
        const width, const line = case;
        var pixels: [38 * 20]u32 = @splat(0);
        const canvas: Canvas = .{ .pixels = pixels[0 .. width * 20], .width = width, .top = 0, .bottom = 18 };
        canvas.underline(.curly, 0, width, 15, line, 0xFFFFFF);
        for (0..width) |x| {
            var sum: usize = 0;
            for (0..18) |y| sum += pixels[y * width + x] & 0xFF;
            try std.testing.expect(sum + 8 >= line * 255);
        }
        for (pixels[width * 18 .. width * 20]) |p| try std.testing.expectEqual(0, p);
    }
}
