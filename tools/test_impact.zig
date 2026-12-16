//! Test roots for a lane. The full gate does not use this selector.
const std = @import("std");

pub const Root = enum { server, client, tui, ymui, app, gui, tools };
pub const Roots = std.EnumSet(Root);

/// Pure-leaf inner-loop server test steps that compile in ~12-20 s without the full server graph.
pub const LeafStep = enum {
    test_server_lua,
    test_server_foundation,
    test_server_providers,
    test_server_syntax,
};
pub const LeafSteps = std.EnumSet(LeafStep);
/// Result of resolving `-Dbase=BASE` during build configuration. An empty diff is deferred to the
/// `test_impact` step so `diff_lint` and `verify_table` can run on a clean HEAD.
pub const Selection = union(enum) {
    roots: Roots,
    empty_diff: []const u8,
};

const DIFF_BYTES_MAX = 1_000_000; // std.Build.run's stdout limit.

pub fn from_diff(paths: []const u8) error{ EmptyDiff, BadDiff, DiffTooLarge }!Roots {
    if (paths.len == 0) return error.EmptyDiff;
    if (paths.len > DIFF_BYTES_MAX) return error.DiffTooLarge;
    if (paths[paths.len - 1] != 0) return error.BadDiff;
    var names = std.mem.splitScalar(u8, paths[0 .. paths.len - 1], 0);
    var roots: Roots = .empty;
    while (names.next()) |name| {
        if (name.len == 0) return error.BadDiff;
        roots.setUnion(path_roots(name));
    }
    return roots;
}

pub fn path_roots(path: []const u8) Roots {
    const exact = std.StaticStringMap(Roots).initComptime(.{
        .{ "docs/configuration.md", Roots.initMany(&.{ .server, .tools }) },
        .{ "server/src/zip_pack.zig", Roots.full }, // release tool
        .{ "server/tests/gui_state.zig", Roots.initOne(.gui) },
        .{ "shared/io_threaded.zig", Roots.initOne(.gui) },
        .{ "shared/native_subscription.zig", Roots.initMany(&.{ .app, .gui }) },
        .{ "tools/test_impact.zig", Roots.full },
    });
    if (exact.get(path)) |roots| return roots;
    for ([_][]const u8{
        "server/src/wire/", "server/src/settings/", "server/src/store/",
        "ui/tui/oneshot",
    }) |prefix| if (std.mem.startsWith(u8, path, prefix)) return .full;
    if (std.mem.find(u8, std.fs.path.basename(path), "wire") != null) return .full;
    for ([_]struct { []const u8, Roots }{
        .{ "server/src/", .initOne(.server) },
        .{ "server/tests/", .initOne(.server) },
        .{ "tools/", .initOne(.tools) },
        .{ "ui/client/", .initMany(&.{ .client, .tui, .ymui, .app, .gui, .tools }) },
        .{ "ui/tui/", .initOne(.tui) },
        .{ "ui/ymui/", .initMany(&.{ .ymui, .app, .gui }) },
        .{ "ui/app/", .initMany(&.{ .app, .gui }) },
        .{ "ui/gui/", .initOne(.gui) },
    }) |rule| if (std.mem.startsWith(u8, path, rule[0])) return rule[1];
    return .full;
}

/// Returns the fast leaf server test step that covers `path`, if any.
pub fn leaf_step_for_path(path: []const u8) ?LeafStep {
    const exact = std.StaticStringMap(LeafStep).initComptime(.{
        .{ "server/src/script.zig", .test_server_lua },
        .{ "server/src/test_lua.zig", .test_server_lua },
        .{ "server/src/clock.zig", .test_server_foundation },
        .{ "server/src/zip_pack.zig", .test_server_foundation },
        .{ "server/src/test_foundation.zig", .test_server_foundation },
        .{ "server/src/test_providers.zig", .test_server_providers },
        .{ "server/src/test_syntax.zig", .test_server_syntax },
    });
    if (exact.get(path)) |step| return step;
    for ([_]struct { []const u8, LeafStep }{
        .{ "server/src/lua/", .test_server_lua },
        .{ "server/src/regex/", .test_server_lua },
        .{ "server/src/wire/", .test_server_foundation },
        .{ "server/src/store/", .test_server_foundation },
        .{ "server/src/spend/", .test_server_foundation },
        .{ "server/src/vault/", .test_server_foundation },
        .{ "server/src/platform/", .test_server_foundation },
        .{ "server/src/process/", .test_server_foundation },
        .{ "server/src/loop/", .test_server_foundation },
        .{ "server/src/catalog/", .test_server_foundation },
        .{ "server/src/providers/", .test_server_providers },
        .{ "server/src/syntax/", .test_server_syntax },
    }) |rule| if (std.mem.startsWith(u8, path, rule[0])) return rule[1];
    return null;
}

