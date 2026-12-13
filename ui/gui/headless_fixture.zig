//! The fixture of a headless script (`--fixture FILE`): the host's state the script starts from,
//! as the wire lines a host sends, one message per line. A builder writes the file
//! (`tools/gate/headless_fixture.zig`). Each line is an event or a server request of the shared
//! schema, decoded with the client's decoder; the runner keeps it for its session, which the
//! sidebar lists and whose timeline replays the lines when it opens. A reply, a message this
//! client does not know and a line of no session are errors at load: no line is dropped.

const std = @import("std");
const ymir_client = @import("ymir_client");

const Allocator = std.mem.Allocator;
const Message = ymir_client.Message;
const wire = ymir_client.wire;

/// The largest fixture file.
pub const FILE_BYTES_MAX = 64 << 20;
/// The most lines of one fixture file.
pub const LINES_MAX = 1_000_000;
/// The largest sibling `host.json` file.
pub const HOST_BYTES_MAX = 16 << 20;

pub const Error = error{ OutOfMemory, BadMessage, Reply, UnknownMessage, NoSession };

/// One root session's `subagents/list` reply (`wire.SubagentsListResult` keyed by session).
pub const SessionSubagents = struct {
    session: []const u8,
    subagents: []const wire.SubagentInfo = &.{},
};

/// One subagent session's `session/read` and `subscribe` replay data.
pub const SubagentSession = struct {
    session: []const u8,
    title: []const u8 = "",
    settings: []const wire.SettingValue = &.{},
    /// Wire JSON-RPC event lines for the subagent's timeline (`decode_line` format).
    lines: []const []const u8 = &.{},
    /// When true, `subscribe` fails with `not_found` so the tab shows its missing state.
    missing: bool = false,
};

/// One subagent's `vcs/diff` reply (`wire.VcsDiffResult` keyed by subagent session id).
pub const SubagentDiffReply = struct {
    subagent: []const u8,
    result: wire.VcsDiffResult,
};

/// Sibling `host.json` beside `--fixture FILE`: scripted replies for subagent and planner host
/// queries, using the wire structs from `server/src/wire/protocol.zig` / `ui/client/wire.zig`.
pub const HostState = struct {
    subagents_list: []const SessionSubagents = &.{},
    plan_read: wire.PlanReadResult = .{},
    subagent_sessions: []const SubagentSession = &.{},
    subagent_diffs: []const SubagentDiffReply = &.{},
    cleanup_plan: []const wire.XSubagentCleanupPlanItem = &.{},
    /// When set, `subagents/set_model` refuses with this error text instead of applying.
    set_model_error: []const u8 = "",
    /// When set, `subagents/resume` refuses with this error text instead of resuming.
    resume_error: []const u8 = "",
    /// When true, the scripted run starts with an empty provider list (`providers_none() == true`).
    first_run: bool = false,
};
/// Parses a `host.json` payload into `HostState`. Caller owns the returned `std.json.Parsed`.
pub fn parse_host_state(
    gpa: Allocator,
    bytes: []const u8,
) (Allocator.Error || error{BadHostState})!std.json.Parsed(HostState) {
    return std.json.parseFromSlice(HostState, gpa, bytes, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = false,
    }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.BadHostState,
    };
}

/// One line of a fixture: the session it is for and its message.
pub const Line = struct {
    session: []const u8,
    message: Message,
};

/// Decodes one line. On `error.UnknownMessage`, `unknown` gets the method or the event type.
pub fn decode_line(arena: Allocator, line: []const u8, unknown: *[]const u8) Error!Line {
    const decoded = try ymir_client.client.decode_message(arena, line);
    const message = decoded orelse return error.Reply;
    const session = switch (message) {
        .event => |event| event.session,
        .request => |request| request.request.session,
        .host_closing => "",
        .unknown => |name| {
            unknown.* = name;
            return error.UnknownMessage;
        },
    };
    if (session.len == 0) return error.NoSession;
    return .{ .session = session, .message = message };
}

test "headless fixture: an event and a server request are lines of their session" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var unknown: []const u8 = "";
    const event = try decode_line(arena,
        \\{"jsonrpc":"2.0","method":"event","params":{"seq":1,"session":"aaa","type":"session.updated","at":"2026-01-01T10:00:00.001Z","data":{"title":"alpha one"}}}
    , &unknown);
    try std.testing.expectEqualStrings("aaa", event.session);
    try std.testing.expectEqual(.@"session.updated", event.message.event.type);
    const request = try decode_line(arena,
        \\{"jsonrpc":"2.0","id":"h_7","method":"request/approval","params":{"request":"r1","session":"bbb","kind":"command","reason":"rm","available_decisions":["once","deny"]}}
    , &unknown);
    try std.testing.expectEqualStrings("bbb", request.session);
    try std.testing.expectEqual(.@"request/approval", request.message.request.method);
}

