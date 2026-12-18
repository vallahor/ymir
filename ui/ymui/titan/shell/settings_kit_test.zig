//! Tests of the kit's Settings parts: `SettingsRow`, `SectionHeader` and `PageColumn`.

const std = @import("std");
const components = @import("../components.zig");
const context = @import("ymui").context;
const element = @import("ymui").element;
const event = @import("ymui").event;
const metrics = @import("ymui").metrics;
const Testing = @import("ymui").testing.Testing;

const Context = context.Context;
const Error = context.Error;
const Id = @import("ymui").id.Id;
const PageColumn = components.PageColumn;
const SectionHeader = components.SectionHeader;
const SettingsRow = components.SettingsRow;
const Toggle = components.Toggle;
const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expect_equal = std.testing.expectEqual;

const WIDE: metrics.Metrics = .pixels(.{ .width = 1000, .height = 400 }, 1);
const LONG_PATH = "/Users/someone/projects/a-very-long-folder-name/with/many/levels/deep/" ++
    "and-a-file-name-that-is-long.zig";

const Screen = struct {
    title: []const u8 = "Name",
    description: []const u8 = "",
    dirty: bool = false,
    lit: bool = false,
    below: bool = false,
    hint: ?f32 = null,
    width: f32 = 120,
    rows: u32 = 1,
    reveal: ?Id = null,
    row: SettingsRow.Row = undefined,
    page: Id = .none,
    resets: u32 = 0,

    pub fn run(screen: *Screen, ctx: *Context) Error!void {
        screen.page = try PageColumn.new().tag("page").reveal(screen.reveal).begin(ctx, @src());
        defer PageColumn.end(ctx);
        try SectionHeader.new("General").tag("section").show(ctx, @src());
        for (0..screen.rows) |index| {
            const row = try SettingsRow.new(screen.title)
                .key(.{ .number = index })
                .tag(if (index == 0) "row" else "")
                .title_tag(if (index == 0) "title" else "")
                .description(screen.description)
                .dirty(screen.dirty)
                .lit(screen.lit)
                .control_below(screen.below)
                .control_width(screen.hint)
                .begin(ctx, @src());
            defer SettingsRow.end(ctx);
            if (index == 0) screen.row = row;
            if (row.reset) screen.resets += 1;
            _ = try element.box_begin(ctx, @src(), .{
                .tag = if (index == 0) "control" else "",
                .width = .{ .fixed = screen.width },
                .height = .{ .fixed = ctx.metrics.line },
                .fill = .surface,
            });
            element.box_end(ctx);
        }
    }
};

const Probe = struct {
    ctx: *Context,
    testing: Testing,

    fn init(frame_metrics: metrics.Metrics) !Probe {
        return .{ .ctx = try Context.create(gpa, .{}), .testing = .init(gpa, frame_metrics) };
    }

    fn deinit(probe: *Probe) void {
        probe.testing.deinit();
        probe.ctx.destroy(gpa);
    }

    fn settle(probe: *Probe, screen: *Screen) !void {
        _ = try probe.testing.settle(probe.ctx, screen);
    }

    fn rect(probe: *const Probe, tag: []const u8) !metrics.Rect {
        const id = probe.ctx.find_tag(tag) orelse return error.TagNotFound;
        if (probe.ctx.box_of(id)) |box| return box;
        for (probe.ctx.commands.items) |item| {
            if (item.kind != .text or item.data == .none) continue;
            if (probe.ctx.data.items[@backingInt(item.data)].id == id) return item.box;
        }
        return error.TagNotFound;
    }

    fn shows(probe: *Probe, part: []const u8) bool {
        return std.mem.find(u8, probe.testing.recorded(), part) != null;
    }

    fn data_of(probe: *const Probe, tag: []const u8) !@import("ymui").command.UserData {
        const id = probe.ctx.find_tag(tag) orelse return error.TagNotFound;
        for (probe.ctx.data.items) |data| {
            if (data.id == id) return data;
        }
        return error.TagNotFound;
    }
};

