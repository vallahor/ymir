//! Build and relaunch ymir-gui on REV (default `main`) against the running ymir-server:
//!   `zig build restart [-Dbuild_only] [-Drebuild] [-Drestart_out=DIR]`
//!   `                  [-Drestart_jobs=N] [-Dstate=DIR] [-- REV]`
//!
//!   restart [--zig ZIG] [--out DIR] [--jobs N] [--state DIR]
//!           [--build-only] [--rebuild] [REV]
//!
//! Reuses `DIR/gui-release-SHA` when `ymir-gui` is already present there (unless `--rebuild`),
//! or builds REV in a temporary shared clone with ReleaseFast into `DIR/gui-release-SHA.building`
//! and renames it atomically to `DIR/gui-release-SHA`. Points `DIR/gui-current` at it.
//!
//! With `--build-only`, it updates `DIR/gui-current` and exits without touching any running
//! server or GUI. Without `--build-only`, it spawns `DIR/gui-current/ymir-gui` detached against
//! the already-running `ymir-server` (never rebuilding or restarting `ymir-server`).
//! Exit 0 on success, 1 on failure, 2 on usage error.
const std = @import("std");
const builtin = @import("builtin");
const common = @import("common.zig");
const ymir_client = @import("ymir_client");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const discover = ymir_client.discover;

const USAGE =
    "usage: restart [--zig ZIG] [--out DIR] [--jobs N] [--state DIR] " ++
    "[--build-only] [--rebuild] [REV]\n";
const GIT_SECONDS_MAX = 600;
const GUI_CURRENT = "gui-current";
const GUI_NAME = if (builtin.os.tag == .windows) "ymir-gui.exe" else "ymir-gui";

const Mode = enum { restart, build_only };

const Options = struct {
    mode: Mode = .restart,
    zig: []const u8 = "",
    out: []const u8 = "",
    state: []const u8 = "",
    jobs: u16 = 2,
    rebuild: bool = false,
    rev: ?[]const u8 = null,
};

const Flag = enum {
    @"--zig",
    @"--out",
    @"--jobs",
    @"--state",
    @"--build-only",
    @"--rebuild",
};

fn parse_options(args: []const []const u8) error{Usage}!Options {
    var o: Options = .{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        const flag = std.meta.stringToEnum(Flag, arg) orelse {
            if (std.mem.startsWith(u8, arg, "-") or o.rev != null) return error.Usage;
            o.rev = arg;
            continue;
        };
        switch (flag) {
            .@"--build-only" => o.mode = .build_only,
            .@"--rebuild" => o.rebuild = true,
            .@"--zig", .@"--out", .@"--jobs", .@"--state" => {
                i += 1;
                if (i >= args.len) return error.Usage;
                const value = args[i];
                switch (flag) {
                    .@"--zig" => o.zig = value,
                    .@"--out" => o.out = value,
                    .@"--state" => o.state = value,
                    .@"--jobs" => {
                        o.jobs = std.fmt.parseInt(u16, value, 10) catch return error.Usage;
                        if (o.jobs == 0) return error.Usage;
                    },
                    .@"--build-only", .@"--rebuild" => unreachable,
                }
            },
        }
    }
    if (o.zig.len == 0) return error.Usage;
    return o;
}

const RestartError = error{ OutOfMemory, WriteFailed, Fatal };

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var out_buffer: [4096]u8 = undefined;
    var err_buffer: [1024]u8 = undefined;
    var out_file = Io.File.stdout().writer(io, &out_buffer);
    var err_file = Io.File.stderr().writer(io, &err_buffer);
    const output: common.Output = .{ .out = &out_file.interface, .err = &err_file.interface };

    const options = parse_options(args) catch {
        try output.print_err(USAGE, .{});
        return 2;
    };

    return run_restart(arena, io, output, init.environ_map, options) catch |err| switch (err) {
        error.Fatal => 1,
        error.OutOfMemory, error.WriteFailed => err,
    };
}

