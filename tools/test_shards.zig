//! `zig build test_shards -j2 [-Dshards=4] [-Dshard_seed=123] [-Dfilter=NAME]`.
//! Run host-wide exclusive cases in metadata order with no other shard alive, then run all
//! isolated cases across N isolated private roots in parallel. Supports `--format=tsv` (default)
//! and `--format=zig` (quiet pass + Zig summary lines for `zig build test` / `test_server`).
const std = @import("std");
const safe_root = @import("safe_root");
const gate = @import("gate/common.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Message = std.zig.Server.Message;

const SHARDS_MAX: u8 = 16;
const TESTS_MAX = 100_000;
const METADATA_BYTES_MAX = 16 << 20;
const SHARD_SECONDS_MAX = 3600;
const STARTS_MAX = 64;
const RECORD_BYTES_MAX = 8192;
const DEFAULT_WEIGHT_MS: u32 = 50;

const Lane = union(enum) {
    serial,
    shard: u8,

    fn format_label(self: Lane, buf: []u8) []const u8 {
        return switch (self) {
            .serial => "serial",
            .shard => |id| std.fmt.bufPrint(buf, "shard{d}", .{id}) catch "shard",
        };
    }

    fn eql(a: Lane, b: Lane) bool {
        return switch (a) {
            .serial => b == .serial,
            .shard => |ai| switch (b) {
                .serial => false,
                .shard => |bi| ai == bi,
            },
        };
    }
};

// Cases that touch host-wide OS resources (e.g. macOS RAM disk mounts under /Volumes)
// must always run alone in `.serial` before parallel shards start.
const SERIAL_ONLY = std.StaticStringMap(void).initComptime(.{
    .{ "subagent.pin.test.subagents pin: on another volume the pin is a copy (RAM disk)", {} },
    .{ "harness.harness_test.test.harness check: a full disk on a small RAM volume is a " ++
        "machine problem", {} },
});

// Measured slow server cases (ms) so greedy load balancing spreads heavy tests across shards.
const MEASURED_MS = std.StaticStringMap(u32).initComptime(.{
    .{ "agent.tree_print.test.tree print: a git of the print that runs past the git run time " ++
        "limit gives the same print", 11130 },
    .{ "codemode.codemode_test.test.codemode parity replay: read all large files", 6045 },
    .{ "harness.files_test.test.reference search: scope and failure contract", 5670 },
    .{ "runner.session_catalog_test.test.test result reuse: Zig project", 4200 },
    .{ "plugin.lua_plugin.test.lua plugin: a provider request hook maps a request body of " ++
        "16 MiB", 3593 },
    .{ "codemode.helpers_test.test.codemode helpers: steps lane check runs check, fmt, " ++
        "filtered tests and stops on fail", 3000 },
    .{ "agent.tree_print.test.tree print: a wide last directory includes its last entry", 2573 },
    .{ "regex.pike.test.run's fast paths give the plain Pike VM's results", 2353 },
    .{ "syntax.install_tools.test.syntax install tools: live sandbox: zig cc builds the " ++
        "grammar in the writable folder and cannot write outside it", 2000 },
});
const OutputFormat = enum {
    tsv,
    zig,
};

const Summary = struct {
    passed: u32 = 0,
    skipped: u32 = 0,
    failed: u32 = 0,
};

const Config = struct {
    bin: []const u8,
    seed: []const u8,
    shards: u8,
    format: OutputFormat,
    zig_cache: []const u8,
    filters: []const []const u8,
    stdout_mutex: *Io.Mutex,
    summary: *Summary,
};

pub fn main(init: std.process.Init) u8 {
    return run(init) catch |err| {
        std.log.err("test_shards: {t}", .{err});
        return 1;
    };
}

fn parse_format_arg(arg: []const u8) !?OutputFormat {
    const value = std.mem.cutPrefix(u8, arg, "--format=") orelse return null;
    return std.meta.stringToEnum(OutputFormat, value) orelse error.BadOutputFormat;
}

fn run(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 4) return error.ExpectedBinaryCountSeed;
    const count = try std.fmt.parseUnsigned(u8, args[2], 10);
    if (count == 0 or count > SHARDS_MAX) return error.BadShardCount;
    const seed = std.mem.cutPrefix(u8, args[3], "--seed=") orelse return error.ExpectedSeed;
    _ = try std.fmt.parseUnsigned(u32, seed, 0);
    var format: OutputFormat = .tsv;
    var filters_start: usize = 4;
    if (args.len > 4) {
        if (try parse_format_arg(args[4])) |parsed| {
            format = parsed;
            filters_start = 5;
        }
    }
    const zig_cache = init.environ_map.get("ZIG_GLOBAL_CACHE_DIR") orelse blk: {
        try Io.Dir.cwd().createDirPath(init.io, ".zig-cache/test-zig-global");
        break :blk try Io.Dir.cwd().realPathFileAlloc(init.io, ".zig-cache/test-zig-global", arena);
    };
    var stdout_mutex: Io.Mutex = .init;
    var summary: Summary = .{};
    const config: Config = .{
        .bin = try Io.Dir.cwd().realPathFileAlloc(init.io, args[1], arena),
        .shards = count,
        .seed = args[3],
        .format = format,
        .zig_cache = zig_cache,
        .filters = args[filters_start..],
        .stdout_mutex = &stdout_mutex,
        .summary = &summary,
    };

    var failed = try bounded_lane(init, config, .serial);
    if (config.shards > 1) {
        const Future = Io.Future(@typeInfo(@TypeOf(bounded_lane)).@"fn".return_type.?);
        var futures: [SHARDS_MAX]?Future = @splat(null);
        defer for (futures[0..config.shards]) |*slot| {
            if (slot.*) |*f| _ = f.cancel(init.io) catch false;
        };
        for (0..config.shards) |idx| {
            futures[idx] = try init.io.concurrent(
                bounded_lane,
                .{ init, config, Lane{ .shard = @intCast(idx) } },
            );
        }
        for (futures[0..config.shards]) |*slot| {
            const shard_failed = try slot.*.?.await(init.io);
            slot.* = null;
            failed = failed or shard_failed;
        }
    }
    if (config.format == .zig) {
        var buf: [128]u8 = undefined;
        const line = if (summary.failed == 0 and summary.skipped == 0)
            try std.mem.print(&buf, "All {d} tests passed.\n", .{summary.passed})
        else
            try std.mem.print(
                &buf,
                "{d} passed; {d} skipped; {d} failed.\n",
                .{ summary.passed, summary.skipped, summary.failed },
            );
        try Io.File.stderr().writeStreamingAll(init.io, line);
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
    try stage_inputs(arena, io, project);

    // Do not give child processes the runner's state DB, credentials, git overrides or home caches.
    var extra_buf: [7]safe_root.EnvPair = undefined;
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
    extra_buf[extra_len] = .{ .name = "ZIG_GLOBAL_CACHE_DIR", .value = config.zig_cache };
    extra_len += 1;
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
fn stage_inputs(arena: Allocator, io: Io, project: []const u8) !void {
    var dest = try Io.Dir.openDirAbsolute(io, project, .{});
    defer dest.close(io);
    for ([_][]const u8{
        "docs/design/round-table.md",
        "docs/subagents.md",
        "server/src/codemode/testdata/match_corpus.lua",
        "server/src/codemode/testdata/match_corpus.stock-5.4.8.expected",
        "server/src/codemode/testdata/registry_pilot.lua",
        "server/src/codemode/testdata/registry_pilot.expected",
        "examples/workflows/simple.lua",
        "examples/workflows/review_loop.lua",
        "examples/workflows/parallel_lanes.lua",
        // The tests of the step discovery and of the named test command read the repo's own files.
        "build.zig",
        "tools/test_impact.zig",
        ".ymir/checks.json",
        ".ymir/workflows/code_review.lua",
        ".ymir/workflows/fanout_impl.lua",
        ".ymir/workflows/zig_lane.zon",
        ".ymir/workflows/pr_review.zon",
        ".ymir/workflows/ralph_loop.zon",
    }) |path| try Io.Dir.cwd().copyFile(path, dest, path, io, .{ .make_path = true });
    // Zig 0.18 Options.addOptionPath emits relative `.zig-cache/o/<hash>/...` paths for fixture
    // binaries. Link the checkout's read-only `.zig-cache/o` directory so tests running in the
    // isolated shard cwd resolve fixture binaries without sharing `.zig-cache/tmp`.
    if (Io.Dir.cwd().realPathFileAlloc(io, ".zig-cache/o", arena)) |cache_o| {
        try dest.createDirPath(io, ".zig-cache");
        try dest.symLink(io, cache_o, ".zig-cache/o", .{ .is_directory = true });
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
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

fn matches_filters(name: []const u8, filters: []const []const u8) bool {
    if (filters.len == 0) return true;
    for (filters) |filter| {
        if (std.mem.find(u8, name, filter) != null) return true;
    }
    return false;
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
    var loads: [SHARDS_MAX]u64 = @splat(0);
    var lane_buf: [16]u8 = undefined;
    const lane_label = lane.format_label(&lane_buf);
    for (meta.offsets, 0..) |offset, index| {
        if (offset >= meta.strings.len) return error.InvalidOffset;
        const name = std.mem.sliceTo(meta.strings[offset..], 0);
        if (!matches_filters(name, config.filters)) continue;
        const dest = assign(name, config.shards, loads[0..config.shards]);
        if (!dest.eql(lane) or index < next.*) continue;
        const start: Io.Timestamp = .now(io, .awake);
        try client.serveRunTest(@intCast(index));
        const flags = read_result(client, index) catch |err| {
            if (err != error.EndOfStream) {
                std.log.err("{s}: {s} ({s}): {t}", .{ lane_label, name, config.seed, err });
                return err;
            }
            const term = try child.wait(io);
            try config.stdout_mutex.lock(io);
            defer config.stdout_mutex.unlock(io);
            config.summary.failed += 1;
            std.log.err("{s}: crash in {s} ({s}): {any}", .{ lane_label, name, config.seed, term });
            failed.* = true;
            next.* = @intCast(index + 1);
            return false;
        };
        const ns = start.untilNow(io, .awake).nanoseconds;
        const case_failed =
            flags.status == .fail or flags.leak_count != 0 or flags.log_err_count != 0;
        var buffer: [RECORD_BYTES_MAX]u8 = undefined;
        try config.stdout_mutex.lock(io);
        defer config.stdout_mutex.unlock(io);
        if (case_failed) {
            config.summary.failed += 1;
            failed.* = true;
        } else if (flags.status == .skip) {
            config.summary.skipped += 1;
        } else {
            config.summary.passed += 1;
        }
        switch (config.format) {
            .tsv => {
                const line = try std.mem.print(
                    &buffer,
                    "{s}\t{t}\t{d}\t{d}\t{d}\t{s}\t{s}\n",
                    .{
                        lane_label,
                        flags.status,
                        flags.leak_count,
                        flags.log_err_count,
                        ns,
                        config.seed,
                        name,
                    },
                );
                try Io.File.stdout().writeStreamingAll(io, line);
            },
            .zig => if (case_failed) {
                const line = try std.mem.print(
                    &buffer,
                    "{s} FAIL ({t}, leaks={d}, log_errs={d}): {s}\n",
                    .{ lane_label, flags.status, flags.leak_count, flags.log_err_count, name },
                );
                try Io.File.stderr().writeStreamingAll(io, line);
            },
        }
    }
    try client.serveBodylessMessage(.exit);
    const term = try child.wait(io);
    if (!term.eql(.success)) return error.UnexpectedTestExit;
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

fn assign(name: []const u8, shards: u8, loads: []u64) Lane {
    if (shards <= 1 or SERIAL_ONLY.has(name)) return .serial;
    var best: u8 = 0;
    for (1..shards) |i| {
        if (loads[i] < loads[best]) best = @intCast(i);
    }
    loads[best] += MEASURED_MS.get(name) orelse DEFAULT_WEIGHT_MS;
    return .{ .shard = best };
}

test "test shards: exclusive cases run serial and isolated cases balance across shards" {
    var loads: [3]u64 = @splat(0);
    try std.testing.expectEqual(
        Lane.serial,
        assign(
            "subagent.pin.test.subagents pin: on another volume the pin is a copy (RAM disk)",
            3,
            &loads,
        ),
    );
    try std.testing.expectEqual(
        Lane{ .shard = 0 },
        assign(
            "codemode.codemode_test.test.codemode parity replay: read all large files",
            3,
            &loads,
        ),
    );
    try std.testing.expectEqual(
        Lane{ .shard = 1 },
        assign("regex.pike.test.run's fast paths give the plain Pike VM's results", 3, &loads),
    );
    try std.testing.expectEqual(
        Lane{ .shard = 2 },
        assign("wire.event.test.small case", 3, &loads),
    );
    try std.testing.expectEqual(
        Lane{ .shard = 2 },
        assign("wire.event.test.second small case", 3, &loads),
    );
    try std.testing.expectEqualSlices(u64, &.{ 6045, 2353, 100 }, &loads);
    try std.testing.expectEqual(Lane.serial, assign("wire.event.test.small case", 1, loads[0..1]));
    try std.testing.expectEqual(@as(?OutputFormat, .tsv), try parse_format_arg("--format=tsv"));
    try std.testing.expectEqual(@as(?OutputFormat, .zig), try parse_format_arg("--format=zig"));
    try std.testing.expectEqual(@as(?OutputFormat, null), try parse_format_arg("filter_text"));
    try std.testing.expectError(error.BadOutputFormat, parse_format_arg("--format=json"));
}
