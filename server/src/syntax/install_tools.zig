//! The grammar store's network and compiler, run by the server itself, not by the agent's
//! bash. A download is one `curl` process with the fetch limits, to a host that the session's
//! network allows. A compile is one compiler process in the OS sandbox: the network is off and
//! only the install's `<version>.tmp` folder is writable.

const InstallTools = @This();

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Clock = @import("../clock.zig").Clock;
const installer = @import("installer.zig");
const guard_module = @import("../sandbox/guard.zig");
const profile_module = @import("../sandbox/profile.zig");
const net = @import("../sandbox/net.zig");
const Output = @import("../process/root.zig").Child.Output;
const paths = @import("../platform/paths.zig");

const Profile = profile_module;

gpa: Allocator,
io: Io,
clock: Clock,
guard: guard_module.Guard,
/// The environment of the processes.
env: []const []const u8,
/// The PATH the compilers are looked for in.
path_env: []const u8,
/// The session's network (`sandbox_net` and its allowlist), shared with the proxy and replaced
/// by a live settings reload: a download host must pass it. Null: an empty list.
shared_net: ?*net.Shared = null,
/// The session's `net` policy rules; null: none.
rules: ?NetRules = null,

/// Seconds a download may take to connect, and in all.
pub const FETCH_CONNECT_S: u32 = 20;
pub const FETCH_TOTAL_S: u32 = 120;
/// Redirects a download follows at most (https only).
const FETCH_REDIRECTS_MAX: u32 = 10;
/// Seconds one compile may take.
pub const COMPILE_TIMEOUT_S: u32 = 300;
/// Bytes of a process's output kept for its failure line.
const OUTPUT_BYTES_MAX: u32 = 64 << 10;
/// The folder in the writable folder that the compile's caches and temporary files go to; it
/// is removed after the compile.
pub const BUILD_FOLDER = ".build";
/// The environment keys that point the compile's caches and temporary files into
/// `BUILD_FOLDER`.
pub const COMPILE_ENV_KEYS = [_][]const u8{
    "ZIG_GLOBAL_CACHE_DIR",
    "ZIG_LOCAL_CACHE_DIR",
    "TMPDIR",
    "TMP",
    "TEMP",
};

/// What the policy's `net` rules say about a download host; null: no rule decides.
pub const NetRules = struct {
    context: *anyopaque,
    decide: *const fn (context: *anyopaque, host: []const u8, port: u16) net.RuleDecision,
};

pub fn network(tools: *InstallTools) installer.Network {
    return .{ .context = tools, .fetch = fetch };
}

/// The refusal line of a download from `url`; null: the session's network allows its host.
pub fn refusal(
    tools: *const InstallTools,
    arena: Allocator,
    url: []const u8,
) Allocator.Error!?[]const u8 {
    const empty: net.Allowlist = .{};
    const host = host_of(url);
    // The proxy's order: a net rule decides first, then the list. No card can ask here:
    // an ask is a refusal.
    const rule: net.RuleDecision = if (tools.rules) |rules| rules.decide(
        rules.context,
        host,
        443,
    ) else null;
    const verdict = if (tools.shared_net) |shared|
        shared.verdict(tools.io, .download, rule, false, host, 443)
    else
        net.decide(&empty, .{ .mode = .allowlist, .rule = rule, .ask_mode = false }, host, 443);
    if (verdict.decision == .allow) return null;
    var line: Io.Writer.Allocating = .init(arena);
    net.write_refusal(&line.writer, host, 443, verdict.reason) catch return error.OutOfMemory;
    return std.mem.trimEnd(u8, line.written(), "\n");
}

fn fetch(
    context: *anyopaque,
    arena: Allocator,
    url: []const u8,
    path: []const u8,
    bytes_max: u32,
    diagnostics: ?*installer.ToolDiagnostics,
) installer.ToolCallError!void {
    const tools: *InstallTools = @ptrCast(@alignCast(context));
    if (try tools.refusal(arena, url)) |line| return failed(diagnostics, line, error.Refused);
    const argv = try fetch_argv(arena, url, path, bytes_max);
    var missing: guard_module.Capabilities = .empty;
    // No profile: the server's own download, like any server request; the host check above
    // is the network rule.
    var output = guard_module.run(tools.gpa, tools.io, tools.clock, &tools.guard, .{
        .profile = null,
        .options = .{ .argv = argv, .env = tools.env, .capture_max = OUTPUT_BYTES_MAX },
    }, @as(u64, FETCH_TOTAL_S + 10) * std.time.ns_per_s, &missing) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return failed(diagnostics, try arena.print(
            "curl did not run: {t}",
            .{err},
        ), error.NotRun),
    };
    defer output.deinit(tools.gpa);
    return check_output(arena, &output, "curl", FETCH_TOTAL_S, diagnostics);
}

