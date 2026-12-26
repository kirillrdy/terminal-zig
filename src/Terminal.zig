//! What the escape sequences do. Follows xterm, with kitty's keyboard protocol.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Graphics = @import("Graphics.zig");
const Parser = @import("Parser.zig");
const Screen = @import("Screen.zig");
const config = @import("config.zig");
const unicode = @import("unicode.zig");
const Cell = Screen.Cell;
const Csi = Parser.Csi;

const Terminal = @This();

gpa: Allocator,
parser: Parser,
primary: Screen,
alternate: Screen,
on_alternate: bool = false,
top: usize = 0,
bottom: usize,
tabs: std.DynamicBitSetUnmanaged,
modes: Modes = .{},
cursor_shape: CursorShape = .block,
colors: Colors = .{},
/// How far the view is scrolled back.
scrolled: usize = 0,
/// Kitty keyboard flags, per screen.
keyboard: [2]KeyboardStack = @splat(.{}),
last_printed: u21 = 0,
clusters: std.ArrayList([]const u21) = .empty,
cluster_ids: std.HashMapUnmanaged([]const u21, u16, ClusterContext, 80) = .empty,
/// How often clusters got new ids.
cluster_epoch: usize = 0,
graphics: Graphics,
/// The size of a cell in pixels.
cell: [2]usize = .{ 8, 16 },

/// What to send to the program.
reply: std.ArrayList(u8) = .empty,
title: std.ArrayList(u8) = .empty,
title_changed: bool = false,
/// What the program asked to copy.
copied: ?struct { text: []const u8, primary: bool } = null,

pub const Modes = struct {
    application_cursor: bool = false,
    reverse_screen: bool = false,
    autowrap: bool = true,
    insert: bool = false,
    newline: bool = false,
    cursor_visible: bool = true,
    mouse: Mouse = .off,
    mouse_sgr: bool = false,
    focus_events: bool = false,
    alternate_scroll: bool = true,
    bracketed_paste: bool = false,
    synchronized: bool = false,

    pub const Mouse = enum { off, press, click, drag, motion };
};

pub const CursorShape = enum { block, underline, bar };

pub const Colors = struct {
    palette: [256]u24 = defaultPalette(),
    fg: u24 = config.foreground,
    bg: u24 = config.background,
    cursor: ?u24 = null,
};

pub const KeyboardFlags = packed struct(u5) {
    disambiguate: bool = false,
    events: bool = false,
    alternates: bool = false,
    all: bool = false,
    text: bool = false,
};

const KeyboardStack = struct {
    items: [16]u5 = @splat(0),
    top: usize = 0,

    fn push(k: *KeyboardStack, flags: u5) void {
        if (k.top + 1 == k.items.len) {
            std.mem.copyForwards(u5, k.items[0 .. k.items.len - 1], k.items[1..]);
        } else k.top += 1;
        k.items[k.top] = flags;
    }

    fn pop(k: *KeyboardStack, n: usize) void {
        if (n > k.top) k.* = .{} else k.top -= n;
    }
};

const ClusterContext = struct {
    pub fn hash(_: ClusterContext, k: []const u21) u64 {
        var h: std.hash.Wyhash = .init(0);
        for (k) |cp| h.update(std.mem.asBytes(&@as(u32, cp)));
        return h.final();
    }
    pub fn eql(_: ClusterContext, a: []const u21, b: []const u21) bool {
        return std.mem.eql(u21, a, b);
    }
};

const max_cluster = 16;
const max_clusters = std.math.maxInt(u16);

fn defaultPalette() [256]u24 {
    var p: [256]u24 = undefined;
    p[0..16].* = config.palette;
    const levels = [6]u24{ 0, 95, 135, 175, 215, 255 };
    for (p[16..232], 0..) |*c, i| c.* = levels[i / 36] << 16 | levels[i / 6 % 6] << 8 | levels[i % 6];
    for (p[232..], 0..) |*c, i| c.* = @as(u24, 8 + 10 * i) * 0x010101;
    return p;
}

pub fn init(gpa: Allocator, cols: usize, rows: usize) !Terminal {
    var primary: Screen = try .init(gpa, cols, rows, config.scrollback);
    errdefer primary.deinit();
    var alternate: Screen = try .init(gpa, cols, rows, 0);
    errdefer alternate.deinit();
    var t: Terminal = .{
        .gpa = gpa,
        .parser = .{ .gpa = gpa },
        .primary = primary,
        .alternate = alternate,
        .bottom = rows - 1,
        .tabs = try .initEmpty(gpa, cols),
        .graphics = .{ .gpa = gpa },
    };
    t.resetTabs(0);
    return t;
}

pub fn deinit(t: *Terminal) void {
    t.parser.deinit();
    t.primary.deinit();
    t.alternate.deinit();
    t.tabs.deinit(t.gpa);
    t.graphics.deinit();
    for (t.clusters.items) |c| t.gpa.free(c);
    t.clusters.deinit(t.gpa);
    t.cluster_ids.deinit(t.gpa);
    t.reply.deinit(t.gpa);
    t.title.deinit(t.gpa);
    if (t.copied) |c| t.gpa.free(c.text);
}

pub fn feed(t: *Terminal, bytes: []const u8) !void {
    try t.parser.feed(t, bytes);
}

pub fn screen(t: *Terminal) *Screen {
    return if (t.on_alternate) &t.alternate else &t.primary;
}

pub fn keyboardFlags(t: *const Terminal) KeyboardFlags {
    const k = &t.keyboard[@intFromBool(t.on_alternate)];
    return @bitCast(k.items[k.top]);
}

/// A row as seen in the window.
pub fn visibleRow(t: *Terminal, y: usize) *Screen.Row {
    const s = t.screen();
    return s.rowAt(t.rowNumber(y)).?;
}

pub fn rowNumber(t: *Terminal, y: usize) usize {
    return t.screen().firstNumber() - t.scrolled + y;
}

pub fn scrollView(t: *Terminal, lines: isize) void {
    const limit = t.screen().history.len();
    t.scrolled = if (lines > 0) @min(limit, t.scrolled +| @as(usize, @intCast(lines))) else t.scrolled -| @abs(lines);
}

pub fn cluster(t: *const Terminal, id: u16) []const u21 {
    return if (id == 0) &.{} else t.clusters.items[id - 1];
}