/// True when `path` is a leaf test root or `*_test.zig` covered solely by its leaf test binary.
pub fn is_leaf_test_file(path: []const u8) bool {
    if (leaf_step_for_path(path) == null) return false;
    const base = std.fs.path.basename(path);
    return std.mem.startsWith(u8, base, "test_") or std.mem.endsWith(u8, base, "_test.zig");
}
/// Git emits the old and new names as a deletion and an addition with --no-renames.
/// This avoids a similarity threshold and keeps tabs and newlines as filename bytes.
pub fn changed_roots(b: *std.Build, base: []const u8) Selection {
    if (base.len == 0 or base[0] == '-') std.process.fatal("invalid -Dbase", .{});
    b.graph.poisonCache(); // HEAD and BASE can both move between identical build commands.
    const base_sha = revision(b, base);
    const head_sha = revision(b, "HEAD");
    const range = b.fmt("{s}...{s}", .{ base_sha, head_sha });
    const paths = b.run(&.{ "git", "diff", "--no-renames", "--name-only", "-z", range, "--" });
    const roots = from_diff(paths) catch |err| switch (err) {
        error.EmptyDiff => return .{ .empty_diff = range },
        error.BadDiff, error.DiffTooLarge => std.process.fatal("{s}: {t}", .{ range, err }),
    };
    std.log.info("test_impact {s}", .{range});
    var names = std.mem.tokenizeScalar(u8, paths, 0);
    while (names.next()) |name| std.log.info("  {q}", .{name});
    var it = roots.iterator();
    while (it.next()) |root| std.log.info("  test_{t}", .{root});
    return .{ .roots = roots };
}

fn revision(b: *std.Build, ref: []const u8) []const u8 {
    const sha = b.run(&.{ "git", "rev-parse", "--verify", "--end-of-options", b.fmt(
        "{s}^{{commit}}",
        .{ref},
    ) });
    return std.mem.trimEnd(u8, sha, "\r\n");
}

/// The binary's root file, not an input path. New full-gate binaries must get a lane.
fn binary_root(path: []const u8) Root {
    const exact = std.StaticStringMap(Root).initComptime(.{
        .{ "server/src/root.zig", .server },
        .{ "server/tests/gui_state.zig", .gui },
        .{ "shared/io_threaded.zig", .gui },
        .{ "shared/pty.zig", .server },
        .{ "shared/safe_root.zig", .tools },
        .{ "shared/Version.zig", .tools },
        .{ "shared/vt/root.zig", .tui },
    });
    if (exact.get(path)) |root| return root;
    for ([_]struct { []const u8, Root }{
        .{ "tools/", .tools },
        .{ "ui/client/", .client },
        .{ "ui/tui/", .tui },
        .{ "ui/ymui/", .ymui },
        .{ "ui/app/", .app },
        .{ "ui/gui/", .gui },
    }) |rule| if (std.mem.startsWith(u8, path, rule[0])) return rule[1];
    std.process.fatal("test_impact: unknown test root {s}", .{path});
}

/// Root selection changes dependencies, not the full gate's addTest or fixture options.
pub fn attach(
    b: *std.Build,
    step: *std.Build.Step,
    runs: []const *std.Build.Step.Run,
    selected: Roots,
    driver: *std.Build.Step.Compile,
    filters: []const []const u8,
) void {
    attach_filtered(b, step, runs, selected, driver, filters);
}

/// Attach `runs` directly when `filters` is empty, or through the runtime filter driver otherwise.
pub fn attach_runs(
    b: *std.Build,
    step: *std.Build.Step,
    runs: []const *std.Build.Step.Run,
    driver: *std.Build.Step.Compile,
    filters: []const []const u8,
) void {
    attach_filtered(b, step, runs, null, driver, filters);
}

