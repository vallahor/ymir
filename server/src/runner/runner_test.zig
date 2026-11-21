//! Tests of the session runner: ready line, a fake turn, seq after reopen, the writer lock,
//! a stale turn, the queue limit, replay and snapshot after a turn, unsupported methods and
//! the working folder of `session_start`.

const std = @import("std");
const testing = std.testing;
const runner_module = @import("runner.zig");
const Runner = runner_module.Runner;
const FakeAgent = @import("agent.zig").FakeAgent;
const session = @import("../session/session.zig");
const protocol = @import("../wire/protocol.zig");
const FakeClock = @import("../clock.zig").FakeClock;
const policy_gate = @import("../policy/gate.zig");
const Policy = @import("../policy/layers.zig").Policy;

const T0: i64 = 1767323100000;
const STEPS_MAX = 1000;

const Fixture = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    clock: FakeClock = .{ .wall = T0 },
    fake: FakeAgent,
    out: std.Io.Writer.Allocating,

    fn init() !*Fixture {
        const fixture = try testing.allocator.create(Fixture);
        errdefer testing.allocator.destroy(fixture);
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        fixture.* = .{
            .tmp = tmp,
            .root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator),
            .fake = .init(testing.allocator),
            .out = .init(testing.allocator),
        };
        return fixture;
    }

    fn deinit(fixture: *Fixture) void {
        fixture.out.deinit();
        fixture.fake.deinit();
        testing.allocator.free(fixture.root);
        fixture.tmp.cleanup();
        testing.allocator.destroy(fixture);
    }

    /// `settings`: the project's local settings file.
    fn options(fixture: *Fixture, launch: []const u8, settings: ?[]const u8) runner_module.Options {
        return .{
            .root = fixture.root,
            .session = "s_1",
            .launch_folder = launch,
            .settings_files = .{ .local = settings },
            .agent = fixture.fake.agent(),
            .clock = fixture.clock.clock(),
            .lock_wait_ms = 0,
        };
    }

    fn open(fixture: *Fixture) !Runner {
        return Runner.open(testing.allocator, testing.io, &fixture.out.writer, fixture.options(fixture.root, null));
    }

    /// The output so far; the next call starts empty.
    fn take(fixture: *Fixture) ![]u8 {
        const text = try testing.allocator.dupe(u8, fixture.out.written());
        fixture.out.clearRetainingCapacity();
        return text;
    }

    fn db_path(fixture: *Fixture) ![:0]u8 {
        return session.db_path(testing.allocator, fixture.root, "s_1");
    }
};

fn run_turn(runner: *Runner) !void {
    var steps: u32 = 0;
    while (runner.wants_step()) : (steps += 1) {
        if (steps >= STEPS_MAX) return error.TestUnexpectedResult;
        try runner.step();
    }
}

fn count(text: []const u8, needle: []const u8) usize {
    return std.mem.count(u8, text, needle);
}

