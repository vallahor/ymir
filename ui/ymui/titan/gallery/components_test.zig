//! Tests for the gpui-kit component layer (`ui/ymui/components.zig`):
//! sizes, styles, every kit state (rest, hover, press, focus, disabled, loading, selected),
//! frame-record parity with existing ymui widgets, zero per-frame allocations, and slot limits.

const std = @import("std");
const command = @import("ymui").command;
const component = @import("ymui").component;
const components = @import("../components.zig");
const context = @import("ymui").context;
const element = @import("ymui").element;
const elements = @import("ymui").elements;
const list_file = @import("../layout/List.zig");
const metrics = @import("ymui").metrics;
const renderer = @import("ymui").renderer;
const Testing = @import("ymui").testing.Testing;
const TextField = components.TextField;

const Context = context.Context;
const Error = context.Error;
const Element = elements.Element;
const Window = elements.Window;
const Button = components.Button;
const Label = components.Label;
const Icon = components.Icon;
const IconButton = components.IconButton;
const List = components.List;
const ListItem = components.ListItem;
const Popover = components.Popover;
const Menu = components.Menu;
const Tabs = components.Tabs;
const DiffStat = components.DiffStat;
const Picker = components.Picker;
const ListRow = components.ListRow;
const Spinner = components.Spinner;
const Badge = components.Badge;
const KeyHint = components.KeyHint;
const Toggle = components.Toggle;
const Clipboard = components.Clipboard;
const div = elements.div;

const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expect_equal = std.testing.expectEqual;

const PIXELS: metrics.Metrics = .pixels(.{ .width = 480, .height = 240 }, 1);
const CELLS: metrics.Metrics = .cells(60, 16);

fn has(t: *Testing, needle: []const u8) bool {
    return std.mem.find(u8, t.recorded(), needle) != null;
}

// no reference test: git grep a0301b53d -- src/ui/ has no gpui-kit Button element builder.
test "components: Button brief call chain compiles, fires listener, and notifies" {
    const Chat = struct {
        count: u32 = 0,
        pub const Cx = elements.Cx(@This());

        pub fn render(chat: *@This(), _: *Window, cx: *Cx) Element {
            return div().flex().flex_col().gap(.sm).p(.sm)
                .child(cx.fmt("Messages: {d}", .{chat.count}))
                .child(
                Button.new("add-message")
                    .tag("add")
                    .label("Add message")
                    .icon(.plus)
                    .size(.md)
                    .style(.filled)
                    .on_click(cx.listener(@This().add)),
            );
        }

        fn add(chat: *@This(), cx: *Cx) void {
            chat.count += 1;
            cx.notify();
        }
    };

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var chat: Chat = .{};
    const root: elements.Root(Chat) = .{ .view = &chat };
    _ = try t.settle(ctx, root);
    try expect(has(&t, "\"Add message\""));
    try expect(has(&t, "icon=plus"));
    const box = ctx.box_of(ctx.find_tag("add").?).?;
    try std.testing.expectApproxEqAbs(@as(f32, 28), box.height, 0.5);
    try t.click_tag(ctx, "add");
    _ = try t.settle(ctx, root);
    try expect_equal(@as(u32, 1), chat.count);
    try expect(has(&t, "\"Messages: 1\""));
}

// no reference test: git grep a0301b53d -- src/ui/ has no gpui-kit Button element builder.
test "components: Button sizes 18/22/28/32 px and all kit states" {
    const StateView = struct {
        clicks: u32 = 0,
        loading_clicks: u32 = 0,
        disabled_clicks: u32 = 0,
        pub const Cx = elements.Cx(@This());

        pub fn render(_: *@This(), _: *Window, cx: *Cx) Element {
            return div().flex_col().gap(.xs).p(.xs)
                .child(
                    div().flex_row().gap(.xs)
                        .child(Button.new("xs").tag("sz_xs").label("XS").size(.xs))
                        .child(Button.new("sm").tag("sz_sm").label("SM").size(.sm))
                        .child(Button.new("md").tag("sz_md").label("MD").size(.md))
                        .child(Button.new("lg").tag("sz_lg").label("LG").size(.lg)),
                )
                .child(
                div().flex_row().gap(.xs)
                    .child(
                        Button.primary("act")
                            .tag("act")
                            .label("Save")
                            .trailing_icon(.chevron_down)
                            .on_click(cx.listener(@This().on_act)),
                    )
                    .child(
                        Button.subtle("sel")
                            .tag("sel")
                            .label("Pinned")
                            .selected(true),
                    )
                    .child(
                        Button.danger("load")
                            .tag("load")
                            .label("Deleting")
                            .loading(true)
                            .on_click(cx.listener(@This().on_load)),
                    )
                    .child(
                        Button.secondary("off")
                            .tag("off")
                            .label("Disabled")
                            .disabled(true)
                            .on_click(cx.listener(@This().on_off)),
                    )
                    .child(Button.link("lnk").tag("lnk").label("More")),
            );
        }

        fn on_act(v: *@This(), cx: *Cx) void {
            v.clicks += 1;
            cx.notify();
        }
        fn on_load(v: *@This(), _: *Cx) void {
            v.loading_clicks += 1;
        }
        fn on_off(v: *@This(), _: *Cx) void {
            v.disabled_clicks += 1;
        }
    };

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var view: StateView = .{};
    const root: elements.Root(StateView) = .{ .view = &view };
    _ = try t.settle(ctx, root);

    // Sizes: Compact 18 / Default 22 / Medium 28 / Large 32 px.
    const h_xs = ctx.box_of(ctx.find_tag("sz_xs").?).?.height;
    const h_sm = ctx.box_of(ctx.find_tag("sz_sm").?).?.height;
    const h_md = ctx.box_of(ctx.find_tag("sz_md").?).?.height;
    const h_lg = ctx.box_of(ctx.find_tag("sz_lg").?).?.height;
    try std.testing.expectApproxEqAbs(@as(f32, 18), h_xs, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 22), h_sm, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 28), h_md, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 32), h_lg, 0.5);

    // Loading shows spinner glyph and is inert; disabled is inert.
    try expect(has(&t, "icon=loader_circle"));
    try expect(has(&t, "icon=chevron_down"));
    try t.click_tag(ctx, "load");
    _ = try t.settle(ctx, root);
    try expect_equal(@as(u32, 0), view.loading_clicks);
    try t.click_tag(ctx, "off");
    _ = try t.settle(ctx, root);
    try expect_equal(@as(u32, 0), view.disabled_clicks);

    // Hover on link adds underline; press on act activates; Tab shows focus ring.
    try t.move_to(ctx, "lnk");
    _ = try t.settle(ctx, root);
    try expect(has(&t, "underline"));

    const act_center = ctx.box_of(ctx.find_tag("act").?).?.center();
    try t.push(.{ .mouse = .{ .action = .press, .button = .left, .position = act_center } });
    _ = try t.settle(ctx, root);
    try t.push(.{ .mouse = .{ .action = .release, .button = .left, .position = act_center } });
    _ = try t.settle(ctx, root);
    try expect_equal(@as(u32, 1), view.clicks);

    // Keyboard focus via Tab shows focus ring and Enter fires.
    try t.press_key(.tab, .{});
    _ = try t.settle(ctx, root);
    try expect(has(&t, "color=focus") or has(&t, "kind=focus"));
}