pub fn resize(t: *Terminal, cols: usize, rows: usize) !void {
    if (cols == t.primary.cols and rows == t.primary.lines.len) return;
    const old_cols = t.tabs.bit_length;
    try t.tabs.resize(t.gpa, cols, false);
    if (cols > old_cols) t.resetTabs(old_cols);
    var marks: std.ArrayList(*usize) = .empty;
    defer marks.deinit(t.gpa);
    const cropped = (t.alternate.cursor.y + 1) -| rows;
    if (cropped > 0) t.graphics.scroll(true, 0, t.alternate.lines.len - 1, t.alternate.lines.len, -@as(isize, @intCast(cropped)), 0, 0);
    for (t.graphics.placements.items) |*p| if (!p.virtual and !p.alternate) try marks.append(t.gpa, &p.row);
    try t.primary.resize(cols, rows, marks.items);
    try t.alternate.resizeCropped(cols, rows);
    t.top = 0;
    t.bottom = rows - 1;
    t.scrolled = 0;
}

fn resetTabs(t: *Terminal, from: usize) void {
    for (from..t.tabs.bit_length) |x| t.tabs.setValue(x, x % 8 == 0);
}

// Printing

pub fn printAscii(t: *Terminal, bytes: []const u8) !void {
    const s = t.screen();
    const c = &s.cursor;
    if (t.modes.insert or c.charsets[c.charset] != .ascii) {
        for (bytes) |b| try t.print(b);
        return;
    }
    var rest = bytes;
    while (rest.len > 0) {
        if (c.pending_wrap) try t.wrap();
        const row = &s.lines[c.y];
        const n = @min(rest.len, s.cols - c.x);
        Screen.splitWide(row, c.x);
        Screen.splitWide(row, c.x + n);
        for (row.cells[c.x..][0..n], rest[0..n]) |*cell, b| cell.* = .{ .cp = b, .style = c.style };
        rest = rest[n..];
        c.x += n;
        if (c.x == s.cols) {
            c.x -= 1;
            c.pending_wrap = t.modes.autowrap;
            if (!t.modes.autowrap and rest.len > 0) rest = rest[rest.len - 1 ..];
        }
    }
    t.last_printed = bytes[bytes.len - 1];
}

pub fn print(t: *Terminal, char: u21) !void {
    const s = t.screen();
    const c = &s.cursor;
    const cp = translate(c.charsets[c.charset], char);
    const width: usize = unicode.width(cp);
    if (width == 0 or t.joinsPrevious(cp)) return t.combine(cp);
    if (width > s.cols) return;
    if (c.pending_wrap) try t.wrap();
    if (c.x + width > s.cols) {
        if (!t.modes.autowrap) return;
        Screen.clearCells(&s.lines[c.y], c.x, s.cols, .{});
        try t.wrap();
    }
    if (t.modes.insert) t.insertCells(width);
    const row = &s.lines[c.y];
    Screen.splitWide(row, c.x);
    Screen.splitWide(row, c.x + width);
    row.cells[c.x] = .{ .cp = cp, .width = if (width == 2) .wide else .narrow, .style = c.style };
    if (width == 2) row.cells[c.x + 1] = .{ .width = .tail, .style = c.style };
    t.advance(width);
    t.last_printed = cp;
}

fn advance(t: *Terminal, width: usize) void {
    const s = t.screen();
    s.cursor.x += width;
    if (s.cursor.x < s.cols) return;
    s.cursor.x = s.cols - 1;
    s.cursor.pending_wrap = t.modes.autowrap;
}

fn wrap(t: *Terminal) !void {
    const s = t.screen();
    s.lines[s.cursor.y].wrapped = true;
    s.cursor.x = 0;
    try t.lineFeed();
}

/// The cell before the cursor, if it has a character.
fn previousCell(t: *Terminal) ?*Cell {
    const s = t.screen();
    const c = s.cursor;
    if (c.x == 0 and !c.pending_wrap) return null;
    const cells = s.lines[c.y].cells;
    var x = if (c.pending_wrap) c.x else c.x - 1;
    if (cells[x].width == .tail) x -= 1;
    return if (cells[x].cp == 0) null else &cells[x];
}

/// Whether a character with a width continues an emoji sequence instead.
fn joinsPrevious(t: *Terminal, cp: u21) bool {
    if (cp < 0x2000) return false;
    const cell = t.previousCell() orelse return false;
    const marks = t.cluster(cell.cluster);
    if (unicode.isSkinTone(cp)) return unicode.isEmoji(cell.cp);
    if (unicode.isRegionalIndicator(cp)) return unicode.isRegionalIndicator(cell.cp) and marks.len == 0;
    return marks.len > 0 and marks[marks.len - 1] == 0x200D and unicode.isEmoji(cell.cp) and unicode.isEmoji(cp);
}

fn combine(t: *Terminal, cp: u21) !void {
    const cell = t.previousCell() orelse return;
    const marks = t.cluster(cell.cluster);
    if (marks.len == max_cluster) return;
    var buf: [max_cluster]u21 = undefined;
    @memcpy(buf[0..marks.len], marks);
    buf[marks.len] = cp;
    const key = buf[0 .. marks.len + 1];
    cell.cluster = t.cluster_ids.get(key) orelse blk: {
        if (t.clusters.items.len == max_clusters) try t.compactClusters();
        if (t.clusters.items.len == max_clusters) return;
        const copy = try t.gpa.dupe(u21, key);
        errdefer t.gpa.free(copy);
        try t.clusters.append(t.gpa, copy);
        errdefer _ = t.clusters.pop();
        const id: u16 = @intCast(t.clusters.items.len);
        try t.cluster_ids.put(t.gpa, copy, id);
        break :blk id;
    };
    const s = t.screen();
    if (cell.width == .narrow and !s.cursor.pending_wrap and
        (cp == 0xFE0F and unicode.isEmoji(cell.cp) or unicode.isRegionalIndicator(cp)))
    {
        const row = &s.lines[s.cursor.y];
        Screen.splitWide(row, s.cursor.x + 1);
        cell.width = .wide;
        row.cells[s.cursor.x] = .{ .width = .tail, .style = cell.style };
        t.advance(1);
    }
}

/// Forgets the clusters which are in no cell. Pictures use up many.
fn compactClusters(t: *Terminal) !void {
    const ids = try t.gpa.alloc(u16, t.clusters.items.len + 1);
    defer t.gpa.free(ids);
    @memset(ids, 0);
    const used = std.math.maxInt(u16);
    for ([_]bool{ true, false }) |marking| {
        for ([_]*Screen{ &t.primary, &t.alternate }) |s| {
            for (s.history.dropped..s.firstNumber() + s.lines.len) |number| for (s.rowAt(number).?.cells) |*c| {
                if (c.cluster == 0) continue;
                if (marking) ids[c.cluster] = used else c.cluster = ids[c.cluster];
            };
        }
        if (!marking) break;
        t.cluster_ids.clearRetainingCapacity();
        var count: u16 = 0;
        for (t.clusters.items, ids[1..]) |c, *id| {
            if (id.* == 0) {
                t.gpa.free(c);
                continue;
            }
            t.clusters.items[count] = c;
            count += 1;
            id.* = count;
            t.cluster_ids.putAssumeCapacity(c, count);
        }
        t.clusters.shrinkRetainingCapacity(count);
    }
    t.cluster_epoch += 1;
}

