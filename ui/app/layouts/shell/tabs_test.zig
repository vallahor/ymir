const std = @import("std");
const state_file = @import("../../state/state.zig");
const tabs = @import("tabs.zig");
const titan = @import("titan");

const testing = std.testing;
const gpa = testing.allocator;

fn expect_ids(expected: [4][]const u8, got: []const tabs.Tab) !void {
    try testing.expectEqual(expected.len, got.len);
    for (expected, got) |id, tab| try testing.expectEqualStrings(id, tab.id);
}

test "state tabs: the user's order, the pinned first" {
    // Saved: c pinned, then b; a and d came later.
    const got = try tabs.sorted(gpa, &.{ "a", "b", "c", "d" }, &.{ "b", "*c", "gone" });
    defer gpa.free(got);
    try expect_ids(.{ "c", "b", "a", "d" }, got);
    try testing.expect(got[0].pinned and !got[1].pinned);

    // A drag past the pinned group stops at its edge: d goes before b, not before the pinned c.
    try testing.expect(tabs.move(got, 3, 0));
    try expect_ids(.{ "c", "d", "b", "a" }, got);
    try testing.expect(!tabs.move(got, 1, 1)); // in place
    try testing.expect(tabs.move(got, 1, 4)); // d: to the end
    try expect_ids(.{ "c", "b", "a", "d" }, got);

    tabs.pin(got, 2, true); // a: after c
    try expect_ids(.{ "c", "a", "b", "d" }, got);
    tabs.pin(got, 0, false); // c: first of the others
    try expect_ids(.{ "a", "c", "b", "d" }, got);

    var s = state_file.defaults(.{});
    defer s.deinit(gpa);
    try testing.expect(try tabs.order_set(gpa, &s, "center|/s", got));
    try testing.expect(!try tabs.order_set(gpa, &s, "center|/s", got));
    try testing.expectEqualStrings("*a", s.tab_orders.get("center|/s").?.items[0]);
    const data = try state_file.marshal(gpa, &s);
    defer gpa.free(data);
    var back = try state_file.parse(gpa, data, .{});
    defer back.deinit(gpa);
    try testing.expectEqual(4, back.tab_orders.get("center|/s").?.items.len);
}

test "tabs StripScroll: wheel axes, reverse setting, step_next/prev, and reveal" {
    const StripScroll = tabs.StripScroll;
    // Vertical wheel down (dy < 0) scrolls right; horizontal wheel left (dx < 0) scrolls left.
    try testing.expect(StripScroll.wheel_step(0, -600, false) > 0);
    try testing.expect(StripScroll.wheel_step(-600, 0, false) < 0);
    // Reverse tab scrolling flips both axes.
    try testing.expect(StripScroll.wheel_step(0, -600, true) < 0);
    try testing.expect(StripScroll.wheel_step(-600, 0, true) > 0);

    const starts = [_]f32{ 0, 120, 240, 360, 480 };
    const widths = [_]f32{ 110, 110, 110, 110, 110 };
    const content_w: f32 = 590;
    const viewport_w: f32 = 300;

    // Initial offset 0: tab 2 (240..350) is partially hidden -> step_next reveals it whole (50).
    const s1 = StripScroll.step_next(&starts, &widths, content_w, viewport_w, 0);
    try testing.expectEqual(@as(f32, 50), s1);
    const s2 = StripScroll.step_next(&starts, &widths, content_w, viewport_w, s1);
    try testing.expectEqual(@as(f32, 170), s2);
    // step_prev from 170 reveals tab 1 (120) whole, then tab 0 (0).
    try testing.expectEqual(
        @as(f32, 120),
        StripScroll.step_prev(&starts, &widths, content_w, viewport_w, s2),
    );
    try testing.expectEqual(
        @as(f32, 0),
        StripScroll.step_prev(&starts, &widths, content_w, viewport_w, 120),
    );
    // reveal brings hidden right tab 4 (480..590) or hidden left tab 0 wholly into view.
    try testing.expectEqual(
        @as(f32, 290),
        StripScroll.reveal(&starts, &widths, content_w, viewport_w, 0, 4),
    );
    try testing.expectEqual(
        @as(f32, 0),
        StripScroll.reveal(&starts, &widths, content_w, viewport_w, 290, 0),
    );
}

