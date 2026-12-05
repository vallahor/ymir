//! On-demand quota metadata from the official Antigravity CLI.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const descriptor = @import("descriptor.zig");
const products = @import("products.zig");
const Snapshot = @import("../providers/UsageSnapshot.zig");
const public = @import("../providers/public_usage.zig");
const settings_files = @import("../settings/files.zig");
const settings_layers = @import("../settings/layers.zig");

pub const USAGE =
    "usage: ymir-server antigravity usage   (the Antigravity 5-hour and weekly quota)\n";

const OUTPUT_BYTES_MAX = 64 * 1024;
const TIMEOUT_MS = 10_000;

/// Closed set of `ymir-server antigravity <subcommand>` verbs.
pub const Subcommand = enum {
    usage,
};

pub fn valid_args(args: []const []const u8) bool {
    return args.len == 1 and std.meta.stringToEnum(Subcommand, args[0]) != null;
}

const Group = enum { @"Gemini Models", @"Claude and GPT models" };
const Window = enum { weekly, @"5h" };
const Bucket = struct { window: Window, remaining_fraction: f64, reset_time: []const u8 };
const Groups = struct { name: Group, buckets: [2]Bucket };
const Envelope = struct { command: struct { data: struct { groups: [2]Groups } } };

pub const Limits = struct {
    rows: [4]Snapshot.WireRow,
    reset_text: [4][]const u8,
};

pub fn limits(
    arena: Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    timeout_ms: u32,
) error{Unavailable}!Limits {
    const path = read_path_override(arena, io, env) catch return error.Unavailable;
    const exe = (descriptor.find_executable(arena, io, &products.ANTIGRAVITY, env, path) catch
        return error.Unavailable) orelse return error.Unavailable;
    const args = [_][]const u8{ "usage", "--output-format", "json" };
    const stdout = try run_cli(arena, io, exe, env, &args, timeout_ms);
    const response = std.json.parseFromSliceLeaky(Envelope, arena, stdout, .{
        .ignore_unknown_fields = true,
    }) catch return error.Unavailable;
    var quota: Limits = undefined;
    var seen: [4]bool = @splat(false);
    for (response.command.data.groups) |group| {
        for (group.buckets) |bucket| {
            const index = @as(usize, @backingInt(group.name)) * 2 + @backingInt(bucket.window);
            if (seen[index]) return error.Unavailable;
            seen[index] = true;
            const fraction = bucket.remaining_fraction;
            if (!(fraction >= 0 and fraction <= 1)) return error.Unavailable;
            const reset = public.iso_ms(bucket.reset_time) orelse return error.Unavailable;
            quota.rows[index] = .{
                .kind = .quota,
                .label = arena.print("{t} {t}", .{ group.name, bucket.window }) catch
                    return error.Unavailable,
                .used_fraction = if (reset == 0) 0 else 1 - fraction,
                .resets_at_ms = if (reset == 0) null else reset,
                .period_ms = switch (bucket.window) {
                    .weekly => 7 * std.time.ms_per_day,
                    .@"5h" => 5 * std.time.ms_per_hour,
                },
            };
            quota.reset_text[index] = bucket.reset_time;
        }
    }
    return quota;
}

/// `agy models`: one `<id>\t<name>` line per model and effort (agy 1.5.24); the caller parses.
pub fn list_models(
    arena: Allocator,
    io: std.Io,
    exe: []const u8,
    env: *const std.process.Environ.Map,
    timeout_ms: u32,
) error{Unavailable}![]const u8 {
    return run_cli(arena, io, exe, env, &.{"models"}, timeout_ms);
}

