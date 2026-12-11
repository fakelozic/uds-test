const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "engine-zig",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.installArtifact(exe);

    // The same engine on raw Linux system calls, without std.Io (for comparison).
    const raw = b.addExecutable(.{
        .name = "engine-zig-raw",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/raw.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.installArtifact(raw);

    // Event-driven: a few epoll worker threads serve all connections (like tokio).
    const epoll = b.addExecutable(.{
        .name = "engine-zig-epoll",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/epoll.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.installArtifact(epoll);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run the engine").dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = exe.root_module });
    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(tests).step);
}
