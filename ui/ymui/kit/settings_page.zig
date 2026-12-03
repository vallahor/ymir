//! Settings navigation and search: a rail of pages with a search field, and the page's groups
//! of rows. The caller draws the controls and owns their values.
//! `SettingsPage.new(&model, &selection, &query, &content).tag("prefs").show(ctx, @src())`.
const std = @import("std");
const Input = @import("../input.zig");
const command = @import("../command.zig");
const component = @import("../component.zig");
const context = @import("../context.zig");
const element = @import("../element.zig");
const id = @import("../id.zig");
const Rect = @import("../metrics.zig").Rect;
const InputGroup = @import("../input_group.zig");
const scroll = @import("../scroll.zig");
const scroll_area = @import("../scroll_area.zig");
const PageColumn = @import("page_column.zig");
const SectionHeader = @import("section_header.zig");
const SettingsRow = @import("settings_row.zig");
const TextBuffer = @import("../text_input.zig").TextBuffer;
const SettingsPage = @This();
const Context = context.Context;
const Error = context.Error;
const SourceLocation = std.lang.SourceLocation;
const assert = std.debug.assert;

pub const PAGES_MAX = 32;
pub const GROUPS_MAX = 64;
pub const ITEMS_MAX = 128;
pub const QUERY_BYTES_MAX = 128;
pub const TEXT_BYTES_MAX = 1024;
const RAIL_ROWS_MAX = 16;

pub const Range = struct { first: u32 = 0, end: u32 = 0 };
pub const Page = struct {
    title: []const u8,
    icon: command.Icon = .none,
    groups: Range,
};
pub const Group = struct {
    title: []const u8,
    description: []const u8 = "",
    footer: []const u8 = "",
    variant: enum { plain, surface } = .plain,
    items: Range,
};
pub const Item = struct {
    title: []const u8,
    description: []const u8 = "",
    dirty: bool = false,
    control_width: ?f32 = null,
};
pub const Model = struct {
    /// The group ranges partition `groups`; the item ranges partition `items`.
    pages: []const Page,
    groups: []const Group,
    items: []const Item,
};
pub const Selection = struct { page: u32 = 0, item: ?u32 = null };
pub const Match = struct { page: u32, item: u32 };
pub const Event = union(enum) { page: u32, select_item: Match, reset: u32 };
pub const Result = struct {
    events: [ITEMS_MAX + 1]Event = undefined,
    count: u16 = 0,

    pub fn slice(result: *const Result) []const Event {
        return result.events[0..result.count];
    }

    fn append(result: *Result, event: Event) void {
        assert(result.count < result.events.len);
        result.events[result.count] = event;
        result.count += 1;
    }
};

pub const Content = struct {
    draw: *const fn (*Content, *Context, u32, bool) Error!void,
};
const Options = struct {
    key: id.Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    height: element.Sizing = .grow,
    /// Null uses a scaled width based on the space available to the page.
    rail_width: ?f32 = null,
};

// The parts of one `show` call: the builder lives for the statement that draws it.
model: *const Model,
selection: *Selection,
query: *TextBuffer,
content: *Content,
options: Options,

const SearchState = struct { cursor: u32 = 0, hash: u64 = 0 };

pub fn new(
    model: *const Model,
    selection: *Selection,
    query: *TextBuffer,
    content: *Content,
) SettingsPage {
    return .{
        .model = model,
        .selection = selection,
        .query = query,
        .content = content,
        .options = .{},
    };
}

pub fn key(page: SettingsPage, value: id.Key) SettingsPage {
    var next = page;
    next.options.key = value;
    return next;
}

/// The prefix of the part tags; empty gives no tags.
pub fn tag(page: SettingsPage, value: []const u8) SettingsPage {
    assert(value.len <= 80);
    var next = page;
    next.options.tag = value;
    return next;
}

/// Draws the controls muted and takes no input; `Content.draw` gets the same flag.
pub fn disabled(page: SettingsPage, value: bool) SettingsPage {
    var next = page;
    next.options.disabled = value;
    return next;
}

pub fn tab_index(page: SettingsPage, value: u16) SettingsPage {
    var next = page;
    next.options.tab_index = value;
    return next;
}

pub fn height(page: SettingsPage, value: element.Sizing) SettingsPage {
    var next = page;
    next.options.height = value;
    return next;
}

