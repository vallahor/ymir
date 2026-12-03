//! The preview build of HEAD, on macOS, Linux and Windows: `zig build preview
//! -Dpreview_out=DIR` (docs/gate.md).
//!
//!   preview --zig ZIG [--out DIR] [--jobs N]
//!
//! Run it from a checkout. It makes a shared clone of the repository at HEAD under DIR and builds
//! it there with ReleaseFast and -Dgui into DIR/release-SHA (the install and gui steps). Each file
//! of DIR/release-SHA/bin (the binaries and the fff library of the release package) gets a hard
//! link (a copy when the file system has none) in DIR/release-SHA, so the binaries and the
//! library are side by side.
//! DIR/current then names DIR/release-SHA: a symbolic link, or on Windows a folder with copies
//! of the files. The clone is removed at the end. Default DIR: ymir-gate in the user cache
//! folder, where the gate takes its fff library (current/libfff_c.*).
//! Exit 0 when the release folder and current are made, 1 otherwise, 2 on a usage error.
const std = @import("std");
const builtin = @import("builtin");
const common = @import("common.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const USAGE = "usage: preview --zig ZIG [--out DIR] [--jobs N]\n";
const GIT_SECONDS_MAX = 600;
/// The name of the link (or folder on Windows) to the last preview.
const CURRENT = "current";

const Options = struct {
    zig: []const u8 = "",
    out: []const u8 = "",
    jobs: u16 = 2,
};

fn parse_options(args: []const []const u8) error{Usage}!Options {
    var o: Options = .{};
    const Flag = enum { @"--zig", @"--out", @"--jobs" };
    var i: usize = 1;
    while (i < args.len) : (i += 2) {
        const flag = std.meta.stringToEnum(Flag, args[i]) orelse return error.Usage;
        if (i + 1 >= args.len) return error.Usage;
        const value = args[i + 1];
        switch (flag) {
            .@"--zig" => o.zig = value,
            .@"--out" => o.out = value,
            .@"--jobs" => o.jobs = std.fmt.parseInt(u16, value, 10) catch return error.Usage,
        }
    }
    if (o.zig.len == 0) return error.Usage;
    return o;
}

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
    return preview(arena, io, output, init.environ_map, options) catch |err| switch (err) {
        error.Fatal => 1,
        else => |e| return e,
    };
}

const PreviewError = error{ Fatal, OutOfMemory } || Io.Writer.Error;

fn fatal(output: common.Output, comptime format: []const u8, args: anytype) PreviewError {
    try output.print_err("preview: " ++ format ++ "\n", args);
    return error.Fatal;
}

fn git_text(
    arena: Allocator,
    io: Io,
    output: common.Output,
    argv: []const []const u8,
) PreviewError![]const u8 {
    const r = try common.run(arena, io, argv, .{ .timeout_seconds = GIT_SECONDS_MAX });
    if (!r.ok()) return fatal(output, "{s}\n{s}", .{ r.failure orelse "git failed", r.stderr });
    return std.mem.trim(u8, r.stdout, " \t\r\n");
}

fn preview(
    arena: Allocator,
    io: Io,
    output: common.Output,
    environ: *const std.process.Environ.Map,
    options: Options,
) PreviewError!u8 {
    const cwd = Io.Dir.cwd();
    const repo = try git_text(arena, io, output, &.{ "git", "rev-parse", "--show-toplevel" });
    const commit = try git_text(arena, io, output, &.{
        "git", "-C", repo, "rev-parse", "--verify", "HEAD^{commit}",
    });
    if (commit.len < 8) return fatal(output, "HEAD: not a commit", .{});
    const sha = commit[0..8];
    const out = if (options.out.len > 0) options.out else blk: {
        const cache = try common.user_cache_dir(arena, environ) orelse
            return fatal(output, "no user cache folder: set HOME (LOCALAPPDATA on Windows)", .{});
        break :blk try common.join(arena, &.{ cache, "ymir-gate" });
    };
    cwd.createDirPath(io, out) catch |err| return fatal(output, "{s}: {t}", .{ out, err });
    const src = common.private_root(arena, io, out, "preview-src") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.RootUnavailable => return fatal(output, "{s}: no new folder", .{out}),
    };
    const release_name = try arena.print("release-{s}", .{sha});
    const status = build_release(arena, io, output, environ, options, .{
        .repo = repo,
        .commit = commit,
        .src = src,
        .out = out,
        .release_name = release_name,
    });
    cwd.deleteTree(io, src) catch |err|
        try output.print_err("preview: {s} not removed: {t}\n", .{ src, err });
    return status;
}

const Places = struct {
    repo: []const u8,
    commit: []const u8,
    src: []const u8,
    out: []const u8,
    release_name: []const u8,
};

