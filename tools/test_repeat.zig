//! Repeats each matching test of the test binaries N times through the test runner protocol that
//! `zig build test` uses, and reports per-test and overall pass counts.
//!
//!   test_repeat COUNT FILTER_COUNT [FILTER...] LABEL BIN [LABEL BIN ...]
//!
//! COUNT is the number of repetitions per matching test (1..COUNT_MAX). FILTER_COUNT is the
//! number of `-Dfilter` strings that follow (0..FILTERS_MAX); when non-zero, every filter must
//! match at least one test name across the binaries. Each BIN runs with `--listen=-` from the
//! current folder in a fresh process per repetition; a crash counts against the running test and
//! the repetition resumes at the next test in a fresh process. Exit 0 when every matching test
//! passes or skips on every repetition and every filter matches, 1 on any failure, crash, leak,
//! logged error, or unmatched filter, 2 on a usage error.
const std = @import("std");
const safe_root = @import("safe_root");
const Io = std.Io;
const InMessage = std.zig.Server.Message;

/// The most repetitions in one invocation.
const COUNT_MAX = 10_000;
/// The most `-Dfilter` strings in one invocation.
const FILTERS_MAX = 128;
/// The most LABEL BIN pairs.
const BINARIES_MAX = 128;
/// The most tests of one binary.
const TESTS_MAX = 100_000;
/// The largest message body read from a test binary (the names of all its tests).
const BODY_BYTES_MAX = 64 * 1024 * 1024;
/// The most other messages before the awaited one.
const SKIPPED_MAX = 1024;
/// The most starts of one binary in a single repetition: the first, then one after each crash.
const STARTS_MAX = 64;

const USAGE = "usage: test_repeat COUNT FILTER_COUNT [FILTER...] LABEL BIN [LABEL BIN ...]\n";

const Status = enum { pass, skip, fail, crash };

const SessionEnd = enum { done, crashed };

const BinarySpec = struct {
    label: []const u8,
    bin: []const u8,
};

const Config = struct {
    count: u32,
    filters: []const [:0]const u8,
    binaries: []const BinarySpec,
};

const TestCounts = struct {
    pass: u32 = 0,
    skip: u32 = 0,
    fail: u32 = 0,
    crash: u32 = 0,
    leaks: u32 = 0,
    logged_errors: u32 = 0,

    fn record(counts: *TestCounts, status: Status, has_leak: bool, has_log_err: bool) void {
        if (has_leak) counts.leaks += 1;
        if (has_log_err) counts.logged_errors += 1;
        switch (status) {
            .pass => {
                if (!has_leak and !has_log_err) counts.pass += 1;
            },
            .skip => counts.skip += 1,
            .fail => counts.fail += 1,
            .crash => counts.crash += 1,
        }
    }

    fn add(dst: *TestCounts, src: TestCounts) void {
        dst.pass += src.pass;
        dst.skip += src.skip;
        dst.fail += src.fail;
        dst.crash += src.crash;
        dst.leaks += src.leaks;
        dst.logged_errors += src.logged_errors;
    }

    fn bad(counts: TestCounts) bool {
        return counts.fail + counts.crash + counts.leaks + counts.logged_errors > 0;
    }
};

const Metadata = struct {
    /// Per test, the offset of its zero-terminated name in `string_bytes`.
    names: []const u32,
    string_bytes: []const u8,

    fn name_at(metadata: Metadata, index: usize) []const u8 {
        return std.mem.sliceTo(metadata.string_bytes[metadata.names[index]..], 0);
    }
};

const BinaryOutcome = struct {
    label: []const u8,
    metadata: Metadata,
    counts: []TestCounts,
};

pub fn main(init: std.process.Init) u8 {
    return run_main(init) catch |err| std.process.fatal("test_repeat: {t}", .{err});
}

fn run_main(init: std.process.Init) !u8 {
    const io = init.io;
    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var out_buffer: [4096]u8 = undefined;
    var out_file = Io.File.stdout().writer(io, &out_buffer);
    const out = &out_file.interface;
    const code = try report(arena, io, args, init.environ_map, out);
    try out.flush();
    return code;
}

