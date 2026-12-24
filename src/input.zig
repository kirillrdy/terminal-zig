//! Turns keys and the mouse into what programs expect to read.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Keymap = @import("Keymap.zig");
const Terminal = @import("Terminal.zig");
const Symbol = Keymap.Symbol;

pub const Key = struct {
    symbol: Symbol,
    base: Symbol,
    shifted: Symbol,
    /// The Latin letter on the key, if any.
    latin: ?u21 = null,
    modifiers: Keymap.Modifiers = .{},
    event: enum(u8) { press = 1, repeat = 2, release = 3 } = .press,
};

const Out = std.ArrayList(u8);

/// Shift, alt, control and super, plus one.
fn modifierNumber(m: Keymap.Modifiers) u8 {
    return 1 + @as(u8, @intFromBool(m.shift)) + 2 * @as(u8, @intFromBool(m.alt)) +
        4 * @as(u8, @intFromBool(m.control)) + 8 * @as(u8, @intFromBool(m.super));
}

pub fn encodeKey(gpa: Allocator, out: *Out, key: Key, flags: Terminal.KeyboardFlags, application_cursor: bool) !void {
    if (@as(u5, @bitCast(flags)) != 0) return encodeKitty(gpa, out, key, flags);
    if (key.event == .release) return;
    const m = key.modifiers;
    const number = modifierNumber(m);
    switch (key.symbol) {
        .backspace => {
            if (m.alt) try out.append(gpa, 0x1B);
            try out.append(gpa, if (m.control) 0x08 else 0x7F);
        },
        .tab => {
            if (m.alt) try out.append(gpa, 0x1B);
            try out.appendSlice(gpa, if (m.shift) "\x1b[Z" else "\t");
        },
        .enter, .escape => {
            if (m.alt) try out.append(gpa, 0x1B);
            try out.append(gpa, @intCast(@backingInt(key.symbol)));
        },
        else => {
            if (functional(key.symbol)) |f| {
                if (number > 1) {
                    try out.print(gpa, "\x1b[{d};{d}{c}", .{ f.number, number, f.final });
                } else if (f.final == '~') {
                    try out.print(gpa, "\x1b[{d}~", .{f.number});
                } else {
                    const ss3 = f.final >= 'P' or application_cursor;
                    try out.appendSlice(gpa, &.{ 0x1B, if (ss3) 'O' else '[', f.final });
                }
                return;
            }
            const cp = key.symbol.character() orelse return;
            if (m.alt) try out.append(gpa, 0x1B);
            if (m.control) {
                const c = if (cp < 0x80) cp else key.latin orelse cp;
                if (controlCharacter(c)) |b| return out.append(gpa, b);
            }
            try appendUtf8(gpa, out, cp);
        },
    }
}

fn controlCharacter(cp: u21) ?u8 {
    return switch (cp) {
        '@'...'_', 'a'...'z' => @intCast(cp & 0x1F),
        ' ', '2', '`' => 0,
        '3'...'7' => @intCast(cp - '3' + 0x1B),
        '8', '?' => 0x7F,
        '/' => 0x1F,
        else => null,
    };
}

const Functional = struct { number: u8, final: u8 };

fn functional(s: Symbol) ?Functional {
    const number: u8, const final: u8 = switch (s) {
        .up => .{ 1, 'A' },
        .down => .{ 1, 'B' },
        .right => .{ 1, 'C' },
        .left => .{ 1, 'D' },
        .keypad_begin => .{ 1, 'E' },
        .end => .{ 1, 'F' },
        .home => .{ 1, 'H' },
        .insert => .{ 2, '~' },
        .delete => .{ 3, '~' },
        .page_up => .{ 5, '~' },
        .page_down => .{ 6, '~' },
        .f1 => .{ 1, 'P' },
        .f2 => .{ 1, 'Q' },
        .f3 => .{ 1, 'R' },
        .f4 => .{ 1, 'S' },
        .f5 => .{ 15, '~' },
        .f6 => .{ 17, '~' },
        .f7 => .{ 18, '~' },
        .f8 => .{ 19, '~' },
        .f9 => .{ 20, '~' },
        .f10 => .{ 21, '~' },
        .f11 => .{ 23, '~' },
        .f12 => .{ 24, '~' },
        else => return null,
    };
    return .{ .number = number, .final = final };
}