pub fn found(tools: *InstallTools, arena: Allocator, program: []const u8) Allocator.Error!bool {
    return try paths.find_program(arena, tools.io, tools.path_env, program) != null;
}

pub fn run(
    tools: *InstallTools,
    arena: Allocator,
    argv: []const []const u8,
    writable: []const u8,
    diagnostics: ?*installer.ToolDiagnostics,
    selected: ?*const Profile,
) installer.ToolCallError!void {
    const cwd = Io.Dir.cwd();
    const build = try std.fs.path.join(arena, &.{ writable, BUILD_FOLDER });
    cwd.createDirPath(tools.io, build) catch |err| return failed(
        diagnostics,
        try arena.print("cannot create {s}: {t}", .{ build, err }),
        error.NotRun,
    );
    defer cwd.deleteTree(tools.io, build) catch |err| std.log.debug(
        "syntax install: remove {s}: {t}",
        .{ build, err },
    );
    // The kernel matches real paths (profile.zig).
    const real = paths.real_path(arena, tools.io, writable) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return failed(diagnostics, try arena.print(
            "cannot resolve {s}: {t}",
            .{ writable, err },
        ), error.NotRun),
    };
    const profile = if (selected) |base| try compile_profile(arena, base, real) else null;
    var missing: guard_module.Capabilities = .empty;
    var output = guard_module.run(tools.gpa, tools.io, tools.clock, &tools.guard, .{
        .profile = profile,
        .options = .{
            .argv = argv,
            .env = try compile_env(arena, tools.env, build),
            .cwd = writable,
            .capture_max = OUTPUT_BYTES_MAX,
        },
    }, @as(u64, COMPILE_TIMEOUT_S) * std.time.ns_per_s, &missing) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.CapabilityMissing => return failed(diagnostics, try arena.print(
            "the sandbox cannot confine the compile here (it lacks {d} of the needed capabilities)",
            .{missing.count()},
        ), error.NotRun),
        else => return failed(diagnostics, try arena.print(
            "the compiler did not run: {t}",
            .{err},
        ), error.NotRun),
    };
    defer output.deinit(tools.gpa);
    return check_output(arena, &output, argv[0], COMPILE_TIMEOUT_S, diagnostics);
}

/// Records the reason line of a failed tool call and gives its error.
fn failed(
    diagnostics: ?*installer.ToolDiagnostics,
    line: []const u8,
    err: installer.ToolError,
) installer.ToolError {
    if (diagnostics) |detail| detail.line = line;
    return err;
}

/// The curl command of one download: https only (redirects too), the fetch limits, at most
/// `bytes_max` bytes, into `path`.
pub fn fetch_argv(
    arena: Allocator,
    url: []const u8,
    path: []const u8,
    bytes_max: u32,
) Allocator.Error![]const []const u8 {
    const bytes = try arena.print("{d}", .{bytes_max});
    return arena.dupe([]const u8, &.{
        "curl",              "-fsSL",
        "--proto",           "=https",
        "--proto-redir",     "=https",
        "--max-redirs",      std.fmt.comptimePrint("{d}", .{FETCH_REDIRECTS_MAX}),
        "--connect-timeout", std.fmt.comptimePrint("{d}", .{FETCH_CONNECT_S}),
        "--max-time",        std.fmt.comptimePrint("{d}", .{FETCH_TOTAL_S}),
        "--max-filesize",    bytes,
        "-o",                path,
        url,
    });
}

