//! Runs a program in a pseudoterminal.

const std = @import("std");
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");
const posix = std.posix;
const system = posix.system;
const native = if (builtin.os.tag == .macos) macos else linux;

const Pty = @This();

fd: posix.fd_t,
pid: posix.pid_t,
/// Becomes readable when the program ends.
pid_fd: posix.fd_t,

pub fn spawn(arena: Allocator, argv: []const [:0]const u8, environ: *const std.process.Environ.Map, cols: usize, rows: usize, beside: ?Pty) !Pty {
    const fd, const slave = try native.openPair();
    errdefer _ = system.close(fd);
    defer _ = system.close(slave);
    if (posix.tcgetattr(slave)) |found| {
        var termios = found;
        termios.iflag.IUTF8 = true;
        posix.tcsetattr(slave, .NOW, termios) catch {};
    } else |_| {}

    // All memory has to be allocated before the fork.
    var env = try environ.clone(arena);
    try env.put("TERM", "xterm-256color");
    try env.put("COLORTERM", "truecolor");
    try env.put("TERM_PROGRAM", "terminal-zig");
    try env.put("TERM_PROGRAM_VERSION", "0.1.0");
    for ([_][]const u8{ "TERMINFO", "COLUMNS", "LINES" }) |name| _ = env.swapRemove(name);
    try native.addLocale(arena, &env);
    const envp = try env.createPosixBlock(arena, .{});
    const args = try arena.allocSentinel(?[*:0]const u8, argv.len, null);
    for (args, argv) |*to, from| to.* = from;
    const path = (try find(arena, argv[0], environ)) orelse return error.ProgramNotFound;
    if (native.shells_log_in and argv.len == 1) {
        args[0] = try std.fmt.allocPrintSentinel(arena, "-{s}", .{std.fs.path.basename(argv[0])}, 0);
    }

    var cwd_buf: PathBuffer = undefined;
    const cwd = if (beside) |b| native.directory(b.pid, &cwd_buf) else try native.firstDirectory(arena, environ);

    var pty: Pty = .{ .fd = fd, .pid = undefined, .pid_fd = undefined };
    pty.resize(cols, rows, 0, 0);
    pty.pid = try check(system.fork());
    if (pty.pid == 0) {
        _ = system.setsid();
        if (cwd) |to| _ = system.chdir(to);
        native.becomeTerminal(slave);
        for (0..3) |i| _ = system.dup2(slave, @intCast(i));
        // The launcher may have ignored signals which programs rely on.
        const default: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 };
        for ([_]posix.SIG{ .HUP, .INT, .QUIT, .PIPE, .TERM, .CHLD, .TSTP, .TTIN, .TTOU }) |s| posix.sigaction(s, &default, null);
        const none = posix.sigemptyset();
        posix.sigprocmask(posix.SIG.SETMASK, &none, null);
        _ = system.execve(path, args, envp.slice.ptr);
        const message = "Cannot run the program\r\n";
        _ = system.write(2, message, message.len);
        native.exit(127);
    }
    errdefer _ = system.kill(pty.pid, .HUP);
    pty.pid_fd = try native.watchProcess(pty.pid);
    return pty;
}

const PathBuffer = [posix.PATH_MAX]u8;

fn check(rc: anytype) !i32 {
    return switch (posix.errno(rc)) {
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
    return posix.errno(system.access(path, posix.X_OK)) == .SUCCESS;
}

/// Forgets programs which have ended.
pub fn reap() void {
    var status: i32 = undefined;
    while (true) {
        const rc = system.waitpid(-1, &status, posix.W.NOHANG);
        if (posix.errno(rc) != .SUCCESS or rc == 0) return;
    }
}

pub fn deinit(p: Pty) void {
    native.hangUp(p);
    _ = system.close(p.pid_fd);
    _ = system.close(p.fd);
}

pub fn resize(p: Pty, cols: usize, rows: usize, width: usize, height: usize) void {
    const size: posix.winsize = .{
        .col = std.math.lossyCast(u16, cols),
        .row = std.math.lossyCast(u16, rows),
        .xpixel = std.math.lossyCast(u16, width),
        .ypixel = std.math.lossyCast(u16, height),
    };
    native.setSize(p.fd, &size);
}

/// Starts another of this terminal, in the directory where the shell is.
/// The first of `argv` is ignored.
pub fn spawnTerminal(p: Pty, argv: [:null]?[*:0]const u8, environ: std.process.Environ) void {
    var exe_buf: PathBuffer = undefined;
    const exe = native.ownPath(&exe_buf) orelse return;
    argv[0] = exe;
    var buf: PathBuffer = undefined;
    startDetached(exe, argv, environ, native.directory(p.pid, &buf));
}

/// Opens an address with the program which the desktop has for it.
pub fn openUrl(gpa: Allocator, url: [:0]const u8, environ: std.process.Environ, environ_map: *const std.process.Environ.Map) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const path = (try find(arena.allocator(), native.url_opener, environ_map)) orelse {
        std.log.warn("cannot open links without {s}", .{native.url_opener});
        return;
    };
    const argv = [_:null]?[*:0]const u8{ path, url };
    startDetached(path, &argv, environ, null);
}

