const std = @import("std");
const ymui = @import("ymui");
const a11y_platform = @import("a11y_platform.zig");

const gpa = std.testing.allocator;
const a11y = ymui.a11y;
const command = ymui.command;
const metrics = ymui.metrics;
const Id = ymui.Id;

const PIXELS = metrics.Metrics.pixels(.{ .width = 640, .height = 480 }, 1);

fn make_id(raw: u64) Id {
    return @fromBackingInt(raw);
}

test "a11y platform: macOS NSAccessibility maps every semantic role and diff event" {
    // Exhaustive role coverage across all closed command.Semantic variants.
    inline for (std.enums.values(a11y.Role)) |role| {
        const mapped = a11y_platform.map_macos_role(role);
        try std.testing.expect(mapped.role.raw_name().len > 2);
    }
    const toggle = a11y_platform.map_macos_role(.toggle);
    try std.testing.expectEqual(a11y_platform.NsRole.check_box, toggle.role);
    try std.testing.expectEqual(a11y_platform.NsSubrole.switch_control, toggle.subrole.?);
    try std.testing.expectEqualStrings("AXCheckBox", toggle.role.raw_name());
    try std.testing.expectEqualStrings("AXSwitch", toggle.subrole.?.raw_name());

    const tab = a11y_platform.map_macos_role(.tab);
    try std.testing.expectEqual(a11y_platform.NsRole.radio_button, tab.role);
    try std.testing.expectEqual(a11y_platform.NsSubrole.tab_button, tab.subrole.?);
    try std.testing.expectEqualStrings("AXTabButton", tab.subrole.?.raw_name());

    const tf = a11y_platform.map_macos_role(.text_field);
    try std.testing.expectEqual(a11y_platform.NsRole.text_field, tf.role);
    try std.testing.expectEqualStrings("AXTextField", tf.role.raw_name());

    // Event mapping coverage across every diff variant.
    try std.testing.expectEqual(
        a11y_platform.NsNotification.created,
        a11y_platform.map_macos_event(.{ .added = .{
            .id = make_id(1),
            .parent = .none,
            .role = .button,
            .index = 0,
        } }),
    );
    try std.testing.expectEqual(
        a11y_platform.NsNotification.ui_element_destroyed,
        a11y_platform.map_macos_event(.{ .removed = .{
            .id = make_id(1),
            .parent = .none,
            .role = .button,
        } }),
    );
    try std.testing.expectEqual(
        a11y_platform.NsNotification.layout_changed,
        a11y_platform.map_macos_event(.{ .moved = .{
            .id = make_id(1),
            .old_parent = .none,
            .new_parent = .none,
            .old_index = 0,
            .new_index = 1,
        } }),
    );
    try std.testing.expectEqual(
        a11y_platform.NsNotification.title_changed,
        a11y_platform.map_macos_event(.{ .name_changed = .{
            .id = make_id(1),
            .role = .button,
        } }),
    );
    try std.testing.expectEqual(
        a11y_platform.NsNotification.value_changed,
        a11y_platform.map_macos_event(.{ .value_changed = .{
            .id = make_id(1),
            .role = .text_field,
        } }),
    );
    try std.testing.expectEqual(
        a11y_platform.NsNotification.selected_children_changed,
        a11y_platform.map_macos_event(.{ .state_changed = .{
            .id = make_id(1),
            .role = .tab,
            .old = .{ .selected = false },
            .new = .{ .selected = true },
        } }),
    );
    try std.testing.expectEqual(
        a11y_platform.NsNotification.focused_ui_element_changed,
        a11y_platform.map_macos_event(.{ .focus_changed = .{
            .old = .none,
            .new = make_id(2),
        } }),
    );
    try std.testing.expectEqual(
        a11y_platform.NsNotification.moved,
        a11y_platform.map_macos_event(.{ .bounds_changed = .{
            .id = make_id(1),
            .old = .{ .x = 0, .y = 0, .width = 20, .height = 20 },
            .new = .{ .x = 10, .y = 0, .width = 20, .height = 20 },
        } }),
    );
    try std.testing.expectEqual(
        a11y_platform.NsNotification.resized,
        a11y_platform.map_macos_event(.{ .bounds_changed = .{
            .id = make_id(1),
            .old = .{ .x = 0, .y = 0, .width = 20, .height = 20 },
            .new = .{ .x = 0, .y = 0, .width = 40, .height = 20 },
        } }),
    );
}

