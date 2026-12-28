//! Reads the keyboard layout, which a Wayland compositor sends as an XKB keymap in
//! its text format, and finds the symbols of keys. On macOS, `cocoa.zig` makes the keymap.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Keymap = @This();

arena: std.heap.ArenaAllocator,
keys: std.AutoHashMapUnmanaged(u32, Key) = .empty,

/// A character, or one of the named keys above the range of Unicode.
pub const Symbol = enum(u32) {
    none = 0,
    backspace = 0x08,
    tab = 0x09,
    enter = 0x0D,
    escape = 0x1B,
    delete = 0x7F,
    insert = 0x110000,
    home,
    end,
    page_up,
    page_down,
    up,
    down,
    left,
    right,
    f1,
    f2,
    f3,
    f4,
    f5,
    f6,
    f7,
    f8,
    f9,
    f10,
    f11,
    f12,
    keypad_begin,
    caps_lock,
    num_lock,
    scroll_lock,
    print,
    pause,
    menu,
    shift_left,
    shift_right,
    control_left,
    control_right,
    alt_left,
    alt_right,
    super_left,
    super_right,
    level3_shift,
    /// Known to be a key without a character.
    other,
    _,

    pub fn character(s: Symbol) ?u21 {
        const v = @backingInt(s);
        return if (v >= 0x20 and v < 0x110000 and v != 0x7F) @intCast(v) else null;
    }

    pub fn isModifier(s: Symbol) bool {
        const v = @backingInt(s);
        return s == .caps_lock or s == .num_lock or s == .other or
            v >= @backingInt(Symbol.shift_left) and v <= @backingInt(Symbol.level3_shift);
    }
};

/// From X11's number for a symbol, as in xkbcommon-keysyms.h, except for those
/// which stand for characters outside of Latin 1 and Unicode.
fn fromNumber(number: u32) Symbol {
    return switch (number) {
        0 => .none,
        0x20...0x7E, 0xA0...0xFF => @fromBackingInt(number),
        0x1000100...0x110FFFF => @fromBackingInt(number - 0x1000000),
        0xFF08 => .backspace,
        0xFF09, 0xFE20 => .tab,
        0xFF0D, 0xFF8D => .enter,
        0xFF1B => .escape,
        0xFFFF, 0xFF9F => .delete,
        0xFF63, 0xFF9E => .insert,
        0xFF50, 0xFF95 => .home,
        0xFF57, 0xFF9C => .end,
        0xFF55, 0xFF9A => .page_up,
        0xFF56, 0xFF9B => .page_down,
        0xFF52, 0xFF97 => .up,
        0xFF54, 0xFF99 => .down,
        0xFF51, 0xFF96 => .left,
        0xFF53, 0xFF98 => .right,
        0xFFBE...0xFFC9 => @fromBackingInt(@backingInt(Symbol.f1) + number - 0xFFBE),
        0xFF9D => .keypad_begin,
        0xFFE5 => .caps_lock,
        0xFF7F => .num_lock,
        0xFF14 => .scroll_lock,
        0xFF61 => .print,
        0xFF13 => .pause,
        0xFF67 => .menu,
        0xFFE1 => .shift_left,
        0xFFE2 => .shift_right,
        0xFFE3 => .control_left,
        0xFFE4 => .control_right,
        0xFFE7, 0xFFE9 => .alt_left,
        0xFFE8, 0xFFEA => .alt_right,
        0xFFEB => .super_left,
        0xFFEC => .super_right,
        0xFE03 => .level3_shift,
        0xFF80 => char(' '),
        0xFFAA...0xFFB9 => char("*+,-./0123456789"[number - 0xFFAA]),
        0xFFBD => char('='),
        else => .other,
    };
}

fn char(cp: u21) Symbol {
    return @fromBackingInt(cp);
}

/// The bits which the compositor sends.
pub const Modifiers = packed struct(u8) {
    shift: bool = false,
    lock: bool = false,
    control: bool = false,
    alt: bool = false,
    num: bool = false,
    mod3: bool = false,
    super: bool = false,
    mod5: bool = false,

    pub fn bits(m: Modifiers) u8 {
        return @bitCast(m);
    }
};

