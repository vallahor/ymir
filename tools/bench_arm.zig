//! The Zig server arm of the bench runner: one BENCH_BUILD dir with an app build and this server.
//!
//!   zig build bench_arm -- APP_TREE DIR
//!   zig build bench_arm -- --clean DIR
//!
//! APP_TREE is a git checkout of the app with a finished build: build/ymir and
//! build/ymir.server-build. The tool builds this server (`zig build -j1 -Doptimize=ReleaseFast
//! -Dbuild_id=ID`) in the current folder, the repository root, with ID, the first field of
//! build/ymir.server-build, so the app takes it as its own server. It makes DIR (it must not
//! exist):
//!   DIR/.git                     a shared clone of APP_TREE with HEAD at its commit (no files
//!                                checked out)
//!   DIR/.bench-arm               the marker: --clean removes only a dir that has it
//!   DIR/build/ymir               the app
//!   DIR/build/ymir.server-build  the app's server build record
//!   DIR/build/ymir-server        this server, built with ID
//!   DIR/build/libfff_c.dylib     when APP_TREE has it
//! and prints DIR. The bench runner takes it as BENCH_BUILD=DIR (with COMMIT, the commit of
//! APP_TREE). The app then links its sessions to DIR/build/ymir-server. The runner's CTX_AT
//! reaches this server through the env: a main session folds past CTX_AT tokens, over the
//! `context` setting's `at`. --clean DIR removes such a dir. Env ZIG: the zig binary (default:
//! zig on PATH; the build step sets it). Exit 0 on success, 1 on a failure, 2 on a usage error.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const common = @import("gate/common.zig");

const USAGE = "usage: zig build bench_arm -- APP_TREE DIR | --clean DIR";
const BUILD_SECONDS_MAX = 3600;
const GIT_SECONDS_MAX = 300;
const VERSION_SECONDS_MAX = 30;
const COPY_SECONDS_MAX = 300;
/// The file that marks a dir this tool made, and its text. The text stays the one that
/// tools/bench_arm.lua wrote, so --clean still removes the dirs it made.
const MARKER = ".bench-arm";
const MARKER_TEXT = "made by tools/bench_arm.lua\n";
const BUILD_ID_DIGITS = 64;

const Failure = error{ Failed, OutOfMemory };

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

    fn make(a: *Arm, repo: []const u8, app: []const u8, dir: []const u8, zig: []const u8) !void {
        const cwd = Io.Dir.cwd();
        if (!common.exists(a.io, cwd, try common.join(a.arena, &.{ repo, "build.zig" }))) {
            return a.fail(1, "no build.zig in {s}", .{repo});
        }
        if (common.exists(a.io, cwd, dir)) return a.fail(1, "{s} exists", .{dir});
        const record_path = try common.join(a.arena, &.{ app, "build", "ymir.server-build" });
        const record = try common.read_or_null(a.arena, a.io, cwd, record_path) orelse
            return a.fail(1, "no build/ymir.server-build in {s}", .{app});
        const id = build_id(record) orelse return a.fail(
            1,
            "the first field of build/ymir.server-build is not a 64-digit build id",
            .{},
        );
        if (!common.exists(a.io, cwd, try common.join(a.arena, &.{ app, "build", "ymir" }))) {
            return a.fail(1, "no build/ymir in {s}", .{app});
        }
        const commit = first_hex(try a.run(&.{
            "git", "-C", app, "rev-parse", "--verify", "HEAD^{commit}",
        }, .{ .timeout_seconds = GIT_SECONDS_MAX }));

        // The server first: a failed build leaves no dir.
        _ = try a.run(&.{
            zig,
            "build",
            "-j1",
            "-Doptimize=ReleaseFast",
            try a.arena.print("-Dbuild_id={s}", .{id}),
        }, .{ .cwd = repo, .timeout_seconds = BUILD_SECONDS_MAX });
        const server = try common.join(a.arena, &.{ repo, "zig-out", "bin", "ymir-server" });
        const version = try a.run(&.{ server, "--version" }, .{
            .timeout_seconds = VERSION_SECONDS_MAX,
        });
        if (std.mem.find(u8, version, id) == null) {
            return a.fail(1, "the server reports another build id: {s}", .{version});
        }

        _ = try a.run(&.{ "git", "clone", "-q", "--shared", "--no-checkout", app, dir }, .{
            .timeout_seconds = GIT_SECONDS_MAX,
        });
        // The marker first: --clean can remove a dir that a later step left half made.
        cwd.writeFile(a.io, .{
            .sub_path = try common.join(a.arena, &.{ dir, MARKER }),
            .data = MARKER_TEXT,
        }) catch |err| return a.fail(1, "{s}/{s}: {t}", .{ dir, MARKER, err });
        // HEAD at the commit with no checkout: the runner checks HEAD only, and the files are
        // not needed.
        _ = try a.run(&.{ "git", "-C", dir, "update-ref", "--no-deref", "HEAD", commit }, .{
            .timeout_seconds = GIT_SECONDS_MAX,
        });
        const build = try common.join(a.arena, &.{ dir, "build" });
        Io.Dir.createDirAbsolute(a.io, build, .default_dir) catch |err|
            return a.fail(1, "{s}: {t}", .{ build, err });
        const fff = try common.join(a.arena, &.{ app, "build", "libfff_c.dylib" });
        const files = [_][]const u8{
            try common.join(a.arena, &.{ app, "build", "ymir" }),
            record_path,
            server,
            fff,
        };
        const count: usize = if (common.exists(a.io, cwd, fff)) files.len else files.len - 1;
        for (files[0..count]) |file| {
            _ = try a.run(&.{ "cp", "-p", file, build }, .{ .timeout_seconds = COPY_SECONDS_MAX });
        }
        const head = first_hex(try a.run(&.{ "git", "-C", dir, "rev-parse", "HEAD" }, .{
            .timeout_seconds = GIT_SECONDS_MAX,
        }));
        if (!std.mem.eql(u8, head, commit)) {
            return a.fail(1, "{s} HEAD is {s}, not {s}", .{ dir, head, commit });
        }
        try a.print("{s}\n", .{dir});
    }

    fn print(a: *Arm, comptime format: []const u8, args: anytype) Failure!void {
        a.output.print(format, args) catch return a.fail(1, "cannot write the output", .{});
    }
};

