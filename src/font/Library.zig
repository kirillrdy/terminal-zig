//! Finds fonts, and draws characters with whichever has them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const builtin = @import("builtin");
const posix = std.posix;
const system = posix.system;
const config = @import("../config.zig");
const unicode = @import("../unicode.zig");
const Face = @import("Face.zig");
const Rasterizer = @import("Rasterizer.zig");
const png = @import("png.zig");
const sprites = @import("sprites.zig");

const Library = @This();

gpa: Allocator,
io: Io,
/// Holds what is kept until exit.
arena: std.heap.ArenaAllocator,
/// Holds what depends on the size.
glyph_arena: std.heap.ArenaAllocator,
fonts: std.ArrayList(Font) = .empty,
family: []const u8,
fallbacks: std.AutoHashMapUnmanaged(Character, ?usize) = .empty,
glyphs: std.AutoHashMapUnmanaged(Character, Glyph) = .empty,
metrics: Metrics = undefined,
size: f32 = 0,

const Font = struct {
    path: [:0]const u8,
    member: usize,
    family: []const u8,
    weight: u16,
    italic: bool,
    face: union(enum) { unloaded, failed, loaded: Face } = .unloaded,
};

/// In pixels.
pub const Metrics = struct {
    width: usize,
    height: usize,
    baseline: usize,
    /// Of underlines and drawn boxes.
    line: usize,
    underline: usize,
    strike: usize,
};

/// Something to draw in one cell, or two when `wide`.
pub const Character = packed struct(u64) {
    cp: u21,
    /// A hash of the characters which combine with it.
    cluster: u40 = 0,
    bold: bool = false,
    italic: bool = false,
    wide: bool = false,
};

pub const Glyph = struct {
    mask: Rasterizer.Mask = .{},
    /// If there is one, it is used instead of the mask, with the same bounds.
    picture: ?[]const [4]u8 = null,
};

pub fn init(gpa: Allocator, io: Io, environ: *const std.process.Environ.Map, family: ?[]const u8) !Library {
    var lib: Library = .{ .gpa = gpa, .io = io, .arena = .init(gpa), .glyph_arena = .init(gpa), .family = "" };
    errdefer lib.deinit();
    try lib.scan(environ);
    lib.family = try lib.chooseFamily(family);
    return lib;
}

pub fn deinit(lib: *Library) void {
    lib.fonts.deinit(lib.gpa);
    lib.fallbacks.deinit(lib.gpa);
    lib.glyphs.deinit(lib.gpa);
    lib.arena.deinit();
    lib.glyph_arena.deinit();
}

// Finding fonts

fn chooseFamily(lib: *Library, wanted: ?[]const u8) ![]const u8 {
    if (wanted) |name| {
        const lower = try std.ascii.allocLowerString(lib.arena.allocator(), name);
        return if (lib.match(lower, false, false) != null) lower else error.FontNotFound;
    }
    for (config.fonts) |name| if (lib.match(name, false, false) != null) return name;
    for (0..lib.fonts.items.len) |i| {
        const font = &lib.fonts.items[i];
        if (std.mem.find(u8, font.family, "mono") != null and lib.load(i) != null) return font.family;
    }
    return error.FontNotFound;
}

/// Looks where fontconfig would, or where macOS keeps fonts.
fn scan(lib: *Library, environ: *const std.process.Environ.Map) !void {
    var scratch: std.heap.ArenaAllocator = .init(lib.gpa);
    defer scratch.deinit();
    const tmp = scratch.allocator();

    var dirs: std.StringArrayHashMapUnmanaged(void) = .empty;
    const system_dirs: []const []const u8, const home_dirs: []const []const u8 = if (builtin.os.tag == .macos)
        .{ &.{ "/System/Library/Fonts", "/Library/Fonts" }, &.{"Library/Fonts"} }
    else
        .{ &.{ "/usr/share/fonts", "/usr/local/share/fonts" }, &.{ ".fonts", ".local/share/fonts" } };
    for (system_dirs) |d| try dirs.put(tmp, d, {});
    if (environ.get("HOME")) |home| for (home_dirs) |d| {
        try dirs.put(tmp, try std.fmt.allocPrint(tmp, "{s}/{s}", .{ home, d }), {});
    };
    try lib.readFontconfig(tmp, "/etc/fonts/fonts.conf", &dirs);
    const conf_d = "/etc/fonts/conf.d";
    if (Io.Dir.openDirAbsolute(lib.io, conf_d, .{ .iterate = true })) |dir| {
        defer dir.close(lib.io);
        var it = dir.iterate();
        while (it.next(lib.io) catch null) |entry| {
            if (!std.mem.endsWith(u8, entry.name, ".conf")) continue;
            try lib.readFontconfig(tmp, try std.fmt.allocPrint(tmp, conf_d ++ "/{s}", .{entry.name}), &dirs);
        }
    } else |_| {}
    for (dirs.keys()) |d| lib.scanDir(tmp, d) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => continue,
    };
}