/// Virtual modifiers have had the same places for decades.
const modifier_names: std.StaticStringMap(Modifiers) = .initComptime(.{
    .{ "Shift", Modifiers{ .shift = true } },     .{ "Lock", Modifiers{ .lock = true } },
    .{ "Control", Modifiers{ .control = true } }, .{ "Mod1", Modifiers{ .alt = true } },
    .{ "Mod2", Modifiers{ .num = true } },        .{ "Mod3", Modifiers{ .mod3 = true } },
    .{ "Mod4", Modifiers{ .super = true } },      .{ "Mod5", Modifiers{ .mod5 = true } },
    .{ "Alt", Modifiers{ .alt = true } },         .{ "Meta", Modifiers{ .alt = true } },
    .{ "NumLock", Modifiers{ .num = true } },     .{ "Super", Modifiers{ .super = true } },
    .{ "Hyper", Modifiers{ .super = true } },     .{ "LevelThree", Modifiers{ .mod5 = true } },
    .{ "LevelFive", Modifiers{ .mod3 = true } },
});

/// Decides which of a key's symbols the modifiers choose.
pub const Type = struct {
    mask: u8 = 0,
    maps: []const Map = &.{},

    pub const Map = struct { modifiers: u8, level: usize };

    fn level(t: Type, modifiers: u8) usize {
        for (t.maps) |m| if (m.modifiers == modifiers & t.mask) return m.level;
        return 0;
    }
};

pub const Group = struct { type: Type, symbols: []const Symbol };
pub const Key = struct { groups: []const Group };

pub fn deinit(k: *Keymap) void {
    k.arena.deinit();
}

pub const Pressed = struct {
    symbol: Symbol,
    /// What the key gives without modifiers.
    base: Symbol,
    /// What it gives with only shift.
    shifted: Symbol,
};

pub fn press(k: *const Keymap, code: u32, modifiers: Modifiers, group_index: u32) ?Pressed {
    const key = k.keys.get(code) orelse return null;
    if (key.groups.len == 0) return null;
    const group = key.groups[group_index % key.groups.len];
    var symbol = pick(group, modifiers);
    if (modifiers.lock and group.type.mask & (Modifiers{ .lock = true }).bits() == 0) symbol = upper(symbol);
    return .{ .symbol = symbol, .base = pick(group, .{}), .shifted = pick(group, .{ .shift = true }) };
}

/// The key's Latin letter, for shortcuts in layouts which have none.
pub fn latin(k: *const Keymap, code: u32) ?u21 {
    const key = k.keys.get(code) orelse return null;
    for (key.groups) |group| if (pick(group, .{}).character()) |cp| if (cp < 0x80) return cp;
    return null;
}

fn pick(group: Group, modifiers: Modifiers) Symbol {
    const level = group.type.level(modifiers.bits());
    return if (level < group.symbols.len) group.symbols[level] else .none;
}

fn upper(s: Symbol) Symbol {
    const cp = s.character() orelse return s;
    return switch (cp) {
        'a'...'z', 0xE0...0xF6, 0xF8...0xFE, 'а'...'я', 'α'...'ρ', 'σ'...'ω' => char(cp - 0x20),
        'ѐ'...'џ' => char(cp - 0x50),
        0x100...0x137, 0x14A...0x177, 0x460...0x481, 0x48A...0x4BF, 0x4D0...0x52F => char(cp & ~@as(u21, 1)),
        else => s,
    };
}

fn isLetterPair(symbols: []const Symbol) bool {
    return symbols[0] != symbols[1] and upper(symbols[0]) == symbols[1];
}

// Parsing

const Error = error{InvalidKeymap} || Allocator.Error;

pub fn parse(gpa: Allocator, text: []const u8) Error!Keymap {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var k: Keymap = .{ .arena = .init(gpa) };
    errdefer k.deinit();
    var p: Reader = .{ .text = text, .tmp = scratch.allocator(), .arena = k.arena.allocator(), .keymap = &k };

    // Every line has a name, its number, and the character or 0.
    var words = std.mem.tokenizeAny(u8, @embedFile("keysyms.txt"), " \n");
    while (words.next()) |name| {
        const number = std.fmt.parseInt(u32, words.next().?, 16) catch unreachable;
        const cp = std.fmt.parseInt(u21, words.next().?, 16) catch unreachable;
        try p.numbers.put(p.tmp, name, number);
        if (cp != 0) try p.characters.put(p.tmp, number, cp);
    }
    while (p.next()) |t| {
        if (t.is("xkb_keycodes")) try p.keycodes();
        if (t.is("xkb_types")) try p.types();
        if (t.is("xkb_symbols")) try p.symbols();
    }
    if (k.keys.count() == 0) return error.InvalidKeymap;
    return k;
}

