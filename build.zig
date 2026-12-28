const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .single_threaded = true,
        .strip = if (optimize == .debug) null else true,
    });

    if (target.result.os.tag == .macos) {
        mod.link_libc = true;
        // Nix says where the SDK is; otherwise Zig finds it.
        if (b.graph.environ_map.get("SDKROOT")) |sdk| {
            mod.addSystemFrameworkPath(.{ .cwd_relative = b.fmt("{s}/System/Library/Frameworks", .{sdk}) });
            mod.addLibraryPath(.{ .cwd_relative = b.fmt("{s}/usr/lib", .{sdk}) });
        }
        mod.linkSystemLibrary("objc", .{});
        for ([_][]const u8{ "AppKit", "Carbon", "CoreFoundation", "CoreGraphics", "IOSurface", "QuartzCore" }) |name| mod.linkFramework(name, .{});
    }

    const exe = b.addExecutable(.{ .name = "terminal", .root_module = mod });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run the terminal").dependOn(&run_cmd.step);

    const tests = b.addTest(.{ .root_module = mod });
    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(tests).step);
}