/// The rail's width in the frame's unit; the default follows the space of the page.
pub fn rail_width(page: SettingsPage, value: f32) SettingsPage {
    assert(std.math.isFinite(value) and value >= 0);
    var next = page;
    next.options.rail_width = value;
    return next;
}

/// Show pages and groups, or matching items across pages while a query is active.
/// Up/Down move the search cursor; Enter or a result click shows the item in its group.
/// The caller applies returned reset events.
/// Tags: `TAG.search`, `TAG.page.N`, `TAG.match.N` (item index), `TAG.item.N`, `TAG.detail`.
pub fn show(page: SettingsPage, ctx: *Context, src: SourceLocation) Error!Result {
    const model = page.model;
    const selection = page.selection;
    const query = page.query;
    const content = page.content;
    const options = page.options;
    validate(model);
    assert(query.bytes.len <= QUERY_BYTES_MAX);
    assert(options.tag.len <= 80);
    const root = try element.box_begin(ctx, src, .{
        .key = options.key,
        .tag = options.tag,
        .direction = .row,
        .width = .grow,
        .height = options.height,
        .gap = .md,
        .semantic = .group,
    });
    defer ctx.close();
    if (selection.page >= model.pages.len) selection.* = .{};
    if (model.pages.len == 0) return .{};
    const old = ctx.box_of(root);
    const available: Rect = old orelse .{
        .width = ctx.metrics.size.width,
        .height = ctx.metrics.size.height,
    };
    const preferred = if (ctx.metrics.unit == .cell) 24 else 9 * ctx.metrics.line;
    const rail_size = options.rail_width orelse @floor(@min(preferred, available.width * 0.4));
    assert(std.math.isFinite(rail_size) and rail_size >= 0);
    if (old == null) ctx.refresh(src);
    var result: Result = .{};
    var matches: [ITEMS_MAX]Match = undefined;
    const count = try rail(ctx, model, selection, query, &matches, .{
        .width = rail_size,
        .height = available.height,
        .options = options,
    }, &result);
    const active = std.mem.trim(u8, query.text(), " \t").len != 0;
    const filtered = if (active) matches[0..count] else null;
    try detail(ctx, model, selection.*, filtered, content, options, &result);
    return result;
}

const Rail = struct { width: f32, height: f32, options: Options };

fn rail(
    ctx: *Context,
    model: *const Model,
    selection: *Selection,
    query: *TextBuffer,
    matches: *[ITEMS_MAX]Match,
    config: Rail,
    result: *Result,
) Error!u32 {
    const options = config.options;
    const rail_id = try element.box_begin(ctx, @src(), .{
        .direction = .column,
        .width = .{ .fixed = config.width },
        .height = .grow,
        .gap = .sm,
        .fill = .surface,
        .clip_x = true,
        .clip_y = true,
    });
    defer ctx.close();
    var bytes: TagBuffer = undefined;
    const input = try InputGroup.new(.none).value(query).search()
        .input(Input.new(.none).placeholder("Search settings")
            .tag(part_tag(&bytes, options.tag, "search", null)))
        .disabled(options.disabled).tab_index(options.tab_index).show(ctx, @src());
    const lookup = std.mem.trim(u8, query.text(), " \t");
    const state = try ctx.state(SearchState, rail_id, 0, .{});
    const hash = std.hash.Wyhash.hash(0, lookup);
    if (state.hash != hash or input.input.changed) {
        state.* = .{ .hash = hash };
        selection.item = null;
    }
    const searching = lookup.len != 0;
    const match_count = if (searching) find(model, lookup, matches) else 0;
    const count: u32 = if (searching) match_count else @intCast(model.pages.len);
    if (count == 0) {
        _ = try element.label(ctx, @src(), "No settings match", .{ .color = .muted });
        return 0;
    }
    state.cursor = @min(state.cursor, count - 1);
    if (searching and input.input.focused and !options.disabled) {
        move_cursor(ctx, &state.cursor, count);
    }
    const row_height = ctx.metrics.control_height(.medium);
    const reserve = row_height + ctx.metrics.gap(.sm);
    const room = @max(1, @floor((config.height - reserve) / row_height));
    const rows: u16 = @intFromFloat(@min(room, RAIL_ROWS_MAX));
    const reveal = if (searching) state.cursor else selection.page;
    const window: struct { first: u32, end: u32 } = if (options.disabled) blk: {
        _ = try element.box_begin(ctx, @src(), .{ .direction = .column, .width = .grow });
        const first = scroll.clamp_offset(0, count, rows, reveal);
        break :blk .{ .first = first, .end = @min(count, first + rows) };
    } else blk: {
        const visible = try scroll.scroll_list_begin(ctx, @src(), count, .{
            .rows = @intCast(@min(rows, count)),
            .row_height = row_height,
            .reveal = reveal,
        });
        break :blk .{ .first = visible.first, .end = visible.end };
    };
    defer ctx.close();
    var picked: ?u32 = if (searching and input.input.submitted) state.cursor else null;
    const item_height = if (ctx.metrics.unit == .pixel) row_height * 20 / ctx.metrics.line else 1;
    for (window.first..window.end) |index| {
        const number: u32 = @intCast(index);
        const page = model.pages[if (searching) matches[index].page else index];
        const item = if (searching) matches[index].item else null;
        const title = if (item) |i| model.items[i].title else page.title;
        const suffix = if (searching) "match" else "page";
        if (try component.list_item(ctx, @src(), title, .{
            .key = .{ .number = number },
            .tag = part_tag(&bytes, options.tag, suffix, item orelse number),
            .selected = reveal == index,
            .icon = page.icon,
            .height = item_height,
            .disabled = options.disabled,
            .tab_index = options.tab_index,
        })) picked = number;
    }
    if (picked) |index| {
        if (searching) {
            state.cursor = index;
            const match = matches[index];
            selection.* = .{ .page = match.page, .item = match.item };
            result.append(.{ .select_item = match });
        } else if (selection.page != index) {
            selection.* = .{ .page = index };
            result.append(.{ .page = index });
        }
        ctx.refresh(@src());
    }
    return match_count;
}

