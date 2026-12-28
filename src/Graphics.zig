//! Pictures, which programs send with kitty's graphics protocol:
//! https://sw.kovidgoyal.net/kitty/graphics-protocol/
//! Animations and pictures placed relative to others are left out.

const std = @import("std");
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");
const posix = std.posix;
const system = posix.system;
const png = @import("font/png.zig");
const Screen = @import("Screen.zig");
const Cell = Screen.Cell;

const Graphics = @This();

gpa: Allocator,
/// From the oldest to the newest.
images: std.AutoArrayHashMapUnmanaged(u32, Image) = .empty,
/// In the order in which to draw them.
placements: std.ArrayList(Placement) = .empty,
/// A picture of which more is to come.
loading: ?struct { command: Command, data: std.ArrayList(u8) = .empty } = null,
/// Counts all changes to pictures and placements.
changes: u64 = 0,
/// For pictures without an id of their own.
next_id: u32 = 1 << 31,

/// Stands for a part of a picture, which its colours and marks tell.
pub const placeholder = 0x10EEEE;

/// Of all the pictures together, in bytes.
const max_total = 320 << 20;
const max_pixels = max_total / 4;
/// Far larger than any screen.
const max_cells = 10_000;

pub const Image = struct {
    picture: png.Image,
    /// What the program calls it, if not 0.
    number: u32,
    /// The program has no way to show it again.
    unnamed: bool,

    fn bytes(m: Image) usize {
        return m.picture.pixels.len * 4;
    }
};

pub const Placement = struct {
    image: u32,
    /// 0 when it has none.
    id: u32,
    /// Differs between all placements there ever were.
    serial: u64,
    /// The part of the picture to show, in its pixels.
    source: Area,
    /// In cells, so that it grows with the font.
    size: [2]f32,
    /// From the top left corner of the first cell, in cells.
    offset: [2]f32 = .{ 0, 0 },
    z: i32 = 0,
    /// Only shows where there are placeholders.
    virtual: bool,

    alternate: bool = false,
    col: usize = 0,
    /// Numbered as in `Screen.rowAt`.
    row: usize = 0,
    rows: usize = 0,
    /// How many of its rows were cut off above `row`.
    skipped: usize = 0,

    /// As it was last drawn.
    scaled: ?png.Image = null,

    pub fn covers(p: *const Placement, alternate: bool, row: usize) bool {
        return !p.virtual and p.alternate == alternate and row >= p.row and row - p.row < p.rows;
    }
};

pub const Area = struct { x: usize, y: usize, width: usize, height: usize };

pub const Command = struct {
    action: u8 = 0,
    delete: u8 = 'a',
    quiet: u32 = 0,
    id: u32 = 0,
    number: u32 = 0,
    placement: u32 = 0,

    format: u32 = 32,
    medium: u8 = 'd',
    compression: u8 = 0,
    more: bool = false,
    /// Of the picture, in pixels.
    width: u32 = 0,
    height: u32 = 0,
    /// Of the file to read.
    file_size: u32 = 0,
    file_offset: u32 = 0,

    x: u32 = 0,
    y: u32 = 0,
    source_width: u32 = 0,
    source_height: u32 = 0,
    offset_x: u32 = 0,
    offset_y: u32 = 0,
    cols: u32 = 0,
    rows: u32 = 0,
    z: i32 = 0,
    keep_cursor: bool = false,
    virtual: bool = false,
    relative: bool = false,

    pub fn parse(control: []const u8) error{Invalid}!Command {
        var c: Command = .{};
        var it = std.mem.tokenizeScalar(u8, control, ',');
        while (it.next()) |pair| {
            if (pair.len < 3 or pair[1] != '=') return error.Invalid;
            const value = pair[2..];
            switch (pair[0]) {
                'a' => c.action = value[0],
                'd' => c.delete = value[0],
                't' => c.medium = value[0],
                'o' => c.compression = value[0],
                'z' => c.z = std.fmt.parseInt(i32, value, 10) catch return error.Invalid,
                // Offsets from a parent may be negative.
                'H', 'V' => {},
                else => |key| {
                    const n = std.fmt.parseInt(u32, value, 10) catch return error.Invalid;
                    switch (key) {
                        'q' => c.quiet = n,
                        'i' => c.id = n,
                        'I' => c.number = n,
                        'p' => c.placement = n,
                        'f' => c.format = n,
                        'm' => c.more = n != 0,
                        's' => c.width = n,
                        'v' => c.height = n,
                        'S' => c.file_size = n,
                        'O' => c.file_offset = n,
                        'x' => c.x = n,
                        'y' => c.y = n,
                        'w' => c.source_width = n,
                        'h' => c.source_height = n,
                        'X' => c.offset_x = n,
                        'Y' => c.offset_y = n,
                        'c' => c.cols = n,
                        'r' => c.rows = n,
                        'C' => c.keep_cursor = n == 1,
                        'U' => c.virtual = n == 1,
                        'P', 'Q' => c.relative = true,
                        else => {},
                    }
                },
            }
        }
        return c;
    }
};