fn parse_args(arena: std.mem.Allocator, args: []const [:0]const u8, out: *Io.Writer) !?Config {
    if (args.len < 3) {
        try out.writeAll(USAGE);
        return null;
    }
    const count = std.fmt.parseUnsigned(u32, args[1], 10) catch {
        try out.print("test_repeat: invalid count \"{s}\"\n", .{args[1]});
        return null;
    };
    if (count == 0) {
        try out.writeAll("test_repeat: count must be at least 1\n");
        return null;
    }
    if (count > COUNT_MAX) {
        try out.print("test_repeat: count {d} exceeds limit {d}\n", .{ count, COUNT_MAX });
        return null;
    }
    const filter_count = std.fmt.parseUnsigned(u32, args[2], 10) catch {
        try out.writeAll(USAGE);
        return null;
    };
    if (filter_count > FILTERS_MAX) {
        try out.print("test_repeat: more than {d} filters\n", .{FILTERS_MAX});
        return null;
    }
    const after_filters = 3 + @as(usize, filter_count);
    if (args.len < after_filters) {
        try out.writeAll(USAGE);
        return null;
    }
    const filters = args[3..after_filters];
    for (filters) |filter| {
        if (filter.len == 0) {
            try out.writeAll("test_repeat: filter must not be empty\n");
            return null;
        }
    }
    const rest = args[after_filters..];
    if (rest.len < 2 or rest.len % 2 != 0) {
        try out.writeAll(USAGE);
        return null;
    }
    const binary_count = rest.len / 2;
    if (binary_count > BINARIES_MAX) {
        try out.print("test_repeat: more than {d} binaries\n", .{BINARIES_MAX});
        return null;
    }
    const binaries = try arena.alloc(BinarySpec, binary_count);
    for (0..binary_count) |i| {
        binaries[i] = .{ .label = rest[2 * i], .bin = rest[2 * i + 1] };
    }
    return .{
        .count = count,
        .filters = filters,
        .binaries = binaries,
    };
}

fn report(
    arena: std.mem.Allocator,
    io: Io,
    args: []const [:0]const u8,
    environ: ?*const std.process.Environ.Map,
    out: *Io.Writer,
) !u8 {
    const config = (try parse_args(arena, args, out)) orelse return 2;
    var isolated = try safe_root.IsolatedRoot.create_private(arena, io);
    defer isolated.deinit(arena, io);
    var extra_buf: [7]safe_root.EnvPair = undefined;
    var extra_len: usize = 0;
    if (environ) |env_map| {
        for ([_][]const u8{
            "YMIR_FFF_LIB",
            "YMIR_TEST_CHATGPT_PACKAGE",
            "YMIR_TEST_CLAUDE_PACKAGE",
            "YMIR_TEST_CLAUDE_FIXTURES",
        }) |key| {
            if (env_map.get(key)) |value| {
                extra_buf[extra_len] = .{ .name = key, .value = value };
                extra_len += 1;
            }
        }
    }
    const zig_cache = if (environ) |env_map| env_map.get("ZIG_GLOBAL_CACHE_DIR") else null;
    const resolved_zig_cache = zig_cache orelse blk: {
        try Io.Dir.cwd().createDirPath(io, ".zig-cache/test-zig-global");
        break :blk try Io.Dir.cwd().realPathFileAlloc(io, ".zig-cache/test-zig-global", arena);
    };
    extra_buf[extra_len] = .{ .name = "ZIG_GLOBAL_CACHE_DIR", .value = resolved_zig_cache };
    extra_len += 1;
    extra_buf[extra_len] = .{ .name = "GIT_CONFIG_NOSYSTEM", .value = "1" };
    extra_len += 1;
    extra_buf[extra_len] = .{ .name = "GIT_TERMINAL_PROMPT", .value = "0" };
    extra_len += 1;
    var env_cfg = isolated.env();
    if (environ) |env_map| {
        if (env_map.get("PATH")) |path| env_cfg.path = path;
    }
    env_cfg.extra_env = extra_buf[0..extra_len];
    const outcomes = try arena.alloc(BinaryOutcome, config.binaries.len);
    for (config.binaries, 0..) |spec, i| {
        outcomes[i] = try repeat_binary(arena, io, spec, config.count, config.filters, env_cfg);
    }
    return write_summary(out, outcomes, config.count, config.filters);
}

