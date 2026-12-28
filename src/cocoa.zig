//! A window on macOS. It calls AppKit through the runtime of Objective-C, which is a C library.

const std = @import("std");
const builtin = @import("builtin");
const config = @import("config.zig");
const Keymap = @import("Keymap.zig");
const platform = @import("platform.zig");
const Allocator = std.mem.Allocator;
const posix = std.posix;
const Event = platform.Event;
const Cursor = platform.Cursor;
const Selection = platform.Selection;

const Id = *anyopaque;
const Sel = *opaque {};
const Point = extern struct { x: f64, y: f64 };
const Size = extern struct { width: f64, height: f64 };
const Rect = extern struct { origin: Point, size: Size };

extern "c" fn objc_msgSend() void;
extern "c" fn objc_msgSend_stret() void;
extern "c" fn objc_getClass(name: [*:0]const u8) ?Id;
extern "c" fn sel_registerName(name: [*:0]const u8) Sel;
extern "c" fn objc_allocateClassPair(superclass: Id, name: [*:0]const u8, extra: usize) ?Id;
extern "c" fn objc_registerClassPair(class: Id) void;
extern "c" fn class_addMethod(class: Id, name: Sel, function: *const anyopaque, types: [*:0]const u8) bool;
extern "c" fn objc_autoreleasePoolPush() ?*anyopaque;
extern "c" fn objc_autoreleasePoolPop(pool: ?*anyopaque) void;

extern "c" const NSDefaultRunLoopMode: Id;
extern "c" const NSRunLoopCommonModes: Id;
extern "c" const NSEventTrackingRunLoopMode: Id;
extern "c" const NSAppearanceNameDarkAqua: Id;
extern "c" const kCAGravityTopLeft: Id;

extern "c" fn CFRelease(object: Id) void;
extern "c" fn CFDataGetBytePtr(data: Id) *const anyopaque;
extern "c" fn CFRunLoopGetMain() Id;
extern "c" fn CFRunLoopAddSource(loop: Id, source: Id, mode: Id) void;
extern "c" fn CFRunLoopAddTimer(loop: Id, timer: Id, mode: Id) void;
extern "c" fn CFRunLoopTimerCreate(allocator: ?Id, first: f64, interval: f64, flags: c_ulong, order: c_long, call: *const fn (Id, ?*anyopaque) callconv(.c) void, context: ?*anyopaque) ?Id;
extern "c" fn CFRunLoopTimerInvalidate(timer: Id) void;
extern "c" fn CFFileDescriptorCreate(allocator: ?Id, fd: c_int, close: u8, call: *const fn (Id, c_ulong, ?*anyopaque) callconv(.c) void, context: ?*anyopaque) ?Id;
extern "c" fn CFFileDescriptorCreateRunLoopSource(allocator: ?Id, descriptor: Id, order: c_long) ?Id;
extern "c" fn CFFileDescriptorEnableCallBacks(descriptor: Id, types: c_ulong) void;
extern "c" fn CFFileDescriptorInvalidate(descriptor: Id) void;

extern "c" const kIOSurfaceWidth: Id;
extern "c" const kIOSurfaceHeight: Id;
extern "c" const kIOSurfaceBytesPerElement: Id;
extern "c" const kIOSurfaceBytesPerRow: Id;
extern "c" const kIOSurfacePixelFormat: Id;
extern "c" const kIOSurfaceColorSpace: Id;
extern "c" const kCGColorSpaceSRGB: Id;
extern "c" fn IOSurfaceCreate(properties: Id) ?Id;
extern "c" fn IOSurfaceGetBaseAddress(surface: Id) [*]align(16) u8;
extern "c" fn IOSurfaceGetBytesPerRow(surface: Id) usize;
extern "c" fn IOSurfaceIsInUse(surface: Id) u8;
extern "c" fn IOSurfaceLock(surface: Id, options: u32, seed: ?*u32) c_int;
extern "c" fn IOSurfaceUnlock(surface: Id, options: u32, seed: ?*u32) c_int;
extern "c" fn IOSurfaceSetValue(surface: Id, key: Id, value: Id) void;
extern "c" fn CGColorSpaceCreateWithName(name: Id) ?Id;
extern "c" fn CGColorSpaceCopyPropertyList(space: Id) ?Id;

extern "c" const kTISPropertyUnicodeKeyLayoutData: Id;
extern "c" const kTISNotifySelectedKeyboardInputSourceChanged: Id;
extern "c" fn TISCopyCurrentKeyboardLayoutInputSource() ?Id;
extern "c" fn TISCopyCurrentASCIICapableKeyboardLayoutInputSource() ?Id;
extern "c" fn TISGetInputSourceProperty(source: Id, key: Id) ?Id;
extern "c" fn LMGetKbdType() u8;
extern "c" fn UCKeyTranslate(layout: *const anyopaque, code: u16, action: u16, modifiers: u32, keyboard: u32, options: u32, dead_keys: *u32, max: c_ulong, len: *c_ulong, out: [*]u16) i32;

pub fn explain(err: anyerror) ?[]const u8 {
    return if (err == error.NoDisplay) "cannot connect to the window server" else null;
}

