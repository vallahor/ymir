//! The components through whole frames: golden frames of list items, a toggle and the focus
//! ring in both metric sets, and the rules of focus, tab stops, layers and animations.

const std = @import("std");
const IconButton = @import("kit/icon_button.zig");
const Button = @import("kit/button.zig");
const Input = @import("input.zig");
const metrics = @import("metrics.zig");
const context = @import("context.zig");
const component = @import("component.zig");
const Toggle = @import("kit/toggle.zig");
const element = @import("element.zig");
const renderer = @import("renderer.zig");
const layer_file = @import("layer.zig");
const animation = @import("animation.zig");
const text_input = @import("text_input.zig");
const Id = @import("id.zig").Id;
const Testing = @import("testing.zig").Testing;

const Context = context.Context;
const Error = context.Error;
const Metrics = metrics.Metrics;
const gpa = std.testing.allocator;

const pixels: Metrics = .pixels(.{ .width = 320, .height = 200 }, 1);

test "ymui component: edges override axes and an overlay border does not move content" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    ctx.metrics = pixels;
    var options: element.BoxOptions = .{
        .padding = .md,
        .padding_x = .sm,
        .padding_left = .tab_gap,
        .padding_bottom = .none,
        .border = .focus,
        .overlay_border = true,
    };
    const first = element.box_declaration(ctx, options).layout.padding;
    try std.testing.expectEqual(3, first.left);
    try std.testing.expectEqual(4, first.right);
    try std.testing.expectEqual(8, first.top);
    try std.testing.expectEqual(0, first.bottom);
    options.padding_y = .xs;
    const next = element.box_declaration(ctx, options).layout.padding;
    try std.testing.expectEqual(first.left, next.left);
    try std.testing.expectEqual(first.right, next.right);
    try std.testing.expectEqual(2, next.top);
    try std.testing.expectEqual(0, next.bottom);
    ctx.metrics = .cells(80, 24);
    try std.testing.expectEqual(1, element.box_declaration(ctx, options).layout.padding.bottom);
}

const Items = struct {
    on: *bool,

    pub fn run(screen: Items, ctx: *Context) Error!void {
        _ = try component.column_begin(ctx, @src(), .{ .padding = .xs, .gap = .xs, .width = .grow });
        _ = try component.list_item(ctx, @src(), "inbox", .{ .tag = "inbox", .selected = true, .icon = .check });
        _ = try component.list_item(ctx, @src(), "sent", .{ .tag = "sent" });
        _ = try Toggle.draw(ctx, @src(), "wrap", screen.on, .{ .tag = "wrap" });
        component.column_end(ctx);
    }
};

fn expect_items(frame_metrics: Metrics, tabs: u32, golden: []const u8) !void {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, frame_metrics);
    defer t.deinit();
    var on = true;
    const screen: Items = .{ .on = &on };
    _ = try t.settle(ctx, screen);
    for (0..tabs) |_| try t.press_key(.tab, .{});
    _ = try t.settle(ctx, screen);
    try std.testing.expectEqualStrings(golden, t.recorded());
}

test "ymui component: list items and a toggle in cells" {
    try expect_items(.cells(20, 5), 0, @embedFile("testdata/items_cells.txt"));
}

test "ymui component: list items and a toggle in pixels" {
    try expect_items(pixels, 0, @embedFile("testdata/items_pixels.txt"));
}

test "ymui component: the focus ring after Tab in cells" {
    try expect_items(.cells(20, 5), 1, @embedFile("testdata/ring_cells.txt"));
}

test "ymui component: the focus ring after Tab in pixels" {
    try expect_items(pixels, 1, @embedFile("testdata/ring_pixels.txt"));
}

const SwitchSample = struct {
    on: bool = false,

    fn source() std.lang.SourceLocation {
        return @src();
    }

    pub fn run(screen: *SwitchSample, ctx: *Context) Error!void {
        _ = try Toggle.draw(ctx, source(), "Prompts", &screen.on, .{
            .tag = "switch",
            .size = .large,
            .label_placement = .before,
            .hint = "Ask before changes",
        });
    }
};

