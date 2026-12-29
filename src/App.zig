//! Connects the window, the terminal and the program which runs in it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const posix = std.posix;
const system = posix.system;
const config = @import("config.zig");
const input = @import("input.zig");
const Keymap = @import("Keymap.zig");
const Library = @import("font/Library.zig");
const Link = @import("Link.zig");
const platform = @import("platform.zig");
const Pty = @import("Pty.zig");
const Renderer = @import("Renderer.zig");
const Selection = @import("Selection.zig");
const Tab = @import("Tab.zig");

const App = @This();

gpa: Allocator,
environ: std.process.Environ,
environ_map: *const std.process.Environ.Map,
/// What new tabs run.
shell: [:0]const u8,
/// To start another terminal like this one.
own_argv: [:null]?[*:0]const u8,
window: *platform.Window,
library: *Library,
renderer: Renderer,
tabs: std.ArrayList(*Tab) = .empty,
active: usize = 0,
next_tab_id: u64 = 0,
font_size: f32,
running: bool = true,
focused: bool = false,
/// Something may look different than what the window shows.
dirty: bool = true,
polls: std.ArrayList(posix.pollfd) = .empty,

/// Text on its way from another program.
pasting: ?struct { fd: posix.fd_t, tab: *Tab, text: std.ArrayList(u8) = .empty } = null,
/// Text on its way to other programs.
sending: std.ArrayList(Transfer) = .empty,

keymap: ?Keymap = null,
modifiers: Keymap.Modifiers = .{},
layout: u32 = 0,
repeat: ?struct { code: u32, at: u64 } = null,
selecting: bool = false,
/// Where the pointer is in the window, and the cell there.
pointer_at: struct { x: f32 = 0, y: f32 = 0 } = .{},
pointer: struct { x: usize = 0, y: usize = 0 } = .{},
pointer_in_window: bool = false,
pointer_on_bar: bool = false,
/// What it is on in the bar.
hover: ?Renderer.Bar.Target = null,
/// Where the link is which a click would open.
link: ?Selection.Range = null,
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
    shell: [:0]const u8,
    font_size: f32,
    own_argv: [:null]?[*:0]const u8,
};

pub fn run(init: std.process.Init, library: *Library, options: Options) !void {
    const gpa = init.gpa;
    // Writing to a program which stopped reading is not fatal.
    const ignore: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(.PIPE, &ignore, null);

    library.setSize(pixelsFromPoints(options.font_size, 120));
    const window = try platform.Window.open(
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
        .environ_map = init.environ_map,
        .shell = options.shell,
        .own_argv = options.own_argv,
        .window = window,
        .library = library,
        .renderer = .{ .gpa = gpa, .library = library },
        .font_size = options.font_size,
    };
    defer app.deinit();
    try app.openTab(options.argv);
    while (app.running) try app.turn();
}

fn deinit(app: *App) void {
    for (app.tabs.items) |t| t.destroy();
    app.tabs.deinit(app.gpa);
    app.polls.deinit(app.gpa);
    app.renderer.deinit();
    if (app.keymap) |*k| k.deinit();
    if (app.pasting) |*p| {
        _ = system.close(p.fd);
        p.text.deinit(app.gpa);
    }
    for (app.sending.items) |t| app.endTransfer(t);
    app.sending.deinit(app.gpa);
}

fn now() u64 {
    var t: posix.timespec = undefined;
    _ = system.clock_gettime(.MONOTONIC, &t);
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
    app.renderer.bar_height = if (app.tabs.items.len > 1) app.renderer.barHeight(config.tab_height * scale / 120) else 0;
    const width, const height = app.window.pixelSize();
    const metrics = app.library.metrics;
    return .{
        @max(2, (width -| 2 * app.renderer.padding) / metrics.width),
        @max(1, (height -| 2 * app.renderer.padding -| app.renderer.bar_height) / metrics.height),
    };
}

fn resize(app: *App) !void {
    const size = app.gridSize();
    const metrics = app.library.metrics;
    for (app.tabs.items) |t| try t.resize(size, .{ metrics.width, metrics.height });
    if (app.tab().selection == null) app.selecting = false;
    _ = app.locatePointer();
    app.dirty = true;
}

// Tabs

