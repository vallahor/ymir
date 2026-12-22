//! Tests for the quit guard modal, cache cost calculation, Remember persistence,
//! remote host rules, and stop-and-save timeout settlement.

const std = @import("std");
const titan = @import("titan");
const QuitDialog = @import("QuitDialog.zig");
const state_file = @import("../../state/state.zig");

const testing = std.testing;
const QuitSubagents = state_file.QuitSubagents;
const SubagentSnap = QuitDialog.SubagentSnap;
const Context = titan.Context;

// reference: src/gui/app_quit_test.odin:14
test "quit dialog: cache cost formats tokens, USD+, and shortest TTL" {
    const ws = [_]SubagentSnap{
        .{ .model = "anthropic/claude-opus-4-7", .ctx_tokens = 120_000, .running = true },
        .{ .model = "fake/m", .ctx_tokens = 30_000, .running = true },
    };
    const c = QuitDialog.quit_cost(&ws);
    try testing.expectEqual(@as(u64, 150_000), c.tokens);
    try testing.expect(@abs(c.usd - 0.75) < 1e-9);
    try testing.expect(!c.priced);
    try testing.expectEqual(@as(u32, @intCast(QuitDialog.IDLE_MS / 60_000)), c.ttl_min);

    const lines = QuitDialog.quit_cost_lines(c);
    try testing.expect(std.mem.indexOf(u8, lines.stop(), "150k tokens, $0.75+") != null);
    try testing.expect(std.mem.indexOf(u8, lines.stop(), "5 min") != null);
    try testing.expect(lines.keep.len > 0);
    try testing.expect(QuitDialog.quit_cost(ws[0..1]).priced);
}

// reference: src/gui/app_quit_test.odin:31
test "quit dialog: asks only with live subagents, Remember persists, second quit stops" {
    var q: QuitDialog = .{};
    var setting: QuitSubagents = .ask;

    // No live subagents -> quit at once.
    const o0 = q.request(&setting, false, 0);
    try testing.expect(o0.should_quit);
    try testing.expect(!q.open);

    // Paused subagents do not count as live.
    const subs = [_]SubagentSnap{
        .{ .id = "w1", .running = true, .paused = false, .is_ymir = true },
        .{ .id = "w2", .running = true, .paused = true, .is_ymir = true },
    };
    var live_buf: [QuitDialog.LIVE_MAX]SubagentSnap = undefined;
    const live = QuitDialog.quit_live(&subs, &live_buf);
    try testing.expectEqual(@as(usize, 1), live.len);
    try testing.expect(QuitDialog.quit_session_live(&subs));

    // Live subagents -> opens modal.
    q = .{};
    const o1 = q.request(&setting, false, live.len);
    try testing.expect(!o1.should_quit);
    try testing.expect(q.open);

    // Second quit while modal is open takes default (.stop) without remembering.
    const o2 = q.request(&setting, false, live.len);
    try testing.expect(o2.should_quit);
    try testing.expect(o2.pause_subagents);
    try testing.expect(!q.open);
    try testing.expectEqual(.guard, q.go);
    try testing.expectEqual(QuitSubagents.ask, setting);

    // Remember = true + .keep persists setting.
    q = .{};
    _ = q.request(&setting, false, live.len);
    q.remember = true;
    const o3 = q.answer(.keep, &setting);
    try testing.expect(o3.should_quit);
    try testing.expect(!o3.pause_subagents);
    try testing.expectEqual(QuitSubagents.keep, setting);
    try testing.expectEqual(@as(?QuitSubagents, .keep), o3.remember_setting);

    // Subsequent quit with remembered .keep quits immediately without dialog.
    q = .{};
    const o4 = q.request(&setting, false, live.len);
    try testing.expect(o4.should_quit);
    try testing.expect(!q.open);
}

// reference: src/gui/app_quit.odin:35
test "quit dialog: remote host forces keep choice and pause phase settles by deadline" {
    try testing.expectEqual(QuitSubagents.keep, QuitDialog.quit_choice(.ask, true));
    try testing.expectEqual(QuitSubagents.keep, QuitDialog.quit_choice(.stop, true));
    try testing.expectEqual(QuitSubagents.stop, QuitDialog.quit_choice(.stop, false));

    // Token formatter covers raw, k, and M suffixes.
    var buf: [QuitDialog.TOKEN_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings("450", QuitDialog.quit_tokens(&buf, 450));
    try testing.expectEqualStrings("12k", QuitDialog.quit_tokens(&buf, 12_400));
    try testing.expectEqualStrings("1.5M", QuitDialog.quit_tokens(&buf, 1_500_000));

    // Pause phase settles on pause_completed or deadline.
    var q: QuitDialog = .{};
    q.begin_stop(2, 1000);
    try testing.expect(!q.stop_settled(2000, QuitDialog.QUIT_STOP_MAX_MS));
    q.pause_completed();
    try testing.expect(!q.stop_settled(3000, QuitDialog.QUIT_STOP_MAX_MS));
    q.pause_completed();
    try testing.expect(q.stop_settled(3000, QuitDialog.QUIT_STOP_MAX_MS));

    // Deadline expiry also settles even if a session never responded.
    q = .{};
    q.begin_stop(1, 1000);
    try testing.expect(!q.stop_settled(5999, QuitDialog.QUIT_STOP_MAX_MS));
    try testing.expect(q.stop_settled(6000, QuitDialog.QUIT_STOP_MAX_MS));
}

// reference: src/gui/app_quit.odin:197
test "quit dialog: modal draws subagent list with overflow, Remember toggle, and shortcuts" {
    const gpa = testing.allocator;
    const Screen = struct {
        quit: QuitDialog = .{ .open = true },
        setting: QuitSubagents = .ask,
        subagents: [10]SubagentSnap = undefined,

        pub fn run(self: *@This(), ctx: *Context) titan.context.Error!void {
            try self.quit.draw(ctx, &self.subagents, &self.setting);
        }
    };
    var screen: Screen = .{};
    for (0..10) |i| {
        screen.subagents[i] = .{
            .id = "w",
            .display_title = "Build lane",
            .model = "anthropic/claude-opus-4-7",
            .ctx_tokens = 20_000,
            .running = true,
        };
    }

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1280, .height = 800 }, 1));
    defer t.deinit();

    _ = try t.settle(ctx, &screen);
    try testing.expect(std.mem.indexOf(u8, t.recorded(), "10 subagents running") != null);
    try testing.expect(std.mem.indexOf(u8, t.recorded(), "+2") != null);
    try testing.expect(std.mem.indexOf(u8, t.recorded(), "Stop and save") != null);
    try testing.expect(std.mem.indexOf(u8, t.recorded(), "Keep running") != null);
    try testing.expect(std.mem.indexOf(u8, t.recorded(), "Cancel") != null);

    // Escape closes without quitting.
    try t.push(.{ .key = .{ .code = .escape } });
    _ = try titan.renderer.run_frame(ctx, &t, &screen);
    try testing.expect(!screen.quit.open);
    try testing.expectEqual(null, screen.quit.go);

    // Reopen and press Enter -> Stop and save.
    screen.quit.open = true;
    _ = try t.settle(ctx, &screen);
    try t.push(.{ .key = .{ .code = .enter } });
    _ = try titan.renderer.run_frame(ctx, &t, &screen);
    try testing.expect(!screen.quit.open);
    try testing.expectEqual(.guard, screen.quit.go);
    const out = screen.quit.take_outcome() orelse return error.TestUnexpectedResult;
    try testing.expect(out.should_quit and out.pause_subagents);
}
