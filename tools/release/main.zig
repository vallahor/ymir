//! The release tool of `zig build release`, `release_dry` and `release_all` (build.zig
//! add_release, docs/release.md). Run it from the repository root:
//!
//!   release [--dry] [--all] [--debug] [--zig ZIG] [--out DIR]
//!           [--version V | --channel stable|nightly] [--fff FILE | --no-fff]
//!           [--repo OWNER/REPO] [--jobs N] [--target OS-ARCH]
//!
//! For each release (one, or with --all each system of plan.SYSTEMS in both variants) it builds
//! the binaries with a nested `zig build --prefix OUT/stage` and the release version, then makes
//! the folder OUT/NAME (plan.zig), NAME/SHA256SUMS (the format of `sha256sum -c` and
//! `shasum -a 256 -c`), the zip OUT/NAME.zip (server/src/zip_pack.zig: the same bytes for the same
//! files) and the zip's line in OUT/SHA256SUMS, the file that `ymir-server update --install`
//! checks. The lines of other archives in OUT/SHA256SUMS stay, so the runs on each system can share
//! one OUT. --dry prints the plan and checks the inputs of this repository (licence files,
//! packages, and a licence entry or a reason for each dependency); it builds and writes nothing.
//! Exit 0 when the plan holds or the folders are made, 1 when an input or a step fails, 2 on a
//! usage error.
const std = @import("std");
const builtin = @import("builtin");
const Version = @import("Version");
const zip_pack = @import("zip_pack");
const plan = @import("plan.zig");
const sign = @import("sign.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;

const USAGE =
    \\usage: release [--dry] [--all] [--debug] [--zig ZIG] [--out DIR]
    \\               [--version V | --channel stable|nightly] [--fff FILE | --no-fff]
    \\               [--repo OWNER/REPO] [--jobs N] [--target OS-ARCH]
    \\               [--macos-sign ID] [--macos-notarize-profile PROFILE]
    \\               [--windows-sign-thumbprint SHA1] [--windows-timestamp-url URL]
    \\
;
const BUILD_SECONDS = 3600;
const GIT_SECONDS = 60;
/// The most output of a child process that is kept.
const OUTPUT_BYTES_MAX = 16 << 20;
/// The most bytes from the first `error:` line of a failed build's stderr that the report shows.
const STDERR_HEAD_BYTES = 3000;
/// The most bytes of the end of a failed build's stderr that the report shows.
const STDERR_TAIL_BYTES = 2000;
const ZON_BYTES_MAX = 1 << 20;
const NOTICES_BYTES_MAX = 1 << 20;
const OUT_DEFAULT = "zig-out/release";
const SUMS_NAME = "SHA256SUMS";
/// The largest OUT/SHA256SUMS that is read.
const SUMS_BYTES_MAX = 1 << 20;
/// The most lines of OUT/SHA256SUMS.
const LINES_MAX = 4096;
/// The length of `HEX  ` before the file name of a sums line.
const NAME_START = 64 + 2;
/// The column of `from` in a plan line (`file      DEST` padded).
const DEST_WIDTH = 34;

const Flag = enum { dry, all, debug, @"no-fff" };
const Value = enum {
    zig,
    out,
    version,
    channel,
    fff,
    repo,
    jobs,
    target,
    @"macos-sign",
    @"macos-notarize-profile",
    @"windows-sign-thumbprint",
    @"windows-timestamp-url",
};

const Options = struct {
    dry: bool = false,
    all: bool = false,
    debug: bool = false,
    no_fff: bool = false,
    zig: []const u8 = "zig",
    out: []const u8 = OUT_DEFAULT,
    version: ?[]const u8 = null,
    channel: ?Version.Channel = null,
    fff: ?[]const u8 = null,
    repo: []const u8 = plan.REPO_DEFAULT,
    jobs: ?[]const u8 = null,
    system: ?plan.System = null,
    macos_sign: ?[]const u8 = null,
    macos_notarize_profile: ?[]const u8 = null,
    windows_sign_thumbprint: ?[]const u8 = null,
    windows_timestamp_url: []const u8 = sign.DEFAULT_WINDOWS_TIMESTAMP_URL,

    fn signing_for(options: Options, os: plan.Os) sign.Signing {
        return sign.for_system(os, .{
            .macos_identity = options.macos_sign,
            .macos_notarize_profile = options.macos_notarize_profile,
            .windows_thumbprint = options.windows_sign_thumbprint,
            .windows_timestamp_url = options.windows_timestamp_url,
        });
    }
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
    defer out.flush() catch |err| std.log.err("stdout: {t}", .{err});

    var why: []const u8 = "";
    const options = parse_args(args[1..], &why) catch {
        var stderr_buffer: [1024]u8 = undefined;
        var stderr_file = Io.File.stderr().writer(io, &stderr_buffer);
        try stderr_file.interface.print("release: {s}\n{s}", .{ why, USAGE });
        try stderr_file.interface.flush();
        return 2;
    };
    var report: Report = .{ .out = out };
    var packages: Packages = .{ .arena = arena, .io = io };
    const host = host_system() orelse {
        try report.fail("no release for this machine ({t}-{t})", .{
            builtin.os.tag,
            builtin.cpu.arch,
        });
        return report.finish();
    };
    const version = try release_version(arena, io, options, &report) orelse {
        return report.finish();
    };
    const context: Context = .{
        .gpa = gpa,
        .arena = arena,
        .io = io,
        .options = options,
        .host = host,
        .fff_variable = init.environ_map.get("YMIR_FFF_LIB"),
        .version = version,
    };
    if (!options.all) {
        const system = options.system orelse host;
        const release: plan.Release = .{
            .system = system,
            .fff = !options.no_fff,
        };
        const releases = [_]plan.Release{release};
        _ = try run_system(context, &releases, &report, &packages);
        return report.finish();
    }
    var made: u32 = 0;
    for (plan.SYSTEMS) |system| {
        const releases = [_]plan.Release{
            .{ .system = system, .fff = true },
            .{ .system = system, .fff = false },
        };
        made += try run_system(context, &releases, &report, &packages);
    }
    try out.print("release: {d} releases made, {d} failures\n", .{ made, report.failures });
    return report.finish();
}

const Context = struct {
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    options: Options,
    host: plan.System,
    fff_variable: ?[]const u8,
    version: []const u8,
};

const Report = struct {
    out: *Io.Writer,
    failures: u32 = 0,

    fn fail(report: *Report, comptime format: []const u8, args: anytype) Io.Writer.Error!void {
        report.failures += 1;
        try report.out.print("FAIL " ++ format ++ "\n", args);
    }

    fn finish(report: *Report) u8 {
        return if (report.failures == 0) 0 else 1;
    }
};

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

fn parse_args(args: []const []const u8, why: *[]const u8) error{Usage}!Options {
    var options: Options = .{};
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        const name = std.mem.cutPrefix(u8, arg, "--") orelse return usage(why, "unknown argument");
        if (std.meta.stringToEnum(Flag, name)) |flag| {
            switch (flag) {
                .dry => options.dry = true,
                .all => options.all = true,
                .debug => options.debug = true,
                .@"no-fff" => options.no_fff = true,
            }
            continue;
        }
        const value_name = std.meta.stringToEnum(Value, name) orelse
            return usage(why, "unknown argument");
        index += 1;
        if (index >= args.len) return usage(why, "an option needs a value");
        const value = args[index];
        switch (value_name) {
            .zig => options.zig = value,
            .out => options.out = value,
            .version => {
                _ = Version.parse_build(value) catch
                    return usage(why, "--version takes YEAR.wWEEK.dDAY.LN-CHANNEL");
                options.version = value;
            },
            .channel => options.channel = std.meta.stringToEnum(Version.Channel, value) orelse
                return usage(why, "--channel takes stable or nightly"),
            .fff => options.fff = value,
            .repo => {
                if (!repo_valid(value)) return usage(why, "--repo takes OWNER/REPO");
                options.repo = value;
            },
            .jobs => {
                _ = std.fmt.parseInt(u16, value, 10) catch
                    return usage(why, "--jobs takes a number");
                options.jobs = value;
            },
            .target => options.system = system_of(value) orelse
                return usage(why, "--target takes OS-ARCH: macos, linux or windows; " ++
                    "aarch64 or x86_64"),
            .@"macos-sign" => {
                if (value.len == 0) return usage(why, "--macos-sign takes a non-empty identity");
                options.macos_sign = value;
            },
            .@"macos-notarize-profile" => {
                if (value.len == 0) {
                    return usage(why, "--macos-notarize-profile takes a non-empty profile");
                }
                options.macos_notarize_profile = value;
            },
            .@"windows-sign-thumbprint" => {
                if (!sign.valid_thumbprint(value)) {
                    return usage(why, "--windows-sign-thumbprint takes a 40-hex SHA-1 thumbprint");
                }
                options.windows_sign_thumbprint = value;
            },
            .@"windows-timestamp-url" => {
                if (!sign.valid_timestamp_url(value)) {
                    return usage(why, "--windows-timestamp-url takes an http:// or https:// URL");
                }
                options.windows_timestamp_url = value;
            },
        }
    }
    if (options.fff != null and options.no_fff) {
        return usage(why, "--fff and --no-fff exclude each other");
    }
    if (options.channel != null and options.version != null) {
        return usage(why, "--channel and --version exclude each other");
    }
    if (options.all and options.system != null) {
        return usage(why, "--all makes every system: no --target");
    }
    if (options.all and (options.fff != null or options.no_fff)) {
        return usage(why, "--all makes both variants with the fff package of each system: " ++
            "no --fff or --no-fff");
    }
    if (options.macos_notarize_profile != null) {
        const identity = options.macos_sign orelse
            return usage(why, "--macos-notarize-profile requires --macos-sign");
        if (sign.macos_mode(identity) == .ad_hoc) {
            return usage(why, "--macos-notarize-profile requires a Developer ID, not ad-hoc '-'");
        }
    }
    return options;
}

