//! Stories: the comptime matrix of variant x size x state of a control, a story frame that
//! draws one control per variant and size, and the token dump of a theme.

const std = @import("std");
const ymui = @import("ymui");
const tokens = @import("../tokens/tokens.zig");
const loader = @import("../tokens/loader.zig");
const recipe = @import("../recipe.zig");
const ds = @import("../ds.zig");
const core = @import("../core.zig");
const parts = @import("../parts.zig");
const harness = @import("harness.zig");
const data_grid = @import("../containers/data_grid.zig");
const dock = @import("../shell/dock.zig");
const Rope = @import("../content/rope.zig");
const code_editor = @import("../content/code_editor.zig");
const app_menu_bar = @import("../overlays/app_menu_bar.zig");
const notifications = @import("../overlays/notifications.zig");

pub fn StoryCase(comptime Variant: type) type {
    return struct {
        variant: Variant,
        size: tokens.ControlSize,
        state: recipe.InteractionState,
    };
}

/// The states each story shows: rest, then one interaction axis each.
pub const story_states = [_]recipe.InteractionState{
    .{},
    .{ .hovered = true },
    .{ .active = true },
    .{ .focus_visible = true },
    .{ .selected = true },
    .{ .disabled = true },
    .{ .loading = true },
};

fn case_count(comptime Variant: type, comptime states: []const recipe.InteractionState) usize {
    return std.enums.values(Variant).len * std.enums.values(tokens.ControlSize).len * states.len;
}

/// Every variant x size x state case, made at compile time.
pub fn matrix(
    comptime Variant: type,
    comptime states: []const recipe.InteractionState,
) [case_count(Variant, states)]StoryCase(Variant) {
    comptime {
        var out: [case_count(Variant, states)]StoryCase(Variant) = undefined;
        var n: usize = 0;
        for (std.enums.values(Variant)) |variant| {
            for (std.enums.values(tokens.ControlSize)) |size| {
                for (states) |state| {
                    out[n] = .{ .variant = variant, .size = size, .state = state };
                    n += 1;
                }
            }
        }
        return out;
    }
}

/// A frame with one button per variant and size of the design system of `Ds`.
pub fn ButtonStory(comptime Ds: type) type {
    return struct {
        runtime: *core.Runtime,
        theme: *const Ds.Theme,
        metrics: recipe.RecipeMetrics = .{},

        const Story = @This();

        pub fn run(story: *Story, ctx: *ymui.Context) parts.Error!void {
            var frame = story.runtime.begin_frame(ctx, null);
            var cx = Ds.context(&frame, story.theme);
            var n: u64 = 0;
            for (std.enums.values(Ds.DesignSpec.ButtonVariant)) |variant| {
                for (std.enums.values(tokens.ControlSize)) |size| {
                    _ = try Ds.Button.show(&cx, @src(), .{
                        .label = @tagName(variant),
                        .key = .{ .number = n },
                        .variant = variant,
                        .size = size,
                    });
                    n += 1;
                }
            }
            story.metrics = story.runtime.end_frame();
        }
    };
}
/// A frame with the one button of `case`: `selected`, `disabled` and `loading` come from the
/// options; a test drives `hovered`, `active` and `focus_visible` with input.
pub fn ButtonCaseStory(comptime Ds: type) type {
    return struct {
        runtime: *core.Runtime,
        theme: *const Ds.Theme,
        case: StoryCase(Ds.DesignSpec.ButtonVariant),
        metrics: recipe.RecipeMetrics = .{},

        const Story = @This();

        pub fn run(story: *Story, ctx: *ymui.Context) parts.Error!void {
            var frame = story.runtime.begin_frame(ctx, null);
            var cx = Ds.context(&frame, story.theme);
            const case = story.case;
            _ = try Ds.Button.show(&cx, @src(), .{
                .label = @tagName(case.variant),
                .variant = case.variant,
                .size = case.size,
                .selected = case.state.selected,
                .disabled = case.state.disabled,
                .loading = case.state.loading,
            });
            story.metrics = story.runtime.end_frame();
        }
    };
}