/// Sends a message to an object. The arguments must have the exact types that the method takes.
fn send(comptime Result: type, target: Id, comptime name: [:0]const u8, args: anytype) Result {
    // Only Intel has a separate function for results that do not fit in registers.
    const function: *const anyopaque = if (builtin.cpu.arch == .x86_64 and @sizeOf(Result) > 16) &objc_msgSend_stret else &objc_msgSend;
    const s = sel_registerName(name);
    const A = @TypeOf(args);
    return switch (args.len) {
        0 => @as(*const fn (Id, Sel) callconv(.c) Result, @ptrCast(@alignCast(function)))(target, s),
        1 => @as(*const fn (Id, Sel, Arg(A, 0)) callconv(.c) Result, @ptrCast(@alignCast(function)))(target, s, args[0]),
        2 => @as(*const fn (Id, Sel, Arg(A, 0), Arg(A, 1)) callconv(.c) Result, @ptrCast(@alignCast(function)))(target, s, args[0], args[1]),
        3 => @as(*const fn (Id, Sel, Arg(A, 0), Arg(A, 1), Arg(A, 2)) callconv(.c) Result, @ptrCast(@alignCast(function)))(target, s, args[0], args[1], args[2]),
        4 => @as(*const fn (Id, Sel, Arg(A, 0), Arg(A, 1), Arg(A, 2), Arg(A, 3)) callconv(.c) Result, @ptrCast(@alignCast(function)))(target, s, args[0], args[1], args[2], args[3]),
        9 => @as(*const fn (Id, Sel, Arg(A, 0), Arg(A, 1), Arg(A, 2), Arg(A, 3), Arg(A, 4), Arg(A, 5), Arg(A, 6), Arg(A, 7), Arg(A, 8)) callconv(.c) Result, @ptrCast(@alignCast(function)))(target, s, args[0], args[1], args[2], args[3], args[4], args[5], args[6], args[7], args[8]),
        else => @compileError("unsupported number of arguments"),
    };
}

fn Arg(comptime Args: type, comptime index: usize) type {
    return @TypeOf(@as(Args, undefined)[index]);
}

fn class(comptime name: [:0]const u8) Id {
    return objc_getClass(name) orelse @panic("AppKit lacks the class " ++ name);
}

fn string(text: [:0]const u8) Id {
    return send(Id, class("NSString"), "stringWithUTF8String:", .{text.ptr});
}

/// For the caller to release. Null if the text is not UTF-8.
fn newString(text: []const u8) ?Id {
    const utf8: c_ulong = 4;
    return send(?Id, send(Id, class("NSString"), "alloc", .{}), "initWithBytes:length:encoding:", .{ text.ptr, @as(c_ulong, text.len), utf8 });
}

pub const Buffer = struct {
    surface: Id,
    width: usize,
    height: usize,
    /// Of the surface, whose rows have to be aligned.
    surface_width: usize,
    locked: bool = false,
    /// What each row shows, kept by the renderer.
    rows: std.ArrayList(u64) = .empty,

    pub fn pixels(b: *Buffer) []u32 {
        const bytes = IOSurfaceGetBaseAddress(b.surface);
        return @as([*]u32, @ptrCast(bytes))[0 .. b.surface_width * b.height];
    }

    /// From one row to the next, in pixels.
    pub fn stride(b: *const Buffer) usize {
        return b.surface_width;
    }
};

/// The methods of Objective-C find the window here.
var the_window: ?*Window = null;

