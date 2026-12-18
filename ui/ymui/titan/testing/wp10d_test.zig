//! WP10d harness tests: the code editor over a large rope, the app menu bar and the
//! notification stack, drawn through the default design system, with no allocation in steady
//! frames.

const std = @import("std");
const ymui = @import("ymui");
const ds = @import("../ds.zig");
const core = @import("../core.zig");
const harness = @import("harness.zig");
const Rope = @import("../content/rope.zig");
const code_editor = @import("../content/code_editor.zig");
const app_menu_bar = @import("../overlays/app_menu_bar.zig");
const notifications = @import("../overlays/notifications.zig");
const story = @import("story.zig");

const Ui = ds.With(ds.DefaultDesignSystem);
const testing = std.testing;

const EditorApp = struct {
    runtime: *core.Runtime,
    theme: *const Ui.Theme,
    rope: *Rope,
    gpa: std.mem.Allocator,
    state: code_editor.EditorState = .{},
    last: Ui.CodeEditor.Response = .none,

    const diagnostics = [_]code_editor.Diagnostic{
        .{ .line = 2, .severity = .error_diag, .message = "unused value" },
        .{ .line = 5000, .severity = .hint, .message = "far away" },
    };
    const highlights = [_]code_editor.Span{.{ .start = 0, .end = 4, .kind = .keyword }};

    pub fn run(app: *EditorApp, ctx: *ymui.Context) code_editor.Error!void {
        var frame = app.runtime.begin_frame(ctx, null);
        var cx = Ui.context(&frame, app.theme);
        const response = try Ui.CodeEditor.show(&cx, @src(), .{
            .label = "Source",
            .rope = app.rope,
            .state = &app.state,
            .gpa = app.gpa,
            .diagnostics = &diagnostics,
            .highlights = &highlights,
            .visible_lines = 20,
        });
        if (response != .none) app.last = response;
        _ = app.runtime.end_frame();
    }
};

fn make_lines(gpa: std.mem.Allocator, count: u32) !Rope {
    var rope: Rope = try .init(gpa);
    errdefer rope.deinit(gpa);
    var buffer: [32]u8 = undefined;
    for (0..count) |index| {
        const line = try std.mem.print(&buffer, "line {d}\n", .{index});
        try rope.insert(gpa, rope.byte_len(), line);
    }
    return rope;
}

test "titan: code editor over 10000 lines draws the window, edits, undoes and allocates nothing" {
    const gpa = testing.allocator;
    var failing: testing.FailingAllocator = .init(gpa, .{});
    var runtime: core.Runtime = try .init(failing.allocator(), .{});
    defer runtime.deinit(failing.allocator());
    const theme = try Ui.Theme.compile(&.{}, .{});
    var rope = try make_lines(gpa, 10_000);
    defer rope.deinit(gpa);
    try testing.expectEqual(10_001, rope.line_count());
    _ = rope.take_dirty();
    // The editor takes its edit memory from the failing allocator too: a steady frame that
    // allocated through either path would fail.
    var app: EditorApp = .{
        .runtime = &runtime,
        .theme = &theme,
        .rope = &rope,
        .gpa = failing.allocator(),
    };
    var h: harness.TestHarness(EditorApp) = try .init(gpa, .{});
    defer h.deinit();
    _ = try h.settle(&app);
    try testing.expectEqual(1, h.snapshot.count(.by_role(.text_field, "Source")));
    // Only the 20 drawn lines are in the tree: one diagnostic, the far one is not drawn.
    try testing.expectEqual(1, h.snapshot.count(.by_role(.status, "unused value")));
    try testing.expectEqual(0, h.snapshot.count(.by_role(.status, "far away")));
    try testing.expectEqual(20, app.state.shown_len);
    try testing.expectEqual(0, h.ctx.duplicate_ids);

    const allocations = failing.allocations;
    failing.fail_index = failing.alloc_index;
    for (0..16) |_| _ = try h.frame(&app);
    try testing.expectEqual(allocations, failing.allocations);
    failing.fail_index = std.math.maxInt(usize);

    // A press on the editor focuses it and places the caret on the pressed line.
    _ = try h.click(&app, .by_role(.text_field, "Source"));
    try testing.expectEqual(.cursor_moved, std.meta.activeTag(app.last));
    const pressed_line = try rope.line_of_byte(app.state.cursor);
    try testing.expect(pressed_line < 20);
    _ = try h.key(&app, .home, .{ .ctrl = true });
    _ = try h.key(&app, .down, .none);
    _ = try h.key(&app, .end, .none);
    _ = try h.type_text(&app, "!");
    try testing.expectEqual(.edited, std.meta.activeTag(app.last));
    var out: [32]u8 = undefined;
    const second = try rope.line_byte_range(1);
    try testing.expectEqualStrings("line 1!", try rope.slice_into(second.start, second.end, &out));
    try testing.expectEqual(Rope.LineRange{ .from = 1, .to = 1 }, rope.take_dirty().?);
    _ = try h.key(&app, .page_down, .none);
    try testing.expectEqual(21, try rope.line_of_byte(app.state.cursor));
    try testing.expect(app.state.first_line > 0);
    _ = try h.key(&app, .home, .{ .ctrl = true });
    try testing.expectEqual(0, app.state.first_line);
}
/// Ctrl with a letter, the way a driver sends a command key.
fn command_key(codepoint: u21, shift: bool) ymui.sim.InputOp {
    return .{ .key = .{
        .code = .codepoint,
        .codepoint = codepoint,
        .mods = .{ .ctrl = true, .shift = shift },
    } };
}