pub const Error = error{ Invalid, NotFound, BadFile, TooLarge, Unsupported } || Allocator.Error;

/// What to tell the program.
pub fn message(e: Error) []const u8 {
    return switch (e) {
        error.Invalid => "EINVAL:invalid command or data",
        error.NotFound => "ENOENT:no such image",
        error.BadFile => "EBADF:cannot read the file",
        error.TooLarge => "EFBIG:image too large",
        error.Unsupported => "ENOTSUP:not supported",
        error.OutOfMemory => "ENOMEM:out of memory",
    };
}

pub fn deinit(g: *Graphics) void {
    g.clear();
    g.images.deinit(g.gpa);
    g.placements.deinit(g.gpa);
}

pub fn clear(g: *Graphics) void {
    g.stopLoading();
    for (g.placements.items) |p| g.freeScaled(p);
    g.placements.clearRetainingCapacity();
    for (g.images.values()) |m| g.gpa.free(m.picture.pixels);
    g.images.clearRetainingCapacity();
    g.changes += 1;
}

fn freeScaled(g: *Graphics, p: Placement) void {
    if (p.scaled) |s| g.gpa.free(s.pixels);
}

// Transmission

pub fn stopLoading(g: *Graphics) void {
    if (g.loading) |*l| l.data.deinit(g.gpa);
    g.loading = null;
}

/// Adds a piece of a picture's data. Once it is complete, returns the command
/// which began it, with `loading` holding all of the data.
pub fn receive(g: *Graphics, c: Command, payload: []const u8) Error!?Command {
    if (g.loading == null) g.loading = .{ .command = c };
    const l = &g.loading.?;
    // Padding is optional, and may come in the middle.
    const encoded = std.mem.trimEnd(u8, payload, "=");
    const decoder = std.base64.standard_no_pad.Decoder;
    const size = decoder.calcSizeForSlice(encoded) catch return error.Invalid;
    if (l.data.items.len + size > max_total) return error.TooLarge;
    decoder.decode(try l.data.addManyAsSlice(g.gpa, size), encoded) catch return error.Invalid;
    return if (c.more) null else l.command;
}

