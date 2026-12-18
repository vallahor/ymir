const std = @import("std");
const ymui = @import("ymui");
const a11y_platform = @import("a11y_platform.zig");
const a11y_linux = @import("a11y_linux.zig");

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

/// One node of a hand-built scene; `parent` indexes the scene (`NO_PARENT`: a root).
const SceneNode = struct {
    role: a11y.Role,
    parent: u32 = NO_PARENT,
    name: []const u8,
    value: []const u8 = "",
    state: a11y.State = .{},
    rect: metrics.Rect,
};

const NO_PARENT = std.math.maxInt(u32);

/// A realistic window: the timeline, the composer, the command palette and a status line,
/// with every `ymui.a11y.Role` once or more.
const SCENE = [_]SceneNode{
    .{
        .role = .group,
        .name = "Ymir",
        .rect = .{ .x = 0, .y = 0, .width = 640, .height = 480 },
    },
    .{
        .role = .group,
        .parent = 0,
        .name = "Timeline",
        .rect = .{ .x = 0, .y = 0, .width = 640, .height = 300 },
    },
    .{
        .role = .heading,
        .parent = 1,
        .name = "Session",
        .rect = .{ .x = 8, .y = 8, .width = 200, .height = 20 },
    },
    .{
        .role = .list_item,
        .parent = 1,
        .name = "Fix the build",
        .state = .{ .selected = true },
        .rect = .{ .x = 8, .y = 32, .width = 624, .height = 40 },
    },
    .{
        .role = .text,
        .parent = 1,
        .name = "Build passed",
        .rect = .{ .x = 8, .y = 76, .width = 300, .height = 18 },
    },
    .{
        .role = .link,
        .parent = 1,
        .name = "docs/gate.md",
        .rect = .{ .x = 8, .y = 98, .width = 90, .height = 18 },
    },
    .{
        .role = .image,
        .parent = 1,
        .name = "Diagram",
        .rect = .{ .x = 8, .y = 120, .width = 64, .height = 64 },
    },
    .{
        .role = .table,
        .parent = 1,
        .name = "Results",
        .rect = .{ .x = 80, .y = 120, .width = 300, .height = 40 },
    },
    .{
        .role = .row,
        .parent = 7,
        .name = "Row 1",
        .rect = .{ .x = 80, .y = 120, .width = 300, .height = 20 },
    },
    .{
        .role = .cell,
        .parent = 8,
        .name = "check",
        .value = "pass",
        .rect = .{ .x = 80, .y = 120, .width = 150, .height = 20 },
    },
    .{
        .role = .tree_item,
        .parent = 1,
        .name = "src",
        .state = .{ .expanded = true },
        .rect = .{ .x = 8, .y = 190, .width = 120, .height = 18 },
    },
    .{
        .role = .progress,
        .parent = 1,
        .name = "Running tests",
        .value = "40%",
        .rect = .{ .x = 8, .y = 212, .width = 200, .height = 6 },
    },
    .{
        .role = .none,
        .parent = 1,
        .name = "",
        .rect = .{ .x = 8, .y = 222, .width = 624, .height = 1 },
    },
    .{
        .role = .group,
        .parent = 0,
        .name = "Composer",
        .rect = .{ .x = 0, .y = 300, .width = 640, .height = 150 },
    },
    .{
        .role = .text_field,
        .parent = 13,
        .name = "Prompt",
        .value = "日本語",
        .state = .{ .focused = true },
        .rect = .{ .x = 8, .y = 308, .width = 520, .height = 60 },
    },
    .{
        .role = .button,
        .parent = 13,
        .name = "Send",
        .rect = .{ .x = 536, .y = 308, .width = 96, .height = 28 },
    },
    .{
        .role = .toggle,
        .parent = 13,
        .name = "Plan mode",
        .state = .{ .on = true },
        .rect = .{ .x = 8, .y = 376, .width = 100, .height = 24 },
    },
    .{
        .role = .choice,
        .parent = 13,
        .name = "Model",
        .value = "fable",
        .rect = .{ .x = 116, .y = 376, .width = 120, .height = 24 },
    },
    .{
        .role = .segmented,
        .parent = 13,
        .name = "Effort",
        .rect = .{ .x = 244, .y = 376, .width = 160, .height = 24 },
    },
    .{
        .role = .radio,
        .parent = 18,
        .name = "High",
        .state = .{ .on = true },
        .rect = .{ .x = 244, .y = 376, .width = 80, .height = 24 },
    },
    .{
        .role = .checkbox,
        .parent = 13,
        .name = "Auto-commit",
        .state = .{ .disabled = true },
        .rect = .{ .x = 412, .y = 376, .width = 110, .height = 24 },
    },
    .{
        .role = .slider,
        .parent = 13,
        .name = "Temperature",
        .value = "0.7",
        .rect = .{ .x = 8, .y = 408, .width = 200, .height = 24 },
    },
    .{
        .role = .dialog,
        .parent = 0,
        .name = "Command palette",
        .rect = .{ .x = 120, .y = 60, .width = 400, .height = 200 },
    },
    .{
        .role = .text_field,
        .parent = 22,
        .name = "Search commands",
        .value = "opn",
        .state = .{ .invalid = true },
        .rect = .{ .x = 128, .y = 68, .width = 384, .height = 28 },
    },
    .{
        .role = .menu,
        .parent = 22,
        .name = "Commands",
        .rect = .{ .x = 128, .y = 100, .width = 384, .height = 120 },
    },
    .{
        .role = .menu_item,
        .parent = 24,
        .name = "Open file",
        .state = .{ .selected = true },
        .rect = .{ .x = 128, .y = 100, .width = 384, .height = 24 },
    },
    .{
        .role = .menu_item,
        .parent = 24,
        .name = "Close tab",
        .rect = .{ .x = 128, .y = 124, .width = 384, .height = 24 },
    },
    .{
        .role = .tab,
        .parent = 22,
        .name = "Recent",
        .state = .{ .selected = true },
        .rect = .{ .x = 128, .y = 228, .width = 80, .height = 24 },
    },
    .{
        .role = .status,
        .parent = 0,
        .name = "3 tasks running",
        .rect = .{ .x = 0, .y = 456, .width = 640, .height = 24 },
    },
};