/// Runs each matching test of `spec.bin` `count` times, each repetition in a fresh child process.
fn repeat_binary(
    arena: std.mem.Allocator,
    io: Io,
    spec: BinarySpec,
    count: u32,
    filters: []const []const u8,
    env_cfg: safe_root.IsolatedEnv,
) !BinaryOutcome {
    var metadata: ?Metadata = null;
    var counts: []TestCounts = &.{};

    for (0..count) |rep| {
        var next: u32 = 0;
        var starts: u32 = 0;
        while (metadata == null or next < metadata.?.names.len) : (starts += 1) {
            if (starts == STARTS_MAX) return error.TooManyCrashes;
            var child = try safe_root.spawn_isolated(arena, io, env_cfg, .{
                .argv = &.{ spec.bin, "--listen=-" },
                .stdin = .pipe,
                .stdout = .pipe,
                .stderr = .inherit,
            });
            defer child.kill(io);
            var in_buffer: [64 * 1024]u8 = undefined;
            var request_buffer: [64]u8 = undefined;
            var child_out: Io.File.Reader = .initStreaming(child.stdout.?, io, &in_buffer);
            var child_in: Io.File.Writer = .initStreaming(child.stdin.?, io, &request_buffer);
            const client: std.zig.Client = .{
                .in = &child_out.interface,
                .out = &child_in.interface,
            };

            const end = try run_session(arena, client, filters, &next, &metadata, &counts);
            child.stdin.?.close(io);
            child.stdin = null;
            _ = try child.wait(io);

            if (end == .done) break;
        }
        if (rep == 0 and !has_matching_test(metadata, filters)) break;
    }

    return .{
        .label = spec.label,
        .metadata = metadata orelse .{ .names = &.{}, .string_bytes = &.{} },
        .counts = counts,
    };
}

/// Drives one `--listen=-` protocol session starting at `next.*`, updating `metadata` and `counts`.
fn run_session(
    arena: std.mem.Allocator,
    client: std.zig.Client,
    filters: []const []const u8,
    next: *u32,
    metadata: *?Metadata,
    counts: *[]TestCounts,
) !SessionEnd {
    var small: [256]u8 = undefined;
    try client.serveBodylessMessage(.query_test_metadata);
    const metadata_body = try receive(arena, client, .test_metadata, &small);
    const parsed = try parse_metadata(arena, metadata_body);
    if (metadata.* == null) {
        metadata.* = parsed;
        counts.* = try arena.alloc(TestCounts, parsed.names.len);
        @memset(counts.*, .{});
    } else if (parsed.names.len != metadata.*.?.names.len) {
        return error.TestCountChanged;
    }

    const total_tests: u32 = @intCast(metadata.*.?.names.len);
    while (next.* < total_tests) : (next.* += 1) {
        const index = next.*;
        if (!matches_any_filter(metadata.*.?.name_at(index), filters)) continue;
        try client.serveRunTest(index);
        const body = receive(arena, client, .test_results, &small) catch |err| switch (err) {
            error.EndOfStream, error.ReadFailed => {
                counts.*[index].record(.crash, false, false);
                next.* += 1;
                return .crashed;
            },
            else => |e| return e,
        };
        var r: Io.Reader = .fixed(body);
        const results = try r.takeStruct(InMessage.TestResults, .little);
        if (results.index != index) return error.WrongTestIndex;
        const status: Status = switch (results.flags.status) {
            .pass => .pass,
            .skip => .skip,
            .fail => .fail,
        };
        counts.*[index].record(
            status,
            results.flags.leak_count > 0,
            results.flags.log_err_count > 0,
        );
    }

    try client.serveBodylessMessage(.exit);
    return .done;
}

