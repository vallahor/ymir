//! Tests of the Claude Code backend with the fake `claude` (server/tests/claude/fake_claude.zig):
//! a turn through the runner, the missing program, a cancel and a crash, the backend names, the
//! policy levers and the session id that the next child resumes.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const claude_module = @import("claude.zig");
const ClaudeAgent = claude_module.ClaudeAgent;
const agent_module = @import("agent.zig");
const Runner = @import("runner.zig");
const FakeClock = @import("../clock.zig").FakeClock;
const SystemClock = @import("../clock.zig").SystemClock;
const test_options = @import("test_options");
const Host = @import("../plugin/host.zig");
const PolicyGate = @import("../policy/gate.zig");
const policy_layers = @import("../policy/layers.zig");
const subagents_db = @import("../subagent/db.zig");
const BackendDriver = @import("backend_driver.zig");

const SKIP = builtin.os.tag == .windows;
const STEPS_MAX = 4000;
const STEP_SLEEP_MS = 5;

const Fixture = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    exe: [:0]u8,
    clock: SystemClock,
    env: [1][]const u8,
    claude: ClaudeAgent,
    out: std.Io.Writer.Allocating,

    /// `mode`: the fake's FAKE_CLAUDE_MODE; `exe`: null: the fake.
    fn init(fixture: *Fixture, mode: []const u8, exe: ?[]const u8) !void {
        fixture.tmp = testing.tmpDir(.{});
        errdefer fixture.tmp.cleanup();
        fixture.root = try fixture.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(fixture.root);
        fixture.exe = try std.Io.Dir.cwd().realPathFileAlloc(
            testing.io,
            test_options.fake_claude,
            testing.allocator,
        );
        errdefer testing.allocator.free(fixture.exe);
        fixture.clock = .init(testing.io);
        fixture.env = .{mode};
        fixture.claude = .init(testing.allocator, testing.io, fixture.clock.clock(), .{
            .exe = exe orelse fixture.exe,
            .env = &fixture.env,
            .path_env = "",
            .cwd = fixture.root,
        });
        fixture.out = .init(testing.allocator);
    }

    fn deinit(fixture: *Fixture) void {
        fixture.out.deinit();
        fixture.claude.deinit();
        testing.allocator.free(fixture.exe);
        testing.allocator.free(fixture.root);
        fixture.tmp.cleanup();
    }

    fn open(fixture: *Fixture, backend: claude_module.Backend) !Runner {
        return fixture.open_agent(fixture.claude.agent(), backend, null);
    }

    fn open_agent(
        fixture: *Fixture,
        agent: agent_module.Agent,
        backend: claude_module.Backend,
        plugins: ?*Host,
    ) !Runner {
        return Runner.open(testing.allocator, testing.io, &fixture.out.writer, .{
            .root = fixture.root,
            .session = "s_1",
            .launch_folder = fixture.root,
            .settings_files = .{},
            .agent = agent,
            .clock = fixture.clock.clock(),
            .lock_wait_ms = 0,
            .backend = backend,
            .plugins = plugins,
        });
    }

    fn settings_path(fixture: *Fixture) ![]u8 {
        return std.fs.path.join(testing.allocator, &.{ fixture.root, claude_module.SETTINGS_FILE });
    }
};

fn wait_step() !void {
    try testing.io.sleep(.fromMilliseconds(STEP_SLEEP_MS), .awake);
}

/// Moves the runner's turn to its end; the agent's lines come as the fake writes them.
fn run_turn(runner: *Runner) !void {
    var steps: u32 = 0;
    while (runner.busy()) : (steps += 1) {
        if (steps >= STEPS_MAX) return error.TestUnexpectedResult;
        if (runner.waits_for_agent()) {
            try wait_step();
            runner.agent_woke();
        } else if (runner.wants_step()) try runner.step();
    }
}

/// The agent's turn of `text` to its end: the texts of its ended messages, else its failure.
fn agent_turn(claude: *ClaudeAgent, arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    const agent = claude.agent();
    try agent.prompt(.{ .text = text });
    return agent_rest(agent, arena);
}

fn agent_rest(agent: agent_module.Agent, arena: std.mem.Allocator) ![]const u8 {
    var texts: std.ArrayList(u8) = .empty;
    var steps: u32 = 0;
    while (steps < STEPS_MAX) : (steps += 1) {
        const output = agent.next() orelse return texts.items;
        switch (output) {
            .message_end => |message| try texts.appendSlice(arena, message),
            .failure => |failure| return arena.dupe(u8, failure.text),
            .approval => |approval| return arena.print("approval {s}", .{approval.call_id}),
            .done => return texts.items,
            .pending => try wait_step(),
            else => {},
        }
    }
    return error.TestUnexpectedResult;
}

/// Moves the runner's turn until `needle` is in its output.
fn run_until(runner: *Runner, fixture: *Fixture, needle: []const u8) !void {
    var steps: u32 = 0;
    while (count(fixture.out.written(), needle) == 0) : (steps += 1) {
        if (steps >= STEPS_MAX) return error.TestUnexpectedResult;
        if (runner.waits_for_agent()) {
            try wait_step();
            runner.agent_woke();
        } else if (runner.wants_step()) try runner.step() else try wait_step();
    }
}

/// Moves the runner's turn until the fake's `steers.txt` holds `text`.
fn run_until_steer(runner: *Runner, fixture: *Fixture, text: []const u8) !void {
    var steps: u32 = 0;
    while (steps < STEPS_MAX) : (steps += 1) {
        var buffer: [4096]u8 = undefined;
        const steers = fixture.tmp.dir.readFile(testing.io, "steers.txt", &buffer) catch "";
        if (count(steers, text) > 0) return;
        if (runner.waits_for_agent()) {
            try wait_step();
            runner.agent_woke();
        } else if (runner.wants_step()) try runner.step() else try wait_step();
    }
    return error.TestUnexpectedResult;
}