/// Decodes what was received. The caller owns the pixels.
pub fn load(g: *Graphics, c: Command) Error!png.Image {
    var arena_state: std.heap.ArenaAllocator = .init(g.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const received = g.loading.?.data.items;
    var data: []const u8 = switch (c.medium) {
        'd' => received,
        'f', 't', 's' => try readFile(arena, c, received),
        else => return error.Invalid,
    };
    if (c.format != 100) {
        if (c.format != 24 and c.format != 32) return error.Invalid;
        if (c.width == 0 or c.height == 0) return error.Invalid;
        if (@as(u64, c.width) * c.height > max_pixels) return error.TooLarge;
    }
    if (c.compression == 'z') {
        var input: std.Io.Reader = .fixed(data);
        const window = try arena.alloc(u8, std.compress.flate.max_window_len);
        var inflate: std.compress.flate.Decompress = .init(&input, .zlib, window);
        data = inflate.reader.allocRemaining(arena, .limited(max_total)) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.StreamTooLong => return error.TooLarge,
            error.ReadFailed => return error.Invalid,
        };
    } else if (c.compression != 0) return error.Invalid;

    if (c.format == 100) {
        const image = png.decode(arena, data) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.UnsupportedPng => return error.Invalid,
        };
        return .{ .width = image.width, .height = image.height, .pixels = try g.gpa.dupe([4]u8, image.pixels) };
    }
    const count = @as(usize, c.width) * c.height;
    const channels = c.format / 8;
    if (data.len < count * channels) return error.Invalid;
    const pixels = try g.gpa.alloc([4]u8, count);
    if (channels == 4) {
        @memcpy(std.mem.sliceAsBytes(pixels), data[0 .. count * 4]);
    } else for (pixels, 0..) |*p, i| p.* = data[i * 3 ..][0..3].* ++ .{255};
    return .{ .width = c.width, .height = c.height, .pixels = pixels };
}

/// Reads a file or shared memory, and removes it if that is what the program expects.
fn readFile(arena: Allocator, c: Command, name: []const u8) Error![]const u8 {
    if (name.len == 0 or std.mem.findScalar(u8, name, 0) != null) return error.Invalid;
    if (builtin.os.tag == .macos and c.medium == 's') return readShared(arena, c, name);
    const path = if (c.medium == 's') blk: {
        const base = std.mem.trimStart(u8, name, "/");
        if (base.len == 0 or std.mem.findScalar(u8, base, '/') != null or std.mem.eql(u8, base, "..")) return error.Invalid;
        break :blk try std.fmt.allocPrintSentinel(arena, "/dev/shm/{s}", .{base}, 0);
    } else try arena.dupeSentinel(u8, name, 0);

    // Opening a pipe must not wait for its other end.
    const opened = system.open(path, .{ .CLOEXEC = true, .NONBLOCK = true, .NOCTTY = true }, @as(posix.mode_t, 0));
    if (posix.errno(opened) != .SUCCESS) return error.BadFile;
    const fd: posix.fd_t = @intCast(opened);
    defer _ = system.close(fd);
    const file_size = sizeOfFile(fd) orelse return error.BadFile;
    defer if (c.medium == 's' or c.medium == 't' and isTemporary(path)) {
        _ = system.unlink(path);
    };

    const available = file_size -| c.file_offset;
    const size = if (c.file_size == 0) available else @min(available, c.file_size);
    if (size > max_total) return error.TooLarge;
    const data = try arena.alloc(u8, @intCast(size));
    var done: usize = 0;
    while (done < data.len) {
        const rc = system.pread(fd, data[done..].ptr, data.len - done, @intCast(c.file_offset + done));
        switch (posix.errno(rc)) {
            .SUCCESS => if (rc == 0) break,
            .INTR => continue,
            else => return error.BadFile,
        }
        done += @intCast(rc);
    }
    return data[0..done];
}

/// Of a regular file.
fn sizeOfFile(fd: posix.fd_t) ?u64 {
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var info: linux.Statx = undefined;
        if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .SIZE = true }, &info)) != .SUCCESS) return null;
        return if (info.mode & linux.S.IFMT == linux.S.IFREG) info.size else null;
    }
    var info: std.c.Stat = undefined;
    if (std.c.fstat(fd, &info) != 0 or info.mode & std.c.S.IFMT != std.c.S.IFREG) return null;
    return @intCast(info.size);
}

/// macOS has no files for shared memory, and it can only be mapped.
fn readShared(arena: Allocator, c: Command, name: []const u8) Error![]const u8 {
    const path = try arena.dupeSentinel(u8, name, 0);
    const fd = std.c.shm_open(path, @bitCast(std.c.O{}), @as(c_int, 0));
    if (fd < 0) return error.BadFile;
    defer _ = std.c.close(fd);
    defer _ = std.c.shm_unlink(path);
    var info: std.c.Stat = undefined;
    if (std.c.fstat(fd, &info) != 0 or info.size <= 0) return error.BadFile;
    const available = @as(u64, @intCast(info.size)) -| c.file_offset;
    const size = if (c.file_size == 0) available else @min(available, c.file_size);
    if (size > max_total) return error.TooLarge;
    const memory = posix.mmap(null, @intCast(info.size), .{ .READ = true }, .{ .TYPE = .SHARED }, fd, 0) catch return error.BadFile;
    defer posix.munmap(memory);
    return arena.dupe(u8, memory[@min(c.file_offset, memory.len)..][0..@intCast(size)]);
}