fn tab(app: *const App) *Tab {
    return app.tabs.items[app.active];
}

/// Opens a tab after the current one, and changes to it.
fn openTab(app: *App, argv: []const [:0]const u8) !void {
    Pty.reap();
    const first = app.tabs.items.len == 0;
    try app.tabs.ensureUnusedCapacity(app.gpa, 1);
    const new: *Tab = try .create(app.gpa, app.next_tab_id, argv, app.environ_map, app.gridSize(), if (first) null else app.tab());
    app.next_tab_id += 1;
    if (!first) try app.leaveTab();
    app.active = if (first) 0 else app.active + 1;
    app.tabs.insertAssumeCapacity(app.active, new);
    try app.enterTab();
}

fn changeTab(app: *App, to: usize) !void {
    if (to == app.active) return;
    try app.leaveTab();
    app.active = to;
    try app.enterTab();
}

fn leaveTab(app: *App) !void {
    app.selecting = false;
    app.held = 3;
    app.scroll_rest = 0;
    if (app.focused) try app.tab().reportFocus(false);
}

fn enterTab(app: *App) !void {
    // The bar may have appeared or gone.
    try app.resize();
    try app.window.setTitle(app.tab().terminal.title.items);
    if (app.focused) try app.tab().reportFocus(true);
}

fn closeEndedTabs(app: *App) !void {
    var i = app.tabs.items.len;
    while (i > 0) {
        i -= 1;
        const old = app.tabs.items[i];
        if (!old.ended) continue;
        if (app.pasting) |*p| if (p.tab == old) app.endPaste();
        _ = app.tabs.orderedRemove(i);
        old.destroy();
        Pty.reap();
        if (app.tabs.items.len == 0) {
            app.running = false;
            return;
        }
        if (i < app.active) {
            app.active -= 1;
            try app.resize();
        } else if (i == app.active) {
            app.active = @min(i, app.tabs.items.len - 1);
            app.selecting = false;
            app.held = 3;
            app.repeat = null;
            try app.enterTab();
        } else try app.resize();
    }
}

/// Waits for something to happen, and deals with it.
fn turn(app: *App) !void {
    try app.window.setCursor(if (app.hover != null or app.link != null) .pointer else .text);

    const first_tab = 2;
    const tab_count = app.tabs.items.len;
    const first_sending = first_tab + 2 * tab_count;
    const sending = app.sending.items.len;
    try app.polls.resize(app.gpa, first_sending + sending);
    const polls = app.polls.items;
    polls[1] = .{ .fd = if (app.pasting) |p| p.fd else -1, .events = posix.POLL.IN };
    for (app.tabs.items, 0..) |t, i| {
        const out: i16 = if (t.to_program.items.len > 0) posix.POLL.OUT else 0;
        polls[first_tab + 2 * i] = .{ .fd = t.pty.fd, .events = posix.POLL.IN | out };
        polls[first_tab + 2 * i + 1] = .{ .fd = t.pty.pid_fd, .events = posix.POLL.IN };
    }
    for (polls[first_sending..], app.sending.items) |*p, t| p.* = .{ .fd = t.fd, .events = posix.POLL.OUT };
    try app.window.waitForEvents(polls, app.timeout(), .{ .context = app, .call = redraw });

    // Programs and transfers come before events, which can add to both.
    for (app.tabs.items[0..tab_count], 0..) |t, i| {
        const pty = polls[first_tab + 2 * i].revents;
        if (pty & posix.POLL.OUT != 0) t.flush();
        const program_ended = polls[first_tab + 2 * i + 1].revents != 0;
        if (pty & ~@as(i16, posix.POLL.OUT) != 0 or program_ended) try app.readFromProgram(t);
        if (program_ended) t.ended = true;
    }
    var i = sending;
    while (i > 0) {
        i -= 1;
        if (polls[first_sending + i].revents != 0) app.continueTransfer(i);
    }
    if (polls[1].revents != 0) try app.continuePaste();

    while (app.window.events.items.len > 0 and app.running) {
        try app.handle(app.window.events.orderedRemove(0));
        // The next key is for the tab which is then shown.
        try app.closeEndedTabs();
    }
    if (!app.running) return;
    if (app.repeat) |*r| if (now() >= r.at) {
        r.at = @max(r.at + std.time.ns_per_s / app.window.repeat_rate, now());
        try app.key(r.code, .repeat);
    };
    try app.closeEndedTabs();
    if (!app.running) return;
    try app.updateLink();
    try app.draw();
}

