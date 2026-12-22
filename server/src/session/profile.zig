//! The timeline of a session for the Profiler: one lane for the session and one for each run
//! under it, with the model calls and the tool calls of each. The times come from the message
//! rows of each `session.db`. A time that no row records is marked, not made up.

const std = @import("std");
const sqlite = @import("../store/sqlite.zig");
const protocol = @import("../wire/protocol.zig");
const session_db = @import("session.zig");

const Allocator = std.mem.Allocator;

/// The lanes of one reply, with the session's own.
pub const LANES_MAX: u32 = 64;
/// The latest model calls of one lane that a reply holds.
pub const TURNS_MAX: u32 = 2048;
/// The tool calls of one lane that a reply holds.
pub const TOOLS_MAX: u32 = 4096;
/// The turns and tools of all lanes: the reply stays under the line limit of a client.
const ITEMS_MAX = 10_000;
/// How deep under the session a run may be.
const DEPTH_MAX: u32 = 8;

pub const Error = sqlite.Error || error{OutOfMemory};

const Role = enum { user, custom, assistant, toolResult };

const MESSAGES =
    \\SELECT n, at, coalesce(ctx_window, 0), json_extract(data, '$.role'),
    \\ coalesce(json_extract(data, '$.model'), ''),
    \\ coalesce(json_extract(data, '$.usage.input'), 0),
    \\ coalesce(json_extract(data, '$.usage.output'), 0),
    \\ coalesce(json_extract(data, '$.usage.cacheRead'), 0),
    \\ coalesce(json_extract(data, '$.usage.cacheWrite'), 0),
    \\ coalesce(json_extract(data, '$.request_start_ms'), 0),
    \\ coalesce(json_extract(data, '$.first_token_ms'), 0),
    \\ coalesce(json_extract(data, '$.toolCallId'), ''),
    \\ coalesce(json_extract(data, '$.isError'), 0),
    \\ coalesce(json_extract(data, '$.details.ms'), 0),
    \\ coalesce(octet_length(json_extract(data, '$.content')), 0),
    \\ CAST(1000000 * coalesce(json_extract(data, '$.usage.cost.total'), 0) AS INTEGER),
    \\ coalesce(json_extract(data, '$.usage.costAccounting.unknown'), 0)
    \\FROM agent_message
    \\WHERE n >= coalesce((SELECT n FROM agent_message
    \\ WHERE json_extract(data, '$.role') = 'assistant' ORDER BY n DESC LIMIT 1 OFFSET ?1), 0)
    \\ORDER BY n
;

const CALLS =
    \\SELECT coalesce(json_extract(p.value, '$.id'), ''),
    \\ coalesce(json_extract(p.value, '$.name'), ''),
    \\ substr(coalesce(json_extract(p.value, '$.arguments.code'),
    \\  json_extract(p.value, '$.arguments.command'), json_extract(p.value, '$.arguments.path'),
    \\  json_extract(p.value, '$.arguments.pattern'), ''), 1, 96)
    \\FROM agent_message m, json_each(m.data, '$.content') p
    \\WHERE m.n = ?1 AND json_extract(p.value, '$.type') = 'toolCall'
;

const RUNS =
    \\WITH RECURSIVE tree(id, depth, path) AS (
    \\ SELECT id, 1, printf('%020d%s/', created, id) FROM run
    \\  WHERE parent = ?1 OR parent = 'sup:' || ?1
    \\ UNION ALL
    \\ SELECT r.id, t.depth + 1, t.path || printf('%020d%s/', r.created, r.id)
    \\  FROM run r JOIN tree t ON r.parent = t.id WHERE t.depth < ?2)
    \\SELECT r.id, r.parent, coalesce(r.name, ''), coalesce(r.state, ''), t.depth,
    \\ coalesce(r.created, 0), coalesce(r.ended, 0)
    \\FROM tree t JOIN run r ON r.id = t.id ORDER BY t.path LIMIT ?3
;

