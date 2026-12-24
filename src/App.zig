//! Connects the window, the terminal and the program which runs in it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const linux = std.os.linux;
const posix = std.posix;
const config = @import("config.zig");
const input = @import("input.zig");
const Keymap = @import("Keymap.zig");
const Library = @import("font/Library.zig");
const Pty = @import("Pty.zig");
const Renderer = @import("Renderer.zig");
const Selection = @import("Selection.zig");
const Terminal = @import("Terminal.zig");
const wayland = @import("wayland.zig");

const App = @This();

gpa: Allocator,
environ: std.process.Environ,
/// To start another terminal like this one.
own_argv: [:null]?[*:0]const u8,
window: *wayland.Window,
library: *Library,
terminal: Terminal,
renderer: Renderer,
pty: Pty,
font_size: f32,
running: bool = true,
focused: bool = false,
/// Something may look different than what the window shows.
dirty: bool = true,
/// When the program started to hold back its output.
synchronized_since: ?u64 = null,

/// What the program has yet to read.
to_program: std.ArrayList(u8) = .empty,
/// Text on its way from another program.
pasting: ?struct { fd: posix.fd_t, text: std.ArrayList(u8) = .empty } = null,
/// Text on its way to other programs.
sending: std.ArrayList(Transfer) = .empty,

repeat: ?struct { code: u32, at: u64 } = null,
selection: ?Selection = null,
selecting: bool = false,
pointer: struct { x: usize = 0, y: usize = 0 } = .{},
/// Which button the program knows to be held, or 3 for none.
held: u8 = 3,
last_click: struct { at: u64 = 0, x: usize = 0, y: usize = 0, count: u8 = 0 } = .{},
scroll_rest: f32 = 0,

const Transfer = struct { fd: posix.fd_t, text: []const u8, sent: usize = 0 };

const ns_per_ms = std.time.ns_per_ms;
const synchronized_limit = 150 * ns_per_ms;
const double_click = 400 * ns_per_ms;
const max_paste = 64 << 20;

pub const Options = struct {
    argv: []const [:0]const u8,
    font_size: f32,
    own_argv: [:null]?[*:0]const u8,
};

pub fn run(init: std.process.Init, library: *Library, options: Options) !void {
    const gpa = init.gpa;
    // Writing to a program which stopped reading is not fatal.
    const ignore: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.IGN }, .mask = linux.sigemptyset(), .flags = 0 };
    _ = linux.sigaction(.PIPE, &ignore, null);

    library.setSize(pixelsFromPoints(options.font_size, 120));
    const window = try wayland.Window.open(
        gpa,
        init.environ_map,
        "terminal",
        @intCast(library.metrics.width * config.columns + 2 * config.padding),
        @intCast(library.metrics.height * config.rows + 2 * config.padding),
    );
    defer window.close();

    var app: App = .{
        .gpa = gpa,
        .environ = init.minimal.environ,
        .own_argv = options.own_argv,
        .window = window,
        .library = library,
        .terminal = undefined,
        .renderer = .{ .gpa = gpa, .library = library },
        .pty = undefined,
        .font_size = options.font_size,
    };
    const size = app.gridSize();
    app.terminal = try .init(gpa, size[0], size[1]);
    defer app.terminal.deinit();
    app.pty = try .spawn(init.arena.allocator(), options.argv, init.environ_map, size[0], size[1]);
    defer app.deinit();
    while (app.running) try app.turn();
}

fn deinit(app: *App) void {
    app.pty.deinit();
    app.renderer.deinit();
    app.to_program.deinit(app.gpa);
    if (app.pasting) |*p| {
        _ = linux.close(p.fd);
        p.text.deinit(app.gpa);
    }
    for (app.sending.items) |t| app.endTransfer(t);
    app.sending.deinit(app.gpa);
}

fn now() u64 {
    var t: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &t);
    return @as(u64, @intCast(t.sec)) * std.time.ns_per_s + @as(u64, @intCast(t.nsec));
}

fn pixelsFromPoints(points: f32, scale: u32) f32 {
    return points * 96 / 72 * @as(f32, @floatFromInt(scale)) / 120;
}