test "ymui wave8 switch: leading label, large track and tooltip share one control" {
    const ctx = try Context.create(gpa, .{ .reduce_motion = true });
    defer ctx.destroy(gpa);
    var view: Testing = .init(gpa, pixels);
    defer view.deinit();
    view.frame_ms = 0;
    var screen: SwitchSample = .{};
    _ = try view.settle(ctx, &screen);
    const switch_id = ctx.find_tag("switch").?;
    const track_id = @import("id.zig").make(switch_id, SwitchSample.source(), .{ .text = "track" });
    const track = ctx.box_of(track_id).?;
    try std.testing.expectEqual(28, track.height);
    const box = ctx.box_of(switch_id).?;
    try std.testing.expect(track.x > box.x + ctx.metrics.gap(.md));
    try view.move_to(ctx, "switch");
    const waiting = try renderer.run_frame(ctx, &view, &screen);
    try std.testing.expectEqual(view.clock_ms + 500, waiting.wake_at_ms.?);
    view.clock_ms += 500;
    _ = try renderer.run_frame(ctx, &view, &screen);
    try std.testing.expect(std.mem.find(u8, view.recorded(), "Ask before changes") != null);
    try view.click(.{ .x = box.x + 2, .y = box.center().y });
    _ = try view.settle(ctx, &screen);
    try std.testing.expect(screen.on);
}

const Probe = struct {
    ctx: *Context,
    t: Testing,

    fn init(frame_metrics: Metrics, options: context.Options) !Probe {
        return .{ .ctx = try Context.create(gpa, options), .t = .init(gpa, frame_metrics) };
    }

    fn deinit(probe: *Probe) void {
        probe.t.deinit();
        probe.ctx.destroy(gpa);
    }

    fn frame(probe: *Probe, screen: anytype) !void {
        _ = try renderer.run_frame(probe.ctx, &probe.t, screen);
    }

    fn settle(probe: *Probe, screen: anytype) !u32 {
        return probe.t.settle(probe.ctx, screen);
    }

    fn id_of(probe: *Probe, tag: []const u8) !Id {
        return probe.ctx.find_tag(tag) orelse error.TagNotFound;
    }
};

const TipControls = struct {
    inner: bool = true,

    pub fn run(screen: TipControls, ctx: *Context) Error!void {
        const tips = @import("kit/tooltip.zig");
        const outer = try element.box_begin(ctx, @src(), .{ .padding = .md });
        try tips.Tooltip.new(outer).text("outer hint").side(.below).show(ctx);
        const inner = try element.box_begin(ctx, @src(), .{ .tag = "owner" });
        _ = try element.label(ctx, @src(), "Title", .{});
        if (screen.inner) try tips.Tooltip.new(inner).text("inner hint").side(.below).show(ctx);
        element.box_end(ctx);
        element.box_end(ctx);
    }
};

fn hover_tips(probe: *Probe) !void {
    probe.t.frame_ms = 0;
    try probe.frame(TipControls{});
    try probe.t.move_to(probe.ctx, "owner");
    try probe.frame(TipControls{});
}

fn shown(probe: *const Probe, label: []const u8) ?metrics.Rect {
    for (probe.ctx.commands.items) |cmd| {
        if (cmd.kind != .text) continue;
        if (std.mem.eql(u8, probe.ctx.event_text(cmd.kind.text.text), label)) return cmd.box;
    }
    return null;
}

test "ymui tooltip: a cold hover stays hidden before 500 ms" {
    var probe: Probe = try .init(pixels, .{});
    defer probe.deinit();
    try hover_tips(&probe);
    try std.testing.expect(shown(&probe, "inner hint") == null);
    probe.t.clock_ms = 499;
    try probe.frame(TipControls{});
    try std.testing.expect(shown(&probe, "inner hint") == null);
}

test "ymui tooltip: the deadline shows the hint next to its owner" {
    var probe: Probe = try .init(pixels, .{});
    defer probe.deinit();
    try hover_tips(&probe);
    probe.t.clock_ms = 500;
    try probe.frame(TipControls{});
    const owner = probe.ctx.box_of(try probe.id_of("owner")).?;
    const hint = shown(&probe, "inner hint") orelse return error.MissingTooltip;
    try std.testing.expect(hint.y >= owner.y + owner.height);
}

