//! Speaks the Wayland protocol to show a window. Numbers of requests and
//! events are in the order of the protocols' XML files.

const std = @import("std");
const Keymap = @import("Keymap.zig");
const platform = @import("platform.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const linux = std.os.linux;
const posix = std.posix;

const Event = platform.Event;
const Selection = platform.Selection;
const Cursor = platform.Cursor;

pub const Buffer = struct {
    id: u32,
    memory: []align(std.heap.page_size_min) u8,
    width: usize,
    height: usize,
    busy: bool = false,
    /// What each row shows, kept by the renderer.
    rows: std.ArrayList(u64) = .empty,

    pub fn pixels(b: *Buffer) []u32 {
        return @ptrCast(b.memory);
    }

    /// From one row to the next, in pixels.
    pub fn stride(b: *const Buffer) usize {
        return b.width;
    }
};

pub fn explain(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.NoWaylandDisplay => "cannot connect to a Wayland compositor",
        error.UnsupportedCompositor => "the compositor lacks xdg_wm_base",
        error.WaylandDisconnected => "the compositor closed the connection",
        else => null,
    };
}

const text_types = [_][]const u8{ "text/plain;charset=utf-8", "UTF8_STRING", "text/plain", "STRING", "TEXT" };

/// What another program offers to paste.
const Offer = struct { id: u32, text_type: ?usize = null };

const SelectionState = struct {
    manager: u32 = 0,
    device: u32 = 0,
    source: u32 = 0,
    offer: ?Offer = null,
    /// Offers are announced before we hear what they are for.
    announced: ?Offer = null,
    copied: []const u8 = "",
};

/// The clipboard and the primary selection have the same requests in different places.
const Requests = struct { set_selection: u16, destroy_source: u16, receive: u16, destroy_offer: u16 };

fn requestsOf(s: Selection) Requests {
    return switch (s) {
        .clipboard => .{ .set_selection = 1, .destroy_source = 1, .receive = 1, .destroy_offer = 2 },
        .primary => .{ .set_selection = 0, .destroy_source = 1, .receive = 0, .destroy_offer = 1 },
    };
}