test "headless fixture: a reply, an unknown message and a line of no session are errors" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var unknown: []const u8 = "";
    try std.testing.expectError(error.Reply, decode_line(arena,
        \\{"jsonrpc":"2.0","id":3,"result":{"sessions":[]}}
    , &unknown));
    // A fixture-only event type is not in the shared schema.
    try std.testing.expectError(error.UnknownMessage, decode_line(arena,
        \\{"jsonrpc":"2.0","method":"event","params":{"session":"aaa","type":"x-fixture/project","data":{}}}
    , &unknown));
    try std.testing.expectEqualStrings("x-fixture/project", unknown);
    try std.testing.expectError(error.UnknownMessage, decode_line(arena,
        \\{"jsonrpc":"2.0","method":"project/sessions","params":{}}
    , &unknown));
    try std.testing.expectEqualStrings("project/sessions", unknown);
    try std.testing.expectError(error.NoSession, decode_line(arena,
        \\{"jsonrpc":"2.0","method":"event","params":{"session":"","type":"turn.started","data":{}}}
    , &unknown));
    try std.testing.expectError(error.BadMessage, decode_line(arena, "not json", &unknown));
}

// no reference test: host.json is the Zig scripted host's own input;
//   git grep -i host.json a0301b53d -- src finds no fixture of it.
test "headless fixture: host.json decodes subagents, plans, sessions, diffs, cleanup" {
    const raw =
        \\{
        \\  "subagents_list": [{
        \\    "session": "main",
        \\    "subagents": [{
        \\      "session": "yw_1",
        \\      "state": "running",
        \\      "name": "lexer",
        \\      "agent": "subagent",
        \\      "role": "subagent",
        \\      "plan": 1,
        \\      "step": 2,
        \\      "diff_add": 4,
        \\      "diff_del": 2,
        \\      "diff_files": 1,
        \\      "diff_ready": true,
        \\      "plan_summary": {"id": 1, "title": "Port", "state": "open",
        \\        "steps_total": 3, "steps_done": 1}
        \\    }]
        \\  }],
        \\  "plan_read": {
        \\    "plans": [{
        \\      "id": 1,
        \\      "title": "Port the parser",
        \\      "state": "open",
        \\      "steps": [
        \\        {"step": 1, "title": "Read", "state": "done", "subagent": "main"},
        \\        {"step": 2, "title": "Write", "state": "active", "subagent": "yw_1"}
        \\      ]
        \\    }]
        \\  },
        \\  "subagent_sessions": [{
        \\    "session": "yw_1",
        \\    "title": "lexer",
        \\    "settings": [{"key": "x-ymir/state", "value": {"display_title": "Write the lexer"}}],
        \\    "lines": ["{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{}}"]
        \\  }],
        \\  "subagent_diffs": [{
        \\    "subagent": "yw_1",
        \\    "result": {"diff": "", "worktree": "/tmp/wt", "base": "main", "shared": false}
        \\  }],
        \\  "cleanup_plan": [{"run_id": "yw_1", "path": "/tmp/wt", "branch": "b1"}]
        \\}
    ;
    var parsed = try parse_host_state(std.testing.allocator, raw);
    defer parsed.deinit();
    const state = parsed.value;
    try std.testing.expectEqual(@as(usize, 1), state.subagents_list.len);
    try std.testing.expectEqualStrings("main", state.subagents_list[0].session);
    try std.testing.expectEqualStrings("yw_1", state.subagents_list[0].subagents[0].session);
    try std.testing.expectEqual(@as(i64, 4), state.subagents_list[0].subagents[0].diff_add);
    try std.testing.expectEqual(@as(usize, 1), state.plan_read.plans.len);
    try std.testing.expectEqual(@as(usize, 2), state.plan_read.plans[0].steps.len);
    try std.testing.expectEqual(@as(usize, 1), state.subagent_sessions.len);
    try std.testing.expectEqual(@as(usize, 1), state.subagent_diffs.len);
    try std.testing.expectEqualStrings("main", state.subagent_diffs[0].result.base.?);
    try std.testing.expectEqual(@as(usize, 1), state.cleanup_plan.len);
    try std.testing.expectEqualStrings("b1", state.cleanup_plan[0].branch);
}

// no reference test: host.json is the Zig scripted host's own input;
//   git grep -i host.json a0301b53d -- src finds no fixture of it.
test "headless fixture: host.json rejects unknown fields and bad json" {
    try std.testing.expectError(
        error.BadHostState,
        parse_host_state(std.testing.allocator, "{\"unknown_field\":1}"),
    );
    try std.testing.expectError(
        error.BadHostState,
        parse_host_state(std.testing.allocator, "not json"),
    );
}