fn readFontconfig(lib: *Library, tmp: Allocator, path: []const u8, dirs: *std.StringArrayHashMapUnmanaged(void)) Allocator.Error!void {
    const text = Io.Dir.cwd().readFileAlloc(lib.io, path, tmp, .limited(1 << 20)) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return,
    };
    var pos: usize = 0;
    while (std.mem.findPos(u8, text, pos, "<dir>")) |at| {
        const start = at + "<dir>".len;
        pos = std.mem.findPos(u8, text, start, "</dir>") orelse return;
        const dir = std.mem.trim(u8, text[start..pos], " \t\r\n");
        if (std.mem.startsWith(u8, dir, "/")) try dirs.put(tmp, dir, {});
    }
}

fn scanDir(lib: *Library, tmp: Allocator, path: []const u8) !void {
    const dir = try Io.Dir.openDirAbsolute(lib.io, path, .{ .iterate = true });
    defer dir.close(lib.io);
    var walker = try dir.walk(tmp);
    defer walker.deinit();
    while (try walker.next(lib.io)) |entry| {
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        const extension = std.fs.path.extension(entry.basename);
        for ([_][]const u8{ ".ttf", ".otf", ".ttc", ".otc" }) |known| {
            if (!std.ascii.eqlIgnoreCase(extension, known)) continue;
            try lib.addFile(try std.fmt.allocPrintSentinel(lib.arena.allocator(), "{s}/{s}", .{ path, entry.path }, 0));
        }
    }
}

fn addFile(lib: *Library, path: [:0]const u8) !void {
    const file = map(path) orelse return;
    defer posix.munmap(file);
    var member: usize = 0;
    while (Face.Directory.init(.{ .bytes = file }, member)) |d| : (member += 1) {
        const family = (try familyName(lib.arena.allocator(), d.find("name") orelse continue)) orelse continue;
        const os2 = d.find("OS/2") orelse Face.Table{};
        const font: Font = .{
            .path = path,
            .member = member,
            .family = family,
            .weight = if (os2.u16At(4) == 0) 400 else os2.u16At(4),
            .italic = os2.u16At(62) & 1 != 0,
        };
        const variable = d.find("CFF2") != null and d.find("fvar") != null;
        for ([_]u16{ 400, 700 }) |weight| {
            try lib.fonts.append(lib.gpa, font);
            if (!variable) break;
            lib.fonts.items[lib.fonts.items.len - 1].weight = weight;
        }
        if (Face.Table.u32At(.{ .bytes = file }, 0) != 0x74746366) break;
    }
}

fn map(path: [:0]const u8) ?[]align(std.heap.page_size_min) const u8 {
    const opened = system.open(path, .{ .CLOEXEC = true }, @as(posix.mode_t, 0));
    if (posix.errno(opened) != .SUCCESS) return null;
    const fd: posix.fd_t = @intCast(opened);
    defer _ = system.close(fd);
    const size = system.lseek(fd, 0, posix.SEEK.END);
    if (posix.errno(size) != .SUCCESS or size == 0) return null;
    return posix.mmap(null, @intCast(size), .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0) catch null;
}

fn familyName(arena: Allocator, name: Face.Table) Allocator.Error!?[]const u8 {
    const strings = name.from(name.u16At(4));
    // Fonts of macOS may only have names in its old encoding.
    for ([_][3]u16{ .{ 3, 0x409, 2 }, .{ 1, 0, 1 } }) |want| {
        for (0..name.u16At(2)) |i| {
            const record = name.from(6 + i * 12);
            if (record.u16At(0) != want[0] or record.u16At(4) != want[1] or record.u16At(6) != 1) continue;
            const text = strings.slice(record.u16At(10), record.u16At(8));
            const step: usize = want[2];
            const out = try arena.alloc(u8, text.bytes.len / step);
            for (out, 0..) |*c, j| {
                const unit = if (step == 2) text.u16At(j * 2) else text.u8At(j);
                c.* = if (unit < 0x80) std.ascii.toLower(@intCast(unit)) else '?';
            }
            return out;
        }
    }
    return null;
}