/// Builds a tree from `items`, in their order: ids 1..n, children in scene order.
fn build_scene(items: []const SceneNode) !a11y.Tree {
    var tree: a11y.Tree = .empty;
    errdefer tree.deinit(gpa);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    var children: std.ArrayList(a11y.NodeIndex) = .empty;
    defer children.deinit(gpa);
    var roots: std.ArrayList(a11y.NodeIndex) = .empty;
    defer roots.deinit(gpa);
    tree.nodes = try gpa.alloc(a11y.Node, items.len);
    for (items, tree.nodes, 0..) |item, *node, index| {
        const name_start: u32 = @intCast(text.items.len);
        try text.appendSlice(gpa, item.name);
        const value_start: u32 = @intCast(text.items.len);
        try text.appendSlice(gpa, item.value);
        node.* = .{
            .id = make_id(index + 1),
            .role = item.role,
            .parent = if (item.parent == NO_PARENT) .none else @fromBackingInt(item.parent),
            .rect = item.rect,
            .name = .{ .start = name_start, .len = @intCast(item.name.len) },
            .value = .{ .start = value_start, .len = @intCast(item.value.len) },
            .state = item.state,
        };
        if (item.state.focused) tree.focused = node.id;
        if (item.parent == NO_PARENT) {
            try roots.append(gpa, @fromBackingInt(@as(u32, @intCast(index))));
        }
    }
    for (tree.nodes, 0..) |*node, index| {
        node.first_child = @intCast(children.items.len);
        for (items, 0..) |item, child| {
            if (item.parent != index) continue;
            try children.append(gpa, @fromBackingInt(@as(u32, @intCast(child))));
        }
        node.child_count = @as(u32, @intCast(children.items.len)) - node.first_child;
    }
    tree.children = try children.toOwnedSlice(gpa);
    tree.roots = try roots.toOwnedSlice(gpa);
    tree.text = try text.toOwnedSlice(gpa);
    return tree;
}

fn dump(backend: a11y_platform.Backend, tree: *const a11y.Tree) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try a11y_platform.format_tree_dump(backend, tree, &out.writer);
    return out.toOwnedSlice();
}

test "a11y platform: the scene has every role" {
    var seen: std.EnumSet(a11y.Role) = .empty;
    for (SCENE) |node| seen.insert(node.role);
    try std.testing.expectEqual(std.enums.values(a11y.Role).len, seen.count());
}

test "a11y platform: macOS AX tree dump" {
    var tree = try build_scene(&SCENE);
    defer tree.deinit(gpa);
    const text = try dump(.macos_nsaccessibility, &tree);
    defer gpa.free(text);
    try std.testing.expectEqualStrings(MACOS_DUMP, text);
}

test "a11y platform: Windows UIA tree dump" {
    var tree = try build_scene(&SCENE);
    defer tree.deinit(gpa);
    const text = try dump(.windows_uia, &tree);
    defer gpa.free(text);
    try std.testing.expectEqualStrings(WINDOWS_DUMP, text);
}

