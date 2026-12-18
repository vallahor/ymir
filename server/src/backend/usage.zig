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
const GROUPS_MAX = Snapshot.ROWS_MAX;
const BUCKETS_MAX = Snapshot.ROWS_MAX;
const LABEL_BYTES_MAX = 48;

/// Closed set of `ymir-server antigravity <subcommand>` verbs.
pub const Subcommand = enum {
    usage,
};

pub fn valid_args(args: []const []const u8) bool {
    return args.len == 1 and std.meta.stringToEnum(Subcommand, args[0]) != null;
}

const Status = enum { SUCCESS };
const Window = enum { weekly, @"5h" };
const RawBucket = struct {
    window: []const u8,
    remaining_fraction: f64,
    reset_time: ?[]const u8 = null,
};
const RawGroup = struct {
    name: []const u8,
    buckets: []const RawBucket,
};
const Envelope = struct {
    status: ?[]const u8 = null,
    command: struct {
        data: struct {
            groups: []const RawGroup,
        },
    },
};

pub const ParseError = error{
    OutOfMemory,
    InvalidJson,
    InvalidStatus,
    EmptyGroups,
    InvalidGroup,
    InvalidWindow,
    InvalidFraction,
    InvalidResetTime,
    DuplicateBucket,
    TooManyRows,
};

pub const FetchError = error{
    OutOfMemory,
    SettingsUnreadable,
    ExecutableNotFound,
    NotSignedIn,
    TimedOut,
    CliFailed,
    InvalidResponse,
};

/// Closed error set returned by `limits` for `UsageCache` propagation.
pub const LimitsError = error{
    Unavailable,
    ExecutableNotFound,
    NotSignedIn,
    TimedOut,
    CliFailed,
    InvalidResponse,
};

const CliError = error{
    OutOfMemory,
    NotSignedIn,
    TimedOut,
    CliFailed,
};

pub const Limits = struct {
    rows: []const Snapshot.WireRow,
    reset_text: []const ?[]const u8,
};

pub fn parse_limits(arena: Allocator, stdout: []const u8) ParseError!Limits {
    const response = std.json.parseFromSliceLeaky(Envelope, arena, stdout, .{
        .ignore_unknown_fields = true,
    }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidJson,
    };
    if (response.status) |status| {
        if (std.meta.stringToEnum(Status, status) == null) return error.InvalidStatus;
    }
    const groups = response.command.data.groups;
    if (groups.len == 0) return error.EmptyGroups;
    if (groups.len > GROUPS_MAX) return error.TooManyRows;

    var rows: [Snapshot.ROWS_MAX]Snapshot.WireRow = undefined;
    var reset_text: [Snapshot.ROWS_MAX]?[]const u8 = undefined;
    var count: usize = 0;

    for (groups) |group| {
        if (!valid_label_text(group.name)) return error.InvalidGroup;
        if (group.buckets.len > BUCKETS_MAX) return error.TooManyRows;
        for (group.buckets) |bucket| {
            if (count >= Snapshot.ROWS_MAX) return error.TooManyRows;
            const window = std.meta.stringToEnum(Window, bucket.window) orelse
                return error.InvalidWindow;
            const fraction = bucket.remaining_fraction;
            if (!(fraction >= 0 and fraction <= 1)) return error.InvalidFraction;

            var resets_at_ms: ?i64 = null;
            var reset_raw: ?[]const u8 = null;
            var used_fraction: f64 = 1 - fraction;
            if (bucket.reset_time) |rt| {
                if (rt.len > 0) {
                    const reset = public.iso_ms(rt) orelse return error.InvalidResetTime;
                    if (reset == 0) {
                        // agy 1.5.24 used Unix epoch 0 for an unused bucket.
                        used_fraction = 0;
                    } else {
                        resets_at_ms = reset;
                        reset_raw = rt;
                    }
                }
            }

            const label = try arena.print("{s} {t}", .{ group.name, window });
            if (label.len > LABEL_BYTES_MAX) return error.InvalidGroup;
            for (rows[0..count]) |previous| {
                if (std.mem.eql(u8, previous.label, label)) return error.DuplicateBucket;
            }
            rows[count] = .{
                .kind = .quota,
                .label = label,
                .used_fraction = used_fraction,
                .resets_at_ms = resets_at_ms,
                .period_ms = switch (window) {
                    .weekly => 7 * std.time.ms_per_day,
                    .@"5h" => 5 * std.time.ms_per_hour,
                },
            };
            reset_text[count] = reset_raw;
            count += 1;
        }
    }
    if (count == 0) return error.EmptyGroups;
    return .{
        .rows = try arena.dupe(Snapshot.WireRow, rows[0..count]),
        .reset_text = try arena.dupe(?[]const u8, reset_text[0..count]),
    };
}

