//! `zig build test_shards -j2 [-Dshards=2] [-Dshard_seed=123]`.
//! Run unknown or exclusive cases in metadata order, with no other shard alive. Only exact,
//! reviewed names can overlap. Print one TSV result per completed case; inherit its stderr.
const std = @import("std");
const safe_root = @import("safe_root");
const gate = @import("gate/common.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Message = std.zig.Server.Message;
const Lane = enum { serial, first, second };
const TESTS_MAX = 100_000;
const METADATA_BYTES_MAX = 16 << 20;
const SHARD_SECONDS_MAX = 3600;
const STARTS_MAX = 64;
const RECORD_BYTES_MAX = 8192;

// TS test-times-main.log, milliseconds rounded to the nearest integer. These cases only use
// memory or per-test files. Never opt in a namespace: new cases may mount volumes, change
// cwd, bind fixed ports, acquire OS locks or exhaust host-wide limits.
const MEASURED_MS = std.StaticStringMap(u32).initComptime(.{
    .{ "providers.golden.test.providers golden 3: a split at every offset and CRLF lines " ++
        "give the same events", 19125 },
    .{ "codemode.codemode_test.test.codemode parity replay: read all large files", 6045 },
    .{ "plugin.lua_plugin.test.lua plugin: a provider request hook maps a request body of " ++
        "16 MiB", 3593 },
    .{ "agent.tree_print.test.tree print: a wide last directory includes its last entry", 2573 },
    .{ "regex.pike.test.run's fast paths give the plain Pike VM's results", 2353 },
});

const Config = struct {
    bin: []const u8,
    seed: []const u8,
    parallel: bool,
};

pub fn main(init: std.process.Init) u8 {
    return run(init) catch |err| {
        std.log.err("test_shards: {t}", .{err});
        return 1;
    };
}

fn run(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 4) return error.ExpectedBinaryCountSeed;
    const count = try std.fmt.parseUnsigned(u8, args[2], 10);
    if (count != 1 and count != 2) return error.ExpectedOneOrTwoShards;
    const seed = std.mem.cutPrefix(u8, args[3], "--seed=") orelse return error.ExpectedSeed;
    _ = try std.fmt.parseUnsigned(u32, seed, 0);
    const config: Config = .{
        .bin = try Io.Dir.cwd().realPathFileAlloc(init.io, args[1], arena),
        .parallel = count == 2,
        .seed = args[3],
    };
    var failed = try bounded_lane(init, config, .serial);
    if (config.parallel) {
        var first = try init.io.concurrent(bounded_lane, .{ init, config, .first });
        defer _ = first.cancel(init.io) catch false;
        const second_bad = try bounded_lane(init, config, .second);
        const first_bad = try first.await(init.io);
        failed = failed or first_bad or second_bad;
    }
    return @intFromBool(failed);
}

fn bounded_lane(init: std.process.Init, config: Config, lane: Lane) !bool {
    var finished: Io.Event = .unset;
    var child = try init.io.concurrent(run_lane, .{ init, config, lane, &finished });
    defer _ = child.cancel(init.io) catch false;
    try finished.waitTimeout(init.io, .{ .duration = .{
        .raw = .fromSeconds(SHARD_SECONDS_MAX),
        .clock = .awake,
    } });
    return child.await(init.io);
}

fn run_lane(init: std.process.Init, config: Config, lane: Lane, finished: *Io.Event) !bool {
    const io = init.io;
    defer finished.set(io);
    var storage: std.heap.ArenaAllocator = .init(init.gpa);
    defer storage.deinit();
    const arena = storage.allocator();
    // Consent-store tests check every ancestor of std.testing.tmpDir (relative to cwd).
    // An owner-only leaf under a world-writable /tmp is not sufficient. Use the gate's base.
    const cache = try gate.user_cache_dir(arena, init.environ_map) orelse return error.NoCacheBase;
    try safe_root.require(arena, io, .{ .root = cache });
    try Io.Dir.cwd().createDirPath(io, cache);
    const root = try gate.private_root(arena, io, cache, "server-test-shards");
    errdefer Io.Dir.cwd().deleteTree(io, root) catch |err|
        std.log.err("test_shards: removing {s}: {t}", .{ root, err });
    const failed = try run_in_root(init, arena, config, lane, root);
    try Io.Dir.cwd().deleteTree(io, root);
    return failed;
}