test "ymui tooltip: moving off the control hides the hint" {
    const tips = @import("kit/tooltip.zig");
    var probe: Probe = try .init(pixels, .{});
    defer probe.deinit();
    try hover_tips(&probe);
    probe.t.clock_ms = 500;
    try probe.frame(TipControls{});
    try std.testing.expect(shown(&probe, "inner hint") != null);
    try probe.t.push(.{ .motion = .{ .position = .{ .x = 180, .y = 150 } } });
    try probe.frame(TipControls{});
    try std.testing.expect(shown(&probe, "inner hint") != null);
    try std.testing.expectEqual(500 + tips.CLOSE_MS, probe.ctx.wake_at_ms.?);
    probe.t.clock_ms = 500 + tips.CLOSE_MS;
    try probe.frame(TipControls{});
    try std.testing.expect(shown(&probe, "inner hint") == null);
    try std.testing.expectEqual(null, probe.ctx.wake_at_ms);
}

test "ymui tooltip: only the last hovered control shows and a warm handoff is immediate" {
    var probe: Probe = try .init(pixels, .{});
    defer probe.deinit();
    try hover_tips(&probe);
    probe.t.clock_ms = 500;
    try probe.frame(TipControls{});
    try std.testing.expect(shown(&probe, "inner hint") != null);
    try std.testing.expect(shown(&probe, "outer hint") == null);
    try probe.frame(TipControls{ .inner = false });
    try std.testing.expect(shown(&probe, "outer hint") != null);
    try std.testing.expect(shown(&probe, "inner hint") == null);
}

test "ymui tooltip: an idle hover wakes once without a frame loop" {
    var probe: Probe = try .init(pixels, .{});
    defer probe.deinit();
    try hover_tips(&probe);
    try std.testing.expectEqual(null, probe.ctx.refresh_source);
    try std.testing.expectEqual(500, probe.ctx.wake_at_ms.?);
    probe.t.clock_ms = 230;
    try probe.frame(TipControls{});
    try std.testing.expectEqual(500, probe.ctx.wake_at_ms.?);
    probe.t.clock_ms = 500;
    try probe.frame(TipControls{});
    try std.testing.expectEqual(null, probe.ctx.wake_at_ms);
    try std.testing.expectEqual(null, probe.ctx.refresh_source);
}

const Semantics = struct {
    on: *bool,
    selected: *u32,
    buffer: *text_input.TextBuffer,

    pub fn run(screen: Semantics, ctx: *Context) Error!void {
        _ = try component.column_begin(ctx, @src(), .{ .tag = "column" });
        _ = try Button.wide(ctx, @src(), "go", .{ .tag = "go" });
        _ = try IconButton.button(ctx, @src(), .close, .{
            .size = .medium,
            .tag = "close",
            .accessible_label = "Dismiss",
        });
        _ = try component.list_item(ctx, @src(), "inbox", .{ .tag = "inbox" });
        _ = try Toggle.draw(ctx, @src(), "wrap", screen.on, .{ .tag = "wrap" });
        const choices: []const []const u8 = &.{ "a", "b" };
        _ = try component.segmented(ctx, @src(), choices, screen.selected, .{
            .tag = "choice",
            .accessible_label = "Mode",
        });
        _ = try Input.new(.none).value(screen.buffer)
            .tag("field")
            .placeholder("Name")
            .show(ctx, @src());
        _ = try element.label(ctx, @src(), "note", .{ .tag = "note" });
        component.column_end(ctx);
    }
};

fn data_of(ctx: *const Context, id: Id) ?@import("command.zig").UserData {
    for (ctx.data.items) |data| {
        if (data.id == id) return data;
    }
    return null;
}

test "ymui component: each interactive element keeps its semantic; text has its own role" {
    var probe: Probe = try .init(.cells(30, 12), .{});
    defer probe.deinit();
    var on = false;
    var selected: u32 = 0;
    var bytes: [16]u8 = undefined;
    var buffer: text_input.TextBuffer = .init(&bytes);
    const screen: Semantics = .{ .on = &on, .selected = &selected, .buffer = &buffer };
    _ = try probe.settle(screen);
    const Semantic = @import("command.zig").Semantic;
    const expected = [_]struct { []const u8, Semantic, []const u8 }{
        .{ "go", .button, "go" },
        .{ "close", .button, "Dismiss" },
        .{ "inbox", .list_item, "inbox" },
        .{ "wrap", .toggle, "wrap" },
        .{ "choice", .segmented, "Mode" },
        .{ "field", .text_field, "Name" },
        .{ "column", .none, "" },
        .{ "note", .text, "note" },
    };
    for (expected) |item| {
        const tag, const semantic, const name = item;
        const data = data_of(probe.ctx, try probe.id_of(tag)).?;
        try std.testing.expectEqual(semantic, data.semantic);
        try std.testing.expectEqualStrings(name, probe.ctx.event_text(data.label));
    }
}