test "runner: ready line, one fake turn, seq goes on after a reopen" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    {
        var runner = try fixture.open();
        defer runner.close();
        try runner.write_ready();
        const ready = try fixture.take();
        defer testing.allocator.free(ready);
        try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"method\":\"runner/ready\",\"params\":{\"session\":\"s_1\",\"last_seq\":0}}\n", ready);

        try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{\"session\":\"s_1\",\"input\":{\"text\":\"hi\"}}}");
        try testing.expect(runner.busy());
        try run_turn(&runner);
        const lines = try fixture.take();
        defer testing.allocator.free(lines);
        try testing.expectEqual(@as(usize, 1), count(lines, "\"type\":\"turn.started\""));
        try testing.expectEqual(@as(usize, 2), count(lines, "\"type\":\"item.started\""));
        try testing.expectEqual(@as(usize, 2), count(lines, "\"type\":\"item.completed\""));
        try testing.expectEqual(@as(usize, 1), count(lines, "\"type\":\"item.delta\""));
        try testing.expectEqual(@as(usize, 1), count(lines, "\"type\":\"turn.completed\""));
        try testing.expectEqual(@as(usize, 1), count(lines, "\"status\":\"completed\",\"usage\""));
        try testing.expectEqual(@as(usize, 1), count(lines, "\"id\":1,\"result\":"));
        try testing.expect(count(lines, "fake reply: hi") >= 2);
        // Seven durable events have a seq; the delta and the three statuses have none.
        try testing.expectEqual(@as(usize, 7), count(lines, "\"params\":{\"seq\":"));
        try testing.expectEqual(@as(usize, 1), count(lines, "\"type\":\"queue.updated\""));
        try testing.expectEqual(@as(usize, 1), count(lines, "\"data\":{\"busy\":true}"));
        try testing.expectEqual(@as(usize, 1), count(lines, "\"data\":{\"busy\":false}"));
        try testing.expectEqual(@as(usize, 1), count(lines, "\"data\":{\"busy\":true,\"x-ymir/running\":false}"));
        // Both events of the user message carry the completed item.
        try testing.expectEqual(@as(usize, 2), count(lines, "\"status\":\"completed\",\"at\":\"2026-01-02T03:05:00.000Z\",\"data\":{\"text\":\"hi\",\"mode\":\"steer\",\"client\":\"local\"}"));
        try testing.expectEqual(@as(i64, 7), runner.last_seq());
        try testing.expect(!runner.busy());
    }
    {
        var runner = try fixture.open();
        defer runner.close();
        try testing.expectEqual(@as(i64, 7), runner.last_seq());
        try testing.expectEqual(@as(i64, 1), runner.turns);
        try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/start\",\"params\":{\"session\":\"s_1\",\"input\":{\"text\":\"again\"}}}");
        try run_turn(&runner);
        try testing.expectEqual(@as(i64, 14), runner.last_seq());
        const lines = try fixture.take();
        defer testing.allocator.free(lines);
        try testing.expectEqual(@as(usize, 1), count(lines, "\"params\":{\"seq\":8,"));
    }
}

test "runner: a second runner is busy while the first holds the writer lock" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var first = try fixture.open();
    try testing.expectError(error.Busy, fixture.open());
    first.close();
    var second = try fixture.open();
    second.close();

    var buffer: [256]u8 = undefined;
    try testing.expectEqualStrings(
        "session s_1 is busy: another ymir process (pid 42) writes its session.db",
        runner_module.open_error_text(&buffer, "s_1", error.Busy, 42),
    );
    try testing.expectEqualStrings(
        "the session runner did not open: Session",
        runner_module.open_error_text(&buffer, "s_1", error.Session, 0),
    );
    var failed: std.Io.Writer.Allocating = .init(testing.allocator);
    defer failed.deinit();
    try runner_module.write_failed(&failed.writer, "s_1", "no");
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"method\":\"runner/failed\",\"params\":{\"session\":\"s_1\",\"message\":\"no\"}}\n", failed.written());
}

test "runner: a stale turn ends as interrupted when the runner opens" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    {
        var runner = try fixture.open();
        try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{\"session\":\"s_1\",\"input\":{\"text\":\"hi\"}}}");
        // The process ends with the turn open: no close, only the lock goes.
        try testing.expect(runner.busy());
        runner.turn.clearRetainingCapacity();
        runner.close();
    }
    const path = try fixture.db_path();
    defer testing.allocator.free(path);
    try testing.expect(try session.last_turn_running(path));
    fixture.out.clearRetainingCapacity();
    var runner = try fixture.open();
    defer runner.close();
    const lines = try fixture.take();
    defer testing.allocator.free(lines);
    try testing.expectEqual(@as(usize, 1), count(lines, "\"type\":\"turn.completed\""));
    try testing.expectEqual(@as(usize, 1), count(lines, "\"status\":\"interrupted\""));
    try testing.expect(!(try session.last_turn_running(path)));
}