fn count(text: []const u8, needle: []const u8) usize {
    return std.mem.count(u8, text, needle);
}

test "runner claude: backend: a turn runs in the claude child and ends with its reply" {
    // skip: requires POSIX (not supported on Windows).
    if (SKIP) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init("FAKE_CLAUDE_MODE=reply", null);
    defer fixture.deinit();
    var runner = try fixture.open(.@"claude-code");
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"hi\"}}}");
    try run_turn(&runner);
    const lines = fixture.out.written();
    // The agent message completes with Claude's text, then the turn completes.
    try testing.expect(count(lines, "\"kind\":\"agent_message\",\"status\":\"completed\"") == 1 and
        count(lines, "\"data\":{\"text\":\"fake claude: hi\"}") == 1 and
        count(lines, "\"status\":\"completed\",\"usage\"") == 1);
}

test "runner claude: init model: with no model setting, session/read shows the model of Claude's init line" {
    // skip: requires POSIX (not supported on Windows).
    if (SKIP) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init("FAKE_CLAUDE_MODE=reply", null);
    defer fixture.deinit();
    var runner = try fixture.open(.@"claude-code");
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"hi\"}}}");
    try run_turn(&runner);
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/read\",\"params\"" ++
        ":{\"session\":\"s_1\"}}");
    const lines = fixture.out.written();
    try testing.expectEqual(@as(usize, 1), count(
        lines,
        "{\"key\":\"model\",\"value\":\"claude-code/sonnet\",\"scope\":\"session\"}",
    ));
    try testing.expectEqual(@as(usize, 1), count(lines, "\"contextWindow\":200000"));
}

test "runner claude: default model: before the first turn, session/read shows Claude's default" {
    // skip: requires POSIX (not supported on Windows).
    if (SKIP) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init("FAKE_CLAUDE_MODE=reply", null);
    defer fixture.deinit();
    var runner = try fixture.open(.@"claude-code");
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/read\"," ++
        "\"params\":{\"session\":\"s_1\"}}");
    const lines = fixture.out.written();
    const model = "{\"key\":\"model\",\"value\":\"claude-code/default\",\"scope\":\"session\"}";
    try testing.expectEqual(@as(usize, 1), count(lines, model));
    try testing.expectEqual(@as(usize, 0), count(lines, "x-ymir/usable"));
}

test "runner claude: missing: no claude on PATH fails the turn with the install text" {
    // skip: requires POSIX (not supported on Windows).
    if (SKIP) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init("FAKE_CLAUDE_MODE=reply", "claude");
    defer fixture.deinit();
    var runner = try fixture.open(.@"claude-code");
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"hi\"}}}");
    try run_turn(&runner);
    try testing.expect(count(fixture.out.written(), "Claude Code (claude) is not on PATH") >= 1);
    // The next step is on its own line: a client clips a long line.
    const next = "\\nInstall it and log in (claude auth login), then send the prompt again.";
    try testing.expect(count(fixture.out.written(), next) >= 1);
}

test "runner claude: backend unknown: a name that is not a backend is an error" {
    try testing.expectError(error.Backend, claude_module.backend_of("foo"));
}

test "runner claude: backend names: the empty name is ymir, claude-code is Claude Code" {
    try testing.expect(try claude_module.backend_of("") == .ymir and
        try claude_module.backend_of("claude-code") == .@"claude-code");
}

test "runner claude: backend kept: a session keeps the backend of its first open" {
    // skip: requires POSIX (not supported on Windows).
    if (SKIP) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init("FAKE_CLAUDE_MODE=reply", null);
    defer fixture.deinit();
    {
        var runner = try fixture.open(.@"claude-code");
        runner.close();
    }
    var runner = try fixture.open(.ymir);
    defer runner.close();
    try testing.expectEqual(claude_module.Backend.@"claude-code", runner.backend);
}

test "runner claude: steer cancel: the steer reaches Claude and the interrupt ends the turn interrupted" {
    // skip: requires POSIX (not supported on Windows).
    if (SKIP) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init("FAKE_CLAUDE_MODE=slow", null);
    defer fixture.deinit();
    var runner = try fixture.open(.@"claude-code");
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"work slowly\"}}}");
    try run_until(&runner, &fixture, "WORKING_1");
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"use the old parser\"},\"mode\":\"steer\"}}");
    try run_until_steer(&runner, &fixture, "use the old parser");
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"turn/interrupt\",\"params" ++
        "\":{\"session\":\"s_1\"}}");
    const lines = fixture.out.written();
    // Each of the two user items (the prompt, the steer) starts and completes; the turn ends
    // interrupted with no running agent.
    try testing.expect(count(lines, "\"kind\":\"user_message\"") == 4 and
        count(lines, "{\"status\":\"interrupted\"") == 1 and !runner.busy());
}

test "runner claude: crash steer: Claude's end interrupts the turn and a new Claude takes the next prompt" {
    // skip: requires POSIX (not supported on Windows).
    if (SKIP) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init("FAKE_CLAUDE_MODE=slow", null);
    defer fixture.deinit();
    var runner = try fixture.open(.@"claude-code");
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"work slowly\"}}}");
    try run_until(&runner, &fixture, "WORKING_1");
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"DIE steer\"},\"mode\":\"steer\"}}");
    try run_turn(&runner);
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"quick again\"}}}");
    try run_turn(&runner);
    const lines = fixture.out.written();
    // The first turn ends interrupted with the end text; the next one completes in a new child.
    try testing.expect(count(lines, "{\"status\":\"interrupted\"") == 1 and count(
        lines,
        "Claude Code ended before the turn was done",
    ) >= 1 and count(lines, "\"data\":{\"text\":\"fake claude: quick again\"}") == 1);
}