test "a11y platform: Linux AT-SPI tree dump" {
    var tree = try build_scene(&SCENE);
    defer tree.deinit(gpa);
    const text = try dump(.linux_atspi, &tree);
    defer gpa.free(text);
    try std.testing.expectEqualStrings(LINUX_DUMP, text);
}
const MACOS_DUMP =
    "AXGroup \"Ymir\" [AXEnabled] @0,0 640x480\n" ++
    "  AXGroup \"Timeline\" [AXEnabled] @0,0 640x300\n" ++
    "    AXStaticText \"Session\" [AXEnabled] @8,8 200x20\n" ++
    "    AXRow \"Fix the build\" [AXEnabled AXSelected] @8,32 624x40\n" ++
    "    AXStaticText \"Build passed\" [AXEnabled] @8,76 300x18\n" ++
    "    AXLink \"docs/gate.md\" [AXEnabled] @8,98 90x18\n" ++
    "    AXImage \"Diagram\" [AXEnabled] @8,120 64x64\n" ++
    "    AXTable \"Results\" [AXEnabled] @80,120 300x40\n" ++
    "      AXRow \"Row 1\" [AXEnabled] @80,120 300x20\n" ++
    "        AXCell \"check\" value=\"pass\" [AXEnabled] @80,120 150x20\n" ++
    "    AXRow/AXOutlineRow \"src\" [AXEnabled AXExpanded] @8,190 120x18\n" ++
    "    AXProgressIndicator \"Running tests\" value=\"40%\" [AXEnabled] @8,212" ++
    " 200x6\n" ++
    "    AXUnknown \"\" [AXEnabled] @8,222 624x1\n" ++
    "  AXGroup \"Composer\" [AXEnabled] @0,300 640x150\n" ++
    "    AXTextField \"Prompt\" value=\"日本語\" [AXEnabled AXFocused] @8,308" ++
    " 520x60\n" ++
    "    AXButton \"Send\" [AXEnabled] @536,308 96x28\n" ++
    "    AXCheckBox/AXSwitch \"Plan mode\" [AXEnabled AXValue=1] @8,376 100x24\n" ++
    "    AXPopUpButton \"Model\" value=\"fable\" [AXEnabled] @116,376 120x24\n" ++
    "    AXRadioGroup \"Effort\" [AXEnabled] @244,376 160x24\n" ++
    "      AXRadioButton \"High\" [AXEnabled AXValue=1] @244,376 80x24\n" ++
    "    AXCheckBox \"Auto-commit\" [] @412,376 110x24\n" ++
    "    AXSlider \"Temperature\" value=\"0.7\" [AXEnabled] @8,408 200x24\n" ++
    "  AXSheet/AXDialog \"Command palette\" [AXEnabled] @120,60 400x200\n" ++
    "    AXTextField \"Search commands\" value=\"opn\" [AXEnabled AXInvalid]" ++
    " @128,68 384x28\n" ++
    "    AXMenu \"Commands\" [AXEnabled] @128,100 384x120\n" ++
    "      AXMenuItem \"Open file\" [AXEnabled AXSelected] @128,100 384x24\n" ++
    "      AXMenuItem \"Close tab\" [AXEnabled] @128,124 384x24\n" ++
    "    AXRadioButton/AXTabButton \"Recent\" [AXEnabled AXSelected] @128,228" ++
    " 80x24\n" ++
    "  AXStaticText \"3 tasks running\" [AXEnabled] @0,456 640x24\n";