fn fatal(output: common.Output, comptime format: []const u8, args: anytype) RestartError {
    output.print_err("restart: " ++ format ++ "\n", args) catch |err| switch (err) {
        error.WriteFailed => return error.Fatal,
    };
    return error.Fatal;
}

fn say(output: common.Output, comptime format: []const u8, args: anytype) RestartError!void {
    try output.print("restart: " ++ format ++ "\n", args);
}

fn run_restart(
    arena: Allocator,
    io: Io,
    output: common.Output,
    environ: *const std.process.Environ.Map,
    options: Options,
) RestartError!u8 {
    const cwd = Io.Dir.cwd();
    const repo = try git_text(arena, io, output, &.{ "git", "rev-parse", "--show-toplevel" });
    const commit = try resolve_commit(arena, io, output, repo, options.rev);
    if (commit.len < 8) return fatal(output, "resolved commit is too short: {s}", .{commit});
    const sha = commit[0..8];
    const out = if (options.out.len > 0) options.out else blk: {
        const cache = try common.user_cache_dir(arena, environ) orelse
            return fatal(output, "no user cache folder: set HOME (LOCALAPPDATA on Windows)", .{});
        break :blk try common.join(arena, &.{ cache, "ymir-gate" });
    };
    cwd.createDirPath(io, out) catch |err| return fatal(output, "{s}: {t}", .{ out, err });

    const release_name = try arena.print("gui-release-{s}", .{sha});
    const release = try common.join(arena, &.{ out, release_name });
    const have_release = !options.rebuild and release_complete(io, release);
    if (have_release) {
        try say(output, "reusing {s}", .{release});
    } else {
        try build_release(arena, io, output, environ, options, .{
            .repo = repo,
            .commit = commit,
            .out = out,
            .release_name = release_name,
            .release = release,
        });
    }

    try point_current(arena, io, output, out, release_name);
    try say(output, "{s} -> {s}/{s}", .{ GUI_CURRENT, out, release_name });
    if (options.mode == .build_only) return 0;

    const gui_bin = try common.join(arena, &.{ out, GUI_CURRENT, GUI_NAME });
    cwd.access(io, gui_bin, .{}) catch |err|
        return fatal(output, "{s}: {t}", .{ gui_bin, err });

    var child_env = try environ.clone(arena);
    _ = child_env.swapRemove("ZIG_LOCAL_CACHE_DIR");
    _ = child_env.swapRemove("ZIG_PROGRESS");
    if (options.state.len > 0) try child_env.put(discover.STATE_ENV, options.state);

    try spawn_gui_detached(io, output, gui_bin, repo, &child_env);
    try say(output, "started {s}", .{gui_bin});
    return 0;
}

fn spawn_gui_detached(
    io: Io,
    output: common.Output,
    gui_bin: []const u8,
    launch_cwd: []const u8,
    env: *const std.process.Environ.Map,
) RestartError!void {
    _ = std.process.spawn(io, .{
        .argv = &.{gui_bin},
        .cwd = .{ .path = launch_cwd },
        .environ_map = env,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .create_no_window = builtin.os.tag == .windows,
        .pgid = if (builtin.os.tag == .windows) null else 0,
    }) catch |err| return fatal(output, "cannot start GUI {s}: {t}", .{ gui_bin, err });
}

fn git_text(
    arena: Allocator,
    io: Io,
    output: common.Output,
    argv: []const []const u8,
) RestartError![]const u8 {
    const r = common.run(arena, io, argv, .{ .timeout_seconds = GIT_SECONDS_MAX }) catch |err|
        return fatal(output, "{s}: {t}", .{ argv[0], err });
    if (!r.ok()) return fatal(output, "{s}: {s}", .{
        argv[0],
        std.mem.trim(u8, if (r.stderr.len > 0) r.stderr else r.failure orelse "failed", " \t\r\n"),
    });
    return std.mem.trim(u8, r.stdout, " \t\r\n");
}