// reference: src/gui/app_settings.odin:52 (set_row: 10 px above and under, the control beside
// the title line at the right, under the text when it leaves less than 24 + 160 px)
test "kit settings: SettingsRow puts the control beside the text or under it" {
    var probe: Probe = try .init(WIDE);
    defer probe.deinit();
    var screen: Screen = .{ .description = "A short note." };
    try probe.settle(&screen);
    try expect(!screen.row.stacked);
    const row = try probe.rect("row");
    const control = try probe.rect("control");
    const title = try probe.rect("title");
    try expect_equal(row.x + row.width, control.x + control.width);
    try expect_equal(row.y + 10, title.y - 6);
    try expect(row.height >= 36);
    try expect(probe.shows("role=small color=muted \"A short note.\""));
    // 672 wide: a 488 px control leaves the text its 184 px; 489 px does not.
    screen.width = 488;
    try probe.settle(&screen);
    try expect(!screen.row.stacked);
    screen.width = 489;
    try probe.settle(&screen);
    try expect(screen.row.stacked);
    try expect((try probe.rect("control")).y > (try probe.rect("title")).y);
    screen.width = 120;
    screen.hint = 600;
    try probe.settle(&screen);
    try expect(screen.row.stacked);
    screen.hint = null;
    screen.below = true;
    try probe.settle(&screen);
    try expect(screen.row.stacked);
}

// reference: src/gui/app_settings.odin:97 (set_row: an empty title gives the controls the
// whole row, a grow box with no text)
test "kit settings: SettingsRow with no title gives the controls the whole row" {
    var probe: Probe = try .init(WIDE);
    defer probe.deinit();
    var screen: Screen = .{ .title = "", .width = 600 };
    try probe.settle(&screen);
    try expect(!screen.row.stacked);
    try expect(probe.ctx.find_tag("title") == null);
    try expect_equal((try probe.rect("row")).x, (try probe.rect("control")).x);
}

// reference: src/gui/app_settings.odin:80 (set_row: the 20 px reset of a dirty row) and :128
test "kit settings: SettingsRow reset shows while dirty and fires on click and Enter" {
    var probe: Probe = try .init(WIDE);
    defer probe.deinit();
    var screen: Screen = .{};
    try probe.settle(&screen);
    try expect(probe.ctx.find_tag("settings_reset") == null);
    screen.dirty = true;
    try probe.settle(&screen);
    try expect(probe.shows("icon=rotate_ccw"));
    const reset = try probe.rect("settings_reset");
    try expect_equal(@as(f32, 20), reset.width);
    try expect_equal(@as(f32, 20), reset.height);
    try expect_equal(@as(u32, 0), screen.resets);
    try probe.testing.click(reset.center());
    try probe.settle(&screen);
    try expect_equal(@as(u32, 1), screen.resets);
    try probe.testing.press_key(.tab, .{});
    try probe.settle(&screen);
    try probe.testing.press_key(.enter, .{});
    try probe.settle(&screen);
    try expect_equal(@as(u32, 2), screen.resets);
    screen.dirty = false;
    try probe.settle(&screen);
    try expect(!probe.shows("icon=rotate_ccw"));
}

// reference: src/gui/app_settings.odin:58 (set_row: lit, the selection fill of a jumped-to
// row) and :108 (set_word_cut: a path wider than half the page keeps its end)
test "kit settings: SettingsRow lit fill and the cut of a long path title" {
    var probe: Probe = try .init(WIDE);
    defer probe.deinit();
    var screen: Screen = .{ .title = LONG_PATH };
    try probe.settle(&screen);
    try expect(!probe.shows("color=selection"));
    try expect(!probe.shows("\"" ++ LONG_PATH ++ "\""));
    try expect(probe.shows("\"…"));
    try expect(probe.shows("and-a-file-name-that-is-long.zig\""));
    screen.lit = true;
    try probe.settle(&screen);
    try expect(probe.shows("color=selection"));
}

