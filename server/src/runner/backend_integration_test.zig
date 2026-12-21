//! Layer 7 integration tests for the agent backend driver, routing, discovery gating,
//! settings validation, Ymir policy ask flow over MCP, subagent steer delivery, rate-limit
//! stop without retry, subscription cost accounting, and `antigravity usage` CLI helpers.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const BackendDriver = @import("backend_driver.zig");
const agent_module = @import("agent.zig");
const claude_module = @import("claude.zig");
const backend = @import("../backend/root.zig");
const descriptor = backend.descriptor;
const products = backend.products;
const McpServer = backend.mcp_server;
const Session = backend.session;
const settings_table = @import("../settings/table.zig");
const settings_layers = @import("../settings/layers.zig");
const notes_module = @import("../agent/notes.zig");
const thinking_module = @import("../agent/thinking.zig");
const transcript = @import("../agent/transcript.zig");
const types = @import("../providers/types.zig");
const protocol = @import("../wire/protocol.zig");
const prices = @import("../spend/prices.zig");
const usage_ledger = @import("../spend/usage_ledger.zig");
const ymir_db = @import("../store/ymir_db.zig");
const Runner = @import("runner.zig");
const MessageLog = @import("message_log.zig");
const FakeClock = @import("../clock.zig").FakeClock;
const SystemClock = @import("../clock.zig").SystemClock;
const unix_socket = @import("../loop/unix_socket.zig");
const fd_module = @import("../loop/fd.zig");

const FakeChild = struct {
    gpa: Allocator,
    start_count: u32 = 0,
    stop_count: u32 = 0,
    written: std.ArrayList([]u8) = .empty,

    fn init(gpa: Allocator) FakeChild {
        return .{ .gpa = gpa };
    }

    fn deinit(self: *FakeChild) void {
        for (self.written.items) |line| self.gpa.free(line);
        self.written.deinit(self.gpa);
    }

    fn ops(self: *FakeChild) Session.ChildOps {
        return .{
            .ctx = self,
            .start_fn = start_fn,
            .write_line_fn = write_fn,
            .stop_fn = stop_fn,
        };
    }

    fn start_fn(ctx: *anyopaque, _: Session.ChildStartOptions) Session.ChildStartResult {
        const self: *FakeChild = @ptrCast(@alignCast(ctx));
        self.start_count += 1;
        return .ok;
    }

    fn write_fn(ctx: *anyopaque, line: []const u8) bool {
        const self: *FakeChild = @ptrCast(@alignCast(ctx));
        const dup = self.gpa.dupe(u8, line) catch return false;
        self.written.append(self.gpa, dup) catch {
            self.gpa.free(dup);
            return false;
        };
        return true;
    }

    fn stop_fn(ctx: *anyopaque) void {
        const self: *FakeChild = @ptrCast(@alignCast(ctx));
        self.stop_count += 1;
    }
};

fn write_fake_exe(
    io: std.Io,
    dir: std.Io.Dir,
    name: []const u8,
    version_output: []const u8,
) !void {
    var buf: [256]u8 = undefined;
    const script = try std.fmt.bufPrint(&buf, "#!/bin/sh\necho \"{s}\"\n", .{version_output});
    try dir.writeFile(io, .{
        .sub_path = name,
        .data = script,
        .flags = .{ .permissions = .fromMode(0o755) },
    });
}

fn send_mcp_request(sock_path: []const u8, req_line: []const u8, gpa: Allocator) ![]u8 {
    const fd = try unix_socket.connect(sock_path);
    defer fd_module.close(fd);

    var sent: usize = 0;
    while (sent < req_line.len) {
        const rc = std.c.write(fd, req_line.ptr + sent, req_line.len - sent);
        if (rc <= 0) return error.WriteFailed;
        sent += @intCast(rc);
    }
    const nl = "\n";
    _ = std.c.write(fd, nl.ptr, 1);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var chunk: [1024]u8 = undefined;
    var pfd = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    while (true) {
        const prc = std.c.poll(&pfd, 1, 5000);
        if (prc <= 0) break;
        const rc = std.c.read(fd, &chunk, chunk.len);
        if (rc <= 0) break;
        const slice = chunk[0..@intCast(rc)];
        if (std.mem.findScalar(u8, slice, '\n')) |idx| {
            try out.appendSlice(gpa, slice[0..idx]);
            break;
        }
        try out.appendSlice(gpa, slice);
    }
    return out.toOwnedSlice(gpa);
}

// no reference test: grep for "backend_integration" in a0301b53d found no L7 backend driver tests
test "backend_integration: route selection, discovery gating, and API-key isolation" {
    const gpa = testing.allocator;
    const io = testing.io;
    var clock_state: SystemClock = .{ .io = io };
    const clock = clock_state.clock();

    // API-key providers ALWAYS resolve to native, never a backend.
    const native = BackendDriver.RouteDecision.native;
    try testing.expectEqual(native, BackendDriver.resolve_route("anthropic/claude-opus-4-6"));
    try testing.expectEqual(native, BackendDriver.resolve_route("openai/gpt-5"));
    try testing.expectEqual(native, BackendDriver.resolve_route("google/gemini-2.5-pro"));
    try testing.expectEqual(native, BackendDriver.resolve_route("custom/local-llm"));
    try testing.expectEqual(native, BackendDriver.resolve_route("bare-model"));

    // Backend providers route to their product when no native subscription plugin overrides them.
    try testing.expectEqual(
        BackendDriver.RouteDecision{ .backend = .@"claude-code" },
        BackendDriver.resolve_route("claude-code/sonnet"),
    );
    try testing.expectEqual(
        BackendDriver.RouteDecision{ .backend = .antigravity },
        BackendDriver.resolve_route("antigravity/gemini-4-neon"),
    );

    // Discovery gating: no executables found -> 0 backend models offered.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var empty_env: std.process.Environ.Map = .init(arena);
    var empty_cache: descriptor.DiscoveryCache = .init(gpa);
    defer empty_cache.deinit();
    const none_found = try BackendDriver.discovered_models(
        arena,
        io,
        clock,
        &empty_cache,
        &empty_env,
        .{},
    );
    try testing.expectEqual(@as(usize, 0), none_found.len);

    // Below-min-version binary is NOT offered; valid binary via `backends.<id>.path` IS offered.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try write_fake_exe(io, tmp.dir, "claude-old", "2.1.100 (Claude Code)");
    try write_fake_exe(io, tmp.dir, "claude-ok", "2.1.332 (Claude Code)");
    try write_fake_exe(io, tmp.dir, "agy-ok", "1.5.20");
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const claude_old = try std.fs.path.join(arena, &.{ root_path, "claude-old" });
    const claude_ok = try std.fs.path.join(arena, &.{ root_path, "claude-ok" });
    const agy_ok = try std.fs.path.join(arena, &.{ root_path, "agy-ok" });

    var old_cache: descriptor.DiscoveryCache = .init(gpa);
    defer old_cache.deinit();
    const old_rows = try BackendDriver.discovered_models(
        arena,
        io,
        clock,
        &old_cache,
        &empty_env,
        .{ .claude_code = .{ .path = claude_old } },
    );
    try testing.expectEqual(@as(usize, 0), old_rows.len);

    var ok_cache: descriptor.DiscoveryCache = .init(gpa);
    defer ok_cache.deinit();
    const both_rows = try BackendDriver.discovered_models(
        arena,
        io,
        clock,
        &ok_cache,
        &empty_env,
        .{
            .claude_code = .{ .path = claude_ok },
            .antigravity = .{ .path = agy_ok },
        },
    );
    try testing.expectEqual(
        claude_module.MODELS.len + BackendDriver.ANTIGRAVITY_MODELS.len,
        both_rows.len,
    );
}

/// A fake child that keeps the model and effort of its last start.
const StartCapture = struct {
    start_count: u32 = 0,
    model_buffer: [64]u8 = undefined,
    model_len: u32 = 0,
    effort_buffer: [16]u8 = undefined,
    effort_len: u32 = 0,

    fn ops(self: *StartCapture) Session.ChildOps {
        return .{
            .ctx = self,
            .start_fn = start_fn,
            .write_line_fn = write_fn,
            .stop_fn = stop_fn,
        };
    }

    fn start_fn(ctx: *anyopaque, options: Session.ChildStartOptions) Session.ChildStartResult {
        const self: *StartCapture = @ptrCast(@alignCast(ctx));
        if (options.model.len > self.model_buffer.len) return .{ .failed = "model too long" };
        if (options.effort.len > self.effort_buffer.len) return .{ .failed = "effort too long" };
        @memcpy(self.model_buffer[0..options.model.len], options.model);
        self.model_len = @intCast(options.model.len);
        @memcpy(self.effort_buffer[0..options.effort.len], options.effort);
        self.effort_len = @intCast(options.effort.len);
        self.start_count += 1;
        return .ok;
    }

    fn write_fn(_: *anyopaque, _: []const u8) bool {
        return true;
    }

    fn stop_fn(_: *anyopaque) void {}
};

// no reference test: Fable 5.2 is a new row of the Claude Code catalog
test "backend_integration: claude-code lists Fable 5.2 and starts it at effort high" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake_clock: FakeClock = .{ .wall = 1_700_000_000_000 };
    const clock = fake_clock.clock();
    const model = "claude-code/claude-fable-5-2";

    var named = false;
    for (claude_module.MODELS) |row| {
        if (std.mem.eql(u8, row.id, "claude-fable-5-2")) {
            try testing.expectEqualStrings("Claude Fable 5.2 (Claude Code)", row.name);
            named = true;
        }
    }
    try testing.expect(named);
    try testing.expect(agent_module.listed(&claude_module.MODELS, model));

    var child: StartCapture = .{};
    var driver = BackendDriver.init(gpa, io, clock, .{
        .product = .@"claude-code",
        .cwd = "/tmp",
        .session_id = "s_fable",
        .default_model = model,
        .thinking_level = "high",
        .test_child_ops = child.ops(),
    });
    defer driver.deinit();
    const listed = try driver.agent().models(arena);
    try testing.expect(agent_module.listed(listed, model));
    try testing.expect(try driver.agent().usable(arena, model));

    try driver.open();
    try testing.expectEqual(1, child.start_count);
    const values = try products.build_placeholder_values(arena, &products.CLAUDE_CODE, .{
        .folder = "/tmp/ymir/backends/claude-code/s_fable",
        .home = "/Users/alice",
        .model = child.model_buffer[0..child.model_len],
        .effort = child.effort_buffer[0..child.effort_len],
    });
    const argv = try descriptor.resolve_argv(arena, "claude", &products.CLAUDE_CODE, values);
    const model_at = for (argv, 0..) |token, index| {
        if (std.mem.eql(u8, token, "--model")) break index;
    } else return error.NoModelFlag;
    try testing.expectEqualStrings("claude-fable-5-2", argv[model_at + 1]);
    const effort_at = for (argv, 0..) |token, index| {
        if (std.mem.eql(u8, token, "--effort")) break index;
    } else return error.NoEffortFlag;
    try testing.expectEqualStrings("high", argv[effort_at + 1]);
}

test "backend_integration: a prewarm starts the child once; a refusal or a close starts none" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fake_clock: FakeClock = .{ .wall = 1_700_000_000_000 };
    const clock = fake_clock.clock();

    var child: StartCapture = .{};
    var driver = BackendDriver.init(gpa, io, clock, .{
        .product = .antigravity,
        .cwd = "/tmp",
        .session_id = "s_warm",
        .test_child_ops = child.ops(),
    });
    defer driver.deinit();
    try driver.prewarm();
    // A second prewarm and the first prompt's open take the same start.
    try driver.prewarm();
    try driver.open();
    try testing.expectEqual(1, child.start_count);
    driver.close();
    try testing.expect(driver.prewarm_thread == null);

    var refused_child: StartCapture = .{};
    var refused = BackendDriver.init(gpa, io, clock, .{
        .product = .antigravity,
        .cwd = "/tmp",
        .session_id = "s_refused",
        .start_refusal = "no account",
        .test_child_ops = refused_child.ops(),
    });
    defer refused.deinit();
    try refused.prewarm();
    try testing.expect(refused.prewarm_thread == null);
    try testing.expectEqual(0, refused_child.start_count);

    // A close that comes before the background open runs ends it with no start.
    var closed_child: StartCapture = .{};
    var closed = BackendDriver.init(gpa, io, clock, .{
        .product = .antigravity,
        .cwd = "/tmp",
        .session_id = "s_closed",
        .test_child_ops = closed_child.ops(),
    });
    defer closed.deinit();
    closed.stop_flag.store(true, .release);
    try closed.prewarm();
    closed.close();
    try testing.expectEqual(0, closed_child.start_count);
}

// no reference test: the Antigravity rows come from `agy models` (agy 1.5.24): one row per model,
// with the effort suffix (-low, -medium, -high, -xhigh) left to the effort selector.
test "backend_integration: antigravity model rows come from agy models, read once" {
    const gpa = testing.allocator;
    const io = testing.io;
    var clock_state: SystemClock = .{ .io = io };
    const clock = clock_state.clock();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{
        .sub_path = "agy",
        .data = @embedFile("../backend/testdata/antigravity/usage.fixture"),
        .flags = .{ .permissions = .fromMode(0o755) },
    });
    const agy = try tmp.dir.realPathFileAlloc(io, "agy", arena);
    var env: std.process.Environ.Map = .init(arena);
    try env.put("PATH", "/usr/bin:/bin");
    var cache: descriptor.DiscoveryCache = .init(gpa);
    defer cache.deinit();
    const overrides: BackendDriver.BackendOverrides = .{ .antigravity = .{ .path = agy } };
    const rows = try BackendDriver.discovered_models(arena, io, clock, &cache, &env, overrides);
    const expected = [_][2][]const u8{
        .{ "gemini-4-neon", "Gemini 4 Neon (Antigravity)" },
        .{ "gemini-4-carbon", "Gemini 4 Carbon (Antigravity)" },
        .{ "gemini-pro-orchestrator", "Orchestrator (Carbon) (Antigravity)" },
        .{ "claude-opus-5-5", "Claude Opus 5.5 (Antigravity)" },
    };
    try testing.expectEqual(expected.len, rows.len);
    for (expected, rows) |want, row| {
        try testing.expectEqualStrings("antigravity", row.provider);
        try testing.expectEqualStrings(want[0], row.id);
        try testing.expectEqualStrings(want[1], row.name);
        try testing.expectEqual(BackendDriver.ANTIGRAVITY_WINDOW, row.context_window);
    }
    // The list is read once per cache: a later call does not run agy again.
    try tmp.dir.deleteFile(io, "agy");
    const again = try BackendDriver.discovered_models(arena, io, clock, &cache, &env, overrides);
    try testing.expectEqual(expected.len, again.len);
    try testing.expectEqualStrings("claude-opus-5-5", again[3].id);
}

const model_catalog = @import("../catalog/model_catalog.zig");

/// The `initialize` reply of the fake claude: two rows and the account object that the cache
/// must never hold.
const FAKE_CLAUDE_REPLY = "{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\"," ++
    "\"request_id\":\"ymir_models\",\"response\":{\"claude_code_version\":\"2.1.336\"," ++
    "\"account\":{\"email\":\"alice@example.com\",\"organization\":\"Acme\"}," ++
    "\"models\":[{\"value\":\"default\",\"resolvedModel\":\"claude-opus-5-5\"," ++
    "\"displayName\":\"Default (recommended)\",\"supportsEffort\":true," ++
    "\"supportedEffortLevels\":[\"low\",\"medium\",\"high\",\"xhigh\",\"max\"]}," ++
    "{\"value\":\"fable\",\"resolvedModel\":\"claude-fable-5-2\",\"displayName\":\"Fable 5.2\"," ++
    "\"supportsEffort\":true,\"supportedEffortLevels\":[\"low\",\"high\"]}]}}}";

/// A fake `claude` in a temp folder: `--version` prints a version; any other start appends
/// "run" and its stdin line to `runs.log`, then answers `initialize`.
const FakeClaude = struct {
    tmp: testing.TmpDir,
    root: []const u8,
    home: []const u8,
    exe: []const u8,
    catalogs: []const u8,
    runs: []const u8,
    runner_env: []const []const u8,

    fn init(arena: Allocator) !FakeClaude {
        // skip: requires POSIX (not supported on Windows).
        if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
        const home = try std.fs.path.join(arena, &.{ root, "home" });
        const cache_dir = try std.fs.path.join(arena, &.{ home, ".cache", "claude" });
        const tmp_base = try std.fs.path.join(arena, &.{ root, "tmp" });
        try std.Io.Dir.cwd().createDirPath(testing.io, cache_dir);
        try std.Io.Dir.cwd().createDirPath(testing.io, tmp_base);
        const runs = try std.fs.path.join(arena, &.{ cache_dir, "runs.log" });
        const script = try arena.print(
            "#!/bin/sh\n" ++
                "if [ \"$1\" = \"--version\" ]; then echo '2.1.336 (Claude Code)'; exit 0; fi\n" ++
                "echo run >> '{s}'\n" ++
                "read line\n" ++
                "echo \"$line\" >> '{s}'\n" ++
                "echo '{{\"type\":\"system\",\"subtype\":\"init\"}}'\n" ++
                "echo '{s}'\n",
            .{ runs, runs, FAKE_CLAUDE_REPLY },
        );
        var file = try tmp.dir.createFile(testing.io, "claude", .{
            .permissions = .fromMode(0o755),
        });
        defer file.close(testing.io);
        try file.writeStreamingAll(testing.io, script);
        const runner_env = try arena.dupe([]const u8, &.{
            try arena.print("TMPDIR={s}", .{tmp_base}),
        });
        return .{
            .tmp = tmp,
            .root = root,
            .home = home,
            .exe = try std.fs.path.join(arena, &.{ root, "claude" }),
            .catalogs = try std.fs.path.join(arena, &.{ root, "catalogs" }),
            .runs = runs,
            .runner_env = runner_env,
        };
    }

    fn deinit(fake: *FakeClaude) void {
        fake.tmp.cleanup();
    }

    /// The number of `initialize` children that ran.
    fn run_count(fake: *const FakeClaude, arena: Allocator) !usize {
        const limit: std.Io.Limit = .limited(64 * 1024);
        const log = std.Io.Dir.cwd().readFileAlloc(testing.io, fake.runs, arena, limit) catch |err|
            switch (err) {
                error.FileNotFound => return 0,
                else => |other| return other,
            };
        return std.mem.count(u8, log, "run\n");
    }

    /// Writes a cache file with one row, fetched at `fetched_ms` by claude 2.1.336.
    fn seed_file(
        fake: *const FakeClaude,
        arena: Allocator,
        id: []const u8,
        fetched_ms: i64,
    ) !void {
        const entries = [_]model_catalog.Entry{.{ .id = id, .name = id }};
        const list: model_catalog.List = .{
            .route = "claude-code",
            .source = .claude_initialize,
            .origin = .live,
            .fetched_ms = fetched_ms,
            .version = "2.1.336",
            .key_tag = model_catalog.key_tag_of(""),
            .entries = &entries,
        };
        try model_catalog.write(testing.io, arena, fake.catalogs, &list);
    }

    fn driver(
        fake: *const FakeClaude,
        clock: @import("../clock.zig").Clock,
        child: ?Session.ChildOps,
    ) BackendDriver {
        return BackendDriver.init(testing.allocator, testing.io, clock, .{
            .product = .@"claude-code",
            .cwd = fake.root,
            .home = fake.home,
            .runner_env = fake.runner_env,
            .session_id = "s_catalog",
            .path_override = fake.exe,
            .catalogs_dir = fake.catalogs,
            .test_child_ops = child,
        });
    }
};

fn has_model(rows: []const agent_module.Model, id: []const u8) bool {
    for (rows) |row| {
        if (std.mem.eql(u8, row.id, id)) return true;
    }
    return false;
}

// no reference test: the Claude Code catalog source is new (dynamic-model-catalogs.md 1.1)
test "claude catalog: model/list shows claude-code/fable from the CLI" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake = try FakeClaude.init(arena);
    defer fake.deinit();
    var fake_clock: FakeClock = .{ .wall = 1_700_000_000_000 };
    var driver = fake.driver(fake_clock.clock(), null);
    defer driver.deinit();

    // No file yet: the seed shows, and the refresh starts in the background.
    const seed = try driver.agent().models(arena);
    try testing.expect(!has_model(seed, "fable"));
    driver.close();
    try testing.expectEqual(1, try fake.run_count(arena));

    const rows = try driver.agent().models(arena);
    try testing.expectEqual(3, rows.len);
    try testing.expectEqualStrings("claude-opus-5-6", rows[2].id);
    try testing.expectEqualStrings("default", rows[0].id);
    try testing.expectEqualStrings("Default (recommended)", rows[0].name);
    try testing.expectEqual(1_000_000, rows[0].context_window);
    try testing.expect(rows[0].efforts.contains(.max));
    try testing.expect(!rows[0].efforts.contains(.ultra));
    try testing.expectEqualStrings("fable", rows[1].id);
    try testing.expectEqual(2, rows[1].efforts.count());
    try testing.expect(agent_module.listed(rows, "claude-code/fable"));

    // The account object of the reply never reaches the cache file.
    const path = try std.fs.path.join(arena, &.{ fake.catalogs, "claude-code.json" });
    const limit: std.Io.Limit = .limited(model_catalog.BODY_BYTES_MAX);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, arena, limit);
    try testing.expect(std.mem.find(u8, bytes, "alice@example.com") == null);
    try testing.expect(std.mem.find(u8, bytes, "account") == null);
    try testing.expect(std.mem.find(u8, bytes, "Acme") == null);
}

// no reference test: the catalog cache is new (dynamic-model-catalogs.md 3.3)
test "claude catalog: the cache serves model/list without a child" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake = try FakeClaude.init(arena);
    defer fake.deinit();
    var fake_clock: FakeClock = .{ .wall = 1_700_000_000_000 };
    try fake.seed_file(arena, "fable", fake_clock.wall);
    var driver = fake.driver(fake_clock.clock(), null);
    defer driver.deinit();

    const rows = try driver.agent().models(arena);
    try testing.expectEqual(1, rows.len);
    try testing.expectEqualStrings("fable", rows[0].id);
    driver.close();
    // The background check found the list fresh for this CLI version: no initialize child.
    try testing.expectEqual(0, try fake.run_count(arena));
    const again = try driver.agent().models(arena);
    try testing.expectEqualStrings("fable", again[0].id);
    try testing.expectEqual(0, try fake.run_count(arena));
}

// no reference test: the catalog refresh is new (dynamic-model-catalogs.md 3.5)
test "claude catalog: a stale cache refreshes in the background" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake = try FakeClaude.init(arena);
    defer fake.deinit();
    var fake_clock: FakeClock = .{ .wall = 1_700_000_000_000 };
    const stale_ms = fake_clock.wall - model_catalog.REFRESH_INTERVAL_MS - 1;
    try fake.seed_file(arena, "claude-old-1", stale_ms);
    var driver = fake.driver(fake_clock.clock(), null);
    defer driver.deinit();

    // model/list answers from the old file at once; it does not wait for the child.
    const old = try driver.agent().models(arena);
    try testing.expectEqual(1, old.len);
    try testing.expectEqualStrings("claude-old-1", old[0].id);
    driver.close();
    try testing.expectEqual(1, try fake.run_count(arena));
    const rows = try driver.agent().models(arena);
    try testing.expect(has_model(rows, "fable"));
    try testing.expect(!has_model(rows, "claude-old-1"));
}