test "center tabs bar: hidden on single session, shows utility tabs with close and modal toggle" {
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 960, .height = 600 }, 1));
    defer t.deinit();

    var state: tabs.CenterTabState = .{};
    try testing.expect(!state.visible());
    try testing.expectEqual(@as(f32, 0), state.height(ctx));

    const Harness = struct {
        state: *tabs.CenterTabState,
        last: tabs.CenterTabAction = .none,

        pub fn run(self: *@This(), c: *titan.Context) titan.context.Error!void {
            const act = try tabs.draw_center_tabs(c, "Steer & Queue", self.state);
            if (act != .none) self.last = act;
        }
    };

    var h: Harness = .{ .state = &state };
    _ = try t.settle(ctx, &h);
    try testing.expect(ctx.find_tag("center_tabs_bar") == null);

    state.open_tab(.settings);
    state.open_tab(.usage);
    try testing.expect(state.visible());
    try testing.expectApproxEqAbs(@as(f32, 32), state.height(ctx), 1);

    _ = try t.settle(ctx, &h);
    try testing.expect(ctx.find_tag("center_tabs_bar") != null);
    try testing.expect(ctx.find_tag("center_tab_session") != null);
    try testing.expect(ctx.find_tag("center_tab_settings") != null);
    try testing.expect(ctx.find_tag("center_tab_usage") != null);
    try testing.expect(ctx.find_tag("center_tab_pop_modal") != null);

    h.last = .none;
    try t.click_tag(ctx, "center_tab_pop_modal");
    _ = try t.settle(ctx, &h);
    try testing.expectEqual(tabs.CenterTabAction{ .pop_to_modal = .usage }, h.last);

    h.last = .none;
    try t.click_tag(ctx, "center_tab_close_usage");
    _ = try t.settle(ctx, &h);
    try testing.expectEqual(tabs.CenterTabAction{ .close_utility = .usage }, h.last);

    state.close_tab(.usage);
    state.close_tab(.settings);
    try testing.expect(!state.visible());
}

test "center tabs bar: long session title truncates and keeps utility tabs and pop button inside bar" {
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 420, .height = 200 }, 1));
    defer t.deinit();

    var state: tabs.CenterTabState = .{};
    state.open_tab(.settings);
    state.open_tab(.usage);

    const long_title =
        "Extremely long session title that would overflow a narrow center pane and push tabs off";
    const Harness = struct {
        state: *tabs.CenterTabState,
        last: tabs.CenterTabAction = .none,

        pub fn run(self: *@This(), c: *titan.Context) titan.context.Error!void {
            const act = try tabs.draw_center_tabs(c, long_title, self.state);
            if (act != .none) self.last = act;
        }
    };

    var h: Harness = .{ .state = &state };
    _ = try t.settle(ctx, &h);

    const bar_box = ctx.box_of(
        ctx.find_tag("center_tabs_bar") orelse return error.MissingCenterTabsBar,
    ).?;
    const sess_box = ctx.box_of(
        ctx.find_tag("center_tab_session") orelse return error.MissingSessionTab,
    ).?;
    const settings_box = ctx.box_of(
        ctx.find_tag("center_tab_settings") orelse return error.MissingSettingsTab,
    ).?;
    const usage_box = ctx.box_of(
        ctx.find_tag("center_tab_usage") orelse return error.MissingUsageTab,
    ).?;
    const close_usage_box = ctx.box_of(
        ctx.find_tag("center_tab_close_usage") orelse return error.MissingCloseUsage,
    ).?;
    const pop_box = ctx.box_of(
        ctx.find_tag("center_tab_pop_modal") orelse return error.MissingPopModal,
    ).?;

    try testing.expect(sess_box.width <= 200.5);
    try testing.expect(settings_box.x + settings_box.width <= bar_box.x + bar_box.width + 0.5);
    try testing.expect(usage_box.x + usage_box.width <= bar_box.x + bar_box.width + 0.5);
    try testing.expect(
        close_usage_box.x + close_usage_box.width <= bar_box.x + bar_box.width + 0.5,
    );
    try testing.expect(pop_box.x + pop_box.width <= bar_box.x + bar_box.width + 0.5);

    // Clicking the pop button and utility close button still works inside the narrow bar.
    h.last = .none;
    try t.click_tag(ctx, "center_tab_pop_modal");
    _ = try t.settle(ctx, &h);
    try testing.expectEqual(tabs.CenterTabAction{ .pop_to_modal = .usage }, h.last);

    h.last = .none;
    try t.click_tag(ctx, "center_tab_close_usage");
    _ = try t.settle(ctx, &h);
    try testing.expectEqual(tabs.CenterTabAction{ .close_utility = .usage }, h.last);
}