const Ui = ds.With(ds.DefaultDesignSystem);
/// A frame with one hover card, one combobox and one data grid of the design system of `Ds`.
pub fn OverlayStory(comptime Ds: type) type {
    return struct {
        runtime: *core.Runtime,
        theme: *const Ds.Theme,
        metrics: recipe.RecipeMetrics = .{},

        const Story = @This();
        const fruits = [_][]const u8{ "Apple", "Banana", "Cherry" };
        const columns = [_]data_grid.Column{ .{ .title = "Name" }, .{ .title = "Size" } };

        fn cell_text(context: *const anyopaque, row: u32, column: u32) []const u8 {
            _ = context;
            _ = row;
            return columns[column].title;
        }

        pub fn run(story: *Story, ctx: *ymui.Context) data_grid.Error!void {
            var frame = story.runtime.begin_frame(ctx, null);
            var cx = Ds.context(&frame, story.theme);
            _ = try Ds.HoverCard.show(&cx, @src(), .{ .label = "Author", .content = "Card" });
            _ = try Ds.Combobox.show(&cx, @src(), .{ .label = "Fruit", .options = &fruits });
            _ = try Ds.DataGrid.show(&cx, @src(), .{
                .label = "Files",
                .columns = &columns,
                .row_count = 1000,
                .cells = .{ .context = story, .text = cell_text },
            });
            story.metrics = story.runtime.end_frame();
        }
    };
}
/// A frame with one dock of the design system of `Ds`: two areas side by side.
pub fn ShellStory(comptime Ds: type) type {
    return struct {
        runtime: *core.Runtime,
        theme: *const Ds.Theme,
        state: dock.DockState,
        metrics: recipe.RecipeMetrics = .{},

        const Story = @This();
        const titles = [_][]const u8{ "Files", "Editor", "Terminal" };

        fn title(context: *const anyopaque, panel: dock.PanelId) []const u8 {
            _ = context;
            return titles[panel.value()];
        }

        pub fn init(runtime: *core.Runtime, theme: *const Ds.Theme) dock.EditError!Story {
            var state: dock.DockState = .init();
            for (0..titles.len) |index| try state.add_panel(state.root, .of(@intCast(index)));
            _ = try state.split_with(.of(2), state.root, .right);
            return .{ .runtime = runtime, .theme = theme, .state = state };
        }

        pub fn run(story: *Story, ctx: *ymui.Context) dock.Error!void {
            var frame = story.runtime.begin_frame(ctx, null);
            var cx = Ds.context(&frame, story.theme);
            _ = try Ds.Dock.show(&cx, @src(), .{
                .label = "Workspace",
                .state = &story.state,
                .panels = .{ .context = story, .title = title },
            });
            story.metrics = story.runtime.end_frame();
        }
    };
}
/// A frame with one code editor over `rope`, one app menu bar and one notification stack of
/// the design system of `Ds`.
pub fn WorkbenchStory(comptime Ds: type) type {
    return struct {
        runtime: *core.Runtime,
        theme: *const Ds.Theme,
        rope: *Rope,
        editor: code_editor.EditorState = .{},
        queue: notifications.NotificationQueue = .empty,
        metrics: recipe.RecipeMetrics = .{},

        const Story = @This();
        const menus = [_]app_menu_bar.Menu{
            .{ .label = "File", .items = &.{
                .{ .label = "Save", .command = 1, .shortcut = "Ctrl+S" },
                .{ .kind = .separator },
                .{ .label = "Quit", .command = 2 },
            } },
            .{ .label = "View", .items = &.{
                .{ .label = "Wrap", .command = 3, .kind = .check, .checked = true },
            } },
        };
        const diagnostics = [_]code_editor.Diagnostic{
            .{ .line = 0, .severity = .warning, .message = "unused" },
        };

        pub fn run(story: *Story, ctx: *ymui.Context) code_editor.Error!void {
            var frame = story.runtime.begin_frame(ctx, null);
            var cx = Ds.context(&frame, story.theme);
            _ = try Ds.AppMenuBar.show(&cx, @src(), .{ .menus = &menus });
            _ = try Ds.CodeEditor.show(&cx, @src(), .{
                .label = "Source",
                .rope = story.rope,
                .state = &story.editor,
                .diagnostics = &diagnostics,
            });
            _ = try Ds.Notifications.show(&cx, @src(), .{ .queue = &story.queue });
            story.metrics = story.runtime.end_frame();
        }
    };
}

test "titan: story matrix covers every button variant, size and state" {
    const cases = comptime matrix(Ui.DesignSpec.ButtonVariant, &story_states);
    try std.testing.expectEqual(5 * 4 * 7, cases.len);
    const theme = try Ui.Theme.compile(&.{}, .{});
    var differs: u32 = 0;
    for (cases) |case| {
        const rest = theme.button.resolve(
            &theme.recipes.button,
            &theme.core,
            &theme.extra_colors,
            case.variant,
            case.size,
            .{},
            .root,
            null,
        );
        const style = theme.button.resolve(
            &theme.recipes.button,
            &theme.core,
            &theme.extra_colors,
            case.variant,
            case.size,
            case.state,
            .root,
            null,
        );
        if (case.state.disabled) try std.testing.expectEqual(0.5, style.opacity);
        try std.testing.expectEqual(
            theme.core.component.control_height.get(case.size),
            style.height.px,
        );
        const same = std.meta.eql(rest, style);
        // The root keeps its rest look only where the recipe gives the state no root change:
        // a link has no fill, a danger press keeps the danger fill, and a primary border is
        // already the selected accent border.
        const same_by_design = case.state.bits() != 0 and switch (case.variant) {
            .link => case.state.hovered or case.state.active,
            .danger => case.state.active,
            .primary => case.state.selected,
            .secondary, .subtle => false,
        };
        try std.testing.expectEqual(same_by_design or case.state.bits() == 0, same);
        if (!same) differs += 1;
    }
    try std.testing.expectEqual(5 * 4 * 6 - 4 * 4, differs);
}

