//! Draws the terminal into the pixels of a window. Every row has a hash of
//! all that it shows, and only rows whose hash changed are drawn again.

const std = @import("std");
const Allocator = std.mem.Allocator;
const config = @import("config.zig");
const Buffer = @import("platform.zig").Buffer;
const Graphics = @import("Graphics.zig");
const Library = @import("font/Library.zig");
const png = @import("font/png.zig");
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
/// The titles in the bar, all of which have as many cells.
titles: std.ArrayList(Cell) = .empty,
/// Hashes of what the window shows now.
shown: std.ArrayList(u64) = .empty,

pub const View = struct {
    focused: bool,
    selection: ?Selection.Range,
    /// The link at the pointer, to underline.
    link: ?Selection.Range,
    tabs: []const *Tab,
    active: usize,
    hover: ?Bar.Target,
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
    link_start: u32 = 0,
    link_end: u32 = 0,
};

pub fn deinit(r: *Renderer) void {
    r.shown.deinit(r.gpa);
    r.titles.deinit(r.gpa);
}

/// Returns the first and last row of pixels to update, or null if there is
/// nothing new.
pub fn draw(r: *Renderer, t: *Terminal, b: *Buffer, view: View) !?[2]usize {
    const metrics = r.library.metrics;
    const screen = t.screen();
    const count = screen.lines.len;

    const looks = .{ t.colors, t.modes.reverse_screen, metrics, r.padding, r.bar_height, view.tabs[view.active].id, b.width, b.height, screen.cols, count, t.cluster_epoch };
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
        const bar = r.barLayout(b.width, view.tabs.len);
        try r.layOutTitles(bar, view);
        var h: std.hash.Wyhash = .init(seed);
        std.hash.autoHash(&h, .{ view.tabs.len, view.active, view.hover });
        h.update(std.mem.sliceAsBytes(r.titles.items));
        const hash = h.final();
        if (b.rows.items[1] != hash) {
            try r.drawBar(t, b, bar, view);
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
        const linked: [2]usize = if (view.link) |l| l.columns(t.rowNumber(y), screen.cols) else .{ 0, 0 };
        var state: RowState = .{
            .selection_start = @intCast(selected[0]),
            .selection_end = @intCast(selected[1]),
            .link_start = @intCast(linked[0]),
            .link_end = @intCast(linked[1]),
        };
        if (cursor) |c| {
            state.cursor_x = @intCast(c.x);
            state.cursor_shape = @backingInt(c.shape);
        }
        var h: std.hash.Wyhash = .init(seed);
        h.update(std.mem.asBytes(&state));
        h.update(std.mem.sliceAsBytes(row.cells));
        hashPictures(&h, t, row.cells, t.rowNumber(y));
        const hash = h.final();

        const start = r.bar_height + r.padding + y * metrics.height;
        if (b.rows.items[y + 2] != hash) {
            try r.drawRow(t, b, row.cells, t.rowNumber(y), start, cursor, selected, linked);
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

/// Where things are in the bar, in pixels.
pub const Bar = struct {
    width: usize,
    height: usize,
    padding: usize,
    cell: [2]usize,
    count: usize,

    /// What the pointer is on.
    pub const Target = struct { tab: usize, close: bool };

    /// Tabs are equally wide, and have a gap of the padding around them.
    fn start(bar: Bar, i: usize) usize {
        return bar.padding / 2 + i * (bar.width -| bar.padding) / bar.count;
    }

    fn left(bar: Bar, i: usize) usize {
        return bar.start(i) + bar.padding / 2;
    }

    fn right(bar: Bar, i: usize) usize {
        return @max(bar.left(i), bar.start(i + 1) -| (bar.padding - bar.padding / 2));
    }

    fn narrowest(bar: Bar) usize {
        return (bar.width -| bar.padding) / bar.count -| bar.padding;
    }

    /// Narrow tabs leave all of their room to the title.
    fn hasClose(bar: Bar) bool {
        return bar.narrowest() >= 2 * bar.closeRoom() + 4 * bar.cell[0];
    }

    /// The button is a square as tall as a line of text.
    fn closeRoom(bar: Bar) usize {
        return bar.cell[1] + 2 * bar.padding;
    }

    fn closeLeft(bar: Bar, i: usize) usize {
        return bar.right(i) -| (bar.padding + bar.cell[1]);
    }

    /// How many cells a title has. It is as far from the left as from the button.
    fn titleCols(bar: Bar) usize {
        const side = if (bar.hasClose()) bar.closeRoom() else bar.padding;
        return (bar.narrowest() -| 2 * side) / bar.cell[0];
    }

    pub fn at(bar: Bar, x: usize) Target {
        var i = bar.count - 1;
        while (i > 0 and bar.start(i) > x) i -= 1;
        return .{ .tab = i, .close = bar.hasClose() and x >= bar.closeLeft(i) and x < bar.right(i) };
    }
};

/// Half of the padding is above the tabs, and half below.
pub fn barHeight(r: *const Renderer, tab_height: usize) usize {
    return @max(tab_height, r.library.metrics.height) + r.padding;
}

pub fn barLayout(r: *const Renderer, width: usize, count: usize) Bar {
    const metrics = r.library.metrics;
    return .{ .width = width, .height = r.bar_height, .padding = r.padding, .cell = .{ metrics.width, metrics.height }, .count = count };
}

fn layOutTitles(r: *Renderer, bar: Bar, view: View) !void {
    const cols = bar.titleCols();
    try r.titles.resize(r.gpa, cols * view.tabs.len);
    @memset(r.titles.items, .{});
    if (cols == 0) return;
    for (view.tabs, 0..) |tab, i| layOutTitle(r.titles.items[i * cols ..][0..cols], tab.terminal.title.items, .{});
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

fn drawBar(r: *Renderer, t: *const Terminal, b: *Buffer, bar: Bar, view: View) !void {
    const metrics = r.library.metrics;
    const canvas: Canvas = .{ .pixels = b.pixels(), .stride = b.stride(), .width = b.width, .top = 0, .bottom = @min(bar.height, b.height) };
    const background = mix(t.colors.bg, t.colors.fg, 14);
    canvas.fill(0, 0, b.width, bar.height, background);
    const top = bar.padding / 2;
    const bottom = bar.height - (bar.padding - top);
    const text_top = (bar.height - metrics.height) / 2;
    const cols = bar.titleCols();

    for (0..bar.count) |i| {
        const active = i == view.active;
        const hovered = if (view.hover) |h| h.tab == i else false;
        const left = bar.left(i);
        const right = bar.right(i);
        const color = mix(background, t.colors.fg, if (active) 40 else if (hovered) 20 else 0);
        if (active or hovered) canvas.fillRounded(left, top, right, bottom, 2 * bar.padding, color);

        // Tabs which stand out need no line beside them.
        const next_stands_out = i + 1 == view.active or if (view.hover) |h| h.tab == i + 1 else false;
        if (!active and !hovered and !next_stands_out and i + 1 < bar.count) {
            const inset = (bottom - top) / 4;
            const x = bar.start(i + 1) -| metrics.line / 2;
            canvas.fill(x, top + inset, x + metrics.line, bottom - inset, mix(background, t.colors.fg, 48));
        }

        const text_color = if (active) t.colors.fg else mix(color, t.colors.fg, 160);
        const text_left = left + (right - left -| cols * metrics.width) / 2;
        for (r.titles.items[i * cols ..][0..cols], 0..) |cell, x| {
            if (cell.width == .tail or cell.cp <= ' ') continue;
            const glyph = try r.library.glyph(.{ .cp = cell.cp, .wide = cell.width == .wide }, &.{});
            canvas.drawGlyph(glyph, text_left + x * metrics.width, text_top, text_color);
        }

        if (bar.hasClose() and (active or hovered)) {
            const x = bar.closeLeft(i);
            const size = metrics.height;
            const on_button = hovered and view.hover.?.close;
            if (on_button) canvas.fillRounded(x, text_top, x + size, text_top + size, size / 2, mix(color, t.colors.fg, 40));
            canvas.drawCross(x, text_top, size, metrics.line, if (on_button) t.colors.fg else mix(color, t.colors.fg, 180));
        }
    }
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

fn hashPictures(h: *std.hash.Wyhash, t: *const Terminal, cells: []const Cell, number: usize) void {
    const g = &t.graphics;
    for (g.placements.items) |*p| if (p.covers(t.on_alternate, number)) {
        std.hash.autoHash(h, .{ p.serial, number - p.row + p.skipped });
    };
    if (g.placements.items.len == 0) return;
    for (cells) |cell| if (cell.cp == Graphics.placeholder) return std.hash.autoHash(h, g.changes);
}

/// Draws the pictures which cover a row, either those below or above the text.
fn drawPictures(r: *Renderer, t: *Terminal, canvas: Canvas, number: usize, above: bool) !void {
    const metrics = r.library.metrics;
    const end = r.padding + t.screen().cols * metrics.width;
    for (t.graphics.placements.items) |*p| {
        if (!p.covers(t.on_alternate, number) or (p.z >= 0) != above) continue;
        const picture = try t.graphics.scaledTo(p, toPixels(p.size[0], metrics.width), toPixels(p.size[1], metrics.height)) orelse continue;
        const left = r.padding + p.col * metrics.width + toPixels(p.offset[0], metrics.width);
        const rows_above = number - p.row + p.skipped;
        const top = @as(isize, @intCast(canvas.top + toPixels(p.offset[1], metrics.height))) - @as(isize, @intCast(rows_above * metrics.height));
        canvas.drawPicture(picture, @intCast(left), top, r.padding, end);
    }
}

fn toPixels(cells: f32, size: usize) usize {
    return @intFromFloat(@round(cells * @as(f32, @floatFromInt(size))));
}

/// Draws one cell of a picture, which is in the middle of the cells it is given.
fn drawTile(r: *Renderer, t: *Terminal, canvas: Canvas, tile: Graphics.Tile, cell_left: usize) !void {
    const metrics = r.library.metrics;
    const p = tile.find(&t.graphics) orelse return;
    const box: [2]f32 = .{ p.size[0] * @as(f32, @floatFromInt(metrics.width)), p.size[1] * @as(f32, @floatFromInt(metrics.height)) };
    const size: [2]f32 = .{ @floatFromInt(p.source.width), @floatFromInt(p.source.height) };
    const scale = @min(box[0] / size[0], box[1] / size[1]);
    const width: usize = @intFromFloat(@max(1, @round(size[0] * scale)));
    const height: usize = @intFromFloat(@max(1, @round(size[1] * scale)));
    const picture = try t.graphics.scaledTo(p, width, height) orelse return;
    const inset: [2]isize = .{
        @intFromFloat(@max(0, box[0] - @as(f32, @floatFromInt(width))) / 2),
        @intFromFloat(@max(0, box[1] - @as(f32, @floatFromInt(height))) / 2),
    };
    const left = @as(isize, @intCast(cell_left)) - @as(isize, @intCast(tile.col * metrics.width)) + inset[0];
    const top = @as(isize, @intCast(canvas.top)) - @as(isize, @intCast(tile.row * metrics.height)) + inset[1];
    canvas.drawPicture(picture, left, top, cell_left, cell_left + metrics.width);
}

fn drawRow(r: *Renderer, t: *Terminal, b: *Buffer, cells: []const Cell, number: usize, top: usize, cursor: ?Cursor, selected: [2]usize, linked: [2]usize) !void {
    const metrics = r.library.metrics;
    const canvas: Canvas = .{ .pixels = b.pixels(), .stride = b.stride(), .width = b.width, .top = top, .bottom = @min(top + metrics.height, b.height) };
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
    try r.drawPictures(t, canvas, number, false);
    var previous: ?Graphics.Tile = null;
    for (cells[0..@min(cells.len, cols)], 0..) |cell, x| {
        if (cell.cp == Graphics.placeholder) {
            const tile: Graphics.Tile = .of(cell, t.cluster(cell.cluster), previous);
            previous = tile;
            try r.drawTile(t, canvas, tile, r.padding + x * metrics.width);
            continue;
        }
        previous = null;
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
        const in_link = x >= linked[0] and x < linked[1];
        // Links which are underlined anyway have to look different too.
        const underline: Screen.Underline = if (!in_link) style.underline else if (style.underline == .single) .double else .single;
        if (underline != .none) {
            const color = resolve(t, style.underline_color, colors.fg);
            canvas.underline(underline, left, right, top + metrics.underline, metrics.line, color);
        }
        if (style.strike) canvas.fill(left, top + metrics.strike, right, top + metrics.strike + metrics.line, colors.fg);
        if (style.overline) canvas.fill(left, top, right, top + metrics.line, colors.fg);
    }
    try r.drawPictures(t, canvas, number, true);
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
    /// From one row of pixels to the next.
    stride: usize,
    width: usize,
    top: usize,
    bottom: usize,

    fn fill(c: Canvas, left: usize, top: usize, right: usize, bottom: usize, color: u24) void {
        const start = @min(left, c.width);
        const end = @min(right, c.width);
        for (@min(top, c.bottom)..@min(bottom, c.bottom)) |y| @memset(c.pixels[y * c.stride ..][start..end], color);
    }

    fn fillRounded(c: Canvas, left: usize, top: usize, right: usize, bottom: usize, max_radius: usize, color: u24) void {
        if (left >= right or top >= bottom) return;
        const radius: f32 = @floatFromInt(@min(max_radius, (right - left) / 2, (bottom - top) / 2));
        for (@min(top, c.bottom)..@min(bottom, c.bottom)) |y| {
            const dy = radius - @as(f32, @floatFromInt(@min(y - top, bottom - 1 - y))) - 0.5;
            for (@min(left, c.width)..@min(right, c.width)) |x| {
                const dx = radius - @as(f32, @floatFromInt(@min(x - left, right - 1 - x))) - 0.5;
                const covered = if (dx <= 0 or dy <= 0) 1 else radius + 0.5 - @sqrt(dx * dx + dy * dy);
                c.blend(x, y, color, covered);
            }
        }
    }

    /// In the middle of a square.
    fn drawCross(c: Canvas, left: usize, top: usize, size: usize, line: usize, color: u24) void {
        const middle = @as(f32, @floatFromInt(size)) / 2;
        const reach = middle * 0.4;
        const half = @as(f32, @floatFromInt(line)) / 2;
        for (@min(top, c.bottom)..@min(top + size, c.bottom)) |y| {
            const dy = @as(f32, @floatFromInt(y - top)) + 0.5 - middle;
            for (@min(left, c.width)..@min(left + size, c.width)) |x| {
                const dx = @as(f32, @floatFromInt(x - left)) + 0.5 - middle;
                const across = @abs(@abs(dx) - @abs(dy)) / @sqrt(2.0);
                const along = @max(@abs(dx), @abs(dy));
                c.blend(x, y, color, @min(half + 0.5 - across, reach + 0.5 - along));
            }
        }
    }

    fn blend(c: Canvas, x: usize, y: usize, color: u24, covered: f32) void {
        const pixel = &c.pixels[y * c.stride + x];
        pixel.* = mix(@truncate(pixel.*), color, @intFromFloat(@round(std.math.clamp(covered, 0, 1) * 255)));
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
            const out = c.pixels[y * c.stride + x ..][0 .. end_x - skip_x];
            if (glyph.picture) |picture| {
                for (out, picture[gy * m.width ..][skip_x..end_x]) |*to, p| to.* = over(@truncate(to.*), p);
            } else {
                for (out, m.coverage[gy * m.width ..][skip_x..end_x]) |*to, a| {
                    if (a == 255) to.* = color else if (a != 0) to.* = mix(@truncate(to.*), color, a);
                }
            }
        }
    }

    /// Only between two columns of pixels.
    fn drawPicture(c: Canvas, picture: png.Image, left: isize, top: isize, from: usize, to: usize) void {
        const start = @max(left, @as(isize, @intCast(from)));
        const end = @min(left + @as(isize, @intCast(picture.width)), @as(isize, @intCast(@min(to, c.width))));
        if (start >= end) return;
        const length: usize = @intCast(end - start);
        const skip: usize = @intCast(start - left);
        for (c.top..c.bottom) |y| {
            const row = @as(isize, @intCast(y)) - top;
            if (row < 0 or row >= picture.height) continue;
            const out = c.pixels[y * c.stride + @as(usize, @intCast(start)) ..][0..length];
            for (out, picture.pixels[@as(usize, @intCast(row)) * picture.width + skip ..][0..length]) |*pixel, p| pixel.* = over(@truncate(pixel.*), p);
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
                        const pixel = &c.pixels[y * c.stride + x];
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

test Bar {
    for ([_]usize{ 1, 2, 3, 7, 30, 500 }) |count| for ([_]usize{ 0, 3, 40, 801 }) |width| {
        const bar: Bar = .{ .width = width, .height = 29, .padding = 5, .cell = .{ 10, 21 }, .count = count };
        for (0..width) |x| {
            const target = bar.at(x);
            try std.testing.expect(target.tab == 0 or x >= bar.start(target.tab));
            try std.testing.expect(target.tab + 1 == count or x < bar.start(target.tab + 1));
        }
        for (0..count) |i| {
            try std.testing.expect(bar.left(i) <= bar.right(i));
            if (!bar.hasClose()) continue;
            try std.testing.expectEqual(Bar.Target{ .tab = i, .close = true }, bar.at(bar.closeLeft(i)));
            try std.testing.expectEqual(Bar.Target{ .tab = i, .close = false }, bar.at(bar.left(i)));
        }
    };
}

test "pictures are cut off at the edges" {
    var pixels: [4 * 4]u32 = @splat(0);
    const canvas: Canvas = .{ .pixels = &pixels, .stride = 4, .width = 4, .top = 1, .bottom = 3 };
    const picture: png.Image = .{ .width = 3, .height = 3, .pixels = &@as([9][4]u8, @splat(.{ 1, 2, 3, 255 })) };
    canvas.drawPicture(picture, -1, 0, 0, 4);
    canvas.drawPicture(picture, 3, 2, 0, 4);
    const x = 0x010203;
    try std.testing.expectEqualSlices(u32, &.{ 0, 0, 0, 0, x, x, 0, 0, x, x, 0, x, 0, 0, 0, 0 }, &pixels);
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
        const canvas: Canvas = .{ .pixels = pixels[0 .. width * 20], .stride = width, .width = width, .top = 0, .bottom = 18 };
        canvas.underline(.curly, 0, width, 15, line, 0xFFFFFF);
        for (0..width) |x| {
            var sum: usize = 0;
            for (0..18) |y| sum += pixels[y * width + x] & 0xFF;
            try std.testing.expect(sum + 8 >= line * 255);
        }
        for (pixels[width * 18 .. width * 20]) |p| try std.testing.expectEqual(0, p);
    }
}