fn usage(why: *[]const u8, text: []const u8) error{Usage} {
    why.* = text;
    return error.Usage;
}

fn repo_valid(repo: []const u8) bool {
    const owner, const name = std.mem.cutScalar(u8, repo, '/') orelse return false;
    for ([_][]const u8{ owner, name }) |part| {
        if (part.len == 0) return false;
        for (part) |byte| {
            const valid = std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '.' or
                byte == '_';
            if (!valid) return false;
        }
    }
    return true;
}

fn system_of(text: []const u8) ?plan.System {
    const os_name, const arch_name = std.mem.cutScalar(u8, text, '-') orelse return null;
    return .{
        .os = std.meta.stringToEnum(plan.Os, os_name) orelse return null,
        .arch = std.meta.stringToEnum(plan.Arch, arch_name) orelse return null,
    };
}

/// --version, else the tag v<version> of the channel at HEAD, else today's UTC date with the next
/// free build counter of the day and channel among the git tags; +dirty when the tree has changes.
/// Null after a failure.
fn release_version(
    arena: Allocator,
    io: Io,
    options: Options,
    report: *Report,
) (Allocator.Error || Io.Writer.Error)!?[]const u8 {
    if (options.version) |version| return version;
    const channel = options.channel orelse .nightly;
    const match = try arena.print("v*-{t}", .{channel});
    const head = git(arena, io, &.{ "describe", "--tags", "--exact-match", "--match", match });
    const tags = git(arena, io, &.{ "tag", "--list" }) orelse "";
    const now = Io.Clock.real.now(io).toSeconds();
    const version = Version.next_release(now, channel, head orelse "", tags) catch |err| {
        switch (err) {
            error.CounterOverflow => try report.fail(
                "the {t} builds of today are past z9: no build counter is free today",
                .{channel},
            ),
            error.BadDate, error.TooManyTags => try report.fail("the version: {t}", .{err}),
        }
        return null;
    };
    const status = git(arena, io, &.{ "status", "--porcelain" }) orelse "";
    const dirty: []const u8 = if (status.len > 0) "+dirty" else "";
    return try arena.print("{f}{s}", .{ version, dirty });
}

