//! Outlines of OpenType fonts with a `CFF ` or `CFF2` table.

const std = @import("std");
const Rasterizer = @import("Rasterizer.zig");
const Table = @import("Face.zig").Table;
const Allocator = std.mem.Allocator;

const Cff = @This();

table: Table,
glyphs: Index,
global_subroutines: Index,
font_dicts: Index,
selector: Table,
/// The top dictionary, which stands in for `font_dicts` when there are none.
dict: Table,
variations: Table,
coordinates: Coordinates,

pub const Coordinates = [8]f32;
const max_stack = 513;
const max_regions = 64;

const Index = struct {
    table: Table = .{},
    /// Bytes in the count, which differs between versions.
    count_size: u8 = 2,

    fn count(i: Index) usize {
        return if (i.count_size == 4) i.table.u32At(0) else i.table.u16At(0);
    }

    fn offset(i: Index, n: usize) usize {
        const size = i.table.u8At(i.count_size);
        var v: usize = 0;
        for (0..@min(size, 4)) |k| v = v << 8 | i.table.u8At(i.count_size + 1 + n * size + k);
        return v;
    }

    fn base(i: Index) usize {
        return i.count_size + (i.count() + 1) * i.table.u8At(i.count_size);
    }

    fn get(i: Index, n: usize) Table {
        if (n >= i.count()) return .{};
        return i.table.slice(i.base() + i.offset(n), i.offset(n + 1) -| i.offset(n));
    }

    fn end(i: Index) usize {
        return if (i.count() == 0) i.count_size else i.base() + i.offset(i.count());
    }
};

pub fn init(table: Table, coordinates: Coordinates) ?Cff {
    const version = table.u8At(0);
    const header = table.u8At(2);
    var dict: Table = undefined;
    var global: Table = undefined;
    switch (version) {
        1 => {
            const names: Index = .{ .table = table.from(header) };
            const dicts: Index = .{ .table = names.table.from(names.end()) };
            const strings: Index = .{ .table = dicts.table.from(dicts.end()) };
            dict = dicts.get(0);
            global = strings.table.from(strings.end());
        },
        2 => {
            dict = table.slice(header, table.u16At(3));
            global = table.from(@as(usize, header) + table.u16At(3));
        },
        else => return null,
    }
    const count_size: u8 = if (version == 2) 4 else 2;
    return .{
        .table = table,
        .dict = dict,
        .glyphs = .{ .table = at(table, dict, 17), .count_size = count_size },
        .global_subroutines = .{ .table = global, .count_size = count_size },
        .font_dicts = .{ .table = at(table, dict, 0x0C00 | 36), .count_size = count_size },
        .selector = at(table, dict, 0x0C00 | 37),
        .variations = at(table, dict, 24).from(2),
        .coordinates = coordinates,
    };
}

fn at(table: Table, dict: Table, op: u16) Table {
    const offset = (lookUp(dict, op) orelse return .{})[1];
    return if (offset > 0) table.from(@intFromFloat(offset)) else .{};
}

/// The last two operands of an operator.
fn lookUp(dict: Table, wanted: u16) ?[2]f64 {
    var operands: [2]f64 = @splat(0);
    var i: usize = 0;
    while (i < dict.bytes.len) {
        const b = dict.u8At(i);
        i += 1;
        const value: f64 = switch (b) {
            0...24 => {
                var op: u16 = b;
                if (b == 12) {
                    op = 0x0C00 | @as(u16, dict.u8At(i));
                    i += 1;
                }
                if (op == wanted) return operands;
                operands = @splat(0);
                continue;
            },
            29 => blk: {
                i += 4;
                break :blk @floatFromInt(@as(i32, @bitCast(dict.u32At(i - 4))));
            },
            30 => {
                while (i < dict.bytes.len) {
                    i += 1;
                    if (dict.u8At(i - 1) & 0xF == 0xF) break;
                }
                continue;
            },
            28, 32...254 => number(dict, b, &i),
            else => continue,
        };
        operands = .{ operands[1], value };
    }
    return null;
}

/// The encoding which dictionaries and glyphs share.
fn number(t: Table, first: u8, i: *usize) f32 {
    const b: i32 = first;
    switch (first) {
        28 => {
            i.* += 2;
            return @floatFromInt(t.i16At(i.* - 2));
        },
        32...246 => return @floatFromInt(b - 139),
        else => {
            i.* += 1;
            const low: i32 = t.u8At(i.* - 1);
            return @floatFromInt(if (b < 251) (b - 247) * 256 + low + 108 else -(b - 251) * 256 - low - 108);
        },
    }
}

fn dictOf(f: *const Cff, glyph: u16) Table {
    if (f.font_dicts.table.bytes.len == 0) return f.dict;
    const s = f.selector;
    const which = switch (s.u8At(0)) {
        0 => s.u8At(1 + @as(usize, glyph)),
        3 => blk: {
            var lo: usize = 0;
            var hi: usize = s.u16At(1);
            while (lo + 1 < hi) {
                const mid = (lo + hi) / 2;
                if (s.u16At(3 + mid * 3) <= glyph) lo = mid else hi = mid;
            }
            break :blk s.u8At(3 + lo * 3 + 2);
        },
        else => 0,
    };
    return f.font_dicts.get(which);
}

