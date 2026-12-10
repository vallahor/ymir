//! Release packaging tool for `ymir-gui` (`zig build release`, `zig build release_dry`).
//! Builds `ymir-gui` standalone and writes `OUT/ymir-gui-VERSION-OS-ARCH.zip` plus `SHA256SUMS`.
const std = @import("std");
const builtin = @import("builtin");
const Version = @import("Version");
const zip_pack = @import("zip_pack");
const plan = @import("plan.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;

const USAGE =
    \\usage: release [--dry] [--debug] [--zig ZIG] [--out DIR]
    \\               [--version V | --channel stable|nightly]
    \\               [--jobs N] [--target OS-ARCH]
    \\
;
const BUILD_SECONDS = 3600;
const GIT_SECONDS = 60;
const OUTPUT_BYTES_MAX = 16 << 20;
const ZON_BYTES_MAX = 1 << 20;
const SUMS_BYTES_MAX = 1 << 20;
const OUT_DEFAULT = "zig-out/release";
const SUMS_NAME = "SHA256SUMS";
const DEST_WIDTH = 36;

const Flag = enum { dry, debug };
const Value = enum { zig, out, version, channel, jobs, target };

const Options = struct {
    dry: bool = false,
    debug: bool = false,
    zig: []const u8 = "zig",
    out: []const u8 = OUT_DEFAULT,
    version: ?[]const u8 = null,
    channel: ?Version.Channel = null,
    jobs: ?[]const u8 = null,
    system: ?plan.System = null,
};

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file = Io.File.stdout().writer(io, &stdout_buffer);
    const out = &stdout_file.interface;
    defer out.flush() catch {};

    var why: []const u8 = "";
    const options = parse_args(args[1..], &why) catch {
        var stderr_buffer: [1024]u8 = undefined;
        var stderr_file = Io.File.stderr().writer(io, &stderr_buffer);
        try stderr_file.interface.print("release: {s}\n{s}", .{ why, USAGE });
        try stderr_file.interface.flush();
        return 2;
    };
    const host = host_system() orelse {
        try out.print("FAIL no release for this machine ({t}-{t})\n", .{
            builtin.os.tag,
            builtin.cpu.arch,
        });
        return 1;
    };
    const system = options.system orelse host;
    const release: plan.Release = .{ .system = system };
    const version = (try resolve_version(arena, io, options, out)) orelse return 1;
    const folder_name = try release.name(arena, version);
    const folder = try std.fs.path.join(arena, &.{ options.out, folder_name });
    const stage = try std.fs.path.join(arena, &.{ options.out, "stage" });
    const argv = try build_argv(arena, options, host, release, version, stage);

    const file_list = try plan.files(arena, release);
    const mode_note: []const u8 = if (options.dry) " (dry: nothing is built or written)" else "";
    try out.print("release {s}{s}\n", .{ folder_name, mode_note });
    try out.print("version   {s}\n", .{version});
    try out.print("optimize  {s}\n", .{if (options.debug) "Debug" else "ReleaseFast"});
    try out.print("build     {s}\n", .{try std.mem.join(arena, " ", argv)});
    try out.print("folder    {s}\n", .{folder});

    var failures: u32 = 0;
    const cwd = Io.Dir.cwd();
    const gui_bin_name = try arena.print("ymir-gui{s}", .{release.exe_suffix()});
    const built_gui = try std.fs.path.join(arena, &.{ stage, "bin", gui_bin_name });

    const Resolved = struct { dest: []const u8, src: []const u8 };
    var resolved: std.ArrayList(Resolved) = .empty;
    for (file_list) |entry| {
        const src: []const u8 = switch (entry.source) {
            .built_gui => built_gui,
            .repo => |path| blk: {
                if (!exists(io, path)) {
                    failures += 1;
                    try out.print("FAIL missing repo file {s}\n", .{path});
                }
                break :blk path;
            },
            .package => |pkg| blk: {
                const path = resolve_package_file(arena, io, pkg.name, pkg.file) catch |err| {
                    failures += 1;
                    try out.print("FAIL package {s}/{s}: {t}\n", .{ pkg.name, pkg.file, err });
                    break :blk "";
                };
                if (path.len == 0 or !exists(io, path)) {
                    failures += 1;
                    try out.print("FAIL missing package licence {s}/{s}\n", .{ pkg.name, pkg.file });
                }
                break :blk path;
            },
        };
        try resolved.append(arena, .{ .dest = entry.dest, .src = src });
        try write_plan_line(out, entry.dest, src, entry.source == .built_gui);
    }
    try out.print("file      {s:<36} the sha256 of every file above\n", .{SUMS_NAME});
    const archive_name = try arena.print("{s}.zip", .{folder_name});
    const archive_path = try std.fs.path.join(arena, &.{ options.out, archive_name });
    try out.print("archive   {s} (standalone GUI; requires ymir installed)\n", .{archive_path});
    if (options.dry) {
        try out.print("release: {d} files, {d} failures\n", .{ file_list.len, failures });
        return if (failures == 0) 0 else 1;
    }
    if (failures > 0) return 1;

    // Run nested build
    cwd.deleteTree(io, stage) catch {};
    const build_res = std.process.run(arena, io, .{
        .argv = argv,
        .stdout_limit = .limited(OUTPUT_BYTES_MAX),
        .stderr_limit = .limited(OUTPUT_BYTES_MAX),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(BUILD_SECONDS), .clock = .awake } },
    }) catch |err| {
        try out.print("FAIL zig build: {t}\n", .{err});
        return 1;
    };
    const build_ok = switch (build_res.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!build_ok) {
        try out.print("FAIL zig build failed:\n{s}\n", .{build_res.stderr});
        return 1;
    }

    // Assemble release folder
    cwd.deleteTree(io, folder) catch {};
    try cwd.createDirPath(io, folder);
    var sums_lines: std.ArrayList([]const u8) = .empty;
    for (resolved.items) |item| {
        const dest_path = try std.fs.path.join(arena, &.{ folder, item.dest });
        if (std.fs.path.dirname(dest_path)) |parent| try cwd.createDirPath(io, parent);
        try Io.Dir.copyFile(cwd, item.src, cwd, dest_path, io, .{});
        const hex = try sha256_file(io, dest_path);
        try sums_lines.append(arena, try arena.print("{s}  {s}", .{ &hex, item.dest }));
    }
    const folder_sums = try std.mem.join(arena, "\n", sums_lines.items);
    const sums_path = try std.fs.path.join(arena, &.{ folder, SUMS_NAME });
    try cwd.writeFile(io, .{ .sub_path = sums_path, .data = try arena.print("{s}\n", .{folder_sums}) });

    // Pack deterministic zip
    try zip_pack.pack_folder(gpa, io, folder, archive_path);
    const zip_hex = try sha256_file(io, archive_path);
    const zip_line = try arena.print("{s}  {s}", .{ &zip_hex, archive_name });
    const out_sums_path = try std.fs.path.join(arena, &.{ options.out, SUMS_NAME });
    const prev_sums = cwd.readFileAlloc(io, out_sums_path, arena, .limited(SUMS_BYTES_MAX)) catch "";
    const merged = try merge_sums(arena, prev_sums, zip_line);
    try cwd.writeFile(io, .{ .sub_path = out_sums_path, .data = merged });
    try out.print("release: {s} ({d} files)\n", .{ archive_path, file_list.len });
    return 0;
}