fn translate(charset: Screen.Charset, cp: u21) u21 {
    const graphics = "◆▒␉␌␍␊°±␤␋┘┐┌└┼⎺⎻─⎼⎽├┤┴┬│≤≥π≠£·";
    const table = comptime blk: {
        @setEvalBranchQuota(2000);
        var out: [31]u21 = undefined;
        var it = std.unicode.Utf8View.initComptime(graphics).iterator();
        for (&out) |*o| o.* = it.nextCodepoint().?;
        break :blk out;
    };
    return switch (charset) {
        .ascii => cp,
        .british => if (cp == '#') '£' else cp,
        .graphics => if (cp >= '`' and cp <= '~') table[cp - '`'] else if (cp == '_') ' ' else cp,
    };
}

// Control characters and escape sequences

pub fn control(t: *Terminal, c: u8) !void {
    const s = t.screen();
    switch (c) {
        0x08 => {
            s.cursor.x -|= 1;
            s.cursor.pending_wrap = false;
        },
        '\t' => t.tab(1),
        '\n', 0x0B, 0x0C => {
            if (t.modes.newline) s.cursor.x = 0;
            try t.lineFeed();
        },
        '\r' => {
            s.cursor.x = 0;
            s.cursor.pending_wrap = false;
        },
        0x0E => s.cursor.charset = 1,
        0x0F => s.cursor.charset = 0,
        else => {},
    }
}

fn lineFeed(t: *Terminal) !void {
    const s = t.screen();
    s.cursor.pending_wrap = false;
    if (s.cursor.y == t.bottom) {
        try t.scrollUp(1);
    } else if (s.cursor.y + 1 < s.lines.len) s.cursor.y += 1;
}

fn scrollUp(t: *Terminal, n: usize) !void {
    const s = t.screen();
    const before = s.firstNumber();
    try s.scrollUp(t.top, t.bottom, n, s.cursor.style);
    t.scrollPictures(t.top, -@as(isize, @intCast(@min(n, t.bottom + 1 - t.top))), before);
    // Keep showing the same text to someone who has scrolled back.
    if (t.scrolled > 0) t.scrolled = @min(t.scrolled + s.firstNumber() - before, s.history.len());
}

fn scrollDown(t: *Terminal, top: usize, n: usize) void {
    const s = t.screen();
    s.scrollDown(top, t.bottom, n, s.cursor.style);
    t.scrollPictures(top, @intCast(@min(n, t.bottom + 1 - top)), s.firstNumber());
}

fn scrollPictures(t: *Terminal, top: usize, distance: isize, before: usize) void {
    if (t.graphics.placements.items.len == 0) return;
    const s = t.screen();
    t.graphics.scroll(t.on_alternate, top, t.bottom, s.lines.len, distance, before, s.firstNumber());
}

fn tab(t: *Terminal, count: usize) void {
    const s = t.screen();
    for (0..count) |_| {
        if (s.cursor.x + 1 >= s.cols) break;
        s.cursor.x += 1;
        while (s.cursor.x + 1 < s.cols and !t.tabs.isSet(s.cursor.x)) s.cursor.x += 1;
    }
}

fn tabBack(t: *Terminal, count: usize) void {
    const c = &t.screen().cursor;
    c.pending_wrap = false;
    for (0..count) |_| {
        c.x -|= 1;
        while (c.x > 0 and !t.tabs.isSet(c.x)) c.x -= 1;
    }
}

pub fn escape(t: *Terminal, intermediate: u8, final: u8) !void {
    const s = t.screen();
    switch (intermediate) {
        0 => switch (final) {
            '7' => s.saved = s.cursor,
            '8' => t.restoreCursor(),
            'D' => try t.lineFeed(),
            'E' => {
                s.cursor.x = 0;
                try t.lineFeed();
            },
            'H' => t.tabs.set(s.cursor.x),
            'M' => {
                s.cursor.pending_wrap = false;
                if (s.cursor.y == t.top) t.scrollDown(t.top, 1) else s.cursor.y -|= 1;
            },
            'Z' => try t.deviceAttributes(),
            'c' => try t.reset(),
            else => {},
        },
        '(', ')' => s.cursor.charsets[intermediate - '('] = switch (final) {
            '0' => .graphics,
            'A' => .british,
            else => .ascii,
        },
        '#' => if (final == '8') {
            for (s.lines) |*l| {
                @memset(l.cells, .{ .cp = 'E' });
                l.wrapped = false;
            }
            t.moveTo(0, 0);
        },
        else => {},
    }
}

fn restoreCursor(t: *Terminal) void {
    const s = t.screen();
    s.cursor = s.saved;
}

/// Everything but the history.
fn reset(t: *Terminal) !void {
    t.on_alternate = false;
    for ([_]*Screen{ &t.primary, &t.alternate }) |s| {
        s.cursor = .{};
        s.saved = .{};
        for (s.lines) |*l| Screen.clearRow(l, .{});
    }
    t.modes = .{};
    t.top = 0;
    t.bottom = t.primary.lines.len - 1;
    t.colors = .{};
    t.cursor_shape = .block;
    t.keyboard = @splat(.{});
    t.scrolled = 0;
    t.resetTabs(0);
    t.graphics.clear();
}