/// The stdout of a git command without its trailing white space, or null when it fails.
fn git(arena: Allocator, io: Io, args: []const []const u8) ?[]const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    argv.append(arena, "git") catch return null;
    argv.appendSlice(arena, args) catch return null;
    const result = std.process.run(arena, io, .{
        .argv = argv.items,
        .stdout_limit = .limited(OUTPUT_BYTES_MAX),
        .stderr_limit = .limited(OUTPUT_BYTES_MAX),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(GIT_SECONDS), .clock = .awake } },
    }) catch return null;
    switch (result.term) {
        .exited => |code| if (code != 0) return null,
        else => return null,
    }
    return std.mem.trimEnd(u8, result.stdout, " \t\r\n");
}

/// A file of the folder with the path it comes from (null: no source).
const Resolved = struct {
    dest: []const u8,
    path: ?[]const u8,
    kind: enum { built, fff, repo },
};

/// The releases of one system (one build): the plan of each, then, without --dry, the build and
/// the folders. Returns the count of releases made.
fn run_system(
    context: Context,
    releases: []const plan.Release,
    report: *Report,
    packages: *Packages,
) (Allocator.Error || Io.Writer.Error || Io.Cancelable)!u32 {
    std.debug.assert(releases.len > 0);
    const arena = context.arena;
    const options = context.options;
    const stage = try std.fs.path.join(arena, &.{ options.out, "stage" });
    const argv = try build_argv(context, releases[0], stage);
    if (!options.dry) {
        const failures = report.failures;
        try report.out.print("build     {s}\n", .{try std.mem.join(arena, " ", argv)});
        try report.out.flush();
        try build(context, argv, report);
        if (report.failures > failures) return 0;
    }
    const made = try package_system(context, releases, stage, argv, report, packages);
    if (!options.dry) {
        Io.Dir.cwd().deleteTree(context.io, stage) catch |err| switch (err) {
            error.Canceled => |rest| return rest,
            else => try report.fail("{s}: {t}", .{ stage, err }),
        };
    }
    return made;
}

/// Resolves, checks and packs each release variant of one system from `stage`.
fn package_system(
    context: Context,
    releases: []const plan.Release,
    stage: []const u8,
    argv: []const []const u8,
    report: *Report,
    packages: *Packages,
) (Allocator.Error || Io.Writer.Error || Io.Cancelable)!u32 {
    std.debug.assert(releases.len > 0);
    const arena = context.arena;
    const options = context.options;
    const system = releases[0].system;
    var made: u32 = 0;
    for (releases) |release| {
        std.debug.assert(release.system.os == system.os and release.system.arch == system.arch);
        const failures = report.failures;
        const name = try release.name(arena, context.version);
        const folder = try std.fs.path.join(arena, &.{ options.out, name });
        const archive = try arena.print("{s}.zip", .{folder});
        const sums = try std.fs.path.join(arena, &.{ options.out, SUMS_NAME });
        if (release.fff and !options.dry and options.all) {
            const library = try fff_path(context, release, stage);
            // A missing library fails the run: a release set without one of its archives is
            // not a release, and no archive is made without its library.
            if (!exists(context.io, library)) {
                try report.fail("{s}: no fff library for {t}-{t} at {s}", .{
                    name,
                    system.os,
                    system.arch,
                    library,
                });
                continue;
            }
        }
        const files = try resolve(context, release, stage, report, packages);
        try check_inputs(context, files, report, packages);
        try print_plan(context, release, name, argv, folder, archive, sums, files, report.out);
        if (options.dry or report.failures > failures) {
            if (!options.all) {
                try report.out.print("release: {d} files, {d} failures\n", .{
                    files.len + 1,
                    report.failures,
                });
            }
            continue;
        }
        make_folder(context, release, files, folder, archive, sums, report) catch |err| switch (err) {
            error.WriteFailed => |rest| return rest,
            error.Canceled => |rest| return rest,
            else => {
                try report.fail("{s}: {t}", .{ folder, err });
                continue;
            },
        };
        made += 1;
    }
    return made;
}

/// The nested build: the command line of the release plan.
fn build_argv(
    context: Context,
    release: plan.Release,
    stage: []const u8,
) Allocator.Error![]const []const u8 {
    const arena = context.arena;
    const options = context.options;
    const optimize: []const u8 = if (options.debug) "Debug" else "ReleaseFast";
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{
        options.zig,
        "build",
        try arena.print("-Doptimize={s}", .{optimize}),
        "-Dstrip",
        try arena.print("-Dversion={s}", .{context.version}),
        try arena.print("-Dbuild_id={s}", .{context.version}),
        "--prefix",
        stage,
    });
    try argv.append(arena, try arena.print("-Drelease_repo={s}", .{options.repo}));
    if (options.jobs) |jobs| try argv.append(arena, try arena.print("-j{s}", .{jobs}));
    // A host release takes the host target, except on Linux: a Linux release links glibc 2.29
    // (plan.GLIBC), not the glibc of the build machine.
    const host = release.system.os == context.host.os and
        release.system.arch == context.host.arch;
    if (!host or release.system.os == .linux) {
        try argv.append(arena, try arena.print("-Dtarget={s}", .{release.system.zig_target()}));
    }
    return argv.items;
}

