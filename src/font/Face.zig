//! Reads TrueType and OpenType fonts.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Cff = @import("Cff.zig");
const Rasterizer = @import("Rasterizer.zig");

const Face = @This();

glyf: Table,
loca: Table,
cff: ?Cff,
/// Locations and data of coloured bitmaps.
cblc: Table,
cbdt: Table,
/// The same in fonts of macOS.
sbix: Table,
hmtx: Table,
cmap: Table,
long_loca: bool,
glyph_count: usize,
h_metric_count: usize,
units_per_em: f32,
ascent: f32,
descent: f32,
line_gap: f32,
x_height: f32,
underline_position: f32,
underline_thickness: f32,

/// Bytes which read as 0 past their end, so that damaged fonts do no harm.
pub const Table = struct {
    bytes: []const u8 = "",

    pub fn u8At(t: Table, at: usize) u8 {
        return if (at < t.bytes.len) t.bytes[at] else 0;
    }
    pub fn u16At(t: Table, at: usize) u16 {
        return if (at + 2 <= t.bytes.len) std.mem.readInt(u16, t.bytes[at..][0..2], .big) else 0;
    }
    pub fn i16At(t: Table, at: usize) i16 {
        return @bitCast(t.u16At(at));
    }
    pub fn u32At(t: Table, at: usize) u32 {
        return if (at + 4 <= t.bytes.len) std.mem.readInt(u32, t.bytes[at..][0..4], .big) else 0;
    }
    pub fn f2dot14At(t: Table, at: usize) f32 {
        return @as(f32, @floatFromInt(t.i16At(at))) / 16384;
    }
    fn fixedAt(t: Table, at: usize) f32 {
        return @as(f32, @floatFromInt(@as(i32, @bitCast(t.u32At(at))))) / 65536;
    }
    fn unitsAt(t: Table, at: usize) f32 {
        return @floatFromInt(t.i16At(at));
    }
    pub fn from(t: Table, at: usize) Table {
        return .{ .bytes = t.bytes[@min(at, t.bytes.len)..] };
    }
    pub fn slice(t: Table, at: usize, len: usize) Table {
        const rest = t.from(at).bytes;
        return .{ .bytes = rest[0..@min(len, rest.len)] };
    }
};

/// The tables of one font in a file, which may be a collection.
pub const Directory = struct {
    file: Table,
    records: Table,

    pub fn init(file: Table, member: usize) ?Directory {
        const records = if (file.u32At(0) != 0x74746366)
            file
        else if (member < file.u32At(8))
            file.from(file.u32At(12 + member * 4))
        else
            return null;
        return switch (records.u32At(0)) {
            0x00010000, 0x74727565, 0x4F54544F => .{ .file = file, .records = records },
            else => null,
        };
    }

    pub fn find(d: Directory, tag: *const [4]u8) ?Table {
        for (0..d.records.u16At(4)) |i| {
            const record = d.records.slice(12 + i * 16, 16);
            if (record.bytes.len < 16) return null;
            if (std.mem.eql(u8, record.bytes[0..4], tag)) return d.file.slice(record.u32At(8), record.u32At(12));
        }
        return null;
    }
};

pub fn init(file: []const u8, member: usize, weight: f32) error{UnsupportedFont}!Face {
    const d = Directory.init(.{ .bytes = file }, member) orelse return error.UnsupportedFont;
    const head = d.find("head") orelse return error.UnsupportedFont;
    const hhea = d.find("hhea") orelse return error.UnsupportedFont;
    const maxp = d.find("maxp") orelse return error.UnsupportedFont;
    const os2 = d.find("OS/2") orelse Table{};
    const post = d.find("post") orelse Table{};
    const cff: ?Cff = if (d.find("CFF ") orelse d.find("CFF2")) |t| .init(t, coordinates(d, weight)) else null;
    const upem = head.unitsAt(18);
    if (upem <= 0) return error.UnsupportedFont;
    const f: Face = .{
        .glyf = d.find("glyf") orelse .{},
        .loca = d.find("loca") orelse .{},
        .cff = cff,
        .cblc = d.find("CBLC") orelse .{},
        .cbdt = d.find("CBDT") orelse .{},
        .sbix = d.find("sbix") orelse .{},
        .hmtx = d.find("hmtx") orelse return error.UnsupportedFont,
        .cmap = chooseCmap(d.find("cmap") orelse return error.UnsupportedFont) orelse return error.UnsupportedFont,
        .long_loca = head.u16At(50) != 0,
        .glyph_count = maxp.u16At(4),
        .h_metric_count = @max(1, hhea.u16At(34)),
        .units_per_em = upem,
        .ascent = hhea.unitsAt(4),
        .descent = -hhea.unitsAt(6),
        .line_gap = @max(0, hhea.unitsAt(8)),
        .x_height = if (os2.u16At(0) >= 2) os2.unitsAt(86) else 0,
        .underline_position = -post.unitsAt(8),
        .underline_thickness = post.unitsAt(10),
    };
    if (f.cff == null and f.glyf.bytes.len == 0 and f.cblc.bytes.len == 0 and f.sbix.bytes.len == 0) return error.UnsupportedFont;
    return f;
}

