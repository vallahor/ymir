//! Times each test of the test binaries alone, through the test runner protocol that
//! `zig build test` uses, and prints the slowest tests and each binary's totals.
//!
//!   test_times COUNT LABEL BIN [LABEL BIN ...]
//!
//! COUNT is the number of slowest tests printed. Each BIN runs with `--listen=-` from the current
//! folder, one test at a time, like the build runner runs it; its stderr is dropped. A crash
//! counts against the running test, and the binary starts again at the next test. Exit 0 when
//! every test passes or skips, 1 when a test fails, crashes, leaks or logs an error, 2 on a
//! usage error.
const std = @import("std");
const safe_root = @import("safe_root");
const Io = std.Io;
const InMessage = std.zig.Server.Message;

/// The most LABEL BIN pairs.
const BINARIES_MAX = 64;
/// The most tests of one binary.
const TESTS_MAX = 100_000;
/// The largest message body read from a test binary (the names of all its tests).
const BODY_BYTES_MAX = 64 * 1024 * 1024;
/// The most other messages before the awaited one.
const SKIPPED_MAX = 1024;
/// The most starts of one binary: the first, then one after each crash.
const STARTS_MAX = 64;

const Status = enum { pass, skip, fail, crash };

/// One test: its binary, its name (an offset in that binary's names) and its time.
const Timing = struct {
    ns: u64,
    name: u32,
    binary: u8,
    status: Status,
};

const Totals = struct {
    tests: u32 = 0,
    pass: u32 = 0,
    skip: u32 = 0,
    fail: u32 = 0,
    crash: u32 = 0,
    leaks: u32 = 0,
    logged_errors: u32 = 0,
    ns: u64 = 0,

    fn bad(totals: Totals) bool {
        return totals.fail + totals.crash + totals.leaks + totals.logged_errors > 0;
    }
};

const Metadata = struct {
    /// Per test, the offset of its zero-terminated name in `string_bytes`.
    names: []const u32,
    string_bytes: []const u8,
};