/// The policy check of the lever tests: `rm ` is denied, `push` asks, the rest is allowed.
const TestGate = struct {
    fn check(_: ?*anyopaque, call: agent_module.ToolCall) agent_module.GateResult {
        if (!std.mem.eql(u8, call.name, "bash")) return .{ .deny = "not the bash tool" };
        if (std.mem.find(u8, call.args, "rm ") != null) return .{ .deny = "rm is denied" };
        if (std.mem.find(u8, call.args, "push") != null)
            return .{ .ask = .{ .call_id = call.id, .tool = call.name, .what = call.args } };
        return .allow;
    }

    const gate: agent_module.Gate = .{ .check_fn = check };
};

test "runner claude: lever check deny: can_use_tool gets the policy check's deny and its text" {
    // skip: requires POSIX (not supported on Windows).
    if (SKIP) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init("FAKE_CLAUDE_MODE=tool", null);
    defer fixture.deinit();
    fixture.claude.gate = TestGate.gate;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings(
        "tool deny: rm is denied",
        try agent_turn(&fixture.claude, arena_state.allocator(), "rm -rf build"),
    );
}

test "runner claude: lever check allow: can_use_tool gets the policy check's allow" {
    // skip: requires POSIX (not supported on Windows).
    if (SKIP) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init("FAKE_CLAUDE_MODE=tool", null);
    defer fixture.deinit();
    fixture.claude.gate = TestGate.gate;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings(
        "tool allow: ",
        try agent_turn(&fixture.claude, arena_state.allocator(), "ls"),
    );
}

// no reference test: git grep -n -i -E 'sleep_poll|shell sleep|bare sleep' a0301b53d -- src
// (only the sleep hint, no refusal)
test "runner claude: mail wake: a bare sleep of 5 s or more is denied; a short or mixed one runs" {
    // skip: requires POSIX (not supported on Windows).
    if (SKIP) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init("FAKE_CLAUDE_MODE=tool", null);
    defer fixture.deinit();
    fixture.claude.gate = TestGate.gate;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings(
        "tool deny: sleep refused: use the codemode helpers subagent.wait{ids={...}, " ++
            "seconds=N} or wait{mail=true, seconds=N} instead of a shell sleep: they end when a " ++
            "subagent ends or mail comes.",
        try agent_turn(&fixture.claude, arena, "sleep 30"),
    );
    const short = try agent_turn(&fixture.claude, arena, "sleep 2");
    try testing.expectEqualStrings("tool allow: ", short);
    try testing.expectEqualStrings(
        "tool allow: ",
        try agent_turn(&fixture.claude, arena, "sleep 30 && make"),
    );
}

test "runner claude: lever check ask: an ask becomes an approval and the user's answer goes to Claude" {
    // skip: requires POSIX (not supported on Windows).
    if (SKIP) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init("FAKE_CLAUDE_MODE=tool", null);
    defer fixture.deinit();
    fixture.claude.gate = TestGate.gate;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const asked = try agent_turn(&fixture.claude, arena, "git push");
    fixture.claude.agent().answer(.{ .call_id = "toolu_1" }, true);
    const rest = try agent_rest(fixture.claude.agent(), arena);
    try testing.expectEqualStrings(
        "approval toolu_1 | tool allow: ",
        try std.mem.concat(arena, u8, &.{ asked, " | ", rest }),
    );
}

// no reference test: git grep -n 'run was stopped' a0301b53d -- 'src/**/*_test.odin'
// (no hit; the stop path is policy_ask.odin:330 approval_wait).
test "runner claude: ask stop: an abort ends a subagent's open ask at once, as the deny the run was stopped" {
    // skip: requires POSIX (not supported on Windows).
    if (SKIP) return error.SkipZigTest;
    var t = try subagents_db.TestDb.init();
    defer t.deinit();
    try subagents_db.run_put(
        t.db,
        testing.allocator,
        &.{ .id = "yw_b", .parent = "sup:s1", .state = .running },
        "s1",
        null,
    );
    try subagents_db.bell_put(t.db, 40001, "sup:s1", 1);
    const policy = try policy_layers.Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"ask\":\"exec git push *\"}]}"},
        .{ .workspace = "/p" },
    );
    var clock: SystemClock = .init(testing.io);
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .subagent, clock.clock());
    defer gate.deinit();
    gate.run = "yw_b";
    gate.asker = .{ .db = t.db };
    // The ask waits up to the default timeout (600 s); the abort comes while it is open.
    try testing.expectEqual(policy_layers.ASK_TIMEOUT_MS_DEFAULT, gate.policy.ask_timeout_ms);
    var fixture: Fixture = undefined;
    try fixture.init("FAKE_CLAUDE_MODE=tool", null);
    defer fixture.deinit();
    fixture.claude.gate = gate.agent_gate();
    const agent = fixture.claude.agent();
    try agent.prompt(.{ .text = "git push" });
    // The check waits on its own thread: the runner's thread gets pending, not a block.
    var steps: u32 = 0;
    while (fixture.claude.check == null) : (steps += 1) {
        if (steps >= STEPS_MAX) return error.TestUnexpectedResult;
        try testing.expect(agent.next().? == .pending);
        try wait_step();
    }
    for (0..60) |_| {
        try testing.expect(agent.next().? == .pending);
        try wait_step();
    }
    const start = std.Io.Timestamp.now(testing.io, .awake);
    try testing.expect(agent.abort());
    try testing.expect(start.untilNow(testing.io, .awake).toMilliseconds() < 5_000);
    var rows = try t.db.prepare("SELECT answer, note FROM approval");
    defer rows.finalize();
    try testing.expect(try rows.step());
    try testing.expectEqualStrings("deny", rows.column_text(0));
    try testing.expectEqualStrings("the run was stopped", rows.column_text(1));
    try testing.expect(!try rows.step());
    // Claude got the deny and ended its turn: the same child takes the next prompt.
    fixture.claude.gate = TestGate.gate;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings(
        "tool allow: ",
        try agent_turn(&fixture.claude, arena_state.allocator(), "ls"),
    );
    try testing.expectEqual(@as(usize, 1), starts(&fixture));
}

