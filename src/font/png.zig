//! Decodes PNG images, other than interlaced ones.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Image = struct {
    width: usize,
    height: usize,
    /// Red, green, blue, alpha.
    pixels: []const [4]u8,
    /// From one row to the next, or 0 when it is the width.
    stride: usize = 0,

    /// Shares the pixels.
    pub fn part(m: Image, x: usize, y: usize, width: usize, height: usize) Image {
        const stride = if (m.stride == 0) m.width else m.stride;
        return .{ .width = width, .height = height, .pixels = m.pixels[y * stride + x ..], .stride = stride };
    }

    /// Averages the area under each new pixel. The result has premultiplied alpha.
    pub fn resized(m: Image, gpa: Allocator, width: usize, height: usize) Allocator.Error!Image {
        const pixels = try gpa.alloc([4]u8, width * height);
        const stride = if (m.stride == 0) m.width else m.stride;
        for (0..height) |y| for (0..width) |x| {
            const top = y * m.height / height;
            const bottom = @max(top + 1, (y + 1) * m.height / height);
            const left = x * m.width / width;
            const right = @max(left + 1, (x + 1) * m.width / width);
            var sum: @Vector(4, u64) = @splat(0);
            for (top..bottom) |sy| for (m.pixels[sy * stride ..][left..right]) |p| {
                const a: u32 = p[3];
                sum += .{ p[0] * a / 255, p[1] * a / 255, p[2] * a / 255, a };
            };
            const count: u64 = (bottom - top) * (right - left);
            pixels[y * width + x] = @as(@Vector(4, u8), @intCast(sum / @as(@Vector(4, u64), @splat(count))));
        };
        return .{ .width = width, .height = height, .pixels = pixels };
    }
};

pub const Error = error{UnsupportedPng} || Allocator.Error;

const max_size = 16384;
const max_pixels = 80 << 20;
const signature = "\x89PNG\r\n\x1a\n";

pub fn decode(arena: Allocator, data: []const u8) Error!Image {
    if (!std.mem.startsWith(u8, data, signature)) return error.UnsupportedPng;
    var width: usize = 0;
    var height: usize = 0;
    var depth: usize = 0;
    var channels: usize = 0;
    var palette: ?[256][4]u8 = null;
    var compressed: std.ArrayList(u8) = .empty;
    var pos: usize = signature.len;
    while (pos + 12 <= data.len) {
        const len = std.mem.readInt(u32, data[pos..][0..4], .big);
        if (len > data.len - pos - 12) break;
        const tag = data[pos + 4 ..][0..4];
        const body = data[pos + 8 ..][0..len];
        pos += 12 + len;
        if (std.mem.eql(u8, tag, "IHDR")) {
            if (len < 13 or body[12] != 0) return error.UnsupportedPng;
            width = std.mem.readInt(u32, body[0..4], .big);
            height = std.mem.readInt(u32, body[4..8], .big);
            depth = body[8];
            channels = switch (body[9]) {
                0, 3 => 1,
                2 => 3,
                4 => 2,
                6 => 4,
                else => return error.UnsupportedPng,
            };
            if (body[9] == 3) palette = @splat(.{ 0, 0, 0, 255 });
        } else if (std.mem.eql(u8, tag, "PLTE")) {
            if (palette) |*p| for (0..@min(256, len / 3)) |i| {
                p[i][0..3].* = body[i * 3 ..][0..3].*;
            };
        } else if (std.mem.eql(u8, tag, "tRNS")) {
            if (palette) |*p| for (body[0..@min(256, len)], 0..) |a, i| {
                p[i][3] = a;
            };
        } else if (std.mem.eql(u8, tag, "IDAT")) try compressed.appendSlice(arena, body);
    }
    if (width == 0 or height == 0 or width > max_size or height > max_size or width * height > max_pixels) return error.UnsupportedPng;
    const packs = channels == 1 and (depth == 1 or depth == 2 or depth == 4);
    if (depth != 8 and depth != 16 and !packs) return error.UnsupportedPng;

    var input: std.Io.Reader = .fixed(compressed.items);
    const window = try arena.alloc(u8, std.compress.flate.max_window_len);
    var inflate: std.compress.flate.Decompress = .init(&input, .zlib, window);
    const pixels = try arena.alloc([4]u8, width * height);
    const row_bytes = (width * channels * depth + 7) / 8;
    var row = try arena.alloc(u8, row_bytes);
    var above = try arena.alloc(u8, row_bytes);
    @memset(above, 0);
    for (0..height) |y| {
        const filter = inflate.reader.takeByte() catch return error.UnsupportedPng;
        inflate.reader.readSliceAll(row) catch return error.UnsupportedPng;
        unfilter(filter, row, above, channels * @max(1, depth / 8));
        for (pixels[y * width ..][0..width], 0..) |*out, x| {
            const s = row[x * channels * depth / 8 ..];
            // Only the high byte of each channel matters.
            out.* = if (depth == 16) switch (channels) {
                1 => .{ s[0], s[0], s[0], 255 },
                2 => .{ s[0], s[0], s[0], s[2] },
                3 => .{ s[0], s[2], s[4], 255 },
                else => .{ s[0], s[2], s[4], s[6] },
            } else switch (channels) {
                1 => blk: {
                    const mask = (@as(u16, 1) << @intCast(depth)) - 1;
                    const v = s[0] >> @intCast(8 - depth - x * depth % 8) & @as(u8, @intCast(mask));
                    if (palette) |p| break :blk p[v];
                    const gray: u8 = @intCast(v * 255 / mask);
                    break :blk .{ gray, gray, gray, 255 };
                },
                2 => .{ s[0], s[0], s[0], s[1] },
                3 => .{ s[0], s[1], s[2], 255 },
                else => s[0..4].*,
            };
        }
        std.mem.swap([]u8, &row, &above);
    }
    return .{ .width = width, .height = height, .pixels = pixels };
}

fn unfilter(filter: u8, row: []u8, above: []const u8, step: usize) void {
    for (row, above, 0..) |*b, up, i| {
        const left: u8 = if (i >= step) row[i - step] else 0;
        const corner: u8 = if (i >= step) above[i - step] else 0;
        b.* +%= switch (filter) {
            1 => left,
            2 => up,
            3 => @intCast((@as(u16, left) + up) / 2),
            4 => paeth(left, up, corner),
            else => 0,
        };
    }
}

fn paeth(left: i32, up: i32, corner: i32) u8 {
    const estimate = left + up - corner;
    const dl = @abs(estimate - left);
    const du = @abs(estimate - up);
    const dc = @abs(estimate - corner);
    return @intCast(if (dl <= du and dl <= dc) left else if (du <= dc) up else corner);
}