fn run_in_root(
    init: std.process.Init,
    arena: Allocator,
    config: Config,
    lane: Lane,
    root: []const u8,
) !bool {
    const io = init.io;
    const home = try arena.print("{s}/h", .{root});
    const tmp = try arena.print("{s}/t", .{root});
    const state_dir = try arena.print("{s}/s", .{root});
    const project = try arena.print("{s}/project", .{root});
    const paths = [_][]const u8{ home, tmp, state_dir, project };
    try safe_root.require(arena, io, .{ .root = root, .paths = &paths });
    for (paths) |path| try Io.Dir.createDirAbsolute(io, path, .default_dir);
    try safe_root.init_git(arena, io, root, project);
    try safe_root.require(arena, io, .{ .root = root, .project = project, .paths = &paths });
    // Test fixtures under .zig-cache/tmp ask git for changed files. The real checkout ignores
    // this directory. Without its ignore rules, spill files appear as test-induced changes.
    var cwd = try Io.Dir.openDirAbsolute(io, project, .{});
    defer cwd.close(io);
    try Io.Dir.cwd().copyFile(".gitignore", cwd, ".gitignore", io, .{});
    if (lane == .serial) try stage_inputs(io, project);

    // Do not give child processes the runner's state DB, credentials, git overrides or caches.
    var extra_buf: [6]safe_root.EnvPair = undefined;
    var extra_len: usize = 0;
    for ([_][]const u8{
        "YMIR_FFF_LIB",
        "YMIR_TEST_CHATGPT_PACKAGE",
        "YMIR_TEST_CLAUDE_PACKAGE",
        "YMIR_TEST_CLAUDE_FIXTURES",
    }) |key| {
        if (init.environ_map.get(key)) |value| {
            extra_buf[extra_len] = .{ .name = key, .value = value };
            extra_len += 1;
        }
    }
    extra_buf[extra_len] = .{ .name = "GIT_CONFIG_NOSYSTEM", .value = "1" };
    extra_len += 1;
    extra_buf[extra_len] = .{ .name = "GIT_TERMINAL_PROMPT", .value = "0" };
    extra_len += 1;
    const env_cfg: safe_root.IsolatedEnv = .{
        .root = root,
        .home = home,
        .tmp = tmp,
        .state_dir = state_dir,
        .project = project,
        .path = init.environ_map.get("PATH") orelse safe_root.DEFAULT_PATH,
        .extra_env = extra_buf[0..extra_len],
    };
    var next: u32 = 0;
    var failed = false;
    // A crash consumes one index, just like a fail. Resume in a fresh child, never retry it.
    for (0..STARTS_MAX) |_| {
        var session: std.heap.ArenaAllocator = .init(init.gpa);
        defer session.deinit();
        const done = try run_session(
            session.allocator(),
            io,
            config,
            lane,
            project,
            env_cfg,
            &next,
            &failed,
        );
        if (done) return failed;
    }
    return error.TooManyCrashes;
}

// These tests read their inputs relative to cwd. Stage the working bytes, not a stale HEAD,
// and do not link the real checkout into a mutable test cwd.
fn stage_inputs(io: Io, project: []const u8) !void {
    var dest = try Io.Dir.openDirAbsolute(io, project, .{});
    defer dest.close(io);
    for ([_][]const u8{
        "docs/design/round-table.md",
        "docs/subagents.md",
        "docs/orchestration/lane.md",
        "docs/orchestration/integrate.md",
        "server/src/codemode/testdata/match_corpus.lua",
        "server/src/codemode/testdata/match_corpus.stock-5.4.8.expected",
        "server/src/codemode/testdata/registry_pilot.lua",
        "server/src/codemode/testdata/registry_pilot.expected",
    }) |path| try Io.Dir.cwd().copyFile(path, dest, path, io, .{ .make_path = true });

    const examples = "docs/orchestration/examples";
    var src = try Io.Dir.cwd().openDir(io, examples, .{ .iterate = true });
    defer src.close(io);
    var out = try dest.createDirPathOpen(io, examples, .{});
    defer out.close(io);
    var files = src.iterate();
    for (0..gate.LIST_MAX) |_| {
        const entry = try files.next(io) orelse return;
        if (entry.kind != .file) continue;
        try src.copyFile(entry.name, out, entry.name, io, .{});
    }
    return error.TooManyExamples;
}

fn expect_header(client: std.zig.Client, tag: Message.Tag) !u32 {
    const header = try client.receiveMessage();
    if (header.tag != tag) return error.UnexpectedMessage;
    if (header.bytes_len > METADATA_BYTES_MAX) return error.MessageTooLarge;
    return header.bytes_len;
}

const Metadata = struct {
    offsets: []u32,
    strings: []u8,
};