test "runner claude: lever settings: the child gets ymir's settings file with --settings" {
    // skip: requires POSIX (not supported on Windows).
    if (SKIP) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init("FAKE_CLAUDE_MODE=settings", null);
    defer fixture.deinit();
    const path = try fixture.settings_path();
    defer testing.allocator.free(path);
    fixture.claude.config.settings_path = path;
    const text = "{\"permissions\":{\"deny\":[\"Bash(sudo:*)\"],\"ask\":[]}}\n";
    fixture.claude.set_settings(.{
        .text = try testing.allocator.dupe(u8, text),
        .bypass_off = false,
    });
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings(
        text,
        try agent_turn(&fixture.claude, arena_state.allocator(), "hi"),
    );
}

test "runner claude: lever bypass off: with an ask the full mode is Claude's auto mode, without the skip flag" {
    // skip: requires POSIX (not supported on Windows).
    if (SKIP) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init("FAKE_CLAUDE_MODE=args", null);
    defer fixture.deinit();
    const text = "{\"permissions\":" ++
        "{\"deny\":[],\"ask\":[\"Bash(git push:*)\"],\"disableBypassPermissionsMode\":\"disable" ++
        "\"}}\n";
    fixture.claude.set_settings(.{
        .text = try testing.allocator.dupe(u8, text),
        .bypass_off = true,
    });
    fixture.claude.set_mode(.full);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const argv = try agent_turn(&fixture.claude, arena_state.allocator(), "hi");
    try testing.expect(count(argv, "--allow-dangerously-skip-permissions") == 0 and
        count(argv, "--permission-mode auto") == 1);
}

test "runner claude: lever bypass on: without an ask the full mode is bypassPermissions" {
    // skip: requires POSIX (not supported on Windows).
    if (SKIP) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init("FAKE_CLAUDE_MODE=args", null);
    defer fixture.deinit();
    fixture.claude.set_mode(.full);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const argv = try agent_turn(&fixture.claude, arena_state.allocator(), "hi");
    try testing.expect(count(argv, "--allow-dangerously-skip-permissions") == 1 and
        count(argv, "--permission-mode bypassPermissions") == 1);
}

test "runner claude: tree trust args: an untrusted tree's child reads only the user's settings and no MCP config; a trusted tree's child reads all" {
    var buffer: [claude_module.ARGV_MAX][]const u8 = undefined;
    const common = [_][]const u8{
        "claude",
        "-p",
        "--input-format",
        "stream-json",
        "--output-format",
        "stream-json",
        "--verbose",
        "--include-partial-messages",
        "--permission-prompt-tool",
        "stdio",
    };
    const untrusted = claude_module.claude_argv(
        &buffer,
        "claude",
        "s.json",
        true,
        .plan,
        "",
        "",
        false,
    );
    const untrusted_want = common ++ [_][]const u8{
        "--setting-sources",
        "user",
        "--strict-mcp-config",
        "--settings",
        "s.json",
        "--permission-mode",
        "plan",
    };
    try testing.expectEqual(untrusted_want.len, untrusted.len);
    for (untrusted_want, untrusted) |want, got| try testing.expectEqualStrings(want, got);
    const trusted = claude_module.claude_argv(
        &buffer,
        "claude",
        "s.json",
        true,
        .plan,
        "",
        "",
        true,
    );
    const trusted_want = common ++
        [_][]const u8{ "--settings", "s.json", "--permission-mode", "plan" };
    try testing.expectEqual(trusted_want.len, trusted.len);
    for (trusted_want, trusted) |want, got| try testing.expectEqualStrings(want, got);
    // Every flag at once fits the buffer.
    const widest = claude_module.claude_argv(
        &buffer,
        "claude",
        "s.json",
        false,
        .plan,
        "opus",
        "id",
        false,
    );
    try testing.expectEqual(@as(usize, 22), widest.len);
}

test "runner claude: trust restart: the trust ends the idle child, and the next child reads all setting sources" {
    // skip: requires POSIX (not supported on Windows).
    if (SKIP) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init("FAKE_CLAUDE_MODE=args", null);
    defer fixture.deinit();
    fixture.claude.tree_trusted = false;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const before = try agent_turn(&fixture.claude, arena_state.allocator(), "hi");
    try testing.expectEqual(@as(usize, 1), count(
        before,
        "--setting-sources user --strict-mcp-config",
    ));
    try testing.expect(fixture.claude.live);
    fixture.claude.trust_tree();
    try testing.expect(!fixture.claude.live);
    const after = try agent_turn(&fixture.claude, arena_state.allocator(), "hi");
    try testing.expectEqual(@as(usize, 0), count(after, "--setting-sources"));
    try testing.expectEqual(@as(usize, 0), count(after, "--strict-mcp-config"));
    try testing.expectEqual(@as(usize, 2), starts(&fixture));
}

const ROUTE_MANIFEST =
    "{\"id\":\"claude-route\",\"version\":\"1\",\"contract\":1,\"experimental\":true,\"runtime\"" ++
    ":\"lua\",\"entry\":\"plugin.lua\",\"roles\":\"server\"}";