fn move_cursor(ctx: *Context, cursor: *u32, count: u32) void {
    assert(count != 0);
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    for (events) |*event| {
        if (event.handled or event.data != .key) continue;
        const pressed = event.data.key;
        if (!pressed.mods.is_none()) continue;
        cursor.* = switch (pressed.code) {
            .up => cursor.* -| 1,
            .down => @min(cursor.* + 1, count - 1),
            else => continue,
        };
        ctx.handle(event, @src());
    }
}

fn find(model: *const Model, lookup: []const u8, matches: *[ITEMS_MAX]Match) u32 {
    var count: u32 = 0;
    for (model.pages, 0..) |page, page_index| {
        for (model.groups[page.groups.first..page.groups.end]) |group| {
            for (group.items.first..group.items.end) |index| {
                const item = model.items[index];
                if (std.ascii.findIgnoreCase(item.title, lookup) == null and
                    std.ascii.findIgnoreCase(item.description, lookup) == null and
                    std.ascii.findIgnoreCase(group.title, lookup) == null and
                    std.ascii.findIgnoreCase(page.title, lookup) == null) continue;
                assert(count < ITEMS_MAX);
                matches[count] = .{ .page = @intCast(page_index), .item = @intCast(index) };
                count += 1;
            }
        }
    }
    return count;
}

fn detail(
    ctx: *Context,
    model: *const Model,
    selection: Selection,
    matches: ?[]const Match,
    content: *Content,
    options: Options,
    result: *Result,
) Error!void {
    var bytes: TagBuffer = undefined;
    const detail_id = try element.box_begin(ctx, @src(), .{
        .tag = part_tag(&bytes, options.tag, "detail", null),
        .width = .grow,
        .height = .grow,
        .direction = .column,
        .clip_x = true,
        .clip_y = true,
    });
    defer ctx.close();
    const page = model.pages[selection.page];
    const size: Rect = ctx.box_of(detail_id) orelse .{};
    const old_height = try ctx.state(f32, detail_id, 0, 0);
    // Keep space for a vertical track, so its appearance cannot reflow the descriptions.
    const track = if (ctx.metrics.unit == .cell) 1 else @round(6 * ctx.metrics.line / 20);
    _ = try scroll_area.scroll_area_begin(ctx, @src(), .{
        .key = .{ .number = @as(u64, selection.page) << 32 | (selection.item orelse 0xffff_ffff) },
        .disabled = options.disabled,
        .tab_index = options.tab_index,
        .content_size = .{
            .width = @max(0, size.width - track),
            .height = old_height.*,
        },
    });
    defer scroll_area.scroll_area_end(ctx);
    const measured = try element.box_begin(ctx, @src(), .{ .direction = .column, .width = .grow });
    defer ctx.close();
    const measured_height = if (ctx.box_of(measured)) |box| box.height else 0;
    if (old_height.* != measured_height or ctx.box_of(measured) == null) {
        old_height.* = measured_height;
        ctx.refresh(@src());
    }
    _ = try PageColumn.new().scrolls(false).begin(ctx, @src());
    defer PageColumn.end(ctx);
    _ = try element.label(ctx, @src(), page.title, .{ .role = .h2 });
    var visible: std.StaticBitSet(ITEMS_MAX) = .full;
    if (matches) |list| {
        assert(list.len <= ITEMS_MAX);
        visible = .empty;
        for (list) |match| {
            if (match.page != selection.page) continue;
            if (selection.item) |item| {
                if (item != match.item) continue;
            }
            visible.set(match.item);
        }
        if (visible.count() == 0) {
            _ = try element.label(ctx, @src(), "Choose a matching setting", .{ .color = .muted });
        }
    }
    for (page.groups.first..page.groups.end) |index| {
        const group = &model.groups[index];
        if (matches != null and !group_visible(group.items, visible)) continue;
        try draw_group(ctx, group, @intCast(index), model, visible, content, options, result);
    }
}

