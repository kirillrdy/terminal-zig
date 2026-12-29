//! Runs a program in a pseudoterminal.

const std = @import("std");
const Allocator = std.mem.Allocator;
const linux = std.os.linux;
const posix = std.posix;

const Pty = @This();

fd: posix.fd_t,
pid: posix.pid_t,
/// Becomes readable when the program ends.
pid_fd: posix.fd_t,

pub fn spawn(arena: Allocator, argv: []const [:0]const u8, environ: *const std.process.Environ.Map, cols: usize, rows: usize, beside: ?Pty) !Pty {
    const fd = try check(linux.open("/dev/ptmx", .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true, .NONBLOCK = true }, 0));
    errdefer _ = linux.close(fd);
    var unlock: c_int = 0;
    _ = try check(linux.ioctl(fd, linux.T.IOCSPTLCK, @intFromPtr(&unlock)));
    const flags: linux.O = .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true };
    const slave = try check(linux.ioctl(fd, linux.T.IOCGPTPEER, @as(u32, @bitCast(flags))));
    defer _ = linux.close(slave);
    var termios: linux.termios = undefined;
    if (linux.errno(linux.tcgetattr(slave, &termios)) == .SUCCESS) {
        termios.iflag.IUTF8 = true;
        _ = linux.tcsetattr(slave, .NOW, &termios);
    }

    // All memory has to be allocated before the fork.
    var env = try environ.clone(arena);
    try env.put("TERM", "xterm-256color");
    try env.put("COLORTERM", "truecolor");
    try env.put("TERM_PROGRAM", "terminal-zig");
    try env.put("TERM_PROGRAM_VERSION", "0.1.0");
    for ([_][]const u8{ "TERMINFO", "COLUMNS", "LINES" }) |name| _ = env.swapRemove(name);
    const envp = try env.createPosixBlock(arena, .{});
    const args = try arena.allocSentinel(?[*:0]const u8, argv.len, null);
    for (args, argv) |*to, from| to.* = from;
    const path = (try find(arena, argv[0], environ)) orelse return error.ProgramNotFound;

    var cwd_buf: [64]u8 = undefined;
    const cwd = if (beside) |b| b.directory(&cwd_buf) else null;

    var pty: Pty = .{ .fd = fd, .pid = undefined, .pid_fd = undefined };
    pty.resize(cols, rows, 0, 0);
    pty.pid = try check(linux.fork());
    if (pty.pid == 0) {
        _ = linux.setsid();
        if (cwd) |link| _ = linux.chdir(link);
        _ = linux.ioctl(slave, linux.T.IOCSCTTY, 0);
        for (0..3) |i| _ = linux.dup2(slave, @intCast(i));
        // The launcher may have ignored signals which programs rely on.
        const default: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 };
        for ([_]linux.SIG{ .HUP, .INT, .QUIT, .PIPE, .TERM, .CHLD, .TSTP, .TTIN, .TTOU }) |s| _ = linux.sigaction(s, &default, null);
        const none = linux.sigemptyset();
        _ = linux.sigprocmask(linux.SIG.SETMASK, &none, null);
        _ = linux.execve(path, args, envp.slice.ptr);
        const message = "Cannot run the program\r\n";
        _ = linux.write(2, message, message.len);
        linux.exit_group(127);
    }
    errdefer _ = linux.kill(pty.pid, .HUP);
    pty.pid_fd = try check(linux.pidfd_open(pty.pid, 0));
    return pty;
}

fn check(rc: usize) !i32 {
    return switch (linux.errno(rc)) {
        .SUCCESS => @intCast(rc),
        else => |e| {
            std.log.err("cannot start a program: {t}", .{e});
            return error.CannotStartProgram;
        },
    };
}

fn find(arena: Allocator, name: [:0]const u8, environ: *const std.process.Environ.Map) !?[:0]const u8 {
    if (std.mem.findScalar(u8, name, '/') != null) return if (isExecutable(name)) name else null;
    var dirs = std.mem.tokenizeScalar(u8, environ.get("PATH") orelse "/usr/local/bin:/usr/bin:/bin", ':');
    while (dirs.next()) |dir| {
        const path = try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ dir, name }, 0);
        if (isExecutable(path)) return path;
    }
    return null;
}

fn isExecutable(path: [:0]const u8) bool {
    return linux.errno(linux.access(path, linux.X_OK)) == .SUCCESS;
}

/// Where the program is, as a link.
fn directory(p: Pty, buf: *[64]u8) [:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, "/proc/{d}/cwd", .{p.pid}, 0) catch unreachable;
}

/// Forgets programs which have ended.
pub fn reap() void {
    var status: i32 = undefined;
    while (true) {
        const rc = linux.waitpid(-1, &status, linux.W.NOHANG);
        if (linux.errno(rc) != .SUCCESS or rc == 0) return;
    }
}

pub fn deinit(p: Pty) void {
    _ = linux.pidfd_send_signal(p.pid_fd, .HUP, null, 0);
    _ = linux.close(p.pid_fd);
    _ = linux.close(p.fd);
}

pub fn resize(p: Pty, cols: usize, rows: usize, width: usize, height: usize) void {
    const size: posix.winsize = .{
        .col = std.math.lossyCast(u16, cols),
        .row = std.math.lossyCast(u16, rows),
        .xpixel = std.math.lossyCast(u16, width),
        .ypixel = std.math.lossyCast(u16, height),
    };
    _ = linux.ioctl(p.fd, linux.T.IOCSWINSZ, @intFromPtr(&size));
}

/// Starts another of this terminal, in the directory where the shell is.
/// The first of `argv` is ignored.
pub fn spawnTerminal(p: Pty, argv: [:null]?[*:0]const u8, environ: std.process.Environ) void {
    // Its path, so that the new process is not called "exe".
    var exe: [std.posix.PATH_MAX]u8 = undefined;
    const len = linux.readlink("/proc/self/exe", &exe, exe.len - 1);
    if (linux.errno(len) != .SUCCESS) return;
    exe[len] = 0;
    argv[0] = exe[0..len :0];
    var buf: [64]u8 = undefined;
    startDetached(exe[0..len :0], argv, environ, p.directory(&buf));
}

/// Opens an address with the program which the desktop has for it.
pub fn openUrl(gpa: Allocator, url: [:0]const u8, environ: std.process.Environ, environ_map: *const std.process.Environ.Map) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const path = (try find(arena.allocator(), "xdg-open", environ_map)) orelse {
        std.log.warn("cannot open links without xdg-open", .{});
        return;
    };
    const argv = [_:null]?[*:0]const u8{ path, url };
    startDetached(path, &argv, environ, null);
}

fn startDetached(path: [:0]const u8, argv: [:null]const ?[*:0]const u8, environ: std.process.Environ, cwd: ?[:0]const u8) void {
    const pid = linux.fork();
    if (linux.errno(pid) != .SUCCESS) return;
    if (pid == 0) {
        // Its parent ends at once, so that nobody has to wait for it.
        if (linux.fork() == 0) {
            _ = linux.setsid();
            if (cwd) |dir| _ = linux.chdir(dir);
            // We ignore this one, which others would inherit.
            const default: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 };
            _ = linux.sigaction(.PIPE, &default, null);
            _ = linux.execve(path, argv, environ.block.slice.ptr);
        }
        linux.exit_group(0);
    }
    var status: i32 = undefined;
    _ = linux.waitpid(@intCast(pid), &status, 0);
}