fn build(
    context: Context,
    argv: []const []const u8,
    report: *Report,
) (Io.Writer.Error || Io.Cancelable)!void {
    const result = std.process.run(context.arena, context.io, .{
        .argv = argv,
        .stdout_limit = .limited(OUTPUT_BYTES_MAX),
        .stderr_limit = .limited(OUTPUT_BYTES_MAX),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(BUILD_SECONDS), .clock = .awake } },
    }) catch |err| switch (err) {
        error.Canceled => |rest| return rest,
        else => return report.fail("zig build: {t}", .{err}),
    };
    const ok = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (ok) return;
    const part = excerpt(result.stderr);
    if (part.omitted == 0) {
        try report.fail("zig build: {any}\n{s}{s}", .{ result.term, part.head, part.tail });
    } else {
        try report.fail("zig build: {any}\n{s}\n... {d} bytes left out ...\n{s}", .{
            result.term,
            part.head,
            part.omitted,
            part.tail,
        });
    }
}

/// The parts of a failed build's stderr that the report shows: a nested build prints its first
/// error far before its summary, so the head keeps the cause and the tail the summary.
const Excerpt = struct {
    /// From the line of the first `error:`, else from the start.
    head: []const u8,
    /// The count of stderr bytes that head and tail leave out.
    omitted: usize,
    tail: []const u8,
};

fn excerpt(stderr: []const u8) Excerpt {
    if (stderr.len <= STDERR_HEAD_BYTES + STDERR_TAIL_BYTES) {
        return .{ .head = stderr, .omitted = 0, .tail = "" };
    }
    const tail_start = stderr.len - STDERR_TAIL_BYTES;
    const first = std.mem.find(u8, stderr, "error:") orelse 0;
    const line_start = if (std.mem.findScalarLast(u8, stderr[0..first], '\n')) |newline|
        newline + 1
    else
        0;
    // A first error inside the tail shows in the tail.
    const head_start = @min(line_start, tail_start);
    const head_end = @min(head_start + STDERR_HEAD_BYTES, tail_start);
    const part: Excerpt = .{
        .head = stderr[head_start..head_end],
        .omitted = stderr.len - (head_end - head_start) - STDERR_TAIL_BYTES,
        .tail = stderr[tail_start..],
    };
    std.debug.assert(part.head.len + part.omitted + part.tail.len == stderr.len);
    return part;
}

/// The fff library of a release: --fff, else YMIR_FFF_LIB for a release of this machine, else
/// the library that the nested build installs from the system's npm package (build.zig
/// fff_library).
fn fff_path(context: Context, release: plan.Release, stage: []const u8) Allocator.Error![]const u8 {
    if (context.options.fff) |path| return path;
    const host = release.system.os == context.host.os and
        release.system.arch == context.host.arch;
    if (host) {
        if (context.fff_variable) |path| return path;
    }
    return std.fs.path.join(context.arena, &.{ stage, "bin", plan.fff_name(release.system.os) });
}

fn resolve(
    context: Context,
    release: plan.Release,
    stage: []const u8,
    report: *Report,
    packages: *Packages,
) (Allocator.Error || Io.Writer.Error || Io.Cancelable)![]Resolved {
    const arena = context.arena;
    const files = try plan.files(arena, release);
    var list: std.ArrayList(Resolved) = .empty;
    for (files) |file| {
        const resolved: Resolved = switch (file.source) {
            .built => .{
                .dest = file.dest,
                .path = try std.fs.path.join(arena, &.{ stage, "bin", file.dest }),
                .kind = .built,
            },
            .fff => .{
                .dest = file.dest,
                .path = try fff_path(context, release, stage),
                .kind = .fff,
            },
            .repo => |path| .{ .dest = file.dest, .path = path, .kind = .repo },
            .package => |package| switch (try packages.dir(package.package)) {
                .dir => |dir| .{
                    .dest = file.dest,
                    .path = try std.fs.path.join(arena, &.{ dir, package.file }),
                    .kind = .repo,
                },
                .missing => |why| {
                    try report.fail("{s}: {s}", .{ licence_name(file.dest), why });
                    continue;
                },
            },
        };
        try list.append(arena, resolved);
    }
    return list.items;
}

/// The licence name of a release file licenses/NAME-LICENSE[.EXT].
fn licence_name(dest: []const u8) []const u8 {
    const file = std.mem.cutPrefix(u8, dest, "licenses/") orelse return dest;
    const end = std.mem.find(u8, file, "-LICENSE") orelse return file;
    return file[0..end];
}

/// The inputs of this repository: each licence file, the notices, every dependency; without
/// --dry also the built files and the fff library.
fn check_inputs(
    context: Context,
    files: []const Resolved,
    report: *Report,
    packages: *Packages,
) (Allocator.Error || Io.Writer.Error || Io.Cancelable)!void {
    const io = context.io;
    for (plan.LICENSES) |licence| {
        const repo = licence.repo orelse continue;
        if (!exists(io, repo)) try report.fail("{s}: {s} is missing", .{ licence.name, repo });
    }
    try check_dependencies(report, packages);
    const notices = Io.Dir.cwd().readFileAlloc(
        io,
        "THIRD_PARTY.md",
        context.arena,
        .limited(NOTICES_BYTES_MAX),
    ) catch |err| switch (err) {
        error.Canceled => |rest| return rest,
        error.OutOfMemory => |rest| return rest,
        else => "",
    };
    for (plan.LICENSES) |licence| {
        if (std.mem.find(u8, notices, licence.name) == null) {
            try report.fail("THIRD_PARTY.md does not name {s}", .{licence.name});
        }
    }
    for (files) |file| {
        const path = file.path orelse continue;
        switch (file.kind) {
            .repo => if (!exists(io, path)) {
                try report.fail("{s}: {s} is missing", .{ file.dest, path });
            },
            .built => if (!context.options.dry and !exists(io, path)) {
                try report.fail("{s}: {s} is missing after the build", .{ file.dest, path });
            },
            .fff => if (!context.options.dry and !exists(io, path)) {
                try report.fail("{s}: no fff {s} library at {s} (pass -Drelease_fff=FILE, " ++
                    "set YMIR_FFF_LIB or pass -Drelease_no_fff)", .{
                    file.dest,
                    plan.FFF_VERSION,
                    path,
                });
            },
        }
    }
}