/// A provider plugin with the claude-subscription strategy.
const ROUTE_ENTRY =
    \\return function(operation, input)
    \\  if operation == "register" then
    \\    return ymir.json.encode(ymir.json.array({
    \\      {kind = "provider", id = "claude-subscription", wire = "anthropic",
    \\       base = "https://api.anthropic.com", credential_strategy = "claude-subscription",
    \\       override = true}}))
    \\  end
    \\  error("no operation " .. operation)
    \\end
;

// reference: src/agent/claude.odin:13 (a0301b53d): a claude-code model always runs the Claude
// Code child. Lesson 165: an enabled claude-subscription provider plugin does not change that.
test "runner claude: route child always: claude-code/sonnet runs the child next to a plugin" {
    // skip: requires POSIX (not supported on Windows).
    if (SKIP) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init("FAKE_CLAUDE_MODE=reply", null);
    defer fixture.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try fixture.tmp.dir.createDirPath(testing.io, "source");
    try fixture.tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "source/plugin.json", .data = ROUTE_MANIFEST },
    );
    try fixture.tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "source/plugin.lua", .data = ROUTE_ENTRY },
    );
    var host: Host = try .init(testing.allocator, testing.io, .{
        .plugins_dir = try std.fs.path.join(arena, &.{ fixture.root, "plugins" }),
        .store_path = try std.fs.path.join(arena, &.{ fixture.root, "plugins.db" }),
        .root = fixture.root,
    });
    defer host.deinit();
    try host.install(arena, try std.fs.path.join(arena, &.{ fixture.root, "source" }), null);
    try host.set(arena, "claude-route", .trust, null);
    try host.set(arena, "claude-route", .enable, null);
    var fake: agent_module.FakeAgent = .init(testing.allocator);
    defer fake.deinit();
    var driver = BackendDriver.init(testing.allocator, testing.io, fixture.clock.clock(), .{
        .product = .@"claude-code",
        .cwd = fixture.root,
        .home = fixture.root,
        .ymir_home = fixture.root,
        .runner_env = &fixture.env,
        .path_override = fixture.exe,
    });
    defer driver.deinit();
    var backend_agent: claude_module.BackendAgent = .{
        .native = fake.agent(),
        .claude = &fixture.claude,
        .claude_driver = driver.agent(),
    };
    const session_file = try std.fs.path.join(testing.allocator, &.{ fixture.root, "s.json" });
    defer testing.allocator.free(session_file);
    // The GUI's Start chat: a session of ymir's agent, then a settings/write of the model.
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, .{
        .root = fixture.root,
        .session = "s_1",
        .launch_folder = fixture.root,
        .settings_files = .{ .session = session_file },
        .agent = backend_agent.agent(),
        .clock = fixture.clock.clock(),
        .lock_wait_ms = 0,
        .backend = .ymir,
        .backend_sink = backend_agent.backend_sink(),
        .plugins = &host,
    });
    defer runner.close();
    backend_agent.backend = runner.backend;
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"x-ymir/plugin/reload\",\"" ++
        "params\":{\"session\":\"s_1\"}}");
    try testing.expectEqual(@as(usize, 1), host.registry.entries.len);
    try write_model(&runner, "claude-code/sonnet");
    try testing.expect(runner.backend == .@"claude-code");
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"hi\"}}}");
    try run_turn(&runner);
    const lines = fixture.out.written();
    try testing.expect(count(lines, "\"text\":\"fake claude: hi\"") >= 1);
    try testing.expectEqual(@as(usize, 0), count(lines, "fake reply"));
    try testing.expectEqualStrings("", fake.model.items);
}

// reference: src/agent/claude_test.odin:24 (get_state names provider claude-code)
test "runner claude: route provider: the child route's session provider is claude-code" {
    // skip: requires POSIX (not supported on Windows).
    if (SKIP) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init("FAKE_CLAUDE_MODE=reply", null);
    defer fixture.deinit();
    var fake: agent_module.FakeAgent = .init(testing.allocator);
    defer fake.deinit();
    var backend_agent: claude_module.BackendAgent = .{
        .backend = .@"claude-code",
        .native = fake.agent(),
        .claude = &fixture.claude,
    };
    try backend_agent.refresh();
    try testing.expectEqualStrings("claude-code", backend_agent.agent().stats().provider);
}

/// The fake's starts so far: the lines of its `starts.txt`.
fn starts(fixture: *Fixture) usize {
    var buffer: [4096]u8 = undefined;
    const text = fixture.tmp.dir.readFile(testing.io, "starts.txt", &buffer) catch "";
    return count(text, "start\n");
}

/// The control requests the fake got so far: its `controls.txt`.
fn controls(fixture: *Fixture, buffer: []u8) []const u8 {
    return fixture.tmp.dir.readFile(testing.io, "controls.txt", buffer) catch "";
}

const ScriptedNative = struct {
    fake: agent_module.FakeAgent,
    vtable: agent_module.Agent.VTable = undefined,

    fn agent(scripted: *ScriptedNative) agent_module.Agent {
        var result = scripted.fake.agent();
        scripted.vtable = result.vtable.*;
        scripted.vtable.models = models;
        result.vtable = &scripted.vtable;
        return result;
    }

    fn models(_: *anyopaque, _: std.mem.Allocator) error{OutOfMemory}![]const agent_module.Model {
        return &.{.{
            .provider = "claude-subscription",
            .id = "claude-scripted-fixture",
            .name = "Live fixture Claude",
            .context_window = 135000,
        }};
    }
};

const SUBSCRIPTION_MODEL = "claude-subscription/claude-scripted-fixture";
const MODEL_LIST = "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"model/list\",\"params\":" ++
    "{\"session\":\"s_1\"}}";

/// A settings/write of the session's `model`.
fn write_model(runner: *Runner, comptime model: []const u8) !void {
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"settings/write\",\"pa" ++
        "rams\":{\"session\":\"s_1\",\"scope\":\"session\",\"key\":\"model\",\"value\":\"" ++
        model ++ "\"}}");
}

