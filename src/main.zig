const std = @import("std");
const App = @import("App.zig");
const Library = @import("font/Library.zig");
const config = @import("config.zig");

const usage =
    \\Usage: terminal [options] [-e command [arguments]]
    \\
    \\  --font NAME    family of an installed font
    \\  --size POINTS  size of the font
    \\  -e COMMAND     run this instead of the shell
    \\  --help         show this
    \\
;

pub fn main(init: std.process.Init) !void {
    var font: ?[]const u8 = null;
    var font_size: f32 = config.font_size;
    var argv: std.ArrayList([:0]const u8) = .empty;
    var own_argv: std.ArrayList(?[*:0]const u8) = .empty;
    const arena = init.arena.allocator();

    var args = init.minimal.args.iterate();
    try own_argv.append(arena, args.next() orelse "terminal");
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--font")) {
            const name = args.next() orelse std.process.fatal("--font needs a name", .{});
            font = name;
            try own_argv.appendSlice(arena, &.{ arg, name });
        } else if (std.mem.eql(u8, arg, "--size")) {
            const text = args.next() orelse std.process.fatal("--size needs a number", .{});
            font_size = std.fmt.parseFloat(f32, text) catch std.process.fatal("not a number: {s}", .{text});
            if (!(font_size >= 4 and font_size <= 72)) std.process.fatal("--size must be from 4 to 72", .{});
            try own_argv.appendSlice(arena, &.{ arg, text });
        } else if (std.mem.eql(u8, arg, "-e")) {
            while (args.next()) |a| try argv.append(arena, a);
            if (argv.items.len == 0) std.process.fatal("-e needs a command", .{});
        } else if (std.mem.eql(u8, arg, "--help")) {
            std.debug.print("{s}", .{usage});
            return;
        } else std.process.fatal("unknown option {s}\n{s}", .{ arg, usage });
    }
    const shell = try arena.dupeSentinel(u8, init.environ_map.get("SHELL") orelse "/bin/sh", 0);
    if (argv.items.len == 0) try argv.append(arena, shell);

    var library = Library.init(init.gpa, init.io, init.environ_map, font) catch |err| switch (err) {
        error.FontNotFound => std.process.fatal("cannot find the font {s}", .{font orelse "of any fixed width"}),
        else => |e| return e,
    };
    defer library.deinit();
    App.run(init, &library, .{
        .argv = argv.items,
        .shell = shell,
        .font_size = font_size,
        .own_argv = try own_argv.toOwnedSliceSentinel(arena, null),
    }) catch |err| switch (err) {
        error.ProgramNotFound => std.process.fatal("cannot find the program {s}", .{argv.items[0]}),
        error.NoWaylandDisplay => std.process.fatal("cannot connect to a Wayland compositor", .{}),
        error.UnsupportedCompositor => std.process.fatal("the compositor lacks xdg_wm_base", .{}),
        error.WaylandDisconnected => std.process.fatal("the compositor closed the connection", .{}),
        else => |e| return e,
    };
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("Graphics.zig");
    _ = @import("Link.zig");
    _ = @import("Renderer.zig");
    _ = @import("Selection.zig");
    _ = @import("font/Cff.zig");
    _ = @import("font/png.zig");
    _ = @import("font/sprites.zig");
}
