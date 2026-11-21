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
    // The settings doc test compares docs/configuration.md with the settings table.
    server.addAnonymousImport("configuration_doc", .{ .root_source_file = b.path("docs/configuration.md") });
    // server_info.wire is the fnv64a hash of the wire schema text.
    server.addAnonymousImport("wire_schema", .{ .root_source_file = b.path("docs/api/schema-v1.json") });
    link_sqlite(b, server, target);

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

    // The project scripts run on the binary just built, from the repository root, on every OS.
    const conformance = script_step(b, exe, "tools/conformance.lua");
    conformance.addPassthruArgs();
    b.step("conformance", "Run the script corpus (NAME... after -- limits it)").dependOn(&conformance.step);
    const doc_check = script_step(b, exe, "tools/doc_check.lua");
    b.step("doc_check", "Check the public docs").dependOn(&doc_check.step);
    // `zig build state_conformance -- --writer BIN --reader BIN`: no binary argument is added.
    const state_conformance = b.addRunArtifact(exe);
    state_conformance.setCwd(b.path("."));
    state_conformance.addArgs(&.{ "script", "tools/state_conformance.lua" });
    state_conformance.addPassthruArgs();
    state_conformance.has_side_effects = true;
    b.step("state_conformance", "Check state conformance between two binaries (-- --writer BIN --reader BIN)").dependOn(&state_conformance.step);

    // Not installed, so no binary is emitted: the fastest compile check.
    const check_exe = b.addExecutable(.{ .name = "ymir-server", .root_module = exe.root_module });
    const check_tests = b.addTest(.{ .root_module = server });
    const check = b.step("check", "Type check the server and its tests");
    check.dependOn(&check_exe.step);
    check.dependOn(&check_tests.step);
}

/// `ymir-server script FILE BIN`: FILE gets the binary's path as arg[1].
fn script_step(b: *std.Build, exe: *std.Build.Step.Compile, file: []const u8) *std.Build.Step.Run {
    const run = b.addRunArtifact(exe);
    run.setCwd(b.path("."));
    run.addArgs(&.{ "script", file });
    run.addArtifactArg(exe);
    run.has_side_effects = true;
    return run;
}

/// macOS links the system SQLite (the SDK's library), so A/B runs against other builds on the
/// same machine measure the same library. Linux and Windows compile the official amalgamation
/// of the same release (build.zig.zon), so every target has the same SQLite features.
fn link_sqlite(b: *std.Build, module: *std.Build.Module, target: std.Build.ResolvedTarget) void {
    if (target.result.os.tag == .macos) {
        module.linkSystemLibrary("sqlite3", .{});
        return;
    }
    const source = b.lazyDependency("sqlite", .{}) orelse return;
    const library = b.addLibrary(.{
        .name = "sqlite3",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            // SQLite is tested upstream; an optimized build keeps the server's debug tests fast.
            .optimize = .ReleaseFast,
            .link_libc = true,
        }),
    });
    library.root_module.addCSourceFile(.{
        .file = source.path("sqlite3.c"),
        .flags = &.{
            // Serialized mode: connections open with SQLITE_OPEN_FULLMUTEX anyway.
            "-DSQLITE_THREADSAFE=1",
            // The project search index is an FTS5 table.
            "-DSQLITE_ENABLE_FTS5",
            // The server loads no SQLite extension; this also drops the libdl dependency.
            "-DSQLITE_OMIT_LOAD_EXTENSION",
        },
    });
    module.linkLibrary(library);
}