test "runner: the queue holds QUEUE_MAX prompts, then turn/start is overloaded" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var runner = try fixture.open();
    defer runner.close();
    var buffer: [256]u8 = undefined;
    var id: u32 = 1;
    while (id <= runner_module.QUEUE_MAX + 1) : (id += 1) {
        const line = try std.fmt.bufPrint(&buffer, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"turn/start\",\"params\":{{\"session\":\"s_1\",\"input\":{{\"text\":\"p{d}\"}},\"mode\":\"queue\"}}}}", .{ id, id });
        try runner.handle_line(line);
    }
    try testing.expectEqual(@as(usize, runner_module.QUEUE_MAX), runner.queue.len());
    const line = try std.fmt.bufPrint(&buffer, "{{\"jsonrpc\":\"2.0\",\"id\":99,\"method\":\"turn/start\",\"params\":{{\"session\":\"s_1\",\"input\":{{\"text\":\"over\"}}}}}}", .{});
    try runner.handle_line(line);
    const lines = try fixture.take();
    defer testing.allocator.free(lines);
    try testing.expectEqual(@as(usize, runner_module.QUEUE_MAX), count(lines, "\"queued\":true"));
    try testing.expectEqual(@as(usize, 1), count(lines, "\"id\":99,\"error\":"));
    try testing.expectEqual(@as(usize, 1), count(lines, "overloaded"));
    try testing.expectEqual(@as(usize, runner_module.QUEUE_MAX), runner.queue.len());

    // queue/clear withdraws them all; the turn then ends without a next one.
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":100,\"method\":\"queue/clear\",\"params\":{\"session\":\"s_1\"}}");
    try testing.expectEqual(@as(usize, 0), runner.queue.len());
    try run_turn(&runner);
    try testing.expect(!runner.busy());
}

test "runner: replay after a turn sends the stored lines; the snapshot reads idle" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var runner = try fixture.open();
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{\"session\":\"s_1\",\"input\":{\"text\":\"hello there, a longer prompt\"}}}");
    try run_turn(&runner);
    const lines = try fixture.take();
    defer testing.allocator.free(lines);
    const path = try fixture.db_path();
    defer testing.allocator.free(path);

    var replay = try session.read_subscribe(testing.allocator, .{ .db_path = path, .session = "s_1", .project_id = "", .after_seq = 0 });
    defer replay.deinit(testing.allocator);
    try testing.expectEqual(session.Failure.none, replay.failure);
    try testing.expect(!replay.more);
    try testing.expectEqual(runner.last_seq(), replay.last_seq);
    try testing.expectEqual(@as(usize, @intCast(runner.last_seq())), replay.events.len);
    // Each replayed line is byte for byte the line the runner wrote.
    for (replay.events) |stored| {
        try testing.expect(std.mem.indexOf(u8, lines, stored.line) != null);
    }

    var tail = try session.read_subscribe(testing.allocator, .{ .db_path = path, .session = "s_1", .project_id = "", .after_seq = runner.last_seq() - 1 });
    defer tail.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), tail.events.len);
    try testing.expect(std.mem.indexOf(u8, tail.events[0].line, "\"type\":\"turn.completed\"") != null);

    var snapshot = try session.read_subscribe(testing.allocator, .{ .db_path = path, .session = "s_1", .project_id = "", .runner_ready = true });
    defer snapshot.deinit(testing.allocator);
    try testing.expectEqual(session.Failure.none, snapshot.failure);
    try testing.expect(std.mem.indexOf(u8, snapshot.snapshot, "\"status\":\"idle\"") != null);
    try testing.expect(std.mem.indexOf(u8, snapshot.snapshot, "\"kind\":\"agent_message\"") != null);
}

test "runner: a method that the runner does not serve answers unsupported" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var runner = try fixture.open();
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"session/subscribe\",\"params\":{\"session\":\"s_1\"}}");
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"no/such\",\"params\":{}}");
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"session/stats\",\"params\":{\"session\":\"s_1\"}}");
    const lines = try fixture.take();
    defer testing.allocator.free(lines);
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, lines, "\n"), '\n');
    const first = it.next().?;
    try testing.expect(std.mem.indexOf(u8, first, "\"id\":5,\"error\":") != null);
    try testing.expect(std.mem.indexOf(u8, first, "unsupported") != null);
    const second = it.next().?;
    try testing.expect(std.mem.indexOf(u8, second, "\"id\":6,\"error\":") != null);
    try testing.expect(std.mem.indexOf(u8, second, "-32601") != null);
    const third = it.next().?;
    try testing.expect(std.mem.indexOf(u8, third, "\"id\":7,\"result\":{") != null);
    try testing.expect(it.next() == null);
}

/// A runner whose fake agent writes `out.txt` through the policy in ask mode.
fn approval_runner(fixture: *Fixture, gate: *policy_gate.PolicyGate) !Runner {
    fixture.fake.tool = .{ .id = "c1", .name = "write", .args = "{\"path\":\"out.txt\",\"content\":\"APPROVED\"}" };
    fixture.fake.gate = gate.agent_gate();
    const runner = try fixture.open();
    gate.db = runner.writer.db;
    return runner;
}

