const std = @import("std");
const a11y = @import("ymui").a11y;
const command = @import("ymui").command;
const context = @import("ymui").context;
const element = @import("ymui").element;
const id_file = @import("ymui").id;
const metrics = @import("ymui").metrics;
const renderer = @import("ymui").renderer;
const testing = @import("ymui").testing;
const Checkbox = @import("../controls/checkbox.zig");
const IconButton = @import("../controls/icon_button.zig");
const Tabs = @import("../containers/tabs.zig");
const TextField = @import("../controls/text_field.zig");
const Toggle = @import("../controls/kit_toggle.zig");

const gpa = std.testing.allocator;
const Context = context.Context;
const Error = context.Error;
const Id = id_file.Id;
const Testing = testing.Testing;

const PIXELS = metrics.Metrics.pixels(.{ .width = 640, .height = 480 }, 1);

fn find_by_name(tree: *const a11y.Tree, role: a11y.Role, name: []const u8) ?a11y.Node {
    for (tree.nodes) |node| {
        if (node.role == role and std.mem.eql(u8, tree.name_of(node), name)) return node;
    }
    return null;
}

fn count_event_kind(d: *const a11y.Diff, kind: a11y.EventKind) usize {
    var count: usize = 0;
    for (d.events) |ev| {
        if (std.meta.activeTag(ev) == kind) count += 1;
    }
    return count;
}

test "a11y tree: skips decorative layout boxes and preserves semantic parent-child hierarchy" {
    const Screen = struct {
        pub fn run(_: @This(), ctx: *Context) Error!void {
            _ = try element.box_begin(ctx, @src(), .{
                .semantic = .group,
                .accessible_label = "Settings Panel",
                .direction = .column,
                .padding = .md,
                .gap = .sm,
            });
            // Non-semantic layout wrapper must be flattened out of the semantic hierarchy.
            _ = try element.box_begin(ctx, @src(), .{ .padding = .sm, .gap = .xs });
            _ = try element.label(ctx, @src(), "General", .{ .semantic = .heading });
            _ = try element.box_begin(ctx, @src(), .{
                .semantic = .button,
                .accessible_label = "Save",
                .semantic_state = .{ .expanded = true },
                .fill = .surface,
                .padding = .xs,
            });
            element.box_end(ctx);
            element.box_end(ctx);
            element.box_end(ctx);
        }
    };

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();

    const frame = try renderer.run_frame(ctx, &t, Screen{});
    var tree = try a11y.build(gpa, &frame);
    defer tree.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 3), tree.nodes.len);
    try std.testing.expectEqual(@as(usize, 1), tree.roots.len);

    const group = tree.node_at(tree.roots[0]).*;
    try std.testing.expectEqual(a11y.Role.group, group.role);
    try std.testing.expectEqualStrings("Settings Panel", tree.name_of(group));
    try std.testing.expect(group.rect.width > 0);
    try std.testing.expect(group.rect.height > 0);

    const kids = tree.children_of(group);
    try std.testing.expectEqual(@as(usize, 2), kids.len);

    const heading = tree.node_at(kids[0]).*;
    try std.testing.expectEqual(a11y.Role.heading, heading.role);
    try std.testing.expectEqualStrings("General", tree.name_of(heading));
    try std.testing.expectEqual(tree.roots[0], heading.parent);

    const save_btn = tree.node_at(kids[1]).*;
    try std.testing.expectEqual(a11y.Role.button, save_btn.role);
    try std.testing.expectEqualStrings("Save", tree.name_of(save_btn));
    try std.testing.expect(save_btn.state.expanded);
    try std.testing.expect(save_btn.rect.width > 0);
}