fn write_plan_line(out: *Io.Writer, dest: []const u8, src: []const u8, built: bool) Io.Writer.Error!void {
    try out.writeAll("file      ");
    try out.writeAll(dest);
    const pad = if (dest.len < DEST_WIDTH) DEST_WIDTH - dest.len else 1;
    try out.splatByteAll(' ', pad);
    if (built) {
        try out.print("from {s} (built)\n", .{src});
    } else {
        try out.print("from {s}\n", .{src});
    }
}

fn build_argv(
    arena: Allocator,
    options: Options,
    host: plan.System,
    release: plan.Release,
    version: []const u8,
    stage: []const u8,
) Allocator.Error![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    const optimize: []const u8 = if (options.debug) "Debug" else "ReleaseFast";
    try argv.appendSlice(arena, &.{
        options.zig,
        "build",
        "install",
        try arena.print("-Doptimize={s}", .{optimize}),
        "-Dstrip",
        try arena.print("-Dversion={s}", .{version}),
        try arena.print("-Dbuild_id={s}", .{version}),
        "--prefix",
        stage,
    });
    if (options.jobs) |jobs| try argv.append(arena, try arena.print("-j{s}", .{jobs}));
    const is_host = release.system.os == host.os and release.system.arch == host.arch;
    if (!is_host or release.system.os == .linux) {
        try argv.append(arena, try arena.print("-Dtarget={s}", .{release.system.zig_target()}));
    }
    return argv.items;
}