/// The session's profile for one compile: the same denials, the network off, and `writable`
/// (a real path) the only folder it may write. The cache keys stay in the environment.
pub fn compile_profile(
    arena: Allocator,
    base: *const Profile,
    writable: []const u8,
) Allocator.Error!*const Profile {
    assert(writable.len > 0);
    const profile = try arena.create(Profile);
    profile.* = base.*;
    profile.write_roots = try arena.dupe([]const u8, &.{writable});
    profile.write_rules = &.{};
    profile.set_own(&.{}, &.{});
    profile.net = .{ .mode = .off };
    if (base.env_allow) |keys| profile.env_allow = try std.mem.concat(
        arena,
        []const u8,
        &.{ keys, &COMPILE_ENV_KEYS },
    );
    return profile;
}

/// `env` without the cache keys, then each cache key set to `build`.
pub fn compile_env(
    arena: Allocator,
    env: []const []const u8,
    build: []const u8,
) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    next: for (env) |entry| {
        const equals = std.mem.findScalar(u8, entry, '=') orelse continue;
        for (COMPILE_ENV_KEYS) |key| {
            if (std.mem.eql(u8, entry[0..equals], key)) continue :next;
        }
        try out.append(arena, entry);
    }
    for (COMPILE_ENV_KEYS) |key| try out.append(arena, try arena.print("{s}={s}", .{ key, build }));
    assert(out.items.len >= COMPILE_ENV_KEYS.len);
    return out.items;
}

/// The host of an `https://host[:port]/...` URL.
fn host_of(url: []const u8) []const u8 {
    const rest = if (std.mem.find(u8, url, "://")) |at| url[at + 3 ..] else url;
    return rest[0 .. std.mem.findAny(u8, rest, ":/") orelse rest.len];
}

/// Passes when the process ended with exit 0; else error.Failed with one line: its first
/// output line, or how it ended.
fn check_output(
    arena: Allocator,
    output: *const Output,
    program: []const u8,
    timeout_s: u32,
    diagnostics: ?*installer.ToolDiagnostics,
) installer.ToolCallError!void {
    if (output.timed_out) return failed(
        diagnostics,
        try arena.print("{s} took longer than {d} s", .{ program, timeout_s }),
        error.Failed,
    );
    const line = switch (output.end) {
        .exited => |code| line: {
            if (code == 0) return;
            for ([_][]const u8{ output.stderr, output.stdout }) |text| {
                const trimmed = std.mem.trim(u8, text, " \t\r\n");
                if (trimmed.len > 0) break :line try arena.dupe(
                    u8,
                    trimmed[0 .. std.mem.findAny(u8, trimmed, "\r\n") orelse trimmed.len],
                );
            }
            break :line try arena.print("{s} ended with exit {d}", .{ program, code });
        },
        .signaled => |signal| try arena.print("{s} ended by signal {d}", .{ program, signal }),
        .crashed => |code| try arena.print("{s} crashed (0x{x})", .{ program, code }),
        .failed_start => |start| try arena.print(
            "{s} did not start ({t})",
            .{ program, start.reason },
        ),
    };
    return failed(diagnostics, line, error.Failed);
}

const testing = std.testing;

test "syntax install tools: a download is one curl with the fetch limits, to an allowed host only" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const url = "https://raw.githubusercontent.com/o/r/v/src/parser.c";
    const argv = try fetch_argv(arena, url, "/s/json/v.download/src/parser.c", 1024);
    const line = try std.mem.join(arena, " ", argv);
    // The connect limit is 20 s and the whole download 120 s.
    try testing.expect(std.mem.find(u8, line, "--connect-timeout 20 ") != null);
    try testing.expect(std.mem.find(u8, line, "--max-time 120 ") != null);
    // https only, redirects too; the size bound; the file in the .download folder.
    try testing.expect(std.mem.find(u8, line, "--proto =https --proto-redir =https") != null);
    try testing.expect(
        std.mem.find(
            u8,
            line,
            "--max-filesize 1024 -o /s/json/v.download/src/parser.c " ++ url,
        ) != null,
    );
    // A host off the allowlist is refused before any process.
    var tools: InstallTools = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .clock = undefined,
        .guard = .{ .kind = .passthrough, .available = false },
        .env = &.{},
        .path_env = "",
    };
    try testing.expectEqualStrings(
        "ymir sandbox: raw.githubusercontent.com:443 is not on the network allowlist; add it to " ++
            "net_allow in Settings, or add an \"allow net raw.githubusercontent.com:443\" " ++
            "policy rule.",
        (try tools.refusal(arena, url)).?,
    );
    // The default list allows it (*.githubusercontent.com).
    var shared: net.Shared = .{ .list = try .init_default(testing.allocator) };
    defer shared.list.deinit(testing.allocator);
    tools.shared_net = &shared;
    try testing.expectEqual(@as(?[]const u8, null), try tools.refusal(arena, url));
    // A closed network refuses every host.
    shared.mode = .off;
    try testing.expectEqualStrings(
        "ymir sandbox: raw.githubusercontent.com:443 is refused: the sandbox network is closed " ++
            "(sandbox_net).",
        (try tools.refusal(arena, url)).?,
    );
}