pub fn draw(f: *const Cff, out: *Rasterizer, glyph: u16) Allocator.Error!void {
    var run: Run = .{ .font = f, .out = out };
    if (lookUp(f.dictOf(glyph), 18)) |private| if (private[0] > 0 and private[1] > 0) {
        const area = f.table.from(@intFromFloat(private[1]));
        const dict = area.slice(0, @intFromFloat(private[0]));
        run.subroutines = .{ .table = at(area, dict, 19), .count_size = f.glyphs.count_size };
        if (lookUp(dict, 22)) |v| if (v[1] >= 0) run.setVariation(@intFromFloat(@min(v[1], 0xFFFF)));
    };
    if (run.region_count == null) run.setVariation(0);
    run.call(f.glyphs.get(glyph), 0) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Malformed => {},
    };
}

const Run = struct {
    font: *const Cff,
    out: *Rasterizer,
    subroutines: Index = .{},
    stack: [max_stack]f32 = undefined,
    len: usize = 0,
    point: Rasterizer.Point = .{ 0, 0 },
    stems: usize = 0,
    region_count: ?usize = null,
    scalars: [max_regions]f32 = undefined,
    budget: usize = 100_000,
    done: bool = false,

    const Error = error{Malformed} || Allocator.Error;

    /// Works out how much each set of variations counts at our coordinates.
    fn setVariation(r: *Run, which: u16) void {
        const store = r.font.variations;
        r.region_count = 0;
        if (which >= store.u16At(6)) return;
        const data = store.from(store.u32At(8 + @as(usize, which) * 4));
        const regions = store.from(store.u32At(2));
        const axes = regions.u16At(0);
        const count: usize = @min(data.u16At(4), max_regions);
        r.region_count = count;
        for (r.scalars[0..count], 0..) |*scalar, i| {
            const region = regions.from(4 + @as(usize, data.u16At(6 + i * 2)) * axes * 6);
            scalar.* = 1;
            for (0..axes) |axis| {
                const start = region.f2dot14At(axis * 6);
                const peak = region.f2dot14At(axis * 6 + 2);
                const end = region.f2dot14At(axis * 6 + 4);
                const v = if (axis < r.font.coordinates.len) r.font.coordinates[axis] else 0;
                if (peak == 0 or start > peak or peak > end or (start < 0 and end > 0) or v == peak) continue;
                scalar.* *= if (v <= start or v >= end) 0 else if (v < peak) (v - start) / (peak - start) else (end - v) / (end - peak);
            }
        }
    }

    fn call(r: *Run, code: Table, depth: usize) Error!void {
        if (depth > 10) return error.Malformed;
        var i: usize = 0;
        while (i < code.bytes.len and !r.done) {
            const b = code.u8At(i);
            i += 1;
            switch (b) {
                28, 32...254 => {
                    try r.push(number(code, b, &i));
                    continue;
                },
                255 => {
                    try r.push(@as(f32, @floatFromInt(@as(i32, @bitCast(code.u32At(i))))) / 65536);
                    i += 4;
                    continue;
                },
                else => {},
            }
            if (r.budget == 0) return error.Malformed;
            r.budget -= 1;
            const s = r.stack[0..r.len];
            switch (b) {
                10, 29 => {
                    const index = if (b == 10) r.subroutines else r.font.global_subroutines;
                    const bias: f32 = if (index.count() < 1240) 107 else if (index.count() < 33900) 1131 else 32768;
                    const n = (try r.pop()) + bias;
                    if (!(n >= 0 and n < 65536)) return error.Malformed;
                    try r.call(index.get(@intFromFloat(n)), depth + 1);
                    continue;
                },
                11 => return,
                14 => r.done = true,
                15 => {
                    const n = try r.pop();
                    r.setVariation(if (n >= 0 and n < 65536) @intFromFloat(n) else return error.Malformed);
                },
                16 => {
                    try r.blend();
                    continue;
                },
                1, 3, 18, 23 => r.stems += s.len / 2,
                19, 20 => {
                    r.stems += s.len / 2;
                    i += (r.stems + 7) / 8;
                },
                21 => if (s.len >= 2) try r.move(s[s.len - 2], s[s.len - 1]),
                22 => if (s.len >= 1) try r.move(s[s.len - 1], 0),
                4 => if (s.len >= 1) try r.move(0, s[s.len - 1]),
                5, 25 => {
                    const curve_size: usize = if (b == 25) 6 else 0;
                    var k: usize = 0;
                    while (k + 2 + curve_size <= s.len) : (k += 2) try r.line(s[k], s[k + 1]);
                    if (b == 25 and k + 6 <= s.len) try r.curve(s[k..][0..6].*);
                },
                6, 7 => for (s, 0..) |v, k| {
                    if ((b == 6) == (k % 2 == 0)) try r.line(v, 0) else try r.line(0, v);
                },
                8, 24 => {
                    var k: usize = 0;
                    while (k + 6 <= s.len) : (k += 6) try r.curve(s[k..][0..6].*);
                    if (b == 24 and k + 2 <= s.len) try r.line(s[k], s[k + 1]);
                },
                26, 27 => {
                    var k: usize = s.len % 4;
                    if (k > 1) return error.Malformed;
                    var extra: f32 = if (k == 1) s[0] else 0;
                    while (k + 4 <= s.len) : (k += 4) {
                        try r.curve(if (b == 26)
                            .{ extra, s[k], s[k + 1], s[k + 2], 0, s[k + 3] }
                        else
                            .{ s[k], extra, s[k + 1], s[k + 2], s[k + 3], 0 });
                        extra = 0;
                    }
                },
                30, 31 => {
                    var horizontal = b == 31;
                    var k: usize = 0;
                    while (k + 4 <= s.len) : (k += 4) {
                        const last = if (s.len - k == 5) s[k + 4] else 0;
                        try r.curve(if (horizontal)
                            .{ s[k], 0, s[k + 1], s[k + 2], last, s[k + 3] }
                        else
                            .{ 0, s[k], s[k + 1], s[k + 2], s[k + 3], last });
                        horizontal = !horizontal;
                    }
                },
                12 => {
                    try r.flex(code.u8At(i), s);
                    i += 1;
                },
                else => return error.Malformed,
            }
            r.len = 0;
        }
    }

    fn flex(r: *Run, op: u8, s: []const f32) Error!void {
        const needed: usize = switch (op) {
            34 => 7,
            35 => 12,
            36 => 9,
            37 => 11,
            else => return error.Malformed,
        };
        if (s.len < needed) return error.Malformed;
        switch (op) {
            34 => {
                try r.curve(.{ s[0], 0, s[1], s[2], s[3], 0 });
                try r.curve(.{ s[4], 0, s[5], -s[2], s[6], 0 });
            },
            35 => {
                try r.curve(s[0..6].*);
                try r.curve(s[6..12].*);
            },
            36 => {
                try r.curve(.{ s[0], s[1], s[2], s[3], s[4], 0 });
                try r.curve(.{ s[5], 0, s[6], s[7], s[8], -(s[1] + s[3] + s[7]) });
            },
            else => {
                const dx = s[0] + s[2] + s[4] + s[6] + s[8];
                const dy = s[1] + s[3] + s[5] + s[7] + s[9];
                const end: [2]f32 = if (@abs(dx) > @abs(dy)) .{ s[10], -dy } else .{ -dx, s[10] };
                try r.curve(s[0..6].*);
                try r.curve(s[6..10].* ++ end);
            },
        }
    }

    fn blend(r: *Run) Error!void {
        const wanted = try r.pop();
        const regions = r.region_count orelse 0;
        if (!(wanted >= 0 and wanted <= max_stack)) return error.Malformed;
        const count: usize = @intFromFloat(wanted);
        const total = count * (regions + 1);
        if (total > r.len) return error.Malformed;
        const base = r.len - total;
        for (0..count) |i| {
            const deltas = r.stack[base + count + i * regions ..][0..regions];
            for (deltas, r.scalars[0..regions]) |delta, scalar| r.stack[base + i] += delta * scalar;
        }
        r.len = base + count;
    }

    fn push(r: *Run, v: f32) Error!void {
        if (r.len == max_stack) return error.Malformed;
        r.stack[r.len] = v;
        r.len += 1;
    }

    fn pop(r: *Run) Error!f32 {
        if (r.len == 0) return error.Malformed;
        r.len -= 1;
        return r.stack[r.len];
    }

    fn advance(r: *Run, dx: f32, dy: f32) Rasterizer.Point {
        r.point += .{ dx, dy };
        return r.point;
    }

    fn move(r: *Run, dx: f32, dy: f32) Error!void {
        try r.out.moveTo(r.advance(dx, dy));
    }

    fn line(r: *Run, dx: f32, dy: f32) Error!void {
        try r.out.lineTo(r.advance(dx, dy));
    }

    fn curve(r: *Run, d: [6]f32) Error!void {
        const a = r.advance(d[0], d[1]);
        const b = r.advance(d[2], d[3]);
        try r.out.cubicTo(a, b, r.advance(d[4], d[5]));
    }
};

test "damaged tables" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var prng: std.Random.DefaultPrng = .init(5);
    const random = prng.random();
    for (0..4000) |i| {
        var data: [400]u8 = undefined;
        random.bytes(&data);
        if (i % 2 == 0) {
            data[0..5].* = .{ 2, 0, 5, 0, 7 };
            data[5..12].* = .{ 28, 0, 40, 17, 28, 0, 100 };
            data[12] = 24;
            data[40..52].* = .{ 0, 0, 0, 1, 2, 0, 1, 1, 0, 139, 139, 21 };
        } else data[0..4].* = .{ 1, 0, 4, 1 };
        const font = init(.{ .bytes = &data }, @splat(0.5)) orelse continue;
        var out: Rasterizer = .{ .arena = arena_state.allocator() };
        try font.draw(&out, 0);
        _ = try out.finish(arena_state.allocator());
        _ = arena_state.reset(.retain_capacity);
    }
}