const WINDOWS_DUMP =
    "group(50026) \"Ymir\" [IsEnabled] @0,0 640x480\n" ++
    "  group(50026) \"Timeline\" [IsEnabled] @0,0 640x300\n" ++
    "    text(50020) \"Session\" [IsEnabled] @8,8 200x20\n" ++
    "    list_item(50007) \"Fix the build\" [IsEnabled IsKeyboardFocusable" ++
    " IsSelected] @8,32 624x40\n" ++
    "    text(50020) \"Build passed\" [IsEnabled] @8,76 300x18\n" ++
    "    hyperlink(50005) \"docs/gate.md\" [IsEnabled IsKeyboardFocusable]" ++
    " @8,98 90x18\n" ++
    "    image(50006) \"Diagram\" [IsEnabled] @8,120 64x64\n" ++
    "    table(50036) \"Results\" [IsEnabled] @80,120 300x40\n" ++
    "      data_item(50029) \"Row 1\" [IsEnabled] @80,120 300x20\n" ++
    "        data_item(50029) \"check\" value=\"pass\" [IsEnabled] @80,120 150x20\n" ++
    "    tree_item(50024) \"src\" [IsEnabled IsKeyboardFocusable" ++
    " ExpandCollapseState=Expanded] @8,190 120x18\n" ++
    "    progress_bar(50012) \"Running tests\" value=\"40%\" [IsEnabled] @8,212" ++
    " 200x6\n" ++
    "    custom(50025) \"\" [IsEnabled] @8,222 624x1\n" ++
    "  group(50026) \"Composer\" [IsEnabled] @0,300 640x150\n" ++
    "    edit(50004) \"Prompt\" value=\"日本語\" [IsEnabled" ++
    " IsKeyboardFocusable HasKeyboardFocus] @8,308 520x60\n" ++
    "    button(50000) \"Send\" [IsEnabled IsKeyboardFocusable] @536,308 96x28\n" ++
    "    check_box(50002) \"Plan mode\" [IsEnabled IsKeyboardFocusable" ++
    " ToggleState=On] @8,376 100x24\n" ++
    "    combo_box(50003) \"Model\" value=\"fable\" [IsEnabled" ++
    " IsKeyboardFocusable] @116,376 120x24\n" ++
    "    group(50026) \"Effort\" [IsEnabled] @244,376 160x24\n" ++
    "      radio_button(50013) \"High\" [IsEnabled IsKeyboardFocusable" ++
    " ToggleState=On] @244,376 80x24\n" ++
    "    check_box(50002) \"Auto-commit\" [] @412,376 110x24\n" ++
    "    slider(50015) \"Temperature\" value=\"0.7\" [IsEnabled" ++
    " IsKeyboardFocusable] @8,408 200x24\n" ++
    "  window(50032) \"Command palette\" [IsEnabled] @120,60 400x200\n" ++
    "    edit(50004) \"Search commands\" value=\"opn\" [IsEnabled" ++
    " IsKeyboardFocusable] @128,68 384x28\n" ++
    "    menu(50009) \"Commands\" [IsEnabled] @128,100 384x120\n" ++
    "      menu_item(50011) \"Open file\" [IsEnabled IsKeyboardFocusable" ++
    " IsSelected] @128,100 384x24\n" ++
    "      menu_item(50011) \"Close tab\" [IsEnabled IsKeyboardFocusable]" ++
    " @128,124 384x24\n" ++
    "    tab_item(50019) \"Recent\" [IsEnabled IsKeyboardFocusable IsSelected]" ++
    " @128,228 80x24\n" ++
    "  status_bar(50017) \"3 tasks running\" [IsEnabled LiveSetting=Polite]" ++
    " @0,456 640x24\n";

const LINUX_DUMP =
    "panel(39) \"Ymir\" [enabled sensitive showing visible] @0,0 640x480\n" ++
    "  panel(39) \"Timeline\" [enabled sensitive showing visible] @0,0 640x300\n" ++
    "    heading(83) \"Session\" [enabled sensitive showing visible read_only]" ++
    " @8,8 200x20\n" ++
    "    list item(32) \"Fix the build\" [enabled focusable selectable selected" ++
    " sensitive showing visible] @8,32 624x40\n" ++
    "    label(29) \"Build passed\" [enabled sensitive showing visible" ++
    " read_only] @8,76 300x18\n" ++
    "    link(88) \"docs/gate.md\" [enabled focusable sensitive showing" ++
    " visible] @8,98 90x18\n" ++
    "    image(27) \"Diagram\" [enabled sensitive showing visible read_only]" ++
    " @8,120 64x64\n" ++
    "    table(55) \"Results\" [enabled sensitive showing visible] @80,120" ++
    " 300x40\n" ++
    "      table row(90) \"Row 1\" [enabled selectable sensitive showing" ++
    " visible] @80,120 300x20\n" ++
    "        table cell(56) \"check\" value=\"pass\" [enabled focusable" ++
    " selectable sensitive showing visible] @80,120 150x20\n" ++
    "    tree item(91) \"src\" [enabled expandable expanded focusable" ++
    " selectable sensitive showing visible] @8,190 120x18\n" ++
    "    progress bar(42) \"Running tests\" value=\"40%\" [busy enabled sensitive" ++
    " showing visible] @8,212 200x6\n" ++
    "    unknown(67) \"\" [enabled sensitive showing visible] @8,222 624x1\n" ++
    "  panel(39) \"Composer\" [enabled sensitive showing visible] @0,300" ++
    " 640x150\n" ++
    "    entry(79) \"Prompt\" value=\"日本語\" [editable enabled focusable" ++
    " focused sensitive showing visible] @8,308 520x60\n" ++
    "    push button(43) \"Send\" [enabled focusable sensitive showing visible]" ++
    " @536,308 96x28\n" ++
    "    toggle button(62) \"Plan mode\" [checked enabled focusable sensitive" ++
    " showing visible checkable] @8,376 100x24\n" ++
    "    combo box(11) \"Model\" value=\"fable\" [enabled expandable focusable" ++
    " selectable sensitive showing visible] @116,376 120x24\n" ++
    "    grouping(99) \"Effort\" [enabled sensitive showing visible] @244,376" ++
    " 160x24\n" ++
    "      radio button(44) \"High\" [checked enabled focusable sensitive" ++
    " showing visible checkable] @244,376 80x24\n" ++
    "    check box(7) \"Auto-commit\" [showing visible checkable] @412,376" ++
    " 110x24\n" ++
    "    slider(51) \"Temperature\" value=\"0.7\" [enabled focusable sensitive" ++
    " showing visible] @8,408 200x24\n" ++
    "  dialog(16) \"Command palette\" [enabled modal sensitive showing visible]" ++
    " @120,60 400x200\n" ++
    "    entry(79) \"Search commands\" value=\"opn\" [editable enabled focusable" ++
    " sensitive showing visible invalid_entry] @128,68 384x28\n" ++
    "    menu(33) \"Commands\" [enabled sensitive showing visible] @128,100" ++
    " 384x120\n" ++
    "      menu item(35) \"Open file\" [enabled focusable selectable selected" ++
    " sensitive showing visible] @128,100 384x24\n" ++
    "      menu item(35) \"Close tab\" [enabled focusable selectable sensitive" ++
    " showing visible] @128,124 384x24\n" ++
    "    page tab(37) \"Recent\" [enabled focusable selectable selected" ++
    " sensitive showing visible] @128,228 80x24\n" ++
    "  status bar(54) \"3 tasks running\" [enabled sensitive showing visible" ++
    " read_only] @0,456 640x24\n";