/// Where a weight lies on the axes of a variable font.
fn coordinates(d: Directory, weight: f32) Cff.Coordinates {
    var out: Cff.Coordinates = @splat(0);
    const fvar = d.find("fvar") orelse return out;
    var mapping = (d.find("avar") orelse Table{}).from(8);
    for (0..@min(fvar.u16At(8), out.len)) |i| {
        const axis = fvar.from(@as(usize, fvar.u16At(4)) + i * fvar.u16At(10));
        const pairs = mapping.u16At(0);
        defer mapping = mapping.from(2 + @as(usize, pairs) * 4);
        if (axis.u32At(0) != 0x77676874) continue; // wght
        const least = axis.fixedAt(4);
        const default = axis.fixedAt(8);
        const most = axis.fixedAt(12);
        var v: f32 = if (weight < default and least < default)
            (@max(weight, least) - default) / (default - least)
        else if (weight > default and most > default)
            (@min(weight, most) - default) / (most - default)
        else
            0;
        for (1..@max(1, pairs)) |k| {
            const from = mapping.f2dot14At(2 + (k - 1) * 4);
            const to = mapping.f2dot14At(2 + k * 4);
            if (v < from or v > to or to <= from) continue;
            const a = mapping.f2dot14At(4 + (k - 1) * 4);
            v = a + (mapping.f2dot14At(4 + k * 4) - a) * (v - from) / (to - from);
            break;
        }
        out[i] = v;
    }
    return out;
}

fn chooseCmap(cmap: Table) ?Table {
    var best: ?Table = null;
    for (0..cmap.u16At(2)) |i| {
        const record = cmap.from(4 + i * 8);
        const platform = record.u16At(0);
        const encoding = record.u16At(2);
        if (platform != 0 and !(platform == 3 and (encoding == 1 or encoding == 10))) continue;
        const sub = cmap.from(record.u32At(4));
        switch (sub.u16At(0)) {
            12 => return sub,
            4 => best = sub,
            else => {},
        }
    }
    return best;
}

/// 0 when the font lacks the character.
pub fn glyphIndex(f: *const Face, cp: u21) u16 {
    const t = f.cmap;
    if (t.u16At(0) == 12) {
        var lo: usize = 0;
        var hi: usize = @min(t.u32At(12), t.bytes.len / 12);
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            const group = t.from(16 + mid * 12);
            if (cp < group.u32At(0)) {
                hi = mid;
            } else if (cp > group.u32At(4)) {
                lo = mid + 1;
            } else return std.math.cast(u16, group.u32At(8) +% (cp - group.u32At(0))) orelse 0;
        }
        return 0;
    }
    if (cp > 0xFFFF) return 0;
    const segments = t.u16At(6) / 2;
    var lo: usize = 0;
    var hi: usize = segments;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (t.u16At(14 + mid * 2) < cp) lo = mid + 1 else hi = mid;
    }
    if (lo >= segments) return 0;
    const size = @as(usize, segments) * 2;
    const start = t.u16At(16 + size + lo * 2);
    if (cp < start) return 0;
    const delta = t.u16At(16 + size * 2 + lo * 2);
    const range_at = 16 + size * 3 + lo * 2;
    const range = t.u16At(range_at);
    if (range == 0) return @as(u16, @intCast(cp)) +% delta;
    const glyph = t.u16At(range_at + range + (cp - start) * 2);
    return if (glyph == 0) 0 else glyph +% delta;
}

pub fn advance(f: *const Face, glyph: u16) f32 {
    return @floatFromInt(f.hmtx.u16At(@as(usize, @min(glyph, f.h_metric_count - 1)) * 4));
}