fn resolve_commit(
    arena: Allocator,
    io: Io,
    output: common.Output,
    repo: []const u8,
    rev: ?[]const u8,
) RestartError![]const u8 {
    if (rev) |name| {
        return git_text(arena, io, output, &.{
            "git", "-C", repo, "rev-parse", "--verify", try arena.print("{s}^{{commit}}", .{name}),
        });
    }
    const main_res = common.run(arena, io, &.{
        "git", "-C", repo, "rev-parse", "--verify", "main^{commit}",
    }, .{ .timeout_seconds = GIT_SECONDS_MAX }) catch |err|
        return fatal(output, "git: {t}", .{err});
    if (main_res.ok()) return std.mem.trim(u8, main_res.stdout, " \t\r\n");
    return git_text(arena, io, output, &.{
        "git", "-C", repo, "rev-parse", "--verify", "HEAD^{commit}",
    });
}

fn release_complete(io: Io, release_dir: []const u8) bool {
    var dir = Io.Dir.cwd().openDir(io, release_dir, .{}) catch return false;
    defer dir.close(io);
    dir.access(io, GUI_NAME, .{}) catch return false;
    return true;
}

const BuildPlaces = struct {
    repo: []const u8,
    commit: []const u8,
    out: []const u8,
    release_name: []const u8,
    release: []const u8,
};

/// Rewrites `.ymir = .{ ... .path = "..." }` inside a cloned `build.zig.zon` so a relative path
/// (such as `../ymir`) resolves to the real `ymir` checkout from the temporary clone directory.
fn patch_ymir_dep_path(
    arena: Allocator,
    zon: []const u8,
    new_rel_path: []const u8,
) error{ OutOfMemory, NotFound }![]u8 {
    const marker = ".ymir = .{";
    const start = std.mem.find(u8, zon, marker) orelse return error.NotFound;
    const path_key = ".path = \"";
    const key_pos = std.mem.findPos(u8, zon, start, path_key) orelse return error.NotFound;
    const val_start = key_pos + path_key.len;
    const val_end = std.mem.findScalarPos(u8, zon, val_start, '"') orelse return error.NotFound;
    return std.mem.concat(arena, u8, &.{
        zon[0..val_start],
        new_rel_path,
        zon[val_end..],
    });
}

fn read_ymir_dep_path(zon: []const u8) ?[]const u8 {
    const marker = ".ymir = .{";
    const start = std.mem.find(u8, zon, marker) orelse return null;
    const path_key = ".path = \"";
    const key_pos = std.mem.findPos(u8, zon, start, path_key) orelse return null;
    const val_start = key_pos + path_key.len;
    const val_end = std.mem.findScalarPos(u8, zon, val_start, '"') orelse return null;
    return zon[val_start..val_end];
}

fn rewrite_clone_ymir_path(
    arena: Allocator,
    io: Io,
    output: common.Output,
    repo: []const u8,
    src: []const u8,
) RestartError!void {
    const cwd = Io.Dir.cwd();
    const zon_path = try common.join(arena, &.{ src, "build.zig.zon" });
    const zon = switch (common.read_file(arena, io, cwd, zon_path) catch |err|
        return fatal(output, "{s}: {t}", .{ zon_path, err })) {
        .ok => |bytes| bytes,
        .failed => |why| return fatal(output, "{s}: {s}", .{ zon_path, why }),
    };
    const orig_path = read_ymir_dep_path(zon) orelse return;
    if (std.fs.path.isAbsolute(orig_path)) return;
    const resolved_candidate = try std.fs.path.resolve(arena, &.{ repo, orig_path });
    const real_ymir = cwd.realPathFileAlloc(io, resolved_candidate, arena) catch |err|
        return fatal(output, "cannot resolve ymir dependency {s}: {t}", .{ resolved_candidate, err });
    const real_src = cwd.realPathFileAlloc(io, src, arena) catch |err|
        return fatal(output, "cannot resolve clone {s}: {t}", .{ src, err });
    const rel = std.fs.path.relative(arena, "/", null, real_src, real_ymir) catch |err|
        return fatal(output, "cannot compute relative path to {s}: {t}", .{ real_ymir, err });
    // Normalize to forward slashes for build.zig.zon portability.
    const posix_rel = try arena.dupe(u8, rel);
    std.mem.replaceScalar(u8, posix_rel, '\\', '/');
    const updated = patch_ymir_dep_path(arena, zon, posix_rel) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotFound => return,
    };
    cwd.writeFile(io, .{ .sub_path = zon_path, .data = updated }) catch |err|
        return fatal(output, "{s}: {t}", .{ zon_path, err });
}