test "a11y metadata: IconButton resolves explicit name, tooltip fallback, and icon tag" {
    const Screen = struct {
        pub fn run(_: @This(), ctx: *Context) Error!void {
            _ = try element.box_begin(ctx, @src(), .{ .padding = .sm, .gap = .sm });
            _ = try IconButton.button(ctx, @src(), .settings, .{
                .tag = "explicit",
                .accessible_name = "Open preferences",
                .tooltip_text = "Settings",
                .shape = .fixed,
                .side = 20,
            });
            _ = try IconButton.button(ctx, @src(), .copy, .{
                .tag = "from_tip",
                .tooltip_text = "Copy output",
                .shape = .row,
                .side = 20,
                .on = true,
            });
            _ = try IconButton.button(ctx, @src(), .close, .{
                .tag = "from_icon",
                .shape = .action,
                .side = 20,
            });
            element.box_end(ctx);
        }
    };

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();

    const frame = try renderer.run_frame(ctx, &t, Screen{});
    var tree = try a11y.build_with_context(gpa, &frame, ctx);
    defer tree.deinit(gpa);

    const explicit = find_by_name(&tree, .button, "Open preferences") orelse
        return error.TestUnexpectedResult;
    try std.testing.expect(!explicit.state.on);

    const from_tip = find_by_name(&tree, .button, "Copy output") orelse
        return error.TestUnexpectedResult;
    // Row icon button preserves stored `on` semantic state even when fill is unstyled.
    try std.testing.expect(from_tip.state.on);
    try std.testing.expect(from_tip.rect.width > 0);

    const from_icon = find_by_name(&tree, .button, "close") orelse
        return error.TestUnexpectedResult;
    try std.testing.expect(from_icon.rect.width > 0);
}

test "a11y metadata: Toggle/Checkbox store on state and Tabs store selected state" {
    const Screen = struct {
        toggle_on: *bool,
        checked: *bool,
        selected_tab: *u32,

        pub fn run(s: @This(), ctx: *Context) Error!void {
            _ = try element.box_begin(ctx, @src(), .{
                .direction = .column,
                .padding = .sm,
                .gap = .sm,
            });
            _ = try Toggle.draw(ctx, @src(), "Auto save", s.toggle_on, .{ .tag = "tog" });
            _ = try Checkbox.new(.{ .text = "cb" })
                .label("Confirm exit")
                .checked(s.checked)
                .tag("chk")
                .show(ctx, @src());
            const labels = [_][]const u8{ "Files", "Search", "Git" };
            _ = try Tabs.new(s.selected_tab, &labels)
                .accessible_label("Sidebar tabs")
                .show(ctx, @src());
            element.box_end(ctx);
        }
    };

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();

    var toggle_on = true;
    var checked = false;
    var selected_tab: u32 = 1;
    const screen: Screen = .{
        .toggle_on = &toggle_on,
        .checked = &checked,
        .selected_tab = &selected_tab,
    };

    const frame = try renderer.run_frame(ctx, &t, screen);
    var tree = try a11y.build(gpa, &frame);
    defer tree.deinit(gpa);

    const tog = find_by_name(&tree, .toggle, "Auto save") orelse
        return error.TestUnexpectedResult;
    try std.testing.expect(tog.state.on);
    try std.testing.expect(!tog.state.selected);

    const chk = find_by_name(&tree, .checkbox, "Confirm exit") orelse
        return error.TestUnexpectedResult;
    try std.testing.expect(!chk.state.on);

    const tab_files = find_by_name(&tree, .tab, "Files") orelse
        return error.TestUnexpectedResult;
    const tab_search = find_by_name(&tree, .tab, "Search") orelse
        return error.TestUnexpectedResult;
    const tab_git = find_by_name(&tree, .tab, "Git") orelse
        return error.TestUnexpectedResult;

    try std.testing.expect(!tab_files.state.selected);
    try std.testing.expect(tab_search.state.selected);
    try std.testing.expect(!tab_search.state.on);
    try std.testing.expect(!tab_git.state.selected);
}