test "ymui component: a click flips the toggle and shows no ring; Space after Tab flips it" {
    var probe: Probe = try .init(.cells(20, 5), .{});
    defer probe.deinit();
    var on = false;
    const screen: Items = .{ .on = &on };
    _ = try probe.settle(screen);
    try probe.t.click_tag(probe.ctx, "wrap");
    _ = try probe.settle(screen);
    try std.testing.expect(on);
    // G3: the press gives the focus, and the ring stays hidden.
    try std.testing.expectEqual(try probe.id_of("wrap"), probe.ctx.focus);
    try std.testing.expect(!probe.ctx.tabs.visible);
    try std.testing.expect(std.mem.indexOf(u8, probe.t.recorded(), "kind=focus") == null);
    // Tab from the toggle wraps to the first stop; two more reach the toggle; Space flips it.
    try probe.t.press_key(.tab, .{});
    _ = try probe.settle(screen);
    try std.testing.expectEqual(try probe.id_of("inbox"), probe.ctx.focus);
    try std.testing.expect(probe.ctx.tabs.visible);
    try probe.t.press_key(.tab, .{});
    try probe.t.press_key(.tab, .{});
    _ = try probe.settle(screen);
    try std.testing.expectEqual(try probe.id_of("wrap"), probe.ctx.focus);
    try probe.t.type_char(' ');
    _ = try probe.settle(screen);
    try std.testing.expect(!on);
    // Shift+Tab goes back; Escape drops the focus and the ring.
    try probe.t.press_key(.tab, .{ .shift = true });
    _ = try probe.settle(screen);
    try std.testing.expectEqual(try probe.id_of("sent"), probe.ctx.focus);
    try probe.t.press_key(.escape, .{});
    _ = try probe.settle(screen);
    try std.testing.expectEqual(Id.none, probe.ctx.focus);
    try std.testing.expect(!probe.ctx.tabs.visible);
}

test "ymui component: a press outside every element clears the focus" {
    var probe: Probe = try .init(.cells(20, 5), .{});
    defer probe.deinit();
    var on = false;
    const screen: Items = .{ .on = &on };
    _ = try probe.settle(screen);
    try probe.t.click_tag(probe.ctx, "sent");
    _ = try probe.settle(screen);
    try std.testing.expectEqual(try probe.id_of("sent"), probe.ctx.focus);
    try probe.t.click(.{ .x = 15, .y = 4 });
    _ = try probe.settle(screen);
    try std.testing.expectEqual(Id.none, probe.ctx.focus);
}

const Menu = struct {
    clicks: *u32,
    menu_clicks: *u32,
    layer: layer_file.Layer,

    pub fn run(screen: Menu, ctx: *Context) Error!void {
        if (try Button.wide(ctx, @src(), "go", .{ .tag = "go" })) screen.clicks.* += 1;
        _ = try layer_file.Overlay.new()
            .layer(screen.layer)
            .placement(.top)
            .card(.{ .tag = "card", .width = .{ .fixed = 20 }, .fill = .raised, .align_x = .end })
            .begin(ctx, @src());
        if (try Button.wide(ctx, @src(), "ok", .{ .tag = "ok" })) screen.menu_clicks.* += 1;
        layer_file.Overlay.end(ctx);
    }
};

test "ymui component: a layer draws after the page and occludes it" {
    var probe: Probe = try .init(.cells(20, 5), .{});
    defer probe.deinit();
    var clicks: u32 = 0;
    var menu_clicks: u32 = 0;
    const screen: Menu = .{ .clicks = &clicks, .menu_clicks = &menu_clicks, .layer = .menu };
    _ = try probe.settle(screen);
    // The card covers the page button: its commands come later, with the layer's z.
    const recorded = probe.t.recorded();
    const page = std.mem.indexOf(u8, recorded, "\"go\"").?;
    const card = std.mem.indexOf(u8, recorded, "tag=card").?;
    try std.testing.expect(page < card);
    try std.testing.expect(std.mem.indexOf(u8, recorded, "z=10") != null);
    // The card covers the page button; the menu's button is at its right end.
    try probe.t.click_tag(probe.ctx, "go");
    _ = try probe.settle(screen);
    try std.testing.expectEqual(0, clicks);
    try probe.t.click_tag(probe.ctx, "ok");
    _ = try probe.settle(screen);
    try std.testing.expectEqual(1, menu_clicks);
    try std.testing.expectEqual(0, clicks);
}