// no reference test: the unlisted-id policy is new (dynamic-model-catalogs.md 5)
test "claude catalog: an id not in the list is usable with a warning" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake = try FakeClaude.init(arena);
    defer fake.deinit();
    var fake_clock: FakeClock = .{ .wall = 1_700_000_000_000 };
    try fake.seed_file(arena, "fable", fake_clock.wall - 3 * std.time.ms_per_hour);
    var child: StartCapture = .{};
    var driver = fake.driver(fake_clock.clock(), child.ops());
    defer driver.deinit();

    try testing.expect(try driver.agent().usable(arena, "claude-code/nova"));
    try testing.expect(!try driver.agent().usable(arena, "claude-code/a b"));
    try driver.agent().select_model("claude-code/nova");
    try driver.agent().select_model("claude-code/fable");
    try driver.agent().select_model("claude-code/nova");
    var warnings: std.ArrayList([]const u8) = .empty;
    for (driver.outputs.items) |item| switch (item.output) {
        .warning => |text| try warnings.append(arena, text),
        else => {},
    };
    try testing.expectEqual(1, warnings.items.len);
    try testing.expectEqualStrings(
        "nova is not in claude-code's model list (3 h old); claude-code decides",
        warnings.items[0],
    );
    // The unlisted id is the one the child gets.
    try testing.expectEqualStrings("nova", driver.session.model);
}

// no reference test: the catalog replaces the discovered seed rows (dynamic-model-catalogs.md 3.4)
test "claude catalog: the runner's model list shows the cache, not the seed" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake = try FakeClaude.init(arena);
    defer fake.deinit();
    var fake_clock: FakeClock = .{ .wall = 1_700_000_000_000 };
    try fake.seed_file(arena, "fable", fake_clock.wall);
    var driver = fake.driver(fake_clock.clock(), null);
    defer driver.deinit();
    // The native agent lists the seed rows that discovery adds when claude is found.
    var seed_driver = BackendDriver.init(testing.allocator, testing.io, fake_clock.clock(), .{
        .product = .@"claude-code",
        .cwd = fake.root,
    });
    defer seed_driver.deinit();
    const clock = fake_clock.clock();
    var legacy: claude_module.ClaudeAgent = .init(testing.allocator, testing.io, clock, .{
        .cwd = fake.root,
        .env = &.{},
        .path_env = "",
    });
    defer legacy.deinit();
    var backend_agent: claude_module.BackendAgent = .{
        .native = seed_driver.agent(),
        .claude = &legacy,
        .claude_driver = driver.agent(),
        .discovered_in_native = true,
    };
    const rows = try backend_agent.agent().models(arena);
    try testing.expect(agent_module.listed(rows, "claude-code/fable"));
    try testing.expect(!agent_module.listed(rows, "claude-code/sonnet"));
    try testing.expectEqual(1, rows.len);
}

// no reference test: grep for "backends" settings in a0301b53d found no override setting tests
test "backend_integration: settings backends path and max_children overrides" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const setting = settings_table.find("backends").?;
    try testing.expect(try settings_layers.valid(
        gpa,
        setting,
        "{\"claude-code\":{\"path\":\"/opt/bin/claude\",\"max_children\":5}," ++
            "\"antigravity\":{\"path\":\"~/.local/bin/agy\",\"max_children\":2}}",
    ));
    // Arbitrary argv is strictly refused.
    try testing.expect(!try settings_layers.valid(
        gpa,
        setting,
        "{\"claude-code\":{\"argv\":[\"--bare\"]}}",
    ));

    var stack = settings_layers.empty_stack();
    stack.set(.global, .{ .members = &.{.{
        .key = "backends",
        .value = "{\"claude-code\":{\"path\":\"/usr/local/bin/claude\",\"max_children\":3}," ++
            "\"antigravity\":{\"path\":\"/opt/bin/agy\"}}",
    }} });
    stack.set(.project, .{ .members = &.{.{
        .key = "backends",
        .value = "{\"antigravity\":{\"max_children\":6}}",
    }} });

    const overrides = try BackendDriver.BackendOverrides.from_stack(arena, &stack);
    try testing.expectEqualStrings("/usr/local/bin/claude", overrides.claude_code.path.?);
    try testing.expectEqual(@as(?u32, 3), overrides.claude_code.max_children);
    try testing.expectEqualStrings("/opt/bin/agy", overrides.antigravity.path.?);
    try testing.expectEqual(@as(?u32, 6), overrides.antigravity.max_children);
}

// no reference test: grep for "codemode ask policy" backend test in a0301b53d found none
test "backend_integration: codemode ask fires once from ymir, never from backend" {
    const gpa = testing.allocator;
    const io = testing.io;
    var clock_state: SystemClock = .{ .io = io };
    const clock = clock_state.clock();

    const AskHook = struct {
        asks_requested: std.atomic.Value(u32) = .init(0),
        executed: std.atomic.Value(u32) = .init(0),

        fn run(
            ctx: ?*anyopaque,
            alloc: Allocator,
            parent_call_id: []const u8,
            _: []const u8,
            approval: agent_module.ApprovalWait,
            _: *const std.atomic.Value(bool),
        ) Allocator.Error!McpServer.CallResult {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            _ = self.asks_requested.fetchAdd(1, .acq_rel);
            const outcome = try approval.wait(approval.context, .{
                .call_id = parent_call_id,
                .tool = "edit",
                .what = "src/app.zig",
                .policy = "The project policy asks: edit src/*",
            });
            switch (outcome) {
                .allow => {
                    _ = self.executed.fetchAdd(1, .acq_rel);
                    return .{ .text = try alloc.dupe(u8, "edited src/app.zig"), .is_error = false };
                },
                .deny, .stopped, .unavailable => {
                    return .{
                        .text = try alloc.dupe(u8, "denied by ymir policy"),
                        .is_error = true,
                    };
                },
            }
        }
    };

    var hook: AskHook = .{};
    var fake_child = FakeChild.init(gpa);
    defer fake_child.deinit();

    var driver = BackendDriver.init(gpa, io, clock, .{
        .product = .@"claude-code",
        .cwd = "/tmp",
        .test_child_ops = fake_child.ops(),
        .test_codemode_run = AskHook.run,
        .test_codemode_ctx = &hook,
    });
    defer driver.deinit();
    try driver.open();
    const sock_path = try driver.ensure_mcp();

    // Start turn and feed Claude stream-json init + backend permission prompt for codemode.
    try driver.agent().prompt(.{ .text = "edit src/app.zig" });
    try driver.feed_line(
        "{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"sess-ask\"," ++
            "\"model\":\"claude-haiku-4-5\",\"tools\":[\"mcp__ymir__codemode\"]," ++
            "\"mcp_servers\":[{\"name\":\"ymir\",\"status\":\"connected\"}]}",
    );
    // Product asks permission for mcp__ymir__codemode: L4 MUST auto-allow with no card!
    try driver.feed_line(
        "{\"type\":\"control_request\",\"request_id\":\"perm-1\"," ++
            "\"request\":{\"subtype\":\"can_use_tool\"," ++
            "\"tool_name\":\"mcp__ymir__codemode\"," ++
            "\"input\":{\"code\":\"edit{}\"}}}",
    );
    // Product emits tool_use for mcp__ymir__codemode.
    try driver.feed_line(
        "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"tool_use\"," ++
            "\"id\":\"call-1\",\"name\":\"mcp__ymir__codemode\"," ++
            "\"input\":{\"code\":\"edit{}\"}}],\"stop_reason\":\"tool_use\"}}",
    );

    // Drain outputs so far: MUST see tool_start and ZERO approval events from backend permission!
    var saw_tool_start = false;
    var backend_approvals: u32 = 0;
    while (driver.agent().next()) |ev| {
        switch (ev) {
            .pending => break,
            .tool_start => |t| {
                try testing.expectEqualStrings("codemode", t.name);
                saw_tool_start = true;
            },
            .approval => backend_approvals += 1,
            else => {},
        }
    }
    try testing.expect(saw_tool_start);
    try testing.expectEqual(@as(u32, 0), backend_approvals);

    // Verify L4 auto-allowed the product permission directly on the wire.
    var saw_wire_allow = false;
    for (fake_child.written.items) |line| {
        if (std.mem.find(u8, line, "\"behavior\":\"allow\"") != null) {
            saw_wire_allow = true;
            break;
        }
    }
    try testing.expect(saw_wire_allow);

    // Now invoke codemode over the real L2 MCP Unix socket from a client thread; it will block
    // on Ymir's own `ask` policy rule until the runner answers.
    const McpThreadArgs = struct {
        sock: []const u8,
        gpa: Allocator,
        reply: ?[]u8 = null,
    };
    var mcp_args: McpThreadArgs = .{ .sock = sock_path, .gpa = gpa };
    const client_thread = try std.Thread.spawn(.{}, struct {
        fn run(a: *McpThreadArgs) void {
            const req =
                "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\"," ++
                "\"params\":{\"name\":\"codemode\"," ++
                "\"arguments\":{\"code\":\"edit{}\"}}}";
            a.reply = send_mcp_request(a.sock, req, a.gpa) catch null;
        }
    }.run, .{&mcp_args});

    // Poll driver.next() until Ymir's SINGLE policy approval card arrives, then answer allow.
    var ymir_approvals: u32 = 0;
    var deadline_spins: u32 = 0;
    while (ymir_approvals == 0 and deadline_spins < 200) : (deadline_spins += 1) {
        if (driver.agent().next()) |ev| {
            switch (ev) {
                .approval => |appr| {
                    ymir_approvals += 1;
                    try testing.expectEqualStrings("edit", appr.tool);
                    try testing.expectEqualStrings("src/app.zig", appr.what);
                    try testing.expectEqualStrings(
                        "The project policy asks: edit src/*",
                        appr.policy,
                    );
                    driver.agent().answer(.{ .call_id = appr.call_id, .nonce = appr.nonce }, true);
                },
                .pending => io.sleep(.fromMilliseconds(5), .awake) catch |err| switch (err) {
                    error.Canceled => break,
                },
                else => {},
            }
        }
    }
    client_thread.join();
    defer if (mcp_args.reply) |rep| gpa.free(rep);

    try testing.expectEqual(@as(u32, 1), ymir_approvals);
    try testing.expectEqual(@as(u32, 1), hook.asks_requested.load(.acquire));
    try testing.expectEqual(@as(u32, 1), hook.executed.load(.acquire));
    try testing.expect(mcp_args.reply != null);
    try testing.expect(std.mem.find(u8, mcp_args.reply.?, "edited src/app.zig") != null);

    // Finish the turn and verify tool_end uses the L2 result text and done fires cleanly.
    try driver.feed_line(
        "{\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"tool_result\"," ++
            "\"tool_use_id\":\"call-1\",\"content\":\"product-summary\"," ++
            "\"is_error\":false}]}}",
    );
    try driver.feed_line(
        "{\"type\":\"assistant\",\"message\":{\"content\":" ++
            "[{\"type\":\"text\",\"text\":\"Done.\"}],\"stop_reason\":\"end_turn\"}}",
    );
    try driver.feed_line(
        "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false," ++
            "\"usage\":{\"input_tokens\":100,\"output_tokens\":20}}",
    );

    var saw_tool_end = false;
    var saw_done = false;
    while (driver.agent().next()) |ev| {
        switch (ev) {
            .tool_end => |te| {
                try testing.expectEqualStrings("edited src/app.zig", te.output);
                try testing.expect(!te.is_error);
                saw_tool_end = true;
            },
            .done => {
                saw_done = true;
                break;
            },
            .pending => break,
            else => {},
        }
    }
    try testing.expect(saw_tool_end);
    try testing.expect(saw_done);
}

// no reference test: the backend MCP route has no reference (port parity ended 2026-12-03).
// The edit fixture and the expected record are the native route's test in agent.zig
// ("a history copy failure keeps the nested edit patch in the End").
test "backend_integration: a codemode edit over MCP keeps the nested patch in its tool end" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const Harness = @import("../harness/harness.zig");
    const Script = @import("../codemode/catalog.zig");
    const harness_catalog = @import("../harness/catalog.zig");
    const AgentTool = @import("../codemode/agent_tool.zig");
    const Edit = struct {
        fn list(_: *anyopaque) []const Script.Tool {
            const edit = harness_catalog.TOOLS[@backingInt(harness_catalog.Kind.edit)];
            return &.{.{
                .name = edit.name,
                .description = edit.description,
                .schema_json = edit.schema_json,
                .effect = .write,
                .fields = edit.fields,
                .path_scoped = true,
                .strict = true,
            }};
        }

        fn start(
            context: *anyopaque,
            name: []const u8,
            args: []const u8,
            start_options: Script.StartOptions,
            stop: *const std.atomic.Value(bool),
        ) Script.StartError!Script.CallId {
            const harness: *Harness = @ptrCast(@alignCast(context));
            const tools = harness.tool_catalog();
            const id = tools.start_with(name, args, start_options, stop) catch |err|
                switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.UnknownTool, error.TooManyCalls => return error.UnknownTool,
                };
            return @fromBackingInt(@backingInt(id));
        }

        fn wait(
            context: *anyopaque,
            id: Script.CallId,
            arena: Allocator,
        ) Allocator.Error!Script.Result {
            const harness: *Harness = @ptrCast(@alignCast(context));
            const result = try harness.tool_catalog().wait(@fromBackingInt(@backingInt(id)), arena);
            return .{
                .text = result.text,
                .details_json = result.details_json,
                .wire_details = result.wire_details,
                .failed = result.failed,
            };
        }
    };
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.writeFile(io, .{ .sub_path = "owned.txt", .data = "old\n" });
    var fake_clock: FakeClock = .{};
    var shell: Harness = undefined;
    try shell.init(.{
        .gpa = gpa,
        .io = io,
        .clock = fake_clock.clock(),
        .guard = .{ .kind = .passthrough, .available = false },
        .profiles = &.{null},
        .root = root,
        .env = &.{"PATH=/usr/bin:/bin"},
        .spill_dir = try std.fs.path.join(arena, &.{ root, "spill" }),
        .bash = "/bin/bash",
    });
    defer shell.deinit();
    var script: AgentTool = .{
        .gpa = gpa,
        .io = io,
        .catalog = .{ .context = &shell, .vtable = &.{
            .list = Edit.list,
            .start = Edit.start,
            .wait = Edit.wait,
        } },
        .mode = .off,
        .outcome = .{},
    };
    defer script.deinit();

    var clock_state: SystemClock = .{ .io = io };
    var fake_child = FakeChild.init(gpa);
    defer fake_child.deinit();
    const sqlite = @import("../store/sqlite.zig");
    var db = try sqlite.Db.open(":memory:", .read_write_create);
    defer db.close();
    var message_log: MessageLog = .{ .db = db };
    var driver = BackendDriver.init(gpa, io, clock_state.clock(), .{
        .product = .@"claude-code",
        .cwd = root,
        .test_child_ops = fake_child.ops(),
        .codemode_tool = &script,
    });
    defer driver.deinit();
    driver.set_log(message_log.log());
    try driver.open();
    const sock_path = try driver.ensure_mcp();

    try driver.agent().prompt(.{ .text = "edit owned.txt" });
    try driver.feed_line(
        "{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"sess-edit\"," ++
            "\"model\":\"claude-haiku-4-5\",\"tools\":[\"mcp__ymir__codemode\"]," ++
            "\"mcp_servers\":[{\"name\":\"ymir\",\"status\":\"connected\"}]}",
    );
    try driver.feed_line(
        "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"tool_use\"," ++
            "\"id\":\"call-1\",\"name\":\"mcp__ymir__codemode\",\"input\":{\"code\":" ++
            "\"edit{path='owned.txt', line=1, replace='new'}\"}}]," ++
            "\"stop_reason\":\"tool_use\"}}",
    );
    while (driver.agent().next()) |ev| if (ev == .pending) break;

    const reply = try send_mcp_request(
        sock_path,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":" ++
            "\"codemode\",\"arguments\":{\"code\":" ++
            "\"edit{path='owned.txt', line=1, replace='new'}\"}}}",
        gpa,
    );
    defer gpa.free(reply);
    try testing.expect(std.mem.find(u8, reply, "\"isError\":false") != null);
    const file_bytes_max = 64;
    try testing.expectEqualStrings("new\n", try tmp.dir.readFileAlloc(
        io,
        "owned.txt",
        arena,
        .limited(file_bytes_max),
    ));

    try driver.feed_line(
        "{\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"tool_result\"," ++
            "\"tool_use_id\":\"call-1\",\"content\":\"product-summary\"," ++
            "\"is_error\":false}]}}",
    );
    try driver.feed_line(
        "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false," ++
            "\"usage\":{\"input_tokens\":100,\"output_tokens\":20}}",
    );
    // The runner stores `details` as the item's `result` (Runner.tool_ended); the app draws
    // the script card's diff rows from its `nestedCalls`.
    const details = while (driver.agent().next()) |ev| switch (ev) {
        .tool_end => |end| {
            try testing.expectEqualStrings("call-1", end.call_id);
            try testing.expect(!end.is_error);
            break try arena.dupe(u8, end.details);
        },
        .pending, .done => return error.TestUnexpectedResult,
        else => {},
    } else return error.TestUnexpectedResult;
    const field = "\"nestedCalls\":";
    const start = std.mem.find(u8, details, field) orelse return error.TestUnexpectedResult;
    const expected =
        \\{"calls":[{"arguments":{"path":"owned.txt"},
    ++
        \\"details":{"patch":"@@ -1,1 +1,1 @@\n-old\n+new\n"},
    ++
        \\"id":"call-1/1","name":"edit","status":"ok"}],
    ++
        \\"complete":true,"omitted":0}}
    ;
    try testing.expectEqualStrings(expected, details[start + field.len ..]);

    // Session DB keeps the assistant toolCall script and the toolResult nested ops.
    var rows = try db.prepare(
        "SELECT json_extract(data, '$.role'), data FROM agent_message ORDER BY n",
    );
    defer rows.finalize();
    const Role = enum { user, assistant, toolResult };
    var saw_call = false;
    var saw_ops = false;
    while (try rows.step()) {
        const role = std.meta.stringToEnum(Role, rows.column_text(0)) orelse continue;
        const body = rows.column_text(1);
        switch (role) {
            .assistant => {
                if (std.mem.find(u8, body, "edit{path='owned.txt'") != null) {
                    saw_call = true;
                }
            },
            .toolResult => {
                if (std.mem.find(u8, body, "\"ops\":[{\"tool\":\"edit\",\"outcome\":\"ok\"") !=
                    null and std.mem.find(u8, body, "\"ops_dropped\":0") != null)
                {
                    saw_ops = true;
                }
            },
            .user => {},
        }
    }
    try testing.expect(saw_call);
    try testing.expect(saw_ops);
}

