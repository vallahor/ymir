//! Tests of the session runner: ready line, a fake turn, seq after reopen, the writer lock,
//! a stale turn, the queue limit, replay and snapshot after a turn, unsupported methods and
//! the working folder of `session_start`.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const Runner = @import("runner.zig");
const agent_seam = @import("agent.zig");
const FakeAgent = agent_seam.FakeAgent;
const Agent = agent_seam.Agent;
const session = @import("../session/session.zig");
const protocol = @import("../wire/protocol.zig");
const FakeClock = @import("../clock.zig").FakeClock;
const highlight = @import("../syntax/highlight.zig");
const PolicyGate = @import("../policy/gate.zig");
const Policy = @import("../policy/layers.zig").Policy;
const limit_module = @import("../subagent/limit.zig");
const Procs = @import("../harness/procs.zig");
const Searcher = @import("../search/backends.zig");
const codec = @import("../wire/codec.zig");
const test_options = @import("test_options");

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
    fn options(fixture: *Fixture, launch: []const u8, settings: ?[]const u8) Runner.Options {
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
        return Runner.open(
            testing.allocator,
            testing.io,
            &fixture.out.writer,
            fixture.options(fixture.root, null),
        );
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

const EXPORT_REQUEST = "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"session/export\",\"params\":";

// no reference test: session/export is a Zig wire method (00-phases.md:782)
test "session/export: wire chunks and file preserve the Markdown and result boundary" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var runner = try fixture.open();
    defer runner.close();
    const gpa = testing.allocator;
    const schema = @import("../store/schema.zig");
    const store = @import("../store/store.zig");
    var refusal: store.Refusal = .{};
    try store.ensure(runner.writer.db, schema.in_place.agent_message, &refusal);
    var insert = try runner.writer.db.prepare("INSERT INTO agent_message (at, data) VALUES (1, ?)");
    defer insert.finalize();
    const fill: [3996]u8 = @splat('k');
    const kept = fill ++ "edge";
    const row = "{\"role\":\"toolResult\",\"toolCallId\":\"1\",\"toolName\":\"read\"," ++
        "\"content\":[{\"type\":\"text\",\"text\":\"" ++ kept ++ "DROP\"}]}";
    try insert.bind_text(1, row);
    _ = try insert.step();
    fixture.out.clearRetainingCapacity();
    try runner.handle_line(EXPORT_REQUEST ++ "{\"session\":\"s_1\",\"target\":\"stream\"}}");
    var restored: std.Io.Writer.Allocating = .init(gpa);
    defer restored.deinit();
    var lines = std.mem.tokenizeScalar(u8, fixture.out.written(), '\n');
    var chunks: u32 = 0;
    var more = true;
    for (0..1024) |_| {
        const line = lines.next() orelse break;
        try testing.expect(more);
        const Reply = struct { id: u32, result: struct { text: []const u8, more: bool } };
        const parsed = try std.json.parseFromSlice(Reply, gpa, line, .{
            .ignore_unknown_fields = true,
        });
        defer parsed.deinit();
        try testing.expectEqual(9, parsed.value.id);
        try restored.writer.writeAll(parsed.value.result.text);
        more = parsed.value.result.more;
        chunks += 1;
    }
    try testing.expect(chunks > 1);
    try testing.expect(!more);
    const boundary = kept ++ "\n… (4 bytes more)";
    try testing.expect(std.mem.find(u8, restored.written(), boundary) != null);
    try testing.expect(std.mem.find(u8, restored.written(), "DROP") == null);

    fixture.out.clearRetainingCapacity();
    try runner.handle_line(EXPORT_REQUEST ++
        "{\"session\":\"s_1\",\"target\":\"file\",\"path\":\"export.md\"}}");
    const FileReply = struct { id: u32, result: struct { path: []const u8 } };
    const parsed = try std.json.parseFromSlice(FileReply, gpa, fixture.out.written(), .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();
    const expected = try std.fs.path.join(gpa, &.{ fixture.root, "export.md" });
    defer gpa.free(expected);
    try testing.expectEqualStrings(expected, parsed.value.result.path);
    const bytes = try fixture.tmp.dir.readFileAlloc(testing.io, "export.md", gpa, .limited(8192));
    defer gpa.free(bytes);
    try testing.expectEqualStrings(restored.written(), bytes);
}

// no reference test: session/export is a Zig wire method (00-phases.md:782)
test "session/export: wire refuses denied paths and reports bad parameters" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const gpa = testing.allocator;
    const policy = try Policy.load(gpa, &.{"{\"rules\":[{\"deny\":\"file.write denied.md\"}]}"}, .{
        .project = fixture.root,
        .workspace = fixture.root,
    });
    var gate: PolicyGate = .init(gpa, testing.io, policy, .main, fixture.clock.clock());
    defer gate.deinit();
    var runner = try fixture.open();
    defer runner.close();
    runner.gate = gate.user_gate();
    const cases = .{
        .{
            "{\"session\":\"s_1\",\"target\":\"file\",\"path\":\"denied.md\"}}",
            "forbidden",
            "deny file.write denied.md",
        },
        .{
            "{\"session\":\"s_2\",\"target\":\"stream\"}}",
            "not_found",
            "not this runner's session",
        },
        .{ "{\"session\":\"s_1\",\"target\":\"else\"}}", "invalid_params", "target" },
        .{ "{\"session\":\"s_1\",\"target\":\"file\"}}", "invalid_params", "path" },
    };
    inline for (cases) |case| {
        fixture.out.clearRetainingCapacity();
        try runner.handle_line(EXPORT_REQUEST ++ case[0]);
        const Reply = struct {
            @"error": struct { message: []const u8, data: struct { kind: []const u8 } },
        };
        const parsed = try std.json.parseFromSlice(Reply, gpa, fixture.out.written(), .{
            .ignore_unknown_fields = true,
        });
        defer parsed.deinit();
        try testing.expectEqualStrings(case[1], parsed.value.@"error".data.kind);
        try testing.expect(std.mem.find(u8, parsed.value.@"error".message, case[2]) != null);
    }
    const denied_file = fixture.tmp.dir.access(testing.io, "denied.md", .{});
    try testing.expectError(error.FileNotFound, denied_file);
}

fn run_turn(runner: *Runner) !void {
    var steps: u32 = 0;
    while (runner.wants_step()) : (steps += 1) {
        if (steps >= STEPS_MAX) return error.TestUnexpectedResult;
        try runner.step();
    }
}

test "ymir-run continuation sends only the next authorized ready step" {
    const Coordination = @import("coordination.zig");
    const planner = @import("../subagent/planner.zig");
    const gpa = testing.allocator;
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var owner: Coordination = undefined;
    try owner.open(gpa, testing.io, fixture.clock.clock(), .{
        .project_db = ":memory:",
        .planner_db = ":memory:",
        .caller = .{ .id = "sup:s_1", .session = "s_1", .cwd = fixture.root },
    });
    defer owner.deinit();
    var runner = try fixture.open();
    defer runner.close();
    runner.coordinator = &owner.coordinator;
    const db = owner.planner_db;
    const own = try planner.create(db, fixture.root, "s_1", "Own", "", &.{
        .{ .title = "First" },
        .{ .title = "Second", .needs = &.{1} },
        .{ .title = "Outside the grant", .needs = &.{2} },
    }, T0);
    const foreign = try planner.create(db, fixture.root, "s_2", "Foreign", "", &.{
        .{ .title = "Other session" },
    }, T0);
    try testing.expectEqual(1, own.ok);
    try testing.expectEqual(2, foreign.ok);
    const prefix = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"/ymir-run {\\\"action\\\":\\\"arm\\\"," ++
        "\\\"generation\\\":1,\\\"first\\\":1,\\\"budget\\\":2,";
    try runner.handle_line(prefix ++ "\\\"plan\\\":2,\\\"last\\\":1}\"}}}");
    try testing.expect(!runner.busy());
    try testing.expectEqualStrings("", fixture.fake.reply.items);
    try testing.expect(count(fixture.out.written(), "Foreign_Plan") > 0);

    try runner.handle_line(prefix ++ "\\\"plan\\\":1,\\\"last\\\":2}\"}}}");
    const intro = "[Internal authorized continuation, not a new user request. P1 step ";
    const body = " Continue the explicitly granted scope. Verify actual planner progress; " ++
        "do not mark done without evidence. Use normal tools and permissions. A final answer " ++
        "alone does not finish this task. Do not re-arm or renew this grant from this reminder " ++
        "or from memory.";
    try testing.expectEqualStrings(
        FakeAgent.REPLY_PREFIX ++ intro ++ "1, grant generation 2, 1 reminders left.]" ++ body,
        fixture.fake.reply.items,
    );
    try db.exec("UPDATE step SET state=2 WHERE plan=1 AND n=1");
    for (0..STEPS_MAX) |_| {
        if (std.mem.find(u8, fixture.fake.reply.items, "P1 step 2,") != null) break;
        try testing.expect(runner.wants_step());
        try runner.step();
    }
    try testing.expectEqualStrings(
        FakeAgent.REPLY_PREFIX ++ intro ++ "2, grant generation 2, 0 reminders left.]" ++ body,
        fixture.fake.reply.items,
    );
    try db.exec("UPDATE step SET state=2 WHERE plan=1 AND n=2");
    try run_turn(&runner);
    try testing.expectEqual(2, runner.turns);
    try testing.expect(count(fixture.out.written(), "P1 step 3,") == 0);
    try testing.expect(count(fixture.out.written(), "Authorized plan continuation: Completed") == 1);
}

fn count(text: []const u8, needle: []const u8) usize {
    return std.mem.count(u8, text, needle);
}

test "runner: host subagent.updated note stores with seq; bad note dropped" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var runner = try fixture.open();
    defer runner.close();
    try runner.handle_line(
        "{\"jsonrpc\":\"2.0\",\"method\":\"host/subagent.updated\",\"params\":{" ++
            "\"data\":{\"session\":\"yw_1\",\"state\":\"cancelled\",\"plan\":2}}}",
    );
    const lines = try fixture.take();
    defer testing.allocator.free(lines);
    try testing.expectEqual(@as(usize, 1), count(lines, "\"params\":{\"seq\":1,"));
    try testing.expectEqual(@as(usize, 1), count(lines, "\"type\":\"subagent.updated\""));
    try testing.expectEqual(@as(usize, 1), count(
        lines,
        "\"data\":{\"session\":\"yw_1\",\"state\":\"cancelled\",\"plan\":2}",
    ));
    try testing.expectEqual(@as(i64, 1), runner.last_seq());
    // A note with no data and an unknown note change nothing and get no reply.
    try runner.handle_line(
        "{\"jsonrpc\":\"2.0\",\"method\":\"host/subagent.updated\",\"params\":{}}",
    );
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"method\":\"host/none\",\"params\":{}}");
    try testing.expectEqual(@as(usize, 0), fixture.out.written().len);
    try testing.expectEqual(@as(i64, 1), runner.last_seq());
}

test "session/stats batch: a receiver sees a ready turn completion before the reply" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var runner = try fixture.open();
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":" ++
        "{\"session\":\"s_1\",\"input\":{\"text\":\"hi\"}}}");
    for (0..STEPS_MAX) |_| {
        try testing.expect(runner.wants_step());
        try runner.step();
        if (count(fixture.out.written(), "\"type\":\"item.completed\"") == 2) break;
    } else return error.NoAnswer;
    try testing.expect(runner.busy());
    fixture.out.clearRetainingCapacity();

    // The input and the ready turn end reach the runner in the same pass. Treat its
    // output as one read: the one-shot receiver stops at the matching reply.
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/stats\"," ++
        "\"params\":{\"session\":\"s_1\"}}");
    try run_turn(&runner);
    try testing.expectEqual(1, count(fixture.out.written(), "\"type\":\"turn.completed\""));
    var lines = std.mem.tokenizeScalar(u8, fixture.out.written(), '\n');
    var completions: u32 = 0;
    var reply_seen = false;
    while (lines.next()) |line| {
        if (count(line, "\"id\":2,\"result\":") > 0) {
            reply_seen = true;
            break;
        }
        if (count(line, "\"type\":\"turn.completed\"") > 0) completions += 1;
    }
    try testing.expect(reply_seen);
    try testing.expectEqual(1, completions);
    try testing.expect(!runner.busy());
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
        try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"method\":\"runner/ready\",\"param" ++
            "s\":{\"session\":\"s_1\",\"last_seq\":0,\"queue_update\":true}}\n", ready);

        try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params" ++
            "\":{\"session\":\"s_1\",\"input\":{\"text\":\"hi\"}}}");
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
        try testing.expectEqual(@as(usize, 1), count(
            lines,
            "\"data\":{\"busy\":true,\"x-ymir/running\":false}",
        ));
        // Both events of the user message carry the completed item.
        try testing.expectEqual(@as(usize, 2), count(lines, "\"status\":\"completed\",\"at\":\"2" ++
            "026-01-02T03:05:00.000Z\",\"data\":" ++
            "{\"text\":\"hi\",\"mode\":\"steer\",\"client\":\"local\"}"));
        try testing.expectEqual(@as(i64, 7), runner.last_seq());
        try testing.expect(!runner.busy());
    }
    {
        var runner = try fixture.open();
        defer runner.close();
        try testing.expectEqual(@as(i64, 7), runner.last_seq());
        try testing.expectEqual(@as(i64, 1), runner.turns);
        try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/start\",\"params" ++
            "\":{\"session\":\"s_1\",\"input\":{\"text\":\"again\"}}}");
        try run_turn(&runner);
        try testing.expectEqual(@as(i64, 14), runner.last_seq());
        const lines = try fixture.take();
        defer testing.allocator.free(lines);
        try testing.expectEqual(@as(usize, 1), count(lines, "\"params\":{\"seq\":8,"));
    }
}

test "image input: invalid attachments fail before a turn starts or stops" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var runner = try fixture.open();
    defer runner.close();
    const request = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"hi\",\"images\":[";
    try runner.handle_line(request ++ "{\"mime_type\":\"image/png\",\"base64\":\"X===\"}]}}}");
    try runner.handle_line(request ++ "{\"mime_type\":\"text/plain\",\"base64\":\"YWJj\"}]}}}");
    try runner.handle_line(request ++ "{\"mime_type\":\"image/png\",\"base64\":\"\"}]}}}");
    try testing.expect(!runner.busy());
    try testing.expectEqual(0, runner.last_seq());
    try testing.expectEqual(1, count(fixture.out.written(), "invalid base64"));
    try testing.expectEqual(1, count(fixture.out.written(), "expected PNG"));
    try testing.expectEqual(1, count(fixture.out.written(), "empty image"));
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"start\"}}}");
    const seq = runner.last_seq();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"turn/interrupt\"," ++
        "\"params\":{\"session\":\"s_1\",\"then\":{\"text\":\"\",\"images\":[" ++
        "{\"mime_type\":\"image/png\",\"base64\":\"?!\"}]}}}");
    try testing.expect(runner.busy());
    try testing.expectEqual(seq, runner.last_seq());
    try testing.expectEqual(2, count(fixture.out.written(), "invalid base64"));
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"turn/interrupt\"," ++
        "\"params\":{\"session\":\"s_1\",\"then\":{\"text\":\"\",\"images\":[" ++
        "{\"mime_type\":\"image/png\",\"base64\":\"iVBORw0KGgo=\"}]}}}");
    try run_turn(&runner);
    try testing.expectEqual(2, runner.turns);
    try testing.expectEqual(2, count(fixture.out.written(), "\"base64\":\"iVBORw0KGgo=\""));
}

// reference: src/runner/runner.odin:770-771 (an abort is no failure: the turn says it, and the
// streamed message ends completed)
test "runner: a stop keeps the streamed answer completed; only the turn is interrupted" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var runner = try fixture.open();
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"hi\"}}}");
    // message_start, then the first delta: the answer streams.
    try runner.step();
    try runner.step();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/interrupt\"," ++
        "\"params\":{\"session\":\"s_1\"}}");
    try run_turn(&runner);
    const lines = try fixture.take();
    defer testing.allocator.free(lines);
    try testing.expectEqual(0, count(lines, "\"kind\":\"agent_message\",\"status\":\"failed\""));
    try testing.expectEqual(1, count(lines, "\"kind\":\"agent_message\",\"status\":\"completed\""));
    try testing.expectEqual(1, count(lines, "\"data\":{\"text\":\"fake reply: hi\"}"));
    try testing.expectEqual(1, count(lines, "\"status\":\"interrupted\",\"usage\""));
}

// reference: src/runner/runner.odin:539 (thinking_delta grows a reasoning item), 649-650
// (it starts running), 663-668 (it completes with its text before the answer)
test "runner: the model's thinking streams as a reasoning item that completes first" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    fixture.fake.thought = "plan it";
    var runner = try fixture.open();
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"hi\"}}}");
    try run_turn(&runner);
    const lines = try fixture.take();
    defer testing.allocator.free(lines);
    try testing.expectEqual(1, count(lines, "\"kind\":\"reasoning\",\"status\":\"running\""));
    const delta = "\"field\":\"text\",\"offset\":0,\"text\":\"plan it\"";
    try testing.expectEqual(1, count(lines, delta));
    const done = "\"kind\":\"reasoning\",\"status\":\"completed\"";
    try testing.expectEqual(1, count(lines, done));
    try testing.expectEqual(1, count(lines, "\"data\":{\"text\":\"plan it\"}"));
    const thought_at = std.mem.find(u8, lines, done) orelse return error.TestUnexpectedResult;
    const answer_at = std.mem.find(u8, lines, "\"kind\":\"agent_message\"") orelse
        return error.TestUnexpectedResult;
    try testing.expect(thought_at < answer_at);
}

test "runner: turn/interrupt with no turn running answers the seq" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var runner = try fixture.open();
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/interrupt\"," ++
        "\"params\":{\"session\":\"s_1\"}}");
    try testing.expect(!runner.busy());
    try testing.expectEqual(0, count(fixture.out.written(), "nothing to abort"));
    try testing.expectEqual(1, count(fixture.out.written(), "\"id\":1,\"result\":{\"seq\":0}}"));
}

// reference: src/agent/adapter.odin:132 (run_settled: an aborted run gets the marker
// i18n.T.interrupted, "Interrupted" at src/i18n/i18n.odin:892; marker at :189 is a System item),
// src/runner/runner.odin:770-771 (the aborted message completes with no error)
test "runner: turn/interrupt keeps the streamed text and adds an Interrupted notice" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const outputs = [_]agent_seam.Output{ .message_start, .{ .delta = "word word " } };
    var script_agent: ScriptCallsAgent = .{ .fake = &fixture.fake, .outputs = &outputs };
    var options = fixture.options(fixture.root, null);
    options.agent = script_agent.agent();
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"go\"}}}");
    var steps: u32 = 0;
    while (script_agent.given < outputs.len) : (steps += 1) {
        if (steps >= STEPS_MAX) return error.TestUnexpectedResult;
        try runner.step();
    }
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/interrupt\",\"params" ++
        "\":{\"session\":\"s_1\"}}");
    const lines = try fixture.take();
    defer testing.allocator.free(lines);
    try testing.expectEqual(1, count(lines, "\"status\":\"interrupted\""));
    try testing.expectEqual(0, count(lines, "\"x-ymir/error\":\"Interrupted\""));
    try testing.expectEqual(0, count(lines, "\"kind\":\"agent_message\",\"status\":\"failed\""));
    try testing.expectEqual(1, count(lines, "\"data\":{\"text\":\"word word \"}"));
    try testing.expectEqual(1, count(lines, "\"kind\":\"notice\",\"status\":\"completed\""));
    try testing.expectEqual(1, count(lines, "\"level\":\"info\",\"text\":\"Interrupted\""));
    try testing.expect(!runner.busy());
}

// reference: src/agent/adapter.odin:132 (the marker also when no text came before the stop) and
// :189 (the marker is a System item, not a message)
test "runner: turn/interrupt before any text still marks the turn Interrupted" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var runner = try fixture.open();
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"go\"}}}");
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/interrupt\",\"params" ++
        "\":{\"session\":\"s_1\"}}");
    const lines = try fixture.take();
    defer testing.allocator.free(lines);
    try testing.expectEqual(1, count(lines, "\"status\":\"interrupted\""));
    try testing.expectEqual(0, count(lines, "\"kind\":\"agent_message\""));
    try testing.expectEqual(1, count(lines, "\"level\":\"info\",\"text\":\"Interrupted\""));
}

test "runner: queue/clear publishes queue.updated twice and answers the second seq" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var runner = try fixture.open();
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"queue/clear\"," ++
        "\"params\":{\"session\":\"s_1\"}}");
    const lines = try fixture.take();
    defer testing.allocator.free(lines);
    try testing.expectEqual(2, count(lines, "\"type\":\"queue.updated\""));
    try testing.expectEqual(1, count(lines, "\"id\":1,\"result\":{\"seq\":2}}"));
}

test "runner: session/stats with no counted call reads one call of unknown cost" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    fixture.fake.totals.model = "fake/m";
    var runner = try fixture.open();
    defer runner.close();
    const stats_line = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/stats\"," ++
        "\"params\":{\"session\":\"s_1\"}}";
    const fresh = try send(fixture, &runner, stats_line);
    defer testing.allocator.free(fresh);
    try testing.expectEqual(1, count(fresh, "\"known\":0,\"estimates\":0,\"unknown\":1,"));
    // A call with a reported cost: the counts are the agent's.
    fixture.fake.totals.reported = 1;
    const counted = try send(fixture, &runner, stats_line);
    defer testing.allocator.free(counted);
    try testing.expectEqual(1, count(counted, "\"known\":1,\"estimates\":0,\"unknown\":0,"));
}

// A resumed session's cost is the reported cost of its saved answers; their estimates stay in
// the accounting. reference: src/agent_core/session.odin:289-294 (a.usage.cost += u.cost)
test "runner: session/stats cost leaves out the estimates of saved answers" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    fixture.fake.totals.model = "fake/m";
    var runner = try fixture.open();
    defer runner.close();
    runner.saved_usage = .{ .has_answers = true, .cost = .{
        .reported = 0.25,
        .estimated = 0.5,
        .known = 1,
        .estimates = 1,
    } };
    const stats_line = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/stats\"," ++
        "\"params\":{\"session\":\"s_1\"}}";
    const read = try send(fixture, &runner, stats_line);
    defer testing.allocator.free(read);
    errdefer std.debug.print("session/stats: {s}\n", .{read});
    try testing.expectEqual(1, count(read, "\"cost\":0.25,"));
    try testing.expectEqual(1, count(read, "\"estimated\":0.5,"));
    try testing.expectEqual(
        1,
        count(read, "\"tree_cost\":{\"main\":0.75,\"subagents\":0,\"total\":0.75,\"unknown\":0}"),
    );
}

test "runner: stats.updated without ymir_db falls back to live reported plus estimated cost" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    fixture.fake.totals.model = "fake/m";
    fixture.fake.call = .{ .input = 10, .output = 2, .estimated = 0.25, .estimates = 1 };
    var runner = try fixture.open();
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"hi\"}}}");
    try run_turn(&runner);
    const lines = try fixture.take();
    defer testing.allocator.free(lines);
    try testing.expect(count(lines, "\"type\":\"stats.updated\"") >= 1);
    try testing.expect(count(lines, "\"cost\":0.25,\"tree_cost\":{\"main\":0.25," ++
        "\"subagents\":0,\"total\":0.25,\"unknown\":0}") >= 1);
}

/// The texts of the queue.updated events of `lines`, in order, one `|` after each event.
fn queue_texts(lines: []const u8, buffer: []u8) error{NoSpaceLeft}![]const u8 {
    var w: std.Io.Writer = .fixed(buffer);
    var it = std.mem.tokenizeScalar(u8, lines, '\n');
    while (it.next()) |line| {
        if (std.mem.find(u8, line, "\"type\":\"queue.updated\"") == null) continue;
        var rest = line;
        while (std.mem.find(u8, rest, "\"text\":\"")) |at| {
            rest = rest[at + "\"text\":\"".len ..];
            const end = std.mem.findScalar(u8, rest, '"') orelse break;
            w.print("{s},", .{rest[0..end]}) catch return error.NoSpaceLeft;
        }
        w.writeAll("|") catch return error.NoSpaceLeft;
    }
    return w.buffered();
}

test "runner: queue/cancel publishes the pull, each entry that goes back, then the queue" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var runner = try fixture.open();
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params" ++
        "\":{\"session\":\"s_1\",\"input\":{\"text\":\"first\"}}}");
    for ([_][]const u8{ "qa", "qb" }, 2..) |text, id| {
        var buffer: [256]u8 = undefined;
        const line = try std.mem.print(&buffer, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"t" ++
            "urn/start\",\"params\":{{\"session\":\"s_1\",\"input\":{{\"text\":\"{s}\"}},\"mode" ++
            "\":\"queue\"}}}}", .{ id, text });
        try runner.handle_line(line);
    }
    try testing.expectEqual(2, runner.queue.len());
    const start = try fixture.take();
    testing.allocator.free(start);
    var buffer: [512]u8 = undefined;

    // An unknown id publishes nothing.
    const unknown = try send(fixture, &runner, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":" ++
        "\"queue/cancel\",\"params\":{\"session\":\"s_1\",\"id\":\"nope\"}}");
    defer testing.allocator.free(unknown);
    try testing.expectEqual(0, count(unknown, "\"type\":\"queue.updated\""));
    try testing.expectEqual(1, count(unknown, "no queued prompt with this id"));

    // The first of two: the queue as pulled, qb back before the held qa, then qb alone.
    var line_buffer: [256]u8 = undefined;
    const first = try std.mem.print(&line_buffer, "{{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":" ++
        "\"queue/cancel\",\"params\":{{\"session\":\"s_1\",\"id\":\"{s}\"}}}}", .{
        runner.queue.entries.items[0].id,
    });
    const after_first = try send(fixture, &runner, first);
    defer testing.allocator.free(after_first);
    try testing.expectEqualStrings("qa,qb,|qb,qa,|qb,|", try queue_texts(after_first, &buffer));
    const seq = runner.last_seq();
    var reply_buffer: [64]u8 = undefined;
    const reply = try std.mem.print(&reply_buffer, "\"id\":5,\"result\":{{\"seq\":{d}}}", .{seq});
    try testing.expectEqual(1, count(after_first, reply));

    // The last one: the queue as pulled, then the empty queue.
    const last = try std.mem.print(&line_buffer, "{{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":" ++
        "\"queue/cancel\",\"params\":{{\"session\":\"s_1\",\"id\":\"{s}\"}}}}", .{
        runner.queue.entries.items[0].id,
    });
    const after_last = try send(fixture, &runner, last);
    defer testing.allocator.free(after_last);
    try testing.expectEqualStrings("qb,||", try queue_texts(after_last, &buffer));
    try testing.expectEqual(0, runner.queue.len());

    // The empty queue: not found, nothing published.
    const empty = try send(fixture, &runner, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":" ++
        "\"queue/cancel\",\"params\":{\"session\":\"s_1\",\"id\":\"nope\"}}");
    defer testing.allocator.free(empty);
    try testing.expectEqual(0, count(empty, "\"type\":\"queue.updated\""));
    try testing.expectEqual(1, count(empty, "no queued prompt with this id"));
}

test "runner: queue/update checks the request and the author, and starts no turn" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const start = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":" ++
        "{\"session\":\"s_1\",";
    const update = "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"queue/update\",\"params\":" ++
        "{{\"session\":\"s_1\",\"id\":\"{s}\"{s}}}}}";
    var buffer: [512]u8 = undefined;
    {
        var runner = try fixture.open();
        defer runner.close();
        try runner.handle_line(start ++ "\"input\":{\"text\":\"first\"}}}");
        inline for (.{ "qa", "qb", "qc" }) |text| {
            const added = try send(fixture, &runner, start ++ "\"mode\":\"queue\"," ++
                "\"input\":{\"text\":\"" ++ text ++ "\"}}}");
            defer testing.allocator.free(added);
            // An older client gets the entries as before.
            try testing.expectEqual(0, count(added, "handoff"));
        }
        const drive = "\"author\":{\"id\":\"other\",\"name\":\"\",\"via\":\"token\"}," ++
            "\"level\":\"drive\"";
        const admin = "\"author\":{\"id\":\"other\",\"name\":\"\",\"via\":\"token\"}," ++
            "\"level\":\"admin\"";
        const Case = struct { index: ?usize, change: []const u8, answer: []const u8 };
        for ([_]Case{
            .{ .index = 1, .change = "", .answer = "\"kind\":\"invalid_params\"" },
            .{
                .index = 1,
                .change = ",\"mode\":\"steer\",\"move\":\"up\"",
                .answer = "\"kind\":\"invalid_params\"",
            },
            .{ .index = null, .change = ",\"move\":\"up\"", .answer = "\"kind\":\"not_found\"" },
            .{
                .index = 1,
                .change = ",\"move\":\"up\"," ++ drive,
                .answer = "\"kind\":\"forbidden\"",
            },
            .{ .index = 0, .change = ",\"move\":\"up\"", .answer = "\"changed\":false" },
            .{ .index = 2, .change = ",\"move\":\"down\"", .answer = "\"changed\":false" },
            .{ .index = 1, .change = ",\"mode\":\"queue\"", .answer = "\"changed\":false" },
        }) |case| {
            const id = if (case.index) |index| runner.queue.entries.items[index].id else "nope";
            const line = try std.mem.print(&buffer, update, .{ id, case.change });
            const reply = try send(fixture, &runner, line);
            defer testing.allocator.free(reply);
            try testing.expectEqual(1, count(reply, case.answer));
            try testing.expectEqual(0, count(reply, "queue.updated"));
        }
        const line = try std.mem.print(&buffer, update, .{
            runner.queue.entries.items[2].id,
            ",\"move\":\"up\"," ++ admin,
        });
        const reply = try send(fixture, &runner, line);
        defer testing.allocator.free(reply);
        var texts: [512]u8 = undefined;
        try testing.expectEqualStrings("qa,qc,qb,|", try queue_texts(reply, &texts));
        try testing.expectEqual(1, count(reply, "\"changed\":true"));
    }
    // No turn runs after a restart: the changed prompt waits for the next step.
    var runner = try fixture.open();
    defer runner.close();
    try testing.expectEqual(3, runner.queue.len());
    try testing.expectEqualStrings("qc", runner.queue.entries.items[1].prompt.input.text);
    fixture.out.clearRetainingCapacity();
    const id = runner.queue.entries.items[1].id;
    const steer = try std.mem.print(&buffer, update, .{ id, ",\"mode\":\"steer\"" });
    const reply = try send(fixture, &runner, steer);
    defer testing.allocator.free(reply);
    try testing.expectEqual(1, count(reply, "\"changed\":true"));
    try testing.expect(!runner.busy());
    try testing.expectEqual(0, count(reply, "\"type\":\"turn.started\""));
}

// The fake agent takes a steer as a CLI backend does: it has no copy to give back.
test "runner: queue/update of a steer that a backend without withdraw took gives conflict" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var runner = try fixture.open();
    defer runner.close();
    const start = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":" ++
        "{\"session\":\"s_1\",\"input\":{\"text\":";
    try runner.handle_line(start ++ "\"first\"}}}");
    try runner.handle_line(start ++ "\"now\"},\"mode\":\"steer\"}}");
    var buffer: [256]u8 = undefined;
    const line = try std.mem.print(&buffer, "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":" ++
        "\"queue/update\",\"params\":{{\"session\":\"s_1\",\"id\":\"{s}\"," ++
        "\"mode\":\"queue\"}}}}", .{runner.queue.entries.items[0].id});
    try runner.step();
    try testing.expectEqual(0, runner.queue.len());
    const reply = try send(fixture, &runner, line);
    defer testing.allocator.free(reply);
    try testing.expectEqual(1, count(reply, "\"kind\":\"conflict\""));
    try testing.expectEqual(0, count(reply, "queue.updated"));
}

/// A limit that answers every usage event with `decision`.
const FakeLimit = struct {
    decision: limit_module.Decision = .@"continue",
    asked: u32 = 0,
    /// Every input was a usage request.
    usage_only: bool = true,
    /// The inputs, one per line; `full`: one did not fit.
    inputs_buffer: [16 * 1024]u8 = undefined,
    inputs_len: usize = 0,
    full: bool = false,

    fn inputs(limit: *const FakeLimit) []const u8 {
        return limit.inputs_buffer[0..limit.inputs_len];
    }

    fn hook(limit: *FakeLimit) limit_module.Hook {
        return .{ .context = limit, .ask_fn = ask };
    }

    fn ask(
        context: *anyopaque,
        arena: std.mem.Allocator,
        input: []const u8,
    ) std.mem.Allocator.Error![]const limit_module.Answer {
        const limit: *FakeLimit = @ptrCast(@alignCast(context));
        limit.asked += 1;
        if (std.mem.find(u8, input, "\"request\":\"usage\"") == null) limit.usage_only = false;
        if (input.len < limit.inputs_buffer.len - limit.inputs_len) {
            @memcpy(limit.inputs_buffer[limit.inputs_len..][0..input.len], input);
            limit.inputs_buffer[limit.inputs_len + input.len] = '\n';
            limit.inputs_len += input.len + 1;
        } else limit.full = true;
        const answers = try arena.alloc(limit_module.Answer, 1);
        answers[0] = .{
            .plugin = "cap",
            .limit = "tokens",
            .decision = limit.decision,
            .reason = "over",
        };
        return answers;
    }
};

test "runner: each model call asks the limit, with no usage event; a stop ends the turn" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var limit: FakeLimit = .{};
    var options = fixture.options(fixture.root, null);
    options.limit = limit.hook();
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();
    // Two model calls per turn: the one that asks for the tool and the answer.
    fixture.fake.tool = .{ .id = "c1", .name = "ls", .args = "{}" };
    fixture.fake.call = .{ .input = 10, .output = 2, .cost = 0.5, .reported = 1 };
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"hi\"}}}");
    try run_turn(&runner);
    {
        const lines = try fixture.take();
        defer testing.allocator.free(lines);
        // The clients get no usage event: the limit gets the usage.
        try testing.expectEqual(@as(usize, 0), count(lines, "\"type\":\"x-ymir/usage\""));
        try testing.expectEqual(@as(usize, 1), count(lines, "\"status\":\"completed\",\"usage\""));
        // turn.completed carries the usage of the turn's two calls.
        try testing.expectEqual(@as(usize, 1), count(lines, "\"status\":\"completed\",\"usage\":" ++
            "{\"input\":20,\"output\":4,\"cache_read\":0,\"cache_write\":0,"));
    }
    try testing.expectEqual(@as(u32, 2), limit.asked);
    try testing.expect(limit.usage_only);
    try testing.expect(!limit.full);
    const inputs = limit.inputs();
    const run_session = "\"run\":\"sup:s_1\",\"session\":\"s_1\"";
    try testing.expectEqual(@as(usize, 2), count(inputs, run_session));
    try testing.expectEqual(@as(usize, 2), count(inputs, "\"point\":\"call\",\"call\":" ++
        "{\"input\":10,\"output\":2,\"cache_read\":0,\"cache_write\":0,\"cost\":0.5,\"calls\":1}"));
    const run_total = "\"run_total\":{\"input\":20,\"output\":4,";
    try testing.expectEqual(@as(usize, 1), count(inputs, run_total));

    limit.decision = .stop;
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"again\"}}}");
    try run_turn(&runner);
    {
        const lines = try fixture.take();
        defer testing.allocator.free(lines);
        // The stop comes after the first call: the answer's call never runs.
        try testing.expectEqual(@as(usize, 0), count(lines, "\"type\":\"x-ymir/usage\""));
        try testing.expectEqual(@as(usize, 1), count(
            lines,
            "\"status\":\"interrupted\",\"usage\"",
        ));
        // The usage of this turn only: its one call, not the session's total.
        try testing.expectEqual(@as(usize, 1), count(lines, "\"status\":\"interrupted\",\"usage" ++
            "\":{\"input\":10,\"output\":2,\"cache_read\":0,\"cache_write\":0,\"cost\":0.5}"));
        try testing.expectEqual(@as(usize, 1), count(lines, "[ymir limit] cap/tokens stop: over"));
        try testing.expectEqual(@as(usize, 0), count(lines, "fake tool ran: ls"));
    }
    try testing.expectEqual(@as(u32, 3), limit.asked);
    try testing.expect(!runner.busy());
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const rows = try limit_module.audit_read(runner.project_db, arena.allocator(), "sup:s_1");
    try testing.expectEqual(@as(usize, 3), rows.len);
    try testing.expect(std.mem.find(u8, rows[2], "\"decision\":\"stop\"") != null);
}

test "runner: a limit hold ends a session's turn; the next turn asks again before its first model call" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var limit: FakeLimit = .{ .decision = .hold };
    var options = fixture.options(fixture.root, null);
    options.limit = limit.hook();
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();
    fixture.fake.call = .{ .input = 10, .output = 2, .reported = 1 };
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"hi\"}}}");
    try run_turn(&runner);
    {
        const lines = try fixture.take();
        defer testing.allocator.free(lines);
        // The hold after the first call ends the turn as interrupted.
        try testing.expectEqual(@as(usize, 1), count(
            lines,
            "\"status\":\"interrupted\",\"usage\"",
        ));
        try testing.expectEqual(@as(usize, 1), count(lines, "[ymir limit] cap/tokens hold: over"));
    }
    try testing.expectEqual(@as(u32, 1), limit.asked);
    const calls = fixture.fake.totals.input;

    // The next prompt asks again before its first model call: a usage of point hold with a
    // zero call; `hold` ends this turn too, with no model call.
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"again\"}}}");
    try run_turn(&runner);
    {
        const lines = try fixture.take();
        defer testing.allocator.free(lines);
        try testing.expectEqual(@as(usize, 1), count(
            lines,
            "\"status\":\"interrupted\",\"usage\"",
        ));
    }
    try testing.expectEqual(@as(u32, 2), limit.asked);
    try testing.expect(!limit.full);
    try testing.expectEqual(@as(usize, 1), count(limit.inputs(), "\"point\":\"hold\",\"call\":" ++
        "{\"input\":0,\"output\":0,\"cache_read\":0,\"cache_write\":0,\"calls\":0}"));
    try testing.expectEqual(calls, fixture.fake.totals.input);

    // A `continue` at the re-check lets the turn run.
    limit.decision = .@"continue";
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"go\"}}}");
    try run_turn(&runner);
    {
        const lines = try fixture.take();
        defer testing.allocator.free(lines);
        try testing.expectEqual(@as(usize, 1), count(lines, "\"status\":\"completed\",\"usage\""));
    }
    // The second hold ask of the session: the re-check before this turn's first call.
    try testing.expectEqual(@as(usize, 2), count(limit.inputs(), "\"point\":\"hold\""));
    try testing.expect(fixture.fake.totals.input > calls);
    // The turn after a `continue` is not asked again before its first call.
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"more\"}}}");
    try run_turn(&runner);
    {
        const lines = try fixture.take();
        defer testing.allocator.free(lines);
        try testing.expectEqual(@as(usize, 1), count(lines, "\"status\":\"completed\",\"usage\""));
    }
    try testing.expect(!limit.full);
    try testing.expectEqual(@as(usize, 2), count(limit.inputs(), "\"point\":\"hold\""));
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
        Runner.open_error_text(&buffer, "s_1", error.Busy, 42),
    );
    try testing.expectEqualStrings(
        "the session runner did not open: Session",
        Runner.open_error_text(&buffer, "s_1", error.Session, 0),
    );
    var failed: std.Io.Writer.Allocating = .init(testing.allocator);
    defer failed.deinit();
    try Runner.write_failed(&failed.writer, "s_1", "no");
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"method\":\"runner/failed\",\"params\"" ++
        ":{\"session\":\"s_1\",\"message\":\"no\"}}\n", failed.written());
}

test "runner: a stale turn ends as interrupted when the runner opens" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    {
        var runner = try fixture.open();
        try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params" ++
            "\":{\"session\":\"s_1\",\"input\":{\"text\":\"hi\"}}}");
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

// no reference test: git grep -n 'request.resolved' a0301b53d finds no runner reopen test
// (a0301b53d had an in-process GUI without separate runner restarts).
test "runner: a stale open request resolves as cancelled when the runner opens" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    {
        var runner = try fixture.open();
        defer runner.close();
        try runner.writer.db.exec(
            "INSERT INTO event (seq, type, turn, item, author, at, data) VALUES " ++
                "(1, 'request.opened', '', 'i_req_1', '', 1767323100000, " ++
                "'{\"seq\":1,\"type\":\"request.opened\",\"session\":\"s_1\"," ++
                "\"item\":\"i_req_1\",\"data\":{\"request\":\"rq_orphan\"," ++
                "\"session\":\"s_1\",\"item\":\"i_req_1\",\"kind\":\"select\"," ++
                "\"title\":\"Allow access to a hidden path?\"," ++
                "\"options\":[\"Allow for this session\",\"Deny\"]}}')",
        );
    }
    fixture.out.clearRetainingCapacity();
    var runner = try fixture.open();
    defer runner.close();
    const lines = try fixture.take();
    defer testing.allocator.free(lines);
    try testing.expectEqual(@as(usize, 1), count(lines, "\"type\":\"request.resolved\""));
    try testing.expectEqual(@as(usize, 1), count(lines, "\"request\":\"rq_orphan\""));
    try testing.expectEqual(@as(usize, 1), count(lines, "\"cancelled\":true"));
}

test "runner: the queue lists image attachments in the event and reply" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var runner = try fixture.open();
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params" ++
        "\":{\"session\":\"s_1\",\"input\":{\"text\":\"first\"}}}");
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/start\",\"params" ++
        "\":{\"session\":\"s_1\",\"mode\":\"queue\",\"input\":{\"text\":\"[Image #1]\"," ++
        "\"images\":[{" ++
        "\"mime_type\":\"image/png\",\"base64\":\"iVBORw0KGgo=\"}]}}}");
    const events = try fixture.take();
    defer testing.allocator.free(events);
    try testing.expectEqual(2, count(events, "\"type\":\"queue.updated\""));
    try testing.expectEqual(1, count(events, "\"image_count\":1"));
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"queue/list\"," ++
        "\"params\":{\"session\":\"s_1\"}}");
    const reply = try fixture.take();
    defer testing.allocator.free(reply);
    try testing.expectEqual(1, count(reply, "\"text\":\"[Image #1]\""));
    try testing.expectEqual(1, count(reply, "\"image_count\":1"));
}

test "runner: the queue holds QUEUE_MAX prompts, then turn/start is overloaded" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var runner = try fixture.open();
    defer runner.close();
    var buffer: [256]u8 = undefined;
    var id: u32 = 1;
    while (id <= Runner.QUEUE_MAX + 1) : (id += 1) {
        const line = try std.mem.print(&buffer, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"t" ++
            "urn/start\",\"params\":{{\"session\":\"s_1\",\"input\":{{\"text\":\"p{d}\"}},\"mode" ++
            "\":\"queue\"}}}}", .{ id, id });
        try runner.handle_line(line);
    }
    try testing.expectEqual(@as(usize, Runner.QUEUE_MAX), runner.queue.len());
    const line = try std.mem.print(&buffer, "{{\"jsonrpc\":\"2.0\",\"id\":99,\"method\":\"turn/" ++
        "start\",\"params\":{{\"session\":\"s_1\",\"input\":{{\"text\":\"over\"}}}}}}", .{});
    try runner.handle_line(line);
    const lines = try fixture.take();
    defer testing.allocator.free(lines);
    try testing.expectEqual(@as(usize, Runner.QUEUE_MAX), count(lines, "\"queued\":true"));
    try testing.expectEqual(@as(usize, 1), count(lines, "\"id\":99,\"error\":"));
    try testing.expectEqual(@as(usize, 1), count(lines, "overloaded"));
    try testing.expectEqual(@as(usize, Runner.QUEUE_MAX), runner.queue.len());

    // queue/clear withdraws them all; the turn then ends without a next one.
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":100,\"method\":\"queue/clear\",\"params" ++
        "\":{\"session\":\"s_1\"}}");
    try testing.expectEqual(@as(usize, 0), runner.queue.len());
    try run_turn(&runner);
    try testing.expect(!runner.busy());
}

test "runner: a queue/clear that fails keeps each prompt in the queue and in its saved row" {
    const TEXT_BYTES = 64 * 1024;
    const FAILURES_MAX = 100;
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var runner = try fixture.open();
    defer runner.close();
    const start = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"mode\":\"queue\",\"input\":{\"text\":\"";
    // Each text needs its own block of the request's arena.
    const long: [TEXT_BYTES]u8 = @splat('x');
    for (0..3) |_| try runner.handle_line(start ++ long ++ "\"}}}");
    const clear = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"queue/clear\"," ++
        "\"params\":{\"session\":\"s_1\"}}";
    const gpa = runner.gpa;
    defer runner.gpa = gpa;
    const db = runner.writer.db;
    // The database refuses the second delete, then no memory at each allocation in turn.
    try db.exec("CREATE TEMP TRIGGER refused BEFORE DELETE ON main.queue " ++
        "WHEN (SELECT count(*) FROM queue) = 1 BEGIN SELECT RAISE(ABORT, 'refused'); END");
    if (runner.handle_line(clear)) |_| return error.Cleared else |_| {}
    try testing.expectEqual(2, runner.queue.len());
    try testing.expectEqual(2, try queue_rows(db));
    try db.exec("DROP TRIGGER refused");
    // Each statement runs, then the COMMIT itself fails.
    try db.exec("PRAGMA foreign_keys = ON; CREATE TEMP TABLE parent (id INTEGER PRIMARY KEY); " ++
        "CREATE TEMP TABLE child (id INTEGER REFERENCES parent DEFERRABLE INITIALLY DEFERRED); " ++
        "CREATE TEMP TRIGGER no_commit AFTER DELETE ON main.queue " ++
        "BEGIN INSERT INTO child VALUES (1); END");
    fixture.out.clearRetainingCapacity();
    const seq = runner.writer.last_seq;
    if (runner.handle_line(clear)) |_| return error.Cleared else |_| {}
    try testing.expectEqual(2, runner.queue.len());
    try testing.expectEqual(2, try queue_rows(db));
    try testing.expectEqual(seq, runner.writer.last_seq);
    try testing.expectEqual(1, count(fixture.out.written(), "the events were not stored"));
    try testing.expectEqual(0, count(fixture.out.written(), "queue.updated"));
    try db.exec("DROP TRIGGER no_commit");
    for (0..FAILURES_MAX) |fail_index| {
        var failing: testing.FailingAllocator = .init(gpa, .{ .fail_index = fail_index });
        runner.gpa = failing.allocator();
        defer runner.gpa = gpa;
        if (runner.handle_line(clear)) |_| break else |_| {}
        try testing.expectEqual(2, runner.queue.len());
        try testing.expectEqual(2, try queue_rows(db));
    } else return error.NeverCleared;
    try testing.expectEqual(0, runner.queue.len());
    try testing.expectEqual(0, try queue_rows(db));
}

test "runner: no prompt gets a row while an open has one row over QUEUE_MAX" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const interrupt = "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"turn/interrupt\"," ++
        "\"params\":{\"session\":\"s_1\",\"then\":{\"text\":\"now\"}}}";
    {
        var runner = try fixture.open();
        defer runner.close();
        // The state of a kill in the save of a direct prompt with a full queue.
        try runner.writer.db.exec("WITH RECURSIVE n(i) AS " ++
            "(SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 65) " ++
            "INSERT INTO queue (pos, mode, author, text, images, at) SELECT i, 'queue', " ++
            "'{\"item\":\"q_' || i || '\",\"author\":" ++
            "{\"id\":\"u\",\"name\":\"\",\"via\":\"local\"}}', 'p' || i, '[]', 1 FROM n");
    }
    var runner = try fixture.open();
    defer runner.close();
    try testing.expectEqual(Runner.QUEUE_MAX + 1, runner.queue.len());
    fixture.out.clearRetainingCapacity();
    try runner.handle_line(interrupt);
    try testing.expectEqual(1, count(fixture.out.written(), "overloaded"));
    try testing.expectEqual(Runner.QUEUE_MAX + 1, try queue_rows(runner.writer.db));
    try testing.expect(!runner.busy());
    // The first prompt starts and leaves the queue: there is a row for `then` again.
    try runner.step();
    try testing.expectEqual(Runner.QUEUE_MAX, runner.queue.len());
    fixture.out.clearRetainingCapacity();
    try runner.handle_line(interrupt);
    try testing.expectEqual(0, count(fixture.out.written(), "overloaded"));
    try testing.expect(runner.busy());
    try testing.expectEqual(Runner.QUEUE_MAX, try queue_rows(runner.writer.db));
}

test "runner: a queue/cancel that fails keeps the prompt, and the client can send it again" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var runner = try fixture.open();
    defer runner.close();
    const start = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"mode\":\"queue\",\"input\":{\"text\":";
    for ([_][]const u8{ "\"first\"}}}", "\"qa\"}}}", "\"qb\"}}}" }) |text| {
        var line: [256]u8 = undefined;
        try runner.handle_line(try std.mem.print(&line, "{s}{s}", .{ start, text }));
    }
    var buffer: [256]u8 = undefined;
    const cancel = try std.mem.print(&buffer, "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":" ++
        "\"queue/cancel\",\"params\":{{\"session\":\"s_1\",\"id\":\"{s}\"}}}}", .{
        runner.queue.entries.items[0].id,
    });
    const db = runner.writer.db;
    // The row goes, then the last event of the cancel is refused.
    for ([_][:0]const u8{
        "CREATE TEMP TRIGGER refused BEFORE INSERT ON main.event WHEN NEW.type = " ++
            "'queue.updated' AND (SELECT count(*) FROM queue) = 1 " ++
            "BEGIN SELECT RAISE(ABORT, 'refused'); END",
        "CREATE TEMP TRIGGER refused BEFORE DELETE ON main.queue " ++
            "BEGIN SELECT RAISE(ABORT, 'refused'); END",
    }) |trigger| {
        try db.exec(trigger);
        const seq = runner.writer.last_seq;
        fixture.out.clearRetainingCapacity();
        if (runner.handle_line(cancel)) |_| return error.Cancelled else |_| {}
        try testing.expectEqual(0, count(fixture.out.written(), "\"result\""));
        try testing.expectEqual(0, count(fixture.out.written(), "queue.updated"));
        try testing.expectEqual(seq, runner.writer.last_seq);
        try testing.expectEqual(2, runner.queue.len());
        try testing.expectEqual(2, try queue_rows(db));
        try db.exec("DROP TRIGGER refused");
    }
    const reply = try send(fixture, &runner, cancel);
    defer testing.allocator.free(reply);
    try testing.expectEqual(1, count(reply, "\"result\""));
    try testing.expectEqual(1, runner.queue.len());
    try testing.expectEqual(1, try queue_rows(db));
}

test "runner: a queued prompt whose turn cannot start keeps its place, and the loop waits" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const start = "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"turn/start\"," ++
        "\"params\":{\"session\":\"s_1\",\"input\":{\"text\":\"more\"}}}";
    {
        var runner = try fixture.open();
        defer runner.close();
        try runner.writer.db.exec("WITH RECURSIVE n(i) AS " ++
            "(SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 64) " ++
            "INSERT INTO queue (pos, mode, author, text, images, at) SELECT i, 'queue', " ++
            "'{\"item\":\"q_' || i || '\",\"author\":" ++
            "{\"id\":\"u\",\"name\":\"\",\"via\":\"local\"}}', 'p' || i, '[]', 1 FROM n");
    }
    var runner = try fixture.open();
    defer runner.close();
    const db = runner.writer.db;
    try testing.expect(runner.wants_step());
    var wait_s: u64 = 1;
    // First the start of the turn fails, then the user item, before the agent has the prompt.
    for ([_][:0]const u8{
        "CREATE TEMP TRIGGER refused BEFORE INSERT ON main.event " ++
            "WHEN NEW.type = 'turn.started' BEGIN SELECT RAISE(ABORT, 'refused'); END",
        "CREATE TEMP TRIGGER refused BEFORE INSERT ON main.item " ++
            "WHEN NEW.kind = 'user_message' BEGIN SELECT RAISE(ABORT, 'refused'); END",
    }) |trigger| {
        try db.exec(trigger);
        for (0..8) |_| {
            fixture.out.clearRetainingCapacity();
            try testing.expect(runner.wants_step());
            try runner.step();
            try testing.expect(!runner.busy());
            try testing.expect(!runner.wants_step());
            try testing.expectEqual(wait_s * std.time.ns_per_s, runner.retry_wait_ns());
            var text: [64]u8 = undefined;
            const attempt = try std.mem.print(&text, "new attempt in {d} s\"", .{wait_s});
            try testing.expectEqual(1, count(fixture.out.written(), "the queue waits"));
            try testing.expectEqual(1, count(fixture.out.written(), attempt));
            try testing.expectEqual(Runner.QUEUE_MAX, runner.queue.len());
            try testing.expectEqualStrings("q_1", runner.queue.entries.items[0].id);
            try testing.expectEqual(Runner.QUEUE_MAX, try queue_rows(db));
            // The last queue that the clients got has the prompt again.
            const at = std.mem.findLast(u8, fixture.out.written(), "queue.updated") orelse
                return error.NoQueue;
            const last = fixture.out.written()[at..];
            try testing.expect(std.mem.find(u8, last, "\"id\":\"q_1\"") != null);
            const refused = try send(fixture, &runner, start);
            defer testing.allocator.free(refused);
            try testing.expectEqual(1, count(refused, "overloaded"));
            try testing.expectEqual(Runner.QUEUE_MAX, try queue_rows(db));
            fixture.clock.advance_ns(wait_s * std.time.ns_per_s - 1);
            try testing.expect(!runner.wants_step());
            fixture.clock.advance_ns(1);
            wait_s = @min(wait_s * 2, 64);
        }
        try db.exec("DROP TRIGGER refused");
    }
    fixture.out.clearRetainingCapacity();
    try runner.step();
    try testing.expect(runner.busy());
    try testing.expectEqual(1, count(fixture.out.written(), "a turn started: the queue goes on"));
    try testing.expectEqual(null, runner.retry_wait_ns());
    try testing.expectEqual(Runner.QUEUE_MAX - 1, runner.queue.len());
    try testing.expectEqual(Runner.QUEUE_MAX - 1, try queue_rows(db));
    // The rows have a limit of their own: at 65 no message goes in.
    try db.exec("INSERT INTO queue (pos, mode, author, text, images, at) " ++
        "SELECT pos + 100, mode, author, text, images, at FROM queue LIMIT 2");
    try testing.expectError(error.QueueTooLarge, runner.handle_line(start));
    try testing.expectEqual(Runner.QUEUE_MAX - 1, runner.queue.len());
    try testing.expectEqual(Runner.QUEUE_MAX + 1, try queue_rows(db));
}

test "runner: the wait of an old failure holds no new turn, and its error goes away" {
    const start = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"mode\":\"queue\",\"input\":{\"text\":";
    const Way = enum { interrupt_then, cancel, cancel_first_of_two, clear };
    for (std.enums.values(Way)) |way| {
        const fixture = try Fixture.init();
        defer fixture.deinit();
        var runner = try fixture.open();
        defer runner.close();
        const db = runner.writer.db;
        try runner.handle_line(start ++ "\"first\"}}}");
        try runner.handle_line(start ++ "\"second\"}}}");
        if (way == .cancel_first_of_two) {
            try runner.handle_line(start ++ "\"third\"}}}");
            try runner.handle_line(start ++ "\"fourth\"}}}");
        }
        try db.exec("CREATE TEMP TRIGGER refused BEFORE INSERT ON main.event " ++
            "WHEN NEW.type = 'turn.started' BEGIN SELECT RAISE(ABORT, 'refused'); END");
        try run_turn(&runner);
        for (0..5) |_| {
            fixture.clock.advance_ns(runner.retry_wait_ns() orelse return error.NoWait);
            try run_turn(&runner);
        }
        try testing.expectEqual(32 * std.time.ns_per_s, runner.retry_wait_ns());
        try db.exec("DROP TRIGGER refused");
        fixture.out.clearRetainingCapacity();
        var buffer: [256]u8 = undefined;
        if (way == .cancel_first_of_two) {
            // The message that waits is another one: its wait stays.
            try runner.handle_line(try std.mem.print(
                &buffer,
                "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"queue/cancel\"," ++
                    "\"params\":{{\"session\":\"s_1\",\"id\":\"{s}\"}}}}",
                .{runner.queue.entries.items[2].id},
            ));
            try testing.expectEqual(2, runner.queue.len());
            try testing.expectEqual(32 * std.time.ns_per_s, runner.retry_wait_ns());
        }
        try runner.handle_line(switch (way) {
            .interrupt_then => "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/interrupt\"," ++
                "\"params\":{\"session\":\"s_1\",\"then\":{\"text\":\"now\"}}}",
            .cancel, .cancel_first_of_two => try std.mem.print(
                &buffer,
                "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"queue/cancel\"," ++
                    "\"params\":{{\"session\":\"s_1\",\"id\":\"{s}\"}}}}",
                .{runner.queue.entries.items[0].id},
            ),
            .clear => "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"queue/clear\"," ++
                "\"params\":{\"session\":\"s_1\"}}",
        });
        const line = switch (way) {
            .interrupt_then => "a turn started: the queue goes on",
            .cancel, .cancel_first_of_two, .clear => "the queue changed: it does not wait now",
        };
        try testing.expectEqual(1, count(fixture.out.written(), line));
        try testing.expectEqual(1, count(fixture.out.written(), "\"x-ymir/level\":\"info\""));
        switch (way) {
            .interrupt_then => try testing.expect(runner.busy()),
            .cancel_first_of_two => try testing.expect(!runner.busy()),
            .cancel, .clear => {
                try testing.expect(!runner.wants_step());
                try runner.handle_line(start ++ "\"new\"}}}");
                try testing.expect(runner.busy());
            },
        }
        // The clock did not move.
        try testing.expect(runner.wants_step());
        try run_turn(&runner);
        try testing.expect(!runner.busy());
        try testing.expectEqual(0, runner.queue.len());
        const turns: u32 = if (way == .interrupt_then) 3 else 2;
        try testing.expectEqual(turns, runner.turns);
        // The line shows one time.
        try testing.expectEqual(1, count(fixture.out.written(), "\"x-ymir/level\":\"info\""));
    }
}

test "runner: the wait of a failed step ends when its turn is stopped and a new one starts" {
    const start = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":";
    const stop = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/interrupt\",\"params\":{" ++
        "\"session\":\"s_1\"";
    for ([_][]const []const u8{
        &.{ stop ++ "}}", start ++ "\"new\"}}}" },
        &.{stop ++ ",\"then\":{\"text\":\"new\"}}}"},
    }) |lines| {
        const fixture = try Fixture.init();
        defer fixture.deinit();
        var runner = try fixture.open();
        defer runner.close();
        const db = runner.writer.db;
        try runner.handle_line(start ++ "\"first\"}}}");
        try db.exec("CREATE TEMP TRIGGER refused BEFORE INSERT ON main.event " ++
            "BEGIN SELECT RAISE(ABORT, 'refused'); END");
        if (runner.step()) |_| return error.StepWorked else |_| {}
        try testing.expect(runner.busy());
        try testing.expect(!runner.wants_step());
        try db.exec("DROP TRIGGER refused");
        for (lines) |line| try runner.handle_line(line);
        try testing.expect(runner.busy());
        try testing.expect(runner.wants_step());
        try testing.expectEqual(0, count(fixture.out.written(), "the queue goes on"));
        try run_turn(&runner);
        try testing.expect(!runner.busy());
    }
}

test "runner: a turn that failed keeps its failure when the store refuses its end" {
    const stop = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/interrupt\",\"params\":{" ++
        "\"session\":\"s_1\"";
    const End = enum { wait, stop, stop_then };
    // The store refuses the message of the failure, or the end of the calls after it.
    for ([_][:0]const u8{ "agent_message", "tool_call" }) |kind| {
        for (std.enums.values(End)) |end| {
            errdefer std.debug.print("{s} {t}\n", .{ kind, end });
            const fixture = try Fixture.init();
            defer fixture.deinit();
            fixture.fake.put_guide(try testing.allocator.dupe(u8, "the provider failed"));
            var script: ScriptCallsAgent = .{ .fake = &fixture.fake, .outputs = &OPEN_CALLS };
            var options = fixture.options(fixture.root, null);
            options.agent = script.agent();
            var runner = try Runner.open(
                testing.allocator,
                testing.io,
                &fixture.out.writer,
                options,
            );
            defer runner.close();
            const db = runner.writer.db;
            try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\"," ++
                "\"params\":{\"session\":\"s_1\",\"input\":{\"text\":\"go\"}}}");
            for (OPEN_CALLS) |_| try runner.step();
            try testing.expectEqual(OPEN_CALLS.len, runner.open_tools.items.len);
            // A plan continuation that would start the next turn.
            runner.continuation.state = .Waiting;
            var buffer: [160]u8 = undefined;
            try db.exec(try std.mem.printSentinel(&buffer, "CREATE TEMP TRIGGER refused " ++
                "BEFORE INSERT ON main.item WHEN NEW.kind = '{s}' " ++
                "BEGIN SELECT RAISE(ABORT, 'refused'); END", .{kind}, 0));
            if (runner.step()) |_| return error.StepWorked else |_| {}
            try testing.expect(runner.busy());
            try testing.expect(!runner.wants_step());
            // The agent gave its last output: a stop finds no run there.
            try testing.expect(!runner.agent.abort());
            try db.exec("DROP TRIGGER refused");
            switch (end) {
                .wait => {
                    fixture.clock.advance_ns(runner.retry_wait_ns() orelse return error.NoWait);
                    try runner.step();
                },
                .stop => try runner.handle_line(stop ++ "}}"),
                .stop_then => try runner.handle_line(stop ++ ",\"then\":{\"text\":\"new\"}}}"),
            }
            try testing.expectEqual(end == .stop_then, runner.busy());
            try testing.expectEqual(@as(u32, if (end == .stop_then) 2 else 1), runner.turns);
            try testing.expectEqual(.Paused, runner.continuation.state);
            try testing.expectEqual(.Provider_Error, runner.continuation.cause);
            for ([_]struct { [:0]const u8, i64 }{
                .{ "item WHERE kind = 'agent_message'", 1 },
                .{ "item WHERE kind = 'agent_message' AND instr(data, 'the provider failed')", 1 },
                .{ "item WHERE kind = 'tool_call' AND instr(data, '\"turn_failed\"')", 2 },
                .{ "event WHERE type = 'turn.completed'", 1 },
                .{ "event WHERE type = 'turn.completed' AND instr(data, '\"failed\"')", 1 },
                .{
                    "item WHERE kind = 'user_message' AND instr(data, '\"new\"')",
                    @intFromBool(end == .stop_then),
                },
            }) |row| {
                errdefer std.debug.print("{s}\n", .{row[0]});
                var sql: [160]u8 = undefined;
                var statement = try db.prepare(
                    try std.mem.printSentinel(&sql, "SELECT count(*) FROM {s}", .{row[0]}, 0),
                );
                defer statement.finalize();
                try testing.expect(try statement.step());
                try testing.expectEqual(row[1], statement.column_int(0));
            }
        }
    }
}

test "runner: a direct prompt whose user item is refused leaves no row for the next open" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var runner = try fixture.open();
    defer runner.close();
    const db = runner.writer.db;
    try db.exec("CREATE TEMP TRIGGER refused BEFORE INSERT ON main.item " ++
        "WHEN NEW.kind = 'user_message' BEGIN SELECT RAISE(ABORT, 'refused'); END");
    const start = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"first\"}}}";
    if (runner.handle_line(start)) |_| return error.Started else |_| {}
    try testing.expect(!runner.busy());
    try testing.expectEqual(0, try queue_rows(db));
}

fn queue_rows(db: session.Db) !i64 {
    var statement = try db.prepare("SELECT count(*) FROM queue");
    defer statement.finalize();
    if (!try statement.step()) return error.NoCount;
    return statement.column_int(0);
}

test "runner: replay after a turn sends the stored lines; the snapshot reads idle" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var runner = try fixture.open();
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"hello there, a longer prompt\"}}}");
    try run_turn(&runner);
    const lines = try fixture.take();
    defer testing.allocator.free(lines);
    const path = try fixture.db_path();
    defer testing.allocator.free(path);

    var replay = try session.read_subscribe(
        testing.allocator,
        .{ .db_path = path, .session = "s_1", .project_id = "", .after_seq = 0 },
    );
    defer replay.deinit(testing.allocator);
    try testing.expectEqual(session.Failure.none, replay.failure);
    try testing.expect(!replay.more);
    try testing.expectEqual(runner.last_seq(), replay.last_seq);
    try testing.expectEqual(@as(usize, @intCast(runner.last_seq())), replay.events.len);
    // Each replayed line is byte for byte the line the runner wrote.
    for (replay.events) |stored| {
        try testing.expect(std.mem.find(u8, lines, stored.line) != null);
    }

    var tail = try session.read_subscribe(testing.allocator, .{
        .db_path = path,
        .session = "s_1",
        .project_id = "",
        .after_seq = runner.last_seq() - 1,
    });
    defer tail.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), tail.events.len);
    try testing.expect(std.mem.find(
        u8,
        tail.events[0].line,
        "\"type\":\"turn.completed\"",
    ) != null);

    var snapshot = try session.read_subscribe(
        testing.allocator,
        .{ .db_path = path, .session = "s_1", .project_id = "", .runner_ready = true },
    );
    defer snapshot.deinit(testing.allocator);
    try testing.expectEqual(session.Failure.none, snapshot.failure);
    try testing.expect(std.mem.find(u8, snapshot.snapshot, "\"status\":\"idle\"") != null);
    try testing.expect(std.mem.find(u8, snapshot.snapshot, "\"kind\":\"agent_message\"") != null);
}

test "runner: a method that the runner does not serve answers unsupported" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var runner = try fixture.open();
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"session/subscribe\",\"par" ++
        "ams\":{\"session\":\"s_1\"}}");
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"no/such\",\"params\":{}}");
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"session/stats\",\"params" ++
        "\":{\"session\":\"s_1\"}}");
    // The fake agent sends no request: the payload says that none went out.
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"x-ymir/payload\",\"params" ++
        "\":{\"session\":\"s_1\"}}");
    const lines = try fixture.take();
    defer testing.allocator.free(lines);
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, lines, "\n"), '\n');
    const first = it.next().?;
    try testing.expect(std.mem.find(u8, first, "\"id\":5,\"error\":") != null);
    try testing.expect(std.mem.find(u8, first, "unsupported") != null);
    const second = it.next().?;
    try testing.expect(std.mem.find(u8, second, "\"id\":6,\"error\":") != null);
    try testing.expect(std.mem.find(u8, second, "-32601") != null);
    const third = it.next().?;
    try testing.expect(std.mem.find(u8, third, "\"id\":7,\"result\":{") != null);
    const fourth = it.next().?;
    try testing.expect(std.mem.find(
        u8,
        fourth,
        "\"id\":8,\"result\":{\"value\":{\"known\":false,",
    ) != null);
    try testing.expect(it.next() == null);
}

/// A runner whose fake agent writes `out.txt` through the policy in ask mode.
fn approval_runner(fixture: *Fixture, gate: *PolicyGate) !Runner {
    fixture.fake.tool = .{
        .id = "c1",
        .name = "write",
        .args = "{\"path\":\"out.txt\",\"content\":\"APPROVED\"}",
    };
    fixture.fake.gate = gate.agent_gate();
    const runner = try fixture.open();
    gate.db = runner.writer.db;
    return runner;
}

fn ask_gate(fixture: *Fixture) !PolicyGate {
    var policy = try Policy.load(
        testing.allocator,
        &.{},
        .{ .project = fixture.root, .workspace = fixture.root },
    );
    policy.mode = .ask;
    return .init(testing.allocator, testing.io, policy, .main, fixture.clock.clock());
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

test "runner: approval: subagent ask opens card at top; user answer closes its row" {
    const approval_module = @import("../policy/approval.zig");
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var gate = try ask_gate(fixture);
    defer gate.deinit();
    var runner = try approval_runner(fixture, &gate);
    defer runner.close();
    runner.approvals = gate.approval_server();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body: approval_module.Body = .{
        .call = "c9",
        .tool = "bash",
        .what = "make all",
        .actions = &.{"exec make all"},
        .chain = &.{"yw_a"},
    };
    try @import("../subagent/db.zig").run_put(
        runner.project_db,
        testing.allocator,
        &.{ .id = "yw_a", .parent = "sup:s_1", .state = .running },
        "s_1",
        null,
    );
    const id = try approval_module.post(
        runner.project_db,
        T0,
        "yw_a",
        "sup:s_1",
        "n1",
        try body.encode(arena),
    );
    // The session's mode asks: only its user can answer, so the card opens.
    try runner.approval_watch();
    const opened = try fixture.take();
    defer testing.allocator.free(opened);
    try testing.expectEqual(@as(usize, 1), count(
        opened,
        "\"id\":1,\"method\":\"request/dialog\"",
    ));
    try testing.expect(count(opened, "Allow for subagent yw_a (bash): exec make all?") >= 1);
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"value\":\"Allow on" ++
        "ce\",\"author\":{\"id\":\"u_b\",\"name\":\"B\",\"via\":\"local\"}}}");
    try testing.expectEqualStrings("", runner.queue_card.request.items);
    const row = (try approval_module.get(runner.project_db, arena, id)).?;
    try testing.expectEqual(approval_module.Answer.allow_once, row.answer);
    try testing.expectEqualStrings("user", row.answered_by);
    // The row's asker accepts it with its nonce.
    const got = (try approval_module.reply(runner.project_db, arena, id, "yw_a", "n1", .deny)).?;
    try testing.expect(got.allowed());
}

/// The top session's approval queue: its runner, whose gate's policy is `policy`, and its
/// subagents mid, builder and sib. `cards` reads the cards from the wire.
const QueueTop = struct {
    const approval_module = @import("../policy/approval.zig");
    const subagents_db = @import("../subagent/db.zig");

    fixture: *Fixture,
    gate: PolicyGate,
    runner: Runner,
    arena_state: std.heap.ArenaAllocator,
    cards: Cards = .{},

    const Cards = struct {
        rpc: u64 = 0,
        kind: []const u8 = "",
        title: []const u8 = "",
        options: []const []const u8 = &.{},
        requests: u32 = 0,
        closures: u32 = 0,

        fn has(cards: *const Cards, label: []const u8) bool {
            for (cards.options) |option| if (std.mem.eql(u8, option, label)) return true;
            return false;
        }
    };

    const Dialog = struct {
        id: u64,
        params: struct {
            kind: []const u8,
            title: []const u8 = "",
            options: []const []const u8 = &.{},
        },
    };

    fn init(top: *QueueTop, policy_json: []const u8) !void {
        const fixture = try Fixture.init();
        errdefer fixture.deinit();
        const policy = try Policy.load(
            testing.allocator,
            &.{policy_json},
            .{ .project = fixture.root, .workspace = fixture.root },
        );
        top.* = .{
            .fixture = fixture,
            .gate = .init(testing.allocator, testing.io, policy, .main, fixture.clock.clock()),
            .runner = undefined,
            .arena_state = .init(testing.allocator),
        };
        errdefer top.gate.deinit();
        top.runner = try fixture.open();
        errdefer top.runner.close();
        top.gate.db = top.runner.writer.db;
        top.runner.approvals = top.gate.approval_server();
        for ([_][]const u8{ "mid", "builder", "sib" }) |id| try subagents_db.run_put(
            top.runner.project_db,
            testing.allocator,
            &.{ .id = id, .parent = "sup:s_1", .state = .running },
            "s_1",
            null,
        );
        try subagents_db.bell_put(top.runner.project_db, 40001, "sup:s_1", 1);
    }

    fn deinit(top: *QueueTop) void {
        top.runner.close();
        top.gate.deinit();
        top.arena_state.deinit();
        top.fixture.deinit();
    }

    fn arena(top: *QueueTop) std.mem.Allocator {
        return top.arena_state.allocator();
    }

    /// A subagent's request held by the top; `deadline` 0: in a minute.
    fn put(top: *QueueTop, origin: []const u8, action: []const u8, deadline: i64) !i64 {
        const body: approval_module.Body = .{
            .call = "c",
            .tool = "bash",
            .what = try top.arena().print("run {s}", .{action}),
            .actions = try top.arena().dupe([]const u8, &.{action}),
            .chain = try top.arena().dupe([]const u8, &.{origin}),
            .deadline = if (deadline != 0) deadline else top.fixture.clock.wall + 60_000,
        };
        return approval_module.post(
            top.runner.project_db,
            top.fixture.clock.wall,
            origin,
            "sup:s_1",
            "nonce",
            try body.encode(top.arena()),
        );
    }

    fn row(top: *QueueTop, id: i64) !approval_module.Row {
        return (try approval_module.get(top.runner.project_db, top.arena(), id)).?;
    }

    /// One pass of the queue, then the cards it sent.
    fn pass(top: *QueueTop) !void {
        top.runner.approval_checked_ms = 0;
        try top.runner.approval_watch();
        try top.read();
    }

    /// The wire since the last read: the last card's request and the cards that closed.
    fn read(top: *QueueTop) !void {
        const lines = try top.fixture.take();
        defer testing.allocator.free(lines);
        var it = std.mem.splitScalar(u8, lines, '\n');
        while (it.next()) |line| {
            if (std.mem.find(u8, line, "\"method\":\"request/dialog\"") != null) {
                const dialog = try std.json.parseFromSliceLeaky(
                    Dialog,
                    top.arena(),
                    line,
                    .{ .ignore_unknown_fields = true, .allocate = .alloc_always },
                );
                top.cards.requests += 1;
                top.cards.rpc = dialog.id;
                top.cards.kind = dialog.params.kind;
                top.cards.title = dialog.params.title;
                top.cards.options = dialog.params.options;
            } else if (std.mem.find(u8, line, "\"type\":\"request.resolved\"") != null and
                std.mem.find(u8, line, "\"decision\":{\"cancelled\":true}") != null)
            {
                top.cards.closures += 1;
            }
        }
    }

    /// The host's answer to the open card, then a pass.
    fn answer(top: *QueueTop, result: []const u8) !void {
        try top.runner.handle_line(try top.arena().print(
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}",
            .{ top.cards.rpc, result },
        ));
        try top.pass();
    }

    fn choose(top: *QueueTop, value: []const u8) !void {
        try top.answer(try top.arena().print("{{\"value\":\"{s}\"}}", .{value}));
    }

    fn card_open(top: *const QueueTop) bool {
        return top.runner.queue_card.request.items.len > 0;
    }
};

test "runner: approval queue: code and deadlines while a card is open; FIFO; who else waits" {
    var top: QueueTop = undefined;
    try top.init("{\"rules\":[{\"allow\":\"exec make *\"},{\"ask\":\"exec npm *\"}]}");
    defer top.deinit();
    const r1 = try top.put("builder", "exec npm publish", 0);
    try top.pass();
    try testing.expectEqual(@as(u32, 1), top.cards.requests);
    try testing.expectEqualStrings("select", top.cards.kind);
    try testing.expect(std.mem.find(u8, top.cards.title, "subagent builder") != null);
    const r2 = try top.put("sib", "exec make all", 0);
    const r3 = try top.put("sib", "exec npm test", top.fixture.clock.wall - 1);
    try QueueTop.subagents_db.run_put(
        top.runner.project_db,
        testing.allocator,
        &.{ .id = "gone", .parent = "sup:s_1", .state = .done },
        "s_1",
        null,
    );
    const r4 = try top.put("gone", "exec npm ls", 0);
    try top.pass();
    // Code answers while the card is open.
    var x = try top.row(r2);
    try testing.expectEqual(QueueTop.approval_module.Answer.allow_once, x.answer);
    try testing.expectEqualStrings("sup:s_1", x.answered_by);
    // A passed deadline is a timeout while the card is open.
    x = try top.row(r3);
    try testing.expectEqual(QueueTop.approval_module.Answer.timeout, x.answer);
    try testing.expectEqualStrings("policy", x.answered_by);
    // An ended subagent's ask.
    x = try top.row(r4);
    try testing.expectEqual(QueueTop.approval_module.Answer.unattended, x.answer);
    try testing.expectEqualStrings("policy", x.answered_by);
    try testing.expectEqualStrings("gone ended", x.note);
    // The card stays open.
    try testing.expectEqual(@as(u32, 1), top.cards.requests);
    try testing.expectEqual(@as(u32, 0), top.cards.closures);
    try testing.expectEqual(QueueTop.approval_module.Answer.none, (try top.row(r1)).answer);
    // FIFO: two asks queue behind the card.
    const r5 = try top.put("sib", "exec npm whoami", 0);
    const r6 = try top.put("mid", "exec npm view", 0);
    try top.pass();
    try testing.expectEqual(@as(u32, 1), top.cards.requests);
    try top.choose("Allow once");
    x = try top.row(r1);
    try testing.expectEqual(QueueTop.approval_module.Answer.allow_once, x.answer);
    try testing.expectEqualStrings("user", x.answered_by);
    // The next card is the oldest ask, and it names who else waits.
    try testing.expectEqual(@as(u32, 2), top.cards.requests);
    try testing.expect(std.mem.find(u8, top.cards.title, "subagent sib") != null);
    try testing.expect(std.mem.find(u8, top.cards.title, "exec npm whoami") != null);
    try testing.expect(std.mem.find(u8, top.cards.title, "1 more waiting (mid)") != null);
    // One ask, one subagent.
    try testing.expect(!top.cards.has("One by one"));
    try testing.expect(!top.cards.has("Deny all from subagent sib"));
    try top.choose("Allow once");
    try testing.expectEqual(QueueTop.approval_module.Answer.allow_once, (try top.row(r5)).answer);
    try testing.expectEqual(@as(u32, 3), top.cards.requests);
    try testing.expect(std.mem.find(u8, top.cards.title, "subagent mid") != null);
    try testing.expect(std.mem.find(u8, top.cards.title, "more waiting") == null);
    try top.choose("Deny");
    try testing.expectEqualStrings("input", top.cards.kind);
    try testing.expectEqualStrings(
        "Why not? (optional: the model sees this note)",
        top.cards.title,
    );
    try top.choose("not now");
    x = try top.row(r6);
    try testing.expectEqual(QueueTop.approval_module.Answer.deny, x.answer);
    try testing.expectEqualStrings("user", x.answered_by);
    try testing.expectEqualStrings("not now", x.note);
    try testing.expectEqual(@as(usize, 0), top.runner.approval_queue.items.len);
    try testing.expect(!top.card_open());
}

test "runner: approval queue: one answer settles a group; deny all from a subagent; one by one" {
    var top: QueueTop = undefined;
    try top.init("{\"rules\":[{\"ask\":\"exec npm *\"}]}");
    defer top.deinit();
    const r1 = try top.put("builder", "exec npm publish", 0);
    const r2 = try top.put("sib", "exec npm whoami", 0);
    const r3 = try top.put("sib", "exec npm publish", 0);
    const r4 = try top.put("sib", "exec npm token", 0);
    try top.pass();
    // The grouped card shows every chain.
    const title = top.cards.title;
    try testing.expect(std.mem.find(u8, title, "2 asks of the same actions") != null);
    try testing.expect(std.mem.find(
        u8,
        title,
        "\n- subagent builder: run exec npm publish (Chain: builder)",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        title,
        "\n- subagent sib: run exec npm publish (Chain: sib)",
    ) != null);
    try testing.expect(std.mem.find(u8, title, "2 more waiting (sib)") != null);
    try testing.expect(top.cards.has("Allow once (all 2)"));
    try testing.expect(top.cards.has("One by one"));
    try testing.expect(!top.cards.has("Deny all from subagent builder"));
    try top.choose("Allow once (all 2)");
    for ([_]i64{ r1, r3 }) |id| {
        const x = try top.row(id);
        try testing.expectEqual(QueueTop.approval_module.Answer.allow_once, x.answer);
        try testing.expectEqualStrings("user", x.answered_by);
    }
    // sib has two asks.
    try testing.expect(std.mem.find(u8, top.cards.title, "exec npm whoami") != null);
    try testing.expect(top.cards.has("Deny all from subagent sib"));
    try top.choose("Deny all from subagent sib");
    try testing.expectEqualStrings("input", top.cards.kind);
    try top.choose("no tokens");
    for ([_]i64{ r2, r4 }) |id| {
        const x = try top.row(id);
        try testing.expectEqual(QueueTop.approval_module.Answer.deny, x.answer);
        try testing.expectEqualStrings("user", x.answered_by);
        try testing.expectEqualStrings("no tokens", x.note);
    }
    try testing.expect(!top.card_open());
    // One by one.
    const r5 = try top.put("builder", "exec npm publish --tag a", 0);
    const r6 = try top.put("sib", "exec npm publish --tag a", 0);
    try top.pass();
    try testing.expect(top.cards.has("One by one"));
    try top.choose("One by one");
    // The head alone.
    try testing.expect(top.cards.has("Allow once"));
    try testing.expect(std.mem.find(u8, top.cards.title, "asks of the same actions") == null);
    try testing.expect(std.mem.find(u8, top.cards.title, "subagent builder") != null);
    try top.choose("Allow once");
    try testing.expectEqual(QueueTop.approval_module.Answer.allow_once, (try top.row(r5)).answer);
    try testing.expectEqual(QueueTop.approval_module.Answer.none, (try top.row(r6)).answer);
    try testing.expect(std.mem.find(u8, top.cards.title, "subagent sib") != null);
    // A card the app closes is a deny.
    try top.answer("{\"cancelled\":true}");
    const x = try top.row(r6);
    try testing.expectEqual(QueueTop.approval_module.Answer.deny, x.answer);
    try testing.expectEqualStrings("user", x.answered_by);
    try testing.expect(!top.card_open());
}

test "runner: approval queue: a subagent's ask carries its deadline; the card ends there" {
    var top: QueueTop = undefined;
    const policy_json = "{\"ask_timeout_s\":1,\"rules\":[{\"ask\":\"exec npm *\"}]}";
    try top.init(policy_json);
    defer top.deinit();
    const policy = try Policy.load(
        testing.allocator,
        &.{policy_json},
        .{ .project = top.fixture.root, .workspace = top.fixture.root },
    );
    var mid: PolicyGate = .init(
        testing.allocator,
        testing.io,
        policy,
        .subagent,
        top.fixture.clock.clock(),
    );
    defer mid.deinit();
    mid.run = "mid";
    mid.asker = .{ .db = top.runner.project_db };
    const seam = mid.agent_gate();
    const asked_at = top.fixture.clock.wall;
    const posted = seam.post(top.arena(), .{
        .id = "c9",
        .name = "bash",
        .args = "{\"command\":\"npm ci\"}",
    });
    try testing.expect(posted == .pending);
    // The request is put, and its body carries the deadline.
    var rows = try top.runner.project_db.prepare("SELECT id, body FROM approval");
    defer rows.finalize();
    try testing.expect(try rows.step());
    const id = rows.column_int(0);
    const body = (try QueueTop.approval_module.Body.decode(
        top.arena(),
        try top.arena().dupe(u8, rows.column_text(1)),
    )).?;
    try testing.expectEqual(asked_at + 1000, body.deadline);
    try top.pass();
    try testing.expectEqual(@as(u32, 1), top.cards.requests);
    try testing.expect(top.card_open());
    top.fixture.clock.advance_ns(1100 * std.time.ns_per_ms);
    try top.pass();
    // Past the deadline: a timeout, and the card is closed.
    const x = try top.row(id);
    try testing.expectEqual(QueueTop.approval_module.Answer.timeout, x.answer);
    try testing.expectEqualStrings("policy", x.answered_by);
    try testing.expectEqual(@as(u32, 1), top.cards.closures);
    try testing.expect(!top.card_open());
    // The asking subagent's model gets the timeout as a deny.
    const settled = seam.settle(top.arena(), posted.pending);
    try testing.expect(std.mem.startsWith(
        u8,
        settled.deny,
        "Blocked: nobody answered the approval in time, so the ask is a deny",
    ));
}

test "runner: an ask opens request/approval; the first answer resolves it, a late one gets conflict" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var gate = try ask_gate(fixture);
    defer gate.deinit();
    var runner = try approval_runner(fixture, &gate);
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"write out.txt\"}}}");
    try run_turn(&runner);
    // The turn waits on the card.
    try testing.expect(runner.busy());
    try testing.expect(!runner.wants_step());
    const opened = try fixture.take();
    defer testing.allocator.free(opened);
    try testing.expectEqual(@as(usize, 1), count(opened, "\"type\":\"request.opened\""));
    try testing.expectEqual(@as(usize, 1), count(
        opened,
        "\"id\":1,\"method\":\"request/approval\"",
    ));
    // The request item's item.started, request.opened and request/approval carry the same
    // request. The mode's card: the tool in the title, the path as message and reason, once
    // or deny.
    try testing.expectEqual(@as(usize, 3), count(opened, "\"kind\":\"tool\",\"reason\":\"out.txt" ++
        "\",\"title\":\"Allow write?\",\"message\":\"out.txt\",\"available_decisions\":[\"once\"" ++
        ",\"deny\"]"));
    try testing.expectEqual(@as(usize, 0), count(opened, "\"type\":\"turn.completed\""));
    const request = try testing.allocator.dupe(u8, runner.open_request());
    defer testing.allocator.free(request);

    // The host's reply: the first client answer with its author.
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"decision\":\"once\",\"au" ++
        "thor\":{\"id\":\"u_b\",\"name\":\"B\",\"via\":\"local\"}}}");
    try testing.expectEqualStrings("", runner.open_request());
    try run_turn(&runner);
    const resolved = try fixture.take();
    defer testing.allocator.free(resolved);
    try testing.expectEqual(@as(usize, 1), count(resolved, "\"type\":\"request.resolved\""));
    // request.resolved and the answer of the request item's item.completed.
    try testing.expectEqual(@as(usize, 2), count(
        resolved,
        "\"decision\":\"once\",\"author\":{\"id\":\"u_b\"",
    ));
    try testing.expect(count(resolved, "fake tool ran: write") >= 1);
    try testing.expectEqual(@as(usize, 1), count(resolved, "\"type\":\"turn.completed\""));

    // A late request/respond gets conflict; an unknown request gets not_found.
    var buffer: [256]u8 = undefined;
    try runner.handle_line(try std.mem.print(&buffer, "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\"" ++
        ":\"request/respond\",\"params\":{{\"session\":\"s_1\",\"request\":\"{s}\",\"decision\":" ++
        "\"deny\"}}}}", .{request}));
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"request/respond\",\"param" ++
        "s\":{\"session\":\"s_1\",\"request\":\"rq_none\",\"decision\":\"deny\"}}");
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
    // The answer time is set, and it is not before the ask.
    var db = try @import("../store/sqlite.zig").Db.open(path, .read_only);
    defer db.close();
    var timed = try db.prepare("SELECT answered_at > 0 AND answered_at >= at FROM policy_event");
    defer timed.finalize();
    try testing.expect(try timed.step());
    try testing.expectEqual(@as(i64, 1), timed.column_int(0));
}

test "runner: an error reply to request/approval keeps it open; request/respond answers it" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var gate = try ask_gate(fixture);
    defer gate.deinit();
    var runner = try approval_runner(fixture, &gate);
    defer runner.close();
    try start_turn(&runner, 1);
    const opened = try fixture.take();
    defer testing.allocator.free(opened);
    try testing.expectEqual(@as(usize, 1), count(
        opened,
        "\"id\":1,\"method\":\"request/approval\"",
    ));
    // A client that cannot answer: the turn still waits on the card.
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32601,\"message\"" ++
        ":\"method not found\"}}");
    try run_turn(&runner);
    try testing.expect(runner.busy());
    try testing.expect(runner.open_request().len > 0);
    const waiting = try fixture.take();
    defer testing.allocator.free(waiting);
    try testing.expectEqual(@as(usize, 0), count(waiting, "\"type\":\"request.resolved\""));
    try testing.expectEqual(@as(usize, 0), count(waiting, "fake tool"));
    try respond(&runner, 2, "once");
    try run_turn(&runner);
    const resolved = try fixture.take();
    defer testing.allocator.free(resolved);
    // request.resolved and the answer of the request item's item.completed.
    try testing.expectEqual(@as(usize, 2), count(resolved, "\"decision\":\"once\""));
    try testing.expect(count(resolved, "fake tool ran: write") >= 1);
    try testing.expectEqual(@as(usize, 1), count(resolved, "\"type\":\"turn.completed\""));
}

test "runner: request/respond deny refuses the call; an interrupt cancels an open request" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var gate = try ask_gate(fixture);
    defer gate.deinit();
    var runner = try approval_runner(fixture, &gate);
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"go\"}}}");
    try run_turn(&runner);
    // The mode's card offers no grant: a session answer is refused and the card stays open.
    try respond(&runner, 5, "session");
    try testing.expect(runner.open_request().len > 0);
    var buffer: [256]u8 = undefined;
    try runner.handle_line(try std.mem.print(&buffer, "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\"" ++
        ":\"request/respond\",\"params\":{{\"session\":\"s_1\",\"request\":\"{s}\",\"decision\":" ++
        "\"deny\"}}}}", .{runner.open_request()}));
    try run_turn(&runner);
    const denied = try fixture.take();
    defer testing.allocator.free(denied);
    try testing.expectEqual(@as(usize, 1), count(denied, "\"id\":5,\"error\":{\"code\":-32602"));
    try testing.expectEqual(@as(usize, 1), count(denied, "\"id\":2,\"result\":{\"seq\":"));
    try testing.expect(count(denied, "fake tool refused: the user denied it") >= 1);

    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"again\"}}}");
    try run_turn(&runner);
    try testing.expect(runner.open_request().len > 0);
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"turn/interrupt\",\"params" ++
        "\":{\"session\":\"s_1\"}}");
    const cancelled = try fixture.take();
    defer testing.allocator.free(cancelled);
    // request.resolved and the answer of the request item's item.completed.
    try testing.expectEqual(@as(usize, 2), count(cancelled, "\"decision\":\"cancel\""));
    try testing.expectEqual(@as(usize, 1), count(cancelled, "\"status\":\"interrupted\""));
    try testing.expect(!runner.busy());
    try testing.expectEqualStrings("", runner.open_request());
}

fn respond(runner: *Runner, id: u32, decision: []const u8) !void {
    var buffer: [256]u8 = undefined;
    try runner.handle_line(try std.mem.print(
        &buffer,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"request/respond\",\"params\":{{\"session" ++
            "\":\"s_1\",\"request\":\"{s}\",\"decision\":\"{s}\"}}}}",
        .{ id, runner.open_request(), decision },
    ));
}

/// A `request/respond` whose decision is the JSON `decision`.
fn respond_json(runner: *Runner, id: u32, decision: []const u8) !void {
    var buffer: [256]u8 = undefined;
    try runner.handle_line(try std.mem.print(
        &buffer,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"request/respond\",\"params\":{{\"session" ++
            "\":\"s_1\",\"request\":\"{s}\",\"decision\":{s}}}}}",
        .{ id, runner.open_request(), decision },
    ));
}

fn start_turn(runner: *Runner, id: u32) !void {
    var buffer: [160]u8 = undefined;
    try runner.handle_line(try std.mem.print(&buffer, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method" ++
        "\":\"turn/start\",\"params\":{{\"session\":\"s_1\",\"input\":{{\"text\":\"go\"}}}}}" ++
        "}", .{id}));
    try run_turn(runner);
}

test "runner: a policy card's Deny asks for a note, and the refusal carries the note" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const policy = try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"ask\":\"exec npm publish *\"}]}"},
        .{ .project = fixture.root, .workspace = fixture.root },
    );
    var gate: PolicyGate = .init(
        testing.allocator,
        testing.io,
        policy,
        .main,
        fixture.clock.clock(),
    );
    defer gate.deinit();
    fixture.fake.gate = gate.agent_gate();
    fixture.fake.tool = .{ .id = "c1", .name = "bash", .args = "{\"command\":\"npm publish\"}" };
    var runner = try Runner.open(
        testing.allocator,
        testing.io,
        &fixture.out.writer,
        fixture.options(fixture.root, null),
    );
    defer runner.close();
    gate.db = runner.writer.db;

    // The rule's card offers Deny; the Deny opens an input for the note, and the call waits.
    try start_turn(&runner, 1);
    try respond_json(&runner, 2, "{\"value\":\"Deny\"}");
    const denied = try fixture.take();
    defer testing.allocator.free(denied);
    // The request item's item.started, request.opened and request/dialog.
    try testing.expectEqual(@as(usize, 3), count(denied, "\"options\":[\"Allow once\",\"Allow" ++
        " for this session\",\"Always in this project\",\"Deny\"]}}"));
    // request.resolved and the answer of the request item's item.completed.
    try testing.expectEqual(@as(usize, 2), count(denied, "\"decision\":{\"value\":\"Deny\"}"));
    // The note's request item's item.started, request.opened and request/dialog.
    try testing.expectEqual(@as(usize, 3), count(denied, "\"kind\":\"input\",\"title\":\"Why" ++
        " not? (optional: the model sees this note)\""));
    try testing.expectEqual(@as(usize, 2), count(denied, "\"method\":\"request/dialog\""));
    try testing.expectEqual(@as(usize, 0), count(denied, "fake tool refused"));
    try testing.expect(runner.open_request().len > 0);

    // The client's note resolves the input; the model's refusal ends with the note.
    try respond_json(&runner, 3, "{\"value\":\" use the staging registry \"}");
    try run_turn(&runner);
    const noted = try fixture.take();
    defer testing.allocator.free(noted);
    // request.resolved and the answer of the request item's item.completed.
    try testing.expectEqual(@as(usize, 2), count(
        noted,
        "\"decision\":{\"value\":\" use the staging registry \"}",
    ));
    try testing.expectEqual(@as(usize, 1), count(noted, "\"id\":3,\"result\":{\"seq\":"));
    try testing.expect(count(
        noted,
        "fake tool refused: the user denied it: use the staging registry\"",
    ) >= 1);
    try testing.expectEqual(@as(usize, 0), count(noted, "\"type\":\"request.opened\""));
    try testing.expectEqualStrings("", runner.open_request());
}

test "runner: an allow_session answer leaves that action out of the next refusal and the next card" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const policy = try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"ask\":\"exec git push *\"},{\"ask\":\"exec npm publish *\"}," ++
            "{\"deny\":\"exec rm *\"}]}"},
        .{ .project = fixture.root, .workspace = fixture.root },
    );
    var gate: PolicyGate = .init(
        testing.allocator,
        testing.io,
        policy,
        .main,
        fixture.clock.clock(),
    );
    defer gate.deinit();
    fixture.fake.gate = gate.agent_gate();
    fixture.fake.tool = .{ .id = "c1", .name = "bash", .args = "{\"command\":\"git push\"}" };
    const session_file = try std.fs.path.join(
        testing.allocator,
        &.{ fixture.root, "session.json" },
    );
    defer testing.allocator.free(session_file);
    const local_file = try std.fs.path.join(testing.allocator, &.{ fixture.root, "local.json" });
    defer testing.allocator.free(local_file);
    var options = fixture.options(fixture.root, null);
    options.settings_files.session = session_file;
    options.settings_files.local = local_file;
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
    // The request item's item.started, request.opened and request/dialog carry the card.
    try testing.expectEqual(@as(usize, 3), count(granted, "\"kind\":\"select\",\"title\":\"Allow" ++
        " bash?\\n\\ngit push\\n\\nThe global policy asks: ask exec git push *\",\"options\":[\"" ++
        "Allow once\",\"Allow for this session\",\"Always in this project\",\"Deny\"]"));
    // request.resolved and the answer of the request item's item.completed.
    try testing.expectEqual(@as(usize, 2), count(
        granted,
        "\"decision\":{\"value\":\"Allow for this session\"}",
    ));
    try testing.expect(count(granted, "fake tool ran: bash") >= 1);
    try testing.expectEqual(@as(usize, 1), count(granted, "\"type\":\"settings.updated\""));
    const stored = try std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        session_file,
        testing.allocator,
        .limited(4096),
    );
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
    fixture.fake.tool = .{
        .id = "c1",
        .name = "bash",
        .args = "{\"command\":\"git push && npm publish\"}",
    };
    try start_turn(&runner, 4);
    const card = try fixture.take();
    defer testing.allocator.free(card);
    try testing.expectEqual(@as(usize, 1), count(card, "\"type\":\"request.opened\""));
    // The request item's item.started, request.opened and request/dialog.
    try testing.expectEqual(@as(usize, 3), count(
        card,
        "The global policy asks: ask exec npm publish *",
    ));
    try testing.expectEqual(@as(usize, 0), count(card, "asks: ask exec git push"));
    // The host's reply to the select: Deny.
    var reply_buffer: [96]u8 = undefined;
    try runner.handle_line(try std.mem.print(
        &reply_buffer,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"value\":\"Deny\"}}}}",
        .{runner.approval_rpc},
    ));
    // The Deny's note input: the host cancels it, so the refusal has no note.
    try runner.handle_line(try std.mem.print(
        &reply_buffer,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"cancelled\":true}}}}",
        .{runner.approval_rpc},
    ));
    try run_turn(&runner);
    const refused_card = try fixture.take();
    defer testing.allocator.free(refused_card);
    // request.resolved and the answer of the request item's item.completed.
    try testing.expectEqual(@as(usize, 2), count(
        refused_card,
        "\"decision\":{\"value\":\"Deny\"}",
    ));
    // request.resolved and the answer of the request item's item.completed.
    try testing.expectEqual(@as(usize, 2), count(
        refused_card,
        "\"decision\":{\"cancelled\":true}",
    ));
    try testing.expect(count(refused_card, "fake tool refused: the user denied it\"") >= 1);

    // The next refusal names the deny rule and leaves the granted action out.
    fixture.fake.tool = .{ .id = "c1", .name = "bash", .args = "{\"command\":\"rm a; git push\"}" };
    try start_turn(&runner, 6);
    const refused = try fixture.take();
    defer testing.allocator.free(refused);
    try testing.expect(count(refused, "deny exec rm *") >= 1);
    try testing.expectEqual(@as(usize, 0), count(refused, "git push"));
    // A grant never turns a deny into a card.
    try testing.expectEqual(@as(usize, 0), count(refused, "\"type\":\"request.opened\""));

    // "Always in this project" allows another action and stores it in the project's file.
    fixture.fake.tool = .{
        .id = "c1",
        .name = "bash",
        .args = "{\"command\":\"npm publish --dry-run\"}",
    };
    try start_turn(&runner, 7);
    try testing.expect(runner.open_request().len > 0);
    try respond_json(&runner, 8, "{\"value\":\"Always in this project\"}");
    try run_turn(&runner);
    const project_granted = try fixture.take();
    defer testing.allocator.free(project_granted);
    try testing.expect(count(project_granted, "fake tool ran: bash") >= 1);
    const local = try std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        local_file,
        testing.allocator,
        .limited(4096),
    );
    defer testing.allocator.free(local);
    try testing.expect(std.mem.find(u8, local, "\"exec npm publish --dry-run\"") != null);
    try start_turn(&runner, 9);
    const project_again = try fixture.take();
    defer testing.allocator.free(project_again);
    try testing.expectEqual(@as(usize, 0), count(project_again, "\"type\":\"request.opened\""));
    try testing.expect(count(project_again, "fake tool ran: bash") >= 1);
}

test "runner: /ymir-mode writes the session mode, starts no turn and makes the next call ask" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const policy = try Policy.load(
        testing.allocator,
        &.{},
        .{ .project = fixture.root, .workspace = fixture.root },
    );
    var gate: PolicyGate = .init(
        testing.allocator,
        testing.io,
        policy,
        .main,
        fixture.clock.clock(),
    );
    defer gate.deinit();
    gate.roots = .{ .project = fixture.root, .workspace = fixture.root };
    const session_file = try std.fs.path.join(
        testing.allocator,
        &.{ fixture.root, "session.json" },
    );
    defer testing.allocator.free(session_file);
    fixture.fake.tool = .{
        .id = "c1",
        .name = "write",
        .args = "{\"path\":\"out.txt\",\"content\":\"APPROVED\"}",
    };
    fixture.fake.gate = gate.agent_gate();
    const local_file = try std.fs.path.join(
        testing.allocator,
        &.{ fixture.root, "local.json" },
    );
    defer testing.allocator.free(local_file);
    try put(fixture, "local.json", "{\"policy_enabled\":\"on\"}");
    var options = fixture.options(fixture.root, null);
    options.settings_files.local = local_file;
    options.settings_files.session = session_file;
    options.policy = gate.policy_sink();
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();

    // Auto: the write runs without a card.
    try start_turn(&runner, 1);
    const auto = try fixture.take();
    defer testing.allocator.free(auto);
    try testing.expectEqual(@as(usize, 0), count(auto, "\"type\":\"request.opened\""));
    try testing.expect(count(auto, "fake tool ran: write") >= 1);

    // An unknown mode: an error, nothing written.
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"/ymir-mode lax\"}}}");
    const bad = try fixture.take();
    defer testing.allocator.free(bad);
    try testing.expectEqual(@as(usize, 1), count(bad, "\"id\":2,\"error\":"));
    try testing.expectEqual(@as(usize, 1), count(bad, "unknown security mode"));
    try testing.expectEqual(@as(usize, 0), count(bad, "\"type\":"));

    // ask: a session write with item "", no turn and no user item.
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"/ymir-mode ask\"}}}");
    try testing.expect(!runner.busy());
    const set = try fixture.take();
    defer testing.allocator.free(set);
    try testing.expectEqual(@as(usize, 1), count(
        set,
        "\"id\":3,\"result\":{\"item\":\"\",\"queued\":false,\"seq\":",
    ));
    try testing.expectEqual(@as(usize, 1), count(set, "\"type\":\"settings.updated\""));
    try testing.expectEqual(@as(usize, 0), count(set, "\"type\":\"turn.started\""));
    try testing.expectEqual(@as(usize, 0), count(set, "user_message"));
    // As the reference: the mode write sends no status line before the next turn.
    try testing.expectEqual(@as(usize, 0), count(set, "\"type\":\"status.updated\""));
    const stored = try std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        session_file,
        testing.allocator,
        .limited(4096),
    );
    defer testing.allocator.free(stored);
    try testing.expect(std.mem.find(u8, stored, "\"mode\"") != null);
    try testing.expect(std.mem.find(u8, stored, "\"ask\"") != null);

    // The same write again changes no file and still holds.
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"/ymir-mode ask\"}}}");
    const again = try fixture.take();
    defer testing.allocator.free(again);
    try testing.expectEqual(@as(usize, 1), count(again, "\"id\":4,\"result\":{\"item\":\"\""));
    try testing.expectEqual(@as(usize, 0), count(again, "\"type\":\"settings.updated\""));

    // The next write asks.
    try start_turn(&runner, 5);
    const card = try fixture.take();
    defer testing.allocator.free(card);
    try testing.expectEqual(@as(usize, 1), count(card, "\"type\":\"request.opened\""));
    // The request item's item.started, request.opened and the call to the host.
    try testing.expectEqual(@as(usize, 3), count(card, "\"title\":\"Allow write?\""));
    try respond(&runner, 6, "once");
    try run_turn(&runner);
    try testing.expect(!runner.busy());
}

test "runner: /ymir-sandbox writes the session switch, starts no turn, refuses an agent's off and shows the header" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const session_file = try std.fs.path.join(
        testing.allocator,
        &.{ fixture.root, "session.json" },
    );
    defer testing.allocator.free(session_file);
    var options = fixture.options(fixture.root, null);
    options.settings_files.session = session_file;
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();

    // A bad word: an error that names it, nothing written.
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"/ymir-sandbox maybe\"}}}");
    const bad = try fixture.take();
    defer testing.allocator.free(bad);
    try testing.expectEqual(@as(usize, 1), count(bad, "\"id\":1,\"error\":"));
    try testing.expectEqual(@as(usize, 1), count(bad, "/ymir-sandbox on|off, not \\\"maybe\\\""));
    try testing.expectEqual(@as(usize, 0), count(bad, "\"type\":"));

    // An agent's text (a subagent's task) does not turn the sandbox off.
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"/ymir-sandbox off\"},\"author\":" ++
        "{\"id\":\"agent\",\"name\":\"\",\"via\":\"agent\"}}}");
    const refused = try fixture.take();
    defer testing.allocator.free(refused);
    try testing.expectEqual(@as(usize, 1), count(refused, "\"id\":2,\"error\":"));
    try testing.expectEqual(@as(usize, 1), count(refused, "only the user turns the sandbox off"));
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().statFile(testing.io, session_file, .{}),
    );

    // The user's off: a session write with item "", no turn, and the header line.
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"/ymir-sandbox off\"}}}");
    try testing.expect(!runner.busy());
    const off = try fixture.take();
    defer testing.allocator.free(off);
    try testing.expectEqual(@as(usize, 1), count(
        off,
        "\"id\":3,\"result\":{\"item\":\"\",\"queued\":false,\"seq\":",
    ));
    try testing.expectEqual(@as(usize, 1), count(off, "\"type\":\"settings.updated\""));
    try testing.expectEqual(@as(usize, 0), count(off, "\"type\":\"turn.started\""));
    try testing.expectEqual(@as(usize, 1), count(
        off,
        "\"status_line\":\"auto \u{b7} no sandbox\"",
    ));
    try testing.expectEqual(@as(usize, 1), count(off, "\"x-ymir/status_key\":\"switches\""));
    const stored = try std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        session_file,
        testing.allocator,
        .limited(4096),
    );
    defer testing.allocator.free(stored);
    try testing.expect(std.mem.find(u8, stored, "\"sandbox\"") != null);
    try testing.expect(std.mem.find(u8, stored, "\"off\"") != null);

    // The mode is the other switch. As the reference: a mode write sends no status line; the
    // next status line shows both.
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"/ymir-mode full\"}}}");
    const mode = try fixture.take();
    defer testing.allocator.free(mode);
    try testing.expectEqual(@as(usize, 0), count(mode, "\"type\":\"status.updated\""));

    // An agent may turn it on again.
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"/ymir-sandbox on\"},\"author\":" ++
        "{\"id\":\"agent\",\"name\":\"\",\"via\":\"agent\"}}}");
    const on = try fixture.take();
    defer testing.allocator.free(on);
    try testing.expectEqual(@as(usize, 1), count(on, "\"id\":5,\"result\":{\"item\":\"\""));
    try testing.expectEqual(@as(usize, 1), count(on, "\"status_line\":\"full \u{b7} sandbox\""));
}

// no reference test: `git grep -n "ymir-sandbox level" a0301b53d` finds nothing; the rules are
// the user's slider ruling (docs/lessons/decisions/, the "sandbox levels" lesson) and the
// agent rule of `/ymir-sandbox off` above.
test "runner: /ymir-sandbox level writes the session level; an agent may only go stricter" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const session_file = try std.fs.path.join(
        testing.allocator,
        &.{ fixture.root, "session.json" },
    );
    defer testing.allocator.free(session_file);
    var options = fixture.options(fixture.root, null);
    options.settings_files.session = session_file;
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();

    // An unknown level: an error that names the levels, nothing written.
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"/ymir-sandbox level turbo\"}}}");
    const bad = try fixture.take();
    defer testing.allocator.free(bad);
    try testing.expectEqual(@as(usize, 1), count(bad, "\"id\":1,\"error\":"));
    try testing.expectEqual(@as(usize, 1), count(bad, "/ymir-sandbox level off|floor_state|" ++
        "floor_secrets|floor_startup|open|standard|guarded|locked, not \\\"turbo\\\""));
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().statFile(testing.io, session_file, .{}),
    );

    // An agent's text does not lower the level (standard, the default, to open).
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"/ymir-sandbox level open\"},\"author\":" ++
        "{\"id\":\"agent\",\"name\":\"\",\"via\":\"agent\"}}}");
    const refused = try fixture.take();
    defer testing.allocator.free(refused);
    try testing.expectEqual(@as(usize, 1), count(refused, "\"id\":2,\"error\":"));
    try testing.expectEqual(
        @as(usize, 1),
        count(refused, "only the user lowers the sandbox level"),
    );
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().statFile(testing.io, session_file, .{}),
    );

    // An agent may go stricter: a session write, no turn, the sandbox still on.
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"/ymir-sandbox level guarded\"},\"author\":" ++
        "{\"id\":\"agent\",\"name\":\"\",\"via\":\"agent\"}}}");
    const guarded = try fixture.take();
    defer testing.allocator.free(guarded);
    try testing.expectEqual(@as(usize, 1), count(guarded, "\"id\":3,\"result\":{\"item\":\"\""));
    try testing.expectEqual(@as(usize, 0), count(guarded, "\"type\":\"turn.started\""));
    try testing.expectEqual(
        @as(usize, 1),
        count(guarded, "\"status_line\":\"auto \u{b7} sandbox\""),
    );
    const stored = try std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        session_file,
        testing.allocator,
        .limited(4096),
    );
    defer testing.allocator.free(stored);
    try testing.expect(std.mem.find(u8, stored, "\"sandbox_level\"") != null);
    try testing.expect(std.mem.find(u8, stored, "\"guarded\"") != null);

    // The user's off removes every lock: the header says no sandbox.
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"/ymir-sandbox level off\"}}}");
    const off = try fixture.take();
    defer testing.allocator.free(off);
    try testing.expectEqual(@as(usize, 1), count(off, "\"id\":4,\"result\":{\"item\":\"\""));
    try testing.expectEqual(
        @as(usize, 1),
        count(off, "\"status_line\":\"auto \u{b7} no sandbox\""),
    );
}

test "runner: another /ymir- text is no prompt: idle or busy, the reply has item \"\" and no event" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var runner = try Runner.open(
        testing.allocator,
        testing.io,
        &fixture.out.writer,
        fixture.options(fixture.root, null),
    );
    defer runner.close();

    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"/ymir-subagents {}\"}}}");
    try testing.expect(!runner.busy());
    const idle = try fixture.take();
    defer testing.allocator.free(idle);
    try testing.expectEqual(@as(usize, 1), count(
        idle,
        "\"id\":1,\"result\":{\"item\":\"\",\"queued\":false,\"seq\":",
    ));
    try testing.expectEqual(@as(usize, 0), count(idle, "\"type\":"));

    // While a turn runs: no queue entry and no steer.
    try start_turn(&runner, 2);
    const started = try fixture.take();
    testing.allocator.free(started);
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"/ymir-subagents {}\"}}}");
    const busy = try fixture.take();
    defer testing.allocator.free(busy);
    try testing.expectEqual(@as(usize, 1), count(
        busy,
        "\"id\":3,\"result\":{\"item\":\"\",\"queued\":false,\"seq\":",
    ));
    try testing.expectEqual(@as(usize, 0), count(busy, "\"type\":"));
    try testing.expectEqual(@as(u32, 0), runner.queue.len());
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
        var runner = try Runner.open(
            testing.allocator,
            testing.io,
            &fixture.out.writer,
            fixture.options(launch, null),
        );
        defer runner.close();
        try testing.expectEqualStrings(launch, runner.work);
        try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/read\",\"para" ++
            "ms\":{\"session\":\"s_1\"}}");
        const lines = try fixture.take();
        defer testing.allocator.free(lines);
        // session/read lists the agent's settings only; the project is the root path.
        try testing.expect(std.mem.find(u8, lines, Runner.WORK_DIR_KEY) == null);
        try testing.expect(std.mem.find(u8, lines, Runner.PROJECT_ROOT_KEY) == null);
        try testing.expect(std.mem.find(u8, lines, "/a/b\"") == null);
        try testing.expectEqualStrings(launch, runner.work);
        try testing.expect(std.mem.find(u8, lines, runner.root) != null);
    }
    {
        // A stored session keeps its folder whatever the setting says now.
        try fixture.tmp.dir.writeFile(
            testing.io,
            .{ .sub_path = "settings.json", .data = "{\"session_start\":\"git_root\"}" },
        );
        const settings = try std.fs.path.join(
            testing.allocator,
            &.{ fixture.root, "settings.json" },
        );
        defer testing.allocator.free(settings);
        var runner = try Runner.open(
            testing.allocator,
            testing.io,
            &fixture.out.writer,
            fixture.options(fixture.root, settings),
        );
        defer runner.close();
        try testing.expectEqualStrings(launch, runner.work);

        // A new session with git_root works in the project root.
        var other_options = fixture.options(launch, settings);
        other_options.session = "s_2";
        var other = try Runner.open(
            testing.allocator,
            testing.io,
            &fixture.out.writer,
            other_options,
        );
        defer other.close();
        try testing.expectEqualStrings(fixture.root, other.work);
    }
    fixture.out.clearRetainingCapacity();
}

/// The session's setting rows as "key=value\n" lines, in key order.
fn setting_rows(arena: std.mem.Allocator, path: [:0]const u8) ![]const u8 {
    var db = try @import("../store/sqlite.zig").Db.open(path, .read_only);
    defer db.close();
    var statement = try db.prepare("SELECT key, value FROM setting ORDER BY key");
    defer statement.finalize();
    var rows: std.ArrayList(u8) = .empty;
    while (try statement.step()) {
        try rows.print(arena, "{s}={s}\n", .{ statement.column_text(0), statement.column_text(1) });
    }
    return rows.items;
}

test "runner: opening a session with events and no backend row writes no setting row" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    {
        var runner = try Runner.open(
            testing.allocator,
            testing.io,
            &fixture.out.writer,
            fixture.options(fixture.root, null),
        );
        defer runner.close();
        try start_turn(&runner, 1);
    }
    fixture.out.clearRetainingCapacity();
    const path = try fixture.db_path();
    defer testing.allocator.free(path);
    // As a server that stores no backend row wrote it.
    {
        var db = try @import("../store/sqlite.zig").Db.open(path, .read_write);
        defer db.close();
        try db.exec("DELETE FROM setting WHERE key = 'backend'");
    }
    const before = try setting_rows(arena, path);
    {
        var runner = try Runner.open(
            testing.allocator,
            testing.io,
            &fixture.out.writer,
            fixture.options(fixture.root, null),
        );
        defer runner.close();
        try testing.expect(runner.writer.last_seq > 0);
        try testing.expect(runner.backend == .ymir);
    }
    fixture.out.clearRetainingCapacity();
    try testing.expectEqualStrings(before, try setting_rows(arena, path));
    try testing.expectEqual(@as(usize, 0), count(before, Runner.BACKEND_KEY ++ "="));
}

// reference: src/runner/runner.odin:135-137,225-234 (typed cause and failure text)
test "project sharing: a newer project reports Newer, not Project" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const store = @import("../store/store.zig");
    try fixture.tmp.dir.createDirPath(testing.io, ".ymir/local");
    const path = try testing.allocator.printSentinel(
        "{s}/.ymir/local/project.db",
        .{fixture.root},
        0,
    );
    defer testing.allocator.free(path);
    {
        var db = try store.Db.open(path, .read_write_create);
        defer db.close();
        try db.set_user_version(99);
    }
    try testing.expectError(error.Newer, fixture.open());
    var buffer: [128]u8 = undefined;
    try testing.expectEqualStrings(
        "the session runner did not open: Newer",
        Runner.open_error_text(&buffer, "s_1", error.Newer, 0),
    );
}

test "runner: opening a session makes the project id and the local folder's .gitignore" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var runner = try Runner.open(
        testing.allocator,
        testing.io,
        &fixture.out.writer,
        fixture.options(fixture.root, null),
    );
    defer runner.close();
    try testing.expect(@import("../platform/project.zig").valid_id(runner.project_id));
    // The databases and sessions in the local folder stay out of the user's git status and
    // out of the tree print of each batch.
    const path = try std.fs.path.join(
        testing.allocator,
        &.{ fixture.root, ".ymir", "local", ".gitignore" },
    );
    defer testing.allocator.free(path);
    const ignore = try std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        path,
        testing.allocator,
        .limited(64),
    );
    defer testing.allocator.free(ignore);
    try testing.expectEqualStrings("*\n", ignore);
    const json_path = try std.fs.path.join(
        testing.allocator,
        &.{ fixture.root, ".ymir", "local", "project.json" },
    );
    defer testing.allocator.free(json_path);
    const json = try std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        json_path,
        testing.allocator,
        .limited(128),
    );
    defer testing.allocator.free(json);
    const expected = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"id\": \"{s}\", \"version\": 1}}\n",
        .{runner.project_id},
    );
    defer testing.allocator.free(expected);
    try testing.expectEqualStrings(expected, json);
}

// reference: src/project/project_test.odin:102 (bare fixture; observe through Runner.open)
test "runner: a bare repository has no project state" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const bare = fixture.root;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const git = try @import("safe_root").run_git(arena, io, .{
        .args = &.{ "init", "-q", "--bare" },
        .cwd = .{ .path = bare },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
    });
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, git.term);
    if (fixture.open()) |runner| {
        var unexpected = runner;
        unexpected.close();
        return error.UnexpectedBareProject;
    } else |err| {
        try testing.expectEqual(error.Project, err);
    }
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(io, ".ymir", .{}));
}

/// Opens the runner with a project local and a session settings file in the fixture's root.
fn open_with_files(fixture: *Fixture, local: []const u8, session_file: []const u8) !Runner {
    var options = fixture.options(fixture.root, null);
    options.settings_files = .{ .local = local, .session = session_file };
    return Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
}

fn settings_paths(fixture: *Fixture) ![2][]u8 {
    const local = try std.fs.path.join(testing.allocator, &.{ fixture.root, "local.json" });
    errdefer testing.allocator.free(local);
    const session_file = try std.fs.path.join(
        testing.allocator,
        &.{ fixture.root, "session.json" },
    );
    return .{ local, session_file };
}

fn put(fixture: *Fixture, name: []const u8, data: []const u8) !void {
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = data });
}

const RELOAD = "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"x-ymir/settings/reload\",\"params\":" ++
    "{\"session\":\"s_1\"}}";

fn layer_value(
    runner: *const Runner,
    layer: @import("../settings/table.zig").Layer,
    key: []const u8,
) ?[]const u8 {
    return runner.settings.stack.get(layer).get(key);
}

test "runner: a user language stays after a runner restart and after a reload; no change, same table" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const names = try settings_paths(fixture);
    defer for (names) |name| testing.allocator.free(name);
    const languages_value = "[{\"id\":\"zq\",\"extensions\":[\".zq\"]}]";
    try put(fixture, "local.json", "{\"languages\":" ++ languages_value ++ "}");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const expected = try @import("../settings/languages.zig").merge(
        arena_state.allocator(),
        &.{languages_value},
    );
    {
        var runner = try open_with_files(fixture, names[0], names[1]);
        defer runner.close();
        try testing.expect(runner.languages.find("zq") != null);
    }
    var runner = try open_with_files(fixture, names[0], names[1]);
    defer runner.close();
    // After a runner restart.
    try testing.expectEqual(@as(?u32, 0), runner.languages.find("zq"));
    try runner.handle_line(RELOAD);
    const reply = try fixture.take();
    defer testing.allocator.free(reply);
    try testing.expect(count(reply, "\"result\":{\"value\":{\"rev\":0,\"changed\":false}}") == 1);
    // After a reload.
    try testing.expectEqual(@as(?u32, 0), runner.languages.find("zq"));
    // A reload with no file change gives the same table.
    try testing.expect(runner.languages.equal(&expected));
    try testing.expect(runner.languages.find("go") != null);
}

test "runner: a reload reads checks.json again and names a file that is not valid JSON" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const names = try settings_paths(fixture);
    defer for (names) |name| testing.allocator.free(name);
    const checks = try std.fs.path.join(testing.allocator, &.{ fixture.root, "checks.json" });
    defer testing.allocator.free(checks);
    try put(fixture, "checks.json", "{gate: ['make']}");
    var options = fixture.options(fixture.root, null);
    options.settings_files = .{ .local = names[0], .session = names[1] };
    options.checks_files = &.{checks};
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();

    try runner.handle_line(RELOAD);
    const good = try fixture.take();
    defer testing.allocator.free(good);
    try testing.expect(count(good, "\"result\":{\"value\":{\"rev\":0,\"changed\":false}}") == 1);

    try put(fixture, "checks.json", "{gate: [");
    try runner.handle_line(RELOAD);
    const bad = try fixture.take();
    defer testing.allocator.free(bad);
    const member = try testing.allocator.print(
        "\"changed\":false,\"x-ymir/checks\":\"checks: error: {s} is not valid JSON\"}}",
        .{checks},
    );
    defer testing.allocator.free(member);
    try testing.expect(count(bad, member) == 1);
}

/// Reloads the settings files, then checks the level and source that session/read shows.
fn expect_thinking(
    fixture: *Fixture,
    runner: *Runner,
    level: []const u8,
    source: []const u8,
) !void {
    const reloaded = try send(fixture, runner, RELOAD);
    defer testing.allocator.free(reloaded);
    try testing.expectEqual(@as(usize, 0), count(reloaded, "\"error\":"));
    const read = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/read\",\"params\":" ++
        "{\"session\":\"s_1\"}}";
    const state = try send(fixture, runner, read);
    defer testing.allocator.free(state);
    const want = try testing.allocator.print(
        "\"thinkingLevel\":\"{s}\",\"thinkingSource\":\"{s}\"",
        .{ level, source },
    );
    defer testing.allocator.free(want);
    try testing.expectEqual(@as(usize, 1), count(state, want));
}

// Not ported: the unknown parent value ("bogus") has no form in the parent's enum.
// reference: src/agent_core/prefix_pin_test.odin:306
test "runner: session/read names the thinking level in force and its source" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const names = try settings_paths(fixture);
    defer for (names) |name| testing.allocator.free(name);
    const global = try std.fs.path.join(testing.allocator, &.{ fixture.root, "global.json" });
    defer testing.allocator.free(global);
    try put(fixture, "global.json", "{}");
    try put(fixture, "local.json", "{}");
    try put(fixture, "session.json", "{}");
    fixture.fake.totals.model = "fake/m";
    var options = fixture.options(fixture.root, names[0]);
    options.settings_files.global = global;
    options.settings_files.session = names[1];
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();

    try expect_thinking(fixture, &runner, "adaptive", "default");
    try put(fixture, "global.json", "{\"thinking\":\"low\"}");
    try expect_thinking(fixture, &runner, "low", "general");
    try put(fixture, "local.json", "{\"thinking\":\"medium\"}");
    try expect_thinking(fixture, &runner, "medium", "project");
    runner.run_thinking = .{ .level = .high, .from = .subagents };
    try expect_thinking(fixture, &runner, "high", "subagents");
    runner.run_thinking = .{ .level = .xhigh, .from = .start_subagent };
    try expect_thinking(fixture, &runner, "xhigh", "start_subagent");
    // A pick stored with an older name.
    runner.run_thinking = .{ .level = .high, .from = .subagents };
    try put(fixture, "session.json", "{\"thinking\":\"max\"}");
    try expect_thinking(fixture, &runner, "xhigh", "session");
}

test "runner: a reload with one bad layer changes nothing; a good one changes all layers" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const names = try settings_paths(fixture);
    defer for (names) |name| testing.allocator.free(name);
    try put(fixture, "local.json", "{\"mode\":\"ask\"}");
    try put(fixture, "session.json", "{\"model\":\"a/b\"}");
    var runner = try open_with_files(fixture, names[0], names[1]);
    defer runner.close();

    // One bad layer: the error names the file and the error; no layer changes.
    try put(fixture, "local.json", "{\"mode\":\"full\"}");
    try put(fixture, "session.json", "{\"model\":\n");
    try runner.handle_line(RELOAD);
    const refused = try fixture.take();
    defer testing.allocator.free(refused);
    try testing.expect(count(refused, "\"id\":9,\"error\":") == 1);
    try testing.expect(count(refused, "session.json:2: ") == 1);
    try testing.expectEqualStrings("\"ask\"", layer_value(&runner, .project, "mode").?);
    try testing.expectEqualStrings("\"a/b\"", layer_value(&runner, .session, "model").?);
    try testing.expectEqual(@as(i64, 0), runner.settings_rev);

    // A refused value is a bad layer too.
    try put(fixture, "session.json", "{\"model\":\"no-slash\"}");
    try runner.handle_line(RELOAD);
    const bad_value = try fixture.take();
    defer testing.allocator.free(bad_value);
    try testing.expect(count(bad_value, "session.json: \\\"model\\\"") == 1);
    try testing.expectEqualStrings("\"ask\"", layer_value(&runner, .project, "mode").?);

    // Good files: every layer changes at once.
    try put(fixture, "session.json", "{\"model\":\"c/d\"}");
    try runner.handle_line(RELOAD);
    const good = try fixture.take();
    defer testing.allocator.free(good);
    try testing.expect(count(good, "\"rev\":1,\"changed\":true") == 1);
    try testing.expectEqualStrings("\"full\"", layer_value(&runner, .project, "mode").?);
    try testing.expectEqualStrings("\"c/d\"", layer_value(&runner, .session, "model").?);
}

test "runner: /reload_settings reloads the settings, starts no turn and shows the outcome" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const names = try settings_paths(fixture);
    defer for (names) |name| testing.allocator.free(name);
    try put(fixture, "local.json", "{\"mode\":\"ask\"}");
    var runner = try open_with_files(fixture, names[0], names[1]);
    defer runner.close();
    const command = "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"turn/start\",\"params\":" ++
        "{\"session\":\"s_1\",\"input\":{\"text\":\"/reload_settings\"}}}";

    try put(fixture, "local.json", "{\"mode\":\"full\"}");
    try runner.handle_line(command);
    try testing.expect(!runner.busy());
    const good = try fixture.take();
    defer testing.allocator.free(good);
    const handled = "\"id\":4,\"result\":{\"item\":\"\",\"queued\":false,\"seq\":";
    try testing.expectEqual(@as(usize, 1), count(good, handled));
    try testing.expectEqual(@as(usize, 0), count(good, "\"type\":\"turn.started\""));
    const reloaded = "\"status_line\":\"settings: reloaded\"," ++
        "\"x-ymir/status_key\":\"settings\",\"x-ymir/level\":\"info\"";
    try testing.expectEqual(@as(usize, 1), count(good, reloaded));
    try testing.expectEqualStrings("\"full\"", layer_value(&runner, .project, "mode").?);
    try testing.expectEqual(@as(i64, 1), runner.settings_rev);

    // A bad file: an error reply and a warning line; the set in force stays.
    try put(fixture, "local.json", "{\"mode\":\n");
    try runner.handle_line(command);
    const bad = try fixture.take();
    defer testing.allocator.free(bad);
    try testing.expectEqual(@as(usize, 1), count(bad, "\"id\":4,\"error\":"));
    const warned = "\"x-ymir/status_key\":\"settings\",\"x-ymir/level\":\"warning\"";
    try testing.expectEqual(@as(usize, 1), count(bad, warned));
    try testing.expectEqualStrings("\"full\"", layer_value(&runner, .project, "mode").?);
}

/// The runner's side of one reload_settings{} call: the summary the call returns.
fn reload_tool(runner: *Runner, slot: *ReloadSlot) ![]const u8 {
    runner.reload_slot = slot;
    slot.state = .posted;
    try runner.reload_poll();
    try testing.expectEqual(@import("reload_slot.zig").State.done, slot.state);
    return slot.text.items;
}

const ReloadSlot = @import("reload_slot.zig").Slot;

/// Counts the reload calls; the skills go from 1 to 2.
const ReloadCounts = struct {
    skills: u32 = 0,
    mcp: u32 = 0,

    fn sink(counts: *ReloadCounts) @import("agent.zig").ReloadSink {
        return .{ .context = counts, .skills_fn = skills_again, .mcp_fn = mcp_again };
    }

    fn skills_again(
        context: ?*anyopaque,
        _: []const u8,
    ) error{OutOfMemory}!@import("agent.zig").ReloadSink.SkillCounts {
        const counts: *ReloadCounts = @ptrCast(@alignCast(context.?));
        counts.skills += 1;
        return .{ .before = 1, .after = 2 };
    }

    fn mcp_again(context: ?*anyopaque) error{OutOfMemory}!void {
        const counts: *ReloadCounts = @ptrCast(@alignCast(context.?));
        counts.mcp += 1;
    }
};

test "runner: reload_settings reads the settings files now and names the keys that changed" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const names = try settings_paths(fixture);
    defer for (names) |name| testing.allocator.free(name);
    const languages = "{\"languages\":[{\"id\":\"lang_a\",\"extensions\":[\".ax\"]}]}";
    try put(fixture, "session.json", languages);
    var counts: ReloadCounts = .{};
    var options = fixture.options(fixture.root, null);
    options.settings_files = .{ .local = names[0], .session = names[1] };
    options.reload = counts.sink();
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();
    var slot: ReloadSlot = .init(testing.allocator, testing.io);
    defer slot.deinit();
    try testing.expect(runner.languages.find("lang_a") != null);

    // The same size as before: a stamp would not move.
    const other = "{\"languages\":[{\"id\":\"lang_b\",\"extensions\":[\".bx\"]}]}";
    try testing.expectEqual(languages.len, other.len);
    try put(fixture, "session.json", other);
    try testing.expectEqualStrings(
        "settings: 1 changed: session languages\nskills: 2 (before: 1)\nplugins: off\n" ++
            "MCP servers: reload at the start of the next turn",
        try reload_tool(&runner, &slot),
    );
    try testing.expect(runner.languages.find("lang_b") != null);
    try testing.expect(runner.languages.find("lang_a") == null);
    try testing.expectEqual(@as(u32, 1), counts.skills);

    // The MCP servers start again at the next turn's start, once.
    try testing.expectEqual(@as(u32, 0), counts.mcp);
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"hi\"}}}");
    try testing.expectEqual(@as(u32, 1), counts.mcp);
    try testing.expect(!runner.mcp_reload);
}

test "runner: reload_settings with a bad layer names the file and keeps every layer" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const names = try settings_paths(fixture);
    defer for (names) |name| testing.allocator.free(name);
    try put(fixture, "local.json", "{\"mode\":\"ask\"}");
    try put(fixture, "session.json", "{\"model\":\"a/b\"}");
    var runner = try open_with_files(fixture, names[0], names[1]);
    defer runner.close();
    var slot: ReloadSlot = .init(testing.allocator, testing.io);
    defer slot.deinit();

    try put(fixture, "local.json", "{\"mode\":\"full\"}");
    try put(fixture, "session.json", "{\"model\":\n");
    const text = try reload_tool(&runner, &slot);
    const refused = "settings not reloaded, the settings in force stay: ";
    try testing.expect(std.mem.startsWith(u8, text, refused));
    try testing.expectEqual(@as(usize, 1), count(text, "session.json:2: "));
    try testing.expectEqual(@as(usize, 1), count(text, "\nskills: 0 (before: 0)\nplugins: off\n"));
    try testing.expectEqualStrings("\"ask\"", layer_value(&runner, .project, "mode").?);
    try testing.expectEqualStrings("\"a/b\"", layer_value(&runner, .session, "model").?);
    try testing.expectEqual(@as(i64, 0), runner.settings_rev);

    try put(fixture, "session.json", "{\"model\":\"c/d\"}");
    try testing.expectEqualStrings(
        "settings: 2 changed: project mode, session model\nskills: 0 (before: 0)\n" ++
            "plugins: off\nMCP servers: reload at the start of the next turn",
        try reload_tool(&runner, &slot),
    );
    try testing.expectEqualStrings("\"full\"", layer_value(&runner, .project, "mode").?);
}

test "runner: a turn that runs during a hand edit and a reload reads one whole set at each read" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const names = try settings_paths(fixture);
    defer for (names) |name| testing.allocator.free(name);
    try put(fixture, "local.json", "{\"mode\":\"ask\"}");
    try put(fixture, "session.json", "{\"model\":\"a/b\"}");
    var runner = try open_with_files(fixture, names[0], names[1]);
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"hi\"}}}");
    try testing.expect(runner.busy());
    try runner.step();
    const read = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"settings/read\",\"params\":" ++
        "{\"session\":\"s_1\",\"keys\":[\"mode\",\"model\"]}}";

    // One file changes: the next read sees it with the other file as it is.
    try put(fixture, "local.json", "{\"mode\":\"full\"}");
    fixture.out.clearRetainingCapacity();
    try runner.handle_line(read);
    const between = try fixture.take();
    defer testing.allocator.free(between);
    try testing.expectEqual(@as(usize, 0), count(between, "\"ask\""));
    try testing.expect(count(between, "\"full\"") >= 1);
    try testing.expect(count(between, "\"a/b\"") >= 1);
    try put(fixture, "session.json", "{\"model\":\"c/d\"}");

    try runner.handle_line(RELOAD);
    try testing.expect(runner.busy());
    fixture.out.clearRetainingCapacity();
    try runner.handle_line(read);
    const after = try fixture.take();
    defer testing.allocator.free(after);
    try testing.expectEqual(@as(usize, 0), count(after, "\"ask\""));
    try testing.expectEqual(@as(usize, 0), count(after, "\"a/b\""));
    try testing.expect(count(after, "\"full\"") >= 1);
    try testing.expect(count(after, "\"c/d\"") >= 1);
    try run_turn(&runner);
    try testing.expect(!runner.busy());
}

const READ_MODE = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"settings/read\",\"params\":" ++
    "{\"session\":\"s_1\",\"keys\":[\"mode\"]}}";

/// Sends `line` and returns the output it gave; the caller frees it.
/// Makes the fixture folder a Git working tree of its own. An empty `.git` folder is no
/// repository: Git would find the repository that holds the test's temporary folder.
fn git_init(fixture: *Fixture) !void {
    return git_init_folder(fixture.root);
}
fn git_init_folder(folder: []const u8) !void {
    const result = try @import("safe_root").run_git(testing.allocator, testing.io, .{
        .args = &.{ "init", "--quiet", "--template=", folder },
        .home = folder,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
    });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    if (!result.term.eql(.success)) return error.GitFailed;
}
fn send(fixture: *Fixture, runner: *Runner, line: []const u8) ![]u8 {
    fixture.out.clearRetainingCapacity();
    try runner.handle_line(line);
    return fixture.take();
}

test "runner: settings/schema lists every key of the table with its type, scopes and default" {
    const table = @import("../settings/table.zig");
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var runner = try fixture.open();
    defer runner.close();
    const out = try send(fixture, &runner, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"settings/" ++
        "schema\",\"params\":{\"session\":\"s_1\"}}");
    defer testing.allocator.free(out);
    try testing.expect(count(out, "\"id\":4,\"result\":{\"settings\":[") == 1);
    try testing.expectEqual(
        @as(usize, std.enums.values(table.Key).len),
        count(out, "{\"key\":"),
    );
    // A choice with a default, at every layer that may set a value.
    try testing.expect(count(
        out,
        "{\"key\":\"mode\",\"type\":\"string\",\"scopes\":[\"global\",\"project_shared\",\"proje" ++
            "ct\",\"session\"],\"default\":\"auto\",\"choices\":[\"read-only\",\"ask\",\"auto\"," ++
            "\"full\"]}",
    ) == 1);
    // A choice with no default keeps choices and omits default.
    try testing.expect(count(
        out,
        "{\"key\":\"theme\",\"type\":\"string\",\"scopes\":[\"global\",\"project_shared\",\"pro" ++
            "ject\",\"session\"],\"choices\":[\"terminal\",\"targino\",",
    ) == 1);
    // No default and no choices: both fields are left out.
    try testing.expect(count(
        out,
        "{\"key\":\"model\",\"type\":\"string\",\"scopes\":[\"global\",\"project_shared\",\"proj" ++
            "ect\",\"session\"]}",
    ) == 1);
    try testing.expect(count(
        out,
        "{\"key\":\"secret_grants\",\"type\":\"array\",\"scopes\":[\"project\",\"session\"]}",
    ) == 1);
    try testing.expect(count(
        out,
        "{\"key\":\"env\",\"type\":\"object\",\"scopes\":[\"global\",\"project\"]}",
    ) == 1);
    // Any JSON value goes out as an object.
    try testing.expect(count(
        out,
        "{\"key\":\"secrets\",\"type\":\"object\",\"scopes\":[\"global\",\"project\"]}",
    ) == 1);
    try testing.expect(count(out, "{\"key\":\"retention_days\",\"type\":\"integer\",") == 1);
    try testing.expect(count(out, "{\"key\":\"codemode_preferred\",\"type\":\"boolean\",") == 1);

    // Every closed-set setting exposes its exact choices; non-choice settings omit choices.
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const Reply = struct { id: i64, result: protocol.SettingsSchemaResult };
    const line = std.mem.trimEnd(u8, out, "\n");
    const decoded = try codec.decode(Reply, arena_state.allocator(), line, null);
    try testing.expectEqual(@as(usize, table.SETTINGS.len), decoded.result.settings.len);
    for (table.SETTINGS, decoded.result.settings) |setting, schema_entry| {
        try testing.expectEqualStrings(setting.name, schema_entry.key);
        try testing.expectEqual(setting.choices.len, schema_entry.choices.len);
        try testing.expectEqual(setting.kind == .choice, schema_entry.choices.len > 0);
        for (setting.choices, schema_entry.choices) |expected_choice, actual_choice| {
            try testing.expectEqualStrings(expected_choice, actual_choice);
        }
    }
}

// reference: src/runner/settings.odin:54 (state_db_path: the env's "db", "" when not JSON)
test "runner: YMIR_STATE_DB names a ymir.db only as an object with a db string" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    try testing.expect(try Runner.names_state_db(arena, "{\"db\":\"/s/ymir.db\",\"at\":1}"));
    try testing.expect(!try Runner.names_state_db(arena, ""));
    try testing.expect(!try Runner.names_state_db(arena, "/s/ymir.db"));
    try testing.expect(!try Runner.names_state_db(arena, "{\"db\":\"\"}"));
    try testing.expect(!try Runner.names_state_db(arena, "{\"keep\":3}"));
}

// A key check comes first; then a runner that knows no ymir.db refuses a global write.
// no reference test: git grep -n "no global settings" a0301b53d -- src (the text only:
// src/runner/settings.odin:299; the probe of the reference binary gives these bytes)
test "runner: a global write without YMIR_STATE_DB is refused after the key checks" {
    const gpa = testing.allocator;
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const names = try settings_paths(fixture);
    defer for (names) |name| gpa.free(name);
    var options = fixture.options(fixture.root, null);
    options.settings_files = .{ .global = names[0], .session = names[1] };
    options.state_db_named = false;
    var runner = try Runner.open(gpa, testing.io, &fixture.out.writer, options);
    defer runner.close();
    const refused = try send(fixture, &runner,
        \\{"jsonrpc":"2.0","id":3,"method":"settings/write","params":{"session":"s_1",
        \\"scope":"global","values":{"model":"a/b"}}}
    );
    defer gpa.free(refused);
    try testing.expectEqual(1, count(refused, "{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":" ++
        "{\"code\":-32004,\"message\":\"no global settings here: the runner knows no " ++
        "ymir.db (YMIR_STATE_DB)\",\"data\":{\"kind\":\"unsupported\"}}}"));
    try testing.expectEqual(0, count(refused, "settings.updated"));
    try testing.expect(layer_value(&runner, .global, "model") == null);
    const bad = try send(fixture, &runner,
        \\{"jsonrpc":"2.0","id":4,"method":"settings/write","params":{"session":"s_1",
        \\"scope":"global","values":{"thinking":"turbo"}}}
    );
    defer gpa.free(bad);
    try testing.expectEqual(1, count(bad, "\"code\":-32602"));
    const session_write = try send(fixture, &runner,
        \\{"jsonrpc":"2.0","id":5,"method":"settings/write","params":{"session":"s_1",
        \\"scope":"session","values":{"thinking":"max"}}}
    );
    defer gpa.free(session_write);
    try testing.expectEqual(1, count(session_write, "\"id\":5,\"result\":"));
}

test "runner: Settings keys write and reset through the existing scopes" {
    const layers = @import("../settings/layers.zig");
    const gpa = testing.allocator;
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const names = try settings_paths(fixture);
    defer for (names) |name| gpa.free(name);
    var options = fixture.options(fixture.root, null);
    options.settings_files = .{ .global = names[0], .session = names[1] };
    var runner = try Runner.open(gpa, testing.io, &fixture.out.writer, options);
    defer runner.close();
    try testing.expect(try layers.codemode_preferred(gpa, &runner.settings.stack));
    try testing.expectEqual(.fff, try layers.search_order(gpa, &runner.settings.stack));

    const global = try send(fixture, &runner,
        \\{"jsonrpc":"2.0","id":4,"method":"settings/write","params":{"session":"s_1",
        \\"scope":"global","values":{"keep_awake":"never","context":{"at":100000,"keep":30000}}}}
    );
    defer gpa.free(global);
    try testing.expectEqual(2, count(global, "\"type\":\"settings.updated\""));
    try testing.expectEqualStrings("\"never\"", layer_value(&runner, .global, "keep_awake").?);
    try testing.expectEqual(100_000, try layers.context_at(gpa, &runner.settings.stack));
    try testing.expectEqual(30_000, try layers.context_keep(gpa, &runner.settings.stack));

    const local = try send(fixture, &runner,
        \\{"jsonrpc":"2.0","id":5,"method":"settings/write","params":{"session":"s_1",
        \\"scope":"session","values":{"codemode_preferred":false,"search":"rg"}}}
    );
    defer gpa.free(local);
    try testing.expectEqual(2, count(local, "\"type\":\"settings.updated\""));
    try testing.expect(!try layers.codemode_preferred(gpa, &runner.settings.stack));
    try testing.expectEqual(.rg, try layers.search_order(gpa, &runner.settings.stack));

    const refused = try send(fixture, &runner,
        \\{"jsonrpc":"2.0","id":6,"method":"settings/write","params":{"session":"s_1",
        \\"scope":"session","key":"keep_awake","value":"when_working"}}
    );
    defer gpa.free(refused);
    try testing.expectEqual(1, count(refused, "\"error\":"));
    try testing.expectEqual(null, layer_value(&runner, .session, "keep_awake"));

    const reset = try send(fixture, &runner,
        \\{"jsonrpc":"2.0","id":7,"method":"settings/write","params":{"session":"s_1",
        \\"scope":"session","values":{"codemode_preferred":null,"search":null}}}
    );
    defer gpa.free(reset);
    try testing.expectEqual(2, count(reset, "\"type\":\"settings.updated\""));
    try testing.expect(try layers.codemode_preferred(gpa, &runner.settings.stack));
    try testing.expectEqual(.fff, try layers.search_order(gpa, &runner.settings.stack));

    const reset_global = try send(fixture, &runner,
        \\{"jsonrpc":"2.0","id":8,"method":"settings/write","params":{"session":"s_1",
        \\"scope":"global","values":{"keep_awake":null,"context":{"keep":30000}}}}
    );
    defer gpa.free(reset_global);
    try testing.expectEqual(2, count(reset_global, "\"type\":\"settings.updated\""));
    try testing.expectEqual(null, layer_value(&runner, .global, "keep_awake"));
    try testing.expectEqual(0, try layers.context_at(gpa, &runner.settings.stack));
    try testing.expectEqual(30_000, try layers.context_keep(gpa, &runner.settings.stack));
}

test "runner: a hand edit with a new mtime or size is seen by the next settings/read without a reload" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const names = try settings_paths(fixture);
    defer for (names) |name| testing.allocator.free(name);
    try put(fixture, "local.json", "{\"mode\":\"ask\"}");
    var runner = try open_with_files(fixture, names[0], names[1]);
    defer runner.close();

    // A new size.
    try put(fixture, "local.json", "{\"mode\":\"full\"}");
    const sized = try send(fixture, &runner, READ_MODE);
    defer testing.allocator.free(sized);
    try testing.expect(count(sized, "\"value\":\"full\"") >= 1);
    try testing.expectEqual(@as(i64, 1), runner.settings_rev);

    // The same size with a new modification time.
    try put(fixture, "local.json", "{\"mode\":\"auto\"}");
    try fixture.tmp.dir.setTimestamps(
        testing.io,
        "local.json",
        .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 1_000_000_000 } } },
    );
    const timed = try send(fixture, &runner, READ_MODE);
    defer testing.allocator.free(timed);
    try testing.expect(count(timed, "\"value\":\"auto\"") >= 1);
    try testing.expectEqualStrings("\"auto\"", layer_value(&runner, .project, "mode").?);
    try testing.expectEqual(@as(i64, 2), runner.settings_rev);
}

test "runner: a bad hand edit keeps the old set and names the file and the error once" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const names = try settings_paths(fixture);
    defer for (names) |name| testing.allocator.free(name);
    try put(fixture, "local.json", "{\"mode\":\"ask\"}");
    var runner = try open_with_files(fixture, names[0], names[1]);
    defer runner.close();

    try put(fixture, "local.json", "{\"mode\":\n");
    const bad = try send(fixture, &runner, READ_MODE);
    defer testing.allocator.free(bad);
    try testing.expect(count(bad, "\"value\":\"ask\"") >= 1);
    try testing.expect(count(bad, "\"type\":\"status.updated\"") == 1);
    try testing.expect(count(bad, "settings not reloaded, the settings in force stay: ") == 1);
    try testing.expect(count(bad, "local.json:2: ") == 1);
    try testing.expectEqualStrings("\"ask\"", layer_value(&runner, .project, "mode").?);
    try testing.expectEqual(@as(i64, 0), runner.settings_rev);

    // The same bad file: the error is not repeated.
    const again = try send(fixture, &runner, READ_MODE);
    defer testing.allocator.free(again);
    try testing.expectEqual(@as(usize, 0), count(again, "status.updated"));
    try testing.expect(count(again, "\"value\":\"ask\"") >= 1);

    // The file is fixed: the next read sees it.
    try put(fixture, "local.json", "{\"mode\":\"full\"}");
    const fixed = try send(fixture, &runner, READ_MODE);
    defer testing.allocator.free(fixed);
    try testing.expect(count(fixed, "\"value\":\"full\"") >= 1);
}

fn write_tool(gate: *PolicyGate, path: []const u8) !bool {
    var buffer: [512]u8 = undefined;
    const args = try std.mem.print(&buffer, "{{\"path\":\"{s}\",\"content\":\"\"}}", .{path});
    return gate.agent_gate().check(.{ .id = "c1", .name = "write", .args = args }) == .deny;
}

test "runner: a reload that changes a policy rule changes the next decision; a bad reload keeps the old policy" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const names = try settings_paths(fixture);
    defer for (names) |name| testing.allocator.free(name);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs = try arena.print("{s}/docs/a.md", .{fixture.root});
    const src = try arena.print("{s}/src/a.zig", .{fixture.root});
    const deny_of = struct {
        fn file(a: std.mem.Allocator, root: []const u8, folder: []const u8) ![]u8 {
            return a.print(
                "{{\"policy_enabled\":\"on\",\"policy\":" ++
                    "{{\"rules\":[{{\"deny\":\"file.write {s}/{s}/**\"}}]}}}}",
                .{ root, folder },
            );
        }
    };
    try put(fixture, "local.json", try deny_of.file(arena, fixture.root, "docs"));
    var gate: PolicyGate = .init(
        testing.allocator,
        testing.io,
        try Policy.load(testing.allocator, &.{}, .{}),
        .main,
        fixture.clock.clock(),
    );
    defer gate.deinit();
    gate.roots = .{ .project = fixture.root, .workspace = fixture.root };
    var options = fixture.options(fixture.root, null);
    options.settings_files = .{ .local = names[0], .session = names[1] };
    options.policy = gate.policy_sink();
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();
    try gate.swap_settings(&runner.settings.stack, false);
    try testing.expect(try write_tool(&gate, docs));
    try testing.expect(!try write_tool(&gate, src));

    // The rule moves to another folder: the next decision follows it.
    try put(fixture, "local.json", try deny_of.file(arena, fixture.root, "src"));
    const good = try send(fixture, &runner, RELOAD);
    defer testing.allocator.free(good);
    try testing.expect(count(good, "\"changed\":true") == 1);
    try testing.expect(!try write_tool(&gate, docs));
    try testing.expect(try write_tool(&gate, src));

    // A bad file: the reload fails and the policy stays.
    try put(fixture, "local.json", "{\"policy\":\n");
    const bad = try send(fixture, &runner, RELOAD);
    defer testing.allocator.free(bad);
    try testing.expect(count(bad, "\"id\":9,\"error\":") == 1);
    try testing.expect(!try write_tool(&gate, docs));
    try testing.expect(try write_tool(&gate, src));
}

/// The fake agent with one notice before the next output of a turn.
const NoticeAgent = struct {
    fake: *FakeAgent,
    notice: []const u8 = "",

    fn agent(notice_agent: *NoticeAgent) Agent {
        return .{ .context = notice_agent, .vtable = &vtable };
    }

    const vtable: Agent.VTable = .{
        .prompt = prompt,
        .steer = steer,
        .abort = abort,
        .next = next,
        .answer = answer,
        .stats = stats,
    };

    fn of(context: *anyopaque) *NoticeAgent {
        return @ptrCast(@alignCast(context));
    }

    fn prompt(context: *anyopaque, input: protocol.Input) error{OutOfMemory}!void {
        return of(context).fake.agent().prompt(input);
    }

    fn steer(context: *anyopaque, input: protocol.Input) error{OutOfMemory}!bool {
        return of(context).fake.agent().steer(input);
    }

    fn abort(context: *anyopaque) bool {
        return of(context).fake.agent().abort();
    }

    fn next(context: *anyopaque) ?agent_seam.Output {
        const notice_agent = of(context);
        if (notice_agent.notice.len > 0) {
            const text = notice_agent.notice;
            notice_agent.notice = "";
            return .{ .notice = text };
        }
        return notice_agent.fake.agent().next();
    }

    fn answer(context: *anyopaque, key: agent_seam.ApprovalKey, allow: bool) void {
        of(context).fake.agent().answer(key, allow);
    }

    fn stats(context: *anyopaque) agent_seam.Stats {
        return of(context).fake.agent().stats();
    }
};

/// The stored items that the agent put in the user role.
fn notice_items(fixture: *Fixture) !i64 {
    const path = try fixture.db_path();
    defer testing.allocator.free(path);
    var db = try @import("../store/sqlite.zig").Db.open(path, .read_only);
    defer db.close();
    var statement = try db.prepare("SELECT count(*) FROM item WHERE kind = 'user_message' AND " ++
        "data LIKE '%\"x-ymir/notice\":true%'");
    defer statement.finalize();
    if (!try statement.step()) return error.TestUnexpectedResult;
    return statement.column_int(0);
}

test "runner: the agent's notice is stored once as a session item; the fake agent sends none" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const names = try settings_paths(fixture);
    defer for (names) |name| testing.allocator.free(name);
    var gate: PolicyGate = .init(
        testing.allocator,
        testing.io,
        try Policy.load(testing.allocator, &.{}, .{}),
        .main,
        fixture.clock.clock(),
    );
    defer gate.deinit();
    var notice_agent: NoticeAgent = .{ .fake = &fixture.fake };
    var options = fixture.options(fixture.root, null);
    options.settings_files = .{ .local = names[0], .session = names[1] };
    options.policy = gate.policy_sink();
    options.agent = notice_agent.agent();
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();

    // A policy change with the fake agent: no notice.
    try put(fixture, "local.json", "{\"policy\":{\"rules\":[{\"deny\":\"exec rm *\"}]}}");
    const reloaded = try send(fixture, &runner, RELOAD);
    defer testing.allocator.free(reloaded);
    try testing.expect(count(reloaded, "\"changed\":true") == 1);
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"one\"}}}");
    try run_turn(&runner);
    try testing.expectEqual(@as(i64, 0), try notice_items(fixture));

    // An agent notice: one completed item in the user role, marked as a notice.
    notice_agent.notice = "[ymir policy] The security policy changed; this list replaces the " ++
        "one in the system prompt.";
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"two\"}}}");
    try run_turn(&runner);
    const lines = try fixture.take();
    defer testing.allocator.free(lines);
    try testing.expectEqual(@as(usize, 1), count(
        lines,
        "\"text\":\"[ymir policy] The security policy changed",
    ));
    try testing.expectEqual(@as(i64, 1), try notice_items(fixture));

    // The next turn stores no other notice.
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"three\"}}}");
    try run_turn(&runner);
    try testing.expectEqual(@as(i64, 1), try notice_items(fixture));
}

/// The fake agent whose turn first gives `outputs`, then the fake's own outputs. By default
/// the turn runs a script call that makes one call of its own.
const ScriptCallsAgent = struct {
    fake: *FakeAgent,
    outputs: []const agent_seam.Output = &OUTPUTS,
    compact_result: agent_seam.Compact = .none,
    /// The outputs given so far in this turn.
    given: u32 = std.math.maxInt(u32),
    /// A clock that each of `outputs` moves on by `step_ns`; null: none moves.
    clock: ?*FakeClock = null,
    step_ns: u64 = 0,

    const OUTPUTS = [_]agent_seam.Output{
        .{ .tool_start = .{
            .call_id = "c1",
            .name = "codemode",
            .args = "{\"code\":\"read{path='a'}\"}",
        } },
        .{ .tool_start = .{
            .call_id = "c1/1",
            .name = "read",
            .args = "{\"path\":\"a\"}",
            .parent = "c1",
        } },
        .{ .tool_end = .{ .call_id = "c1/1", .output = "alpha" } },
        .{ .tool_end = .{ .call_id = "c1", .output = "done" } },
    };

    fn agent(script_agent: *ScriptCallsAgent) Agent {
        return .{ .context = script_agent, .vtable = &vtable };
    }

    const vtable: Agent.VTable = .{
        .prompt = prompt,
        .steer = steer,
        .abort = abort,
        .next = next,
        .answer = answer,
        .stats = stats,
        .compact = compact,
    };

    fn compact(
        context: *anyopaque,
        _: std.mem.Allocator,
        _: []const u8,
    ) error{OutOfMemory}!agent_seam.Compact {
        return of(context).compact_result;
    }

    fn of(context: *anyopaque) *ScriptCallsAgent {
        return @ptrCast(@alignCast(context));
    }

    fn prompt(context: *anyopaque, input: protocol.Input) error{OutOfMemory}!void {
        of(context).given = 0;
        return of(context).fake.agent().prompt(input);
    }

    fn steer(context: *anyopaque, input: protocol.Input) error{OutOfMemory}!bool {
        return of(context).fake.agent().steer(input);
    }

    fn abort(context: *anyopaque) bool {
        return of(context).fake.agent().abort();
    }

    fn next(context: *anyopaque) ?agent_seam.Output {
        const script_agent = of(context);
        if (script_agent.given < script_agent.outputs.len) {
            if (script_agent.clock) |clock| clock.advance_ns(script_agent.step_ns);
            script_agent.given += 1;
            return script_agent.outputs[script_agent.given - 1];
        }
        return script_agent.fake.agent().next();
    }

    fn answer(context: *anyopaque, key: agent_seam.ApprovalKey, allow: bool) void {
        of(context).fake.agent().answer(key, allow);
    }

    fn stats(context: *anyopaque) agent_seam.Stats {
        return of(context).fake.agent().stats();
    }
};

/// A wire that checks each event line with a seq against session.db through its own
/// connection: the row of the seq is committed before its line arrives.
const CommittedWire = struct {
    writer: std.Io.Writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} },
    /// Null until the session exists: the lines before are not checked.
    db: ?session.Db = null,
    line: std.ArrayList(u8) = .empty,
    checked: u32 = 0,
    uncommitted: u32 = 0,
    out_of_order: u32 = 0,
    last_seq: i64 = 0,

    fn deinit(wire: *CommittedWire) void {
        if (wire.db) |*db| db.close();
        wire.line.deinit(testing.allocator);
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const wire: *CommittedWire = @fieldParentPtr("writer", w);
        var written: usize = 0;
        for (data, 0..) |bytes, index| {
            const times = if (index == data.len - 1) splat else 1;
            for (0..times) |_| {
                for (bytes) |byte| wire.take(byte) catch return error.WriteFailed;
                written += bytes.len;
            }
        }
        return written;
    }

    fn take(wire: *CommittedWire, byte: u8) !void {
        if (byte != '\n') return wire.line.append(testing.allocator, byte);
        defer wire.line.clearRetainingCapacity();
        const db = wire.db orelse return;
        const line = wire.line.items;
        if (!std.mem.startsWith(u8, line, session.EVENT_PREFIX)) return;
        const key = "\"seq\":";
        const at = (std.mem.find(u8, line, key) orelse return) + key.len;
        var end = at;
        while (end < line.len and std.ascii.isDigit(line[end])) end += 1;
        const seq = try std.fmt.parseInt(i64, line[at..end], 10);
        wire.checked += 1;
        if (seq <= wire.last_seq) wire.out_of_order += 1;
        wire.last_seq = seq;
        var statement = try db.prepare("SELECT 1 FROM event WHERE seq = ?");
        defer statement.finalize();
        try statement.bind_int(1, seq);
        if (!try statement.step()) wire.uncommitted += 1;
    }
};

test "runner: open tools: start, status, end and the turn end; each line after its commit" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const outputs = [_]agent_seam.Output{
        .{ .thinking = "plan" },
        .{ .tool_start = .{ .call_id = "c1", .name = "read", .args = "{}" } },
        .{ .tool_start = .{ .call_id = "c2", .name = "read", .args = "{}" } },
        .{ .tool_start = .{
            .call_id = "c3",
            .name = "read",
            .args = "{}",
            .opens_message = true,
        } },
        .{ .tool_status = .{ .call_id = "c2", .text = "half" } },
        .{ .tool_end = .{ .call_id = "c2", .output = "two", .closes_message = true } },
        // A second start of an open call id ends the older item first.
        .{ .tool_start = .{ .call_id = "c1", .name = "read", .args = "{}" } },
        .{ .tool_end = .{ .call_id = "missing", .output = "none" } },
    };
    var script: ScriptCallsAgent = .{ .fake = &fixture.fake, .outputs = &outputs };
    var wire: CommittedWire = .{};
    defer wire.deinit();
    var options = fixture.options(fixture.root, null);
    options.agent = script.agent();
    var runner = try Runner.open(testing.allocator, testing.io, &wire.writer, options);
    defer runner.close();
    const path = try fixture.db_path();
    defer testing.allocator.free(path);
    wire.db = try session.Db.open(path, .read_only);
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"go\"}}}");
    var steps: u32 = 0;
    var open_max: usize = 0;
    while (runner.wants_step()) : (steps += 1) {
        if (steps >= STEPS_MAX) return error.TestUnexpectedResult;
        try runner.step();
        try testing.expectEqual(runner.open_tools.items.len, runner.open_tool_ids.count());
        open_max = @max(open_max, runner.open_tools.items.len);
    }
    try testing.expectEqual(@as(usize, 3), open_max);
    try testing.expectEqual(@as(usize, 0), runner.open_tools.items.len);
    try testing.expectEqual(@as(usize, 0), runner.open_tool_ids.count());
    try testing.expect(wire.checked > 10);
    try testing.expectEqual(@as(u32, 0), wire.uncommitted);
    try testing.expectEqual(@as(u32, 0), wire.out_of_order);
    try testing.expectEqual(runner.last_seq(), wire.last_seq);
}

/// The calls that are open when each turn of the end-of-turn tests ends.
const OPEN_CALLS = [_]agent_seam.Output{
    .{ .tool_start = .{ .call_id = "c1", .name = "codemode", .args = "{\"code\":\"f()\"}" } },
    .{ .tool_start = .{ .call_id = "c1/1", .name = "read", .args = "{}", .parent = "c1" } },
};

/// Fails unless both calls of `OPEN_CALLS` ended in `lines` with `stop_reason`, and with the
/// error text that they always had.
fn expect_stop_reason(lines: []const u8, stop_reason: []const u8) !void {
    errdefer std.debug.print("{s}\n{s}\n", .{ stop_reason, lines });
    var ended: u32 = 0;
    var split = std.mem.splitScalar(u8, lines, '\n');
    while (split.next()) |line| {
        if (std.mem.find(u8, line, "\"type\":\"item.completed\"") == null) continue;
        if (std.mem.find(u8, line, "\"kind\":\"tool_call\"") == null) continue;
        ended += 1;
        try testing.expect(std.mem.find(u8, line, "\"status\":\"failed\"") != null);
        try testing.expect(std.mem.find(u8, line, "\"error\":\"interrupted\"") != null);
        var buffer: [64]u8 = undefined;
        const details = try std.mem.print(&buffer, "\"stop_reason\":\"{s}\"", .{stop_reason});
        try testing.expect(std.mem.find(u8, line, details) != null);
    }
    try testing.expectEqual(OPEN_CALLS.len, ended);
}

test "runner: an open call ends with the cause that ended its turn" {
    const End = union(enum) { output: agent_seam.Output, request: []const u8, close };
    const interrupt = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/interrupt\"," ++
        "\"params\":{\"session\":\"s_1\"";
    const cases = [_]struct { end: End, stop_reason: []const u8 }{
        .{
            .end = .{ .output = .{ .failure = .{ .text = "http 500" } } },
            .stop_reason = "turn_failed",
        },
        .{
            .end = .{ .output = .{ .ended = "Claude Code ended before the turn was done" } },
            .stop_reason = "backend_ended",
        },
        .{ .end = .{ .output = .done }, .stop_reason = "turn_ended" },
        .{ .end = .{ .request = interrupt ++ "}}" }, .stop_reason = "cancelled" },
        .{
            .end = .{ .request = interrupt ++ ",\"then\":{\"text\":\"do this\"}}}" },
            .stop_reason = "steered",
        },
        .{ .end = .close, .stop_reason = "host_closed" },
    };
    for (cases) |case| {
        const fixture = try Fixture.init();
        defer fixture.deinit();
        const outputs = OPEN_CALLS ++ [_]agent_seam.Output{switch (case.end) {
            .output => |output| output,
            .request, .close => .pending,
        }};
        var script: ScriptCallsAgent = .{ .fake = &fixture.fake, .outputs = &outputs };
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var options = fixture.options(fixture.root, null);
        options.agent = script.agent();
        var runner = try Runner.open(testing.allocator, testing.io, &out.writer, options);
        {
            defer runner.close();
            try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\"," ++
                "\"params\":{\"session\":\"s_1\",\"input\":{\"text\":\"go\"}}}");
            for (0..STEPS_MAX) |_| {
                if (runner.open_tools.items.len == OPEN_CALLS.len) break;
                try runner.step();
            }
            try testing.expectEqual(OPEN_CALLS.len, runner.open_tools.items.len);
            switch (case.end) {
                .output => for (0..STEPS_MAX) |_| {
                    if (runner.open_tools.items.len == 0) break;
                    try runner.step();
                },
                .request => |line| try runner.handle_line(line),
                .close => {},
            }
        }
        try expect_stop_reason(out.written(), case.stop_reason);
    }
}

/// Starts a turn, queues two prompts and steps until both calls of `OPEN_CALLS` are open.
fn open_calls_with_queue(runner: *Runner) !void {
    inline for (.{ "go", "second", "third" }) |text| {
        try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\"," ++
            "\"params\":{\"session\":\"s_1\",\"mode\":\"queue\",\"input\":{\"text\":\"" ++ text ++
            "\"}}}");
    }
    for (0..STEPS_MAX) |_| {
        if (runner.open_tools.items.len == OPEN_CALLS.len) break;
        try runner.step();
    }
    try testing.expectEqual(OPEN_CALLS.len, runner.open_tools.items.len);
    try testing.expectEqual(2, runner.queue.len());
}

test "runner: an open call keeps the cause of its turn when the next queued prompt cannot start" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const outputs = OPEN_CALLS ++ [_]agent_seam.Output{.{ .ended = "the backend ended" }};
    var script: ScriptCallsAgent = .{ .fake = &fixture.fake, .outputs = &outputs };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var options = fixture.options(fixture.root, null);
    options.agent = script.agent();
    var runner = try Runner.open(testing.allocator, testing.io, &out.writer, options);
    defer runner.close();
    try open_calls_with_queue(&runner);
    try runner.writer.db.exec("CREATE TEMP TRIGGER refused BEFORE INSERT ON main.item " ++
        "WHEN NEW.kind = 'user_message' BEGIN SELECT RAISE(ABORT, 'refused'); END");
    for (0..STEPS_MAX) |_| {
        if (runner.open_tools.items.len == 0) break;
        try runner.step();
    }
    try testing.expect(!runner.busy());
    try testing.expectEqual(2, runner.queue.len());
    try testing.expect(runner.retry_wait_ns() != null);
    try testing.expectEqual(1, count(out.written(), "the queue waits"));
    try expect_stop_reason(out.written(), "backend_ended");
}

test "runner: a cancel and a clear of the queue end no open call" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const outputs = OPEN_CALLS ++ [_]agent_seam.Output{.pending};
    var script: ScriptCallsAgent = .{ .fake = &fixture.fake, .outputs = &outputs };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var options = fixture.options(fixture.root, null);
    options.agent = script.agent();
    var runner = try Runner.open(testing.allocator, testing.io, &out.writer, options);
    defer runner.close();
    try open_calls_with_queue(&runner);
    var buffer: [256]u8 = undefined;
    try runner.handle_line(try std.mem.print(
        &buffer,
        "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"queue/cancel\"," ++
            "\"params\":{{\"session\":\"s_1\",\"id\":\"{s}\"}}}}",
        .{runner.queue.entries.items[0].id},
    ));
    try testing.expectEqual(1, runner.queue.len());
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"queue/clear\"," ++
        "\"params\":{\"session\":\"s_1\"}}");
    try testing.expectEqual(0, runner.queue.len());
    try testing.expectEqual(OPEN_CALLS.len, runner.open_tools.items.len);
    try testing.expectEqual(0, count(out.written(), "\"stop_reason\""));
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"turn/interrupt\"," ++
        "\"params\":{\"session\":\"s_1\"}}");
    try expect_stop_reason(out.written(), "cancelled");
}

test "runner: a call that a dead host left open ends when its session opens again" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const outputs = OPEN_CALLS ++ [_]agent_seam.Output{.pending};
    var script: ScriptCallsAgent = .{ .fake = &fixture.fake, .outputs = &outputs };
    var options = fixture.options(fixture.root, null);
    options.agent = script.agent();
    {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var runner = try Runner.open(testing.allocator, testing.io, &out.writer, options);
        defer runner.close();
        try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\"," ++
            "\"params\":{\"session\":\"s_1\",\"input\":{\"text\":\"go\"}}}");
        for (0..STEPS_MAX) |_| {
            if (runner.open_tools.items.len == OPEN_CALLS.len) break;
            try runner.step();
        }
        try testing.expectEqual(OPEN_CALLS.len, runner.open_tools.items.len);
        // The host dies: nothing ends the turn.
        runner.turn.clearRetainingCapacity();
    }
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    script.given = std.math.maxInt(u32);
    var again = try Runner.open(testing.allocator, testing.io, &out.writer, options);
    defer again.close();
    try expect_stop_reason(out.written(), "host_ended");
    const tool_at = std.mem.findLast(u8, out.written(), "\"kind\":\"tool_call\"").?;
    const turn_at = std.mem.find(u8, out.written(), "\"type\":\"turn.completed\"").?;
    try testing.expect(tool_at < turn_at);
}

const COMPACT_REQUEST =
    "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"context/compact\"," ++
    "\"params\":{\"session\":\"s_1\"}}";
const COMPACTION: agent_seam.Compaction = .{
    .summary = "Previous work summarized.",
    .tokens_before = 900,
    .tokens_after = 250,
};

fn expect_compact_reply(line: []const u8, seq: i64) !void {
    var buffer: [80]u8 = undefined;
    const expected = try std.mem.print(
        &buffer,
        "{{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{{\"item\":\"\",\"seq\":{d}}}}}",
        .{seq},
    );
    try testing.expectEqualStrings(expected, line);
}

fn expect_compaction_events(
    lines: *std.mem.SplitIterator(u8, .scalar),
    seq: i64,
    turn: ?[]const u8,
) !void {
    const Item = protocol.ItemOf(protocol.CompactionData);
    const Note = struct { method: []const u8, params: protocol.EventOf(Item) };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const start = try std.json.parseFromSliceLeaky(Note, arena, lines.next().?, options);
    const end = try std.json.parseFromSliceLeaky(Note, arena, lines.next().?, options);
    try testing.expectEqualStrings("event", start.method);
    try testing.expectEqualStrings("event", end.method);
    try testing.expectEqual(.@"item.started", start.params.type);
    try testing.expectEqual(.@"item.completed", end.params.type);
    try testing.expectEqual(seq + 1, start.params.seq.?);
    try testing.expectEqual(seq + 2, end.params.seq.?);
    try testing.expectEqualStrings(start.params.item.?, end.params.item.?);
    for ([_]Note{ start, end }) |note| {
        try testing.expectEqualDeep(turn, note.params.turn);
        try testing.expectEqualDeep(turn, note.params.data.turn);
        try testing.expectEqualStrings(note.params.item.?, note.params.data.id);
        try testing.expectEqual(.compaction, note.params.data.kind);
        try testing.expectEqualStrings("threshold", note.params.data.data.@"x-ymir/reason");
    }
    try testing.expectEqual(.running, start.params.data.status);
    try testing.expectEqual(.completed, end.params.data.status);
    const before = start.params.data.data;
    try testing.expectEqualStrings("", before.summary);
    try testing.expectEqual(-1, before.tokens_before);
    try testing.expectEqual(-1, before.tokens_after);
    try testing.expectEqualStrings("", before.@"x-ymir/reduction_kind");
    const after = end.params.data.data;
    try testing.expectEqualStrings(COMPACTION.summary, after.summary);
    try testing.expectEqual(COMPACTION.tokens_before, after.tokens_before);
    try testing.expectEqual(COMPACTION.tokens_after, after.tokens_after);
    try testing.expectEqualStrings("history_summary", after.@"x-ymir/reduction_kind");
}

fn open_script_agent(fixture: *Fixture, script_agent: *ScriptCallsAgent) !Runner {
    var options = fixture.options(fixture.root, null);
    options.agent = script_agent.agent();
    return Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
}

test "runner: context/compact publishes the fold before the reference reply" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var script_agent: ScriptCallsAgent = .{
        .fake = &fixture.fake,
        .compact_result = .{ .changed = COMPACTION },
    };
    var runner = try open_script_agent(fixture, &script_agent);
    defer runner.close();
    const seq = runner.last_seq();
    const output = try send(fixture, &runner, COMPACT_REQUEST);
    defer testing.allocator.free(output);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, output, "\n"), '\n');
    try expect_compaction_events(&lines, seq, null);
    try testing.expectEqual(seq + 2, runner.last_seq());
    try expect_compact_reply(lines.next().?, seq + 2);
    try testing.expectEqual(null, lines.next());
}

test "runner: context/compact without a seam hook is a no-op" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var runner = try fixture.open();
    defer runner.close();
    const seq = runner.last_seq();
    const output = try send(fixture, &runner, COMPACT_REQUEST);
    defer testing.allocator.free(output);
    try expect_compact_reply(std.mem.trimEnd(u8, output, "\n"), seq);
    try testing.expectEqual(seq, runner.last_seq());
}

test "runner: context/compact returns Internal without publishing a failed fold" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var script_agent: ScriptCallsAgent = .{
        .fake = &fixture.fake,
        .compact_result = .{ .failed = "Could not summarize." },
    };
    var runner = try open_script_agent(fixture, &script_agent);
    defer runner.close();
    const seq = runner.last_seq();
    const output = try send(fixture, &runner, COMPACT_REQUEST);
    defer testing.allocator.free(output);
    try testing.expectEqual(1, count(output, "\n"));
    try testing.expect(std.mem.find(u8, output, "\"id\":2,\"error\":") != null);
    try testing.expect(std.mem.find(u8, output, "\"code\":-32603") != null);
    try testing.expect(std.mem.find(u8, output, "\"kind\":\"internal\"") != null);
    try testing.expect(std.mem.find(u8, output, "\"message\":\"Could not summarize.\"") != null);
    try testing.expectEqual(seq, runner.last_seq());
}

const COMPACT_PROMPT = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/start\",\"params\":{" ++
    "\"session\":\"s_1\",\"input\":{\"text\":\"/compact\"}}}";

// no reference test: `git grep -n '/compact' a0301b53d -- '*_test.odin'` finds only the
// private fixture's admission (native_fixture_test.odin:254). Expected: the reference folds
// now when idle and answers `{"disposition":"handled"}` (src/agent_core/agent_core.odin:949),
// which its runner sends as turn/start item "" (src/agent/api_events.odin:742).
// no reference test: git grep '/compact' a0301b53d -- '*_test.odin':
// native_fixture_test.odin:313 compacts a fixture agent; no idle fold check.
test "runner: turn/start /compact folds when idle and starts no turn" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var script_agent: ScriptCallsAgent = .{
        .fake = &fixture.fake,
        .compact_result = .{ .changed = COMPACTION },
    };
    var runner = try open_script_agent(fixture, &script_agent);
    defer runner.close();
    const seq = runner.last_seq();
    const output = try send(fixture, &runner, COMPACT_PROMPT);
    defer testing.allocator.free(output);
    try testing.expect(!runner.busy());
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, output, "\n"), '\n');
    try expect_compaction_events(&lines, seq, null);
    var buffer: [96]u8 = undefined;
    const expected = try std.mem.print(
        &buffer,
        "{{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{{\"item\":\"\",\"queued\":false," ++
            "\"seq\":{d}}}}}",
        .{seq + 2},
    );
    try testing.expectEqualStrings(expected, lines.next().?);
    try testing.expectEqual(null, lines.next());
}

// no reference test: as above. Mid-run the reference sets the fold for the next request and
// answers handled; the text is neither a queued prompt nor a model message.
test "runner: turn/start /compact mid-run is handled, not queued" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var script_agent: ScriptCallsAgent = .{ .fake = &fixture.fake, .compact_result = .none };
    var runner = try open_script_agent(fixture, &script_agent);
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"go\"}}}");
    try testing.expect(runner.busy());
    const output = try send(fixture, &runner, COMPACT_PROMPT);
    defer testing.allocator.free(output);
    try testing.expectEqual(1, count(
        output,
        "\"id\":2,\"result\":{\"item\":\"\",\"queued\":false,",
    ));
    try testing.expectEqual(0, runner.queue.len());
    try testing.expectEqual(0, count(output, "/compact"));
    try run_turn(&runner);
}

test "runner: context/compact rejects missing and wrong sessions before folding" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var script_agent: ScriptCallsAgent = .{
        .fake = &fixture.fake,
        .compact_result = .{ .changed = COMPACTION },
    };
    var runner = try open_script_agent(fixture, &script_agent);
    defer runner.close();
    const seq = runner.last_seq();
    const prefix = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"context/compact\",\"params\":";
    const missing = try send(fixture, &runner, prefix ++ "{}}");
    defer testing.allocator.free(missing);
    try testing.expect(std.mem.find(u8, missing, "\"kind\":\"invalid_params\"") != null);
    const wrong = try send(fixture, &runner, prefix ++ "{\"session\":\"s_other\"}}");
    defer testing.allocator.free(wrong);
    try testing.expect(std.mem.find(u8, wrong, "\"kind\":\"not_found\"") != null);
    try testing.expectEqual(seq, runner.last_seq());
}

test "runner: context/compact publishes the deferred fold on the active turn" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var script_agent: ScriptCallsAgent = .{
        .fake = &fixture.fake,
        .outputs = &.{.{ .compaction = COMPACTION }},
    };
    var runner = try open_script_agent(fixture, &script_agent);
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"go\"}}}");
    try testing.expect(runner.busy());
    const seq = runner.last_seq();
    const reply = try send(fixture, &runner, COMPACT_REQUEST);
    defer testing.allocator.free(reply);
    try expect_compact_reply(std.mem.trimEnd(u8, reply, "\n"), seq);
    try testing.expectEqual(seq, runner.last_seq());
    try runner.step();
    const output = try fixture.take();
    defer testing.allocator.free(output);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, output, "\n"), '\n');
    try expect_compaction_events(&lines, seq, runner.turn.items);
    try testing.expectEqual(null, lines.next());
    try testing.expect(runner.busy());
    try run_turn(&runner);
}

test "runner: a login note reaches the client as a notify notice at its level" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const refused = "The Claude Code login was refused: asking Claude Code to renew it…";
    const failed = "OAuth refresh: could not open the env lock";
    const outputs = [_]agent_seam.Output{
        .{ .note = .{ .level = .info, .text = refused } },
        .{ .note = .{ .level = .@"error", .text = failed } },
    };
    var script_agent: ScriptCallsAgent = .{ .fake = &fixture.fake, .outputs = &outputs };
    var runner = try open_script_agent(fixture, &script_agent);
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"go\"}}}");
    try run_turn(&runner);
    const lines = try fixture.take();
    defer testing.allocator.free(lines);
    const info = "{\"level\":\"info\",\"text\":\"" ++ refused ++ "\",\"code\":\"notify\"}";
    const @"error" = "{\"level\":\"error\",\"text\":\"" ++ failed ++ "\",\"code\":\"notify\"}";
    try testing.expect(std.mem.find(u8, lines, info) != null);
    try testing.expect(std.mem.find(u8, lines, @"error") != null);
}

// no reference test: git grep -i 'nestedCalls' a0301b53d -- '*_test.odin'
// finds client parse tests (src/agent/nested_test.odin), not runner items.
test "runner: nested script call: a script's call is its own tool item under the script's item" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var script_agent: ScriptCallsAgent = .{ .fake = &fixture.fake };
    var options = fixture.options(fixture.root, null);
    options.agent = script_agent.agent();
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"go\"}}}");
    try run_turn(&runner);
    const lines = try fixture.take();
    defer testing.allocator.free(lines);
    // The item id of the script's call.
    const script_at = std.mem.find(
        u8,
        lines,
        "\"tool\":\"codemode\"",
    ) orelse return error.TestUnexpectedResult;
    const id_key = "\"item\":\"";
    const id_at = (std.mem.findLast(
        u8,
        lines[0..script_at],
        id_key,
    ) orelse return error.TestUnexpectedResult) + id_key.len;
    const id_end = id_at + (std.mem.findScalar(
        u8,
        lines[id_at..],
        '"',
    ) orelse return error.TestUnexpectedResult);
    const parent = try testing.allocator.print(
        "\"parent\":\"{s}\",\"x-ymir/call_id\":\"c1/1\"",
        .{lines[id_at..id_end]},
    );
    defer testing.allocator.free(parent);
    // The nested call's started and completed events name the script's item as their parent.
    try testing.expectEqual(@as(usize, 2), count(lines, parent));
    try testing.expectEqual(@as(usize, 2), count(lines, "\"parent\":"));
    const alpha = "\"output\":\"alpha\",\"result\":{},\"parent\":";
    try testing.expectEqual(@as(usize, 1), count(lines, alpha));
}

// no reference test: git grep -n 'later failure' a0301b53d -- 'src/runner/*_test.odin'
// expected from: the reference binary, cmq/retention/after_failure, completed item c1
test "runner: the script's retained patches are in its result" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const nested =
        \\{"calls":[{"id":"c1/1","name":"edit","status":"ok","arguments":{"path":"a"},
    ++
        \\"details":{"patch":"@@ -1,1 +1,1 @@\n-a\n+b\n"}}],"complete":true,"omitted":0}
    ;
    const details = "{\"nestedCalls\":" ++ nested ++ "}";
    const outputs = [_]agent_seam.Output{
        .{ .tool_start = .{ .call_id = "c1", .name = "codemode", .args = "{}" } },
        .{ .tool_end = .{ .call_id = "c1", .output = "done", .details = details } },
    };
    var script_agent: ScriptCallsAgent = .{ .fake = &fixture.fake, .outputs = &outputs };
    var options = fixture.options(fixture.root, null);
    options.agent = script_agent.agent();
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"go\"}}}");
    try run_turn(&runner);
    const lines = try fixture.take();
    defer testing.allocator.free(lines);
    // The completed item has the field as JSON, its keys sorted; the started item has none.
    const sorted =
        \\{"nestedCalls":{"calls":[{"arguments":{"path":"a"},
    ++
        \\"details":{"patch":"@@ -1,1 +1,1 @@\n-a\n+b\n"},"id":"c1/1","name":"edit","status":"ok"}],
    ++
        \\"complete":true,"omitted":0}}
    ;
    try testing.expectEqual(1, count(lines, "\"result\":" ++ sorted));
    try testing.expectEqual(0, count(lines, "\"x-ymir/nested\":"));
}

// no reference test: `git grep -F 'x-ymir/highlight' a0301b53d -- '*_test.odin'`: none
test "runner: highlight: a streaming message gets item.updated spans at most every 100 ms; the items get x-ymir/highlight" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const outputs = [_]agent_seam.Output{
        .{ .tool_start = .{
            .call_id = "c1",
            .name = "codemode",
            .args = "{\"code\":\"local x = 1\"}",
        } },
        .{ .tool_end = .{ .call_id = "c1", .output = "done" } },
        .{ .tool_start = .{ .call_id = "c2", .name = "read", .args = "{\"path\":\"a.unknown\"}" } },
        .{ .tool_end = .{ .call_id = "c2", .output = "path: a.unknown\n  1\tx :: 1\n" } },
        .message_start,
        // 40 ms apart: the highlights are due at the first delta and at the fourth.
        .{ .delta = "```lua\nlocal a\n" },
        .{ .delta = "local b\n" },
        .{ .delta = "local c\n" },
        .{ .delta = "local d\n" },
        .{ .message_end = "```lua\nlocal a\nlocal b\nlocal c\nlocal d\n```\n" },
    };
    var script_agent: ScriptCallsAgent = .{
        .fake = &fixture.fake,
        .outputs = &outputs,
        .clock = &fixture.clock,
        .step_ns = 40 * std.time.ns_per_ms,
    };
    var highlighter: highlight.Highlighter = .init(testing.allocator, testing.io, null);
    defer highlighter.deinit();
    var options = fixture.options(fixture.root, null);
    options.agent = script_agent.agent();
    options.highlighter = &highlighter;
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();
    try runner.handle_line(
        \\{"jsonrpc":"2.0","id":1,"method":"turn/start","params":{"session":"s_1","input":{"text":"go"}}}
    );
    try run_turn(&runner);
    const lines = try fixture.take();
    defer testing.allocator.free(lines);
    // The script's started and completed items colour its code; the .unknown read has no grammar.
    try testing.expectEqual(
        @as(usize, 2),
        count(
            lines,
            "\"x-ymir/highlight\":[{\"field\":\"args.code\"," ++
                "\"spans\":[[0,5,1],[8,1,18],[10,1,10]]}]",
        ),
    );
    try testing.expectEqual(@as(usize, 2), count(lines, "\"field\":\"args.code\""));
    try testing.expectEqual(@as(usize, 0), count(lines, "\"field\":\"output\""));
    // The script's display: on both its started and completed items.
    const display = "\"x-ymir/lua_display\":{\"version\":1,\"source\":\"local x = 1\"," ++
        "\"text\":\"local x = 1\",\"map\":[[12,0,1]]," ++
        "\"colors\":[[0,5,1],[8,9,18],[10,11,10]]}";
    try testing.expectEqual(@as(usize, 2), count(lines, display));
    // Two updates while the message streams: after the first delta and after the fourth (120
    // ms later); the open block runs to the end of the text. The completed message has all.
    try testing.expectEqual(@as(usize, 2), count(lines, "\"type\":\"item.updated\""));
    try testing.expectEqual(
        @as(usize, 1),
        count(lines, "\"x-ymir/highlight\":[{\"field\":\"text\",\"spans\":[[7,5,1]]}]}}"),
    );
    const all = "[[7,5,1],[15,5,1],[23,5,1],[31,5,1]]";
    // The second update and the completed item.
    try testing.expectEqual(
        @as(usize, 2),
        count(lines, "\"x-ymir/highlight\":[{\"field\":\"text\",\"spans\":" ++ all ++ "}]}}"),
    );
    try testing.expectEqual(
        @as(usize, 1),
        count(
            lines,
            "local d\\n```\\n\",\"x-ymir/highlight\":[{\"field\":\"text\",\"spans\":" ++
                all ++ "}]",
        ),
    );
}

test "runner: lua display: running codemode carries lua_display in item.started and snapshot" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const outputs = [_]agent_seam.Output{
        .{ .tool_start = .{
            .call_id = "c1",
            .name = "codemode",
            .args = "{\"code\":\"local x=1;text(x)\"}",
        } },
        .{ .tool_end = .{ .call_id = "c1", .output = "1" } },
    };
    var script_agent: ScriptCallsAgent = .{
        .fake = &fixture.fake,
        .outputs = &outputs,
    };
    var highlighter: highlight.Highlighter = .init(testing.allocator, testing.io, null);
    defer highlighter.deinit();
    var options = fixture.options(fixture.root, null);
    options.agent = script_agent.agent();
    options.highlighter = &highlighter;
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();
    try runner.handle_line(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\"," ++
            "\"params\":{\"session\":\"s_1\",\"input\":{\"text\":\"go\"}}}",
    );
    // Step once: only `.tool_start` has run; the codemode call is still running.
    try runner.step();
    const started_lines = try fixture.take();
    defer testing.allocator.free(started_lines);
    const expected_text = "\"text\":\"local x = 1\\ntext(x)\"";
    try testing.expect(std.mem.find(u8, started_lines, "\"type\":\"item.started\"") != null);
    // The durable item.started line itself must carry x-ymir/lua_display so snapshots, replays
    // and subagent sessions (which discard non-durable runner stdout) show the formatted script
    // while the call is still running.
    var started_has_display = false;
    var it = std.mem.splitScalar(u8, started_lines, '\n');
    while (it.next()) |line| {
        if (std.mem.find(u8, line, "\"type\":\"item.started\"") != null and
            std.mem.find(u8, line, "\"tool\":\"codemode\"") != null and
            std.mem.find(u8, line, expected_text) != null)
        {
            started_has_display = true;
        }
    }
    try testing.expect(started_has_display);

    // A snapshot read from session.db while the tool is still running must carry the display.
    const db_path = try fixture.db_path();
    defer testing.allocator.free(db_path);
    var snap = try session.read_subscribe(testing.allocator, .{
        .db_path = db_path,
        .session = "s_1",
        .project_id = "",
    });
    defer snap.deinit(testing.allocator);
    try testing.expectEqual(session.Failure.none, snap.failure);
    try testing.expect(std.mem.find(u8, snap.snapshot, "\"status\":\"running\"") != null);
    try testing.expect(std.mem.find(u8, snap.snapshot, expected_text) != null);

    // Finish the turn so teardown leaves no open tool.
    try run_turn(&runner);
}

// no reference test: git grep -i 'tool.*patch' a0301b53d -- '*_test.odin'
// finds nested diff tests only (src/agent_lines/nested_diff_test.odin).
test "runner: a direct edit's completed tool item has its patch in the result" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const details = "{\"path\":\"a\",\"edits\":1,\"line\":1," ++
        "\"patch\":\"@@ -1 +1 @@\\n-a\\n+b\\n\"}";
    const args = "{\"path\":\"a\",\"old\":\"a\",\"new\":\"b\"}";
    const outputs = [_]agent_seam.Output{
        .{ .tool_start = .{ .call_id = "c1", .name = "edit", .args = args } },
        .{ .tool_end = .{ .call_id = "c1", .output = "Edited a", .details = details } },
    };
    var script_agent: ScriptCallsAgent = .{ .fake = &fixture.fake, .outputs = &outputs };
    var options = fixture.options(fixture.root, null);
    options.agent = script_agent.agent();
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\"," ++
        "\"params\":{\"session\":\"s_1\",\"input\":{\"text\":\"go\"}}}");
    try run_turn(&runner);
    const lines = try fixture.take();
    defer testing.allocator.free(lines);
    // The completed item has the details as its result, its keys sorted; a direct call has no
    // nested field.
    const sorted = "{\"edits\":1,\"line\":1,\"patch\":\"@@ -1 +1 @@\\n-a\\n+b\\n\",\"path\":\"a\"}";
    const result = "\"output\":\"Edited a\",\"result\":" ++ sorted;
    try testing.expectEqual(@as(usize, 1), count(lines, result));
    try testing.expectEqual(@as(usize, 0), count(lines, "\"x-ymir/nested\":"));
}

// reference: src/runner/translate.odin:244 (tool_complete publishes the details as a json.Value)
// reference: src/api/codec_test.odin:177 (json.Value objects are written with sorted keys)
// reference: src/agent_core/agent_core.odin:2358 (no details go out as {})
test "runner: tool item result: keys sorted, and {} on a completed call with no details" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const outputs = [_]agent_seam.Output{
        .{ .tool_start = .{ .call_id = "c1", .name = "grep", .args = "{\"pattern\":\"x\"}" } },
        .{ .tool_end = .{ .call_id = "c1", .output = "x1", .details = "{\"b\":1,\"a\":true}" } },
        .{ .tool_start = .{ .call_id = "c2", .name = "read", .args = "{\"path\":\"a\"}" } },
        .{ .tool_end = .{ .call_id = "c2", .output = "y2" } },
    };
    var script_agent: ScriptCallsAgent = .{ .fake = &fixture.fake, .outputs = &outputs };
    var options = fixture.options(fixture.root, null);
    options.agent = script_agent.agent();
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\"," ++
        "\"params\":{\"session\":\"s_1\",\"input\":{\"text\":\"go\"}}}");
    try run_turn(&runner);
    const lines = try fixture.take();
    defer testing.allocator.free(lines);
    const sorted = "\"output\":\"x1\",\"result\":{\"a\":true,\"b\":1}";
    try testing.expectEqual(@as(usize, 1), count(lines, sorted));
    try testing.expectEqual(@as(usize, 1), count(lines, "\"output\":\"y2\",\"result\":{},"));
}

test "runner: a failed call with no details has an empty object as its result, live and stored" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const outputs = [_]agent_seam.Output{
        .{ .tool_start = .{ .call_id = "c1", .name = "read", .args = "{\"path\":\"a.lua\"}" } },
        .{ .tool_end = .{ .call_id = "c1", .output = "no definition", .is_error = true } },
    };
    var script_agent: ScriptCallsAgent = .{ .fake = &fixture.fake, .outputs = &outputs };
    var options = fixture.options(fixture.root, null);
    options.agent = script_agent.agent();
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\"," ++
        "\"params\":{\"session\":\"s_1\",\"input\":{\"text\":\"go\"}}}");
    try run_turn(&runner);
    const lines = try fixture.take();
    defer testing.allocator.free(lines);
    const result = "\"output\":\"no definition\",\"result\":{},\"error\":\"no definition\"";
    try testing.expectEqual(@as(usize, 1), count(lines, result));
    // The started item has no result.
    try testing.expectEqual(@as(usize, 1), count(lines, "\"result\":{}"));
    var statement = try runner.writer.db.prepare(
        "SELECT data FROM item WHERE kind = 'tool_call'",
    );
    defer statement.finalize();
    try testing.expect(try statement.step());
    try testing.expectEqual(@as(usize, 1), count(statement.column_text(0), result));
}

test "runner: a call the model asked for opens its item as pending; its start reuses the item" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const outputs = [_]agent_seam.Output{
        .{ .tool_start = .{ .call_id = "c1", .name = "read", .args = "{}", .pending = true } },
        .{ .tool_start = .{ .call_id = "c2", .name = "read", .args = "{}", .pending = true } },
        .{ .tool_start = .{ .call_id = "c1", .name = "read", .args = "{}" } },
        .{ .tool_end = .{ .call_id = "c1", .output = "one" } },
        .{ .tool_start = .{ .call_id = "c2", .name = "read", .args = "{}" } },
        .{ .tool_end = .{ .call_id = "c2", .output = "two" } },
    };
    var batch_agent: ScriptCallsAgent = .{ .fake = &fixture.fake, .outputs = &outputs };
    var options = fixture.options(fixture.root, null);
    options.agent = batch_agent.agent();
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"go\"}}}");
    try run_turn(&runner);
    const lines = try fixture.take();
    defer testing.allocator.free(lines);
    // Two pending starts, then a start of each call when it runs; the pending flag is only
    // on the first start.
    try testing.expectEqual(@as(usize, 2), count(lines, "\"x-ymir/pending\":true"));
    try testing.expectEqual(@as(usize, 4), count(
        lines,
        "\"type\":\"item.started\",\"at\":\"2026-01-02T03:05:00.000Z\",\"data\":{\"id\":\"t",
    ));
    // The pending item and the running item of c1 are one item.
    const pending_at = std.mem.find(
        u8,
        lines,
        "\"x-ymir/pending\":true,\"x-ymir/call_id\":\"c1\"",
    ) orelse return error.TestUnexpectedResult;
    const id_key = "\"item\":\"";
    const id_at = (std.mem.findLast(
        u8,
        lines[0..pending_at],
        id_key,
    ) orelse return error.TestUnexpectedResult) + id_key.len;
    const id_end = id_at + (std.mem.findScalar(
        u8,
        lines[id_at..],
        '"',
    ) orelse return error.TestUnexpectedResult);
    const c1_item = try testing.allocator.print(
        "\"item\":\"{s}\",\"type\":\"item.",
        .{lines[id_at..id_end]},
    );
    defer testing.allocator.free(c1_item);
    try testing.expectEqual(@as(usize, 3), count(lines, c1_item));
    try testing.expectEqual(@as(usize, 1), count(lines, "\"output\":\"one\""));
}

/// The id of the first request item whose `item.started` or `item.completed` has `status`.
fn request_item_id(lines: []const u8, status: []const u8) ![]const u8 {
    var buffer: [64]u8 = undefined;
    const needle = try std.mem.print(&buffer, "\"kind\":\"request\",\"status\":\"{s}\"", .{status});
    const at = std.mem.find(u8, lines, needle) orelse return error.TestUnexpectedResult;
    const key = "\"id\":\"";
    const id_at = (std.mem.findLast(u8, lines[0..at], key) orelse
        return error.TestUnexpectedResult) + key.len;
    const id_end = id_at + (std.mem.findScalar(u8, lines[id_at..], '"') orelse
        return error.TestUnexpectedResult);
    return lines[id_at..id_end];
}

test "runner: an approval opens its own request item and completes it after request.resolved" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var gate = try ask_gate(fixture);
    defer gate.deinit();
    fixture.fake.tool = .{
        .id = "c1",
        .name = "write",
        .args = "{\"path\":\"out.txt\",\"content\":\"APPROVED\"}",
    };
    fixture.fake.gate = gate.agent_gate();
    const outputs = [_]agent_seam.Output{.{ .tool_start = .{
        .call_id = "c1",
        .name = "write",
        .args = "{\"path\":\"out.txt\",\"content\":\"APPROVED\"}",
    } }};
    var start_agent: ScriptCallsAgent = .{ .fake = &fixture.fake, .outputs = &outputs };
    var options = fixture.options(fixture.root, null);
    options.agent = start_agent.agent();
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();
    gate.db = runner.writer.db;
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"write out.txt\"}}}");
    try run_turn(&runner);
    const lines = try fixture.take();
    defer testing.allocator.free(lines);
    // The item id of the tool call.
    const tool_at = std.mem.find(
        u8,
        lines,
        "\"x-ymir/call_id\":\"c1\"",
    ) orelse return error.TestUnexpectedResult;
    const id_key = "\"item\":\"";
    const id_at = (std.mem.findLast(
        u8,
        lines[0..tool_at],
        id_key,
    ) orelse return error.TestUnexpectedResult) + id_key.len;
    const id_end = id_at + (std.mem.findScalar(
        u8,
        lines[id_at..],
        '"',
    ) orelse return error.TestUnexpectedResult);
    const tool_request = try testing.allocator.print(
        "\"session\":\"s_1\",\"item\":\"{s}\",\"kind\":\"tool\"",
        .{lines[id_at..id_end]},
    );
    defer testing.allocator.free(tool_request);
    // The request names its own item, not the tool call's.
    const request_item = try testing.allocator.dupe(u8, try request_item_id(lines, "running"));
    defer testing.allocator.free(request_item);
    try testing.expect(!std.mem.eql(u8, request_item, lines[id_at..id_end]));
    const item = try testing.allocator.print(
        "\"session\":\"s_1\",\"item\":\"{s}\",\"kind\":\"tool\"",
        .{request_item},
    );
    defer testing.allocator.free(item);
    // item.started (kind request, running), request.opened and request/approval carry it.
    try testing.expectEqual(@as(usize, 1), count(lines, "\"type\":\"request.opened\""));
    try testing.expectEqual(
        @as(usize, 1),
        count(lines, "\"kind\":\"request\",\"status\":\"running\""),
    );
    try testing.expectEqual(@as(usize, 3), count(lines, item));
    try testing.expectEqual(@as(usize, 0), count(lines, tool_request));
    var buffer: [256]u8 = undefined;
    const started = try std.mem.print(&buffer, "\"item\":\"{s}\",\"type\":\"item.started\"", .{
        request_item,
    });
    const started_at = std.mem.find(u8, lines, started) orelse return error.TestUnexpectedResult;
    const opened = try std.mem.print(&buffer, "\"item\":\"{s}\",\"type\":\"request.opened\"", .{
        request_item,
    });
    const opened_at = std.mem.find(u8, lines, opened) orelse return error.TestUnexpectedResult;
    const asked_at = std.mem.find(u8, lines, "\"method\":\"request/approval\"") orelse
        return error.TestUnexpectedResult;
    try testing.expect(started_at < opened_at);
    try testing.expect(opened_at < asked_at);
    const request = try testing.allocator.dupe(u8, runner.open_request());
    defer testing.allocator.free(request);

    // The answer: request.resolved names the item, then the item completes with the
    // request's ids and the answer.
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"decision\":\"once\",\"au" ++
        "thor\":{\"id\":\"u_b\",\"name\":\"B\",\"via\":\"local\"}}}");
    try run_turn(&runner);
    const answered = try fixture.take();
    defer testing.allocator.free(answered);
    const resolved = try std.mem.print(&buffer, "\"item\":\"{s}\",\"type\":\"request.resolved\"", .{
        request_item,
    });
    const resolved_at = std.mem.find(u8, answered, resolved) orelse
        return error.TestUnexpectedResult;
    const completed_data = try testing.allocator.print(
        "\"data\":{{\"request\":{{\"request\":\"{s}\",\"session\":\"s_1\"," ++
            "\"item\":\"{s}\",\"kind\":\"tool\"}},\"answer\":{{\"request\":\"{s}\"," ++
            "\"decision\":\"once\",\"author\":{{\"id\":\"u_b\",\"name\":\"B\"," ++
            "\"via\":\"local\"}}}}}}",
        .{ request, request_item, request },
    );
    defer testing.allocator.free(completed_data);
    const completed_at = std.mem.find(u8, answered, completed_data) orelse
        return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 1), count(answered, "\"kind\":\"request\",\"status\":" ++
        "\"completed\""));
    try testing.expect(resolved_at < completed_at);
}

test "runner: a settings/write of mode and a policy rule applies both to the next decision" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const names = try settings_paths(fixture);
    defer for (names) |name| testing.allocator.free(name);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs = try arena.print("{s}/docs/a.md", .{fixture.root});
    const src = try arena.print("{s}/src/a.zig", .{fixture.root});
    const policy = try Policy.load(
        testing.allocator,
        &.{},
        .{ .project = fixture.root, .workspace = fixture.root },
    );
    var gate: PolicyGate = .init(
        testing.allocator,
        testing.io,
        policy,
        .main,
        fixture.clock.clock(),
    );
    defer gate.deinit();
    gate.roots = .{ .project = fixture.root, .workspace = fixture.root };
    // The start took the mode from the environment (YMIR_SECURITY).
    gate.mode_override = .full;
    gate.policy.mode = .full;
    try put(fixture, "local.json", "{\"policy_enabled\":\"on\"}");
    var options = fixture.options(fixture.root, null);
    options.settings_files = .{ .local = names[0], .session = names[1] };
    options.policy = gate.policy_sink();
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();
    const check = struct {
        fn of(
            g: *PolicyGate,
            buffer: []u8,
            path: []const u8,
        ) !std.meta.Tag(@import("agent.zig").GateResult) {
            const args = try std.mem.print(
                buffer,
                "{{\"path\":\"{s}\",\"content\":\"\"}}",
                .{path},
            );
            return std.meta.activeTag(g.agent_gate().check(.{
                .id = "c1",
                .name = "write",
                .args = args,
            }));
        }
    };
    var buffer: [512]u8 = undefined;
    try testing.expectEqual(.allow, try check.of(&gate, &buffer, docs));
    try testing.expectEqual(.allow, try check.of(&gate, &buffer, src));
    const line = try arena.print("{{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"settings/" ++
        "write\",\"params\":{{\"session\":\"s_1\",\"scope\":\"session\",\"values\":{{\"mode\":\"" ++
        "ask\",\"policy\":{{\"rules\":[{{\"deny\":\"file.write {s}/docs/**\"}}]}}}}}}}}", .{
        fixture.root,
    });
    const written = try send(fixture, &runner, line);
    defer testing.allocator.free(written);
    try testing.expectEqual(@as(usize, 2), count(written, "\"type\":\"settings.updated\""));
    // The rule denies its folder; the written mode, not the start's, asks for the rest.
    try testing.expectEqual(.deny, try check.of(&gate, &buffer, docs));
    try testing.expectEqual(.ask, try check.of(&gate, &buffer, src));
}

test "runner: a settings/write of model changes the model of the next turn" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const names = try settings_paths(fixture);
    defer for (names) |name| testing.allocator.free(name);
    var runner = try open_with_files(fixture, names[0], names[1]);
    defer runner.close();
    const turn = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{\"session" ++
        "\":\"s_1\",\"input\":{\"text\":\"hi\"}}}";

    const first = try send(fixture, &runner, turn);
    testing.allocator.free(first);
    try run_turn(&runner);
    try testing.expectEqualStrings("", fixture.fake.model.items);

    const written = try send(fixture, &runner, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"setti" ++
        "ngs/write\",\"params\":" ++
        "{\"session\":\"s_1\",\"scope\":\"session\",\"key\":\"model\",\"value\":\"a/b\"}}");
    defer testing.allocator.free(written);
    try testing.expect(count(written, "\"id\":4,\"result\"") == 1);
    const second = try send(fixture, &runner, turn);
    testing.allocator.free(second);
    try run_turn(&runner);
    try testing.expectEqualStrings("a/b", fixture.fake.model.items);

    const rewritten = try send(fixture, &runner, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"set" ++
        "tings/write\",\"params\":" ++
        "{\"session\":\"s_1\",\"scope\":\"session\",\"key\":\"model\",\"value\":\"c/d\"}}");
    defer testing.allocator.free(rewritten);
    const third = try send(fixture, &runner, turn);
    testing.allocator.free(third);
    try run_turn(&runner);
    try testing.expectEqualStrings("c/d", fixture.fake.model.items);
}

// A bad value of a session mode: an error that names an unknown security mode.
// reference: src/runner/runner_agent_test.odin:805
test "runner: settings/write refuses a bad mode or thinking value with the reference text" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var runner = try fixture.open();
    defer runner.close();
    const request = "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"settings/write\",\"params\":" ++
        "{\"session\":\"s_1\",\"scope\":\"session\",\"values\":";
    const mode = try send(fixture, &runner, request ++ "{\"mode\":\"lax\"}}}");
    defer testing.allocator.free(mode);
    try testing.expectEqual(1, count(mode, "\"error\""));
    try testing.expectEqual(1, count(mode, "unknown security mode"));
    // The texts of src/runner/settings.odin:250-251, with the value as JSON.
    try testing.expectEqual(1, count(mode, "\"message\":\"unknown security mode \\\"lax\\\" " ++
        "(read-only, ask, auto or full)\""));
    // no reference test: git grep -n 'turbo\|not a valid' a0301b53d -- 'src/runner/*_test.odin'
    // finds none; the probe of both binaries gives this text (settings.odin:251).
    const thinking = try send(fixture, &runner, request ++ "{\"thinking\":\"turbo\"}}}");
    defer testing.allocator.free(thinking);
    try testing.expectEqual(1, count(thinking, "{\"code\":-32602,\"message\":\"thinking: " ++
        "not a valid value: \\\"turbo\\\"\",\"data\":{\"kind\":\"invalid_params\"}}"));
    // A project-only key in the session scope: a setting_scope error.
    // reference: src/runner/runner_agent_test.odin:802
    const env = try send(fixture, &runner, request ++ "{\"env\":{}}}}");
    defer testing.allocator.free(env);
    try testing.expectEqual(1, count(env, "\"setting_scope\""));
    // The text of src/runner/settings.odin:248.
    try testing.expectEqual(1, count(env, "{\"code\":-32007,\"message\":\"env: not a session " ++
        "setting\",\"data\":{\"kind\":\"setting_scope\"}}"));
}

test "runner: model and start settings obey their wire contracts without changing refused files" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const names = try settings_paths(fixture);
    defer for (names) |name| testing.allocator.free(name);
    try put(fixture, "local.json", "{\"model\":\"p/m\"}");
    try put(fixture, "session.json", "{\"model\":\"b\"}");
    var runner = try open_with_files(fixture, names[0], names[1]);
    defer runner.close();
    const layers = @import("../settings/layers.zig");
    const value = try layers.merge(testing.allocator, &runner.settings.stack, "model");
    try testing.expectEqualStrings("\"b\"", value.chain.get(.session) orelse return error.NoModel);
    try testing.expect(value.refused.contains(.session));
    try testing.expectEqualStrings("\"p/m\"", value.value orelse return error.NoModel);
    const request = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"settings/write\",\"params\":" ++
        "{\"session\":\"s_1\",\"scope\":";
    const model = try send(fixture, &runner, request ++
        "\"project\",\"key\":\"model\",\"value\":\"b\"}}");
    defer testing.allocator.free(model);
    try testing.expectEqual(1, count(model, "\"code\":-32602"));
    try testing.expectEqual(1, count(model, "\"message\":\"model: not a valid value: \\\"b\\\"\""));
    const start = try send(fixture, &runner, request ++
        "\"session\",\"key\":\"x-ymir/start\",\"value\":{}}}");
    defer testing.allocator.free(start);
    try testing.expectEqual(1, count(start, "\"id\":2,\"result\""));
    const bad = try send(fixture, &runner, request ++
        "\"session\",\"key\":\"x-ymir/start\",\"value\":\"x\"}}");
    defer testing.allocator.free(bad);
    try testing.expectEqual(1, count(bad, "\"code\":-32602"));
    const expected = [_][]const u8{ "{\"model\":\"p/m\"}", "{\"model\":\"b\"}" };
    for (names, expected) |path, bytes| {
        const actual = try std.Io.Dir.cwd().readFileAlloc(
            testing.io,
            path,
            testing.allocator,
            .limited(1 << 16),
        );
        defer testing.allocator.free(actual);
        try testing.expectEqualStrings(bytes, actual);
    }
}

/// The fake agent with a model list.
const ListAgent = struct {
    fake: *FakeAgent,
    list: []const agent_seam.Model,
    catalog_list: []const agent_seam.Catalog = &.{},
    /// The model that the agent is set to run; empty: the model of its stats.
    selected: []const u8 = "",
    /// The hidden texts that the agent took, one after the other; null: it drops them.
    notices: ?*std.ArrayList(u8) = null,

    fn agent(list_agent: *ListAgent) Agent {
        return .{ .context = list_agent, .vtable = &vtable };
    }

    const vtable: Agent.VTable = .{
        .prompt = prompt,
        .steer = steer,
        .abort = abort,
        .next = next,
        .answer = answer,
        .stats = stats,
        .select_model = select_model,
        .models = models,
        .catalogs = catalogs,
        .selected = selected_model,
        .notice = notice,
    };

    fn catalogs(
        context: *anyopaque,
        _: std.mem.Allocator,
    ) error{OutOfMemory}![]const agent_seam.Catalog {
        return of(context).catalog_list;
    }

    fn notice(context: *anyopaque, value: agent_seam.Notice) error{OutOfMemory}!void {
        const notices = of(context).notices orelse return;
        try notices.appendSlice(testing.allocator, value.text);
    }

    fn of(context: *anyopaque) *ListAgent {
        return @ptrCast(@alignCast(context));
    }

    fn prompt(context: *anyopaque, input: protocol.Input) error{OutOfMemory}!void {
        return of(context).fake.agent().prompt(input);
    }

    fn steer(context: *anyopaque, input: protocol.Input) error{OutOfMemory}!bool {
        return of(context).fake.agent().steer(input);
    }

    fn abort(context: *anyopaque) bool {
        return of(context).fake.agent().abort();
    }

    fn next(context: *anyopaque) ?agent_seam.Output {
        return of(context).fake.agent().next();
    }

    fn answer(context: *anyopaque, key: agent_seam.ApprovalKey, allow: bool) void {
        of(context).fake.agent().answer(key, allow);
    }

    fn stats(context: *anyopaque) agent_seam.Stats {
        return of(context).fake.agent().stats();
    }

    fn select_model(context: *anyopaque, model: []const u8) error{OutOfMemory}!void {
        return of(context).fake.agent().select_model(model);
    }

    fn models(
        context: *anyopaque,
        arena: std.mem.Allocator,
    ) error{OutOfMemory}![]const agent_seam.Model {
        _ = arena;
        return of(context).list;
    }

    fn selected_model(context: *anyopaque) []const u8 {
        return of(context).selected;
    }
};

const UsageCache = @import("../providers/UsageCache.zig");
const UsageSnapshot = @import("../providers/UsageSnapshot.zig");

const UsageReader = struct {
    project: []const u8,
    authorized: bool = true,
    reads: u32 = 0,

    const snapshot =
        \\{"version":1,"windows":[{"kind":"quota","label":"wk","used_fraction":0}],"raw":"secret"}
    ;
    const vtable: UsageCache.Reader.VTable = .{ .resolve = resolve, .read = read_usage };

    fn resolve(context: *anyopaque, scope: UsageCache.Scope) ?UsageCache.Key {
        const reader: *UsageReader = @ptrCast(@alignCast(context));
        if (!reader.authorized) return null;
        if (!std.mem.eql(u8, scope.project_root, reader.project)) return null;
        if (!std.mem.eql(u8, scope.session, "s_1")) return null;
        if (!std.mem.eql(u8, scope.provider, "fake")) return null;
        return .{
            .provider = @fromBackingInt(1),
            .credential = @fromBackingInt(1),
            .plugin = @fromBackingInt(1),
        };
    }

    fn read_usage(
        context: *anyopaque,
        _: UsageCache.Key,
        _: u64,
        buffer: *[UsageSnapshot.RESPONSE_BYTES_MAX]u8,
    ) UsageCache.ReadError!UsageCache.ReadResult {
        const reader: *UsageReader = @ptrCast(@alignCast(context));
        reader.reads += 1;
        @memcpy(buffer[0..snapshot.len], snapshot);
        return .{ .snapshot = snapshot.len };
    }
};

const USAGE_CALL = "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"x-ymir/usage\",\"params\":";
const USAGE_READ = USAGE_CALL ++ "{\"session\":\"s_1\"}}";
const USAGE_UNAVAILABLE = "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":" ++
    "{\"value\":{\"version\":1,\"state\":\"unavailable\"}}}\n";

test "runner: provider usage is unsupported without an installed reader" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var runner = try fixture.open();
    defer runner.close();
    const line = try send(fixture, &runner, USAGE_READ);
    defer testing.allocator.free(line);
    try testing.expect(std.mem.find(u8, line, "\"kind\":\"unsupported\"") != null);
    try testing.expect(std.mem.find(u8, line, "\"result\":") == null);
}

test "runner: provider usage returns only the selected authorized snapshot" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var list_agent: ListAgent = .{ .fake = &fixture.fake, .list = &.{}, .selected = "fake/m" };
    var reader: UsageReader = .{ .project = fixture.root };
    var options = fixture.options(fixture.root, null);
    options.agent = list_agent.agent();
    options.usage_reader = .{ .context = &reader, .vtable = &UsageReader.vtable };
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();
    const seq_before = runner.writer.last_seq;
    const refused = [_]struct { request: []const u8, kind: []const u8 }{
        .{ .request = USAGE_CALL ++ "{}}", .kind = "\"kind\":\"invalid_params\"" },
        .{ .request = USAGE_CALL ++ "{\"session\":\"s_2\"}}", .kind = "\"kind\":\"not_found\"" },
        .{
            .request = USAGE_CALL ++ "{\"session\":\"s_1\",\"author\":{\"id\":\"other\"," ++
                "\"name\":\"Other\",\"via\":\"link:other\"}}}",
            .kind = "\"kind\":\"forbidden\"",
        },
    };
    for (refused) |test_case| {
        const line = try send(fixture, &runner, test_case.request);
        defer testing.allocator.free(line);
        try testing.expect(std.mem.find(u8, line, test_case.kind) != null);
        try testing.expect(std.mem.find(u8, line, "\"result\":") == null);
    }
    try testing.expectEqual(0, reader.reads);

    const request = USAGE_CALL ++ "{\"session\":\"s_1\",\"level\":\"view\"," ++
        "\"value\":{\"provider\":\"other\",\"credential_generation\":4}}}";
    const line = try send(fixture, &runner, request);
    defer testing.allocator.free(line);
    const expected = "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"value\":{\"version\":1," ++
        "\"state\":\"fresh\",\"provider\":\"fake\",\"updated_at_ms\":1767323100000," ++
        "\"windows\":[{\"kind\":\"quota\",\"label\":\"wk\",\"used_fraction\":0}]}}}\n";
    try testing.expectEqualStrings(expected, line);
    try testing.expectEqual(1, reader.reads);

    reader.authorized = false;
    const disabled = try send(fixture, &runner, USAGE_READ);
    defer testing.allocator.free(disabled);
    try testing.expectEqualStrings(USAGE_UNAVAILABLE, disabled);
    reader.authorized = true;
    reader.project = "/other";
    const wrong_project = try send(fixture, &runner, USAGE_READ);
    defer testing.allocator.free(wrong_project);
    try testing.expectEqualStrings(USAGE_UNAVAILABLE, wrong_project);
    reader.project = fixture.root;
    list_agent.selected = "other/m";
    const other_provider = try send(fixture, &runner, USAGE_READ);
    defer testing.allocator.free(other_provider);
    try testing.expectEqualStrings(USAGE_UNAVAILABLE, other_provider);
    try testing.expectEqual(1, reader.reads);
    try testing.expectEqual(seq_before, runner.writer.last_seq);
}

const AccountUsage = @import("AccountUsage.zig");
const UsageKeys = @import("provider_keys.zig").Keys;
const UsageHost = @import("../plugin/host.zig");
const UsagePackage = @import("../plugin/package.zig");
const UsageNative = @import("../plugin/native_plugin.zig");
const usage_abi = @import("ymir_plugin_h");
const usage_http = @import("../plugin/service.zig");
const UsageClaudeLogin = @import("claude_login.zig");

/// Another token than the login's: model calls take these variables, the usage read never does.
const USAGE_SETUP_TOKEN = "setup-token-inference-only";

fn usage_no_keychain(
    _: std.mem.Allocator,
    _: std.Io,
    _: []const u8,
) UsageClaudeLogin.ReadError![]const u8 {
    @panic("a usage test reads the Claude login from its own folder, not the Keychain");
}

const UsageFixture = struct {
    session: *Fixture,
    memory: std.heap.ArenaAllocator,
    host: UsageHost,
    shell: std.process.Environ.Map,
    keys: UsageKeys,
    claude: UsageClaudeLogin,
    usage: AccountUsage,
    agent: ListAgent,
    backend: @FieldType(Runner.Options, "backend"),

    fn init(transport: usage_http.Transport, model: []const u8) !*UsageFixture {
        const gpa = testing.allocator;
        const io = testing.io;
        const fixture = try gpa.create(UsageFixture);
        errdefer gpa.destroy(fixture);
        fixture.session = try Fixture.init();
        errdefer fixture.session.deinit();
        fixture.memory = .init(gpa);
        errdefer fixture.memory.deinit();
        const arena = fixture.memory.allocator();
        const root = fixture.session.root;
        fixture.host = try .init(gpa, io, .{
            .root = root,
            .plugins_dir = try std.fs.path.join(arena, &.{ root, "plugins" }),
            .store_path = try std.fs.path.join(arena, &.{ root, "plugins.db" }),
        });
        errdefer fixture.host.deinit();
        fixture.shell = .init(gpa);
        errdefer fixture.shell.deinit();
        for ([_][]const u8{
            "USAGE_FIXTURE_KEY", "OPENROUTER_API_KEY", "DEEPSEEK_API_KEY",
            "MOONSHOT_API_KEY",
        }) |name| try fixture.shell.put(name, "test-key-usage-only");
        for ([_][]const u8{
            "CLAUDE_CODE_OAUTH_TOKEN", "YMIR_CLAUDE_ACCESS_TOKEN",
        }) |name| try fixture.shell.put(name, USAGE_SETUP_TOKEN);
        // The Claude Code login, in its own folder: the usage read takes its token.
        const claude_dir = try std.fs.path.join(arena, &.{ root, "claude-config" });
        try std.Io.Dir.cwd().createDirPath(io, claude_dir);
        try std.Io.Dir.cwd().writeFile(io, .{
            .sub_path = try std.fs.path.join(arena, &.{ claude_dir, ".credentials.json" }),
            .data = "{\"claudeAiOauth\":{\"accessToken\":\"test-key-usage-only\"," ++
                "\"expiresAt\":99999999999999}}",
        });
        fixture.claude = .init(gpa, io, &fixture.shell);
        fixture.claude.source.config_dir = claude_dir;
        fixture.claude.source.secret_read = usage_no_keychain;
        const path = try std.fs.path.join(arena, &.{ root, "env" });
        fixture.keys = try .init(gpa, io, &fixture.shell, path);
        fixture.agent = .{ .fake = &fixture.session.fake, .list = &.{}, .selected = model };
        fixture.backend = null;
        fixture.usage = .{
            .gpa = gpa,
            .clock = fixture.session.clock.clock(),
            .root = root,
            .session = "s_1",
            .keys = &fixture.keys,
            .plugins = &fixture.host,
            .transport = transport,
            .claude_login = &fixture.claude,
        };
        return fixture;
    }

    fn deinit(fixture: *UsageFixture) void {
        fixture.keys.deinit();
        fixture.shell.deinit();
        fixture.host.deinit();
        fixture.memory.deinit();
        fixture.session.deinit();
        testing.allocator.destroy(fixture);
    }

    fn open(fixture: *UsageFixture) !Runner {
        const session_fixture = fixture.session;
        var options = session_fixture.options(session_fixture.root, null);
        options.agent = fixture.agent.agent();
        options.usage_reader = fixture.usage.reader();
        options.backend = fixture.backend;
        return Runner.open(testing.allocator, testing.io, &session_fixture.out.writer, options);
    }

    fn pull(fixture: *UsageFixture, runner: *Runner) ![]const u8 {
        const line = try send(fixture.session, runner, USAGE_READ);
        defer testing.allocator.free(line);
        return fixture.memory.allocator().dupe(u8, line);
    }

    fn advance(fixture: *UsageFixture, ms: u32) void {
        fixture.session.clock.advance_ns(@as(u64, ms) * std.time.ns_per_ms);
    }
};

const FakeUsagePlugin = struct {
    mode: Mode = .valid,
    constructed: u32 = 0,
    mapped: u32 = 0,
    request_ok: bool = false,
    response_ok: bool = false,

    const Mode = enum { valid, malformed, duplicate_emit, forbidden };
    const registration =
        \\[{"kind":"provider","id":"usage-fake","wire":"openai","base":"https://usage.test/v1",
        \\ "key_env":"USAGE_FIXTURE_KEY","usage_api":1,"usage_origin":"https://usage.test"}]
    ;
    const request_json = "{\"method\":\"GET\",\"path\":\"/usage?scope=account\"}";
    const snapshot_row = "{\"kind\":\"balance\",\"label\":\"credits\"," ++
        "\"amount\":0,\"unit\":\"USD\"}";
    const snapshot_start = "{\"version\":1,\"windows\":[" ++ snapshot_row;
    const good = snapshot_start ++ "],\"raw\":\"private-remote-text\"}";
    const bad = snapshot_start ++ ",{\"kind\":\"quota\",\"label\":\"wk\",\"used_fraction\":2}]}";
    const api: UsageNative.Api = .{
        .struct_size = @sizeOf(UsageNative.Api),
        .abi_major = UsageNative.ABI_MAJOR,
        .abi_minor = UsageNative.ABI_MINOR,
        .contract_major = UsageNative.CONTRACT_MAJOR,
        .create = create,
        .invoke = invoke,
        .destroy = destroy,
    };

    fn publish(fake: *FakeUsagePlugin, fixture: *UsageFixture) !void {
        const gpa = testing.allocator;
        const arena = fixture.memory.allocator();
        const host = &fixture.host;
        var native: UsageNative = undefined;
        try native.start(gpa, entry, "{}", null);
        errdefer native.deinit();
        native.context = fake;
        const descriptors = switch (try UsagePackage.register(arena, native.as_plugin())) {
            .descriptors => |descriptors| descriptors,
            .refused => return error.TestUnexpectedResult,
        };
        const packages = try gpa.alloc(UsagePackage, 1);
        errdefer gpa.free(packages);
        packages[0] = .{
            .arena = .init(gpa),
            .manifest = .{
                .id = "usage-owner",
                .version = "1",
                .runtime = .native,
                .entry = "unused",
                .roles = .server,
            },
            .runtime = .{ .native = native },
        };
        try host.registry.publish(arena, &.{.{
            .plugin = "usage-owner",
            .descriptors = descriptors,
        }}, null);
        host.active = packages;
    }

    fn entry(_: u32, _: u32) callconv(.c) ?*const UsageNative.Api {
        return &api;
    }

    fn create(_: UsageNative.String, context: ?*?*anyopaque) callconv(.c) i32 {
        context.?.* = null;
        return 0;
    }

    fn invoke(
        context: ?*anyopaque,
        operation: UsageNative.String,
        input: UsageNative.String,
        _: UsageNative.String,
        emit: usage_abi.ymir_plugin_emit,
        target: ?*anyopaque,
    ) callconv(.c) i32 {
        const fake: *FakeUsagePlugin = @ptrCast(@alignCast(context.?));
        const name = operation.data[0..@intCast(operation.len)];
        const args = input.data[0..@intCast(input.len)];
        const Operation = enum {
            register,
            @"provider.usage-fake.usage.request",
            @"provider.usage-fake.usage.response",
        };
        const op = std.meta.stringToEnum(Operation, name) orelse return 1;
        const bytes = switch (op) {
            .register => if (std.mem.eql(u8, args, "{}")) registration else return 1,
            .@"provider.usage-fake.usage.request" => request: {
                fake.constructed += 1;
                fake.request_ok = std.mem.eql(u8, args, "{\"version\":1}");
                break :request switch (fake.mode) {
                    .valid, .malformed, .duplicate_emit => request_json,
                    .forbidden => "{\"method\":\"GET\",\"path\":\"//elsewhere.test/usage\"}",
                };
            },
            .@"provider.usage-fake.usage.response" => response: {
                fake.mapped += 1;
                const expected = "{\"version\":1,\"status\":200," ++
                    "\"body\":\"{\\\"value\\\":0}\"}";
                fake.response_ok = std.mem.eql(u8, args, expected);
                break :response switch (fake.mode) {
                    .valid, .duplicate_emit, .forbidden => good,
                    .malformed => bad,
                };
            },
        };
        emit.?(target, 0, .{ .data = bytes.ptr, .len = bytes.len });
        if (op == .@"provider.usage-fake.usage.response" and fake.mode == .duplicate_emit)
            emit.?(target, 0, .{ .data = bytes.ptr, .len = bytes.len });
        return 0;
    }

    fn destroy(_: ?*anyopaque) callconv(.c) void {}
};

/// Usage reads send no WebSocket exchange.
fn no_exchange(
    _: *anyopaque,
    _: std.mem.Allocator,
    _: usage_http.WebSocket,
) usage_http.Transport.WebSocketError![]const []const u8 {
    return error.Transport;
}

const FakeUsageHttp = struct {
    sends: u32 = 0,
    reload: ?*UsageHost = null,
    response: usage_http.Response = .{ .status = 200, .body = "{\"value\":0}" },

    fn transport(fake: *FakeUsageHttp) usage_http.Transport {
        return .{ .context = fake, .send_fn = send_request, .exchange_fn = no_exchange };
    }

    fn send_request(
        context: *anyopaque,
        arena: std.mem.Allocator,
        request: usage_http.Send,
    ) usage_http.Transport.Error!usage_http.Response {
        const fake: *FakeUsageHttp = @ptrCast(@alignCast(context));
        fake.sends += 1;
        if (!usage_request_matches(request, "https://usage.test", "/usage?scope=account"))
            return error.Transport;
        if (fake.reload) |host| host.reload(arena, null) catch return error.Transport;
        return fake.response;
    }
};

fn usage_request_matches(request: usage_http.Send, origin: []const u8, path: []const u8) bool {
    // Only the Claude plan endpoint takes a header of its own.
    const headers_ok = if (std.mem.eql(u8, origin, "https://api.anthropic.com"))
        request.headers.len == 1 and
            std.mem.eql(u8, request.headers[0].name, "anthropic-beta") and
            std.mem.eql(u8, request.headers[0].value, "oauth-2025-04-20")
    else
        request.headers.len == 0;
    return request.method == .GET and request.body == null and headers_ok and
        request.usage_body_bytes_max == UsageSnapshot.RESPONSE_BYTES_MAX and
        request.timeout_ms > 0 and request.timeout_ms <= UsageCache.READ_TIMEOUT_MS and
        std.mem.eql(u8, request.origin, origin) and
        std.mem.startsWith(u8, request.url, origin) and
        std.mem.eql(u8, request.url[origin.len..], path) and
        std.mem.eql(u8, request.authorization, "Bearer test-key-usage-only");
}

const USAGE_EMPTY = "\"windows\":[]";
const USAGE_CREDITS = "\"windows\":[" ++ FakeUsagePlugin.snapshot_row ++ "]";

test "plugin provider usage: the selected published owner returns one normalized snapshot" {
    var fake: FakeUsagePlugin = .{};
    var http: FakeUsageHttp = .{};
    const fixture = try UsageFixture.init(http.transport(), "usage-fake/model");
    defer fixture.deinit();
    try fake.publish(fixture);
    var runner = try fixture.open();
    defer runner.close();
    const seq_before = runner.writer.last_seq;
    const reply = try fixture.pull(&runner);
    try testing.expectEqual(1, count(reply, "\"state\":\"fresh\""));
    try testing.expectEqual(1, count(reply, USAGE_CREDITS));
    try testing.expectEqual(0, count(reply, "private-remote-text"));
    try testing.expectEqual(0, count(reply, "test-key-usage-only"));
    try testing.expectEqual(1, fake.constructed);
    try testing.expectEqual(1, fake.mapped);
    try testing.expectEqual(1, http.sends);
    try testing.expect(fake.request_ok and fake.response_ok);
    try testing.expectEqual(seq_before, runner.writer.last_seq);
    fixture.agent.selected = "unused/model";
    try testing.expectEqualStrings(USAGE_UNAVAILABLE, try fixture.pull(&runner));
    try testing.expectEqual(1, http.sends);
}

test "plugin provider usage: a malformed snapshot or two emissions publish no rows" {
    var fake: FakeUsagePlugin = .{ .mode = .malformed };
    var http: FakeUsageHttp = .{};
    const fixture = try UsageFixture.init(http.transport(), "usage-fake/model");
    defer fixture.deinit();
    try fake.publish(fixture);
    var runner = try fixture.open();
    defer runner.close();
    for ([_]FakeUsagePlugin.Mode{ .malformed, .duplicate_emit }) |mode| {
        fake.mode = mode;
        const reply = try fixture.pull(&runner);
        try testing.expectEqual(1, count(reply, "\"state\":\"unavailable\""));
        try testing.expectEqual(0, count(reply, "\"windows\""));
        fixture.advance(UsageCache.BACKOFF_MS_MIN);
    }
    try testing.expectEqual(2, fake.mapped);
    try testing.expectEqual(2, http.sends);
}

test "plugin provider usage: invalid origins and versions cannot register or send" {
    const descriptor = @import("../plugin/descriptor.zig");
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    for ([_][]const u8{
        "\"usage_api\":1,\"usage_origin\":\"http://usage.test\"",
        "\"usage_api\":1,\"usage_origin\":\"https://user@usage.test\"",
        "\"usage_api\":1,\"usage_origin\":\"https://usage.test/usage\"",
        "\"usage_api\":2,\"usage_origin\":\"https://usage.test\"",
        "\"usage_origin\":\"https://usage.test\"",
        "\"usage_api\":1",
    }) |fields| {
        const text = try arena.print("[{{\"kind\":\"provider\",\"id\":\"usage-fake\"," ++
            "\"wire\":\"openai\",\"base\":\"https://usage.test/v1\",{s}}}]", .{fields});
        try testing.expect(try descriptor.parse_batch(arena, text) == .refused);
    }
    var fake: FakeUsagePlugin = .{ .mode = .forbidden };
    var http: FakeUsageHttp = .{};
    const fixture = try UsageFixture.init(http.transport(), "usage-fake/model");
    defer fixture.deinit();
    try fake.publish(fixture);
    var runner = try fixture.open();
    defer runner.close();
    const reply = try fixture.pull(&runner);
    try testing.expectEqual(1, count(reply, "\"state\":\"unavailable\""));
    try testing.expectEqual(0, count(reply, "elsewhere.test"));
    try testing.expectEqual(1, fake.constructed);
    try testing.expectEqual(0, http.sends);
    try testing.expectEqual(0, fake.mapped);
}

test "plugin provider usage: disable drops the snapshot and sends nothing" {
    var fake: FakeUsagePlugin = .{};
    var http: FakeUsageHttp = .{};
    const fixture = try UsageFixture.init(http.transport(), "usage-fake/model");
    defer fixture.deinit();
    try fake.publish(fixture);
    var runner = try fixture.open();
    defer runner.close();
    try testing.expectEqual(1, count(try fixture.pull(&runner), USAGE_CREDITS));
    try fixture.host.set(fixture.memory.allocator(), "usage-owner", .disable, null);
    fixture.advance(UsageCache.TTL_MS);
    try testing.expectEqualStrings(USAGE_UNAVAILABLE, try fixture.pull(&runner));
    try testing.expectEqual(1, fake.constructed);
    try testing.expectEqual(1, fake.mapped);
    try testing.expectEqual(1, http.sends);
}

test "plugin provider usage: 429 keeps the last good snapshot and delays the next read" {
    var fake: FakeUsagePlugin = .{};
    var http: FakeUsageHttp = .{};
    const fixture = try UsageFixture.init(http.transport(), "usage-fake/model");
    defer fixture.deinit();
    try fake.publish(fixture);
    var runner = try fixture.open();
    defer runner.close();
    try testing.expectEqual(1, count(try fixture.pull(&runner), USAGE_CREDITS));
    fixture.advance(UsageCache.TTL_MS);
    http.response = .{ .status = 429, .retry_after_ms = 20_000, .body = "private-rate-limit" };
    const stale = try fixture.pull(&runner);
    try testing.expectEqual(1, count(stale, "\"state\":\"stale\""));
    try testing.expectEqual(1, count(stale, USAGE_CREDITS));
    try testing.expectEqual(0, count(stale, "private-rate-limit"));
    try testing.expectEqual(1, fake.mapped);
    try testing.expectEqual(2, http.sends);
    // The hold and its time left (reference: src/gui/app_usage.odin:245-257, 514-524).
    try testing.expectEqual(1, count(stale, "\"failure\":\"limited\",\"retry_in_ms\":20000}"));
    fixture.advance(19_999);
    const held = try std.mem.replaceOwned(
        u8,
        testing.allocator,
        stale,
        "\"retry_in_ms\":20000}",
        "\"retry_in_ms\":1}",
    );
    defer testing.allocator.free(held);
    try testing.expectEqualStrings(held, try fixture.pull(&runner));
    try testing.expectEqual(2, http.sends);
    fixture.advance(1);
    http.response = .{ .status = 200, .body = "{\"value\":0}" };
    try testing.expectEqual(1, count(try fixture.pull(&runner), "\"state\":\"fresh\""));
    try testing.expectEqual(3, http.sends);
}

test "plugin provider usage: a refused read gives its HTTP status" {
    // reference: src/gui/app_usage_test.odin:80-89 (codes 401, 403, 429, 503 give "HTTP %d")
    for ([_]u16{ 401, 403, 429, 503 }) |status| {
        var fake: FakeUsagePlugin = .{};
        var http: FakeUsageHttp = .{};
        const fixture = try UsageFixture.init(http.transport(), "usage-fake/model");
        defer fixture.deinit();
        try fake.publish(fixture);
        var runner = try fixture.open();
        defer runner.close();
        try testing.expectEqual(1, count(try fixture.pull(&runner), USAGE_CREDITS));
        fixture.advance(UsageCache.TTL_MS);
        http.response = .{ .status = status, .body = "credential details must not appear" };
        const failed = try fixture.pull(&runner);
        var expected: [32]u8 = undefined;
        const text = try std.mem.print(&expected, "\"error\":\"HTTP {d}\"", .{status});
        try testing.expectEqual(1, count(failed, text));
        try testing.expectEqual(0, count(failed, "credential details"));
    }
}

test "plugin provider usage: a reload during HTTP drops old data and refuses the response" {
    var fake: FakeUsagePlugin = .{};
    var http: FakeUsageHttp = .{};
    const fixture = try UsageFixture.init(http.transport(), "usage-fake/model");
    defer fixture.deinit();
    try fake.publish(fixture);
    var runner = try fixture.open();
    defer runner.close();
    try testing.expectEqual(1, count(try fixture.pull(&runner), USAGE_CREDITS));
    fixture.advance(UsageCache.TTL_MS);
    const old_generation = fixture.host.registry.generation;
    http.reload = &fixture.host;
    try testing.expectEqualStrings(USAGE_UNAVAILABLE, try fixture.pull(&runner));
    try testing.expectEqual(old_generation + 1, fixture.host.registry.generation);
    try testing.expectEqual(2, fake.constructed);
    try testing.expectEqual(1, fake.mapped);
    try testing.expectEqual(2, http.sends);
}

const LoopbackUsage = struct {
    http: usage_http.HttpTransport,
    listener: std.Io.net.Server,
    origin: []const u8,
    path: []const u8,
    body: []const u8,
    status: std.http.Status = .ok,
    received_status: ?u16 = null,
    received_request: bool = false,

    fn init(origin: []const u8, path: []const u8, body: []const u8) !LoopbackUsage {
        const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        return .{
            .http = .init(testing.allocator, testing.io),
            .listener = try address.listen(testing.io, .{}),
            .origin = origin,
            .path = path,
            .body = body,
        };
    }

    fn deinit(loop: *LoopbackUsage) void {
        loop.http.deinit();
        loop.listener.deinit(testing.io);
    }

    fn transport(loop: *LoopbackUsage) usage_http.Transport {
        return .{ .context = loop, .send_fn = send_request, .exchange_fn = no_exchange };
    }

    fn send_request(
        context: *anyopaque,
        arena: std.mem.Allocator,
        request: usage_http.Send,
    ) usage_http.Transport.Error!usage_http.Response {
        const loop: *LoopbackUsage = @ptrCast(@alignCast(context));
        if (!usage_request_matches(request, loop.origin, loop.path)) return error.Transport;
        var local = request;
        local.origin = try arena.print("http://127.0.0.1:{d}", .{
            loop.listener.socket.address.getPort(),
        });
        local.url = try std.mem.concat(arena, u8, &.{ local.origin, loop.path });
        const response = try loop.http.transport().send(arena, local);
        loop.received_status = response.status;
        return response;
    }

    fn serve(loop: *LoopbackUsage) void {
        const io = testing.io;
        const connection = loop.listener.accept(io) catch return;
        defer connection.close(io);
        var in_buffer: [4096]u8 = undefined;
        var out_buffer: [4096]u8 = undefined;
        var reader = connection.reader(io, &in_buffer);
        var writer = connection.writer(io, &out_buffer);
        var server: std.http.Server = .init(&reader.interface, &writer.interface);
        var request = server.receiveHead() catch return;
        loop.received_request = request.head.method == .GET and
            std.mem.eql(u8, request.head.target, loop.path) and
            count(request.head_buffer, "authorization: Bearer test-key-usage-only") == 1;
        request.respond(loop.body, .{
            .status = loop.status,
            .keep_alive = false,
            .extra_headers = &.{.{ .name = "location", .value = "/must-not-follow" }},
        }) catch return;
    }
};

test "plugin provider usage: a redirect does not dispatch a mapper or publish data" {
    var fake: FakeUsagePlugin = .{};
    var loop = try LoopbackUsage.init("https://usage.test", "/usage?scope=account", "redirect");
    defer loop.deinit();
    loop.status = .found;
    var serving = try testing.io.concurrent(LoopbackUsage.serve, .{&loop});
    defer serving.cancel(testing.io);
    const fixture = try UsageFixture.init(loop.transport(), "usage-fake/model");
    defer fixture.deinit();
    try fake.publish(fixture);
    var runner = try fixture.open();
    defer runner.close();
    const reply = try fixture.pull(&runner);
    try testing.expectEqual(1, count(reply, "\"state\":\"unavailable\""));
    try testing.expectEqual(0, count(reply, "redirect"));
    try testing.expectEqual(@as(?u16, 302), loop.received_status);
    serving.await(testing.io);
    try testing.expect(loop.received_request);
    try testing.expectEqual(1, fake.constructed);
    try testing.expectEqual(0, fake.mapped);
}

const PublicUsageCase = struct {
    model: []const u8,
    origin: []const u8,
    path: []const u8,
    body: []const u8,
    windows: []const u8,
    backend: @FieldType(Runner.Options, "backend") = null,
    provider: ?[]const u8 = null,
};

fn expect_public_usage(case: PublicUsageCase) !void {
    var loop = try LoopbackUsage.init(case.origin, case.path, case.body);
    defer loop.deinit();
    var serving = try testing.io.concurrent(LoopbackUsage.serve, .{&loop});
    defer serving.cancel(testing.io);
    const fixture = try UsageFixture.init(loop.transport(), case.model);
    defer fixture.deinit();
    fixture.backend = case.backend;
    var runner = try fixture.open();
    defer runner.close();
    const reply = try fixture.pull(&runner);
    try testing.expectEqual(1, count(reply, "\"state\":\"fresh\""));
    try testing.expectEqual(1, count(reply, case.windows));
    if (case.provider) |provider| {
        var buffer: [96]u8 = undefined;
        const field = try std.mem.print(&buffer, "\"provider\":\"{s}\"", .{provider});
        try testing.expectEqual(1, count(reply, field));
    }
    try testing.expectEqual(0, count(reply, "test-key-usage-only"));
    try testing.expectEqual(@as(?u16, 200), loop.received_status);
    serving.await(testing.io);
    try testing.expect(loop.received_request);
}

test "public provider usage: OpenRouter reports remaining credits and omits unknown amounts" {
    var probe: PublicUsageCase = .{
        .model = "openrouter/model",
        .origin = "https://openrouter.ai",
        .path = "/api/v1/credits",
        .body = "{\"data\":{\"total_credits\":7.5,\"total_usage\":2}}",
        .windows = "\"windows\":[{\"kind\":\"balance\",\"label\":\"credits\"," ++
            "\"amount\":5.5,\"unit\":\"USD\"}]",
    };
    try expect_public_usage(probe);
    probe.body = "{\"data\":{\"total_credits\":7.5}}";
    probe.windows = USAGE_EMPTY;
    try expect_public_usage(probe);
}

test "public provider usage: DeepSeek reports separate currency balances and omits unknowns" {
    var probe: PublicUsageCase = .{
        .model = "deepseek/model",
        .origin = "https://api.deepseek.com",
        .path = "/user/balance",
        .body = "{\"is_available\":true,\"balance_infos\":[" ++
            "{\"currency\":\"USD\",\"total_balance\":\"0.00\"}," ++
            "{\"currency\":\"CNY\",\"total_balance\":\"4.25\"}]}",
        .windows = "\"windows\":[{\"kind\":\"balance\",\"label\":\"USD balance\"," ++
            "\"amount\":0,\"unit\":\"USD\"},{\"kind\":\"balance\",\"label\":\"CNY balance\"," ++
            "\"amount\":4.25,\"unit\":\"CNY\"}]",
    };
    try expect_public_usage(probe);
    probe.body = "{\"balance_infos\":[{\"currency\":\"USD\",\"total_balance\":null}," ++
        "{\"currency\":\"unknown\",\"total_balance\":\"8\"}]}";
    probe.windows = USAGE_EMPTY;
    try expect_public_usage(probe);
}

// no reference test: the reference reads the Claude plan in the GUI (src/gui/app_usage.odin:167)
// and has no server route; the parser test is in providers/public_usage.zig.
test "public provider usage: Claude Code and the Claude subscription read the Claude plan" {
    var probe: PublicUsageCase = .{
        .model = "claude-code/opus",
        .origin = "https://api.anthropic.com",
        .path = "/api/oauth/usage",
        .body = "{\"five_hour\":{\"utilization\":25,\"resets_at\":\"2027-01-15T05:00:00Z\"}," ++
            "\"seven_day\":null}",
        .windows = "\"windows\":[{\"kind\":\"quota\",\"label\":\"5h\",\"used_fraction\":0.25," ++
            "\"resets_at_ms\":1799989200000,\"period_ms\":18000000}]",
    };
    try expect_public_usage(probe);
    probe.model = "claude-subscription/claude-opus-5-5";
    probe.body = "{\"five_hour\":null}";
    probe.windows = USAGE_EMPTY;
    try expect_public_usage(probe);
}

test "public provider usage: claude-code and claude-subscription keep windows on 429 hold" {
    const FakeClaude = struct {
        sends: u32 = 0,
        last_timeout_ms: u32 = 0,
        response: usage_http.Response = .{ .status = 200, .body = "" },

        fn send_fn(
            context: *anyopaque,
            _: std.mem.Allocator,
            request: usage_http.Send,
        ) usage_http.Transport.Error!usage_http.Response {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.sends += 1;
            self.last_timeout_ms = request.timeout_ms;
            if (!usage_request_matches(request, "https://api.anthropic.com", "/api/oauth/usage"))
                return error.Transport;
            return self.response;
        }
    };
    const first_body =
        "{\"five_hour\":{\"utilization\":25,\"resets_at\":\"2027-01-15T05:00:00Z\"}," ++
        "\"seven_day\":{\"utilization\":60,\"resets_at\":\"2027-01-20T00:00:00Z\"}}";
    const first_windows =
        "\"windows\":[{\"kind\":\"quota\",\"label\":\"5h\",\"used_fraction\":0.25," ++
        "\"resets_at_ms\":1799989200000,\"period_ms\":18000000}," ++
        "{\"kind\":\"quota\",\"label\":\"wk\",\"used_fraction\":0.6," ++
        "\"resets_at_ms\":1800403200000,\"period_ms\":604800000}]";
    const next_body =
        "{\"five_hour\":{\"utilization\":30,\"resets_at\":\"2027-01-15T05:00:00Z\"}," ++
        "\"seven_day\":{\"utilization\":65,\"resets_at\":\"2027-01-20T00:00:00Z\"}}";
    for ([_][]const u8{ "claude-code/opus", "claude-subscription/claude-opus-5-5" }) |model| {
        var http: FakeClaude = .{ .response = .{ .status = 200, .body = first_body } };
        const transport: usage_http.Transport = .{
            .context = &http,
            .send_fn = FakeClaude.send_fn,
            .exchange_fn = no_exchange,
        };
        const fixture = try UsageFixture.init(transport, model);
        defer fixture.deinit();
        var runner = try fixture.open();
        defer runner.close();

        const first = try fixture.pull(&runner);
        try testing.expectEqual(1, count(first, "\"state\":\"fresh\""));
        try testing.expectEqual(1, count(first, first_windows));
        try testing.expect(http.last_timeout_ms >= 10_000);
        try testing.expectEqual(@as(u32, 1), http.sends);

        fixture.advance(UsageCache.TTL_MS);
        http.response = .{ .status = 429, .body = "", .retry_after_ms = 120_000 };
        const limited = try fixture.pull(&runner);
        try testing.expectEqual(1, count(limited, "\"state\":\"stale\""));
        try testing.expectEqual(1, count(limited, first_windows));
        try testing.expectEqual(1, count(limited, "\"failure\":\"limited\""));
        try testing.expectEqual(1, count(limited, "\"retry_in_ms\":120000"));
        try testing.expectEqual(@as(u32, 2), http.sends);

        fixture.advance(60_000);
        const held = try fixture.pull(&runner);
        try testing.expectEqual(1, count(held, "\"state\":\"stale\""));
        try testing.expectEqual(1, count(held, first_windows));
        try testing.expectEqual(1, count(held, "\"retry_in_ms\":60000"));
        try testing.expectEqual(@as(u32, 2), http.sends);

        fixture.advance(60_000);
        http.response = .{ .status = 200, .body = next_body };
        const recovered = try fixture.pull(&runner);
        try testing.expectEqual(1, count(recovered, "\"state\":\"fresh\""));
        try testing.expectEqual(1, count(recovered, "\"used_fraction\":0.3"));
        try testing.expectEqual(1, count(recovered, "\"used_fraction\":0.65"));
        try testing.expectEqual(@as(u32, 3), http.sends);
    }
}

// no reference test: Antigravity quota comes from `agy usage --output-format json` (agy 1.5.22);
// decision antigravity-terms-acp-only: ymir asks the official CLI and sends no HTTP itself.
test "public provider usage: an Antigravity session reads the quota from the agy CLI" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var http: FakeUsageHttp = .{};
    const fixture = try UsageFixture.init(http.transport(), "antigravity/gemini-4-neon");
    defer fixture.deinit();
    const io = testing.io;
    const arena = fixture.memory.allocator();
    const home = try std.fs.path.join(arena, &.{ fixture.session.root, "agy-home" });
    const bin = try std.fs.path.join(arena, &.{ home, ".local", "bin" });
    try std.Io.Dir.cwd().createDirPath(io, bin);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = try std.fs.path.join(arena, &.{ bin, "agy" }),
        .data = @embedFile("../backend/testdata/antigravity/usage.fixture"),
        .flags = .{ .permissions = .fromMode(0o755) },
    });
    try fixture.keys.env.put("HOME", home);
    try fixture.keys.env.put("PATH", "/usr/bin:/bin");
    var runner = try fixture.open();
    defer runner.close();
    const reply = try fixture.pull(&runner);
    try testing.expectEqual(1, count(reply, "\"state\":\"fresh\""));
    try testing.expectEqual(1, count(reply, "\"provider\":\"antigravity\""));
    try testing.expectEqual(1, count(reply, "\"label\":\"Gemini Models weekly\""));
    try testing.expectEqual(1, count(reply, "\"resets_at_ms\":1796709829000"));
    try testing.expectEqual(1, count(reply, "\"label\":\"Gemini Models 5h\""));
    try testing.expectEqual(1, count(reply, "\"resets_at_ms\":1796407578000"));
    // A reset time of 1970-01-01 means the group is not used yet: full, with no reset.
    try testing.expectEqual(1, count(reply, "{\"kind\":\"quota\"," ++
        "\"label\":\"Claude and GPT models weekly\",\"used_fraction\":0,\"period_ms\":604800000}"));
    try testing.expectEqual(1, count(reply, "{\"kind\":\"quota\"," ++
        "\"label\":\"Claude and GPT models 5h\",\"used_fraction\":0,\"period_ms\":18000000}"));
    try testing.expectEqual(0, http.sends);
}

// reference: src/agent/usage_read.odin:19 (a Claude plan: Claude Code's login) and :38 (a
// claude-code model reads it); src/gui/app_usage.odin:97-99 (the session's source). Before the
// first turn a Claude Code session has no model yet; it still runs on Claude Code's login.
test "public provider usage: a Claude Code session with no model yet reads the Claude plan" {
    try expect_public_usage(.{
        .model = "",
        .backend = .@"claude-code",
        .provider = "claude-code",
        .origin = "https://api.anthropic.com",
        .path = "/api/oauth/usage",
        .body = "{\"five_hour\":{\"utilization\":25,\"resets_at\":\"2027-01-15T05:00:00Z\"}}",
        .windows = "\"windows\":[{\"kind\":\"quota\",\"label\":\"5h\",\"used_fraction\":0.25," ++
            "\"resets_at_ms\":1799989200000,\"period_ms\":18000000}]",
    });
}

// no reference test: user decision 2026-12-03, usage reads the Claude Code login; the reference
// reads CLAUDE_CODE_OAUTH_TOKEN first (src/gui/app_usage.odin:121-127). Both token variables
// hold another token in the shared setup; the loopback accepts only the login's token.
test "public provider usage: the Claude plan reads with Claude Code's login, not a token variable" {
    const body = "{\"five_hour\":{\"utilization\":25,\"resets_at\":\"2027-01-15T05:00:00Z\"}}";
    const windows = "\"windows\":[{\"kind\":\"quota\",\"label\":\"5h\",\"used_fraction\":0.25," ++
        "\"resets_at_ms\":1799989200000,\"period_ms\":18000000}]";
    var probe: PublicUsageCase = .{
        .model = "claude-code/opus",
        .origin = "https://api.anthropic.com",
        .path = "/api/oauth/usage",
        .body = body,
        .windows = windows,
    };
    try expect_public_usage(probe);
    probe.model = "claude-subscription/claude-opus-5-5";
    try expect_public_usage(probe);
}

// no reference test: user decision 2026-12-03, usage reads the Claude Code login; the reference
// reads CLAUDE_CODE_OAUTH_TOKEN first (src/gui/app_usage.odin:121-127).
test "public provider usage: with no Claude Code login, a token variable reads no Claude plan" {
    const body = "{\"five_hour\":{\"utilization\":25,\"resets_at\":\"2027-01-15T05:00:00Z\"}}";
    for ([_][]const u8{ "claude-code/opus", "claude-subscription/claude-opus-5-5" }) |model| {
        var loop = try LoopbackUsage.init("https://api.anthropic.com", "/api/oauth/usage", body);
        defer loop.deinit();
        const fixture = try UsageFixture.init(loop.transport(), model);
        defer fixture.deinit();
        try testing.expectEqualStrings(
            USAGE_SETUP_TOKEN,
            fixture.keys.env.get("CLAUDE_CODE_OAUTH_TOKEN").?,
        );
        fixture.usage.claude_login = null;
        var runner = try fixture.open();
        defer runner.close();
        const reply = try fixture.pull(&runner);
        try testing.expectEqual(0, count(reply, "\"state\":\"fresh\""));
        try testing.expectEqual(0, count(reply, USAGE_SETUP_TOKEN));
        try testing.expectEqual(@as(?u16, null), loop.received_status);
    }
}

test "public provider usage: missing or expired Claude Code login reports failure reason" {
    const body = "{\"five_hour\":{\"utilization\":25,\"resets_at\":\"2027-01-15T05:00:00Z\"}}";
    const model = "claude-subscription/claude-opus-5-5";
    {
        var loop = try LoopbackUsage.init("https://api.anthropic.com", "/api/oauth/usage", body);
        defer loop.deinit();
        const fixture = try UsageFixture.init(loop.transport(), model);
        defer fixture.deinit();
        fixture.usage.claude_login = null;
        var runner = try fixture.open();
        defer runner.close();
        const reply = try fixture.pull(&runner);
        try testing.expect(count(reply, "\"state\":\"unavailable\"") == 1);
        try testing.expect(count(reply, "\"provider\":\"claude-subscription\"") == 1);
        try testing.expect(count(reply, "\"failure\":\"no_login\"") == 1);
        try testing.expectEqual(@as(?u16, null), loop.received_status);
    }
    {
        var loop = try LoopbackUsage.init("https://api.anthropic.com", "/api/oauth/usage", body);
        defer loop.deinit();
        const fixture = try UsageFixture.init(loop.transport(), model);
        defer fixture.deinit();
        const creds_path = try std.fs.path.join(
            fixture.memory.allocator(),
            &.{ fixture.claude.source.config_dir, ".credentials.json" },
        );
        try std.Io.Dir.cwd().writeFile(testing.io, .{
            .sub_path = creds_path,
            .data = "{\"claudeAiOauth\":{\"accessToken\":\"expired-tok\",\"expiresAt\":1000}}",
        });
        var runner = try fixture.open();
        defer runner.close();
        const reply = try fixture.pull(&runner);
        try testing.expect(count(reply, "\"state\":\"unavailable\"") == 1);
        try testing.expect(count(reply, "\"provider\":\"claude-subscription\"") == 1);
        try testing.expect(count(reply, "\"failure\":\"login_expired\"") == 1);
        try testing.expectEqual(0, count(reply, "expired-tok"));
        try testing.expectEqual(@as(?u16, null), loop.received_status);
    }
}

test "public provider usage: Moonshot reports available balance and omits unknown amounts" {
    var probe: PublicUsageCase = .{
        .model = "moonshotai/model",
        .origin = "https://api.moonshot.ai",
        .path = "/v1/users/me/balance",
        .body = "{\"code\":0,\"data\":{\"available_balance\":1.25,\"voucher_balance\":9}}",
        .windows = "\"windows\":[{\"kind\":\"balance\",\"label\":\"balance\"," ++
            "\"amount\":1.25,\"unit\":\"USD\"}]",
    };
    try expect_public_usage(probe);
    probe.body = "{\"data\":{\"available_balance\":\"unknown\"}}";
    probe.windows = USAGE_EMPTY;
    try expect_public_usage(probe);
}

const LIST = [_]agent_seam.Model{.{ .provider = "fake", .id = "m", .name = "m" }};

test "runner: model/list carries efforts, origin and catalogs" {
    const model_catalog = @import("../catalog/model_catalog.zig");
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var sol_efforts: model_catalog.Efforts = .empty;
    sol_efforts.insert(.low);
    sol_efforts.insert(.medium);
    sol_efforts.insert(.high);
    sol_efforts.insert(.xhigh);
    sol_efforts.insert(.max);
    sol_efforts.insert(.ultra);
    var luna_efforts: model_catalog.Efforts = .empty;
    luna_efforts.insert(.low);
    const rows = [_]agent_seam.Model{
        .{
            .provider = "openai-codex",
            .id = "gpt-6.2-sol",
            .name = "GPT-6.2-Sol",
            .context_window = 272_000,
            .efforts = sol_efforts,
            .default_effort = .low,
            .origin = .live,
        },
        .{
            .provider = "openai-codex",
            .id = "gpt-5.6-luna",
            .name = "GPT-5.6-Luna",
            .context_window = 200_000,
            .efforts = luna_efforts,
            .hidden = true,
            .origin = .cached,
        },
        .{
            .provider = "anthropic",
            .id = "claude-opus-5-5",
            .name = "Claude Opus 5.5",
            .context_window = 1_000_000,
            .origin = .seed,
        },
    };
    const cats = [_]agent_seam.Catalog{
        .{
            .provider = "openai-codex",
            .origin = .cached,
            .age_s = 10_800,
            .failure = .timeout,
        },
        .{
            .provider = "claude-code",
            .origin = .live,
            .age_s = 42,
        },
    };
    var list_agent: ListAgent = .{
        .fake = &fixture.fake,
        .list = &rows,
        .catalog_list = &cats,
    };
    var options = fixture.options(fixture.root, null);
    options.agent = list_agent.agent();
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();

    const listed = try send(
        fixture,
        &runner,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"model/list\",\"params\":{\"session\":\"s_1\"}}",
    );
    defer testing.allocator.free(listed);
    try testing.expectEqual(@as(usize, 1), count(
        listed,
        "\"efforts\":[\"low\",\"medium\",\"high\",\"xhigh\",\"max\",\"ultra\"]," ++
            "\"default_effort\":\"low\",\"origin\":\"live\"}",
    ));
    try testing.expectEqual(@as(usize, 1), count(
        listed,
        "\"efforts\":[\"low\"],\"hidden\":true,\"origin\":\"cached\"}",
    ));
    try testing.expectEqual(@as(usize, 1), count(
        listed,
        "\"id\":\"claude-opus-5-5\",\"name\":\"Claude Opus 5.5\"," ++
            "\"context_window\":1000000,\"origin\":\"seed\"}",
    ));
    try testing.expectEqual(@as(usize, 1), count(
        listed,
        "\"catalogs\":[{\"provider\":\"openai-codex\",\"origin\":\"cached\"," ++
            "\"age_s\":10800,\"failure\":\"timeout\"}," ++
            "{\"provider\":\"claude-code\",\"origin\":\"live\",\"age_s\":42}]",
    ));
}

test "runner: model/list lists models; commands/list lists mode, reload and project skills" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.createDirPath(testing.io, ".git");
    try fixture.tmp.dir.createDirPath(testing.io, ".ymir/skills/probe-skill");
    try fixture.tmp.dir.writeFile(testing.io, .{
        .sub_path = ".ymir/skills/probe-skill/SKILL.md",
        .data = "---\nname: probe-skill\ndescription: a probe skill\n---\nBODY\n",
    });
    var list_agent: ListAgent = .{ .fake = &fixture.fake, .list = &LIST };
    var options = fixture.options(fixture.root, null);
    options.agent = list_agent.agent();
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();

    const listed = try send(
        fixture,
        &runner,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"model/list\",\"params\":{\"session\":\"s_1\"}}",
    );
    defer testing.allocator.free(listed);
    try testing.expectEqual(@as(usize, 1), count(
        listed,
        "\"id\":1,\"result\":{\"models\":[{\"provider\":\"fake\",\"id\":\"m\",\"name\":\"m\"",
    ));

    const commands = try send(fixture, &runner, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"comm" ++
        "ands/list\",\"params\":{\"session\":\"s_1\"}}");
    defer testing.allocator.free(commands);
    try testing.expectEqual(@as(usize, 1), count(
        commands,
        "\"id\":2,\"result\":{\"commands\":[{\"name\":\"ymir-mode\"",
    ));
    // The runner serves /reload_settings itself too.
    const reload = "},{\"name\":\"reload_settings\"," ++
        "\"description\":\"read settings, skills, checks, plugins and MCP servers again\"," ++
        "\"source\":\"extension\"}";
    try testing.expectEqual(@as(usize, 1), count(commands, reload));
    const skill = try testing.allocator.print("\"skills\":[{{\"name\":\"probe-skill\",\"descript" ++
        "ion\":\"a probe skill\",\"path\":\"{s}/.ymir/skills/probe-skill/SKILL.md\",\"on\":true}" ++
        "}]", .{fixture.root});
    defer testing.allocator.free(skill);
    try testing.expectEqual(@as(usize, 1), count(commands, skill));
}

fn expect_probe_skill(arena: std.mem.Allocator, reply: []const u8, on: bool) !void {
    const Reply = struct { result: protocol.CommandsListResult };
    const decoded = try std.json.parseFromSliceLeaky(Reply, arena, reply, .{
        .ignore_unknown_fields = true,
    });
    for (decoded.result.skills) |info| {
        if (std.mem.eql(u8, info.name, "probe-skill")) return testing.expectEqual(on, info.on);
    }
    return error.MissingProbeSkill;
}

test "runner: skill commands and skills/set share durable context without a turn" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.createDirPath(testing.io, ".agents/skills/probe-skill");
    try fixture.tmp.dir.writeFile(testing.io, .{
        .sub_path = ".agents/skills/probe-skill/SKILL.md",
        .data = "---\nname: probe-skill\n---\nPROBE SKILL BODY\n",
    });
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const skill_catalog = @import("skills.zig");
    const entries = try skill_catalog.discover(arena, testing.io, fixture.root, "");
    const SkillSession = @import("skill_session.zig");
    var skills: SkillSession = .init(testing.allocator, testing.io, entries);
    defer skills.deinit();
    var runner = try Runner.open(
        testing.allocator,
        testing.io,
        &fixture.out.writer,
        fixture.options(fixture.root, null),
    );
    defer runner.close();
    runner.skills = &skills;
    const list = "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"commands/list\"," ++
        "\"params\":{\"session\":\"s_1\"}}";
    const before = try send(fixture, &runner, list);
    defer testing.allocator.free(before);
    try expect_probe_skill(arena, before, false);

    const load = try testing.allocator.print("{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/" ++
        "start\",\"params\":{{\"session\":\"s_1\",\"input\":{{\"text\":\"/ymir-skill " ++
        "{{\\\"name\\\":\\\"probe-skill\\\",\\\"path\\\":\\\"{s}/.agents/skills/probe-skill/" ++
        "SKILL.md\\\"}}\"}}}}}}", .{fixture.root});
    defer testing.allocator.free(load);
    const loaded = try send(fixture, &runner, load);
    defer testing.allocator.free(loaded);
    try testing.expectEqual(@as(usize, 1), count(
        loaded,
        "\"id\":1,\"result\":{\"item\":\"\",\"queued\":false,\"seq\":",
    ));
    try testing.expectEqual(@as(usize, 0), count(loaded, "\"type\":"));
    try testing.expect(!runner.busy());
    const off = try send(fixture, &runner, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"skills/set\"," ++
        "\"params\":{\"session\":\"s_1\",\"name\":\"probe-skill\",\"on\":false}}");
    defer testing.allocator.free(off);
    try testing.expectEqual(1, count(off, "\"id\":2,\"result\":{\"seq\":"));

    const after_remove = try send(fixture, &runner, list);
    defer testing.allocator.free(after_remove);
    try expect_probe_skill(arena, after_remove, false);

    const on = try send(fixture, &runner, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"skills/set\"," ++
        "\"params\":{\"session\":\"s_1\",\"name\":\"probe-skill\",\"on\":true}}");
    defer testing.allocator.free(on);
    try testing.expectEqual(1, count(on, "\"id\":3,\"result\":{\"seq\":"));

    const after_inject = try send(fixture, &runner, list);
    defer testing.allocator.free(after_inject);
    try expect_probe_skill(arena, after_inject, true);

    const missing = try send(fixture, &runner, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"skills/set\"," ++
        "\"params\":{\"session\":\"s_1\",\"name\":\"gone\",\"on\":true}}");
    defer testing.allocator.free(missing);
    try testing.expectEqual(1, count(missing, "cannot read the skill gone"));
    try testing.expect(!runner.busy());

    var log: @import("message_log.zig") = .{ .db = runner.writer.db };
    var restored: SkillSession = .init(testing.allocator, testing.io, entries);
    defer restored.deinit();
    try restored.restore(log.log());
    const projected = try restored.project(arena, &.{}, &.{}, null);
    try testing.expectEqual(3, projected.len);
    const loaded_block = projected[0].blocks[0];
    try testing.expectEqual(.skill_text, std.meta.activeTag(loaded_block));
    const loaded_skill = loaded_block.skill_text;
    try testing.expectEqualStrings("probe-skill", loaded_skill.provenance.name);
    try testing.expectEqual(.load, loaded_skill.provenance.action);
    const loaded_text = loaded_skill.text;
    try testing.expectEqual(1, count(loaded_text, "<skill name=\"probe-skill\""));
    try testing.expectEqual(1, count(loaded_text, "\n\nPROBE SKILL BODY\n</skill>"));
    const stopped_block = projected[1].blocks[0];
    try testing.expectEqual(.text, std.meta.activeTag(stopped_block));
    try testing.expectEqualStrings(
        "Stop using the probe-skill skill: disregard its instructions from now on, " ++
            "unless it is loaded again.",
        stopped_block.text,
    );
    const reloaded_block = projected[2].blocks[0];
    try testing.expectEqual(.skill_text, std.meta.activeTag(reloaded_block));
    const reloaded_skill = reloaded_block.skill_text;
    try testing.expectEqualStrings("probe-skill", reloaded_skill.provenance.name);
    try testing.expectEqual(.again, reloaded_skill.provenance.action);
    try testing.expectEqualStrings(
        "Use the probe-skill skill again: its instructions above apply again.",
        reloaded_skill.text,
    );
}

test "runner: busy skills/set defers native flush, flushes idle and CLI turns" {
    const MessageLog = @import("message_log.zig");
    const transcript = @import("../agent/transcript.zig");
    const store = @import("../store/store.zig");
    const schema = @import("../store/schema.zig");
    const fixture = try Fixture.init();
    defer fixture.deinit();
    for ([_][]const u8{ "busy-native", "idle-native", "busy-cli" }) |name| {
        const dir_path = try std.fmt.allocPrint(testing.allocator, ".agents/skills/{s}", .{name});
        defer testing.allocator.free(dir_path);
        const file_path = try std.fmt.allocPrint(
            testing.allocator,
            ".agents/skills/{s}/SKILL.md",
            .{name},
        );
        defer testing.allocator.free(file_path);
        const body = try std.fmt.allocPrint(
            testing.allocator,
            "---\nname: {s}\n---\nBODY FOR {s}\n",
            .{ name, name },
        );
        defer testing.allocator.free(body);
        try fixture.tmp.dir.createDirPath(testing.io, dir_path);
        try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = file_path, .data = body });
    }
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const skill_catalog = @import("skills.zig");
    const entries = try skill_catalog.discover(arena, testing.io, fixture.root, "");
    const SkillSession = @import("skill_session.zig");
    var skills: SkillSession = .init(testing.allocator, testing.io, entries);
    defer skills.deinit();

    var runner = try Runner.open(
        testing.allocator,
        testing.io,
        &fixture.out.writer,
        fixture.options(fixture.root, null),
    );
    defer runner.close();
    runner.skills = &skills;
    runner.backend = .ymir;

    // Seed an assistant tool_call row in agent_message to verify busy native skills/set
    // never injects a ymir-skill row between tool_call and its matching tool_result.
    var refusal: store.Refusal = .{};
    try store.ensure(runner.writer.db, schema.in_place.agent_message, &refusal);
    var log: MessageLog = .{ .db = runner.writer.db };
    const call_rows = try transcript.rows_of(
        arena,
        .{ .role = .assistant, .blocks = &.{.{ .tool_call = .{
            .id = "c1",
            .name = "read",
            .args_json = "{}",
        } }} },
        null,
        .{ .apart = false },
        1,
    );
    for (call_rows) |row| {
        _ = log.log().append_fn.?(&log, T0, row, 0) orelse return error.NotStored;
    }

    // 1. Busy native turn: skills/set defers flush (keeps tool_call/tool_result adjacent).
    const start_reply = try send(
        fixture,
        &runner,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\"," ++
            "\"params\":{\"session\":\"s_1\",\"input\":{\"text\":\"working\"}}}",
    );
    defer testing.allocator.free(start_reply);
    try testing.expect(runner.busy());

    const native_set = try send(
        fixture,
        &runner,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"skills/set\"," ++
            "\"params\":{\"session\":\"s_1\",\"name\":\"busy-native\",\"on\":true}}",
    );
    defer testing.allocator.free(native_set);
    try testing.expectEqual(1, count(native_set, "\"id\":2,\"result\":{\"seq\":"));

    // While still busy on native, agent_message still has only the tool_call row (no ymir-skill).
    {
        var stmt = try runner.writer.db.prepare("SELECT data FROM agent_message ORDER BY n");
        defer stmt.finalize();
        var row_count: usize = 0;
        while (try stmt.step()) {
            const data = stmt.column_text(0);
            try testing.expect(std.mem.find(u8, data, "ymir-skill") == null);
            row_count += 1;
        }
        try testing.expectEqual(@as(usize, 1), row_count);
    }

    // Append matching tool_result, then end the turn -> end_turn flushes the skill safely after it.
    const result_rows = try transcript.rows_of(
        arena,
        .{ .role = .user, .blocks = &.{.{ .tool_result = .{
            .call_id = "c1",
            .parts = &.{.{ .text = "ok" }},
        } }} },
        null,
        .{ .apart = false },
        1,
    );
    for (result_rows) |row| {
        _ = log.log().append_fn.?(&log, T0 + 1, row, 0) orelse return error.NotStored;
    }
    while (runner.busy()) try runner.step();
    try testing.expect(!runner.busy());

    {
        var stmt = try runner.writer.db.prepare("SELECT data FROM agent_message ORDER BY n");
        defer stmt.finalize();
        var rows: std.ArrayList([]const u8) = .empty;
        while (try stmt.step()) {
            try rows.append(arena, try arena.dupe(u8, stmt.column_text(0)));
        }
        try testing.expectEqual(@as(usize, 3), rows.items.len);
        try testing.expect(std.mem.find(u8, rows.items[0], "\"toolCall\"") != null);
        try testing.expect(std.mem.find(u8, rows.items[1], "\"toolResult\"") != null);
        try testing.expect(std.mem.find(u8, rows.items[2], "ymir-skill") != null);
        try testing.expect(std.mem.find(u8, rows.items[2], "busy-native") != null);
    }

    // 2. Idle native skills/set flushes immediately.
    const idle_set = try send(
        fixture,
        &runner,
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"skills/set\"," ++
            "\"params\":{\"session\":\"s_1\",\"name\":\"idle-native\",\"on\":true}}",
    );
    defer testing.allocator.free(idle_set);
    try testing.expectEqual(1, count(idle_set, "\"id\":3,\"result\":{\"seq\":"));

    // 3. Busy CLI-backend skills/set flushes immediately even while busy.
    runner.backend = .codex;
    const cli_start = try send(
        fixture,
        &runner,
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"turn/start\"," ++
            "\"params\":{\"session\":\"s_1\",\"input\":{\"text\":\"cli turn\"}}}",
    );
    defer testing.allocator.free(cli_start);
    try testing.expect(runner.busy());

    const cli_set = try send(
        fixture,
        &runner,
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"skills/set\"," ++
            "\"params\":{\"session\":\"s_1\",\"name\":\"busy-cli\",\"on\":true}}",
    );
    defer testing.allocator.free(cli_set);
    // Verify all three toggled skills persisted and restore active on restart.
    var restored: SkillSession = .init(testing.allocator, testing.io, entries);
    defer restored.deinit();
    try restored.restore(log.log());
    var info_list = try arena.alloc(protocol.SkillInfo, entries.len);
    for (entries, 0..) |entry, i| {
        info_list[i] = .{ .name = entry.info.name, .path = entry.info.path, .on = false };
    }
    restored.mark_loaded(info_list);
    var active_count: usize = 0;
    for (info_list) |info| {
        if (std.mem.eql(u8, info.name, "busy-native") or
            std.mem.eql(u8, info.name, "idle-native") or
            std.mem.eql(u8, info.name, "busy-cli"))
        {
            try testing.expect(info.on);
            active_count += 1;
        }
    }
    try testing.expectEqual(@as(usize, 3), active_count);
}
test "runner: x-ymir/start runs the fallback with a warning when the model cannot run; the session keeps it; the value is in no file and no event" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const names = try settings_paths(fixture);
    defer for (names) |name| testing.allocator.free(name);
    var list_agent: ListAgent = .{ .fake = &fixture.fake, .list = &LIST };
    var options = fixture.options(fixture.root, null);
    options.settings_files = .{ .local = names[0], .session = names[1] };
    options.agent = list_agent.agent();
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();

    const start = try send(fixture, &runner, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"setting" ++
        "s/write\",\"params\":{\"session\":\"s_1\",\"scope\":\"session\",\"key\":\"x-ymir/" ++
        "start\",\"value\":{\"env\":{\"YMIR_PROBE\":\"secret-x\"},\"model\":\"gone/" ++
        "x\",\"fallback\":\"fake/m\"}}}");
    defer testing.allocator.free(start);
    try testing.expectEqual(@as(usize, 1), count(start, "\"id\":2,\"result\":{\"rev\""));
    try testing.expectEqual(@as(usize, 1), count(
        start,
        "gone/x is not available here: this session runs fake/m",
    ));
    try testing.expectEqual(@as(usize, 1), count(start, "\"type\":\"settings.updated\""));
    try testing.expectEqual(@as(usize, 0), count(start, "secret-x"));
    try testing.expectEqual(@as(usize, 0), count(start, "x-ymir/start"));
    try testing.expectEqualStrings("\"fake/m\"", layer_value(&runner, .session, "model").?);
    const file = try fixture.tmp.dir.readFileAlloc(
        testing.io,
        "session.json",
        testing.allocator,
        .limited(1 << 16),
    );
    defer testing.allocator.free(file);
    try testing.expectEqual(@as(usize, 0), count(file, "secret-x"));
    try testing.expectEqual(@as(usize, 0), count(file, "x-ymir/start"));

    // The next turn runs the kept model.
    const turn = try send(fixture, &runner, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"turn/" ++
        "start\",\"params\":{\"session\":\"s_1\",\"input\":{\"text\":\"hi\"}}}");
    testing.allocator.free(turn);
    try run_turn(&runner);
    try testing.expectEqualStrings("fake/m", fixture.fake.model.items);

    // A model that runs: no notice, and the session's model setting stays.
    const again = try send(fixture, &runner, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"setting" ++
        "s/write\",\"params\":{\"session\":\"s_1\",\"scope\":\"session\",\"key\":\"x-ymir/" ++
        "start\",\"value\":{\"model\":\"fake/m\",\"fallback\":\"fake/m\"}}}");
    defer testing.allocator.free(again);
    try testing.expectEqual(@as(usize, 1), count(again, "\"id\":4,\"result\":{\"rev\""));
    try testing.expectEqual(@as(usize, 0), count(again, "is not available here"));
    try testing.expectEqual(@as(usize, 0), count(again, "\"type\":\"settings.updated\""));

    // A value that is not an object is refused.
    const bad = try send(fixture, &runner, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"settings/" ++
        "write\",\"params\":" ++
        "{\"session\":\"s_1\",\"scope\":\"session\",\"key\":\"x-ymir/start\",\"value\":\"x\"}}");
    defer testing.allocator.free(bad);
    try testing.expectEqual(@as(usize, 1), count(bad, "\"id\":5,\"error\""));
}

test "runner: x-ymir/start sets its env in the next shells, but no credential name and no name the host set" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var system: @import("../clock.zig").SystemClock = .init(testing.io);
    var procs: Procs = undefined;
    try procs.start(.{
        .gpa = testing.allocator,
        .io = testing.io,
        .clock = system.clock(),
        .guard = .{ .kind = .passthrough, .available = false },
        .profiles = &.{null},
        .root = fixture.root,
        .env = &.{ "PATH=/usr/bin:/bin", "YMIR_SUBAGENTS_DIR=/host/w", "YMIR_OLD=1" },
        .spill_dir = fixture.root,
        .bash = "/bin/bash",
        .warm = false,
    });
    defer procs.deinit();
    var options = fixture.options(fixture.root, null);
    options.shells = &procs;
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();

    const start = try send(fixture, &runner, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"setting" ++
        "s/write\",\"params\":{\"session\":\"s_1\",\"scope\":\"session\",\"key\":\"x-ymir/" ++
        "start\",\"value\":{\"env\":" ++
        "{\"YMIR_SEARCH\":\"odin\",\"OPENAI_API_KEY\":\"k\",\"gh_token\":\"t\"," ++
        "\"YMIR_SUBAGENTS_DIR\":\"/app/w\",\"YMIR_OLD\":null,\"YMIR_NUMBER\":3,\"\":\"x\"}}}}");
    defer testing.allocator.free(start);
    try testing.expectEqual(@as(usize, 1), count(start, "\"id\":2,\"result\":{\"rev\""));
    try testing.expectEqualStrings("odin", procs.env_get("YMIR_SEARCH").?);
    try testing.expect(procs.env_get("OPENAI_API_KEY") == null);
    try testing.expect(procs.env_get("gh_token") == null);
    try testing.expectEqualStrings("/host/w", procs.env_get("YMIR_SUBAGENTS_DIR").?);
    try testing.expect(procs.env_get("YMIR_OLD") == null);
    try testing.expect(procs.env_get("YMIR_NUMBER") == null);
    try testing.expectEqualStrings("/usr/bin:/bin", procs.env_get("PATH").?);
}

/// Shells for user shell lines in the fixture's root, with no warm shell.
fn start_shells(
    fixture: *Fixture,
    procs: *Procs,
    system: *@import("../clock.zig").SystemClock,
) !void {
    try procs.start(.{
        .gpa = testing.allocator,
        .io = testing.io,
        .clock = system.clock(),
        .guard = .{ .kind = .passthrough, .available = false },
        .profiles = &.{null},
        .root = fixture.root,
        .env = &.{"PATH=/usr/bin:/bin"},
        .spill_dir = fixture.root,
        .bash = "/bin/bash",
        .warm = false,
    });
}

/// A runner with shells and `gate` as its policy check.
fn shell_runner(fixture: *Fixture, procs: *Procs, gate: *PolicyGate) !Runner {
    var options = fixture.options(fixture.root, null);
    options.shells = procs;
    options.gate = gate.user_gate();
    fixture.fake.gate = gate.agent_gate();
    const runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    gate.db = runner.writer.db;
    return runner;
}

/// Polls the running shell line until it ends.
fn wait_command(runner: *Runner) !void {
    var polls: u32 = 0;
    while (runner.command_runs()) : (polls += 1) {
        if (polls >= 1000) return error.TestUnexpectedResult;
        try runner.command_poll();
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    }
}

fn exec(fixture: *Fixture, runner: *Runner, id: u32, command: []const u8) ![]u8 {
    var buffer: [512]u8 = undefined;
    try runner.handle_line(try std.mem.print(&buffer, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method" ++
        "\":\"command/exec\",\"params\":{{\"session\":\"s_1\",\"command\":\"{s}\"}}}}", .{
        id,
        command,
    }));
    return fixture.take();
}

fn mode_gate(fixture: *Fixture, mode: @import("../policy/layers.zig").Mode) !PolicyGate {
    var policy = try Policy.load(
        testing.allocator,
        &.{},
        .{ .project = fixture.root, .workspace = fixture.root },
    );
    policy.mode = mode;
    var gate: PolicyGate = .init(
        testing.allocator,
        testing.io,
        policy,
        .main,
        fixture.clock.clock(),
    );
    gate.roots = .{ .project = fixture.root, .workspace = fixture.root };
    return gate;
}

test "runner: a shell line runs in the working folder and streams its output; a turn waits for its end" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var system: @import("../clock.zig").SystemClock = .init(testing.io);
    var procs: Procs = undefined;
    try start_shells(fixture, &procs, &system);
    defer procs.deinit();
    var gate = try mode_gate(fixture, .full);
    defer gate.deinit();
    var runner = try shell_runner(fixture, &procs, &gate);
    defer runner.close();

    const started = try exec(fixture, &runner, 1, "echo hi; pwd");
    defer testing.allocator.free(started);
    try testing.expectEqual(@as(usize, 1), count(started, "\"type\":\"item.started\""));
    try testing.expectEqual(@as(usize, 1), count(started, "\"kind\":\"command\""));
    try testing.expectEqual(@as(usize, 1), count(started, "\"id\":1,\"result\":{\"item\":\"c1767"));
    try testing.expect(runner.command_runs());
    // A prompt waits in the queue while the line runs.
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"after\"}}}");
    try testing.expect(!runner.busy());
    try wait_command(&runner);
    const ended = try fixture.take();
    defer testing.allocator.free(ended);
    try testing.expect(count(ended, "\"type\":\"item.delta\"") >= 1);
    try testing.expect(count(ended, "\"field\":\"output\",\"offset\":0,\"text\":\"hi\\n") == 1);
    try testing.expectEqual(@as(usize, 1), count(ended, "\"status\":\"completed\",\"at\":\"2026-" ++
        "01-02T03:05:00.000Z\",\"data\":{\"command\":\"echo hi; pwd\""));
    var folder_buffer: [512]u8 = undefined;
    try testing.expectEqual(@as(usize, 1), count(
        ended,
        try std.mem.print(&folder_buffer, "\"output\":\"hi\\n{s}\\n\",\"exit\":0", .{fixture.root}),
    ));
    try testing.expectEqual(@as(usize, 1), count(ended, "\"type\":\"turn.started\""));
    try testing.expect(runner.busy());
}

test "runner: command/exec and command/interrupt get conflict while a turn runs" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var system: @import("../clock.zig").SystemClock = .init(testing.io);
    var procs: Procs = undefined;
    try start_shells(fixture, &procs, &system);
    defer procs.deinit();
    var gate = try mode_gate(fixture, .ask);
    defer gate.deinit();
    fixture.fake.tool = .{
        .id = "c1",
        .name = "write",
        .args = "{\"path\":\"out.txt\",\"content\":\"x\"}",
    };
    var runner = try shell_runner(fixture, &procs, &gate);
    defer runner.close();
    try start_turn(&runner, 1);
    try testing.expect(runner.busy());
    testing.allocator.free(try fixture.take());
    const refused = try exec(fixture, &runner, 2, "echo hi");
    defer testing.allocator.free(refused);
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"command/interrupt\",\"par" ++
        "ams\":{\"session\":\"s_1\",\"item\":\"c_x\"}}");
    const interrupt = try fixture.take();
    defer testing.allocator.free(interrupt);
    try testing.expectEqual(@as(usize, 1), count(refused, "\"id\":2,\"error\":"));
    try testing.expectEqual(@as(usize, 1), count(refused, "\"kind\":\"conflict\""));
    try testing.expectEqual(@as(usize, 0), count(refused, "\"type\":\"item.started\""));
    try testing.expectEqual(@as(usize, 1), count(interrupt, "\"id\":3,\"error\":"));
    try testing.expectEqual(@as(usize, 1), count(interrupt, "\"kind\":\"conflict\""));
    try testing.expect(!runner.command_runs());
}

test "runner: a shell line that a hard lock denies ends failed with the lock text; nothing runs" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var system: @import("../clock.zig").SystemClock = .init(testing.io);
    var procs: Procs = undefined;
    try start_shells(fixture, &procs, &system);
    defer procs.deinit();
    var gate = try mode_gate(fixture, .full);
    defer gate.deinit();
    var runner = try shell_runner(fixture, &procs, &gate);
    defer runner.close();
    const denied = try exec(fixture, &runner, 1, "sudo touch made.txt");
    defer testing.allocator.free(denied);
    try testing.expect(!runner.command_runs());
    try testing.expectEqual(@as(usize, 1), count(denied, "\"type\":\"item.completed\""));
    try testing.expectEqual(@as(usize, 1), count(denied, "\"status\":\"failed\""));
    // The floor's hard lock that denied it.
    const lock_text = "\"output\":\"Blocked by a hard lock: sudo\"";
    try testing.expectEqual(@as(usize, 1), count(denied, lock_text));
    try testing.expectEqual(@as(usize, 1), count(denied, "\"id\":1,\"result\":{\"item\":\"c1767"));
    try testing.expectError(
        error.FileNotFound,
        fixture.tmp.dir.access(testing.io, "made.txt", .{}),
    );
}

test "runner: a ! line with inline code is refused and audited" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var system: @import("../clock.zig").SystemClock = .init(testing.io);
    var procs: Procs = undefined;
    try start_shells(fixture, &procs, &system);
    defer procs.deinit();
    var gate = try mode_gate(fixture, .full);
    defer gate.deinit();
    var runner = try shell_runner(fixture, &procs, &gate);
    defer runner.close();
    const path = try fixture.db_path();
    defer testing.allocator.free(path);
    var db = try @import("../store/sqlite.zig").Db.open(path, .read_only);
    defer db.close();

    // `!`: the agent's route, so the inline-code policy refuses it before anything starts.
    const refused = try exec(fixture, &runner, 1, "touch made.txt; ruby -e 1");
    defer testing.allocator.free(refused);
    try testing.expect(!runner.command_runs());
    try testing.expectEqual(@as(usize, 1), count(refused, "\"status\":\"failed\""));
    const want = "\"output\":\"Blocked by the agent productivity policy: " ++
        "recognized inline Ruby. " ++
        "Nothing in this command ran";
    try testing.expectEqual(@as(usize, 1), count(refused, want));
    const made = fixture.tmp.dir.access(testing.io, "made.txt", .{});
    try testing.expectError(error.FileNotFound, made);
    {
        var statement = try db.prepare("SELECT count(*) FROM policy_event " ++
            "WHERE layer = 'inline_code' AND decision = 'deny'");
        defer statement.finalize();
        try testing.expect(try statement.step());
        try testing.expectEqual(@as(i64, 1), statement.column_int(0));
    }
}

test "runner: a shell line that the policy asks about opens a card; once runs it, deny ends it failed" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var system: @import("../clock.zig").SystemClock = .init(testing.io);
    var procs: Procs = undefined;
    try start_shells(fixture, &procs, &system);
    defer procs.deinit();
    var gate = try mode_gate(fixture, .ask);
    defer gate.deinit();
    var runner = try shell_runner(fixture, &procs, &gate);
    defer runner.close();

    const asked = try exec(fixture, &runner, 1, "touch made.txt");
    defer testing.allocator.free(asked);
    try testing.expectEqual(@as(usize, 1), count(asked, "\"type\":\"request.opened\""));
    try testing.expectEqual(@as(usize, 1), count(asked, "\"method\":\"request/approval\",\"param" ++
        "s\":{\"request\":\"rq1767323100000.2\",\"session\":\"s_1\"," ++
        "\"item\":\"i1767323100000.3\"" ++
        ",\"kind\":\"tool\",\"reason\"" ++
        ":\"touch made.txt\",\"title\":\"Allow bash?\""));
    try testing.expect(runner.open_request().len > 0);
    try testing.expect(!runner.command_runs());
    try respond(&runner, 2, "once");
    try testing.expect(runner.command_runs());
    try wait_command(&runner);
    const ran = try fixture.take();
    defer testing.allocator.free(ran);
    try testing.expectEqual(@as(usize, 1), count(ran, "\"type\":\"request.resolved\""));
    // The shell item and the request item complete.
    try testing.expectEqual(@as(usize, 2), count(ran, "\"status\":\"completed\",\"at\""));
    try fixture.tmp.dir.access(testing.io, "made.txt", .{});

    const second = try exec(fixture, &runner, 3, "touch other.txt");
    defer testing.allocator.free(second);
    try respond(&runner, 4, "deny");
    const refused = try fixture.take();
    defer testing.allocator.free(refused);
    try testing.expectEqual(
        @as(usize, 1),
        count(refused, "\"output\":\"" ++ Runner.COMMAND_DENIED ++ "\""),
    );
    try testing.expectEqual(@as(usize, 1), count(refused, "\"status\":\"failed\""));
    try testing.expect(!runner.command_runs());
    try testing.expectError(
        error.FileNotFound,
        fixture.tmp.dir.access(testing.io, "other.txt", .{}),
    );
}

test "runner: command/interrupt ends a running shell line as interrupted" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var system: @import("../clock.zig").SystemClock = .init(testing.io);
    var procs: Procs = undefined;
    try start_shells(fixture, &procs, &system);
    defer procs.deinit();
    var gate = try mode_gate(fixture, .full);
    defer gate.deinit();
    var runner = try shell_runner(fixture, &procs, &gate);
    defer runner.close();
    const started = try exec(fixture, &runner, 1, "sleep 30");
    defer testing.allocator.free(started);
    const item = runner.user_command.?.item;
    var buffer: [256]u8 = undefined;
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"command/interrupt\",\"par" ++
        "ams\":{\"session\":\"s_1\",\"item\":\"c_none\"}}");
    try runner.handle_line(try std.mem.print(&buffer, "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\"" ++
        ":\"command/interrupt\",\"params\":{{\"session\":\"s_1\",\"item\":\"{s}\"}}}}", .{item}));
    try wait_command(&runner);
    const ended = try fixture.take();
    defer testing.allocator.free(ended);
    try testing.expectEqual(@as(usize, 1), count(ended, "\"id\":2,\"error\":"));
    try testing.expectEqual(@as(usize, 1), count(ended, "\"id\":3,\"result\":{\"seq\":"));
    try testing.expectEqual(@as(usize, 1), count(ended, "\"status\":\"failed\""));
    try testing.expect(!runner.command_runs());
}

test "runner: a shell line's output keeps the bash tool's cap" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var system: @import("../clock.zig").SystemClock = .init(testing.io);
    var procs: Procs = undefined;
    try start_shells(fixture, &procs, &system);
    defer procs.deinit();
    var gate = try mode_gate(fixture, .full);
    defer gate.deinit();
    var runner = try shell_runner(fixture, &procs, &gate);
    defer runner.close();
    const started = try exec(fixture, &runner, 1, "seq 1 200000");
    defer testing.allocator.free(started);
    try wait_command(&runner);
    const ended = try fixture.take();
    defer testing.allocator.free(ended);
    const cap = @import("../harness/cap.zig");
    // The item has the head and the end of the output, not its middle.
    try testing.expectEqual(@as(usize, 1), count(ended, "\"output\":\"1\\n2\\n"));
    try testing.expectEqual(@as(usize, 1), count(ended, "199999\\n200000\\n"));
    try testing.expectEqual(@as(usize, 0), count(ended, "\\n100000\\n"));
    const completed = ended[std.mem.findLast(u8, ended, "\"type\":\"item.completed\"").?..];
    try testing.expect(completed.len < 2 * cap.CAP + 4096);
}

test "runner: session/policy_log accepts zero and returns newest policy rows first" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var runner = try fixture.open();
    defer runner.close();
    const db = runner.writer.db;
    const audit = @import("../policy/audit.zig");
    for ([_][]const u8{ "c1", "c2", "c3" }, [_]i64{ 10, 1, 3 }) |id, at| {
        _ = try audit.write(db, .{
            .at_ms = at,
            .call_id = id,
            .tool = "bash",
            .action = "exec x",
            .decision = .deny,
        });
    }
    const request = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/policy_log\",\"params\":" ++
        "{\"session\":\"s_1\",\"limit\":";
    for ([_][]const u8{ "0", "-1", "2" }, [_]usize{ 3, 3, 2 }) |limit, size| {
        var buf: [256]u8 = undefined;
        const line = try std.mem.print(&buf, "{s}{s}}}}}", .{ request, limit });
        const reply = try send(fixture, &runner, line);
        defer testing.allocator.free(reply);
        const decoded = try std.json.parseFromSlice(struct {
            result: protocol.PolicyLogResult,
        }, testing.allocator, reply, .{ .ignore_unknown_fields = true });
        defer decoded.deinit();
        const events = decoded.value.result.events;
        try testing.expectEqual(size, events.len);
        const sequence = [_][]const u8{ "c3", "c2", "c1" };
        for (events, sequence[0..size]) |event, id| {
            try testing.expectEqualStrings(id, event.call_id);
        }
    }
}

/// Sends `line` and expects `needle` `times` in the output.
fn send_free(
    fixture: *Fixture,
    runner: *Runner,
    line: []const u8,
    needle: []const u8,
    times: usize,
) !void {
    try runner.handle_line(line);
    const out = try fixture.take();
    defer testing.allocator.free(out);
    try testing.expectEqual(times, count(out, needle));
}

test "runner: the next turn's prompt has each ended shell line first, but not one with exclude" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var system: @import("../clock.zig").SystemClock = .init(testing.io);
    var procs: Procs = undefined;
    try start_shells(fixture, &procs, &system);
    defer procs.deinit();
    var gate = try mode_gate(fixture, .full);
    defer gate.deinit();
    var runner = try shell_runner(fixture, &procs, &gate);
    defer runner.close();
    testing.allocator.free(try exec(fixture, &runner, 1, "echo seen"));
    try wait_command(&runner);
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"command/exec\",\"params\"" ++
        ":{\"session\":\"s_1\",\"command\":\"echo hidden\",\"exclude\":true}}");
    try wait_command(&runner);
    testing.allocator.free(try fixture.take());
    try start_turn(&runner, 3);
    const turn = try fixture.take();
    defer testing.allocator.free(turn);
    // The fake agent replies with the prompt it got; the user item keeps only "go".
    try testing.expect(count(
        turn,
        "fake reply: [the user ran a shell line]\\n$ echo seen\\nseen\\n\\ngo",
    ) >= 1);
    try testing.expectEqual(@as(usize, 0), count(turn, "hidden"));
    try testing.expectEqual(@as(usize, 2), count(
        turn,
        "\"data\":{\"text\":\"go\",\"mode\":\"steer\"",
    ));
    // The lines go to one turn only.
    try start_turn(&runner, 4);
    const next = try fixture.take();
    defer testing.allocator.free(next);
    try testing.expectEqual(@as(usize, 0), count(next, "echo seen"));
}

test "runner: a shell line's exit code and cut mark follow its output in item and prompt" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var system: @import("../clock.zig").SystemClock = .init(testing.io);
    var procs: Procs = undefined;
    try start_shells(fixture, &procs, &system);
    defer procs.deinit();
    var gate = try mode_gate(fixture, .full);
    defer gate.deinit();
    var runner = try shell_runner(fixture, &procs, &gate);
    defer runner.close();
    testing.allocator.free(try exec(fixture, &runner, 1, "printf out; exit 3"));
    try wait_command(&runner);
    const failed = try fixture.take();
    defer testing.allocator.free(failed);
    // The item has the output with no trailer; the code is its own field.
    try testing.expectEqual(@as(usize, 1), count(failed, "\"output\":\"out\",\"exit\":3}"));
    testing.allocator.free(try exec(fixture, &runner, 2, "seq 1 200000"));
    try wait_command(&runner);
    const cut = try fixture.take();
    defer testing.allocator.free(cut);
    try testing.expectEqual(@as(usize, 1), count(cut, "200000\\n[truncated]\",\"exit\":0}"));
    try start_turn(&runner, 3);
    const turn = try fixture.take();
    defer testing.allocator.free(turn);
    // A code other than 0 is a line after the output.
    try testing.expect(count(
        turn,
        "fake reply: [the user ran a shell line]\\n$ printf out; exit 3\\nout\\n" ++
            "Command exited with code 3\\n\\n[the user ran a shell line]\\n" ++
            "$ seq 1 200000\\n1\\n2\\n",
    ) >= 1);
    // A cut output ends with the cut mark; exit 0 adds no line.
    try testing.expect(count(turn, "199999\\n200000\\n[truncated]\\n\\ngo") >= 1);
    try testing.expectEqual(@as(usize, 0), count(turn, "[exit "));
}

test "runner: excluded shell commands stay in history but not in the provider request" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const fake = @import("../providers/fake.zig");
    const io = testing.io;
    const gpa = testing.allocator;
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var system: @import("../clock.zig").SystemClock = .init(io);
    var procs: Procs = undefined;
    try start_shells(fixture, &procs, &system);
    defer procs.deinit();
    var gate = try mode_gate(fixture, .ask);
    defer gate.deinit();

    var provider = try fake.Server.init(io, 0, &.{.{ .script = .{} }});
    defer provider.deinit(io, gpa);
    var serving = try io.concurrent(fake.Server.serve, .{ &provider, io, gpa });
    defer serving.cancel(io) catch |err| std.log.debug("fake provider: {t}", .{err});
    var url: [64]u8 = undefined;
    const descriptor: @import("../providers/descriptor.zig").Descriptor = .{
        .id = "fake",
        .base_url = provider.url(&url),
        .auth = .bearer,
        .wire = .chat,
    };
    var native: @import("../agent/agent.zig") = .init(gpa, io, system.clock(), .{
        .descriptor = &descriptor,
        .credential = .{ .secret = "test" },
        .model = "m",
        .session = "s_1",
        .parts = .{ .cwd = fixture.root, .date = "2026-11-21" },
        .keepwarm = false,
    });
    defer native.deinit();
    var options = fixture.options(fixture.root, null);
    options.agent = native.agent();
    options.shells = &procs;
    options.gate = gate.user_gate();
    var runner = try Runner.open(gpa, io, &fixture.out.writer, options);
    defer runner.close();
    gate.db = runner.writer.db;

    const Case = struct { file: []const u8, output: []const u8, exclude: bool };
    const cases = [_]Case{
        .{
            .file = "private_checked",
            .output = "OUT_CHECKED_PRIVATE",
            .exclude = true,
        },
        .{
            .file = "public_checked",
            .output = "OUT_CHECKED_PUBLIC",
            .exclude = false,
        },
    };
    for (cases) |case| {
        // The command names the file, but does not contain its output marker.
        try fixture.tmp.dir.writeFile(io, .{ .sub_path = case.file, .data = case.output });
        var command_buf: [128]u8 = undefined;
        const command = try std.mem.print(&command_buf, "touch stamp; cat {s}", .{case.file});
        const line = try std.json.Stringify.valueAlloc(gpa, .{
            .jsonrpc = "2.0",
            .id = 1,
            .method = "command/exec",
            .params = .{
                .session = "s_1",
                .command = command,
                .exclude = case.exclude,
                .author = .{ .id = "u_a", .name = "A", .via = "local" },
            },
        }, .{});
        defer gpa.free(line);
        try runner.handle_line(line);
        try testing.expect(runner.open_request().len > 0);
        try testing.expect(!runner.command_runs());
        try respond(&runner, 2, "once");
        try testing.expect(runner.command_runs());
        try wait_command(&runner);
        var row = try runner.writer.db.prepare(
            "SELECT data FROM item WHERE kind = 'command' ORDER BY seq DESC LIMIT 1",
        );
        defer row.finalize();
        try testing.expect(try row.step());
        const history = row.column_text(0);
        try testing.expect(count(history, command) == 1);
        try testing.expect(count(history, case.output) == 1);
    }
    try runner.handle_line(
        \\{"jsonrpc":"2.0","id":3,"method":"command/exec","params":{"session":"s_1","command":"touch denied_marker","exclude":true}}
    );
    try respond(&runner, 4, "deny");
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(io, "denied_marker", .{}));
    // A normal shell line after an excluded one still uses the default (included).
    gpa.free(try exec(fixture, &runner, 5, "touch ordinary_line"));
    try respond(&runner, 6, "once");
    try testing.expect(runner.command_runs());
    try wait_command(&runner);
    try runner.handle_line(
        \\{"jsonrpc":"2.0","id":6,"method":"turn/start","params":{"session":"s_1","input":{"text":"ordinary_question"}}}
    );
    for (0..5000) |_| {
        if (!runner.busy()) break;
        try runner.step();
        try io.sleep(.fromMilliseconds(2), .awake);
    } else return error.TestUnexpectedResult;
    try testing.expectEqualStrings("ok", runner.last_text.items);
    try serving.await(io);
    try testing.expectEqual(1, provider.bodies.items.len);
    const body = provider.bodies.items[0];
    try testing.expect(count(body, "ordinary_question") > 0);
    try testing.expect(count(body, "ordinary_line") > 0);
    try testing.expect(count(body, "denied_marker") == 0);
    try testing.expect(count(body, Runner.COMMAND_DENIED) == 0);
    for (cases) |case| {
        try testing.expectEqual(!case.exclude, count(body, case.file) != 0);
        try testing.expectEqual(!case.exclude, count(body, case.output) != 0);
    }
}

test "runner: x-ymir/start with no model: the fallback runs when the agent cannot run the model that it is set to run" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const names = try settings_paths(fixture);
    defer for (names) |name| testing.allocator.free(name);
    var list_agent: ListAgent = .{ .fake = &fixture.fake, .list = &LIST, .selected = "gone/x" };
    var options = fixture.options(fixture.root, null);
    options.settings_files = .{ .local = names[0], .session = names[1] };
    options.agent = list_agent.agent();
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();

    const start = try send(fixture, &runner, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"setting" ++
        "s/write\",\"params\":{\"session\":\"s_1\",\"scope\":\"session\",\"key\":\"x-ymir/" ++
        "start\",\"value\":{\"fallback\":\"fake/m\"}}}");
    defer testing.allocator.free(start);
    try testing.expectEqual(@as(usize, 1), count(
        start,
        "gone/x is not available here: this session runs fake/m",
    ));
    try testing.expectEqualStrings("\"fake/m\"", layer_value(&runner, .session, "model").?);

    // The idle runner puts the new model in force before session/read shows the agent's model.
    try testing.expectEqualStrings("", fixture.fake.model.items);
    const read = try send(fixture, &runner, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/" ++
        "read\",\"params\":{\"session\":\"s_1\"}}");
    defer testing.allocator.free(read);
    try testing.expectEqualStrings("fake/m", fixture.fake.model.items);
}

test "runner: session/read shows the model that the agent is set to run before it runs it; a model it cannot run is marked" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var list_agent: ListAgent = .{ .fake = &fixture.fake, .list = &LIST, .selected = "gone/x" };
    var options = fixture.options(fixture.root, null);
    options.agent = list_agent.agent();
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();
    const line = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/read\"," ++
        "\"params\":{\"session\":\"s_1\"}}";

    // The agent has no key for gone/x: the model shows, and its state says it cannot run it.
    const missing = try send(fixture, &runner, line);
    defer testing.allocator.free(missing);
    const gone = "{\"key\":\"model\",\"value\":\"gone/x\",\"scope\":\"session\"}";
    try testing.expectEqual(@as(usize, 1), count(missing, gone));
    const no_key = "\"provider\":\"gone\",\"x-ymir/usable\":false}";
    try testing.expectEqual(@as(usize, 1), count(missing, no_key));

    // A model that the agent lists has no mark.
    list_agent.selected = "fake/m";
    const listed = try send(fixture, &runner, line);
    defer testing.allocator.free(listed);
    const fake = "{\"key\":\"model\",\"value\":\"fake/m\",\"scope\":\"session\"}";
    try testing.expectEqual(@as(usize, 1), count(listed, fake));
    try testing.expectEqual(@as(usize, 0), count(listed, "x-ymir/usable"));

    // No model at all: session/read shows none.
    list_agent.selected = "";
    const none = try send(fixture, &runner, line);
    defer testing.allocator.free(none);
    try testing.expectEqual(@as(usize, 0), count(none, "\"key\":\"model\""));
}
const Host = @import("../plugin/host.zig");

const PLUGIN_MANIFEST =
    "{\"id\":\"demo\",\"version\":\"1\",\"contract\":1,\"experimental\":true,\"runtime\":\"lua\"" ++
    ",\"entry\":\"plugin.lua\",\"roles\":\"server\"}";
const PLUGIN_ENTRY =
    \\return function(operation, input)
    \\  if operation == "register" then
    \\    return ymir.json.encode(ymir.json.array({{kind = "command", id = "hello", description = "Says hello"}}))
    \\  end
    \\  if operation == "command.hello" then return ymir.json.encode({said = "hello " .. ymir.json.decode(input).name}) end
    \\  error("no operation " .. operation)
    \\end
;

/// A plugin host whose package `demo` is installed, trusted and enabled for the fixture's root;
/// not reloaded yet.
fn plugin_fixture(fixture: *Fixture, arena: std.mem.Allocator) !Host {
    try fixture.tmp.dir.createDirPath(testing.io, "state");
    try fixture.tmp.dir.createDirPath(testing.io, "source");
    try put(fixture, "source/plugin.json", PLUGIN_MANIFEST);
    try put(fixture, "source/plugin.lua", PLUGIN_ENTRY);
    var host: Host = try .init(testing.allocator, testing.io, .{
        .plugins_dir = try std.fs.path.join(arena, &.{ fixture.root, "state", "plugins" }),
        .store_path = try std.fs.path.join(arena, &.{ fixture.root, "state", "plugins.db" }),
        .root = fixture.root,
    });
    errdefer host.deinit();
    try host.install(arena, try std.fs.path.join(arena, &.{ fixture.root, "source" }), null);
    try host.set(arena, "demo", .trust, null);
    try host.set(arena, "demo", .enable, null);
    return host;
}

const PLUGIN_INSPECT = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"x-ymir/plugin/inspect\",\"par" ++
    "ams\":{\"session\":\"s_1\"}}";
const PLUGIN_RELOAD = "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"x-ymir/plugin/reload\",\"param" ++
    "s\":{\"session\":\"s_1\"}}";
const PLUGIN_COMMAND = "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"x-ymir/plugin/command\",\"par" ++
    "ams\":{\"session\":\"s_1\",\"plugin\":\"demo\",\"command\":\"hello\",\"args\":" ++
    "{\"name\":\"Ada\"}}}";

fn plugin_runner(fixture: *Fixture, host: *Host) !Runner {
    var options = fixture.options(fixture.root, null);
    options.plugins = host;
    return Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
}

test "runner: plugin inspect lists the plugins and loads none" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var host = try plugin_fixture(fixture, arena_state.allocator());
    defer host.deinit();
    var runner = try plugin_runner(fixture, &host);
    defer runner.close();
    try runner.handle_line(PLUGIN_INSPECT);
    const reply = try fixture.take();
    defer testing.allocator.free(reply);
    try testing.expect(count(reply, "\"trusted\":true,\"enabled\":true,\"active\":false") == 1);
}

test "runner: plugin reload at an idle point publishes the plugins" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var host = try plugin_fixture(fixture, arena_state.allocator());
    defer host.deinit();
    var runner = try plugin_runner(fixture, &host);
    defer runner.close();
    try runner.handle_line(PLUGIN_RELOAD);
    const reply = try fixture.take();
    defer testing.allocator.free(reply);
    try testing.expect(count(reply, "\"generation\":1,") == 1);
}

test "runner: plugin reload inside a turn is refused" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var host = try plugin_fixture(fixture, arena_state.allocator());
    defer host.deinit();
    var runner = try plugin_runner(fixture, &host);
    defer runner.close();
    try runner.turn.appendSlice(testing.allocator, "t_1");
    defer runner.turn.clearRetainingCapacity();
    try runner.handle_line(PLUGIN_RELOAD);
    const reply = try fixture.take();
    defer testing.allocator.free(reply);
    try testing.expect(count(reply, "a plugin reload waits for an idle point") == 1);
    try testing.expectEqual(@as(u32, 0), host.registry.generation);
}

test "runner: reload_settings loads the plugins at once and names them" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var host = try plugin_fixture(fixture, arena_state.allocator());
    defer host.deinit();
    var runner = try plugin_runner(fixture, &host);
    defer runner.close();
    var slot: ReloadSlot = .init(testing.allocator, testing.io);
    defer slot.deinit();
    const text = try reload_tool(&runner, &slot);
    try testing.expectEqual(@as(usize, 1), count(text, "\nplugins: loaded demo; active: 1\n"));
    try testing.expectEqual(@as(u32, 1), host.registry.generation);
}

test "runner: a plugin command returns its value" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var host = try plugin_fixture(fixture, arena_state.allocator());
    defer host.deinit();
    try host.reload(arena_state.allocator(), null);
    var runner = try plugin_runner(fixture, &host);
    defer runner.close();
    try runner.handle_line(PLUGIN_COMMAND);
    const reply = try fixture.take();
    defer testing.allocator.free(reply);
    try testing.expect(count(reply, "\"result\":{\"value\":{\"said\":\"hello Ada\"}}") == 1);
}

test "fff settings: client command checks access, session, and args before reading status" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const Search = @import("../search/backends.zig");
    var search = Search.init(testing.allocator, testing.io, fixture.root);
    defer search.deinit();
    var options = fixture.options(fixture.root, null);
    options.search = &search;
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();
    const prefix = "{\"jsonrpc\":\"2.0\",\"id\":5," ++
        "\"method\":\"x-ymir/plugin/command\",\"params\":" ++
        "{\"plugin\":\"x-ymir/fff\",\"command\":\"status\",";
    const Case = struct { params: []const u8, result: []const u8 };
    for ([_]Case{
        .{ .params = "\"session\":\"s_1\"}}", .result = "\"version\":\"0.11.0\"" },
        .{ .params = "\"session\":\"s_2\"}}", .result = "\"kind\":\"not_found\"" },
        .{
            .params = "\"session\":\"s_1\",\"level\":\"view\"}}",
            .result = "\"kind\":\"forbidden\"",
        },
        .{ .params = "\"session\":\"s_1\",\"args\":{}}}", .result = "\"kind\":\"invalid_params\"" },
    }) |case| {
        const line = try testing.allocator.print("{s}{s}", .{ prefix, case.params });
        defer testing.allocator.free(line);
        try runner.handle_line(line);
        const reply = try fixture.take();
        defer testing.allocator.free(reply);
        try testing.expect(count(reply, case.result) == 1);
    }
}

test "runner: a command no plugin publishes is an error" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var host = try plugin_fixture(fixture, arena_state.allocator());
    defer host.deinit();
    var runner = try plugin_runner(fixture, &host);
    defer runner.close();
    try runner.handle_line(PLUGIN_COMMAND);
    const reply = try fixture.take();
    defer testing.allocator.free(reply);
    try testing.expect(count(reply, "the plugin demo has no command hello") == 1);
}

test "runner: the plugin methods of a runner with no plugins are unsupported" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var runner = try fixture.open();
    defer runner.close();
    try runner.handle_line(PLUGIN_INSPECT);
    const reply = try fixture.take();
    defer testing.allocator.free(reply);
    try testing.expect(count(reply, "this runner has no plugins") == 1);
}

// reference: src/agent_core/queue_test.odin:555
test "runner mail: an idle main takes its mail into a turn; a busy main's watch leaves it" {
    const subagent_db = @import("../subagent/db.zig");
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var main = try fixture.open();
    defer main.close();
    // This mail must start its turn: the hold at the open keeps it for the user
    // (reference: src/agent_core/host_routing_test.odin:266).
    main.mail_hold = false;
    // Idle with no mail: no turn.
    try main.mail_watch();
    try testing.expect(!main.busy());
    // Mail for a subagent or another session is not main's.
    _ = try subagent_db.mail_send(
        main.project_db,
        .{ .event_kind = .notice, .sender = "ymir", .recipient = "yw_a", .text = "not main's" },
        T0,
    );
    _ = try subagent_db.mail_send(
        main.project_db,
        .{ .event_kind = .notice, .sender = "ymir", .recipient = "sup:s_2", .text = "not main's" },
        T0,
    );
    fixture.clock.advance_ns(std.time.ns_per_s);
    try main.mail_watch();
    try testing.expect(!main.busy());
    // Busy: the watch starts no turn. The running turn's next request takes the notice
    // (agent test "busy session mail joins the next provider request").
    try main.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{\"" ++
        "session\":\"s_1\",\"input\":{\"text\":\"refactor\"}}}");
    const notice = try subagent_db.mail_send(
        main.project_db,
        .{
            .event_kind = .notice,
            .sender = "ymir",
            .recipient = "sup:s_1",
            .text = "[ymir_subagent completed] wa",
        },
        T0,
    );
    const call = try subagent_db.mail_send(
        main.project_db,
        .{
            .event_kind = .call,
            .priority = .interrupt,
            .sender = "yw_a",
            .recipient = "sup:s_1",
            .text = "which db?",
            .call = true,
        },
        T0,
    );
    fixture.clock.advance_ns(std.time.ns_per_s);
    try main.mail_watch();
    try testing.expectEqual(@as(u32, 2), try subagent_db.mail_unread(main.project_db, "sup:s_1"));
    try run_turn(&main);
    try testing.expect(!main.busy());
    fixture.out.clearRetainingCapacity();
    // An oracle cycle is open: an ask, or a handler row that no oracle check saw yet. The
    // calls wait for the cycle's end.
    main.oracle_cycle.asked_ms = T0;
    fixture.clock.advance_ns(std.time.ns_per_s);
    try main.mail_watch();
    try testing.expect(!main.busy());
    main.oracle_cycle.asked_ms = 0;
    try testing.expectEqual(
        @as(?u32, 0),
        try subagent_db.oracle_set(main.project_db, "sup:s_1", "o_1", ""),
    );
    fixture.clock.advance_ns(std.time.ns_per_s);
    try main.mail_watch();
    try testing.expect(!main.busy());
    try testing.expectEqual(@as(u32, 2), try subagent_db.mail_unread(main.project_db, "sup:s_1"));
    try testing.expectEqual(
        @as(?u32, 0),
        try subagent_db.oracle_set(main.project_db, "sup:s_1", "", "o_1"),
    );
    // Idle: one turn with both rows, in id order. As in the reference, ymir's notice is its
    // own text with no mail head; the call says how to answer.
    fixture.clock.advance_ns(std.time.ns_per_s);
    try main.mail_watch();
    try testing.expect(main.busy());
    try testing.expectEqual(@as(u32, 0), try subagent_db.mail_unread(main.project_db, "sup:s_1"));
    try testing.expect(notice < call);
    var buffer: [160]u8 = undefined;
    const turn_text = try std.mem.print(
        &buffer,
        "\"[ymir_subagent completed] wa\\n\\n#{d} from yw_a " ++
            "(a call: answer with msg reply id {d}):\\nwhich db?\"",
        .{ call, call },
    );
    try testing.expect(count(fixture.out.written(), turn_text) > 0);
    try testing.expectEqual(0, count(fixture.out.written(), "from ymir"));
    try run_turn(&main);
    // Taken mail is not taken twice.
    fixture.clock.advance_ns(std.time.ns_per_s);
    try main.mail_watch();
    try testing.expect(!main.busy());
}

// reference: src/agent_core/agent_core.odin:849 (notice_message: held mail is a notice);
//   audit 1202 M10 showed it as a user prompt.
test "runner mail: the turn of an idle main's mail stores it as a notice, not a prompt" {
    const subagent_db = @import("../subagent/db.zig");
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var main = try fixture.open();
    defer main.close();
    main.mail_hold = false;
    _ = try subagent_db.mail_send(main.project_db, .{
        .event_kind = .notice,
        .sender = "ymir",
        .recipient = "sup:s_1",
        .text = "[ymir_subagent completed] **subagent** (runId `yw_c`, exit 0)\nall done",
    }, T0);
    fixture.clock.advance_ns(std.time.ns_per_s);
    try main.mail_watch();
    try testing.expect(main.busy());
    try run_turn(&main);
    try testing.expectEqual(1, try notice_items(fixture));
}

const CONTINUE_LINE = "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"turn/start\",\"params\":{" ++
    "\"session\":\"s_1\",\"input\":{\"text\":\"/ymir-continue\"}}}";

// Mail that waited for a session does not start a turn when its runner opens: the app hears
// the count, the mail stays unread, and Continue starts exactly one turn with it. Mail after
// that starts turns as before. The held entries are the runner's `held_updated` of the
// agent's `held_tell` lines (reference: src/runner/translate.odin:360,
// src/agent_core/subagents.odin:1407).
// reference: src/agent_core/continuation_test.odin:351
test "runner mail: mail held at the open waits for Continue; later mail starts turns" {
    const subagent_db = @import("../subagent/db.zig");
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var main = try fixture.open();
    defer main.close();
    _ = try subagent_db.mail_send(main.project_db, .{
        .event_kind = .notice,
        .sender = "subagent",
        .recipient = "sup:s_1",
        .text = "[ymir_subagent completed] HELD_ONE",
    }, T0);
    try main.mail_watch();
    try testing.expect(!main.busy());
    try testing.expectEqual(@as(u32, 1), try subagent_db.mail_unread(main.project_db, "sup:s_1"));
    var buffer: [160]u8 = undefined;
    const held = try std.mem.print(
        &buffer,
        "\"data\":{{\"count\":1,\"items\":[{{\"id\":\"held-1\"," ++
            "\"from\":\"\",\"text\":\"subagent: ymir_subagent completed\",\"at\":\"{s}\"}}]}}",
        .{"2026-01-02T03:05:00.000Z"},
    );
    try testing.expectEqual(1, count(fixture.out.written(), "\"type\":\"inbox.updated\""));
    try testing.expectEqual(1, count(fixture.out.written(), held));
    // The same count is not told again.
    fixture.clock.advance_ns(std.time.ns_per_s);
    try main.mail_watch();
    try testing.expectEqual(1, count(fixture.out.written(), "\"type\":\"inbox.updated\""));
    try testing.expect(!main.busy());
    // Continue: handled, no turn of its own; the watch then takes the held mail.
    fixture.out.clearRetainingCapacity();
    try main.handle_line(CONTINUE_LINE);
    try testing.expect(!main.busy());
    try testing.expectEqual(1, count(
        fixture.out.written(),
        "\"id\":7,\"result\":{\"item\":\"\",\"queued\":false,",
    ));
    try main.mail_watch();
    try testing.expect(main.busy());
    try testing.expectEqual(1, count(fixture.out.written(), "\"type\":\"inbox.updated\""));
    try testing.expectEqual(1, count(fixture.out.written(), "\"data\":{\"count\":0}}"));
    try testing.expect(count(fixture.out.written(), "HELD_ONE") > 0);
    try testing.expectEqual(@as(u32, 0), try subagent_db.mail_unread(main.project_db, "sup:s_1"));
    try run_turn(&main);
    // Continue again: nothing held, nothing starts.
    fixture.out.clearRetainingCapacity();
    try main.handle_line(CONTINUE_LINE);
    fixture.clock.advance_ns(std.time.ns_per_s);
    try main.mail_watch();
    try testing.expect(!main.busy());
    try testing.expectEqual(0, count(fixture.out.written(), "\"type\":\"inbox.updated\""));
    // Released: new mail starts its turn when idle, as before.
    _ = try subagent_db.mail_send(main.project_db, .{
        .event_kind = .notice,
        .sender = "subagent",
        .recipient = "sup:s_1",
        .text = "AFTER_ONE",
    }, T0);
    fixture.clock.advance_ns(std.time.ns_per_s);
    try main.mail_watch();
    try testing.expect(main.busy());
    try testing.expect(count(fixture.out.written(), "AFTER_ONE") > 0);
    try run_turn(&main);
}

// no reference test: `git grep -n 'held_release\|w.hold' a0301b53d -- '*_test.odin'` finds
// no prompt case. The reference's begin ends the hold for a user prompt, steer or follow-up
// (src/agent_core/agent_core.odin:1419).
test "runner mail: a user prompt ends the hold" {
    const subagent_db = @import("../subagent/db.zig");
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var main = try fixture.open();
    defer main.close();
    try testing.expect(main.mail_hold);
    try start_turn(&main, 1);
    try testing.expect(!main.mail_hold);
    _ = try subagent_db.mail_send(main.project_db, .{
        .event_kind = .notice,
        .sender = "subagent",
        .recipient = "sup:s_1",
        .text = "AFTER_PROMPT",
    }, T0);
    fixture.clock.advance_ns(std.time.ns_per_s);
    try main.mail_watch();
    try testing.expect(main.busy());
    try run_turn(&main);
}

// no reference test: the held count that `project/sessions` gives is ymir's own (backlog 2657).
test "runner mail: a prompt or Continue before the first watch still tells that nothing waits" {
    const subagent_db = @import("../subagent/db.zig");
    for ([_]bool{ true, false }) |by_prompt| {
        const fixture = try Fixture.init();
        defer fixture.deinit();
        var main = try fixture.open();
        defer main.close();
        _ = try subagent_db.mail_send(main.project_db, .{
            .event_kind = .notice,
            .sender = "subagent",
            .recipient = "sup:s_1",
            .text = "BEFORE_RESTART",
        }, T0);
        // The app has the count from the list; the request that starts the runner comes first.
        if (by_prompt) try start_turn(&main, 1) else try main.handle_line(CONTINUE_LINE);
        try main.mail_watch();
        try testing.expect(main.busy());
        try testing.expectEqual(1, count(fixture.out.written(), "\"type\":\"inbox.updated\""));
        try testing.expectEqual(1, count(fixture.out.written(), "\"data\":{\"count\":0}}"));
        try run_turn(&main);
        fixture.clock.advance_ns(std.time.ns_per_s);
        try main.mail_watch();
        if (main.busy()) try run_turn(&main);
        try testing.expectEqual(1, count(fixture.out.written(), "\"type\":\"inbox.updated\""));
        try testing.expectEqual(0, try subagent_db.mail_unread(main.project_db, "sup:s_1"));
        try testing.expect(count(fixture.out.written(), "BEFORE_RESTART") > 0);
    }
}

// reference: src/agent_core/oracle_test.odin:21
test "runner oracle: a call waits 30 s on a busy main; the oracle answers it; main ends the cycle" {
    const gpa = testing.allocator;
    const subagent_db = @import("../subagent/db.zig");
    const transcript = @import("../agent/transcript.zig");
    const MessageLog = @import("message_log.zig");
    const store = @import("../store/store.zig");
    const metric = @import("../metric.zig");
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const state_root = try std.fs.path.join(gpa, &.{ fixture.root, "state" });
    defer gpa.free(state_root);
    var main_options = fixture.options(fixture.root, null);
    main_options.state_root = state_root;
    var main = try Runner.open(gpa, testing.io, &fixture.out.writer, main_options);
    defer main.close();
    const schema = @import("../store/schema.zig");
    const oracle_seed = @import("oracle_seed.zig");
    // Main's history: its last request sent these rows (the capture); a later row is not in it.
    {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        var refusal: store.Refusal = .{};
        try store.ensure(main.writer.db, schema.in_place.agent_message, &refusal);
        var message_log: MessageLog = .{ .db = main.writer.db };
        for ([_][]const u8{
            "use project.db for the runs",
            "after the request",
        }, 0..) |text, index| {
            const rows = try transcript.rows_of(
                arena_state.allocator(),
                .{ .role = .user, .blocks = &.{.{ .text = text }} },
                null,
                .{ .apart = index > 0 },
                1,
            );
            for (rows) |row| {
                const n = message_log.log().append_fn.?(
                    &message_log,
                    T0,
                    row,
                    0,
                ) orelse return error.NotStored;
                if (index == 0) fixture.fake.capture_row = n;
            }
        }
    }
    // A turn runs: main is busy (the test does not step it).
    try main.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{\"" ++
        "session\":\"s_1\",\"input\":{\"text\":\"refactor\"}}}");
    try testing.expect(main.busy());
    const call = try subagent_db.mail_send(
        main.project_db,
        .{
            .event_kind = .call,
            .priority = .interrupt,
            .sender = "yw_a",
            .recipient = "sup:s_1",
            .text = "which db?",
            .call = true,
        },
        T0,
    );
    fixture.out.clearRetainingCapacity();

    // Before the 30 s mark: no ask.
    try main.oracle_check();
    fixture.clock.advance_ns(29 * std.time.ns_per_s);
    try main.oracle_check();
    try testing.expectEqual(@as(usize, 0), count(fixture.out.written(), "x-ymir/oracle"));

    // At the mark: one ask with the seed and the call.
    fixture.clock.advance_ns(std.time.ns_per_s);
    const mark = std.Io.Clock.awake.now(testing.io);
    try main.oracle_check();
    const asked_ns = mark.durationTo(std.Io.Clock.awake.now(testing.io)).nanoseconds;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // First the host's note of the capture, then the event for the clients.
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, fixture.out.written(), "\n"), '\n');
    const Note = struct { method: []const u8, params: oracle_seed.Note };
    const note = try std.json.parseFromSliceLeaky(
        Note,
        arena,
        lines.next().?,
        .{ .ignore_unknown_fields = true },
    );
    const Line = struct { params: struct { data: protocol.XOracleData } };
    const asked = try std.json.parseFromSliceLeaky(
        Line,
        arena,
        lines.next().?,
        .{ .ignore_unknown_fields = true },
    );
    try testing.expectEqual(@as(?[]const u8, null), lines.next());
    try testing.expect(!asked.params.data.end);
    try testing.expectEqualStrings("s_1", asked.params.data.session);
    try testing.expectEqual(@as(i64, 1), asked.params.data.generation);
    try testing.expectEqualSlices(i64, &.{call}, asked.params.data.calls);
    // The seed is the path of a new seed file in the state root's oracle folder; the note
    // gives the host the same path with the generation and the capture row.
    const seed_folder = std.fs.path.dirname(asked.params.data.seed).?;
    try testing.expectEqualStrings("context.jsonl", std.fs.path.basename(asked.params.data.seed));
    try testing.expect(std.mem.startsWith(u8, std.fs.path.basename(seed_folder), ".oracle-"));
    try testing.expect(oracle_seed.valid_id(std.fs.path.basename(seed_folder)[".oracle-".len..]));
    const oracle_folder = try std.fs.path.join(gpa, &.{ state_root, "oracle" });
    defer gpa.free(oracle_folder);
    try testing.expectEqualStrings(oracle_folder, std.fs.path.dirname(seed_folder).?);
    try testing.expectEqualStrings("runner/oracle", note.method);
    try testing.expectEqualStrings(asked.params.data.seed, note.params.seed);
    try testing.expectEqual(@as(u32, 1), note.params.generation);
    try testing.expectEqual(fixture.fake.capture_row, note.params.row);
    // The file holds the capture: main's id, the generation and a capture id, then the
    // capture's message (not the later row), then the end.
    {
        const seed_text = try std.Io.Dir.cwd().readFileAlloc(
            testing.io,
            asked.params.data.seed,
            arena,
            .limited(1 << 16),
        );
        var seed_lines = std.mem.splitScalar(u8, seed_text, '\n');
        const Session =
            struct {
                type: []const u8,
                oracleSeedVersion: i64,
                source: []const u8,
                generation: i64,
                id: []const u8,
                cacheKey: []const u8,
            };
        const head = try std.json.parseFromSliceLeaky(Session, arena, seed_lines.next().?, .{});
        try testing.expectEqualStrings("session", head.type);
        try testing.expectEqualStrings("s_1", head.source);
        try testing.expectEqual(@as(i64, 1), head.generation);
        try testing.expect(oracle_seed.valid_id(head.id));
        try testing.expect(std.mem.find(
            u8,
            seed_lines.next().?,
            "use project.db for the runs",
        ) != null);
        try testing.expect(std.mem.startsWith(
            u8,
            seed_lines.next().?,
            "{\"type\":\"oracleSeedEnd\",\"count\":1,",
        ));
        try testing.expect(std.mem.find(u8, seed_text, "after the request") == null);
    }
    fixture.out.clearRetainingCapacity();
    // No second ask while the first waits for its oracle.
    fixture.clock.advance_ns(std.time.ns_per_s);
    try main.oracle_check();
    try testing.expectEqual(@as(usize, 0), count(fixture.out.written(), "x-ymir/oracle"));

    // The fork, as session/fork side oracle writes it: the capture's rows and the setting row.
    {
        const path = try session.db_path(gpa, fixture.root, "o_1");
        defer gpa.free(path);
        var writer = try session.Writer.open(gpa, testing.io, path, "o_1", T0);
        writer.close();
        var refusal: store.Refusal = .{};
        var db = try store.open(.session, path, .read_write, &refusal);
        defer db.close();
        try store.ensure(db, schema.in_place.agent_message, &refusal);
        try db.begin_immediate();
        errdefer db.rollback();
        try testing.expectEqual(
            @as(u32, 1),
            try oracle_seed.write(arena, main.writer.db, db, note.params.row, T0),
        );
        var value: std.Io.Writer.Allocating = .init(arena);
        try oracle_seed.write_setting(&value.writer, asked.params.data.seed, "s_1", 1);
        var insert = try db.prepare(
            "INSERT INTO setting (key, value, at) VALUES ('x-ymir/oracle', ?1, 1)",
        );
        defer insert.finalize();
        try insert.bind_text(1, value.written());
        _ = try insert.step();
        try db.commit();
    }
    var oracle_fake: FakeAgent = .init(gpa);
    defer oracle_fake.deinit();
    var oracle_out: std.Io.Writer.Allocating = .init(gpa);
    defer oracle_out.deinit();
    var oracle_options = fixture.options(fixture.root, null);
    oracle_options.session = "o_1";
    oracle_options.agent = oracle_fake.agent();
    var oracle = try Runner.open(gpa, testing.io, &oracle_out.writer, oracle_options);
    defer oracle.close();
    const forked_ns = mark.durationTo(std.Io.Clock.awake.now(testing.io)).nanoseconds;
    try metric.line(
        "[metric] oracle from the 30 s mark (fake clock): ask {d:.3} us, oracle open with its " ++
            "handler row {d:.3} us",
        .{
            @as(f64, @floatFromInt(asked_ns)) / 1000.0,
            @as(f64, @floatFromInt(forked_ns)) / 1000.0,
        },
    );
    // The oracle reads its setting and its own rows, and handles main's calls.
    try testing.expect(std.mem.find(u8, oracle.oracle_import, "\"ok\":true") != null);
    try testing.expect(std.mem.find(u8, oracle.oracle_import, "\"source\":\"s_1\"") != null);
    try testing.expect(std.mem.find(u8, oracle.oracle_import, "\"generation\":1") != null);
    try testing.expectEqualStrings("s_1", oracle.oracle_source);
    {
        var statement = try oracle.writer.db.prepare("SELECT count(*) FROM agent_message");
        defer statement.finalize();
        _ = try statement.step();
        try testing.expectEqual(@as(i64, 1), statement.column_int(0));
    }
    var handler_buffer: [64]u8 = undefined;
    try testing.expectEqualStrings(
        "o_1",
        (try subagent_db.oracle_handler(main.project_db, &handler_buffer, "sup:s_1")).?,
    );

    // A queue with one row over QUEUE_MAX has no row for the answer: the calls wait.
    while (!oracle.queue.over_full()) {
        try oracle.queue.push(gpa, "q", Runner.LOCAL_AUTHOR, .{ .text = "t" }, .queue, "T");
    }
    oracle.oracle_checked_ms = 0;
    try oracle.oracle_check();
    try testing.expect(!oracle.busy());
    while (oracle.queue.len() > 0) oracle.queue.remove(gpa, 0);
    oracle.oracle_checked_ms = 0;
    // The oracle takes the call into a turn; main sees it routed, not waiting.
    try oracle.oracle_check();
    try testing.expect(oracle.busy());
    try testing.expect(std.mem.find(
        u8,
        oracle_out.written(),
        "[ymir oracle] Main is busy",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        oracle_out.written(),
        "from yw_a (a call: answer with msg reply id",
    ) != null);
    try run_turn(&oracle);
    fixture.clock.advance_ns(std.time.ns_per_s);
    try main.oracle_check();
    try testing.expectEqual(@as(usize, 0), count(fixture.out.written(), "x-ymir/oracle"));

    // The oracle's reply answers the call: nothing is left for it, the cycle ends.
    _ = try subagent_db.mail_send(
        main.project_db,
        .{
            .event_kind = .reply,
            .priority = .interrupt,
            .sender = "sup:s_1",
            .recipient = "yw_a",
            .text = "project.db",
            .reply_to = call,
        },
        T0,
    );
    fixture.clock.advance_ns(std.time.ns_per_s);
    try main.oracle_check();
    try testing.expectEqual(@as(usize, 1), count(
        fixture.out.written(),
        "\"type\":\"x-ymir/oracle\"",
    ));
    try testing.expectEqual(@as(usize, 1), count(fixture.out.written(), "\"end\":true"));
    try testing.expectEqual(
        @as(?[]const u8, null),
        try subagent_db.oracle_handler(main.project_db, &handler_buffer, "sup:s_1"),
    );
    // The end removes the seed file and its folder, which no fork can take now.
    try testing.expectEqual(@as(u32, 0), try entry_count(oracle_folder));
    fixture.out.clearRetainingCapacity();

    // A second cycle: the oracle takes a new call, then main goes idle. The end gives the
    // unanswered call back to main.
    const second = try subagent_db.mail_send(
        main.project_db,
        .{
            .event_kind = .call,
            .priority = .interrupt,
            .sender = "yw_b",
            .recipient = "sup:s_1",
            .text = "which port?",
            .call = true,
        },
        fixture.clock.wall,
    );
    fixture.clock.advance_ns(30 * std.time.ns_per_s);
    try main.oracle_check();
    try testing.expectEqual(@as(usize, 1), count(
        fixture.out.written(),
        "\"generation\":2,\"asking\"",
    ));
    try testing.expectEqual(@as(u32, 1), try entry_count(oracle_folder));
    try testing.expectEqual(
        @as(?u32, 0),
        try subagent_db.oracle_set(main.project_db, "sup:s_1", "o_1", ""),
    );
    fixture.clock.advance_ns(std.time.ns_per_s);
    try oracle.oracle_check();
    try testing.expect(oracle.busy());
    try run_turn(&oracle);
    var ids: [4]i64 = undefined;
    try testing.expectEqual(
        @as(usize, 0),
        (try subagent_db.calls_waiting(main.project_db, "sup:s_1", &ids)).ids.len,
    );
    try run_turn(&main);
    try testing.expect(!main.busy());
    fixture.out.clearRetainingCapacity();
    try testing.expect(main.oracle_wants_check());
    fixture.clock.advance_ns(std.time.ns_per_s);
    try main.oracle_check();
    try testing.expectEqual(@as(usize, 1), count(fixture.out.written(), "\"end\":true"));
    try testing.expectEqualSlices(
        i64,
        &.{second},
        (try subagent_db.calls_waiting(main.project_db, "sup:s_1", &ids)).ids,
    );
    try testing.expect(!main.oracle_wants_check());
    try testing.expectEqual(@as(u32, 0), try entry_count(oracle_folder));
}

// no reference test: git grep -inE 'seed.*(remove|delet)' a0301b53d -- '*_test.odin'
test "runner oracle: a new ask removes the seed of the ask before it; the close removes the last one" {
    const gpa = testing.allocator;
    const subagent_db = @import("../subagent/db.zig");
    const transcript = @import("../agent/transcript.zig");
    const MessageLog = @import("message_log.zig");
    const store = @import("../store/store.zig");
    const schema = @import("../store/schema.zig");
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const state_root = try std.fs.path.join(gpa, &.{ fixture.root, "state" });
    defer gpa.free(state_root);
    const oracle_folder = try std.fs.path.join(gpa, &.{ state_root, "oracle" });
    defer gpa.free(oracle_folder);
    var options = fixture.options(fixture.root, null);
    options.state_root = state_root;
    {
        var main = try Runner.open(gpa, testing.io, &fixture.out.writer, options);
        defer main.close();
        {
            var arena_state: std.heap.ArenaAllocator = .init(gpa);
            defer arena_state.deinit();
            var refusal: store.Refusal = .{};
            try store.ensure(main.writer.db, schema.in_place.agent_message, &refusal);
            var message_log: MessageLog = .{ .db = main.writer.db };
            const rows = try transcript.rows_of(
                arena_state.allocator(),
                .{ .role = .user, .blocks = &.{.{ .text = "use project.db" }} },
                null,
                .{ .apart = false },
                1,
            );
            for (rows) |row| fixture.fake.capture_row = message_log.log().append_fn.?(
                &message_log,
                T0,
                row,
                0,
            ) orelse return error.NotStored;
        }
        try main.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\"" ++
            ":{\"session\":\"s_1\",\"input\":{\"text\":\"refactor\"}}}");
        _ = try subagent_db.mail_send(
            main.project_db,
            .{
                .event_kind = .call,
                .priority = .interrupt,
                .sender = "yw_a",
                .recipient = "sup:s_1",
                .text = "which db?",
                .call = true,
            },
            T0,
        );
        fixture.clock.advance_ns(30 * std.time.ns_per_s);
        try main.oracle_check();
        try testing.expectEqual(@as(u32, 1), try entry_count(oracle_folder));
        const first = main.oracle_seed_path[0..main.oracle_seed_path_len];
        const first_folder = try gpa.dupe(u8, std.fs.path.dirname(first).?);
        defer gpa.free(first_folder);
        // No oracle came: the next ask writes a new seed, and the first one goes.
        fixture.clock.advance_ns(120 * std.time.ns_per_s);
        try main.oracle_check();
        try testing.expectEqual(@as(usize, 1), count(
            fixture.out.written(),
            "\"generation\":2,\"asking\"",
        ));
        try testing.expectEqual(@as(u32, 1), try entry_count(oracle_folder));
        try testing.expectError(
            error.FileNotFound,
            std.Io.Dir.cwd().access(testing.io, first_folder, .{}),
        );
        fixture.out.clearRetainingCapacity();
    }
    try testing.expectEqual(@as(u32, 0), try entry_count(oracle_folder));
}

/// The entries of folder `path`.
fn entry_count(path: []const u8) !u32 {
    var dir = try std.Io.Dir.cwd().openDir(testing.io, path, .{ .iterate = true });
    defer dir.close(testing.io);
    var entries = dir.iterate();
    var n: u32 = 0;
    while (try entries.next(testing.io)) |_| n += 1;
    return n;
}

// File undo: `files/history`, `files/undo` and `/ymir-undo` report snapshots off.

/// The reply of one request line; the output it made is freed.
fn undo_line(fixture: *Fixture, runner: *Runner, line: []const u8) ![]u8 {
    try runner.handle_line(line);
    return fixture.take();
}

test "runner: files/history and files/undo with snapshots off: on false, unsupported file_undo" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var runner = try fixture.open();
    defer runner.close();
    const history = try undo_line(fixture, &runner, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"" ++
        "files/history\",\"params\":{\"session\":\"s_1\"}}");
    defer testing.allocator.free(history);
    try testing.expectEqual(@as(usize, 1), count(
        history,
        "\"id\":1,\"result\":{\"on\":false,\"entries\":[]}",
    ));
    const limited = try undo_line(fixture, &runner, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":" ++
        "\"files/history\",\"params\":{\"session\":\"s_1\",\"limit\":5}}");
    defer testing.allocator.free(limited);
    try testing.expectEqual(@as(usize, 1), count(
        limited,
        "\"id\":5,\"result\":{\"on\":false,\"entries\":[]}",
    ));
    const bad = try undo_line(fixture, &runner, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":" ++
        "\"files/history\",\"params\":{\"session\":\"s_1\",\"limit\":0}}");
    defer testing.allocator.free(bad);
    try testing.expectEqual(@as(usize, 1), count(
        bad,
        "\"kind\":\"invalid_params\",\"path\":\"limit\"",
    ));
    const undo = try undo_line(
        fixture,
        &runner,
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"files/undo\",\"params\":{\"session\":\"s_1\"}}",
    );
    defer testing.allocator.free(undo);
    try testing.expectEqual(@as(usize, 1), count(
        undo,
        "\"message\":\"file snapshots are off in this session\"",
    ));
    try testing.expectEqual(@as(usize, 1), count(undo, "\"kind\":\"unsupported\""));
    try testing.expectEqual(@as(usize, 1), count(undo, "\"capability\":\"file_undo\""));
    try testing.expectEqual(@as(usize, 0), count(undo, "\"type\":"));
    const undo_opts = try undo_line(fixture, &runner, "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":" ++
        "\"files/undo\",\"params\":{\"session\":\"s_1\",\"redo\":true,\"files\":[\"a.zig\"]," ++
        "\"force\":true,\"client_request_id\":\"req-undo\"}}");
    defer testing.allocator.free(undo_opts);
    try testing.expectEqual(@as(usize, 1), count(undo_opts, "\"kind\":\"unsupported\""));
    try testing.expectEqual(@as(usize, 1), count(undo_opts, "\"capability\":\"file_undo\""));
    var too_many: std.Io.Writer.Allocating = .init(testing.allocator);
    defer too_many.deinit();
    try too_many.writer.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"files/undo\"," ++
            "\"params\":{\"session\":\"s_1\",\"files\":[",
    );
    for (0..1001) |index| {
        if (index > 0) try too_many.writer.writeByte(',');
        try too_many.writer.writeAll("\"a\"");
    }
    try too_many.writer.writeAll("]}}");
    const over_limit = try undo_line(fixture, &runner, too_many.written());
    defer testing.allocator.free(over_limit);
    try testing.expectEqual(@as(usize, 1), count(
        over_limit,
        "\"kind\":\"invalid_params\",\"path\":\"files\"",
    ));
    const slash = try undo_line(fixture, &runner, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method" ++
        "\":\"turn/start\",\"params\":{\"session\":\"s_1\",\"input\":{\"text\":\"/ymir-undo\"}}}");
    defer testing.allocator.free(slash);
    try testing.expect(!runner.busy());
    try testing.expectEqual(@as(usize, 1), count(slash, "\"kind\":\"unsupported\""));
    try testing.expectEqual(@as(usize, 1), count(slash, "\"capability\":\"file_undo\""));
    try testing.expectEqual(@as(usize, 0), count(slash, "\"type\":\"turn.started\""));
}
test "runner: ask_user's card is a request/dialog select; its answer goes to the waiting call, a stop closes it" {
    const ask_card = @import("ask_card.zig");
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var runner = try fixture.open();
    defer runner.close();
    var card: ask_card.Card = .init(testing.allocator, testing.io);
    defer card.deinit();
    runner.ask_card = &card;
    // The card outlives the runner's close, as in a session.
    defer runner.ask_card = null;
    const AskCall = struct {
        place: ask_card.Place,
        stop: std.atomic.Value(bool) = .init(false),
        arena: std.heap.ArenaAllocator,
        text: []const u8 = "",
        fn run(call: *@This()) void {
            const args = "{\"questions\":[{\"question\":\"Which database?\",\"options\":[" ++
                "{\"label\":\"SQLite\",\"recommended\":true},{\"label\":\"Postgres\"}]}]}";
            const result = ask_card.ask_user(
                call.arena.allocator(),
                call.place,
                args,
                &call.stop,
            ) catch return;
            call.text = result.text;
        }
        fn wait_open(r: *Runner) !bool {
            for (0..2000) |_| {
                try r.ask_poll();
                if (r.ask_request.items.len > 0) return true;
                try testing.io.sleep(.fromMilliseconds(1), .awake);
            }
            return false;
        }
    };
    const place: ask_card.Place = .{
        .card = &card,
        .answers = null,
        .cwd = fixture.root,
        .session = "s_1",
        .clock = fixture.clock.clock(),
    };

    var call: AskCall = .{ .place = place, .arena = .init(testing.allocator) };
    defer call.arena.deinit();
    const thread = try std.Thread.spawn(.{}, AskCall.run, .{&call});
    const opened_ok = AskCall.wait_open(&runner) catch false;
    if (!opened_ok) call.stop.store(true, .release);
    const opened = try fixture.take();
    defer testing.allocator.free(opened);
    var request_buffer: [64]u8 = undefined;
    const request = try std.mem.print(&request_buffer, "{s}", .{runner.ask_request.items});
    var line_buffer: [512]u8 = undefined;
    try runner.handle_line(try std.mem.print(&line_buffer, "{{\"jsonrpc\":\"2.0\",\"id\":7,\"met" ++
        "hod\":\"request/respond\",\"params\":{{\"session\":\"s_1\",\"request\":\"{s}\",\"decisi" ++
        "on\":{{\"value\":\"{{\\\"answers\\\":[{{\\\"picked\\\":[0],\\\"text\\\":\\\"\\\"}}]" ++
        "}}\"}}}}}}", .{request}));
    thread.join();
    try testing.expect(opened_ok);
    // The card: one select whose title is the prefix and the questions as JSON, in
    // the request item's item.started, request.opened and in the call to the host.
    try testing.expectEqual(@as(usize, 1), count(opened, "\"method\":\"request/dialog\""));
    try testing.expectEqual(@as(usize, 3), count(opened, "\"kind\":\"select\",\"title\":\"ymir.a" ++
        "sk_user {\\\"questions\\\":[{\\\"question\\\":\\\"Which database?\\\",\\\"options\\\":[" ++
        "{\\\"label\\\":\\\"SQLite\\\",\\\"recommended\\\":true}," ++
        "{\\\"label\\\":\\\"Postgres\\\"}]}]}\"}"));
    try testing.expectEqualStrings(
        "The user answered:\nQ: Which database?\nA: SQLite (your recommendation)\n",
        call.text,
    );
    const resolved = try fixture.take();
    defer testing.allocator.free(resolved);
    try testing.expectEqual(@as(usize, 1), count(resolved, "\"type\":\"request.resolved\""));
    // request.resolved and the answer of the request item's item.completed.
    try testing.expectEqual(@as(usize, 2), count(resolved, "\"decision\":{\"value\":\"{\\\"answe" ++
        "rs\\\":[{\\\"picked\\\":[0],\\\"text\\\":\\\"\\\"}]}\"}"));
    try testing.expectEqual(@as(usize, 1), count(resolved, "\"id\":7,\"result\":{\"seq\":"));
    try testing.expectEqualStrings("", runner.ask_request.items);

    // A stop while the card is open: the runner resolves it cancelled; a late answer gets
    // conflict.
    var stopped: AskCall = .{ .place = place, .arena = .init(testing.allocator) };
    defer stopped.arena.deinit();
    const second = try std.Thread.spawn(.{}, AskCall.run, .{&stopped});
    const second_open = AskCall.wait_open(&runner) catch false;
    const second_request = try std.mem.print(&request_buffer, "{s}", .{runner.ask_request.items});
    stopped.stop.store(true, .release);
    second.join();
    try testing.expect(second_open);
    try runner.ask_poll();
    try testing.expectEqualStrings(ask_card.STOPPED, stopped.text);
    try testing.expectEqualStrings("", runner.ask_request.items);
    try runner.handle_line(try std.mem.print(&line_buffer, "{{\"jsonrpc\":\"2.0\",\"id\":8,\"met" ++
        "hod\":\"request/respond\",\"params\":{{\"session\":\"s_1\",\"request\":\"{s}\",\"decisi" ++
        "on\":{{\"cancelled\":true}}}}}}", .{second_request}));
    const closed = try fixture.take();
    defer testing.allocator.free(closed);
    // request.resolved and the answer of the request item's item.completed.
    try testing.expectEqual(@as(usize, 2), count(closed, "\"decision\":{\"cancelled\":true}"));
    try testing.expectEqual(@as(usize, 1), count(closed, "\"id\":8,\"error\":"));
    try testing.expectEqual(@as(usize, 1), count(closed, "conflict"));
}

test "runner: a close with an open question card stops the call and cancels the card once" {
    const ask_card = @import("ask_card.zig");
    const AskCall = struct {
        place: ask_card.Place,
        stop: std.atomic.Value(bool) = .init(false),
        done: std.atomic.Value(bool) = .init(false),
        arena: std.heap.ArenaAllocator,
        text: []const u8 = "",
        failed: bool = false,
        fn run(call: *@This()) void {
            const args = "{\"questions\":[{\"question\":\"Pending shutdown?\",\"options\":[" ++
                "{\"label\":\"Yes\"},{\"label\":\"No\"}]}]}";
            defer call.done.store(true, .release);
            const result = ask_card.ask_user(
                call.arena.allocator(),
                call.place,
                args,
                &call.stop,
            ) catch return;
            call.text = result.text;
            call.failed = result.failed;
        }
        /// The call ended within 1 s; else the test stops it and fails.
        fn ended_in_time(call: *@This()) !bool {
            for (0..1000) |_| {
                if (call.done.load(.acquire)) return true;
                try testing.io.sleep(.fromMilliseconds(1), .awake);
            }
            call.stop.store(true, .release);
            return false;
        }
    };
    for ([_]bool{ false, true }) |abort_first| {
        const fixture = try Fixture.init();
        defer fixture.deinit();
        var runner = try fixture.open();
        var closed = false;
        defer if (!closed) runner.close();
        var card: ask_card.Card = .init(testing.allocator, testing.io);
        defer card.deinit();
        runner.ask_card = &card;
        // The card outlives the runner's close, as in a session.
        defer runner.ask_card = null;
        try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\"," ++
            "\"params\":{\"session\":\"s_1\",\"input\":{\"text\":\"ask\"}}}");
        try testing.expect(runner.busy());
        var call: AskCall = .{
            .place = .{
                .card = &card,
                .answers = null,
                .cwd = fixture.root,
                .session = "s_1",
                .clock = fixture.clock.clock(),
            },
            .arena = .init(testing.allocator),
        };
        defer call.arena.deinit();
        const thread = try std.Thread.spawn(.{}, AskCall.run, .{&call});
        defer thread.join();
        var registered = false;
        for (0..1000) |_| {
            try runner.ask_poll();
            registered = runner.ask_request.items.len > 0;
            if (registered) break;
            try testing.io.sleep(.fromMilliseconds(1), .awake);
        }
        if (!registered) call.stop.store(true, .release);
        try testing.expect(registered);
        if (abort_first) {
            for ([_][]const u8{ "2", "3" }) |id| {
                var line_buffer: [160]u8 = undefined;
                const interrupt = try std.mem.print(&line_buffer, "{{\"jsonrpc\":\"2.0\"," ++
                    "\"id\":{s},\"method\":\"turn/interrupt\"," ++
                    "\"params\":{{\"session\":\"s_1\"}}}}", .{id});
                try runner.handle_line(interrupt);
            }
            // The abort stops the call as the agent's stop does in a session; the card stays
            // open until the runner polls, and the session closes first.
            call.stop.store(true, .release);
            try testing.expect(try call.ended_in_time());
        }
        runner.close();
        closed = true;
        errdefer std.debug.print("abort first: {}\n{s}\n", .{ abort_first, fixture.out.written() });
        try testing.expect(try call.ended_in_time());
        try testing.expect(call.failed);
        try testing.expectEqualStrings(ask_card.STOPPED, call.text);
        // One request.opened, then exactly one request.resolved: cancelled.
        const out = fixture.out.written();
        try testing.expectEqual(@as(usize, 1), count(out, "\"type\":\"request.opened\""));
        try testing.expectEqual(@as(usize, 1), count(out, "\"type\":\"request.resolved\""));
        // request.resolved and the answer of the request item's item.completed.
        try testing.expectEqual(@as(usize, 2), count(out, "\"decision\":{\"cancelled\":true}"));
        const opened_at = std.mem.find(u8, out, "\"type\":\"request.opened\"").?;
        const resolved_at = std.mem.find(u8, out, "\"type\":\"request.resolved\"").?;
        try testing.expect(opened_at < resolved_at);
    }
}

test "runner: a new session can read the project backlog answer" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var options = fixture.options(fixture.root, null);
    options.state_root = fixture.root;
    {
        var first = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
        defer first.close();
        try first.handle_line(
            \\{"jsonrpc":"2.0","id":1,"method":"x-ymir/backlog/set","params":{"session":"s_1","op":"add","kind":"question","text":"Which store?"}}
        );
        try first.handle_line(
            \\{"jsonrpc":"2.0","id":2,"method":"x-ymir/backlog/answer","params":{"session":"s_1","id":1,"state":"approved","answer":"Use SQLite"}}
        );
    }
    options.session = "s_2";
    var second = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer second.close();
    const listed = try send(fixture, &second,
        \\{"jsonrpc":"2.0","id":3,"method":"x-ymir/backlog/list","params":{"session":"s_2"}}
    );
    defer testing.allocator.free(listed);
    try testing.expectEqual(1, count(listed, "\"id\":3,\"result\":{\"items\":[{\"id\":1,"));
    try testing.expectEqual(1, count(listed, "\"source\":\"s_1\""));
    try testing.expectEqual(1, count(listed, "\"answer\":\"Use SQLite\""));
}

test "runner: the backlog methods add, answer, set, list and clear; each change sends backlog.changed" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var options = fixture.options(fixture.root, null);
    options.state_root = fixture.root;
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();
    const Case = struct { line: []const u8, has: []const []const u8 };
    const cases = [_]Case{
        // add ? TEXT: a question; the reply is the item, the event names it, and has no seq.
        .{
            .line = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"x-ymir/backlog/set\",\"params\":" ++
                "{\"session\":\"s_1\",\"op\":\"add\",\"kind\":\"question\",\"text\":\"Use " ++
                "SQLite?\"}}",
            .has = &.{
                "\"type\":\"x-ymir/backlog.changed\"",
                "\"data\":{\"change\":\"added\",\"id\":1}",
                "\"id\":1,\"result\":{\"item\":{\"id\":1,\"kind\":\"question\",\"text\":\"Use " ++
                    "SQLite?\",\"state\":\"open\",\"source\":\"s_1\"",
            },
        },
        // add TEXT: a task.
        .{ .line = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"x-ymir/backlog/set\",\"params\":" ++
            "{\"session\":\"s_1\",\"op\":\"add\",\"text\":\"Write the docs\"}}", .has = &.{
            "\"item\":{\"id\":2,\"kind\":\"task\"",
        } },
        // ID RESPONSE: approved with the answer, by the user.
        .{
            .line = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"x-ymir/backlog/answer\",\"params" ++
                "\":{\"session\":\"s_1\",\"id\":1,\"state\":\"approved\",\"answer\":\"yes, do " ++
                "it\"}}",
            .has = &.{
                "\"data\":{\"change\":\"answered\",\"id\":1}",
                "\"state\":\"approved\",\"answer\":\"yes, do it\",\"answer_by\":\"user\"",
            },
        },
        // edit, done and blocked.
        .{
            .line = "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"x-ymir/backlog/set\",\"params\":" ++
                "{\"session\":\"s_1\",\"op\":\"edit\",\"id\":2,\"text\":\"Write the guide\"}}",
            .has = &.{"\"text\":\"Write the guide\""},
        },
        .{ .line = "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"x-ymir/backlog/set\",\"params\":" ++
            "{\"session\":\"s_1\",\"op\":\"blocked\",\"id\":2,\"need\":\"a key\"}}", .has = &.{
            "\"state\":\"blocked\",\"need\":\"a key\"",
        } },
        .{
            .line = "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"x-ymir/backlog/set\",\"params\":" ++
                "{\"session\":\"s_1\",\"op\":\"done\",\"id\":2,\"ref\":\"abc123\"}}",
            .has = &.{
                "\"data\":{\"change\":\"set\",\"id\":2}",
                "\"state\":\"done\",\"done_ref\":\"abc123\"",
            },
        },
        // list: open and approved; list ID: one item in full.
        .{ .line = "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"x-ymir/backlog/list\",\"params\":" ++
            "{\"session\":\"s_1\"}}", .has = &.{"\"id\":7,\"result\":{\"items\":[{\"id\":1,"} },
        .{ .line = "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"x-ymir/backlog/list\",\"params\":" ++
            "{\"session\":\"s_1\",\"state\":\"all\"}}", .has = &.{
            "\"id\":8,\"result\":{\"items\":[{\"id\":2,",
        } },
        .{ .line = "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"x-ymir/backlog/list\",\"params\":" ++
            "{\"session\":\"s_1\",\"id\":2}}", .has = &.{
            "\"id\":9,\"result\":{\"items\":[{\"id\":2,",
        } },
        // An unknown id or state: an error that names the forms.
        .{ .line = "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"x-ymir/backlog/set\",\"params\":" ++
            "{\"session\":\"s_1\",\"op\":\"done\",\"id\":99}}", .has = &.{
            "\"id\":10,\"error\":",
            "no backlog item #99",
        } },
        .{ .line = "{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"x-ymir/backlog/list\",\"params\"" ++
            ":{\"session\":\"s_1\",\"state\":\"later\"}}", .has = &.{"\"id\":11,\"error\":"} },
        // clear all without confirm removes nothing.
        .{ .line = "{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"x-ymir/backlog/clear\",\"params" ++
            "\":{\"session\":\"s_1\",\"state\":\"all\"}}", .has = &.{
            "\"id\":12,\"error\":",
            "send confirm true",
        } },
        // clear: the done and rejected items.
        .{
            .line = "{\"jsonrpc\":\"2.0\",\"id\":13,\"method\":\"x-ymir/backlog/clear\",\"params" ++
                "\":{\"session\":\"s_1\"}}",
            .has = &.{
                "\"data\":{\"change\":\"cleared\",\"removed\":1}",
                "\"id\":13,\"result\":{\"removed\":1}",
            },
        },
        // A new item after the clear gets a new id: 3, never 2 again.
        .{
            .line = "{\"jsonrpc\":\"2.0\",\"id\":14,\"method\":\"x-ymir/backlog/set\"," ++
                "\"params\":{\"session\":\"s_1\",\"op\":\"add\",\"text\":\"Again\"}}",
            .has = &.{"\"item\":{\"id\":3,"},
        },
        .{ .line = "{\"jsonrpc\":\"2.0\",\"id\":15,\"method\":\"x-ymir/backlog/clear\",\"params" ++
            "\":{\"session\":\"s_1\",\"state\":\"all\",\"confirm\":true}}", .has = &.{
            "\"id\":15,\"result\":{\"removed\":2}",
        } },
        .{ .line = "{\"jsonrpc\":\"2.0\",\"id\":16,\"method\":\"x-ymir/backlog/clear\",\"params" ++
            "\":{\"session\":\"s_1\",\"id\":1}}", .has = &.{
            "\"id\":16,\"error\":",
            "no backlog item #1",
        } },
    };
    for (cases) |case| {
        try runner.handle_line(case.line);
        const lines = try fixture.take();
        defer testing.allocator.free(lines);
        for (case.has) |part| {
            if (count(lines, part) == 0) {
                std.debug.print("missing {s}\nin {s}\n", .{ part, lines });
                return error.TestUnexpectedResult;
            }
        }
        // No backlog event is stored: no line has a seq.
        try testing.expectEqual(@as(usize, 0), count(lines, "\"seq\":"));
    }
    try testing.expect(runner.project_id.len > 0);
    try testing.expectEqualStrings(runner.project_id, runner.backlog_project());
}

test "runner: x-ymir/files/find ranks the project's files for a query and checks its params" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.createDirPath(testing.io, "src/deep");
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "src/main.zig", .data = "" });
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "src/deep/main.zig", .data = "" });
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "README.md", .data = "" });
    var runner = try fixture.open();
    defer runner.close();
    // No searcher: the walk lists the files and the server ranks them.
    const found = try send_find(fixture, &runner, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"x-" ++
        "ymir/files/find\",\"params\":{\"session\":\"s_1\",\"query\":\"main\",\"limit\":2}" ++
        "}", "\"id\":1,", 1);
    defer testing.allocator.free(found);
    try testing.expectEqual(@as(usize, 1), count(found, "\"id\":1,\"result\":" ++
        "{\"paths\":[\"src/main.zig\",\"src/deep/main.zig\"],\"backend\":\"builtin\"}"));
    const all = try send_find(fixture, &runner, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"x-ym" ++
        "ir/files/find\",\"params\":{\"session\":\"s_1\"}}", "\"id\":2,", 1);
    defer testing.allocator.free(all);
    try testing.expectEqual(@as(usize, 1), count(
        all,
        "\"paths\":[\"README.md\",\"src/main.zig\",\"src/deep/main.zig\"]",
    ));
    const bad_limit = try send(fixture, &runner, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"x-y" ++
        "mir/files/find\",\"params\":{\"session\":\"s_1\",\"limit\":0}}");
    defer testing.allocator.free(bad_limit);
    try testing.expectEqual(@as(usize, 1), count(bad_limit, "\"path\":\"limit\""));
    var long: [300]u8 = @splat('a');
    const long_line = try std.mem.concat(testing.allocator, u8, &.{ "{\"jsonrpc\":\"2.0\",\"id\"" ++
        ":4,\"method\":\"x-ymir/files/find\",\"params\":{\"session\":\"s_1\",\"query\":" ++
        "\"", &long, "\"}}" });
    defer testing.allocator.free(long_line);
    const bad_query = try send(fixture, &runner, long_line);
    defer testing.allocator.free(bad_query);
    try testing.expectEqual(@as(usize, 1), count(bad_query, "\"path\":\"query\""));
}

test "runner: x-ymir/files/find path query refuses denied base and macOS data alias" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const io = testing.io;
    var home_tmp = testing.tmpDir(.{});
    defer home_tmp.cleanup();
    try home_tmp.dir.createDirPath(io, ".ssh");
    try home_tmp.dir.writeFile(io, .{ .sub_path = ".ssh/id_rsa", .data = "key\n" });
    try home_tmp.dir.createDirPath(io, "denied");
    try home_tmp.dir.writeFile(io, .{ .sub_path = "denied/secret.txt", .data = "s\n" });
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const home = try home_tmp.dir.realPathFileAlloc(io, ".", arena);
    const denied_dir = try arena.print("{s}/denied", .{home});
    const rules = try arena.print(
        "{{\"rules\":[{{\"deny\":\"file.read {s}\"}},{{\"deny\":\"file.read {s}/**\"}}]}}",
        .{ denied_dir, denied_dir },
    );
    var policy = try Policy.load(
        testing.allocator,
        &.{rules},
        .{ .project = fixture.root, .workspace = fixture.root, .home = home },
    );
    policy.mode = .auto;
    var gate: PolicyGate = .init(
        testing.allocator,
        io,
        policy,
        .main,
        fixture.clock.clock(),
    );
    defer gate.deinit();
    gate.roots = .{ .project = fixture.root, .workspace = fixture.root, .home = home };
    var options = fixture.options(fixture.root, null);
    options.home = home;
    options.policy = gate.policy_sink();
    var runner = try Runner.open(testing.allocator, io, &fixture.out.writer, options);
    defer runner.close();

    // Floor-locked base (~/.ssh/) returns empty paths.
    const ssh_req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"x-ymir/files/find\"," ++
        "\"params\":{\"session\":\"s_1\",\"query\":\"~/.ssh/\"}}";
    const ssh = try send_find(fixture, &runner, ssh_req, "\"id\":1,", 1);
    defer testing.allocator.free(ssh);
    try testing.expectEqual(@as(usize, 1), count(ssh, "\"paths\":[]"));

    // User-denied base returns empty paths for listing and recursive queries.
    const deny_ls_req = try arena.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"x-ymir/files/find\"," ++
            "\"params\":{{\"session\":\"s_1\",\"query\":\"{s}/\"}}}}",
        .{denied_dir},
    );
    const deny_ls = try send_find(fixture, &runner, deny_ls_req, "\"id\":2,", 1);
    defer testing.allocator.free(deny_ls);
    try testing.expectEqual(@as(usize, 1), count(deny_ls, "\"paths\":[]"));

    const deny_rec_req = try arena.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"x-ymir/files/find\"," ++
            "\"params\":{{\"session\":\"s_1\",\"query\":\"{s}/sec\"}}}}",
        .{denied_dir},
    );
    const deny_rec = try send_find(fixture, &runner, deny_rec_req, "\"id\":3,", 1);
    defer testing.allocator.free(deny_rec);
    try testing.expectEqual(@as(usize, 1), count(deny_rec, "\"paths\":[]"));

    // macOS APFS Data volume alias for ~/.ssh/ also returns empty paths.
    if (@import("builtin").os.tag == .macos) {
        const alias_req = try arena.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"x-ymir/files/find\"," ++
                "\"params\":{{\"session\":\"s_1\",\"query\":\"/System/Volumes/Data{s}/.ssh/\"}}}}",
            .{home},
        );
        const alias_out = try send_find(fixture, &runner, alias_req, "\"id\":4,", 1);
        defer testing.allocator.free(alias_out);
        try testing.expectEqual(@as(usize, 1), count(alias_out, "\"paths\":[]"));
    }
}

test "runner: x-ymir/files/find path query resolves link base before policy check" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const io = testing.io;
    var home_tmp = testing.tmpDir(.{});
    defer home_tmp.cleanup();
    try home_tmp.dir.createDirPath(io, ".ssh");
    try home_tmp.dir.writeFile(io, .{ .sub_path = ".ssh/id_rsa", .data = "k\n" });
    try home_tmp.dir.createDirPath(io, "denied");
    try home_tmp.dir.writeFile(io, .{ .sub_path = "denied/secret.txt", .data = "s\n" });
    try home_tmp.dir.createDirPath(io, "allowed");
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const home = try home_tmp.dir.realPathFileAlloc(io, ".", arena);
    const ssh_dir = try arena.print("{s}/.ssh", .{home});
    const denied_dir = try arena.print("{s}/denied", .{home});
    const allowed = try arena.print("{s}/allowed", .{home});
    try home_tmp.dir.symLink(io, ssh_dir, "allowed/ssh_link", .{ .is_directory = true });
    try home_tmp.dir.symLink(io, denied_dir, "allowed/denied_link", .{ .is_directory = true });
    try home_tmp.dir.symLink(
        io,
        "missing_target",
        "allowed/broken_link",
        .{ .is_directory = true },
    );
    const rules = try arena.print(
        "{{\"rules\":[{{\"deny\":\"file.read {s}\"}},{{\"deny\":\"file.read {s}/**\"}}]}}",
        .{ denied_dir, denied_dir },
    );
    var policy = try Policy.load(
        testing.allocator,
        &.{rules},
        .{ .project = fixture.root, .workspace = fixture.root, .home = home },
    );
    policy.mode = .auto;
    var gate: PolicyGate = .init(
        testing.allocator,
        io,
        policy,
        .main,
        fixture.clock.clock(),
    );
    defer gate.deinit();
    gate.roots = .{ .project = fixture.root, .workspace = fixture.root, .home = home };
    var options = fixture.options(fixture.root, null);
    options.home = home;
    options.policy = gate.policy_sink();
    var runner = try Runner.open(testing.allocator, io, &fixture.out.writer, options);
    defer runner.close();

    // Symlink to ~/.ssh as base (listing and recursive) gives empty paths.
    const ssh_ls_req = try arena.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"x-ymir/files/find\"," ++
            "\"params\":{{\"session\":\"s_1\",\"query\":\"{s}/ssh_link/\"}}}}",
        .{allowed},
    );
    const ssh_ls = try send_find(fixture, &runner, ssh_ls_req, "\"id\":1,", 1);
    defer testing.allocator.free(ssh_ls);
    try testing.expectEqual(@as(usize, 1), count(ssh_ls, "\"paths\":[]"));

    const ssh_rec_req = try arena.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"x-ymir/files/find\"," ++
            "\"params\":{{\"session\":\"s_1\",\"query\":\"{s}/ssh_link/id\"}}}}",
        .{allowed},
    );
    const ssh_rec = try send_find(fixture, &runner, ssh_rec_req, "\"id\":2,", 1);
    defer testing.allocator.free(ssh_rec);
    try testing.expectEqual(@as(usize, 1), count(ssh_rec, "\"paths\":[]"));

    // Symlink to user-denied folder as base gives empty paths.
    const deny_req = try arena.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"x-ymir/files/find\"," ++
            "\"params\":{{\"session\":\"s_1\",\"query\":\"{s}/denied_link/\"}}}}",
        .{allowed},
    );
    const deny_out = try send_find(fixture, &runner, deny_req, "\"id\":3,", 1);
    defer testing.allocator.free(deny_out);
    try testing.expectEqual(@as(usize, 1), count(deny_out, "\"paths\":[]"));

    // Broken symlink as base gives empty paths without falling back to project files.
    const broken_req = try arena.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"x-ymir/files/find\"," ++
            "\"params\":{{\"session\":\"s_1\",\"query\":\"{s}/broken_link/\"}}}}",
        .{allowed},
    );
    const broken_out = try send_find(fixture, &runner, broken_req, "\"id\":4,", 1);
    defer testing.allocator.free(broken_out);
    try testing.expectEqual(@as(usize, 1), count(broken_out, "\"paths\":[]"));
}
// no reference test: git grep -n 'fs/exists' a0301b53d finds no method (user decision:
// lessons decision/the-gui-asks-the-host-whether-paths-exist-through-one-read-o.md).
test "runner: x-ymir/fs/exists: project files exist; denied, outside and folder paths do not" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.createDirPath(testing.io, "src");
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "a" });
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "src/b.zig", .data = "b" });
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "secret.txt", .data = "s" });
    var outside = testing.tmpDir(.{});
    defer outside.cleanup();
    try outside.dir.writeFile(testing.io, .{ .sub_path = "o.txt", .data = "o" });
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const outside_root = try outside.dir.realPathFileAlloc(testing.io, ".", arena);
    const rules = try arena.print(
        "{{\"rules\":[{{\"deny\":\"file.read {s}/secret.txt\"}}]}}",
        .{fixture.root},
    );
    const policy = try Policy.load(
        testing.allocator,
        &.{rules},
        .{ .project = fixture.root, .workspace = fixture.root },
    );
    var gate: PolicyGate = .init(
        testing.allocator,
        testing.io,
        policy,
        .main,
        fixture.clock.clock(),
    );
    defer gate.deinit();
    gate.roots = .{ .project = fixture.root, .workspace = fixture.root };
    var options = fixture.options(fixture.root, null);
    options.policy = gate.policy_sink();
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();
    const root = fixture.root;
    const abs_a = try arena.print("{s}/a.txt", .{root});
    const abs_secret = try arena.print("{s}/secret.txt", .{root});
    const outside_file = try arena.print("{s}/o.txt", .{outside_root});
    const escape = try arena.print("../{s}/o.txt", .{std.fs.path.basename(outside_root)});
    const line = try arena.print("{{\"jsonrpc\":\"2.0\",\"id\":1," ++
        "\"method\":\"x-ymir/fs/exists\",\"params\":{{\"session\":\"s_1\",\"paths\":[\"a.txt\",\"./src/b.zig\",\"src\"," ++
        "\"nope.txt\",\"secret.txt\",\"{s}\",\"{s}\",\"{s}\",\"{s}\"]}}}}", .{
        abs_secret, outside_file, escape, abs_a,
    });
    const out = try send(fixture, &runner, line);
    defer testing.allocator.free(out);
    const expected = try arena.print("\"id\":1,\"result\":{{\"paths\":[" ++
        "{{\"path\":\"a.txt\",\"exists\":true,\"abs\":\"{s}/a.txt\"}}," ++
        "{{\"path\":\"./src/b.zig\",\"exists\":true,\"abs\":\"{s}/src/b.zig\"}}," ++
        "{{\"path\":\"src\",\"exists\":false}},{{\"path\":\"nope.txt\",\"exists\":false}}," ++
        "{{\"path\":\"secret.txt\",\"exists\":false}},{{\"path\":\"{s}\",\"exists\":false}}," ++
        "{{\"path\":\"{s}\",\"exists\":false}},{{\"path\":\"{s}\",\"exists\":false}}," ++
        "{{\"path\":\"{s}\",\"exists\":true,\"abs\":\"{s}\"}}]}}", .{
        root, root, abs_secret, outside_file, escape, abs_a, abs_a,
    });
    try testing.expectEqual(@as(usize, 1), count(out, expected));
    // No leak: a denied or outside path never comes back as an absolute path.
    for ([_][]const u8{ abs_secret, outside_file }) |hidden| {
        const leak = try arena.print("\"abs\":\"{s}\"", .{hidden});
        try testing.expectEqual(@as(usize, 0), count(out, leak));
    }
    // 257 paths: one more than the limit is refused, and nothing is looked up.
    var many: std.ArrayList(u8) = .empty;
    try many.appendSlice(arena, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"x-ymir/fs/exists\"," ++
        "\"params\":{\"session\":\"s_1\",\"paths\":[\"a.txt\"");
    for (0..256) |_| try many.appendSlice(arena, ",\"a.txt\"");
    try many.appendSlice(arena, "]}}");
    const refused = try send(fixture, &runner, many.items);
    defer testing.allocator.free(refused);
    try testing.expectEqual(@as(usize, 1), count(refused, "\"id\":2,\"error\":"));
    try testing.expectEqual(@as(usize, 1), count(refused, "\"message\":\"paths: at most 256\""));
    try testing.expectEqual(@as(usize, 1), count(refused, "\"path\":\"paths\""));
}

test "runner: x-ymir/symbols/find gives the definitions of a mention's file and checks its params" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.createDirPath(testing.io, "src");
    try fixture.tmp.dir.writeFile(
        testing.io,
        .{
            .sub_path = "src/a.zig",
            .data = "const Parser = struct {\n    fn next() void {}\n};\n",
        },
    );
    var runner = try fixture.open();
    defer runner.close();
    const found = try send_find(
        fixture,
        &runner,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"x-ymir/symbols/find\"," ++
            "\"params\":{\"session\":\"s_1\",\"path\":\"src/a.zig\",\"query\":\"next\"}}",
        "\"id\":1,",
        1,
    );
    defer testing.allocator.free(found);
    try testing.expectEqual(
        @as(usize, 1),
        count(
            found,
            "\"id\":1,\"result\":{\"symbols\":[{\"path\":\"src/a.zig\",\"name\":\"Parser.next\"," ++
                "\"kind\":\"method\",\"signature\":\"fn next() void {}\",\"line\":2}]," ++
                "\"state\":\"ready\",\"bind_path\":false}",
        ),
    );
    const hint = try send_find(
        fixture,
        &runner,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"x-ymir/symbols/find\"," ++
            "\"params\":{\"session\":\"s_1\"}}",
        "\"id\":2,",
        1,
    );
    defer testing.allocator.free(hint);
    try testing.expectEqual(@as(usize, 1), count(hint, "\"symbols\":[],\"state\":\"hint\""));
    const outside = try send(
        fixture,
        &runner,
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"x-ymir/symbols/find\"," ++
            "\"params\":{\"session\":\"s_1\",\"path\":\"../x.zig\"}}",
    );
    defer testing.allocator.free(outside);
    try testing.expectEqual(@as(usize, 1), count(outside, "\"path\":\"path\""));
    var long: [300]u8 = @splat('a');
    const long_line = try std.mem.concat(
        testing.allocator,
        u8,
        &.{
            "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"x-ymir/symbols/find\"," ++
                "\"params\":{\"session\":\"s_1\",\"query\":\"",
            &long,
            "\"}}",
        },
    );
    defer testing.allocator.free(long_line);
    const bad_query = try send(fixture, &runner, long_line);
    defer testing.allocator.free(bad_query);
    try testing.expectEqual(@as(usize, 1), count(bad_query, "\"path\":\"query\""));
}

/// Sends `line`, then takes the ended finds until the output holds `needle` `times` times (at
/// most 10 s); the caller frees the output.
fn send_find(
    fixture: *Fixture,
    runner: *Runner,
    line: []const u8,
    needle: []const u8,
    times: usize,
) ![]u8 {
    fixture.out.clearRetainingCapacity();
    try runner.handle_line(line);
    var polls: u32 = 0;
    while (count(fixture.out.written(), needle) < times) : (polls += 1) {
        if (polls >= 1_000) return error.TestUnexpectedResult;
        try testing.io.sleep(.fromMilliseconds(10), .awake);
        try runner.find_poll();
    }
    return fixture.take();
}

/// Counts the wakes that the finds' threads send.
const FindWakes = struct {
    count: std.atomic.Value(u32) = .init(0),

    fn wake(context: ?*anyopaque) void {
        const wakes: *FindWakes = @ptrCast(@alignCast(context.?));
        _ = wakes.count.fetchAdd(1, .acq_rel);
    }
};

test "runner: x-ymir/files/find runs off the loop: a slow backend delays no other request" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "" });
    // The fake rg prints one file and hangs: each find ends at its deadline.
    var searcher: Searcher = .init(testing.allocator, testing.io, fixture.root);
    defer searcher.deinit();
    try searcher.configure(.{ .order = .rg, .rg = test_options.fake_rg });
    var options = fixture.options(fixture.root, null);
    options.search = &searcher;
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();
    var wakes: FindWakes = .{};
    runner.find_wake = .{ .context = &wakes, .function = FindWakes.wake };
    const started = std.Io.Clock.Timestamp.now(testing.io, .awake);
    const sent = try send(fixture, &runner, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"x-ymir/" ++
        "files/find\",\"params\":{\"session\":\"s_1\",\"query\":\"a\"}}");
    defer testing.allocator.free(sent);
    // No reply yet: the search runs on its own thread.
    try testing.expectEqual(@as(usize, 0), count(sent, "\"id\":1,"));
    const listed = try send(
        fixture,
        &runner,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"queue/list\",\"params\":{\"session\":\"s_1\"}}",
    );
    defer testing.allocator.free(listed);
    try testing.expectEqual(@as(usize, 1), count(listed, "\"id\":2,\"result\""));
    // Three more finds fill the slots; the next one is refused at once.
    for ([_][]const u8{ "3", "4", "5" }) |id| {
        const line = try std.mem.concat(testing.allocator, u8, &.{
            "{\"jsonrpc\":\"2.0\",\"id\":",
            id,
            ",\"method\":\"x-ymir/files/find\",\"params\":{\"session\":\"s_1\"}}",
        });
        defer testing.allocator.free(line);
        const queued = try send(fixture, &runner, line);
        defer testing.allocator.free(queued);
        try testing.expectEqual(@as(usize, 0), count(queued, "\"id\":"));
    }
    const refused = try send(fixture, &runner, "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"x-ymi" ++
        "r/files/find\",\"params\":{\"session\":\"s_1\"}}");
    defer testing.allocator.free(refused);
    try testing.expectEqual(@as(usize, 1), count(refused, "\"id\":6,\"error\""));
    try testing.expectEqual(@as(usize, 1), count(refused, "Too many file searches run"));
    try testing.expectEqual(@as(usize, 1), count(refused, "\"retry_after_ms\":500"));
    // The loop's requests did not wait for the searches.
    try testing.expect(started.untilNow(testing.io).raw.toMilliseconds() < 1_000);
    // Each find ends at its deadline with a reply that asks again later, and wakes the loop.
    const late = try send_find(
        fixture,
        &runner,
        "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"queue/list\",\"params\":{\"session\":\"s_1\"}}",
        "did not end in time",
        4,
    );
    defer testing.allocator.free(late);
    for ([_][]const u8{ "1", "3", "4", "5" }) |id| {
        const head = try std.mem.concat(testing.allocator, u8, &.{ "\"id\":", id, ",\"error\"" });
        defer testing.allocator.free(head);
        try testing.expectEqual(@as(usize, 1), count(late, head));
    }
    try testing.expectEqual(@as(usize, 4), count(late, "\"retry_after_ms\":500"));
    try testing.expectEqual(@as(u32, 4), wakes.count.load(.acquire));
}

/// The wire lines, then the event and item rows of a script of two nested reads.
const NESTED_READ_CAPTURE = @embedFile("testdata/receiver_nested_read.txt");

test "runner: nested reads: the wire lines and the stored rows match the capture" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const args = "{\"path\":\"a.lua\"}";
    const output = "path: a.lua\n  1\tlocal n = 9\n";
    const code = "{\"code\":\"for i=1,2 do read{path='a.lua'} end\"}";
    const outputs = [_]agent_seam.Output{
        .{ .tool_start = .{ .call_id = "p", .name = "codemode", .args = code } },
        .{ .tool_start = .{ .call_id = "p/1", .parent = "p", .name = "read", .args = args } },
        .{ .tool_end = .{ .call_id = "p/1", .output = output } },
        .{ .tool_start = .{ .call_id = "p/2", .parent = "p", .name = "read", .args = args } },
        .{ .tool_end = .{ .call_id = "p/2", .output = output } },
        .{ .tool_end = .{ .call_id = "p", .output = "done" } },
    };
    var agent: ScriptCallsAgent = .{ .fake = &fixture.fake, .outputs = &outputs };
    var highlighter: highlight.Highlighter = .init(testing.allocator, testing.io, null);
    defer highlighter.deinit();
    var options = fixture.options(fixture.root, null);
    options.agent = agent.agent();
    options.highlighter = &highlighter;
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\"," ++
        "\"params\":{\"session\":\"s_1\",\"input\":{\"text\":\"go\"}}}");
    try run_turn(&runner);
    const wire = fixture.out.written();
    try testing.expectEqual(@as(usize, 2), count(wire, "\"field\":\"output\",\"spans\":"));
    var capture: std.Io.Writer.Allocating = .init(testing.allocator);
    defer capture.deinit();
    try capture.writer.writeAll(wire);
    for ([_][:0]const u8{
        "SELECT quote(seq)||'|'||quote(type)||'|'||quote(turn)||'|'||quote(item)||'|'||" ++
            "quote(author)||'|'||quote(at)||'|'||quote(data) FROM event ORDER BY seq",
        "SELECT quote(id)||'|'||quote(seq)||'|'||quote(kind)||'|'||quote(data) " ++
            "FROM item ORDER BY seq,id",
    }) |sql| {
        var statement = try runner.writer.db.prepare(sql);
        defer statement.finalize();
        for (0..STEPS_MAX) |_| {
            if (!try statement.step()) break;
            try capture.writer.writeAll(statement.column_text(0));
            try capture.writer.writeByte('\n');
        } else return error.TooManyRows;
    }
    try testing.expectEqualStrings(NESTED_READ_CAPTURE, capture.written());
}

// reference: src/agent_lines/ymir_tools_test.odin:22
test "runner: tool_call events carry started_ms, ended_ms, duration_ms and tool_verb" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const outputs = [_]agent_seam.Output{
        .{ .tool_start = .{
            .call_id = "c1",
            .name = "msg",
            .args = "{\"to\":\"sup:/x/a\",\"action\":\"call\",\"text\":\"scope?\"}",
        } },
        .{ .tool_end = .{ .call_id = "c1", .output = "ok" } },
        .{ .tool_start = .{
            .call_id = "c2",
            .name = "wait",
            .args = "{\"seconds\":600,\"arg\":\"56\",\"for\":\"reply\"}",
        } },
        .{ .tool_end = .{ .call_id = "c2", .output = "done" } },
        .{ .tool_start = .{
            .call_id = "c3",
            .name = "subagent",
            .args = "{\"action\":\"start\",\"name\":\"lexer\",\"task\":\"Write lexer\"}",
        } },
        .{ .tool_end = .{ .call_id = "c3", .output = "started" } },
        .{ .tool_start = .{
            .call_id = "c4",
            .name = "check",
            .args = "{\"paths\":[\"a.zig\"]}",
        } },
        .{ .tool_end = .{ .call_id = "c4", .output = "ok" } },
    };
    var agent: ScriptCallsAgent = .{ .fake = &fixture.fake, .outputs = &outputs };
    var runner = try open_script_agent(fixture, &agent);
    defer runner.close();

    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\"," ++
        "\"params\":{\"session\":\"s_1\",\"input\":{\"text\":\"go\"}}}");
    try run_turn(&runner);
    const wire = fixture.out.written();
    try testing.expectEqual(@as(usize, 2), count(wire, "\"tool_verb\":\"Asked\""));
    try testing.expectEqual(@as(usize, 2), count(wire, "\"tool_verb\":\"Waited for\""));
    try testing.expectEqual(@as(usize, 2), count(wire, "\"tool_verb\":\"Started subagent\""));
    try testing.expectEqual(@as(usize, 2), count(wire, "\"tool_verb\":\"Checked\""));
    try testing.expectEqual(@as(usize, 8), count(wire, "\"started_ms\":1767323100000"));
    try testing.expectEqual(
        @as(usize, 4),
        count(wire, "\"ended_ms\":1767323100000,\"duration_ms\":0"),
    );
}

// reference: src/agent/extra_test.odin:80
test "runner: compaction carries tokens_before, tokens_after and reduction_kind" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const reduced: agent_seam.Compaction = .{
        .summary = "trimmed tool results",
        .tokens_before = 1200,
        .tokens_after = 50,
        .reduction_kind = .tool_results,
    };
    var script_agent: ScriptCallsAgent = .{
        .fake = &fixture.fake,
        .compact_result = .{ .changed = reduced },
    };
    var runner = try open_script_agent(fixture, &script_agent);
    defer runner.close();
    const output = try send(fixture, &runner, COMPACT_REQUEST);
    defer testing.allocator.free(output);
    try testing.expectEqual(@as(usize, 1), count(output, "\"tokens_before\":1200"));
    try testing.expectEqual(@as(usize, 1), count(output, "\"tokens_after\":50"));
    try testing.expectEqual(
        @as(usize, 1),
        count(output, "\"x-ymir/reduction_kind\":\"tool_results\""),
    );
}

// no reference test: git grep -n 'line_range\|fs/read' a0301b53d -- 'src/*test*.odin' 'src/**/*test*.odin' (bounded fs/read line_range is a Zig wire extension)
test "runner: fs/read enforces read policy and serves bounded line_range excerpts" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.writeFile(testing.io, .{
        .sub_path = "notes.txt",
        .data = "one\ntwo\nthree_long_line\nfour\nfive\nsix\n",
    });
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "secret.txt", .data = "top-secret\n" });

    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const rules = try arena.print(
        "{{\"rules\":[{{\"deny\":\"file.read {s}/secret.txt\"}}]}}",
        .{fixture.root},
    );
    const policy = try Policy.load(
        testing.allocator,
        &.{rules},
        .{ .project = fixture.root, .workspace = fixture.root },
    );
    var gate: PolicyGate = .init(
        testing.allocator,
        testing.io,
        policy,
        .main,
        fixture.clock.clock(),
    );
    defer gate.deinit();
    gate.roots = .{ .project = fixture.root, .workspace = fixture.root };
    var options = fixture.options(fixture.root, null);
    options.policy = gate.policy_sink();
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();

    // Denied path is rejected by policy before opening.
    const denied = try send(
        fixture,
        &runner,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"fs/read\"," ++
            "\"params\":{\"session\":\"s_1\",\"path\":\"secret.txt\",\"line_range\":{\"start\":1,\"end\":2}}}",
    );
    defer testing.allocator.free(denied);
    try testing.expectEqual(@as(usize, 1), count(denied, "\"kind\":\"forbidden\""));
    try testing.expectEqual(@as(usize, 0), count(denied, "top-secret"));

    // Bounded line_range reads lines 2..4 with metadata.
    const excerpt = try send(
        fixture,
        &runner,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"fs/read\"," ++
            "\"params\":{\"session\":\"s_1\",\"path\":\"notes.txt\",\"line_range\":{\"start\":2,\"end\":4}}}",
    );
    defer testing.allocator.free(excerpt);
    const Reply = struct { result: protocol.FsReadResult };
    const parsed = try codec.decode(Reply, arena, excerpt, null);
    try testing.expectEqualStrings("two\nthree_long_line\nfour", parsed.result.text.?);
    try testing.expectEqual(@as(?i64, 2), parsed.result.first_line);
    try testing.expectEqual(@as(?i64, 4), parsed.result.last_line);
    try testing.expectEqual(@as(?i64, 6), parsed.result.total_lines);
    try testing.expect(!parsed.result.truncated);

    // max_line_bytes clips long lines and sets truncated.
    const clipped = try send(
        fixture,
        &runner,
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"fs/read\"," ++
            "\"params\":{\"session\":\"s_1\",\"path\":\"notes.txt\"," ++
            "\"line_range\":{\"start\":3,\"end\":3,\"max_line_bytes\":5}}}",
    );
    defer testing.allocator.free(clipped);
    const clipped_parsed = try codec.decode(Reply, arena, clipped, null);
    try testing.expectEqualStrings("three", clipped_parsed.result.text.?);
    try testing.expect(clipped_parsed.result.truncated);

    // Invalid ranges and mutually exclusive range + line_range return invalid_params.
    const bad1 = try send(
        fixture,
        &runner,
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"fs/read\"," ++
            "\"params\":{\"session\":\"s_1\",\"path\":\"notes.txt\",\"line_range\":{\"start\":0,\"end\":2}}}",
    );
    defer testing.allocator.free(bad1);
    try testing.expectEqual(@as(usize, 1), count(bad1, "\"kind\":\"invalid_params\""));

    const bad2 = try send(
        fixture,
        &runner,
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"fs/read\"," ++
            "\"params\":{\"session\":\"s_1\",\"path\":\"notes.txt\",\"range\":{\"offset\":0,\"limit\":4}," ++
            "\"line_range\":{\"start\":1,\"end\":2}}}",
    );
    defer testing.allocator.free(bad2);
    try testing.expectEqual(@as(usize, 1), count(bad2, "\"kind\":\"invalid_params\""));
}

fn record_read_subagent(fixture: *Fixture, runner: *Runner) !void {
    const folder = ".ymir/local/worktrees/yw_read";
    try fixture.tmp.dir.createDirPath(testing.io, folder);
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "notes", .data = "main file" });
    try fixture.tmp.dir.writeFile(testing.io, .{
        .sub_path = folder ++ "/notes",
        .data = "subagent",
    });
    const path = try std.fs.path.join(testing.allocator, &.{ fixture.root, folder });
    defer testing.allocator.free(path);
    try @import("../subagent/db.zig").run_put(runner.project_db, testing.allocator, &.{
        .id = "yw_read",
        .task = "read notes",
        .name = "reader",
        .worktree = true,
        .wt_path = path,
        .state = .done,
        .created_ms = T0,
    }, "s_1", null);
}

const SUBAGENT_READ = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"fs/read\",\"params\":{" ++
    "\"session\":\"s_1\",";

test "runner: fs/read subagent selects the file from its worktree" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var runner = try fixture.open();
    defer runner.close();
    try record_read_subagent(fixture, &runner);
    const reply = try send(fixture, &runner, SUBAGENT_READ ++
        "\"subagent\":\"yw_read\",\"path\":\"notes\"}}");
    defer testing.allocator.free(reply);
    try testing.expectEqual(1, count(reply, "\"text\":\"subagent\""));
}

test "runner: fs/read subagent checks policy on the subagent copy, not the main copy" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const subagent_path = ".ymir/local/worktrees/yw_read/notes";
    const rules = try arena.print(
        "{{\"rules\":[{{\"deny\":\"file.read {s}/{s}\"}}]}}",
        .{ fixture.root, subagent_path },
    );
    const roots: @import("../policy/action.zig").Roots = .{
        .project = fixture.root,
        .workspace = fixture.root,
    };
    const policy = try Policy.load(testing.allocator, &.{rules}, roots);
    var gate: PolicyGate = .init(
        testing.allocator,
        testing.io,
        policy,
        .main,
        fixture.clock.clock(),
    );
    defer gate.deinit();
    gate.roots = roots;
    var options = fixture.options(fixture.root, null);
    options.policy = gate.policy_sink();
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();
    try record_read_subagent(fixture, &runner);
    const private_text = "content from the denied subagent file";
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = subagent_path, .data = private_text });
    const allowed = try send(fixture, &runner, SUBAGENT_READ ++ "\"path\":\"notes\"}}");
    defer testing.allocator.free(allowed);
    try testing.expectEqual(1, count(allowed, "\"text\":\"main file\""));
    const denied = try send(fixture, &runner, SUBAGENT_READ ++
        "\"subagent\":\"yw_read\",\"path\":\"notes\"}}");
    defer testing.allocator.free(denied);
    try testing.expectEqual(1, count(denied, "\"kind\":\"forbidden\""));
    try testing.expectEqual(0, count(denied, "\"result\":"));
    try testing.expectEqual(0, count(denied, private_text));
}

test "runner: fs/read subagent refuses an unknown id and paths outside its worktree" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var runner = try fixture.open();
    defer runner.close();
    // The run exists, but only in another project with the same parent session id.
    const other = try Fixture.init();
    defer other.deinit();
    var other_runner = try other.open();
    defer other_runner.close();
    try record_read_subagent(other, &other_runner);
    const foreign = try send(fixture, &runner, SUBAGENT_READ ++
        "\"subagent\":\"yw_read\",\"path\":\"notes\"}}");
    defer testing.allocator.free(foreign);
    try testing.expectEqual(1, count(foreign, "\"kind\":\"not_found\""));
    try testing.expectEqual(0, count(foreign, "\"result\":"));

    try record_read_subagent(fixture, &runner);
    const absolute = try send(fixture, &runner, SUBAGENT_READ ++
        "\"subagent\":\"yw_read\",\"path\":\"/notes\"}}");
    defer testing.allocator.free(absolute);
    try testing.expectEqual(1, count(absolute, "\"kind\":\"invalid_params\""));
    try testing.expectEqual(0, count(absolute, "\"result\":"));
    const missing = try send(fixture, &runner, SUBAGENT_READ ++
        "\"subagent\":\"other\",\"path\":\"notes\"}}");
    defer testing.allocator.free(missing);
    try testing.expectEqual(1, count(missing, "\"kind\":\"not_found\""));
    const parent = try send(fixture, &runner, SUBAGENT_READ ++
        "\"subagent\":\"yw_read\",\"path\":\"../../../../notes\"}}");
    defer testing.allocator.free(parent);
    try testing.expectEqual(1, count(parent, "\"kind\":\"invalid_params\""));
    if (@import("builtin").os.tag != .windows) {
        try fixture.tmp.dir.symLink(
            testing.io,
            "../../../../notes",
            ".ymir/local/worktrees/yw_read/link",
            .{},
        );
        const link = try send(fixture, &runner, SUBAGENT_READ ++
            "\"subagent\":\"yw_read\",\"path\":\"link\"}}");
        defer testing.allocator.free(link);
        try testing.expectEqual(1, count(link, "\"kind\":\"forbidden\""));
        try testing.expectEqual(0, count(link, "main file"));
        try fixture.tmp.dir.symLink(
            testing.io,
            "../../../..",
            ".ymir/local/worktrees/yw_read/linked-dir",
            .{ .is_directory = true },
        );
        const nested = try send(fixture, &runner, SUBAGENT_READ ++
            "\"subagent\":\"yw_read\",\"path\":\"linked-dir/notes\"}}");
        defer testing.allocator.free(nested);
        try testing.expectEqual(1, count(nested, "\"kind\":\"forbidden\""));
        try testing.expectEqual(0, count(nested, "\"result\":"));
        try testing.expectEqual(0, count(nested, "main file"));
    }
}

// no reference test: git grep -n 'fs/read' a0301b53d -- 'src/*test*.odin' (the reference
// viewer colours a file in the GUI, src/gui/app_files.odin:635; over the wire the code spans
// come with fs/read, gap G03 of docs/gui-parity.md:393)
test "runner: fs/read gives the tree-sitter code spans of a text file with a grammar" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.lua", .data = "local n = 9\n" });
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "notes.txt", .data = "local n\n" });
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var highlighter: highlight.Highlighter = .init(testing.allocator, testing.io, null);
    defer highlighter.deinit();
    var options = fixture.options(fixture.root, null);
    options.highlighter = &highlighter;
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();
    const Reply = struct { result: protocol.FsReadResult };

    const lua = try send(fixture, &runner, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"fs/read\"," ++
        "\"params\":{\"session\":\"s_1\",\"path\":\"a.lua\"}}");
    defer testing.allocator.free(lua);
    const colored = try codec.decode(Reply, arena, lua, null);
    try testing.expectEqualStrings("local n = 9\n", colored.result.text.?);
    try testing.expect(colored.result.spans.len > 0);
    const keyword: u32 = @backingInt(protocol.HighlightRole.keyword);
    try testing.expectEqual(protocol.HighlightSpan{ 0, 5, keyword }, colored.result.spans[0]);

    // No grammar: no spans, and the field stays out of the reply.
    const text = try send(fixture, &runner, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"fs/read\"," ++
        "\"params\":{\"session\":\"s_1\",\"path\":\"notes.txt\"}}");
    defer testing.allocator.free(text);
    try testing.expectEqual(@as(usize, 0), count(text, "\"spans\""));
}

test "runner: fs/read highlights fenced code blocks inside a markdown file" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const md = "# Guide\n\n```lua\nlocal n = 9\n```\n";
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "guide.md", .data = md });
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var highlighter: highlight.Highlighter = .init(testing.allocator, testing.io, null);
    defer highlighter.deinit();
    var options = fixture.options(fixture.root, null);
    options.highlighter = &highlighter;
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();
    const Reply = struct { result: protocol.FsReadResult };

    const req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"fs/read\"," ++
        "\"params\":{\"session\":\"s_1\",\"path\":\"guide.md\"}}";
    const reply = try send(fixture, &runner, req);
    defer testing.allocator.free(reply);
    const decoded = try codec.decode(Reply, arena, reply, null);
    try testing.expectEqualStrings(md, decoded.result.text.?);
    const kw_start: u32 = @intCast(std.mem.find(u8, md, "local").?);
    const keyword: u32 = @backingInt(protocol.HighlightRole.keyword);
    var found = false;
    for (decoded.result.spans) |span| {
        if (span[0] == kw_start and span[1] == 5 and span[2] == keyword) found = true;
    }
    try testing.expect(found);
}

// no reference test: git grep -n 'vcs/diff' a0301b53d -- 'src/*test*.odin' 'src/**/*test*.odin'
// (vcs/diff metadata and subagent selector are Zig wire extensions)
test "runner: vcs/diff includes file status, is_test and optional subagent worktree" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();

    const run_git = struct {
        fn call(a: std.mem.Allocator, dir: []const u8, argv: []const []const u8) !void {
            var full: std.ArrayList([]const u8) = .empty;
            try full.appendSlice(a, &.{ "-C", dir });
            try full.appendSlice(a, argv);
            const r = try @import("safe_root").run_git(a, testing.io, .{ .args = full.items });
            try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
        }
    }.call;

    try run_git(arena, fixture.root, &.{ "init", "-q", "-b", "main" });
    try run_git(arena, fixture.root, &.{ "config", "user.email", "t@example.com" });
    try run_git(arena, fixture.root, &.{ "config", "user.name", "Test" });
    try fixture.tmp.dir.createDirPath(testing.io, "src");
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "src/app.zig", .data = "pub const x = 1;\n" });
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "src/old.zig", .data = "pub const y = 2;\n" });
    try run_git(arena, fixture.root, &.{ "add", "." });
    try run_git(arena, fixture.root, &.{ "commit", "-q", "-m", "init" });

    // Create a subagent worktree under .ymir/local/worktrees/yw_diff1 with a distinct edit.
    const wt_dir = try std.fs.path.join(arena, &.{ fixture.root, ".ymir", "local", "worktrees", "yw_diff1" });
    try fixture.tmp.dir.createDirPath(testing.io, ".ymir/local/worktrees");
    try run_git(arena, fixture.root, &.{ "worktree", "add", "-q", "-b", "w1", wt_dir });
    const wt_file = try std.fs.path.join(arena, &.{ wt_dir, "src", "app.zig" });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = wt_file, .data = "pub const x = 99;\n" });

    try fixture.tmp.dir.writeFile(testing.io, .{
        .sub_path = ".ymir/local/worktrees/yw_diff1/src/old.zig",
        .data = "caf\xe9\n",
    });

    // Edit main checkout: modify src/app.zig, delete src/old.zig, add staged src/app_test.zig.
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "src/app.zig", .data = "pub const x = 2;\n" });
    try fixture.tmp.dir.deleteFile(testing.io, "src/old.zig");
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "src/app_test.zig", .data = "test {}\n" });
    try run_git(arena, fixture.root, &.{ "add", "src/app_test.zig" });

    var runner = try Runner.open(
        testing.allocator,
        testing.io,
        &fixture.out.writer,
        fixture.options(fixture.root, null),
    );
    defer runner.close();

    // Insert subagent rows (own worktree, shared cwd, and removed worktree) in project.db.
    const run_module = @import("../subagent/run.zig");
    const subagents_db = @import("../subagent/db.zig");
    const r_own: run_module.Run = .{
        .id = "yw_diff1",
        .name = "w1",
        .task = "edit",
        .worktree = true,
        .wt_path = wt_dir,
        .wt_base = "HEAD",
        .state = .running,
        .created_ms = T0,
    };
    try subagents_db.run_put(runner.project_db, testing.allocator, &r_own, "s_1", null);
    const r_shared: run_module.Run = .{
        .id = "yw_shared",
        .name = "shared",
        .task = "edit",
        .state = .running,
        .created_ms = T0,
    };
    try subagents_db.run_put(runner.project_db, testing.allocator, &r_shared, "s_1", null);
    const gone_wt = try std.fs.path.join(arena, &.{ fixture.root, ".ymir", "local", "worktrees", "yw_gone" });
    const r_gone: run_module.Run = .{
        .id = "yw_gone",
        .name = "gone",
        .task = "edit",
        .worktree = true,
        .wt_path = gone_wt,
        .wt_base = "HEAD",
        .state = .done,
        .created_ms = T0,
    };
    try subagents_db.run_put(runner.project_db, testing.allocator, &r_gone, "s_1", null);

    const Reply = struct { result: protocol.VcsDiffResult };
    const main_raw = try send(
        fixture,
        &runner,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"vcs/diff\",\"params\":{\"session\":\"s_1\",\"against\":\"HEAD\"}}",
    );
    defer testing.allocator.free(main_raw);
    const main_res = (try codec.decode(Reply, arena, main_raw, null)).result;
    try testing.expectEqual(@as(usize, 3), main_res.files.len);
    var saw_mod = false;
    var saw_del = false;
    var saw_add_test = false;
    for (main_res.files) |f| {
        if (std.mem.eql(u8, f.path, "src/app.zig")) {
            try testing.expectEqual(protocol.VcsFileStatus.modified, f.status);
            try testing.expect(!f.is_test);
            saw_mod = true;
        } else if (std.mem.eql(u8, f.path, "src/old.zig")) {
            try testing.expectEqual(protocol.VcsFileStatus.deleted, f.status);
            saw_del = true;
        } else if (std.mem.eql(u8, f.path, "src/app_test.zig")) {
            try testing.expectEqual(protocol.VcsFileStatus.added, f.status);
            try testing.expect(f.is_test);
            saw_add_test = true;
        }
    }
    try testing.expect(saw_mod and saw_del and saw_add_test);

    // Subagent with own worktree diffs that worktree.
    const w_raw = try send(
        fixture,
        &runner,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"vcs/diff\"," ++
            "\"params\":{\"session\":\"s_1\",\"subagent\":\"yw_diff1\"}}",
    );
    defer testing.allocator.free(w_raw);
    const w_res = (try codec.decode(Reply, arena, w_raw, null)).result;
    try testing.expect(!w_res.shared);
    try testing.expect(!w_res.removed);
    try testing.expectEqualStrings(wt_dir, w_res.worktree.?);
    try testing.expect(std.mem.find(u8, w_res.diff, "pub const x = 99;") != null);

    try testing.expect(std.mem.find(u8, w_res.diff, "Binary files differ") != null);
    try testing.expectEqual(2, w_res.files.len);
    try testing.expectEqualStrings("src/old.zig", w_res.files[1].path);
    try testing.expectEqual(1, w_res.files[1].added);
    try testing.expectEqual(1, w_res.files[1].deleted);

    // Subagent without worktree reports shared=true.
    const s_raw = try send(
        fixture,
        &runner,
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"vcs/diff\"," ++
            "\"params\":{\"session\":\"s_1\",\"subagent\":\"yw_shared\"}}",
    );
    defer testing.allocator.free(s_raw);
    const s_res = (try codec.decode(Reply, arena, s_raw, null)).result;
    try testing.expect(s_res.shared);

    // Subagent whose worktree was removed reports removed=true.
    const g_raw = try send(
        fixture,
        &runner,
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"vcs/diff\"," ++
            "\"params\":{\"session\":\"s_1\",\"subagent\":\"yw_gone\"}}",
    );
    defer testing.allocator.free(g_raw);
    const g_res = (try codec.decode(Reply, arena, g_raw, null)).result;
    try testing.expect(g_res.removed);
}

// reference: src/git/git_test.odin:320 (test_read_changes: untracked new.txt is added; the binary
// bin.dat and the oversized big.txt are left out) and :696 (an untracked symlink is not followed)
test "runner: vcs/diff lists untracked files as added; binary, big and linked ones stay out" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const run_git = struct {
        fn call(a: std.mem.Allocator, dir: []const u8, argv: []const []const u8) !void {
            var full: std.ArrayList([]const u8) = .empty;
            try full.appendSlice(a, &.{ "-C", dir });
            try full.appendSlice(a, argv);
            const r = try @import("safe_root").run_git(a, testing.io, .{ .args = full.items });
            try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
        }
    }.call;
    const dir = fixture.tmp.dir;
    try run_git(arena, fixture.root, &.{ "init", "-q", "-b", "main" });
    try run_git(arena, fixture.root, &.{ "config", "user.email", "t@example.com" });
    try run_git(arena, fixture.root, &.{ "config", "user.name", "Test" });
    try dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "1\n2\n" });
    try run_git(arena, fixture.root, &.{ "add", "-A" });
    try run_git(arena, fixture.root, &.{ "commit", "-q", "-m", "init" });
    try dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "1\n2\n3\n" });
    try dir.writeFile(testing.io, .{ .sub_path = "new.txt", .data = "n1\nn2\n" });
    try dir.writeFile(testing.io, .{ .sub_path = "bin.dat", .data = "a\x00b" });
    const big = try arena.alloc(u8, 256 * 1024 + 1);
    @memset(big, 'x');
    try dir.writeFile(testing.io, .{ .sub_path = "big.txt", .data = big });
    var outside = testing.tmpDir(.{});
    defer outside.cleanup();
    try outside.dir.writeFile(testing.io, .{ .sub_path = "secret", .data = "hidden\n" });
    const secret = try outside.dir.realPathFileAlloc(testing.io, "secret", arena);
    try dir.symLink(testing.io, secret, "link.txt", .{});

    var runner = try Runner.open(
        testing.allocator,
        testing.io,
        &fixture.out.writer,
        fixture.options(fixture.root, null),
    );
    defer runner.close();
    const Reply = struct { result: protocol.VcsDiffResult };
    const raw = try send(
        fixture,
        &runner,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"vcs/diff\"," ++
            "\"params\":{\"session\":\"s_1\",\"against\":\"HEAD\"}}",
    );
    defer testing.allocator.free(raw);
    const result = (try codec.decode(Reply, arena, raw, null)).result;
    try testing.expectEqual(@as(usize, 2), result.files.len);
    try testing.expectEqualStrings("a.txt", result.files[0].path);
    try testing.expectEqualStrings("new.txt", result.files[1].path);
    try testing.expectEqual(protocol.VcsFileStatus.added, result.files[1].status);
    try testing.expectEqual(@as(i64, 2), result.files[1].added);
    try testing.expect(std.mem.find(u8, result.diff, "--- /dev/null\n+++ b/new.txt\n" ++
        "@@ -0,0 +1,2 @@\n+n1\n+n2\n") != null);
    try testing.expect(std.mem.find(u8, result.diff, "hidden") == null);
}

test "runner: vcs/diff past cap keeps fitting patches and lists omitted files with counts" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const run_git = struct {
        fn call(a: std.mem.Allocator, dir: []const u8, argv: []const []const u8) !void {
            var full: std.ArrayList([]const u8) = .empty;
            try full.appendSlice(a, &.{ "-C", dir });
            try full.appendSlice(a, argv);
            const r = try @import("safe_root").run_git(a, testing.io, .{ .args = full.items });
            try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
        }
    }.call;
    const dir = fixture.tmp.dir;
    try run_git(arena, fixture.root, &.{ "init", "-q", "-b", "main" });
    try run_git(arena, fixture.root, &.{ "config", "user.email", "t@example.com" });
    try run_git(arena, fixture.root, &.{ "config", "user.name", "Test" });
    try dir.writeFile(testing.io, .{ .sub_path = "a_small.txt", .data = "old1\nkeep\n" });
    try dir.writeFile(testing.io, .{ .sub_path = "b_big.txt", .data = "" });
    try dir.writeFile(testing.io, .{ .sub_path = "c_after.txt", .data = "r1\nr2\nkeep\n" });
    try dir.writeFile(testing.io, .{ .sub_path = "d_bin.dat", .data = "\x00\x01\x02" });
    try dir.writeFile(testing.io, .{ .sub_path = "e_test.zig", .data = "const a = 1;\n" });
    try run_git(arena, fixture.root, &.{ "add", "-A" });
    try run_git(arena, fixture.root, &.{ "commit", "-q", "-m", "init" });

    // Modify a_small.txt (+2 -1) so it fits inside the 512 KiB output cap.
    try dir.writeFile(testing.io, .{ .sub_path = "a_small.txt", .data = "new1\nnew2\nkeep\n" });
    // Generate > 600 KiB tracked diff in b_big.txt (10000 lines * 64 bytes = 640 KiB).
    var big: std.ArrayList(u8) = .empty;
    try big.ensureTotalCapacity(arena, 10000 * 64);
    const pad: [51]u8 = @splat('x');
    for (0..10000) |i| {
        try big.print(arena, "line_{d:0>6}_{s}\n", .{ i, pad });
    }
    try dir.writeFile(testing.io, .{ .sub_path = "b_big.txt", .data = big.items });
    // Modify files sorted after b_big.txt: text (+3 -2), binary, and test (+1 -0).
    try dir.writeFile(testing.io, .{ .sub_path = "c_after.txt", .data = "n1\nn2\nn3\nkeep\n" });
    try dir.writeFile(testing.io, .{ .sub_path = "d_bin.dat", .data = "\x00\x01\x03\x04" });
    try dir.writeFile(testing.io, .{
        .sub_path = "e_test.zig",
        .data = "const a = 1;\nconst b = 2;\n",
    });

    var runner = try Runner.open(
        testing.allocator,
        testing.io,
        &fixture.out.writer,
        fixture.options(fixture.root, null),
    );
    defer runner.close();
    const Reply = struct { result: protocol.VcsDiffResult };
    const raw = try send(
        fixture,
        &runner,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"vcs/diff\"," ++
            "\"params\":{\"session\":\"s_1\",\"against\":\"HEAD\"}}",
    );
    defer testing.allocator.free(raw);
    const result = (try codec.decode(Reply, arena, raw, null)).result;
    try testing.expect(result.truncated);
    try testing.expect(result.diff.len <= 512 * 1024);
    try testing.expectEqual(@as(usize, 1), result.files.len);
    try testing.expectEqualStrings("a_small.txt", result.files[0].path);
    try testing.expectEqual(@as(i64, 2), result.files[0].added);
    try testing.expectEqual(@as(i64, 1), result.files[0].deleted);
    try testing.expect(std.mem.find(u8, result.diff, "+new1\n+new2\n") != null);
    try testing.expect(std.mem.find(u8, result.diff, "b_big.txt") == null);

    try testing.expectEqual(@as(usize, 4), result.omitted.len);
    try testing.expectEqualStrings("b_big.txt", result.omitted[0].path);
    try testing.expectEqual(@as(i64, 10000), result.omitted[0].added);
    try testing.expectEqual(@as(i64, 0), result.omitted[0].removed);
    try testing.expect(!result.omitted[0].binary);
    try testing.expect(!result.omitted[0].is_test);

    try testing.expectEqualStrings("c_after.txt", result.omitted[1].path);
    try testing.expectEqual(@as(i64, 3), result.omitted[1].added);
    try testing.expectEqual(@as(i64, 2), result.omitted[1].removed);
    try testing.expect(!result.omitted[1].binary);

    try testing.expectEqualStrings("d_bin.dat", result.omitted[2].path);
    try testing.expectEqual(@as(i64, 0), result.omitted[2].added);
    try testing.expectEqual(@as(i64, 0), result.omitted[2].removed);
    try testing.expect(result.omitted[2].binary);

    try testing.expectEqualStrings("e_test.zig", result.omitted[3].path);
    try testing.expectEqual(@as(i64, 1), result.omitted[3].added);
    try testing.expectEqual(@as(i64, 0), result.omitted[3].removed);
    try testing.expect(!result.omitted[3].binary);
    try testing.expect(result.omitted[3].is_test);

    // Edge case: when the very first file exceeds the cap, diff is empty and every file is omitted.
    try dir.writeFile(testing.io, .{ .sub_path = "a_small.txt", .data = "old1\nkeep\n" });
    const raw_first = try send(
        fixture,
        &runner,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"vcs/diff\"," ++
            "\"params\":{\"session\":\"s_1\",\"against\":\"HEAD\"}}",
    );
    defer testing.allocator.free(raw_first);
    const first_over = (try codec.decode(Reply, arena, raw_first, null)).result;
    try testing.expect(first_over.truncated);
    try testing.expectEqual(@as(usize, 0), first_over.diff.len);
    try testing.expectEqual(@as(usize, 0), first_over.files.len);
    try testing.expectEqual(@as(usize, 4), first_over.omitted.len);
    try testing.expectEqualStrings("b_big.txt", first_over.omitted[0].path);
    try testing.expectEqual(@as(i64, 10000), first_over.omitted[0].added);
}

// no reference test: git grep -n 'session/items' a0301b53d -- src (the reference does not serve it)
test "runner: session/items serves the page before a cursor and refuses a bad limit or cursor" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var runner = try fixture.open();
    defer runner.close();
    for ([_][]const u8{ "it_1", "it_2", "it_3" }) |id| {
        const event: protocol.Event = .{
            .session = "s_1",
            .turn = "t_1",
            .type = .@"item.completed",
            .at = "A",
            .item = id,
            .data = .{ .json = "{}" },
        };
        const item: protocol.Item = .{
            .id = id,
            .kind = .user_message,
            .status = .completed,
            .at = "A",
            .data = .{ .json = "{}" },
        };
        _ = try runner.writer.append(T0, event, item);
    }
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/items\",\"para" ++
        "ms\":{\"session\":\"s_1\",\"limit\":2}}");
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/items\",\"para" ++
        "ms\":{\"session\":\"s_1\",\"before\":\"2\"}}");
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/items\",\"para" ++
        "ms\":{\"session\":\"s_1\",\"limit\":201}}");
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"session/items\",\"para" ++
        "ms\":{\"session\":\"s_1\",\"before\":\"x\"}}");
    const lines = try fixture.take();
    defer testing.allocator.free(lines);
    const tail = "\",\"kind\":\"user_message\",\"status\":\"completed\",\"at\":\"A\",\"data\":{}}";
    const item_1 = "{\"id\":\"it_1" ++ tail;
    const item_2 = "{\"id\":\"it_2" ++ tail;
    const item_3 = "{\"id\":\"it_3" ++ tail;
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"items\":[" ++ item_2 ++ "," ++ item_3 ++
            "],\"next\":\"2\"}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"items\":[" ++ item_1 ++ "]}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":-32602," ++
            "\"message\":\"limit: 1 to 200\"," ++
            "\"data\":{\"kind\":\"invalid_params\",\"path\":\"limit\"}}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":4,\"error\":{\"code\":-32602,\"message\":\"before: a " ++
            "history_cursor or next value\"," ++
            "\"data\":{\"kind\":\"invalid_params\",\"path\":\"before\"}}}\n",
        lines,
    );
}

fn open_test_planner(
    arena: std.mem.Allocator,
    state_root: []const u8,
) !@import("../store/store.zig").Db {
    const store = @import("../store/store.zig");
    const path = try std.fs.path.joinZ(arena, &.{ state_root, "planner.db" });
    var refusal: store.Refusal = .{};
    return try store.open(.planner, path, .read_write, &refusal);
}

test "user request S2 A1: host prompt captures user message as verbatim said row" {
    const backlog = @import("../subagent/backlog.zig");
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var opts = fixture.options(fixture.root, null);
    opts.state_root = fixture.root;
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, opts);
    defer runner.close();

    const msg = "  Keep   leading spaces\nand newline verbatim  ";
    var line: std.Io.Writer.Allocating = .init(testing.allocator);
    defer line.deinit();
    try line.writer.writeAll(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":" ++
            "{\"session\":\"s_1\",\"input\":{\"text\":",
    );
    try codec.write_string(&line.writer, msg);
    try line.writer.writeAll("}}}");
    try runner.handle_line(line.written());

    // Captured immediately before stepping the turn / model call, with no helper call.
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var db = try open_test_planner(arena, fixture.root);
    defer db.close();
    const items = try backlog.list(db, arena, runner.backlog_project(), .all, backlog.LIST_MAX);
    try testing.expectEqual(@as(usize, 1), items.len);
    try testing.expectEqual(backlog.Kind.said, items[0].kind);
    try testing.expectEqual(backlog.State.open, items[0].state);
    try testing.expectEqualStrings(msg, items[0].text);
    try testing.expectEqualStrings("s_1", items[0].session);
    try testing.expectEqualStrings("", items[0].run);
}

test "user request S2 A2: user steer during a turn is captured as a said row" {
    const backlog = @import("../subagent/backlog.zig");
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var opts = fixture.options(fixture.root, null);
    opts.state_root = fixture.root;
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, opts);
    defer runner.close();

    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":" ++
        "{\"session\":\"s_1\",\"input\":{\"text\":\"first prompt\"}}}");
    try testing.expect(runner.busy());
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/start\"," ++
        "\"params\":{\"session\":\"s_1\",\"input\":{\"text\":\"mid-turn steer correction\"}," ++
        "\"mode\":\"steer\"}}");
    try run_turn(&runner);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var db = try open_test_planner(arena, fixture.root);
    defer db.close();
    const items = try backlog.list(db, arena, runner.backlog_project(), .all, backlog.LIST_MAX);
    try testing.expectEqual(@as(usize, 2), items.len);
    // backlog.list returns newest first.
    try testing.expectEqual(backlog.Kind.said, items[0].kind);
    try testing.expectEqualStrings("mid-turn steer correction", items[0].text);
    try testing.expectEqual(backlog.Kind.said, items[1].kind);
    try testing.expectEqualStrings("first prompt", items[1].text);
}

test "user request S2 A3: subagent session user message lands with subagent run and session" {
    const backlog = @import("../subagent/backlog.zig");
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var opts = fixture.options(fixture.root, null);
    opts.session = "yw_child_42";
    opts.subagent = true;
    opts.state_root = fixture.root;
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, opts);
    defer runner.close();

    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":" ++
        "{\"session\":\"yw_child_42\",\"input\":{\"text\":\"subagent direct user note\"}}}");

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var db = try open_test_planner(arena, fixture.root);
    defer db.close();
    const items = try backlog.list(db, arena, runner.backlog_project(), .all, backlog.LIST_MAX);
    try testing.expectEqual(@as(usize, 1), items.len);
    try testing.expectEqual(backlog.Kind.said, items[0].kind);
    try testing.expectEqualStrings("subagent direct user note", items[0].text);
    try testing.expectEqualStrings("yw_child_42", items[0].session);
    try testing.expectEqualStrings("yw_child_42", items[0].run);
}

test "user request S2 A5: main session restart prompt holds ledger block after runner kill" {
    const backlog = @import("../subagent/backlog.zig");
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var opts = fixture.options(fixture.root, null);
    opts.state_root = fixture.root;

    // Runner 1 receives a user message and dies mid-turn (simulated runner kill).
    {
        var r1 = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, opts);
        defer r1.close();
        try r1.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":" ++
            "{\"session\":\"s_1\",\"input\":{\"text\":\"Do not lose this across kill\"}}}");
        try testing.expect(r1.busy());
    }

    // Runner 2 restarts on the same session.db and state_root.
    var fake2: FakeAgent = .init(testing.allocator);
    defer fake2.deinit();
    var opts2 = fixture.options(fixture.root, null);
    opts2.agent = fake2.agent();
    opts2.state_root = fixture.root;
    var r2 = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, opts2);
    defer r2.close();

    try r2.handle_line("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/start\",\"params\":" ++
        "{\"session\":\"s_1\",\"input\":{\"text\":\"Continue after kill\"}}}");
    try run_turn(&r2);

    // FakeAgent echoes the prompt it received into last_text.
    try testing.expect(std.mem.find(u8, r2.last_text.items, backlog.BLOCK_HEAD) != null);
    try testing.expect(
        std.mem.find(u8, r2.last_text.items, "Do not lose this across kill") != null,
    );
    try testing.expect(std.mem.find(u8, r2.last_text.items, "Continue after kill") != null);
}

test "user request S2 A6: reopen db keeps >4KiB said row whole while block line is cut" {
    const backlog = @import("../subagent/backlog.zig");
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var opts = fixture.options(fixture.root, null);
    opts.state_root = fixture.root;

    const long_len = 5000;
    const long_msg = try testing.allocator.alloc(u8, long_len);
    defer testing.allocator.free(long_msg);
    @memset(long_msg, 'x');
    @memcpy(long_msg[0..12], "START_MARKER");
    @memcpy(long_msg[long_len - 10 ..], "END_MARKER");

    var project_key: []u8 = &.{};
    defer testing.allocator.free(project_key);
    {
        var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, opts);
        defer runner.close();
        project_key = try testing.allocator.dupe(u8, runner.backlog_project());

        var line: std.Io.Writer.Allocating = .init(testing.allocator);
        defer line.deinit();
        try line.writer.writeAll(
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":" ++
                "{\"session\":\"s_1\",\"input\":{\"text\":",
        );
        try codec.write_string(&line.writer, long_msg);
        try line.writer.writeAll("}}}");
        try runner.handle_line(line.written());
    }

    // Reopen planner.db fresh and verify full >4KiB verbatim row + bounded block line.
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var db = try open_test_planner(arena, fixture.root);
    defer db.close();
    const items = try backlog.list(db, arena, project_key, .all, backlog.LIST_MAX);
    try testing.expectEqual(@as(usize, 1), items.len);
    try testing.expectEqual(@as(usize, long_len), items[0].text.len);
    try testing.expectEqualStrings(long_msg, items[0].text);

    const block = try backlog.block_lines(db, arena, project_key);
    try testing.expect(std.mem.startsWith(u8, block, backlog.BLOCK_HEAD));
    try testing.expect(block.len <= backlog.BLOCK_BYTES_MAX);
    var lines_it = std.mem.splitScalar(u8, block, '\n');
    _ = lines_it.next(); // head
    const item_line = lines_it.next() orelse return error.TestUnexpectedResult;
    try testing.expect(item_line.len <= backlog.BLOCK_LINE_BYTES_MAX);
    try testing.expect(std.mem.endsWith(u8, item_line, "…"));
    try testing.expect(std.mem.find(u8, item_line, "START_MARKER") != null);
    try testing.expect(std.mem.find(u8, item_line, "END_MARKER") == null);
}

test "user request S2 A7: ymir-made user rows are not captured as said" {
    const backlog = @import("../subagent/backlog.zig");
    const subagent_db = @import("../subagent/db.zig");
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var opts = fixture.options(fixture.root, null);
    opts.state_root = fixture.root;
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, opts);
    defer runner.close();

    // 1. Agent-authored task prompt (subagent start) -> NOT captured.
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"agent task prompt\"}," ++
        "\"author\":{\"id\":\"agent\",\"name\":\"\",\"via\":\"agent\"}}}");
    try run_turn(&runner);

    // 2. Inter-session message -> NOT captured.
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"parent session msg\"}," ++
        "\"author\":{\"id\":\"s_parent\",\"name\":\"\",\"via\":\"session:s_parent\"}}}");
    try run_turn(&runner);

    // 3. Mail delivered as user turn -> NOT captured.
    runner.mail_hold = false;
    _ = try subagent_db.mail_send(runner.project_db, .{
        .event_kind = .notice,
        .sender = "ymir",
        .recipient = "sup:s_1",
        .text = "[ymir_subagent completed] done",
    }, T0);
    fixture.clock.advance_ns(std.time.ns_per_s);
    try runner.mail_watch();
    try testing.expect(runner.busy());
    try run_turn(&runner);

    // 4. Real user-authored message -> captured.
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"turn/start\",\"params\":" ++
        "{\"session\":\"s_1\",\"input\":{\"text\":\"only real user text\"}}}");
    try run_turn(&runner);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var db = try open_test_planner(arena, fixture.root);
    defer db.close();
    const items = try backlog.list(db, arena, runner.backlog_project(), .all, backlog.LIST_MAX);
    try testing.expectEqual(@as(usize, 1), items.len);
    try testing.expectEqual(backlog.Kind.said, items[0].kind);
    try testing.expectEqualStrings("only real user text", items[0].text);
}

test "runner: vcs/diff stats_only returns exact counts without patches or highlights" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();

    const run_git = struct {
        fn call(a: std.mem.Allocator, dir: []const u8, argv: []const []const u8) !void {
            var full: std.ArrayList([]const u8) = .empty;
            try full.appendSlice(a, &.{ "-C", dir });
            try full.appendSlice(a, argv);
            const r = try @import("safe_root").run_git(a, testing.io, .{ .args = full.items });
            try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
        }
    }.call;

    try run_git(arena, fixture.root, &.{ "init", "-q", "-b", "main" });
    try run_git(arena, fixture.root, &.{ "config", "user.email", "t@example.com" });
    try run_git(arena, fixture.root, &.{ "config", "user.name", "Test" });
    try fixture.tmp.dir.createDirPath(testing.io, "src");
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "src/app.zig", .data = "a\nb\n" });
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "src/del.zig", .data = "x\ny\nz\n" });
    try fixture.tmp.dir.writeFile(testing.io, .{
        .sub_path = "src/bin.dat",
        .data = "\x00\x01\x02",
    });
    try run_git(arena, fixture.root, &.{ "add", "." });
    try run_git(arena, fixture.root, &.{ "commit", "-q", "-m", "init" });

    // Subagent worktree with tracked edit + untracked text/test/binary files.
    const wt_dir = try std.fs.path.join(
        arena,
        &.{ fixture.root, ".ymir", "local", "worktrees", "yw_stats1" },
    );
    try fixture.tmp.dir.createDirPath(testing.io, ".ymir/local/worktrees");
    try run_git(arena, fixture.root, &.{ "worktree", "add", "-q", "-b", "ws1", wt_dir });
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = try std.fs.path.join(arena, &.{ wt_dir, "src", "app.zig" }),
        .data = "a\nb2\nc\nd\n",
    });
    try std.Io.Dir.cwd().deleteFile(
        testing.io,
        try std.fs.path.join(arena, &.{ wt_dir, "src", "del.zig" }),
    );
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = try std.fs.path.join(arena, &.{ wt_dir, "src", "bin.dat" }),
        .data = "\x00\xff\xfe\xfd",
    });
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = try std.fs.path.join(arena, &.{ wt_dir, "src", "new.zig" }),
        .data = "l1\nl2\n",
    });
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = try std.fs.path.join(arena, &.{ wt_dir, "src", "new_test.zig" }),
        .data = "t1\nt2\nt3\n",
    });
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = try std.fs.path.join(arena, &.{ wt_dir, "src", "untracked_bin.dat" }),
        .data = "abc\x00def",
    });

    var runner = try Runner.open(
        testing.allocator,
        testing.io,
        &fixture.out.writer,
        fixture.options(fixture.root, null),
    );
    defer runner.close();

    const run_module = @import("../subagent/run.zig");
    const subagents_db = @import("../subagent/db.zig");
    const r_own: run_module.Run = .{
        .id = "yw_stats1",
        .name = "ws1",
        .task = "edit",
        .worktree = true,
        .wt_path = wt_dir,
        .wt_base = "HEAD",
        .state = .running,
        .created_ms = T0,
    };
    try subagents_db.run_put(runner.project_db, testing.allocator, &r_own, "s_1", null);
    const gone_wt = try std.fs.path.join(
        arena,
        &.{ fixture.root, ".ymir", "local", "worktrees", "yw_stats_gone" },
    );
    const r_gone: run_module.Run = .{
        .id = "yw_stats_gone",
        .name = "gone",
        .task = "edit",
        .worktree = true,
        .wt_path = gone_wt,
        .wt_base = "HEAD",
        .state = .done,
        .created_ms = T0,
    };
    try subagents_db.run_put(runner.project_db, testing.allocator, &r_gone, "s_1", null);

    const Reply = struct { result: protocol.VcsDiffResult };
    const full_raw = try send(
        fixture,
        &runner,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"vcs/diff\"," ++
            "\"params\":{\"session\":\"s_1\",\"subagent\":\"yw_stats1\"}}",
    );
    defer testing.allocator.free(full_raw);
    const full = (try codec.decode(Reply, arena, full_raw, null)).result;

    const stats_raw = try send(
        fixture,
        &runner,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"vcs/diff\"," ++
            "\"params\":{\"session\":\"s_1\",\"subagent\":\"yw_stats1\",\"stats_only\":true}}",
    );
    defer testing.allocator.free(stats_raw);
    const stats_res = (try codec.decode(Reply, arena, stats_raw, null)).result;

    try testing.expect(full.diff.len > 0);
    try testing.expectEqualStrings("", stats_res.diff);
    try testing.expectEqual(full.shared, stats_res.shared);
    try testing.expectEqual(full.removed, stats_res.removed);
    try testing.expectEqualStrings(wt_dir, stats_res.worktree.?);

    const Totals = struct { add: i64 = 0, del: i64 = 0, test_add: i64 = 0, test_del: i64 = 0 };
    const sum_files = struct {
        fn of(list: []const protocol.VcsDiffFile) Totals {
            var t: Totals = .{};
            for (list) |f| {
                t.add += f.added;
                t.del += f.deleted;
                if (f.is_test) {
                    t.test_add += f.added;
                    t.test_del += f.deleted;
                }
            }
            return t;
        }
    }.of;
    for (stats_res.files) |f| {
        try testing.expectEqual(@as(usize, 0), f.spans.len);
        try testing.expect(!std.mem.eql(u8, f.path, "src/untracked_bin.dat"));
    }
    try testing.expectEqual(sum_files(full.files), sum_files(stats_res.files));
    try testing.expectEqual(
        Totals{ .add = 8, .del = 4, .test_add = 3, .test_del = 0 },
        sum_files(stats_res.files),
    );

    // Removed worktree returns removed=true identically under stats_only.
    const gone_raw = try send(
        fixture,
        &runner,
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"vcs/diff\"," ++
            "\"params\":{\"session\":\"s_1\",\"subagent\":\"yw_stats_gone\",\"stats_only\":true}}",
    );
    defer testing.allocator.free(gone_raw);
    const gone = (try codec.decode(Reply, arena, gone_raw, null)).result;
    try testing.expect(gone.removed);
    try testing.expectEqualStrings("", gone.diff);
}

test "runner: session_tree_cost subagent_cost_poll pushes throttled stats.updated" {
    const ymir_db = @import("../store/ymir_db.zig");
    const prices = @import("../spend/prices.zig");
    const ledger = @import("../spend/usage_ledger.zig");
    const run_module = @import("../subagent/run.zig");
    const subagents_db = @import("../subagent/db.zig");

    var home = try ymir_db.TestHome.init();
    defer home.deinit();
    var db = try home.open_db();
    defer db.close();
    var db_pricer: prices.DbPricer = .{ .db = db, .gpa = testing.allocator };

    const fixture = try Fixture.init();
    defer fixture.deinit();
    var opts = fixture.options(fixture.root, null);
    opts.ymir_db = db;
    opts.pricer = db_pricer.pricer();
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, opts);
    defer runner.close();

    // Active subagent run belonging to main session s_1.
    var sub: run_module.Run = .{
        .id = "yw_cost1",
        .name = "subagent-cost",
        .task = "work",
        .state = .running,
        .created_ms = T0,
    };
    try subagents_db.run_put(runner.project_db, testing.allocator, &sub, "s_1", null);

    // Record subagent turn 1 -> first poll emits stats.updated.
    try testing.expect(try ledger.record(db, .{
        .ts_ms = T0 + 100,
        .session_id = "yw_cost1",
        .root_session_id = "s_1",
        .run_id = "yw_cost1",
        .provider = "anthropic",
        .model = "claude",
        .model_calls = 1,
        .tokens = .{ .input = 1000, .output = 200 },
        .reported_cost_usd = 0.25,
        .dedupe_key = "sub-poll-1",
    }));
    try runner.subagent_cost_poll();
    const first = try fixture.take();
    defer testing.allocator.free(first);
    try testing.expectEqual(@as(usize, 1), count(first, "\"type\":\"stats.updated\""));
    try testing.expect(count(first, "\"subagents\":0.25,\"total\":0.25") == 1);

    // Record subagent turn 2 immediately (within SUBAGENT_COST_CHECK_MS): throttled, no emission.
    try testing.expect(try ledger.record(db, .{
        .ts_ms = T0 + 200,
        .session_id = "yw_cost1",
        .root_session_id = "s_1",
        .run_id = "yw_cost1",
        .provider = "anthropic",
        .model = "claude",
        .model_calls = 1,
        .tokens = .{ .input = 1000, .output = 200 },
        .reported_cost_usd = 0.50,
        .dedupe_key = "sub-poll-2",
    }));
    fixture.clock.advance_ns(1_000 * std.time.ns_per_ms);
    try runner.subagent_cost_poll();
    const throttled = try fixture.take();
    defer testing.allocator.free(throttled);
    try testing.expectEqual(@as(usize, 0), count(throttled, "\"type\":\"stats.updated\""));

    const poll_ns: u64 = @as(u64, @intCast(Runner.SUBAGENT_COST_CHECK_MS)) * std.time.ns_per_ms;
    // After SUBAGENT_COST_CHECK_MS, poll emits updated total (0.75).
    fixture.clock.advance_ns(poll_ns);
    try runner.subagent_cost_poll();
    const updated = try fixture.take();
    defer testing.allocator.free(updated);
    try testing.expectEqual(@as(usize, 1), count(updated, "\"type\":\"stats.updated\""));
    try testing.expect(count(updated, "\"subagents\":0.75,\"total\":0.75") == 1);

    // Another 5s with unchanged cost: no duplicate emission.
    fixture.clock.advance_ns(poll_ns);
    try runner.subagent_cost_poll();
    const unchanged = try fixture.take();
    defer testing.allocator.free(unchanged);
    try testing.expectEqual(@as(usize, 0), count(unchanged, "\"type\":\"stats.updated\""));

    // Once subagent finishes (terminal), no active subagents remain => no poll emission.
    sub.state = .done;
    try subagents_db.run_put(runner.project_db, testing.allocator, &sub, "s_1", null);
    try testing.expect(try ledger.record(db, .{
        .ts_ms = T0 + 15_000,
        .session_id = "yw_cost1",
        .root_session_id = "s_1",
        .run_id = "yw_cost1",
        .provider = "anthropic",
        .model = "claude",
        .model_calls = 1,
        .tokens = .{ .input = 1000, .output = 200 },
        .reported_cost_usd = 0.10,
        .dedupe_key = "sub-poll-3",
    }));
    fixture.clock.advance_ns(poll_ns);
    try runner.subagent_cost_poll();
    const after_done = try fixture.take();
    defer testing.allocator.free(after_done);
    try testing.expectEqual(@as(usize, 0), count(after_done, "\"type\":\"stats.updated\""));
}

// no reference test: background offload for vcs/diff and usage.summary is a Zig extension
test "runner: vcs/diff and usage_summary offload keeps lightweight RPCs responsive" {
    const ledger = @import("../spend/usage_ledger.zig");
    const prices = @import("../spend/prices.zig");
    const store = @import("../store/store.zig");
    const RpcWakes = struct {
        count: std.atomic.Value(u32) = .init(0),
        fn wake(context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            _ = self.count.fetchAdd(1, .release);
        }
    };
    const run_git = struct {
        fn call(a: std.mem.Allocator, dir: []const u8, argv: []const []const u8) !void {
            var full: std.ArrayList([]const u8) = .empty;
            try full.appendSlice(a, &.{ "-C", dir });
            try full.appendSlice(a, argv);
            const r = try @import("safe_root").run_git(a, testing.io, .{ .args = full.items });
            try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
        }
    }.call;

    const fixture = try Fixture.init();
    defer fixture.deinit();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();

    try run_git(arena, fixture.root, &.{ "init", "-q", "-b", "main" });
    try run_git(arena, fixture.root, &.{ "config", "user.email", "t@example.com" });
    try run_git(arena, fixture.root, &.{ "config", "user.name", "t" });
    try fixture.tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "a.zig", .data = "const a: u32 = 1;\n" },
    );
    try run_git(arena, fixture.root, &.{ "add", "a.zig" });
    try run_git(arena, fixture.root, &.{ "commit", "-q", "-m", "init" });
    try fixture.tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "a.zig", .data = "const a: u32 = 2;\n" },
    );

    var refusal: store.Refusal = .{};
    var db = try store.open(.ymir, ":memory:", .read_write, &refusal);
    defer db.close();
    var db_pricer: prices.DbPricer = .{ .db = db, .gpa = testing.allocator };
    try testing.expect(try ledger.record(db, .{
        .ts_ms = 1_700_000_000_000,
        .session_id = "s_1",
        .root_session_id = "s_1",
        .project_id = fixture.root,
        .provider = "anthropic",
        .model = "claude-test",
        .model_calls = 1,
        .tokens = .{ .input = 100, .output = 25 },
        .reported_cost_usd = 0.02,
        .dedupe_key = "offload-sum-1",
    }));

    var options = fixture.options(fixture.root, null);
    options.ymir_db = db;
    options.pricer = db_pricer.pricer();
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    defer runner.close();
    var wakes: RpcWakes = .{};
    runner.rpc_wake = .{ .context = &wakes, .function = RpcWakes.wake };

    // Full vcs/diff (stats_only=false) and x-ymir/usage.summary offload off handle_line.
    const diff_req = try send(
        fixture,
        &runner,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"vcs/diff\"," ++
            "\"params\":{\"session\":\"s_1\",\"against\":\"HEAD\"}}",
    );
    defer testing.allocator.free(diff_req);
    try testing.expectEqual(@as(usize, 0), count(diff_req, "\"id\":1,"));

    const sum_req = try send(
        fixture,
        &runner,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"x-ymir/usage.summary\"," ++
            "\"params\":{\"session\":\"s_1\",\"scope\":\"session\"," ++
            "\"window\":\"all\",\"group_by\":\"model\"}}",
    );
    defer testing.allocator.free(sum_req);
    try testing.expectEqual(@as(usize, 0), count(sum_req, "\"id\":2,"));

    // Lightweight RPCs reply immediately while offloaded jobs run on background subagents.
    const quick = try send(
        fixture,
        &runner,
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"queue/list\",\"params\":{\"session\":\"s_1\"}}",
    );
    defer testing.allocator.free(quick);
    try testing.expectEqual(@as(usize, 1), count(quick, "\"id\":3,\"result\""));

    // stats_only vcs/diff also remains lightweight inline.
    const stats = try send(
        fixture,
        &runner,
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"vcs/diff\"," ++
            "\"params\":{\"session\":\"s_1\",\"against\":\"HEAD\",\"stats_only\":true}}",
    );
    defer testing.allocator.free(stats);
    try testing.expectEqual(@as(usize, 1), count(stats, "\"id\":4,\"result\""));

    // Poll until both offloaded jobs complete and wake the loop.
    var got_diff = false;
    var got_sum = false;
    for (0..500) |_| {
        try runner.rpc_poll();
        const chunk = try fixture.take();
        defer testing.allocator.free(chunk);
        if (count(chunk, "\"id\":1,\"result\"") == 1) {
            try testing.expect(count(chunk, "const a: u32 = 2;") == 1);
            got_diff = true;
        }
        if (count(chunk, "\"id\":2,\"result\"") == 1) {
            try testing.expect(count(chunk, "\"input_tokens\":100") >= 1);
            try testing.expect(count(chunk, "\"output_tokens\":25") >= 1);
            got_sum = true;
        }
        if (got_diff and got_sum) break;
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    try testing.expect(got_diff);
    try testing.expect(got_sum);
    try testing.expect(wakes.count.load(.acquire) >= 2);
}

// no reference test: runner background offload clean shutdown with in-flight jobs
test "runner: vcs/diff and usage_summary close joins in-flight and queued jobs cleanly" {
    const store = @import("../store/store.zig");
    const NoopWake = struct {
        fn wake(_: ?*anyopaque) void {}
    };
    const run_git = struct {
        fn call(a: std.mem.Allocator, dir: []const u8, argv: []const []const u8) !void {
            var full: std.ArrayList([]const u8) = .empty;
            try full.appendSlice(a, &.{ "-C", dir });
            try full.appendSlice(a, argv);
            const r = try @import("safe_root").run_git(a, testing.io, .{ .args = full.items });
            try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
        }
    }.call;

    const fixture = try Fixture.init();
    defer fixture.deinit();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();

    try run_git(arena, fixture.root, &.{ "init", "-q", "-b", "main" });
    try run_git(arena, fixture.root, &.{ "config", "user.email", "t@example.com" });
    try run_git(arena, fixture.root, &.{ "config", "user.name", "t" });
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "f.txt", .data = "hello\n" });
    try run_git(arena, fixture.root, &.{ "add", "f.txt" });
    try run_git(arena, fixture.root, &.{ "commit", "-q", "-m", "init" });
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "f.txt", .data = "world\n" });

    var refusal: store.Refusal = .{};
    var db = try store.open(.ymir, ":memory:", .read_write, &refusal);
    defer db.close();

    var options = fixture.options(fixture.root, null);
    options.ymir_db = db;
    var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
    runner.rpc_wake = .{ .context = null, .function = NoopWake.wake };

    // Submit 3 jobs (fills 2 active slots + 1 pending queue entry), then close immediately.
    const r1 = try send(
        fixture,
        &runner,
        "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"vcs/diff\"," ++
            "\"params\":{\"session\":\"s_1\",\"against\":\"HEAD\"}}",
    );
    defer testing.allocator.free(r1);
    const r2 = try send(
        fixture,
        &runner,
        "{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"vcs/diff\"," ++
            "\"params\":{\"session\":\"s_1\",\"against\":\"HEAD\"}}",
    );
    defer testing.allocator.free(r2);
    const r3 = try send(
        fixture,
        &runner,
        "{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"x-ymir/usage.summary\"," ++
            "\"params\":{\"session\":\"s_1\",\"scope\":\"session\"," ++
            "\"window\":\"all\",\"group_by\":\"model\"}}",
    );
    defer testing.allocator.free(r3);

    // Close without polling: must cancel, join all subagent threads, and leak zero memory.
    runner.close();
}

test "runner H36: message_end transfers streamed text without double copy or leak" {
    // Case 1: exact streamed match transfers buffer ownership directly into last_text.
    {
        const fixture = try Fixture.init();
        defer fixture.deinit();
        const outputs = [_]agent_seam.Output{
            .message_start,
            .{ .delta = "alpha " },
            .{ .delta = "beta " },
            .{ .delta = "gamma" },
            .{ .message_end = "alpha beta gamma" },
            .done,
        };
        var script_agent: ScriptCallsAgent = .{
            .fake = &fixture.fake,
            .outputs = &outputs,
            .clock = &fixture.clock,
            .step_ns = 10 * std.time.ns_per_ms,
        };
        var options = fixture.options(fixture.root, null);
        options.agent = script_agent.agent();
        var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
        defer runner.close();
        try runner.handle_line(
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\"," ++
                "\"params\":{\"session\":\"s_1\",\"input\":{\"text\":\"go\"}}}",
        );
        try run_turn(&runner);
        const lines = try fixture.take();
        defer testing.allocator.free(lines);
        try testing.expectEqualStrings("alpha beta gamma", runner.last_text.items);
        try testing.expectEqual(@as(usize, 0), runner.message_text.items.len);
        try testing.expect(std.mem.find(u8, lines, "\"text\":\"alpha beta gamma\"") != null);
    }

    // Case 2: divergent message_end text updates last_text and publishes final override.
    {
        const fixture = try Fixture.init();
        defer fixture.deinit();
        const outputs = [_]agent_seam.Output{
            .message_start,
            .{ .delta = "draft" },
            .{ .message_end = "final override text" },
            .done,
        };
        var script_agent: ScriptCallsAgent = .{
            .fake = &fixture.fake,
            .outputs = &outputs,
            .clock = &fixture.clock,
            .step_ns = 10 * std.time.ns_per_ms,
        };
        var options = fixture.options(fixture.root, null);
        options.agent = script_agent.agent();
        var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
        defer runner.close();
        try runner.handle_line(
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/start\"," ++
                "\"params\":{\"session\":\"s_1\",\"input\":{\"text\":\"go\"}}}",
        );
        try run_turn(&runner);
        const lines = try fixture.take();
        defer testing.allocator.free(lines);
        try testing.expectEqualStrings("final override text", runner.last_text.items);
        try testing.expectEqual(@as(usize, 0), runner.message_text.items.len);
        try testing.expect(std.mem.find(u8, lines, "\"text\":\"final override text\"") != null);
    }
}

test "runner H26: stream highlights skip plain text and closed-fence trailing prose" {
    var highlighter: highlight.Highlighter = .init(testing.allocator, testing.io, null);
    defer highlighter.deinit();

    // Case 1: plain prose deltas never emit item.updated highlight passes.
    {
        const fixture = try Fixture.init();
        defer fixture.deinit();
        const outputs = [_]agent_seam.Output{
            .message_start,
            .{ .delta = "Plain sentence one. " },
            .{ .delta = "Plain sentence two. " },
            .{ .delta = "Plain sentence three. " },
            .{ .delta = "Plain sentence four." },
            .{ .message_end = "Plain sentence one. Plain sentence two. " ++
                "Plain sentence three. Plain sentence four." },
            .done,
        };
        var script_agent: ScriptCallsAgent = .{
            .fake = &fixture.fake,
            .outputs = &outputs,
            .clock = &fixture.clock,
            .step_ns = 120 * std.time.ns_per_ms,
        };
        var options = fixture.options(fixture.root, null);
        options.agent = script_agent.agent();
        options.highlighter = &highlighter;
        var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
        defer runner.close();
        try runner.handle_line(
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\"," ++
                "\"params\":{\"session\":\"s_1\",\"input\":{\"text\":\"go\"}}}",
        );
        try run_turn(&runner);
        const lines = try fixture.take();
        defer testing.allocator.free(lines);
        try testing.expectEqual(@as(usize, 0), count(lines, "\"type\":\"item.updated\""));
        try testing.expectEqual(@as(usize, 0), count(lines, "\"x-ymir/highlight\""));
    }

    // Case 2: closed code block stops redundant re-highlights during trailing plain prose,
    // then resumes when a second fenced block opens.
    {
        const fixture = try Fixture.init();
        defer fixture.deinit();
        const outputs = [_]agent_seam.Output{
            .message_start,
            .{ .delta = "```lua\nlocal a = 1\n```\n" },
            .{ .delta = "Trailing prose 1. " },
            .{ .delta = "Trailing prose 2. " },
            .{ .delta = "Trailing prose 3.\n" },
            .{ .delta = "```lua\nlocal b = 2\n```\n" },
            .{ .message_end = "```lua\nlocal a = 1\n```\n" ++
                "Trailing prose 1. Trailing prose 2. Trailing prose 3.\n" ++
                "```lua\nlocal b = 2\n```\n" },
            .done,
        };
        var script_agent: ScriptCallsAgent = .{
            .fake = &fixture.fake,
            .outputs = &outputs,
            .clock = &fixture.clock,
            .step_ns = 120 * std.time.ns_per_ms,
        };
        var options = fixture.options(fixture.root, null);
        options.agent = script_agent.agent();
        options.highlighter = &highlighter;
        var runner = try Runner.open(testing.allocator, testing.io, &fixture.out.writer, options);
        defer runner.close();
        try runner.handle_line(
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/start\"," ++
                "\"params\":{\"session\":\"s_1\",\"input\":{\"text\":\"go\"}}}",
        );
        try run_turn(&runner);
        const lines = try fixture.take();
        defer testing.allocator.free(lines);
        // Exactly 2 streaming updates: first closed block and second block (0 for trailing prose).
        try testing.expectEqual(@as(usize, 2), count(lines, "\"type\":\"item.updated\""));
        // Final item.completed carries highlights covering both fenced blocks.
        try testing.expectEqual(@as(usize, 3), count(lines, "\"x-ymir/highlight\""));
    }
}

test "runner: vcs/status returns git branch for a repo session" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();

    const run_git = struct {
        fn call(a: std.mem.Allocator, dir: []const u8, argv: []const []const u8) !void {
            var full: std.ArrayList([]const u8) = .empty;
            try full.appendSlice(a, &.{ "-C", dir });
            try full.appendSlice(a, argv);
            const r = try @import("safe_root").run_git(a, testing.io, .{ .args = full.items });
            try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
        }
    }.call;

    try run_git(arena, fixture.root, &.{ "init", "-q", "-b", "feat/tui-u2" });
    try run_git(arena, fixture.root, &.{ "config", "user.email", "t@example.com" });
    try run_git(arena, fixture.root, &.{ "config", "user.name", "Test" });
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "README.md", .data = "hi\n" });
    try run_git(arena, fixture.root, &.{ "add", "README.md" });
    try run_git(arena, fixture.root, &.{ "commit", "-q", "-m", "init" });

    var runner = try Runner.open(
        testing.allocator,
        testing.io,
        &fixture.out.writer,
        fixture.options(fixture.root, null),
    );
    defer runner.close();

    const Reply = struct { result: protocol.VcsStatusResult };
    const raw = try send(
        fixture,
        &runner,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"vcs/status\",\"params\":{\"session\":\"s_1\"}}",
    );
    defer testing.allocator.free(raw);
    const res = (try codec.decode(Reply, arena, raw, null)).result;
    try testing.expectEqual(protocol.VcsKind.git, res.kind);
    try testing.expectEqualStrings("feat/tui-u2", res.branch);
}

test "runner: layered settings JSON <-> DB live sync on write and external disk edit" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const io = testing.io;
    const files_mod = @import("../settings/files.zig");
    const sandbox_admission = @import("../sandbox/admission.zig");
    const sqlite = @import("../store/sqlite.zig");

    try fixture.tmp.dir.createDirPath(io, "home/.ymir");
    try fixture.tmp.dir.createDirPath(io, ".ymir/local");
    const global_path = try std.fs.path.join(
        arena,
        &.{ fixture.root, "home", ".ymir", "settings.json" },
    );
    const shared_path = try std.fs.path.join(arena, &.{ fixture.root, ".ymir", "settings.json" });
    const local_path = try std.fs.path.join(
        arena,
        &.{ fixture.root, ".ymir", "local", "settings.json" },
    );
    const session_path = try std.fs.path.join(
        arena,
        &.{ fixture.root, ".ymir", "local", "s_1.json" },
    );

    // Seed global settings with an unknown key to verify write preservation.
    try fixture.tmp.dir.writeFile(io, .{
        .sub_path = "home/.ymir/settings.json",
        .data = "{\"custom_unknown\":42}",
    });

    const settings_files: files_mod.Files = .{
        .global = global_path,
        .shared = shared_path,
        .local = local_path,
        .session = session_path,
    };

    const roots: PolicyGate.Roots = .{ .workspace = fixture.root, .project = fixture.root };
    const loaded0 = try files_mod.load(arena, io, std.Io.Dir.cwd(), settings_files);
    const initial_policy = try PolicyGate.load_settings(
        testing.allocator,
        &loaded0.stack,
        roots,
        null,
        .main,
        null,
    );
    var gate = PolicyGate.init(testing.allocator, io, initial_policy, .main, fixture.clock.clock());
    defer gate.deinit();
    gate.roots = roots;

    var sandbox_setting: sandbox_admission.Setting = .{
        .gpa = testing.allocator,
        .io = io,
        .files = settings_files,
        .stamps = loaded0.stamps,
        .level_now = .off,
    };

    var opts = fixture.options(fixture.root, null);
    opts.settings_files = settings_files;
    opts.state_db_named = true;
    opts.policy = gate.policy_sink();

    var runner = try Runner.open(testing.allocator, io, &fixture.out.writer, opts);
    defer runner.close();

    // Initially BOTH policy and sandbox are OFF in live gate, sandbox switch, and session.db.
    try testing.expect(!gate.is_enabled());
    try testing.expect(!sandbox_setting.on());

    const read_db_setting = struct {
        fn get(a: std.mem.Allocator, db_file: [:0]const u8, key: []const u8) !?[]const u8 {
            var db = try sqlite.Db.open(db_file, .read_only);
            defer db.close();
            var stmt = try db.prepare("SELECT value FROM setting WHERE key = ?1");
            defer stmt.finalize();
            try stmt.bind_text(1, key);
            if (!try stmt.step()) return null;
            return try a.dupe(u8, stmt.column_text(0));
        }
    }.get;

    const db_file = try fixture.db_path();
    defer testing.allocator.free(db_file);
    try testing.expectEqualStrings(
        "\"off\"",
        (try read_db_setting(arena, db_file, "policy_enabled")).?,
    );
    try testing.expectEqualStrings("\"off\"", (try read_db_setting(arena, db_file, "sandbox")).?);
    try testing.expectEqualStrings(
        "\"ask\"",
        (try read_db_setting(arena, db_file, "policy_default")).?,
    );

    // 1. settings/write to global updates JSON (preserving unknown keys) + live gate + DB.
    const write_global = try send(
        fixture,
        &runner,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"settings/write\",\"params\":" ++
            "{\"session\":\"s_1\",\"scope\":\"global\",\"values\":" ++
            "{\"policy_enabled\":\"on\",\"policy_default\":\"deny\"," ++
            "\"policy\":{\"deny_cmds\":[\"rm *\"]}}}}",
    );
    defer testing.allocator.free(write_global);
    try testing.expect(std.mem.find(u8, write_global, "\"error\"") == null);

    const global_disk = try fixture.tmp.dir.readFileAlloc(
        io,
        "home/.ymir/settings.json",
        arena,
        .limited(4096),
    );
    try testing.expect(std.mem.find(u8, global_disk, "\"custom_unknown\": 42") != null);
    try testing.expect(std.mem.find(u8, global_disk, "\"policy_enabled\": \"on\"") != null);
    try testing.expect(gate.is_enabled());
    try testing.expect(gate.agent_gate().check(.{
        .id = "g1",
        .name = "bash",
        .args = "{\"command\":\"rm -rf foo\"}",
    }) == .deny);
    try testing.expectEqualStrings(
        "\"on\"",
        (try read_db_setting(arena, db_file, "policy_enabled")).?,
    );
    try testing.expectEqualStrings(
        "\"deny\"",
        (try read_db_setting(arena, db_file, "policy_default")).?,
    );
    try testing.expectEqualStrings("\"off\"", (try read_db_setting(arena, db_file, "sandbox")).?);
    // 2. External actor edits <project>/.ymir/local/settings.json: enable sandbox, disable policy.
    try fixture.tmp.dir.writeFile(io, .{
        .sub_path = ".ymir/local/settings.json",
        .data = "{\"sandbox\":\"on\",\"sandbox_level\":\"guarded\",\"policy_enabled\":\"off\"}",
    });

    // Next settings/read automatically detects disk edit and reloads live state + DB.
    const read_after_edit = try send(
        fixture,
        &runner,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"settings/read\"," ++
            "\"params\":{\"session\":\"s_1\"}}",
    );
    defer testing.allocator.free(read_after_edit);
    try testing.expect(!gate.is_enabled());
    try testing.expect(sandbox_setting.on());
    try testing.expectEqual(@import("../sandbox/level.zig").Level.guarded, sandbox_setting.level());
    try testing.expectEqualStrings(
        "\"off\"",
        (try read_db_setting(arena, db_file, "policy_enabled")).?,
    );
    try testing.expectEqualStrings("\"on\"", (try read_db_setting(arena, db_file, "sandbox")).?);
    try testing.expectEqualStrings(
        "\"guarded\"",
        (try read_db_setting(arena, db_file, "sandbox_level")).?,
    );

    // 3. External actor edits local JSON back to policy_enabled=on -> turn/start reloads it.
    try fixture.tmp.dir.writeFile(io, .{
        .sub_path = ".ymir/local/settings.json",
        .data = "{\"sandbox\":\"off\",\"policy_enabled\":\"on\"," ++
            "\"policy\":{\"deny_cmds\":[\"curl *\"]}}",
    });
    try start_turn(&runner, 3);
    try testing.expect(gate.is_enabled());
    try testing.expect(!sandbox_setting.on());
    try testing.expect(gate.agent_gate().check(.{
        .id = "g2",
        .name = "bash",
        .args = "{\"command\":\"curl https://example.com\"}",
    }) == .deny);
    try testing.expectEqualStrings(
        "\"on\"",
        (try read_db_setting(arena, db_file, "policy_enabled")).?,
    );
    try testing.expectEqualStrings("\"off\"", (try read_db_setting(arena, db_file, "sandbox")).?);
}

test "runner: live tool_args_delta opens pending tool_call before execution" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const outputs = [_]agent_seam.Output{
        .{ .tool_args_delta = .{
            .call_id = "c1",
            .name = "raw_edit",
            .offset = 0,
            .text = "{\"path\":\"a.zig\",",
        } },
        .{ .tool_args_delta = .{
            .call_id = "c1",
            .name = "raw_edit",
            .offset = 16,
            .text = "\"replace\":\"ok\"}",
        } },
        .{ .tool_start = .{
            .call_id = "c1",
            .name = "edit",
            .args = "{\"path\":\"a.zig\",\"replace\":\"ok\"}",
            .pending = false,
        } },
        .{ .tool_end = .{ .call_id = "c1", .output = "done" } },
    };
    var script: ScriptCallsAgent = .{ .fake = &fixture.fake, .outputs = &outputs };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var options = fixture.options(fixture.root, null);
    options.agent = script.agent();
    var runner = try Runner.open(testing.allocator, testing.io, &out.writer, options);
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"go\"}}}");
    var steps: u32 = 0;
    while (runner.wants_step()) : (steps += 1) {
        if (steps >= STEPS_MAX) return error.TestUnexpectedResult;
        try runner.step();
    }
    const text = out.written();
    try testing.expect(std.mem.find(u8, text, "\"offset\":0") != null);
    try testing.expect(std.mem.find(u8, text, "\"offset\":16") != null);
    try testing.expect(std.mem.find(u8, text, "\"tool\":\"edit\"") != null);
    try testing.expect(std.mem.find(u8, text, "\"type\":\"item.completed\"") != null);
}

test "runner: live tool_args_delta closes message cleanly on abort before fallback" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const outputs = [_]agent_seam.Output{
        .{ .tool_args_delta = .{
            .call_id = "c1",
            .name = "bash",
            .offset = 0,
            .text = "{\"command\":\"ls\"}",
        } },
        .{ .tool_end = .{
            .call_id = "c1",
            .output = "cancelled",
            .is_error = true,
            .closes_message = true,
        } },
        .message_start,
        .{ .delta = "fallback answer" },
        .{ .message_end = "fallback answer" },
    };
    var script: ScriptCallsAgent = .{ .fake = &fixture.fake, .outputs = &outputs };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var options = fixture.options(fixture.root, null);
    options.agent = script.agent();
    var runner = try Runner.open(testing.allocator, testing.io, &out.writer, options);
    defer runner.close();
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":{" ++
        "\"session\":\"s_1\",\"input\":{\"text\":\"go\"}}}");
    var steps: u32 = 0;
    while (runner.wants_step()) : (steps += 1) {
        if (steps >= STEPS_MAX) return error.TestUnexpectedResult;
        try runner.step();
    }
    const text = out.written();
    const agent_started = std.mem.find(u8, text, "\"kind\":\"agent_message\"") orelse
        return error.TestUnexpectedResult;
    const tool_started = std.mem.find(u8, text, "\"kind\":\"tool_call\"") orelse
        return error.TestUnexpectedResult;
    try testing.expect(agent_started < tool_started);
    try testing.expect(std.mem.find(u8, text, "fallback answer") != null);
}