/// Sets the font for the window's scale, and returns how many cells fit.
fn gridSize(app: *App) [2]usize {
    const scale = app.window.scale;
    app.library.setSize(pixelsFromPoints(app.font_size, scale));
    app.renderer.padding = config.padding * scale / 120;
    const width, const height = app.window.pixelSize();
    const metrics = app.library.metrics;
    return .{
        @max(2, (width -| 2 * app.renderer.padding) / metrics.width),
        @max(1, (height -| 2 * app.renderer.padding) / metrics.height),
    };
}

fn resize(app: *App) !void {
    const cols, const rows = app.gridSize();
    app.dirty = true;
    if (cols == app.terminal.primary.cols and rows == app.terminal.primary.lines.len) return;
    try app.terminal.resize(cols, rows);
    app.pty.resize(cols, rows, cols * app.library.metrics.width, rows * app.library.metrics.height);
    app.selection = null;
    app.selecting = false;
}

/// Waits for something to happen, and deals with it.
fn turn(app: *App) !void {
    try app.window.flush();

    const max_sending = 8;
    var polls: [4 + max_sending]posix.pollfd = undefined;
    polls[0] = .{ .fd = app.window.fd, .events = posix.POLL.IN };
    polls[1] = .{ .fd = app.pty.fd, .events = posix.POLL.IN | @as(i16, if (app.to_program.items.len > 0) posix.POLL.OUT else 0) };
    polls[2] = .{ .fd = app.pty.pid_fd, .events = posix.POLL.IN };
    polls[3] = .{ .fd = if (app.pasting) |p| p.fd else -1, .events = posix.POLL.IN };
    const sending = @min(app.sending.items.len, max_sending);
    for (polls[4..][0..sending], app.sending.items[0..sending]) |*p, t| p.* = .{ .fd = t.fd, .events = posix.POLL.OUT };
    _ = try posix.poll(polls[0 .. 4 + sending], app.timeout());

    if (polls[0].revents != 0) try app.window.receive();
    // Handling an event can start transfers, but these are all at the end.
    for (app.window.events.items) |event| try app.handle(event);
    app.window.events.clearRetainingCapacity();

    if (app.repeat) |*r| if (now() >= r.at) {
        r.at = @max(r.at + std.time.ns_per_s / app.window.repeat_rate, now());
        try app.key(r.code, .repeat);
    };
    if (polls[3].revents != 0) try app.continuePaste();
    if (polls[1].revents & posix.POLL.OUT != 0) try app.writeToProgram();
    if (polls[1].revents & ~@as(i16, posix.POLL.OUT) != 0) try app.readFromProgram();
    if (polls[2].revents != 0) {
        try app.readFromProgram();
        app.running = false;
    }
    var i = sending;
    while (i > 0) {
        i -= 1;
        if (polls[4 + i].revents != 0) app.continueTransfer(i);
    }
    try app.draw();
}

/// In milliseconds.
fn timeout(app: *const App) i32 {
    var at: u64 = std.math.maxInt(u64);
    if (app.repeat) |r| at = r.at;
    if (app.synchronized_since) |s| if (app.dirty) {
        at = @min(at, s + synchronized_limit);
    };
    if (at == std.math.maxInt(u64)) return -1;
    return @intCast(std.math.divCeil(u64, at -| now(), ns_per_ms) catch unreachable);
}

fn draw(app: *App) !void {
    if (!app.dirty or !app.running) return;
    if (app.synchronized_since) |s| if (now() < s + synchronized_limit) return;
    const buffer = (try app.window.acquire()) orelse return;
    const selection = if (app.selection) |s| s.range(app.terminal.screen()) else null;
    const view: Renderer.View = .{ .focused = app.focused, .selection = selection };
    if (try app.renderer.draw(&app.terminal, buffer, view)) |area| try app.window.present(buffer, area[0], area[1]);
    app.dirty = false;
}

// The program