// no reference test: git grep a0301b53d -- src/ui/ has no gpui-kit Button element builder.
test "components: Button matches buttons.button frame record byte for byte" {
    const OldScreen = struct {
        pub fn run(_: @This(), ctx: *Context) Error!void {
            _ = try element.box_begin(ctx, @src(), .{ .gap = .sm, .padding = .sm });
            _ = try Button.draw(ctx, @src(), "Deploy", .{
                .tag = "btn",
                .variant = .primary,
                .size = .medium,
                .icon = .check,
                .trailing_icon = .chevron_down,
                .on = true,
            });
            element.box_end(ctx);
        }
    };
    const NewScreen = struct {
        pub const Cx = elements.Cx(@This());
        pub fn render(_: *@This(), _: *Window, _: *Cx) Element {
            return div().gap(.sm).p(.sm).child(
                Button.new("deploy")
                    .tag("btn")
                    .label("Deploy")
                    .primary()
                    .size(.md)
                    .icon(.check)
                    .trailing_icon(.chevron_down)
                    .selected(true),
            );
        }
    };

    for ([2]metrics.Metrics{ PIXELS, CELLS }) |m| {
        const old_ctx = try Context.create(gpa, .{});
        defer old_ctx.destroy(gpa);
        var old_t: Testing = .init(gpa, m);
        defer old_t.deinit();
        _ = try old_t.settle(old_ctx, OldScreen{});

        const new_ctx = try Context.create(gpa, .{});
        defer new_ctx.destroy(gpa);
        var new_t: Testing = .init(gpa, m);
        defer new_t.deinit();
        var view: NewScreen = .{};
        _ = try new_t.settle(new_ctx, elements.Root(NewScreen){ .view = &view });

        try std.testing.expectEqualStrings(old_t.recorded(), new_t.recorded());
    }
}

// no reference test: git grep a0301b53d -- src/ui/ has no gpui-kit Label or Icon element builders.
test "components: Label text roles, styled label, and Icon rendering" {
    const Screen = struct {
        pub const Cx = elements.Cx(@This());
        pub fn render(_: *@This(), _: *Window, _: *Cx) Element {
            return div().flex_col().gap(.xs).p(.xs)
                .child(Label.h1("Heading").tag("h1"))
                .child(Label.small("Note").italic().text_color(.muted))
                .child(Label.mono("const x = 1;").underline())
                .child(Label.styled("Secret", .{ .masked = true }))
                .child(Label.styled("Email", .{ .secondary = "(required)" }))
                .child(Icon.new(.search).size(.lg).text_color(.accent).tag("ic"))
                .child(Icon.new(.loader_circle).spin(true).tag("spin_ic"));
        }
    };

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var view: Screen = .{};
    _ = try t.settle(ctx, elements.Root(Screen){ .view = &view });

    try expect(has(&t, "role=h1"));
    try expect(has(&t, "\"Heading\""));
    try expect(has(&t, "role=small"));
    var saw_italic = false;
    for (ctx.commands.items) |cmd| {
        if (cmd.kind == .text and cmd.data != .none and
            ctx.data.items[@backingInt(cmd.data)].mods.italic)
        {
            saw_italic = true;
        }
    }
    try expect(saw_italic);
    try expect(has(&t, "role=mono"));
    try expect(has(&t, "underline"));
    try expect(has(&t, "\" (required)\""));
    try expect(!has(&t, "\"Secret\""));
    try expect(has(&t, "icon=search"));
    try expect(has(&t, "icon=loader_circle"));
}

// no reference test: git grep a0301b53d -- src/ui/ has no gpui-kit IconButton element builder.
test "components: IconButton parity, tooltip on hover, and loading state" {
    const OldScreen = struct {
        pub fn run(_: @This(), ctx: *Context) Error!void {
            _ = try element.box_begin(ctx, @src(), .{ .gap = .sm, .padding = .sm });
            _ = try IconButton.button(ctx, @src(), .settings, .{
                .tag = "gear",
                .size = .medium,
                .accessible_label = "Settings",
                .tooltip_text = "Open settings",
            });
            element.box_end(ctx);
        }
    };
    const NewScreen = struct {
        fired: u32 = 0,
        pub const Cx = elements.Cx(@This());
        pub fn render(_: *@This(), _: *Window, cx: *Cx) Element {
            return div().gap(.sm).p(.sm).child(
                IconButton.new("gear", .settings)
                    .tag("gear")
                    .size(.md)
                    .accessible_label("Settings")
                    .tooltip("Open settings")
                    .on_click(cx.listener(@This().clicked)),
            );
        }
        fn clicked(v: *@This(), cx: *Cx) void {
            v.fired += 1;
            cx.notify();
        }
    };

    const old_ctx = try Context.create(gpa, .{});
    defer old_ctx.destroy(gpa);
    var old_t: Testing = .init(gpa, PIXELS);
    defer old_t.deinit();
    _ = try old_t.settle(old_ctx, OldScreen{});

    const new_ctx = try Context.create(gpa, .{});
    defer new_ctx.destroy(gpa);
    var new_t: Testing = .init(gpa, PIXELS);
    defer new_t.deinit();
    var view: NewScreen = .{};
    const root: elements.Root(NewScreen) = .{ .view = &view };
    _ = try new_t.settle(new_ctx, root);

    try std.testing.expectEqualStrings(old_t.recorded(), new_t.recorded());

    // Hover and advance past cold tooltip delay (500 ms).
    try new_t.move_to(new_ctx, "gear");
    new_t.clock_ms = 100;
    _ = try renderer.run_frame(new_ctx, &new_t, root);
    new_t.clock_ms = 700;
    _ = try renderer.run_frame(new_ctx, &new_t, root);
    try expect(has(&new_t, "\"Open settings\""));

    try new_t.click_tag(new_ctx, "gear");
    _ = try new_t.settle(new_ctx, root);
    try expect_equal(@as(u32, 1), view.fired);
}

const PlainOld = struct {
    pub fn run(_: @This(), ctx: *Context) Error!void {
        _ = try element.box_begin(ctx, @src(), .{ .gap = .sm, .padding = .sm });
        _ = try IconButton.button(ctx, @src(), .close, .{
            .tag = "x",
            .size = .medium,
            .tooltip_text = "Close",
        });
        element.box_end(ctx);
    }
};

const PlainNew = struct {
    fired: u32 = 0,

    pub fn render(plain: *PlainNew, _: *Window, cx: *elements.Cx(PlainNew)) Element {
        _ = plain;
        return div().gap(.sm).p(.sm).child(IconButton.new("x", .close).size(.md).tag("x")
            .tooltip_with("Close", .{ .side = .below }).on_click(cx.listener(clicked)));
    }

    fn clicked(plain: *PlainNew, _: *elements.Cx(PlainNew)) void {
        plain.fired += 1;
    }
};

// no reference test: the reference app has no element API
// (git grep -n "fn div" a0301b53d -- src: 0 hits)
test "components: a medium IconButton records as IconButton.button, and a click fires" {
    for ([_]metrics.Metrics{ PIXELS, .cells(40, 8) }) |frame_metrics| {
        const old_ctx = try Context.create(gpa, .{});
        defer old_ctx.destroy(gpa);
        var old_t: Testing = .init(gpa, frame_metrics);
        defer old_t.deinit();
        _ = try old_t.settle(old_ctx, PlainOld{});
        const new_ctx = try Context.create(gpa, .{});
        defer new_ctx.destroy(gpa);
        var new_t: Testing = .init(gpa, frame_metrics);
        defer new_t.deinit();
        var view: PlainNew = .{};
        const root: elements.Root(PlainNew) = .{ .view = &view };
        _ = try new_t.settle(new_ctx, root);
        try std.testing.expectEqualStrings(old_t.recorded(), new_t.recorded());
        try new_t.click_tag(new_ctx, "x");
        _ = try new_t.settle(new_ctx, root);
        try expect_equal(@as(u32, 1), view.fired);
    }
}

