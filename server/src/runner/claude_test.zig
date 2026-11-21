//! Tests of the Claude Code backend with the fake `claude` (server/tests/claude/fake_claude.zig):
//! a turn through the runner, the missing program, a cancel and a crash, the backend names, the
//! policy levers and the session id that the next child resumes.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const claude_module = @import("claude.zig");
const ClaudeAgent = claude_module.ClaudeAgent;
const agent_module = @import("agent.zig");
const Runner = @import("runner.zig").Runner;
const FakeClock = @import("../clock.zig").FakeClock;
const SystemClock = @import("../clock.zig").SystemClock;
const build_options = @import("build_options");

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
        fixture.exe = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, build_options.fake_claude, testing.allocator);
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
        return Runner.open(testing.allocator, testing.io, &fixture.out.writer, .{
            .root = fixture.root,
            .session = "s_1",
            .launch_folder = fixture.root,
            .settings_files = .{},
            .agent = fixture.claude.agent(),
            .clock = fixture.clock.clock(),
            .lock_wait_ms = 0,
            .backend = backend,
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
    try agent.prompt(text);
    return agent_rest(agent, arena);
}

fn agent_rest(agent: agent_module.Agent, arena: std.mem.Allocator) ![]const u8 {
    var texts: std.ArrayList(u8) = .empty;
    var steps: u32 = 0;
    while (steps < STEPS_MAX) : (steps += 1) {
        const output = agent.next() orelse return texts.items;
        switch (output) {
            .message_end => |message| try texts.appendSlice(arena, message),
            .failure => |failure| return arena.dupe(u8, failure),
            .approval => |approval| return std.fmt.allocPrint(arena, "approval {s}", .{approval.call_id}),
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
    if (SKIP) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init("FAKE_CLAUDE_MODE=reply", null);
    defer fixture.deinit();
    var runner = try fixture.open(.claude_code);
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{\"session\":\"s_1\",\"input\":{\"text\":\"hi\"}}}");
    try run_turn(&runner);
    const lines = fixture.out.written();
    // The agent message completes with Claude's text, then the turn completes.
    try testing.expect(count(lines, "\"kind\":\"agent_message\",\"status\":\"completed\"") == 1 and count(lines, "\"data\":{\"text\":\"fake claude: hi\"}") == 1 and count(lines, "\"status\":\"completed\",\"usage\"") == 1);
}

test "runner claude: missing: no claude on PATH fails the turn with the install text" {
    if (SKIP) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init("FAKE_CLAUDE_MODE=reply", "claude");
    defer fixture.deinit();
    var runner = try fixture.open(.claude_code);
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{\"session\":\"s_1\",\"input\":{\"text\":\"hi\"}}}");
    try run_turn(&runner);
    try testing.expect(count(fixture.out.written(), "Claude Code (claude) is not on PATH") >= 1);
}

test "runner claude: backend unknown: a name that is not a backend is an error" {
    try testing.expectError(error.Backend, claude_module.backend_of("foo"));
}

test "runner claude: backend names: the empty name is ymir, claude-code is Claude Code" {
    try testing.expect(try claude_module.backend_of("") == .ymir and try claude_module.backend_of("claude-code") == .claude_code);
}

test "runner claude: backend kept: a session keeps the backend of its first open" {
    if (SKIP) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init("FAKE_CLAUDE_MODE=reply", null);
    defer fixture.deinit();
    {
        var runner = try fixture.open(.claude_code);
        runner.close();
    }
    var runner = try fixture.open(.ymir);
    defer runner.close();
    try testing.expectEqual(claude_module.Backend.claude_code, runner.backend);
}

test "runner claude: steer cancel: the steer reaches Claude and the interrupt ends the turn interrupted" {
    if (SKIP) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init("FAKE_CLAUDE_MODE=slow", null);
    defer fixture.deinit();
    var runner = try fixture.open(.claude_code);
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{\"session\":\"s_1\",\"input\":{\"text\":\"work slowly\"}}}");
    try run_until(&runner, &fixture, "WORKING_1");
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/start\",\"params\":{\"session\":\"s_1\",\"input\":{\"text\":\"use the old parser\"},\"mode\":\"steer\"}}");
    try run_until_steer(&runner, &fixture, "use the old parser");
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"turn/interrupt\",\"params\":{\"session\":\"s_1\"}}");
    const lines = fixture.out.written();
    // Each of the two user items (the prompt, the steer) starts and completes; the turn ends
    // interrupted with no running agent.
    try testing.expect(count(lines, "\"kind\":\"user_message\"") == 4 and count(lines, "{\"status\":\"interrupted\"") == 1 and !runner.busy());
}

test "runner claude: crash steer: Claude's end interrupts the turn and a new Claude takes the next prompt" {
    if (SKIP) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init("FAKE_CLAUDE_MODE=slow", null);
    defer fixture.deinit();
    var runner = try fixture.open(.claude_code);
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{\"session\":\"s_1\",\"input\":{\"text\":\"work slowly\"}}}");
    try run_until(&runner, &fixture, "WORKING_1");
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/start\",\"params\":{\"session\":\"s_1\",\"input\":{\"text\":\"DIE steer\"},\"mode\":\"steer\"}}");
    try run_turn(&runner);
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"turn/start\",\"params\":{\"session\":\"s_1\",\"input\":{\"text\":\"quick again\"}}}");
    try run_turn(&runner);
    const lines = fixture.out.written();
    // The first turn ends interrupted with the end text; the next one completes in a new child.
    try testing.expect(count(lines, "{\"status\":\"interrupted\"") == 1 and count(lines, "Claude Code ended before the turn was done") >= 1 and count(lines, "\"data\":{\"text\":\"fake claude: quick again\"}") == 1);
}