/// Whether a program may have the terminal delete a file.
fn isTemporary(path: []const u8) bool {
    if (std.mem.find(u8, path, "tty-graphics-protocol") == null) return false;
    if (std.mem.find(u8, path, "/../") != null) return false;
    return std.mem.startsWith(u8, path, "/tmp/") or std.mem.startsWith(u8, path, "/dev/shm/") or std.mem.startsWith(u8, path, "/var/tmp/") or
        std.mem.startsWith(u8, path, "/private/tmp/") or std.mem.startsWith(u8, path, "/var/folders/") or std.mem.startsWith(u8, path, "/private/var/folders/");
}

/// Takes a picture, and returns its id.
pub fn add(g: *Graphics, c: Command, picture: png.Image) Error!u32 {
    errdefer g.gpa.free(picture.pixels);
    var id = c.id;
    if (id == 0) {
        while (g.images.contains(g.next_id)) g.next_id = @max(1 << 31, g.next_id +% 1);
        id = g.next_id;
        g.next_id = @max(1 << 31, g.next_id +% 1);
    }
    g.removeImage(id);
    try g.images.put(g.gpa, id, .{ .picture = picture, .number = c.number, .unnamed = c.id == 0 and c.number == 0 });
    var total: usize = 0;
    for (g.images.values()) |m| total += m.bytes();
    while (total > max_total and g.images.count() > 1) {
        total -= g.images.values()[0].bytes();
        g.removeImage(g.images.keys()[0]);
    }
    g.changes += 1;
    return id;
}

fn removeImage(g: *Graphics, id: u32) void {
    const image = g.images.get(id) orelse return;
    var i = g.placements.items.len;
    while (i > 0) {
        i -= 1;
        if (g.placements.items[i].image == id) g.removePlacement(i);
    }
    g.gpa.free(image.picture.pixels);
    _ = g.images.orderedRemove(id);
    g.changes += 1;
}

fn removePlacement(g: *Graphics, i: usize) void {
    g.freeScaled(g.placements.orderedRemove(i));
    g.changes += 1;
}

/// The id of the picture which a command is about.
pub fn find(g: *const Graphics, c: Command) ?u32 {
    if (c.id != 0) return if (g.images.contains(c.id)) c.id else null;
    if (c.number == 0) return null;
    var i = g.images.count();
    while (i > 0) {
        i -= 1;
        if (g.images.values()[i].number == c.number) return g.images.keys()[i];
    }
    return null;
}

// Placement

/// Where to put a picture on a screen.
pub const Spot = struct { alternate: bool, col: usize, row: usize };