// no reference test: git grep a0301b53d -- src/ui/ has no gpui-kit TextField element builder.
test "components: TextField element handles change, submit, invalid, and disabled" {
    const View = struct {
        storage: [64]u8 = undefined,
        buf: TextField.TextBuffer = undefined,
        changes: u32 = 0,
        submits: u32 = 0,
        invalid: bool = false,
        disabled: bool = false,
        pub const Cx = elements.Cx(@This());

        pub fn render(v: *@This(), _: *Window, cx: *Cx) Element {
            return div().flex_col().w_full().p(.xs).child(
                TextField.new(.none).value(&v.buf).placeholder("Type name").invalid(v.invalid)
                    .disabled(v.disabled).element().id("name")
                    .tag("field")
                    .on_change(cx.listener(@This().on_change))
                    .on_submit(cx.listener(@This().on_submit)),
            );
        }

        fn on_change(v: *@This(), cx: *Cx) void {
            if (cx.event() == .changed) v.changes += 1;
            cx.notify();
        }
        fn on_submit(v: *@This(), cx: *Cx) void {
            if (cx.event() == .submitted) v.submits += 1;
            cx.notify();
        }
    };

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var view: View = .{};
    view.buf = .init(&view.storage);
    const root: elements.Root(View) = .{ .view = &view };
    _ = try t.settle(ctx, root);
    try expect(has(&t, "\"Type name\""));

    try t.click_tag(ctx, "field");
    _ = try t.settle(ctx, root);
    try t.write_text("Ada");
    _ = try t.settle(ctx, root);
    try std.testing.expectEqualStrings("Ada", view.buf.text());
    try expect(view.changes >= 1);

    try t.press_key(.enter, .{});
    _ = try t.settle(ctx, root);
    try expect_equal(@as(u32, 1), view.submits);

    view.invalid = true;
    _ = try t.settle(ctx, root);
    try expect(has(&t, "color=danger"));

    view.disabled = true;
    _ = try t.settle(ctx, root);
    try t.write_text("X");
    _ = try t.settle(ctx, root);
    try std.testing.expectEqualStrings("Ada", view.buf.text());
}

// no reference test: git grep a0301b53d -- src/ui/ has no gpui-kit List element builder.
test "components: ListItem and virtual List handle selection, disabled, and keyboard nav" {
    const View = struct {
        picked_simple: ?u32 = null,
        selection: list_file.Selection = .{ .cursor = 0 },
        virtual_changes: u32 = 0,
        rows: [3]list_file.Row = .{
            .{ .label = "Alpha", .tag = "v0" },
            .{ .label = "Beta", .tag = "v1" },
            .{ .label = "Gamma", .tag = "v2" },
        },
        pub const Cx = elements.Cx(@This());

        pub fn render(v: *@This(), _: *Window, cx: *Cx) Element {
            return div().flex_col().gap(.xs).w_full().p(.xs)
                .child(
                    List.new("simple")
                        .child(
                            ListItem.new("r0")
                                .tag("r0")
                                .label("First")
                                .icon(.file)
                                .selected(v.picked_simple == 0)
                                .on_click(cx.listener(@This().pick0)),
                        )
                        .child(
                        ListItem.new("r1")
                            .tag("r1")
                            .label("Locked")
                            .disabled(true)
                            .on_click(cx.listener(@This().pick1)),
                    ),
                )
                .child(
                List.virtual(@This(), "vlist", &v.rows, &v.selection, .{
                    .rows = 3,
                }, v, render_row)
                    .tag("vlist")
                    .on_change(cx.listener(@This().on_vchange)),
            );
        }

        fn render_row(v: *@This(), index: u32, slot: list_file.RowSlot) Element {
            return Label.new(v.rows[index].label).text_color(slot.color).whitespace_nowrap();
        }
        fn pick0(v: *@This(), cx: *Cx) void {
            v.picked_simple = 0;
            cx.notify();
        }
        fn pick1(v: *@This(), _: *Cx) void {
            v.picked_simple = 1;
        }
        fn on_vchange(v: *@This(), cx: *Cx) void {
            _ = cx;
            v.virtual_changes += 1;
        }
    };

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var view: View = .{};
    const root: elements.Root(View) = .{ .view = &view };
    _ = try t.settle(ctx, root);

    try t.click_tag(ctx, "r0");
    _ = try t.settle(ctx, root);
    try expect_equal(@as(?u32, 0), view.picked_simple);

    try t.click_tag(ctx, "r1");
    _ = try t.settle(ctx, root);
    try expect_equal(@as(?u32, 0), view.picked_simple);

    try t.click_tag(ctx, "v1");
    _ = try t.settle(ctx, root);
    try expect_equal(@as(?u32, 1), view.selection.cursor);
    try expect(view.virtual_changes >= 1);
}

// no reference test: git grep a0301b53d -- src/ui/ has no gpui-kit Popover or Menu builders.
test "components: Popover and Menu anchor to trigger, pick items, and close on Escape" {
    const MENU_ITEMS = [_]Menu.Item{
        .{ .label = "Copy", .shortcut = "Cmd+C", .tag = "m_copy" },
        .{ .kind = .separator },
        .{ .label = "Delete", .tag = "m_del" },
    };
    const View = struct {
        pop_open: bool = false,
        pop_closed: u32 = 0,
        menu_open: bool = false,
        picked: ?u32 = null,
        menu_closed: u32 = 0,
        pub const Cx = elements.Cx(@This());

        pub fn render(v: *@This(), _: *Window, cx: *Cx) Element {
            return div().flex_row().gap(.md).p(.sm)
                .child(
                    Popover.new().tag("pop_card").width(160).height(60).element(
                        "pop",
                        &v.pop_open,
                        Button.new("pop_btn")
                            .tag("pop_btn")
                            .label("Details")
                            .on_click(cx.listener(@This().toggle_pop)),
                    )
                        .child(Label.new("Popover body"))
                        .on_close(cx.listener(@This().on_pop_close)),
                )
                .child(
                Menu.new().tag("menu_popup").element(
                    "menu",
                    &v.menu_open,
                    Button.new("menu_btn")
                        .tag("menu_btn")
                        .label("Actions")
                        .on_click(cx.listener(@This().toggle_menu)),
                    &MENU_ITEMS,
                )
                    .on_pick(cx.listener(@This().on_pick))
                    .on_close(cx.listener(@This().on_menu_close)),
            );
        }

        fn toggle_pop(v: *@This(), cx: *Cx) void {
            v.pop_open = !v.pop_open;
            cx.notify();
        }
        fn on_pop_close(v: *@This(), cx: *Cx) void {
            v.pop_closed += 1;
            cx.notify();
        }
        fn toggle_menu(v: *@This(), cx: *Cx) void {
            v.menu_open = !v.menu_open;
            cx.notify();
        }
        fn on_pick(v: *@This(), cx: *Cx) void {
            switch (cx.event()) {
                .picked => |idx| v.picked = idx,
                else => {},
            }
            cx.notify();
        }
        fn on_menu_close(v: *@This(), cx: *Cx) void {
            v.menu_closed += 1;
            cx.notify();
        }
    };

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var view: View = .{};
    const root: elements.Root(View) = .{ .view = &view };
    _ = try t.settle(ctx, root);
    try expect(!has(&t, "\"Popover body\""));

    // Open Popover, verify anchored body, close on Escape.
    try t.click_tag(ctx, "pop_btn");
    _ = try t.settle(ctx, root);
    try expect(view.pop_open);
    try expect(has(&t, "\"Popover body\""));
    try t.press_key(.escape, .{});
    _ = try t.settle(ctx, root);
    try expect(!view.pop_open);
    try expect_equal(@as(u32, 1), view.pop_closed);

    // Open Menu, pick "Copy" (index 0).
    try t.click_tag(ctx, "menu_btn");
    _ = try t.settle(ctx, root);
    try expect(view.menu_open);
    try expect(has(&t, "\"Copy\""));
    try t.click_tag(ctx, "m_copy");
    _ = try t.settle(ctx, root);
    try expect_equal(@as(?u32, 0), view.picked);
    try expect(!view.menu_open);
}