fn readFromProgram(app: *App) !void {
    var buf: [64 * 1024]u8 = undefined;
    // Go on for a while when there is much to read, but not forever.
    const start = now();
    while (now() - start < 8 * ns_per_ms) {
        const rc = linux.read(app.pty.fd, &buf, buf.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            .AGAIN => break,
            // All programs have closed the terminal.
            else => {
                app.running = false;
                break;
            },
        }
        if (rc == 0) break;
        try app.terminal.feed(buf[0..rc]);
        app.dirty = true;
    }

    const t = &app.terminal;
    if (!t.modes.synchronized) app.synchronized_since = null else if (app.synchronized_since == null) app.synchronized_since = start;
    if (t.reply.items.len > 0) {
        try app.to_program.appendSlice(app.gpa, t.reply.items);
        t.reply.clearRetainingCapacity();
        try app.writeToProgram();
    }
    if (t.title_changed) {
        t.title_changed = false;
        try app.window.setTitle(t.title.items);
    }
    if (t.copied) |c| {
        defer {
            app.gpa.free(c.text);
            t.copied = null;
        }
        try app.window.copy(if (c.primary) .primary else .clipboard, c.text);
    }
}

fn writeToProgram(app: *App) !void {
    const text = app.to_program.items;
    var sent: usize = 0;
    while (sent < text.len) {
        const rc = linux.write(app.pty.fd, text[sent..].ptr, text.len - sent);
        switch (linux.errno(rc)) {
            .SUCCESS => sent += rc,
            .INTR => {},
            else => break,
        }
    }
    app.to_program.replaceRangeAssumeCapacity(0, sent, &.{});
}

// Events

fn handle(app: *App, event: wayland.Event) !void {
    switch (event) {
        .resize => try app.resize(),
        .frame => {},
        .close => app.running = false,
        .focus => |focused| {
            app.focused = focused;
            app.dirty = true;
            app.repeat = null;
            if (app.terminal.modes.focus_events) {
                try app.to_program.appendSlice(app.gpa, if (focused) "\x1b[I" else "\x1b[O");
                try app.writeToProgram();
            }
        },
        .key => |k| {
            if (k.pressed) {
                const rate = app.window.repeat_rate;
                const repeats = rate > 0 and !(app.symbolOf(k.code) orelse return).symbol.isModifier();
                if (repeats) app.repeat = .{ .code = k.code, .at = now() + app.window.repeat_delay * ns_per_ms };
            } else if (app.repeat) |r| {
                if (r.code == k.code) app.repeat = null;
            }
            try app.key(k.code, if (k.pressed) .press else .release);
        },
        .pointer => |p| try app.movePointer(p.x, p.y),
        .button => |b| try app.button(b.code, b.pressed),
        .scroll => |s| try app.scroll(s.clicks, s.pixels),
        .send => |s| {
            const nonblocking: u32 = @bitCast(linux.O{ .NONBLOCK = true });
            _ = linux.fcntl(s.fd, linux.F.SETFL, nonblocking);
            const text = try app.gpa.dupe(u8, app.window.selections[@backingInt(s.selection)].copied);
            try app.sending.append(app.gpa, .{ .fd = s.fd, .text = text });
        },
    }
}

fn symbolOf(app: *App, code: u32) ?Keymap.Pressed {
    const keymap = &(app.window.keymap orelse return null);
    return keymap.press(code, app.window.modifiers, app.window.layout);
}

fn key(app: *App, code: u32, event: @FieldType(input.Key, "event")) !void {
    const pressed = app.symbolOf(code) orelse return;
    const latin = app.window.keymap.?.latin(code);
    const modifiers = app.window.modifiers;
    if (event != .release and try app.shortcut(pressed.symbol, latin, modifiers)) return;

    const before = app.to_program.items.len;
    try input.encodeKey(app.gpa, &app.to_program, .{
        .symbol = pressed.symbol,
        .base = pressed.base,
        .shifted = pressed.shifted,
        .latin = latin,
        .modifiers = modifiers,
        .event = event,
    }, app.terminal.keyboardFlags(), app.terminal.modes.application_cursor);
    if (app.to_program.items.len == before) return;
    if (event != .release and !pressed.symbol.isModifier()) app.returnToPrompt();
    try app.writeToProgram();
}

fn returnToPrompt(app: *App) void {
    if (app.terminal.scrolled == 0 and app.selection == null) return;
    app.terminal.scrolled = 0;
    app.selection = null;
    app.dirty = true;
}

