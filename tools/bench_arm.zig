//! The Zig server arm of the bench runner: one Debug install of this checkout. The build mode does
//! not change what a model does. To measure host speed, build with -Doptimize=ReleaseFast by hand.
//!
//!   zig build bench_arm -- DIR
//!   zig build bench_arm -- --clean DIR
//!
//! Run it in the checkout of the arm (its worktree): the tool installs that checkout with
//! `zig build -j1 --prefix DIR` and checks that the server starts
//! (`DIR/bin/ymir-server --version`). It makes DIR (it must not exist):
//!   DIR/.bench-arm          the marker: --clean removes only a dir that has it
//!   DIR/bin/ymir-server     the server; the bench runner takes this path
//!   DIR/bin/libfff_c.dylib  from the fff package of the build, else from env YMIR_FFF_LIB
//! and prints DIR. --clean DIR removes such a dir. Env ZIG: the zig binary (default: zig on
//! PATH; the build step sets it). Exit 0 on success, 1 on a failure, 2 on a usage error.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const common = @import("gate/common.zig");

const USAGE = "usage: zig build bench_arm -- DIR | --clean DIR";
const BUILD_SECONDS_MAX = 3600;
const VERSION_SECONDS_MAX = 30;
const COPY_SECONDS_MAX = 300;
/// The file that marks a dir this tool made, and its text. The text stays the one that
/// tools/bench_arm.lua wrote, so --clean still removes the dirs it made.
const MARKER = ".bench-arm";
const MARKER_TEXT = "made by tools/bench_arm.lua\n";
const SERVER_NAME = "ymir-server";
/// The fff library that ymir-server loads from beside its binary (server/src/search/fff.zig).
const FFF_NAME = "libfff_c.dylib";
const FFF_ENV = "YMIR_FFF_LIB";

const Failure = error{ Failed, OutOfMemory };

/// The command line after `--`.
const Command = union(enum) {
    make: []const u8,
    clean: []const u8,

    fn parse(args: []const []const u8) ?Command {
        if (args.len == 2 and !std.mem.startsWith(u8, args[1], "--")) return .{ .make = args[1] };
        if (args.len == 3 and std.mem.eql(u8, args[1], "--clean")) return .{ .clean = args[2] };
        return null;
    }
};

const Arm = struct {
    arena: std.mem.Allocator,
    io: Io,
    output: common.Output,
    /// The exit code and the text of the failure.
    code: u8 = 1,
    why: []const u8 = "",

    fn fail(a: *Arm, code: u8, comptime format: []const u8, args: anytype) Failure {
        a.code = code;
        a.why = try a.arena.print(format, args);
        return error.Failed;
    }

    /// Runs argv; its stdout, or a failure that names the command and its stderr.
    fn run(a: *Arm, argv: []const []const u8, options: common.RunOptions) Failure![]const u8 {
        const r = try common.run(a.arena, a.io, argv, options);
        if (r.ok()) return r.stdout;
        const command = try std.mem.join(a.arena, " ", argv);
        return a.fail(1, "{s}: {s}\n{s}", .{ command, r.failure orelse "failed", r.stderr });
    }

    fn absolute(a: *Arm, cwd: []const u8, p: []const u8) ![]const u8 {
        if (std.fs.path.isAbsolute(p)) return p;
        return common.join(a.arena, &.{ cwd, p });
    }

    fn clean(a: *Arm, dir: []const u8) Failure!void {
        if (!common.exists(a.io, Io.Dir.cwd(), dir)) {
            try a.print("nothing at {s}\n", .{dir});
            return;
        }
        // Only a dir this tool made: never an arbitrary folder.
        const marker = try common.join(a.arena, &.{ dir, MARKER });
        const text = try common.read_or_null(a.arena, a.io, Io.Dir.cwd(), marker);
        if (text == null or !std.mem.eql(u8, text.?, MARKER_TEXT)) {
            return a.fail(1, "{s} is not a bench arm dir (no {s} that this script wrote)", .{
                dir, MARKER,
            });
        }
        Io.Dir.cwd().deleteTree(a.io, dir) catch |err| return a.fail(1, "{s}: {t}", .{ dir, err });
        try a.print("removed {s}\n", .{dir});
    }

    fn make(
        a: *Arm,
        repo: []const u8,
        dir: []const u8,
        zig: []const u8,
        fff_env: ?[]const u8,
    ) Failure!void {
        const cwd = Io.Dir.cwd();
        if (!common.exists(a.io, cwd, try common.join(a.arena, &.{ repo, "build.zig" }))) {
            return a.fail(1, "no build.zig in {s}", .{repo});
        }
        if (common.exists(a.io, cwd, dir)) return a.fail(1, "{s} exists", .{dir});
        // The marker first: --clean can remove a dir that a later step left half made.
        cwd.createDirPath(a.io, dir) catch |err| return a.fail(1, "{s}: {t}", .{ dir, err });
        cwd.writeFile(a.io, .{
            .sub_path = try common.join(a.arena, &.{ dir, MARKER }),
            .data = MARKER_TEXT,
        }) catch |err| return a.fail(1, "{s}/{s}: {t}", .{ dir, MARKER, err });

        _ = try a.run(&build_argv(zig, dir), .{
            .cwd = repo,
            .timeout_seconds = BUILD_SECONDS_MAX,
        });
        const bin = try common.join(a.arena, &.{ dir, "bin" });
        const server = try common.join(a.arena, &.{ bin, SERVER_NAME });
        _ = try a.run(&.{ server, "--version" }, .{ .timeout_seconds = VERSION_SECONDS_MAX });
        // The build installs fff only when its package was fetched; the env names a copy.
        const fff = try common.join(a.arena, &.{ bin, FFF_NAME });
        if (!common.exists(a.io, cwd, fff)) {
            if (fff_env) |source| {
                _ = try a.run(&.{ "cp", "-p", source, fff }, .{
                    .timeout_seconds = COPY_SECONDS_MAX,
                });
            } else {
                try a.print("no {s} in {s} and no {s}: the server searches without fff\n", .{
                    FFF_NAME, bin, FFF_ENV,
                });
            }
        }
        try a.print("{s}\n", .{dir});
    }

    fn print(a: *Arm, comptime format: []const u8, args: anytype) Failure!void {
        a.output.print(format, args) catch return a.fail(1, "cannot write the output", .{});
    }
};