pub fn csi(t: *Terminal, p: *const Csi) !void {
    if (p.intermediate != 0) return t.csiIntermediate(p);
    switch (p.private) {
        0 => {},
        '?' => return t.csiPrivate(p),
        else => return t.csiExtension(p),
    }
    const s = t.screen();
    const c = &s.cursor;
    const n: usize = p.get(0, 1);
    switch (p.final) {
        '@' => t.insertCells(n),
        'A' => t.moveVertically(-@as(isize, @intCast(n))),
        'B', 'e' => t.moveVertically(@intCast(n)),
        'C', 'a' => t.setColumn(c.x + n),
        'D' => t.setColumn(c.x -| n),
        'E' => {
            t.moveVertically(@intCast(n));
            t.setColumn(0);
        },
        'F' => {
            t.moveVertically(-@as(isize, @intCast(n)));
            t.setColumn(0);
        },
        'G', '`' => t.setColumn(n - 1),
        'H', 'f' => t.moveTo(p.get(1, 1) - 1, n - 1),
        'I' => t.tab(n),
        'J' => t.eraseDisplay(p.get(0, 0)),
        'K' => t.eraseLine(p.get(0, 0)),
        'L' => if (c.y >= t.top and c.y <= t.bottom) {
            t.scrollDown(c.y, n);
            t.setColumn(0);
        },
        'M' => if (c.y >= t.top and c.y <= t.bottom) {
            // These lines are gone, so they must not go into the history.
            const area = s.lines[c.y .. t.bottom + 1];
            const count = @min(n, area.len);
            Screen.rotate(area, count);
            for (area[area.len - count ..]) |*r| Screen.clearRow(r, c.style);
            t.scrollPictures(c.y, -@as(isize, @intCast(count)), s.firstNumber());
            t.setColumn(0);
        },
        'P' => {
            const row = &s.lines[c.y];
            const count = @min(n, s.cols - c.x);
            Screen.splitWide(row, c.x);
            Screen.splitWide(row, c.x + count);
            @memmove(row.cells[c.x .. s.cols - count], row.cells[c.x + count ..]);
            @memset(row.cells[s.cols - count ..], .blank(c.style));
            row.wrapped = false;
            c.pending_wrap = false;
        },
        'S' => try t.scrollUp(n),
        'T' => t.scrollDown(t.top, n),
        'X' => {
            Screen.clearCells(&s.lines[c.y], c.x, @min(s.cols, c.x + n), c.style);
            c.pending_wrap = false;
        },
        'Z' => t.tabBack(n),
        'b' => if (t.last_printed != 0) {
            for (0..@min(n, s.cols * s.lines.len)) |_| try t.print(t.last_printed);
        },
        'c' => if (p.get(0, 0) == 0) try t.deviceAttributes(),
        'd' => t.moveTo(c.x, n - 1),
        'g' => switch (p.get(0, 0)) {
            0 => t.tabs.unset(c.x),
            3 => t.tabs.unsetAll(),
            else => {},
        },
        'h', 'l' => for (p.params[0..p.len]) |mode| switch (mode) {
            4 => t.modes.insert = p.final == 'h',
            20 => t.modes.newline = p.final == 'h',
            else => {},
        },
        'm' => t.setStyle(p),
        'n' => switch (p.get(0, 0)) {
            5 => try t.respond("\x1b[0n", .{}),
            6 => try t.respond("\x1b[{d};{d}R", .{ c.y + 1 - if (c.origin) t.top else 0, c.x + 1 }),
            else => {},
        },
        'r' => {
            const bottom = @min(p.get(1, @intCast(s.lines.len)), s.lines.len) - 1;
            if (n - 1 >= bottom) return;
            t.top = n - 1;
            t.bottom = bottom;
            t.moveTo(0, 0);
        },
        's' => s.saved = s.cursor,
        'u' => t.restoreCursor(),
        't' => switch (p.get(0, 0)) {
            14 => try t.respond("\x1b[4;{d};{d}t", .{ s.lines.len * t.cell[1], s.cols * t.cell[0] }),
            16 => try t.respond("\x1b[6;{d};{d}t", .{ t.cell[1], t.cell[0] }),
            18 => try t.respond("\x1b[8;{d};{d}t", .{ s.lines.len, s.cols }),
            else => {},
        },
        else => {},
    }
}

fn csiIntermediate(t: *Terminal, p: *const Csi) !void {
    if (p.intermediate == ' ' and p.final == 'q') {
        t.cursor_shape = switch (p.get(0, 0)) {
            3, 4 => .underline,
            5, 6 => .bar,
            else => .block,
        };
    } else if (p.intermediate == '!' and p.final == 'p') {
        const c = &t.screen().cursor;
        c.* = .{ .x = c.x, .y = c.y };
        t.modes = .{ .mouse = t.modes.mouse, .mouse_sgr = t.modes.mouse_sgr };
        t.top = 0;
        t.bottom = t.primary.lines.len - 1;
    } else if (p.intermediate == '$' and p.final == 'p' and p.private == '?') {
        const mode = p.get(0, 0);
        const state: u8 = if (t.getMode(mode)) |on| (if (on) 1 else 2) else 0;
        try t.respond("\x1b[?{d};{d}$y", .{ mode, state });
    }
}

fn csiPrivate(t: *Terminal, p: *const Csi) !void {
    switch (p.final) {
        'h', 'l' => for (p.params[0..p.len]) |mode| t.setMode(mode, p.final == 'h'),
        'J' => t.eraseDisplay(p.get(0, 0)),
        'K' => t.eraseLine(p.get(0, 0)),
        'u' => try t.respond("\x1b[?{d}u", .{@as(u5, @bitCast(t.keyboardFlags()))}),
        'n' => if (p.get(0, 0) == 6) {
            const c = t.screen().cursor;
            try t.respond("\x1b[?{d};{d}R", .{ c.y + 1, c.x + 1 });
        },
        else => {},
    }
}

fn csiExtension(t: *Terminal, p: *const Csi) !void {
    const k = &t.keyboard[@intFromBool(t.on_alternate)];
    switch (p.final) {
        'u' => switch (p.private) {
            '>' => k.push(@truncate(p.get(0, 0))),
            '<' => k.pop(p.get(0, 1)),
            '=' => {
                const flags: u5 = @truncate(p.get(0, 0));
                switch (p.get(1, 1)) {
                    1 => k.items[k.top] = flags,
                    2 => k.items[k.top] |= flags,
                    3 => k.items[k.top] &= ~flags,
                    else => {},
                }
            },
            else => {},
        },
        'c' => if (p.private == '>') try t.respond("\x1b[>1;10;0c", .{}),
        'q' => if (p.private == '>') try t.respond("\x1bP>|terminal-zig 0.1.0\x1b\\", .{}),
        else => {},
    }
}

fn deviceAttributes(t: *Terminal) !void {
    try t.respond("\x1b[?62;22;52c", .{});
}

pub fn respond(t: *Terminal, comptime format: []const u8, args: anytype) !void {
    try t.reply.print(t.gpa, format, args);
}

fn modeField(t: *Terminal, mode: u16) ?*bool {
    return switch (mode) {
        1 => &t.modes.application_cursor,
        5 => &t.modes.reverse_screen,
        6 => &t.screen().cursor.origin,
        7 => &t.modes.autowrap,
        25 => &t.modes.cursor_visible,
        1004 => &t.modes.focus_events,
        1006 => &t.modes.mouse_sgr,
        1007 => &t.modes.alternate_scroll,
        2004 => &t.modes.bracketed_paste,
        2026 => &t.modes.synchronized,
        else => null,
    };
}

fn mouseMode(mode: u16) ?Modes.Mouse {
    return switch (mode) {
        9 => .press,
        1000 => .click,
        1002 => .drag,
        1003 => .motion,
        else => null,
    };
}

fn getMode(t: *Terminal, mode: u16) ?bool {
    if (t.modeField(mode)) |field| return field.*;
    if (mouseMode(mode)) |m| return t.modes.mouse == m;
    return switch (mode) {
        47, 1047, 1049 => t.on_alternate,
        else => null,
    };
}