fn metadata(arena: Allocator, client: std.zig.Client) !Metadata {
    try client.in.discardAll(try expect_header(client, .zig_version));
    try client.serveBodylessMessage(.query_test_metadata);
    const len = try expect_header(client, .test_metadata);
    const header = try client.in.takeStruct(Message.TestMetadata, .little);
    if (header.tests_len == 0) return error.NoTests;
    if (header.tests_len > TESTS_MAX) return error.TooManyTests;
    const bytes = @sizeOf(Message.TestMetadata) + header.tests_len * 8;
    if (len < bytes or len - bytes != header.string_bytes_len) return error.InvalidMetadata;
    const offsets = try arena.alloc(u32, header.tests_len);
    for (offsets) |*offset| offset.* = try client.in.takeInt(u32, .little);
    try client.in.discardAll(header.tests_len * 4); // Expected panic offsets (Zig 0.17: all zero).
    const strings = try arena.alloc(u8, header.string_bytes_len);
    try client.in.readSliceAll(strings);
    return .{ .offsets = offsets, .strings = strings };
}

fn run_session(
    arena: Allocator,
    io: Io,
    config: Config,
    lane: Lane,
    project: []const u8,
    env_cfg: safe_root.IsolatedEnv,
    next: *u32,
    failed: *bool,
) !bool {
    var child = try safe_root.spawn_isolated(arena, io, env_cfg, .{
        .argv = &.{ config.bin, "--listen=-", config.seed },
        .cwd = .{ .path = project },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .inherit,
    });
    defer child.kill(io);
    var read_buffer: [8192]u8 = undefined;
    var write_buffer: [64]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(io, &read_buffer);
    var writer = child.stdin.?.writerStreaming(io, &write_buffer);
    const client: std.zig.Client = .{ .in = &reader.interface, .out = &writer.interface };
    const meta = try metadata(arena, client);
    var loads: [2]u64 = .{ 0, 0 };
    for (meta.offsets, 0..) |offset, index| {
        if (offset >= meta.strings.len) return error.InvalidOffset;
        const name = std.mem.sliceTo(meta.strings[offset..], 0);
        const dest = if (config.parallel) assign(MEASURED_MS.get(name), &loads) else .serial;
        if (dest != lane or index < next.*) continue;
        const start: Io.Timestamp = .now(io, .awake);
        try client.serveRunTest(@intCast(index));
        const flags = read_result(client, index) catch |err| {
            if (err != error.EndOfStream) {
                std.log.err("{t}: {s} ({s}): {t}", .{ lane, name, config.seed, err });
                return err;
            }
            const term = try child.wait(io);
            std.log.err("{t}: crash in {s} ({s}): {any}", .{ lane, name, config.seed, term });
            failed.* = true;
            next.* = @intCast(index + 1);
            return false;
        };
        const ns = start.untilNow(io, .awake).nanoseconds;
        var buffer: [RECORD_BYTES_MAX]u8 = undefined;
        const line = try std.mem.print(&buffer, "{t}\t{t}\t{d}\t{d}\t{d}\t{s}\t{s}\n", .{
            lane, flags.status, flags.leak_count, flags.log_err_count, ns, config.seed, name,
        });
        try Io.File.stdout().writeStreamingAll(io, line);
        if (flags.status == .fail or flags.leak_count != 0 or flags.log_err_count != 0)
            failed.* = true;
    }
    try client.serveBodylessMessage(.exit);
    const term = try child.wait(io);
    if (!term.success()) return error.UnexpectedTestExit;
    return true;
}

fn read_result(client: std.zig.Client, index: usize) !Message.TestResults.Flags {
    if (try expect_header(client, .test_started) != 0) return error.InvalidStart;
    if (try expect_header(client, .test_results) != @sizeOf(Message.TestResults))
        return error.InvalidResult;
    const result = try client.in.takeStruct(Message.TestResults, .little);
    if (result.index != index) return error.WrongTestIndex;
    return result.flags;
}

fn assign(duration: ?u32, loads: *[2]u64) Lane {
    const ms = duration orelse return .serial;
    const index: u1 = @intFromBool(loads[1] < loads[0]);
    loads[index] += ms;
    return if (index == 0) .first else .second;
}

test "test shards: measured names use the lighter lane; unknown names run alone" {
    var loads: [2]u64 = .{ 0, 0 };
    try std.testing.expectEqual(.first, assign(900, &loads));
    try std.testing.expectEqual(.second, assign(400, &loads));
    try std.testing.expectEqual(.serial, assign(null, &loads));
    try std.testing.expectEqual(.second, assign(200, &loads));
    try std.testing.expectEqualSlices(u64, &.{ 900, 600 }, &loads);
}