/// Returns how many columns and rows it covers.
pub fn place(g: *Graphics, c: Command, id: u32, cell: [2]usize, spot: Spot) Error![2]usize {
    if (c.relative) return error.Unsupported;
    if (c.cols > max_cells or c.rows > max_cells) return error.TooLarge;
    const picture = (g.images.get(id) orelse return error.NotFound).picture;
    if (c.x >= picture.width or c.y >= picture.height) return error.Invalid;
    const source: Area = .{
        .x = c.x,
        .y = c.y,
        .width = if (c.source_width == 0) picture.width - c.x else @min(c.source_width, picture.width - c.x),
        .height = if (c.source_height == 0) picture.height - c.y else @min(c.source_height, picture.height - c.y),
    };
    const pixels: [2]f32 = .{ @floatFromInt(source.width), @floatFromInt(source.height) };
    const unit: [2]f32 = .{ @floatFromInt(cell[0]), @floatFromInt(cell[1]) };
    const wanted: [2]f32 = .{ @floatFromInt(c.cols), @floatFromInt(c.rows) };
    // When only one side is given, the other keeps the proportions.
    var size: [2]f32 = if (c.cols > 0 and c.rows > 0)
        wanted
    else if (c.cols > 0)
        .{ wanted[0], wanted[0] * unit[0] * pixels[1] / pixels[0] / unit[1] }
    else if (c.rows > 0)
        .{ wanted[1] * unit[1] * pixels[0] / pixels[1] / unit[0], wanted[1] }
    else
        .{ pixels[0] / unit[0], pixels[1] / unit[1] };
    const offset: [2]f32 = .{
        @floatFromInt(@min(c.offset_x, cell[0] - 1)),
        @floatFromInt(@min(c.offset_y, cell[1] - 1)),
    };
    var p: Placement = .{
        .image = id,
        .id = c.placement,
        .serial = undefined,
        .source = source,
        .size = undefined,
        .offset = .{ offset[0] / unit[0], offset[1] / unit[1] },
        .z = c.z,
        .virtual = c.virtual,
        .alternate = spot.alternate,
        .col = spot.col,
        .row = spot.row,
    };
    var covered: [2]usize = undefined;
    for (&covered, 0..) |*n, i| {
        // The small part is for sizes which are not exact.
        const cells = @ceil(size[i] + (if (c.virtual) 0 else p.offset[i]) - 0.001);
        if (!(cells <= max_cells)) return error.TooLarge;
        n.* = @intFromFloat(@max(1, cells));
        if (c.virtual) size[i] = @floatFromInt(n.*);
    }
    p.size = size;
    p.rows = covered[1];

    if (c.placement != 0) for (g.placements.items, 0..) |old, i| if (old.image == id and old.id == c.placement) {
        g.removePlacement(i);
        break;
    };
    // Programs may repeat this without an id for as long as they run.
    if (c.placement == 0) for (g.placements.items, 0..) |old, i| if (old.image == id and old.id == 0 and old.virtual == p.virtual and
        (p.virtual or old.alternate == p.alternate and old.row == p.row and old.col == p.col and old.z == p.z and std.meta.eql(old.size, p.size)))
    {
        g.removePlacement(i);
        break;
    };
    var at = g.placements.items.len;
    while (at > 0 and g.placements.items[at - 1].z > p.z) at -= 1;
    g.changes += 1;
    p.serial = g.changes;
    try g.placements.insert(g.gpa, at, p);
    return covered;
}

/// Moves pictures along with lines `top` to `bottom` of the screen, which
/// scrolled down by `distance`. The numbers of the first line before and
/// after tell what went into the history.
pub fn scroll(g: *Graphics, alternate: bool, top: usize, bottom: usize, line_count: usize, distance: isize, before: usize, after: usize) void {
    var i = g.placements.items.len;
    while (i > 0) {
        i -= 1;
        const p = &g.placements.items[i];
        if (p.virtual or p.alternate != alternate or p.row + p.rows <= before) continue;
        if (after != before) {
            // What scrolled keeps its number.
            if (p.row > before + bottom) p.row += after - before;
            continue;
        }
        if (p.row < before + top) continue;
        const start = p.row - before;
        if (@min(start + p.rows, line_count) > bottom + 1) continue;
        const to = @as(isize, @intCast(start)) + distance;
        const above: usize = @intCast(@max(0, @as(isize, @intCast(top)) - to));
        if (above >= p.rows or to > @as(isize, @intCast(bottom))) {
            g.removePlacement(i);
            continue;
        }
        p.skipped += above;
        p.rows -= above;
        p.row = before + @as(usize, @intCast(@max(to, @as(isize, @intCast(top)))));
        if (distance > 0) p.rows = @min(p.rows, before + bottom + 1 - p.row);
    }
}

/// Removes what lies between two rows, without the second.
pub fn removeRows(g: *Graphics, alternate: bool, from: usize, to: usize) void {
    var i = g.placements.items.len;
    while (i > 0) {
        i -= 1;
        const p = g.placements.items[i];
        if (!p.virtual and p.alternate == alternate and p.row < to and p.row + p.rows > from) g.removePlacement(i);
    }
    g.removeUnnamed();
}