fn ask_gate(fixture: *Fixture) !policy_gate.PolicyGate {
    var policy = try Policy.load(testing.allocator, &.{}, .{ .project = fixture.root, .workspace = fixture.root });
    policy.mode = .ask;
    return .init(testing.allocator, policy, .main, fixture.clock.clock());
}

fn answer_of(db_path: [:0]const u8) ![2][]u8 {
    var db = try @import("../store/sqlite.zig").Db.open(db_path, .read_only);
    defer db.close();
    var statement = try db.prepare("SELECT decision, answer, answered_by FROM policy_event");
    defer statement.finalize();
    if (!try statement.step()) return error.TestUnexpectedResult;
    const answer = try testing.allocator.dupe(u8, statement.column_text(1));
    errdefer testing.allocator.free(answer);
    const by = try testing.allocator.dupe(u8, statement.column_text(2));
    try testing.expectEqualStrings("ask", statement.column_text(0));
    try testing.expect(!try statement.step());
    return .{ answer, by };
}

test "runner: an ask opens request/approval; the first answer resolves it, a late one gets conflict" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var gate = try ask_gate(fixture);
    defer gate.deinit();
    var runner = try approval_runner(fixture, &gate);
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{\"session\":\"s_1\",\"input\":{\"text\":\"write out.txt\"}}}");
    try run_turn(&runner);
    // The turn waits on the card.
    try testing.expect(runner.busy());
    try testing.expect(!runner.wants_step());
    const opened = try fixture.take();
    defer testing.allocator.free(opened);
    try testing.expectEqual(@as(usize, 1), count(opened, "\"type\":\"request.opened\""));
    try testing.expectEqual(@as(usize, 1), count(opened, "\"id\":1,\"method\":\"request/approval\""));
    // request.opened and request/approval carry the same request.
    // The mode's card: the tool in the title, the path as message and reason, once or deny.
    try testing.expectEqual(@as(usize, 2), count(opened, "\"kind\":\"tool\",\"reason\":\"out.txt\",\"title\":\"Allow write?\",\"message\":\"out.txt\",\"available_decisions\":[\"once\",\"deny\"]"));
    try testing.expectEqual(@as(usize, 0), count(opened, "\"type\":\"turn.completed\""));
    const request = try testing.allocator.dupe(u8, runner.open_request());
    defer testing.allocator.free(request);

    // The host's reply: the first client answer with its author.
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"decision\":\"once\",\"author\":{\"id\":\"u_b\",\"name\":\"B\",\"via\":\"local\"}}}");
    try testing.expectEqualStrings("", runner.open_request());
    try run_turn(&runner);
    const resolved = try fixture.take();
    defer testing.allocator.free(resolved);
    try testing.expectEqual(@as(usize, 1), count(resolved, "\"type\":\"request.resolved\""));
    try testing.expectEqual(@as(usize, 1), count(resolved, "\"decision\":\"once\",\"author\":{\"id\":\"u_b\""));
    try testing.expect(count(resolved, "fake tool ran: write") >= 1);
    try testing.expectEqual(@as(usize, 1), count(resolved, "\"type\":\"turn.completed\""));

    // A late request/respond gets conflict; an unknown request gets not_found.
    var buffer: [256]u8 = undefined;
    try runner.handle_line(try std.fmt.bufPrint(&buffer, "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"request/respond\",\"params\":{{\"session\":\"s_1\",\"request\":\"{s}\",\"decision\":\"deny\"}}}}", .{request}));
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"request/respond\",\"params\":{\"session\":\"s_1\",\"request\":\"rq_none\",\"decision\":\"deny\"}}");
    const late = try fixture.take();
    defer testing.allocator.free(late);
    try testing.expectEqual(@as(usize, 1), count(late, "\"id\":2,\"error\":"));
    try testing.expectEqual(@as(usize, 1), count(late, "conflict"));
    try testing.expectEqual(@as(usize, 1), count(late, "\"id\":3,\"error\":"));

    // One audit row: the ask, with its answer and who gave it.
    const path = try fixture.db_path();
    defer testing.allocator.free(path);
    const row = try answer_of(path);
    defer for (row) |text| testing.allocator.free(text);
    try testing.expectEqualStrings("allow_once", row[0]);
    try testing.expectEqualStrings("u_b", row[1]);
}