test "titan: code editor undoes a typed edit through the harness" {
    const gpa = testing.allocator;
    var runtime: core.Runtime = try .init(gpa, .{});
    defer runtime.deinit(gpa);
    const theme = try Ui.Theme.compile(&.{}, .{});
    var rope: Rope = try .from_text(gpa, "abc\n");
    defer rope.deinit(gpa);
    var app: EditorApp = .{ .runtime = &runtime, .theme = &theme, .rope = &rope, .gpa = gpa };
    var h: harness.TestHarness(EditorApp) = try .init(gpa, .{});
    defer h.deinit();
    _ = try h.settle(&app);
    _ = try h.click(&app, .by_role(.text_field, "Source"));
    _ = try h.key(&app, .home, .{ .ctrl = true });
    _ = try h.key(&app, .end, .none);
    _ = try h.type_text(&app, "de");
    var out: [16]u8 = undefined;
    try testing.expectEqualStrings("abcde\n", try rope.slice_into(0, rope.byte_len(), &out));
    _ = try h.key(&app, .backspace, .none);
    try testing.expectEqualStrings("abcd\n", try rope.slice_into(0, rope.byte_len(), &out));
    _ = try h.settle_with(&app, &.{command_key('z', false)});
    try testing.expectEqualStrings("abcde\n", try rope.slice_into(0, rope.byte_len(), &out));
    _ = try h.settle_with(&app, &.{command_key('z', false)});
    try testing.expectEqualStrings("abc\n", try rope.slice_into(0, rope.byte_len(), &out));
    _ = try h.settle_with(&app, &.{command_key('z', true)});
    try testing.expectEqualStrings("abcde\n", try rope.slice_into(0, rope.byte_len(), &out));
    _ = try h.settle_with(&app, &.{command_key('y', false)});
    try testing.expectEqualStrings("abcd\n", try rope.slice_into(0, rope.byte_len(), &out));
    // The wheel scrolls up to the last line and back to the top, clamped at both ends.
    _ = try h.scroll(&app, .by_role(.text_field, "Source"), 0, -3);
    try testing.expectEqual(code_editor.EditorResponse{ .scrolled = 1 }, app.last);
    try testing.expectEqual(1, app.state.first_line);
    _ = try h.scroll(&app, .by_role(.text_field, "Source"), 0, 5);
    try testing.expectEqual(0, app.state.first_line);
}