fn print_plan(
    context: Context,
    release: plan.Release,
    name: []const u8,
    argv: []const []const u8,
    folder: []const u8,
    archive: []const u8,
    sums: []const u8,
    files: []const Resolved,
    out: *Io.Writer,
) (Allocator.Error || Io.Writer.Error)!void {
    const options = context.options;
    const dry: []const u8 = if (options.dry) " (dry: nothing is built or written)" else "";
    try out.print("release {s}{s}\n", .{ name, dry });
    const tag = context.version[0 .. std.mem.findScalar(u8, context.version, '+') orelse
        context.version.len];
    try out.print("version   {s} (tag v{s})\n", .{ context.version, tag });
    if (options.debug) {
        try out.print("optimize  Debug (a check of the release, not a release)\n", .{});
    } else {
        try out.print("optimize  ReleaseFast\n", .{});
    }
    try out.print("build     {s}\n", .{try std.mem.join(context.arena, " ", argv)});
    try out.print("folder    {s}\n", .{folder});
    for (files) |file| {
        const suffix: []const u8 = switch (file.kind) {
            .built => " (built)",
            .fff => " (fff " ++ plan.FFF_VERSION ++ ")",
            .repo => "",
        };
        try out.print("file      {s:<" ++ std.fmt.comptimePrint("{d}", .{DEST_WIDTH}) ++
            "} from {s}{s}\n", .{ file.dest, file.path orelse "(none yet)", suffix });
    }
    try out.print("file      {s:<34} the sha256 of every file above\n", .{SUMS_NAME});
    try out.print("archive   {s} (the folder, packed)\n", .{archive});
    try out.print("sums      {s} (the archive's sha256; the lines of other archives stay)\n", .{
        sums,
    });
    switch (options.signing_for(release.system.os)) {
        .none => {},
        .macos => |cfg| {
            try out.print("sign      macOS codesign ({t}: {s})\n", .{
                sign.macos_mode(cfg.identity),
                cfg.identity,
            });
            if (cfg.notarize_profile) |profile| {
                try out.print("notarize  xcrun notarytool profile {s}\n", .{profile});
            }
        },
        .windows => |cfg| {
            try out.print("sign      Windows signtool SHA-1 {s} ({s})\n", .{
                cfg.thumbprint,
                cfg.timestamp_url,
            });
        },
    }
    if (release.system.os == .linux) {
        try out.print("note      SQLite is built in from its public-domain amalgamation; " ++
            "it has no licence file\n", .{});
    }
}

/// Copies the files into a new folder, signs them when configured, sums them, packs the folder
/// and puts the archive's line in the shared sums file.
fn make_folder(
    context: Context,
    release: plan.Release,
    files: []const Resolved,
    folder: []const u8,
    archive: []const u8,
    sums: []const u8,
    report: *Report,
) !void {
    const io = context.io;
    const arena = context.arena;
    const cwd = Io.Dir.cwd();
    try cwd.deleteTree(io, folder);
    try cwd.createDirPath(io, try std.fs.path.join(arena, &.{ folder, "licenses" }));
    for (files) |file| {
        const dest = try std.fs.path.join(arena, &.{ folder, file.dest });
        try cwd.copyFile(file.path.?, cwd, dest, io, .{ .make_path = true, .replace = true });
    }
    const signing = context.options.signing_for(release.system.os);
    try sign_release_folder(context, signing, files, folder, report);
    const line = try pack(context.gpa, arena, io, folder, archive, sums);
    if (signing == .macos) {
        if (signing.macos.notarize_profile) |profile| {
            const argv = try sign.macos_notarize_argv(arena, archive, profile);
            try run_signing_cmd(context, argv, report);
        }
    }
    try report.out.print("release: {d} files in {s}\n", .{ files.len + 1, folder });
    try report.out.print("release: {s} and its sha256 in {s} ({s})\n", .{
        archive,
        sums,
        line[0..64],
    });
    switch (signing) {
        .none => try report.out.print("note      the binaries are unsigned (docs/install.md)\n", .{}),
        .macos => |cfg| try report.out.print("note      signed with macOS identity {s}\n", .{
            cfg.identity,
        }),
        .windows => |cfg| try report.out.print(
            "note      signed with Windows certificate {s}\n",
            .{cfg.thumbprint},
        ),
    }
}

fn sign_release_folder(
    context: Context,
    signing: sign.Signing,
    files: []const Resolved,
    folder: []const u8,
    report: *Report,
) !void {
    const arena = context.arena;
    switch (signing) {
        .none => return,
        .macos => |cfg| {
            // Sign dynamic libraries first, then executables (macOS inside-out order).
            for (files) |file| {
                const target = sign.macos_target_for_dest(file.dest) orelse continue;
                if (target != .library) continue;
                const dest = try std.fs.path.join(arena, &.{ folder, file.dest });
                const argv = try sign.macos_codesign_argv(arena, cfg.identity, target, dest);
                try run_signing_cmd(context, argv, report);
            }
            for (files) |file| {
                const target = sign.macos_target_for_dest(file.dest) orelse continue;
                if (target == .library) continue;
                const dest = try std.fs.path.join(arena, &.{ folder, file.dest });
                const argv = try sign.macos_codesign_argv(arena, cfg.identity, target, dest);
                try run_signing_cmd(context, argv, report);
            }
        },
        .windows => |cfg| {
            for (files) |file| {
                if (!sign.is_windows_signable(file.dest)) continue;
                const dest = try std.fs.path.join(arena, &.{ folder, file.dest });
                const argv = try sign.windows_signtool_argv(arena, cfg, dest);
                try run_signing_cmd(context, argv, report);
            }
        },
    }
}