fn valid_label_text(text: []const u8) bool {
    if (text.len == 0 or text.len > LABEL_BYTES_MAX) return false;
    if (!std.unicode.utf8ValidateSlice(text)) return false;
    for (text) |byte| {
        if (byte < 0x20 or byte == 0x7f) return false;
    }
    return true;
}

/// Environment variables forwarded to read-only `agy` invocations. Excludes API keys and
/// agent secrets while preserving user identity, temp directories, TLS trust, proxy, locale,
/// and platform settings required for CLI auth, sockets, and HTTPS.
const CLI_ENV_ALLOWLIST = [_][]const u8{
    "HOME",
    "USER",
    "LOGNAME",
    "PATH",
    "TMPDIR",
    "TEMP",
    "TMP",
    "LANG",
    "LC_ALL",
    "LC_CTYPE",
    "XDG_CONFIG_HOME",
    "XDG_DATA_HOME",
    "XDG_CACHE_HOME",
    "XDG_STATE_HOME",
    "MISE_CONFIG_DIR",
    "MISE_DATA_DIR",
    "MISE_CACHE_DIR",
    "MISE_STATE_DIR",
    "MISE_SHIMS_DIR",
    "VOLTA_HOME",
    "AQUA_ROOT_DIR",
    "ASDF_DATA_DIR",
    "ASDF_DIR",
    "XDG_RUNTIME_DIR",
    "DBUS_SESSION_BUS_ADDRESS",
    "SSL_CERT_FILE",
    "SSL_CERT_DIR",
    "CURL_CA_BUNDLE",
    "REQUESTS_CA_BUNDLE",
    "NODE_EXTRA_CA_CERTS",
    "HTTP_PROXY",
    "http_proxy",
    "HTTPS_PROXY",
    "https_proxy",
    "NO_PROXY",
    "no_proxy",
    "ALL_PROXY",
    "all_proxy",
    "__CF_USER_TEXT_ENCODING",
    "USERPROFILE",
    "HOMEDRIVE",
    "HOMEPATH",
    "APPDATA",
    "LOCALAPPDATA",
    "PROGRAMDATA",
    "ProgramData",
    "SYSTEMROOT",
    "SystemRoot",
    "WINDIR",
    "COMSPEC",
    "PATHEXT",
};

/// Builds the child environment for read-only `agy` commands (`usage`, `models`).
pub fn build_cli_env(
    arena: Allocator,
    env: *const std.process.Environ.Map,
) Allocator.Error!std.process.Environ.Map {
    var child_env: std.process.Environ.Map = .init(arena);
    for (CLI_ENV_ALLOWLIST) |name| {
        if (env.get(name)) |value| try child_env.put(name, value);
    }
    for (products.ANTIGRAVITY.env_set) |item| {
        try child_env.put(item.key, item.value);
    }
    return child_env;
}

pub fn fetch_limits(
    arena: Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    timeout_ms: u32,
) FetchError!Limits {
    if (timeout_ms == 0) return error.TimedOut;
    const path = read_path_override(arena, io, env) catch return error.SettingsUnreadable;
    const exe = (find_agy_executable(arena, io, env, path) catch
        return error.OutOfMemory) orelse return error.ExecutableNotFound;
    const args = [_][]const u8{ "usage", "--output-format", "json" };
    const stdout = run_cli_checked(arena, io, exe, env, &args, timeout_ms) catch |err| {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.NotSignedIn => error.NotSignedIn,
            error.TimedOut => error.TimedOut,
            error.CliFailed => error.CliFailed,
        };
    };
    return parse_limits(arena, stdout) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidResponse,
    };
}

pub fn limits(
    arena: Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    timeout_ms: u32,
) LimitsError!Limits {
    return fetch_limits(arena, io, env, timeout_ms) catch |err| switch (err) {
        error.ExecutableNotFound => error.ExecutableNotFound,
        error.NotSignedIn => error.NotSignedIn,
        error.TimedOut => error.TimedOut,
        error.CliFailed, error.SettingsUnreadable => error.CliFailed,
        error.InvalidResponse => error.InvalidResponse,
        error.OutOfMemory => error.Unavailable,
    };
}