/// A new claude-code session on `backend_agent`, which can move it to ymir's agent; its session
/// settings file is `session_file`, its project settings file `local` (null: none). The child
/// starts at the open.
fn open_movable(
    fixture: *Fixture,
    backend_agent: *claude_module.BackendAgent,
    session_file: []const u8,
    local: ?[]const u8,
) !Runner {
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, .{
        .root = fixture.root,
        .session = "s_1",
        .launch_folder = fixture.root,
        .settings_files = .{ .session = session_file, .local = local },
        .agent = backend_agent.agent(),
        .clock = fixture.clock.clock(),
        .lock_wait_ms = 0,
        .backend = .@"claude-code",
        .backend_sink = backend_agent.backend_sink(),
    });
    errdefer runner.close();
    backend_agent.backend = runner.backend;
    try backend_agent.refresh();
    return runner;
}

test "runner claude: subscription list: a cold Claude Code session lists both model catalogs" {
    // skip: requires POSIX (not supported on Windows).
    if (SKIP) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init("FAKE_CLAUDE_MODE=reply", null);
    defer fixture.deinit();
    var fake: ScriptedNative = .{ .fake = .init(testing.allocator) };
    defer fake.fake.deinit();
    var backend_agent: claude_module.BackendAgent = .{
        .native = fake.agent(),
        .claude = &fixture.claude,
    };
    const session_file = try std.fs.path.join(testing.allocator, &.{ fixture.root, "s.json" });
    defer testing.allocator.free(session_file);
    var runner = try open_movable(&fixture, &backend_agent, session_file, null);
    defer runner.close();
    fixture.out.clearRetainingCapacity();
    try runner.handle_line(MODEL_LIST);
    const lines = fixture.out.written();
    const claude_opus = "{\"provider\":\"claude-code\",\"id\":\"opus\"";
    try testing.expectEqual(@as(usize, 1), count(lines, claude_opus));
    try testing.expectEqual(@as(usize, 1), count(
        lines,
        "{\"provider\":\"claude-subscription\",\"id\":\"claude-scripted-fixture\"," ++
            "\"name\":\"Live fixture Claude\",\"context_window\":135000}",
    ));
    // Listing moves nothing.
    try testing.expect(runner.backend == .@"claude-code" and fixture.claude.live);
}

test "runner claude: subscription move: an early pick moves the session to ymir, no set_model" {
    // skip: requires POSIX (not supported on Windows).
    if (SKIP) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init("FAKE_CLAUDE_MODE=reply", null);
    defer fixture.deinit();
    var fake: ScriptedNative = .{ .fake = .init(testing.allocator) };
    defer fake.fake.deinit();
    var backend_agent: claude_module.BackendAgent = .{
        .native = fake.agent(),
        .claude = &fixture.claude,
    };
    const session_file = try std.fs.path.join(testing.allocator, &.{ fixture.root, "s.json" });
    defer testing.allocator.free(session_file);
    {
        var runner = try open_movable(&fixture, &backend_agent, session_file, null);
        defer runner.close();
        try testing.expect(fixture.claude.live);
        try write_model(&runner, SUBSCRIPTION_MODEL);
        // The write moves the session; the next read puts the model in force on ymir's agent.
        try testing.expect(runner.backend == .ymir);
        fixture.out.clearRetainingCapacity();
        try runner.handle_line(MODEL_LIST);
        try testing.expect(runner.backend == .ymir);
        try testing.expect(backend_agent.backend == .ymir);
        try testing.expect(!fixture.claude.live);
        try testing.expectEqualStrings(SUBSCRIPTION_MODEL, fake.fake.model.items);
        // Claude Code was never given a model: no set_model went to the child.
        try testing.expectEqualStrings("", fixture.claude.model.items);
        var buffer: [4096]u8 = undefined;
        try testing.expectEqual(@as(usize, 0), count(controls(&fixture, &buffer), "set_model"));
        try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"para" ++
            "ms\":{\"session\":\"s_1\",\"input\":{\"text\":\"hi\"}}}");
        try run_turn(&runner);
        const lines = fixture.out.written();
        try testing.expect(count(lines, "\"text\":\"fake reply: hi\"") >= 1);
        try testing.expectEqual(@as(usize, 0), count(lines, "fake claude"));
        // The turn started no new child.
        try testing.expect(!fixture.claude.live);
    }
    // The stored backend row keeps the move: a reopen that names claude-code runs ymir.
    var reopened = try fixture.open_agent(fake.agent(), .@"claude-code", null);
    defer reopened.close();
    try testing.expect(reopened.backend == .ymir);
}

const SESSION_READ = "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"session/read\",\"params\":" ++
    "{\"session\":\"s_1\"}}";

/// Reads the cold session (model/list, session/read) and expects that it kept Claude Code:
/// the child runs, the stored row and the agent name claude-code, and no set_model went out.
fn expect_kept(
    fixture: *Fixture,
    runner: *Runner,
    backend_agent: *claude_module.BackendAgent,
) !void {
    try runner.handle_line(MODEL_LIST);
    try runner.handle_line(SESSION_READ);
    try testing.expect(runner.backend == .@"claude-code");
    try testing.expect(backend_agent.backend == .@"claude-code");
    try testing.expect(fixture.claude.live);
    try testing.expectEqualStrings("", fixture.claude.model.items);
    var buffer: [4096]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), count(controls(fixture, &buffer), "set_model"));
}

