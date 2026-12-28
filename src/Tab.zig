//! A program and the terminal which it runs in.

const std = @import("std");
const Allocator = std.mem.Allocator;
const posix = std.posix;
const Pty = @import("Pty.zig");
const Selection = @import("Selection.zig");
const Terminal = @import("Terminal.zig");

const Tab = @This();

gpa: Allocator,
/// Differs between all tabs there ever were.
id: u64,
terminal: Terminal,
pty: Pty,
/// The size of a cell which the program knows, in pixels.
cell: [2]usize = .{ 0, 0 },
/// What the program has yet to read.
to_program: std.ArrayList(u8) = .empty,
selection: ?Selection = null,
/// When the program started to hold back its output.
synchronized_since: ?u64 = null,
/// It is to be closed.
ended: bool = false,

/// Starts in the directory of another tab's program, if there is one.
pub fn create(gpa: Allocator, id: u64, argv: []const [:0]const u8, environ: *const std.process.Environ.Map, size: [2]usize, beside: ?*const Tab) !*Tab {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const tab = try gpa.create(Tab);
    errdefer gpa.destroy(tab);
    var terminal: Terminal = try .init(gpa, size[0], size[1]);
    errdefer terminal.deinit();
    try terminal.title.appendSlice(gpa, std.fs.path.basename(argv[0]));
    const pty: Pty = try .spawn(arena.allocator(), argv, environ, size[0], size[1], if (beside) |b| b.pty else null);
    tab.* = .{ .gpa = gpa, .id = id, .terminal = terminal, .pty = pty };
    return tab;
}

pub fn destroy(tab: *Tab) void {
    tab.pty.deinit();
    tab.terminal.deinit();
    tab.to_program.deinit(tab.gpa);
    tab.gpa.destroy(tab);
}

/// Takes the size of a cell in pixels too.
pub fn resize(tab: *Tab, size: [2]usize, cell: [2]usize) !void {
    const t = &tab.terminal;
    const same_size = size[0] == t.primary.cols and size[1] == t.primary.lines.len;
    if (same_size and std.meta.eql(cell, tab.cell)) return;
    tab.cell = cell;
    t.cell = cell;
    try t.resize(size[0], size[1]);
    tab.pty.resize(size[0], size[1], size[0] * cell[0], size[1] * cell[1]);
    if (!same_size) tab.selection = null;
}

/// Sends as much of `to_program` as the program can take now.
pub fn flush(tab: *Tab) void {
    const text = tab.to_program.items;
    var sent: usize = 0;
    while (sent < text.len) {
        const rc = posix.system.write(tab.pty.fd, text[sent..].ptr, text.len - sent);
        switch (posix.errno(rc)) {
            .SUCCESS => sent += @intCast(rc),
            .INTR => {},
            else => break,
        }
    }
    tab.to_program.replaceRangeAssumeCapacity(0, sent, &.{});
}

pub fn reportFocus(tab: *Tab, focused: bool) !void {
    if (!tab.terminal.modes.focus_events) return;
    try tab.to_program.appendSlice(tab.gpa, if (focused) "\x1b[I" else "\x1b[O");
    tab.flush();
}