test "a11y platform: Linux AT-SPI maps every role, state and object path" {
    inline for (std.enums.values(a11y.Role)) |role| {
        try std.testing.expect(a11y_linux.map_role(role).role_name().len > 0);
        const interfaces = a11y_linux.interfaces_of(role);
        try std.testing.expect(interfaces.contains(.accessible));
        try std.testing.expect(interfaces.contains(.component));
    }
    try std.testing.expectEqual(a11y_linux.AtSpiRole.entry, a11y_linux.map_role(.text_field));
    try std.testing.expectEqual(79, @backingInt(a11y_linux.map_role(.text_field)));
    try std.testing.expectEqual(43, @backingInt(a11y_linux.map_role(.button)));
    try std.testing.expect(a11y_linux.interfaces_of(.text_field).contains(.text));
    try std.testing.expect(a11y_linux.interfaces_of(.slider).contains(.value));
    try std.testing.expect(a11y_linux.interfaces_of(.button).contains(.action));
    try std.testing.expectEqualStrings(
        "org.a11y.atspi.Accessible",
        a11y_linux.Interface.accessible.dbus_name(),
    );

    const set: a11y_linux.StateSet = .initMany(&.{ .enabled, .focused, .read_only });
    const words = a11y_linux.state_words(set);
    try std.testing.expectEqual((1 << 8) | (1 << 12), words[0]);
    try std.testing.expectEqual(1 << (43 - 32), words[1]);

    var buffer: [a11y_linux.OBJECT_PATH_BYTES_MAX]u8 = undefined;
    const path = a11y_linux.object_path(&buffer, make_id(42));
    try std.testing.expectEqualStrings("/org/ymir/a11y/accessible/42", path);
    const parsed = try a11y_linux.parse_object_path(path);
    try std.testing.expectEqual(make_id(42), parsed.node);
    const root = try a11y_linux.parse_object_path(a11y_linux.ROOT_PATH);
    try std.testing.expect(root == .root);
    const prefix = a11y_linux.OBJECT_PATH_PREFIX;
    try std.testing.expectError(error.UnknownObject, a11y_linux.parse_object_path("/org/x"));
    try std.testing.expectError(error.UnknownObject, a11y_linux.parse_object_path(prefix ++ "0"));
    try std.testing.expectError(error.UnknownObject, a11y_linux.parse_object_path(prefix ++ "x"));
}