const Token = struct {
    kind: enum { word, string, key_name, sign },
    text: []const u8,

    fn is(t: Token, text: []const u8) bool {
        return t.kind != .string and std.mem.eql(u8, t.text, text);
    }
};

const Reader = struct {
    text: []const u8,
    pos: usize = 0,
    tmp: Allocator,
    arena: Allocator,
    keymap: *Keymap,
    numbers: std.StringHashMapUnmanaged(u32) = .empty,
    characters: std.AutoHashMapUnmanaged(u32, u21) = .empty,
    codes: std.StringHashMapUnmanaged(u32) = .empty,
    named_types: std.StringHashMapUnmanaged(Type) = .empty,

    fn next(p: *Reader) ?Token {
        while (p.pos < p.text.len) {
            const start = p.pos;
            const c = p.text[start];
            p.pos += 1;
            switch (c) {
                0...' ' => {},
                '/', '#' => p.pos = std.mem.findScalarPos(u8, p.text, p.pos, '\n') orelse p.text.len,
                '"' => return p.until('"', .string),
                '<' => return p.until('>', .key_name),
                'a'...'z', 'A'...'Z', '0'...'9', '_' => {
                    while (p.pos < p.text.len and (std.ascii.isAlphanumeric(p.text[p.pos]) or p.text[p.pos] == '_')) p.pos += 1;
                    return .{ .kind = .word, .text = p.text[start..p.pos] };
                },
                else => return .{ .kind = .sign, .text = p.text[start..p.pos] },
            }
        }
        return null;
    }

    fn until(p: *Reader, end: u8, kind: @FieldType(Token, "kind")) ?Token {
        const start = p.pos;
        const at = std.mem.findScalarPos(u8, p.text, start, end) orelse p.text.len;
        p.pos = @min(at + 1, p.text.len);
        return .{ .kind = kind, .text = p.text[start..at] };
    }

    fn need(p: *Reader) Error!Token {
        return p.next() orelse error.InvalidKeymap;
    }

    fn skipTo(p: *Reader, sign: []const u8) Error!void {
        while (!(try p.need()).is(sign)) {}
    }

    /// Up to and with the matching bracket, after the opening one.
    fn skipBlock(p: *Reader) Error!void {
        var depth: usize = 1;
        while (depth > 0) {
            const t = try p.need();
            if (t.is("{") or t.is("[") or t.is("(")) depth += 1;
            if (t.is("}") or t.is("]") or t.is(")")) depth -= 1;
        }
    }

    fn keycodes(p: *Reader) Error!void {
        try p.skipTo("{");
        while (true) {
            const t = try p.need();
            if (t.is("}")) return;
            if (t.is("alias")) {
                const name = try p.need();
                try p.skipTo("=");
                const target = try p.need();
                if (p.codes.get(target.text)) |code| try p.codes.put(p.tmp, name.text, code);
            } else if (t.kind == .key_name) {
                try p.skipTo("=");
                try p.codes.put(p.tmp, t.text, std.fmt.parseInt(u32, (try p.need()).text, 10) catch return error.InvalidKeymap);
            }
            try p.skipTo(";");
        }
    }

    fn types(p: *Reader) Error!void {
        try p.skipTo("{");
        while (true) {
            const t = try p.need();
            if (t.is("}")) return;
            if (!t.is("type")) {
                try p.skipTo(";");
                continue;
            }
            const name = try p.need();
            try p.skipTo("{");
            var out: Type = .{};
            var maps: std.ArrayList(Type.Map) = .empty;
            while (true) {
                const field = try p.need();
                if (field.is("}")) break;
                if (field.is("modifiers")) {
                    try p.skipTo("=");
                    out.mask = try p.modifierSet(";");
                } else if (field.is("map")) {
                    try p.skipTo("[");
                    const modifiers = try p.modifierSet("]");
                    try p.skipTo("=");
                    const level = try p.need();
                    try maps.append(p.arena, .{ .modifiers = modifiers, .level = levelNumber(level.text) });
                    try p.skipTo(";");
                } else try p.skipTo(";");
            }
            out.maps = maps.items;
            try p.named_types.put(p.tmp, name.text, out);
            try p.skipTo(";");
        }
    }

    fn levelNumber(text: []const u8) usize {
        const digits = if (std.ascii.startsWithIgnoreCase(text, "level")) text[5..] else text;
        return (std.fmt.parseInt(usize, digits, 10) catch 1) -| 1;
    }

    fn modifierSet(p: *Reader, end: []const u8) Error!u8 {
        var out: u8 = 0;
        while (true) {
            const t = try p.need();
            if (t.is(end)) return out;
            if (modifier_names.get(t.text)) |m| out |= m.bits();
        }
    }

    fn symbols(p: *Reader) Error!void {
        try p.skipTo("{");
        while (true) {
            const t = try p.need();
            if (t.is("}")) return;
            if (t.is("key")) {
                const name = try p.need();
                if (name.kind == .key_name) {
                    try p.skipTo("{");
                    const parsed = try p.key();
                    if (p.codes.get(name.text)) |code| try p.keymap.keys.put(p.arena, code, parsed);
                }
            }
            try p.skipTo(";");
        }
    }

    fn key(p: *Reader) Error!Key {
        const max_groups = 4;
        var lists: [max_groups][]const Symbol = @splat(&.{});
        var chosen: [max_groups]?Type = @splat(null);
        var count: usize = 0;
        while (true) {
            const t = try p.need();
            if (t.is("}")) break;
            if (t.is("[")) {
                const list = try p.symbolList();
                if (count < max_groups) {
                    lists[count] = list;
                    count += 1;
                }
                continue;
            }
            if (t.kind != .word) continue;
            var group: ?usize = null;
            var sign = try p.need();
            if (sign.is("[")) {
                const number = (try p.need()).text;
                const digits = if (std.ascii.startsWithIgnoreCase(number, "group")) number[5..] else number;
                group = (std.fmt.parseInt(usize, digits, 10) catch 1) -| 1;
                if (group.? >= max_groups) return error.InvalidKeymap;
                try p.skipTo("]");
                sign = try p.need();
            }
            const value = try p.need();
            if (std.ascii.eqlIgnoreCase(t.text, "type")) {
                const named_type = p.named_types.get(value.text);
                if (group) |g| chosen[g] = named_type else chosen = @splat(named_type);
            } else if (std.ascii.eqlIgnoreCase(t.text, "symbols") and value.is("[")) {
                const g = group orelse 0;
                lists[g] = try p.symbolList();
                count = @max(count, g + 1);
            } else if (value.is("[") or value.is("{")) {
                try p.skipBlock();
            }
        }
        const groups = try p.arena.alloc(Group, count);
        for (groups, lists[0..count], chosen[0..count]) |*g, list, named_type| {
            g.* = .{ .symbols = list, .type = named_type orelse p.guessType(list) };
        }
        return .{ .groups = groups };
    }

    fn symbolList(p: *Reader) Error![]const Symbol {
        var out: std.ArrayList(Symbol) = .empty;
        while (true) {
            const t = try p.need();
            if (t.is("]")) return out.items;
            if (t.is("{")) {
                // Several symbols at once, of which the first has to do.
                const first = try p.need();
                try out.append(p.arena, p.symbol(first.text));
                if (!first.is("}")) try p.skipBlock();
            } else if (t.kind == .word) try out.append(p.arena, p.symbol(t.text));
        }
    }

    fn symbol(p: *Reader, name: []const u8) Symbol {
        // Compositors may write numbers instead of names.
        const number = if (std.mem.startsWith(u8, name, "0x"))
            std.fmt.parseInt(u32, name[2..], 16) catch 0
        else if (name.len == 1)
            name[0]
        else if (p.numbers.get(name)) |n|
            n
        else if (name[0] == 'U')
            0x1000000 +| (std.fmt.parseInt(u32, name[1..], 16) catch 0)
        else
            return .other;
        if (p.characters.get(number)) |cp| return char(cp);
        return fromNumber(number);
    }

    /// Types are left out where they follow from the symbols.
    fn guessType(p: *Reader, list: []const Symbol) Type {
        const name = switch (list.len) {
            0, 1 => "ONE_LEVEL",
            2 => if (isLetterPair(list)) "ALPHABETIC" else if (isKeypad(list)) "KEYPAD" else "TWO_LEVEL",
            else => if (isLetterPair(list))
                (if (list.len >= 4 and isLetterPair(list[2..4])) "FOUR_LEVEL_ALPHABETIC" else "FOUR_LEVEL_SEMIALPHABETIC")
            else if (isKeypad(list))
                "FOUR_LEVEL_KEYPAD"
            else
                "FOUR_LEVEL",
        };
        return p.named_types.get(name) orelse .{};
    }

    fn isKeypad(list: []const Symbol) bool {
        const second = list[1].character() orelse return false;
        return list[0].character() == null and (second >= '0' and second <= '9' or second == '.' or second == ',');
    }
};

