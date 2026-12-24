//! Boxes, blocks and other characters which must touch their neighbours, so
//! they are drawn to fit the cell instead of taken from a font.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Mask = @import("Rasterizer.zig").Mask;
const Metrics = @import("Library.zig").Metrics;

/// Null if it is not one of these characters.
pub fn draw(gpa: Allocator, cp: u21, metrics: Metrics) Allocator.Error!?Mask {
    switch (cp) {
        0x2500...0x259F, 0x2800...0x28FF, 0xE0B0...0xE0B3, 0x1FB00...0x1FB3B => {},
        else => return null,
    }
    const coverage = try gpa.alloc(u8, metrics.width * metrics.height);
    @memset(coverage, 0);
    var c: Canvas = .{ .width = metrics.width, .height = metrics.height, .line = metrics.line, .coverage = coverage };
    switch (cp) {
        0x2500...0x257F => c.box(cp),
        0x2580...0x259F => c.block(cp),
        0x2800...0x28FF => c.braille(@intCast(cp - 0x2800)),
        0xE0B0...0xE0B3 => c.arrow(cp),
        else => c.sextant(cp),
    }
    return .{ .width = metrics.width, .height = metrics.height, .coverage = coverage };
}

/// The weight of the lines to the left, right, top and bottom:
/// 0 for none, 1 for light, 2 for heavy and 3 for double.
const boxes = blk: {
    const digits =
        "1100 2200 0011 0022 0000 0000 0000 0000 0000 0000 0000 0000 0101 0201 0102 0202 " ++ // 2500
        "1001 2001 1002 2002 0110 0210 0120 0220 1010 2010 1020 2020 0111 0211 0121 0112 " ++ // 2510
        "0122 0221 0212 0222 1011 2011 1021 1012 1022 2021 2012 2022 1101 2101 1201 2201 " ++ // 2520
        "1102 2102 1202 2202 1110 2110 1210 2210 1120 2120 1220 2220 1111 2111 1211 2211 " ++ // 2530
        "1121 1112 1122 2121 1221 2112 1212 2221 2212 2122 1222 2222 0000 0000 0000 0000 " ++ // 2540
        "3300 0033 0301 0103 0303 3001 1003 3003 0310 0130 0330 3010 1030 3030 0311 0133 " ++ // 2550
        "0333 3011 1033 3033 3301 1103 3303 3310 1130 3330 3311 1133 3333 0000 0000 0000 " ++ // 2560
        "0000 0000 0000 0000 1000 0010 0100 0001 2000 0020 0200 0002 1200 0012 2100 0021 "; // 2570
    var out: [128][4]u2 = undefined;
    for (&out, 0..) |*o, i| for (o, 0..) |*w, k| {
        w.* = @intCast(digits[i * 5 + k] - '0');
    };
    break :blk out;
};

