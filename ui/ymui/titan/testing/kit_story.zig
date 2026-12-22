//! The story of the page parts: one function for each part that the pages share, as
//! `docs/titan/page-migration.md` shows it. `run` draws them all in one column.

const std = @import("std");
const command = @import("ymui").command;
const context = @import("ymui").context;
const element = @import("ymui").element;
const components = @import("../components.zig");
const toolbar = @import("../shell/toolbar.zig");
const progress = @import("../content/progress.zig");
const TextField = @import("../controls/text_field.zig");

const Context = context.Context;
const Error = PopoverList.Error;
const PopoverList = components.PopoverList;

pub const LONG = "ui/ymui/titan/a_long_folder_name/another_long_folder_name/" ++
    "a_file_with_a_long_name_that_no_page_can_show_in_full.zig";

const KitStory = @This();

row_opened: u32 = 0,
stage: u32 = 0,
pushes: u32 = 0,
retries: u32 = 0,
web: u32 = 0,
adds: u32 = 0,
find_steps: i32 = 0,
finding: bool = true,
renaming: bool = true,
open: bool = false,
picked: ?u32 = null,
removed: ?u32 = null,
popover_state: ?PopoverList.State = null,
list_retries: u32 = 0,
query_bytes: [64]u8 = undefined,
query_len: u32 = 0,
name_bytes: [64]u8 = undefined,
name_len: u32 = 0,

pub fn run(story: *KitStory, ctx: *Context) Error!void {
    _ = try element.box_begin(ctx, @src(), .{
        .direction = .column,
        .width = .grow,
        .padding = .md,
        .gap = .md,
    });
    defer element.box_end(ctx);
    try story.git_bar(ctx);
    try story.headings(ctx);
    try story.rows(ctx);
    try chips(ctx);
    try cards(ctx);
    try story.find(ctx);
    try story.rename(ctx);
    try story.states(ctx);
    try story.choices(ctx);
}

fn git_bar(story: *KitStory, ctx: *Context) Error!void {
    const picked = try toolbar.toolbar_begin(ctx, @src(), .{
        .accessible_label = "Branch",
        .tag = "bar",
        .commands = &.{
            .{ .icon = .git_branch, .label = "main", .tag = "branch" },
            .{ .kind = .text, .label = "1 ahead, 2 behind", .tag = "sync" },
            .{ .icon = .refresh, .tooltip_text = "Fetch", .tag = "fetch" },
            .{ .label = "Push", .variant = .secondary, .tag = "push" },
        },
    });
    toolbar.toolbar_end(ctx);
    if (picked) |index| switch (index) {
        3 => story.pushes += 1,
        else => {},
    };
}

fn headings(story: *KitStory, ctx: *Context) Error!void {
    const section = components.SectionHeader.new("Providers").tag("section");
    try section.begin(ctx, @src());
    if (try components.Button.draw(ctx, @src(), "Add", .{ .tag = "add", .size = .compact }))
        story.adds += 1;
    try section.end(ctx);
    try components.SectionHeader.new("Recent").tag("group").compact(true).show(ctx, @src());
}

fn rows(story: *KitStory, ctx: *Context) Error!void {
    _ = try element.box_begin(ctx, @src(), .{
        .direction = .column,
        .width = .grow,
        .gap = .menu_row_gap,
        .semantic = .group,
        .accessible_label = "Changes",
    });
    defer element.box_end(ctx);
    for ([_][]const u8{ "root.zig", LONG }, 0..) |path, index| {
        const row = try components.ListRow.begin(ctx, @src(), .{
            .key = .{ .number = index },
            .tag = if (index == 0) "row" else "row_long",
            .lead = .{ .file = command.FileIcon.from_path(path) },
            .title = path,
            .detail = "2 min ago",
        });
        if (try components.IconButton.button(ctx, @src(), .plus, .{
            .tag = if (index == 0) "stage" else "stage_long",
            .tooltip_text = "Stage",
        })) story.stage += 1;
        if (try components.ListRow.end(ctx, row)) story.row_opened += 1;
    }
}