const test_keymap =
    \\xkb_keymap {
    \\xkb_keycodes "x" { minimum = 8; <AC03> = 40; <KP7> = 79; <AE02> = 11; <K1> = 12; <RALT> = 108; indicator 1 = "Caps Lock"; alias <ALGR> = <RALT>; };
    \\xkb_types "x" {
    \\  virtual_modifiers NumLock,LevelThree=0x80;
    \\  type "ONE_LEVEL" { modifiers= none; level_name[1]= "Any"; };
    \\  type "TWO_LEVEL" { modifiers= Shift; map[Shift]= 2; };
    \\  type "ALPHABETIC" { modifiers= Shift+Lock; map[Shift]= 2; map[Lock]= 2; };
    \\  type "KEYPAD" { modifiers= Shift+NumLock; map[Shift]= 2; map[NumLock]= 2; };
    \\  type "FOUR_LEVEL" { modifiers= Shift+LevelThree; map[Shift]= 2; map[LevelThree]= 3; map[Shift+LevelThree]= 4; };
    \\};
    \\xkb_compatibility "x" { interpret Any+AnyOf(all) { action= SetMods(modifiers=modMapMods,clearLocks); }; };
    \\xkb_symbols "x" {
    \\  name[1]="English";
    \\  key <AC03> { symbols[1]= [ d, D ], symbols[2]= [ Cyrillic_ve, Cyrillic_VE ] };
    \\  key <KP7> { [ KP_Home, KP_7 ] };
    \\  key <K1> { [ 0xff0d, 0x6d1, 0x100044f, U044F ] };
    \\  key <AE02> { [ 2, quotedbl, twosuperior, oneeighth ] };
    \\  key <ALGR> { type= "ONE_LEVEL", symbols[1]= [ ISO_Level3_Shift ], actions[1]= [ SetMods(modifiers=LevelThree) ] };
    \\  modifier_map Shift { <LFSH>, <RTSH> };
    \\};
    \\};