/// `agy models`: one `<id>\t<name>` line per model and effort (agy 1.5.24); the caller parses.
pub fn list_models(
    arena: Allocator,
    io: std.Io,
    exe: []const u8,
    env: *const std.process.Environ.Map,
    timeout_ms: u32,
) error{Unavailable}![]const u8 {
    return run_cli_checked(arena, io, exe, env, &.{"models"}, timeout_ms) catch
        return error.Unavailable;
}

/// Runs one read-only `agy` subcommand with bounded time and output and a curated environment
/// that preserves auth, socket, TLS, proxy, and locale settings without leaking API keys.
fn run_cli_checked(
    arena: Allocator,
    io: std.Io,
    exe: []const u8,
    env: *const std.process.Environ.Map,
    args: []const []const u8,
    timeout_ms: u32,
) CliError![]const u8 {
    if (timeout_ms == 0) return error.TimedOut;
    var child_env = try build_cli_env(arena, env);
    const argv = try arena.alloc([]const u8, args.len + 1);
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
    }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Timeout => error.TimedOut,
        else => error.CliFailed,
    };
    if (!result.term.eql(.success)) {
        if (is_sign_in_message(result.stderr) or is_sign_in_message(result.stdout)) {
            return error.NotSignedIn;
        }
        return error.CliFailed;
    }
    return result.stdout;
}

fn is_sign_in_message(text: []const u8) bool {
    return contains_ignore_case(text, "sign in") or
        contains_ignore_case(text, "not logged in") or
        contains_ignore_case(text, "not authenticated") or
        contains_ignore_case(text, "login required");
}

fn contains_ignore_case(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or haystack.len < needle.len) return false;
    var index: usize = 0;
    while (index + needle.len <= haystack.len) : (index += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[index .. index + needle.len], needle)) return true;
    }
    return false;
}

fn find_agy_executable(
    arena: Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    override_path: ?[]const u8,
) Allocator.Error!?[]u8 {
    if (env.get("HOME") == null) {
        if (env.get("USERPROFILE")) |profile| {
            if (profile.len > 0) {
                var lookup_env = try env.clone(arena);
                try lookup_env.put("HOME", profile);
                return descriptor.find_executable(
                    arena,
                    io,
                    &products.ANTIGRAVITY,
                    &lookup_env,
                    override_path,
                );
            }
        }
    }
    return descriptor.find_executable(arena, io, &products.ANTIGRAVITY, env, override_path);
}

/// Reads an optional `backends.antigravity.path` override from the user's global settings file.
fn read_path_override(
    arena: Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
) Allocator.Error!?[]const u8 {
    const state_dir = env.get("YMIR_STATE_DIR") orelse blk: {
        const home = env.get("HOME") orelse env.get("USERPROFILE") orelse return null;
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
) std.Io.Writer.Error!u8 {
    if (!valid_args(args)) {
        try err_out.writeAll(USAGE);
        return 2;
    }

    const quota = fetch_limits(
        init.arena.allocator(),
        init.io,
        init.environ_map,
        TIMEOUT_MS,
    ) catch |err| {
        const message = switch (err) {
            error.ExecutableNotFound => "Antigravity CLI (agy) not found; " ++
                "install agy or set backends.antigravity.path.\n",
            error.NotSignedIn => "Antigravity CLI is not signed in; " ++
                "run `agy` and sign in with Google.\n",
            error.TimedOut => "Antigravity usage timed out; " ++
                "check agy installation and network access.\n",
            error.InvalidResponse => "Antigravity usage returned an unrecognized response.\n",
            error.SettingsUnreadable, error.CliFailed, error.OutOfMemory => "Antigravity " ++
                "usage unavailable; check agy installation and sign-in.\n",
        };
        try err_out.writeAll(message);
        return 1;
    };
    for (quota.rows, quota.reset_text) |row, reset| {
        const percent: u8 = @intFromFloat(@round((1 - row.used_fraction.?) * 100));
        try out.print("{s}: {d}% remaining", .{ row.label, percent });
        if (reset) |reset_iso| try out.print(" (reset {s})", .{reset_iso});
        try out.writeByte('\n');
    }
    return 0;
}

const testing = std.testing;
const codec = @import("../wire/codec.zig");

fn write_fake_agy(
    io: std.Io,
    tmp: *testing.TmpDir,
    script: []const u8,
) !void {
    try tmp.dir.createDirPath(io, ".local/bin");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".local/bin/agy",
        .data = script,
        .flags = .{ .permissions = .fromMode(0o755) },
    });
}