fn build_release(
    arena: Allocator,
    io: Io,
    output: common.Output,
    environ: *const std.process.Environ.Map,
    options: Options,
    places: BuildPlaces,
) RestartError!void {
    const cwd = Io.Dir.cwd();
    const src = common.private_root(arena, io, places.out, "restart-gui-src") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.RootUnavailable => return fatal(output, "{s}: no new folder", .{places.out}),
    };
    defer cwd.deleteTree(io, src) catch |err| {
        output.print_err("restart: {s} not removed: {t}\n", .{ src, err }) catch {};
    };

    if (try common.shared_clone(arena, io, places.repo, places.commit, src)) |failed| {
        return fatal(output, "clone: {s}\n{s}", .{ failed.failure orelse "failed", failed.stderr });
    }
    try rewrite_clone_ymir_path(arena, io, output, places.repo, src);

    const staging_name = try arena.print("{s}.building", .{places.release_name});
    const staging = try common.join(arena, &.{ places.out, staging_name });
    cwd.deleteTree(io, staging) catch |err|
        return fatal(output, "{s}: {t}", .{ staging, err });
    errdefer cwd.deleteTree(io, staging) catch {};

    var env = try environ.clone(arena);
    _ = env.swapRemove("ZIG_LOCAL_CACHE_DIR");
    _ = env.swapRemove("ZIG_PROGRESS");
    const jobs = try arena.print("-j{d}", .{options.jobs});
    const builds = [_][]const []const u8{
        &.{ options.zig, "build", "--fetch" },
        &.{ options.zig, "build", "install", "-Doptimize=ReleaseFast", "-p", staging, jobs },
    };
    for (builds) |argv| {
        try say(output, "{s}", .{try std.mem.join(arena, " ", argv[1..])});
        var child = std.process.spawn(io, .{
            .argv = argv,
            .cwd = .{ .path = src },
            .environ_map = &env,
            .stdin = .ignore,
        }) catch |err| return fatal(output, "{s} did not start: {t}", .{ argv[0], err });
        const term = child.wait(io) catch |err| {
            child.kill(io);
            return fatal(output, "{s}: {t}", .{ argv[0], err });
        };
        const exited_ok = switch (term) {
            .exited => |code| code == 0,
            else => false,
        };
        if (!exited_ok) return fatal(output, "build failed ({s})", .{argv[2]});
    }

    try flatten_bin_into_release(arena, io, output, staging);
    if (!release_complete(io, staging)) {
        return fatal(output, "build did not produce {s} in {s}", .{ GUI_NAME, staging });
    }

    cwd.deleteTree(io, places.release) catch |err|
        return fatal(output, "{s}: {t}", .{ places.release, err });
    Io.Dir.rename(cwd, staging, cwd, places.release, io) catch |err|
        return fatal(output, "rename {s} -> {s}: {t}", .{ staging, places.release, err });
}

