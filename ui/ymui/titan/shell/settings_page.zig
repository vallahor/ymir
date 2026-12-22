//! Settings navigation and search: a rail of pages with a search field, and the page's groups
//! of rows. The caller draws the controls and owns their values.
//! `SettingsPage.new(&model, &selection, &query, &content).tag("prefs").show(ctx, @src())`.
//! A window with its own catalog draws the same parts: `rail_begin`, `search_begin`,
//! `list_begin`, `rail_heading`, `rail_row`, `hit_row` and `body_begin`.
const std = @import("std");
const TextField = @import("../controls/text_field.zig");
const command = @import("ymui").command;
const context = @import("ymui").context;
const element = @import("ymui").element;
const elements = @import("ymui").elements;
const id = @import("ymui").id;
const Rect = @import("ymui").metrics.Rect;
const scroll = @import("ymui").scroll;
const ScrollArea = @import("../layout/ScrollArea.zig");
const Card = @import("../containers/card.zig");
const PageColumn = @import("../controls/page_column.zig");
const SectionHeader = @import("../controls/section_header.zig");
const SettingsRow = @import("settings_row.zig");
const TextBuffer = TextField.TextBuffer;
const SettingsPage = @This();
const Space = @import("ymui").metrics.Space;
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

/// The rail in logical pixels at the pixel frame: a page row of 30, a rail of 208, or 52 with
/// icons only, and a search field of 32 with a column of 14 for its icon.
pub const RAIL_ROW_HEIGHT: f32 = 30;
pub const RAIL_WIDTH: f32 = 208;
pub const RAIL_WIDTH_NARROW: f32 = 52;
const SEARCH_HEIGHT: f32 = 32;
const SEARCH_ICON_WIDTH: f32 = 14;
/// The widest page body: two row widths, then it stops aligned left.
pub const BODY_WIDTH_MAX: f32 = 2 * SettingsRow.PAGE_WIDTH_MAX;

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
    const rail_tree = try rail_begin(ctx, @src(), .{ .width = config.width, .gap = .sm });
    defer rail_end(ctx, rail_tree);
    const rail_id = rail_tree.id;
    var bytes: TagBuffer = undefined;
    const row_height = ctx.metrics.control_height(.medium);
    const box = try search_begin(ctx, .{});
    const typed = try search_input(ctx, TextField.new(.none).value(query)
        .tag(part_tag(&bytes, options.tag, "search", null))
        .disabled(options.disabled).tab_index(options.tab_index)).show(ctx, @src());
    try search_end(ctx, box, .{});
    const lookup = std.mem.trim(u8, query.text(), " \t");
    const state = try ctx.state(SearchState, rail_id, 0, .{});
    const hash = std.hash.Wyhash.hash(0, lookup);
    if (state.hash != hash or typed.changed) {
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
    if (searching and typed.focused and !options.disabled) {
        move_cursor(ctx, &state.cursor, count);
    }
    // A hit shows its title over its page's title.
    const item_height = if (searching) row_height + ctx.metrics.line else row_height;
    const pitch = item_height + ctx.metrics.gap(.menu_row_gap);
    const reserve = row_height + ctx.metrics.gap(.sm);
    const room = @max(1, @floor((config.height - reserve) / pitch));
    const rows: u16 = @intFromFloat(@min(room, RAIL_ROWS_MAX));
    const reveal = if (searching) state.cursor else selection.page;
    const window: struct { first: u32, end: u32 } = if (options.disabled) blk: {
        _ = try element.box_begin(ctx, @src(), .{ .direction = .column, .width = .grow });
        const first = scroll.clamp_offset(0, count, rows, reveal);
        break :blk .{ .first = first, .end = @min(count, first + rows) };
    } else blk: {
        const visible = try list_begin(ctx, @src(), count, .{
            .rows = @intCast(@min(rows, count)),
            .row_height = item_height,
            .reveal = reveal,
        });
        break :blk .{ .first = visible.first, .end = visible.end };
    };
    defer if (options.disabled) ctx.close() else list_end(ctx);
    var picked: ?u32 = if (searching and typed.submitted) state.cursor else null;
    for (window.first..window.end) |index| {
        const number: u32 = @intCast(index);
        if (searching) {
            const match = matches[index];
            const hit = try hit_row(ctx, .{
                .key = number,
                .title = model.items[match.item].title,
                .detail = model.pages[match.page].title,
                .tag = part_tag(&bytes, options.tag, "match", match.item),
                .selected = reveal == index,
                .height = item_height,
                .disabled = options.disabled,
                .tab_index = options.tab_index,
            });
            if (hit.fired) picked = number;
        } else {
            const page = model.pages[index];
            if (try rail_row(ctx, .{
                .key = .{ .number = number },
                .tag = part_tag(&bytes, options.tag, "page", number),
                .title = page.title,
                .icon = page.icon,
                .selected = reveal == index,
                .height = item_height,
                .disabled = options.disabled,
                .tab_index = options.tab_index,
            })) picked = number;
        }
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

pub const RailOptions = struct {
    tag: []const u8 = "",
    /// The rail's width in the frame's unit.
    width: f32,
    gap: Space = .none,
};

/// Opens the rail: a column on the surface fill that clips its rows, inset by `md` at the pixel
/// frame. Close with `rail_end`.
pub fn rail_begin(
    ctx: *Context,
    comptime src: SourceLocation,
    options: RailOptions,
) Error!elements.Tree {
    assert(std.math.isFinite(options.width) and options.width >= 0);
    const pixel = ctx.metrics.unit == .pixel;
    var tree = elements.open(ctx);
    return tree.begin_free(ctx, elements.div().at(src).flex_col().tag(options.tag)
        .w(.{ .fixed = options.width }).h(.grow).gap(options.gap).bg(.surface).overflow_hidden()
        .px(if (pixel) .md else .none).pt(if (pixel) .md else .none)
        .pb(if (pixel) .md else .none));
}

pub fn rail_end(ctx: *Context, tree: elements.Tree) void {
    tree.end(ctx);
}

pub const ListOptions = struct {
    tag: []const u8 = "",
    rows: u16,
    row_height: f32,
    reveal: ?u32 = null,
};

/// Opens the scrolled rows of the rail or of the hits, `Space.menu_row_gap` apart; draw the
/// rows of the returned window, then call `list_end`.
pub fn list_begin(
    ctx: *Context,
    src: SourceLocation,
    count: u32,
    options: ListOptions,
) Error!scroll.Window {
    return scroll.scroll_list_begin(ctx, src, count, .{
        .tag = options.tag,
        .rows = options.rows,
        .row_height = options.row_height,
        .gap = .menu_row_gap,
        .reveal = options.reveal,
    });
}

pub fn list_end(ctx: *Context) void {
    scroll.scroll_list_end(ctx);
}

pub const HeadingOptions = struct {
    /// Tells the headings apart among the rows of the list.
    key: u64,
    tag: []const u8 = "",
    /// Null keeps the space of the heading with no text.
    text: ?[]const u8,
    height: f32,
};

/// A group heading of the rail at the bottom of a row as high as a page row; its text starts
/// where a page's icon starts.
pub fn rail_heading(ctx: *Context, options: HeadingOptions) Error!void {
    assert(std.math.isFinite(options.height) and options.height >= 0);
    var tree = elements.open(ctx);
    defer tree.close();
    const row = elements.div().key(options.key).tag(options.tag).w(.grow)
        .h(.{ .fixed = options.height }).items_end()
        .px(if (ctx.metrics.unit == .pixel) .md else .sm);
    if (options.text) |heading| _ = row.child(elements.text(heading)
        .text_role(.small).text_color(.muted).whitespace_nowrap());
    try tree.lower(ctx, row);
}

pub const RowOptions = struct {
    /// The row's id among the rows of the list.
    key: id.Key,
    tag: []const u8 = "",
    title: []const u8,
    icon: command.Icon,
    selected: bool = false,
    /// Only the icon shows.
    narrow: bool = false,
    height: f32,
    disabled: bool = false,
    tab_index: u16 = 1,
};

/// A page of the rail: its icon, and its title unless narrow. The chosen page keeps its fill
/// under the pointer; the keyboard focus shows as the hover fill. True when clicked.
pub fn rail_row(ctx: *Context, options: RowOptions) Error!bool {
    assert(std.math.isFinite(options.height) and options.height >= 0);
    var row: RailRow = .{ .options = options };
    try elements.mount(ctx, RailRow, &row, RailRow.render);
    return row.clicked;
}

const RailRow = struct {
    options: RowOptions,
    clicked: bool = false,

    fn render(row: *RailRow, window: *elements.Window, cx: *elements.Cx(RailRow)) elements.Element {
        const options = row.options;
        const hover: elements.Refine = .{ .bg = .hover };
        const pixel = window.context().metrics.unit == .pixel;
        const named = switch (options.key) {
            .none => elements.div(),
            .number => |number| elements.div().key(number),
            .text => |name| elements.div().id(name),
        };
        const box = named.tag(options.tag).semantic(.button).focusable()
            .tab_index(options.tab_index).disabled(options.disabled).w_full()
            .h(.{ .fixed = options.height }).items_center().gap(.md).px(.md).overflow_x_hidden()
            .bg(if (options.selected) .selection else .none)
            .hover(if (options.selected) .{} else hover)
            .focus(hover).rounded(if (pixel) .round else .none).on_click(cx.listener(click))
            .child(elements.text(options.icon.glyph()).icon(options.icon).whitespace_nowrap()
            .text_color(if (options.selected) .strong else .muted));
        if (options.narrow) {
            return box.accessible_label(options.title).tooltip(options.title);
        }
        return box.child(elements.text(options.title).whitespace_nowrap());
    }

    fn click(row: *RailRow, _: *elements.Cx(RailRow)) void {
        row.clicked = true;
    }
};

pub const HitOptions = struct {
    /// Tells the hits apart among the rows of the list.
    key: u64,
    tag: []const u8 = "",
    title: []const u8,
    /// The second line: where the setting is.
    detail: []const u8,
    selected: bool = false,
    height: f32,
    disabled: bool = false,
    tab_index: u16 = 1,
};

pub const Hit = struct { fired: bool, hovered: bool };

/// A search hit: the setting's title over the title of its page, in muted small text.
pub fn hit_row(ctx: *Context, options: HitOptions) Error!Hit {
    assert(std.math.isFinite(options.height) and options.height >= 0);
    const row_id = try ctx.make_id(@src(), .{ .number = options.key });
    const hit = try element.interact(ctx, @src(), row_id, .{
        .tab_index = options.tab_index,
        .disabled = options.disabled,
    });
    try element.box_open(ctx, row_id, .{
        .direction = .column,
        .width = .grow,
        .height = .{ .fixed = options.height },
        .tag = options.tag,
        .semantic = .list_item,
        .clip_x = true,
        .padding_x = .md,
        .align_y = .center,
        .fill = hit_fill(hit, options.selected),
        .radius = if (ctx.metrics.unit == .pixel) .round else .none,
    });
    _ = try element.label(ctx, @src(), options.title, .{ .wrap = .none });
    _ = try element.label(ctx, @src(), options.detail, .{
        .role = .small,
        .color = .muted,
        .wrap = .none,
    });
    element.box_end(ctx);
    return .{ .fired = hit.fired(), .hovered = hit.hovered };
}

fn hit_fill(hit: element.Interaction, selected: bool) command.ColorToken {
    if (hit.focused and hit.ring) return .hover;
    if (selected) return .selection;
    return if (hit.hovered) .hover else .none;
}

pub const SearchOptions = struct {
    /// The field's tag; the icon and the hint add `_icon` and `_hint` to it.
    tag: []const u8 = "",
    /// The input holds the focus: the border takes the focus color.
    focused: bool = false,
};

/// Opens the framed search field with its icon at the pixel frame. Draw the input of
/// `search_input` in it, then call `search_end`.
pub fn search_begin(ctx: *Context, options: SearchOptions) Error!elements.Tree {
    assert(options.tag.len <= 80);
    const pixels = ctx.metrics.unit == .pixel;
    const scale = ctx.metrics.line / 20;
    // A cell frame keeps a line between the two border lines.
    const cell_height = ctx.metrics.line + 2 * ctx.metrics.gap(.sm);
    var tree = elements.open(ctx);
    const box = elements.div().tag(options.tag).w(.grow)
        .h(.{ .fixed = if (pixels) SEARCH_HEIGHT * scale else cell_height }).items_center()
        .px(if (pixels) .md else .sm).gap(if (pixels) .xs else .none)
        .bg(if (pixels) ctx.options.theme.title_fill else .surface).border(.thin)
        .border_color(if (options.focused) .border_focus else .border).overflow_x_hidden()
        .rounded(if (pixels) .group else .inner);
    // The tag bytes of the icon live until `begin_free` lowers the tree.
    var bytes: TagBuffer = undefined;
    if (pixels) {
        const icon: command.Icon = .search;
        _ = box.overlay_border().child(elements.div().w(.{ .fixed = SEARCH_ICON_WIDTH * scale })
            .items_center().child(elements.text(icon.glyph())
            .tag(suffix_tag(&bytes, options.tag, "_icon")).icon(icon)
            .icon_size(.small).text_color(.muted).whitespace_nowrap()));
    }
    return tree.begin_free(ctx, box);
}

/// The input's look in the search field: no frame of its own, the placeholder "Search
/// settings", which stays while it has the focus at the pixel frame.
pub fn search_input(ctx: *Context, input: TextField) TextField {
    const pixels = ctx.metrics.unit == .pixel;
    const padding: f32 = @floatFromInt(ctx.metrics.space(.toolbar_pad));
    const line = ctx.label_size(.{ .role = .ui }, " ").height;
    return input.label("Search settings")
        .placeholder("Search settings")
        .placeholder_focused(pixels)
        .embedded(true)
        .embedded_padding(if (pixels) .toolbar_pad else .none)
        .height(if (pixels) .{ .fixed = line + 2 * padding } else .grow);
}

pub const SearchEnd = struct {
    tag: []const u8 = "",
    /// Shows the "/" that gives the field the focus: the field is empty and has no focus.
    hint: bool = false,
};

/// Draws the hint at the pixel frame and closes the field of `search_begin`.
pub fn search_end(ctx: *Context, box: elements.Tree, options: SearchEnd) Error!void {
    defer box.end(ctx);
    if (!options.hint or ctx.metrics.unit != .pixel) return;
    var bytes: TagBuffer = undefined;
    _ = try element.label(ctx, @src(), "/", .{
        .tag = suffix_tag(&bytes, options.tag, "_hint"),
        .color = .faint_text,
        .wrap = .none,
    });
}

pub const BodyOptions = struct {
    key: id.Key = .none,
    tag: []const u8 = "",
    content_tag: []const u8 = "",
    reveal: ?id.Id = null,
    /// False: a parent scroll area scrolls the body.
    scrolls: bool = true,
};

/// Opens the column of the page's rows: up to `BODY_WIDTH_MAX` wide, aligned left. Close with
/// `body_end`.
pub fn body_begin(ctx: *Context, src: SourceLocation, options: BodyOptions) Error!id.Id {
    return PageColumn.new()
        .key(options.key)
        .tag(options.tag)
        .content_tag(options.content_tag)
        .max_width(BODY_WIDTH_MAX)
        .align_x(.start)
        .reveal(options.reveal)
        .scrolls(options.scrolls)
        .begin(ctx, src);
}

pub fn body_end(ctx: *Context) void {
    PageColumn.end(ctx);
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
    _ = try ScrollArea.begin(ctx, @src(), .{
        .key = .{
            .number = (@as(u64, selection.page) << 32) | (selection.item orelse 0xffff_ffff),
        },
        .disabled = options.disabled,
        .tab_index = options.tab_index,
        .content_size = .{
            .width = @max(0, size.width - track),
            .height = old_height.*,
        },
    });
    defer ScrollArea.end(ctx);
    const measured = try element.box_begin(ctx, @src(), .{ .direction = .column, .width = .grow });
    defer ctx.close();
    const measured_height = if (ctx.box_of(measured)) |box| box.height else 0;
    if (old_height.* != measured_height or ctx.box_of(measured) == null) {
        old_height.* = measured_height;
        ctx.refresh(@src());
    }
    _ = try body_begin(ctx, @src(), .{ .scrolls = false });
    defer body_end(ctx);
    _ = try element.label(ctx, @src(), page.title, .{ .role = .h2 });
    var visible: std.bit_set.Static(ITEMS_MAX) = .full;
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

fn group_visible(range: Range, visible: std.bit_set.Static(ITEMS_MAX)) bool {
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
    visible: std.bit_set.Static(ITEMS_MAX),
    content: *Content,
    options: Options,
    result: *Result,
) Error!void {
    // The heading and the description stand over the frame of the rows.
    try SectionHeader.new(group.title).key(.{ .number = number }).show(ctx, @src());
    if (group.description.len > 0) {
        _ = try element.label(ctx, @src(), group.description, .{
            .key = .{ .number = number },
            .color = .muted,
            .role = .small,
        });
    }
    _ = try Card.new().variant(.group).key(.{ .number = number })
        .accessible_label(group.title).begin(ctx, @src());
    defer Card.end(ctx);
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

fn suffix_tag(bytes: *TagBuffer, prefix: []const u8, suffix: []const u8) []const u8 {
    if (prefix.len == 0) return "";
    assert(prefix.len <= 80);
    assert(suffix.len <= 12);
    return std.mem.print(bytes, "{s}{s}", .{ prefix, suffix }) catch unreachable;
}

fn part_tag(bytes: *TagBuffer, prefix: []const u8, part: []const u8, index: ?u32) []const u8 {
    if (prefix.len == 0) return "";
    assert(prefix.len <= 80);
    assert(part.len <= 12);
    return if (index) |value|
        std.mem.print(bytes, "{s}.{s}.{d}", .{ prefix, part, value }) catch unreachable
    else
        std.mem.print(bytes, "{s}.{s}", .{ prefix, part }) catch unreachable;
}