test "a11y platform: Linux AT-SPI bridge emits checked, then focused" {
    const id_toggle = make_id(9);
    const data1 = [_]command.UserData{.{
        .id = id_toggle,
        .semantic = .toggle,
        .label = .{ .start = 0, .len = 4 },
    }};
    const data2 = [_]command.UserData{.{
        .id = id_toggle,
        .semantic = .toggle,
        .label = .{ .start = 0, .len = 4 },
        .semantic_state = .{ .on = true, .focused = true },
    }};
    const frame1: command.Frame = .{
        .metrics = PIXELS,
        .commands = &.{},
        .data = &data1,
        .text = "Plan",
    };
    const frame2: command.Frame = .{
        .metrics = PIXELS,
        .commands = &.{},
        .data = &data2,
        .text = "Plan",
    };
    var bridge = a11y_platform.Bridge.init(gpa, .{
        .backend = .linux_atspi,
        .headless = true,
        .force_active = true,
    });
    defer bridge.deinit();
    const first = try bridge.update_frame(&frame1, null);
    try std.testing.expectEqual(a11y_platform.UpdateResult{ .updated = 1 }, first);
    const added = bridge.last_events[0].linux_atspi;
    try std.testing.expectEqual(a11y_linux.Member.children_changed, added.signal.member);
    try std.testing.expectEqual(a11y_linux.Detail.add, added.signal.detail);
    try std.testing.expectEqual(id_toggle, added.target);

    const second = try bridge.update_frame(&frame2, null);
    try std.testing.expectEqual(a11y_platform.UpdateResult{ .updated = 2 }, second);
    const checked = bridge.last_events[0].linux_atspi.signal;
    try std.testing.expectEqual(a11y_linux.Member.state_changed, checked.member);
    try std.testing.expectEqual(a11y_linux.Detail.checked, checked.detail);
    try std.testing.expectEqual(1, checked.detail1);
    const focused = bridge.last_events[1].linux_atspi.signal;
    try std.testing.expectEqual(a11y_linux.Detail.focused, focused.detail);
    try std.testing.expectEqualStrings("StateChanged", focused.member.dbus_name());
}

test "a11y platform: Windows UIA status changes are live regions" {
    const id_status = make_id(5);
    const data = [_]command.UserData{.{
        .id = id_status,
        .semantic = .status,
        .label = .{ .start = 0, .len = 4 },
    }};
    const frame1: command.Frame = .{
        .metrics = PIXELS,
        .commands = &.{},
        .data = &data,
        .text = "Busy",
    };
    const frame2: command.Frame = .{
        .metrics = PIXELS,
        .commands = &.{},
        .data = &data,
        .text = "Done",
    };
    var bridge = a11y_platform.Bridge.init(gpa, .{
        .backend = .windows_uia,
        .headless = true,
        .force_active = true,
    });
    defer bridge.deinit();
    _ = try bridge.update_frame(&frame1, null);
    const result = try bridge.update_frame(&frame2, null);
    try std.testing.expectEqual(a11y_platform.UpdateResult{ .updated = 1 }, result);
    const notification = bridge.last_events[0].windows_uia.notification;
    try std.testing.expectEqual(a11y_platform.UiaEvent.live_region_changed, notification.event);
    try std.testing.expectEqual(a11y_platform.UiaProperty.name, notification.property.?);
}

test "a11y platform: Windows UIA fragments navigate the scene" {
    var tree = try build_scene(&SCENE);
    defer tree.deinit(gpa);
    const index = struct {
        fn of(raw: u32) a11y.NodeIndex {
            return @fromBackingInt(raw);
        }
    }.of;
    const nav = a11y_platform.uia_navigate;
    const timeline = index(1);
    try std.testing.expectEqual(index(0), nav(&tree, .none, .first_child));
    try std.testing.expectEqual(index(0), nav(&tree, timeline, .parent));
    try std.testing.expectEqual(index(2), nav(&tree, timeline, .first_child));
    try std.testing.expectEqual(index(12), nav(&tree, timeline, .last_child));
    try std.testing.expectEqual(index(13), nav(&tree, timeline, .next_sibling));
    const none: a11y.NodeIndex = .none;
    try std.testing.expectEqual(none, nav(&tree, timeline, .previous_sibling));
    // The composer's next sibling is the palette, whose next is the status line, then none.
    try std.testing.expectEqual(index(22), nav(&tree, index(13), .next_sibling));
    try std.testing.expectEqual(index(28), nav(&tree, index(22), .next_sibling));
    try std.testing.expectEqual(none, nav(&tree, index(28), .next_sibling));

    const composer = a11y_platform.uia_element(&tree, tree.node_at(index(14)).*);
    try std.testing.expectEqual(a11y_platform.UiaControlType.edit, composer.control_type);
    try std.testing.expectEqualStrings("Prompt", composer.name);
    try std.testing.expectEqualStrings("日本語", composer.value);
    try std.testing.expect(composer.is_enabled);
    try std.testing.expect(composer.has_keyboard_focus);
    try std.testing.expectEqual(520, composer.bounds.width);
}