test "syntax install tools: a net policy rule decides a download host before the allowlist" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const url = "https://raw.githubusercontent.com/o/r/v/src/parser.c";
    const Fake = struct {
        decision: net.RuleDecision,
        fn decide(context: *anyopaque, _: []const u8, _: u16) net.RuleDecision {
            const fake: *@This() = @ptrCast(@alignCast(context));
            return fake.decision;
        }
    };
    var fake: Fake = .{ .decision = .deny };
    var shared: net.Shared = .{ .list = try .init_default(testing.allocator) };
    defer shared.list.deinit(testing.allocator);
    var tools: InstallTools = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .clock = undefined,
        .guard = .{ .kind = .passthrough, .available = false },
        .env = &.{},
        .path_env = "",
        .shared_net = &shared,
        .rules = .{ .context = &fake, .decide = Fake.decide },
    };
    // A deny rule refuses a host the list allows.
    try testing.expectEqualStrings(
        "ymir sandbox: raw.githubusercontent.com:443 is refused by a net policy rule.",
        (try tools.refusal(arena, url)).?,
    );
    // An ask rule refuses too: no card asks for a download.
    fake.decision = .ask;
    try testing.expectEqualStrings("ymir sandbox: raw.githubusercontent.com:443 is refused by a " ++
        "net policy rule.", (try tools.refusal(arena, url)).?);
    // An allow rule passes a host off the list.
    fake.decision = .allow;
    tools.shared_net = null;
    try testing.expectEqual(@as(?[]const u8, null), try tools.refusal(arena, url));
    // No rule: the list decides.
    fake.decision = null;
    try testing.expect((try tools.refusal(arena, url)) != null);
}

test "syntax install tools: the compile runs with the network off and writes only the install folder" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const base: Profile = .{
        .write_roots = &.{ "/work", "/tmp" },
        .write_rules = &.{.{ .path = "/work/.git/hooks", .write = false }},
        .deny = &.{.{ .path = "/home/u/.ssh", .read = true, .why = "rule" }},
        .net = .{ .mode = .allowlist, .http_port = 1, .socks_port = 2 },
        .env_allow = &.{"PATH"},
    };
    const profile = try compile_profile(arena, &base, "/s/json/v.tmp");
    try testing.expectEqual(profile_module.NetMode.off, profile.net.effective());
    try testing.expectEqualDeep(@as([]const []const u8, &.{"/s/json/v.tmp"}), profile.write_roots);
    try testing.expectEqual(@as(usize, 0), profile.write_rules.len);
    // The session's denials stay.
    try testing.expectEqualStrings("/home/u/.ssh", profile.deny[0].path);
    // The cache keys pass the environment filter and point into the build folder.
    try testing.expectEqualDeep(
        @as([]const []const u8, &(.{"PATH"} ++ COMPILE_ENV_KEYS)),
        profile.env_allow.?,
    );
    const env = try compile_env(
        arena,
        &.{ "PATH=/bin", "ZIG_GLOBAL_CACHE_DIR=/home/u/.cache/zig" },
        "/s/json/v.tmp/.build",
    );
    try testing.expectEqualStrings("PATH=/bin", env[0]);
    try testing.expectEqualStrings("ZIG_GLOBAL_CACHE_DIR=/s/json/v.tmp/.build", env[1]);
    try testing.expectEqual(@as(usize, 1 + COMPILE_ENV_KEYS.len), env.len);
}

