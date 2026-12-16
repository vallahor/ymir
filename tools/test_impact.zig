//! Test roots for a lane. The full gate does not use this selector.
const std = @import("std");

pub const Root = enum { server, client, tui, ymui, app, gui, tools };
pub const Roots = std.EnumSet(Root);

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
        if (!selected.contains(binary_root(path))) continue;
        if (filtered) |check| {
            // Ask the standard runner for the names compiled into this exact artifact.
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
const OUTPUT_BYTES_MAX = 64 * 1024 * 1024;
const ROOT_TIMEOUT_SECONDS = 3600;
const FILTERS_MAX = 128;
const BINARIES_MAX = 128;

pub fn main(init: std.process.Init) u8 {
    return run_filtered(init) catch |err| std.process.fatal("test_impact: {t}", .{err});
}

fn run_filtered(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) return error.ExpectedFilterCount;
    const count = try std.fmt.parseUnsigned(usize, args[1], 10);
    if (count == 0 or count > FILTERS_MAX or args.len - 2 < count) return error.BadFilterCount;
    const filters = args[2..][0..count];
    for (filters) |filter| if (filter.len == 0) return error.EmptyFilter;
    const triples = args[2 + count ..];
    if (triples.len % 3 != 0 or triples.len / 3 > BINARIES_MAX) return error.BadBinaryCount;
    var found: [FILTERS_MAX]bool = @splat(false);
    var selected: [BINARIES_MAX]bool = @splat(false);
    const io = init.io;
    const gpa = init.gpa;
    for (0..triples.len / 3) |i| {
        const metadata = try std.Io.Dir.cwd().readFileAlloc(
            io,
            triples[3 * i],
            gpa,
            .limited(METADATA_BYTES_MAX),
        );
        defer gpa.free(metadata);
        selected[i] = try matches(metadata, filters, found[0..count]);
    }
    // Check the union first: even a valid first filter must not mask a typo in the second.
    for (filters, found[0..count]) |filter, exists| {
        if (!exists) std.process.fatal("no selected test matches {q}", .{filter});
    }
    const safe_root = @import("safe_root");
    var isolated = try safe_root.IsolatedRoot.create_private(gpa, io);
    defer isolated.deinit(gpa, io);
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
    var env_cfg = isolated.env();
    if (init.environ_map.get("PATH")) |path| env_cfg.path = path;
    env_cfg.extra_env = extra_buf[0..extra_len];

    for (selected[0 .. triples.len / 3], 0..) |run, i| {
        if (!run) continue;
        std.log.info("{s}", .{triples[3 * i + 2]});
        const result = try safe_root.run_isolated(gpa, io, env_cfg, .{
            .argv = &.{triples[3 * i + 1]},
            .stdout_limit = .limited(OUTPUT_BYTES_MAX),
            .stderr_limit = .limited(OUTPUT_BYTES_MAX),
            .timeout = .{ .duration = .{
                .clock = .awake,
                .raw = .fromSeconds(ROOT_TIMEOUT_SECONDS),
            } },
        });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        try std.Io.File.stdout().writeStreamingAll(io, result.stdout);
        try std.Io.File.stderr().writeStreamingAll(io, result.stderr);
        switch (result.term) {
            .exited => |code| if (code != 0) return code,
            else => return error.TestCrashed,
        }
    }
    return 0;
}

/// std.zig.Server.serveTestMetadata writes offsets, expected panics and a NUL name table.
fn matches(bytes: []const u8, filters: []const []const u8, found: []bool) !bool {
    const Message = std.zig.Server.Message;
    var in = std.Io.Reader.fixed(bytes);
    const version = try in.takeStruct(Message.Header, .little);
    if (version.tag != .zig_version) return error.BadMetadata;
    try in.discardAll(version.bytes_len);
    const msg = try in.takeStruct(Message.Header, .little);
    if (msg.tag != .test_metadata or msg.bytes_len != in.bufferedLen()) return error.BadMetadata;
    const header = try in.takeStruct(Message.TestMetadata, .little);
    try in.discardAll64(@as(u64, header.tests_len) * 2 * @sizeOf(u32));
    if (header.string_bytes_len != in.bufferedLen()) return error.BadMetadata;
    var names = std.mem.tokenizeScalar(u8, in.buffered(), 0);
    var selected = false;
    while (names.next()) |name| selected = mark_matches(name, filters, found) or selected;
    return selected;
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