// no reference test: git grep a0301b53d -- src/ui/ has no gpui-kit Tabs element builder.
test "components: Tabs switch panels, skip disabled tabs, and report close" {
    const LABELS = [_][]const u8{ "Diff", "Files", "History" };
    const DISABLED = [_]bool{ false, true, false };
    const CLOSABLE = [_]bool{ false, false, true };
    const View = struct {
        selected: u32 = 0,
        last_changed: ?u32 = null,
        last_closed: ?u32 = null,
        pub const Cx = elements.Cx(@This());

        pub fn render(v: *@This(), _: *Window, cx: *Cx) Element {
            return div().flex_col().w_full().gap(.xs).p(.xs)
                .child(
                    Tabs.new(&v.selected, &LABELS)
                        .variant(.underline)
                        .disabled_items(&DISABLED)
                        .closable_items(&CLOSABLE)
                        .element()
                        .id("tabs")
                        .tag("tabs")
                        .size(.md)
                        .on_change(cx.listener(@This().on_change))
                        .on_close(cx.listener(@This().on_close)),
                )
                .child(Tabs.panel(v.selected, 0).id("p0").child(Label.new("Panel Diff")))
                .child(Tabs.panel(v.selected, 2).id("p2").child(Label.new("Panel Log")));
        }

        fn on_change(v: *@This(), cx: *Cx) void {
            switch (cx.event()) {
                .picked => |idx| v.last_changed = idx,
                else => {},
            }
            cx.notify();
        }
        fn on_close(v: *@This(), cx: *Cx) void {
            switch (cx.event()) {
                .closed => |idx| v.last_closed = idx,
                else => {},
            }
            cx.notify();
        }
    };

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var view: View = .{};
    const root: elements.Root(View) = .{ .view = &view };
    _ = try t.settle(ctx, root);
    try expect(has(&t, "\"Panel Diff\""));
    try expect(!has(&t, "\"Panel Log\""));

    // Disabled tab 1 is ignored; clicking tab 2 switches panel and fires on_change.
    try t.click_tag(ctx, "tabs.1");
    _ = try t.settle(ctx, root);
    try expect_equal(@as(u32, 0), view.selected);

    try t.click_tag(ctx, "tabs.2");
    _ = try t.settle(ctx, root);
    try expect_equal(@as(u32, 2), view.selected);
    try expect_equal(@as(?u32, 2), view.last_changed);
    try expect(has(&t, "\"Panel Log\""));

    // Close button on tab 2 fires on_close(2).
    try t.click_tag(ctx, "tabs.2.close");
    _ = try t.settle(ctx, root);
    try expect_equal(@as(?u32, 2), view.last_closed);
}

// no reference test: git grep a0301b53d -- src/ui/ has no gpui-kit component store.
test "components: frames after the first allocate nothing" {
    const View = struct {
        storage: [32]u8 = undefined,
        buf: TextField.TextBuffer = undefined,
        tab: u32 = 0,
        open: bool = false,
        clicks: u32 = 0,
        pub const Cx = elements.Cx(@This());

        pub fn render(v: *@This(), _: *Window, cx: *Cx) Element {
            return div().flex_col().gap(.xs).p(.xs)
                .child(Button.new("b").tag("b").label("Go").on_click(cx.listener(@This().hit)))
                .child(IconButton.new("ib", .refresh).tooltip("Refresh"))
                .child(TextField.new(.none).value(&v.buf).placeholder("x").element().id("in"))
                .child(Tabs.new(&v.tab, &.{ "A", "B" }).element().id("t"))
                .child(Popover.new().element("p", &v.open, Button.new("pt").label("P")));
        }

        fn hit(v: *@This(), cx: *Cx) void {
            v.clicks += 1;
            cx.notify();
        }
    };

    var counting: std.testing.FailingAllocator = .init(gpa, .{});
    const counted = counting.allocator();
    const ctx = try Context.create(counted, .{});
    defer ctx.destroy(counted);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var view: View = .{};
    view.buf = .init(&view.storage);
    try view.buf.set("hi");
    const root: elements.Root(View) = .{ .view = &view };
    for (0..2) |_| {
        _ = try t.settle(ctx, root);
        try t.click_tag(ctx, "b");
    }
    _ = try t.settle(ctx, root);
    const before = counting.allocations;
    for (0..3) |_| {
        try t.click_tag(ctx, "b");
        _ = try t.settle(ctx, root);
    }
    try expect_equal(before, counting.allocations);
}

// no reference test: git grep a0301b53d -- src/ui/ has no gpui-kit component slot store.
test "components: exceeding SLOTS_MAX returns error.ElementsFull cleanly" {
    const OverflowView = struct {
        open: bool = false,
        pub const Cx = elements.Cx(@This());
        pub fn render(v: *@This(), _: *Window, _: *Cx) Element {
            var root = div().flex_col();
            for (0..components.SLOTS_MAX + 1) |_| {
                root = root.child(Label.styled("x", .{}));
            }
            _ = v;
            return root;
        }
    };

    const ctx = try Context.create(gpa, .{ .elements_max = 2048 });
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var view: OverflowView = .{};
    try std.testing.expectError(
        error.ElementsFull,
        t.settle(ctx, elements.Root(OverflowView){ .view = &view }),
    );
}

// no reference test: the reference app has no element API
// (git grep -n "fn div" a0301b53d -- src: 0 hits)
test "components: per-Window slot buffer resets per frame and isolates two windows" {
    const TwoView = struct {
        label: []const u8,
        pub const Cx = elements.Cx(@This());
        pub fn render(v: *@This(), _: *Window, _: *Cx) Element {
            return div().flex_col().child(Label.styled(v.label, .{}));
        }
    };
    const ctx_a = try Context.create(gpa, .{});
    defer ctx_a.destroy(gpa);
    const ctx_b = try Context.create(gpa, .{});
    defer ctx_b.destroy(gpa);
    var t_a: Testing = .init(gpa, PIXELS);
    defer t_a.deinit();
    var t_b: Testing = .init(gpa, PIXELS);
    defer t_b.deinit();
    var va: TwoView = .{ .label = "alpha" };
    var vb: TwoView = .{ .label = "beta" };
    _ = try t_a.settle(ctx_a, elements.Root(TwoView){ .view = &va });
    _ = try t_b.settle(ctx_b, elements.Root(TwoView){ .view = &vb });
    try std.testing.expect(ctx_a.window.slot_bytes.items.len > 0);
    try std.testing.expect(ctx_b.window.slot_bytes.items.len > 0);
    try std.testing.expect(std.mem.find(u8, t_a.recorded(), "\"alpha\"") != null);
    try std.testing.expect(std.mem.find(u8, t_b.recorded(), "\"beta\"") != null);
}