fn flatten_bin_into_release(
    arena: Allocator,
    io: Io,
    output: common.Output,
    staging: []const u8,
) RestartError!void {
    const bin_dir_path = try common.join(arena, &.{ staging, "bin" });
    var bin_dir = Io.Dir.cwd().openDir(io, bin_dir_path, .{ .iterate = true }) catch |err|
        return fatal(output, "{s}: {t}", .{ bin_dir_path, err });
    defer bin_dir.close(io);
    var stage_dir = Io.Dir.cwd().openDir(io, staging, .{}) catch |err|
        return fatal(output, "{s}: {t}", .{ staging, err });
    defer stage_dir.close(io);

    var it = bin_dir.iterate();
    while (it.next(io) catch |err| return fatal(output, "{s}: {t}", .{ bin_dir_path, err })) |entry| {
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        stage_dir.deleteFile(io, entry.name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return fatal(output, "{s}/{s}: {t}", .{ staging, entry.name, err }),
        };
        Io.Dir.hardLink(bin_dir, entry.name, stage_dir, entry.name, io, .{}) catch {
            Io.Dir.copyFile(bin_dir, entry.name, stage_dir, entry.name, io, .{}) catch |err|
                return fatal(output, "copy {s}: {t}", .{ entry.name, err });
        };
    }
}

fn point_current(
    arena: Allocator,
    io: Io,
    output: common.Output,
    out: []const u8,
    release_name: []const u8,
) RestartError!void {
    const cwd = Io.Dir.cwd();
    const current_path = try common.join(arena, &.{ out, GUI_CURRENT });
    if (builtin.os.tag == .windows) {
        const release_path = try common.join(arena, &.{ out, release_name });
        const next_path = try common.join(arena, &.{ out, GUI_CURRENT ++ ".next" });
        const prev_path = try common.join(arena, &.{ out, GUI_CURRENT ++ ".prev" });
        cwd.deleteTree(io, next_path) catch |err| return fatal(output, "{s}: {t}", .{ next_path, err });
        cwd.deleteTree(io, prev_path) catch |err| return fatal(output, "{s}: {t}", .{ prev_path, err });
        copy_dir_files(arena, io, output, release_path, next_path) catch |err| {
            cwd.deleteTree(io, next_path) catch {};
            return err;
        };
        var moved_old = false;
        if (Io.Dir.rename(cwd, current_path, cwd, prev_path, io)) |_| {
            moved_old = true;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return fatal(output, "move {s} -> {s}: {t}", .{ current_path, prev_path, err }),
        }
        Io.Dir.rename(cwd, next_path, cwd, current_path, io) catch |err| {
            if (moved_old) Io.Dir.rename(cwd, prev_path, cwd, current_path, io) catch {};
            return fatal(output, "rename {s} -> {s}: {t}", .{ next_path, current_path, err });
        };
        cwd.deleteTree(io, prev_path) catch {};
        return;
    }

    const tmp_link = try common.join(arena, &.{ out, GUI_CURRENT ++ ".next" });
    cwd.deleteFile(io, tmp_link) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return fatal(output, "{s}: {t}", .{ tmp_link, err }),
    };
    cwd.symLink(io, release_name, tmp_link, .{}) catch |err|
        return fatal(output, "symlink {s}: {t}", .{ tmp_link, err });
    Io.Dir.rename(cwd, tmp_link, cwd, current_path, io) catch |err| {
        cwd.deleteFile(io, tmp_link) catch {};
        return fatal(output, "rename {s} -> {s}: {t}", .{ tmp_link, current_path, err });
    };
}

fn copy_dir_files(
    arena: Allocator,
    io: Io,
    output: common.Output,
    src_path: []const u8,
    dst_path: []const u8,
) RestartError!void {
    const cwd = Io.Dir.cwd();
    cwd.createDirPath(io, dst_path) catch |err|
        return fatal(output, "{s}: {t}", .{ dst_path, err });
    var src = cwd.openDir(io, src_path, .{ .iterate = true }) catch |err|
        return fatal(output, "{s}: {t}", .{ src_path, err });
    defer src.close(io);
    var dst = cwd.openDir(io, dst_path, .{}) catch |err|
        return fatal(output, "{s}: {t}", .{ dst_path, err });
    defer dst.close(io);
    var it = src.iterate();
    while (it.next(io) catch |err| return fatal(output, "{s}: {t}", .{ src_path, err })) |entry| {
        switch (entry.kind) {
            .file => Io.Dir.copyFile(src, entry.name, dst, entry.name, io, .{}) catch |err|
                return fatal(output, "copy {s}: {t}", .{ entry.name, err }),
            .directory => try copy_dir_files(
                arena,
                io,
                output,
                try common.join(arena, &.{ src_path, entry.name }),
                try common.join(arena, &.{ dst_path, entry.name }),
            ),
            else => {},
        }
    }
}