/// Writes per-test and overall pass counts and returns 0 when clean, 1 on any failure or miss.
fn write_summary(
    out: *Io.Writer,
    outcomes: []const BinaryOutcome,
    count: u32,
    filters: []const []const u8,
) Io.Writer.Error!u8 {
    var found: [FILTERS_MAX]bool = @splat(false);
    var total_tests: u32 = 0;
    var all: TestCounts = .{};

    for (outcomes) |outcome| {
        for (outcome.counts, 0..) |c, i| {
            const name = outcome.metadata.name_at(i);
            if (!matches_any_filter(name, filters)) continue;
            mark_filter_matches(name, filters, found[0..filters.len]);
            total_tests += 1;
            all.add(c);
            try out.print("  passed {d}/{d}  {s}  {s}", .{ c.pass, count, outcome.label, name });
            try write_details(out, c);
            try out.writeByte('\n');
        }
    }

    var missing_filter = false;
    for (filters, found[0..filters.len]) |filter, matched| {
        if (!matched) {
            try out.print("test_repeat: no test matches filter \"{s}\"\n", .{filter});
            missing_filter = true;
        }
    }
    if (missing_filter) return 1;
    if (total_tests == 0) {
        try out.writeAll("test_repeat: no tests found\n");
        return 1;
    }

    const total_runs: u64 = @as(u64, total_tests) * @as(u64, count);
    const test_word = if (total_tests == 1) "test" else "tests";
    const run_word = if (count == 1) "run" else "runs";
    try out.print("test_repeat: {d} {s} x {d} {s}: passed {d}/{d}", .{
        total_tests, test_word, count, run_word, all.pass, total_runs,
    });
    try write_details(out, all);
    try out.writeByte('\n');

    return if (all.bad()) 1 else 0;
}

fn matches_any_filter(name: []const u8, filters: []const []const u8) bool {
    if (filters.len == 0) return true;
    for (filters) |filter| {
        if (std.mem.find(u8, name, filter) != null) return true;
    }
    return false;
}

fn has_matching_test(metadata: ?Metadata, filters: []const []const u8) bool {
    const md = metadata orelse return false;
    for (0..md.names.len) |i| {
        if (matches_any_filter(md.name_at(i), filters)) return true;
    }
    return false;
}

fn mark_filter_matches(name: []const u8, filters: []const []const u8, found: []bool) void {
    for (filters, found) |filter, *hit| {
        if (std.mem.find(u8, name, filter) != null) hit.* = true;
    }
}

fn write_details(out: *Io.Writer, c: TestCounts) Io.Writer.Error!void {
    const items = [_]struct { n: u32, label: []const u8 }{
        .{ .n = c.skip, .label = "skip" },
        .{ .n = c.fail, .label = "fail" },
        .{ .n = c.crash, .label = "crash" },
        .{ .n = c.leaks, .label = "leak" },
        .{ .n = c.logged_errors, .label = "logged error" },
    };
    var opened = false;
    for (items) |item| {
        if (item.n == 0) continue;
        try out.writeAll(if (opened) ", " else " (");
        opened = true;
        try out.print("{d} {s}", .{ item.n, item.label });
    }
    if (opened) try out.writeByte(')');
}

/// The body of the next `want` message; other messages (the version, test starts) are skipped.
fn receive(
    arena: std.mem.Allocator,
    client: std.zig.Client,
    want: InMessage.Tag,
    small: []u8,
) ![]u8 {
    var skipped: u32 = 0;
    while (skipped < SKIPPED_MAX) : (skipped += 1) {
        const header = try client.receiveMessage();
        if (header.bytes_len > BODY_BYTES_MAX) return error.MessageTooLarge;
        const body = if (header.bytes_len <= small.len)
            small[0..header.bytes_len]
        else
            try arena.alloc(u8, header.bytes_len);
        try client.in.readSliceAll(body);
        if (header.tag == want) return body;
    }
    return error.TooManyMessages;
}