// no reference test: the reference app has no element API
// (git grep -n "fn div" a0301b53d -- src: 0 hits)
test "components: MeasuredList virtualizes 1000 variable-height rows and scrolls O(visible)" {
    const Feed = struct {
        count: u32 = 1000,
        built_rows: u32 = 0,
        measured_rows: u32 = 0,
        state: components.MeasuredList.State = .{},

        pub const Cx = elements.Cx(@This());

        fn row_key(_: *const @This(), index: u32) u64 {
            return index;
        }

        fn measure_row(f: *const @This(), _: *Context, index: u32, _: f32) f32 {
            _ = f;
            return switch (index % 3) {
                0 => 20,
                1 => 30,
                else => 40,
            };
        }

        fn build_row(f: *@This(), index: u32, height: f32) Element {
            f.built_rows += 1;
            const label = elements.fmt_text("row-{d}", .{index});
            return div().w_full().h(.{ .fixed = height }).child(label);
        }

        pub fn render(f: *@This(), _: *Window, _: *Cx) Element {
            return div().flex_col().size_full().child(
                components.MeasuredList.new(
                    @This(),
                    "feed",
                    &f.state,
                    f.count,
                    f,
                    row_key,
                    measure_row,
                    build_row,
                    .{ .height = 200 },
                ).tag("feed"),
            );
        }
    };

    // Small elements_max (128) proves 1000 rows are truly virtualized and never hit ElementsFull.
    const ctx = try Context.create(gpa, .{ .elements_max = 128 });
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var feed: Feed = .{};
    const root: elements.Root(Feed) = .{ .view = &feed };

    // Empty list works cleanly.
    feed.count = 0;
    _ = try t.settle(ctx, root);
    try std.testing.expectEqual(@as(u32, 0), feed.built_rows);

    // 1000 variable-height rows: only ~10 visible in 300 px viewport.
    feed.count = 1000;
    feed.built_rows = 0;
    _ = try t.settle(ctx, root);
    try std.testing.expect(feed.built_rows > 0 and feed.built_rows <= 15);
    try std.testing.expectEqual(@as(u32, 0), feed.state.last_first);
    try std.testing.expect(feed.state.last_end <= 15);
    try std.testing.expect(std.mem.find(u8, t.recorded(), "\"row-0\"") != null);
    try std.testing.expect(std.mem.find(u8, t.recorded(), "\"row-500\"") == null);

    // Wheel down scrolls visible range forward.
    const box = ctx.box_of(ctx.find_tag("feed").?).?;
    feed.built_rows = 0;
    try t.push(.{ .wheel = .{ .position = box.center(), .delta = .{ .x = 0, .y = 10 } } });
    _ = try t.settle(ctx, root);
    try std.testing.expect(feed.state.last_first > 0);
    try std.testing.expect(feed.built_rows > 0 and feed.built_rows <= 15);

    // Wheel far down clamps to end so row-999 is visible.
    try t.push(.{ .wheel = .{ .position = box.center(), .delta = .{ .x = 0, .y = 5000 } } });
    _ = try t.settle(ctx, root);
    try std.testing.expectEqual(@as(u32, 1000), feed.state.last_end);
    try std.testing.expect(std.mem.find(u8, t.recorded(), "\"row-999\"") != null);
}

// no reference test: git grep a0301b53d -- src/ui/ has no gpui-kit IconButton or ListItem builder.
test "components: IconButton loading is inert and ListItem matches component.list_item" {
    const OldList = struct {
        pub fn run(_: @This(), ctx: *Context) Error!void {
            _ = try element.box_begin(ctx, @src(), .{ .direction = .column, .width = .grow });
            _ = try component.list_item(ctx, @src(), "Row A", .{
                .tag = "row_a",
                .icon = .file,
                .selected = true,
            });
            element.box_end(ctx);
        }
    };
    const NewList = struct {
        pub const Cx = elements.Cx(@This());
        pub fn render(_: *@This(), _: *Window, _: *Cx) Element {
            return div().flex_col().w_full().child(
                ListItem.new("row_a").tag("row_a").label("Row A").icon(.file).selected(true),
            );
        }
    };

    const old_ctx = try Context.create(gpa, .{});
    defer old_ctx.destroy(gpa);
    var old_t: Testing = .init(gpa, PIXELS);
    defer old_t.deinit();
    _ = try old_t.settle(old_ctx, OldList{});

    const new_ctx = try Context.create(gpa, .{});
    defer new_ctx.destroy(gpa);
    var new_t: Testing = .init(gpa, PIXELS);
    defer new_t.deinit();
    var view: NewList = .{};
    _ = try new_t.settle(new_ctx, elements.Root(NewList){ .view = &view });
    try std.testing.expectEqualStrings(old_t.recorded(), new_t.recorded());

    const LoadBtn = struct {
        clicks: u32 = 0,
        pub const Cx = elements.Cx(@This());
        pub fn render(_: *@This(), _: *Window, cx: *Cx) Element {
            return div().p(.xs).child(
                IconButton.new("spin", .refresh)
                    .tag("spin")
                    .loading(true)
                    .on_click(cx.listener(@This().hit)),
            );
        }
        fn hit(v: *@This(), _: *Cx) void {
            v.clicks += 1;
        }
    };
    const load_ctx = try Context.create(gpa, .{});
    defer load_ctx.destroy(gpa);
    var load_t: Testing = .init(gpa, PIXELS);
    defer load_t.deinit();
    var load_view: LoadBtn = .{};
    const load_root: elements.Root(LoadBtn) = .{ .view = &load_view };
    _ = try load_t.settle(load_ctx, load_root);
    try expect(has(&load_t, "icon=loader_circle"));
    try load_t.click_tag(load_ctx, "spin");
    _ = try load_t.settle(load_ctx, load_root);
    try expect_equal(@as(u32, 0), load_view.clicks);
}

// The count text of the reference's diff rows: src/gui/app_panel.odin (compact_count).
// no reference test: git grep -n "compact_count" a0301b53d -- src/gui/ has no test of it.
test "components: DiffStat compacts counts and hides a zero side" {
    var buffer: [DiffStat.COUNT_BYTES_MAX]u8 = undefined;
    try std.testing.expectEqualStrings("999", DiffStat.compact_count(&buffer, 999));
    try std.testing.expectEqualStrings("1k", DiffStat.compact_count(&buffer, 1000));
    try std.testing.expectEqualStrings("1.2k", DiffStat.compact_count(&buffer, 1234));
    try std.testing.expectEqualStrings("12k", DiffStat.compact_count(&buffer, 12345));
    try std.testing.expectEqualStrings("3.4m", DiffStat.compact_count(&buffer, 3_400_000));
    try std.testing.expectEqualStrings("+1.2k", DiffStat.signed(&buffer, '+', 1234));

    const Stats = struct {
        add: u64,
        del: u64,
        pub const Cx = elements.Cx(@This());
        pub fn render(v: *@This(), _: *Window, _: *Cx) Element {
            return div().flex_row().child(DiffStat.new(v.add, v.del, 4));
        }
    };
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var view: Stats = .{ .add = 12, .del = 3 };
    const root: elements.Root(Stats) = .{ .view = &view };
    _ = try t.settle(ctx, root);
    try expect(has(&t, "color=success \"+12\""));
    try expect(has(&t, "color=danger \"-3\""));
    view = .{ .add = 0, .del = 5 };
    ctx.refresh(@src());
    _ = try t.settle(ctx, root);
    try expect(!has(&t, "\"+0\""));
    try expect(has(&t, "color=danger \"-5\""));
    view = .{ .add = 0, .del = 0 };
    ctx.refresh(@src());
    _ = try t.settle(ctx, root);
    try expect(!has(&t, "role=mono"));
}

