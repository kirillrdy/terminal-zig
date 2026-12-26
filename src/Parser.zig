//! Splits a terminal's input into text, control characters and escape
//! sequences, after the state machine at https://vt100.net/emu/dec_ansi_parser.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Parser = @This();

gpa: Allocator,
state: State = .ground,
csi: Csi = .{},
intermediate: u8 = 0,
string: std.ArrayList(u8) = .empty,
/// Of an unfinished UTF-8 sequence.
utf8: struct { left: u8 = 0, cp: u21 = 0, least: u21 = 0 } = .{},

const State = enum { ground, escape, csi, csi_ignore, osc, dcs, apc, ignored_string, osc_escape, dcs_escape, apc_escape, ignored_escape };

const max_string = 16 << 20;

pub const Csi = struct {
    /// One of `<=>?`, or 0.
    private: u8 = 0,
    intermediate: u8 = 0,
    final: u8 = 0,
    params: [max]u16 = @splat(0),
    len: usize = 0,
    /// Which parameters follow a colon.
    colons: u32 = 0,

    const max = 32;

    /// A parameter, where missing and 0 both mean the default.
    pub fn get(c: *const Csi, i: usize, default: u16) u16 {
        return if (i < c.len and c.params[i] != 0) c.params[i] else default;
    }

    pub fn isColon(c: *const Csi, i: usize) bool {
        return i < c.len and c.colons >> @intCast(i) & 1 != 0;
    }
};

pub fn deinit(p: *Parser) void {
    p.string.deinit(p.gpa);
}

pub fn feed(p: *Parser, handler: anytype, bytes: []const u8) !void {
    var i: usize = 0;
    while (i < bytes.len) {
        if (p.state == .ground and p.utf8.left == 0) {
            const n = printable(bytes[i..]);
            if (n > 0) {
                try handler.printAscii(bytes[i..][0..n]);
                i += n;
                continue;
            }
        } else if (p.state == .apc) {
            // Pictures are long.
            const start = i;
            while (i < bytes.len and bytes[i] >= 0x20) i += 1;
            const room = max_string - p.string.items.len;
            try p.string.appendSlice(p.gpa, bytes[start..i][0..@min(room, i - start)]);
            if (i == bytes.len) break;
        }
        try p.byte(handler, bytes[i]);
        i += 1;
    }
}

fn printable(bytes: []const u8) usize {
    const size = 32;
    const V = @Vector(size, u8);
    var i: usize = 0;
    while (i + size <= bytes.len) : (i += size) {
        const v: V = bytes[i..][0..size].*;
        if (!@reduce(.And, v -% @as(V, @splat(0x20)) < @as(V, @splat(0x5F)))) break;
    }
    while (i < bytes.len and bytes[i] -% 0x20 < 0x5F) i += 1;
    return i;
}

fn byte(p: *Parser, h: anytype, c: u8) !void {
    switch (p.state) {
        .osc, .dcs, .apc, .ignored_string => return p.stringByte(h, c),
        .osc_escape, .dcs_escape, .apc_escape, .ignored_escape => {
            const ended = p.state;
            p.state = .escape;
            p.intermediate = 0;
            switch (ended) {
                .osc_escape => try h.osc(p.string.items),
                .dcs_escape => if (c == '\\') try h.dcs(p.string.items),
                .apc_escape => if (c == '\\') try h.apc(p.string.items),
                else => {},
            }
        },
        else => {},
    }
    if (p.utf8.left > 0 and (c & 0xC0 != 0x80)) {
        p.utf8.left = 0;
        try h.print(0xFFFD);
    }
    switch (c) {
        0x1B => {
            p.state = .escape;
            p.intermediate = 0;
            return;
        },
        0x18, 0x1A => {
            p.state = .ground;
            return;
        },
        0...0x17, 0x19, 0x1C...0x1F => return h.control(c),
        else => {},
    }
    switch (p.state) {
        .ground => try p.text(h, c),
        .escape => switch (c) {
            0x20...0x2F => p.intermediate = c,
            0x7F => {},
            else => {
                p.state = .ground;
                if (p.intermediate == 0) switch (c) {
                    '[' => {
                        p.state = .csi;
                        p.csi = .{};
                        return;
                    },
                    ']', 'P', 'X', '^', '_' => {
                        p.state = switch (c) {
                            ']' => .osc,
                            'P' => .dcs,
                            '_' => .apc,
                            else => .ignored_string,
                        };
                        p.string.clearRetainingCapacity();
                        return;
                    },
                    else => {},
                };
                if (c < 0x7F) try h.escape(p.intermediate, c);
            },
        },
        .csi => {
            const s = &p.csi;
            switch (c) {
                '0'...'9' => {
                    if (s.len == 0) s.len = 1;
                    const v = &s.params[s.len - 1];
                    v.* = v.* *| 10 +| (c - '0');
                },
                ':', ';' => {
                    if (s.len == 0) s.len = 1;
                    if (s.len == Csi.max) {
                        p.state = .csi_ignore;
                        return;
                    }
                    if (c == ':') s.colons |= @as(u32, 1) << @intCast(s.len);
                    s.len += 1;
                },
                '<'...'?' => s.private = c,
                0x20...0x2F => s.intermediate = c,
                0x40...0x7E => {
                    p.state = .ground;
                    s.final = c;
                    try h.csi(s);
                },
                else => {},
            }
        },
        .csi_ignore => if (c >= 0x40 and c <= 0x7E) {
            p.state = .ground;
        },
        else => unreachable,
    }
}