fn build_release(
    arena: Allocator,
    io: Io,
    output: common.Output,
    environ: *const std.process.Environ.Map,
    options: Options,
    places: Places,
) PreviewError!u8 {
    if (try common.shared_clone(arena, io, places.repo, places.commit, places.src)) |failed| {
        return fatal(output, "clone: {s}\n{s}", .{ failed.failure orelse "failed", failed.stderr });
    }
    var env = try environ.clone(arena);
    // The nested builds keep their own local cache and do not report to this build's progress.
    _ = env.swapRemove("ZIG_LOCAL_CACHE_DIR");
    _ = env.swapRemove("ZIG_PROGRESS");
    const release = try common.join(arena, &.{ places.out, places.release_name });
    const jobs = try arena.print("-j{d}", .{options.jobs});
    const builds = [_][]const []const u8{
        &.{ options.zig, "build", "--fetch" },
        // The default install has no ymir (build.zig add_gui): the gui step installs it.
        &.{
            options.zig, "build", "install", "gui", "-Doptimize=ReleaseFast",
            "-Dgui",     "-p",    release,   jobs,
        },
    };
    for (builds) |argv| {
        try output.print("preview: {s}\n", .{try std.mem.join(arena, " ", argv[1..])});
        var child = std.process.spawn(io, .{
            .argv = argv,
            .cwd = .{ .path = places.src },
            .environ_map = &env,
            .stdin = .ignore,
        }) catch |err| return fatal(output, "{s} did not start: {t}", .{ argv[0], err });
        // A build has no timeout: a ReleaseFast build with the GUI takes many minutes.
        const term = child.wait(io) catch |err| {
            child.kill(io);
            return fatal(output, "{s}: {t}", .{ argv[0], err });
        };
        const exited_ok = switch (term) {
            .exited => |code| code == 0,
            else => false,
        };
        if (!exited_ok) return fatal(output, "zig build failed: {any}", .{term});
    }

    // The binaries and the fff library side by side in the release folder.
    const cwd = Io.Dir.cwd();
    var release_dir = cwd.openDir(io, release, .{}) catch |err|
        return fatal(output, "{s}: {t}", .{ release, err });
    defer release_dir.close(io);
    var bin_dir = release_dir.openDir(io, "bin", .{ .iterate = true }) catch |err|
        return fatal(output, "{s}/bin: {t}", .{ release, err });
    defer bin_dir.close(io);
    var linked: u32 = 0;
    var it = bin_dir.iterate();
    const bin_failure = "{s}/bin: {t}";
    while (it.next(io) catch |err| return fatal(output, bin_failure, .{ release, err })) |entry| {
        if (linked >= common.LIST_MAX) return fatal(output, "{s}/bin: too many files", .{release});
        if (entry.kind != .file) continue;
        link_or_copy(io, bin_dir, release_dir, entry.name) catch |err|
            return fatal(output, "{s}/{s}: {t}", .{ release, entry.name, err });
        linked += 1;
    }
    try point_current(arena, io, output, places.out, places.release_name);
    try output.print("preview: {s} ({d} files), {s}/{s}\n", .{
        release,
        linked,
        places.out,
        CURRENT,
    });
    return 0;
}

const LinkError = Io.Dir.DeleteFileError || Io.Dir.HardLinkError || Io.Dir.CopyFileError;

/// name in to: a hard link to name in from, or a copy when the file system has no hard links.
fn link_or_copy(io: Io, from: Io.Dir, to: Io.Dir, name: []const u8) LinkError!void {
    to.deleteFile(io, name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    };
    from.hardLink(name, to, name, io, .{}) catch |err| switch (err) {
        error.OperationUnsupported, error.CrossDevice, error.AccessDenied => {
            try from.copyFile(name, to, name, io, .{});
        },
        else => |e| return e,
    };
}

/// OUT/current names OUT/release_name: a symbolic link that replaces the old one in one rename,
/// as `ln -sfn` does; on Windows, where a link needs extra rights, a folder with copies of the
/// release's files.
fn point_current(
    arena: Allocator,
    io: Io,
    output: common.Output,
    out: []const u8,
    release_name: []const u8,
) PreviewError!void {
    var out_dir = Io.Dir.cwd().openDir(io, out, .{}) catch |err|
        return fatal(output, "{s}: {t}", .{ out, err });
    defer out_dir.close(io);
    if (builtin.os.tag == .windows) {
        out_dir.deleteTree(io, CURRENT) catch |err|
            return fatal(output, "{s}/{s}: {t}", .{ out, CURRENT, err });
        out_dir.createDir(io, CURRENT, .default_dir) catch |err|
            return fatal(output, "{s}/{s}: {t}", .{ out, CURRENT, err });
        var release_dir = out_dir.openDir(io, release_name, .{ .iterate = true }) catch |err|
            return fatal(output, "{s}/{s}: {t}", .{ out, release_name, err });
        defer release_dir.close(io);
        var current_dir = out_dir.openDir(io, CURRENT, .{}) catch |err|
            return fatal(output, "{s}/{s}: {t}", .{ out, CURRENT, err });
        defer current_dir.close(io);
        var copied: u32 = 0;
        var it = release_dir.iterate();
        while (it.next(io) catch |err|
            return fatal(output, "{s}: {t}", .{ release_name, err })) |e|
        {
            if (copied >= common.LIST_MAX) {
                return fatal(output, "{s}: too many files", .{release_name});
            }
            if (e.kind != .file) continue;
            release_dir.copyFile(e.name, current_dir, e.name, io, .{}) catch |err|
                return fatal(output, "{s}/{s}: {t}", .{ CURRENT, e.name, err });
            copied += 1;
        }
        return;
    }
    const next = try arena.print("{s}.next", .{CURRENT});
    out_dir.deleteFile(io, next) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return fatal(output, "{s}/{s}: {t}", .{ out, next, err }),
    };
    out_dir.symLink(io, release_name, next, .{ .is_directory = true }) catch |err|
        return fatal(output, "{s}/{s}: {t}", .{ out, next, err });
    out_dir.rename(next, out_dir, CURRENT, io) catch |err|
        return fatal(output, "{s}/{s}: {t}", .{ out, CURRENT, err });
}