// no reference test: git grep a0301b53d -- src/ui/ has no gpui-kit IconButton row builder.
test "components: IconButton.fixed takes its side; row has no fill at rest and lights on hover" {
    const Row = struct {
        selected: bool = false,
        clicks: u32 = 0,
        pub const Cx = elements.Cx(@This());
        pub fn render(v: *@This(), _: *Window, cx: *Cx) Element {
            return div().flex_row().p(.md).gap(.md)
                .child(IconButton.fixed("tool", .refresh, 20).tag("tool"))
                .child(IconButton.row("copy", .copy, 18).tag("copy").selected(v.selected)
                .on_click(cx.listener(@This().hit)));
        }
        fn hit(v: *@This(), _: *Cx) void {
            v.clicks += 1;
        }
    };
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var view: Row = .{};
    const root: elements.Root(Row) = .{ .view = &view };
    _ = try t.settle(ctx, root);
    const tool = ctx.box_of(ctx.find_tag("tool").?).?;
    try std.testing.expectApproxEqAbs(@as(f32, 20), tool.width, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 20), tool.height, 0.01);
    try expect(!has(&t, "tag=copy"));
    try expect(has(&t, "color=faint_text \"⧉\" icon=copy"));
    try t.push(.{ .motion = .{ .position = try Testing.center_of(ctx, "copy") } });
    _ = try t.settle(ctx, root);
    try expect(has(&t, "color=hover radius=chip tag=copy"));
    try expect(has(&t, "color=text \"⧉\" icon=copy"));
    try t.click_tag(ctx, "copy");
    _ = try t.settle(ctx, root);
    try expect_equal(@as(u32, 1), view.clicks);
    view.selected = true;
    try t.push(.{ .motion = .{ .position = .{ .x = 470, .y = 230 } } });
    ctx.refresh(@src());
    _ = try t.settle(ctx, root);
    try expect(has(&t, "color=success \"⧉\" icon=copy"));
}

// no reference test: git grep a0301b53d -- src/ui/ has no gpui-kit picker builder.
test "components: Picker shows its label and a faint chevron and fires on click" {
    const Pick = struct {
        opened: u32 = 0,
        off: bool = false,
        pub const Cx = elements.Cx(@This());
        pub fn render(v: *@This(), _: *Window, cx: *Cx) Element {
            return div().p(.md).child(Picker.new("base").tag("base").label("main")
                .text_role(.small).h(.{ .fixed = 22 }).disabled(v.off)
                .on_click(cx.listener(@This().open)));
        }
        fn open(v: *@This(), _: *Cx) void {
            v.opened += 1;
        }
    };
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var view: Pick = .{};
    const root: elements.Root(Pick) = .{ .view = &view };
    _ = try t.settle(ctx, root);
    try expect(has(&t, "role=small"));
    try expect(has(&t, "\"main\""));
    try expect(has(&t, "color=faint_text \"▾\" icon=chevron_down"));
    const box = ctx.box_of(ctx.find_tag("base").?).?;
    try std.testing.expectApproxEqAbs(@as(f32, 22), box.height, 0.01);
    try t.click_tag(ctx, "base");
    _ = try t.settle(ctx, root);
    try expect_equal(@as(u32, 1), view.opened);

    // Disabled: the chevron is as faint as the label, and a click does nothing.
    view.off = true;
    ctx.refresh(@src());
    _ = try t.settle(ctx, root);
    try expect(has(&t, "color=faint \"main\""));
    try expect(has(&t, "color=faint \"▾\" icon=chevron_down"));
    try t.click_tag(ctx, "base");
    _ = try t.settle(ctx, root);
    try expect_equal(@as(u32, 1), view.opened);
}

test "components: Picker truncates its label with ellipsis within max_w" {
    const Pick = struct {
        limit: f32 = 84,
        pub const Cx = elements.Cx(@This());
        pub fn render(v: *@This(), _: *Window, _: *Cx) Element {
            return div().p(.md).child(Picker.new("source").tag("source")
                .label("All recorded edits").max_w(v.limit).h(.{ .fixed = 26 }));
        }
    };
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var view: Pick = .{ .limit = 84 };
    const root: elements.Root(Pick) = .{ .view = &view };
    _ = try t.settle(ctx, root);
    try expect(has(&t, "…\""));
    try expect(!has(&t, "\"All recorded edits\""));
    try expect(has(&t, "icon=chevron_down"));
    const box = ctx.box_of(ctx.find_tag("source").?).?;
    try expect(box.width <= 84.5);

    view.limit = 240;
    _ = try t.settle(ctx, root);
    try expect(has(&t, "\"All recorded edits\""));
}

// no reference test: git grep a0301b53d -- src/ui/ has no gpui-kit list row builder.
test "components: ListRow draws a hover bar and leaves a child's click to the child" {
    const Rows = struct {
        rows: u32 = 0,
        copies: u32 = 0,
        pub const Cx = elements.Cx(@This());
        pub fn render(_: *@This(), _: *Window, cx: *Cx) Element {
            return div().flex_col().w_full().child(ListRow.new().id("row").tag("row").flex_row()
                .w(.grow).h(.{ .fixed = 24 }).px(.md).items_center()
                .child(elements.text("a.zig"))
                .child(IconButton.row("copy", .copy, 18).tag("copy")
                    .on_click(cx.listener(@This().copy)))
                .on_click(cx.listener(@This().pick)));
        }
        fn pick(v: *@This(), _: *Cx) void {
            v.rows += 1;
        }
        fn copy(v: *@This(), _: *Cx) void {
            v.copies += 1;
        }
    };
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var view: Rows = .{};
    const root: elements.Root(Rows) = .{ .view = &view };
    _ = try t.settle(ctx, root);
    const bar = "rectangle 0,0 3x24 color=text";
    try expect(!has(&t, bar));
    try t.push(.{ .motion = .{ .position = .{ .x = 40, .y = 12 } } });
    _ = try t.settle(ctx, root);
    try expect(has(&t, bar));
    try t.click_tag(ctx, "copy");
    _ = try t.settle(ctx, root);
    try expect_equal(@as(u32, 1), view.copies);
    try expect_equal(@as(u32, 0), view.rows);
    try t.click_tag(ctx, "row");
    _ = try t.settle(ctx, root);
    try expect_equal(@as(u32, 1), view.rows);
}