fn parse_metadata(arena: std.mem.Allocator, body: []const u8) !Metadata {
    var r: Io.Reader = .fixed(body);
    const header = try r.takeStruct(InMessage.TestMetadata, .little);
    if (header.tests_len > TESTS_MAX) return error.TooManyTests;
    const names = try arena.alloc(u32, header.tests_len);
    for (names) |*name| name.* = try r.takeInt(u32, .little);
    try r.discardAll(@as(usize, header.tests_len) * @sizeOf(u32)); // the expected panics
    const string_bytes = try arena.dupe(u8, try r.take(header.string_bytes_len));
    for (names) |name| {
        if (name >= string_bytes.len) return error.BadTestName;
    }
    return .{ .names = names, .string_bytes = string_bytes };
}

const FakeRunner = struct {
    names: []const []const u8,
    fail_every: u32 = 0,
    crash_every: u32 = 0,
    leak_every: u32 = 0,
    log_err_every: u32 = 0,
    runs: u32 = 0,

    fn run(
        runner: *FakeRunner,
        arena: std.mem.Allocator,
        label: []const u8,
        count: u32,
        filters: []const []const u8,
    ) !BinaryOutcome {
        var metadata: ?Metadata = null;
        var counts: []TestCounts = &.{};

        var string_bytes: std.ArrayList(u8) = .empty;
        try string_bytes.append(arena, 0);
        const offsets = try arena.alloc(u32, runner.names.len);
        const panics = try arena.alloc(u32, runner.names.len);
        for (runner.names, offsets, panics) |name, *offset, *panic_msg| {
            offset.* = @intCast(string_bytes.items.len);
            try string_bytes.appendSlice(arena, name);
            try string_bytes.append(arena, 0);
            panic_msg.* = 0;
        }

        for (0..count) |rep| {
            var next: u32 = 0;
            var starts: u32 = 0;
            while (metadata == null or next < metadata.?.names.len) : (starts += 1) {
                if (starts == STARTS_MAX) return error.TooManyCrashes;
                var wire_in: [4096]u8 = undefined;
                var wire_out: [4096]u8 = undefined;
                var server_out: Io.Writer = .fixed(&wire_in);
                var server: std.zig.Server = .{ .in = undefined, .out = &server_out };

                try server.serveStringMessage(.zig_version, "0.17.1");
                try server.serveTestMetadata(.{
                    .names = offsets,
                    .expected_panic_msgs = panics,
                    .string_bytes = string_bytes.items,
                });

                var idx: u32 = next;
                while (idx < runner.names.len) : (idx += 1) {
                    if (!matches_any_filter(runner.names[idx], filters)) continue;
                    runner.runs += 1;
                    try server.serveStringMessage(.test_started, &.{});
                    if (runner.crash_every != 0 and runner.runs % runner.crash_every == 0) {
                        break;
                    }
                    const status: InMessage.TestResults.Status =
                        if (runner.fail_every != 0 and runner.runs % runner.fail_every == 0)
                            .fail
                        else
                            .pass;
                    const leaks: @FieldType(InMessage.TestResults.Flags, "leak_count") =
                        if (runner.leak_every != 0 and runner.runs % runner.leak_every == 0)
                            1
                        else
                            0;
                    const log_errs: @FieldType(InMessage.TestResults.Flags, "log_err_count") =
                        if (runner.log_err_every != 0 and runner.runs % runner.log_err_every == 0)
                            1
                        else
                            0;
                    try server.serveTestResults(.{
                        .index = idx,
                        .flags = .{
                            .status = status,
                            .fuzz = false,
                            .log_err_count = log_errs,
                            .leak_count = leaks,
                        },
                    });
                }

                var client_in: Io.Reader = .fixed(server_out.buffered());
                var client_out: Io.Writer = .fixed(&wire_out);
                const client: std.zig.Client = .{ .in = &client_in, .out = &client_out };
                const end = try run_session(arena, client, filters, &next, &metadata, &counts);
                if (end == .done) break;
            }
            if (rep == 0 and !has_matching_test(metadata, filters)) break;
        }

        return .{
            .label = label,
            .metadata = metadata orelse .{ .names = &.{}, .string_bytes = &.{} },
            .counts = counts,
        };
    }
};