fn setMode(t: *Terminal, mode: u16, on: bool) void {
    if (t.modeField(mode)) |field| field.* = on;
    if (mouseMode(mode)) |m| t.modes.mouse = if (on) m else .off;
    switch (mode) {
        6 => t.moveTo(0, 0),
        7 => if (!on) {
            t.screen().cursor.pending_wrap = false;
        },
        47, 1047 => t.setAlternate(on),
        1048 => if (on) t.escapeSave() else t.restoreCursor(),
        1049 => {
            if (on == t.on_alternate) return;
            if (on) t.escapeSave();
            t.setAlternate(on);
            if (on) {
                for (t.alternate.lines) |*l| Screen.clearRow(l, t.alternate.cursor.style);
                t.graphics.removeRows(true, 0, t.alternate.lines.len);
            }
            if (!on) t.restoreCursor();
        },
        else => {},
    }
}

fn escapeSave(t: *Terminal) void {
    const s = t.screen();
    s.saved = s.cursor;
}

fn setAlternate(t: *Terminal, on: bool) void {
    if (on == t.on_alternate) return;
    const cursor = t.screen().cursor;
    t.on_alternate = on;
    t.screen().cursor = cursor;
    t.scrolled = 0;
}

fn setColumn(t: *Terminal, x: usize) void {
    const s = t.screen();
    s.cursor.x = @min(x, s.cols - 1);
    s.cursor.pending_wrap = false;
}

fn moveTo(t: *Terminal, x: usize, y: usize) void {
    const c = &t.screen().cursor;
    c.y = if (c.origin) @min(t.top + y, t.bottom) else @min(y, t.primary.lines.len - 1);
    t.setColumn(x);
}

/// Stops at the margins, unless it starts outside of them.
fn moveVertically(t: *Terminal, distance: isize) void {
    const c = &t.screen().cursor;
    if (distance < 0) {
        c.y = @max(c.y -| @abs(distance), if (c.y >= t.top) t.top else 0);
    } else {
        c.y = @min(c.y + @abs(distance), if (c.y <= t.bottom) t.bottom else t.primary.lines.len - 1);
    }
    c.pending_wrap = false;
}

fn insertCells(t: *Terminal, n: usize) void {
    const s = t.screen();
    const c = &s.cursor;
    const row = &s.lines[c.y];
    const count = @min(n, s.cols - c.x);
    Screen.splitWide(row, c.x);
    Screen.splitWide(row, s.cols - count);
    @memmove(row.cells[c.x + count ..], row.cells[c.x .. s.cols - count]);
    @memset(row.cells[c.x..][0..count], .blank(c.style));
    row.wrapped = false;
    c.pending_wrap = false;
}

fn eraseDisplay(t: *Terminal, what: u16) void {
    const s = t.screen();
    const c = &s.cursor;
    switch (what) {
        0 => {
            Screen.clearCells(&s.lines[c.y], c.x, s.cols, c.style);
            for (s.lines[c.y + 1 ..]) |*l| Screen.clearRow(l, c.style);
        },
        1 => {
            for (s.lines[0..c.y]) |*l| Screen.clearRow(l, c.style);
            Screen.clearCells(&s.lines[c.y], 0, c.x + 1, c.style);
        },
        2 => {
            for (s.lines) |*l| Screen.clearRow(l, c.style);
            t.graphics.removeRows(t.on_alternate, s.firstNumber(), s.firstNumber() + s.lines.len);
        },
        3 => {
            s.history.clear(s.gpa);
            t.graphics.forgetBefore(t.on_alternate, s.firstNumber());
            t.scrolled = 0;
        },
        else => {},
    }
    if (what < 3) c.pending_wrap = false;
}

fn eraseLine(t: *Terminal, what: u16) void {
    const s = t.screen();
    const c = &s.cursor;
    const start, const end = switch (what) {
        0 => .{ c.x, s.cols },
        1 => .{ 0, c.x + 1 },
        2 => .{ 0, s.cols },
        else => return,
    };
    Screen.clearCells(&s.lines[c.y], start, end, c.style);
    c.pending_wrap = false;
}

fn setStyle(t: *Terminal, p: *const Csi) void {
    const style = &t.screen().cursor.style;
    if (p.len == 0) style.* = .{};
    var i: usize = 0;
    while (i < p.len) {
        const code = p.params[i];
        i += 1;
        const first_sub = i;
        while (p.isColon(i)) i += 1;
        const subs = p.params[first_sub..i];
        switch (code) {
            0 => style.* = .{},
            1 => style.bold = true,
            2 => style.dim = true,
            3 => style.italic = true,
            4 => style.underline = if (subs.len == 0) .single else if (subs[0] <= 5) @fromBackingInt(@intCast(subs[0])) else .single,
            5, 6 => style.blink = true,
            7 => style.inverse = true,
            8 => style.hidden = true,
            9 => style.strike = true,
            21 => style.underline = .double,
            22 => {
                style.bold = false;
                style.dim = false;
            },
            23 => style.italic = false,
            24 => style.underline = .none,
            25 => style.blink = false,
            27 => style.inverse = false,
            28 => style.hidden = false,
            29 => style.strike = false,
            30...37 => style.fg = .{ .kind = .palette, .value = code - 30 },
            40...47 => style.bg = .{ .kind = .palette, .value = code - 40 },
            90...97 => style.fg = .{ .kind = .palette, .value = code - 90 + 8 },
            100...107 => style.bg = .{ .kind = .palette, .value = code - 100 + 8 },
            38, 48, 58 => {
                const color = if (subs.len > 0) colonColor(subs) else blk: {
                    const rest = p.params[i..p.len];
                    if (rest.len >= 2 and rest[0] == 5) {
                        i += 2;
                        break :blk indexed(rest[1]);
                    }
                    if (rest.len >= 4 and rest[0] == 2) {
                        i += 4;
                        break :blk rgb(rest[1..4]);
                    }
                    i = p.len;
                    break :blk null;
                };
                if (color) |v| switch (code) {
                    38 => style.fg = v,
                    48 => style.bg = v,
                    else => style.underline_color = v,
                };
            },
            39 => style.fg = .{},
            49 => style.bg = .{},
            53 => style.overline = true,
            55 => style.overline = false,
            59 => style.underline_color = .{},
            else => {},
        }
    }
}

fn colonColor(subs: []const u16) ?Screen.Color {
    if (subs[0] == 5 and subs.len >= 2) return indexed(subs[1]);
    // 2:r:g:b, or with a colour space before the red.
    if (subs[0] == 2 and subs.len == 4) return rgb(subs[1..4]);
    if (subs[0] == 2 and subs.len >= 5) return rgb(subs[2..5]);
    return null;
}

fn indexed(i: u16) Screen.Color {
    return .{ .kind = .palette, .value = @min(i, 255) };
}