test "runner: request/respond deny refuses the call; an interrupt cancels an open request" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var gate = try ask_gate(fixture);
    defer gate.deinit();
    var runner = try approval_runner(fixture, &gate);
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{\"session\":\"s_1\",\"input\":{\"text\":\"go\"}}}");
    try run_turn(&runner);
    // The mode's card offers no grant: a session answer is refused and the card stays open.
    try respond(&runner, 5, "session");
    try testing.expect(runner.open_request().len > 0);
    var buffer: [256]u8 = undefined;
    try runner.handle_line(try std.fmt.bufPrint(&buffer, "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"request/respond\",\"params\":{{\"session\":\"s_1\",\"request\":\"{s}\",\"decision\":\"deny\"}}}}", .{runner.open_request()}));
    try run_turn(&runner);
    const denied = try fixture.take();
    defer testing.allocator.free(denied);
    try testing.expectEqual(@as(usize, 1), count(denied, "\"id\":5,\"error\":{\"code\":-32602"));
    try testing.expectEqual(@as(usize, 1), count(denied, "\"id\":2,\"result\":{\"seq\":"));
    try testing.expect(count(denied, "fake tool refused: the user denied it") >= 1);

    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"turn/start\",\"params\":{\"session\":\"s_1\",\"input\":{\"text\":\"again\"}}}");
    try run_turn(&runner);
    try testing.expect(runner.open_request().len > 0);
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"turn/interrupt\",\"params\":{\"session\":\"s_1\"}}");
    const cancelled = try fixture.take();
    defer testing.allocator.free(cancelled);
    try testing.expectEqual(@as(usize, 1), count(cancelled, "\"decision\":\"cancel\""));
    try testing.expectEqual(@as(usize, 1), count(cancelled, "\"status\":\"interrupted\""));
    try testing.expect(!runner.busy());
    try testing.expectEqualStrings("", runner.open_request());
}

fn respond(runner: *Runner, id: u32, decision: []const u8) !void {
    var buffer: [256]u8 = undefined;
    try runner.handle_line(try std.fmt.bufPrint(&buffer, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"request/respond\",\"params\":{{\"session\":\"s_1\",\"request\":\"{s}\",\"decision\":\"{s}\"}}}}", .{ id, runner.open_request(), decision }));
}

/// A `request/respond` whose decision is the JSON `decision`.
fn respond_json(runner: *Runner, id: u32, decision: []const u8) !void {
    var buffer: [256]u8 = undefined;
    try runner.handle_line(try std.fmt.bufPrint(&buffer, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"request/respond\",\"params\":{{\"session\":\"s_1\",\"request\":\"{s}\",\"decision\":{s}}}}}", .{ id, runner.open_request(), decision }));
}

fn start_turn(runner: *Runner, id: u32) !void {
    var buffer: [160]u8 = undefined;
    try runner.handle_line(try std.fmt.bufPrint(&buffer, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"turn/start\",\"params\":{{\"session\":\"s_1\",\"input\":{{\"text\":\"go\"}}}}}}", .{id}));
    try run_turn(runner);
}