fn startDetached(path: [:0]const u8, argv: [:null]const ?[*:0]const u8, environ: std.process.Environ, cwd: ?[:0]const u8) void {
    const pid = system.fork();
    if (posix.errno(pid) != .SUCCESS) return;
    if (pid == 0) {
        // Its parent ends at once, so that nobody has to wait for it.
        if (system.fork() == 0) {
            _ = system.setsid();
            if (cwd) |to| _ = system.chdir(to);
            // We ignore this one, which others would inherit.
            const default: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 };
            posix.sigaction(.PIPE, &default, null);
            _ = system.execve(path, argv, environ.block.slice.ptr);
        }
        native.exit(0);
    }
    var status: i32 = undefined;
    _ = system.waitpid(@intCast(pid), &status, 0);
}

const linux = struct {
    const os = std.os.linux;
    const shells_log_in = false;
    const url_opener = "xdg-open";
    const exit = os.exit_group;

    fn openPair() ![2]posix.fd_t {
        const fd = try check(os.open("/dev/ptmx", .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true, .NONBLOCK = true }, 0));
        errdefer _ = os.close(fd);
        var unlock: c_int = 0;
        _ = try check(os.ioctl(fd, os.T.IOCSPTLCK, @intFromPtr(&unlock)));
        const flags: os.O = .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true };
        return .{ fd, try check(os.ioctl(fd, os.T.IOCGPTPEER, @as(u32, @bitCast(flags)))) };
    }

    fn becomeTerminal(fd: posix.fd_t) void {
        _ = os.ioctl(fd, os.T.IOCSCTTY, 0);
    }

    fn setSize(fd: posix.fd_t, size: *const posix.winsize) void {
        _ = os.ioctl(fd, os.T.IOCSWINSZ, @intFromPtr(size));
    }

    fn watchProcess(pid: posix.pid_t) !posix.fd_t {
        return check(os.pidfd_open(pid, 0));
    }

    fn hangUp(p: Pty) void {
        _ = os.pidfd_send_signal(p.pid_fd, .HUP, null, 0);
    }

    /// Where the program is, as a link.
    fn directory(pid: posix.pid_t, buf: *PathBuffer) ?[:0]const u8 {
        return std.fmt.bufPrintSentinel(buf, "/proc/{d}/cwd", .{pid}, 0) catch unreachable;
    }

    fn firstDirectory(_: Allocator, _: *const std.process.Environ.Map) !?[:0]const u8 {
        return null;
    }

    fn addLocale(_: Allocator, _: *std.process.Environ.Map) !void {}

    /// Not the link itself, so that the new process is not called "exe".
    fn ownPath(buf: *PathBuffer) ?[:0]const u8 {
        const len = os.readlink("/proc/self/exe", buf, buf.len - 1);
        if (os.errno(len) != .SUCCESS) return null;
        buf[len] = 0;
        return buf[0..len :0];
    }
};