const MenuApp = struct {
    runtime: *core.Runtime,
    theme: *const Ui.Theme,
    last: Ui.AppMenuBar.Response = .none,

    const menus = [_]app_menu_bar.Menu{
        .{ .label = "File", .items = &.{
            .{ .label = "New", .command = 1, .shortcut = "Ctrl+N" },
            .{ .kind = .separator },
            .{ .label = "Save", .command = 2, .disabled = true },
            .{ .label = "Quit", .command = 3 },
        } },
        .{ .label = "Edit", .items = &.{.{ .label = "Undo", .command = 4 }} },
        .{ .label = "View", .items = &.{
            .{ .label = "Wrap", .command = 5, .kind = .check, .checked = true },
        } },
    };

    pub fn run(app: *MenuApp, ctx: *ymui.Context) app_menu_bar.Error!void {
        var frame = app.runtime.begin_frame(ctx, null);
        var cx = Ui.context(&frame, app.theme);
        const response = try Ui.AppMenuBar.show(&cx, @src(), .{ .menus = &menus });
        if (response != .none) app.last = response;
        _ = app.runtime.end_frame();
    }
};

test "titan: app menu bar opens on a press, picks with keys and allocates nothing" {
    const gpa = testing.allocator;
    var failing: testing.FailingAllocator = .init(gpa, .{});
    var runtime: core.Runtime = try .init(failing.allocator(), .{});
    defer runtime.deinit(failing.allocator());
    const theme = try Ui.Theme.compile(&.{}, .{});
    var app: MenuApp = .{ .runtime = &runtime, .theme = &theme };
    var h: harness.TestHarness(MenuApp) = try .init(gpa, .{});
    defer h.deinit();
    _ = try h.settle(&app);
    try testing.expectEqual(1, h.snapshot.count(.by_role(.menu, "Menu bar")));
    try testing.expectEqual(3, h.snapshot.count(.{ .role = .menu_item }));

    _ = try h.click(&app, .by_role(.menu_item, "File"));
    try testing.expectEqual(app_menu_bar.MenuBarResponse{ .opened = 0 }, app.last);
    try testing.expectEqual(1, h.snapshot.count(.by_role(.menu, "File")));
    try testing.expectEqual(1, h.snapshot.count(.by_role(.menu_item, "Quit")));
    try testing.expectEqual(0, h.ctx.duplicate_ids);

    const allocations = failing.allocations;
    failing.fail_index = failing.alloc_index;
    for (0..16) |_| _ = try h.frame(&app);
    try testing.expectEqual(allocations, failing.allocations);
    failing.fail_index = std.math.maxInt(usize);

    _ = try h.click(&app, .by_role(.menu_item, "Quit"));
    const quit: app_menu_bar.Activated = .{ .menu = 0, .item = 3, .command = 3 };
    try testing.expectEqual(quit, app.last.activated);
    try testing.expectEqual(0, h.snapshot.count(.by_role(.menu_item, "Quit")));

    // F10, Right, Down, Enter: the first item of Edit.
    _ = try h.key(&app, .f10, .none);
    _ = try h.key(&app, .right, .none);
    _ = try h.key(&app, .down, .none);
    try testing.expectEqual(1, h.snapshot.count(.by_role(.menu_item, "Undo")));
    _ = try h.key(&app, .enter, .none);
    try testing.expectEqual(4, app.last.activated.command);
    try testing.expectEqual(0, h.snapshot.count(.by_role(.menu_item, "Undo")));
}

const NoticeApp = struct {
    runtime: *core.Runtime,
    theme: *const Ui.Theme,
    queue: notifications.NotificationQueue = .empty,
    last: Ui.Notifications.Response = .none,

    pub fn run(app: *NoticeApp, ctx: *ymui.Context) notifications.Error!void {
        var frame = app.runtime.begin_frame(ctx, null);
        var cx = Ui.context(&frame, app.theme);
        const response = try Ui.Notifications.show(&cx, @src(), .{ .queue = &app.queue });
        if (response != .none) app.last = response;
        _ = app.runtime.end_frame();
    }
};