/// Runs one read-only `agy` subcommand with a bounded time and output, and only the variables
/// that locate the user's own agy install and sign-in.
fn run_cli(
    arena: Allocator,
    io: std.Io,
    exe: []const u8,
    env: *const std.process.Environ.Map,
    args: []const []const u8,
    timeout_ms: u32,
) error{Unavailable}![]const u8 {
    var child_env: std.process.Environ.Map = .init(arena);
    const names = [_][]const u8{
        "HOME", "PATH", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME",
    };
    for (names) |name| {
        if (env.get(name)) |value| child_env.put(name, value) catch return error.Unavailable;
    }
    const argv = arena.alloc([]const u8, args.len + 1) catch return error.Unavailable;
    argv[0] = exe;
    @memcpy(argv[1..], args);
    const timeout: std.Io.Timeout = .{
        .duration = .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake },
    };
    const result = std.process.run(arena, io, .{
        .argv = argv,
        .environ_map = &child_env,
        .stdout_limit = .limited(OUTPUT_BYTES_MAX),
        .stderr_limit = .limited(OUTPUT_BYTES_MAX),
        .timeout = timeout.toDeadline(io),
    }) catch return error.Unavailable;
    if (!result.term.success()) return error.Unavailable;
    return result.stdout;
}

/// Reads an optional `backends.antigravity.path` override from the user's global settings file.
fn read_path_override(
    arena: Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
) Allocator.Error!?[]const u8 {
    const state_dir = env.get("YMIR_STATE_DIR") orelse blk: {
        const home = env.get("HOME") orelse return null;
        if (home.len == 0) return null;
        break :blk try std.fs.path.join(arena, &.{ home, ".ymir" });
    };
    if (state_dir.len == 0) return null;
    const settings_path = try std.fs.path.join(arena, &.{ state_dir, "settings.json" });
    const read = settings_files.read_layer(arena, io, .cwd(), settings_path) catch return null;
    var stack = settings_layers.empty_stack();
    stack.set(.global, read.values);
    const cfg = try settings_layers.backend_config(arena, &stack, .antigravity);
    return cfg.path;
}

/// Runs `ymir-server antigravity usage` against the installed `agy` binary.
pub fn run(
    init: std.process.Init,
    args: []const []const u8,
    out: *std.Io.Writer,
    err_out: *std.Io.Writer,
) !u8 {
    if (!valid_args(args)) {
        try err_out.writeAll(USAGE);
        return 2;
    }

    const quota = limits(init.arena.allocator(), init.io, init.environ_map, TIMEOUT_MS) catch {
        try err_out.writeAll(
            "Antigravity usage unavailable; check agy installation and sign-in.\n",
        );
        return 1;
    };
    for (quota.rows, quota.reset_text) |row, reset| {
        const percent: u8 = @intFromFloat(@round((1 - row.used_fraction.?) * 100));
        try out.print("{s}: {d}% remaining", .{ row.label, percent });
        if (row.resets_at_ms != null) try out.print(" (reset {s})", .{reset});
        try out.writeByte('\n');
    }
    return 0;
}

const testing = std.testing;

test "backend_usage: read the four limits through the official CLI" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, ".local/bin");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".local/bin/agy",
        .data = @embedFile("testdata/antigravity/usage.fixture"),
        .flags = .{ .permissions = .fromMode(0o755) },
    });
    var env: std.process.Environ.Map = .init(arena);
    const home = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try env.put("HOME", home);
    try env.put("PATH", "/usr/bin:/bin");
    var buf: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    var err: std.Io.Writer.Allocating = .init(arena);
    const result = try run(.{
        .minimal = undefined,
        .io = io,
        .arena = &memory,
        .gpa = testing.allocator,
        .environ_map = &env,
        .preopens = .empty,
    }, &.{"usage"}, &out, &err.writer);
    try testing.expectEqual(0, result);
    try testing.expectEqualStrings(
        "Gemini Models weekly: 83% remaining (reset 2026-12-08T06:03:49Z)\n" ++
            "Gemini Models 5h: 12% remaining (reset 2026-12-04T18:06:18Z)\n" ++
            "Claude and GPT models weekly: 100% remaining\n" ++
            "Claude and GPT models 5h: 100% remaining\n",
        out.buffered(),
    );
}

// no reference test: grep for "agy_usage" in a0301b53d found Odin src/runner/agy_usage.odin
// with no unit test.
test "backend_usage: argument validation" {
    try testing.expect(valid_args(&.{"usage"}));
    try testing.expect(!valid_args(&.{}));
    try testing.expect(!valid_args(&.{"status"}));
    try testing.expect(!valid_args(&.{ "usage", "--extra" }));
}