const macos = struct {
    const c = std.c;
    extern "c" fn posix_openpt(flags: c_int) c_int;
    extern "c" fn grantpt(fd: c_int) c_int;
    extern "c" fn unlockpt(fd: c_int) c_int;
    extern "c" fn ptsname(fd: c_int) ?[*:0]const u8;
    extern "c" fn proc_pidinfo(pid: c_int, flavor: c_int, arg: u64, buffer: *anyopaque, size: c_int) c_int;
    extern "c" fn CFLocaleCopyCurrent() ?*anyopaque;
    extern "c" fn CFLocaleGetIdentifier(locale: *anyopaque) *anyopaque;
    extern "c" fn CFStringGetCString(string: *anyopaque, buffer: [*]u8, size: c_long, encoding: u32) u8;
    extern "c" fn CFRelease(object: *anyopaque) void;

    /// Programs started from the Dock have next to no environment, which only login shells set up.
    const shells_log_in = true;
    const url_opener = "open";
    const exit = c._exit;

    fn openPair() ![2]posix.fd_t {
        const fd = try check(posix_openpt(@bitCast(c.O{ .ACCMODE = .RDWR, .NOCTTY = true })));
        errdefer _ = c.close(fd);
        _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        _ = try check(grantpt(fd));
        _ = try check(unlockpt(fd));
        const name = ptsname(fd) orelse return error.CannotStartProgram;
        const slave = try check(c.open(name, .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true }));
        _ = c.fcntl(fd, c.F.SETFL, @as(c_int, @bitCast(c.O{ .ACCMODE = .RDWR, .NONBLOCK = true })));
        return .{ fd, slave };
    }

    fn becomeTerminal(fd: posix.fd_t) void {
        const TIOCSCTTY = 0x20007461;
        _ = c.ioctl(fd, TIOCSCTTY, @as(c_int, 0));
    }

    fn setSize(fd: posix.fd_t, size: *const posix.winsize) void {
        const TIOCSWINSZ: c_uint = 0x80087467;
        _ = c.ioctl(fd, @bitCast(TIOCSWINSZ), size);
    }

    fn watchProcess(pid: posix.pid_t) !posix.fd_t {
        const queue = try check(c.kqueue());
        errdefer _ = c.close(queue);
        _ = c.fcntl(queue, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        var none: [0]c.Kevent = .{};
        const change = [1]c.Kevent{.{ .ident = @intCast(pid), .filter = c.EVFILT.PROC, .flags = c.EV.ADD, .fflags = c.NOTE.EXIT, .data = 0, .udata = 0 }};
        if (c.kevent(queue, &change, 1, &none, 0, null) == 0) return queue;
        // It has ended already.
        const now = [1]c.Kevent{.{ .ident = 0, .filter = c.EVFILT.TIMER, .flags = c.EV.ADD, .fflags = 0, .data = 1, .udata = 0 }};
        _ = try check(c.kevent(queue, &now, 1, &none, 0, null));
        return queue;
    }

    /// Only `reap` lets the number of a program go, and it is not called before.
    fn hangUp(p: Pty) void {
        var status: i32 = undefined;
        if (c.waitpid(p.pid, &status, c.W.NOHANG) == 0) _ = c.kill(p.pid, .HUP);
    }

    /// Where the program is.
    fn directory(pid: posix.pid_t, buf: *PathBuffer) ?[:0]const u8 {
        const paths = 9; // PROC_PIDVNODEPATHINFO
        const VnodePath = extern struct { info: [152]u8, path: [1024]u8 };
        var info: extern struct { current: VnodePath, root: VnodePath } align(8) = undefined;
        if (proc_pidinfo(pid, paths, 0, &info, @sizeOf(@TypeOf(info))) != @sizeOf(@TypeOf(info))) return null;
        const path = std.mem.sliceTo(&info.current.path, 0);
        if (path.len == 0 or path.len >= buf.len) return null;
        @memcpy(buf[0..path.len], path);
        buf[path.len] = 0;
        return buf[0..path.len :0];
    }

    /// The Dock starts programs in the root directory.
    fn firstDirectory(arena: Allocator, environ: *const std.process.Environ.Map) !?[:0]const u8 {
        var buf: PathBuffer = undefined;
        const current = directory(c.getpid(), &buf) orelse return null;
        if (!std.mem.eql(u8, current, "/")) return null;
        return try arena.dupeSentinel(u8, environ.get("HOME") orelse return null, 0);
    }

    /// Nor does the Dock say which language the user has, without which programs do not expect UTF-8.
    fn addLocale(arena: Allocator, env: *std.process.Environ.Map) !void {
        for ([_][]const u8{ "LC_ALL", "LC_CTYPE", "LANG" }) |name| if (env.get(name) != null) return;
        var name: [64]u8 = undefined;
        if (CFLocaleCopyCurrent()) |locale| {
            defer CFRelease(locale);
            const utf8 = 0x08000100;
            if (CFStringGetCString(CFLocaleGetIdentifier(locale), &name, name.len, utf8) != 0) {
                const full = try std.fmt.allocPrint(arena, "{s}.UTF-8", .{std.mem.sliceTo(&name, 0)});
                const path = try std.fmt.allocPrintSentinel(arena, "/usr/share/locale/{s}", .{full}, 0);
                if (c.access(path, c.F_OK) == 0) return env.put("LANG", full);
            }
        }
        try env.put("LANG", "en_US.UTF-8");
    }

    fn ownPath(buf: *PathBuffer) ?[:0]const u8 {
        var size: u32 = buf.len;
        if (c._NSGetExecutablePath(buf, &size) != 0) return null;
        return std.mem.sliceTo(@as([*:0]const u8, @ptrCast(buf)), 0);
    }
};

test "a program runs in a pseudoterminal" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    const pty: Pty = try .spawn(arena.allocator(), &.{ "/bin/sh", "-c", "test -t 0 && echo $TERM" }, &environ, 70, 20, null);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var polls = [_]posix.pollfd{ .{ .fd = pty.fd, .events = posix.POLL.IN }, .{ .fd = pty.pid_fd, .events = posix.POLL.IN } };
    while (true) {
        try std.testing.expect(try posix.poll(&polls, 10_000) > 0);
        var buf: [256]u8 = undefined;
        const rc = system.read(pty.fd, &buf, buf.len);
        if (posix.errno(rc) == .SUCCESS and rc > 0) {
            try out.appendSlice(gpa, buf[0..@intCast(rc)]);
        } else if (polls[1].revents != 0) break;
    }
    pty.deinit();
    reap();
    try std.testing.expectEqualStrings("xterm-256color\r\n", out.items);
}