/// The profile of `session`: `own` is its open database, `root` the project folder.
pub fn read(
    arena: Allocator,
    project_db: sqlite.Db,
    own: sqlite.Db,
    root: []const u8,
    session: []const u8,
) Error!protocol.XSessionProfileResult {
    var lanes: std.ArrayList(protocol.XProfileLane) = .empty;
    var main_lane: protocol.XProfileLane = .{ .run = session, .name = "main" };
    try read_lane(arena, own, &main_lane);
    try lanes.append(arena, main_lane);
    var items = main_lane.turns.len + main_lane.tools.len;

    var runs = try project_db.prepare(RUNS);
    defer runs.finalize();
    try runs.bind_text(1, session);
    try runs.bind_int(2, DEPTH_MAX);
    try runs.bind_int(3, LANES_MAX);
    var truncated = false;
    while (try runs.step()) {
        if (lanes.items.len == LANES_MAX) {
            truncated = true;
            break;
        }
        var lane: protocol.XProfileLane = .{
            .run = try arena.dupe(u8, runs.column_text(0)),
            .parent = try arena.dupe(u8, runs.column_text(1)),
            .name = try arena.dupe(u8, runs.column_text(2)),
            .state = try arena.dupe(u8, runs.column_text(3)),
            .depth = runs.column_int(4),
            .start = runs.column_int(5),
            .end = runs.column_int(6),
        };
        try read_run(arena, root, &lane);
        if (items + lane.turns.len + lane.tools.len > ITEMS_MAX) {
            lane.turns = &.{};
            lane.tools = &.{};
            lane.truncated = true;
        }
        items += lane.turns.len + lane.tools.len;
        try lanes.append(arena, lane);
    }
    return .{ .lanes = lanes.items, .truncated = truncated };
}

/// Reads the database of a run into `lane`. A workflow has none: its lane keeps only its span.
fn read_run(arena: Allocator, root: []const u8, lane: *protocol.XProfileLane) Error!void {
    const path = session_db.run_db_path(arena, root, lane.run) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    var db = sqlite.Db.open(path, .read_only) catch return;
    defer db.close();
    read_lane(arena, db, lane) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // A run that has not made its tables yet, or a file that another process replaces.
        else => lane.unreadable = true,
    };
}

fn read_lane(arena: Allocator, db: sqlite.Db, lane: *protocol.XProfileLane) Error!void {
    var turns: std.ArrayList(protocol.XProfileTurn) = .empty;
    var tools: std.ArrayList(protocol.XProfileTool) = .empty;
    var pending: std.StringHashMapUnmanaged(u32) = .empty;
    var messages = try db.prepare(MESSAGES);
    defer messages.finalize();
    var calls = try db.prepare(CALLS);
    defer calls.finalize();
    try messages.bind_int(1, TURNS_MAX - 1);
    var previous: i64 = 0;
    var tool_end: i64 = 0;
    while (try messages.step()) {
        const at = messages.column_int(1);
        const role = std.meta.stringToEnum(Role, messages.column_text(3)) orelse continue;
        switch (role) {
            .user, .custom => {},
            .assistant => {
                if (messages.column_int(2) > 0) lane.window = messages.column_int(2);
                const asked = messages.column_int(9);
                const measured = asked > 0 and asked <= at;
                const start = if (measured) asked else if (previous > 0) @min(previous, at) else at;
                const first = messages.column_int(10);
                const turn: i64 = @intCast(turns.items.len);
                // Some backends report one usage for all the requests of a turn.
                const window = messages.column_int(2);
                const sent = messages.column_int(5) + messages.column_int(7) +
                    messages.column_int(8);
                try turns.append(arena, .{
                    .start = start,
                    .first = if (first >= start and first <= at) first else 0,
                    .answer = at,
                    .end = at,
                    .measured = measured,
                    .model = try arena.dupe(u8, messages.column_text(4)),
                    .input = messages.column_int(5),
                    .output = messages.column_int(6),
                    .cache_read = messages.column_int(7),
                    .cache_write = messages.column_int(8),
                    .context = if (window == 0 or sent <= window) sent else 0,
                    .cost_micros = messages.column_int(15),
                    .cost_known = messages.column_int(16) == 0,
                });
                tool_end = at;
                calls.reset();
                try calls.bind_int(1, messages.column_int(0));
                while (try calls.step()) {
                    if (tools.items.len == TOOLS_MAX) {
                        lane.truncated = true;
                        break;
                    }
                    const id = try arena.dupe(u8, calls.column_text(0));
                    try pending.put(arena, id, @intCast(tools.items.len));
                    try tools.append(arena, .{
                        .turn = turn,
                        .start = at,
                        .name = try arena.dupe(u8, calls.column_text(1)),
                        .arg = try arena.dupe(u8, calls.column_text(2)),
                    });
                }
            },
            .toolResult => if (pending.get(messages.column_text(11))) |index| {
                const tool = &tools.items[index];
                const turn = &turns.items[@intCast(tool.turn)];
                const took = messages.column_int(13);
                tool.end = @max(at, turn.answer);
                tool.measured = took > 0 and tool.end - took >= turn.answer - CLOCK_SLACK_MS;
                tool.start = if (tool.measured)
                    @max(tool.end - took, turn.answer)
                else
                    std.math.clamp(tool_end, turn.answer, tool.end);
                tool.@"error" = messages.column_int(12) != 0;
                tool.bytes = messages.column_int(14);
                tool_end = @max(tool_end, tool.end);
                turn.end = @max(turn.end, tool.end);
            },
        }
        previous = at;
    }
    if (turns.items.len == TURNS_MAX) lane.truncated = true;
    lane.turns = turns.items;
    lane.tools = tools.items;
    if (turns.items.len > 0) {
        lane.start = turns.items[0].start;
        lane.end = @max(lane.end, turns.items[turns.items.len - 1].end);
    }
}