test "a11y metadata: TextField without placeholder gets fallback name and exposes safe value" {
    const Screen = struct {
        plain: *TextField.TextBuffer,
        secret: *TextField.TextBuffer,
        multiline: *TextField.TextBuffer,

        pub fn run(s: @This(), ctx: *Context) Error!void {
            _ = try element.box_begin(ctx, @src(), .{
                .direction = .column,
                .padding = .sm,
                .gap = .sm,
            });
            _ = try TextField.new(.{ .text = "plain" })
                .value(s.plain)
                .tag("plain_field")
                .show(ctx, @src());
            _ = try TextField.new(.{ .text = "secret" })
                .value(s.secret)
                .presentation(.password)
                .tag("secret_field")
                .show(ctx, @src());
            _ = try TextField.draw_textarea(
                ctx,
                @src(),
                s.multiline,
                .{ .key = .{ .text = "multi" }, .tag = "multi_field", .lines = 3 },
                null,
                null,
            );
            element.box_end(ctx);
        }
    };

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();

    var plain_bytes: [64]u8 = undefined;
    var plain_buf: TextField.TextBuffer = .init(&plain_bytes);
    try plain_buf.set("hello world");

    var secret_bytes: [64]u8 = undefined;
    var secret_buf: TextField.TextBuffer = .init(&secret_bytes);
    try secret_buf.set("s3cr3t");

    var multi_bytes: [64]u8 = undefined;
    var multi_buf: TextField.TextBuffer = .init(&multi_bytes);
    try multi_buf.set("line 1");

    const screen: Screen = .{
        .plain = &plain_buf,
        .secret = &secret_buf,
        .multiline = &multi_buf,
    };

    const frame = try renderer.run_frame(ctx, &t, screen);
    var tree = try a11y.build_with_context(gpa, &frame, ctx);
    defer tree.deinit(gpa);

    const plain = find_by_name(&tree, .text_field, "Text field") orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("hello world", tree.value_of(plain));

    const secret = find_by_name(&tree, .text_field, "Password") orelse
        return error.TestUnexpectedResult;
    // Password fields must never expose plaintext bytes as accessible value.
    try std.testing.expectEqualStrings("", tree.value_of(secret));

    const multi = find_by_name(&tree, .text_field, "Text area") orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("line 1", tree.value_of(multi));
}

fn synthetic_frame(
    data: []const command.UserData,
    commands: []const command.Command,
    text: []const u8,
) command.Frame {
    return .{
        .metrics = PIXELS,
        .commands = commands,
        .data = data,
        .text = text,
    };
}

fn make_id(raw: u64) Id {
    return @fromBackingInt(raw);
}