test "runner claude: subscription invalid: a model the subscription does not list moves nothing" {
    // skip: requires POSIX (not supported on Windows).
    if (SKIP) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init("FAKE_CLAUDE_MODE=reply", null);
    defer fixture.deinit();
    var fake: ScriptedNative = .{ .fake = .init(testing.allocator) };
    defer fake.fake.deinit();
    var backend_agent: claude_module.BackendAgent = .{
        .native = fake.agent(),
        .claude = &fixture.claude,
    };
    const session_file = try std.fs.path.join(testing.allocator, &.{ fixture.root, "s.json" });
    defer testing.allocator.free(session_file);
    var runner = try open_movable(&fixture, &backend_agent, session_file, null);
    defer runner.close();
    try write_model(&runner, "claude-subscription/claude-bogus-9");
    try expect_kept(&fixture, &runner, &backend_agent);
    // Still cold: the list still offers the subscription's models.
    fixture.out.clearRetainingCapacity();
    try runner.handle_line(MODEL_LIST);
    try testing.expect(count(fixture.out.written(), "\"provider\":\"claude-subscription\"") > 0);
}

test "runner claude: subscription inherited: a project settings model moves nothing at a read" {
    // skip: requires POSIX (not supported on Windows).
    if (SKIP) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init("FAKE_CLAUDE_MODE=reply", null);
    defer fixture.deinit();
    var fake: ScriptedNative = .{ .fake = .init(testing.allocator) };
    defer fake.fake.deinit();
    var backend_agent: claude_module.BackendAgent = .{
        .native = fake.agent(),
        .claude = &fixture.claude,
    };
    try fixture.tmp.dir.writeFile(testing.io, .{
        .sub_path = "local.json",
        .data = "{\"model\":\"" ++ SUBSCRIPTION_MODEL ++ "\"}",
    });
    const local = try std.fs.path.join(testing.allocator, &.{ fixture.root, "local.json" });
    defer testing.allocator.free(local);
    const session_file = try std.fs.path.join(testing.allocator, &.{ fixture.root, "s.json" });
    defer testing.allocator.free(session_file);
    var runner = try open_movable(&fixture, &backend_agent, session_file, local);
    defer runner.close();
    try expect_kept(&fixture, &runner, &backend_agent);
}

test "runner claude: subscription refused: after the first turn a pick keeps Claude Code" {
    // skip: requires POSIX (not supported on Windows).
    if (SKIP) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init("FAKE_CLAUDE_MODE=reply", null);
    defer fixture.deinit();
    var fake: ScriptedNative = .{ .fake = .init(testing.allocator) };
    defer fake.fake.deinit();
    var backend_agent: claude_module.BackendAgent = .{
        .native = fake.agent(),
        .claude = &fixture.claude,
    };
    const session_file = try std.fs.path.join(testing.allocator, &.{ fixture.root, "s.json" });
    defer testing.allocator.free(session_file);
    var runner = try open_movable(&fixture, &backend_agent, session_file, null);
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"hi\"}}}");
    try run_turn(&runner);
    try testing.expect(count(fixture.out.written(), "\"text\":\"fake claude: hi\"") >= 1);
    try write_model(&runner, SUBSCRIPTION_MODEL);
    fixture.out.clearRetainingCapacity();
    try runner.handle_line(MODEL_LIST);
    try testing.expectEqual(@as(usize, 0), count(fixture.out.written(), "claude-subscription"));
    try testing.expect(runner.backend == .@"claude-code");
    try testing.expect(backend_agent.backend == .@"claude-code");
    try testing.expect(fixture.claude.live);
    try testing.expectEqualStrings("", fake.fake.model.items);
    // A Claude Code model after it sends one set_model: the subscription model sent none.
    try write_model(&runner, "claude-code/opus");
    try runner.handle_line(MODEL_LIST);
    var buffer: [4096]u8 = undefined;
    var steps: u32 = 0;
    while (count(controls(&fixture, &buffer), "set_model") == 0) : (steps += 1) {
        if (steps >= STEPS_MAX) return error.TestUnexpectedResult;
        try wait_step();
    }
    try testing.expectEqual(@as(usize, 1), count(controls(&fixture, &buffer), "set_model"));
    try testing.expectEqualStrings("opus", fixture.claude.model.items);
}

test "runner claude: open: the child starts at the session's open, and the first prompt goes to it" {
    // skip: requires POSIX (not supported on Windows).
    if (SKIP) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init("FAKE_CLAUDE_MODE=reply", null);
    defer fixture.deinit();
    var fake: agent_module.FakeAgent = .init(testing.allocator);
    defer fake.deinit();
    var backend_agent: claude_module.BackendAgent = .{
        .native = fake.agent(),
        .claude = &fixture.claude,
    };
    var runner = try fixture.open_agent(backend_agent.agent(), .@"claude-code", null);
    defer runner.close();
    backend_agent.backend = runner.backend;
    try backend_agent.refresh();
    try testing.expect(fixture.claude.live);
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"hi\"}}}");
    try run_turn(&runner);
    try testing.expect(count(fixture.out.written(), "\"text\":\"fake claude: hi\"") >= 1);
    try testing.expectEqual(@as(usize, 1), starts(&fixture));
}

test "runner claude: open missing: when the prompt's new start fails too, the prompt fails with its text" {
    // skip: requires POSIX (not supported on Windows).
    if (SKIP) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init("FAKE_CLAUDE_MODE=reply", "claude");
    defer fixture.deinit();
    try fixture.claude.open();
    try testing.expect(!fixture.claude.live);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings(
        claude_module.MISSING_TEXT,
        try agent_turn(&fixture.claude, arena_state.allocator(), "hi"),
    );
}

test "runner claude: open retry: after a start failure at the open, the next prompt starts the child again" {
    // skip: requires POSIX (not supported on Windows).
    if (SKIP) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init("FAKE_CLAUDE_MODE=reply", "claude");
    defer fixture.deinit();
    try fixture.claude.open();
    try testing.expect(!fixture.claude.live);
    // The program is there now: the prompt's new start succeeds.
    fixture.claude.config.exe = fixture.exe;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings(
        "fake claude: hi",
        try agent_turn(&fixture.claude, arena_state.allocator(), "hi"),
    );
}

