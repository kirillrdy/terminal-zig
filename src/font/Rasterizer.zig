//! Turns outlines into masks. Every line adds the area to its right to an
//! accumulator, as in https://github.com/raphlinus/font-rs.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Rasterizer = @This();

pub const Point = @Vector(2, f32);

pub const Mask = struct {
    left: i32 = 0,
    top: i32 = 0,
    width: usize = 0,
    height: usize = 0,
    coverage: []u8 = &.{},
};

arena: Allocator,
transform: Transform = .{},
lines: std.ArrayList([2]Point) = .empty,
start: Point = .{ 0, 0 },
at: Point = .{ 0, 0 },

/// From font units, where y points up, to pixels, where it points down.
pub const Transform = struct {
    scale: Point = .{ 1, 1 },
    origin: Point = .{ 0, 0 },
    slant: f32 = 0,

    fn apply(t: Transform, p: Point) Point {
        return t.origin + Point{ (p[0] + p[1] * t.slant) * t.scale[0], -p[1] * t.scale[1] };
    }
};

pub fn moveTo(r: *Rasterizer, p: Point) !void {
    try r.close();
    r.at = r.transform.apply(p);
    r.start = r.at;
}

pub fn lineTo(r: *Rasterizer, p: Point) !void {
    try r.segment(r.transform.apply(p));
}

pub fn quadTo(r: *Rasterizer, control: Point, end: Point) !void {
    const a = r.at;
    const b = r.transform.apply(control);
    const c = r.transform.apply(end);
    const n = steps(a - b - b + c);
    for (1..n + 1) |i| {
        const t = fraction(i, n);
        try r.segment(mix(mix(a, b, t), mix(b, c, t), t));
    }
}

pub fn cubicTo(r: *Rasterizer, control1: Point, control2: Point, end: Point) !void {
    const a = r.at;
    const b = r.transform.apply(control1);
    const c = r.transform.apply(control2);
    const d = r.transform.apply(end);
    const n = steps(@max(@abs(a - b - b + c), @abs(b - c - c + d)) * @as(Point, @splat(3)));
    for (1..n + 1) |i| {
        const t = fraction(i, n);
        const middle = mix(b, c, t);
        try r.segment(mix(mix(mix(a, b, t), middle, t), mix(middle, mix(c, d, t), t), t));
    }
}

pub fn close(r: *Rasterizer) !void {
    if (@reduce(.Or, r.at != r.start)) try r.segment(r.start);
}

fn segment(r: *Rasterizer, to: Point) !void {
    try r.lines.append(r.arena, .{ r.at, to });
    r.at = to;
}

fn steps(bend: Point) usize {
    const n = @sqrt(@max(@abs(bend[0]), @abs(bend[1])) * 2);
    return if (n < 64) @as(usize, @intFromFloat(n)) + 1 else 64;
}

fn fraction(i: usize, n: usize) f32 {
    return @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
}

fn mix(a: Point, b: Point, t: f32) Point {
    return a + (b - a) * @as(Point, @splat(t));
}

pub fn finish(r: *Rasterizer, gpa: Allocator) !Mask {
    try r.close();
    if (r.lines.items.len == 0) return .{};
    var min = r.lines.items[0][0];
    var max = min;
    for (r.lines.items) |l| {
        min = @min(min, l[0], l[1]);
        max = @max(max, l[0], l[1]);
    }
    const limit: Point = @splat(8192);
    if (!@reduce(.And, @abs(min) < limit) or !@reduce(.And, @abs(max) < limit)) return .{};
    const corner = @floor(min);
    const size = @ceil(max) - corner;
    const width: usize = @intFromFloat(size[0]);
    const height: usize = @intFromFloat(size[1]);
    if (width == 0 or height == 0) return .{};

    const stride = width + 2;
    const area = try r.arena.alloc(f32, stride * height);
    @memset(area, 0);
    for (r.lines.items) |l| accumulate(area, stride, height, l[0] - corner, l[1] - corner);

    const coverage = try gpa.alloc(u8, width * height);
    for (0..height) |y| {
        var sum: f32 = 0;
        for (coverage[y * width ..][0..width], area[y * stride ..][0..width]) |*out, delta| {
            sum += delta;
            out.* = @intFromFloat(@min(@abs(sum), 1) * 255 + 0.5);
        }
    }
    return .{ .left = @intFromFloat(corner[0]), .top = @intFromFloat(corner[1]), .width = width, .height = height, .coverage = coverage };
}

fn accumulate(area: []f32, stride: usize, height: usize, from: Point, to: Point) void {
    if (from[1] == to[1]) return;
    const direction: f32 = if (from[1] < to[1]) 1 else -1;
    const upper, const lower = if (from[1] < to[1]) .{ from, to } else .{ to, from };
    const slope = (lower[0] - upper[0]) / (lower[1] - upper[1]);
    const right_edge: f32 = @floatFromInt(stride - 2);
    var x = upper[0];
    const first: usize = @intFromFloat(upper[1]);
    const last = @min(height, @as(usize, @intFromFloat(@ceil(lower[1]))));
    for (first..last) |y| {
        const row = area[y * stride ..][0..stride];
        const top: f32 = @floatFromInt(y);
        const dy = @min(top + 1, lower[1]) - @max(top, upper[1]);
        const next = std.math.clamp(x + slope * dy, 0, right_edge);
        const d = dy * direction;
        const x0 = @min(x, next);
        const x1 = @max(x, next);
        const i: usize = @intFromFloat(x0);
        const end: usize = @intFromFloat(@ceil(x1));
        const left: f32 = @floatFromInt(i);
        if (end <= i + 1) {
            const middle = (x0 + x1) / 2 - left;
            row[i] += d * (1 - middle);
            row[i + 1] += d * middle;
        } else {
            // The area between the line and each pixel's right edge.
            const per_pixel = 1 / (x1 - x0);
            var area_before: f32 = 0;
            var covered_before: f32 = 0;
            for (i..end + 1) |k| {
                const edge = @as(f32, @floatFromInt(k + 1)) - x0;
                const beyond = @max(0, @as(f32, @floatFromInt(k + 1)) - x1);
                const total = per_pixel * (edge * edge - beyond * beyond) / 2;
                const covered = total - area_before;
                row[k] += d * (covered - covered_before);
                area_before = total;
                covered_before = covered;
            }
        }
        x = next;
    }
}

test "coverage" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var square: Rasterizer = .{ .arena = arena };
    try square.moveTo(.{ 0.5, 0 });
    try square.lineTo(.{ 2, 0 });
    try square.lineTo(.{ 2, 2 });
    try square.lineTo(.{ 0.5, 2 });
    const a = try square.finish(arena);
    try std.testing.expectEqualSlices(u8, &.{ 128, 255, 128, 255 }, a.coverage);
    try std.testing.expectEqual(-2, a.top);

    var triangle: Rasterizer = .{ .arena = arena };
    try triangle.moveTo(.{ 0, 0 });
    try triangle.lineTo(.{ 4, 0 });
    try triangle.lineTo(.{ 0, 1 });
    const b = try triangle.finish(arena);
    try std.testing.expectEqualSlices(u8, &.{ 223, 159, 96, 32 }, b.coverage);
}