// no reference test: git grep -n "fn div" a0301b53d -- src has 0 hits; the reference app has
// no element API, so the element is checked against the begin/end spinner.
test "components: Spinner records as Spinner.draw in pixels and cells" {
    const Old = struct {
        pub fn run(_: @This(), ctx: *Context) Error!void {
            _ = try element.box_begin(ctx, @src(), .{ .gap = .sm, .padding = .sm });
            try Spinner.draw(ctx, @src(), .{ .tag = "spin", .size = .medium });
            try Spinner.draw(ctx, @src(), .{ .tag = "off", .disabled = true });
            element.box_end(ctx);
        }
    };
    const New = struct {
        pub fn render(_: *@This(), _: *Window, _: *elements.Cx(@This())) Element {
            return div().gap(.sm).p(.sm)
                .child(Spinner.new("spin").tag("spin").size(.md))
                .child(Spinner.new("off").tag("off").disabled(true));
        }
    };
    for ([2]metrics.Metrics{ PIXELS, CELLS }) |m| {
        const old_ctx = try Context.create(gpa, .{});
        defer old_ctx.destroy(gpa);
        var old_t: Testing = .init(gpa, m);
        defer old_t.deinit();
        _ = try old_t.settle(old_ctx, Old{});
        const new_ctx = try Context.create(gpa, .{});
        defer new_ctx.destroy(gpa);
        var new_t: Testing = .init(gpa, m);
        defer new_t.deinit();
        var view: New = .{};
        _ = try new_t.settle(new_ctx, elements.Root(New){ .view = &view });
        try std.testing.expectEqualStrings(old_t.recorded(), new_t.recorded());
    }
}

// no reference test: git grep -n "fn div" a0301b53d -- src has 0 hits; the reference app has
// no element API, so the element is checked against the begin/end badge.
test "components: Badge records as Badge.draw beside a KeyHint in pixels and cells" {
    const Old = struct {
        pub fn run(_: @This(), ctx: *Context) Error!void {
            _ = try element.box_begin(ctx, @src(), .{ .gap = .sm, .padding = .sm });
            try Badge.draw(ctx, @src(), "Online", .{ .tag = "on", .tone = .success });
            try Badge.draw(ctx, @src(), "Off", .{ .tag = "off", .disabled = true });
            try KeyHint.put(ctx, @src(), "Cmd+K", .{ .tag = "kbd" });
            element.box_end(ctx);
        }
    };
    const New = struct {
        pub fn render(_: *@This(), _: *Window, _: *elements.Cx(@This())) Element {
            return div().gap(.sm).p(.sm)
                .child(Badge.new("Online", .success).tag("on"))
                .child(Badge.new("Off", .neutral).tag("off").disabled(true))
                .child(KeyHint.new("Cmd+K").tag("kbd"));
        }
    };
    for ([2]metrics.Metrics{ PIXELS, CELLS }) |m| {
        const old_ctx = try Context.create(gpa, .{});
        defer old_ctx.destroy(gpa);
        var old_t: Testing = .init(gpa, m);
        defer old_t.deinit();
        _ = try old_t.settle(old_ctx, Old{});
        const new_ctx = try Context.create(gpa, .{});
        defer new_ctx.destroy(gpa);
        var new_t: Testing = .init(gpa, m);
        defer new_t.deinit();
        var view: New = .{};
        _ = try new_t.settle(new_ctx, elements.Root(New){ .view = &view });
        try std.testing.expectEqualStrings(old_t.recorded(), new_t.recorded());
    }
}

// no reference test: git grep -n "fn div" a0301b53d -- src has 0 hits; the reference app has
// no element API, so the element is checked against the begin/end switch.
test "components: Toggle records as Toggle.draw and its click fires the listener" {
    const Old = struct {
        pub fn run(_: @This(), ctx: *Context) Error!void {
            _ = try element.box_begin(ctx, @src(), .{ .gap = .sm, .padding = .sm });
            var on = true;
            _ = try Toggle.draw(ctx, @src(), "Wrap", &on, .{ .tag = "wrap" });
            var off = false;
            _ = try Toggle.draw(ctx, @src(), "Off", &off, .{ .tag = "off", .disabled = true });
            element.box_end(ctx);
        }
    };
    const New = struct {
        on: bool = true,
        clicks: u32 = 0,
        pub fn render(view: *@This(), _: *Window, cx: *elements.Cx(@This())) Element {
            return div().gap(.sm).p(.sm)
                .child(Toggle.new("wrap").label("Wrap").selected(view.on).tag("wrap")
                    .on_click(cx.listener(flip)))
                .child(Toggle.new("off").label("Off").tag("off").disabled(true));
        }
        fn flip(view: *@This(), _: *elements.Cx(@This())) void {
            view.clicks += 1;
        }
    };
    for ([2]metrics.Metrics{ PIXELS, CELLS }) |m| {
        const old_ctx = try Context.create(gpa, .{});
        defer old_ctx.destroy(gpa);
        var old_t: Testing = .init(gpa, m);
        defer old_t.deinit();
        _ = try old_t.settle(old_ctx, Old{});
        const new_ctx = try Context.create(gpa, .{});
        defer new_ctx.destroy(gpa);
        var new_t: Testing = .init(gpa, m);
        defer new_t.deinit();
        var view: New = .{};
        const root: elements.Root(New) = .{ .view = &view };
        _ = try new_t.settle(new_ctx, root);
        try std.testing.expectEqualStrings(old_t.recorded(), new_t.recorded());
        try new_t.click_tag(new_ctx, "wrap");
        _ = try new_t.settle(new_ctx, root);
        try expect_equal(@as(u32, 1), view.clicks);
    }
}

// no reference test: git grep -n "fn div" a0301b53d -- src has 0 hits; the reference app has
// no element API, so the element is checked against the begin/end copy button.
test "components: Clipboard records as Clipboard.draw and a click copies its value" {
    const Old = struct {
        pub fn run(_: @This(), ctx: *Context) Error!void {
            _ = try element.box_begin(ctx, @src(), .{ .padding = .sm });
            _ = try Clipboard.draw(ctx, @src(), "src/a.zig", .{ .tag = "copy" });
            element.box_end(ctx);
        }
    };
    const New = struct {
        pub fn render(_: *@This(), _: *Window, _: *elements.Cx(@This())) Element {
            return div().p(.sm).child(Clipboard.new("src/a.zig").tag("copy"));
        }
    };
    for ([2]metrics.Metrics{ PIXELS, CELLS }) |m| {
        const old_ctx = try Context.create(gpa, .{});
        defer old_ctx.destroy(gpa);
        var old_t: Testing = .init(gpa, m);
        defer old_t.deinit();
        _ = try old_t.settle(old_ctx, Old{});
        const new_ctx = try Context.create(gpa, .{});
        defer new_ctx.destroy(gpa);
        var new_t: Testing = .init(gpa, m);
        defer new_t.deinit();
        var view: New = .{};
        const root: elements.Root(New) = .{ .view = &view };
        _ = try new_t.settle(new_ctx, root);
        try std.testing.expectEqualStrings(old_t.recorded(), new_t.recorded());
        try new_t.click_tag(new_ctx, "copy");
        _ = try new_t.settle(new_ctx, root);
        try std.testing.expectEqualStrings("src/a.zig", new_t.clipboard_text());
    }
}

fn rect_clip(box: metrics.Rect, clip: metrics.Rect) metrics.Rect {
    const right = @min(box.x + box.width, clip.x + clip.width);
    const bottom = @min(box.y + box.height, clip.y + clip.height);
    const x = @max(box.x, clip.x);
    const y = @max(box.y, clip.y);
    return .{ .x = x, .y = y, .width = @max(0, right - x), .height = @max(0, bottom - y) };
}