fn rgb(v: []const u16) Screen.Color {
    var value: u24 = 0;
    for (v[0..3]) |x| value = value << 8 | @as(u24, @min(x, 255));
    return .{ .kind = .rgb, .value = value };
}

// Strings

pub fn dcs(t: *Terminal, data: []const u8) !void {
    if (!std.mem.startsWith(u8, data, "$q")) return;
    const wanted = data[2..];
    if (std.mem.eql(u8, wanted, "r")) {
        try t.respond("\x1bP1$r{d};{d}r\x1b\\", .{ t.top + 1, t.bottom + 1 });
    } else if (std.mem.eql(u8, wanted, " q")) {
        const shape: u8 = switch (t.cursor_shape) {
            .block => 2,
            .underline => 4,
            .bar => 6,
        };
        try t.respond("\x1bP1$r{d} q\x1b\\", .{shape});
    } else try t.respond("\x1bP0$r\x1b\\", .{});
}

pub fn apc(t: *Terminal, data: []const u8) !void {
    if (data.len == 0 or data[0] != 'G') return;
    const split = std.mem.findScalar(u8, data, ';') orelse data.len;
    var c = Graphics.Command.parse(data[1..split]) catch return;
    const g = &t.graphics;
    // The other pieces of a picture come without an action.
    if (c.action != 0) g.stopLoading();
    if (g.loading) |l| {
        c.id = l.command.id;
        c.number = l.command.number;
        c.placement = l.command.placement;
        c.quiet = @max(c.quiet, l.command.quiet);
    }
    const outcome = t.runGraphics(&c, data[@min(split + 1, data.len)..]);
    const complete = outcome catch |err| blk: {
        g.stopLoading();
        if (err == error.OutOfMemory) return error.OutOfMemory;
        break :blk true;
    };
    if (!complete or c.id == 0 and c.number == 0) return;
    if (c.quiet >= 2 or c.quiet == 1 and !std.meta.isError(outcome)) return;
    try t.respond("\x1b_G", .{});
    if (c.id != 0) try t.respond("i={d}", .{c.id});
    if (c.number != 0) try t.respond("{s}I={d}", .{ if (c.id != 0) "," else "", c.number });
    if (c.placement != 0) try t.respond(",p={d}", .{c.placement});
    const text = if (outcome) |_| "OK" else |err| Graphics.message(err);
    try t.respond(";{s}\x1b\\", .{text});
}

/// Returns whether there is something to answer.
fn runGraphics(t: *Terminal, c: *Graphics.Command, payload: []const u8) Graphics.Error!bool {
    const g = &t.graphics;
    const s = t.screen();
    switch (c.action) {
        0, 't', 'T', 'q' => {
            const start = try g.receive(c.*, payload) orelse return false;
            const picture = try g.load(start);
            g.stopLoading();
            if (start.action == 'q') {
                t.gpa.free(picture.pixels);
                return true;
            }
            const id = try g.add(start, picture);
            // Pictures with a number get to know their id.
            if (c.number != 0) c.id = id;
            if (start.action == 'T') try t.place(start, id);
            return true;
        },
        'p' => {
            const id = g.find(c.*) orelse return error.NotFound;
            c.id = id;
            try t.place(c.*, id);
            return true;
        },
        'd' => {
            g.delete(c.*, t.on_alternate, s.firstNumber(), s.lines.len, .{ s.cursor.x, s.cursor.y });
            return false;
        },
        else => return error.Unsupported,
    }
}

fn place(t: *Terminal, c: Graphics.Command, id: u32) Graphics.Error!void {
    const s = t.screen();
    t.graphics.forgetBefore(t.on_alternate, s.history.dropped);
    const cols, const rows = try t.graphics.place(c, id, t.cell, .{
        .alternate = t.on_alternate,
        .col = s.cursor.x,
        .row = s.firstNumber() + s.cursor.y,
    });
    if (c.virtual or c.keep_cursor) return;
    for (1..rows) |_| try t.lineFeed();
    t.setColumn(s.cursor.x + cols);
}

pub fn osc(t: *Terminal, data: []const u8) !void {
    const split = std.mem.findScalar(u8, data, ';') orelse data.len;
    const code = std.fmt.parseInt(u16, data[0..split], 10) catch return;
    const rest = data[@min(split + 1, data.len)..];
    switch (code) {
        0, 2 => {
            t.title.clearRetainingCapacity();
            try t.title.appendSlice(t.gpa, rest);
            t.title_changed = true;
        },
        4 => {
            var it = std.mem.splitScalar(u8, rest, ';');
            while (it.next()) |index| {
                const i = std.fmt.parseInt(u8, index, 10) catch return;
                const spec = it.next() orelse return;
                if (std.mem.eql(u8, spec, "?")) {
                    try t.respondColor("4;{d}", .{i}, t.colors.palette[i]);
                } else t.colors.palette[i] = parseColor(spec) orelse continue;
            }
        },
        10, 11, 12 => {
            var it = std.mem.splitScalar(u8, rest, ';');
            var which = code;
            while (it.next()) |spec| : (which += 1) {
                const query = std.mem.eql(u8, spec, "?");
                const color = parseColor(spec);
                switch (which) {
                    10 => if (color) |c| {
                        t.colors.fg = c;
                    } else if (query) try t.respondColor("10", .{}, t.colors.fg),
                    11 => if (color) |c| {
                        t.colors.bg = c;
                    } else if (query) try t.respondColor("11", .{}, t.colors.bg),
                    12 => if (color) |c| {
                        t.colors.cursor = c;
                    } else if (query) try t.respondColor("12", .{}, t.colors.cursor orelse t.colors.fg),
                    else => return,
                }
            }
        },
        52 => {
            const at = std.mem.findScalar(u8, rest, ';') orelse return;
            // Programs may not read the clipboard, because they could be remote.
            const encoded = rest[at + 1 ..];
            const decoder = std.base64.standard.Decoder;
            const size = decoder.calcSizeForSlice(encoded) catch return;
            const text = try t.gpa.alloc(u8, size);
            decoder.decode(text, encoded) catch return t.gpa.free(text);
            if (t.copied) |old| t.gpa.free(old.text);
            t.copied = .{ .text = text, .primary = std.mem.startsWith(u8, rest, "p") };
        },
        104 => {
            const defaults: Colors = .{};
            if (rest.len == 0) t.colors.palette = defaults.palette;
            var it = std.mem.splitScalar(u8, rest, ';');
            while (it.next()) |index| {
                const i = std.fmt.parseInt(u8, index, 10) catch return;
                t.colors.palette[i] = defaults.palette[i];
            }
        },
        110 => t.colors.fg = config.foreground,
        111 => t.colors.bg = config.background,
        112 => t.colors.cursor = null,
        else => {},
    }
}