fn match(lib: *Library, family: []const u8, bold: bool, italic: bool) ?usize {
    var best: ?usize = null;
    var best_score: u32 = std.math.maxInt(u32);
    for (lib.fonts.items, 0..) |f, i| {
        if (!std.mem.eql(u8, f.family, family)) continue;
        const difference = @abs(@as(i32, f.weight) - if (bold) @as(i32, 700) else 400);
        const score: u32 = difference + if (f.italic != italic) @as(u32, 2000) else 0;
        if (score < best_score and lib.load(i) != null) {
            best = i;
            best_score = score;
        }
    }
    return best;
}

fn load(lib: *Library, i: usize) ?*Face {
    const f = &lib.fonts.items[i];
    if (f.face == .unloaded) {
        f.face = .failed;
        // Stays mapped until exit.
        const file = map(f.path) orelse return null;
        // Not directly into the union, which would count as loaded even after an error.
        const face = Face.init(file, f.member, @floatFromInt(f.weight)) catch return null;
        f.face = .{ .loaded = face };
    }
    return if (f.face == .loaded) &f.face.loaded else null;
}

fn has(lib: *Library, i: usize, cp: u21) bool {
    return (lib.load(i) orelse return false).glyphIndex(cp) != 0;
}

fn fontFor(lib: *Library, c: Character, as_picture: bool) !?usize {
    const entry = try lib.fallbacks.getOrPut(lib.gpa, c);
    if (entry.found_existing) return entry.value_ptr.*;
    const found = lib.findFont(c, as_picture);
    entry.value_ptr.* = found;
    return found;
}

fn findFont(lib: *Library, c: Character, as_picture: bool) ?usize {
    if (as_picture) for (config.emoji_fonts) |name| {
        if (lib.match(name, false, false)) |i| if (lib.has(i, c.cp)) return i;
    };
    if (lib.match(lib.family, c.bold, c.italic)) |i| if (lib.has(i, c.cp)) return i;
    for (config.fallback_fonts) |name| {
        if (lib.match(name, c.bold, c.italic)) |i| if (lib.has(i, c.cp)) return i;
    }
    for (0..lib.fonts.items.len) |i| if (lib.has(i, c.cp)) return i;
    return null;
}

// Drawing

/// Forgets all glyphs of the old size, given in pixels.
pub fn setSize(lib: *Library, size: f32) void {
    if (size == lib.size) return;
    lib.size = size;
    lib.glyphs.clearRetainingCapacity();
    _ = lib.glyph_arena.reset(.retain_capacity);

    const face = lib.load(lib.match(lib.family, false, false).?).?;
    const scale = size / face.units_per_em;
    const ascent = face.ascent * scale;
    const height = @round((face.ascent + face.descent + face.line_gap) * scale);
    const baseline = @round(ascent + face.line_gap * scale / 2);
    // Rounded up, or lines look thin next to the text on dense screens.
    const line = @max(1, @ceil(face.underline_thickness * scale));
    const underline = @min(height - line, baseline + @max(1, @round(face.underline_position * scale)));
    lib.metrics = .{
        .width = @intFromFloat(@max(1, @round(face.advance(face.glyphIndex('0')) * scale))),
        .height = @intFromFloat(@max(1, height)),
        .baseline = @intFromFloat(@max(0, baseline)),
        .line = @intFromFloat(line),
        .underline = @intFromFloat(@max(0, underline)),
        .strike = @intFromFloat(@max(0, @round(baseline - ascent * 0.32))),
    };
}

/// Positioned from the top left of the cell.
pub fn glyph(lib: *Library, c: Character, marks: []const u21) !*const Glyph {
    const entry = try lib.glyphs.getOrPut(lib.gpa, c);
    if (!entry.found_existing) {
        errdefer lib.glyphs.removeByPtr(entry.key_ptr);
        entry.value_ptr.* = try lib.draw(c, marks);
    }
    return entry.value_ptr;
}