/// Called in the middle of waiting, when no tab may open or close.
fn redraw(context: *anyopaque) anyerror!void {
    const app: *App = @ptrCast(@alignCast(context));
    if (!app.running or app.tabs.items.len == 0) return;
    try app.resize();
    for (app.tabs.items) |t| try app.readFromProgram(t);
    try app.draw();
}

/// In milliseconds.
fn timeout(app: *const App) i32 {
    var at: u64 = std.math.maxInt(u64);
    if (app.repeat) |r| at = r.at;
    if (app.tab().synchronized_since) |s| if (app.dirty) {
        at = @min(at, s + synchronized_limit);
    };
    if (at == std.math.maxInt(u64)) return -1;
    return @intCast(std.math.divCeil(u64, at -| now(), ns_per_ms) catch unreachable);
}

fn draw(app: *App) !void {
    if (!app.dirty or !app.running) return;
    if (app.tab().synchronized_since) |s| if (now() < s + synchronized_limit) return;
    const buffer = (try app.window.acquire()) orelse return;
    const t = app.tab();
    const view: Renderer.View = .{
        .focused = app.focused,
        .selection = if (t.selection) |s| s.range(t.terminal.screen()) else null,
        .link = app.link,
        .tabs = app.tabs.items,
        .active = app.active,
        .hover = app.hover,
    };
    if (try app.renderer.draw(&t.terminal, buffer, view)) |area| try app.window.present(buffer, area[0], area[1]);
    app.dirty = false;
}

// The program

fn readFromProgram(app: *App, from: *Tab) !void {
    var buf: [64 * 1024]u8 = undefined;
    // Go on for a while when there is much to read, but not forever.
    const start = now();
    while (now() - start < 8 * ns_per_ms) {
        const rc = system.read(from.pty.fd, &buf, buf.len);
        switch (posix.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            .AGAIN => break,
            // All programs have closed the terminal.
            else => {
                from.ended = true;
                break;
            },
        }
        // macOS says so when all programs have closed the terminal.
        if (rc == 0) {
            from.ended = true;
            break;
        }
        try from.terminal.feed(buf[0..@intCast(rc)]);
        if (from == app.tab()) app.dirty = true;
    }

    const t = &from.terminal;
    if (!t.modes.synchronized) from.synchronized_since = null else if (from.synchronized_since == null) from.synchronized_since = start;
    if (t.reply.items.len > 0) {
        try from.to_program.appendSlice(app.gpa, t.reply.items);
        t.reply.clearRetainingCapacity();
        from.flush();
    }
    if (t.title_changed) {
        t.title_changed = false;
        if (from == app.tab()) try app.window.setTitle(t.title.items);
        // It is in the bar too.
        app.dirty = true;
    }
    if (t.copied) |c| {
        defer {
            app.gpa.free(c.text);
            t.copied = null;
        }
        try app.window.copy(if (c.primary) .primary else .clipboard, c.text);
    }
}

// Events