test "test_repeat: fixture failing every third run reports exact pass count and exits non-zero" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const filters: []const []const u8 = &.{"flaky timer"};
    var runner3: FakeRunner = .{
        .names = &.{ "root.test_0", "flaky timer test" },
        .fail_every = 3,
    };
    const outcome3 = try runner3.run(arena, "fixture.zig", 3, filters);
    try std.testing.expectEqual(@as(u32, 3), runner3.runs);
    var buf3: [1024]u8 = undefined;
    var out3: Io.Writer = .fixed(&buf3);
    const code3 = try write_summary(&out3, &.{outcome3}, 3, filters);
    try std.testing.expectEqual(@as(u8, 1), code3);
    try std.testing.expectEqualStrings(
        "  passed 2/3  fixture.zig  flaky timer test (1 fail)\n" ++
            "test_repeat: 1 test x 3 runs: passed 2/3 (1 fail)\n",
        out3.buffered(),
    );

    var runner6: FakeRunner = .{ .names = &.{"flaky timer test"}, .fail_every = 3 };
    const outcome6 = try runner6.run(arena, "fixture.zig", 6, filters);
    try std.testing.expectEqual(@as(u32, 6), runner6.runs);
    var buf6: [1024]u8 = undefined;
    var out6: Io.Writer = .fixed(&buf6);
    const code6 = try write_summary(&out6, &.{outcome6}, 6, filters);
    try std.testing.expectEqual(@as(u8, 1), code6);
    try std.testing.expectEqualStrings(
        "  passed 4/6  fixture.zig  flaky timer test (2 fail)\n" ++
            "test_repeat: 1 test x 6 runs: passed 4/6 (2 fail)\n",
        out6.buffered(),
    );
}

test "test_repeat: clean passing repeats report N/N passed and exit 0" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var runner: FakeRunner = .{ .names = &.{ "alpha test", "beta test" } };
    const outcome = try runner.run(arena, "suite.zig", 5, &.{});
    var buf: [1024]u8 = undefined;
    var out: Io.Writer = .fixed(&buf);
    const code = try write_summary(&out, &.{outcome}, 5, &.{});
    try std.testing.expectEqual(@as(u8, 0), code);
    try std.testing.expectEqualStrings(
        "  passed 5/5  suite.zig  alpha test\n" ++
            "  passed 5/5  suite.zig  beta test\n" ++
            "test_repeat: 2 tests x 5 runs: passed 10/10\n",
        out.buffered(),
    );
}

test "test_repeat: crash, leak, and logged error reduce pass count and exit non-zero" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var crash_runner: FakeRunner = .{ .names = &.{"crash case"}, .crash_every = 2 };
    const crash_out = try crash_runner.run(arena, "a.zig", 3, &.{});
    var buf1: [1024]u8 = undefined;
    var out1: Io.Writer = .fixed(&buf1);
    try std.testing.expectEqual(@as(u8, 1), try write_summary(&out1, &.{crash_out}, 3, &.{}));
    try std.testing.expectEqualStrings(
        "  passed 2/3  a.zig  crash case (1 crash)\n" ++
            "test_repeat: 1 test x 3 runs: passed 2/3 (1 crash)\n",
        out1.buffered(),
    );

    var leak_runner: FakeRunner = .{ .names = &.{"leak case"}, .leak_every = 3 };
    const leak_out = try leak_runner.run(arena, "b.zig", 3, &.{});
    var buf2: [1024]u8 = undefined;
    var out2: Io.Writer = .fixed(&buf2);
    try std.testing.expectEqual(@as(u8, 1), try write_summary(&out2, &.{leak_out}, 3, &.{}));
    try std.testing.expectEqualStrings(
        "  passed 2/3  b.zig  leak case (1 leak)\n" ++
            "test_repeat: 1 test x 3 runs: passed 2/3 (1 leak)\n",
        out2.buffered(),
    );

    var log_runner: FakeRunner = .{ .names = &.{"log case"}, .log_err_every = 3 };
    const log_out = try log_runner.run(arena, "c.zig", 3, &.{});
    var buf3: [1024]u8 = undefined;
    var out3: Io.Writer = .fixed(&buf3);
    try std.testing.expectEqual(@as(u8, 1), try write_summary(&out3, &.{log_out}, 3, &.{}));
    try std.testing.expectEqualStrings(
        "  passed 2/3  c.zig  log case (1 logged error)\n" ++
            "test_repeat: 1 test x 3 runs: passed 2/3 (1 logged error)\n",
        out3.buffered(),
    );
}