pub const Window = struct {
    gpa: Allocator,
    events: std.ArrayList(Event) = .empty,
    buffers: std.ArrayList(*Buffer) = .empty,
    /// The last one presented, which may not count as in use yet.
    shown: ?*Buffer = null,
    /// In points.
    width: u32,
    height: u32,
    /// In 120ths.
    scale: u32 = 120,

    /// Keys to repeat per second, after a delay in milliseconds.
    repeat_rate: u32 = 25,
    repeat_delay: u32 = 600,

    app: Id,
    window: Id,
    view: Id,
    layer: Id,
    /// Tells when the screen can take another frame. Before macOS 14 there is none.
    display_link: ?Id = null,
    is_frame_pending: bool = false,
    tracking_timer: ?Id = null,
    /// Collects the files which are waited for, and is watched by the run loop.
    queue: posix.fd_t = -1,
    descriptor: ?Id = null,
    redraw: ?platform.Redraw = null,
    /// What went wrong while macOS was calling us.
    failure: ?anyerror = null,
    cursor: Cursor = .text,
    pointer_inside: bool = false,
    /// The clipboard's text while it is pasted, and the primary selection, which only we have.
    texts: [2][]const u8 = .{ "", "" },

    pub fn open(gpa: Allocator, _: *const std.process.Environ.Map, _: []const u8, width: u32, height: u32) !*Window {
        std.debug.assert(the_window == null);
        const pool = objc_autoreleasePoolPush();
        defer objc_autoreleasePoolPop(pool);
        const app = send(?Id, class("NSApplication"), "sharedApplication", .{}) orelse return error.NoDisplay;
        if (send(?Id, class("NSScreen"), "mainScreen", .{}) == null) return error.NoDisplay;
        _ = send(bool, app, "setActivationPolicy:", .{@as(c_long, 0)});

        const w = try gpa.create(Window);
        errdefer gpa.destroy(w);
        const queue = std.c.kqueue();
        if (queue < 0) return error.SystemResources;
        errdefer _ = std.c.close(queue);
        _ = std.c.fcntl(queue, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
        const descriptor = CFFileDescriptorCreate(null, queue, 0, woken, null) orelse return error.SystemResources;
        const source = CFFileDescriptorCreateRunLoopSource(null, descriptor, 0) orelse return error.SystemResources;
        defer CFRelease(source);
        CFRunLoopAddSource(CFRunLoopGetMain(), source, NSDefaultRunLoopMode);

        const view_class = try viewClass();
        const frame: Rect = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = @floatFromInt(width), .height = @floatFromInt(height) } };
        const titled_closable_miniaturizable_resizable: c_ulong = 0xF;
        const window = send(Id, send(Id, class("NSWindow"), "alloc", .{}), "initWithContentRect:styleMask:backing:defer:", .{ frame, titled_closable_miniaturizable_resizable, @as(c_ulong, 2), false });
        const view = send(Id, send(Id, view_class, "alloc", .{}), "initWithFrame:", .{frame});
        const layer = send(Id, send(Id, class("CALayer"), "alloc", .{}), "init", .{});
        w.* = .{ .gpa = gpa, .width = width, .height = height, .app = app, .window = window, .view = view, .layer = layer, .queue = queue, .descriptor = descriptor };
        the_window = w;

        send(void, layer, "setOpaque:", .{true});
        send(void, layer, "setMasksToBounds:", .{true});
        send(void, layer, "setContentsGravity:", .{kCAGravityTopLeft});
        // In this order, the view leaves the content of the layer to us.
        send(void, view, "setLayer:", .{layer});
        send(void, view, "setWantsLayer:", .{true});
        const entered_moved_cursor_active_app_visible: c_ulong = 0x01 | 0x02 | 0x04 | 0x40 | 0x200;
        const area = send(Id, send(Id, class("NSTrackingArea"), "alloc", .{}), "initWithRect:options:owner:userInfo:", .{ frame, entered_moved_cursor_active_app_visible, view, @as(?Id, null) });
        send(void, view, "addTrackingArea:", .{area});
        send(void, area, "release", .{});

        send(void, window, "setReleasedWhenClosed:", .{false});
        send(void, window, "setTabbingMode:", .{@as(c_long, 2)});
        send(void, window, "setContentMinSize:", .{Size{ .width = 160, .height = 80 }});
        send(void, window, "setAppearance:", .{send(?Id, class("NSAppearance"), "appearanceNamed:", .{NSAppearanceNameDarkAqua})});
        // Seen where the window has grown before it is drawn again.
        send(void, window, "setBackgroundColor:", .{send(Id, class("NSColor"), "colorWithSRGBRed:green:blue:alpha:", .{ channel(16), channel(8), channel(0), @as(f64, 1) })});
        send(void, window, "setContentView:", .{view});
        _ = send(bool, window, "makeFirstResponder:", .{view});
        send(void, window, "setDelegate:", .{view});
        send(void, app, "setDelegate:", .{view});
        addMenu(app);
        send(void, app, "finishLaunching", .{});
        send(void, window, "center", .{});
        send(void, window, "makeKeyAndOrderFront:", .{@as(?Id, null)});
        send(void, app, "activateIgnoringOtherApps:", .{true});

        if (send(bool, view, "respondsToSelector:", .{sel_registerName("displayLinkWithTarget:selector:")})) {
            const link = send(Id, send(Id, view, "displayLinkWithTarget:selector:", .{ view, sel_registerName("frameShown:") }), "retain", .{});
            send(void, link, "setPaused:", .{true});
            send(void, link, "addToRunLoop:forMode:", .{ send(Id, class("NSRunLoop"), "mainRunLoop", .{}), NSRunLoopCommonModes });
            w.display_link = link;
        }
        if (CFRunLoopTimerCreate(null, 0, 1.0 / 60.0, 0, 0, trackingTick, null)) |timer| {
            CFRunLoopAddTimer(CFRunLoopGetMain(), timer, NSEventTrackingRunLoopMode);
            w.tracking_timer = timer;
        }
        send(void, send(Id, class("NSDistributedNotificationCenter"), "defaultCenter", .{}), "addObserver:selector:name:object:", .{
            view, sel_registerName("layoutChanged:"), kTISNotifySelectedKeyboardInputSourceChanged, @as(?Id, null),
        });

        w.measure();
        w.readLayout();
        const delay = send(f64, class("NSEvent"), "keyRepeatDelay", .{});
        const interval = send(f64, class("NSEvent"), "keyRepeatInterval", .{});
        // Without repetition the interval is huge.
        w.repeat_rate = if (interval > 0.001 and interval < 10) @intFromFloat(@max(1, @round(1 / interval))) else 0;
        w.repeat_delay = @intFromFloat(std.math.clamp(delay * 1000, 1, 10_000));
        return w;
    }

    fn channel(comptime offset: u5) f64 {
        return @as(f64, @floatFromInt(config.background >> offset & 0xFF)) / 255;
    }

    pub fn close(w: *Window) void {
        const pool = objc_autoreleasePoolPush();
        defer objc_autoreleasePoolPop(pool);
        the_window = null;
        send(void, send(Id, class("NSDistributedNotificationCenter"), "defaultCenter", .{}), "removeObserver:", .{w.view});
        if (w.tracking_timer) |timer| {
            CFRunLoopTimerInvalidate(timer);
            CFRelease(timer);
        }
        if (w.descriptor) |d| {
            CFFileDescriptorInvalidate(d);
            CFRelease(d);
        }
        _ = std.c.close(w.queue);
        if (w.display_link) |link| {
            send(void, link, "invalidate", .{});
            send(void, link, "release", .{});
        }
        send(void, w.app, "setDelegate:", .{@as(?Id, null)});
        send(void, w.window, "setDelegate:", .{@as(?Id, null)});
        send(void, w.window, "close", .{});
        send(void, w.window, "release", .{});
        send(void, w.view, "release", .{});
        send(void, w.layer, "release", .{});
        for (w.buffers.items) |b| w.free(b);
        for (w.texts) |t| w.gpa.free(t);
        for (w.events.items) |*event| if (event.* == .keymap) event.keymap.deinit();
        w.buffers.deinit(w.gpa);
        w.events.deinit(w.gpa);
        w.gpa.destroy(w);
    }

    pub fn setTitle(w: *Window, title: []const u8) !void {
        const pool = objc_autoreleasePoolPush();
        defer objc_autoreleasePoolPop(pool);
        const text = newString(title) orelse return;
        defer send(void, text, "release", .{});
        send(void, w.window, "setTitle:", .{text});
    }

    pub fn setCursor(w: *Window, cursor: Cursor) !void {
        if (w.cursor == cursor) return;
        w.cursor = cursor;
        if (w.pointer_inside) w.showCursor();
    }

    fn showCursor(w: *Window) void {
        const pool = objc_autoreleasePoolPush();
        defer objc_autoreleasePoolPop(pool);
        const NSCursor = class("NSCursor");
        const cursor = switch (w.cursor) {
            .pointer => send(Id, NSCursor, "pointingHandCursor", .{}),
            .text => send(Id, NSCursor, "IBeamCursor", .{}),
        };
        send(void, cursor, "set", .{});
    }

    /// Of the pixels in a buffer.
    pub fn pixelSize(w: *const Window) [2]usize {
        return .{ w.width * w.scale / 120, w.height * w.scale / 120 };
    }

    // Drawing

    /// A buffer to draw on, unless it is too early for the next frame. An event tells when to try again.
    pub fn acquire(w: *Window) !?*Buffer {
        if (w.is_frame_pending) return null;
        const width, const height = w.pixelSize();
        var i: usize = 0;
        while (i < w.buffers.items.len) {
            const b = w.buffers.items[i];
            if (b.width != width or b.height != height) {
                // The layer has its own reference.
                if (w.shown == b) w.shown = null;
                _ = w.buffers.swapRemove(i);
                w.free(b);
            } else if (b == w.shown or IOSurfaceIsInUse(b.surface) != 0) {
                i += 1;
            } else return try lock(b);
        }
        if (w.buffers.items.len >= 4 and w.display_link != null) {
            w.awaitFrame();
            return null;
        }
        try w.buffers.ensureUnusedCapacity(w.gpa, 1);
        const b = try w.createBuffer(width, height);
        w.buffers.appendAssumeCapacity(b);
        return try lock(b);
    }

    /// Stays locked if there turns out to be nothing to draw.
    fn lock(b: *Buffer) !*Buffer {
        if (!b.locked and IOSurfaceLock(b.surface, 0, null) != 0) return error.CannotLockSurface;
        b.locked = true;
        return b;
    }

    fn createBuffer(w: *Window, width: usize, height: usize) !*Buffer {
        const pool = objc_autoreleasePoolPush();
        defer objc_autoreleasePoolPop(pool);
        // Core Animation wants rows of a multiple of 64 bytes.
        const surface_width = std.mem.alignForward(usize, width, 16);
        const properties = send(Id, class("NSMutableDictionary"), "dictionary", .{});
        const bgra = 0x42475241;
        for (
            [_]Id{ kIOSurfaceWidth, kIOSurfaceHeight, kIOSurfaceBytesPerElement, kIOSurfaceBytesPerRow, kIOSurfacePixelFormat },
            [_]c_longlong{ @intCast(surface_width), @intCast(height), 4, @intCast(surface_width * 4), bgra },
        ) |key, value| {
            send(void, properties, "setObject:forKey:", .{ send(Id, class("NSNumber"), "numberWithLongLong:", .{value}), key });
        }
        const b = try w.gpa.create(Buffer);
        errdefer w.gpa.destroy(b);
        b.* = .{ .surface = IOSurfaceCreate(properties) orelse return error.OutOfMemory, .width = width, .height = height, .surface_width = surface_width };
        errdefer CFRelease(b.surface);
        if (IOSurfaceGetBytesPerRow(b.surface) != surface_width * 4) return error.UnsupportedSurface;
        if (CGColorSpaceCreateWithName(kCGColorSpaceSRGB)) |space| {
            defer CFRelease(space);
            if (CGColorSpaceCopyPropertyList(space)) |list| {
                defer CFRelease(list);
                IOSurfaceSetValue(b.surface, kIOSurfaceColorSpace, list);
            }
        }
        return b;
    }

    fn free(w: *Window, b: *Buffer) void {
        if (b.locked) _ = IOSurfaceUnlock(b.surface, 0, null);
        CFRelease(b.surface);
        b.rows.deinit(w.gpa);
        w.gpa.destroy(b);
    }

    /// Shows a buffer, in which only some rows of pixels are new.
    pub fn present(w: *Window, b: *Buffer, _: usize, _: usize) !void {
        const pool = objc_autoreleasePoolPush();
        defer objc_autoreleasePoolPop(pool);
        // The renderer leaves out the opacity. It may also have drawn rows which are not new on
        // the screen, but were missing in this buffer.
        for (b.pixels()) |*p| p.* |= 0xFF000000;
        _ = IOSurfaceUnlock(b.surface, 0, null);
        b.locked = false;
        const CATransaction = class("CATransaction");
        send(void, CATransaction, "begin", .{});
        send(void, CATransaction, "setDisableActions:", .{true});
        send(void, w.layer, "setContentsScale:", .{@as(f64, @floatFromInt(w.scale)) / 120});
        send(void, w.layer, "setContents:", .{b.surface});
        send(void, CATransaction, "commit", .{});
        w.shown = b;
        w.awaitFrame();
    }

    fn awaitFrame(w: *Window) void {
        const link = w.display_link orelse return;
        w.is_frame_pending = true;
        send(void, link, "setPaused:", .{false});
    }

    // Copying and pasting

    pub fn copy(w: *Window, which: Selection, text: []const u8) !void {
        if (which == .primary) return w.keep(which, try w.gpa.dupe(u8, text));
        const pool = objc_autoreleasePoolPush();
        defer objc_autoreleasePoolPop(pool);
        writeText(send(?Id, class("NSPasteboard"), "generalPasteboard", .{}) orelse return, text);
    }

    pub fn copied(w: *const Window, which: Selection) []const u8 {
        return w.texts[@backingInt(which)];
    }

    fn keep(w: *Window, which: Selection, text: []const u8) void {
        w.gpa.free(w.copied(which));
        w.texts[@backingInt(which)] = text;
    }

    /// Returns a file from which the text can be read, once it arrives. We send it to ourselves,
    /// as if from another program, which is how Wayland does it.
    pub fn paste(w: *Window, which: Selection) !?posix.fd_t {
        if (which == .clipboard) {
            const pool = objc_autoreleasePoolPush();
            defer objc_autoreleasePoolPop(pool);
            const board = send(?Id, class("NSPasteboard"), "generalPasteboard", .{}) orelse return null;
            w.keep(which, try readText(w.gpa, board) orelse return null);
        }
        if (w.copied(which).len == 0) return null;
        try w.events.ensureUnusedCapacity(w.gpa, 1);
        var pipe: [2]posix.fd_t = undefined;
        if (std.c.pipe(&pipe) != 0) return null;
        for (pipe) |fd| {
            _ = std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
            _ = std.c.fcntl(fd, std.c.F.SETFL, @as(c_int, @bitCast(std.c.O{ .NONBLOCK = true })));
        }
        w.events.appendAssumeCapacity(.{ .send = .{ .fd = pipe[1], .selection = which } });
        return pipe[0];
    }

    // Events

    /// Waits for one of the files, and adds what happened to the window to `events`. The first
    /// file is for the window to choose, but it needs none here.
    pub fn waitForEvents(w: *Window, polls: []posix.pollfd, timeout_ms: i32, redraw: platform.Redraw) !void {
        const pool = objc_autoreleasePoolPush();
        defer objc_autoreleasePoolPop(pool);
        w.redraw = redraw;
        defer w.redraw = null;
        polls[0] = .{ .fd = -1, .events = 0 };

        const NSDate = class("NSDate");
        const past = send(Id, NSDate, "distantPast", .{});
        var until = past;
        if (w.events.items.len == 0 and timeout_ms != 0 and try posix.poll(polls, 0) == 0) {
            for (polls) |p| if (p.fd >= 0) {
                if (p.events & posix.POLL.IN != 0) try w.watch(p.fd, std.c.EVFILT.READ);
                if (p.events & posix.POLL.OUT != 0) try w.watch(p.fd, std.c.EVFILT.WRITE);
            };
            CFFileDescriptorEnableCallBacks(w.descriptor.?, 1);
            until = if (timeout_ms < 0)
                send(Id, NSDate, "distantFuture", .{})
            else
                send(Id, NSDate, "dateWithTimeIntervalSinceNow:", .{@as(f64, @floatFromInt(timeout_ms)) / 1000});
        }
        while (send(?Id, w.app, "nextEventMatchingMask:untilDate:inMode:dequeue:", .{ @as(c_ulonglong, std.math.maxInt(c_ulonglong)), until, NSDefaultRunLoopMode, true })) |event| {
            until = past;
            const key_up = 11;
            // The application swallows these while the command key is down.
            if (send(c_ulong, event, "type", .{}) == key_up and send(c_ulong, event, "modifierFlags", .{}) & Flag.command != 0) {
                send(void, w.window, "sendEvent:", .{event});
            } else send(void, w.app, "sendEvent:", .{event});
        }

        // What was ready is found again below, or next time.
        var ready: [16]std.c.Kevent = undefined;
        const at_once: std.c.timespec = .{ .sec = 0, .nsec = 0 };
        while (std.c.kevent(w.queue, &ready, 0, &ready, ready.len, &at_once) == ready.len) {}
        _ = try posix.poll(polls, 0);
        if (w.failure) |err| return err;
    }

    /// Until the file is ready once. Closing it ends this too.
    fn watch(w: *Window, fd: posix.fd_t, filter: i16) !void {
        const change = [1]std.c.Kevent{.{ .ident = @intCast(fd), .filter = filter, .flags = std.c.EV.ADD | std.c.EV.ONESHOT, .fflags = 0, .data = 0, .udata = 0 }};
        var none: [0]std.c.Kevent = .{};
        // The other end may have gone, which makes the file ready.
        if (std.c.kevent(w.queue, &change, 1, &none, 0, null) < 0) w.interrupt();
    }

    /// Makes `waitForEvents` return.
    fn interrupt(w: *Window) void {
        const application_defined: c_ulong = 15;
        const event = send(?Id, class("NSEvent"), "otherEventWithType:location:modifierFlags:timestamp:windowNumber:context:subtype:data1:data2:", .{
            application_defined, Point{ .x = 0, .y = 0 }, @as(c_ulong, 0), @as(f64, 0),    @as(c_long, 0),
            @as(?Id, null),      @as(c_short, 0),         @as(c_long, 0),  @as(c_long, 0),
        }) orelse return;
        send(void, w.app, "postEvent:atStart:", .{ event, false });
    }

    fn emit(w: *Window, event: Event) void {
        w.events.append(w.gpa, event) catch |err| {
            w.failure = err;
        };
    }

    fn drawNow(w: *Window) void {
        const redraw = w.redraw orelse return;
        if (w.failure != null) return;
        redraw.call(redraw.context) catch |err| {
            w.failure = err;
        };
    }

    /// Looks at the size of the window and the density of its screen.
    fn measure(w: *Window) void {
        const size = send(Rect, w.view, "bounds", .{}).size;
        const width: u32 = @intFromFloat(@max(1, @round(size.width)));
        const height: u32 = @intFromFloat(@max(1, @round(size.height)));
        const scale: u32 = @intFromFloat(std.math.clamp(@round(send(f64, w.window, "backingScaleFactor", .{})), 1, 8) * 120);
        if (width == w.width and height == w.height and scale == w.scale) return;
        w.width = width;
        w.height = height;
        w.scale = scale;
        w.emit(.resize);
        // The new size should show together with the new frame of the window.
        w.is_frame_pending = false;
        w.drawNow();
    }

    fn pointerMoved(w: *Window, event: Id) void {
        const at = send(Point, w.view, "convertPoint:fromView:", .{ send(Point, event, "locationInWindow", .{}), @as(?Id, null) });
        w.emit(.{ .pointer = .{ .x = @floatCast(at.x), .y = @floatCast(at.y) } });
    }

    fn setModifiers(w: *Window, flags: c_ulong) void {
        w.emit(.{ .modifiers = .{ .active = modifiersFrom(flags), .layout = 0 } });
    }

    fn readLayout(w: *Window) void {
        var keymap = currentKeymap(w.gpa) catch |err| {
            w.failure = err;
            return;
        };
        w.events.append(w.gpa, .{ .keymap = keymap }) catch |err| {
            keymap.deinit();
            w.failure = err;
        };
    }
};