test "ymui component: the layers keep their order of priority" {
    const order = [_]layer_file.Layer{ .page, .toast, .menu, .modal, .tooltip };
    for (order[0 .. order.len - 1], order[1..]) |low, high| {
        try std.testing.expect(@backingInt(low) < @backingInt(high));
        try std.testing.expect(low.z() < high.z());
    }
}

test "ymui component: a modal traps Tab" {
    var probe: Probe = try .init(.cells(20, 5), .{});
    defer probe.deinit();
    var clicks: u32 = 0;
    var menu_clicks: u32 = 0;
    const screen: Menu = .{ .clicks = &clicks, .menu_clicks = &menu_clicks, .layer = .modal };
    _ = try probe.settle(screen);
    for (0..3) |_| {
        try probe.t.press_key(.tab, .{});
        _ = try probe.settle(screen);
        try std.testing.expectEqual(try probe.id_of("ok"), probe.ctx.focus);
    }
    // Escape does not leave a trap.
    try probe.t.press_key(.escape, .{});
    _ = try probe.settle(screen);
    try std.testing.expectEqual(try probe.id_of("ok"), probe.ctx.focus);
}

const Choice = struct {
    selected: *u32,
    click: bool = true,

    pub fn run(screen: Choice, ctx: *Context) Error!void {
        _ = try component.segmented(ctx, @src(), &.{ "a", "b", "c" }, screen.selected, .{
            .tag = "choice",
            .click = screen.click,
        });
    }
};

test "ymui component: the segmented control moves with the arrows while focused" {
    var probe: Probe = try .init(.cells(20, 5), .{});
    defer probe.deinit();
    var selected: u32 = 0;
    const screen: Choice = .{ .selected = &selected };
    _ = try probe.settle(screen);
    try probe.t.press_key(.right, .{});
    _ = try probe.settle(screen);
    try std.testing.expectEqual(0, selected);
    try probe.t.press_key(.tab, .{});
    _ = try probe.settle(screen);
    try probe.t.press_key(.right, .{});
    try probe.t.press_key(.right, .{});
    try probe.t.press_key(.right, .{});
    _ = try probe.settle(screen);
    try std.testing.expectEqual(2, selected);
    try probe.t.press_key(.left, .{});
    _ = try probe.settle(screen);
    try std.testing.expectEqual(1, selected);
}

test "ymui component: a segment takes clicks only when click is enabled" {
    var probe: Probe = try .init(.cells(20, 5), .{});
    defer probe.deinit();
    var selected: u32 = 0;
    var screen: Choice = .{ .selected = &selected, .click = false };
    _ = try probe.settle(screen);
    try probe.t.click_tag(probe.ctx, "choice");
    _ = try probe.settle(screen);
    try std.testing.expectEqual(0, selected);
    try probe.t.press_key(.right, .{});
    _ = try probe.settle(screen);
    try std.testing.expectEqual(1, selected);

    selected = 0;
    screen.click = true;
    try probe.t.click_tag(probe.ctx, "choice");
    _ = try probe.settle(screen);
    try std.testing.expectEqual(1, selected);
}

const HoverControl = enum {
    button,
    icon_button,
    list_row,

    pub fn run(control: HoverControl, ctx: *Context) Error!void {
        switch (control) {
            .list_row => _ = try component.list_item(ctx, @src(), "row", .{ .tag = "control" }),
            .icon_button => _ = try IconButton.button(
                ctx,
                @src(),
                .close,
                .{ .size = .medium, .tag = "control" },
            ),
            .button => _ = try Button.wide(ctx, @src(), "button", .{ .tag = "control" }),
        }
    }
};