/// Removes what ends before a row.
pub fn forgetBefore(g: *Graphics, alternate: bool, row: usize) void {
    var i = g.placements.items.len;
    while (i > 0) {
        i -= 1;
        const p = g.placements.items[i];
        if (!p.virtual and p.alternate == alternate and p.row + p.rows <= row) g.removePlacement(i);
    }
    g.removeUnnamed();
}

/// Nothing can show these again.
fn removeUnnamed(g: *Graphics) void {
    var i = g.images.count();
    while (i > 0) {
        i -= 1;
        const id = g.images.keys()[i];
        if (g.images.values()[i].unnamed and !g.isPlaced(id)) g.removeImage(id);
    }
}

fn isPlaced(g: *const Graphics, id: u32) bool {
    for (g.placements.items) |p| if (p.image == id) return true;
    return false;
}

/// `first` is the number of the first line on the screen.
pub fn delete(g: *Graphics, c: Command, alternate: bool, first: usize, line_count: usize, cursor: [2]usize) void {
    const kind = std.ascii.toLower(c.delete);
    const free_data = kind != c.delete;
    const named = g.find(c);
    const spot: [2]usize = if (kind == 'c') cursor else .{ c.x -| 1, c.y -| 1 };
    var i = g.placements.items.len;
    while (i > 0) {
        i -= 1;
        const p = g.placements.items[i];
        const right_id = c.placement == 0 or c.placement == p.id;
        const cols: usize = @intFromFloat(@ceil(p.size[0] + p.offset[0] - 0.001));
        const in_col = spot[0] >= p.col and spot[0] < p.col + @max(1, cols);
        const in_row = p.covers(alternate, first + spot[1]);
        const visible = !p.virtual and p.alternate == alternate;
        const chosen = switch (kind) {
            'a' => visible and p.row + p.rows > first and p.row < first + line_count,
            'i', 'n' => p.image == named and right_id,
            'r' => p.image >= c.x and p.image <= c.y,
            'c', 'p' => in_col and in_row,
            'q' => in_col and in_row and p.z == c.z,
            'x' => visible and in_col,
            'y' => in_row,
            'z' => visible and p.z == c.z,
            else => false,
        };
        if (!chosen) continue;
        g.removePlacement(i);
        if (free_data and !g.isPlaced(p.image)) g.removeImage(p.image);
    }
    // These also free pictures which are not shown anywhere.
    if (free_data) switch (kind) {
        'i', 'n' => if (named) |id| if (!g.isPlaced(id)) g.removeImage(id),
        'r' => {
            var k = g.images.count();
            while (k > 0) {
                k -= 1;
                const id = g.images.keys()[k];
                if (id >= c.x and id <= c.y and !g.isPlaced(id)) g.removeImage(id);
            }
        },
        else => {},
    };
    g.removeUnnamed();
}

// Drawing

/// The visible part of a picture in the size to draw, with premultiplied alpha.
pub fn scaledTo(g: *Graphics, p: *Placement, width: usize, height: usize) Allocator.Error!?png.Image {
    if (p.scaled) |s| if (s.width == width and s.height == height) return s;
    if (width == 0 or height == 0 or width > max_pixels / height) return null;
    const image = g.images.get(p.image) orelse return null;
    const new = try image.picture.part(p.source.x, p.source.y, p.source.width, p.source.height).resized(g.gpa, width, height);
    g.freeScaled(p.*);
    p.scaled = new;
    return new;
}