/// https://sw.kovidgoyal.net/kitty/keyboard-protocol/
fn encodeKitty(gpa: Allocator, out: *Out, key: Key, flags: Terminal.KeyboardFlags) !void {
    if (key.event == .release and !flags.events) return;
    const m = key.modifiers;
    const number = modifierNumber(m);
    const event: ?u8 = if (flags.events and key.event != .press) @backingInt(key.event) else null;

    if (functional(key.symbol)) |found| {
        // This would look like a report of where the cursor is.
        const f: Functional = if (key.symbol == .f3) .{ .number = 13, .final = '~' } else found;
        if (number == 1 and event == null) {
            if (f.final == '~') return out.print(gpa, "\x1b[{d}~", .{f.number});
            return out.print(gpa, "\x1b[{c}", .{f.final});
        }
        try out.print(gpa, "\x1b[{d};{d}", .{ f.number, number });
        if (event) |e| try out.print(gpa, ":{d}", .{e});
        return out.append(gpa, f.final);
    }

    const only_shift = !m.alt and !m.control and !m.super;
    const text = if (only_shift) key.symbol.character() else null;
    var code: u32 = undefined;
    switch (key.symbol) {
        .enter, .tab, .backspace => {
            code = if (key.symbol == .backspace) 127 else @backingInt(key.symbol);
            if (!flags.all) {
                if (key.event == .release) return;
                if (number == 1) return out.append(gpa, @intCast(code));
            }
        },
        .escape => code = 27,
        else => {
            if (key.symbol.character()) |cp| {
                if (!flags.all and text != null) {
                    if (key.event == .release) return;
                    return appendUtf8(gpa, out, cp);
                }
                code = key.base.character() orelse cp;
            } else {
                if (key.symbol.isModifier() and !flags.all) return;
                code = privateCode(key.symbol) orelse return;
            }
        },
    }

    try out.print(gpa, "\x1b[{d}", .{code});
    if (flags.alternates) {
        const shifted = if (m.shift) key.shifted.character() else null;
        const latin = if (key.latin != null and key.latin.? != code and code >= 0x80 and code < 57344) key.latin else null;
        if (shifted != null and shifted.? != code) try out.print(gpa, ":{d}", .{shifted.?}) else if (latin != null) try out.append(gpa, ':');
        if (latin) |l| try out.print(gpa, ":{d}", .{l});
    }
    const with_text = flags.text and flags.all and text != null and key.event != .release;
    if (number > 1 or event != null or with_text) try out.append(gpa, ';');
    if (number > 1 or event != null) try out.print(gpa, "{d}", .{number});
    if (event) |e| try out.print(gpa, ":{d}", .{e});
    if (with_text) try out.print(gpa, ";{d}", .{text.?});
    try out.append(gpa, 'u');
}

fn privateCode(s: Symbol) ?u32 {
    return switch (s) {
        .caps_lock => 57358,
        .scroll_lock => 57359,
        .num_lock => 57360,
        .print => 57361,
        .pause => 57362,
        .menu => 57363,
        .shift_left => 57441,
        .control_left => 57442,
        .alt_left => 57443,
        .super_left => 57444,
        .shift_right => 57447,
        .control_right => 57448,
        .alt_right => 57449,
        .super_right => 57450,
        .level3_shift => 57453,
        else => null,
    };
}

fn appendUtf8(gpa: Allocator, out: *Out, cp: u21) !void {
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch return;
    try out.appendSlice(gpa, buf[0..n]);
}

pub const Mouse = struct {
    /// 0 to 2 for buttons, 3 for none, and 64 to 67 for wheels.
    button: u8,
    action: enum { press, release, move },
    x: usize,
    y: usize,
    modifiers: Keymap.Modifiers,
};