test "a11y diff: emits minimal deterministic events for all change kinds and none when equal" {
    const id_root = make_id(10);
    const id_a = make_id(11);
    const id_b = make_id(12);
    const id_c = make_id(13);
    const id_d = make_id(14);

    // Frame 1 text: "Root" (0..4), "Alpha" (4..9), "Beta" (9..13), "Gamma" (13..18), "v1" (18..20)
    const text1 = "RootAlphaBetaGammav1";
    const data1 = [_]command.UserData{
        .{
            .id = id_root,
            .semantic = .group,
            .label = .{ .start = 0, .len = 4 },
        },
        .{
            .id = id_a,
            .parent = id_root,
            .semantic = .text_field,
            .label = .{ .start = 4, .len = 5 },
            .value = .{ .start = 18, .len = 2 },
            .semantic_state = .{ .focused = true },
        },
        .{
            .id = id_b,
            .parent = id_root,
            .semantic = .toggle,
            .label = .{ .start = 9, .len = 4 },
            .semantic_state = .{ .on = false },
        },
        .{
            .id = id_c,
            .parent = id_root,
            .semantic = .button,
            .label = .{ .start = 13, .len = 5 },
        },
    };
    const cmds1 = [_]command.Command{
        .{
            .box = .{ .x = 0, .y = 0, .width = 100, .height = 20 },
            .data = @fromBackingInt(@as(u32, 1)),
            .kind = .{ .rectangle = .{ .color = .{} } },
        },
        .{
            .box = .{ .x = 0, .y = 24, .width = 100, .height = 20 },
            .data = @fromBackingInt(@as(u32, 2)),
            .kind = .{ .rectangle = .{ .color = .{} } },
        },
        .{
            .box = .{ .x = 0, .y = 48, .width = 100, .height = 20 },
            .data = @fromBackingInt(@as(u32, 3)),
            .kind = .{ .rectangle = .{ .color = .{} } },
        },
    };

    // Frame 2:
    // - id_c removed
    // - id_d added
    // - id_b moved before id_a, toggled on, and shifted bounds
    // - id_a renamed ("Alpha2"), value changed ("v2"), focus moved to id_b
    const text2 = "RootAlpha2BetaDeltav2";
    const data2 = [_]command.UserData{
        .{
            .id = id_root,
            .semantic = .group,
            .label = .{ .start = 0, .len = 4 },
        },
        .{
            .id = id_b,
            .parent = id_root,
            .semantic = .toggle,
            .label = .{ .start = 10, .len = 4 },
            .semantic_state = .{ .on = true, .focused = true },
        },
        .{
            .id = id_a,
            .parent = id_root,
            .semantic = .text_field,
            .label = .{ .start = 4, .len = 6 },
            .value = .{ .start = 19, .len = 2 },
            .semantic_state = .{ .focused = false },
        },
        .{
            .id = id_d,
            .parent = id_root,
            .semantic = .button,
            .label = .{ .start = 14, .len = 5 },
        },
    };
    const cmds2 = [_]command.Command{
        .{
            .box = .{ .x = 0, .y = 4, .width = 100, .height = 20 },
            .data = @fromBackingInt(@as(u32, 1)),
            .kind = .{ .rectangle = .{ .color = .{} } },
        },
        .{
            .box = .{ .x = 0, .y = 0, .width = 100, .height = 20 },
            .data = @fromBackingInt(@as(u32, 2)),
            .kind = .{ .rectangle = .{ .color = .{} } },
        },
        .{
            .box = .{ .x = 0, .y = 48, .width = 100, .height = 20 },
            .data = @fromBackingInt(@as(u32, 3)),
            .kind = .{ .rectangle = .{ .color = .{} } },
        },
    };

    const frame1 = synthetic_frame(&data1, &cmds1, text1);
    const frame2 = synthetic_frame(&data2, &cmds2, text2);

    var tree1 = try a11y.build(gpa, &frame1);
    defer tree1.deinit(gpa);
    var tree2 = try a11y.build(gpa, &frame2);
    defer tree2.deinit(gpa);

    // Identical frames produce an empty diff.
    var same = try a11y.diff(gpa, &tree1, &tree1);
    defer same.deinit(gpa);
    try std.testing.expect(same.is_empty());

    var d1 = try a11y.diff(gpa, &tree1, &tree2);
    defer d1.deinit(gpa);
    var d2 = try a11y.diff(gpa, &tree1, &tree2);
    defer d2.deinit(gpa);

    // Determinism: repeated diffs produce identical event sequences.
    try std.testing.expectEqualSlices(a11y.Event, d1.events, d2.events);

    try std.testing.expectEqual(@as(usize, 1), count_event_kind(&d1, .removed));
    try std.testing.expectEqual(@as(usize, 1), count_event_kind(&d1, .added));
    // Only one of {id_a, id_b} needs a .moved event (minimal via LIS).
    try std.testing.expectEqual(@as(usize, 1), count_event_kind(&d1, .moved));
    try std.testing.expectEqual(@as(usize, 1), count_event_kind(&d1, .name_changed));
    try std.testing.expectEqual(@as(usize, 1), count_event_kind(&d1, .value_changed));
    try std.testing.expectEqual(@as(usize, 1), count_event_kind(&d1, .state_changed));
    try std.testing.expectEqual(@as(usize, 1), count_event_kind(&d1, .focus_changed));
    try std.testing.expect(count_event_kind(&d1, .bounds_changed) >= 1);

    // Verify focus transition carries old -> new ids.
    var saw_focus = false;
    for (d1.events) |ev| switch (ev) {
        .focus_changed => |f| {
            try std.testing.expectEqual(id_a, f.old);
            try std.testing.expectEqual(id_b, f.new);
            saw_focus = true;
        },
        else => {},
    };
    try std.testing.expect(saw_focus);
}