fn respondColor(t: *Terminal, comptime prefix: []const u8, args: anytype, color: u24) !void {
    try t.respond("\x1b]" ++ prefix ++ ";", args);
    const r = color >> 16;
    const g = color >> 8 & 0xFF;
    const b = color & 0xFF;
    try t.respond("rgb:{x:0>2}{x:0>2}/{x:0>2}{x:0>2}/{x:0>2}{x:0>2}\x1b\\", .{ r, r, g, g, b, b });
}

/// `#rrggbb` or `rgb:r/g/b` with 1 to 4 digits each.
fn parseColor(spec: []const u8) ?u24 {
    if (spec.len == 7 and spec[0] == '#') return std.fmt.parseInt(u24, spec[1..], 16) catch null;
    if (!std.mem.startsWith(u8, spec, "rgb:")) return null;
    var it = std.mem.splitScalar(u8, spec[4..], '/');
    var color: u24 = 0;
    for (0..3) |_| {
        const digits = it.next() orelse return null;
        if (digits.len == 0 or digits.len > 4) return null;
        const value = std.fmt.parseInt(u32, digits, 16) catch return null;
        const max = (@as(u32, 1) << @intCast(digits.len * 4)) - 1;
        color = color << 8 | @as(u24, @intCast(value * 255 / max));
    }
    return if (it.next() == null) color else null;
}

// Tests

const testing = std.testing;

fn expectScreen(input: []const u8, cols: usize, rows: usize, expected: []const u8) !void {
    var t: Terminal = try .init(testing.allocator, cols, rows);
    defer t.deinit();
    try t.feed(input);
    try expectText(&t, expected);
}

/// `|` marks the cursor.
fn expectText(t: *Terminal, expected: []const u8) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const s = t.screen();
    for (0..s.lines.len) |y| {
        if (y > 0) try out.append(testing.allocator, '\n');
        const start = out.items.len;
        var used = start;
        for (t.visibleRow(y).cells, 0..) |cell, x| {
            if (x == s.cursor.x and y == s.cursor.y) {
                try out.append(testing.allocator, '|');
                used = out.items.len;
            }
            if (cell.width == .tail) continue;
            var buf: [4]u8 = undefined;
            const n = try std.unicode.utf8Encode(if (cell.cp == 0) ' ' else cell.cp, &buf);
            try out.appendSlice(testing.allocator, buf[0..n]);
            for (t.cluster(cell.cluster)) |mark| {
                const m = try std.unicode.utf8Encode(mark, &buf);
                try out.appendSlice(testing.allocator, buf[0..m]);
            }
            if (cell.cp != 0) used = out.items.len;
        }
        out.shrinkRetainingCapacity(used);
    }
    try testing.expectEqualStrings(expected, out.items);
}

test "printing and wrapping" {
    try expectScreen("hello", 5, 2, "hell|o\n");
    try expectScreen("hello!", 5, 2, "hello\n!|");
    try expectScreen("a\r\nb\r\nc", 5, 2, "b\nc|");
    try expectScreen("abc漢", 4, 2, "abc\n漢|");
    try expectScreen("漢\x1b[2Gx", 4, 1, " x|");
    try expectScreen("漢\x1b[1Gx", 4, 1, "x|");
    try expectScreen("\x1b[?7labcdef", 4, 2, "abc|f\n");
    try expectScreen("e\u{301}x", 4, 1, "e\u{301}x|");
    try expectScreen("\u{2764}\u{FE0F}x", 4, 1, "\u{2764}\u{FE0F}x|");
    try expectScreen("👩\u{200D}🚀x", 6, 1, "👩\u{200D}🚀x|");
}

test "cursor movement and erasing" {
    try expectScreen("\x1b[2;3Hx\x1b[Ay", 5, 2, "   y|\n  x");
    try expectScreen("abcde\x1b[3G\x1b[K", 5, 1, "ab|");
    try expectScreen("abcde\x1b[3G\x1b[1K", 5, 1, "  | de");
    try expectScreen("abcde\x1b[2G\x1b[2P", 5, 1, "a|de");
    try expectScreen("abcde\x1b[2G\x1b[2@", 5, 1, "a|  bc");
    try expectScreen("a\tb", 12, 1, "a       b|");
    try expectScreen("a\nb\x1b[H\x1b[J", 5, 2, "|\n");
    try expectScreen("ab\x1b[3b", 8, 1, "abbbb|");
}

test "scroll regions" {
    try expectScreen("1\r\n2\r\n3\r\n4\x1b[2;3r\x1b[3H\n", 3, 4, "1\n3\n|\n4");
    try expectScreen("1\r\n2\r\n3\x1b[1H\x1bM", 3, 3, "|\n1\n2");
    try expectScreen("1\r\n2\r\n3\x1b[2H\x1b[L", 3, 3, "1\n|\n2");
    try expectScreen("1\r\n2\r\n3\x1b[1H\x1b[M", 3, 3, "|2\n3\n");
}

test "alternate screen" {
    try expectScreen("ab\x1b[?1049hxyz\x1b[?1049l", 5, 1, "ab|");
    try expectScreen("ab\x1b[?1049hx", 5, 1, "  x|");
}

test "line drawing characters" {
    try expectScreen("\x1b(0lqk\x1b(Bq", 5, 1, "┌─┐q|");
}

test "styles" {
    var t: Terminal = try .init(testing.allocator, 5, 1);
    defer t.deinit();
    try t.feed("\x1b[1;38;2;1;2;3;48:5:7;4:3mx");
    const style = t.primary.lines[0].cells[0].style;
    try testing.expectEqual(Screen.Style{
        .bold = true,
        .fg = .{ .kind = .rgb, .value = 0x010203 },
        .bg = .{ .kind = .palette, .value = 7 },
        .underline = .curly,
    }, style);
    try t.feed("\x1b[38:2::4:5:6;22m");
    try testing.expectEqual(0x040506, t.primary.cursor.style.fg.value);
    try testing.expect(!t.primary.cursor.style.bold);
}

test "replies" {
    var t: Terminal = try .init(testing.allocator, 10, 5);
    defer t.deinit();
    try t.feed("\x1b[2;3H\x1b[6n\x1b[?2026$p\x1b[>5u\x1b[?u\x1b[<u\x1b[?u\x1b]11;?\x07");
    try testing.expectEqualStrings("\x1b[2;3R\x1b[?2026;2$y\x1b[?5u\x1b[?0u\x1b]11;rgb:2828/2c2c/3434\x1b\\", t.reply.items);
    try t.feed("\x1b]52;c;aGk=\x07\x1b]0;title\x07");
    try testing.expectEqualStrings("hi", t.copied.?.text);
    try testing.expectEqualStrings("title", t.title.items);
}