// The clipboard

const text_type = "public.utf8-plain-text";

fn readText(gpa: Allocator, board: Id) Allocator.Error!?[]u8 {
    const text = send(?Id, board, "stringForType:", .{string(text_type)}) orelse return null;
    const bytes = send(?[*:0]const u8, text, "UTF8String", .{}) orelse return null;
    return try gpa.dupe(u8, std.mem.span(bytes));
}

fn writeText(board: Id, text: []const u8) void {
    const own = newString(text) orelse return;
    defer send(void, own, "release", .{});
    _ = send(c_long, board, "clearContents", .{});
    _ = send(bool, board, "setString:forType:", .{ own, string(text_type) });
}

test "a clipboard keeps text" {
    const pool = objc_autoreleasePoolPush();
    defer objc_autoreleasePoolPop(pool);
    // Not the one of the user.
    const board = send(?Id, class("NSPasteboard"), "pasteboardWithUniqueName", .{}) orelse return error.SkipZigTest;
    defer send(void, board, "releaseGlobally", .{});
    try std.testing.expectEqual(null, try readText(std.testing.allocator, board));
    writeText(board, "p\u{e4}ss w\u{f6}rd\n\u{1F600}");
    const text = (try readText(std.testing.allocator, board)) orelse return error.SkipZigTest;
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("p\u{e4}ss w\u{f6}rd\n\u{1F600}", text);
}