fn resolve_version(
    arena: Allocator,
    io: Io,
    options: Options,
    out: *Io.Writer,
) (Allocator.Error || Io.Writer.Error)!?[]const u8 {
    if (options.version) |v| return v;
    const channel = options.channel orelse .nightly;
    const match = try arena.print("v*-{t}", .{channel});
    const head = git(arena, io, &.{ "describe", "--tags", "--exact-match", "--match", match });
    const tags = git(arena, io, &.{ "tag", "--list" }) orelse "";
    const now = Io.Clock.real.now(io).toSeconds();
    const version = Version.next_release(now, channel, head orelse "", tags) catch |err| {
        try out.print("FAIL version: {t}\n", .{err});
        return null;
    };
    const status = git(arena, io, &.{ "status", "--porcelain" }) orelse "";
    const dirty: []const u8 = if (status.len > 0) "+dirty" else "";
    return try arena.print("{f}{s}", .{ version, dirty });
}

fn git(arena: Allocator, io: Io, args: []const []const u8) ?[]const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    argv.append(arena, "git") catch return null;
    argv.appendSlice(arena, args) catch return null;
    const r = std.process.run(arena, io, .{
        .argv = argv.items,
        .stdout_limit = .limited(OUTPUT_BYTES_MAX),
        .stderr_limit = .limited(4096),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(GIT_SECONDS), .clock = .awake } },
    }) catch return null;
    switch (r.term) {
        .exited => |code| if (code != 0) return null,
        else => return null,
    }
    return std.mem.trimEnd(u8, r.stdout, " \t\r\n");
}

/// Resolves `pkg_path` ("sdl", "clay", "ghostty/wuffs/wuffs") through `build.zig.zon` -> `zig-pkg/`
/// or the global Zig package cache (`zig env`).
fn resolve_package_file(
    arena: Allocator,
    io: Io,
    pkg_path: []const u8,
    file: []const u8,
) ![]const u8 {
    const cwd = Io.Dir.cwd();
    const pkg_root = try global_pkg_dir(arena, io);
    var cur_dir: []const u8 = ".";
    var it = std.mem.splitScalar(u8, pkg_path, '/');
    while (it.next()) |dep_name| {
        const zon_path = try std.fs.path.join(arena, &.{ cur_dir, "build.zig.zon" });
        const zon = try cwd.readFileAlloc(io, zon_path, arena, .limited(ZON_BYTES_MAX));
        const hash = find_dep_hash(zon, dep_name) orelse return error.MissingDependency;
        const local = try std.fs.path.join(arena, &.{ "zig-pkg", hash });
        if (exists(io, local)) {
            cur_dir = local;
        } else if (pkg_root) |g| {
            cur_dir = try std.fs.path.join(arena, &.{ g, hash });
        } else {
            return error.PackageNotFetched;
        }
    }
    return std.fs.path.join(arena, &.{ cur_dir, file });
}

fn find_dep_hash(zon: []const u8, name: []const u8) ?[]const u8 {
    var needle_buf: [128]u8 = undefined;
    const needle = std.mem.print(&needle_buf, ".{s} = .{{", .{name}) catch return null;
    const start = std.mem.find(u8, zon, needle) orelse return null;
    const hash_key = ".hash = \"";
    const hpos = std.mem.findPos(u8, zon, start, hash_key) orelse return null;
    const vstart = hpos + hash_key.len;
    const vend = std.mem.findScalarPos(u8, zon, vstart, '"') orelse return null;
    return zon[vstart..vend];
}

fn global_pkg_dir(arena: Allocator, io: Io) !?[]const u8 {
    const r = std.process.run(arena, io, .{
        .argv = &.{ "zig", "env" },
        .stdout_limit = .limited(64 << 10),
        .stderr_limit = .limited(4096),
    }) catch return null;
    const key = ".global_cache_dir = \"";
    const start = (std.mem.find(u8, r.stdout, key) orelse return null) + key.len;
    const end = std.mem.findScalarPos(u8, r.stdout, start, '"') orelse return null;
    return try std.fs.path.join(arena, &.{ r.stdout[start..end], "p" });
}