// no reference test: git grep -n 'section' a0301b53d -- 'src/*_test.odin' finds no test of a
// settings section; the boxes follow component.section, which this header replaces
test "kit settings: SectionHeader draws the bold title over a rule in pixels and cells" {
    for ([_]metrics.Metrics{ WIDE, .cells(100, 30) }) |frame_metrics| {
        var probe: Probe = try .init(frame_metrics);
        defer probe.deinit();
        var screen: Screen = .{};
        try probe.settle(&screen);
        const section = try probe.rect("section");
        const pixel = frame_metrics.unit == .pixel;
        try expect_equal(@as(f32, if (pixel) 14 + 24 + 1 + 3 else 2), section.height);
        try expect(probe.shows("role=bold color=strong \"General\""));
    }
}

// reference: src/gui/app_settings.odin:320 (settings_body: 24 px at the sides, 20 above,
// 32 under, at most SET_W wide, centered; it scrolls)
test "kit settings: PageColumn centers the column, scrolls on the wheel and reveals a row" {
    var probe: Probe = try .init(.pixels(.{ .width = 1000, .height = 200 }, 1));
    defer probe.deinit();
    var screen: Screen = .{ .rows = 12 };
    try probe.settle(&screen);
    const row = try probe.rect("row");
    try expect_equal(@as(f32, 672), row.width);
    try expect_equal(@as(f32, 164), row.x);
    const top = row.y;
    const wheel: event.Data = .{ .wheel = .{
        .position = .{ .x = 500, .y = 100 },
        .delta = .{ .x = 0, .y = 1 },
    } };
    try probe.testing.push(wheel);
    try probe.settle(&screen);
    try expect_equal(top - 20, (try probe.rect("row")).y);
    // Scrolled past the row, `reveal` brings its top back to the top of the view.
    for (0..8) |_| try probe.testing.push(wheel);
    try probe.settle(&screen);
    try expect((try probe.rect("row")).y < (try probe.rect("page")).y);
    screen.reveal = probe.ctx.find_tag("row");
    try probe.settle(&screen);
    try expect_equal((try probe.rect("page")).y, (try probe.rect("row")).y);
}

test "kit settings: SettingsRow.child indents text and hairline and aligns controls" {
    const ChildScene = struct {
        pub fn run(_: @This(), ctx: *Context) Error!void {
            _ = try PageColumn.new().tag("page").begin(ctx, @src());
            defer PageColumn.end(ctx);
            {
                _ = try SettingsRow.new("Parent")
                    .tag("parent_row")
                    .title_tag("parent_title")
                    .begin(ctx, @src());
                defer SettingsRow.end(ctx);
                _ = try element.box_begin(ctx, @src(), .{
                    .tag = "parent_ctrl",
                    .width = .{ .fixed = if (ctx.metrics.unit == .pixel) 40 else 4 },
                    .height = .{ .fixed = ctx.metrics.line },
                    .fill = .surface,
                });
                element.box_end(ctx);
            }
            {
                _ = try SettingsRow.new("Dependent")
                    .tag("child_row")
                    .title_tag("child_title")
                    .child(true)
                    .begin(ctx, @src());
                defer SettingsRow.end(ctx);
                _ = try element.box_begin(ctx, @src(), .{
                    .tag = "child_ctrl",
                    .width = .{ .fixed = if (ctx.metrics.unit == .pixel) 40 else 4 },
                    .height = .{ .fixed = ctx.metrics.line },
                    .fill = .surface,
                });
                element.box_end(ctx);
            }
        }
    };
    const cases = [_]struct { m: metrics.Metrics, indent: f32 }{
        .{ .m = WIDE.with_density(1), .indent = 16 },
        .{ .m = WIDE.with_density(2), .indent = 16 },
        .{ .m = .cells(100, 30), .indent = 2 },
    };
    for (cases) |c| {
        var probe: Probe = try .init(c.m);
        defer probe.deinit();
        _ = try probe.testing.settle(probe.ctx, ChildScene{});
        const parent_row = try probe.rect("parent_row");
        const child_row = try probe.rect("child_row");
        const parent_title = try probe.rect("parent_title");
        const child_title = try probe.rect("child_title");
        const parent_ctrl = try probe.rect("parent_ctrl");
        const child_ctrl = try probe.rect("child_ctrl");
        try expect_equal(parent_title.x + c.indent, child_title.x);
        try expect_equal(parent_row.x + c.indent, child_row.x);
        try expect_equal(parent_row.x + parent_row.width, child_row.x + child_row.width);
        try expect_equal(parent_ctrl.x + parent_ctrl.width, child_ctrl.x + child_ctrl.width);
        try expect(child_row.y >= parent_row.y + parent_row.height);
    }
}