// The keyboard

const Flag = struct {
    const caps_lock = 1 << 16;
    const shift = 1 << 17;
    const control = 1 << 18;
    const option = 1 << 19;
    const command = 1 << 20;
    // The low bits tell the left and the right key apart.
    const left_option = 0x20;
    const right_option = 0x40;
};

/// The right option key chooses the further characters of a key, as on Linux, and the left one is alt.
fn modifiersFrom(flags: c_ulong) Keymap.Modifiers {
    const right = flags & Flag.right_option != 0;
    return .{
        .shift = flags & Flag.shift != 0,
        .lock = flags & Flag.caps_lock != 0,
        .control = flags & Flag.control != 0,
        .alt = flags & Flag.option != 0 and (!right or flags & Flag.left_option != 0),
        .super = flags & Flag.command != 0,
        .mod5 = right,
    };
}

test modifiersFrom {
    try std.testing.expectEqual(Keymap.Modifiers{ .alt = true }, modifiersFrom(Flag.option | Flag.left_option));
    try std.testing.expectEqual(Keymap.Modifiers{ .mod5 = true }, modifiersFrom(Flag.option | Flag.right_option));
    try std.testing.expectEqual(Keymap.Modifiers{ .super = true, .shift = true }, modifiersFrom(Flag.command | Flag.shift));
}