test "ymui component: each button height centers an icon and text with a six point gap" {
    const Screen = struct {
        size: metrics.ControlSize,

        pub fn run(screen: @This(), ctx: *Context) Error!void {
            _ = try Button.wide(ctx, @src(), "Add", .{
                .tag = "add",
                .icon = .plus,
                .size = screen.size,
            });
        }
    };
    for ([_]f32{ 1, 2 }) |density| {
        var probe: Probe = try .init(pixels.with_density(density), .{});
        defer probe.deinit();
        const sizes = [_]metrics.ControlSize{ .medium, .large, .default, .compact };
        for (sizes, [_]f32{ 28, 32, 22, 18 }) |size, height| {
            _ = try probe.settle(Screen{ .size = size });
            const box = probe.ctx.box_of(try probe.id_of("add")).?;
            const face = shown(&probe, @import("command.zig").Icon.plus.glyph()).?;
            const label = shown(&probe, "Add").?;
            try std.testing.expectEqual(height, box.height);
            try std.testing.expectEqual(12, face.x - box.x);
            try std.testing.expectEqual(14, face.width);
            try std.testing.expectEqual(6, label.x - face.x - face.width);
            try std.testing.expectEqual(12, box.x + box.width - label.x - label.width);
            try std.testing.expectEqual(box.center().y, face.center().y);
            try std.testing.expectEqual(box.center().y, label.center().y);
        }
    }
}

test "ymui component: medium text and icon targets do not move on keyboard focus" {
    for ([_]f32{ 1, 2 }) |density| {
        for ([_]HoverControl{ .button, .icon_button }) |control| {
            var probe: Probe = try .init(pixels.with_density(density), .{});
            defer probe.deinit();
            try probe.t.push(.{ .motion = .{ .position = .{ .x = -1, .y = -1 } } });
            _ = try probe.settle(control);
            const id = try probe.id_of("control");
            const box = probe.ctx.box_of(id).?;
            try std.testing.expectEqual(28, box.height);
            const label = if (control == .button)
                "button"
            else
                @import("command.zig").Icon.close.glyph();
            const face = shown(&probe, label) orelse return error.MissingFace;
            if (control == .button) {
                try std.testing.expectEqual(12, face.x - box.x);
                try std.testing.expectEqual(12, box.x + box.width - face.x - face.width);
            } else {
                try std.testing.expectEqual(28, box.width);
                try std.testing.expectEqual(14, face.width);
                try std.testing.expectEqual(box.center(), face.center());
            }
            try std.testing.expectEqual(@as(u8, 0), (try control_fill(&probe)).a);
            try probe.t.press_key(.tab, .{});
            _ = try probe.settle(control);
            try std.testing.expectEqual(box, probe.ctx.box_of(id).?);
            try std.testing.expectEqual(face, shown(&probe, label).?);
            try std.testing.expectEqual(@as(u8, 0), (try control_fill(&probe)).a);
            const theme = &probe.ctx.options.theme;
            const expected_text = theme.rgba(if (control == .button) .text else .muted);
            for (probe.ctx.commands.items) |item| {
                if (item.kind == .text) {
                    try std.testing.expectEqual(expected_text, item.kind.text.color);
                }
            }
            for (probe.ctx.commands.items) |item| {
                if (item.kind != .border or item.data == .none) continue;
                if (probe.ctx.data.items[@backingInt(item.data)].id != id) continue;
                try std.testing.expectEqual(box, item.box);
                try std.testing.expectEqual(1, item.kind.border.width.left);
                const focus = probe.ctx.options.theme.rgba(.focus);
                try std.testing.expectEqual(focus, item.kind.border.color);
                break;
            } else return error.MissingRing;
        }
    }
}

const Rgba = @import("command.zig").Rgba;

fn control_fill(probe: *Probe) !Rgba {
    const id = try probe.id_of("control");
    for (probe.ctx.commands.items) |cmd| {
        if (cmd.kind != .rectangle or cmd.data == .none) continue;
        if (probe.ctx.data.items[@backingInt(cmd.data)].id == id) return cmd.kind.rectangle.color;
    }
    return .{};
}

const HoverMode = enum { default, animated, reduced };

fn expect_hover(control: HoverControl, mode: HoverMode) !void {
    var options: context.Options = .{ .reduce_motion = mode == .reduced };
    const style = options.theme.styles.getPtr(switch (control) {
        .button => .subtle,
        .icon_button => .icon,
        .list_row => .list,
    });
    try std.testing.expect(!style.hover_fade);
    if (mode != .default) style.hover_fade = true;
    const normal = options.theme.rgba(style.resolve(.{}).fill);
    const hovered = options.theme.rgba(style.resolve(.{ .hover = true }).fill);
    var probe: Probe = try .init(pixels, options);
    defer probe.deinit();
    const outside = @import("metrics.zig").Point{ .x = -1, .y = -1 };
    try probe.t.push(.{ .motion = .{ .position = outside } });
    _ = try probe.settle(control);
    try std.testing.expectEqual(normal, try control_fill(&probe));
    for ([_]bool{ true, false }) |enter| {
        if (enter) {
            try probe.t.move_to(probe.ctx, "control");
        } else {
            try probe.t.push(.{ .motion = .{ .position = outside } });
        }
        const frame = try renderer.run_frame(probe.ctx, &probe.t, control);
        try std.testing.expectEqual(mode == .animated, frame.refresh != null);
        if (mode == .animated) {
            try std.testing.expectEqual(if (enter) normal else hovered, try control_fill(&probe));
            try probe.frame(control);
            const between = try control_fill(&probe);
            try std.testing.expect(!std.meta.eql(normal, between));
            try std.testing.expect(!std.meta.eql(hovered, between));
            _ = try probe.settle(control);
        }
        try std.testing.expectEqual(if (enter) hovered else normal, try control_fill(&probe));
        try std.testing.expectEqual(1, try probe.settle(control));
    }
}