test "kit settings: a SettingsRow opened inside a SettingsRow fails the frame" {
    const NestedScene = struct {
        pub fn run(_: @This(), ctx: *Context) Error!void {
            _ = try PageColumn.new().begin(ctx, @src());
            defer PageColumn.end(ctx);
            _ = try SettingsRow.new("Outer").begin(ctx, @src());
            defer SettingsRow.end(ctx);
            _ = try SettingsRow.new("Inner").begin(ctx, @src());
            defer SettingsRow.end(ctx);
        }
    };
    var probe: Probe = try .init(WIDE);
    defer probe.deinit();
    probe.testing.log_nested_settings_row = false;
    try std.testing.expectError(
        error.NestedSettingsRow,
        probe.testing.settle(probe.ctx, NestedScene{}),
    );
    try std.testing.expectEqualStrings("run", probe.ctx.nested_settings_row_source.?.fn_name);
}

test "kit settings: Toggle with empty label in SettingsRow inherits row title" {
    const Semantic = @import("ymui").command.Semantic;
    const ShadowsScene = struct {
        shadows: bool = true,
        sandbox: bool = false,
        long_on: bool = true,

        pub fn run(scene: *@This(), ctx: *Context) Error!void {
            _ = try PageColumn.new().begin(ctx, @src());
            defer PageColumn.end(ctx);
            {
                _ = try SettingsRow.new("Shadows").begin(ctx, @src());
                defer SettingsRow.end(ctx);
                _ = try Toggle.draw(ctx, @src(), "", &scene.shadows, .{ .tag = "shadows" });
            }
            {
                _ = try SettingsRow.new("Plugin").begin(ctx, @src());
                defer SettingsRow.end(ctx);
                _ = try Toggle.draw(ctx, @src(), "Sandbox", &scene.sandbox, .{ .tag = "sandbox" });
            }
            {
                _ = try SettingsRow.new(LONG_PATH).begin(ctx, @src());
                defer SettingsRow.end(ctx);
                _ = try Toggle.draw(ctx, @src(), "", &scene.long_on, .{ .tag = "long_toggle" });
            }
        }
    };
    var probe: Probe = try .init(.pixels(.{ .width = 360, .height = 400 }, 1));
    defer probe.deinit();
    var scene: ShadowsScene = .{};
    _ = try probe.testing.settle(probe.ctx, &scene);

    const shadows = try probe.data_of("shadows");
    try expect_equal(Semantic.toggle, shadows.semantic);
    try std.testing.expectEqualStrings("Shadows", probe.ctx.event_text(shadows.label));

    const sandbox = try probe.data_of("sandbox");
    try expect_equal(Semantic.toggle, sandbox.semantic);
    try std.testing.expectEqualStrings("Sandbox", probe.ctx.event_text(sandbox.label));

    // Even when `word_cut` shortens the visible title, the switch keeps the full row title.
    const long_toggle = try probe.data_of("long_toggle");
    try expect_equal(Semantic.toggle, long_toggle.semantic);
    try std.testing.expectEqualStrings(LONG_PATH, probe.ctx.event_text(long_toggle.label));
}