/// The install of the checkout into DIR: the server, the clients and fff when fetched.
fn build_argv(zig: []const u8, dir: []const u8) [5][]const u8 {
    return .{ zig, "build", "-j1", "--prefix", dir };
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var out_buffer: [4096]u8 = undefined;
    var err_buffer: [4096]u8 = undefined;
    var out_file = Io.File.stdout().writer(io, &out_buffer);
    var err_file = Io.File.stderr().writer(io, &err_buffer);
    const output: common.Output = .{ .out = &out_file.interface, .err = &err_file.interface };

    var arm: Arm = .{ .arena = arena, .io = io, .output = output };
    const zig = init.environ_map.get("ZIG") orelse "zig";
    const result = run_arm(&arm, args, zig, init.environ_map.get(FFF_ENV));
    result catch |err| switch (err) {
        error.Failed => {
            try output.print_err("bench_arm: {s}\n", .{arm.why});
            return arm.code;
        },
        else => |rest| return rest,
    };
    try output.out.flush();
    return 0;
}

fn run_arm(
    arm: *Arm,
    args: []const [:0]const u8,
    zig: []const u8,
    fff_env: ?[]const u8,
) !void {
    if (builtin.os.tag == .windows) {
        return arm.fail(2, "the bench runner does not run on Windows", .{});
    }
    const words = try arm.arena.alloc([]const u8, args.len);
    for (words, args) |*word, arg| word.* = arg;
    const command = Command.parse(words) orelse return arm.fail(2, USAGE, .{});
    const cwd = try std.process.currentPathAlloc(arm.io, arm.arena);
    switch (command) {
        .clean => |dir| return arm.clean(try arm.absolute(cwd, dir)),
        // The repository: the build step runs the tool in the checkout's root.
        .make => |dir| return arm.make(cwd, try arm.absolute(cwd, dir), zig, fff_env),
    }
}

test "bench arm: one DIR makes an arm of this checkout; --clean DIR removes it" {
    const testing = std.testing;
    try testing.expectEqualStrings("arm", (Command.parse(&.{ "bench_arm", "arm" }) orelse
        return error.NoCommand).make);
    try testing.expectEqualStrings("arm", (Command.parse(&.{ "bench_arm", "--clean", "arm" }) orelse
        return error.NoCommand).clean);
    // The old form named an app tree first; it is a usage error now.
    try testing.expectEqual(null, Command.parse(&.{ "bench_arm", "app", "arm" }));
    try testing.expectEqual(null, Command.parse(&.{ "bench_arm", "--clean" }));
    try testing.expectEqual(null, Command.parse(&.{"bench_arm"}));
    const argv = build_argv("zig", "/arms/a");
    const expected = [_][]const u8{ "zig", "build", "-j1", "--prefix", "/arms/a" };
    for (expected, argv) |want, got| try testing.expectEqualStrings(want, got);
}

test "bench arm: --clean removes a marked dir and refuses another" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var out_buffer: [512]u8 = undefined;
    var err_buffer: [512]u8 = undefined;
    var out: Io.Writer = .fixed(&out_buffer);
    var err: Io.Writer = .fixed(&err_buffer);
    var arm: Arm = .{ .arena = arena, .io = io, .output = .{ .out = &out, .err = &err } };

    try tmp.dir.createDirPath(io, "arm/bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "arm/" ++ MARKER, .data = MARKER_TEXT });
    try tmp.dir.createDirPath(io, "other");
    try testing.expectError(error.Failed, arm.clean(try common.join(arena, &.{ root, "other" })));
    try testing.expect(common.exists(io, tmp.dir, "other"));
    try arm.clean(try common.join(arena, &.{ root, "arm" }));
    try testing.expect(!common.exists(io, tmp.dir, "arm"));
}