fn run_signing_cmd(
    context: Context,
    argv: []const []const u8,
    report: *Report,
) !void {
    const result = try std.process.run(context.gpa, context.io, .{
        .argv = argv,
        .stdout_limit = .limited(OUTPUT_BYTES_MAX),
        .stderr_limit = .limited(OUTPUT_BYTES_MAX),
    });
    defer context.gpa.free(result.stdout);
    defer context.gpa.free(result.stderr);
    const ok = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!ok) {
        if (result.stderr.len > 0) {
            try report.out.print("{s}\n", .{result.stderr});
        }
        return error.SigningFailed;
    }
}
/// Writes FOLDER/SHA256SUMS with the sha256 of every other file of the folder, packs the folder
/// into ARCHIVE, then puts the archive's line in SUMS; returns that line.
fn pack(
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    folder_path: []const u8,
    archive_path: []const u8,
    sums_path: []const u8,
) ![]const u8 {
    const cwd = Io.Dir.cwd();
    var folder = try cwd.openDir(io, folder_path, .{ .iterate = true });
    defer folder.close(io);
    const files = try zip_pack.list_files(arena, io, folder);
    std.mem.sort([]const u8, files, {}, less);
    var sums: Io.Writer.Allocating = .init(arena);
    for (files) |name| {
        if (std.mem.eql(u8, name, SUMS_NAME)) continue;
        const data = try folder.readFileAlloc(io, name, gpa, .limited(zip_pack.ENTRY_BYTES_MAX));
        defer gpa.free(data);
        try sums.writer.print("{s}  {s}\n", .{ &sha256_hex(data), name });
    }
    try folder.writeFile(io, .{ .sub_path = SUMS_NAME, .data = sums.written() });

    try zip_pack.pack_folder(gpa, io, folder_path, archive_path);
    const archive = try cwd.readFileAlloc(io, archive_path, gpa, .limited(std.math.maxInt(u32)));
    const archive_line = try arena.print("{s}  {s}", .{
        &sha256_hex(archive),
        std.fs.path.basename(archive_path),
    });
    gpa.free(archive);

    const old = cwd.readFileAlloc(io, sums_path, arena, .limited(SUMS_BYTES_MAX)) catch |err|
        switch (err) {
            error.FileNotFound => "",
            else => |rest| return rest,
        };
    const text = try merge_sums(arena, old, archive_line);
    try cwd.writeFile(io, .{ .sub_path = sums_path, .data = text });
    return archive_line;
}

/// The sums file with `line` in it: the line of the same file name goes, the lines of the other
/// archives stay, in name order.
fn merge_sums(
    arena: Allocator,
    old: []const u8,
    line: []const u8,
) error{ OutOfMemory, TooManyLines }![]const u8 {
    std.debug.assert(line.len > NAME_START);
    var lines: std.ArrayList([]const u8) = .empty;
    try lines.append(arena, line);
    var old_lines = std.mem.tokenizeScalar(u8, old, '\n');
    while (old_lines.next()) |old_line| {
        if (old_line.len <= NAME_START) continue;
        if (std.mem.eql(u8, old_line[NAME_START..], line[NAME_START..])) continue;
        if (lines.items.len >= LINES_MAX) return error.TooManyLines;
        try lines.append(arena, old_line);
    }
    std.mem.sort([]const u8, lines.items, {}, less_by_name);
    var out: Io.Writer.Allocating = .init(arena);
    for (lines.items) |item| {
        out.writer.print("{s}\n", .{item}) catch return error.OutOfMemory;
    }
    return out.written();
}

fn sha256_hex(data: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn less_by_name(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a[NAME_START..], b[NAME_START..]) == .lt;
}

fn exists(io: Io, path: []const u8) bool {
    Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

fn is_dir(io: Io, path: []const u8) bool {
    var dir = Io.Dir.cwd().openDir(io, path, .{}) catch return false;
    dir.close(io);
    return true;
}

/// The build.zig.zon files of this repository and its packages, read once each.
const Packages = struct {
    arena: Allocator,
    io: Io,
    zons: std.StringHashMapUnmanaged(Found) = .empty,

    const Found = union(enum) {
        dependencies: []const plan.ZonDependency,
        missing: []const u8,
    };

    const Dir = union(enum) {
        dir: []const u8,
        missing: []const u8,
    };

    fn dependencies(packages: *Packages, zon: []const u8) (Allocator.Error || Io.Cancelable)!Found {
        if (packages.zons.get(zon)) |found| return found;
        const arena = packages.arena;
        const found: Found = found: {
            const text = Io.Dir.cwd().readFileAllocOptions(
                packages.io,
                zon,
                arena,
                .limited(ZON_BYTES_MAX),
                .of(u8),
                0,
            ) catch |err| switch (err) {
                error.Canceled => |rest| return rest,
                error.OutOfMemory => |rest| return rest,
                else => break :found .{ .missing = try arena.print("{s}: {t}", .{ zon, err }) },
            };
            const list = plan.zon_dependencies(arena, text) catch |err| switch (err) {
                error.OutOfMemory => |rest| return rest,
                else => break :found .{ .missing = try arena.print("{s}: {t}", .{ zon, err }) },
            };
            break :found .{ .dependencies = list };
        };
        try packages.zons.put(arena, try arena.dupe(u8, zon), found);
        return found;
    }

    /// The package folder of a dependency ("ghostty/uucode"): zig-pkg/HASH, with the hash from
    /// the build.zig.zon, or the folder of a `.path` dependency inside its package.
    fn dir(packages: *Packages, dependency: []const u8) (Allocator.Error || Io.Cancelable)!Dir {
        const arena = packages.arena;
        var zon: []const u8 = "build.zig.zon";
        var folder: []const u8 = ".";
        var names = std.mem.tokenizeScalar(u8, dependency, '/');
        var depth: u32 = 0;
        while (names.next()) |name| {
            depth += 1;
            if (depth > plan.DEPTH_MAX) {
                const why = try arena.print("deeper than {d} packages", .{plan.DEPTH_MAX});
                return .{ .missing = why };
            }
            const list = switch (try packages.dependencies(zon)) {
                .dependencies => |list| list,
                .missing => |why| return .{ .missing = why },
            };
            const entry = find(list, name) orelse
                return .{ .missing = try arena.print("{s} has no dependency {s}", .{ zon, name }) };
            if (entry.hash) |hash| {
                folder = try std.fs.path.join(arena, &.{ "zig-pkg", hash });
            } else if (entry.path) |path| {
                const relative = std.mem.cutPrefix(u8, path, "./") orelse path;
                folder = if (std.mem.eql(u8, folder, "."))
                    relative
                else
                    try std.fs.path.join(arena, &.{ folder, relative });
            } else {
                return .{ .missing = try arena.print(
                    "{s}: the dependency {s} has no hash and no path",
                    .{ zon, name },
                ) };
            }
            if (!is_dir(packages.io, folder)) {
                return .{ .missing = try arena.print(
                    "{s} is missing (run zig build --fetch)",
                    .{folder},
                ) };
            }
            zon = try std.fs.path.join(arena, &.{ folder, "build.zig.zon" });
        }
        return .{ .dir = folder };
    }
};

fn find(list: []const plan.ZonDependency, name: []const u8) ?plan.ZonDependency {
    for (list) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry;
    }
    return null;
}