test "a11y platform: inactive assistive technology costs no allocation on every backend" {
    const data = [_]command.UserData{.{
        .id = make_id(1),
        .semantic = .button,
        .label = .{ .start = 0, .len = 4 },
    }};
    const frame: command.Frame = .{
        .metrics = PIXELS,
        .commands = &.{},
        .data = &data,
        .text = "Send",
    };
    inline for (std.enums.values(a11y_platform.Backend)) |backend| {
        var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = 0 });
        // Headless: no OS query at all, so the test never reaches a real screen reader.
        var bridge = a11y_platform.Bridge.init(failing.allocator(), .{
            .backend = backend,
            .headless = true,
        });
        defer bridge.deinit();
        for (0..3) |_| {
            const result = try bridge.update_frame(&frame, null);
            try std.testing.expectEqual(a11y_platform.UpdateResult.skipped, result);
        }
        try std.testing.expectEqual(0, failing.allocations);
        try std.testing.expectEqual(3, bridge.frames_skipped);
    }
}
const a11y_uia = @import("a11y_uia.zig");

fn uia_method(comptime T: type, object: *a11y_uia.Object, slot: usize) *const T {
    return @ptrCast(@alignCast(object.vtable[slot]));
}

const UiaRelease = fn (*a11y_uia.Object) callconv(a11y_uia.WINAPI) u32;
const UiaQuery = fn (
    *a11y_uia.Object,
    *const std.os.windows.GUID,
    ?*?*a11y_uia.Object,
) callconv(a11y_uia.WINAPI) a11y_uia.HRESULT;
const UiaNavigate = fn (
    *a11y_uia.Object,
    i32,
    ?*?*a11y_uia.Object,
) callconv(a11y_uia.WINAPI) a11y_uia.HRESULT;
const UiaProperty = fn (
    *a11y_uia.Object,
    i32,
    ?*a11y_uia.Variant,
) callconv(a11y_uia.WINAPI) a11y_uia.HRESULT;
const UiaGet = fn (
    *a11y_uia.Object,
    ?*?*a11y_uia.Object,
) callconv(a11y_uia.WINAPI) a11y_uia.HRESULT;
const UiaPoint = fn (
    *a11y_uia.Object,
    f64,
    f64,
    ?*?*a11y_uia.Object,
) callconv(a11y_uia.WINAPI) a11y_uia.HRESULT;

fn uia_release(object: *a11y_uia.Object) u32 {
    return uia_method(UiaRelease, object, a11y_uia.Slot.release)(object);
}

