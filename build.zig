const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // Debug is the default because it compiles fastest. Use -Doptimize=ReleaseFast for
    // benchmarks and profiling only.
    const optimize = b.standardOptimizeOption(.{});
    const build_id = b.option([]const u8, "build_id", "Build id that the server reports") orelse
        "dev";
    const test_filters = b.option([]const []const u8, "filter", "Run only tests whose name " ++
        "contains this text (repeatable)") orelse &.{};

    const options = b.addOptions();
    options.addOption([]const u8, "build_id", build_id);

    const server = b.addModule("ymir_server", .{
        .root_source_file = b.path("server/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    server.addOptions("build_options", options);
    // The system SQLite: on macOS the SDK's library, so A/B runs measure the same library.
    server.linkSystemLibrary("sqlite3", .{});

    const exe = b.addExecutable(.{
        .name = "ymir-server",
        .root_module = b.createModule(.{
            .root_source_file = b.path("server/src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "ymir_server", .module = server }},
        }),
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run ymir-server").dependOn(&run_cmd.step);

    const server_tests = b.addTest(.{ .root_module = server, .filters = test_filters });
    b.step("test", "Run the tests").dependOn(&b.addRunArtifact(server_tests).step);

    // Not installed, so no binary is emitted: the fastest compile check.
    const check_exe = b.addExecutable(.{ .name = "ymir-server", .root_module = exe.root_module });
    const check_tests = b.addTest(.{ .root_module = server });
    const check = b.step("check", "Type check the server and its tests");
    check.dependOn(&check_exe.step);
    check.dependOn(&check_tests.step);
}