// no reference test: grep for "subagent steer" backend test in a0301b53d found none
test "backend_integration: subagent pushed mail delivers as steer on claude-code and antigravity" {
    const gpa = testing.allocator;
    const io = testing.io;
    var clock_state: SystemClock = .{ .io = io };
    const clock = clock_state.clock();

    const MailFeed = struct {
        pending: ?[]const u8 = null,

        const VTABLE: notes_module.Sources.VTable = blk: {
            var vt = notes_module.Sources.none.vtable.*;
            vt.take_steers = take_steers_fn;
            break :blk vt;
        };

        fn sources(self: *@This()) notes_module.Sources {
            return .{
                .context = self,
                .vtable = &VTABLE,
            };
        }

        fn take_steers_fn(ctx: *anyopaque, arena: Allocator) Allocator.Error![]const []const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const msg = self.pending orelse return &.{};
            self.pending = null;
            const out = try arena.alloc([]const u8, 1);
            out[0] = try arena.dupe(u8, msg);
            return out;
        }
    };

    // 1. Claude Code (stream_json): steer writes immediately during an active turn.
    {
        var feed: MailFeed = .{};
        var fake_child = FakeChild.init(gpa);
        defer fake_child.deinit();

        var driver = BackendDriver.init(gpa, io, clock, .{
            .product = .@"claude-code",
            .cwd = "/tmp",
            .notes = feed.sources(),
            .test_child_ops = fake_child.ops(),
        });
        defer driver.deinit();
        try driver.open();
        try driver.agent().prompt(.{ .text = "start work" });
        try driver.feed_line(
            "{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"w-cc\"," ++
                "\"model\":\"claude-haiku-4-5\",\"tools\":[\"mcp__ymir__codemode\"]," ++
                "\"mcp_servers\":[{\"name\":\"ymir\",\"status\":\"connected\"}]}",
        );
        const before_lines = fake_child.written.items.len;

        // Push subagent mail and let driver.next() poll subagent steers.
        feed.pending = "[ymir steer from parent]\nprioritize tests first";
        _ = driver.agent().next();

        try testing.expect(fake_child.written.items.len > before_lines);
        const last = fake_child.written.items[fake_child.written.items.len - 1];
        try testing.expect(std.mem.find(u8, last, "prioritize tests first") != null);
    }

    // 2. Antigravity (acp): steer queues during a turn and flushes as one prompt on turn_end.
    {
        var feed: MailFeed = .{};
        var fake_child = FakeChild.init(gpa);
        defer fake_child.deinit();

        var driver = BackendDriver.init(gpa, io, clock, .{
            .product = .antigravity,
            .cwd = "/tmp",
            .notes = feed.sources(),
            .test_child_ops = fake_child.ops(),
        });
        defer driver.deinit();
        try driver.open();
        // Complete ACP initialize + session/new handshake.
        try driver.feed_line(
            \\{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}
        );
        try driver.feed_line(
            \\{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-w1"}}
        );
        try driver.agent().prompt(.{ .text = "start work" });

        // Push subagent mail while ACP turn is in flight: MUST queue (not send mid-turn).
        const lines_before = fake_child.written.items.len;
        feed.pending = "[ymir steer from parent]\ncheck edge case";
        _ = driver.agent().next();
        // No tool in flight -> ACP cancel-and-reprompt sends session/cancel immediately.
        try testing.expectEqual(lines_before + 1, fake_child.written.items.len);
        try testing.expect(
            std.mem.find(u8, fake_child.written.items[lines_before], "session/cancel") != null,
        );
        try testing.expect(driver.agent().steer_pending());

        // Cancelled turn_end flushes queued steer immediately as the next session/prompt.
        try driver.feed_line(
            \\{"jsonrpc":"2.0","id":3,"result":{"stopReason":"cancelled"}}
        );
        try testing.expect(!driver.agent().steer_pending());
        try testing.expectEqual(lines_before + 2, fake_child.written.items.len);
        const flushed = fake_child.written.items[fake_child.written.items.len - 1];
        try testing.expect(std.mem.find(u8, flushed, "check edge case") != null);
    }

    // 3. Antigravity (acp): non-urgent mail/status/disk notices stay queued with NO session/cancel
    // and NO child restart, flushing on the same live child when end_turn completes.
    {
        const NoticeFeed = struct {
            mail: ?[]const u8 = null,
            status_text: []const u8 = "",

            const VTABLE: notes_module.Sources.VTable = blk: {
                var vt = notes_module.Sources.none.vtable.*;
                vt.take_mail = take_mail_fn;
                vt.status = status_fn;
                break :blk vt;
            };

            fn sources(self: *@This()) notes_module.Sources {
                return .{ .context = self, .vtable = &VTABLE };
            }

            fn take_mail_fn(ctx: *anyopaque, arena: Allocator) Allocator.Error![]const []const u8 {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                const msg = self.mail orelse return &.{};
                self.mail = null;
                const out = try arena.alloc([]const u8, 1);
                out[0] = try arena.dupe(u8, msg);
                return out;
            }

            fn status_fn(ctx: *anyopaque, arena: Allocator) Allocator.Error![]const u8 {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                const msg = self.status_text;
                self.status_text = "";
                return arena.dupe(u8, msg);
            }
        };

        var feed: NoticeFeed = .{};
        var fake_child = FakeChild.init(gpa);
        defer fake_child.deinit();

        var driver = BackendDriver.init(gpa, io, clock, .{
            .product = .antigravity,
            .cwd = "/tmp",
            .notes = feed.sources(),
            .test_child_ops = fake_child.ops(),
        });
        defer driver.deinit();
        try driver.open();
        try driver.feed_line(
            \\{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}
        );
        try driver.feed_line(
            \\{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-cache"}}
        );
        try driver.agent().prompt(.{ .text = "start work" });
        const starts_before = fake_child.start_count;
        const lines_before = fake_child.written.items.len;

        // Deliver non-urgent mail, status, and [ymir disk] notice while no tool is in flight.
        feed.mail = "[ymir mail] routine update";
        feed.status_text = "yw_bg: running";
        _ = driver.agent().next();
        _ = try driver.agent().steer(.{ .text = "[ymir disk] 14.0 GiB free" });

        // Zero session/cancel sent, zero child restarts; all notices queued for turn_end
        // without triggering `steer_pending()` (reserved for urgent wait interrupts).
        try testing.expectEqual(lines_before, fake_child.written.items.len);
        try testing.expectEqual(starts_before, fake_child.start_count);
        try testing.expectEqual(@as(usize, 3), driver.session.steer_queue_len());
        try testing.expect(!driver.agent().steer_pending());

        // While an MCP tool call (such as `wait{mail=true}`) is in flight, `poll_subagent_steers`
        // must not steal unread mail or child status from `notes`.
        driver.session.set_mcp_tool_in_flight(true);
        feed.mail = "[ymir mail] wait-owned completion";
        feed.status_text = "yw_bg: still running";
        _ = driver.agent().next();
        try testing.expectEqual(@as(usize, 3), driver.session.steer_queue_len());
        try testing.expect(feed.mail != null);
        try testing.expect(feed.status_text.len > 0);
        try testing.expect(!driver.agent().steer_pending());
        driver.session.set_mcp_tool_in_flight(false);
        feed.mail = null;
        feed.status_text = "";

        // Normal end_turn dispatches queued notices as one prompt on the SAME live child.
        try driver.feed_line(
            \\{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}
        );
        try testing.expectEqual(@as(usize, 0), driver.session.steer_queue_len());
        try testing.expect(!driver.agent().steer_pending());
        try testing.expectEqual(starts_before, fake_child.start_count);
        try testing.expectEqual(lines_before + 1, fake_child.written.items.len);
        const flushed = fake_child.written.items[fake_child.written.items.len - 1];
        try testing.expect(std.mem.find(u8, flushed, "[ymir mail] routine update") != null);
        try testing.expect(std.mem.find(u8, flushed, "[ymir status] yw_bg: running") != null);
        try testing.expect(std.mem.find(u8, flushed, "[ymir disk] 14.0 GiB free") != null);
    }
}

// no reference test: grep for "rate_limit_event" backend driver test in a0301b53d found none
test "backend_integration: rate limit stops turn without retry and subscription cost is included" {
    const gpa = testing.allocator;
    const io = testing.io;
    var clock_state: SystemClock = .{ .io = io };
    const clock = clock_state.clock();

    var fake_child = FakeChild.init(gpa);
    defer fake_child.deinit();

    var driver = BackendDriver.init(gpa, io, clock, .{
        .product = .@"claude-code",
        .cwd = "/tmp",
        .test_child_ops = fake_child.ops(),
    });
    defer driver.deinit();
    try driver.open();
    try driver.agent().prompt(.{ .text = "hello" });
    try driver.feed_line(
        "{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"sess-lim\"," ++
            "\"model\":\"claude-haiku-4-5\",\"tools\":[\"mcp__ymir__codemode\"]," ++
            "\"mcp_servers\":[{\"name\":\"ymir\",\"status\":\"connected\"}]}",
    );
    const starts_before = fake_child.start_count;

    // Emit usage update with pricer = .none: no reported USD cost and no price table -> unknown.
    try driver.feed_line(
        "{\"type\":\"assistant\",\"message\":{\"content\":" ++
            "[{\"type\":\"text\",\"text\":\"Working...\"}]," ++
            "\"usage\":{\"input_tokens\":500,\"output_tokens\":25," ++
            "\"cache_read_input_tokens\":100}}}",
    );
    const st = driver.agent().stats();
    try testing.expectEqualStrings("claude-code", st.provider);
    try testing.expectEqual(@as(i64, 500), st.input);
    try testing.expectEqual(@as(i64, 25), st.output);
    try testing.expectEqual(@as(i64, 100), st.cache_read);
    try testing.expectEqual(@as(f64, 0), st.cost);
    try testing.expectEqual(@as(f64, 0), st.estimated);
    try testing.expectEqual(@as(i64, 0), st.reported);
    try testing.expectEqual(@as(i64, 0), st.estimates);
    try testing.expectEqual(@as(i64, 1), st.unknown);

    // Emit rejected rate-limit event: MUST stop turn immediately with product text, NO retry!
    try driver.feed_line(
        "{\"type\":\"rate_limit_event\",\"rate_limit_info\":{\"status\":\"rejected\"," ++
            "\"resetsAt\":1796100000,\"rateLimitType\":\"five_hour\"}}",
    );

    var saw_failure = false;
    var saw_retry = false;
    while (driver.agent().next()) |ev| {
        switch (ev) {
            .failure => |f| {
                saw_failure = true;
                try testing.expect(f.text.len > 0);
            },
            .retry_start => saw_retry = true,
            .pending => break,
            else => {},
        }
    }
    try testing.expect(saw_failure);
    try testing.expect(!saw_retry);
    // No restart / no retry attempt occurred.
    try testing.expectEqual(starts_before, fake_child.start_count);
    // Turn is no longer active (next returns null).
    try testing.expect(driver.agent().next() == null);
}

// no reference test: grep for "allowed_warning" in a0301b53d found none
test "backend_integration: rate_limit allowed emits no note and allowed_warning warns" {
    const gpa = testing.allocator;
    const io = testing.io;
    var clock_state: SystemClock = .{ .io = io };
    const clock = clock_state.clock();

    var fake_child = FakeChild.init(gpa);
    defer fake_child.deinit();

    var driver = BackendDriver.init(gpa, io, clock, .{
        .product = .@"claude-code",
        .cwd = "/tmp",
        .test_child_ops = fake_child.ops(),
    });
    defer driver.deinit();
    try driver.open();
    try driver.agent().prompt(.{ .text = "hello" });
    try driver.feed_line(
        "{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"sess-lim-ok\"," ++
            "\"model\":\"claude-haiku-4-5\",\"tools\":[\"mcp__ymir__codemode\"]," ++
            "\"mcp_servers\":[{\"name\":\"ymir\",\"status\":\"connected\"}]}",
    );

    // Normal "allowed" rate_limit_event emits on every Claude turn and must stay silent.
    try driver.feed_line(
        "{\"type\":\"rate_limit_event\",\"rate_limit_info\":{\"status\":\"allowed\"," ++
            "\"resetsAt\":1796100000,\"rateLimitType\":\"five_hour\"}}",
    );
    var saw_note = false;
    var saw_failure = false;
    while (driver.agent().next()) |ev| {
        switch (ev) {
            .note => saw_note = true,
            .failure => saw_failure = true,
            .pending => break,
            else => {},
        }
    }
    try testing.expect(!saw_note);
    try testing.expect(!saw_failure);

    // "allowed_warning" still emits a warning note without stopping the turn.
    try driver.feed_line(
        "{\"type\":\"rate_limit_event\",\"rate_limit_info\":{\"status\":\"allowed_warning\"," ++
            "\"resetsAt\":1796100000,\"rateLimitType\":\"five_hour\"}}",
    );
    var saw_warning = false;
    while (driver.agent().next()) |ev| {
        switch (ev) {
            .note => |n| {
                saw_warning = true;
                try testing.expectEqual(.warning, n.level);
                try testing.expectEqualStrings("allowed_warning (five_hour)", n.text);
            },
            .failure => saw_failure = true,
            .pending => break,
            else => {},
        }
    }
    try testing.expect(saw_warning);
    try testing.expect(!saw_failure);

    // Unknown status (.other) still emits a warning note without stopping the turn.
    try driver.feed_line(
        "{\"type\":\"rate_limit_event\",\"rate_limit_info\":{\"status\":\"throttled\"," ++
            "\"resetsAt\":1796100000,\"rateLimitType\":\"five_hour\"}}",
    );
    var saw_other = false;
    while (driver.agent().next()) |ev| {
        switch (ev) {
            .note => |n| {
                saw_other = true;
                try testing.expectEqual(.warning, n.level);
                try testing.expectEqualStrings("throttled (five_hour)", n.text);
            },
            .failure => saw_failure = true,
            .pending => break,
            else => {},
        }
    }
    try testing.expect(saw_other);
    try testing.expect(!saw_failure);
}

// no reference test: grep for "post_call_envelope" in a0301b53d found none
test "backend_integration: acp mid-turn piggyback drains steer_queue and caps oversized output" {
    const gpa = testing.allocator;
    const io = testing.io;
    var clock_state: SystemClock = .{ .io = io };
    const clock = clock_state.clock();

    const LiveFeed = struct {
        mail: ?[]const u8 = null,
        status: ?[]const u8 = null,

        const VTABLE: notes_module.Sources.VTable = blk: {
            var vt = notes_module.Sources.none.vtable.*;
            vt.take_mail = take_mail_fn;
            vt.status = status_fn;
            break :blk vt;
        };

        fn sources(self: *@This()) notes_module.Sources {
            return .{ .context = self, .vtable = &VTABLE };
        }

        fn take_mail_fn(ctx: *anyopaque, arena: Allocator) Allocator.Error![]const []const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const msg = self.mail orelse return &.{};
            self.mail = null;
            const out = try arena.alloc([]const u8, 1);
            out[0] = try arena.dupe(u8, msg);
            return out;
        }

        fn status_fn(ctx: *anyopaque, arena: Allocator) Allocator.Error![]const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const msg = self.status orelse return "";
            self.status = null;
            return arena.dupe(u8, msg);
        }
    };

    const HookCtx = struct {
        output_bytes: usize = 0,
        payload_kind: @import("../codemode/context_budget.zig").PayloadKind = .code,

        fn run(
            ctx: ?*anyopaque,
            alloc: Allocator,
            _: []const u8,
            _: []const u8,
            _: agent_module.ApprovalWait,
            _: *const std.atomic.Value(bool),
        ) Allocator.Error!McpServer.CallResult {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.output_bytes > 0) {
                const buf = try alloc.alloc(u8, self.output_bytes);
                @memset(buf, 'x');
                return .{
                    .text = buf,
                    .is_error = false,
                    .payload_kind = self.payload_kind,
                };
            }
            return .{ .text = try alloc.dupe(u8, "ok-result"), .is_error = false };
        }
    };

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try tmp.dir.realPath(io, &cwd_buf);
    const cwd_path = cwd_buf[0..cwd_len];

    var feed: LiveFeed = .{};
    var hook: HookCtx = .{};
    var fake_child = FakeChild.init(gpa);
    defer fake_child.deinit();

    var driver = BackendDriver.init(gpa, io, clock, .{
        .product = .antigravity,
        .cwd = cwd_path,
        .notes = feed.sources(),
        .test_child_ops = fake_child.ops(),
        .test_codemode_run = HookCtx.run,
        .test_codemode_ctx = &hook,
    });
    defer driver.deinit();
    try driver.open();
    const sock_path = try driver.ensure_mcp();

    // Complete ACP initialize + session/new handshake and start turn 1.
    try driver.feed_line(
        \\{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}
    );
    try driver.feed_line(
        \\{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-piggy"}}
    );
    try driver.agent().prompt(.{ .text = "start work" });

    // (b) Case A: tool call is active -> steer stays queued (no cancel) and piggybacks.
    try driver.feed_line(
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{" ++
            "\"sessionId\":\"agy-piggy\",\"update\":{\"sessionUpdate\":\"tool_call\"," ++
            "\"toolCallId\":\"tc-1\",\"title\":\"mcp_ymir_codemode\",\"rawInput\":{}}}}",
    );
    const lines_before_steer = fake_child.written.items.len;
    _ = try driver.agent().steer(.{ .text = "urgent: rebase first" });
    try testing.expectEqual(lines_before_steer, fake_child.written.items.len);
    try testing.expect(driver.agent().steer_pending());
    feed.mail = "#8613 reply from oracle";
    feed.status = "yw_child1 (tests): done (exit 0)";

    const lines_before_mcp = fake_child.written.items.len;
    const resp = try send_mcp_request(
        sock_path,
        "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"tools/call\"," ++
            "\"params\":{\"name\":\"codemode\",\"arguments\":{\"code\":\"return 1\"}}}",
        gpa,
    );
    defer gpa.free(resp);

    // Mid-turn MCP response carries piggybacked steer, mail, and child status.
    try testing.expect(std.mem.find(u8, resp, "ok-result") != null);
    try testing.expect(std.mem.find(u8, resp, "[ymir mail] urgent: rebase first") != null);
    try testing.expect(std.mem.find(u8, resp, "[ymir mail] #8613 reply from oracle") != null);
    try testing.expect(
        std.mem.find(u8, resp, "[ymir status] yw_child1 (tests): done (exit 0)") != null,
    );
    // steer_queue was atomically drained, so turn_end does NOT send a duplicate prompt.
    try testing.expect(!driver.agent().steer_pending());
    try driver.feed_line(
        \\{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}
    );
    try testing.expectEqual(lines_before_mcp, fake_child.written.items.len);

    // (c) Case B: Steer arriving with no tool in flight sends session/cancel and reprompts.
    try driver.agent().prompt(.{ .text = "turn 2" });
    const lines_before_t2_steer = fake_child.written.items.len;
    _ = try driver.agent().steer(.{ .text = "after last tool call" });
    try testing.expect(driver.agent().steer_pending());
    try testing.expectEqual(lines_before_t2_steer + 1, fake_child.written.items.len);
    try testing.expect(
        std.mem.find(u8, fake_child.written.items[lines_before_t2_steer], "session/cancel") != null,
    );
    try driver.feed_line(
        \\{"jsonrpc":"2.0","id":4,"result":{"stopReason":"cancelled"}}
    );
    try testing.expect(!driver.agent().steer_pending());
    try testing.expectEqual(lines_before_t2_steer + 2, fake_child.written.items.len);
    const flushed = fake_child.written.items[fake_child.written.items.len - 1];
    try testing.expect(std.mem.find(u8, flushed, "after last tool call") != null);

    const ContextBudget = @import("../codemode/context_budget.zig").ContextBudget;
    const huge_budget = ContextBudget.for_window(products.ANTIGRAVITY.window_default);
    const huge_code_cap = huge_budget.clamped_mcp_response_bytes(
        .code,
        products.ANTIGRAVITY.mcp_max_response_bytes,
    );
    const huge_raw_cap = huge_budget.clamped_mcp_response_bytes(
        .raw,
        products.ANTIGRAVITY.mcp_max_response_bytes,
    );

    // Output under ANTIGRAVITY's clamped code cap stays inline without spilling.
    hook.output_bytes = huge_code_cap - 512;
    hook.payload_kind = .code;
    const inline_resp = try send_mcp_request(
        sock_path,
        "{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"tools/call\"," ++
            "\"params\":{\"name\":\"codemode\",\"arguments\":{\"code\":\"return 2\"}}}",
        gpa,
    );
    defer gpa.free(inline_resp);
    try testing.expect(std.mem.find(u8, inline_resp, "truncated for ACP") == null);
    try testing.expect(std.mem.find(u8, inline_resp, "mcp-spill-") == null);

    // Oversized 20 KB raw bash/log output spills and stays <= huge_raw_cap.
    hook.output_bytes = 20 * 1024;
    hook.payload_kind = .raw;
    const raw_resp = try send_mcp_request(
        sock_path,
        "{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"tools/call\"," ++
            "\"params\":{\"name\":\"codemode\",\"arguments\":{\"code\":\"return 3\"}}}",
        gpa,
    );
    defer gpa.free(raw_resp);
    try testing.expect(std.mem.find(u8, raw_resp, "truncated for ACP") != null);
    try testing.expect(std.mem.find(u8, raw_resp, "mcp-spill-") != null);
    {
        var parsed_raw = try std.json.parseFromSlice(std.json.Value, gpa, raw_resp, .{});
        defer parsed_raw.deinit();
        const raw_res = parsed_raw.value.object.get("result").?.object;
        const raw_content = raw_res.get("content").?.array.items[0];
        const raw_text = raw_content.object.get("text").?.string;
        try testing.expect(raw_text.len <= huge_raw_cap);
    }

    // Oversized 48 KB code output spills to file and stays <= huge_code_cap.
    hook.output_bytes = 48 * 1024;
    hook.payload_kind = .code;
    const big_resp = try send_mcp_request(
        sock_path,
        "{\"jsonrpc\":\"2.0\",\"id\":13,\"method\":\"tools/call\"," ++
            "\"params\":{\"name\":\"codemode\",\"arguments\":{\"code\":\"return 4\"}}}",
        gpa,
    );
    defer gpa.free(big_resp);
    try testing.expect(std.mem.find(u8, big_resp, "truncated for ACP") != null);
    try testing.expect(std.mem.find(u8, big_resp, "mcp-spill-") != null);
    try testing.expect(std.mem.find(u8, big_resp, "remaining)") != null);
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, big_resp, .{});
    defer parsed.deinit();
    const content = parsed.value.object.get("result").?.object.get("content").?.array.items[0];
    const text_val = content.object.get("text").?.string;
    try testing.expect(text_val.len <= huge_code_cap);
    try testing.expect(text_val.len <= products.ANTIGRAVITY.mcp_max_response_bytes);

    // Dynamic context window shrink (32K compact tier) tightens the spill cap to 12 KiB live.
    try driver.feed_line(
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":" ++
            "{\"sessionId\":\"agy-piggy\",\"update\":" ++
            "{\"sessionUpdate\":\"usage_update\",\"used\":4096,\"size\":32768}}}",
    );
    hook.output_bytes = 16 * 1024;
    hook.payload_kind = .code;
    const compact_resp = try send_mcp_request(
        sock_path,
        "{\"jsonrpc\":\"2.0\",\"id\":14,\"method\":\"tools/call\"," ++
            "\"params\":{\"name\":\"codemode\",\"arguments\":{\"code\":\"return 5\"}}}",
        gpa,
    );
    defer gpa.free(compact_resp);
    try testing.expect(std.mem.find(u8, compact_resp, "truncated for ACP") != null);
    var parsed_compact = try std.json.parseFromSlice(std.json.Value, gpa, compact_resp, .{});
    defer parsed_compact.deinit();
    const compact_res = parsed_compact.value.object.get("result").?.object;
    const compact_content = compact_res.get("content").?.array.items[0];
    const compact_text = compact_content.object.get("text").?.string;
    const compact_cap = ContextBudget.for_window(32_768).clamped_mcp_response_bytes(
        .code,
        products.ANTIGRAVITY.mcp_max_response_bytes,
    );
    try testing.expect(compact_text.len <= compact_cap);
}

const UnifiedNativeFake = struct {
    gpa: Allocator,
    log: transcript.Log = .none,
    clock: @import("../clock.zig").Clock,
    selected_model: std.ArrayList(u8) = .empty,
    reply_text: []const u8 = "native reply",
    step_stage: u8 = 0,
    resume_count: u32 = 0,
    loaded_history: std.ArrayList(u8) = .empty,

    const CATALOG = [_]agent_module.Model{
        .{
            .provider = "openai-chatgpt",
            .id = "gpt-5",
            .name = "GPT-5",
            .context_window = 200_000,
        },
        .{
            .provider = "claude-subscription",
            .id = "claude-opus-4-6",
            .name = "Claude Opus 4.6",
            .context_window = 200_000,
        },
    };

    fn deinit(self: *UnifiedNativeFake) void {
        self.selected_model.deinit(self.gpa);
        self.loaded_history.deinit(self.gpa);
    }

    fn on_resume(ctx: ?*anyopaque) void {
        const self: *UnifiedNativeFake = @ptrCast(@alignCast(ctx.?));
        self.resume_count += 1;
        self.loaded_history.clearRetainingCapacity();
    }

    fn agent(self: *UnifiedNativeFake) agent_module.Agent {
        return .{ .context = self, .vtable = &VTABLE };
    }

    const VTABLE: agent_module.Agent.VTable = .{
        .prompt = vt_prompt,
        .steer = vt_steer,
        .abort = vt_abort,
        .next = vt_next,
        .answer = vt_answer,
        .stats = vt_stats,
        .select_model = vt_select_model,
        .models = vt_models,
        .usable = vt_usable,
        .selected = vt_selected,
    };

    fn from(ctx: *anyopaque) *UnifiedNativeFake {
        return @ptrCast(@alignCast(ctx));
    }

    fn reload_from_log(self: *UnifiedNativeFake) Allocator.Error!void {
        const newest = self.log.newest_fn orelse return;
        self.loaded_history.clearRetainingCapacity();
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        var loader: transcript.Loader = .{ .arena = arena_state.allocator() };
        newest(self.log.context, loader.visit()) catch return;
        const assembled = try loader.finish();
        for (assembled.messages) |msg| {
            const role = if (msg.role == .user) "U:" else "A:";
            for (msg.blocks) |blk| {
                if (blk == .text) {
                    try self.loaded_history.appendSlice(self.gpa, role);
                    try self.loaded_history.appendSlice(self.gpa, blk.text);
                    try self.loaded_history.append(self.gpa, '\n');
                }
            }
        }
    }

    fn vt_prompt(ctx: *anyopaque, input: protocol.Input) Allocator.Error!void {
        const self = from(ctx);
        try self.reload_from_log();
        if (self.log.append_fn) |append| {
            var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const at_ms = self.clock.wall_ms();
            const u_blocks = [_]types.Block{.{ .text = input.text }};
            const u_rows = try transcript.rows_of(
                arena,
                .{ .role = .user, .blocks = &u_blocks },
                null,
                .{},
                at_ms,
            );
            for (u_rows) |r| _ = append(self.log.context, at_ms, r, 0);
            const a_blocks = [_]types.Block{.{ .text = self.reply_text }};
            const a_rows = try transcript.rows_of(
                arena,
                .{ .role = .assistant, .blocks = &a_blocks },
                null,
                .{},
                at_ms,
            );
            for (a_rows) |r| _ = append(self.log.context, at_ms, r, 200_000);
        }
        self.step_stage = 1;
    }

    fn vt_steer(_: *anyopaque, _: protocol.Input) Allocator.Error!bool {
        return false;
    }

    fn vt_abort(_: *anyopaque) bool {
        return false;
    }

    fn vt_next(ctx: *anyopaque) ?agent_module.Output {
        const self = from(ctx);
        switch (self.step_stage) {
            1 => {
                self.step_stage = 2;
                return .message_start;
            },
            2 => {
                self.step_stage = 3;
                return .{ .delta = self.reply_text };
            },
            3 => {
                self.step_stage = 4;
                return .{ .message_end = self.reply_text };
            },
            4 => {
                self.step_stage = 0;
                return .done;
            },
            else => return null,
        }
    }

    fn vt_answer(_: *anyopaque, _: agent_module.ApprovalKey, _: bool) void {}

    fn vt_stats(ctx: *anyopaque) agent_module.Stats {
        const self = from(ctx);
        const full = self.selected_model.items;
        if (std.mem.findScalar(u8, full, '/')) |slash| {
            return .{
                .provider = full[0..slash],
                .model = full[slash + 1 ..],
                .context_window = 200_000,
            };
        }
        return .{ .provider = "openai-chatgpt", .model = "gpt-5", .context_window = 200_000 };
    }

    fn vt_select_model(ctx: *anyopaque, model: []const u8) Allocator.Error!void {
        const self = from(ctx);
        self.selected_model.clearRetainingCapacity();
        if (model.len > 0) try self.selected_model.appendSlice(self.gpa, model);
    }

    fn vt_models(_: *anyopaque, _: Allocator) Allocator.Error![]const agent_module.Model {
        return &CATALOG;
    }

    fn vt_usable(_: *anyopaque, _: Allocator, model: []const u8) Allocator.Error!bool {
        return agent_module.listed(&CATALOG, model);
    }

    fn vt_selected(ctx: *anyopaque) []const u8 {
        return from(ctx).selected_model.items;
    }
};