test "runner: an allow_session answer leaves that action out of the next refusal and the next card" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const policy = try Policy.load(testing.allocator, &.{"{\"rules\":[{\"ask\":\"exec git push *\"},{\"ask\":\"exec npm publish *\"},{\"deny\":\"exec rm *\"}]}"}, .{ .project = fixture.root, .workspace = fixture.root });
    var gate: policy_gate.PolicyGate = .init(testing.allocator, policy, .main, fixture.clock.clock());
    defer gate.deinit();
    fixture.fake.gate = gate.agent_gate();
    fixture.fake.tool = .{ .id = "c1", .name = "bash", .args = "{\"command\":\"git push\"}" };
    const session_file = try std.fs.path.join(testing.allocator, &.{ fixture.root, "session.json" });
    defer testing.allocator.free(session_file);
    var options = fixture.options(fixture.root, null);
    options.settings_files.session = session_file;
    options.grants = gate.grant_sink();
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();
    gate.db = runner.writer.db;

    // The rule's card is a select; the answer "Allow for this session": the call runs and
    // the grant is stored.
    try start_turn(&runner, 1);
    try testing.expect(runner.open_request().len > 0);
    try respond_json(&runner, 2, "{\"value\":\"Allow for this session\"}");
    try run_turn(&runner);
    const granted = try fixture.take();
    defer testing.allocator.free(granted);
    try testing.expectEqual(@as(usize, 1), count(granted, "\"method\":\"request/dialog\""));
    try testing.expectEqual(@as(usize, 0), count(granted, "\"method\":\"request/approval\""));
    // The answer is matched by its label: the four labels are exact, in this order.
    try testing.expectEqual(@as(usize, 2), count(granted, "\"kind\":\"select\",\"title\":\"Allow bash?\\n\\ngit push\\n\\nThe global policy asks: ask exec git push *\",\"options\":[\"Allow once\",\"Allow for this session\",\"Always in this project\",\"Deny\"]"));
    try testing.expectEqual(@as(usize, 1), count(granted, "\"decision\":{\"value\":\"Allow for this session\"}"));
    try testing.expect(count(granted, "fake tool ran: bash") >= 1);
    try testing.expectEqual(@as(usize, 1), count(granted, "\"type\":\"settings.updated\""));
    const stored = try std.Io.Dir.cwd().readFileAlloc(testing.io, session_file, testing.allocator, .limited(4096));
    defer testing.allocator.free(stored);
    try testing.expect(std.mem.find(u8, stored, "\"policy_grants\"") != null);
    try testing.expect(std.mem.find(u8, stored, "\"exec git push\"") != null);

    // The same call again: no card.
    try start_turn(&runner, 3);
    const again = try fixture.take();
    defer testing.allocator.free(again);
    try testing.expectEqual(@as(usize, 0), count(again, "\"type\":\"request.opened\""));
    try testing.expect(count(again, "fake tool ran: bash") >= 1);

    // The next card names only the other asked action.
    fixture.fake.tool = .{ .id = "c1", .name = "bash", .args = "{\"command\":\"git push && npm publish\"}" };
    try start_turn(&runner, 4);
    const card = try fixture.take();
    defer testing.allocator.free(card);
    try testing.expectEqual(@as(usize, 1), count(card, "\"type\":\"request.opened\""));
    try testing.expectEqual(@as(usize, 2), count(card, "The global policy asks: ask exec npm publish *"));
    try testing.expectEqual(@as(usize, 0), count(card, "asks: ask exec git push"));
    // The host's reply to the select: Deny.
    var reply_buffer: [96]u8 = undefined;
    try runner.handle_line(try std.fmt.bufPrint(&reply_buffer, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"value\":\"Deny\"}}}}", .{runner.approval_rpc}));
    try run_turn(&runner);
    const refused_card = try fixture.take();
    defer testing.allocator.free(refused_card);
    try testing.expectEqual(@as(usize, 1), count(refused_card, "\"decision\":{\"value\":\"Deny\"}"));
    try testing.expect(count(refused_card, "fake tool refused: the user denied it") >= 1);

    // The next refusal names the deny rule and leaves the granted action out.
    fixture.fake.tool = .{ .id = "c1", .name = "bash", .args = "{\"command\":\"rm a; git push\"}" };
    try start_turn(&runner, 6);
    const refused = try fixture.take();
    defer testing.allocator.free(refused);
    try testing.expect(count(refused, "deny exec rm *") >= 1);
    try testing.expectEqual(@as(usize, 0), count(refused, "git push"));
}

