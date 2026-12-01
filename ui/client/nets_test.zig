//! Unit tests for durable nets wire bindings and typed client state.

const std = @import("std");
const wire = @import("wire.zig");
const nets = @import("nets.zig");

const testing = std.testing;

const SAMPLE_MD =
    \\# net retry-once
    \\
    \\## Purpose
    \\
    \\Run a command and retry once on failure.
    \\
    \\## Places
    \\
    \\| place | capacity | note |
    \\|---|---|---|
    \\| job | 1 | command |
    \\| tried | 1 | outcome |
    \\| done | - | finished |
    \\
    \\## Transitions
    \\
    \\| transition | in | out | handler | note |
    \\|---|---|---|---|---|
    \\| attempt | job | tried | bash | run command |
    \\| again | tried*2 | job | timer | wait before retry |
    \\| finish | tried | done | lua | complete |
    \\
;

const DIGEST_A = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const DIGEST_B = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets wire: encode params and decode list, get, edit, control and updated" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const encode: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
    const decode: std.json.ParseOptions = .{ .ignore_unknown_fields = true };

    const list_req = try std.json.Stringify.valueAlloc(
        arena,
        wire.Params(.@"x-ymir/net/list"){ .session = "s_1", .state = .paused, .limit = 20 },
        encode,
    );
    try testing.expectEqualStrings(
        "{\"session\":\"s_1\",\"state\":\"paused\",\"limit\":20}",
        list_req,
    );

    const ctrl_req = try std.json.Stringify.valueAlloc(
        arena,
        wire.Params(.@"x-ymir/net/control"){
            .session = "s_1",
            .run = "n_1",
            .action = .@"resume",
        },
        encode,
    );
    try testing.expectEqualStrings(
        "{\"session\":\"s_1\",\"run\":\"n_1\",\"action\":\"resume\"}",
        ctrl_req,
    );

    const list_json =
        \\{"runs":[{"run":"n_1","name":"retry-once","owner":"u_1","state":"running",
        \\"started":10,"updated":20}]}
    ;
    const listed = try std.json.parseFromSliceLeaky(
        wire.Result(.@"x-ymir/net/list"),
        arena,
        list_json,
        decode,
    );
    try testing.expectEqual(@as(usize, 1), listed.runs.len);
    try testing.expectEqual(wire.NetRunState.running, listed.runs[0].state);

    const edit_json =
        "{\"ok\":false,\"run\":\"n_1\",\"digest\":\"" ++ DIGEST_A ++
        "\",\"state\":\"paused\",\"refusals\":" ++
        "[{\"line\":14,\"kind\":\"parse\",\"text\":\"bad handler\"}]}";
    const edited = try std.json.parseFromSliceLeaky(
        wire.Result(.@"x-ymir/net/edit"),
        arena,
        edit_json,
        decode,
    );
    try testing.expect(!edited.ok);
    try testing.expectEqual(@as(usize, 1), edited.refusals.len);
    try testing.expectEqual(@as(i64, 14), edited.refusals[0].line);
    try testing.expectEqual(wire.NetRefusalKind.parse, edited.refusals[0].kind);

    const ctrl_json =
        "{\"run\":\"n_1\",\"state\":\"paused\",\"digest\":\"" ++ DIGEST_B ++
        "\",\"net_seq\":4,\"firings\":2,\"seq\":9,\"progress\":\"fired\"}";
    const controlled = try std.json.parseFromSliceLeaky(
        wire.Result(.@"x-ymir/net/control"),
        arena,
        ctrl_json,
        decode,
    );
    try testing.expectEqual(wire.NetRunState.paused, controlled.state);
    try testing.expectEqual(wire.NetProgress.fired, controlled.progress.?);

    const event_json =
        \\{"seq":10,"session":"s_1","type":"x-ymir/net.updated","data":{
        \\"run":"n_1","name":"retry-once","kind":"paused","state":"paused",
        \\"digest":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        \\"net_seq":5,"firings":2}}
    ;
    const event = try std.json.parseFromSliceLeaky(wire.Event, arena, event_json, decode);
    const updated = try nets.decode_updated(arena, event);
    try testing.expectEqual(wire.NetEventKind.paused, updated.kind);
    try testing.expectEqual(wire.NetRunState.paused, updated.state);
    try testing.expectEqual(@as(i64, 5), updated.net_seq);
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets client: parse transitions, apply responses, updated events and replay log" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var state: nets.State = .init(testing.allocator);
    defer state.deinit();

    try state.apply_list(.{ .runs = &.{
        .{
            .run = "n_1",
            .name = "retry-once",
            .owner = "u_1",
            .state = .running,
            .started = 100,
            .updated = 200,
        },
    } });
    try testing.expect(!state.list_stale);
    try testing.expectEqual(@as(usize, 1), state.runs.items.len);

    const log_started = try std.json.parseFromSliceLeaky(
        wire.Value,
        arena,
        \\{"author":"u_1","marking":[{"place":"job","token":"{\"cmd\":\"echo\"}"}]}
    ,
        .{},
    );
    const log_fired = try std.json.parseFromSliceLeaky(
        wire.Value,
        arena,
        \\{"transition":"attempt","number":1,
        \\"bound":[{"place":"job","token":"{\"cmd\":\"echo\"}"}]}
    ,
        .{},
    );
    const log_settled = try std.json.parseFromSliceLeaky(
        wire.Value,
        arena,
        \\{"number":1,"res":"{\"exit\":0}",
        \\"outputs":[{"place":"tried","token":"{\"exit\":0}"}]}
    ,
        .{},
    );
    const log_paused = try std.json.parseFromSliceLeaky(
        wire.Value,
        arena,
        \\{"author":"u_1"}
    ,
        .{},
    );

    try state.apply_get(arena, .{
        .run = "n_1",
        .name = "retry-once",
        .purpose = "Run a command and retry once on failure.",
        .state = .paused,
        .digest = DIGEST_A,
        .seq = 4,
        .firings = 1,
        .markdown = SAMPLE_MD,
        .places = &.{
            .{ .name = "job", .capacity = 1, .note = "command", .tokens = &.{} },
            .{ .name = "tried", .capacity = 1, .note = "outcome", .tokens = &.{"{\"exit\":0}"} },
            .{ .name = "done", .capacity = 0, .note = "finished", .tokens = &.{} },
        },
        .open = &.{
            .{
                .id = "n_1.2",
                .number = 2,
                .transition = "attempt",
                .handler = .bash,
                .bound = &.{.{ .place = "job", .token = "{\"cmd\":\"echo\"}" }},
                .args = "{\"cmd\":\"echo\"}",
            },
        },
        .log = &.{
            .{ .seq = 1, .at = 100, .kind = .started, .data = log_started },
            .{ .seq = 2, .at = 110, .kind = .fired, .data = log_fired },
            .{ .seq = 3, .at = 120, .kind = .settled, .data = log_settled },
            .{ .seq = 4, .at = 130, .kind = .paused, .data = log_paused },
        },
    });

    const detail = state.detail.?;
    try testing.expectEqual(@as(usize, 3), detail.transitions.len);
    try testing.expectEqual(wire.NetHandler.bash, detail.transitions[0].handler);
    try testing.expectEqual(@as(u32, 2), detail.transitions[1].in_arcs[0].weight);
    try testing.expectEqual(wire.NetHandler.timer, detail.transitions[1].handler);
    try testing.expectEqual(wire.NetHandler.lua, detail.transitions[2].handler);
    try testing.expectEqual(wire.NetRunState.paused, state.runs.items[0].state);

    // Replay at seq 1 (started): job has 1 token, tried has 0, open_count = 0.
    const snap1 = try nets.replay_at(arena, &detail, 0);
    try testing.expect(snap1.complete);
    try testing.expectEqual(wire.NetRunState.running, snap1.state);
    try testing.expectEqual(@as(usize, 1), snap1.places[0].tokens.len);
    try testing.expectEqual(@as(usize, 0), snap1.places[1].tokens.len);
    try testing.expectEqual(@as(u32, 0), snap1.open_count);

    // Replay at seq 2 (fired): job consumed, open_count = 1, firings = 1.
    const snap2 = try nets.replay_at(arena, &detail, 1);
    try testing.expectEqual(@as(usize, 0), snap2.places[0].tokens.len);
    try testing.expectEqual(@as(u32, 1), snap2.open_count);
    try testing.expectEqual(@as(i64, 1), snap2.firings);

    // Replay at seq 4 (paused): tried has 1 token, open_count = 0, state = paused.
    const snap4 = try nets.replay_at(arena, &detail, 3);
    try testing.expectEqual(wire.NetRunState.paused, snap4.state);
    try testing.expectEqual(@as(usize, 1), snap4.places[1].tokens.len);
    try testing.expectEqual(@as(u32, 0), snap4.open_count);

    // Edit refusal retains refusals with exact line numbers.
    try state.apply_edit(.{
        .ok = false,
        .run = "n_1",
        .digest = DIGEST_A,
        .state = .paused,
        .refusals = &.{.{ .line = 12, .kind = .parse, .text = "unknown handler" }},
    });
    try testing.expectEqual(@as(usize, 1), state.refusals.len);
    try testing.expectEqual(@as(i64, 12), state.refusals[0].line);
    try testing.expectEqual(wire.NetRefusalKind.parse, state.refusals[0].kind);

    // Control result updates progress and marks detail stale for refresh.
    try state.apply_control(.{
        .run = "n_1",
        .state = .paused,
        .digest = DIGEST_B,
        .net_seq = 5,
        .firings = 2,
        .progress = .fired,
    });
    try testing.expectEqual(wire.NetProgress.fired, state.last_progress.?);
    try testing.expect(state.detail_stale);
    try testing.expectEqualStrings(DIGEST_B, state.detail.?.digest);

    // Durable x-ymir/net.updated event updates state and marks refresh.
    const changed = try state.apply_updated(.{
        .run = "n_1",
        .name = "retry-once",
        .kind = .resumed,
        .state = .running,
        .digest = DIGEST_B,
        .net_seq = 6,
        .firings = 2,
    });
    try testing.expect(changed);
    try testing.expectEqual(wire.NetRunState.running, state.runs.items[0].state);
    try testing.expectEqual(wire.NetRunState.running, state.detail.?.state);
    try testing.expectEqual(wire.NetEventKind.resumed, state.last_event_kind.?);
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets client: decode_updated rejects non-net event and replay rejects out-of-bounds" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const wrong_event: wire.Event = .{
        .session = "s_1",
        .type = .@"status.updated",
    };
    try testing.expectError(error.WrongEventType, nets.decode_updated(arena, wrong_event));

    const empty_detail: nets.RunDetail = .{
        .run = "n_1",
        .name = "empty",
        .purpose = "",
        .state = .ended,
        .digest = DIGEST_A,
        .seq = 0,
        .firings = 0,
        .markdown = "",
        .error_text = "",
        .places = &.{},
        .transitions = &.{},
        .open = &.{},
        .log = &.{},
    };
    try testing.expectError(error.OutOfBounds, nets.replay_at(arena, &empty_detail, 0));
}