test "syntax install tools: live sandbox: zig cc builds the grammar in the writable folder and cannot write outside it" {
    const builtin = @import("builtin");
    // skip: macOS-only test.
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const io = testing.io;
    var system: @import("../clock.zig").SystemClock = .init(io);
    const seatbelt = guard_module.detect(testing.allocator, io, .seatbelt);
    // skip: macOS Seatbelt sandbox-exec unavailable in this environment.
    if (!seatbelt.available) return error.SkipZigTest;
    // The zig of this build first: a zig found on PATH can be a shim that needs HOME.
    const zig_folder = std.fs.path.dirname(
        @import("build_options").zig_exe,
    ) orelse return error.SkipZigTest; // skip: missing zig binary on PATH.
    const path_env = try arena.print(
        "{s}:{s}",
        .{ zig_folder, testing.environ.getAlloc(arena, "PATH") catch "" },
    );
    // skip: missing zig binary on PATH.
    if (try paths.find_program(arena, io, path_env, "zig") == null) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try paths.real_path(arena, io, try tmp.dir.realPathFileAlloc(io, ".", arena));
    const work = try std.fs.path.join(arena, &.{ base, "work" });
    const writable = try std.fs.path.join(arena, &.{ base, "json", "v.tmp" });
    try Io.Dir.cwd().createDirPath(io, work);
    try Io.Dir.cwd().createDirPath(io, writable);
    const parser = try std.fs.path.join(arena, &.{ writable, "parser.c" });
    try Io.Dir.cwd().writeFile(
        io,
        .{ .sub_path = parser, .data = "int tree_sitter_x(void) { return 1; }\n" },
    );
    // The session profile writes the workspace and the shared temp folders; the compile gets none
    // of them.
    const session = try profile_module.build(
        arena,
        io,
        .{ .write = &.{work}, .temp = base, .net = .{ .mode = .allowlist } },
    );
    const Harness = @import("../harness/harness.zig");
    const Set = @import("../mcp/root.zig").tools.Set;
    const SessionCatalog = @import("../runner/session_catalog.zig").SessionCatalog;
    const env = &.{try arena.print("PATH={s}", .{path_env})};
    var harness: Harness = undefined;
    try harness.init(.{
        .gpa = testing.allocator,
        .io = io,
        .clock = system.clock(),
        .guard = seatbelt,
        .profiles = &.{session},
        .root = work,
        .home = base,
        .env = env,
        .spill_dir = try std.fs.path.join(arena, &.{ base, "spill" }),
        .bash = "",
    });
    defer harness.deinit();
    var set = try Set.build(arena, @import("../harness/agent_tools.zig").of(&harness), &.{});
    var catalog: SessionCatalog = undefined;
    try catalog.start(.{
        .gpa = testing.allocator,
        .io = io,
        .clock = system.clock(),
        .guard = seatbelt,
        .harness = &harness,
        .mcp_set = &set,
        .gate = .{},
        .root = work,
        .grammar_root = try std.fs.path.join(arena, &.{ base, "grammars" }),
        .session = "fixture",
        .env = env,
        .path_env = path_env,
    });
    defer catalog.deinit();
    const cc = catalog.store.compiler;
    try testing.expect(try cc.vtable.found(cc.context, arena, "zig"));
    const library = try std.fs.path.join(arena, &.{ writable, "grammar.dylib" });
    try cc.vtable.run(cc.context, arena, &.{
        "zig",
        "cc",
        "-shared",
        "-o",
        library,
        parser,
    }, writable, null);
    Io.Dir.cwd().access(io, library, .{}) catch return error.TestExpectedLibrary;
    // The caches went to the build folder, which is gone.
    try testing.expectError(
        error.FileNotFound,
        Io.Dir.cwd().access(io, try std.fs.path.join(arena, &.{ writable, BUILD_FOLDER }), .{}),
    );
    // An output outside the writable folder (the workspace) is refused.
    const outside = try std.fs.path.join(arena, &.{ work, "grammar.dylib" });
    try testing.expectError(error.Failed, cc.vtable.run(
        cc.context,
        arena,
        &.{ "zig", "cc", "-shared", "-o", outside, parser },
        writable,
        null,
    ));
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, outside, .{}));
}