test "runner: /ymir-mode writes the session mode, starts no turn and makes the next call ask" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const policy = try Policy.load(testing.allocator, &.{}, .{ .project = fixture.root, .workspace = fixture.root });
    var gate: policy_gate.PolicyGate = .init(testing.allocator, policy, .main, fixture.clock.clock());
    defer gate.deinit();
    const session_file = try std.fs.path.join(testing.allocator, &.{ fixture.root, "session.json" });
    defer testing.allocator.free(session_file);
    fixture.fake.tool = .{ .id = "c1", .name = "write", .args = "{\"path\":\"out.txt\",\"content\":\"APPROVED\"}" };
    fixture.fake.gate = gate.agent_gate();
    var options = fixture.options(fixture.root, null);
    options.settings_files.session = session_file;
    options.mode = gate.mode_sink();
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();

    // Auto: the write runs without a card.
    try start_turn(&runner, 1);
    const auto = try fixture.take();
    defer testing.allocator.free(auto);
    try testing.expectEqual(@as(usize, 0), count(auto, "\"type\":\"request.opened\""));
    try testing.expect(count(auto, "fake tool ran: write") >= 1);

    // An unknown mode: an error, nothing written.
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/start\",\"params\":{\"session\":\"s_1\",\"input\":{\"text\":\"/ymir-mode lax\"}}}");
    const bad = try fixture.take();
    defer testing.allocator.free(bad);
    try testing.expectEqual(@as(usize, 1), count(bad, "\"id\":2,\"error\":"));
    try testing.expectEqual(@as(usize, 1), count(bad, "unknown security mode"));
    try testing.expectEqual(@as(usize, 0), count(bad, "\"type\":"));

    // ask: a session write with item "", no turn and no user item.
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"turn/start\",\"params\":{\"session\":\"s_1\",\"input\":{\"text\":\"/ymir-mode ask\"}}}");
    try testing.expect(!runner.busy());
    const set = try fixture.take();
    defer testing.allocator.free(set);
    try testing.expectEqual(@as(usize, 1), count(set, "\"id\":3,\"result\":{\"item\":\"\",\"queued\":false,\"seq\":"));
    try testing.expectEqual(@as(usize, 1), count(set, "\"type\":\"settings.updated\""));
    try testing.expectEqual(@as(usize, 0), count(set, "\"type\":\"turn.started\""));
    try testing.expectEqual(@as(usize, 0), count(set, "user_message"));
    const stored = try std.Io.Dir.cwd().readFileAlloc(testing.io, session_file, testing.allocator, .limited(4096));
    defer testing.allocator.free(stored);
    try testing.expect(std.mem.find(u8, stored, "\"mode\"") != null);
    try testing.expect(std.mem.find(u8, stored, "\"ask\"") != null);

    // The same write again changes no file and still holds.
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"turn/start\",\"params\":{\"session\":\"s_1\",\"input\":{\"text\":\"/ymir-mode ask\"}}}");
    const again = try fixture.take();
    defer testing.allocator.free(again);
    try testing.expectEqual(@as(usize, 1), count(again, "\"id\":4,\"result\":{\"item\":\"\""));
    try testing.expectEqual(@as(usize, 0), count(again, "\"type\":\"settings.updated\""));

    // The next write asks.
    try start_turn(&runner, 5);
    const card = try fixture.take();
    defer testing.allocator.free(card);
    try testing.expectEqual(@as(usize, 1), count(card, "\"type\":\"request.opened\""));
    try testing.expectEqual(@as(usize, 2), count(card, "\"title\":\"Allow write?\""));
    try respond(&runner, 6, "once");
    try run_turn(&runner);
    try testing.expect(!runner.busy());
}

test "runner: session_start picks the working folder; session/read reports it and the root" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.createDirPath(testing.io, "a/b");
    const launch = try std.fs.path.join(testing.allocator, &.{ fixture.root, "a", "b" });
    defer testing.allocator.free(launch);
    {
        // Default (launch_folder): a new session works where it was started.
        var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, fixture.options(launch, null));
        defer runner.close();
        try testing.expectEqualStrings(launch, runner.work);
        try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/read\",\"params\":{\"session\":\"s_1\"}}");
        const lines = try fixture.take();
        defer testing.allocator.free(lines);
        try testing.expect(std.mem.indexOf(u8, lines, runner_module.WORK_DIR_KEY) != null);
        try testing.expect(std.mem.indexOf(u8, lines, runner_module.PROJECT_ROOT_KEY) != null);
        try testing.expect(std.mem.indexOf(u8, lines, "/a/b\"") != null);
    }
    {
        // A stored session keeps its folder whatever the setting says now.
        try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "settings.json", .data = "{\"session_start\":\"git_root\"}" });
        const settings = try std.fs.path.join(testing.allocator, &.{ fixture.root, "settings.json" });
        defer testing.allocator.free(settings);
        var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, fixture.options(fixture.root, settings));
        defer runner.close();
        try testing.expectEqualStrings(launch, runner.work);

        // A new session with git_root works in the project root.
        var other_options = fixture.options(launch, settings);
        other_options.session = "s_2";
        var other = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, other_options);
        defer other.close();
        try testing.expectEqualStrings(fixture.root, other.work);
    }
    fixture.out.clearRetainingCapacity();
}