test "backend_usage: read the four limits through the official CLI" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try write_fake_agy(io, &tmp, @embedFile("testdata/antigravity/usage.fixture"));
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

test "backend_usage: agy 1.5.27 omitted reset_time encodes to a valid UsageSnapshot" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try write_fake_agy(io, &tmp, @embedFile("testdata/antigravity/usage_1_5_27.fixture"));
    var env: std.process.Environ.Map = .init(arena);
    const home = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try env.put("HOME", home);
    try env.put("PATH", "/usr/bin:/bin");

    const quota = try limits(arena, io, &env, TIMEOUT_MS);
    try testing.expectEqual(4, quota.rows.len);
    try testing.expectEqualStrings("Gemini Models weekly", quota.rows[0].label);
    try testing.expectEqual(@as(?i64, 1797113562000), quota.rows[0].resets_at_ms);
    try testing.expectEqualStrings("Gemini Models 5h", quota.rows[1].label);
    try testing.expectEqual(@as(?i64, 1796833081000), quota.rows[1].resets_at_ms);
    try testing.expectEqualStrings("Claude and GPT models weekly", quota.rows[2].label);
    try testing.expectEqual(@as(?f64, 0), quota.rows[2].used_fraction);
    try testing.expectEqual(@as(?i64, null), quota.rows[2].resets_at_ms);
    try testing.expectEqual(@as(?[]const u8, null), quota.reset_text[2]);
    try testing.expectEqualStrings("Claude and GPT models 5h", quota.rows[3].label);
    try testing.expectEqual(@as(?f64, 0), quota.rows[3].used_fraction);
    try testing.expectEqual(@as(?i64, null), quota.rows[3].resets_at_ms);

    // Match AccountUsage.read encoding (`&quota.rows`) -> UsageSnapshot.decode.
    var wire_buf: [Snapshot.RESPONSE_BYTES_MAX]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&wire_buf);
    try codec.encode(&writer, .{
        .version = Snapshot.VERSION,
        .windows = &quota.rows,
    });
    const decoded = try Snapshot.decode(arena, writer.buffered(), 1796830000000);
    try testing.expectEqual(@as(u8, 4), decoded.row_count);

    var out_buf: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err_out: std.Io.Writer.Allocating = .init(arena);
    const code = try run(.{
        .minimal = undefined,
        .io = io,
        .arena = &memory,
        .gpa = testing.allocator,
        .environ_map = &env,
        .preopens = .empty,
    }, &.{"usage"}, &out, &err_out.writer);
    try testing.expectEqual(0, code);
    try testing.expectEqualStrings(
        "Gemini Models weekly: 62% remaining (reset 2026-12-12T22:12:42Z)\n" ++
            "Gemini Models 5h: 98% remaining (reset 2026-12-09T16:18:01Z)\n" ++
            "Claude and GPT models weekly: 100% remaining\n" ++
            "Claude and GPT models 5h: 100% remaining\n",
        out.buffered(),
    );
}

test "backend_usage: parse_limits handles optional reset_time and variable group counts" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();

    const payload =
        \\{"status":"SUCCESS","command":{"data":{"groups":[
        \\{"name":"Gemini Models","buckets":[
        \\{"window":"weekly","remaining_fraction":0.4,"reset_time":null},
        \\{"window":"5h","remaining_fraction":0.75,"reset_time":""}]}]}}}
    ;
    const parsed = try parse_limits(arena, payload);
    try testing.expectEqual(2, parsed.rows.len);
    try testing.expectApproxEqAbs(@as(f64, 0.6), parsed.rows[0].used_fraction.?, 1e-9);
    try testing.expectEqual(@as(?i64, null), parsed.rows[0].resets_at_ms);
    try testing.expectEqual(@as(?[]const u8, null), parsed.reset_text[0]);
    try testing.expectApproxEqAbs(@as(f64, 0.25), parsed.rows[1].used_fraction.?, 1e-9);
    try testing.expectEqual(@as(?i64, null), parsed.rows[1].resets_at_ms);
    try testing.expectEqual(@as(?[]const u8, null), parsed.reset_text[1]);
}