fn attach_filtered(
    b: *std.Build,
    step: *std.Build.Step,
    runs: []const *std.Build.Step.Run,
    selected: ?Roots,
    driver: *std.Build.Step.Compile,
    filters: []const []const u8,
) void {
    const filtered = if (filters.len != 0) b.addRunArtifact(driver) else null;
    if (filtered) |run| {
        run.addArg(b.fmt("{d}", .{filters.len}));
        run.addArgs(filters);
        run.setCwd(b.path("."));
        step.dependOn(&run.step);
    }
    for (runs) |run| {
        const compile = run.producer.?;
        const path = compile.root_module.root_source_file.?.getDisplayName();
        if (selected) |roots| {
            if (!roots.contains(binary_root(path))) continue;
        }
        if (filtered) |check| {
            // Ask the standard runner for the names compiled into this exact artifact.
            // This step depends only on the test binary, so filter changes reuse its output.
            const query = b.addRunFile(compile.getEmittedBin());
            query.addArg("--listen=-");
            var bytes: [2 * @sizeOf(std.zig.Client.Message.Header)]u8 = undefined;
            var out = std.Io.Writer.fixed(&bytes);
            const client: std.zig.Client = .{ .in = undefined, .out = &out };
            client.serveBodylessMessage(.query_test_metadata) catch unreachable;
            client.serveBodylessMessage(.exit) catch unreachable;
            query.setStdIn(.{ .bytes = b.dupe(out.buffered()) });
            query.expectExitCode(0);
            query.stdio_limit = .limited(METADATA_BYTES_MAX);
            check.addFileArg(query.captureStdOut(.{}));
            check.addArtifactArg(compile);
            check.addArg(path);
        } else {
            step.dependOn(&run.step);
        }
    }
}

const METADATA_BYTES_MAX = 16 * 1024 * 1024;
const BODY_BYTES_MAX = 64 * 1024 * 1024;
const FILTERS_MAX = 128;
const BINARIES_MAX = 128;
const TESTS_MAX = 100_000;
const SKIPPED_MAX = 1024;
const STARTS_MAX = 64;

const BinaryPlan = struct {
    tests_len: u32,
    names: []const u32,
    string_bytes: []const u8,
    matched: []const u32,

    fn name_at(self: BinaryPlan, index: u32) []const u8 {
        return std.mem.sliceTo(self.string_bytes[self.names[index]..], 0);
    }
};

const RunTotals = struct {
    passed: u32 = 0,
    skipped: u32 = 0,
    failed: u32 = 0,
    crashed: u32 = 0,
    leaks: u32 = 0,
    logged_errors: u32 = 0,

    fn bad(self: RunTotals) bool {
        return self.failed + self.crashed + self.leaks + self.logged_errors > 0;
    }
};

pub fn main(init: std.process.Init) u8 {
    return run_filtered(init) catch |err| std.process.fatal("test_impact: {t}", .{err});
}

fn run_filtered(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) return error.ExpectedFilterCount;
    const count = try std.fmt.parseUnsigned(usize, args[1], 10);
    if (count == 0 or count > FILTERS_MAX or args.len - 2 < count) return error.BadFilterCount;
    const filters = args[2..][0..count];
    for (filters) |filter| if (filter.len == 0) return error.EmptyFilter;
    const triples = args[2 + count ..];
    if (triples.len % 3 != 0 or triples.len / 3 > BINARIES_MAX) return error.BadBinaryCount;
    const binary_count = triples.len / 3;
    var found: [FILTERS_MAX]bool = @splat(false);
    const plans = try arena.alloc(BinaryPlan, binary_count);
    const io = init.io;
    for (0..binary_count) |i| {
        const metadata = try std.Io.Dir.cwd().readFileAlloc(
            io,
            triples[3 * i],
            arena,
            .limited(METADATA_BYTES_MAX),
        );
        plans[i] = try plan_matches(arena, metadata, filters, found[0..count]);
    }
    // Check the union first: even a valid first filter must not mask a typo in the second.
    for (filters, found[0..count]) |filter, exists| {
        if (!exists) std.process.fatal("no selected test matches {q}", .{filter});
    }
    const safe_root = @import("safe_root");
    var isolated = try safe_root.IsolatedRoot.create_private(init.gpa, io);
    defer isolated.deinit(init.gpa, io);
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
    const zig_cache = init.environ_map.get("ZIG_GLOBAL_CACHE_DIR") orelse blk: {
        try std.Io.Dir.cwd().createDirPath(io, ".zig-cache/test-zig-global");
        break :blk try std.Io.Dir.cwd().realPathFileAlloc(io, ".zig-cache/test-zig-global", arena);
    };
    extra_buf[extra_len] = .{ .name = "ZIG_GLOBAL_CACHE_DIR", .value = zig_cache };
    extra_len += 1;
    extra_buf[extra_len] = .{ .name = "GIT_CONFIG_NOSYSTEM", .value = "1" };
    extra_len += 1;
    extra_buf[extra_len] = .{ .name = "GIT_TERMINAL_PROMPT", .value = "0" };
    extra_len += 1;
    var env_cfg = isolated.env();
    if (init.environ_map.get("PATH")) |path| env_cfg.path = path;
    env_cfg.extra_env = extra_buf[0..extra_len];
    var stderr_buf: [4096]u8 = undefined;
    var stderr_file = std.Io.File.stderr().writer(io, &stderr_buf);
    const err_out = &stderr_file.interface;

    var any_failed = false;
    for (plans, 0..) |plan, i| {
        if (plan.matched.len == 0) continue;
        const bin = triples[3 * i + 1];
        const label = triples[3 * i + 2];
        std.log.info("{s}", .{label});
        const totals = try run_binary_filtered(arena, io, bin, plan, env_cfg, err_out);
        const bad_count = totals.failed + totals.crashed + totals.leaks + totals.logged_errors;
        if (totals.skipped == 0 and bad_count == 0) {
            try err_out.print("All {d} tests passed.\n", .{totals.passed});
        } else {
            try err_out.print(
                "{d} passed; {d} skipped; {d} failed.\n",
                .{ totals.passed, totals.skipped, bad_count },
            );
        }
        try err_out.flush();
        if (totals.bad()) any_failed = true;
    }
    return @intFromBool(any_failed);
}