;

test parse {
    var k = try parse(std.testing.allocator, test_keymap);
    defer k.deinit();
    const expectEqual = std.testing.expectEqual;
    try expectEqual(char('d'), k.press(40, .{}, 0).?.symbol);
    try expectEqual(char('D'), k.press(40, .{ .shift = true }, 0).?.symbol);
    try expectEqual(char('D'), k.press(40, .{ .lock = true }, 0).?.symbol);
    try expectEqual(char('в'), k.press(40, .{}, 1).?.symbol);
    try expectEqual(char('В'), k.press(40, .{ .lock = true }, 1).?.symbol);
    try expectEqual('d', k.latin(40));
    try expectEqual(Symbol.home, k.press(79, .{}, 0).?.symbol);
    try expectEqual(char('7'), k.press(79, .{ .num = true }, 0).?.symbol);
    try expectEqual(char('²'), k.press(11, .{ .mod5 = true }, 0).?.symbol);
    try expectEqual(Symbol.level3_shift, k.press(108, .{ .control = true }, 0).?.symbol);
    try expectEqual(Symbol.enter, k.press(12, .{}, 0).?.symbol);
    try expectEqual(char('я'), k.press(12, .{ .shift = true }, 0).?.symbol);
    try expectEqual(char('я'), k.press(12, .{ .mod5 = true }, 0).?.symbol);
    try expectEqual(char('я'), k.press(12, .{ .mod5 = true, .shift = true }, 0).?.symbol);
    try expectEqual(null, k.press(1, .{}, 0));
}

test "damaged keymaps" {
    for (0..test_keymap.len) |n| {
        var k = parse(std.testing.allocator, test_keymap[0..n]) catch continue;
        k.deinit();
    }
}