const Canvas = struct {
    width: usize,
    height: usize,
    line: usize,
    coverage: []u8,

    fn fill(c: *Canvas, left: usize, top: usize, right: usize, bottom: usize, value: u8) void {
        if (left >= right or top >= bottom) return;
        for (@min(top, c.height)..@min(bottom, c.height)) |y| @memset(c.coverage[y * c.width ..][@min(left, c.width)..@min(right, c.width)], value);
    }

    /// Between fractions of the cell.
    fn fillPart(c: *Canvas, left: f32, top: f32, right: f32, bottom: f32) void {
        c.fill(scaled(c.width, left), scaled(c.height, top), scaled(c.width, right), scaled(c.height, bottom), 255);
    }

    fn scaled(size: usize, part: f32) usize {
        return @intFromFloat(@round(@as(f32, @floatFromInt(size)) * part));
    }

    fn box(c: *Canvas, cp: u21) void {
        switch (cp) {
            0x2504...0x2507 => return c.dashes(cp - 0x2504, 3),
            0x2508...0x250B => return c.dashes(cp - 0x2508, 4),
            0x254C...0x254F => return c.dashes(cp - 0x254C, 2),
            0x256D...0x2570 => return c.arc(cp),
            0x2571...0x2573 => return c.diagonals(cp != 0x2572, cp != 0x2571),
            else => {},
        }
        const t = c.line;
        const arms = boxes[cp - 0x2500];
        const x = (c.width - @min(t, c.width)) / 2;
        const y = (c.height - @min(t, c.height)) / 2;
        // Draw double lines as thick ones, then cut out their middle.
        for ([_]bool{ true, false }) |outer| for (arms, 0..) |weight, side| if (weight == 3) {
            const across = if (side < 2) @max(arms[2], arms[3]) == 3 else @max(arms[0], arms[1]) == 3;
            const thickness: usize = if (outer) 3 else 1;
            c.arm(side, x, y, t, thickness, if (outer and across) 3 else 1, if (outer) 255 else 0);
        };
        for (arms, 0..) |weight, side| if (weight == 1 or weight == 2) {
            const others: [2]u2 = if (side < 2) arms[2..4].* else arms[0..2].*;
            const opposite = arms[side ^ 1];
            if (others[0] == 3 or others[1] == 3) {
                // Stop at the near line only when the far one has no gap to fill.
                const stops = opposite == 0 and others[0] != 0 and others[1] != 0;
                if (stops) c.armTo(side, x, y, t) else c.arm(side, x, y, t, 1, 3, 255);
            } else {
                const reach = @max(weight, others[0], others[1]);
                const joined = if (others[0] == 0 and others[1] == 0) 1 else reach;
                c.arm(side, x, y, t, if (weight == 2) 2 else 1, joined, 255);
            }
        };
    }

    /// A line from an edge to the middle and beyond, by half of `reach`. Sizes
    /// are multiples of the line `t`, whose place in the middle is `x` and `y`.
    fn arm(c: *Canvas, side: usize, x: usize, y: usize, t: usize, thickness: usize, reach: usize, value: u8) void {
        const lx, const hx = span(x, t, if (side < 2) reach else thickness);
        const ly, const hy = span(y, t, if (side < 2) thickness else reach);
        switch (side) {
            0 => c.fill(0, ly, hx, hy, value),
            1 => c.fill(lx, ly, c.width, hy, value),
            2 => c.fill(lx, 0, hx, hy, value),
            else => c.fill(lx, ly, hx, c.height, value),
        }
    }

    fn span(at: usize, t: usize, size: usize) [2]usize {
        const before = (size - 1) * t / 2;
        return .{ at -| before, at + size * t - before };
    }

    /// A light line from an edge to the nearest of two crossing lines.
    fn armTo(c: *Canvas, side: usize, x: usize, y: usize, t: usize) void {
        switch (side) {
            0 => c.fill(0, y, x, y + t, 255),
            1 => c.fill(x + t, y, c.width, y + t, 255),
            2 => c.fill(x, 0, x + t, y, 255),
            else => c.fill(x, y + t, x + t, c.height, 255),
        }
    }

    fn dashes(c: *Canvas, kind: u21, count: usize) void {
        const vertical = kind & 2 != 0;
        const thickness = c.line * (1 + (kind & 1));
        const length = if (vertical) c.height else c.width;
        const at = ((if (vertical) c.width else c.height) -| thickness) / 2;
        const gap = @max(1, length / count / 3);
        for (0..count) |i| {
            const start = i * length / count + gap / 2;
            const end = (i + 1) * length / count -| (gap - gap / 2);
            if (vertical) c.fill(at, start, at + thickness, end, 255) else c.fill(start, at, end, at + thickness, 255);
        }
    }

    /// Draws all points nearer to a shape than half a line.
    fn stroke(c: *Canvas, shape: anytype) void {
        const half = @as(f32, @floatFromInt(c.line)) / 2;
        for (0..c.height) |y| for (c.coverage[y * c.width ..][0..c.width], 0..) |*out, x| {
            const distance = shape.distance(@as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5);
            const covered = std.math.clamp(half - distance + 0.5, 0, 1);
            out.* = @max(out.*, @as(u8, @intFromFloat(covered * 255)));
        };
    }

    const Arc = struct {
        /// The middle of the lines which it connects.
        x: f32,
        y: f32,
        /// Where those lines are.
        right: bool,
        down: bool,
        radius: f32,

        fn distance(a: Arc, px: f32, py: f32) f32 {
            const dx = (if (a.right) px - a.x else a.x - px) - a.radius;
            const dy = (if (a.down) py - a.y else a.y - py) - a.radius;
            if (dx >= 0) return @abs(dy + a.radius);
            if (dy >= 0) return @abs(dx + a.radius);
            return @abs(@sqrt(dx * dx + dy * dy) - a.radius);
        }
    };

    fn arc(c: *Canvas, cp: u21) void {
        const t: f32 = @floatFromInt(c.line);
        const x: f32 = @as(f32, @floatFromInt((c.width -| c.line) / 2)) + t / 2;
        const y: f32 = @as(f32, @floatFromInt((c.height -| c.line) / 2)) + t / 2;
        c.stroke(Arc{
            .x = x,
            .y = y,
            .right = cp == 0x256D or cp == 0x2570,
            .down = cp == 0x256D or cp == 0x256E,
            .radius = @min(x, y),
        });
    }

    const Segment = struct {
        from: [2]f32,
        to: [2]f32,

        fn distance(s: Segment, px: f32, py: f32) f32 {
            const dx = s.to[0] - s.from[0];
            const dy = s.to[1] - s.from[1];
            return @abs(dx * (py - s.from[1]) - dy * (px - s.from[0])) / @sqrt(dx * dx + dy * dy);
        }
    };

    fn diagonals(c: *Canvas, rising: bool, falling: bool) void {
        const w: f32 = @floatFromInt(c.width);
        const h: f32 = @floatFromInt(c.height);
        if (rising) c.stroke(Segment{ .from = .{ 0, h }, .to = .{ w, 0 } });
        if (falling) c.stroke(Segment{ .from = .{ 0, 0 }, .to = .{ w, h } });
    }

    fn block(c: *Canvas, cp: u21) void {
        const n: f32 = @floatFromInt(cp & 0xF);
        switch (cp) {
            0x2580 => c.fillPart(0, 0, 1, 0.5),
            0x2581...0x2588 => c.fillPart(0, 1 - n / 8, 1, 1),
            0x2589...0x258F => c.fillPart(0, 0, (16 - n) / 8, 1),
            0x2590 => c.fillPart(0.5, 0, 1, 1),
            0x2591...0x2593 => @memset(c.coverage, @intCast((cp - 0x2590) * 64)),
            0x2594 => c.fillPart(0, 0, 1, 0.125),
            0x2595 => c.fillPart(0.875, 0, 1, 1),
            else => {
                // Upper left, upper right, lower left, lower right.
                const quadrants = [10]u4{ 0b0100, 0b1000, 0b0001, 0b1101, 0b1001, 0b0111, 0b1011, 0b0010, 0b0110, 0b1110 };
                c.grid(quadrants[cp - 0x2596], 2);
            },
        }
    }

    /// Two columns, whose cells are the bits from the lowest.
    fn grid(c: *Canvas, bits: u6, rows: f32) void {
        for (0..6) |i| if (bits >> @intCast(i) & 1 != 0) {
            const x: f32 = @floatFromInt(i % 2);
            const y: f32 = @floatFromInt(i / 2);
            c.fillPart(x / 2, y / rows, (x + 1) / 2, (y + 1) / rows);
        };
    }

    fn sextant(c: *Canvas, cp: u21) void {
        // Those which are the left or the right half exist elsewhere.
        var bits = cp - 0x1FB00 + 1;
        if (bits >= 21) bits += 1;
        if (bits >= 42) bits += 1;
        c.grid(@intCast(bits), 3);
    }

    fn braille(c: *Canvas, dots: u8) void {
        const places = [8][2]usize{ .{ 0, 0 }, .{ 0, 1 }, .{ 0, 2 }, .{ 1, 0 }, .{ 1, 1 }, .{ 1, 2 }, .{ 0, 3 }, .{ 1, 3 } };
        const size = @max(1, @min(c.width / 4, c.height / 8));
        for (places, 0..) |p, i| if (dots >> @intCast(i) & 1 != 0) {
            const x = (p[0] * 2 + 1) * c.width / 4 - size / 2;
            const y = (p[1] * 2 + 1) * c.height / 8 - size / 2;
            c.fill(x, y, x + size, y + size, 255);
        };
    }

    fn arrow(c: *Canvas, cp: u21) void {
        const w: f32 = @floatFromInt(c.width);
        const h: f32 = @floatFromInt(c.height);
        const left = cp >= 0xE0B2;
        const base: f32 = if (left) w else 0;
        const tip: f32 = w - base;
        if (cp & 1 != 0) {
            const half = h / 2;
            const upper: Segment = .{ .from = .{ base, 0 }, .to = .{ tip, half } };
            const lower: Segment = .{ .from = .{ base, h }, .to = .{ tip, half } };
            const Chevron = struct {
                upper: Segment,
                lower: Segment,
                half: f32,
                fn distance(s: @This(), x: f32, y: f32) f32 {
                    return if (y < s.half) s.upper.distance(x, y) else s.lower.distance(x, y);
                }
            };
            return c.stroke(Chevron{ .upper = upper, .lower = lower, .half = half });
        }
        for (0..c.height) |y| for (c.coverage[y * c.width ..][0..c.width], 0..) |*out, x| {
            const px = @as(f32, @floatFromInt(x)) + 0.5;
            const from_middle = @abs((@as(f32, @floatFromInt(y)) + 0.5) / h * 2 - 1);
            const reach = (1 - from_middle) * w - if (left) w - px else px;
            out.* = @intFromFloat(std.math.clamp(reach + 0.5, 0, 1) * 255);
        };
    }
};