test "backend_usage: parse_limits rejects malformed and invalid payloads" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();

    try testing.expectError(error.InvalidJson, parse_limits(arena, "{not json"));
    try testing.expectError(
        error.InvalidStatus,
        parse_limits(
            arena,
            "{\"status\":\"ERROR\",\"command\":{\"data\":{\"groups\":[]}}}",
        ),
    );
    try testing.expectError(
        error.EmptyGroups,
        parse_limits(arena, "{\"command\":{\"data\":{\"groups\":[]}}}"),
    );
    try testing.expectError(
        error.EmptyGroups,
        parse_limits(
            arena,
            "{\"command\":{\"data\":{\"groups\":[{\"name\":\"Gemini\",\"buckets\":[]}]}}}",
        ),
    );
    try testing.expectError(
        error.InvalidGroup,
        parse_limits(
            arena,
            "{\"command\":{\"data\":{\"groups\":[{\"name\":\"\"," ++
                "\"buckets\":[{\"window\":\"5h\",\"remaining_fraction\":1}]}]}}}",
        ),
    );
    try testing.expectError(
        error.InvalidWindow,
        parse_limits(
            arena,
            "{\"command\":{\"data\":{\"groups\":[{\"name\":\"Gemini\"," ++
                "\"buckets\":[{\"window\":\"daily\",\"remaining_fraction\":1}]}]}}}",
        ),
    );
    try testing.expectError(
        error.InvalidFraction,
        parse_limits(
            arena,
            "{\"command\":{\"data\":{\"groups\":[{\"name\":\"Gemini\"," ++
                "\"buckets\":[{\"window\":\"5h\",\"remaining_fraction\":1.5}]}]}}}",
        ),
    );
    try testing.expectError(
        error.InvalidFraction,
        parse_limits(
            arena,
            "{\"command\":{\"data\":{\"groups\":[{\"name\":\"Gemini\"," ++
                "\"buckets\":[{\"window\":\"5h\",\"remaining_fraction\":-0.1}]}]}}}",
        ),
    );
    try testing.expectError(
        error.InvalidResetTime,
        parse_limits(
            arena,
            "{\"command\":{\"data\":{\"groups\":[{\"name\":\"Gemini\"," ++
                "\"buckets\":[{\"window\":\"5h\",\"remaining_fraction\":0.5," ++
                "\"reset_time\":\"not-a-timestamp\"}]}]}}}",
        ),
    );
    try testing.expectError(
        error.InvalidGroup,
        parse_limits(
            arena,
            "{\"command\":{\"data\":{\"groups\":[{\"name\":\"Bad\\nName\"," ++
                "\"buckets\":[{\"window\":\"5h\",\"remaining_fraction\":1}]}]}}}",
        ),
    );
    try testing.expectError(
        error.InvalidGroup,
        parse_limits(
            arena,
            "{\"command\":{\"data\":{\"groups\":[{\"name\":\"" ++
                "This group name is way too long for a usage row\"," ++
                "\"buckets\":[{\"window\":\"weekly\",\"remaining_fraction\":1}]}]}}}",
        ),
    );
    try testing.expectError(
        error.DuplicateBucket,
        parse_limits(
            arena,
            "{\"command\":{\"data\":{\"groups\":[{\"name\":\"Gemini\"," ++
                "\"buckets\":[{\"window\":\"5h\",\"remaining_fraction\":0.5}," ++
                "{\"window\":\"5h\",\"remaining_fraction\":0.6}]}]}}}",
        ),
    );
    try testing.expectError(
        error.TooManyRows,
        parse_limits(
            arena,
            "{\"command\":{\"data\":{\"groups\":[" ++
                "{\"name\":\"G1\",\"buckets\":[{\"window\":\"weekly\",\"remaining_fraction\":1}," ++
                "{\"window\":\"5h\",\"remaining_fraction\":1}]}," ++
                "{\"name\":\"G2\",\"buckets\":[{\"window\":\"weekly\",\"remaining_fraction\":1}," ++
                "{\"window\":\"5h\",\"remaining_fraction\":1}]}," ++
                "{\"name\":\"G3\",\"buckets\":[{\"window\":\"weekly\",\"remaining_fraction\":1}," ++
                "{\"window\":\"5h\",\"remaining_fraction\":1}]}," ++
                "{\"name\":\"G4\",\"buckets\":[{\"window\":\"weekly\",\"remaining_fraction\":1}," ++
                "{\"window\":\"5h\",\"remaining_fraction\":1}]}," ++
                "{\"name\":\"G5\",\"buckets\":[{\"window\":\"5h\",\"remaining_fraction\":1}]}]}}}",
        ),
    );
}