fn sha256_file(io: Io, path: []const u8) ![64]u8 {
    var file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [64 << 10]u8 = undefined;
    var reader = file.reader(io, &buf);
    while (true) {
        const chunk = reader.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        hasher.update(chunk);
        reader.interface.toss(chunk.len);
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

fn merge_sums(arena: Allocator, existing: []const u8, new_line: []const u8) ![]u8 {
    const new_name = if (new_line.len > 66) new_line[66..] else new_line;
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, existing, "\r\n");
    while (it.next()) |line| {
        const name = if (line.len > 66) line[66..] else line;
        if (std.mem.eql(u8, name, new_name)) continue;
        try lines.append(arena, line);
    }
    try lines.append(arena, new_line);
    std.mem.sort([]const u8, lines.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            const an = if (a.len > 66) a[66..] else a;
            const bn = if (b.len > 66) b[66..] else b;
            return std.mem.order(u8, an, bn) == .lt;
        }
    }.less);
    const joined = try std.mem.join(arena, "\n", lines.items);
    return arena.print("{s}\n", .{joined});
}

fn exists(io: Io, path: []const u8) bool {
    Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

fn host_system() ?plan.System {
    const os: plan.Os = switch (builtin.os.tag) {
        .macos => .macos,
        .linux => .linux,
        .windows => .windows,
        else => return null,
    };
    const arch: plan.Arch = switch (builtin.cpu.arch) {
        .aarch64 => .aarch64,
        .x86_64 => .x86_64,
        else => return null,
    };
    return .{ .os = os, .arch = arch };
}

fn system_of(text: []const u8) ?plan.System {
    const os_name, const arch_name = std.mem.cutScalar(u8, text, '-') orelse return null;
    const os = std.meta.stringToEnum(plan.Os, os_name) orelse return null;
    const arch = std.meta.stringToEnum(plan.Arch, arch_name) orelse return null;
    return .{ .os = os, .arch = arch };
}

fn parse_args(args: []const []const u8, why: *[]const u8) error{Usage}!Options {
    var options: Options = .{};
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        const name = std.mem.cutPrefix(u8, arg, "--") orelse {
            why.* = "unknown argument";
            return error.Usage;
        };
        if (std.meta.stringToEnum(Flag, name)) |flag| {
            switch (flag) {
                .dry => options.dry = true,
                .debug => options.debug = true,
            }
            continue;
        }
        const value_name = std.meta.stringToEnum(Value, name) orelse {
            why.* = "unknown argument";
            return error.Usage;
        };
        index += 1;
        if (index >= args.len) {
            why.* = "an option needs a value";
            return error.Usage;
        }
        const value = args[index];
        switch (value_name) {
            .zig => options.zig = value,
            .out => options.out = value,
            .version => {
                _ = Version.parse_build(value) catch {
                    why.* = "--version takes YEAR.wWEEK.dDAY.LN-CHANNEL";
                    return error.Usage;
                };
                options.version = value;
            },
            .channel => options.channel = std.meta.stringToEnum(Version.Channel, value) orelse {
                why.* = "--channel takes stable or nightly";
                return error.Usage;
            },
            .jobs => {
                _ = std.fmt.parseInt(u16, value, 10) catch {
                    why.* = "--jobs takes a number";
                    return error.Usage;
                };
                options.jobs = value;
            },
            .target => options.system = system_of(value) orelse {
                why.* = "--target takes OS-ARCH";
                return error.Usage;
            },
        }
    }
    if (options.channel != null and options.version != null) {
        why.* = "--channel and --version exclude each other";
        return error.Usage;
    }
    return options;
}

test {
    _ = plan;
}

test "gui release: parse_args handles dry, target, jobs and rejects conflicts" {
    const testing = std.testing;
    var why: []const u8 = "";
    const opts = try parse_args(&.{ "--dry", "--target", "macos-aarch64", "--jobs", "2" }, &why);
    try testing.expect(opts.dry);
    try testing.expectEqual(plan.Os.macos, opts.system.?.os);
    try testing.expectEqualStrings("2", opts.jobs.?);
    try testing.expectError(error.Usage, parse_args(&.{
        "--channel", "stable", "--version", "2026.w50.d4.a1-stable",
    }, &why));
    try testing.expectError(error.Usage, parse_args(&.{ "--target", "freebsd-x86_64" }, &why));
}