fn handle(app: *App, event: platform.Event) !void {
    switch (event) {
        .resize => try app.resize(),
        .frame => {},
        .close => app.running = false,
        .focus => |focused| {
            app.focused = focused;
            app.dirty = true;
            app.repeat = null;
            try app.tab().reportFocus(focused);
        },
        .keymap => |new| {
            if (app.keymap) |*old| old.deinit();
            app.keymap = new;
        },
        .modifiers => |m| {
            app.modifiers = m.active;
            app.layout = m.layout;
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
        .pointer_left => {
            app.pointer_in_window = false;
            _ = app.locatePointer();
        },
        .button => |b| try app.button(b.code, b.pressed),
        .scroll => |s| try app.scroll(s.clicks, s.pixels),
        .send => |s| {
            const nonblocking: u32 = @bitCast(posix.O{ .NONBLOCK = true });
            _ = system.fcntl(s.fd, posix.F.SETFL, @as(usize, nonblocking));
            const text = try app.gpa.dupe(u8, app.window.copied(s.selection));
            try app.sending.append(app.gpa, .{ .fd = s.fd, .text = text });
        },
    }
}

fn symbolOf(app: *App, code: u32) ?Keymap.Pressed {
    const keymap = &(app.keymap orelse return null);
    return keymap.press(code, app.modifiers, app.layout);
}

fn key(app: *App, code: u32, event: @FieldType(input.Key, "event")) !void {
    const pressed = app.symbolOf(code) orelse return;
    const latin = app.keymap.?.latin(code);
    const modifiers = app.modifiers;
    if (event != .release and try app.shortcut(pressed.symbol, latin, modifiers)) return;

    const t = app.tab();
    const before = t.to_program.items.len;
    try input.encodeKey(app.gpa, &t.to_program, .{
        .symbol = pressed.symbol,
        .base = pressed.base,
        .shifted = pressed.shifted,
        .latin = latin,
        .modifiers = modifiers,
        .event = event,
    }, t.terminal.keyboardFlags(), t.terminal.modes.application_cursor);
    if (t.to_program.items.len == before) return;
    if (event != .release and !pressed.symbol.isModifier()) app.returnToPrompt(t);
    t.flush();
}

fn returnToPrompt(app: *App, t: *Tab) void {
    if (t.terminal.scrolled == 0 and t.selection == null) return;
    t.terminal.scrolled = 0;
    t.selection = null;
    app.dirty = true;
}

/// Returns whether the key was for the terminal itself.
fn shortcut(app: *App, symbol: Keymap.Symbol, latin: ?u21, m: Keymap.Modifiers) !bool {
    if (platform.is_macos and m.super and !symbol.isModifier()) return app.commandShortcut(symbol, latin, m);
    if (try app.tabShortcut(symbol, latin, m)) return true;
    if (m.alt or m.super) return false;
    if (m.control) switch (latin orelse symbol.character() orelse 0) {
        '=', '+' => try app.zoom(app.font_size + 1),
        // With shift, this is control and an underscore.
        '-' => if (!m.shift) try app.zoom(app.font_size - 1) else return false,
        '0' => if (!m.shift) try app.zoom(config.font_size) else return false,
        'c' => if (m.shift) try app.copySelection(.clipboard) else return false,
        'v' => if (m.shift) try app.paste(.clipboard) else return false,
        'n' => if (m.shift) app.tab().pty.spawnTerminal(app.own_argv, app.environ) else return false,
        else => return false,
    } else if (m.shift) {
        const page: isize = @intCast(app.tab().terminal.primary.lines.len);
        switch (symbol) {
            .page_up => app.tab().terminal.scrollView(page - 1),
            .page_down => app.tab().terminal.scrollView(1 - page),
            .home => app.tab().terminal.scrollView(std.math.maxInt(isize)),
            .end => app.tab().terminal.scrollView(-std.math.maxInt(isize)),
            .insert => try app.paste(.primary),
            else => return false,
        }
        app.dirty = true;
    } else return false;
    return true;
}

/// What the command key does on macOS. The menu has the rest.
fn commandShortcut(app: *App, symbol: Keymap.Symbol, latin: ?u21, m: Keymap.Modifiers) !bool {
    const count = app.tabs.items.len;
    if (!m.control and !m.alt) switch (latin orelse symbol.character() orelse 0) {
        '=', '+' => {
            try app.zoom(app.font_size + 1);
            return true;
        },
        '[', ']' => |c| if (m.shift) {
            try app.changeTab((app.active + if (c == '[') count - 1 else 1) % count);
            return true;
        },
        else => |c| if (!m.shift) switch (c) {
            '-' => {
                try app.zoom(app.font_size - 1);
                return true;
            },
            '0' => {
                try app.zoom(config.font_size);
                return true;
            },
            '1'...'9' => {
                const to = if (c == '9') count - 1 else c - '1';
                if (to < count) try app.changeTab(to);
                return true;
            },
            'c' => {
                try app.copySelection(.clipboard);
                return true;
            },
            'v' => {
                try app.paste(.clipboard);
                return true;
            },
            't' => {
                try app.openTab(&.{app.shell});
                return true;
            },
            'w' => {
                app.tab().ended = true;
                return true;
            },
            'n' => {
                app.tab().pty.spawnTerminal(app.own_argv, app.environ);
                return true;
            },
            else => {},
        },
    };
    // Only programs which ask for them can tell these keys from plain ones.
    return @as(u5, @bitCast(app.tab().terminal.keyboardFlags())) == 0;
}

/// Keys which change tabs are left to the program while there is only one.
fn tabShortcut(app: *App, symbol: Keymap.Symbol, latin: ?u21, m: Keymap.Modifiers) !bool {
    if (m.super) return false;
    const count = app.tabs.items.len;
    if (m.control and !m.alt) {
        if (m.shift) switch (latin orelse 0) {
            't' => {
                try app.openTab(&.{app.shell});
                return true;
            },
            'w' => {
                app.tab().ended = true;
                return true;
            },
            else => {},
        };
        if (count == 1) return false;
        const back = switch (symbol) {
            .tab => m.shift,
            .page_up => true,
            .page_down => false,
            else => return false,
        };
        try app.changeTab((app.active + if (back) count - 1 else 1) % count);
        return true;
    }
    if (m.alt and !m.control and !m.shift and count > 1) {
        const digit = latin orelse return false;
        if (digit < '1' or digit > '9') return false;
        const to = if (digit == '9') count - 1 else digit - '1';
        if (to >= count) return false;
        try app.changeTab(to);
        return true;
    }
    return false;
}

fn zoom(app: *App, size: f32) !void {
    app.font_size = std.math.clamp(size, 4, 72);
    try app.resize();
}

// The mouse

/// Finds the cell at the pointer, which also changes when the bar comes or goes. Returns
/// -1 if the pointer is above the lines of the terminal, and 1 if below.
fn locatePointer(app: *App) i2 {
    const metrics = app.library.metrics;
    const scale = @as(f32, @floatFromInt(app.window.scale)) / 120;
    const padding: f32 = @floatFromInt(app.renderer.padding);
    const bar: f32 = @floatFromInt(app.renderer.bar_height);
    const column = @floor((app.pointer_at.x * scale - padding) / @as(f32, @floatFromInt(metrics.width)));
    const line = @floor((app.pointer_at.y * scale - padding - bar) / @as(f32, @floatFromInt(metrics.height)));
    const last_line: f32 = @floatFromInt(app.tab().terminal.primary.lines.len - 1);
    const last_column: f32 = @floatFromInt(app.tab().terminal.primary.cols - 1);
    app.pointer = .{
        .x = @intFromFloat(std.math.clamp(column, 0, last_column)),
        .y = @intFromFloat(std.math.clamp(line, 0, last_line)),
    };
    app.pointer_on_bar = app.pointer_at.y * scale < bar;
    const hover = if (app.pointer_in_window and app.pointer_on_bar and !app.selecting and app.held == 3)
        app.renderer.barLayout(app.window.pixelSize()[0], app.tabs.items.len).at(@intFromFloat(@max(0, app.pointer_at.x * scale)))
    else
        null;
    if (!std.meta.eql(hover, app.hover)) app.dirty = true;
    app.hover = hover;
    return if (line < 0) -1 else if (line > last_line) 1 else 0;
}

fn movePointer(app: *App, x: f32, y: f32) !void {
    const old = app.pointer;
    app.pointer_at = .{ .x = x, .y = y };
    app.pointer_in_window = true;
    const outside = app.locatePointer();
    if (app.selecting) {
        if (outside < 0) app.tab().terminal.scrollView(1);
        if (outside > 0) app.tab().terminal.scrollView(-1);
        app.tab().selection.?.head = app.pointedAt();
        app.dirty = true;
    } else if (app.pointer_on_bar and app.held == 3) {
        return;
    } else if (!std.meta.eql(old, app.pointer)) try app.reportMouse(app.held, .move);
}

fn pointedAt(app: *App) Selection.Point {
    return .{ .row = app.tab().terminal.rowNumber(app.pointer.y), .x = app.pointer.x };
}

/// The link at the pointer, while control is held.
fn pointedLink(app: *App) !?Link {
    if (!app.modifiers.control or !app.focused or !app.pointer_in_window or app.pointer_on_bar) return null;
    if (app.selecting or app.held != 3) return null;
    return Link.find(app.gpa, &app.tab().terminal, app.pointedAt());
}

/// Not only the pointer can move, but also the text below it.
fn updateLink(app: *App) !void {
    const link = try app.pointedLink();
    defer if (link) |l| l.deinit(app.gpa);
    const range = if (link) |l| l.range else null;
    if (std.meta.eql(range, app.link)) return;
    app.link = range;
    app.dirty = true;
}

fn reportMouse(app: *App, which: u8, action: @FieldType(input.Mouse, "action")) !void {
    try input.encodeMouse(app.gpa, &app.tab().to_program, .{
        .button = which,
        .action = action,
        .x = app.pointer.x,
        .y = app.pointer.y,
        .modifiers = app.modifiers,
    }, app.tab().terminal.modes);
    app.tab().flush();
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
    if (app.pointer_on_bar and app.held == 3) {
        if (!pressed) return;
        _ = app.locatePointer();
        const at = app.hover orelse return;
        if (which == 1 or which == 0 and at.close) {
            app.tabs.items[at.tab].ended = true;
        } else if (which == 0) try app.changeTab(at.tab);
        return;
    }
    // Links open even when the program wants the mouse.
    if (pressed and which == 0) if (try app.pointedLink()) |link| {
        defer link.deinit(app.gpa);
        return Pty.openUrl(app.gpa, link.url, app.environ, app.environ_map);
    };
    // Shift selects even when the program wants the mouse.
    if (app.held != 3 or app.tab().terminal.modes.mouse != .off and !app.modifiers.shift) {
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
    app.tab().selection = .{ .anchor = at, .head = at, .unit = switch (c.count) {
        1 => .character,
        2 => .word,
        else => .line,
    } };
    app.selecting = true;
    app.dirty = true;
}

fn scroll(app: *App, clicks: f32, pixels: f32) !void {
    const t = &app.tab().terminal;
    const scale = @as(f32, @floatFromInt(app.window.scale)) / 120;
    const wants_mouse = t.modes.mouse != .off and !app.modifiers.shift;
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
            try input.encodeKey(app.gpa, &app.tab().to_program, arrow, t.keyboardFlags(), t.modes.application_cursor);
        }
        app.tab().flush();
    } else {
        t.scrollView(-lines);
        app.dirty = true;
    }
}