fn stringByte(p: *Parser, h: anytype, c: u8) !void {
    switch (c) {
        0x1B => p.state = switch (p.state) {
            .osc => .osc_escape,
            .dcs => .dcs_escape,
            .apc => .apc_escape,
            else => .ignored_escape,
        },
        0x18, 0x1A => p.state = .ground,
        0x07 => if (p.state == .osc) {
            p.state = .ground;
            try h.osc(p.string.items);
        },
        else => if (p.state != .ignored_string and p.string.items.len < max_string) {
            try p.string.append(p.gpa, c);
        },
    }
}

fn text(p: *Parser, h: anytype, c: u8) !void {
    const u = &p.utf8;
    if (u.left > 0) {
        u.cp = u.cp << 6 | (c & 0x3F);
        u.left -= 1;
        if (u.left > 0) return;
        const valid = u.cp >= u.least and (u.cp < 0xD800 or u.cp > 0xDFFF) and u.cp <= 0x10FFFF;
        return h.print(if (valid) u.cp else 0xFFFD);
    }
    switch (c) {
        0x20...0x7E => try h.print(c),
        0x7F => {},
        0xC2...0xDF => u.* = .{ .left = 1, .cp = c & 0x1F, .least = 0x80 },
        0xE0...0xEF => u.* = .{ .left = 2, .cp = c & 0xF, .least = 0x800 },
        0xF0...0xF4 => u.* = .{ .left = 3, .cp = c & 0x7, .least = 0x10000 },
        else => try h.print(0xFFFD),
    }
}

const Recorder = struct {
    out: std.ArrayList(u8) = .empty,
    fn add(r: *Recorder, comptime format: []const u8, args: anytype) !void {
        const s = try std.fmt.allocPrint(std.testing.allocator, format, args);
        defer std.testing.allocator.free(s);
        try r.out.appendSlice(std.testing.allocator, s);
    }
    fn printAscii(r: *Recorder, s: []const u8) !void {
        try r.add("{s}", .{s});
    }
    fn print(r: *Recorder, cp: u21) !void {
        try r.add("{u}", .{cp});
    }
    fn control(r: *Recorder, c: u8) !void {
        try r.add("<{x}>", .{c});
    }
    fn escape(r: *Recorder, i: u8, c: u8) !void {
        try r.add("<esc {d} {c}>", .{ i, c });
    }
    fn csi(r: *Recorder, s: *const Csi) !void {
        try r.add("<{d} {any} {b} {d} {c}>", .{ s.private, s.params[0..s.len], s.colons, s.intermediate, s.final });
    }
    fn osc(r: *Recorder, s: []const u8) !void {
        try r.add("<osc {s}>", .{s});
    }
    fn dcs(r: *Recorder, s: []const u8) !void {
        try r.add("<dcs {s}>", .{s});
    }
    fn apc(r: *Recorder, s: []const u8) !void {
        try r.add("<apc {s}>", .{s});
    }
};

test feed {
    const cases = [_][2][]const u8{
        .{ "a\r\nb", "a<d><a>b" },
        .{ "\x1b[?25h", "<63 { 25 } 0 0 h>" },
        .{ "\x1b[38:2::1;4m", "<0 { 38, 2, 0, 1, 4 } 1110 0 m>" },
        .{ "\x1b[2 q\x1b[H", "<0 { 2 } 0 32 q><0 {  } 0 0 H>" },
        .{ "\x1b]0;hé\x07x", "<osc 0;hé>x" },
        .{ "\x1b]0;a\x1b\\x\x1bPq\x1b\\", "<osc 0;a><esc 0 \\>x<dcs q><esc 0 \\>" },
        .{ "\x1b_Ga=q;AA\x1b\\ok", "<apc Ga=q;AA><esc 0 \\>ok" },
        .{ "\x1b^secret\x1b\\ok", "<esc 0 \\>ok" },
        .{ "\x1b(0é漢🚀", "<esc 40 0>é漢🚀" },
        .{ "\xc3(\xff\xe0\x80\x80", "\u{FFFD}(\u{FFFD}\u{FFFD}" },
        .{ "\x1b[3\x181", "1" },
    };
    for (cases) |case| for ([_]bool{ false, true }) |split| {
        var p: Parser = .{ .gpa = std.testing.allocator };
        defer p.deinit();
        var r: Recorder = .{};
        defer r.out.deinit(std.testing.allocator);
        if (split) {
            for (case[0]) |c| try p.feed(&r, &.{c});
        } else try p.feed(&r, case[0]);
        try std.testing.expectEqualStrings(case[1], r.out.items);
    };
}