/// Every dependency of build.zig.zon, and of each linked package, is in plan.LICENSES or
/// plan.NOT_LINKED. A linked package whose folder is missing (a lazy package not fetched) is
/// noted, not walked.
fn check_dependencies(
    report: *Report,
    packages: *Packages,
) (Allocator.Error || Io.Writer.Error || Io.Cancelable)!void {
    const arena = packages.arena;
    const Item = struct { prefix: []const u8, zon: []const u8, depth: u32 };
    var queue: std.ArrayList(Item) = .empty;
    try queue.append(arena, .{ .prefix = "", .zon = "build.zig.zon", .depth = 1 });
    var head: usize = 0;
    var count: u32 = 0;
    while (head < queue.items.len) : (head += 1) {
        const item = queue.items[head];
        const list = switch (try packages.dependencies(item.zon)) {
            .dependencies => |list| list,
            .missing => |why| return report.fail("{s}", .{why}),
        };
        for (list) |entry| {
            count += 1;
            if (count > plan.DEPENDENCIES_MAX) {
                return report.fail("more than {d} dependencies", .{plan.DEPENDENCIES_MAX});
            }
            const dependency = try arena.print("{s}{s}", .{ item.prefix, entry.name });
            switch (plan.dependency_kind(dependency)) {
                .not_linked => {},
                .unknown => try report.fail("{s}: {s} names it, but LICENSES has no entry for " ++
                    "it and NOT_LINKED no reason", .{ dependency, item.zon }),
                .linked => {
                    if (item.depth >= plan.DEPTH_MAX) {
                        try report.fail("{s}: deeper than {d} packages", .{
                            dependency,
                            plan.DEPTH_MAX,
                        });
                        continue;
                    }
                    switch (try packages.dir(dependency)) {
                        .missing => try report.out.print("note      {s} is not fetched: its " ++
                            "dependencies are not checked\n", .{dependency}),
                        .dir => |dir| {
                            const zon = try std.fs.path.join(arena, &.{ dir, "build.zig.zon" });
                            if (exists(packages.io, zon)) {
                                try queue.append(arena, .{
                                    .prefix = try arena.print("{s}/", .{dependency}),
                                    .zon = zon,
                                    .depth = item.depth + 1,
                                });
                            }
                        },
                    }
                },
            }
        }
    }
}

const testing = std.testing;

test {
    _ = plan;
}

// no reference test: build tool moved from tools/release.lua; proof:
// .ymir/local/runs/yw_c98b5339d2124914/out-sums-lua-fff.txt and out-sums-zig.txt
test "release: the archive's line replaces its old line, the other lines stay in name order" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const hash_a: [64]u8 = @splat('a');
    const hash_b: [64]u8 = @splat('b');
    const hash_c: [64]u8 = @splat('c');
    const a_old = &hash_a ++ "  ymir-V-macos-aarch64.zip";
    const b = &hash_b ++ "  ymir-V-linux-x86_64.zip";
    const c_new = &hash_c ++ "  ymir-V-macos-aarch64.zip";
    const old = a_old ++ "\n" ++ b ++ "\n" ++ "short\n";
    try testing.expectEqualStrings(
        b ++ "\n" ++ c_new ++ "\n",
        try merge_sums(arena, old, c_new),
    );
    try testing.expectEqualStrings(c_new ++ "\n", try merge_sums(arena, "", c_new));
}

// no reference test: `git grep -n -E 'stderr|error:' a0301b53d -- tools/release` finds only
// otool lines of macos.sh; the reference prints no excerpt of a nested build.
test "release: a failed build's excerpt keeps the first error line and the tail" {
    const noise: [6000]u8 = @splat('n');
    const first = "server/src/a.zig:1:1: error: the first error\n";
    const padding: [10000]u8 = @splat('m');
    const end = "build summary: 1/9 steps failed\n";
    const stderr = &noise ++ "\n" ++ first ++ &padding ++ end;
    const part = excerpt(stderr);
    try testing.expect(std.mem.startsWith(u8, part.head, first));
    try testing.expectEqual(STDERR_HEAD_BYTES, part.head.len);
    try testing.expect(std.mem.endsWith(u8, part.tail, end));
    try testing.expectEqual(STDERR_TAIL_BYTES, part.tail.len);
    try testing.expectEqual(stderr.len - part.head.len - part.tail.len, part.omitted);

    const short = "a.zig:1:1: error: short\n";
    const whole = excerpt(short);
    try testing.expectEqualStrings(short, whole.head);
    try testing.expectEqual(0, whole.omitted);
    try testing.expectEqualStrings("", whole.tail);

    const plain = excerpt(&padding ++ end);
    try testing.expectEqualStrings(padding[0..STDERR_HEAD_BYTES], plain.head);
    try testing.expect(std.mem.endsWith(u8, plain.tail, end));
}

