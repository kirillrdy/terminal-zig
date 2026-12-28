//! What the window of every system has in common.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const Keymap = @import("Keymap.zig");

pub const is_macos = builtin.os.tag == .macos;

const native = if (is_macos) @import("cocoa.zig") else @import("wayland.zig");

pub const Window = native.Window;
pub const Buffer = native.Buffer;
/// Says what kept the window from opening, or closed it, if that is known.
pub const explain = native.explain;

pub const Event = union(enum) {
    resize,
    frame,
    close,
    focus: bool,
    /// These come in order with the keys, as many can arrive at once. The keymap is for the receiver to free.
    keymap: Keymap,
    modifiers: struct { active: Keymap.Modifiers, layout: u32 },
    /// Keys use the numbers of the keymap.
    key: struct { code: u32, pressed: bool },
    pointer: struct { x: f32, y: f32 },
    pointer_left,
    /// With Linux's number of the button.
    button: struct { code: u32, pressed: bool },
    /// Down is positive.
    scroll: struct { clicks: f32, pixels: f32 },
    /// Another program wants what we copied.
    send: struct { fd: posix.fd_t, selection: Selection },
};

pub const Selection = enum(u1) { clipboard, primary };

/// As numbered by Wayland's cursor shape protocol.
pub const Cursor = enum(u32) { pointer = 4, text = 9 };

/// Draws while the system keeps control, such as when the user drags an edge of the window on macOS.
pub const Redraw = struct {
    context: *anyopaque,
    call: *const fn (*anyopaque) anyerror!void,
};