fn run_binary_filtered(
    arena: std.mem.Allocator,
    io: std.Io,
    bin: []const u8,
    plan: BinaryPlan,
    env_cfg: @import("safe_root").IsolatedEnv,
    err_out: *std.Io.Writer,
) !RunTotals {
    const safe_root = @import("safe_root");
    const InMessage = std.zig.Server.Message;
    var totals: RunTotals = .{};
    var pos: usize = 0;
    var starts: u32 = 0;

    while (pos < plan.matched.len) : (starts += 1) {
        if (starts == STARTS_MAX) return error.TooManyCrashes;
        var child = try safe_root.spawn_isolated(arena, io, env_cfg, .{
            .argv = &.{ bin, "--listen=-" },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .inherit,
        });
        defer child.kill(io);

        var in_buffer: [64 * 1024]u8 = undefined;
        var request_buffer: [64]u8 = undefined;
        var child_out: std.Io.File.Reader = .initStreaming(child.stdout.?, io, &in_buffer);
        var child_in: std.Io.File.Writer = .initStreaming(child.stdin.?, io, &request_buffer);
        const client: std.zig.Client = .{
            .in = &child_out.interface,
            .out = &child_in.interface,
        };
        var small: [256]u8 = undefined;

        try client.serveBodylessMessage(.query_test_metadata);
        const metadata_body = try receive_message(arena, client, .test_metadata, &small);
        var meta_reader: std.Io.Reader = .fixed(metadata_body);
        const meta_hdr = try meta_reader.takeStruct(InMessage.TestMetadata, .little);
        if (meta_hdr.tests_len != plan.tests_len) return error.TestCountChanged;

        var crashed = false;
        while (pos < plan.matched.len) : (pos += 1) {
            const index = plan.matched[pos];
            const name = plan.name_at(index);
            try err_out.print("{d}/{d} {s}...", .{ pos + 1, plan.matched.len, name });
            try err_out.flush();
            try client.serveRunTest(index);
            const body = receive_message(
                arena,
                client,
                .test_results,
                &small,
            ) catch |err| switch (err) {
                error.EndOfStream, error.ReadFailed => {
                    try err_out.writeAll("FAIL (TestCrashed)\n");
                    try err_out.flush();
                    totals.crashed += 1;
                    pos += 1;
                    crashed = true;
                    break;
                },
                else => |e| return e,
            };
            var r: std.Io.Reader = .fixed(body);
            const results = try r.takeStruct(InMessage.TestResults, .little);
            if (results.index != index) return error.WrongTestIndex;
            const has_leak = results.flags.leak_count > 0;
            const has_log_err = results.flags.log_err_count > 0;
            switch (results.flags.status) {
                .pass => {
                    if (has_leak) {
                        totals.leaks += 1;
                        try err_out.writeAll("FAIL (MemoryLeak)\n");
                    } else if (has_log_err) {
                        totals.logged_errors += 1;
                        try err_out.writeAll("FAIL (LoggedError)\n");
                    } else {
                        totals.passed += 1;
                        try err_out.writeAll("OK\n");
                    }
                },
                .skip => {
                    totals.skipped += 1;
                    try err_out.writeAll("SKIP\n");
                },
                .fail => {
                    totals.failed += 1;
                    if (has_leak) totals.leaks += 1;
                    if (has_log_err) totals.logged_errors += 1;
                    try err_out.writeAll("FAIL (TestFailed)\n");
                },
            }
            try err_out.flush();
        }
        if (!crashed) try client.serveBodylessMessage(.exit);
        child.stdin.?.close(io);
        child.stdin = null;
        const term = try child.wait(io);
        if (!crashed and !term.eql(.success)) return error.UnexpectedTestExit;
    }
    return totals;
}