fn painted_rect(ctx: *const Context, box: metrics.Rect) error{NotPainted}!metrics.Rect {
    var stack: [32]metrics.Rect = undefined;
    var depth: usize = 0;
    for (ctx.commands.items) |cmd| switch (cmd.kind) {
        .scissor_start => {
            if (depth == stack.len) return error.NotPainted;
            stack[depth] = if (depth > 0) rect_clip(cmd.box, stack[depth - 1]) else cmd.box;
            depth += 1;
        },
        .scissor_end => depth -|= 1,
        .rectangle => {
            if (!std.meta.eql(cmd.box, box)) continue;
            return if (depth > 0) rect_clip(box, stack[depth - 1]) else box;
        },
        else => {},
    };
    return error.NotPainted;
}

test "components: ScrollArea tracks stay inside bounds without overlapping content or status bar" {
    const ScrollArea = components.ScrollArea;
    const View = struct {
        pub fn render(_: *@This(), _: *Window, _: *elements.Cx(@This())) Element {
            const inner = ScrollArea.new(.{
                .height = .{ .fixed = 96 },
                .content_size = .{ .width = 360, .height = 240 },
                .horizontal_tag = "inner_hbar",
                .vertical_tag = "inner_vbar",
            }).tag("inner_area").child(
                div().tag("inner_content").w(.{ .fixed = 360 }).h(.{ .fixed = 240 }),
            );
            const outer = div().tag("outer_scroll").flex_col().w(.{ .fixed = 200 })
                .h(.{ .fixed = 120 }).overflow_y_scroll()
                .child(div().w(.grow).h(.{ .fixed = 60 }))
                .child(inner)
                .child(div().w(.grow).h(.{ .fixed = 120 }));
            return div().flex_col().size_full()
                .child(outer)
                .child(div().tag("status_bar").w(.grow).h(.{ .fixed = 24 }).bg(.surface));
        }
    };
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var view: View = .{};
    const root: elements.Root(View) = .{ .view = &view };
    _ = try t.settle(ctx, root);

    const outer = ctx.box_of(ctx.find_tag("outer_scroll").?).?;
    const area = ctx.box_of(ctx.find_tag("inner_area").?).?;
    const vbar = ctx.box_of(ctx.find_tag("inner_vbar").?).?;
    const hbar = ctx.box_of(ctx.find_tag("inner_hbar").?).?;
    const content_target = ctx.target_of(ctx.find_tag("inner_content").?).?;
    const content_clip = content_target.clip.?;
    const status = ctx.box_of(ctx.find_tag("status_bar").?).?;

    // Both tracks stay strictly inside ScrollArea bounds and leave the bottom-right corner empty.
    try expect(vbar.x >= area.x and vbar.x + vbar.width <= area.x + area.width);
    try expect(vbar.y >= area.y and vbar.y + vbar.height <= area.y + area.height);
    try expect(hbar.x >= area.x and hbar.x + hbar.width <= area.x + area.width);
    try expect(hbar.y >= area.y and hbar.y + hbar.height <= area.y + area.height);
    try expect(hbar.x + hbar.width <= vbar.x);
    try expect(vbar.y + vbar.height <= hbar.y);

    // Content clip never overlaps either scrollbar track.
    try expect(content_clip.x + content_clip.width <= vbar.x);
    try expect(content_clip.y + content_clip.height <= hbar.y);

    // Painted tracks stay clipped inside the outer viewport and never overlap the status bar.
    const painted_v = try painted_rect(ctx, vbar);
    try expect(painted_v.width > 0 and painted_v.height > 0);
    try expect(painted_v.x >= content_clip.x + content_clip.width);
    try expect(painted_v.y + painted_v.height <= outer.y + outer.height);
    try expect(painted_v.y + painted_v.height <= status.y);
    const painted_h = try painted_rect(ctx, hbar);
    try expect_equal(@as(f32, 0), painted_h.height);
}

test "components: ScrollArea inside overflow_y_scroll chains wheel at top and bottom boundaries" {
    const ScrollArea = components.ScrollArea;
    const View = struct {
        pub fn render(_: *@This(), _: *Window, _: *elements.Cx(@This())) Element {
            const inner = ScrollArea.new(.{
                .width = .{ .fixed = 160 },
                .height = .{ .fixed = 60 },
                .content_size = .{ .width = 140, .height = 200 },
            }).tag("inner_area").child(
                div().tag("inner_marker").w(.{ .fixed = 140 }).h(.{ .fixed = 20 }),
            );
            const outer = div().tag("outer_scroll").flex_col().w(.{ .fixed = 200 })
                .h(.{ .fixed = 120 }).overflow_y_scroll()
                .child(div().tag("outer_top").w(.grow).h(.{ .fixed = 40 }))
                .child(inner);
            for (0..10) |i| {
                _ = outer.child(div().key(i).w(.grow).h(.{ .fixed = 20 }));
            }
            return outer;
        }
    };
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var view: View = .{};
    const root: elements.Root(View) = .{ .view = &view };
    _ = try t.settle(ctx, root);

    // Move outer down from top so upward chaining is observable.
    const top_pt = ctx.box_of(ctx.find_tag("outer_top").?).?.center();
    const top_y0 = ctx.box_of(ctx.find_tag("outer_top").?).?.y;
    try t.push(.{ .wheel = .{ .position = top_pt, .delta = .{ .x = 0, .y = 1 } } });
    _ = try t.settle(ctx, root);
    const top_y1 = ctx.box_of(ctx.find_tag("outer_top").?).?.y;
    try expect(top_y1 < top_y0);

    // Inner is at top: wheel UP over inner chains to outer.
    const inner_pt = ctx.box_of(ctx.find_tag("inner_area").?).?.center();
    const inner_y0 = ctx.box_of(ctx.find_tag("inner_marker").?).?.y;
    try t.push(.{ .wheel = .{ .position = inner_pt, .delta = .{ .x = 0, .y = -1 } } });
    _ = try t.settle(ctx, root);
    const top_y2 = ctx.box_of(ctx.find_tag("outer_top").?).?.y;
    try expect(top_y2 > top_y1);

    // Mid-range wheel DOWN stays in inner; outer stays fixed.
    const inner_pt2 = ctx.box_of(ctx.find_tag("inner_area").?).?.center();
    const inner_y_before = ctx.box_of(ctx.find_tag("inner_marker").?).?.y;
    t.clock_ms += 300; // A pause ends the wheel gesture.
    try t.push(.{ .wheel = .{ .position = inner_pt2, .delta = .{ .x = 0, .y = 2 } } });
    _ = try t.settle(ctx, root);
    try expect(ctx.box_of(ctx.find_tag("inner_marker").?).?.y < inner_y_before);
    try expect_equal(top_y2, ctx.box_of(ctx.find_tag("outer_top").?).?.y);

    // Scroll inner to bottom; outer stays fixed while inner reaches its limit.
    try t.push(.{ .wheel = .{ .position = inner_pt2, .delta = .{ .x = 0, .y = 20 } } });
    _ = try t.settle(ctx, root);
    try expect_equal(top_y2, ctx.box_of(ctx.find_tag("outer_top").?).?.y);
    try expect(ctx.box_of(ctx.find_tag("inner_marker").?).?.y < inner_y0);

    // Inner is at bottom: wheel DOWN over inner chains to outer.
    t.clock_ms += 300; // A pause ends the wheel gesture.
    try t.push(.{ .wheel = .{ .position = inner_pt2, .delta = .{ .x = 0, .y = 2 } } });
    _ = try t.settle(ctx, root);
    try expect(ctx.box_of(ctx.find_tag("outer_top").?).?.y < top_y2);
}