test "a11y platform: Windows UIA maps every semantic role and diff event" {
    inline for (std.enums.values(a11y.Role)) |role| {
        const mapped = a11y_platform.map_windows_role(role);
        try std.testing.expect(@backingInt(mapped) >= 50000);
    }

    try std.testing.expectEqual(
        a11y_platform.UiaControlType.button,
        a11y_platform.map_windows_role(.button),
    );
    try std.testing.expectEqual(
        a11y_platform.UiaControlType.check_box,
        a11y_platform.map_windows_role(.toggle),
    );
    try std.testing.expectEqual(
        a11y_platform.UiaControlType.tab_item,
        a11y_platform.map_windows_role(.tab),
    );
    try std.testing.expectEqual(
        a11y_platform.UiaControlType.edit,
        a11y_platform.map_windows_role(.text_field),
    );

    const sel = a11y_platform.map_windows_event(.{ .state_changed = .{
        .id = make_id(5),
        .role = .tab,
        .old = .{ .selected = false },
        .new = .{ .selected = true },
    } });
    try std.testing.expectEqual(a11y_platform.UiaEvent.selection_item_selected, sel.event);
    try std.testing.expectEqual(
        a11y_platform.UiaProperty.selection_item_is_selected,
        sel.property.?,
    );

    const tog = a11y_platform.map_windows_event(.{ .state_changed = .{
        .id = make_id(6),
        .role = .toggle,
        .old = .{ .on = false },
        .new = .{ .on = true },
    } });
    try std.testing.expectEqual(a11y_platform.UiaEvent.automation_property_changed, tog.event);
    try std.testing.expectEqual(a11y_platform.UiaProperty.toggle_state, tog.property.?);

    const focus = a11y_platform.map_windows_event(.{ .focus_changed = .{
        .old = make_id(1),
        .new = make_id(2),
    } });
    try std.testing.expectEqual(a11y_platform.UiaEvent.automation_focus_changed, focus.event);
    try std.testing.expectEqual(a11y_platform.UiaProperty.has_keyboard_focus, focus.property.?);
}