test "runner claude: cancel: the interrupt request ends Claude's turn and the same child takes the next prompt" {
    // skip: requires POSIX (not supported on Windows).
    if (SKIP) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init("FAKE_CLAUDE_MODE=slow", null);
    defer fixture.deinit();
    var runner = try fixture.open(.@"claude-code");
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"work slowly\"}}}");
    try run_until(&runner, &fixture, "WORKING_1");
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/interrupt\",\"params" ++
        "\":{\"session\":\"s_1\"}}");
    try testing.expect(fixture.claude.live);
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"quick again\"}}}");
    try run_turn(&runner);
    const lines = fixture.out.written();
    // The interrupted turn's error result is dropped: the next turn gets its own reply.
    try testing.expectEqual(@as(usize, 1), count(lines, "{\"status\":\"interrupted\""));
    try testing.expectEqual(@as(usize, 1), count(
        lines,
        "\"data\":{\"text\":\"fake claude: quick again\"}",
    ));
    try testing.expectEqual(@as(usize, 0), count(lines, "error_during_execution"));
    try testing.expectEqual(@as(usize, 1), starts(&fixture));
}

test "runner claude: cancel wait: a child that does not end its turn within the wait is ended, and a new child takes the next prompt" {
    // skip: requires POSIX (not supported on Windows).
    if (SKIP) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init("FAKE_CLAUDE_MODE=slow", null);
    defer fixture.deinit();
    fixture.claude.config.interrupt_wait_ms = 200;
    var runner = try fixture.open(.@"claude-code");
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"work slowly\"}}}");
    try run_until(&runner, &fixture, "WORKING_1");
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"DEAF now\"},\"mode\":\"steer\"}}");
    try run_until_steer(&runner, &fixture, "DEAF now");
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"turn/interrupt\",\"params" ++
        "\":{\"session\":\"s_1\"}}");
    try testing.expect(fixture.claude.live);
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"quick again\"}}}");
    try run_turn(&runner);
    try testing.expectEqual(@as(usize, 1), count(
        fixture.out.written(),
        "\"data\":{\"text\":\"fake claude: quick again\"}",
    ));
    try testing.expectEqual(@as(usize, 2), starts(&fixture));
}

test "runner claude: crash warnings: each steer the ended child did not answer gets one notify notice" {
    // skip: requires POSIX (not supported on Windows).
    if (SKIP) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init("FAKE_CLAUDE_MODE=slow", null);
    defer fixture.deinit();
    var runner = try fixture.open(.@"claude-code");
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"work slowly\"}}}");
    try run_until(&runner, &fixture, "WORKING_1");
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"first steer\"},\"mode\":\"steer\"}}");
    try run_until_steer(&runner, &fixture, "first steer");
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"DIE steer\"},\"mode\":\"steer\"}}");
    try run_turn(&runner);
    const lines = fixture.out.written();
    try testing.expectEqual(@as(usize, 1), count(lines, "\"data\":" ++
        "{\"level\":\"warning\",\"text\":\"Claude Code ended before it read this message; send " ++
        "it again: first steer\",\"code\":\"notify\"}"));
    try testing.expectEqual(@as(usize, 1), count(lines, "\"data\":" ++
        "{\"level\":\"warning\",\"text\":\"Claude Code ended before it read this message; send " ++
        "it again: DIE steer\",\"code\":\"notify\"}"));
    try testing.expectEqual(@as(usize, 2), count(lines, "\"kind\":\"notice\""));
    try testing.expectEqual(@as(usize, 0), count(
        lines,
        "\"status_line\":\"Claude Code ended before it read",
    ));
    try testing.expectEqual(@as(usize, 1), count(lines, "{\"status\":\"interrupted\""));
}

// reference: src/agent/claude.odin:204 (a0301b53d): the init line only sets the session id and
// the model; Claude Code prints it after the first user line, so the prompt cannot wait for it.
test "runner claude: driver sends the first prompt before the init line" {
    // skip: requires POSIX (not supported on Windows).
    if (SKIP) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init("FAKE_CLAUDE_MODE=reply", null);
    defer fixture.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var driver = BackendDriver.init(testing.allocator, testing.io, fixture.clock.clock(), .{
        .product = .@"claude-code",
        .cwd = fixture.root,
        .home = fixture.root,
        .ymir_home = fixture.root,
        .runner_env = &fixture.env,
        .path_override = fixture.exe,
    });
    defer driver.deinit();
    try driver.open();
    const agent = driver.agent();
    try agent.prompt(.{ .text = "hi" });
    try testing.expectEqualStrings(
        "fake claude: hi",
        try agent_rest(agent, arena_state.allocator()),
    );
    // The second turn gets a second init line: it changes no state.
    try agent.prompt(.{ .text = "again" });
    try testing.expectEqualStrings(
        "fake claude: again",
        try agent_rest(agent, arena_state.allocator()),
    );
}

test "runner claude: answered steers: a steer whose result came keeps no warning" {
    // skip: requires POSIX (not supported on Windows).
    if (SKIP) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init("FAKE_CLAUDE_MODE=reply", null);
    defer fixture.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const agent = fixture.claude.agent();
    try agent.prompt(.{ .text = "hi" });
    try testing.expect(try agent.steer(.{ .text = "more" }));
    try testing.expectEqual(@as(u32, 1), fixture.claude.steer_count);
    // The fake answers the prompt, then the steer: the turn ends after both results.
    try testing.expectEqualStrings(
        "fake claude: hifake claude: more",
        try agent_rest(agent, arena_state.allocator()),
    );
    try testing.expectEqual(@as(u32, 0), fixture.claude.steer_count);
}