test "titan: story frame draws every button with provenance" {
    var runtime: core.Runtime = try .init(std.testing.allocator, .{});
    defer runtime.deinit(std.testing.allocator);
    const theme = try Ui.Theme.compile(&.{}, .{});
    var story: ButtonStory(Ui) = .{ .runtime = &runtime, .theme = &theme };
    var h: harness.TestHarness(ButtonStory(Ui)) = try .init(std.testing.allocator, .{});
    defer h.deinit();
    _ = try h.settle(&story);
    try std.testing.expectEqual(4, h.snapshot.count(.by_role(.button, "primary")));
    try std.testing.expectEqual(4, h.snapshot.count(.by_role(.button, "link")));
    // One root and one label record per button.
    try std.testing.expectEqual(5 * 4 * 2, runtime.inspector.len);
    const first = runtime.inspector.items()[0];
    try std.testing.expectEqualStrings("button", first.component);
    try std.testing.expectEqualStrings("primary", first.variant);
    try std.testing.expectEqualStrings("accent_bg", first.fill_token);
    try std.testing.expect(story.metrics.lookups >= 5 * 4 * 4);
}

test "titan: story token dump lists the semantic colors" {
    const theme = try tokens.CompiledTheme.compile(&.{}, .{ .mode = .light });
    var buffer: [16384]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try loader.dump_tokens(&writer, &theme);
    const dump = writer.buffered();
    inline for (@typeInfo(tokens.ColorRole).@"enum".field_names) |name| {
        try std.testing.expect(std.mem.find(u8, dump, "color." ++ name ++ " ") != null);
    }
}

test "titan: story runtime theme file changes the drawn accent" {
    const gpa = std.testing.allocator;
    var runtime: core.Runtime = try .init(gpa, .{});
    defer runtime.deinit(gpa);
    var registry: Ui.ThemeRegistry = try .init(gpa);
    defer registry.deinit(gpa);
    var source: Ui.ThemeSource = .{};
    var metrics: recipe.RecipeMetrics = .{};
    registry.begin_frame();
    const before = try registry.acquire(
        &source,
        .{ .source_id = 1, .source_version = 0, .env = .{} },
        &metrics,
    );
    var story: ButtonStory(Ui) = .{ .runtime = &runtime, .theme = registry.get(before) };
    var h: harness.TestHarness(ButtonStory(Ui)) = try .init(gpa, .{});
    defer h.deinit();
    _ = try h.settle(&story);
    const default_fill = runtime.inspector.items()[0].fill;
    try std.testing.expect(!tokens.rgba_eql(tokens.rgb(0xff8800), default_fill));

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var diag: loader.Diagnostics = .{};
    const json =
        \\{"colors": {"dark": {"accent_bg": "#ff8800"}}}
    ;
    try loader.load_core(arena_state.allocator(), .json, json, &source.core, &diag);
    registry.begin_frame();
    const after = try registry.acquire(
        &source,
        .{ .source_id = 1, .source_version = 1, .env = .{} },
        &metrics,
    );
    story.theme = registry.get(after);
    _ = try h.frame(&story);
    const record = runtime.inspector.items()[0];
    try std.testing.expectEqualStrings("accent_bg", record.fill_token);
    try std.testing.expect(tokens.rgba_eql(tokens.rgb(0xff8800), record.fill));
    try std.testing.expectEqual(2, metrics.theme_compiles);
}
test "titan: overlay story draws the hover card, combobox and data grid with roles" {
    var runtime: core.Runtime = try .init(std.testing.allocator, .{});
    defer runtime.deinit(std.testing.allocator);
    const theme = try Ui.Theme.compile(&.{}, .{});
    var story: OverlayStory(Ui) = .{ .runtime = &runtime, .theme = &theme };
    var h: harness.TestHarness(OverlayStory(Ui)) = try .init(std.testing.allocator, .{});
    defer h.deinit();
    _ = try h.settle(&story);
    try std.testing.expectEqual(1, h.snapshot.count(.by_role(.link, "Author")));
    try std.testing.expectEqual(1, h.snapshot.count(.by_role(.text_field, "Fruit")));
    try std.testing.expectEqual(1, h.snapshot.count(.by_role(.table, "Files")));
    try std.testing.expectEqual(2, h.snapshot.count(.{ .role = .heading }));
    try std.testing.expect(story.metrics.lookups > 0);
}
test "titan: shell story draws the dock with tabs, zoom buttons and areas" {
    var runtime: core.Runtime = try .init(std.testing.allocator, .{});
    defer runtime.deinit(std.testing.allocator);
    const theme = try Ui.Theme.compile(&.{}, .{});
    var story: ShellStory(Ui) = try .init(&runtime, &theme);
    var h: harness.TestHarness(ShellStory(Ui)) = try .init(std.testing.allocator, .{});
    defer h.deinit();
    _ = try h.settle(&story);
    try std.testing.expectEqual(1, h.snapshot.count(.by_role(.group, "Workspace")));
    try std.testing.expectEqual(3, h.snapshot.count(.{ .role = .tab }));
    try std.testing.expectEqual(2, h.snapshot.count(.by_role(.button, "Zoom")));
    try std.testing.expectEqual(1, h.snapshot.count(.by_role(.group, "Terminal")));
    try std.testing.expect(story.metrics.lookups > 0);
}