/// The first run of hex digits in text, or "" when it has none.
fn first_hex(text: []const u8) []const u8 {
    var start: usize = 0;
    while (start < text.len and !std.ascii.isHex(text[start])) start += 1;
    var end = start;
    while (end < text.len and std.ascii.isHex(text[end])) end += 1;
    return text[start..end];
}

/// The build id: the record's first field, 64 hex digits followed by a space.
fn build_id(record: []const u8) ?[]const u8 {
    var end: usize = 0;
    while (end < record.len and std.ascii.isHex(record[end])) end += 1;
    if (end == record.len or !common.is_space(record[end])) return null;
    if (end != BUILD_ID_DIGITS) return null;
    return record[0..end];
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
    const result = run_arm(&arm, args, init.environ_map.get("ZIG") orelse "zig");
    result catch |err| switch (err) {
        error.Failed => {
            try output.print_err("bench_arm: {s}\n", .{arm.why});
            return arm.code;
        },
        else => |rest| return rest,
    };
    return 0;
}

fn run_arm(arm: *Arm, args: []const [:0]const u8, zig: []const u8) !void {
    if (builtin.os.tag == .windows) {
        return arm.fail(2, "the bench runner does not run on Windows", .{});
    }
    const cwd = try std.process.currentPathAlloc(arm.io, arm.arena);
    if (args.len > 1 and std.mem.eql(u8, args[1], "--clean")) {
        if (args.len != 3) return arm.fail(2, USAGE, .{});
        return arm.clean(try arm.absolute(cwd, args[2]));
    }
    if (args.len != 3) return arm.fail(2, USAGE, .{});
    // The repository: the build step runs the tool in the repository root.
    return arm.make(cwd, try arm.absolute(cwd, args[1]), try arm.absolute(cwd, args[2]), zig);
}

test "bench arm reads the build id and the commit" {
    // no reference test: build tool moved from tools/bench_arm.lua; proof:
    // bench_arm-lua.txt and bench_arm-zig.txt in the lane's run folder
    const id = "1111111111111111111111111111111111111111111111111111111111111111";
    try std.testing.expectEqualStrings(id, build_id(id ++ " other\n").?);
    try std.testing.expectEqualStrings(id, build_id(id ++ "\tx").?);
    try std.testing.expectEqual(null, build_id(id));
    try std.testing.expectEqual(null, build_id(id[1..] ++ " other"));
    try std.testing.expectEqual(null, build_id(id ++ "1 other"));
    try std.testing.expectEqual(null, build_id("g" ++ id ++ " other"));
    try std.testing.expectEqualStrings("ab12", first_hex("ab12\n"));
    try std.testing.expectEqualStrings("ab12", first_hex("  ab12 cd"));
    try std.testing.expectEqualStrings("", first_hex("\n"));
}