/// What a cell with a placeholder shows.
pub const Tile = struct {
    image: u32,
    placement: u32,
    row: usize,
    col: usize,

    /// Marks which are left out follow from the placeholder just before.
    pub fn of(cell: Cell, marks: []const u21, previous: ?Tile) Tile {
        const row = if (marks.len > 0) markValue(marks[0]) else null;
        const col = if (marks.len > 1) markValue(marks[1]) else null;
        const high = if (marks.len > 2) markValue(marks[2]) else null;
        const low: u32 = colorValue(cell.style.fg);
        var tile: Tile = .{ .image = low, .placement = colorValue(cell.style.underline_color), .row = row orelse 0, .col = col orelse 0 };
        if (previous) |p| if (p.image & 0xFFFFFF == low and p.placement == tile.placement and
            (row == null or row == p.row) and (col == null or col == p.col + 1) and high == null)
        {
            tile.row = p.row;
            tile.col = p.col + 1;
            tile.image = p.image;
            return tile;
        };
        if (high) |h| tile.image |= @as(u32, @as(u8, @truncate(h))) << 24;
        return tile;
    }

    pub fn find(tile: Tile, g: *Graphics) ?*Placement {
        for (g.placements.items) |*p| {
            if (p.virtual and p.image == tile.image and (tile.placement == 0 or tile.placement == p.id)) return p;
        }
        return null;
    }
};

fn colorValue(color: Screen.Color) u24 {
    return if (color.kind == .default) 0 else color.value;
}

fn markValue(mark: u21) ?usize {
    return std.sort.binarySearch(u21, &marks_in_order, mark, struct {
        fn order(key: u21, item: u21) std.math.Order {
            return std.math.order(key, item);
        }
    }.order);
}

/// The combining characters which stand for 0, 1, 2 and so on.
const marks_in_order = [_]u21{
    0x305,   0x30D,   0x30E,   0x310,   0x312,   0x33D,   0x33E,   0x33F,   0x346,   0x34A,   0x34B,   0x34C,
    0x350,   0x351,   0x352,   0x357,   0x35B,   0x363,   0x364,   0x365,   0x366,   0x367,   0x368,   0x369,
    0x36A,   0x36B,   0x36C,   0x36D,   0x36E,   0x36F,   0x483,   0x484,   0x485,   0x486,   0x487,   0x592,
    0x593,   0x594,   0x595,   0x597,   0x598,   0x599,   0x59C,   0x59D,   0x59E,   0x59F,   0x5A0,   0x5A1,
    0x5A8,   0x5A9,   0x5AB,   0x5AC,   0x5AF,   0x5C4,   0x610,   0x611,   0x612,   0x613,   0x614,   0x615,
    0x616,   0x617,   0x657,   0x658,   0x659,   0x65A,   0x65B,   0x65D,   0x65E,   0x6D6,   0x6D7,   0x6D8,
    0x6D9,   0x6DA,   0x6DB,   0x6DC,   0x6DF,   0x6E0,   0x6E1,   0x6E2,   0x6E4,   0x6E7,   0x6E8,   0x6EB,
    0x6EC,   0x730,   0x732,   0x733,   0x735,   0x736,   0x73A,   0x73D,   0x73F,   0x740,   0x741,   0x743,
    0x745,   0x747,   0x749,   0x74A,   0x7EB,   0x7EC,   0x7ED,   0x7EE,   0x7EF,   0x7F0,   0x7F1,   0x7F3,
    0x816,   0x817,   0x818,   0x819,   0x81B,   0x81C,   0x81D,   0x81E,   0x81F,   0x820,   0x821,   0x822,
    0x823,   0x825,   0x826,   0x827,   0x829,   0x82A,   0x82B,   0x82C,   0x82D,   0x951,   0x953,   0x954,
    0xF82,   0xF83,   0xF86,   0xF87,   0x135D,  0x135E,  0x135F,  0x17DD,  0x193A,  0x1A17,  0x1A75,  0x1A76,
    0x1A77,  0x1A78,  0x1A79,  0x1A7A,  0x1A7B,  0x1A7C,  0x1B6B,  0x1B6D,  0x1B6E,  0x1B6F,  0x1B70,  0x1B71,
    0x1B72,  0x1B73,  0x1CD0,  0x1CD1,  0x1CD2,  0x1CDA,  0x1CDB,  0x1CE0,  0x1DC0,  0x1DC1,  0x1DC3,  0x1DC4,
    0x1DC5,  0x1DC6,  0x1DC7,  0x1DC8,  0x1DC9,  0x1DCB,  0x1DCC,  0x1DD1,  0x1DD2,  0x1DD3,  0x1DD4,  0x1DD5,
    0x1DD6,  0x1DD7,  0x1DD8,  0x1DD9,  0x1DDA,  0x1DDB,  0x1DDC,  0x1DDD,  0x1DDE,  0x1DDF,  0x1DE0,  0x1DE1,
    0x1DE2,  0x1DE3,  0x1DE4,  0x1DE5,  0x1DE6,  0x1DFE,  0x20D0,  0x20D1,  0x20D4,  0x20D5,  0x20D6,  0x20D7,
    0x20DB,  0x20DC,  0x20E1,  0x20E7,  0x20E9,  0x20F0,  0x2CEF,  0x2CF0,  0x2CF1,  0x2DE0,  0x2DE1,  0x2DE2,
    0x2DE3,  0x2DE4,  0x2DE5,  0x2DE6,  0x2DE7,  0x2DE8,  0x2DE9,  0x2DEA,  0x2DEB,  0x2DEC,  0x2DED,  0x2DEE,
    0x2DEF,  0x2DF0,  0x2DF1,  0x2DF2,  0x2DF3,  0x2DF4,  0x2DF5,  0x2DF6,  0x2DF7,  0x2DF8,  0x2DF9,  0x2DFA,
    0x2DFB,  0x2DFC,  0x2DFD,  0x2DFE,  0x2DFF,  0xA66F,  0xA67C,  0xA67D,  0xA6F0,  0xA6F1,  0xA8E0,  0xA8E1,
    0xA8E2,  0xA8E3,  0xA8E4,  0xA8E5,  0xA8E6,  0xA8E7,  0xA8E8,  0xA8E9,  0xA8EA,  0xA8EB,  0xA8EC,  0xA8ED,
    0xA8EE,  0xA8EF,  0xA8F0,  0xA8F1,  0xAAB0,  0xAAB2,  0xAAB3,  0xAAB7,  0xAAB8,  0xAABE,  0xAABF,  0xAAC1,
    0xFE20,  0xFE21,  0xFE22,  0xFE23,  0xFE24,  0xFE25,  0xFE26,  0x10A0F, 0x10A38, 0x1D185, 0x1D186, 0x1D187,
    0x1D188, 0x1D189, 0x1D1AA, 0x1D1AB, 0x1D1AC, 0x1D1AD, 0x1D242, 0x1D243, 0x1D244,
};