test "resizing wraps again" {
    var t: Terminal = try .init(testing.allocator, 6, 3);
    defer t.deinit();
    try t.feed("abcdefgh\r\n漢字\r\n$ ");
    try t.resize(4, 3);
    try expectText(&t, "efgh\n漢字\n$ |");
    try t.resize(3, 4);
    try expectText(&t, "gh\n漢\n字\n$ |");
    try t.resize(10, 4);
    try expectText(&t, "abcdefgh\n漢字\n$ |\n");
}

test "resizing does not bring back what was cleared" {
    var t: Terminal = try .init(testing.allocator, 6, 2);
    defer t.deinit();
    try t.feed("1\r\n2\r\n3\r\n4\x1b[H\x1b[2J$");
    try t.resize(6, 4);
    try expectText(&t, "$|\n\n\n");
}

test "pictures" {
    var t: Terminal = try .init(testing.allocator, 10, 4);
    defer t.deinit();
    t.cell = .{ 1, 2 };
    // Asked before device attributes, to tell whether there is support.
    try t.feed("\x1b_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\\x1b[16t\x1b[14t");
    try testing.expectEqualStrings("\x1b_Gi=31;OK\x1b\\\x1b[6;2;1t\x1b[4;8;10t", t.reply.items);
    try testing.expectEqual(0, t.graphics.images.count());

    // Three by four pixels, in pieces.
    t.reply.clearRetainingCapacity();
    try t.feed("a\x1b_Ga=T,f=24,s=3,v=4,i=5,p=2,m=1;" ++ "/wAA/wAA/wAA/wAA/wAA/wAA" ++ "\x1b\\\x1b_Gm=0;" ++ "AP8AAP8AAP8AAP8AAP8AAP8A" ++ "\x1b\\b");
    try testing.expectEqualStrings("\x1b_Gi=5,p=2;OK\x1b\\", t.reply.items);
    try expectText(&t, "a\n    b|\n\n");
    const p = &t.graphics.placements.items[0];
    try testing.expectEqual([2]usize{ 1, 0 }, .{ p.col, p.row });
    try testing.expectEqual(2, p.rows);
    const scaled = (try t.graphics.scaledTo(p, 3, 4)).?;
    try testing.expectEqual([4]u8{ 255, 0, 0, 255 }, scaled.pixels[5]);
    try testing.expectEqual([4]u8{ 0, 255, 0, 255 }, scaled.pixels[6]);

    // It keeps its number in the history, and moves with the text.
    try t.feed("\r\n\n\n\n");
    try testing.expect(p.covers(false, 0) and t.primary.firstNumber() == 2);
    try t.resize(5, 4);
    try testing.expectEqual(0, t.graphics.placements.items[0].row);
    try t.feed("\x1b[3J");
    try testing.expectEqual(0, t.graphics.placements.items.len);
    try testing.expectEqual(1, t.graphics.images.count());

    // Scrolling in the alternate screen cuts them off.
    try t.feed("\x1b[?1049h\x1b[H\x1b_Ga=p,i=5,q=1,C=1\x1b\\\x1b[S");
    try testing.expectEqual(1, t.graphics.placements.items[0].skipped);
    try testing.expect(t.graphics.placements.items[0].covers(true, 0) and !t.graphics.placements.items[0].covers(true, 1));
    try t.feed("\x1b[S");
    try testing.expectEqual(0, t.graphics.placements.items.len);

    t.reply.clearRetainingCapacity();
    try t.feed("\x1b_Ga=d,d=I,i=5\x1b\\\x1b_Ga=p,i=5\x1b\\\x1b_Ga=p,i=5,q=2\x1b\\");
    try testing.expectEqual(0, t.graphics.images.count());
    try testing.expectEqualStrings("\x1b_Gi=5;ENOENT:no such image\x1b\\", t.reply.items);
    // Zlib, by number, which is answered with an id.
    t.reply.clearRetainingCapacity();
    try t.feed("\x1b_Ga=t,I=9,f=24,o=z,s=1,v=1;eJxjYGAAAAADAAE=\x1b\\");
    try testing.expectEqualStrings("\x1b_Gi=2147483648,I=9;OK\x1b\\", t.reply.items);
}

test "clusters do not run out" {
    var t: Terminal = try .init(testing.allocator, 4, 2);
    defer t.deinit();
    const Marks = struct {
        fn at(n: usize) u21 {
            return @intCast(0xFE00 + n % 16);
        }
    };
    for (0..70_000) |i| {
        try t.feed("\ra");
        for ([_]usize{ i >> 16, i >> 12, i >> 8, i >> 4, i }) |n| try t.print(Marks.at(n));
    }
    const marks = t.cluster(t.primary.lines[0].cells[0].cluster);
    try testing.expectEqual(5, marks.len);
    try testing.expectEqual(Marks.at(69_999), marks[4]);
    try testing.expect(t.cluster_epoch > 0);
}

test "random input" {
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    const pieces = [_][]const u8{ "\x1b[", "\x1b]", "\x1b", ";", ":", "?", "9", "38", "漢", "e\u{301}", "🚀", "\u{FE0F}", "\n", "\t", "\x1b[?1049h", "\x1b[?1049l", "\x1b[?6h", "\x1b[2;4r", "\x1b[99999", "text text", "\x1b[?7l", "\x1b[4h", "\u{200D}", "🇦", "\x1b_Ga=T,s=1,v=2,f=24,c=2,r=3;AAAAAAAA\x1b\\", "\x1b_Ga=T,s=2,v=1,f=24,i=1,U=1;AAAAAAAA\x1b\\", "\x1b_Ga=d,d=C\x1b\\", "\x1b[M", "\x1b[L", "\x1bM", "\x1b[H" };
    for (0..200) |_| {
        var t: Terminal = try .init(testing.allocator, random.intRangeAtMost(usize, 1, 12), random.intRangeAtMost(usize, 1, 6));
        defer t.deinit();
        for (0..600) |_| {
            if (random.uintLessThan(u8, 40) == 0) {
                try t.resize(random.intRangeAtMost(usize, 1, 12), random.intRangeAtMost(usize, 1, 6));
            } else if (random.boolean()) {
                try t.feed(pieces[random.uintLessThan(usize, pieces.len)]);
            } else {
                try t.feed(&.{random.intRangeAtMost(u8, 0x20, 0x7E)});
            }
            for (0..t.screen().lines.len) |y| _ = t.visibleRow(y);
            for (t.graphics.placements.items) |p| {
                if (p.virtual) continue;
                try testing.expect(p.rows > 0 and p.rows + p.skipped <= 3);
                const s = if (p.alternate) &t.alternate else &t.primary;
                try testing.expect(p.row < s.firstNumber() + @max(s.lines.len, 6 + 3));
            }
        }
    }
}