pub const Bitmap = struct { png: []const u8, advance: f32 };

pub fn bitmap(f: *const Face, glyph: u16) ?Bitmap {
    if (f.sbix.bytes.len > 0) return f.appleBitmap(glyph);
    if (f.cblc.u32At(4) == 0) return null;
    const strike = f.cblc.from(8);
    const subtables = f.cblc.from(strike.u32At(0));
    for (0..@min(strike.u32At(8), 0xFFFF)) |i| {
        const range = subtables.from(i * 8);
        const first = range.u16At(0);
        if (glyph < first or glyph > range.u16At(2)) continue;
        const subtable = subtables.from(range.u32At(4));
        const at: usize = glyph - first;
        const start: usize, const end: usize = switch (subtable.u16At(0)) {
            1 => .{ subtable.u32At(8 + at * 4), subtable.u32At(12 + at * 4) },
            3 => .{ subtable.u16At(8 + at * 2), subtable.u16At(10 + at * 2) },
            else => return null,
        };
        if (end <= start) return null;
        const entry = f.cbdt.from(@as(usize, subtable.u32At(4)) + start);
        const header: usize = switch (subtable.u16At(2)) {
            17 => 5,
            18 => 8,
            else => return null,
        };
        return .{ .png = entry.slice(header + 4, entry.u32At(header)).bytes, .advance = @floatFromInt(entry.u8At(4)) };
    }
    return null;
}

/// From the largest size there is.
fn appleBitmap(f: *const Face, glyph: u16) ?Bitmap {
    var strike: Table = .{};
    for (0..@min(f.sbix.u32At(4), 0xFF)) |i| {
        const other = f.sbix.from(f.sbix.u32At(8 + i * 4));
        if (other.u16At(0) > strike.u16At(0)) strike = other;
    }
    var index = glyph;
    // One glyph may only name another.
    for (0..2) |_| {
        if (index >= f.glyph_count) return null;
        const start = strike.u32At(4 + @as(usize, index) * 4);
        const end = strike.u32At(8 + @as(usize, index) * 4);
        if (end <= start or end - start <= 8) return null;
        const entry = strike.slice(start, end - start);
        switch (entry.u32At(4)) {
            0x706E6720 => return .{ .png = entry.from(8).bytes, .advance = @floatFromInt(strike.u16At(0)) }, // png
            0x64757065 => index = entry.u16At(8), // dupe
            else => return null,
        }
    }
    return null;
}

pub fn draw(f: *const Face, out: *Rasterizer, glyph: u16) Allocator.Error!void {
    if (f.cff) |*cff| return cff.draw(out, glyph);
    var budget: usize = 64;
    try f.addGlyph(out, glyph, .{}, &budget);
}

/// Of a glyph which is a part of another.
const Placement = struct {
    a: f32 = 1,
    b: f32 = 0,
    c: f32 = 0,
    d: f32 = 1,
    x: f32 = 0,
    y: f32 = 0,

    fn apply(p: Placement, x: f32, y: f32) Rasterizer.Point {
        return .{ p.a * x + p.c * y + p.x, p.b * x + p.d * y + p.y };
    }

    fn compose(p: Placement, inner: Placement) Placement {
        const origin = p.apply(inner.x, inner.y);
        return .{
            .a = p.a * inner.a + p.c * inner.b,
            .b = p.b * inner.a + p.d * inner.b,
            .c = p.a * inner.c + p.c * inner.d,
            .d = p.b * inner.c + p.d * inner.d,
            .x = origin[0],
            .y = origin[1],
        };
    }
};

fn glyphData(f: *const Face, glyph: usize) Table {
    if (glyph >= f.glyph_count) return .{};
    const start: usize, const end: usize = if (f.long_loca)
        .{ f.loca.u32At(glyph * 4), f.loca.u32At(glyph * 4 + 4) }
    else
        .{ @as(usize, f.loca.u16At(glyph * 2)) * 2, @as(usize, f.loca.u16At(glyph * 2 + 2)) * 2 };
    return f.glyf.slice(start, end -| start);
}