fn receive_message(
    arena: std.mem.Allocator,
    client: std.zig.Client,
    want: std.zig.Server.Message.Tag,
    small: []u8,
) ![]const u8 {
    for (0..SKIPPED_MAX) |_| {
        const header = try client.receiveMessage();
        if (header.bytes_len > BODY_BYTES_MAX) return error.MessageTooLarge;
        if (header.tag == want) {
            const buf = if (header.bytes_len <= small.len)
                small[0..header.bytes_len]
            else
                try arena.alloc(u8, header.bytes_len);
            try client.in.readSliceAll(buf);
            return buf;
        }
        try client.in.discardAll(header.bytes_len);
    }
    return error.TooManyMessages;
}

/// std.zig.Server.serveTestMetadata writes offsets, expected panics and a NUL name table.
fn plan_matches(
    arena: std.mem.Allocator,
    bytes: []const u8,
    filters: []const []const u8,
    found: []bool,
) !BinaryPlan {
    const Message = std.zig.Server.Message;
    var in = std.Io.Reader.fixed(bytes);
    const version = try in.takeStruct(Message.Header, .little);
    if (version.tag != .zig_version) return error.BadMetadata;
    try in.discardAll(version.bytes_len);
    const msg = try in.takeStruct(Message.Header, .little);
    if (msg.tag != .test_metadata or msg.bytes_len != in.bufferedLen()) return error.BadMetadata;
    const header = try in.takeStruct(Message.TestMetadata, .little);
    if (header.tests_len > TESTS_MAX) return error.TooManyTests;
    const names = try arena.alloc(u32, header.tests_len);
    for (names) |*offset| offset.* = try in.takeInt(u32, .little);
    try in.discardAll64(@as(u64, header.tests_len) * @sizeOf(u32));
    if (header.string_bytes_len != in.bufferedLen()) return error.BadMetadata;
    const string_bytes = in.buffered();

    var matched: std.ArrayList(u32) = .empty;
    for (names, 0..) |offset, idx| {
        if (offset >= string_bytes.len) return error.BadMetadata;
        const name = std.mem.sliceTo(string_bytes[offset..], 0);
        if (mark_matches(name, filters, found)) {
            try matched.append(arena, @intCast(idx));
        }
    }
    return .{
        .tests_len = header.tests_len,
        .names = names,
        .string_bytes = string_bytes,
        .matched = matched.items,
    };
}

fn mark_matches(name: []const u8, filters: []const []const u8, found: []bool) bool {
    var selected = false;
    for (filters, found) |filter, *hit| {
        if (std.mem.find(u8, name, filter) != null) {
            hit.* = true;
            selected = true;
        }
    }
    return selected;
}

test "test impact: one matching filter cannot hide a second missing name" {
    const filters: []const []const u8 = &.{ "actual case", "missing" };
    var found: [2]bool = @splat(false);
    try std.testing.expect(!mark_matches("root.test_0", filters, &found));
    try std.testing.expect(mark_matches("root.test.actual case", filters, &found));
    try std.testing.expectEqualSlices(bool, &.{ true, false }, &found);
}