test "titan: notifications leave on the virtual clock, pause under the pointer and run actions" {
    const gpa = testing.allocator;
    var failing: testing.FailingAllocator = .init(gpa, .{});
    var runtime: core.Runtime = try .init(failing.allocator(), .{});
    defer runtime.deinit(failing.allocator());
    const theme = try Ui.Theme.compile(&.{}, .{});
    var app: NoticeApp = .{ .runtime = &runtime, .theme = &theme };
    var h: harness.TestHarness(NoticeApp) = try .init(gpa, .{});
    defer h.deinit();
    _ = try h.settle(&app);
    const saved_spec: notifications.NoticeSpec = .{ .title = "Saved", .duration_ms = 1000 };
    const saved = try app.queue.push(h.ctx.now_ms, saved_spec, null);
    _ = try h.settle(&app);
    try testing.expectEqual(1, h.snapshot.count(.by_role(.status, "Saved")));

    const allocations = failing.allocations;
    failing.fail_index = failing.alloc_index;
    for (0..8) |_| _ = try h.frame(&app);
    try testing.expectEqual(allocations, failing.allocations);
    failing.fail_index = std.math.maxInt(usize);

    _ = try h.advance(&app, 1000);
    try testing.expectEqual(notifications.NotificationResponse{ .expired = saved.id }, app.last);
    try testing.expectEqual(0, h.snapshot.count(.by_role(.status, "Saved")));

    // The pointer over the stack holds the timer.
    _ = try app.queue.push(h.ctx.now_ms, .{ .title = "Copied", .duration_ms = 1000 }, null);
    _ = try h.settle(&app);
    const toast = (try h.find(.by_role(.status, "Copied"), null)).center();
    _ = try h.frame_with(&app, &.{.{ .pointer_move = .{ .position = toast } }});
    _ = try h.advance(&app, 3000);
    try testing.expectEqual(1, h.snapshot.count(.by_role(.status, "Copied")));
    _ = try h.frame_with(&app, &.{.{ .pointer_move = .{ .position = .{ .x = 900, .y = 700 } } }});
    _ = try h.advance(&app, 1000);
    try testing.expectEqual(0, h.snapshot.count(.by_role(.status, "Copied")));

    // The action button runs and removes its notice; a sticky notice has no timer.
    const failed = try app.queue.push(h.ctx.now_ms, .{
        .severity = .danger,
        .title = "Build failed",
        .action = "Open log",
        .duration_ms = 0,
    }, null);
    _ = try h.settle(&app);
    try testing.expectEqual(null, app.queue.next_due_ms());
    _ = try h.click(&app, .by_role(.button, "Open log"));
    try testing.expectEqual(notifications.NotificationResponse{ .action = failed.id }, app.last);
    try testing.expectEqual(0, app.queue.len);
}
test "titan: workbench story draws the menu bar, the code editor and a notice" {
    const gpa = testing.allocator;
    var runtime: core.Runtime = try .init(gpa, .{});
    defer runtime.deinit(gpa);
    const theme = try Ui.Theme.compile(&.{}, .{});
    var rope: Rope = try .from_text(gpa, "const answer = 42;\nfn main() void {}\n");
    defer rope.deinit(gpa);
    var app: story.WorkbenchStory(Ui) = .{ .runtime = &runtime, .theme = &theme, .rope = &rope };
    var h: harness.TestHarness(story.WorkbenchStory(Ui)) = try .init(gpa, .{});
    defer h.deinit();
    _ = try app.queue.push(0, .{ .title = "Indexed", .duration_ms = 0 }, null);
    _ = try h.settle(&app);
    try testing.expectEqual(1, h.snapshot.count(.by_role(.menu_item, "File")));
    try testing.expectEqual(1, h.snapshot.count(.by_role(.text_field, "Source")));
    try testing.expectEqual(1, h.snapshot.count(.by_role(.status, "unused")));
    try testing.expectEqual(1, h.snapshot.count(.by_role(.status, "Indexed")));
    try testing.expectEqual(0, h.ctx.duplicate_ids);
}