pub fn encodeMouse(gpa: Allocator, out: *Out, mouse: Mouse, modes: Terminal.Modes) !void {
    const wanted = switch (mouse.action) {
        .press => modes.mouse != .off,
        .release => modes.mouse != .off and modes.mouse != .press,
        .move => modes.mouse == .motion or modes.mouse == .drag and mouse.button != 3,
    };
    if (!wanted) return;
    var code: usize = mouse.button;
    if (mouse.action == .move) code += 32;
    if (modes.mouse != .press) {
        if (mouse.modifiers.shift) code += 4;
        if (mouse.modifiers.alt) code += 8;
        if (mouse.modifiers.control) code += 16;
    }
    if (modes.mouse_sgr) {
        const final: u8 = if (mouse.action == .release) 'm' else 'M';
        return out.print(gpa, "\x1b[<{d};{d};{d}{c}", .{ code, mouse.x + 1, mouse.y + 1, final });
    }
    if (mouse.action == .release) code |= 3;
    if (mouse.x > 222 or mouse.y > 222) return;
    try out.appendSlice(gpa, &.{ 0x1B, '[', 'M', @intCast(32 + code), @intCast(33 + mouse.x), @intCast(33 + mouse.y) });
}

fn expectKey(expected: []const u8, key: Key, flags: u5) !void {
    const gpa = std.testing.allocator;
    var out: Out = .empty;
    defer out.deinit(gpa);
    try encodeKey(gpa, &out, key, @bitCast(flags), false);
    try std.testing.expectEqualStrings(expected, out.items);
}

fn letter(cp: u21, m: Keymap.Modifiers) Key {
    const s: Symbol = @fromBackingInt(cp);
    const upper: Symbol = @fromBackingInt(if (cp >= 'a' and cp <= 'z') cp - 32 else cp);
    return .{ .symbol = if (m.shift) upper else s, .base = s, .shifted = upper, .modifiers = m, .latin = if (cp < 0x80) cp else 'c' };
}

fn special(s: Symbol, m: Keymap.Modifiers) Key {
    return .{ .symbol = s, .base = s, .shifted = s, .modifiers = m };
}

test "legacy keys" {
    try expectKey("a", letter('a', .{}), 0);
    try expectKey("A", letter('a', .{ .shift = true }), 0);
    try expectKey("\x03", letter('c', .{ .control = true }), 0);
    try expectKey("\x03", letter('с', .{ .control = true }), 0); // Cyrillic
    try expectKey("\x1bb", letter('b', .{ .alt = true }), 0);
    try expectKey("я", letter('я', .{}), 0);
    try expectKey("\x7f", special(.backspace, .{}), 0);
    try expectKey("\x1b[Z", special(.tab, .{ .shift = true }), 0);
    try expectKey("\x1b[A", special(.up, .{}), 0);
    try expectKey("\x1b[1;5C", special(.right, .{ .control = true }), 0);
    try expectKey("\x1bOP", special(.f1, .{}), 0);
    try expectKey("\x1b[3~", special(.delete, .{}), 0);
    try expectKey("\x1b[15;2~", special(.f5, .{ .shift = true }), 0);
}

test "kitty keys" {
    try expectKey("a", letter('a', .{}), 1);
    try expectKey("A", letter('a', .{ .shift = true }), 1);
    try expectKey("\x1b[99;5u", letter('c', .{ .control = true }), 1);
    try expectKey("\x1b[99;6u", letter('c', .{ .control = true, .shift = true }), 1);
    try expectKey("\r", special(.enter, .{}), 1);
    try expectKey("\x1b[13;2u", special(.enter, .{ .shift = true }), 1);
    try expectKey("\x1b[27u", special(.escape, .{}), 1);
    try expectKey("\x1b[97u", letter('a', .{}), 8);
    try expectKey("\x1b[97:65;2;65u", letter('a', .{ .shift = true }), 0b11100);
    try expectKey("\x1b[1089::99;5u", letter('с', .{ .control = true }), 5);
    var released = special(.up, .{});
    released.event = .release;
    try expectKey("\x1b[1;1:3A", released, 3);
    try expectKey("", released, 1);
}

test "mouse" {
    const gpa = std.testing.allocator;
    var out: Out = .empty;
    defer out.deinit(gpa);
    const click: Mouse = .{ .button = 0, .action = .press, .x = 4, .y = 2, .modifiers = .{ .control = true } };
    try encodeMouse(gpa, &out, click, .{});
    try encodeMouse(gpa, &out, click, .{ .mouse = .click, .mouse_sgr = true });
    try encodeMouse(gpa, &out, click, .{ .mouse = .click });
    try std.testing.expectEqualStrings("\x1b[<16;5;3M\x1b[M0%#", out.items);
}