test "ymui component: button hover fill enters, leaves and settles" {
    for (std.enums.values(HoverMode)) |mode| try expect_hover(.button, mode);
}

test "ymui component: list and icon hover fills enter, leave and settle" {
    for (std.enums.values(HoverMode)) |mode| {
        try expect_hover(.list_row, mode);
        try expect_hover(.icon_button, mode);
    }
}

const Fader = struct {
    on: bool,
    value: *f32,

    pub fn run(screen: Fader, ctx: *Context) Error!void {
        const id = try element.box_begin(ctx, @src(), .{});
        element.box_end(ctx);
        screen.value.* = try animation.fade(ctx, @src(), id, 0, screen.on, 100);
    }
};

test "ymui component: G6, a fade runs over frames, and reduce motion ends it at once" {
    var value: f32 = -1;
    var probe: Probe = try .init(.cells(20, 5), .{});
    defer probe.deinit();
    try std.testing.expectEqual(1, try probe.settle(Fader{ .on = false, .value = &value }));
    try std.testing.expectEqual(0, value);
    const frames = try probe.settle(Fader{ .on = true, .value = &value });
    try std.testing.expect(frames > 2);
    try std.testing.expectEqual(1, value);

    var still: Probe = try .init(.cells(20, 5), .{ .reduce_motion = true });
    defer still.deinit();
    _ = try still.settle(Fader{ .on = false, .value = &value });
    try std.testing.expectEqual(1, try still.settle(Fader{ .on = true, .value = &value }));
    try std.testing.expectEqual(1, value);
}

const Delay = struct {
    fired: *u32,

    pub fn run(screen: Delay, ctx: *Context) Error!void {
        const id = try element.box_begin(ctx, @src(), .{});
        element.box_end(ctx);
        if (try animation.timer_done(ctx, id, 0)) screen.fired.* += 1;
        if (screen.fired.* == 0) try animation.timer(ctx, @src(), id, 0, 50);
    }
};

test "ymui component: G7, a timer asks for a frame at its time and fires once" {
    var probe: Probe = try .init(.cells(20, 5), .{});
    defer probe.deinit();
    var fired: u32 = 0;
    const first = try renderer.run_frame(probe.ctx, &probe.t, Delay{ .fired = &fired });
    try std.testing.expectEqual(50, first.wake_at_ms.?);
    for (0..10) |_| try probe.frame(Delay{ .fired = &fired });
    try std.testing.expectEqual(1, fired);
}

const Field = struct {
    buffer: *text_input.TextBuffer,

    pub fn run(screen: Field, ctx: *Context) Error!void {
        _ = try component.column_begin(ctx, @src(), .{ .padding = .xs, .width = .grow });
        _ = try Input.new(.none).value(screen.buffer)
            .tag("field")
            .show(ctx, @src());
        component.column_end(ctx);
    }
};

fn expect_field(frame_metrics: Metrics, golden: []const u8) !void {
    var probe: Probe = try .init(frame_metrics, .{});
    defer probe.deinit();
    var bytes: [16]u8 = undefined;
    var buffer: text_input.TextBuffer = .init(&bytes);
    const screen: Field = .{ .buffer = &buffer };
    _ = try probe.settle(screen);
    try probe.t.click_tag(probe.ctx, "field");
    try probe.t.write_text("hello");
    try probe.t.press_key(.left, .{ .shift = true });
    try probe.t.press_key(.left, .{ .shift = true });
    _ = try probe.settle(screen);
    try std.testing.expectEqualStrings("hello", buffer.text());
    try std.testing.expectEqualStrings(golden, probe.t.recorded());
}