fn drain_runner_turn(runner: *Runner) !void {
    var steps: u32 = 0;
    while (runner.busy()) : (steps += 1) {
        if (steps >= 128) return error.TestUnexpectedResult;
        try runner.step();
    }
}

fn json_rpc_id(gpa: Allocator, line: []const u8) !i64 {
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, line, .{});
    defer parsed.deinit();
    return parsed.value.object.get("id").?.integer;
}

fn feed_end_turn(driver: *BackendDriver, gpa: Allocator, prompt_line: []const u8) !void {
    const id = try json_rpc_id(gpa, prompt_line);
    var buf: [128]u8 = undefined;
    const reply = try std.fmt.bufPrint(
        &buf,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"stopReason\":\"end_turn\"}}}}",
        .{id},
    );
    try driver.feed_line(reply);
}

// no reference test: grep for "unified model catalog" in a0301b53d found no switching tests
test "backend_integration: unified model catalog, mid-session switching, and history handoff" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const session_file = try std.fs.path.join(gpa, &.{ root, "session.json" });
    defer gpa.free(session_file);

    var fake_clock: FakeClock = .{ .wall = 1_700_000_000_000 };
    const clock = fake_clock.clock();

    var agy_child = FakeChild.init(gpa);
    defer agy_child.deinit();
    var agy_driver = BackendDriver.init(gpa, io, clock, .{
        .product = .antigravity,
        .cwd = root,
        .session_id = "s_unified",
        .test_child_ops = agy_child.ops(),
    });
    defer agy_driver.deinit();

    var claude_child = FakeChild.init(gpa);
    defer claude_child.deinit();
    var claude_driver = BackendDriver.init(gpa, io, clock, .{
        .product = .@"claude-code",
        .cwd = root,
        .session_id = "s_unified",
        .test_child_ops = claude_child.ops(),
    });
    defer claude_driver.deinit();

    var claude_legacy: claude_module.ClaudeAgent = .init(gpa, io, clock, .{
        .cwd = root,
        .env = &.{},
        .path_env = "",
    });
    defer claude_legacy.deinit();

    var native_fake: UnifiedNativeFake = .{ .gpa = gpa, .clock = clock };
    defer native_fake.deinit();

    var backend_agent: claude_module.BackendAgent = .{
        .native = native_fake.agent(),
        .claude = &claude_legacy,
        .claude_driver = claude_driver.agent(),
        .antigravity_driver = agy_driver.agent(),
        .on_native_resume_ctx = &native_fake,
        .on_native_resume_fn = UnifiedNativeFake.on_resume,
    };

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    {
        var runner = try Runner.open(gpa, io, &out.writer, .{
            .root = root,
            .session = "s_unified",
            .launch_folder = root,
            .settings_files = .{ .session = session_file },
            .agent = backend_agent.agent(),
            .clock = clock,
            .lock_wait_ms = 0,
            .backend = .ymir,
            .backend_sink = backend_agent.backend_sink(),
        });
        defer runner.close();
        backend_agent.backend = runner.backend;

        var msg_log: MessageLog = .{ .db = runner.writer.db };
        const log = msg_log.log();
        native_fake.log = log;
        agy_driver.set_log(log);
        claude_driver.set_log(log);

        // 1. Unified catalog on .ymir exposes native subscriptions + antigravity + claude-code.
        out.clearRetainingCapacity();
        try runner.handle_line(
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"model/list\"," ++
                "\"params\":{\"session\":\"s_unified\"}}",
        );
        const list_ymir = out.written();
        try testing.expect(std.mem.find(u8, list_ymir, "\"provider\":\"openai-chatgpt\"") != null);
        try testing.expect(
            std.mem.find(u8, list_ymir, "\"provider\":\"claude-subscription\"") != null,
        );
        try testing.expect(std.mem.find(u8, list_ymir, "\"provider\":\"antigravity\"") != null);
        try testing.expect(std.mem.find(u8, list_ymir, "\"provider\":\"claude-code\"") != null);

        // 2. Turn 1 on native (.ymir).
        native_fake.reply_text = "noted FALCON";
        try runner.handle_line(
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/start\"," ++
                "\"params\":{\"session\":\"s_unified\"," ++
                "\"input\":{\"text\":\"remember codeword FALCON\"}}}",
        );
        try drain_runner_turn(&runner);
        try testing.expectEqual(@as(i64, 1), runner.turns);

        // 3. Switch MID-SESSION (turns > 0) to antigravity/gemini-4-neon.
        try runner.handle_line(
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"settings/write\"," ++
                "\"params\":{\"session\":\"s_unified\",\"scope\":\"session\"," ++
                "\"key\":\"model\",\"value\":\"antigravity/gemini-4-neon\"}}",
        );
        try testing.expectEqual(claude_module.Backend.antigravity, runner.backend);
        try testing.expectEqual(claude_module.Backend.antigravity, backend_agent.backend);

        // Unified catalog while on .antigravity STILL exposes native subscriptions.
        out.clearRetainingCapacity();
        try runner.handle_line(
            "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"model/list\"," ++
                "\"params\":{\"session\":\"s_unified\"}}",
        );
        const list_agy = out.written();
        try testing.expect(
            std.mem.find(u8, list_agy, "\"provider\":\"claude-subscription\"") != null,
        );
        try testing.expect(std.mem.find(u8, list_agy, "\"provider\":\"openai-chatgpt\"") != null);
        try testing.expect(std.mem.find(u8, list_agy, "\"provider\":\"antigravity\"") != null);

        // 4. Turn 2 on antigravity: receives handoff preamble from Turn 1 and persists reply.
        try runner.handle_line(
            "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"turn/start\"," ++
                "\"params\":{\"session\":\"s_unified\"," ++
                "\"input\":{\"text\":\"what is the codeword?\"}}}",
        );
        try agy_driver.feed_line(
            \\{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}
        );
        try agy_driver.feed_line(
            \\{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-s1"}}
        );
        // Complete deferred ACP session/set_model (id=3) so ready fires and flushes held_prompt.
        try agy_driver.feed_line(
            \\{"jsonrpc":"2.0","id":3,"result":{}}
        );
        // Verify handoff preamble reached ACP child with Turn 1 context.
        const t2_prompt = agy_child.written.items[agy_child.written.items.len - 1];
        try testing.expect(std.mem.find(u8, t2_prompt, "Earlier conversation turns") != null);
        try testing.expect(std.mem.find(u8, t2_prompt, "remember codeword FALCON") != null);
        try testing.expect(std.mem.find(u8, t2_prompt, "noted FALCON") != null);
        try testing.expect(std.mem.find(u8, t2_prompt, "what is the codeword?") != null);

        try agy_driver.feed_line(
            "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{" ++
                "\"sessionId\":\"agy-s1\",\"update\":{\"sessionUpdate\":" ++
                "\"agent_message_chunk\",\"content\":{\"type\":\"text\"," ++
                "\"text\":\"your codeword is FALCON\"}}}}",
        );
        try feed_end_turn(&agy_driver, gpa, t2_prompt);
        try drain_runner_turn(&runner);
        try testing.expectEqual(@as(i64, 2), runner.turns);

        // 5. Consecutive Turn 3 on antigravity sends NO redundant handoff preamble.
        try runner.handle_line(
            "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"turn/start\"," ++
                "\"params\":{\"session\":\"s_unified\"," ++
                "\"input\":{\"text\":\"stay on neon\"}}}",
        );
        const t3_prompt = agy_child.written.items[agy_child.written.items.len - 1];
        try testing.expect(std.mem.find(u8, t3_prompt, "Earlier conversation turns") == null);
        try testing.expect(std.mem.find(u8, t3_prompt, "stay on neon") != null);
        try agy_driver.feed_line(
            "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{" ++
                "\"sessionId\":\"agy-s1\",\"update\":{\"sessionUpdate\":" ++
                "\"agent_message_chunk\",\"content\":{\"type\":\"text\"," ++
                "\"text\":\"neon ok\"}}}}",
        );
        try feed_end_turn(&agy_driver, gpa, t3_prompt);
        try drain_runner_turn(&runner);

        // 6. Switch MID-SESSION back to native (claude-subscription).
        try runner.handle_line(
            "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"settings/write\"," ++
                "\"params\":{\"session\":\"s_unified\",\"scope\":\"session\"," ++
                "\"key\":\"model\",\"value\":\"claude-subscription/claude-opus-4-6\"}}",
        );
        try testing.expectEqual(claude_module.Backend.ymir, runner.backend);
        try testing.expectEqual(claude_module.Backend.ymir, backend_agent.backend);

        native_fake.reply_text = "native saw neon turns";
        try runner.handle_line(
            "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"turn/start\"," ++
                "\"params\":{\"session\":\"s_unified\"," ++
                "\"input\":{\"text\":\"recap everything\"}}}",
        );
        try drain_runner_turn(&runner);
        try testing.expectEqual(@as(u32, 1), native_fake.resume_count);
        try testing.expect(
            std.mem.find(u8, native_fake.loaded_history.items, "remember codeword FALCON") != null,
        );
        try testing.expect(
            std.mem.find(u8, native_fake.loaded_history.items, "your codeword is FALCON") != null,
        );
        try testing.expect(
            std.mem.find(u8, native_fake.loaded_history.items, "neon ok") != null,
        );

        // 7. Switch back to antigravity: Turn 5 handoff carries ONLY Turn 4 (not Turn 1).
        try runner.handle_line(
            "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"settings/write\"," ++
                "\"params\":{\"session\":\"s_unified\",\"scope\":\"session\"," ++
                "\"key\":\"model\",\"value\":\"antigravity/gemini-4-neon\"}}",
        );
        try runner.handle_line(
            "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"turn/start\"," ++
                "\"params\":{\"session\":\"s_unified\"," ++
                "\"input\":{\"text\":\"back on neon\"}}}",
        );
        const t5_prompt = agy_child.written.items[agy_child.written.items.len - 1];
        try testing.expect(std.mem.find(u8, t5_prompt, "Earlier conversation turns") != null);
        try testing.expect(std.mem.find(u8, t5_prompt, "recap everything") != null);
        try testing.expect(std.mem.find(u8, t5_prompt, "native saw neon turns") != null);
        try testing.expect(std.mem.find(u8, t5_prompt, "remember codeword FALCON") == null);
        try feed_end_turn(&agy_driver, gpa, t5_prompt);
        try drain_runner_turn(&runner);
    }

    // 8. Reopening session.db preserves the last switched backend (.antigravity).
    out.clearRetainingCapacity();
    var reopened = try Runner.open(gpa, io, &out.writer, .{
        .root = root,
        .session = "s_unified",
        .launch_folder = root,
        .settings_files = .{ .session = session_file },
        .agent = backend_agent.agent(),
        .clock = clock,
        .lock_wait_ms = 0,
        .backend_sink = backend_agent.backend_sink(),
    });
    defer reopened.close();
    try testing.expectEqual(claude_module.Backend.antigravity, reopened.backend);
}

// no reference test: grep for "set_thinking" on BackendDriver in a0301b53d found no tests
test "backend_integration: on-the-fly set_thinking propagates before open and mid-session" {
    const gpa = testing.allocator;
    const io = testing.io;
    var clock_state: SystemClock = .{ .io = io };
    const clock = clock_state.clock();

    var agy_child = FakeChild.init(gpa);
    defer agy_child.deinit();
    var agy_driver = BackendDriver.init(gpa, io, clock, .{
        .product = .antigravity,
        .cwd = "/tmp",
        .session_id = "s_effort",
        .test_child_ops = agy_child.ops(),
    });
    defer agy_driver.deinit();

    // Before prepare/open: owned buffer stores level and prepare() passes it to Session.
    try agy_driver.set_thinking(.high);
    try testing.expectEqualStrings("high", agy_driver.config.thinking_level);
    try agy_driver.open();
    try testing.expectEqualStrings("high", agy_driver.session.level);

    // Complete ACP handshake so child_alive is true, then change effort mid-session.
    try agy_driver.feed_line(
        \\{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}
    );
    try agy_driver.feed_line(
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"sessionId\":\"agy-eff\"," ++
            "\"configOptions\":[{\"id\":\"thinking_level\"," ++
            "\"category\":\"thought_level\",\"currentValue\":\"high\"}]}}",
    );
    const before_low = agy_child.written.items.len;
    try agy_driver.set_thinking(.low);
    try testing.expectEqualStrings("low", agy_driver.config.thinking_level);
    try testing.expect(agy_child.written.items.len > before_low);
    const low_wire = agy_child.written.items[agy_child.written.items.len - 1];
    try testing.expect(std.mem.find(u8, low_wire, "set_config_option") != null);
    try testing.expect(std.mem.find(u8, low_wire, "\"configId\":\"thinking_level\"") != null);
    try testing.expect(std.mem.find(u8, low_wire, "\"low\"") != null);

    try agy_driver.set_thinking(.xhigh);
    try testing.expectEqualStrings("xhigh", agy_driver.config.thinking_level);
    const xhigh_wire = agy_child.written.items[agy_child.written.items.len - 1];
    try testing.expect(std.mem.find(u8, xhigh_wire, "\"xhigh\"") != null);

    // Stream-json (claude-code) also stores owned effort level cleanly without leaks.
    var claude_child = FakeChild.init(gpa);
    defer claude_child.deinit();
    var claude_driver = BackendDriver.init(gpa, io, clock, .{
        .product = .@"claude-code",
        .cwd = "/tmp",
        .session_id = "s_effort_cc",
        .test_child_ops = claude_child.ops(),
    });
    defer claude_driver.deinit();
    try claude_driver.set_thinking(.medium);
    try claude_driver.prepare();
    try testing.expectEqualStrings("medium", claude_driver.session.level);
    try claude_driver.set_thinking(.off);
    try testing.expectEqualStrings("off", claude_driver.session.level);
}

// no reference test: grep for "HANDOFF_CONTEXT_BYTES_MAX" in a0301b53d found no cap tests
test "backend_integration: cross-backend handoff stays bounded at HANDOFF_CONTEXT_BYTES_MAX" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var fake_clock: FakeClock = .{ .wall = 1_700_000_000_000 };
    const clock = fake_clock.clock();

    var agy_child = FakeChild.init(gpa);
    defer agy_child.deinit();
    var agy_driver = BackendDriver.init(gpa, io, clock, .{
        .product = .antigravity,
        .cwd = root,
        .session_id = "s_cap",
        .test_child_ops = agy_child.ops(),
    });
    defer agy_driver.deinit();

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var runner = try Runner.open(gpa, io, &out.writer, .{
        .root = root,
        .session = "s_cap",
        .launch_folder = root,
        .settings_files = .{},
        .agent = agy_driver.agent(),
        .clock = clock,
        .lock_wait_ms = 0,
        .backend = .antigravity,
    });
    defer runner.close();

    var msg_log: MessageLog = .{ .db = runner.writer.db };
    const log = msg_log.log();
    agy_driver.set_log(log);

    // Seed 24 KiB of prior transcript turns (> HANDOFF_CONTEXT_BYTES_MAX = 16 KiB).
    const big = try gpa.alloc(u8, 6 * 1024);
    defer gpa.free(big);
    @memset(big, 'x');
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (0..4) |idx| {
        const blocks = [_]types.Block{.{ .text = big }};
        const rows = try transcript.rows_of(
            arena,
            .{ .role = if (idx % 2 == 0) .user else .assistant, .blocks = &blocks },
            null,
            .{},
            @intCast(idx + 1),
        );
        for (rows) |r| _ = log.append_fn.?(log.context, @intCast(idx + 1), r, 0);
    }

    try agy_driver.agent().prompt(.{ .text = "continue" });
    try testing.expect(agy_driver.session.pending_handoff.len > 0);
    try testing.expect(
        agy_driver.session.pending_handoff.len <= BackendDriver.HANDOFF_CONTEXT_BYTES_MAX,
    );
    try testing.expect(std.unicode.utf8ValidateSlice(agy_driver.session.pending_handoff));
}

test "backend_integration: cross-backend handoff respects fold_keep and recent turns" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var fake_clock: FakeClock = .{ .wall = 1_700_000_000_000 };
    const clock = fake_clock.clock();

    var agy_child = FakeChild.init(gpa);
    defer agy_child.deinit();
    var agy_driver = BackendDriver.init(gpa, io, clock, .{
        .product = .antigravity,
        .cwd = root,
        .session_id = "s_fold_handoff",
        .test_child_ops = agy_child.ops(),
    });
    defer agy_driver.deinit();

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var runner = try Runner.open(gpa, io, &out.writer, .{
        .root = root,
        .session = "s_fold_handoff",
        .launch_folder = root,
        .settings_files = .{},
        .agent = agy_driver.agent(),
        .clock = clock,
        .lock_wait_ms = 0,
        .backend = .antigravity,
    });
    defer runner.close();

    var msg_log: MessageLog = .{ .db = runner.writer.db };
    const log = msg_log.log();
    agy_driver.set_log(log);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const append_msg = struct {
        fn run(
            a: Allocator,
            l: transcript.Log,
            role: types.Role,
            body: []const u8,
            mark: transcript.Mark,
            at_ms: i64,
        ) !i64 {
            const blocks = [_]types.Block{.{ .text = body }};
            const rows = try transcript.rows_of(
                a,
                .{ .role = role, .blocks = &blocks },
                null,
                mark,
                at_ms,
            );
            var last_n: i64 = 0;
            for (rows) |r| {
                if (l.append_fn.?(l.context, at_ms, r, 0)) |n| last_n = n;
            }
            return last_n;
        }
    }.run;

    // 1. Ancient pre-fold turns and an old fold summary that must never be resurrected.
    _ = try append_msg(arena, log, .user, "ANCIENT_PREFOLD_USER_TURN", .{}, 1);
    _ = try append_msg(arena, log, .assistant, "ANCIENT_PREFOLD_ASSISTANT_TURN", .{}, 2);
    _ = try append_msg(
        arena,
        log,
        .user,
        "[ymir summary] ANCIENT_OLD_SUMMARY_MUST_NOT_APPEAR",
        .{ .fold_keep = 1 },
        3,
    );

    // 2. Kept recent turns (in Portuguese) before the latest fold.
    const keep_row = try append_msg(
        arena,
        log,
        .user,
        "Olá, por favor corrija o bug no parser.",
        .{},
        4,
    );
    _ = try append_msg(
        arena,
        log,
        .assistant,
        "Vou verificar o parser agora mesmo.",
        .{},
        5,
    );

    // 3. Oversized latest fold summary (> 16 KiB) with fold_keep = keep_row.
    const filler = try gpa.alloc(u8, 20 * 1024);
    defer gpa.free(filler);
    @memset(filler, 's');
    const big_summary = try std.fmt.allocPrint(
        arena,
        "[ymir summary] LATEST_FOLD_SUMMARY_HEAD\n{s}\nLATEST_FOLD_SUMMARY_TAIL",
        .{filler},
    );
    _ = try append_msg(arena, log, .user, big_summary, .{ .fold_keep = keep_row }, 6);

    // 4. Another recent turn after the latest fold.
    _ = try append_msg(arena, log, .user, "Obrigado, continue com o ajuste.", .{}, 7);

    try agy_driver.agent().prompt(.{ .text = "vamos lá" });
    const handoff = agy_driver.session.pending_handoff;
    try testing.expect(handoff.len > 0);
    try testing.expect(handoff.len <= BackendDriver.HANDOFF_CONTEXT_BYTES_MAX);
    try testing.expect(std.unicode.utf8ValidateSlice(handoff));

    // Header reminds the model to keep the user's language.
    try testing.expect(std.mem.find(u8, handoff, "user's language") != null);

    // All recent turns (>= keep_row) arrive intact.
    const pos_t1 = std.mem.find(u8, handoff, "Olá, por favor corrija o bug no parser.");
    const pos_t2 = std.mem.find(u8, handoff, "Vou verificar o parser agora mesmo.");
    const pos_t3 = std.mem.find(u8, handoff, "Obrigado, continue com o ajuste.");
    try testing.expect(pos_t1 != null);
    try testing.expect(pos_t2 != null);
    try testing.expect(pos_t3 != null);

    // Latest summary arrives (both head and tail via clean clip) BEFORE the recent turns.
    const pos_sum_head = std.mem.find(u8, handoff, "LATEST_FOLD_SUMMARY_HEAD");
    const pos_sum_tail = std.mem.find(u8, handoff, "LATEST_FOLD_SUMMARY_TAIL");
    try testing.expect(pos_sum_head != null);
    try testing.expect(pos_sum_tail != null);
    try testing.expect(pos_sum_head.? < pos_t1.?);
    try testing.expect(pos_t1.? < pos_t2.?);
    try testing.expect(pos_t2.? < pos_t3.?);

    // Ancient pre-fold summary and turns are never resurrected.
    try testing.expect(std.mem.find(u8, handoff, "ANCIENT_OLD_SUMMARY_MUST_NOT_APPEAR") == null);
    try testing.expect(std.mem.find(u8, handoff, "ANCIENT_PREFOLD_USER_TURN") == null);
    try testing.expect(std.mem.find(u8, handoff, "ANCIENT_PREFOLD_ASSISTANT_TURN") == null);
}