test "a11y diff: removing middle sibling does not emit spurious moved events" {
    const id_root = make_id(100);
    const id_1 = make_id(101);
    const id_2 = make_id(102);
    const id_3 = make_id(103);
    const text = "R123";

    const data_before = [_]command.UserData{
        .{ .id = id_root, .semantic = .group, .label = .{ .start = 0, .len = 1 } },
        .{
            .id = id_1,
            .parent = id_root,
            .semantic = .list_item,
            .label = .{ .start = 1, .len = 1 },
        },
        .{
            .id = id_2,
            .parent = id_root,
            .semantic = .list_item,
            .label = .{ .start = 2, .len = 1 },
        },
        .{
            .id = id_3,
            .parent = id_root,
            .semantic = .list_item,
            .label = .{ .start = 3, .len = 1 },
        },
    };
    const data_after = [_]command.UserData{
        .{ .id = id_root, .semantic = .group, .label = .{ .start = 0, .len = 1 } },
        .{
            .id = id_1,
            .parent = id_root,
            .semantic = .list_item,
            .label = .{ .start = 1, .len = 1 },
        },
        .{
            .id = id_3,
            .parent = id_root,
            .semantic = .list_item,
            .label = .{ .start = 3, .len = 1 },
        },
    };

    const f_before = synthetic_frame(&data_before, &.{}, text);
    const f_after = synthetic_frame(&data_after, &.{}, text);

    var t_before = try a11y.build(gpa, &f_before);
    defer t_before.deinit(gpa);
    var t_after = try a11y.build(gpa, &f_after);
    defer t_after.deinit(gpa);

    var d = try a11y.diff(gpa, &t_before, &t_after);
    defer d.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 1), count_event_kind(&d, .removed));
    try std.testing.expectEqual(@as(usize, 0), count_event_kind(&d, .moved));
}

test "a11y diff: reparenting emits moved with old_parent and new_parent" {
    const id_p1 = make_id(200);
    const id_p2 = make_id(201);
    const id_child = make_id(202);
    const text = "P1P2Item";

    const data_before = [_]command.UserData{
        .{ .id = id_p1, .semantic = .group, .label = .{ .start = 0, .len = 2 } },
        .{ .id = id_p2, .semantic = .group, .label = .{ .start = 2, .len = 2 } },
        .{
            .id = id_child,
            .parent = id_p1,
            .semantic = .button,
            .label = .{ .start = 4, .len = 4 },
        },
    };
    const data_after = [_]command.UserData{
        .{ .id = id_p1, .semantic = .group, .label = .{ .start = 0, .len = 2 } },
        .{ .id = id_p2, .semantic = .group, .label = .{ .start = 2, .len = 2 } },
        .{
            .id = id_child,
            .parent = id_p2,
            .semantic = .button,
            .label = .{ .start = 4, .len = 4 },
        },
    };

    const f_before = synthetic_frame(&data_before, &.{}, text);
    const f_after = synthetic_frame(&data_after, &.{}, text);

    var t_before = try a11y.build(gpa, &f_before);
    defer t_before.deinit(gpa);
    var t_after = try a11y.build(gpa, &f_after);
    defer t_after.deinit(gpa);

    var d = try a11y.diff(gpa, &t_before, &t_after);
    defer d.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 1), d.events.len);
    switch (d.events[0]) {
        .moved => |m| {
            try std.testing.expectEqual(id_child, m.id);
            try std.testing.expectEqual(id_p1, m.old_parent);
            try std.testing.expectEqual(id_p2, m.new_parent);
        },
        else => return error.TestUnexpectedResult,
    }
}