/// Returns whether the key was for the terminal itself.
fn shortcut(app: *App, symbol: Keymap.Symbol, latin: ?u21, m: Keymap.Modifiers) !bool {
    if (m.alt or m.super) return false;
    if (m.control) switch (latin orelse symbol.character() orelse 0) {
        '=', '+' => try app.zoom(app.font_size + 1),
        // With shift, this is control and an underscore.
        '-' => if (!m.shift) try app.zoom(app.font_size - 1) else return false,
        '0' => if (!m.shift) try app.zoom(config.font_size) else return false,
        'c' => if (m.shift) try app.copySelection(.clipboard) else return false,
        'v' => if (m.shift) try app.paste(.clipboard) else return false,
        'n' => if (m.shift) app.pty.spawnTerminal(app.own_argv, app.environ) else return false,
        else => return false,
    } else if (m.shift) {
        const page: isize = @intCast(app.terminal.primary.lines.len);
        switch (symbol) {
            .page_up => app.terminal.scrollView(page - 1),
            .page_down => app.terminal.scrollView(1 - page),
            .home => app.terminal.scrollView(std.math.maxInt(isize)),
            .end => app.terminal.scrollView(-std.math.maxInt(isize)),
            .insert => try app.paste(.primary),
            else => return false,
        }
        app.dirty = true;
    } else return false;
    return true;
}

fn zoom(app: *App, size: f32) !void {
    app.font_size = std.math.clamp(size, 4, 72);
    try app.resize();
}

// The mouse

fn movePointer(app: *App, x: f32, y: f32) !void {
    const metrics = app.library.metrics;
    const scale = @as(f32, @floatFromInt(app.window.scale)) / 120;
    const padding: f32 = @floatFromInt(app.renderer.padding);
    const column = @floor((x * scale - padding) / @as(f32, @floatFromInt(metrics.width)));
    const line = @floor((y * scale - padding) / @as(f32, @floatFromInt(metrics.height)));
    const last_line: f32 = @floatFromInt(app.terminal.primary.lines.len - 1);
    const last_column: f32 = @floatFromInt(app.terminal.primary.cols - 1);
    const old = app.pointer;
    app.pointer = .{
        .x = @intFromFloat(std.math.clamp(column, 0, last_column)),
        .y = @intFromFloat(std.math.clamp(line, 0, last_line)),
    };
    if (app.selecting) {
        if (line < 0) app.terminal.scrollView(1);
        if (line > last_line) app.terminal.scrollView(-1);
        app.selection.?.head = app.pointedAt();
        app.dirty = true;
    } else if (!std.meta.eql(old, app.pointer)) try app.reportMouse(app.held, .move);
}

fn pointedAt(app: *App) Selection.Point {
    return .{ .row = app.terminal.rowNumber(app.pointer.y), .x = app.pointer.x };
}

fn reportMouse(app: *App, which: u8, action: @FieldType(input.Mouse, "action")) !void {
    try input.encodeMouse(app.gpa, &app.to_program, .{
        .button = which,
        .action = action,
        .x = app.pointer.x,
        .y = app.pointer.y,
        .modifiers = app.window.modifiers,
    }, app.terminal.modes);
    try app.writeToProgram();
}

fn button(app: *App, code: u32, pressed: bool) !void {
    const which: u8 = switch (code) {
        0x110 => 0,
        0x111 => 2,
        0x112 => 1,
        else => return,
    };
    if (!pressed and app.selecting and which == 0) {
        app.selecting = false;
        return app.copySelection(.primary);
    }
    // Shift selects even when the program wants the mouse.
    if (app.held != 3 or app.terminal.modes.mouse != .off and !app.window.modifiers.shift) {
        if (!pressed and app.held == 3) return;
        app.held = if (pressed) which else 3;
        return app.reportMouse(which, if (pressed) .press else .release);
    }
    if (!pressed) return;
    if (which == 1) return app.paste(.primary);
    if (which != 0) return;

    const c = &app.last_click;
    const again = now() - c.at < double_click and c.x == app.pointer.x and c.y == app.pointer.y;
    c.* = .{ .at = now(), .x = app.pointer.x, .y = app.pointer.y, .count = if (again) c.count % 3 + 1 else 1 };
    const at = app.pointedAt();
    app.selection = .{ .anchor = at, .head = at, .unit = switch (c.count) {
        1 => .character,
        2 => .word,
        else => .line,
    } };
    app.selecting = true;
    app.dirty = true;
}