pub const Window = struct {
    gpa: Allocator,
    fd: posix.fd_t,
    out: std.ArrayList(u8) = .empty,
    out_fds: std.ArrayList(posix.fd_t) = .empty,
    in: std.ArrayList(u8) = .empty,
    in_fds: std.ArrayList(posix.fd_t) = .empty,
    events: std.ArrayList(Event) = .empty,

    next_id: u32 = 2,
    free_ids: std.ArrayList(u32) = .empty,
    registry: u32 = 0,
    sync: u32 = 0,
    compositor: u32 = 0,
    shm: u32 = 0,
    wm_base: u32 = 0,
    seat: u32 = 0,
    seat_version: u32 = 0,
    decoration_manager: u32 = 0,
    cursor_manager: u32 = 0,
    scale_manager: u32 = 0,
    viewporter: u32 = 0,
    surface: u32 = 0,
    xdg_surface: u32 = 0,
    toplevel: u32 = 0,
    fractional_scale: u32 = 0,
    viewport: u32 = 0,
    pointer: u32 = 0,
    keyboard: u32 = 0,
    cursor_device: u32 = 0,
    /// Of the pointer entering, while it is in the window.
    enter_serial: ?u32 = null,
    /// Unknown when the pointer has just entered.
    cursor: ?Cursor = null,
    frame_callback: u32 = 0,

    buffers: std.ArrayList(*Buffer) = .empty,
    /// In logical pixels.
    width: u32,
    height: u32,
    pending_width: u32 = 0,
    pending_height: u32 = 0,
    /// In 120ths.
    scale: u32 = 120,
    configured: bool = false,
    closed: bool = false,

    /// Keys to repeat per second, after a delay in milliseconds.
    repeat_rate: u32 = 25,
    repeat_delay: u32 = 600,
    /// Of the last input, which allows us to copy.
    serial: u32 = 0,
    axis_pixels: f32 = 0,
    axis_clicks: f32 = 0,
    selections: [2]SelectionState = @splat(.{}),

    const display = 1;

    pub fn open(gpa: Allocator, environ: *const std.process.Environ.Map, app_id: []const u8, width: u32, height: u32) !*Window {
        const w = try gpa.create(Window);
        w.* = .{ .gpa = gpa, .fd = -1, .width = width, .height = height };
        errdefer w.close();
        w.fd = try connect(environ);

        w.registry = try w.newId();
        try w.request(display, 1, .{w.registry});
        try w.roundtrip();
        if (w.compositor == 0 or w.shm == 0 or w.wm_base == 0) return error.UnsupportedCompositor;

        w.surface = try w.create(w.compositor, 0, .{});
        w.xdg_surface = try w.create(w.wm_base, 2, .{w.surface});
        w.toplevel = try w.create(w.xdg_surface, 1, .{});
        try w.request(w.toplevel, 3, .{app_id});
        try w.setTitle(app_id);
        if (w.decoration_manager != 0) {
            const decoration = try w.create(w.decoration_manager, 1, .{w.toplevel});
            try w.request(decoration, 1, .{@as(u32, 2)}); // Drawn by the compositor.
        }
        if (w.scale_manager != 0 and w.viewporter != 0) {
            w.fractional_scale = try w.create(w.scale_manager, 1, .{w.surface});
            w.viewport = try w.create(w.viewporter, 1, .{w.surface});
        }
        for ([_]Selection{ .clipboard, .primary }) |s| {
            const state = &w.selections[@backingInt(s)];
            if (state.manager != 0 and w.seat != 0) state.device = try w.create(state.manager, 1, .{w.seat});
        }
        try w.request(w.surface, 6, .{});
        while (!w.configured) try w.wait();
        return w;
    }

    fn connect(environ: *const std.process.Environ.Map) !posix.fd_t {
        // A compositor may pass an open connection.
        if (environ.get("WAYLAND_SOCKET")) |number| return std.fmt.parseInt(posix.fd_t, number, 10) catch error.NoWaylandDisplay;
        const name = environ.get("WAYLAND_DISPLAY") orelse "wayland-0";
        var address: linux.sockaddr.un = .{ .path = @splat(0) };
        const room = address.path[0 .. address.path.len - 1];
        _ = if (std.mem.startsWith(u8, name, "/"))
            std.fmt.bufPrint(room, "{s}", .{name}) catch return error.NoWaylandDisplay
        else
            std.fmt.bufPrint(room, "{s}/{s}", .{ environ.get("XDG_RUNTIME_DIR") orelse return error.NoWaylandDisplay, name }) catch
                return error.NoWaylandDisplay;
        const opened = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
        if (linux.errno(opened) != .SUCCESS) return error.NoWaylandDisplay;
        const fd: posix.fd_t = @intCast(opened);
        errdefer _ = linux.close(fd);
        if (linux.errno(linux.connect(fd, &address, @sizeOf(linux.sockaddr.un))) != .SUCCESS) return error.NoWaylandDisplay;
        return fd;
    }

    pub fn close(w: *Window) void {
        if (w.fd >= 0) _ = linux.close(w.fd);
        for (w.buffers.items) |b| w.freeBuffer(b);
        for (w.in_fds.items) |fd| _ = linux.close(fd);
        for (w.out_fds.items) |fd| _ = linux.close(fd);
        for (w.selections) |s| w.gpa.free(s.copied);
        for (w.events.items) |*event| if (event.* == .keymap) event.keymap.deinit();
        w.buffers.deinit(w.gpa);
        w.out.deinit(w.gpa);
        w.out_fds.deinit(w.gpa);
        w.in.deinit(w.gpa);
        w.in_fds.deinit(w.gpa);
        w.events.deinit(w.gpa);
        w.free_ids.deinit(w.gpa);
        w.gpa.destroy(w);
    }

    pub fn setTitle(w: *Window, title: []const u8) !void {
        var len: usize = @min(title.len, 512);
        while (len > 0 and len < title.len and title[len] & 0xC0 == 0x80) len -= 1;
        const text = title[0..len];
        if (!std.unicode.utf8ValidateSlice(text) or std.mem.findScalar(u8, text, 0) != null) return;
        try w.request(w.toplevel, 2, .{text});
    }

    pub fn setCursor(w: *Window, cursor: Cursor) !void {
        const serial = w.enter_serial orelse return;
        if (w.cursor_device == 0 or w.cursor == cursor) return;
        try w.request(w.cursor_device, 1, .{ serial, @as(u32, @backingInt(cursor)) });
        w.cursor = cursor;
    }

    /// Of the pixels in a buffer.
    pub fn pixelSize(w: *const Window) [2]usize {
        return .{ w.toPixels(w.width), w.toPixels(w.height) };
    }

    fn toPixels(w: *const Window, v: u32) usize {
        return @max(1, (v * w.scale + 60) / 120);
    }

    // Drawing

    /// A buffer to draw on, unless it is too early for the next frame.
    pub fn acquire(w: *Window) !?*Buffer {
        if (w.frame_callback != 0) return null;
        const width, const height = w.pixelSize();
        var i: usize = 0;
        while (i < w.buffers.items.len) {
            const b = w.buffers.items[i];
            if (b.busy) {
                i += 1;
            } else if (b.width == width and b.height == height) {
                return b;
            } else {
                try w.request(b.id, 0, .{});
                _ = w.buffers.swapRemove(i);
                w.freeBuffer(b);
            }
        }
        if (w.buffers.items.len >= 4) return null;
        return try w.createBuffer(width, height);
    }

    fn freeBuffer(w: *Window, b: *Buffer) void {
        posix.munmap(b.memory);
        b.rows.deinit(w.gpa);
        w.gpa.destroy(b);
    }

    fn createBuffer(w: *Window, width: usize, height: usize) !*Buffer {
        const stride = width * 4;
        const size = stride * height;
        if (size > std.math.maxInt(i32)) return error.WindowTooLarge;
        const opened = linux.memfd_create("terminal-frame", linux.MFD.CLOEXEC);
        if (linux.errno(opened) != .SUCCESS) return error.OutOfMemory;
        const fd: posix.fd_t = @intCast(opened);
        // The queue owns the file from here on.
        w.out_fds.append(w.gpa, fd) catch |err| {
            _ = linux.close(fd);
            return err;
        };
        if (linux.errno(linux.ftruncate(fd, @intCast(size))) != .SUCCESS) return error.OutOfMemory;
        const memory = try posix.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
        errdefer posix.munmap(memory);
        const pool = try w.create(w.shm, 0, .{@as(u32, @intCast(size))});
        const xrgb = 1;
        const id = try w.create(pool, 0, .{ @as(u32, 0), @as(u32, @intCast(width)), @as(u32, @intCast(height)), @as(u32, @intCast(stride)), @as(u32, xrgb) });
        try w.request(pool, 1, .{});
        const b = try w.gpa.create(Buffer);
        errdefer w.gpa.destroy(b);
        b.* = .{ .id = id, .memory = memory, .width = width, .height = height };
        try w.buffers.append(w.gpa, b);
        return b;
    }

    /// Shows a buffer, in which only some rows of pixels are new.
    pub fn present(w: *Window, b: *Buffer, top: usize, bottom: usize) !void {
        b.busy = true;
        if (w.viewport != 0) {
            try w.request(w.viewport, 2, .{ w.width, w.height });
        } else try w.request(w.surface, 8, .{w.scale / 120});
        try w.request(w.surface, 1, .{ b.id, @as(u32, 0), @as(u32, 0) });
        try w.request(w.surface, 9, .{ @as(u32, 0), @as(u32, @intCast(top)), @as(u32, @intCast(b.width)), @as(u32, @intCast(bottom - top)) });
        w.frame_callback = try w.create(w.surface, 3, .{});
        try w.request(w.surface, 6, .{});
    }

    // Copying and pasting

    pub fn copy(w: *Window, which: Selection, text: []const u8) !void {
        const s = &w.selections[@backingInt(which)];
        if (s.device == 0) return;
        const owned = try w.gpa.dupe(u8, text);
        w.gpa.free(s.copied);
        s.copied = owned;
        const r = requestsOf(which);
        if (s.source != 0) try w.request(s.source, r.destroy_source, .{});
        s.source = try w.create(s.manager, 0, .{});
        for (text_types) |t| try w.request(s.source, 0, .{t});
        try w.request(s.device, r.set_selection, .{ s.source, w.serial });
    }

    pub fn copied(w: *const Window, which: Selection) []const u8 {
        return w.selections[@backingInt(which)].copied;
    }

    /// Returns a file from which the text can be read, once it arrives.
    pub fn paste(w: *Window, which: Selection) !?posix.fd_t {
        const s = &w.selections[@backingInt(which)];
        const offer = s.offer orelse return null;
        const text_type = offer.text_type orelse return null;
        var pipe: [2]posix.fd_t = undefined;
        if (linux.errno(linux.pipe2(&pipe, .{ .CLOEXEC = true, .NONBLOCK = true })) != .SUCCESS) return null;
        errdefer _ = linux.close(pipe[0]);
        w.out_fds.append(w.gpa, pipe[1]) catch |err| {
            _ = linux.close(pipe[1]);
            return err;
        };
        try w.request(offer.id, requestsOf(which).receive, .{text_types[text_type]});
        return pipe[0];
    }

    // The connection

    fn newId(w: *Window) !u32 {
        if (w.free_ids.pop()) |id| return id;
        defer w.next_id += 1;
        return w.next_id;
    }

    /// Sends a request whose first argument is a new object.
    fn create(w: *Window, object: u32, opcode: u16, args: anytype) !u32 {
        const id = try w.newId();
        try w.request(object, opcode, .{id} ++ args);
        return id;
    }

    fn request(w: *Window, object: u32, opcode: u16, args: anytype) !void {
        const start = w.out.items.len;
        errdefer w.out.shrinkRetainingCapacity(start);
        try w.word(object);
        try w.word(0);
        inline for (args) |arg| switch (@TypeOf(arg)) {
            u32 => try w.word(arg),
            []const u8 => {
                try w.word(@intCast(arg.len + 1));
                try w.out.appendSlice(w.gpa, arg);
                try w.out.appendNTimes(w.gpa, 0, 4 - arg.len % 4);
            },
            else => |T| @compileError("unsupported argument type " ++ @typeName(T)),
        };
        const size: u32 = @intCast(w.out.items.len - start);
        std.debug.assert(size <= 4096);
        std.mem.writeInt(u32, w.out.items[start + 4 ..][0..4], size << 16 | opcode, .native);
    }

    fn word(w: *Window, value: u32) !void {
        try w.out.appendSlice(w.gpa, std.mem.asBytes(&value));
    }

    const max_fds = 28;

    fn flush(w: *Window) !void {
        var sent: usize = 0;
        while (sent < w.out.items.len) {
            const fds = w.out_fds.items[0..@min(w.out_fds.items.len, max_fds)];
            var control: [Io.net.cmsg.space(max_fds * 4)]u8 align(@alignOf(linux.cmsghdr)) = undefined;
            const header: *linux.cmsghdr = @ptrCast(&control);
            header.* = .{ .len = Io.net.cmsg.len(fds.len * 4), .level = linux.SOL.SOCKET, .type = linux.SCM.RIGHTS };
            @memcpy(control[@sizeOf(linux.cmsghdr)..][0 .. fds.len * 4], std.mem.sliceAsBytes(fds));
            const rest = w.out.items[sent..];
            const iov: [1]posix.iovec_const = .{.{ .base = rest.ptr, .len = rest.len }};
            const message: linux.msghdr_const = .{
                .name = null,
                .namelen = 0,
                .iov = &iov,
                .iovlen = 1,
                .control = if (fds.len > 0) &control else null,
                .controllen = if (fds.len > 0) Io.net.cmsg.space(fds.len * 4) else 0,
                .flags = 0,
            };
            const rc = linux.sendmsg(w.fd, &message, linux.MSG.NOSIGNAL);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    sent += rc;
                    for (fds) |fd| _ = linux.close(fd);
                    w.out_fds.replaceRangeAssumeCapacity(0, fds.len, &.{});
                },
                .INTR => {},
                else => return error.WaylandDisconnected,
            }
        }
        w.out.clearRetainingCapacity();
    }

    fn roundtrip(w: *Window) !void {
        w.sync = try w.create(display, 0, .{});
        while (w.sync != 0) try w.wait();
    }

    fn wait(w: *Window) !void {
        try w.flush();
        var poll = [_]posix.pollfd{.{ .fd = w.fd, .events = posix.POLL.IN }};
        _ = try posix.poll(&poll, -1);
        try w.receive();
    }

    /// Waits for one of the files, and adds what happened to the window to `events`. The first
    /// file is for the window to choose.
    pub fn waitForEvents(w: *Window, polls: []posix.pollfd, timeout_ms: i32, _: platform.Redraw) !void {
        try w.flush();
        polls[0] = .{ .fd = w.fd, .events = posix.POLL.IN };
        _ = try posix.poll(polls, timeout_ms);
        if (polls[0].revents != 0) try w.receive();
    }

    /// Reads what has arrived and adds to `events`.
    fn receive(w: *Window) !void {
        try w.in.ensureUnusedCapacity(w.gpa, 16 * 1024);
        const space = w.in.unusedCapacitySlice();
        var control: [Io.net.cmsg.space(max_fds * 4)]u8 align(@alignOf(linux.cmsghdr)) = undefined;
        var iov: [1]posix.iovec = .{.{ .base = space.ptr, .len = space.len }};
        var message: linux.msghdr = .{
            .name = null,
            .namelen = 0,
            .iov = &iov,
            .iovlen = 1,
            .control = &control,
            .controllen = control.len,
            .flags = 0,
        };
        const rc = linux.recvmsg(w.fd, &message, linux.MSG.DONTWAIT | linux.MSG.CMSG_CLOEXEC);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .AGAIN, .INTR => return,
            else => return error.WaylandDisconnected,
        }
        if (rc == 0) return error.WaylandDisconnected;
        w.in.items.len += rc;
        var it: Io.net.cmsg.Iterator = .{ .control = @alignCast(control[0..message.controllen]) };
        while (it.next()) |m| {
            if (m.header.level != linux.SOL.SOCKET or m.header.type != linux.SCM.RIGHTS) continue;
            for (0..m.data.len / 4) |i| {
                try w.in_fds.append(w.gpa, std.mem.readInt(i32, m.data[i * 4 ..][0..4], .native));
            }
        }

        var pos: usize = 0;
        while (w.in.items.len - pos >= 8) {
            const head = w.in.items[pos..][0..8];
            const object = std.mem.readInt(u32, head[0..4], .native);
            const second = std.mem.readInt(u32, head[4..8], .native);
            const size = second >> 16;
            if (size < 8) return error.WaylandProtocol;
            if (w.in.items.len - pos < size) break;
            var args: Args = .{ .bytes = w.in.items[pos + 8 .. pos + size] };
            try w.dispatch(object, @truncate(second), &args);
            pos += size;
        }
        w.in.replaceRangeAssumeCapacity(0, pos, &.{});
    }

    const Args = struct {
        bytes: []const u8,

        fn uint(a: *Args) !u32 {
            if (a.bytes.len < 4) return error.WaylandProtocol;
            defer a.bytes = a.bytes[4..];
            return std.mem.readInt(u32, a.bytes[0..4], .native);
        }
        fn int(a: *Args) !i32 {
            return @bitCast(try a.uint());
        }
        fn fixed(a: *Args) !f32 {
            return @as(f32, @floatFromInt(try a.int())) / 256;
        }
        fn string(a: *Args) ![]const u8 {
            const len = try a.uint();
            const padded = std.mem.alignForward(usize, len, 4);
            if (len == 0 or padded > a.bytes.len) return error.WaylandProtocol;
            defer a.bytes = a.bytes[padded..];
            return a.bytes[0 .. len - 1];
        }
    };

    fn takeFd(w: *Window) !posix.fd_t {
        if (w.in_fds.items.len == 0) return error.WaylandProtocol;
        return w.in_fds.orderedRemove(0);
    }

    fn emit(w: *Window, event: Event) !void {
        try w.events.append(w.gpa, event);
    }

    fn dispatch(w: *Window, object: u32, opcode: u16, args: *Args) !void {
        if (object == 0) return error.WaylandProtocol;
        if (object == display) switch (opcode) {
            0 => {
                const id = try args.uint();
                const code = try args.uint();
                std.log.err("wayland: object {d}, code {d}: {s}", .{ id, code, try args.string() });
                return error.WaylandProtocol;
            },
            1 => try w.free_ids.append(w.gpa, try args.uint()),
            else => {},
        } else if (object == w.registry) {
            if (opcode == 0) try w.global(args);
        } else if (object == w.sync) {
            w.sync = 0;
        } else if (object == w.frame_callback) {
            w.frame_callback = 0;
            try w.emit(.frame);
        } else if (object == w.wm_base) {
            try w.request(w.wm_base, 3, .{try args.uint()});
        } else if (object == w.toplevel) switch (opcode) {
            0 => {
                w.pending_width = try args.uint();
                w.pending_height = try args.uint();
            },
            1 => try w.emit(.close),
            else => {},
        } else if (object == w.xdg_surface) {
            try w.request(w.xdg_surface, 4, .{try args.uint()});
            const width = if (w.pending_width == 0) w.width else w.pending_width;
            const height = if (w.pending_height == 0) w.height else w.pending_height;
            if (!w.configured or width != w.width or height != w.height) {
                w.width = width;
                w.height = height;
                w.configured = true;
                try w.emit(.resize);
            }
        } else if (object == w.surface) {
            if (opcode == 2 and w.fractional_scale == 0) try w.setScale(try args.uint() *| 120);
        } else if (object == w.fractional_scale) {
            try w.setScale(try args.uint());
        } else if (object == w.seat) {
            if (opcode == 0) try w.seatCapabilities(try args.uint());
        } else if (object == w.pointer) {
            try w.pointerEvent(opcode, args);
        } else if (object == w.keyboard) {
            try w.keyboardEvent(opcode, args);
        } else if (!try w.selectionEvent(object, opcode, args)) {
            for (w.buffers.items) |b| if (b.id == object) {
                b.busy = false;
                // Drawing may have been waiting for it.
                try w.emit(.frame);
            };
        }
    }

    fn global(w: *Window, args: *Args) !void {
        const name = try args.uint();
        const interface = try args.string();
        const version = try args.uint();
        const Known = struct { []const u8, *u32, u32, u32 };
        for ([_]Known{
            .{ "wl_compositor", &w.compositor, 4, 6 },
            .{ "wl_shm", &w.shm, 1, 1 },
            .{ "xdg_wm_base", &w.wm_base, 1, 1 },
            .{ "wl_seat", &w.seat, 1, 8 },
            .{ "wl_data_device_manager", &w.selections[0].manager, 1, 1 },
            .{ "zwp_primary_selection_device_manager_v1", &w.selections[1].manager, 1, 1 },
            .{ "zxdg_decoration_manager_v1", &w.decoration_manager, 1, 1 },
            .{ "wp_cursor_shape_manager_v1", &w.cursor_manager, 1, 1 },
            .{ "wp_fractional_scale_manager_v1", &w.scale_manager, 1, 1 },
            .{ "wp_viewporter", &w.viewporter, 1, 1 },
        }) |known| {
            const wanted, const id, const min_version, const max_version = known;
            if (!std.mem.eql(u8, interface, wanted) or id.* != 0 or version < min_version) continue;
            const bound = @min(version, max_version);
            if (id == &w.seat) w.seat_version = bound;
            id.* = try w.newId();
            try w.request(w.registry, 0, .{ name, wanted, bound, id.* });
        }
    }

    fn setScale(w: *Window, scale: u32) !void {
        const clamped = std.math.clamp(scale, 60, 8 * 120);
        if (clamped == w.scale) return;
        w.scale = clamped;
        try w.emit(.resize);
    }

    fn seatCapabilities(w: *Window, capabilities: u32) !void {
        const has_pointer = capabilities & 1 != 0;
        const has_keyboard = capabilities & 2 != 0;
        if (has_pointer and w.pointer == 0) {
            w.pointer = try w.create(w.seat, 0, .{});
            if (w.cursor_manager != 0) w.cursor_device = try w.create(w.cursor_manager, 1, .{w.pointer});
        }
        if (!has_pointer and w.pointer != 0) {
            if (w.cursor_device != 0) try w.request(w.cursor_device, 0, .{});
            if (w.seat_version >= 3) try w.request(w.pointer, 1, .{});
            w.cursor_device = 0;
            w.enter_serial = null;
            w.pointer = 0;
        }
        if (has_keyboard and w.keyboard == 0) w.keyboard = try w.create(w.seat, 1, .{});
        if (!has_keyboard and w.keyboard != 0) {
            if (w.seat_version >= 3) try w.request(w.keyboard, 0, .{});
            w.keyboard = 0;
            try w.emit(.{ .focus = false });
        }
    }

    fn pointerEvent(w: *Window, opcode: u16, args: *Args) !void {
        switch (opcode) {
            0 => {
                w.enter_serial = try args.uint();
                w.cursor = null;
                _ = try args.uint();
                try w.emit(.{ .pointer = .{ .x = try args.fixed(), .y = try args.fixed() } });
            },
            1 => {
                w.enter_serial = null;
                try w.emit(.pointer_left);
            },
            2 => {
                _ = try args.uint();
                try w.emit(.{ .pointer = .{ .x = try args.fixed(), .y = try args.fixed() } });
            },
            3 => {
                w.serial = try args.uint();
                _ = try args.uint();
                const code = try args.uint();
                try w.emit(.{ .button = .{ .code = code, .pressed = try args.uint() == 1 } });
            },
            4 => {
                _ = try args.uint();
                const vertical = try args.uint() == 0;
                const value = try args.fixed();
                if (vertical) w.axis_pixels += value;
                if (w.seat_version < 5) try w.scrollFrame();
            },
            5 => try w.scrollFrame(),
            8, 9 => {
                const vertical = try args.uint() == 0;
                const value: f32 = @floatFromInt(try args.int());
                if (vertical) w.axis_clicks += if (opcode == 9) value / 120 else value;
            },
            else => {},
        }
    }

    fn scrollFrame(w: *Window) !void {
        if (w.axis_pixels != 0 or w.axis_clicks != 0) try w.emit(.{ .scroll = .{ .clicks = w.axis_clicks, .pixels = w.axis_pixels } });
        w.axis_pixels = 0;
        w.axis_clicks = 0;
    }

    fn keyboardEvent(w: *Window, opcode: u16, args: *Args) !void {
        switch (opcode) {
            0 => {
                const format = try args.uint();
                const fd = try w.takeFd();
                defer _ = linux.close(fd);
                const size = try args.uint();
                if (format != 1 or size == 0) return;
                const text = posix.mmap(null, size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0) catch return;
                defer posix.munmap(text);
                var keymap = Keymap.parse(w.gpa, std.mem.sliceTo(text, 0)) catch |err| switch (err) {
                    error.OutOfMemory => |e| return e,
                    error.InvalidKeymap => return std.log.warn("cannot read the keyboard layout", .{}),
                };
                errdefer keymap.deinit();
                try w.emit(.{ .keymap = keymap });
            },
            1 => {
                w.serial = try args.uint();
                try w.emit(.{ .focus = true });
            },
            2 => try w.emit(.{ .focus = false }),
            3 => {
                w.serial = try args.uint();
                _ = try args.uint();
                const code = try args.uint();
                const state = try args.uint();
                // XKB counts from 8, as X11 did.
                if (state <= 1) try w.emit(.{ .key = .{ .code = code +| 8, .pressed = state == 1 } });
            },
            4 => {
                _ = try args.uint();
                const active = try args.uint() | try args.uint() | try args.uint();
                try w.emit(.{ .modifiers = .{ .active = @bitCast(@as(u8, @truncate(active))), .layout = try args.uint() } });
            },
            5 => {
                w.repeat_rate = @intCast(@max(0, try args.int()));
                w.repeat_delay = @intCast(@max(0, try args.int()));
            },
            else => {},
        }
    }

    fn selectionEvent(w: *Window, object: u32, opcode: u16, args: *Args) !bool {
        for (&w.selections, [_]Selection{ .clipboard, .primary }) |*s, which| {
            const r = requestsOf(which);
            const chosen: u16 = if (which == .clipboard) 5 else 1;
            if (object == s.device) {
                if (opcode == 0) {
                    // It takes the place of one that was dragged over us.
                    if (s.announced) |old| try w.request(old.id, r.destroy_offer, .{});
                    s.announced = .{ .id = try args.uint() };
                } else if (opcode == chosen) {
                    const id = try args.uint();
                    if (s.offer) |old| if (old.id != id) try w.request(old.id, r.destroy_offer, .{});
                    s.offer = null;
                    if (s.announced) |a| if (a.id == id) {
                        s.offer = a;
                        s.announced = null;
                    };
                }
                return true;
            }
            if (object == s.source) {
                const send: u16, const cancelled: u16 = if (which == .clipboard) .{ 1, 2 } else .{ 0, 1 };
                if (opcode == send) {
                    try w.emit(.{ .send = .{ .fd = try w.takeFd(), .selection = which } });
                } else if (opcode == cancelled) {
                    try w.request(s.source, r.destroy_source, .{});
                    s.source = 0;
                }
                return true;
            }
            for ([_]*?Offer{ &s.announced, &s.offer }) |slot| if (slot.*) |*offer| if (offer.id == object) {
                if (opcode != 0) return true;
                const mime = try args.string();
                for (text_types, 0..) |t, i| {
                    if (std.mem.eql(u8, t, mime)) offer.text_type = @min(i, offer.text_type orelse i);
                }
                return true;
            };
        }
        return false;
    }
};