test "gui restart: parse_options handles flags and rejects invalid inputs" {
    const testing = std.testing;
    const plain = try parse_options(&.{ "restart", "--zig", "zig" });
    try testing.expectEqual(Mode.restart, plain.mode);
    try testing.expectEqual(@as(u16, 2), plain.jobs);
    try testing.expect(!plain.rebuild);
    try testing.expectEqual(@as(?[]const u8, null), plain.rev);

    const build_only = try parse_options(&.{
        "restart", "--zig", "zig", "--out", "/tmp/out", "--jobs", "4", "--build-only", "--rebuild", "HEAD",
    });
    try testing.expectEqual(Mode.build_only, build_only.mode);
    try testing.expectEqualStrings("/tmp/out", build_only.out);
    try testing.expectEqual(@as(u16, 4), build_only.jobs);
    try testing.expect(build_only.rebuild);
    try testing.expectEqualStrings("HEAD", build_only.rev.?);

    try testing.expectError(error.Usage, parse_options(&.{"restart"}));
    try testing.expectError(error.Usage, parse_options(&.{ "restart", "--zig", "zig", "--jobs", "0" }));
    try testing.expectError(error.Usage, parse_options(&.{ "restart", "--zig", "zig", "main", "HEAD" }));
    try testing.expectError(error.Usage, parse_options(&.{ "restart", "--zig", "zig", "--bad" }));
}

test "gui restart: release_complete checks ymir-gui" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    try testing.expect(!release_complete(io, root));
    try tmp.dir.writeFile(io, .{ .sub_path = GUI_NAME, .data = "gui" });
    try testing.expect(release_complete(io, root));
}

test "gui restart: point_current atomically switches gui-current between releases" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    try tmp.dir.createDir(io, "gui-release-aaaa1111", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "gui-release-aaaa1111/marker", .data = "a" });
    try tmp.dir.createDir(io, "gui-release-bbbb2222", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "gui-release-bbbb2222/marker", .data = "b" });

    var out_buf: [256]u8 = undefined;
    var err_buf: [256]u8 = undefined;
    var out_w = Io.Writer.fixed(&out_buf);
    var err_w = Io.Writer.fixed(&err_buf);
    const output: common.Output = .{ .out = &out_w, .err = &err_w };

    try point_current(arena, io, output, root, "gui-release-aaaa1111");
    const first = try tmp.dir.readFileAlloc(io, GUI_CURRENT ++ "/marker", arena, .limited(64));
    try testing.expectEqualStrings("a", first);

    try point_current(arena, io, output, root, "gui-release-bbbb2222");
    const second = try tmp.dir.readFileAlloc(io, GUI_CURRENT ++ "/marker", arena, .limited(64));
    try testing.expectEqualStrings("b", second);
}

test "gui restart: patch_ymir_dep_path rewrites the relative .ymir path cleanly" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sample =
        \\.dependencies = .{
        \\    .ymir = .{
        \\        .path = "../ymir",
        \\    },
        \\},
    ;
    try testing.expectEqualStrings("../ymir", read_ymir_dep_path(sample).?);
    const patched = try patch_ymir_dep_path(arena, sample, "../../repos/ymir");
    try testing.expectEqualStrings("../../repos/ymir", read_ymir_dep_path(patched).?);
}