/// A recorded duration may start this much before the answer that asked for the call.
const CLOCK_SLACK_MS: i64 = 1000;

const testing = std.testing;

test "session profile: model calls and tools keep recorded times and mark the others" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var db = try sqlite.Db.open(":memory:", .read_write_create);
    defer db.close();
    try db.exec("CREATE TABLE agent_message(n INTEGER PRIMARY KEY, at INTEGER, data TEXT, " ++
        "ctx_window INTEGER)");
    try db.exec("CREATE TABLE run(id TEXT, parent TEXT, name TEXT, state TEXT, " ++
        "created INTEGER, ended INTEGER)");
    try db.exec("INSERT INTO run VALUES ('w1','sup:s1','flow','done',2000,9000)," ++
        "('w2','w1','review','failed',3000,4000),('x','sup:s2','other','done',1,2)");
    try db.exec(
        \\INSERT INTO agent_message (at, data, ctx_window) VALUES
        \\(1000, '{"role":"user","content":[{"type":"text","text":"go"}]}', NULL),
        \\(3000, '{"role":"assistant","model":"p/m","request_start_ms":1200,"first_token_ms":1500,
        \\ "usage":{"input":10,"output":5,"cacheRead":80,"cacheWrite":10},"content":[
        \\ {"type":"toolCall","id":"a","name":"bash","arguments":{"command":"make"}},
        \\ {"type":"toolCall","id":"b","name":"read","arguments":{"path":"x.zig"}}]}', 200000),
        \\(5000, '{"role":"toolResult","toolCallId":"a","isError":true,"details":{"ms":1500},
        \\ "content":[]}', NULL),
        \\(5400, '{"role":"toolResult","toolCallId":"b","content":[]}', NULL),
        \\(7000, '{"role":"assistant","content":[
        \\ {"type":"toolCall","id":"c","name":"bash","arguments":{}}]}', NULL),
        \\(8000, '{"role":"assistant","usage":{"input":1,"cacheRead":900000},"content":[]}', 200000)
    );
    const profile = try read(arena_state.allocator(), db, db, "/nonexistent", "s1");
    try testing.expectEqual(3, profile.lanes.len);
    const lane = profile.lanes[0];
    try testing.expectEqual(200000, lane.window);
    try testing.expectEqual(3, lane.turns.len);
    try testing.expectEqual(1200, lane.turns[0].start);
    try testing.expectEqual(1500, lane.turns[0].first);
    try testing.expectEqual(100, lane.turns[0].context);
    try testing.expectEqual(0, lane.turns[2].context);
    try testing.expectEqual(5400, lane.turns[0].end);
    try testing.expect(lane.turns[0].measured);
    try testing.expectEqual(5400, lane.turns[1].start);
    try testing.expect(!lane.turns[1].measured);
    try testing.expectEqualStrings("make", lane.tools[0].arg);
    try testing.expectEqual(3500, lane.tools[0].start);
    try testing.expect(lane.tools[0].measured and lane.tools[0].@"error");
    try testing.expectEqual(5000, lane.tools[1].start);
    try testing.expect(!lane.tools[1].measured);
    try testing.expectEqual(0, lane.tools[2].end);
    try testing.expectEqualStrings("w1", profile.lanes[1].run);
    try testing.expectEqual(2, profile.lanes[2].depth);
    try testing.expectEqual(3000, profile.lanes[2].start);
}