test "test impact: plan_matches collects matching test indices in metadata order" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Message = std.zig.Server.Message;

    const strings = "a.test.alpha\x00a.test.beta\x00a.test.gamma\x00";
    const offsets = [_]u32{ 0, 13, 25 };
    const panics = [_]u32{ 0, 0, 0 };

    var buf: std.Io.Writer.Allocating = .init(arena);
    const w = &buf.writer;
    try w.writeStruct(Message.Header{ .tag = .zig_version, .bytes_len = 6 }, .little);
    try w.writeAll("0.17.1");
    const meta_len: u32 = @intCast(
        @sizeOf(Message.TestMetadata) + offsets.len * 4 + panics.len * 4 + strings.len,
    );
    try w.writeStruct(Message.Header{ .tag = .test_metadata, .bytes_len = meta_len }, .little);
    try w.writeStruct(Message.TestMetadata{
        .tests_len = offsets.len,
        .string_bytes_len = strings.len,
    }, .little);
    for (offsets) |off| try w.writeInt(u32, off, .little);
    for (panics) |off| try w.writeInt(u32, off, .little);
    try w.writeAll(strings);

    const filters: []const []const u8 = &.{ "gamma", "alpha" };
    var found: [2]bool = @splat(false);
    const plan = try plan_matches(arena, buf.written(), filters, &found);
    try std.testing.expectEqual(@as(u32, 3), plan.tests_len);
    try std.testing.expectEqualSlices(u32, &.{ 0, 2 }, plan.matched);
    try std.testing.expectEqualSlices(bool, &.{ true, true }, &found);
    try std.testing.expectEqualStrings("a.test.alpha", plan.name_at(0));
    try std.testing.expectEqualStrings("a.test.gamma", plan.name_at(2));
}
fn expect_roots(paths: []const u8, expected: Roots) !void {
    try std.testing.expectEqual(expected, try from_diff(paths));
}

test "test impact: server and TUI changes omit unrelated roots" {
    try expect_roots("server/src/runner/process.zig\x00", .initOne(.server));
    try expect_roots("ui/tui/screen.zig\x00", .initOne(.tui));
}

test "test impact: embedded configuration selects the server and doc tools" {
    try expect_roots("docs/configuration.md\x00", .initMany(&.{ .server, .tools }));
}

test "test impact: rename includes the deleted and added paths without quoting" {
    try expect_roots("server/src/old\nname.zig\x00ui/tui/new name.zig\x00", .initMany(&.{
        .server, .tui,
    }));
}

test "test impact: unknown, shared and wire changes broaden the union" {
    for ([_][]const u8{
        "unowned/new\x00",
        "build.zig\x00",
        "shared/store.zig\x00",
        "docs/api/schema-v1.json\x00",
        "server/src/wire/event.zig\x00",
        "ui/client/wire.zig\x00",
        "tools/test_impact.zig\x00",
    }) |path| try expect_roots(path, .full);
    try expect_roots("ui/tui/screen.zig\x00unknown\x00", .full);
    try expect_roots(
        "ui/client/client.zig\x00",
        .initMany(&.{ .client, .tui, .ymui, .app, .gui, .tools }),
    );
    try expect_roots("ui/gui/main.zig\x00", .initOne(.gui));
    try expect_roots("ui/ymui/root.zig\x00", .initMany(&.{ .ymui, .app, .gui }));
}

test "test impact: empty and truncated diffs cannot give a green lane" {
    try std.testing.expectError(error.EmptyDiff, from_diff(""));
    try std.testing.expectError(error.BadDiff, from_diff("ui/tui/screen.zig"));
}

test "test impact: leaf steps classify fast server roots and test-only leaf edits" {
    try std.testing.expectEqual(
        @as(?LeafStep, .test_server_lua),
        leaf_step_for_path("server/src/lua/eval.zig"),
    );
    try std.testing.expectEqual(
        @as(?LeafStep, .test_server_lua),
        leaf_step_for_path("server/src/regex/pike.zig"),
    );
    try std.testing.expectEqual(
        @as(?LeafStep, .test_server_foundation),
        leaf_step_for_path("server/src/vault/crypto.zig"),
    );
    try std.testing.expectEqual(
        @as(?LeafStep, .test_server_providers),
        leaf_step_for_path("server/src/providers/anthropic.zig"),
    );
    try std.testing.expectEqual(
        @as(?LeafStep, .test_server_syntax),
        leaf_step_for_path("server/src/syntax/highlight.zig"),
    );
    try std.testing.expectEqual(
        @as(?LeafStep, null),
        leaf_step_for_path("server/src/agent/agent.zig"),
    );
    try std.testing.expect(is_leaf_test_file("server/src/lua/eval_test.zig"));
    try std.testing.expect(is_leaf_test_file("server/src/test_lua.zig"));
    try std.testing.expect(!is_leaf_test_file("server/src/lua/eval.zig"));
}