fn scroll(app: *App, clicks: f32, pixels: f32) !void {
    const t = &app.terminal;
    const scale = @as(f32, @floatFromInt(app.window.scale)) / 120;
    const wants_mouse = t.modes.mouse != .off and !app.window.modifiers.shift;
    const per_click: f32 = if (wants_mouse) 1 else config.lines_per_wheel_click;
    app.scroll_rest += if (clicks != 0) clicks * per_click else pixels * scale / @as(f32, @floatFromInt(app.library.metrics.height));
    const lines: isize = @intFromFloat(std.math.clamp(@trunc(app.scroll_rest), -1000, 1000));
    if (lines == 0) return;
    app.scroll_rest -= @floatFromInt(lines);
    if (wants_mouse) {
        for (0..@abs(lines)) |_| try app.reportMouse(if (lines < 0) 64 else 65, .press);
    } else if (t.on_alternate) {
        if (!t.modes.alternate_scroll) return;
        const symbol: Keymap.Symbol = if (lines < 0) .up else .down;
        for (0..@abs(lines)) |_| {
            const arrow: input.Key = .{ .symbol = symbol, .base = symbol, .shifted = symbol };
            try input.encodeKey(app.gpa, &app.to_program, arrow, t.keyboardFlags(), t.modes.application_cursor);
        }
        try app.writeToProgram();
    } else {
        t.scrollView(-lines);
        app.dirty = true;
    }
}

// Copying and pasting

fn copySelection(app: *App, which: wayland.Selection) !void {
    const selection = app.selection orelse return;
    const text = try selection.text(app.gpa, &app.terminal);
    defer app.gpa.free(text);
    if (text.len > 0) try app.window.copy(which, text);
}

fn paste(app: *App, which: wayland.Selection) !void {
    if (app.pasting != null) return;
    if (try app.window.paste(which)) |fd| app.pasting = .{ .fd = fd };
}

fn continuePaste(app: *App) !void {
    const p = &app.pasting.?;
    var buf: [16 * 1024]u8 = undefined;
    while (true) {
        const rc = linux.read(p.fd, &buf, buf.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            .AGAIN => return,
            else => break,
        }
        if (rc == 0 or p.text.items.len > max_paste) break;
        try p.text.appendSlice(app.gpa, buf[0..rc]);
    }
    defer {
        _ = linux.close(p.fd);
        p.text.deinit(app.gpa);
        app.pasting = null;
    }
    app.returnToPrompt();
    const bracketed = app.terminal.modes.bracketed_paste;
    if (bracketed) try app.to_program.appendSlice(app.gpa, "\x1b[200~");
    try appendPasted(app.gpa, &app.to_program, p.text.items, bracketed);
    if (bracketed) try app.to_program.appendSlice(app.gpa, "\x1b[201~");
    try app.writeToProgram();
}

/// Leaves out what could end the brackets or act like a key.
fn appendPasted(gpa: Allocator, out: *std.ArrayList(u8), text: []const u8, bracketed: bool) !void {
    try out.ensureUnusedCapacity(gpa, text.len);
    for (text, 0..) |c, i| switch (c) {
        '\n' => if (bracketed) out.appendAssumeCapacity('\n') else if (i == 0 or text[i - 1] != '\r') out.appendAssumeCapacity('\r'),
        '\t', '\r', 0x20...0x7E, 0x80...0xFF => out.appendAssumeCapacity(c),
        else => {},
    };
}

test appendPasted {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try appendPasted(gpa, &out, "a\x1b[201~\r\nb\n\x03é", false);
    try std.testing.expectEqualStrings("a[201~\rb\ré", out.items);
}

fn continueTransfer(app: *App, i: usize) void {
    const t = &app.sending.items[i];
    while (t.sent < t.text.len) {
        const rc = linux.write(t.fd, t.text[t.sent..].ptr, t.text.len - t.sent);
        switch (linux.errno(rc)) {
            .SUCCESS => t.sent += rc,
            .INTR => {},
            .AGAIN => return,
            else => break,
        }
    }
    app.endTransfer(app.sending.swapRemove(i));
}

fn endTransfer(app: *App, t: Transfer) void {
    _ = linux.close(t.fd);
    app.gpa.free(t.text);
}