// no reference test: real-time ACP cancel-and-reprompt steer and runner queue isolation are new
test "backend_integration: acp mid-stream steer cancels and reprompts while queue stays queued" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fake_clock: FakeClock = .{ .wall = 1_700_000_000_000 };
    const clock = fake_clock.clock();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];

    var agy_child = FakeChild.init(gpa);
    defer agy_child.deinit();

    var agy_driver = BackendDriver.init(gpa, io, clock, .{
        .product = .antigravity,
        .cwd = root,
        .test_child_ops = agy_child.ops(),
    });
    defer agy_driver.deinit();
    try agy_driver.open();
    try agy_driver.feed_line(
        \\{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}
    );
    try agy_driver.feed_line(
        \\{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-rt"}}
    );

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var runner = try Runner.open(gpa, io, &out.writer, .{
        .root = root,
        .session = "s_agy_rt",
        .launch_folder = root,
        .settings_files = .{},
        .agent = agy_driver.agent(),
        .clock = clock,
        .lock_wait_ms = 0,
        .backend = .antigravity,
    });
    defer runner.close();

    // 1. Start turn 1 and stream a partial chunk so runner.message_id is open.
    try runner.handle_line(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\"," ++
            "\"params\":{\"session\":\"s_agy_rt\",\"input\":{\"text\":\"write an essay\"}}}",
    );
    try agy_driver.feed_line(
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{" ++
            "\"sessionId\":\"agy-rt\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\"," ++
            "\"content\":{\"type\":\"text\",\"text\":\"Long intro...\"}}}}",
    );
    try runner.step(); // message_start
    try runner.step(); // delta
    try testing.expect(runner.message_id.items.len > 0);
    try testing.expect(runner.busy());

    // 2. Enqueue a .queue message: must stay strictly in runner.queue (never sent to ACP).
    const written_before_queue = agy_child.written.items.len;
    try runner.handle_line(
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/start\"," ++
            "\"params\":{\"session\":\"s_agy_rt\"," ++
            "\"input\":{\"text\":\"follow up queued\"},\"mode\":\"queue\"}}",
    );
    try testing.expectEqual(@as(usize, 1), runner.queue.len());
    try runner.step(); // pending: .queue is NOT dispatched mid-turn
    try testing.expectEqual(@as(usize, 1), runner.queue.len());
    try testing.expectEqual(written_before_queue, agy_child.written.items.len);
    try testing.expect(!agy_driver.agent().steer_pending());

    // 3. Send a .steer while runner.message_id is STILL OPEN -> dispatches immediately!
    try runner.handle_line(
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"turn/start\"," ++
            "\"params\":{\"session\":\"s_agy_rt\"," ++
            "\"input\":{\"text\":\"write a haiku instead\"},\"mode\":\"steer\"}}",
    );
    try testing.expectEqual(@as(usize, 2), runner.queue.len());
    try runner.step();
    // Steer left runner.queue (queue entry stays!), and ACP received session/cancel.
    try testing.expectEqual(@as(usize, 1), runner.queue.len());
    try testing.expectEqual(written_before_queue + 1, agy_child.written.items.len);
    try testing.expect(
        std.mem.find(u8, agy_child.written.items[written_before_queue], "session/cancel") != null,
    );

    // 4. ACP replies cancelled to prompt 1 -> partial message closes cleanly, no turn failure,
    // and steer immediately flushes as the next session/prompt!
    try agy_driver.feed_line(
        \\{"jsonrpc":"2.0","id":3,"result":{"stopReason":"cancelled"}}
    );
    try testing.expectEqual(written_before_queue + 2, agy_child.written.items.len);
    const reprompt = agy_child.written.items[written_before_queue + 1];
    try testing.expect(std.mem.find(u8, reprompt, "session/prompt") != null);
    try testing.expect(std.mem.find(u8, reprompt, "write a haiku instead") != null);

    // Pump partial message_end; turn stays busy (NOT failed/interrupted).
    try runner.step();
    try testing.expect(runner.busy());
    try testing.expectEqual(@as(usize, 0), runner.message_id.items.len);
    try testing.expect(std.mem.find(u8, out.written(), "\"status\":\"failed\"") == null);
    try testing.expect(std.mem.find(u8, out.written(), "\"status\":\"interrupted\"") == null);

    // 5. Model replies to steer and finishes turn 1 -> runner drains .queue as prompt 2!
    try agy_driver.feed_line(
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{" ++
            "\"sessionId\":\"agy-rt\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\"," ++
            "\"content\":{\"type\":\"text\",\"text\":\"Haiku line\"}}}}",
    );
    try agy_driver.feed_line(
        \\{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}
    );
    var steps: usize = 0;
    while (steps < 16 and runner.queue.len() > 0) : (steps += 1) {
        try runner.step();
    }
    try testing.expectEqual(@as(usize, 0), runner.queue.len());
    try testing.expect(runner.busy());
    try testing.expectEqual(@as(i64, 2), runner.turns);
    const queued_prompt = agy_child.written.items[agy_child.written.items.len - 1];
    try testing.expect(std.mem.find(u8, queued_prompt, "follow up queued") != null);

    // 6. Finish turn 2 cleanly.
    try agy_driver.feed_line(
        \\{"jsonrpc":"2.0","id":5,"result":{"stopReason":"end_turn"}}
    );
    steps = 0;
    while (steps < 16 and runner.busy()) : (steps += 1) {
        try runner.step();
    }
    try testing.expect(!runner.busy());
    try testing.expectEqual(protocol.TurnStatus.completed, runner.last_status);
}

// no reference test: antigravity handshake lock serialization is new in Ymir Zig server
test "backend_integration: antigravity handshake lock serializes concurrent subagents" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home_len = try tmp.dir.realPath(io, &home_buf);
    const home = home_buf[0..home_len];

    var arena1: std.heap.ArenaAllocator = .init(gpa);
    defer arena1.deinit();
    var lock1 = try BackendDriver.acquire_agy_handshake_lock(
        io,
        arena1.allocator(),
        home,
        2_000,
    );
    var released = false;
    defer if (!released) lock1.release(io);

    // While subagent 1 holds the handshake lock, a concurrent acquirer times out cleanly.
    var arena2: std.heap.ArenaAllocator = .init(gpa);
    defer arena2.deinit();
    try testing.expectError(
        error.Timeout,
        BackendDriver.acquire_agy_handshake_lock(io, arena2.allocator(), home, 30),
    );

    // Once subagent 1 finishes initialize and releases, subagent 2 acquires immediately.
    lock1.release(io);
    released = true;
    var lock2 = try BackendDriver.acquire_agy_handshake_lock(
        io,
        arena2.allocator(),
        home,
        2_000,
    );
    lock2.release(io);
}

// no reference test: ACP thinking-before-tool message boundary is specific to Ymir Zig ACP backend
test "backend_integration: acp thinking before tool call places final reply after tool call" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];

    var fake_clock: FakeClock = .{ .wall = 1_700_000_000_000 };
    const clock = fake_clock.clock();

    var agy_child = FakeChild.init(gpa);
    defer agy_child.deinit();
    var agy_driver = BackendDriver.init(gpa, io, clock, .{
        .product = .antigravity,
        .cwd = root,
        .test_child_ops = agy_child.ops(),
    });
    defer agy_driver.deinit();
    try agy_driver.open();

    // Complete ACP initialize + session/new handshake.
    try agy_driver.feed_line(
        \\{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}
    );
    try agy_driver.feed_line(
        \\{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-order","models":{"currentModelId":"gemini-4-neon"}}}
    );

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var runner = try Runner.open(gpa, io, &out.writer, .{
        .root = root,
        .session = "s_agy_order",
        .launch_folder = root,
        .settings_files = .{},
        .agent = agy_driver.agent(),
        .clock = clock,
        .lock_wait_ms = 0,
        .backend = .antigravity,
    });
    defer runner.close();

    // 1. Start turn.
    try runner.handle_line(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\"," ++
            "\"params\":{\"session\":\"s_agy_order\",\"input\":{\"text\":\"summarize plano\"}}}",
    );

    // 2. Thinking before tool call, then tool call start/end, then thinking, then final reply.
    try agy_driver.feed_line(
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{" ++
            "\"sessionId\":\"agy-order\",\"update\":{\"sessionUpdate\":\"agent_thought_chunk\"," ++
            "\"content\":{\"type\":\"text\",\"text\":\"Let me inspect plano.md first.\"}}}}",
    );
    try agy_driver.feed_line(
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{" ++
            "\"sessionId\":\"agy-order\",\"update\":{\"sessionUpdate\":\"tool_call\"," ++
            "\"toolCallId\":\"call_1\",\"name\":\"mcp_ymir_codemode\"," ++
            "\"args\":{\"code\":\"return 1\"},\"status\":\"in_progress\"}}}",
    );
    try agy_driver.feed_line(
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{" ++
            "\"sessionId\":\"agy-order\",\"update\":{\"sessionUpdate\":\"tool_call_update\"," ++
            "\"toolCallId\":\"call_1\",\"status\":\"completed\",\"rawOutput\":\"ok\"}}}",
    );
    try agy_driver.feed_line(
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{" ++
            "\"sessionId\":\"agy-order\",\"update\":{\"sessionUpdate\":\"agent_thought_chunk\"," ++
            "\"content\":{\"type\":\"text\",\"text\":\"Now write the answer.\"}}}}",
    );
    try agy_driver.feed_line(
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{" ++
            "\"sessionId\":\"agy-order\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\"," ++
            "\"content\":{\"type\":\"text\",\"text\":\"Final answer after tools.\"}}}}",
    );
    try agy_driver.feed_line(
        \\{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}
    );

    var steps: usize = 0;
    while (steps < 32 and runner.busy()) : (steps += 1) {
        try runner.step();
    }
    try testing.expect(!runner.busy());
    try testing.expectEqual(protocol.TurnStatus.completed, runner.last_status);

    const wire_log = out.written();
    const first_thought_pos = std.mem.find(u8, wire_log, "Let me inspect plano.md first.") orelse
        return error.TestExpectedEqual;
    const second_thought_pos = std.mem.find(u8, wire_log, "Now write the answer.") orelse
        return error.TestExpectedEqual;
    const tool_started_pos = std.mem.find(u8, wire_log, "\"kind\":\"tool_call\"") orelse
        return error.TestExpectedEqual;
    const msg_started_pos = std.mem.find(u8, wire_log, "\"kind\":\"agent_message\"") orelse
        return error.TestExpectedEqual;
    // Reasoning items stream in order before tool call and before the final reply; no empty
    // agent_message opens before the tool call.
    try testing.expect(std.mem.find(u8, wire_log, "\"kind\":\"reasoning\"") != null);
    try testing.expect(first_thought_pos < tool_started_pos);
    try testing.expect(tool_started_pos < second_thought_pos);
    try testing.expect(second_thought_pos < msg_started_pos);
    try testing.expect(std.mem.find(u8, wire_log, "Final answer after tools.") != null);
    // 3. Turn 2: preamble text before tool + final text after tool produces two distinct messages.
    const mark = wire_log.len;
    try runner.handle_line(
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/start\"," ++
            "\"params\":{\"session\":\"s_agy_order\",\"input\":{\"text\":\"check again\"}}}",
    );
    try agy_driver.feed_line(
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{" ++
            "\"sessionId\":\"agy-order\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\"," ++
            "\"content\":{\"type\":\"text\",\"text\":\"Checking now.\"}}}}",
    );
    try agy_driver.feed_line(
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{" ++
            "\"sessionId\":\"agy-order\",\"update\":{\"sessionUpdate\":\"tool_call\"," ++
            "\"toolCallId\":\"call_2\",\"name\":\"mcp_ymir_codemode\"," ++
            "\"args\":{\"code\":\"return 2\"},\"status\":\"in_progress\"}}}",
    );
    try agy_driver.feed_line(
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{" ++
            "\"sessionId\":\"agy-order\",\"update\":{\"sessionUpdate\":\"tool_call_update\"," ++
            "\"toolCallId\":\"call_2\",\"status\":\"completed\",\"rawOutput\":\"ok2\"}}}",
    );
    try agy_driver.feed_line(
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{" ++
            "\"sessionId\":\"agy-order\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\"," ++
            "\"content\":{\"type\":\"text\",\"text\":\"All done.\"}}}}",
    );
    try agy_driver.feed_line(
        \\{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}
    );
    steps = 0;
    while (steps < 32 and runner.busy()) : (steps += 1) {
        try runner.step();
    }
    try testing.expect(!runner.busy());
    const turn2 = out.written()[mark..];
    const preamble_pos = std.mem.find(u8, turn2, "Checking now.") orelse
        return error.TestExpectedEqual;
    const tool2_pos = std.mem.find(u8, turn2, "\"kind\":\"tool_call\"") orelse
        return error.TestExpectedEqual;
    const reply2_pos = std.mem.find(u8, turn2, "All done.") orelse
        return error.TestExpectedEqual;
    try testing.expect(preamble_pos < tool2_pos);
    try testing.expect(tool2_pos < reply2_pos);
}

// reference: src/agent_core/agent_core.odin:1858 (every answer counts in usage accounting)
// reference: src/spend/cost.odin:7 (an explicit provider zero has known=1)
test "backend_integration: no-usage prompts count 1 call on claude-code and after usage" {
    const gpa = testing.allocator;
    const io = testing.io;
    var clock_state: FakeClock = .{ .wall = 1_700_000_000_000 };
    const clock = clock_state.clock();

    // Part A: stream-json (claude-code) with no usage across 2 prompts and a 3-tool-round prompt.
    {
        var fake_child = FakeChild.init(gpa);
        defer fake_child.deinit();
        var driver = BackendDriver.init(gpa, io, clock, .{
            .product = .@"claude-code",
            .cwd = "/tmp",
            .test_child_ops = fake_child.ops(),
        });
        defer driver.deinit();
        try driver.open();
        try driver.feed_line(
            "{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"cc-no-usage\"," ++
                "\"model\":\"claude-haiku-4-5\",\"tools\":[\"mcp__ymir__codemode\"]," ++
                "\"mcp_servers\":[{\"name\":\"ymir\",\"status\":\"connected\"}]}",
        );

        const Drain = struct {
            fn all(d: *BackendDriver) void {
                var n: u32 = 0;
                while (n < 64) : (n += 1) {
                    const ev = d.agent().next() orelse break;
                    if (ev == .pending) break;
                }
            }
        };

        // Prompt 1: no usage.
        try driver.agent().prompt(.{ .text = "first" });
        try driver.feed_line(
            "{\"type\":\"assistant\",\"message\":{\"content\":" ++
                "[{\"type\":\"text\",\"text\":\"one\"}]}}",
        );
        try driver.feed_line(
            "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false," ++
                "\"result\":\"one\",\"session_id\":\"cc-no-usage\"}",
        );
        Drain.all(&driver);
        try testing.expectEqual(@as(i64, 1), driver.agent().stats().reported);
        try testing.expectEqual(@as(i64, 0), driver.agent().stats().unknown);

        // Prompt 2: no usage.
        try driver.agent().prompt(.{ .text = "second" });
        try driver.feed_line(
            "{\"type\":\"assistant\",\"message\":{\"content\":" ++
                "[{\"type\":\"text\",\"text\":\"two\"}]}}",
        );
        try driver.feed_line(
            "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false," ++
                "\"result\":\"two\",\"session_id\":\"cc-no-usage\"}",
        );
        Drain.all(&driver);
        try testing.expectEqual(@as(i64, 2), driver.agent().stats().reported);
        try testing.expectEqual(@as(i64, 0), driver.agent().stats().unknown);

        // Prompt 3: 3 tool rounds, no usage anywhere -> counts +1 call (total 3).
        try driver.agent().prompt(.{ .text = "third" });
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        for (1..4) |round| {
            const tool_msg = try std.fmt.allocPrint(
                arena,
                "{{\"type\":\"assistant\",\"message\":{{\"content\":[{{\"type\":\"tool_use\"," ++
                    "\"id\":\"tu_{d}\",\"name\":\"mcp__ymir__codemode\"," ++
                    "\"input\":{{\"code\":\"return {d}\"}}}}]}}}}",
                .{ round, round },
            );
            try driver.feed_line(tool_msg);
            const res_msg = try std.fmt.allocPrint(
                arena,
                "{{\"type\":\"user\",\"message\":{{\"content\":[{{\"type\":\"tool_result\"," ++
                    "\"tool_use_id\":\"tu_{d}\",\"content\":\"ok\"}}]}}}}",
                .{round},
            );
            try driver.feed_line(res_msg);
            Drain.all(&driver);
            try testing.expectEqual(@as(i64, 2), driver.agent().stats().reported);
        }
        try driver.feed_line(
            "{\"type\":\"assistant\",\"message\":{\"content\":" ++
                "[{\"type\":\"text\",\"text\":\"three\"}]}}",
        );
        try driver.feed_line(
            "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false," ++
                "\"result\":\"three\",\"session_id\":\"cc-no-usage\"}",
        );
        Drain.all(&driver);
        try testing.expectEqual(@as(i64, 3), driver.agent().stats().reported);
        try testing.expectEqual(@as(i64, 0), driver.agent().stats().unknown);
    }

    // Part B: ACP context-only update on prompt 2 after prompt 1 had tokens does not bump calls.
    {
        var fake_child = FakeChild.init(gpa);
        defer fake_child.deinit();
        var driver = BackendDriver.init(gpa, io, clock, .{
            .product = .antigravity,
            .cwd = "/tmp",
            .test_child_ops = fake_child.ops(),
        });
        defer driver.deinit();
        try driver.open();
        try driver.feed_line(
            \\{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}
        );
        try driver.feed_line("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"sessionId\":" ++
            "\"agy-mixed\",\"models\":{\"currentModelId\":\"gemini-4-neon\"}}}");

        const head = "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{" ++
            "\"sessionId\":\"agy-mixed\",\"update\":{";
        const Drain = struct {
            fn all(d: *BackendDriver) void {
                var n: u32 = 0;
                while (n < 64) : (n += 1) {
                    const ev = d.agent().next() orelse break;
                    if (ev == .pending) break;
                }
            }
        };

        try driver.agent().prompt(.{ .text = "with usage" });
        try driver.feed_line(head ++ "\"sessionUpdate\":\"agent_message_chunk\"," ++
            "\"content\":{\"type\":\"text\",\"text\":\"ok\"}}}}");
        try driver.feed_line("{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"stopReason\":" ++
            "\"end_turn\",\"usage\":{\"inputTokens\":100,\"outputTokens\":20}}}");
        Drain.all(&driver);
        try testing.expectEqual(@as(i64, 1), driver.agent().stats().unknown);
        try testing.expectEqual(@as(i64, 0), driver.agent().stats().reported);

        // Prompt 2: context-only update mid-turn must leave call count at 1 until tokens arrive.
        try driver.agent().prompt(.{ .text = "second with ctx then usage" });
        try driver.feed_line(head ++
            "\"sessionUpdate\":\"usage_update\",\"used\":5000,\"size\":1048576}}}");
        Drain.all(&driver);
        try testing.expectEqual(@as(i64, 1), driver.agent().stats().unknown);
        try driver.feed_line(head ++ "\"sessionUpdate\":\"agent_message_chunk\"," ++
            "\"content\":{\"type\":\"text\",\"text\":\"ok2\"}}}}");
        try driver.feed_line("{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"stopReason\":" ++
            "\"end_turn\",\"usage\":{\"inputTokens\":200,\"outputTokens\":30}}}");
        Drain.all(&driver);
        const st = driver.agent().stats();
        try testing.expectEqual(@as(i64, 2), st.unknown);
        try testing.expectEqual(@as(i64, 0), st.reported);
        try testing.expectEqual(@as(i64, 300), st.input);
        try testing.expectEqual(@as(i64, 50), st.output);
    }
}

test "backend_integration: proxied per-call rows record usage, timing, calls and nulls" {
    const sqlite = @import("../store/sqlite.zig");
    const gpa = testing.allocator;
    const io = testing.io;

    const Helper = struct {
        fn advance(c: *FakeClock, ms: i64) void {
            c.wall += ms;
            c.monotonic += @as(u64, @intCast(ms)) * std.time.ns_per_ms;
        }

        fn drain(d: *BackendDriver) void {
            var n: u32 = 0;
            while (n < 128) : (n += 1) {
                const ev = d.agent().next() orelse break;
                if (ev == .pending) break;
            }
        }
    };

    const ParsedBlock = struct {
        type: []const u8,
        text: ?[]const u8 = null,
        thinking: ?[]const u8 = null,
        id: ?[]const u8 = null,
        name: ?[]const u8 = null,
        arguments: ?struct {
            code: ?[]const u8 = null,
        } = null,
    };
    const ParsedUsage = struct {
        input: ?i64 = null,
        output: ?i64 = null,
        cacheRead: ?i64 = null,
        cacheWrite: ?i64 = null,
        thinking: ?i64 = null,
        cost: ?struct { total: f64 } = null,
        costAccounting: ?struct {
            reported: f64,
            estimated: f64,
            known: u8,
            estimates: u8,
            unknown: u8,
        } = null,
    };
    const ParsedRow = struct {
        role: []const u8,
        model: ?[]const u8 = null,
        stopReason: ?[]const u8 = null,
        toolCallId: ?[]const u8 = null,
        toolName: ?[]const u8 = null,
        isError: ?bool = null,
        request_start_ms: ?i64 = null,
        request_end_ms: ?i64 = null,
        first_token_ms: ?i64 = null,
        usage: ?ParsedUsage = null,
        content: []const ParsedBlock = &.{},
    };

    // Part A: claude-code two-call turn (codemode tool call + final text reply).
    {
        var db = try sqlite.Db.open(":memory:", .read_write_create);
        defer db.close();
        var message_log: MessageLog = .{ .db = db };
        var clock_state: FakeClock = .{ .wall = 1_800_000_000_000, .monotonic = 1_000_000 };
        var fake_child = FakeChild.init(gpa);
        defer fake_child.deinit();

        var driver = BackendDriver.init(gpa, io, clock_state.clock(), .{
            .product = .@"claude-code",
            .cwd = "/tmp",
            .test_child_ops = fake_child.ops(),
        });
        defer driver.deinit();
        driver.set_log(message_log.log());
        try driver.open();
        try driver.feed_line(
            "{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"cc-per-call\"," ++
                "\"model\":\"claude-sonnet-5-5\",\"tools\":[\"mcp__ymir__codemode\"]," ++
                "\"mcp_servers\":[{\"name\":\"ymir\",\"status\":\"connected\"}]}",
        );

        try driver.agent().prompt(.{ .text = "check file" });
        Helper.advance(&clock_state, 10);
        // Call 1: status requesting -> message_start (ttft_ms=120) -> thinking -> tool_use
        // -> message_delta (final per-call usage incl thinking_tokens) -> message_stop.
        try driver.feed_line(
            "{\"type\":\"system\",\"subtype\":\"status\",\"status\":\"requesting\"," ++
                "\"session_id\":\"cc-per-call\"}",
        );
        Helper.advance(&clock_state, 120);
        try driver.feed_line(
            "{\"type\":\"stream_event\",\"ttft_ms\":120,\"event\":{\"type\":\"message_start\"," ++
                "\"message\":{\"model\":\"claude-sonnet-5-5\",\"role\":\"assistant\"," ++
                "\"content\":[],\"usage\":{\"input_tokens\":10,\"output_tokens\":20," ++
                "\"cache_read_input_tokens\":400,\"cache_creation_input_tokens\":25}}}}",
        );
        try driver.feed_line(
            "{\"type\":\"stream_event\",\"event\":{\"type\":\"content_block_delta\"," ++
                "\"index\":0,\"delta\":{\"type\":\"thinking_delta\"," ++
                "\"thinking\":\"let me inspect\"}}}",
        );
        Helper.advance(&clock_state, 100);
        try driver.feed_line(
            "{\"type\":\"assistant\",\"message\":{\"model\":\"claude-sonnet-5-5\"," ++
                "\"role\":\"assistant\",\"content\":[{\"type\":\"tool_use\",\"id\":\"toolu_1\"," ++
                "\"name\":\"mcp__ymir__codemode\",\"input\":{\"code\":" ++
                "\"return read{path='a.zig'}\"}}],\"usage\":{\"input_tokens\":10," ++
                "\"output_tokens\":20,\"cache_read_input_tokens\":400," ++
                "\"cache_creation_input_tokens\":25}}}",
        );
        Helper.advance(&clock_state, 80);
        try driver.feed_line(
            "{\"type\":\"stream_event\",\"event\":{\"type\":\"message_delta\"," ++
                "\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"input_tokens\":10," ++
                "\"output_tokens\":55,\"cache_read_input_tokens\":400," ++
                "\"cache_creation_input_tokens\":25," ++
                "\"output_tokens_details\":{\"thinking_tokens\":18}}}}",
        );
        try driver.feed_line("{\"type\":\"stream_event\",\"event\":{\"type\":\"message_stop\"}}");
        Helper.drain(&driver);

        // Tool execution takes 150 ms.
        Helper.advance(&clock_state, 150);
        try driver.feed_line(
            "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":[{" ++
                "\"type\":\"tool_result\",\"tool_use_id\":\"toolu_1\"," ++
                "\"content\":[{\"type\":\"text\",\"text\":\"file contents\"}]}]}}",
        );
        Helper.drain(&driver);

        // Call 2: omits cache_creation_input_tokens and thinking_tokens -> must store null.
        Helper.advance(&clock_state, 20);
        try driver.feed_line(
            "{\"type\":\"system\",\"subtype\":\"status\",\"status\":\"requesting\"," ++
                "\"session_id\":\"cc-per-call\"}",
        );
        Helper.advance(&clock_state, 70);
        try driver.feed_line(
            "{\"type\":\"stream_event\",\"event\":{\"type\":\"message_start\"," ++
                "\"message\":{\"model\":\"claude-sonnet-5-5\",\"role\":\"assistant\"," ++
                "\"content\":[],\"usage\":{\"input_tokens\":12,\"output_tokens\":4," ++
                "\"cache_read_input_tokens\":460}}}}",
        );
        try driver.feed_line(
            "{\"type\":\"stream_event\",\"event\":{\"type\":\"content_block_delta\"," ++
                "\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"all good\"}}}",
        );
        Helper.advance(&clock_state, 50);
        try driver.feed_line(
            "{\"type\":\"assistant\",\"message\":{\"model\":\"claude-sonnet-5-5\"," ++
                "\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"all good\"}]," ++
                "\"usage\":{\"input_tokens\":12,\"output_tokens\":8," ++
                "\"cache_read_input_tokens\":460}}}",
        );
        try driver.feed_line(
            "{\"type\":\"stream_event\",\"event\":{\"type\":\"message_delta\"," ++
                "\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"input_tokens\":12," ++
                "\"output_tokens\":8,\"cache_read_input_tokens\":460}}}",
        );
        try driver.feed_line("{\"type\":\"stream_event\",\"event\":{\"type\":\"message_stop\"}}");
        try driver.feed_line(
            "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false," ++
                "\"stop_reason\":\"end_turn\",\"usage\":{\"input_tokens\":22," ++
                "\"output_tokens\":63,\"cache_read_input_tokens\":860," ++
                "\"cache_creation_input_tokens\":25}}",
        );
        Helper.drain(&driver);

        var rows = try db.prepare("SELECT at, data FROM agent_message ORDER BY n");
        defer rows.finalize();

        // Row 1: user prompt.
        try testing.expect(try rows.step());
        {
            const p = try std.json.parseFromSlice(ParsedRow, gpa, rows.column_text(1), .{
                .ignore_unknown_fields = true,
            });
            defer p.deinit();
            try testing.expectEqualStrings("user", p.value.role);
        }

        // Row 2: Call 1 assistant (thinking + codemode toolCall + per-call usage + timing).
        try testing.expect(try rows.step());
        var call1_end_ms: i64 = 0;
        {
            const p = try std.json.parseFromSlice(ParsedRow, gpa, rows.column_text(1), .{
                .ignore_unknown_fields = true,
            });
            defer p.deinit();
            try testing.expectEqualStrings("assistant", p.value.role);
            const expected_model = "claude-code/claude-sonnet-5-5";
            try testing.expectEqualStrings(expected_model, p.value.model orelse "");
            try testing.expectEqualStrings("toolUse", p.value.stopReason orelse "");
            try testing.expectEqual(@as(usize, 2), p.value.content.len);
            try testing.expectEqualStrings("thinking", p.value.content[0].type);
            try testing.expectEqualStrings("let me inspect", p.value.content[0].thinking orelse "");
            try testing.expectEqualStrings("toolCall", p.value.content[1].type);
            try testing.expectEqualStrings("toolu_1", p.value.content[1].id orelse "");
            try testing.expectEqualStrings("codemode", p.value.content[1].name orelse "");
            try testing.expectEqualStrings(
                "return read{path='a.zig'}",
                p.value.content[1].arguments.?.code orelse "",
            );
            const u = p.value.usage orelse return error.MissingCallUsage;
            try testing.expectEqual(@as(?i64, 10), u.input);
            try testing.expectEqual(@as(?i64, 55), u.output);
            try testing.expectEqual(@as(?i64, 400), u.cacheRead);
            try testing.expectEqual(@as(?i64, 25), u.cacheWrite);
            try testing.expectEqual(@as(?i64, 18), u.thinking);
            const start = p.value.request_start_ms orelse return error.MissingRequestStart;
            const first = p.value.first_token_ms orelse return error.MissingFirstToken;
            const end = p.value.request_end_ms orelse return error.MissingRequestEnd;
            try testing.expectEqual(@as(i64, 1_800_000_000_010), start);
            try testing.expectEqual(@as(i64, 1_800_000_000_130), first);
            try testing.expectEqual(@as(i64, 1_800_000_000_310), end);
            call1_end_ms = end;
        }

        // Row 3: toolResult row with tool completion timestamp.
        try testing.expect(try rows.step());
        {
            const at = rows.column_int(0);
            try testing.expectEqual(call1_end_ms + 150, at);
            const p = try std.json.parseFromSlice(ParsedRow, gpa, rows.column_text(1), .{
                .ignore_unknown_fields = true,
            });
            defer p.deinit();
            try testing.expectEqualStrings("toolResult", p.value.role);
            try testing.expectEqualStrings("toolu_1", p.value.toolCallId orelse "");
            try testing.expectEqualStrings("codemode", p.value.toolName orelse "");
            try testing.expectEqual(@as(?bool, false), p.value.isError);
            try testing.expectEqual(@as(usize, 1), p.value.content.len);
            try testing.expectEqualStrings("file contents", p.value.content[0].text orelse "");
        }

        // Row 4: Call 2 assistant (unreported cacheWrite and thinking must be null, not 0).
        try testing.expect(try rows.step());
        {
            const raw = rows.column_text(1);
            const p = try std.json.parseFromSlice(ParsedRow, gpa, raw, .{
                .ignore_unknown_fields = true,
            });
            defer p.deinit();
            try testing.expectEqualStrings("assistant", p.value.role);
            const expected_model = "claude-code/claude-sonnet-5-5";
            try testing.expectEqualStrings(expected_model, p.value.model orelse "");
            try testing.expectEqualStrings("stop", p.value.stopReason orelse "");
            try testing.expectEqual(@as(usize, 1), p.value.content.len);
            try testing.expectEqualStrings("all good", p.value.content[0].text orelse "");
            const u = p.value.usage orelse return error.MissingCallUsage;
            try testing.expectEqual(@as(?i64, 12), u.input);
            try testing.expectEqual(@as(?i64, 8), u.output);
            try testing.expectEqual(@as(?i64, 460), u.cacheRead);
            try testing.expect(u.cacheWrite == null);
            try testing.expect(u.thinking == null);
            const start = p.value.request_start_ms orelse return error.MissingRequestStart;
            const first = p.value.first_token_ms orelse return error.MissingFirstToken;
            const end = p.value.request_end_ms orelse return error.MissingRequestEnd;
            try testing.expect(start <= first and first <= end);
            try testing.expectEqual(@as(i64, 70), first - start);
            try testing.expectEqual(@as(i64, 120), end - start);
        }
        try testing.expect(!try rows.step());

        // provider_request has 2 rows for the 2 model calls.
        var reqs = try db.prepare(
            "SELECT kind, request_start_ms, request_end_ms, first_token_ms " ++
                "FROM provider_request ORDER BY n",
        );
        defer reqs.finalize();
        try testing.expect(try reqs.step());
        try testing.expectEqualStrings("answer", reqs.column_text(0));
        try testing.expectEqual(@as(i64, 1_800_000_000_010), reqs.column_int(1));
        try testing.expectEqual(@as(i64, 1_800_000_000_310), reqs.column_int(2));
        try testing.expectEqual(@as(i64, 1_800_000_000_130), reqs.column_int(3));
        try testing.expect(try reqs.step());
        try testing.expectEqualStrings("answer", reqs.column_text(0));
        try testing.expect(!try reqs.step());

        // Saved usage restoration sums both calls and tolerates null fields.
        const saved = try MessageLog.restore_usage(gpa, db);
        try testing.expectEqual(@as(i64, 22), saved.input);
        try testing.expectEqual(@as(i64, 63), saved.output);
        try testing.expectEqual(@as(i64, 860), saved.cache_read);
        try testing.expectEqual(@as(i64, 25), saved.cache_write);
        try testing.expectEqual(@as(i64, 2), saved.cost.known);
        try testing.expectEqual(@as(i64, 0), saved.cost.unknown);
    }

    // Part B: antigravity two-call turn (pre-tool call has null usage; final call has turn usage).
    {
        var db = try sqlite.Db.open(":memory:", .read_write_create);
        defer db.close();
        var message_log: MessageLog = .{ .db = db };
        var clock_state: FakeClock = .{ .wall = 1_800_000_100_000, .monotonic = 5_000_000 };
        var fake_child = FakeChild.init(gpa);
        defer fake_child.deinit();

        var driver = BackendDriver.init(gpa, io, clock_state.clock(), .{
            .product = .antigravity,
            .cwd = "/tmp",
            .test_child_ops = fake_child.ops(),
        });
        defer driver.deinit();
        driver.set_log(message_log.log());
        try driver.open();
        try driver.feed_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1}}");
        try driver.feed_line(
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"sessionId\":\"agy-per-call\"," ++
                "\"configOptions\":[{\"id\":\"model\",\"currentValue\":\"gemini-4-neon\"}]}}",
        );

        const head = "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{" ++
            "\"sessionId\":\"agy-per-call\",\"update\":{";
        try driver.agent().prompt(.{ .text = "check agy" });
        Helper.advance(&clock_state, 50);
        try driver.feed_line(
            head ++ "\"sessionUpdate\":\"agent_thought_chunk\"," ++
                "\"content\":{\"type\":\"text\",\"text\":\"plan\"}}}}",
        );
        Helper.advance(&clock_state, 100);
        try driver.feed_line(
            head ++ "\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"call_agy_1\"," ++
                "\"name\":\"mcp_ymir_codemode\",\"args\":{\"code\":\"return 42\"}," ++
                "\"status\":\"in_progress\"}}}",
        );
        Helper.drain(&driver);

        // Tool runs for 100 ms.
        Helper.advance(&clock_state, 100);
        try driver.feed_line(
            head ++ "\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"call_agy_1\"," ++
                "\"status\":\"completed\",\"rawOutput\":\"42\"}}}",
        );
        Helper.drain(&driver);

        // Call 2 streams text and finishes with turn usage (omitting cachedWriteTokens -> null).
        Helper.advance(&clock_state, 70);
        try driver.feed_line(
            head ++ "\"sessionUpdate\":\"agent_message_chunk\"," ++
                "\"content\":{\"type\":\"text\",\"text\":\"answer 42\"}}}}",
        );
        Helper.advance(&clock_state, 80);
        try driver.feed_line(
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"stopReason\":\"end_turn\"," ++
                "\"usage\":{\"inputTokens\":800,\"outputTokens\":30," ++
                "\"cachedReadTokens\":500,\"thoughtTokens\":12}}}",
        );
        Helper.drain(&driver);

        var rows = try db.prepare("SELECT at, data FROM agent_message ORDER BY n");
        defer rows.finalize();

        // Row 1: user.
        try testing.expect(try rows.step());
        // Row 2: Call 1 assistant (ACP has no per-call usage -> all usage fields null).
        try testing.expect(try rows.step());
        {
            const p = try std.json.parseFromSlice(ParsedRow, gpa, rows.column_text(1), .{
                .ignore_unknown_fields = true,
            });
            defer p.deinit();
            try testing.expectEqualStrings("assistant", p.value.role);
            try testing.expectEqualStrings("antigravity/gemini-4-neon", p.value.model orelse "");
            try testing.expectEqualStrings("toolUse", p.value.stopReason orelse "");
            try testing.expectEqual(@as(usize, 2), p.value.content.len);
            try testing.expectEqualStrings("thinking", p.value.content[0].type);
            try testing.expectEqualStrings("plan", p.value.content[0].thinking orelse "");
            try testing.expectEqualStrings("toolCall", p.value.content[1].type);
            try testing.expectEqualStrings("call_agy_1", p.value.content[1].id orelse "");
            try testing.expectEqualStrings("codemode", p.value.content[1].name orelse "");
            try testing.expectEqualStrings(
                "return 42",
                p.value.content[1].arguments.?.code orelse "",
            );
            const u = p.value.usage orelse return error.MissingCallUsage;
            try testing.expect(u.input == null);
            try testing.expect(u.output == null);
            try testing.expect(u.cacheRead == null);
            try testing.expect(u.cacheWrite == null);
            try testing.expect(u.thinking == null);
            try testing.expectEqual(@as(?i64, 1_800_000_100_000), p.value.request_start_ms);
            try testing.expectEqual(@as(?i64, 1_800_000_100_050), p.value.first_token_ms);
            try testing.expectEqual(@as(?i64, 1_800_000_100_150), p.value.request_end_ms);
        }

        // Row 3: toolResult.
        try testing.expect(try rows.step());
        {
            try testing.expectEqual(@as(i64, 1_800_000_100_250), rows.column_int(0));
            const p = try std.json.parseFromSlice(ParsedRow, gpa, rows.column_text(1), .{
                .ignore_unknown_fields = true,
            });
            defer p.deinit();
            try testing.expectEqualStrings("toolResult", p.value.role);
            try testing.expectEqualStrings("call_agy_1", p.value.toolCallId orelse "");
            try testing.expectEqualStrings("codemode", p.value.toolName orelse "");
            try testing.expectEqualStrings("42", p.value.content[0].text orelse "");
        }

        // Row 4: Call 2 assistant with turn usage (cacheWrite omitted -> null).
        try testing.expect(try rows.step());
        {
            const p = try std.json.parseFromSlice(ParsedRow, gpa, rows.column_text(1), .{
                .ignore_unknown_fields = true,
            });
            defer p.deinit();
            try testing.expectEqualStrings("assistant", p.value.role);
            try testing.expectEqualStrings("antigravity/gemini-4-neon", p.value.model orelse "");
            try testing.expectEqualStrings("stop", p.value.stopReason orelse "");
            try testing.expectEqualStrings("answer 42", p.value.content[0].text orelse "");
            const u = p.value.usage orelse return error.MissingCallUsage;
            try testing.expectEqual(@as(?i64, 800), u.input);
            try testing.expectEqual(@as(?i64, 30), u.output);
            try testing.expectEqual(@as(?i64, 500), u.cacheRead);
            try testing.expect(u.cacheWrite == null);
            try testing.expectEqual(@as(?i64, 12), u.thinking);
            try testing.expectEqual(@as(?i64, 1_800_000_100_250), p.value.request_start_ms);
            try testing.expectEqual(@as(?i64, 1_800_000_100_320), p.value.first_token_ms);
            try testing.expectEqual(@as(?i64, 1_800_000_100_400), p.value.request_end_ms);
        }
        try testing.expect(!try rows.step());

        const saved = try MessageLog.restore_usage(gpa, db);
        try testing.expectEqual(@as(i64, 800), saved.input);
        try testing.expectEqual(@as(i64, 30), saved.output);
        try testing.expectEqual(@as(i64, 500), saved.cache_read);
        try testing.expectEqual(@as(i64, 0), saved.cache_write);
        try testing.expectEqual(@as(i64, 2), saved.cost.known);
        try testing.expectEqual(@as(i64, 0), saved.cost.unknown);
    }
}

test "backend driver: the sign-in link is a notice and the turn waits; a timeout fails with the hint" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fake_clock: FakeClock = .{ .monotonic = 1_000, .wall = 1_800_000_000_000 };

    var fake_child = FakeChild.init(gpa);
    defer fake_child.deinit();

    var driver = BackendDriver.init(gpa, io, fake_clock.clock(), .{
        .product = .antigravity,
        .cwd = "/tmp",
        .test_child_ops = fake_child.ops(),
    });
    defer driver.deinit();

    try driver.open();
    try driver.agent().prompt(.{ .text = "hello" });

    // Initialize advertises oauth-personal, then session/new fails with -32000.
    try driver.feed_line(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1," ++
            "\"authMethods\":[{\"id\":\"oauth-personal\"," ++
            "\"name\":\"Log in with Google\"}]}}",
    );
    try driver.feed_line(
        "{\"jsonrpc\":\"2.0\",\"id\":2," ++
            "\"error\":{\"code\":-32000,\"message\":\"Authentication required\"}}",
    );

    // Child must have received authenticate, not failed yet.
    try testing.expectEqual(@as(usize, 3), fake_child.written.items.len);
    try testing.expect(
        std.mem.indexOf(u8, fake_child.written.items[2], "\"method\":\"authenticate\"") != null,
    );

    // Stderr sign-in URL becomes a notice while the turn keeps waiting.
    const url = "https://accounts.google.com/o/oauth2/auth?x=1";
    try driver.feed_stderr_line(
        "info: Open the following link to authenticate the ACP server: " ++ url ++ "\n",
    );

    const first = driver.agent().next() orelse return error.ExpectedNote;
    switch (first) {
        .note => |note| {
            try testing.expectEqualStrings(
                "Antigravity: sign in with Google in the browser: " ++ url,
                note.text,
            );
        },
        else => return error.ExpectedNote,
    }

    // Turn stays pending up to just before the 5-minute limit.
    const wait_ms = backend.wire_acp.AUTH_WAIT_MS;
    try testing.expectEqual(@as(u64, 5 * 60_000), wait_ms);
    try testing.expectEqual(agent_module.Output.pending, driver.agent().next().?);
    fake_clock.advance_ns((wait_ms - 1) * std.time.ns_per_ms);
    try testing.expectEqual(agent_module.Output.pending, driver.agent().next().?);

    // At the 5-minute limit, the turn fails with the exact design hint and stops the child.
    fake_clock.advance_ns(1 * std.time.ns_per_ms);
    const timed_out = driver.agent().next() orelse return error.ExpectedFailure;
    switch (timed_out) {
        .failure => |f| {
            try testing.expectEqualStrings(
                "Antigravity: the sign-in was not finished in the browser; " ++
                    "run `agy` once and sign in with Google",
                f.text,
            );
        },
        else => return error.ExpectedFailure,
    }
    try testing.expect(fake_child.stop_count >= 1);
    try testing.expect(driver.agent().next() == null);
}

test "backend driver: sign-in completes after notice and no-link refusal keeps hint" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fake_clock: FakeClock = .{ .monotonic = 1_000, .wall = 1_800_000_000_000 };

    // Part 1: sign-in finishes in browser before deadline; turn completes without timeout.
    {
        var fake_child = FakeChild.init(gpa);
        defer fake_child.deinit();

        var driver = BackendDriver.init(gpa, io, fake_clock.clock(), .{
            .product = .antigravity,
            .cwd = "/tmp",
            .test_child_ops = fake_child.ops(),
        });
        defer driver.deinit();

        try driver.open();
        try driver.agent().prompt(.{ .text = "hello" });

        try driver.feed_line(
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1," ++
                "\"authMethods\":[{\"id\":\"oauth-personal\"}]}}",
        );
        try driver.feed_line(
            "{\"jsonrpc\":\"2.0\",\"id\":2," ++
                "\"error\":{\"code\":-32000,\"message\":\"Authentication required\"}}",
        );
        const url = "https://accounts.google.com/o/oauth2/auth?ok=1";
        try driver.feed_stderr_line(
            "Open the following link to authenticate the ACP server: " ++ url ++ "\n",
        );

        const note_ev = driver.agent().next() orelse return error.ExpectedNote;
        switch (note_ev) {
            .note => |n| try testing.expectEqualStrings(
                "Antigravity: sign in with Google in the browser: " ++ url,
                n.text,
            ),
            else => return error.ExpectedNote,
        }
        try testing.expectEqual(agent_module.Output.pending, driver.agent().next().?);

        // User completes browser sign-in: authenticate (id 3) succeeds -> session/new (id 4).
        try driver.feed_line("{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{}}");
        try testing.expectEqual(@as(usize, 4), fake_child.written.items.len);
        try testing.expect(
            std.mem.indexOf(u8, fake_child.written.items[3], "\"method\":\"session/new\"") != null,
        );

        try driver.feed_line(
            "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"sessionId\":\"sess-ok\"," ++
                "\"configOptions\":[{\"id\":\"model\",\"currentValue\":\"gemini-4-neon\"," ++
                "\"options\":[{\"value\":\"gemini-4-neon\",\"name\":\"Neon\"}]}]}}",
        );
        // Held prompt was sent as id 5.
        try testing.expectEqual(@as(usize, 5), fake_child.written.items.len);
        try testing.expect(
            std.mem.indexOf(u8, fake_child.written.items[4], "\"method\":\"session/prompt\"") !=
                null,
        );

        // Advancing past AUTH_WAIT_MS after ready must not fail the turn.
        fake_clock.advance_ns((backend.wire_acp.AUTH_WAIT_MS + 1_000) * std.time.ns_per_ms);
        try driver.feed_line(
            "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{" ++
                "\"sessionId\":\"sess-ok\",\"update\":{" ++
                "\"sessionUpdate\":\"agent_message_chunk\"," ++
                "\"content\":{\"type\":\"text\",\"text\":\"signed in\"}}}}",
        );
        try driver.feed_line(
            "{\"jsonrpc\":\"2.0\",\"id\":5,\"result\":{\"stopReason\":\"end_turn\"}}",
        );

        var saw_text = false;
        var saw_done = false;
        while (driver.agent().next()) |ev| {
            switch (ev) {
                .delta => |d| if (std.mem.eql(u8, d, "signed in")) {
                    saw_text = true;
                },
                .done => saw_done = true,
                .failure => return error.UnexpectedFailure,
                .pending => break,
                else => {},
            }
        }
        try testing.expect(saw_text);
        try testing.expect(saw_done);
        try testing.expect(driver.agent().next() == null);
    }

    // Part 2: no authMethods -> immediate no-link failure keeps the exact existing text.
    {
        var fake_child = FakeChild.init(gpa);
        defer fake_child.deinit();

        var driver = BackendDriver.init(gpa, io, fake_clock.clock(), .{
            .product = .antigravity,
            .cwd = "/tmp",
            .test_child_ops = fake_child.ops(),
        });
        defer driver.deinit();

        try driver.open();
        try driver.agent().prompt(.{ .text = "hello" });
        try driver.feed_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1}}");
        try driver.feed_line(
            "{\"jsonrpc\":\"2.0\",\"id\":2," ++
                "\"error\":{\"code\":-32000,\"message\":\"Authentication required\"}}",
        );

        const fail_ev = driver.agent().next() orelse return error.ExpectedFailure;
        switch (fail_ev) {
            .failure => |f| try testing.expectEqualStrings(
                "Antigravity: run `agy` once and sign in with Google",
                f.text,
            ),
            else => return error.ExpectedFailure,
        }
        try testing.expect(driver.agent().next() == null);
    }

    // Part 3: authenticate refusal after notice fails with the unchanged hint text.
    {
        var fake_child = FakeChild.init(gpa);
        defer fake_child.deinit();

        var driver = BackendDriver.init(gpa, io, fake_clock.clock(), .{
            .product = .antigravity,
            .cwd = "/tmp",
            .test_child_ops = fake_child.ops(),
        });
        defer driver.deinit();

        try driver.open();
        try driver.agent().prompt(.{ .text = "hello" });
        try driver.feed_line(
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1," ++
                "\"authMethods\":[{\"id\":\"oauth-personal\"}]}}",
        );
        try driver.feed_line(
            "{\"jsonrpc\":\"2.0\",\"id\":2," ++
                "\"error\":{\"code\":-32000,\"message\":\"Authentication required\"}}",
        );
        try driver.feed_line(
            "{\"jsonrpc\":\"2.0\",\"id\":3," ++
                "\"error\":{\"code\":-32603,\"message\":\"cancelled\"}}",
        );

        const fail_ev = driver.agent().next() orelse return error.ExpectedFailure;
        switch (fail_ev) {
            .failure => |f| try testing.expectEqualStrings(
                "Antigravity: run `agy` once and sign in with Google",
                f.text,
            ),
            else => return error.ExpectedFailure,
        }
        try testing.expect(driver.agent().next() == null);
    }
}

test "backend_integration: codex route, discovery, config deny, usage and resume" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Routing: codex/<model> routes to .codex; OpenAI API provider stays .native.
    try testing.expectEqual(
        BackendDriver.RouteDecision{ .backend = .codex },
        BackendDriver.resolve_route("codex/gpt-6-luna"),
    );
    try testing.expectEqual(
        BackendDriver.RouteDecision.native,
        BackendDriver.resolve_route("openai/gpt-6-luna"),
    );

    // 2. Discovery gating with a fake codex binary (no real CLI in tests).
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try write_fake_exe(io, tmp.dir, "fake-codex", "codex-cli 0.174.0");
    const codex_exe = try tmp.dir.realPathFileAlloc(io, "fake-codex", arena);

    var fake_clock: FakeClock = .{};
    var cache = descriptor.DiscoveryCache.init(gpa);
    defer cache.deinit();
    var env_map: std.process.Environ.Map = .init(arena);

    const discovered = try BackendDriver.discovered_models(
        arena,
        io,
        fake_clock.clock(),
        &cache,
        &env_map,
        .{ .codex = .{ .path = codex_exe } },
    );
    var saw_codex_model = false;
    for (discovered) |m| {
        if (std.mem.eql(u8, m.provider, "codex") and std.mem.eql(u8, m.id, "gpt-6-luna")) {
            saw_codex_model = true;
        }
    }
    try testing.expect(saw_codex_model);

    // 3. Drive full Codex app-server handshake, config echo, approval denial, usage, and resume.
    var fake_child = FakeChild.init(gpa);
    defer fake_child.deinit();

    var driver = BackendDriver.init(gpa, io, fake_clock.clock(), .{
        .product = .codex,
        .cwd = "/workspace",
        .default_model = "codex/gpt-6-luna",
        .thinking_level = "high",
        .test_child_ops = fake_child.ops(),
    });
    defer driver.deinit();

    try driver.open();
    try driver.agent().prompt(.{ .text = "echo config" });

    // Initialize sent first.
    try testing.expectEqual(@as(usize, 1), fake_child.written.items.len);
    try testing.expect(
        std.mem.find(u8, fake_child.written.items[0], "\"method\":\"initialize\"") != null,
    );

    // Fake CLI replies to initialize -> driver sends initialized + thread/start BEFORE first turn.
    try driver.feed_line(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"userAgent\":\"fake-codex/0.174.0\"}}",
    );
    try testing.expectEqual(@as(usize, 3), fake_child.written.items.len);
    const thread_start_line = fake_child.written.items[2];
    try testing.expect(std.mem.find(u8, thread_start_line, "\"method\":\"thread/start\"") != null);
    const has_agents_off = std.mem.find(
        u8,
        thread_start_line,
        "\"agents\":{\"enabled\":false}",
    ) != null;
    const has_multi_off = std.mem.find(
        u8,
        thread_start_line,
        "\"multi_agent\":false",
    ) != null;
    try testing.expect(has_agents_off);
    try testing.expect(has_multi_off);

    // Fake CLI finishes thread/start -> driver verifies mcpServerStatus/list before turn/start.
    try driver.feed_line(
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":" ++
            "{\"thread\":{\"id\":\"thr-fake-1\"},\"model\":\"gpt-6-luna\"}}",
    );
    try testing.expectEqual(@as(usize, 4), fake_child.written.items.len);
    const mcp_list_line = fake_child.written.items[3];
    try testing.expect(
        std.mem.find(u8, mcp_list_line, "\"method\":\"mcpServerStatus/list\"") != null,
    );

    // Fake CLI reports only ymir -> driver sends turn/start.
    try driver.feed_line(
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"data\":[" ++
            "{\"name\":\"ymir\",\"authStatus\":\"unsupported\",\"tools\":{}," ++
            "\"resources\":[],\"resourceTemplates\":[]}]}}",
    );
    try testing.expectEqual(@as(usize, 5), fake_child.written.items.len);
    try testing.expect(
        std.mem.find(u8, fake_child.written.items[4], "\"method\":\"turn/start\"") != null,
    );

    // Fake CLI accepts turn/start, sends native approval request, echoes config, usage, and done.
    try driver.feed_line(
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":" ++
            "{\"turn\":{\"id\":\"turn-1\",\"status\":\"inProgress\",\"items\":[]}}}",
    );
    try driver.feed_line(
        "{\"jsonrpc\":\"2.0\",\"id\":99,\"method\":" ++
            "\"item/commandExecution/requestApproval\",\"params\":{\"command\":\"pwd\"}}",
    );
    try testing.expectEqual(@as(usize, 6), fake_child.written.items.len);
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":99,\"result\":{\"decision\":\"decline\"}}",
        fake_child.written.items[5],
    );

    // Fake CLI echoes the config it received before the first turn.
    const echo_delta = if (has_agents_off and has_multi_off)
        "config:agents.enabled=false,multi_agent=false"
    else
        "config:missing";
    const delta_line = try std.fmt.allocPrint(
        arena,
        "{{\"method\":\"item/agentMessage/delta\",\"params\":{{\"threadId\":\"thr-fake-1\"," ++
            "\"turnId\":\"turn-1\",\"itemId\":\"m1\",\"delta\":\"{s}\"}}}}",
        .{echo_delta},
    );
    try driver.feed_line(delta_line);

    // Send duplicate thread/tokenUsage/updated notifications: must not double-count.
    const usage_line =
        "{\"method\":\"thread/tokenUsage/updated\",\"params\":" ++
        "{\"threadId\":\"thr-fake-1\",\"turnId\":\"turn-1\",\"tokenUsage\":{" ++
        "\"total\":{\"inputTokens\":120,\"cachedInputTokens\":20," ++
        "\"cacheWriteInputTokens\":0,\"outputTokens\":50," ++
        "\"reasoningOutputTokens\":10,\"totalTokens\":170}," ++
        "\"last\":{\"inputTokens\":120,\"cachedInputTokens\":20," ++
        "\"cacheWriteInputTokens\":0,\"outputTokens\":50," ++
        "\"reasoningOutputTokens\":10,\"totalTokens\":170}," ++
        "\"modelContextWindow\":272000}}}";
    try driver.feed_line(usage_line);
    try driver.feed_line(usage_line);

    try driver.feed_line(
        "{\"method\":\"turn/completed\",\"params\":{\"threadId\":\"thr-fake-1\"," ++
            "\"turn\":{\"id\":\"turn-1\",\"status\":\"completed\",\"items\":[]}}}",
    );

    var saw_echo = false;
    var saw_done = false;
    var saw_approval = false;
    while (driver.agent().next()) |ev| {
        switch (ev) {
            .delta => |d| {
                if (std.mem.find(u8, d, "agents.enabled=false") != null) saw_echo = true;
            },
            .done => saw_done = true,
            .approval => saw_approval = true,
            else => {},
        }
    }
    try testing.expect(saw_echo);
    try testing.expect(saw_done);
    try testing.expect(!saw_approval);

    const stats = driver.agent().stats();
    try testing.expectEqual(@as(i64, 100), stats.input);
    try testing.expectEqual(@as(i64, 20), stats.cache_read);
    try testing.expectEqual(@as(i64, 40), stats.output);
    try testing.expectEqual(@as(i64, 272_000), stats.context_window);

    // 4. Simulated crash + next prompt re-initializes the new child and resumes stored threadId.
    try driver.feed_exit(.{ .code = 1 });
    try driver.agent().prompt(.{ .text = "after restart" });
    try testing.expectEqual(@as(usize, 7), fake_child.written.items.len);
    try testing.expect(
        std.mem.find(u8, fake_child.written.items[6], "\"method\":\"initialize\"") != null,
    );
    try driver.feed_line(
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"result\":{\"userAgent\":\"fake-codex/0.174.0\"}}",
    );
    // Find the thread/resume request carrying thr-fake-1 and all tool/reviewer restrictions.
    var saw_resume = false;
    for (fake_child.written.items) |line| {
        if (std.mem.find(u8, line, "\"method\":\"thread/resume\"") != null and
            std.mem.find(u8, line, "\"threadId\":\"thr-fake-1\"") != null and
            std.mem.find(u8, line, "\"agents\":{\"enabled\":false}") != null and
            std.mem.find(u8, line, "\"view_image\":false") != null and
            std.mem.find(u8, line, "\"plugins\":false") != null and
            std.mem.find(u8, line, "\"approvalsReviewer\":\"user\"") != null)
        {
            saw_resume = true;
        }
    }
    try testing.expect(saw_resume);
}

test "backend_integration: codex refuses session and kills child on extra MCP server" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fake_clock: FakeClock = .{};
    var fake_child = FakeChild.init(gpa);
    defer fake_child.deinit();

    var driver = BackendDriver.init(gpa, io, fake_clock.clock(), .{
        .product = .codex,
        .cwd = "/workspace",
        .default_model = "codex/gpt-6-luna",
        .test_child_ops = fake_child.ops(),
    });
    defer driver.deinit();

    try driver.open();
    try driver.feed_line(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"userAgent\":\"fake-codex/0.174.0\"}}",
    );
    try driver.feed_line(
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":" ++
            "{\"thread\":{\"id\":\"thr-1\"},\"model\":\"gpt-6-luna\"}}",
    );
    try testing.expectEqual(@as(usize, 4), fake_child.written.items.len);
    const mcp_list_line = fake_child.written.items[3];
    try testing.expect(
        std.mem.find(u8, mcp_list_line, "\"method\":\"mcpServerStatus/list\"") != null,
    );

    // Extra MCP server "other" -> driver must refuse session and kill child.
    try driver.feed_line(
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"data\":[" ++
            "{\"name\":\"ymir\",\"authStatus\":\"unsupported\",\"tools\":{}," ++
            "\"resources\":[],\"resourceTemplates\":[]}," ++
            "{\"name\":\"other\",\"authStatus\":\"unsupported\",\"tools\":{}," ++
            "\"resources\":[],\"resourceTemplates\":[]}" ++
            "]}}",
    );
    try testing.expect(fake_child.stop_count >= 1);
    var saw_refusal = false;
    while (driver.agent().next()) |ev| {
        if (ev == .note and std.mem.find(u8, ev.note.text, "other") != null) {
            saw_refusal = true;
        }
    }
    try testing.expect(saw_refusal);
}

test "backend_integration: usage recorder and pricer record calls without double-counting" {
    const gpa = testing.allocator;
    const io = testing.io;

    const CapturedEvent = struct {
        ts_ms: i64,
        provider: []u8,
        model: []u8,
        kind: usage_ledger.RecordKind,
        tokens: prices.Tokens,
        reasoning_tokens: u64,
        reported_cost_usd: ?f64,
        dedupe_key: ?[]u8,
        mu_unlocked: bool,

        fn deinit(self: *@This(), alloc: Allocator) void {
            alloc.free(self.provider);
            alloc.free(self.model);
            if (self.dedupe_key) |k| alloc.free(k);
        }
    };

    const Capture = struct {
        gpa: Allocator,
        io: std.Io,
        driver: ?*BackendDriver = null,
        items: std.ArrayList(CapturedEvent) = .empty,

        fn deinit(self: *@This()) void {
            for (self.items.items) |*item| item.deinit(self.gpa);
            self.items.deinit(self.gpa);
        }

        fn recorder(self: *@This()) usage_ledger.UsageRecorder {
            return .{ .context = self, .record_fn = record_cb };
        }

        fn record_cb(context: *anyopaque, event: usage_ledger.CallEvent) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            var unlocked = true;
            if (self.driver) |drv| {
                unlocked = drv.mu.tryLock();
                if (unlocked) drv.mu.unlock(self.io);
            }
            const prov = self.gpa.dupe(u8, event.provider) catch unreachable;
            const mdl = self.gpa.dupe(u8, event.model) catch unreachable;
            const key = if (event.dedupe_key) |k| self.gpa.dupe(u8, k) catch unreachable else null;
            self.items.append(self.gpa, .{
                .ts_ms = event.ts_ms,
                .provider = prov,
                .model = mdl,
                .kind = event.kind,
                .tokens = event.tokens,
                .reasoning_tokens = event.reasoning_tokens,
                .reported_cost_usd = event.reported_cost_usd,
                .dedupe_key = key,
                .mu_unlocked = unlocked,
            }) catch unreachable;
        }
    };

    var t = try ymir_db.TestHome.init();
    defer t.deinit();
    var db = try t.open_db();
    defer db.close();

    try prices.replace_fetched(db, gpa, prices.SOURCE_URL, &.{
        .{
            .provider = "anthropic",
            .model = "claude-sonnet-5-5",
            .kind = .fetched,
            .source_url = prices.SOURCE_URL,
            .fetched_at = 10,
            .snapshot = "{\"rates\":{\"input\":3,\"output\":15," ++
                "\"cache_read\":0.3,\"cache_write\":3.75}}",
        },
        .{
            .provider = "google",
            .model = "gemini-4-neon",
            .kind = .fetched,
            .source_url = prices.SOURCE_URL,
            .fetched_at = 10,
            .snapshot = "{\"rates\":{\"input\":2,\"output\":10,\"cache_read\":0.2}}",
        },
        .{
            .provider = "openai",
            .model = "gpt-5.4",
            .kind = .fetched,
            .source_url = prices.SOURCE_URL,
            .fetched_at = 10,
            .snapshot = "{\"rates\":{\"input\":2.5,\"output\":10,\"cache_read\":0.25}}",
        },
    }, null);
    var db_pricer: prices.DbPricer = .{ .db = db, .gpa = gpa };
    const pricer = db_pricer.pricer();

    const Drain = struct {
        fn all(d: *BackendDriver) void {
            var n: u32 = 0;
            while (n < 64) : (n += 1) {
                const ev = d.agent().next() orelse break;
                if (ev == .pending) break;
            }
        }
    };

    // Part A: claude-code streaming with both `.model_call_end` and `.stats_updated` (`assistant`
    // + `result`) records each call once outside `mu` with unique `dedupe_key` and an estimate.
    {
        var clock_state: FakeClock = .{ .wall = 1_800_000_000_000, .monotonic = 1_000 };
        var fake_child = FakeChild.init(gpa);
        defer fake_child.deinit();
        var capture: Capture = .{ .gpa = gpa, .io = io };
        defer capture.deinit();

        var driver = BackendDriver.init(gpa, io, clock_state.clock(), .{
            .product = .@"claude-code",
            .cwd = "/workspace",
            .session_id = "sess-cc",
            .default_model = "claude-code/claude-sonnet-5-5",
            .pricer = pricer,
            .usage_recorder = capture.recorder(),
            .usage_run_id = "yw_run_cc",
            .test_child_ops = fake_child.ops(),
        });
        defer driver.deinit();
        capture.driver = &driver;

        try driver.open();
        try driver.feed_line(
            "{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"cc-usage\"," ++
                "\"model\":\"claude-sonnet-5-5\",\"tools\":[\"mcp__ymir__codemode\"]," ++
                "\"mcp_servers\":[{\"name\":\"ymir\",\"status\":\"connected\"}]}",
        );
        try driver.agent().prompt(.{ .text = "check usage" });

        // Call 1: message_start -> assistant (partial stats) -> message_delta -> message_stop.
        try driver.feed_line(
            "{\"type\":\"stream_event\",\"event\":{\"type\":\"message_start\"," ++
                "\"message\":{\"model\":\"claude-code/claude-sonnet-5-5\"," ++
                "\"role\":\"assistant\",\"content\":[]," ++
                "\"usage\":{\"input_tokens\":1000,\"output_tokens\":200," ++
                "\"cache_read_input_tokens\":10000,\"cache_creation_input_tokens\":500}}}}",
        );
        try driver.feed_line(
            "{\"type\":\"assistant\",\"message\":{\"model\":\"claude-code/claude-sonnet-5-5\"," ++
                "\"role\":\"assistant\",\"content\":[{\"type\":\"tool_use\",\"id\":\"tu_1\"," ++
                "\"name\":\"mcp__ymir__codemode\",\"input\":{\"code\":\"return 1\"}}]," ++
                "\"usage\":{\"input_tokens\":1000,\"output_tokens\":200," ++
                "\"cache_read_input_tokens\":10000,\"cache_creation_input_tokens\":500}}}",
        );
        try driver.feed_line(
            "{\"type\":\"stream_event\",\"event\":{\"type\":\"message_delta\"," ++
                "\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"input_tokens\":1000," ++
                "\"output_tokens\":500,\"cache_read_input_tokens\":10000," ++
                "\"cache_creation_input_tokens\":500}}}",
        );
        try driver.feed_line("{\"type\":\"stream_event\",\"event\":{\"type\":\"message_stop\"}}");
        try driver.feed_line(
            "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":[{" ++
                "\"type\":\"tool_result\",\"tool_use_id\":\"tu_1\"," ++
                "\"content\":[{\"type\":\"text\",\"text\":\"1\"}]}]}}",
        );

        // Call 2 + aggregate result line (must NOT double-count either call!).
        try driver.feed_line(
            "{\"type\":\"stream_event\",\"event\":{\"type\":\"message_start\"," ++
                "\"message\":{\"model\":\"claude-sonnet-5-5\",\"role\":\"assistant\"," ++
                "\"content\":[],\"usage\":{\"input_tokens\":2000,\"output_tokens\":100}}}}",
        );
        try driver.feed_line(
            "{\"type\":\"assistant\",\"message\":{\"model\":\"claude-sonnet-5-5\"," ++
                "\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"done\"}]," ++
                "\"usage\":{\"input_tokens\":2000,\"output_tokens\":100}}}",
        );
        try driver.feed_line(
            "{\"type\":\"stream_event\",\"event\":{\"type\":\"message_delta\"," ++
                "\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"input_tokens\":2000," ++
                "\"output_tokens\":400}}}",
        );
        try driver.feed_line("{\"type\":\"stream_event\",\"event\":{\"type\":\"message_stop\"}}");
        try driver.feed_line(
            "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false," ++
                "\"stop_reason\":\"end_turn\",\"usage\":{\"input_tokens\":3000," ++
                "\"output_tokens\":900,\"cache_read_input_tokens\":10000," ++
                "\"cache_creation_input_tokens\":500}}",
        );
        Drain.all(&driver);

        try testing.expectEqual(@as(usize, 2), capture.items.items.len);
        const r0 = capture.items.items[0];
        const r1 = capture.items.items[1];
        try testing.expect(r0.mu_unlocked);
        try testing.expect(r1.mu_unlocked);
        try testing.expectEqualStrings("claude-code", r0.provider);
        try testing.expectEqualStrings("claude-sonnet-5-5", r0.model);
        try testing.expectEqual(usage_ledger.RecordKind.conversation, r0.kind);
        try testing.expectEqual(@as(u64, 1000), r0.tokens.input);
        try testing.expectEqual(@as(u64, 500), r0.tokens.output);
        try testing.expectEqual(@as(u64, 10000), r0.tokens.cache_read);
        try testing.expectEqual(@as(u64, 500), r0.tokens.cache_write);
        try testing.expectEqual(@as(?f64, null), r0.reported_cost_usd);

        try testing.expectEqualStrings("claude-code", r1.provider);
        try testing.expectEqualStrings("claude-sonnet-5-5", r1.model);
        try testing.expectEqual(@as(u64, 2000), r1.tokens.input);
        try testing.expectEqual(@as(u64, 400), r1.tokens.output);
        try testing.expect(r0.dedupe_key != null and r1.dedupe_key != null);
        try testing.expect(!std.mem.eql(u8, r0.dedupe_key.?, r1.dedupe_key.?));
        try testing.expect(std.mem.find(u8, r0.dedupe_key.?, "yw_run_cc") != null);

        // Call 1: (1000*3 + 500*15 + 10000*0.3 + 500*3.75) / 1e6 = 0.015375
        // Call 2: (2000*3 + 400*15) / 1e6 = 0.012
        const expected_usd = 0.015375 + 0.012;
        const st = driver.agent().stats();
        try testing.expectEqual(@as(f64, 0), st.cost);
        try testing.expectApproxEqAbs(expected_usd, st.estimated, 1e-12);
        try testing.expectApproxEqAbs(expected_usd, st.cost_estimate, 1e-12);
        try testing.expectEqual(@as(i64, 2), st.estimates);
        try testing.expectEqual(@as(i64, 2), st.cost_estimates);
        try testing.expectEqual(@as(i64, 0), st.reported);
        try testing.expectEqual(@as(i64, 0), st.unknown);
    }

    // Part B: antigravity ACP `.stats`-only token updates record & price once per delta,
    // strip the `"antigravity/"` prefix, skip context-only updates, and resolve via `DbPricer`.
    {
        var clock_state: FakeClock = .{ .wall = 1_800_000_100_000, .monotonic = 5_000 };
        var fake_child = FakeChild.init(gpa);
        defer fake_child.deinit();
        var capture: Capture = .{ .gpa = gpa, .io = io };
        defer capture.deinit();

        var driver = BackendDriver.init(gpa, io, clock_state.clock(), .{
            .product = .antigravity,
            .cwd = "/workspace",
            .session_id = "sess-agy",
            .default_model = "antigravity/gemini-4-neon",
            .pricer = pricer,
            .usage_recorder = capture.recorder(),
            .usage_run_id = "yw_run_agy",
            .test_child_ops = fake_child.ops(),
        });
        defer driver.deinit();
        capture.driver = &driver;

        try driver.open();
        try driver.feed_line(
            \\{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}
        );
        try driver.feed_line(
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"sessionId\":\"agy-u\"," ++
                "\"models\":{\"currentModelId\":\"antigravity/gemini-4-neon\"}}}",
        );
        const head = "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{" ++
            "\"sessionId\":\"agy-u\",\"update\":{";

        // Acknowledge the `session/set_model` sent because `currentModelId` differed from bare.
        try driver.feed_line("{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{}}");

        // Turn 1: tokens arrive on prompt result -> `.stats_updated` only.
        try driver.agent().prompt(.{ .text = "first" });
        try driver.feed_line(head ++ "\"sessionUpdate\":\"agent_message_chunk\"," ++
            "\"content\":{\"type\":\"text\",\"text\":\"hi\"}}}}");
        try driver.feed_line("{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"stopReason\":" ++
            "\"end_turn\",\"usage\":{\"inputTokens\":1000,\"outputTokens\":200," ++
            "\"cachedReadTokens\":5000}}}");
        Drain.all(&driver);

        // Turn 2: context-only update (no new tokens) followed by real turn usage.
        try driver.agent().prompt(.{ .text = "second" });
        try driver.feed_line(head ++
            "\"sessionUpdate\":\"usage_update\",\"used\":6200,\"size\":1048576}}}");
        Drain.all(&driver);
        try testing.expectEqual(@as(usize, 1), capture.items.items.len);

        try driver.feed_line(head ++ "\"sessionUpdate\":\"agent_message_chunk\"," ++
            "\"content\":{\"type\":\"text\",\"text\":\"hi2\"}}}}");
        try driver.feed_line("{\"jsonrpc\":\"2.0\",\"id\":5,\"result\":{\"stopReason\":" ++
            "\"end_turn\",\"usage\":{\"inputTokens\":2000,\"outputTokens\":300}}}");
        Drain.all(&driver);

        try testing.expectEqual(@as(usize, 2), capture.items.items.len);
        const a0 = capture.items.items[0];
        const a1 = capture.items.items[1];
        try testing.expect(a0.mu_unlocked and a1.mu_unlocked);
        try testing.expectEqualStrings("antigravity", a0.provider);
        try testing.expectEqualStrings("gemini-4-neon", a0.model);
        try testing.expectEqual(@as(u64, 1000), a0.tokens.input);
        try testing.expectEqual(@as(u64, 200), a0.tokens.output);
        try testing.expectEqual(@as(u64, 5000), a0.tokens.cache_read);
        try testing.expectEqualStrings("antigravity", a1.provider);
        try testing.expectEqualStrings("gemini-4-neon", a1.model);
        try testing.expectEqual(@as(u64, 2000), a1.tokens.input);
        try testing.expectEqual(@as(u64, 300), a1.tokens.output);
        try testing.expect(!std.mem.eql(u8, a0.dedupe_key.?, a1.dedupe_key.?));

        // Turn 1: (1000*2 + 200*10 + 5000*0.2) / 1e6 = 0.005
        // Turn 2: (2000*2 + 300*10) / 1e6 = 0.007
        const st = driver.agent().stats();
        try testing.expectEqual(@as(f64, 0), st.cost);
        try testing.expectApproxEqAbs(@as(f64, 0.012), st.estimated, 1e-12);
        try testing.expectApproxEqAbs(@as(f64, 0.012), st.cost_estimate, 1e-12);
        try testing.expectEqual(@as(i64, 2), st.estimates);
        try testing.expectEqual(@as(i64, 0), st.reported);
        try testing.expectEqual(@as(i64, 0), st.unknown);
    }

    // Part C: codex `.stats`-only token updates resolve via `"codex" -> "openai"` fallback.
    {
        var clock_state: FakeClock = .{ .wall = 1_800_000_200_000, .monotonic = 9_000 };
        var fake_child = FakeChild.init(gpa);
        defer fake_child.deinit();
        var capture: Capture = .{ .gpa = gpa, .io = io };
        defer capture.deinit();

        var driver = BackendDriver.init(gpa, io, clock_state.clock(), .{
            .product = .codex,
            .cwd = "/workspace",
            .session_id = "sess-codex",
            .default_model = "codex/gpt-5.4",
            .pricer = pricer,
            .usage_recorder = capture.recorder(),
            .usage_run_id = "yw_run_codex",
            .test_child_ops = fake_child.ops(),
        });
        defer driver.deinit();
        capture.driver = &driver;

        try driver.open();
        try driver.feed_line(
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"userAgent\":\"fake-codex/0.174.0\"}}",
        );
        try driver.feed_line(
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":" ++
                "{\"thread\":{\"id\":\"thr-u\"},\"model\":\"gpt-5.4\"}}",
        );
        try driver.feed_line(
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"data\":[" ++
                "{\"name\":\"ymir\",\"authStatus\":\"unsupported\",\"tools\":{}," ++
                "\"resources\":[],\"resourceTemplates\":[]}]}}",
        );
        try driver.agent().prompt(.{ .text = "hello codex" });
        try driver.feed_line(
            "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":" ++
                "{\"turn\":{\"id\":\"turn-1\",\"status\":\"inProgress\",\"items\":[]}}}",
        );
        try driver.feed_line(
            "{\"method\":\"thread/tokenUsage/updated\",\"params\":" ++
                "{\"threadId\":\"thr-u\",\"turnId\":\"turn-1\",\"tokenUsage\":{" ++
                "\"total\":{\"inputTokens\":5000,\"cachedInputTokens\":1000," ++
                "\"cacheWriteInputTokens\":0,\"outputTokens\":600," ++
                "\"reasoningOutputTokens\":100,\"totalTokens\":5600}," ++
                "\"modelContextWindow\":272000}}}",
        );
        Drain.all(&driver);

        try testing.expectEqual(@as(usize, 1), capture.items.items.len);
        const c0 = capture.items.items[0];
        try testing.expect(c0.mu_unlocked);
        try testing.expectEqualStrings("codex", c0.provider);
        try testing.expectEqualStrings("gpt-5.4", c0.model);
        // 5000-1000=4000 uncached input, 1000 cache_read, 600-100=500 visible output, 100 thought.
        try testing.expectEqual(@as(u64, 4000), c0.tokens.input);
        try testing.expectEqual(@as(u64, 1000), c0.tokens.cache_read);
        try testing.expectEqual(@as(u64, 500), c0.tokens.output);
        try testing.expectEqual(@as(u64, 100), c0.reasoning_tokens);
        try testing.expect(c0.dedupe_key != null);

        // (4000*2.5 + 1000*0.25 + 500*10) / 1e6 = 0.01525
        const st = driver.agent().stats();
        try testing.expectEqual(@as(f64, 0), st.cost);
        try testing.expectApproxEqAbs(@as(f64, 0.01525), st.estimated, 1e-12);
        try testing.expectApproxEqAbs(@as(f64, 0.01525), st.cost_estimate, 1e-12);
        try testing.expectEqual(@as(i64, 1), st.estimates);
        try testing.expectEqual(@as(i64, 0), st.reported);
        try testing.expectEqual(@as(i64, 0), st.unknown);
    }
}

test "backend_integration: session/stats and stats.updated expose tree_cost" {
    const gpa = testing.allocator;
    const io = testing.io;
    var home = try ymir_db.TestHome.init();
    defer home.deinit();
    var db = try home.open_db();
    defer db.close();
    try prices.put_manual(db, gpa, .{
        .provider = "antigravity",
        .model = "gemini-4-neon",
        .kind = .manual,
        .source_url = "",
        .fetched_at = 0,
        .snapshot = "{\"rates\":{\"input\":2,\"output\":10,\"cache_read\":0.2}}",
    });
    try prices.put_manual(db, gpa, .{
        .provider = "openai",
        .model = "gpt-5",
        .kind = .manual,
        .source_url = "",
        .fetched_at = 0,
        .snapshot = "{\"rates\":{\"input\":2,\"output\":8}}",
    });
    var db_pricer: prices.DbPricer = .{ .db = db, .gpa = gpa };
    const pricer = db_pricer.pricer();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var fake_clock: FakeClock = .{ .wall = 1_700_000_000_000 };
    const clock = fake_clock.clock();

    const main_session = "s_tree_cost";
    var main_recorder: usage_ledger.DbUsageRecorder = .{
        .db = db,
        .project_id = "proj-tree",
        .project_path = root,
        .session_id = main_session,
        .root_session_id = main_session,
        .run_id = "",
    };

    const ChildStub = struct {
        fn start_fn(_: *anyopaque, _: Session.ChildStartOptions) Session.ChildStartResult {
            return .ok;
        }
        fn write_fn(_: *anyopaque, _: []const u8) bool {
            return true;
        }
        fn stop_fn(_: *anyopaque) void {}
    };
    var stub_ctx: u8 = 0;
    var agy_driver = BackendDriver.init(gpa, io, clock, .{
        .product = .antigravity,
        .cwd = root,
        .session_id = main_session,
        .default_model = "gemini-4-neon",
        .pricer = pricer,
        .usage_recorder = main_recorder.recorder(),
        .test_child_ops = .{
            .ctx = &stub_ctx,
            .start_fn = ChildStub.start_fn,
            .write_line_fn = ChildStub.write_fn,
            .stop_fn = ChildStub.stop_fn,
        },
    });
    defer agy_driver.deinit();
    try agy_driver.open();
    try agy_driver.feed_line(
        \\{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}
    );
    try agy_driver.feed_line("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"sessionId\":" ++
        "\"agy-tree\",\"models\":{\"currentModelId\":\"gemini-4-neon\"}}}");
    try agy_driver.feed_line("{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{}}");

    var runner_out: std.Io.Writer.Allocating = .init(gpa);
    defer runner_out.deinit();
    var runner = try Runner.open(gpa, io, &runner_out.writer, .{
        .root = root,
        .session = main_session,
        .launch_folder = root,
        .settings_files = .{},
        .agent = agy_driver.agent(),
        .clock = clock,
        .lock_wait_ms = 0,
        .backend = .antigravity,
        .ymir_db = db,
        .pricer = pricer,
    });
    defer runner.close();

    const Helpers = struct {
        fn drain(r: *Runner) !void {
            r.agent_woke();
            var steps: u32 = 0;
            while (steps < 64 and (r.busy() or r.wants_step())) : (steps += 1) {
                try r.step();
                if (!r.wants_step()) break;
            }
        }

        fn stats_wire(
            alloc: Allocator,
            r: *Runner,
            out: *std.Io.Writer.Allocating,
            id: u32,
        ) !protocol.SessionStats {
            const mark = out.written().len;
            const req = try std.fmt.allocPrint(
                alloc,
                "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"session/stats\"," ++
                    "\"params\":{{\"session\":\"" ++ main_session ++ "\"}}}}",
                .{id},
            );
            try r.handle_line(req);
            const slice = out.written()[mark..];
            var lines = std.mem.tokenizeScalar(u8, slice, '\n');
            var last_line: ?[]const u8 = null;
            while (lines.next()) |line| last_line = line;
            const reply = last_line orelse return error.MissingStatsReply;
            const Envelope = struct { result: protocol.SessionStats };
            const parsed = try std.json.parseFromSliceLeaky(
                Envelope,
                alloc,
                reply,
                .{ .ignore_unknown_fields = true },
            );
            return parsed.result;
        }

        fn last_stats_updated(
            alloc: Allocator,
            slice: []const u8,
        ) !?protocol.StatsUpdatedData {
            const Envelope = struct {
                params: struct {
                    type: []const u8 = "",
                    data: protocol.StatsUpdatedData,
                },
            };
            var lines = std.mem.tokenizeScalar(u8, slice, '\n');
            var found: ?protocol.StatsUpdatedData = null;
            while (lines.next()) |line| {
                if (std.mem.find(u8, line, "\"type\":\"stats.updated\"") == null) continue;
                const parsed = try std.json.parseFromSliceLeaky(
                    Envelope,
                    alloc,
                    line,
                    .{ .ignore_unknown_fields = true },
                );
                found = parsed.params.data;
            }
            return found;
        }
    };

    // Turn 1: Antigravity reports tokens with no USD -> estimated:
    // (100_000*2 + 20_000*10 + 50_000*0.2) / 1e6 = 0.41
    const turn1_mark = runner_out.written().len;
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\"," ++
        "\"params\":{\"session\":\"" ++ main_session ++
        "\",\"input\":{\"text\":\"hello\"}}}");
    const head = "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{" ++
        "\"sessionId\":\"agy-tree\",\"update\":{";
    try agy_driver.feed_line(head ++ "\"sessionUpdate\":\"agent_message_chunk\"," ++
        "\"content\":{\"type\":\"text\",\"text\":\"done\"}}}}");
    try agy_driver.feed_line("{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"stopReason\":" ++
        "\"end_turn\",\"usage\":{\"inputTokens\":100000,\"outputTokens\":20000," ++
        "\"cachedReadTokens\":50000}}}");
    try Helpers.drain(&runner);

    const upd1 = (try Helpers.last_stats_updated(arena, runner_out.written()[turn1_mark..])) orelse
        return error.MissingStatsUpdated;
    try testing.expectApproxEqAbs(@as(f64, 0.41), upd1.cost, 1e-9);
    const upd1_tc = upd1.tree_cost orelse return error.MissingTreeCost;
    try testing.expectApproxEqAbs(@as(f64, 0.41), upd1_tc.main, 1e-9);
    try testing.expectEqual(@as(f64, 0), upd1_tc.subagents);
    try testing.expectApproxEqAbs(@as(f64, 0.41), upd1_tc.total, 1e-9);
    try testing.expectEqual(@as(i64, 0), upd1_tc.unknown);

    const s1 = try Helpers.stats_wire(arena, &runner, &runner_out, 10);
    // SessionStats.cost stays reported-only (0) while tree_cost exposes effective main + subagents.
    try testing.expectEqual(@as(f64, 0), s1.cost);
    const acc1 = s1.cost_accounting orelse return error.MissingCostAccounting;
    try testing.expectApproxEqAbs(@as(f64, 0.41), acc1.estimated, 1e-9);
    const tc1 = s1.tree_cost orelse return error.MissingTreeCost;
    try testing.expectApproxEqAbs(@as(f64, 0.41), tc1.main, 1e-9);
    try testing.expectEqual(@as(f64, 0), tc1.subagents);
    try testing.expectApproxEqAbs(@as(f64, 0.41), tc1.total, 1e-9);
    try testing.expectEqual(@as(i64, 0), tc1.unknown);

    // Record two subagent runs under the same root_session_id (one reported, one estimated).
    var child_a: usage_ledger.DbUsageRecorder = .{
        .db = db,
        .project_id = "proj-tree",
        .project_path = root,
        .session_id = "yw_child_a",
        .root_session_id = main_session,
        .run_id = "yw_child_a",
    };
    var child_b: usage_ledger.DbUsageRecorder = .{
        .db = db,
        .project_id = "proj-tree",
        .project_path = root,
        .session_id = "yw_child_b",
        .root_session_id = main_session,
        .run_id = "yw_child_b",
    };
    // Subagent A reported: 0.25.
    child_a.recorder().record(.{
        .ts_ms = 1_700_000_001_000,
        .provider = "anthropic",
        .model = "claude-sonnet",
        .tokens = .{ .input = 10_000, .output = 2_000 },
        .reported_cost_usd = 0.25,
        .dedupe_key = "yw_child_a:1",
    });
    // Subagent B estimated (openai/gpt-5): (100_000*2 + 25_000*8) / 1e6 = 0.40.
    child_b.recorder().record(.{
        .ts_ms = 1_700_000_002_000,
        .provider = "openai",
        .model = "gpt-5",
        .tokens = .{ .input = 100_000, .output = 25_000 },
        .dedupe_key = "yw_child_b:1",
    });

    // Subagent state notification pushes a fresh stats.updated event with the tree breakdown.
    const sub_mark = runner_out.written().len;
    try runner.handle_line(
        "{\"jsonrpc\":\"2.0\",\"method\":\"host/subagent.updated\",\"params\":{" ++
            "\"data\":{\"session\":\"yw_child_b\",\"state\":\"done\",\"plan\":1}}}",
    );
    const upd2 = (try Helpers.last_stats_updated(arena, runner_out.written()[sub_mark..])) orelse
        return error.MissingStatsUpdated;
    try testing.expectApproxEqAbs(@as(f64, 1.06), upd2.cost, 1e-9);
    const upd2_tc = upd2.tree_cost orelse return error.MissingTreeCost;
    try testing.expectApproxEqAbs(@as(f64, 0.41), upd2_tc.main, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.65), upd2_tc.subagents, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 1.06), upd2_tc.total, 1e-9);
    try testing.expectEqual(@as(i64, 0), upd2_tc.unknown);

    const s2 = try Helpers.stats_wire(arena, &runner, &runner_out, 11);
    const tc2 = s2.tree_cost orelse return error.MissingTreeCost;
    try testing.expectApproxEqAbs(@as(f64, 0.41), tc2.main, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.65), tc2.subagents, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 1.06), tc2.total, 1e-9);
    try testing.expectEqual(@as(i64, 0), tc2.unknown);
}