/// Keys which are the same in all layouts.
fn namedKey(code: u16) ?Keymap.Symbol {
    return switch (code) {
        0x24, 0x4C => .enter,
        0x30 => .tab,
        0x33 => .backspace,
        0x35 => .escape,
        0x36 => .super_right,
        0x37 => .super_left,
        0x38 => .shift_left,
        0x39 => .caps_lock,
        0x3A => .alt_left,
        0x3B => .control_left,
        0x3C => .shift_right,
        0x3D => .level3_shift,
        0x3E => .control_right,
        0x3F => .other, // Fn
        0x47 => .num_lock, // Clear
        0x60 => .f5,
        0x61 => .f6,
        0x62 => .f7,
        0x63 => .f3,
        0x64 => .f8,
        0x65 => .f9,
        0x67 => .f11,
        0x6D => .f10,
        0x6F => .f12,
        0x72 => .insert, // Help
        0x73 => .home,
        0x74 => .page_up,
        0x75 => .delete,
        0x76 => .f4,
        0x77 => .end,
        0x78 => .f2,
        0x79 => .page_down,
        0x7A => .f1,
        0x7B => .left,
        0x7C => .right,
        0x7D => .down,
        0x7E => .up,
        else => null,
    };
}

/// Shift and the right option key.
const key_type: Keymap.Type = .{
    .mask = shift | option,
    .maps = &.{ .{ .modifiers = shift, .level = 1 }, .{ .modifiers = option, .level = 2 }, .{ .modifiers = shift | option, .level = 3 } },
};
const shift = (Keymap.Modifiers{ .shift = true }).bits();
const option = (Keymap.Modifiers{ .mod5 = true }).bits();

/// Has the user's layout, and one with Latin letters for shortcuts.
fn currentKeymap(gpa: Allocator) Allocator.Error!Keymap {
    var keymap: Keymap = .{ .arena = .init(gpa) };
    errdefer keymap.deinit();
    const arena = keymap.arena.allocator();
    const sources = [_]?Id{ TISCopyCurrentKeyboardLayoutInputSource(), TISCopyCurrentASCIICapableKeyboardLayoutInputSource() };
    defer for (sources) |s| if (s) |source| CFRelease(source);
    for (0..128) |number| {
        const code: u16 = @intCast(number);
        if (namedKey(code)) |symbol| {
            const groups = try arena.dupe(Keymap.Group, &.{.{ .type = .{}, .symbols = try arena.dupe(Keymap.Symbol, &.{symbol}) }});
            try keymap.keys.put(arena, code, .{ .groups = groups });
            continue;
        }
        var groups: std.ArrayList(Keymap.Group) = .empty;
        for (sources) |s| {
            const data = TISGetInputSourceProperty(s orelse continue, kTISPropertyUnicodeKeyLayoutData) orelse continue;
            const layout = CFDataGetBytePtr(data);
            const symbols = try arena.alloc(Keymap.Symbol, 4);
            for (symbols, [_]u32{ 0, 2, 8, 2 | 8 }) |*symbol, modifiers| symbol.* = translate(layout, code, modifiers);
            if (symbols[0] != .none) try groups.append(arena, .{ .type = key_type, .symbols = symbols });
        }
        if (groups.items.len > 0) try keymap.keys.put(arena, code, .{ .groups = groups.items });
    }
    return keymap;
}

