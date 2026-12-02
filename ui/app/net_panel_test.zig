//! Headless render and interaction tests for the durable nets viewer panel.

const std = @import("std");
const ymui = @import("ymui");
const ymir_client = @import("ymir_client");
const app_file = @import("app.zig");
const link = @import("link.zig");
const net_panel = @import("net_panel.zig");

const testing = std.testing;
const gpa = testing.allocator;
const App = app_file.App;
const Context = ymui.Context;
const Testing = ymui.testing.Testing;
const wire = ymir_client.wire;

const DIGEST_1 = "1111111111111111111111111111111111111111111111111111111111111111";
const DIGEST_2 = "2222222222222222222222222222222222222222222222222222222222222222";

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
    \\| tried | 1 | result |
    \\| done | - | finished |
    \\
    \\## Transitions
    \\
    \\| transition | in | out | handler | note |
    \\|---|---|---|---|---|
    \\| attempt | job | tried | bash | run command |
    \\| again | tried*2 | job | timer | wait 10s |
    \\| finish | tried | done | lua | done |
    \\
;

const Screen = struct {
    app: App,
    ctx: *Context,
    t: Testing,

    fn init(screen: *Screen, metrics: ymui.Metrics) !void {
        screen.app = .init(gpa);
        errdefer screen.app.deinit();
        try screen.app.set_sessions(&.{
            .{ .id = "s_1", .title = "Session 1", .status = .idle },
        });
        try screen.app.set_current("s_1");
        screen.ctx = try Context.create(gpa, .{});
        errdefer screen.ctx.destroy(gpa);
        screen.t = .init(gpa, metrics);
    }

    fn deinit(screen: *Screen) void {
        screen.t.deinit();
        screen.ctx.destroy(gpa);
        screen.app.deinit();
    }

    fn draw(screen: *Screen) !void {
        _ = try screen.t.settle(screen.ctx, &screen.app);
    }

    fn click(screen: *Screen, tag: []const u8) !void {
        try screen.t.click_tag(screen.ctx, tag);
        try screen.draw();
    }

    fn shows(screen: *Screen, needle: []const u8) bool {
        return std.mem.find(u8, screen.t.recorded(), needle) != null;
    }
};