test "test_repeat: unmatched filter or empty test set exits non-zero" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var anon_runner: FakeRunner = .{ .names = &.{"root.test_0"} };
    const anon_outcome = try anon_runner.run(arena, "anon.zig", 3, &.{"missing_name"});
    try std.testing.expectEqual(@as(u32, 0), anon_runner.runs);
    var buf1: [512]u8 = undefined;
    var out1: Io.Writer = .fixed(&buf1);
    const code1 = try write_summary(&out1, &.{anon_outcome}, 3, &.{"missing_name"});
    try std.testing.expectEqual(@as(u8, 1), code1);
    try std.testing.expectEqualStrings(
        "test_repeat: no test matches filter \"missing_name\"\n",
        out1.buffered(),
    );

    var partial_runner: FakeRunner = .{ .names = &.{"present_case"} };
    const partial_outcome = try partial_runner.run(
        arena,
        "suite.zig",
        2,
        &.{ "present_case", "typo_filter" },
    );
    var buf2: [512]u8 = undefined;
    var out2: Io.Writer = .fixed(&buf2);
    const code2 = try write_summary(
        &out2,
        &.{partial_outcome},
        2,
        &.{ "present_case", "typo_filter" },
    );
    try std.testing.expectEqual(@as(u8, 1), code2);
    try std.testing.expect(std.mem.find(
        u8,
        out2.buffered(),
        "test_repeat: no test matches filter \"typo_filter\"\n",
    ) != null);

    var empty_runner: FakeRunner = .{ .names = &.{} };
    const empty_outcome = try empty_runner.run(arena, "empty.zig", 3, &.{});
    var buf3: [512]u8 = undefined;
    var out3: Io.Writer = .fixed(&buf3);
    const code3 = try write_summary(&out3, &.{empty_outcome}, 3, &.{});
    try std.testing.expectEqual(@as(u8, 1), code3);
    try std.testing.expectEqualStrings("test_repeat: no tests found\n", out3.buffered());
}

test "test_repeat: invalid count and malformed args return exit code 2" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;

    const bad_cases = [_]struct {
        args: []const [:0]const u8,
        needle: []const u8,
    }{
        .{
            .args = &.{ "test_repeat", "0", "0", "a.zig", "bin" },
            .needle = "count must be at least 1",
        },
        .{
            .args = &.{ "test_repeat", "abc", "0", "a.zig", "bin" },
            .needle = "invalid count",
        },
        .{
            .args = &.{ "test_repeat", "10001", "0", "a.zig", "bin" },
            .needle = "exceeds limit",
        },
        .{
            .args = &.{ "test_repeat", "3", "1", "", "a.zig", "bin" },
            .needle = "filter must not be empty",
        },
        .{
            .args = &.{ "test_repeat", "3", "0" },
            .needle = "usage:",
        },
        .{
            .args = &.{ "test_repeat", "3", "0", "a.zig" },
            .needle = "usage:",
        },
    };
    for (bad_cases) |case| {
        var buf: [512]u8 = undefined;
        var out: Io.Writer = .fixed(&buf);
        const code = try report(arena, io, case.args, null, &out);
        try std.testing.expectEqual(@as(u8, 2), code);
        try std.testing.expect(std.mem.find(u8, out.buffered(), case.needle) != null);
    }
}

test "test_repeat: parse_metadata refuses an out-of-bounds name offset" {
    var buffer: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    var server: std.zig.Server = .{ .in = undefined, .out = &w };
    try server.serveTestMetadata(.{
        .names = &.{9},
        .expected_panic_msgs = &.{0},
        .string_bytes = "\x00a\x00",
    });
    const body = w.buffered()[@sizeOf(InMessage.Header)..];
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectError(error.BadTestName, parse_metadata(arena_state.allocator(), body));
}