fn translate(layout: *const anyopaque, code: u16, modifiers: u32) Keymap.Symbol {
    const key_down = 0;
    const no_dead_keys = 1;
    var dead_keys: u32 = 0;
    var units: [4]u16 = undefined;
    var len: c_ulong = 0;
    if (UCKeyTranslate(layout, code, key_down, modifiers, LMGetKbdType(), no_dead_keys, &dead_keys, units.len, &len, &units) != 0) return .none;
    var characters = std.unicode.Utf16LeIterator.init(units[0..len]);
    const cp = (characters.nextCodepoint() catch null) orelse return .none;
    return if (cp < 0x20 or cp == 0x7F) .none else @fromBackingInt(@as(u32, cp));
}

test currentKeymap {
    var keymap = try currentKeymap(std.testing.allocator);
    defer keymap.deinit();
    try std.testing.expectEqual(.enter, keymap.press(0x24, .{}, 0).?.symbol);
    // Every machine has a layout with Latin letters.
    var letters: usize = 0;
    for (0..128) |code| {
        if (keymap.latin(@intCast(code))) |c| letters += @intFromBool(c >= 'a' and c <= 'z');
    }
    if (letters == 0) return error.SkipZigTest;
    try std.testing.expectEqual(26, letters);
}

fn woken(_: Id, _: c_ulong, _: ?*anyopaque) callconv(.c) void {
    const pool = objc_autoreleasePoolPush();
    defer objc_autoreleasePoolPop(pool);
    if (the_window) |w| w.interrupt();
}

/// Called only while macOS keeps control, such as when the user drags an edge of the window.
fn trackingTick(_: Id, _: ?*anyopaque) callconv(.c) void {
    const pool = objc_autoreleasePoolPush();
    defer objc_autoreleasePoolPop(pool);
    if (the_window) |w| w.drawNow();
}

fn addMenu(app: Id) void {
    const bar = send(Id, newMenu(""), "autorelease", .{});
    addSubmenu(bar, "Terminal", .{
        .{ "Hide Terminal", "hide:", "h" },
        .{ "Quit Terminal", "terminate:", "q" },
    });
    addSubmenu(bar, "Window", .{
        .{ "Minimize", "performMiniaturize:", "m" },
        .{ "Zoom", "performZoom:", "" },
        .{ "Toggle Full Screen", "toggleFullScreen:", "" },
    });
    send(void, app, "setMainMenu:", .{bar});
}

fn newMenu(title: [:0]const u8) Id {
    return send(Id, send(Id, class("NSMenu"), "alloc", .{}), "initWithTitle:", .{string(title)});
}

fn addSubmenu(bar: Id, title: [:0]const u8, comptime items: anytype) void {
    const menu = send(Id, newMenu(title), "autorelease", .{});
    inline for (items) |item| {
        _ = send(Id, menu, "addItemWithTitle:action:keyEquivalent:", .{ string(item[0]), sel_registerName(item[1]), string(item[2]) });
    }
    const holder = send(Id, bar, "addItemWithTitle:action:keyEquivalent:", .{ string(title), @as(?Sel, null), string("") });
    send(void, holder, "setSubmenu:", .{menu});
}

/// The view is also the delegate of the window and the application.
fn viewClass() !Id {
    const name = "TerminalZigView";
    if (objc_getClass(name)) |c| return c;
    const c = objc_allocateClassPair(class("NSView"), name, 0) orelse return error.OutOfMemory;
    inline for (.{
        .{ "isFlipped", &yes, "B@:" },
        .{ "acceptsFirstResponder", &yes, "B@:" },
        .{ "mouseMoved:", &methods.pointerMoved, "v@:@" },
        .{ "mouseDragged:", &methods.pointerMoved, "v@:@" },
        .{ "rightMouseDragged:", &methods.pointerMoved, "v@:@" },
        .{ "otherMouseDragged:", &methods.pointerMoved, "v@:@" },
        .{ "mouseEntered:", &methods.pointerEntered, "v@:@" },
        .{ "mouseExited:", &methods.pointerLeft, "v@:@" },
        .{ "cursorUpdate:", &methods.cursorUpdate, "v@:@" },
        .{ "mouseDown:", &methods.buttonPressed, "v@:@" },
        .{ "rightMouseDown:", &methods.buttonPressed, "v@:@" },
        .{ "otherMouseDown:", &methods.buttonPressed, "v@:@" },
        .{ "mouseUp:", &methods.buttonReleased, "v@:@" },
        .{ "rightMouseUp:", &methods.buttonReleased, "v@:@" },
        .{ "otherMouseUp:", &methods.buttonReleased, "v@:@" },
        .{ "scrollWheel:", &methods.scrolled, "v@:@" },
        .{ "performKeyEquivalent:", &methods.keyEquivalent, "B@:@" },
        .{ "keyDown:", &methods.keyPressed, "v@:@" },
        .{ "keyUp:", &methods.keyReleased, "v@:@" },
        .{ "flagsChanged:", &methods.flagsChanged, "v@:@" },
        .{ "layoutChanged:", &methods.layoutChanged, "v@:@" },
        .{ "frameShown:", &methods.frameShown, "v@:@" },
        .{ "windowDidResize:", &methods.measure, "v@:@" },
        .{ "windowDidChangeBackingProperties:", &methods.measure, "v@:@" },
        .{ "windowDidBecomeKey:", &methods.keyboardEntered, "v@:@" },
        .{ "windowDidResignKey:", &methods.keyboardLeft, "v@:@" },
        .{ "windowShouldClose:", &methods.shouldClose, "B@:@" },
    }) |method| {
        if (!class_addMethod(c, sel_registerName(method[0]), method[1], method[2])) return error.OutOfMemory;
    }
    objc_registerClassPair(c);
    return c;
}