test "a11y platform: Bridge skips work when inactive or headless and dispatches when active" {
    const id_btn = make_id(42);
    const data1 = [_]command.UserData{.{
        .id = id_btn,
        .semantic = .toggle,
        .label = .{ .start = 0, .len = 4 },
        .semantic_state = .{ .on = false },
    }};
    const data2 = [_]command.UserData{.{
        .id = id_btn,
        .semantic = .toggle,
        .label = .{ .start = 0, .len = 4 },
        .semantic_state = .{ .on = true, .focused = true },
    }};
    const frame1: command.Frame = .{
        .metrics = PIXELS,
        .commands = &.{},
        .data = &data1,
        .text = "Wrap",
    };
    const frame2: command.Frame = .{
        .metrics = PIXELS,
        .commands = &.{},
        .data = &data2,
        .text = "Wrap",
    };

    // Headless bridge performs zero tree/diff work.
    var headless_bridge = a11y_platform.Bridge.init(gpa, .{
        .backend = .macos_nsaccessibility,
        .headless = true,
    });
    defer headless_bridge.deinit();
    try std.testing.expectEqual(
        a11y_platform.UpdateResult.skipped,
        try headless_bridge.update_frame(&frame1, null),
    );
    try std.testing.expectEqual(@as(u64, 1), headless_bridge.frames_skipped);
    try std.testing.expect(headless_bridge.current_tree().is_empty());

    // Active bridge builds tree, diffs subsequent frames, and translates events cleanly.
    var active_bridge = a11y_platform.Bridge.init(gpa, .{
        .backend = .macos_nsaccessibility,
        .headless = true,
        .force_active = true,
    });
    defer active_bridge.deinit();

    const first = try active_bridge.update_frame(&frame1, null);
    try std.testing.expectEqual(a11y_platform.UpdateResult{ .updated = 1 }, first);
    try std.testing.expectEqual(@as(usize, 1), active_bridge.last_events.len);
    try std.testing.expectEqual(
        a11y_platform.NsNotification.created,
        active_bridge.last_events[0].macos_nsaccessibility.notification,
    );

    // Repeating an identical frame reports unchanged without emitting events.
    try std.testing.expectEqual(
        a11y_platform.UpdateResult.unchanged,
        try active_bridge.update_frame(&frame1, null),
    );

    // State + focus change emits translated value_changed + focused_ui_element_changed.
    const second = try active_bridge.update_frame(&frame2, null);
    try std.testing.expectEqual(a11y_platform.UpdateResult{ .updated = 2 }, second);
    try std.testing.expectEqual(
        a11y_platform.NsNotification.value_changed,
        active_bridge.last_events[0].macos_nsaccessibility.notification,
    );
    try std.testing.expectEqual(
        a11y_platform.NsNotification.focused_ui_element_changed,
        active_bridge.last_events[1].macos_nsaccessibility.notification,
    );

    // Turning assistive technology off clears retained state and skips subsequent frames.
    active_bridge.set_force_active(false);
    try std.testing.expectEqual(
        a11y_platform.UpdateResult.skipped,
        try active_bridge.update_frame(&frame2, null),
    );
    try std.testing.expect(active_bridge.current_tree().is_empty());
    try std.testing.expectEqual(@as(usize, 0), active_bridge.last_events.len);
}

test "a11y platform: Windows UIA bridge translates diffs and noop backend emits nothing" {
    const id_tab = make_id(77);
    const data1 = [_]command.UserData{.{
        .id = id_tab,
        .semantic = .tab,
        .label = .{ .start = 0, .len = 4 },
        .semantic_state = .{ .selected = false },
    }};
    const data2 = [_]command.UserData{.{
        .id = id_tab,
        .semantic = .tab,
        .label = .{ .start = 0, .len = 4 },
        .semantic_state = .{ .selected = true },
    }};
    const frame1: command.Frame = .{
        .metrics = PIXELS,
        .commands = &.{},
        .data = &data1,
        .text = "Logs",
    };
    const frame2: command.Frame = .{
        .metrics = PIXELS,
        .commands = &.{},
        .data = &data2,
        .text = "Logs",
    };

    var win_bridge = a11y_platform.Bridge.init(gpa, .{
        .backend = .windows_uia,
        .headless = true,
        .force_active = true,
    });
    defer win_bridge.deinit();

    _ = try win_bridge.update_frame(&frame1, null);
    const res = try win_bridge.update_frame(&frame2, null);
    try std.testing.expectEqual(a11y_platform.UpdateResult{ .updated = 1 }, res);
    try std.testing.expectEqual(
        a11y_platform.UiaEvent.selection_item_selected,
        win_bridge.last_events[0].windows_uia.notification.event,
    );
    try std.testing.expectEqual(
        a11y_platform.UiaProperty.selection_item_is_selected,
        win_bridge.last_events[0].windows_uia.notification.property.?,
    );

    // No-op backend skips unconditionally unless forced, and translates to zero events.
    var noop_bridge = a11y_platform.Bridge.init(gpa, .{ .backend = .noop });
    defer noop_bridge.deinit();
    try std.testing.expectEqual(
        a11y_platform.UpdateResult.skipped,
        try noop_bridge.update_frame(&frame1, null),
    );
}