// no reference test: build tool moved from tools/release.lua; proof:
// .ymir/local/runs/yw_c98b5339d2124914/dry-lua.txt and dry-zig.txt
test "release: the arguments, and the pairs that exclude each other" {
    var why: []const u8 = "";
    const options = try parse_args(&.{ "--dry", "--target", "linux-aarch64", "--jobs", "2" }, &why);
    try testing.expect(options.dry);
    try testing.expectEqual(plan.Os.linux, options.system.?.os);
    try testing.expectEqualStrings("2", options.jobs.?);
    try testing.expectError(error.Usage, parse_args(&.{ "--fff", "x", "--no-fff" }, &why));
    try testing.expectEqualStrings("--fff and --no-fff exclude each other", why);
    try testing.expectError(error.Usage, parse_args(&.{
        "--channel", "stable", "--version", "2026.w49.d3.a1-stable",
    }, &why));
    try testing.expectEqualStrings("--channel and --version exclude each other", why);
    try testing.expectError(error.Usage, parse_args(&.{ "--target", "freebsd-x86_64" }, &why));
    try testing.expectError(error.Usage, parse_args(&.{ "--repo", "no-slash" }, &why));
    try testing.expectError(error.Usage, parse_args(&.{ "--all", "--no-fff" }, &why));
    try testing.expectError(error.Usage, parse_args(&.{"--version"}, &why));
    try testing.expectEqualStrings("an option needs a value", why);
    try testing.expectError(error.Usage, parse_args(&.{
        "--macos-notarize-profile", "prof",
    }, &why));
    try testing.expectError(error.Usage, parse_args(&.{
        "--macos-sign", "-", "--macos-notarize-profile", "prof",
    }, &why));
    try testing.expectError(error.Usage, parse_args(&.{
        "--windows-sign-thumbprint", "not-hex",
    }, &why));
    const signed_opts = try parse_args(&.{
        "--macos-sign",
        "Developer ID Application: Example",
        "--macos-notarize-profile",
        "ymir-notary",
        "--windows-sign-thumbprint",
        "0123456789abcdef0123456789abcdef01234567",
    }, &why);
    try testing.expect(signed_opts.signing_for(.macos) == .macos);
    try testing.expect(signed_opts.signing_for(.windows) == .windows);
    try testing.expect(signed_opts.signing_for(.linux) == .none);
    try testing.expectEqualStrings(
        "tree-sitter-lua",
        licence_name("licenses/tree-sitter-lua-LICENSE.md"),
    );
}

test {
    _ = sign;
}

// no reference test: release packaging is not in the reference app
// (git grep -n "SHA256SUMS" a0301b53d -- src)
test "release: release_all fails when a system's fff library is missing" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const out_dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const stage = try std.fs.path.join(arena, &.{ out_dir, "stage" });
    try tmp.dir.createDirPath(io, "stage/bin");
    // A host YMIR_FFF_LIB must not satisfy a cross target's missing library.
    const host_fff = try std.fs.path.join(arena, &.{ out_dir, "host-fff.dylib" });
    try tmp.dir.writeFile(io, .{ .sub_path = "host-fff.dylib", .data = "dummy" });

    var out: Io.Writer.Allocating = .init(arena);
    var report: Report = .{ .out = &out.writer };
    var packages: Packages = .{ .arena = arena, .io = io };
    const context: Context = .{
        .gpa = testing.allocator,
        .arena = arena,
        .io = io,
        .options = .{ .all = true, .dry = false, .out = out_dir },
        .host = .{ .os = .macos, .arch = .aarch64 },
        .fff_variable = host_fff,
        .version = "2026.w49.d4.a1-nightly",
    };
    const release: plan.Release = .{
        .system = .{ .os = .linux, .arch = .x86_64 },
        .fff = true,
    };
    const releases = [_]plan.Release{release};
    const made = try package_system(context, &releases, stage, &.{"zig"}, &report, &packages);

    try testing.expectEqual(@as(u32, 0), made);
    try testing.expectEqual(@as(u32, 1), report.failures);
    try testing.expectEqual(@as(u8, 1), report.finish());
    const expected_lib = try std.fs.path.join(arena, &.{ stage, "bin", "libfff_c.so" });
    const expected_line = try arena.print(
        "FAIL ymir-{s}-linux-x86_64: no fff library for linux-x86_64 at {s}\n",
        .{ context.version, expected_lib },
    );
    try testing.expectEqualStrings(expected_line, out.written());
    const archive = try std.fs.path.join(arena, &.{
        out_dir,
        "ymir-2026.w49.d4.a1-nightly-linux-x86_64.zip",
    });
    try testing.expect(!exists(io, archive));
}

// no reference test: release packaging is not in the reference app
// (git grep -n "SHA256SUMS" a0301b53d -- src)
test "release: build_argv strips the release binaries on every target" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const context: Context = .{
        .gpa = testing.allocator,
        .arena = arena,
        .io = testing.io,
        .options = .{ .out = "out" },
        .host = .{ .os = .macos, .arch = .aarch64 },
        .fff_variable = null,
        .version = "2026.w49.d4.a1-nightly",
    };
    for (plan.SYSTEMS) |system| {
        const release: plan.Release = .{
            .system = system,
            .fff = true,
        };
        const argv = try build_argv(context, release, "out/stage");
        var has_strip = false;
        for (argv) |arg| {
            if (std.mem.eql(u8, arg, "-Dstrip")) has_strip = true;
        }
        try testing.expect(has_strip);
    }
}