fn yes(_: Id, _: Sel) callconv(.c) bool {
    return true;
}

const methods = struct {
    fn pointerMoved(_: Id, _: Sel, event: Id) callconv(.c) void {
        if (the_window) |w| w.pointerMoved(event);
    }

    fn pointerEntered(_: Id, _: Sel, event: Id) callconv(.c) void {
        const w = the_window orelse return;
        w.pointer_inside = true;
        w.pointerMoved(event);
    }

    fn pointerLeft(_: Id, _: Sel, _: Id) callconv(.c) void {
        const w = the_window orelse return;
        w.pointer_inside = false;
        w.emit(.pointer_left);
    }

    fn cursorUpdate(_: Id, _: Sel, _: Id) callconv(.c) void {
        if (the_window) |w| w.showCursor();
    }

    fn buttonPressed(_: Id, _: Sel, event: Id) callconv(.c) void {
        buttonChanged(event, true);
    }

    fn buttonReleased(_: Id, _: Sel, event: Id) callconv(.c) void {
        buttonChanged(event, false);
    }

    fn buttonChanged(event: Id, pressed: bool) void {
        const w = the_window orelse return;
        w.pointerMoved(event);
        // Both systems count left, right, middle, back and forward.
        const number: u32 = @intCast(std.math.clamp(send(c_long, event, "buttonNumber", .{}), 0, 31));
        w.emit(.{ .button = .{ .code = 0x110 + number, .pressed = pressed } });
    }

    fn scrolled(_: Id, _: Sel, event: Id) callconv(.c) void {
        const w = the_window orelse return;
        const distance: f32 = @floatCast(-send(f64, event, "scrollingDeltaY", .{}));
        if (distance == 0) return;
        if (send(bool, event, "hasPreciseScrollingDeltas", .{})) {
            w.emit(.{ .scroll = .{ .clicks = 0, .pixels = distance } });
        } else {
            // Slow clicks count for less than one, and fast ones for more.
            w.emit(.{ .scroll = .{ .clicks = std.math.sign(distance) * @max(1, @round(@abs(distance))), .pixels = 0 } });
        }
    }

    /// AppKit would use some keys itself, such as control and tab, or beep.
    fn keyEquivalent(self: Id, selector: Sel, event: Id) callconv(.c) bool {
        const key_down = 10;
        const flags = send(c_ulong, event, "modifierFlags", .{});
        if (send(c_ulong, event, "type", .{}) != key_down or flags & Flag.control == 0 or flags & Flag.command != 0) return false;
        keyPressed(self, selector, event);
        return true;
    }

    fn keyPressed(_: Id, _: Sel, event: Id) callconv(.c) void {
        const w = the_window orelse return;
        // The terminal repeats keys itself.
        if (send(bool, event, "isARepeat", .{})) return;
        w.setModifiers(send(c_ulong, event, "modifierFlags", .{}));
        w.emit(.{ .key = .{ .code = send(c_ushort, event, "keyCode", .{}), .pressed = true } });
    }

    fn keyReleased(_: Id, _: Sel, event: Id) callconv(.c) void {
        const w = the_window orelse return;
        w.emit(.{ .key = .{ .code = send(c_ushort, event, "keyCode", .{}), .pressed = false } });
    }

    fn flagsChanged(_: Id, _: Sel, event: Id) callconv(.c) void {
        const w = the_window orelse return;
        const flags = send(c_ulong, event, "modifierFlags", .{});
        const code = send(c_ushort, event, "keyCode", .{});
        const mask: ?c_ulong = switch (code) {
            0x36 => 0x10,
            0x37 => 0x08,
            0x38 => 0x02,
            0x39 => Flag.caps_lock,
            0x3A => Flag.left_option,
            0x3B => 0x01,
            0x3C => 0x04,
            0x3D => Flag.right_option,
            0x3E => 0x2000,
            else => null,
        };
        if (mask) |m| w.emit(.{ .key = .{ .code = code, .pressed = flags & m != 0 } });
        w.setModifiers(flags);
    }

    fn layoutChanged(_: Id, _: Sel, _: Id) callconv(.c) void {
        const w = the_window orelse return;
        w.readLayout();
        w.interrupt();
    }

    fn keyboardEntered(_: Id, _: Sel, _: Id) callconv(.c) void {
        if (the_window) |w| w.emit(.{ .focus = true });
    }

    fn keyboardLeft(_: Id, _: Sel, _: Id) callconv(.c) void {
        const w = the_window orelse return;
        w.emit(.{ .focus = false });
        w.setModifiers(0);
    }

    fn frameShown(_: Id, _: Sel, link: Id) callconv(.c) void {
        const w = the_window orelse return;
        send(void, link, "setPaused:", .{true});
        w.is_frame_pending = false;
        w.emit(.frame);
        w.interrupt();
    }

    fn measure(_: Id, _: Sel, _: Id) callconv(.c) void {
        if (the_window) |w| w.measure();
    }

    fn shouldClose(_: Id, _: Sel, _: Id) callconv(.c) bool {
        if (the_window) |w| w.emit(.close);
        return false;
    }
};