test "ymui component: a text input with a caret and a selection in cells" {
    try expect_field(.cells(20, 5), @embedFile("testdata/field_cells.txt"));
}

test "ymui component: a text input with a caret and a selection in pixels" {
    try expect_field(pixels, @embedFile("testdata/field_pixels.txt"));
}

test "ymui component: a one-line input moves sideways so the caret stays in its box" {
    var probe: Probe = try .init(.cells(12, 5), .{});
    defer probe.deinit();
    var bytes: [64]u8 = undefined;
    var buffer: text_input.TextBuffer = .init(&bytes);
    const screen: Field = .{ .buffer = &buffer };
    _ = try probe.settle(screen);
    try probe.t.click_tag(probe.ctx, "field");
    try probe.t.write_text("abcdefghijklmnopqrstuvwxyz");
    _ = try probe.settle(screen);
    const box = probe.ctx.box_of(try probe.id_of("field")).?;
    // The text has the columns 1 to 10 inside the border: the caret is on the last one, after
    // the end of the text, which shows from "r".
    var frame = try renderer.run_frame(probe.ctx, &probe.t, screen);
    try std.testing.expectEqual(box.x + box.width - 2, frame.extras.caret.?.box.x);
    const tail = "text 1,1 9x1 role=ui color=text \"rstuvwxyz\"";
    try std.testing.expect(std.mem.indexOf(u8, probe.t.recorded(), tail) != null);
    // A click on the first column in view places the caret before "r"; the view stays.
    try probe.t.click(.{ .x = box.x + 1.2, .y = box.y + 1.5 });
    try probe.t.write_text("X");
    _ = try probe.settle(screen);
    try std.testing.expectEqualStrings("abcdefghijklmnopqXrstuvwxyz", buffer.text());
    frame = try renderer.run_frame(probe.ctx, &probe.t, screen);
    try std.testing.expectEqual(box.x + 2, frame.extras.caret.?.box.x);
    // Home brings the view back to the start.
    try probe.t.press_key(.home, .{});
    _ = try probe.settle(screen);
    frame = try renderer.run_frame(probe.ctx, &probe.t, screen);
    try std.testing.expectEqual(box.x + 1, frame.extras.caret.?.box.x);
    const whole = "text 1,1 27x1 role=ui color=text \"abcdefghijklmnopqXrstuvwxyz\"";
    try std.testing.expect(std.mem.indexOf(u8, probe.t.recorded(), whole) != null);
}

test "ymui component: G4, a drag in a text input keeps the capture outside its box" {
    var probe: Probe = try .init(.cells(20, 5), .{});
    defer probe.deinit();
    var bytes: [16]u8 = undefined;
    var buffer: text_input.TextBuffer = .init(&bytes);
    try buffer.set("hello");
    const screen: Field = .{ .buffer = &buffer };
    _ = try probe.settle(screen);
    const field = try probe.id_of("field");
    // The text starts at 1,1: the press is before "e", the motion goes below the box.
    try probe.t.push(.{ .mouse = .{ .button = .left, .action = .press, .position = .{ .x = 2.2, .y = 1.5 } } });
    try probe.t.push(.{ .motion = .{ .position = .{ .x = 18, .y = 4.5 }, .button = .left } });
    _ = try probe.settle(screen);
    try std.testing.expectEqual(field, probe.ctx.capture);
    try std.testing.expectEqual(field, probe.ctx.focus);
    try probe.t.push(.{ .mouse = .{ .button = .left, .action = .release, .position = .{ .x = 18, .y = 4.5 } } });
    try probe.t.write_text("X");
    _ = try probe.settle(screen);
    try std.testing.expectEqual(Id.none, probe.ctx.capture);
    try std.testing.expectEqualStrings("hX", buffer.text());
    // Ctrl+A and Ctrl+C put the text on the clipboard; a paste replaces the selection as one edit.
    try probe.t.push(.{ .key = .{ .code = .codepoint, .codepoint = 'a', .mods = .{ .ctrl = true } } });
    try probe.t.push(.{ .key = .{ .code = .codepoint, .codepoint = 'c', .mods = .{ .ctrl = true } } });
    try probe.t.paste("a\nb");
    _ = try probe.settle(screen);
    try std.testing.expectEqualStrings("hX", probe.t.clipboard_text());
    try std.testing.expectEqualStrings("a b", buffer.text());
}