// Copying and pasting

fn copySelection(app: *App, which: platform.Selection) !void {
    const selection = app.tab().selection orelse return;
    const text = try selection.text(app.gpa, &app.tab().terminal);
    defer app.gpa.free(text);
    if (text.len > 0) try app.window.copy(which, text);
}

fn paste(app: *App, which: platform.Selection) !void {
    if (app.pasting != null) return;
    if (try app.window.paste(which)) |fd| app.pasting = .{ .fd = fd, .tab = app.tab() };
}

fn continuePaste(app: *App) !void {
    const p = &app.pasting.?;
    var buf: [16 * 1024]u8 = undefined;
    while (true) {
        const rc = system.read(p.fd, &buf, buf.len);
        switch (posix.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            .AGAIN => return,
            else => break,
        }
        if (rc == 0 or p.text.items.len > max_paste) break;
        try p.text.appendSlice(app.gpa, buf[0..@intCast(rc)]);
    }
    defer app.endPaste();
    const to = p.tab;
    app.returnToPrompt(to);
    const bracketed = to.terminal.modes.bracketed_paste;
    if (bracketed) try to.to_program.appendSlice(app.gpa, "\x1b[200~");
    try appendPasted(app.gpa, &to.to_program, p.text.items, bracketed);
    if (bracketed) try to.to_program.appendSlice(app.gpa, "\x1b[201~");
    to.flush();
}

fn endPaste(app: *App) void {
    const p = &app.pasting.?;
    _ = system.close(p.fd);
    p.text.deinit(app.gpa);
    app.pasting = null;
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
        const rc = system.write(t.fd, t.text[t.sent..].ptr, t.text.len - t.sent);
        switch (posix.errno(rc)) {
            .SUCCESS => t.sent += @intCast(rc),
            .INTR => {},
            .AGAIN => return,
            else => break,
        }
    }
    app.endTransfer(app.sending.swapRemove(i));
}

fn endTransfer(app: *App, t: Transfer) void {
    _ = system.close(t.fd);
    app.gpa.free(t.text);
}