fn sample_get_result(
    arena: std.mem.Allocator,
    state: wire.NetRunState,
) !wire.NetGetResult {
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
    return .{
        .run = "n_1",
        .name = "retry-once",
        .purpose = "Run a command and retry once on failure.",
        .state = state,
        .digest = DIGEST_1,
        .seq = 3,
        .firings = 1,
        .markdown = SAMPLE_MD,
        .places = &.{
            .{ .name = "job", .capacity = 1, .note = "command", .tokens = &.{} },
            .{ .name = "tried", .capacity = 1, .note = "result", .tokens = &.{"{\"exit\":0}"} },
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
                .res = "saved-res",
            },
        },
        .log = try arena.dupe(wire.NetLogEntry, &.{
            .{ .seq = 1, .at = 100, .kind = .started, .data = log_started },
            .{ .seq = 2, .at = 110, .kind = .fired, .data = log_fired },
            .{ .seq = 3, .at = 120, .kind = .settled, .data = log_settled },
        }),
    };
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "net panel: launcher opens Nets, lists runs, filters states and draws graph in cells" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var s: Screen = undefined;
    try s.init(.cells(160, 48));
    defer s.deinit();

    try s.draw();
    try s.click("surf_plus");
    try testing.expect(s.ctx.find_tag("view_nets") != null);
    try s.click("view_nets");
    try testing.expect(s.app.dock.contains(.nets));
    try testing.expectEqual(.nets, s.app.dock.leaf(s.app.dock.find(.nets).leaf).?.shown());
    try testing.expectEqual(net_panel.Wanted{ .list = null }, s.app.nets.take_wanted().?);

    try s.app.nets.apply_list(.{ .runs = &.{
        .{ .run = "n_1", .name = "retry-once", .state = .running },
        .{ .run = "n_2", .name = "watch-ci", .state = .paused },
        .{ .run = "n_3", .name = "broken-net", .state = .failed },
        .{ .run = "n_4", .name = "finished-net", .state = .ended },
    } });
    try s.draw();
    const get_req = s.app.nets.take_wanted().?;
    try testing.expectEqualStrings("n_1", get_req.get.text());

    try s.app.nets.apply_get(arena, try sample_get_result(arena, .running));
    try s.draw();

    const recorded = s.t.recorded();
    try testing.expect(std.mem.find(u8, recorded, "n_1") != null);
    try testing.expect(std.mem.find(u8, recorded, "retry-once") != null);
    try testing.expect(std.mem.find(u8, recorded, "active") != null);
    try testing.expect(std.mem.find(u8, recorded, "paused") != null);
    try testing.expect(std.mem.find(u8, recorded, "failed") != null);
    try testing.expect(std.mem.find(u8, recorded, "done") != null);
    try testing.expect(std.mem.find(u8, recorded, "1/1") != null);
    try testing.expect(std.mem.find(u8, recorded, "tried*2") != null);
    try testing.expect(std.mem.find(u8, recorded, "n_1.2") != null);

    try s.click("net_filter_paused");
    try testing.expectEqual(net_panel.Wanted{ .list = .paused }, s.app.nets.take_wanted().?);

    try s.click("net_run_1");
    const select_req = s.app.nets.take_wanted().?;
    try testing.expectEqualStrings("n_2", select_req.get.text());
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "net panel: history tab scrubs replay and live button restores live marking" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var s: Screen = undefined;
    try s.init(.pixels(.{ .width = 1400, .height = 900 }, 1));
    defer s.deinit();

    s.app.show_nets();
    try s.app.nets.apply_list(.{ .runs = &.{
        .{ .run = "n_1", .name = "retry-once", .state = .paused },
    } });
    try s.app.nets.apply_get(arena, try sample_get_result(arena, .paused));
    try s.draw();
    _ = s.app.nets.take_wanted();

    try s.click("net_tab_history");
    try testing.expect(s.shows("Log entries"));
    try testing.expect(s.shows("#1 by u_1"));
    try testing.expect(s.shows("#2 attempt op#1"));

    // Scrub to entry 0 (started: job has 1 token, tried has 0).
    try s.click("net_log_0");
    try testing.expectEqual(@as(?u32, 0), s.app.nets.replay_index);
    try testing.expect(s.shows("seq 1 · firings 0 · open 0"));
    try testing.expect(s.shows("job: 1/1 tokens"));

    // Switch back to Graph while replaying: banner and historical marking show.
    try s.click("net_tab_graph");
    try testing.expect(s.shows("Replaying seq 1 (full)"));

    // Return to live.
    try s.click("net_replay_live");
    try testing.expectEqual(@as(?u32, null), s.app.nets.replay_index);
    try testing.expect(!s.shows("Replaying seq 1"));
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "net panel: markdown editor fences by digest, shows line refusals and preserves edits" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var s: Screen = undefined;
    try s.init(.pixels(.{ .width = 1400, .height = 900 }, 1));
    defer s.deinit();

    s.app.show_nets();
    try s.app.nets.apply_list(.{ .runs = &.{
        .{ .run = "n_1", .name = "retry-once", .state = .paused },
    } });
    try s.app.nets.apply_get(arena, try sample_get_result(arena, .paused));
    try s.draw();
    _ = s.app.nets.take_wanted();

    try s.click("net_tab_edit");
    try testing.expect(s.ctx.find_tag("net_editor_input") != null);

    const edited_md = SAMPLE_MD ++ "\n## Notes\n\nunsaved local note\n";
    try s.app.nets.set_editor_text(edited_md);
    try s.draw();

    try s.click("net_edit_save");
    const wanted = s.app.nets.take_wanted().?;
    try testing.expectEqualStrings("n_1", wanted.edit.run.text());
    try testing.expectEqualStrings(DIGEST_1, wanted.edit.base.text());

    // Server refuses with exact markdown line number; user edits must NOT be lost.
    try s.app.nets.apply_edit(.{
        .ok = false,
        .run = "n_1",
        .digest = DIGEST_1,
        .state = .paused,
        .refusals = &.{
            .{ .line = 14, .kind = .parse, .text = "unknown handler \"bogus\"" },
        },
    });
    try s.draw();
    try testing.expect(s.shows("Validation refusals"));
    try testing.expect(s.shows("line 14"));
    try testing.expect(s.shows("unknown handler \\\"bogus\\\""));
    try testing.expectEqualStrings(edited_md, s.app.nets.editor_text());
    try testing.expect(s.app.nets.editor_dirty);

    // Incoming net.updated with a newer digest flags stale banner without losing edits.
    _ = try s.app.nets.apply_updated(.{
        .run = "n_1",
        .name = "retry-once",
        .kind = .edited,
        .state = .paused,
        .digest = DIGEST_2,
        .net_seq = 4,
        .firings = 1,
    });
    try s.draw();
    try testing.expect(s.shows("Net changed on server"));
    try testing.expectEqualStrings(edited_md, s.app.nets.editor_text());

    // Revert restores server markdown and clears refusals.
    try s.click("net_edit_revert");
    try testing.expect(!s.app.nets.editor_dirty);
    try testing.expectEqualStrings(SAMPLE_MD, s.app.nets.editor_text());
    try testing.expectEqual(@as(usize, 0), s.app.nets.state.refusals.len);
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "net panel: controls gate actions by state and link.apply handles x-ymir/net.updated" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var s: Screen = undefined;
    try s.init(.pixels(.{ .width = 1400, .height = 900 }, 1));
    defer s.deinit();

    s.app.show_nets();
    try s.app.nets.apply_list(.{ .runs = &.{
        .{ .run = "n_1", .name = "retry-once", .state = .running },
    } });
    try s.app.nets.apply_get(arena, try sample_get_result(arena, .running));
    try s.draw();
    _ = s.app.nets.take_wanted();

    // While running: Step is disabled, Pause fires `.pause`.
    try s.click("net_step");
    try testing.expectEqual(@as(?net_panel.Wanted, null), s.app.nets.take_wanted());
    try s.click("net_pause");
    const pause_req = s.app.nets.take_wanted().?;
    try testing.expectEqual(wire.NetControlAction.pause, pause_req.control.action);

    // Apply paused control result; Step and Resume become active.
    try s.app.nets.apply_control(.{
        .run = "n_1",
        .state = .paused,
        .digest = DIGEST_1,
        .net_seq = 4,
        .firings = 1,
    });
    try s.draw();
    _ = s.app.nets.take_wanted();

    try s.click("net_step");
    const step_req = s.app.nets.take_wanted().?;
    try testing.expectEqual(wire.NetControlAction.step, step_req.control.action);

    try s.app.nets.apply_control(.{
        .run = "n_1",
        .state = .paused,
        .digest = DIGEST_1,
        .net_seq = 5,
        .firings = 2,
        .progress = .fired,
    });
    try s.draw();
    try testing.expect(s.shows("step: fired"));
    _ = s.app.nets.take_wanted();

    try s.click("net_resume");
    const resume_req = s.app.nets.take_wanted().?;
    try testing.expectEqual(wire.NetControlAction.@"resume", resume_req.control.action);

    try s.click("net_stop");
    const stop_req = s.app.nets.take_wanted().?;
    try testing.expectEqual(wire.NetControlAction.stop, stop_req.control.action);

    // Durable x-ymir/net.updated flows through link.apply and updates panel state.
    const raw_event =
        "{\"seq\":42,\"session\":\"s_1\",\"type\":\"x-ymir/net.updated\",\"data\":{" ++
        "\"run\":\"n_1\",\"name\":\"retry-once\",\"kind\":\"stopped\",\"state\":\"stopped\"," ++
        "\"digest\":\"" ++ DIGEST_2 ++ "\",\"net_seq\":6,\"firings\":2}}";
    const event = try std.json.parseFromSliceLeaky(wire.Event, arena, raw_event, .{});
    const change = try link.apply(&s.app, arena, .{ .event = event });
    try testing.expectEqual(ymir_client.timeline.Change.applied, change);
    try testing.expectEqual(wire.NetRunState.stopped, s.app.nets.state.detail.?.state);
    try testing.expectEqual(wire.NetRunState.stopped, s.app.nets.state.runs.items[0].state);
    try testing.expectEqual(@as(i64, 42), s.app.timeline.last_seq);
    try testing.expect(s.app.nets.state.detail_stale);
}