fn group_visible(range: Range, visible: std.StaticBitSet(ITEMS_MAX)) bool {
    assert(range.end <= ITEMS_MAX);
    for (range.first..range.end) |index| {
        if (visible.isSet(index)) return true;
    }
    return false;
}

fn draw_group(
    ctx: *Context,
    group: *const Group,
    number: u32,
    model: *const Model,
    visible: std.StaticBitSet(ITEMS_MAX),
    content: *Content,
    options: Options,
    result: *Result,
) Error!void {
    _ = try element.box_begin(ctx, @src(), .{
        .key = .{ .number = number },
        .direction = .column,
        .width = .grow,
        .fill = if (group.variant == .surface) .surface else .none,
        .padding_x = if (group.variant == .surface) .md else .none,
        .gap = .sm,
    });
    defer ctx.close();
    try SectionHeader.new(group.title).show(ctx, @src());
    if (group.description.len > 0) {
        _ = try element.label(ctx, @src(), group.description, .{ .color = .muted, .role = .small });
    }
    for (group.items.first..group.items.end) |index| {
        if (!visible.isSet(index)) continue;
        var bytes: TagBuffer = undefined;
        const item = &model.items[index];
        const row = try SettingsRow.new(item.title)
            .key(.{ .number = index })
            .tag(part_tag(&bytes, options.tag, "item", @intCast(index)))
            .description(item.description)
            .dirty(item.dirty and !options.disabled)
            .control_width(item.control_width)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        if (row.reset) result.append(.{ .reset = @intCast(index) });
        try content.draw(content, ctx, @intCast(index), options.disabled);
    }
    if (group.footer.len > 0) {
        _ = try element.label(ctx, @src(), group.footer, .{ .color = .muted, .role = .small });
    }
}

fn validate(model: *const Model) void {
    assert(model.pages.len <= PAGES_MAX);
    assert(model.groups.len <= GROUPS_MAX);
    assert(model.items.len <= ITEMS_MAX);
    var end: u32 = 0;
    for (model.pages) |page| {
        assert(page.title.len <= TEXT_BYTES_MAX);
        assert(page.groups.first == end);
        assert(page.groups.end >= end);
        assert(page.groups.end <= model.groups.len);
        end = page.groups.end;
    }
    assert(end == model.groups.len);
    end = 0;
    for (model.groups) |group| {
        assert(group.title.len <= TEXT_BYTES_MAX);
        assert(group.description.len <= TEXT_BYTES_MAX);
        assert(group.footer.len <= TEXT_BYTES_MAX);
        assert(group.items.first == end);
        assert(group.items.end >= end);
        assert(group.items.end <= model.items.len);
        end = group.items.end;
    }
    assert(end == model.items.len);
    for (model.items) |item| {
        assert(item.title.len <= TEXT_BYTES_MAX);
        assert(item.description.len <= TEXT_BYTES_MAX);
    }
}

const TagBuffer = [104]u8;

fn part_tag(bytes: *TagBuffer, prefix: []const u8, part: []const u8, index: ?u32) []const u8 {
    if (prefix.len == 0) return "";
    assert(prefix.len <= 80);
    assert(part.len <= 12);
    return if (index) |value|
        std.mem.print(bytes, "{s}.{s}.{d}", .{ prefix, part, value }) catch unreachable
    else
        std.mem.print(bytes, "{s}.{s}", .{ prefix, part }) catch unreachable;
}