fn expectSprite(cp: u21, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    const mask = (try draw(gpa, cp, .{ .width = 7, .height = 7, .line = 1, .baseline = 0, .underline = 0, .strike = 0 })).?;
    defer gpa.free(mask.coverage);
    var out: [8 * 7]u8 = undefined;
    for (0..7) |y| {
        for (0..7) |x| out[y * 8 + x] = if (mask.coverage[y * 7 + x] > 127) '#' else '.';
        out[y * 8 + 7] = '\n';
    }
    try std.testing.expectEqualStrings(expected, &out);
}

test "boxes" {
    try expectSprite('┌', ".......\n.......\n.......\n...####\n...#...\n...#...\n...#...\n");
    try expectSprite('╬', "..#.#..\n..#.#..\n###.###\n.......\n###.###\n..#.#..\n..#.#..\n");
    try expectSprite('╔', ".......\n.......\n..#####\n..#....\n..#.###\n..#.#..\n..#.#..\n");
    try expectSprite('╤', ".......\n.......\n#######\n.......\n#######\n...#...\n...#...\n");
    try expectSprite('╞', "...#...\n...#...\n...####\n...#...\n...####\n...#...\n...#...\n");
    try expectSprite('╪', "...#...\n...#...\n#######\n...#...\n#######\n...#...\n...#...\n");
    try expectSprite('╒', ".......\n.......\n...####\n...#...\n...####\n...#...\n...#...\n");
}

test "every character" {
    const gpa = std.testing.allocator;
    var cp: u21 = 0;
    while (cp < 0x20000) : (cp += 1) for ([_]usize{ 1, 2, 9, 20 }) |size| {
        const mask = try draw(gpa, cp, .{ .width = size, .height = size * 2, .line = @max(1, size / 8), .baseline = 0, .underline = 0, .strike = 0 }) orelse continue;
        gpa.free(mask.coverage);
    };
}