test "a11y platform: Windows UIA COM elements serve the scene and free on release" {
    var tree = try build_scene(&SCENE);
    defer tree.deinit(gpa);
    const host = try a11y_uia.Host.create(gpa);
    host.tree = tree;
    const root = try a11y_uia.Element.create(host, .none);

    // The root answers the fragment root interface; a node does not.
    var found: ?*a11y_uia.Object = null;
    const query = uia_method(UiaQuery, &root.simple, a11y_uia.Slot.query);
    const q_res = query(&root.simple, &a11y_uia.IID_FRAGMENT_ROOT, &found);
    try std.testing.expectEqual(a11y_uia.S_OK, q_res);
    try std.testing.expectEqual(&root.fragment_root, found.?);
    try std.testing.expectEqual(1, uia_release(found.?));

    // The root's first child is the window group, whose parent is the root again.
    var child: ?*a11y_uia.Object = null;
    const navigate = uia_method(UiaNavigate, &root.fragment, a11y_uia.Slot.fragment_navigate);
    const first_child: i32 = @backingInt(a11y_platform.UiaNavigateDirection.first_child);
    try std.testing.expectEqual(a11y_uia.S_OK, navigate(&root.fragment, first_child, &child));
    const group = child.?;
    var parent: ?*a11y_uia.Object = null;
    const to_parent: i32 = @backingInt(a11y_platform.UiaNavigateDirection.parent);
    try std.testing.expectEqual(a11y_uia.S_OK, navigate(group, to_parent, &parent));
    try std.testing.expect(parent != null);
    try std.testing.expectEqual(0, uia_release(parent.?));
    var none: ?*a11y_uia.Object = null;
    try std.testing.expectEqual(a11y_uia.S_OK, navigate(&root.fragment, to_parent, &none));
    try std.testing.expectEqual(null, none);
    try std.testing.expectEqual(a11y_uia.E_INVALIDARG, navigate(&root.fragment, 9, &none));
    const node_query = uia_method(UiaQuery, group, a11y_uia.Slot.query);
    try std.testing.expectEqual(
        a11y_uia.E_NOINTERFACE,
        node_query(group, &a11y_uia.IID_FRAGMENT_ROOT, &found),
    );
    try std.testing.expectEqual(0, uia_release(group));

    // The focus is the composer, an enabled edit field.
    var focus: ?*a11y_uia.Object = null;
    const get_focus = uia_method(UiaGet, &root.fragment_root, a11y_uia.Slot.root_focus);
    try std.testing.expectEqual(a11y_uia.S_OK, get_focus(&root.fragment_root, &focus));
    const composer = focus.?;
    var simple: ?*a11y_uia.Object = null;
    try std.testing.expectEqual(
        a11y_uia.S_OK,
        uia_method(UiaQuery, composer, a11y_uia.Slot.query)(
            composer,
            &a11y_uia.IID_SIMPLE,
            &simple,
        ),
    );
    var value: a11y_uia.Variant = .{};
    const property = uia_method(UiaProperty, simple.?, a11y_uia.Slot.simple_property_value);
    const control_type: i32 = @backingInt(a11y_platform.UiaProperty.control_type);
    try std.testing.expectEqual(a11y_uia.S_OK, property(simple.?, control_type, &value));
    try std.testing.expectEqual(a11y_uia.VarType.i4, value.tag);
    const edit: i32 = @backingInt(a11y_platform.UiaControlType.edit);
    try std.testing.expectEqual(edit, value.value.i4);
    const enabled: i32 = @backingInt(a11y_platform.UiaProperty.is_enabled);
    try std.testing.expectEqual(a11y_uia.S_OK, property(simple.?, enabled, &value));
    try std.testing.expectEqual(a11y_uia.VarType.boolean, value.tag);
    try std.testing.expectEqual(-1, value.value.boolean);

    // A point inside the composer hits the composer.
    const box = tree.node_at(@fromBackingInt(14)).rect;
    const from_point = uia_method(
        UiaPoint,
        &root.fragment_root,
        a11y_uia.Slot.root_element_from_point,
    );
    var hit: ?*a11y_uia.Object = null;
    const x: f64 = box.x + box.width / 2;
    const y: f64 = box.y + box.height / 2;
    try std.testing.expectEqual(a11y_uia.S_OK, from_point(&root.fragment_root, x, y, &hit));
    try std.testing.expectEqual(0, uia_release(hit.?));

    // A gone node reports itself unavailable, also after the bridge detaches.
    host.tree = .empty;
    try std.testing.expectEqual(
        a11y_uia.UIA_E_ELEMENTNOTAVAILABLE,
        property(simple.?, control_type, &value),
    );
    host.detach();
    try std.testing.expectEqual(
        a11y_uia.UIA_E_ELEMENTNOTAVAILABLE,
        navigate(&root.fragment, first_child, &none),
    );
    try std.testing.expectEqual(1, uia_release(simple.?));
    try std.testing.expectEqual(0, uia_release(composer));
    // The last element frees the host; the testing allocator reports any leak.
    try std.testing.expectEqual(0, root.release());
}

test "a11y platform: Windows UIA runtime ids and screen rectangles" {
    const ids = a11y_uia.runtime_id_of(make_id(0x0000_0002_0000_0001));
    try std.testing.expectEqual([3]i32{ a11y_uia.APPEND_RUNTIME_ID, 1, 2 }, ids);
    const rect = a11y_uia.screen_rect(
        .{ .x = 10, .y = 20, .width = 30, .height = 40 },
        .{ .x = 100, .y = 200, .scale = 2 },
    );
    const expected: a11y_uia.UiaRect = .{ .left = 120, .top = 240, .width = 60, .height = 80 };
    try std.testing.expectEqual(expected, rect);
}

test "a11y platform: Linux AT-SPI names cut at a codepoint and a NUL" {
    var buffer: [a11y_linux.TEXT_BYTES_MAX:0]u8 = undefined;
    // 86 three-byte codepoints: the cut at 256 bytes falls inside the 86th.
    var long: [86 * 3]u8 = undefined;
    for (0..86) |position| @memcpy(long[position * 3 ..][0..3], "語");
    const kept = a11y_linux.dbus_text(&buffer, &long);
    try std.testing.expectEqual(255, kept.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(kept));
    try std.testing.expectEqualStrings("ab", a11y_linux.dbus_text(&buffer, "ab\x00cd"));
    try std.testing.expectEqualStrings("", a11y_linux.dbus_text(&buffer, "a\xffb"));
}