test "kit settings: Toggle with empty label outside a titled SettingsRow fails the frame" {
    const BareScene = struct {
        on: bool = false,

        pub fn run(scene: *@This(), ctx: *Context) Error!void {
            _ = try PageColumn.new().begin(ctx, @src());
            defer PageColumn.end(ctx);
            _ = try Toggle.draw(ctx, @src(), "", &scene.on, .{ .tag = "bare" });
        }
    };
    const AfterRowScene = struct {
        on: bool = false,

        pub fn run(scene: *@This(), ctx: *Context) Error!void {
            _ = try PageColumn.new().begin(ctx, @src());
            defer PageColumn.end(ctx);
            {
                _ = try SettingsRow.new("Shadows").begin(ctx, @src());
                defer SettingsRow.end(ctx);
                _ = try Toggle.draw(ctx, @src(), "", &scene.on, .{ .tag = "inside" });
            }
            _ = try Toggle.draw(ctx, @src(), "", &scene.on, .{ .tag = "outside" });
        }
    };
    const EmptyRowScene = struct {
        on: bool = false,

        pub fn run(scene: *@This(), ctx: *Context) Error!void {
            _ = try PageColumn.new().begin(ctx, @src());
            defer PageColumn.end(ctx);
            _ = try SettingsRow.new("").begin(ctx, @src());
            defer SettingsRow.end(ctx);
            _ = try Toggle.draw(ctx, @src(), "", &scene.on, .{ .tag = "untitled" });
        }
    };
    const NamedScene = struct {
        on: bool = false,

        pub fn run(scene: *@This(), ctx: *Context) Error!void {
            _ = try PageColumn.new().begin(ctx, @src());
            defer PageColumn.end(ctx);
            _ = try Toggle.draw(ctx, @src(), "Wrap", &scene.on, .{ .tag = "wrap" });
        }
    };

    inline for (.{ BareScene{}, AfterRowScene{}, EmptyRowScene{} }) |initial| {
        var probe: Probe = try .init(WIDE);
        defer probe.deinit();
        probe.testing.log_unnamed_toggle = false;
        var scene = initial;
        try std.testing.expectError(
            error.UnnamedToggle,
            probe.testing.settle(probe.ctx, &scene),
        );
        try std.testing.expectEqualStrings("run", probe.ctx.unnamed_toggle_source.?.fn_name);
    }

    var probe: Probe = try .init(WIDE);
    defer probe.deinit();
    var named: NamedScene = .{};
    _ = try probe.testing.settle(probe.ctx, &named);
    const wrap = try probe.data_of("wrap");
    try expect_equal(@import("ymui").command.Semantic.toggle, wrap.semantic);
    try std.testing.expectEqualStrings("Wrap", probe.ctx.event_text(wrap.label));
}

test "kit settings: PageColumn draws a vertical thumb when taller than viewport" {
    var probe: Probe = try .init(.pixels(.{ .width = 600, .height = 220 }, 1));
    defer probe.deinit();
    var screen: Screen = .{ .rows = 12 };
    try probe.settle(&screen);
    try std.testing.expect(std.mem.find(u8, probe.testing.recorded(), " tag=vbar_thumb\n") != null);
    const page_box = try probe.rect("page");
    const vbar_box = try probe.rect("page_vbar");
    const thumb_box = try probe.rect("vbar_thumb");
    const row_box = try probe.rect("row");
    try std.testing.expect(thumb_box.x >= page_box.x);
    try std.testing.expect(thumb_box.x + thumb_box.width <= page_box.x + page_box.width);
    try std.testing.expect(thumb_box.height > 0 and thumb_box.height < page_box.height);
    try std.testing.expect(row_box.x + row_box.width <= vbar_box.x);
}