const testing = std.testing;

test markValue {
    const unicode = @import("unicode.zig");
    try testing.expect(std.sort.isSorted(u21, &marks_in_order, {}, std.sort.asc(u21)));
    try testing.expectEqual(297, marks_in_order.len);
    try testing.expectEqual(1, markValue(0x30D));
    try testing.expectEqual(null, markValue(0x301));
    for (marks_in_order) |m| try testing.expectEqual(0, unicode.width(m));
    try testing.expectEqual(1, unicode.width(placeholder));
}

test Tile {
    const cell: Cell = .{ .cp = placeholder, .style = .{ .fg = .{ .kind = .rgb, .value = 7 } } };
    const first: Tile = .of(cell, &.{ 0x30D, 0x305, 0x30E }, null);
    try testing.expectEqual(Tile{ .image = 7 | 2 << 24, .placement = 0, .row = 1, .col = 0 }, first);
    const second: Tile = .of(cell, &.{}, first);
    try testing.expectEqual(Tile{ .image = 7 | 2 << 24, .placement = 0, .row = 1, .col = 1 }, second);
    const other_row: Tile = .of(cell, &.{0x305}, second);
    try testing.expectEqual(Tile{ .image = 7, .placement = 0, .row = 0, .col = 0 }, other_row);
}

test isTemporary {
    try testing.expect(isTemporary("/tmp/tty-graphics-protocol-1.png"));
    try testing.expect(!isTemporary("/home/me/tty-graphics-protocol.png"));
    try testing.expect(!isTemporary("/tmp/../home/tty-graphics-protocol.png"));
    try testing.expect(!isTemporary("/tmp/other.png"));
}