fn addGlyph(f: *const Face, out: *Rasterizer, glyph: u16, placement: Placement, budget: *usize) Allocator.Error!void {
    if (budget.* == 0) return;
    budget.* -= 1;
    const t = f.glyphData(glyph);
    if (t.bytes.len < 10) return;
    const contours = t.i16At(0);
    if (contours >= 0) return addSimple(out, t, @intCast(contours), placement);

    var at: usize = 10;
    while (at < t.bytes.len) {
        const flags = t.u16At(at);
        const component = t.u16At(at + 2);
        at += 4;
        var inner: Placement = .{};
        if (flags & 0x1 != 0) {
            inner.x = t.unitsAt(at);
            inner.y = t.unitsAt(at + 2);
            at += 4;
        } else {
            inner.x = @floatFromInt(@as(i8, @bitCast(t.u8At(at))));
            inner.y = @floatFromInt(@as(i8, @bitCast(t.u8At(at + 1))));
            at += 2;
        }
        // Otherwise these are points to align, which hardly any font uses.
        if (flags & 0x2 == 0) inner = .{};
        if (flags & 0x8 != 0) {
            inner.a = t.f2dot14At(at);
            inner.d = inner.a;
            at += 2;
        } else if (flags & 0x40 != 0) {
            inner.a = t.f2dot14At(at);
            inner.d = t.f2dot14At(at + 2);
            at += 4;
        } else if (flags & 0x80 != 0) {
            inner.a = t.f2dot14At(at);
            inner.b = t.f2dot14At(at + 2);
            inner.c = t.f2dot14At(at + 4);
            inner.d = t.f2dot14At(at + 6);
            at += 8;
        }
        try f.addGlyph(out, component, placement.compose(inner), budget);
        if (flags & 0x20 == 0) return;
    }
}

const OutlinePoint = struct { p: Rasterizer.Point, on: bool };

fn addSimple(out: *Rasterizer, t: Table, contours: usize, placement: Placement) Allocator.Error!void {
    if (contours == 0) return;
    const count = @as(usize, t.u16At(10 + (contours - 1) * 2)) + 1;
    var at = 10 + contours * 2;
    at += 2 + @as(usize, t.u16At(at));
    if (at >= t.bytes.len) return;

    const flags = try out.arena.alloc(u8, count);
    var i: usize = 0;
    while (i < count) {
        const flag = t.u8At(at);
        at += 1;
        var end = i + 1;
        if (flag & 0x8 != 0) {
            end = @min(count, end + t.u8At(at));
            at += 1;
        }
        @memset(flags[i..end], flag);
        i = end;
    }
    const points = try out.arena.alloc(OutlinePoint, count);
    const xs = try readDeltas(out.arena, t, &at, flags, 0x2, 0x10);
    const ys = try readDeltas(out.arena, t, &at, flags, 0x4, 0x20);
    for (points, flags, xs, ys) |*p, flag, x, y| p.* = .{ .p = placement.apply(x, y), .on = flag & 1 != 0 };

    var start: usize = 0;
    for (0..contours) |c| {
        const end = @min(@as(usize, t.u16At(10 + c * 2)) + 1, count);
        if (end <= start) continue;
        try addContour(out, points[start..end]);
        start = end;
    }
}

fn readDeltas(arena: Allocator, t: Table, at: *usize, flags: []const u8, short: u8, same_or_positive: u8) Allocator.Error![]f32 {
    const values = try arena.alloc(f32, flags.len);
    var sum: i32 = 0;
    for (values, flags) |*value, flag| {
        const same = flag & same_or_positive != 0;
        if (flag & short != 0) {
            const v: i32 = t.u8At(at.*);
            at.* += 1;
            sum += if (same) v else -v;
        } else if (!same) {
            sum += t.i16At(at.*);
            at.* += 2;
        }
        value.* = @floatFromInt(sum);
    }
    return values;
}

/// Between two control points there is an implied point on the curve.
fn addContour(out: *Rasterizer, points: []const OutlinePoint) Allocator.Error!void {
    const half: Rasterizer.Point = @splat(0.5);
    const last = points[points.len - 1];
    const first = if (points[0].on) points[0].p else if (last.on) last.p else (points[0].p + last.p) * half;
    try out.moveTo(first);
    var control: ?Rasterizer.Point = null;
    for (points) |p| {
        if (p.on) {
            if (control) |c| try out.quadTo(c, p.p) else try out.lineTo(p.p);
            control = null;
        } else {
            if (control) |c| try out.quadTo(c, (c + p.p) * half);
            control = p.p;
        }
    }
    if (control) |c| try out.quadTo(c, first);
}