test "backend_usage: fetch_limits and limits preserve distinct failure errors" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const home = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var env: std.process.Environ.Map = .init(arena);
    try env.put("HOME", home);
    try env.put("PATH", "/nonexistent");

    try testing.expectError(error.ExecutableNotFound, fetch_limits(arena, io, &env, TIMEOUT_MS));
    try testing.expectError(error.ExecutableNotFound, limits(arena, io, &env, TIMEOUT_MS));
    try testing.expectError(error.TimedOut, fetch_limits(arena, io, &env, 0));
    try testing.expectError(error.TimedOut, limits(arena, io, &env, 0));

    try write_fake_agy(
        io,
        &tmp,
        "#!/bin/sh\necho 'Error: Please sign in to view account usage.' >&2\nexit 1\n",
    );
    try testing.expectError(error.NotSignedIn, fetch_limits(arena, io, &env, TIMEOUT_MS));
    try write_fake_agy(io, &tmp, "#!/bin/sh\necho 'Error: not authenticated'\nexit 1\n");
    try testing.expectError(error.NotSignedIn, limits(arena, io, &env, TIMEOUT_MS));

    try env.put("PATH", "/usr/bin:/bin");
    try write_fake_agy(io, &tmp, "#!/bin/sh\nexec /bin/sleep 2\n");
    try testing.expectError(error.TimedOut, fetch_limits(arena, io, &env, 50));
    try testing.expectError(error.TimedOut, limits(arena, io, &env, 50));
    try testing.expectError(error.InvalidResponse, fetch_limits(arena, io, &env, TIMEOUT_MS));
    try testing.expectError(error.InvalidResponse, limits(arena, io, &env, TIMEOUT_MS));
}

test "backend_usage: build_cli_env forwards auth, TLS, proxy and locale vars without API keys" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var env: std.process.Environ.Map = .init(arena);
    try env.put("HOME", "/tmp/fake-home");
    try env.put("USER", "tester");
    try env.put("TMPDIR", "/tmp/fake-tmp");
    try env.put("PATH", "/usr/local/bin:/usr/bin:/bin");
    try env.put("LANG", "en_US.UTF-8");
    try env.put("SSL_CERT_FILE", "/etc/ssl/custom.pem");
    try env.put("HTTPS_PROXY", "http://127.0.0.1:8080");
    try env.put("no_proxy", "localhost,127.0.0.1");
    try env.put("DBUS_SESSION_BUS_ADDRESS", "unix:path=/run/user/1000/bus");
    try env.put("LOCALAPPDATA", "C:\\Users\\tester\\AppData\\Local");
    // Secrets that must not leak into agy.
    try env.put("GEMINI_API_KEY", "secret-gemini");
    try env.put("GOOGLE_API_KEY", "secret-google");
    try env.put("ANTHROPIC_API_KEY", "secret-anthropic");
    try env.put("SSH_AUTH_SOCK", "/tmp/ssh-agent.sock");
    try env.put("MISE_DATA_DIR", "/tmp/custom-mise/data");
    try env.put("MISE_CONFIG_DIR", "/tmp/custom-mise/config");
    try env.put("VOLTA_HOME", "/tmp/custom-volta");
    try env.put("AQUA_ROOT_DIR", "/tmp/custom-aqua");

    const child_env = try build_cli_env(arena, &env);
    try testing.expectEqualStrings("/tmp/fake-home", child_env.get("HOME").?);
    try testing.expectEqualStrings("tester", child_env.get("USER").?);
    try testing.expectEqualStrings("/tmp/fake-tmp", child_env.get("TMPDIR").?);
    try testing.expectEqualStrings("en_US.UTF-8", child_env.get("LANG").?);
    try testing.expectEqualStrings("/etc/ssl/custom.pem", child_env.get("SSL_CERT_FILE").?);
    try testing.expectEqualStrings("http://127.0.0.1:8080", child_env.get("HTTPS_PROXY").?);
    try testing.expectEqualStrings("localhost,127.0.0.1", child_env.get("no_proxy").?);
    try testing.expectEqualStrings(
        "unix:path=/run/user/1000/bus",
        child_env.get("DBUS_SESSION_BUS_ADDRESS").?,
    );
    try testing.expectEqualStrings(
        "C:\\Users\\tester\\AppData\\Local",
        child_env.get("LOCALAPPDATA").?,
    );
    try testing.expectEqualStrings("true", child_env.get("AGY_CLI_DISABLE_AUTO_UPDATE").?);
    try testing.expectEqualStrings("/tmp/custom-mise/data", child_env.get("MISE_DATA_DIR").?);
    try testing.expectEqualStrings("/tmp/custom-mise/config", child_env.get("MISE_CONFIG_DIR").?);
    try testing.expectEqualStrings("/tmp/custom-volta", child_env.get("VOLTA_HOME").?);
    try testing.expectEqualStrings("/tmp/custom-aqua", child_env.get("AQUA_ROOT_DIR").?);
    try testing.expectEqual(@as(?[]const u8, null), child_env.get("GEMINI_API_KEY"));
    try testing.expectEqual(@as(?[]const u8, null), child_env.get("GOOGLE_API_KEY"));
    try testing.expectEqual(@as(?[]const u8, null), child_env.get("ANTHROPIC_API_KEY"));
    try testing.expectEqual(@as(?[]const u8, null), child_env.get("SSH_AUTH_SOCK"));
}