fn chips(ctx: *Context) Error!void {
    _ = try element.box_begin(ctx, @src(), .{ .direction = .column, .width = .grow, .gap = .sm });
    defer element.box_end(ctx);
    _ = try components.Tag.draw(ctx, @src(), LONG, .{
        .tag = "chip",
        .file_icon = command.FileIcon.from_path(LONG),
        .cut = true,
        .remove_tag = "chip_remove",
    });
    _ = try components.Tag.draw(ctx, @src(), "main", .{
        .icon = .git_branch,
        .removable = false,
    });
}

fn cards(ctx: *Context) Error!void {
    _ = try components.Card.new().tag("card").variant(.filled).padding(.lg).width(.grow)
        .begin(ctx, @src());
    defer components.Card.end(ctx);
    try components.StatTile.show(ctx, @src(), "Turns", "128", .{ .detail = "today" });
    try progress.progress_bar(ctx, @src(), 0.7, .{
        .tag = "meter",
        .tone = .warning,
        .track = .medium,
        .tick = 0.5,
    });
    try components.StatusDot.show(ctx, @src(), .success, "Running", .{ .text = true });
}

fn find(story: *KitStory, ctx: *Context) Error!void {
    if (!story.finding) return;
    var query: TextField.TextBuffer = .{ .bytes = &story.query_bytes, .len = story.query_len };
    const response = try components.FindBar.show(ctx, @src(), &query, .{
        .input_tag = "find",
        .close_tag = "find_close",
        .matches = .{ .at = 1, .total = 3 },
    });
    story.query_len = query.len;
    switch (response.action) {
        .none => {},
        .previous => story.find_steps -= 1,
        .next => story.find_steps += 1,
        .close => story.finding = false,
    }
}

fn rename(story: *KitStory, ctx: *Context) Error!void {
    if (!story.renaming) return;
    var name: TextField.TextBuffer = .{ .bytes = &story.name_bytes, .len = story.name_len };
    const response = try components.RenameField.show(ctx, @src(), &name, .{
        .label = "Name of the terminal",
        .tag = "rename",
    });
    story.name_len = name.len;
    if (response != .editing) story.renaming = false;
}

fn states(story: *KitStory, ctx: *Context) Error!void {
    try components.LoadingRow.show(ctx, @src(), "Loading runs", .{});
    switch (try components.EmptyState.failure("Cannot load the pull requests")
        .description("The network does not answer.")
        .variant(.compact)
        .action_tag("retry")
        .second_action("Open on the web", "web")
        .pick(ctx, @src())) {
        .none => {},
        .action => story.retries += 1,
        .second => story.web += 1,
    }
}

fn choices(story: *KitStory, ctx: *Context) Error!void {
    if (try components.Button.draw(ctx, @src(), "Sessions", .{ .tag = "opener" }))
        story.open = !story.open;
    const anchor = ctx.find_tag("opener") orelse return;
    const items = [_]PopoverList.Item{
        .{ .kind = .heading, .label = "Open" },
        .{ .label = "Alpha", .tag = "alpha", .detail = "2 min ago" },
        .{ .label = "Beta", .tag = "beta", .checked = true, .actions = &.{
            .{ .icon = .close, .label = "Remove", .tag = "remove" },
        } },
        .{ .kind = .rule },
        .{ .label = "Gamma", .disabled = true },
        .{ .label = LONG, .tag = "long" },
    };
    const result = try PopoverList.show(
        ctx,
        @src(),
        anchor,
        &story.open,
        if (story.popover_state == null) &items else &.{},
        .{ .tag = "choices", .state = story.popover_state orelse .{ .empty = "No sessions" } },
    );
    if (result.picked) |index| story.picked = index;
    if (result.action) |action| story.removed = action.item;
    if (result.retry) story.list_retries += 1;
}