pub fn main(init: std.process.Init) !u8 {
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

fn report(
    arena: std.mem.Allocator,
    io: Io,
    args: []const [:0]const u8,
    environ: *const std.process.Environ.Map,
    out: *Io.Writer,
) !u8 {
    const usage = "usage: test_times COUNT LABEL BIN [LABEL BIN ...]\n";
    if (args.len < 4 or (args.len - 2) % 2 != 0) {
        try out.writeAll(usage);
        return 2;
    }
    const count = std.fmt.parseUnsigned(u32, args[1], 10) catch {
        try out.writeAll(usage);
        return 2;
    };
    const binaries = (args.len - 2) / 2;
    if (binaries > BINARIES_MAX) {
        try out.print("test_times: more than {d} binaries\n", .{BINARIES_MAX});
        return 2;
    }

    var isolated = try safe_root.IsolatedRoot.create_private(arena, io);
    defer isolated.deinit(arena, io);
    var extra_buf: [7]safe_root.EnvPair = undefined;
    var extra_len: usize = 0;
    for ([_][]const u8{
        "YMIR_FFF_LIB",
        "YMIR_TEST_CHATGPT_PACKAGE",
        "YMIR_TEST_CLAUDE_PACKAGE",
        "YMIR_TEST_CLAUDE_FIXTURES",
    }) |key| {
        if (environ.get(key)) |value| {
            extra_buf[extra_len] = .{ .name = key, .value = value };
            extra_len += 1;
        }
    }
    const zig_cache = environ.get("ZIG_GLOBAL_CACHE_DIR") orelse blk: {
        try Io.Dir.cwd().createDirPath(io, ".zig-cache/test-zig-global");
        break :blk try Io.Dir.cwd().realPathFileAlloc(io, ".zig-cache/test-zig-global", arena);
    };
    extra_buf[extra_len] = .{ .name = "ZIG_GLOBAL_CACHE_DIR", .value = zig_cache };
    extra_len += 1;
    extra_buf[extra_len] = .{ .name = "GIT_CONFIG_NOSYSTEM", .value = "1" };
    extra_len += 1;
    extra_buf[extra_len] = .{ .name = "GIT_TERMINAL_PROMPT", .value = "0" };
    extra_len += 1;
    var env_cfg = isolated.env();
    if (environ.get("PATH")) |path| env_cfg.path = path;
    env_cfg.extra_env = extra_buf[0..extra_len];
    var timings: std.ArrayList(Timing) = .empty;
    var names: [BINARIES_MAX][]const u8 = undefined;
    var totals: [BINARIES_MAX]Totals = @splat(.{});
    for (0..binaries) |i| {
        const bin = args[3 + 2 * i];
        const metadata = try time_binary(
            arena,
            io,
            bin,
            @intCast(i),
            env_cfg,
            &timings,
            &totals[i],
        );
        names[i] = metadata.string_bytes;
    }

    std.mem.sort(Timing, timings.items, {}, slower);
    const shown = @min(count, timings.items.len);
    try out.print("slowest {d} of {d} tests:\n", .{ shown, timings.items.len });
    for (timings.items[0..shown]) |timing| {
        const name = std.mem.sliceTo(names[timing.binary][timing.name..], 0);
        const label = args[2 + 2 * @as(usize, timing.binary)];
        const ms = @as(f64, @floatFromInt(timing.ns)) / std.time.ns_per_ms;
        const mark = if (timing.status == .pass) "" else @tagName(timing.status);
        try out.print("{d:>10.1} ms  {s}  {s} {s}\n", .{ ms, label, name, mark });
    }
    try out.writeAll("per binary (the time of its tests alone):\n");
    var all: Totals = .{};
    for (totals[0..binaries], 0..) |t, i| {
        try write_totals(out, args[2 + 2 * i], t);
        all.tests += t.tests;
        all.pass += t.pass;
        all.skip += t.skip;
        all.fail += t.fail;
        all.crash += t.crash;
        all.leaks += t.leaks;
        all.logged_errors += t.logged_errors;
        all.ns += t.ns;
    }
    try write_totals(out, "all", all);
    return if (all.bad()) 1 else 0;
}

fn slower(_: void, a: Timing, b: Timing) bool {
    return a.ns > b.ns;
}

fn write_totals(out: *Io.Writer, label: []const u8, t: Totals) Io.Writer.Error!void {
    const seconds = @as(f64, @floatFromInt(t.ns)) / std.time.ns_per_s;
    try out.print("  {s}: {d} tests: {d} pass, {d} skip, {d} fail, {d} crash, {d} leak, " ++
        "{d} logged error; {d:.1} s\n", .{
        label, t.tests, t.pass, t.skip, t.fail, t.crash, t.leaks, t.logged_errors, seconds,
    });
}

/// Runs each test of `bin` alone and appends its timing; returns the binary's test names.
fn time_binary(
    arena: std.mem.Allocator,
    io: Io,
    bin: []const u8,
    binary: u8,
    env_cfg: safe_root.IsolatedEnv,
    timings: *std.ArrayList(Timing),
    totals: *Totals,
) !Metadata {
    var metadata: ?Metadata = null;
    var next: u32 = 0;
    var starts: u32 = 0;
    while (metadata == null or next < metadata.?.names.len) : (starts += 1) {
        if (starts == STARTS_MAX) return error.TooManyCrashes;
        var child = try safe_root.spawn_isolated(arena, io, env_cfg, .{
            .argv = &.{ bin, "--listen=-" },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        defer child.kill(io);
        var in_buffer: [64 * 1024]u8 = undefined;
        var request_buffer: [64]u8 = undefined;
        var child_out: Io.File.Reader = .initStreaming(child.stdout.?, io, &in_buffer);
        var child_in: Io.File.Writer = .initStreaming(child.stdin.?, io, &request_buffer);
        const client: std.zig.Client = .{ .in = &child_out.interface, .out = &child_in.interface };
        var small: [256]u8 = undefined;

        try client.serveBodylessMessage(.query_test_metadata);
        const metadata_body = try receive(arena, client, .test_metadata, &small);
        if (metadata == null) {
            metadata = try parse_metadata(arena, metadata_body);
            totals.tests = @intCast(metadata.?.names.len);
            try timings.ensureUnusedCapacity(arena, metadata.?.names.len);
        }
        while (next < metadata.?.names.len) : (next += 1) {
            const start: Io.Timestamp = .now(io, .awake);
            try client.serveRunTest(next);
            const body = receive(arena, client, .test_results, &small) catch |err| switch (err) {
                error.EndOfStream, error.ReadFailed => {
                    totals.crash += 1;
                    add(timings, totals, binary, metadata.?.names[next], start, io, .crash);
                    next += 1;
                    break;
                },
                else => |e| return e,
            };
            var r: Io.Reader = .fixed(body);
            const results = try r.takeStruct(InMessage.TestResults, .little);
            if (results.index != next) return error.WrongTestIndex;
            const status: Status = switch (results.flags.status) {
                .pass => .pass,
                .skip => .skip,
                .fail => .fail,
            };
            switch (status) {
                .pass => totals.pass += 1,
                .skip => totals.skip += 1,
                .fail => totals.fail += 1,
                .crash => unreachable,
            }
            totals.leaks += @intFromBool(results.flags.leak_count > 0);
            totals.logged_errors += @intFromBool(results.flags.log_err_count > 0);
            add(timings, totals, binary, metadata.?.names[next], start, io, status);
        } else {
            try client.serveBodylessMessage(.exit);
        }
        child.stdin.?.close(io);
        child.stdin = null;
        _ = try child.wait(io);
    }
    return metadata.?;
}

fn add(
    timings: *std.ArrayList(Timing),
    totals: *Totals,
    binary: u8,
    name: u32,
    start: Io.Timestamp,
    io: Io,
    status: Status,
) void {
    const ns: u64 = @intCast(start.untilNow(io, .awake).nanoseconds);
    totals.ns += ns;
    timings.appendAssumeCapacity(.{ .ns = ns, .name = name, .binary = binary, .status = status });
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

test "parse_metadata reads the names that the test runner serves" {
    // no reference test: a new tool
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buffer: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    var server: std.zig.Server = .{ .in = undefined, .out = &w };
    try server.serveTestMetadata(.{
        .names = &.{ 1, 5 },
        .expected_panic_msgs = &.{ 0, 0 },
        .string_bytes = "\x00a.b\x00c.d\x00",
    });
    var r: Io.Reader = .fixed(w.buffered());
    const header = try r.takeStruct(InMessage.Header, .little);
    try std.testing.expectEqual(InMessage.Tag.test_metadata, header.tag);
    const metadata = try parse_metadata(arena, try r.take(header.bytes_len));
    try std.testing.expectEqualSlices(u32, &.{ 1, 5 }, metadata.names);
    try std.testing.expectEqualStrings("a.b", std.mem.sliceTo(metadata.string_bytes[1..], 0));
    try std.testing.expectEqualStrings("c.d", std.mem.sliceTo(metadata.string_bytes[5..], 0));
}

test "parse_metadata refuses a name outside the names" {
    // no reference test: a new tool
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