test "backend_usage: child receives forwarded USER, TMPDIR, SSL_CERT_FILE and proxy vars" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const home = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try write_fake_agy(
        io,
        &tmp,
        "#!/bin/sh\n" ++
            "test \"$USER\" = \"tester\" || exit 2\n" ++
            "test \"$TMPDIR\" = \"/tmp/agy-tmp\" || exit 3\n" ++
            "test \"$SSL_CERT_FILE\" = \"/tmp/ca.pem\" || exit 4\n" ++
            "test \"$HTTPS_PROXY\" = \"http://127.0.0.1:9999\" || exit 5\n" ++
            "test \"$AGY_CLI_DISABLE_AUTO_UPDATE\" = \"true\" || exit 6\n" ++
            "test -z \"$GEMINI_API_KEY\" || exit 7\n" ++
            "printf '%s\\n' '{\"status\":\"SUCCESS\",\"command\":{\"data\":{\"groups\":[" ++
            "{\"name\":\"Gemini Models\",\"buckets\":[" ++
            "{\"window\":\"weekly\",\"remaining_fraction\":0.86," ++
            "\"reset_time\":\"2026-12-19T22:12:42Z\"}," ++
            "{\"window\":\"5h\",\"remaining_fraction\":0.98," ++
            "\"reset_time\":\"2026-12-14T02:38:01Z\"}]}]}}}'\n",
    );
    var env: std.process.Environ.Map = .init(arena);
    try env.put("HOME", home);
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("USER", "tester");
    try env.put("TMPDIR", "/tmp/agy-tmp");
    try env.put("SSL_CERT_FILE", "/tmp/ca.pem");
    try env.put("HTTPS_PROXY", "http://127.0.0.1:9999");
    try env.put("GEMINI_API_KEY", "must-not-leak");

    const quota = try limits(arena, io, &env, TIMEOUT_MS);
    try testing.expectEqual(@as(usize, 2), quota.rows.len);
    try testing.expectEqualStrings("Gemini Models weekly", quota.rows[0].label);
    try testing.expectApproxEqAbs(@as(f64, 0.14), quota.rows[0].used_fraction.?, 1e-9);
    try testing.expectEqualStrings("Gemini Models 5h", quota.rows[1].label);
    try testing.expectApproxEqAbs(@as(f64, 0.02), quota.rows[1].used_fraction.?, 1e-9);
}

// no reference test: grep for "agy_usage" in a0301b53d found Odin src/runner/agy_usage.odin
// with no unit test.
test "backend_usage: argument validation" {
    try testing.expect(valid_args(&.{"usage"}));
    try testing.expect(!valid_args(&.{}));
    try testing.expect(!valid_args(&.{"status"}));
    try testing.expect(!valid_args(&.{ "usage", "--extra" }));
}