test "backend_integration: antigravity turn waits for usage flush without double-counting" {
    const gpa = testing.allocator;
    const io = testing.io;

    const GateRecorder = struct {
        io: std.Io,
        mu: std.Io.Mutex = .init,
        cond: std.Io.Condition = .init,
        entered: bool = false,
        release: bool = false,
        calls: u32 = 0,

        fn record_cb(ctx: *anyopaque, _: usage_ledger.CallEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);
            self.entered = true;
            self.calls += 1;
            self.cond.broadcast(self.io);
            while (!self.release) {
                self.cond.waitUncancelable(self.io, &self.mu);
            }
        }

        fn wait_entered(self: *@This()) void {
            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);
            while (!self.entered) {
                self.cond.waitUncancelable(self.io, &self.mu);
            }
        }

        fn unblock(self: *@This()) void {
            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);
            self.release = true;
            self.cond.broadcast(self.io);
        }

        fn recorder(self: *@This()) usage_ledger.UsageRecorder {
            return .{ .context = self, .record_fn = record_cb };
        }
    };

    // Part A: Antigravity ACP turn completing on a background thread while usage_recorder blocks.
    {
        var clock_state: FakeClock = .{ .wall = 1_800_000_200_000, .monotonic = 10_000 };
        var fake_child = FakeChild.init(gpa);
        defer fake_child.deinit();
        var gate: GateRecorder = .{ .io = io };

        var driver = BackendDriver.init(gpa, io, clock_state.clock(), .{
            .product = .antigravity,
            .cwd = "/workspace",
            .session_id = "sess-agy-race",
            .default_model = "antigravity/gemini-4-neon",
            .usage_recorder = gate.recorder(),
            .usage_run_id = "yw_agy_race",
            .test_child_ops = fake_child.ops(),
        });
        defer driver.deinit();

        try driver.open();
        try driver.feed_line(
            \\{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}
        );
        try driver.feed_line(
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"sessionId\":\"agy-race\"," ++
                "\"models\":{\"currentModelId\":\"antigravity/gemini-4-neon\"}}}",
        );
        // Acknowledge `session/set_model` (id=3) sent because currentModelId differed from bare.
        try driver.feed_line("{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{}}");
        try driver.agent().prompt(.{ .text = "check turns" });

        const Feeder = struct {
            driver: *BackendDriver,
            err: ?anyerror = null,
            fn run(self: *@This()) void {
                self.driver.feed_line(
                    "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"stopReason\":\"end_turn\"," ++
                        "\"usage\":{\"inputTokens\":1500,\"outputTokens\":80}}}",
                ) catch |err| {
                    self.err = err;
                };
            }
        };
        var feeder: Feeder = .{ .driver = &driver };
        const thread = try std.Thread.spawn(.{}, Feeder.run, .{&feeder});
        gate.wait_entered();

        // While usage flush is in flight, vt_next must NOT deliver `.done` prematurely.
        const mid = driver.agent().next() orelse return error.ExpectedPending;
        try testing.expect(mid == .pending);

        gate.unblock();
        thread.join();
        try testing.expectEqual(@as(?anyerror, null), feeder.err);

        // Once usage flush completes, `.done` arrives and calls/turns count is 1 (never 0).
        var saw_done = false;
        var steps: u32 = 0;
        while (steps < 16) : (steps += 1) {
            const out = driver.agent().next() orelse break;
            if (out == .done) {
                saw_done = true;
                break;
            }
        }
        try testing.expect(saw_done);
        const st = driver.agent().stats();
        const total_calls = st.reported + st.estimates + st.unknown;
        try testing.expectEqual(@as(i64, 1), total_calls);
        try testing.expectEqual(@as(u32, 1), gate.calls);
    }

    // Part B: Non-ACP (Claude Code stream_json) keeps exact single call count with no double count.
    {
        var clock_state: FakeClock = .{ .wall = 1_800_000_300_000, .monotonic = 20_000 };
        var fake_child = FakeChild.init(gpa);
        defer fake_child.deinit();

        var driver = BackendDriver.init(gpa, io, clock_state.clock(), .{
            .product = .@"claude-code",
            .cwd = "/workspace",
            .session_id = "sess-cc-nodup",
            .default_model = "claude-code/claude-sonnet-4-6",
            .test_child_ops = fake_child.ops(),
        });
        defer driver.deinit();

        try driver.open();
        try driver.feed_line(
            "{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"cc-nodup\"," ++
                "\"model\":\"claude-sonnet-5-5\",\"tools\":[\"mcp__ymir__codemode\"]," ++
                "\"mcp_servers\":[{\"name\":\"ymir\",\"status\":\"connected\"}]}",
        );
        try driver.agent().prompt(.{ .text = "hello" });
        try driver.feed_line(
            "{\"type\":\"stream_event\",\"event\":{\"type\":\"message_start\"," ++
                "\"message\":{\"model\":\"claude-sonnet-5-5\",\"role\":\"assistant\"," ++
                "\"content\":[],\"usage\":{\"input_tokens\":500,\"output_tokens\":10}}}}",
        );
        try driver.feed_line(
            "{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\"," ++
                "\"model\":\"claude-sonnet-5-5\"," ++
                "\"content\":[{\"type\":\"text\",\"text\":\"hi\"}]," ++
                "\"usage\":{\"input_tokens\":500,\"output_tokens\":10}}}",
        );
        try driver.feed_line(
            "{\"type\":\"stream_event\",\"event\":{\"type\":\"message_delta\"," ++
                "\"delta\":{\"stop_reason\":\"end_turn\"}," ++
                "\"usage\":{\"input_tokens\":500,\"output_tokens\":50}}}",
        );
        try driver.feed_line("{\"type\":\"stream_event\",\"event\":{\"type\":\"message_stop\"}}");
        try driver.feed_line(
            "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false," ++
                "\"stop_reason\":\"end_turn\",\"total_cost_usd\":0.01," ++
                "\"usage\":{\"input_tokens\":500,\"output_tokens\":50}}",
        );
        var saw_done = false;
        var steps: u32 = 0;
        while (steps < 16) : (steps += 1) {
            const out = driver.agent().next() orelse break;
            if (out == .done) {
                saw_done = true;
                break;
            }
        }
        try testing.expect(saw_done);
        const st = driver.agent().stats();
        const total_calls = st.reported + st.estimates + st.unknown;
        try testing.expectEqual(@as(i64, 1), total_calls);
    }
}