fn draw(lib: *Library, c: Character, marks: []const u21) !Glyph {
    const keep = lib.glyph_arena.allocator();
    if (try sprites.draw(keep, c.cp, lib.metrics)) |mask| return .{ .mask = mask };

    var scratch: std.heap.ArenaAllocator = .init(lib.gpa);
    defer scratch.deinit();
    var out: Rasterizer = .{ .arena = scratch.allocator() };
    const last_mark = if (marks.len > 0) marks[marks.len - 1] else 0;
    const as_picture = last_mark != 0xFE0E and (unicode.isPicture(c.cp) or std.mem.findScalar(u21, marks, 0xFE0F) != null);
    var key = c;
    key.cluster = @intFromBool(as_picture);
    if (try lib.fontFor(key, as_picture)) |i| {
        const face = lib.load(i).?;
        if (face.bitmap(face.glyphIndex(c.cp))) |b| return lib.drawPicture(scratch.allocator(), b, c.wide);
        try lib.addOutline(&out, i, c, c.cp);
    } else {
        // Make missing characters visible.
        try lib.addOutline(&out, lib.match(lib.family, false, false).?, c, 0xFFFD);
    }
    for (marks) |mark| {
        if (mark >= 0x200B and mark <= 0x200F or mark >= 0xFE00 and mark <= 0xFE0F) continue;
        if (unicode.width(mark) != 0) continue;
        var mark_key = key;
        mark_key.cp = mark;
        mark_key.cluster = 0;
        if (try lib.fontFor(mark_key, false)) |i| try lib.addOutline(&out, i, c, mark);
    }
    return .{ .mask = try out.finish(keep) };
}

fn addOutline(lib: *Library, out: *Rasterizer, i: usize, c: Character, cp: u21) !void {
    const font = lib.fonts.items[i];
    const face = lib.load(i).?;
    const index = face.glyphIndex(cp);
    const cells: f32 = if (c.wide) 2 else 1;
    const room = cells * @as(f32, @floatFromInt(lib.metrics.width));
    const advance = face.advance(index);
    var scale = lib.size / face.units_per_em;
    // Characters from other fonts can be too wide.
    if (advance * scale > room * 1.1) scale = room / advance;

    // Lower case letters look sharp when they end at a whole pixel.
    const x_height = face.x_height * scale;
    const stretch = if (x_height > 3) @round(x_height) / x_height else 1;
    // A mark without a width belongs over the character before it.
    const left = if (advance == 0) room else (room - advance * scale) / 2;
    out.transform = .{
        .scale = .{ scale, scale * stretch },
        .origin = .{ left, @floatFromInt(lib.metrics.baseline) },
        .slant = if (c.italic and !font.italic) 0.2 else 0,
    };
    try face.draw(out, index);
    if (c.bold and font.weight < 600) {
        try out.close();
        out.transform.origin[0] += @max(0.5, lib.size / 24);
        try face.draw(out, index);
    }
}

fn drawPicture(lib: *Library, tmp: Allocator, data: []const u8, wide: bool) !Glyph {
    const image = png.decode(tmp, data) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.UnsupportedPng => return .{},
    };
    const cell: [2]f32 = .{ @floatFromInt(lib.metrics.width * @as(usize, if (wide) 2 else 1)), @floatFromInt(lib.metrics.height) };
    const size: [2]f32 = .{ @floatFromInt(image.width), @floatFromInt(image.height) };
    const scale = @min(1, cell[0] / size[0], cell[1] / size[1]);
    const width: usize = @intFromFloat(@max(1, @round(size[0] * scale)));
    const height: usize = @intFromFloat(@max(1, @round(size[1] * scale)));
    const small = try image.resized(lib.glyph_arena.allocator(), width, height);
    return .{ .picture = small.pixels, .mask = .{
        .left = @intFromFloat((cell[0] - @as(f32, @floatFromInt(width))) / 2),
        .top = @intFromFloat((cell[1] - @as(f32, @floatFromInt(height))) / 2),
        .width = width,
        .height = height,
    } };
}

test load {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "bad.ttf", .data = "not a font" });
    const path = try std.fmt.allocPrintSentinel(gpa, ".zig-cache/tmp/{s}/bad.ttf", .{tmp.sub_path}, 0);
    defer gpa.free(path);

    var lib: Library = .{ .gpa = gpa, .io = std.testing.io, .arena = .init(gpa), .glyph_arena = .init(gpa), .family = "" };
    defer lib.deinit();
    try lib.fonts.append(gpa, .{ .path = path, .member = 0, .family = "", .weight = 400, .italic = false });
    // It stays unusable when it is tried again.
    for (0..2) |_| try std.testing.expectEqual(null, lib.load(0));
}
