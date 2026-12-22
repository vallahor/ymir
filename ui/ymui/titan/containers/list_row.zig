//! A list row that holds other elements: the fill, size and insets of its layout methods, a
//! bar on its leading edge under the pointer (in pixels), and a click of its own. A press on a
//! child control is the control's: the row does not fire for it.
//! `ListRow.new().key(i).h(.{ .fixed = 24 }).px(.md).bg(.raised).child(...).on_click(...)`.
//!
//! `begin` and `end` make the row of a list with shared columns: a fixed lead, a title that is
//! cut with a tooltip, a detail, and a trailing slot that always shows:
//! `const row = try ListRow.begin(ctx, @src(), .{ .key = .{ .number = i }, .title = name });`,
//! then the trailing controls, then `if (try ListRow.end(ctx, row)) open(i);`.

const std = @import("std");
const command = @import("ymui").command;
const context = @import("ymui").context;
const element = @import("ymui").element;
const elements = @import("ymui").elements;
const id_file = @import("ymui").id;
const metrics = @import("ymui").metrics;
const badges = @import("../content/badges.zig");
const cut_label = @import("../content/cut_label.zig");
const status_dot = @import("../content/status_dot.zig");

const assert = std.debug.assert;
const Context = context.Context;
const Error = context.Error;
const Element = elements.Element;
const Id = id_file.Id;
const Window = elements.Window;

/// The alpha of the hover bar's text-colored fill (61 of 255: a quarter).
const HOVER_BAR_ALPHA: u8 = 61;

/// The width of the lead column: logical pixels, and cells.
const LEAD_WIDTH = 16;
const LEAD_CELLS = 2;

/// Every row of one list uses the same kind of lead, or `space` where a row has none, so that
/// the titles share one x (D3).
pub const Lead = union(enum) {
    none,
    space,
    icon: struct { icon: command.Icon, color: command.ColorToken = .muted },
    status: struct { tone: badges.Tone, name: []const u8 },
    file: command.FileIcon,
};

pub const Options = struct {
    key: id_file.Key = .none,
    tag: []const u8 = "",
    lead: Lead = .none,
    title: []const u8,
    /// Small muted text in its own column before the trailing slot.
    detail: []const u8 = "",
    /// The part of the row that the detail column takes, from 0 to 1.
    detail_part: f32 = 0.35,
    /// A second line of small text below the title; the row grows by that line.
    note: []const u8 = "",
    note_color: command.ColorToken = .muted,
    selected: bool = false,
    disabled: bool = false,
    size: metrics.ControlSize = .medium,
    tab_index: u16 = 0,
    /// False: the list or the popover owns the one Tab stop and the keys, and marks its row with
    /// `selected`.
    tab_stop: bool = true,
};

pub const Row = struct {
    id: Id,
    disabled: bool,
    /// A press on the row takes the focus.
    focusable: bool,
    /// Enter or Space on the row.
    activated: bool,
    /// The pointer is over the row, also over a trailing control.
    hovered: bool,
};

/// Opens the row and its trailing slot. Declare the trailing controls, then call `end`.
pub fn begin(ctx: *Context, src: std.lang.SourceLocation, options: Options) Error!Row {
    assert(options.title.len > 0);
    assert(options.detail_part > 0 and options.detail_part < 1);
    const id = try ctx.make_id(src, options.key);
    // `end` reads the press, after the trailing controls took their click and focus.
    const hit = try element.interact(ctx, src, id, .{
        .tab = if (options.tab_stop) .stop else null,
        .disabled = options.disabled,
        .tab_index = options.tab_index,
        .click = false,
        .focus = false,
    });
    const states = hit.states(options.selected, options.disabled);
    const look = try element.resolve_hover(ctx, src, id, .list, states);
    const note_height = if (options.note.len > 0)
        ctx.label_size(.{ .role = .small }, "").height
    else
        0;
    const height = ctx.metrics.control_height(options.size) + note_height;
    try element.styled_open(ctx, id, look, .{
        .tag = options.tag,
        .semantic = .list_item,
        .semantic_state = .{ .selected = options.selected, .disabled = options.disabled },
        .accessible_label = options.title,
        .width = .grow,
        .height = .{ .fixed = height },
        .align_y = .center,
        .overlay_border = true,
        .padding_x = .md,
        .gap = .md,
    });
    errdefer ctx.close();
    if (options.lead != .none) try draw_lead(ctx, options.lead);
    const has_note = options.note.len > 0;
    if (has_note) _ = try element.box_begin(ctx, @src(), .{ .direction = .column, .width = .grow });
    try cut_label.show(ctx, @src(), options.title, .{
        .color = look.text(),
        .mods = look.focus_mark(&ctx.metrics),
    });
    if (has_note) {
        try cut_label.show(ctx, @src(), options.note, .{
            .role = .small,
            .color = if (options.disabled) .faint else options.note_color,
        });
        element.box_end(ctx);
    }
    if (options.detail.len > 0) {
        try cut_label.show(ctx, @src(), options.detail, .{
            .role = .small,
            .color = if (options.disabled) .faint else .muted,
            .width = .{ .percent = options.detail_part },
            .align_x = .end,
        });
    }
    _ = try element.box_begin(ctx, @src(), .{ .align_y = .center, .gap = .xs });
    return .{
        .id = id,
        .disabled = options.disabled,
        .focusable = options.tab_stop,
        .activated = hit.activated,
        .hovered = hit.hovered,
    };
}

/// Closes the trailing slot and the row. True when the row fired; a press on a trailing control
/// is the control's.
pub fn end(ctx: *Context, row: Row) Error!bool {
    ctx.close();
    ctx.close();
    const hit = try element.interact(ctx, @src(), row.id, .{
        .tab = null,
        .disabled = row.disabled,
        .focus = row.focusable,
    });
    return row.activated or hit.clicked;
}

fn draw_lead(ctx: *Context, lead: Lead) Error!void {
    _ = try element.box_begin(ctx, @src(), .{
        .width = .{ .fixed = ctx.metrics.px(LEAD_WIDTH, LEAD_CELLS) },
        .align_x = .center,
        .align_y = .center,
    });
    defer element.box_end(ctx);
    switch (lead) {
        .none, .space => {},
        .icon => |face| _ = try element.label(ctx, @src(), face.icon.glyph(), .{
            .icon = face.icon,
            .color = face.color,
            .wrap = .none,
        }),
        .file => |icon| _ = try element.label(ctx, @src(), "", .{
            .file_icon = icon,
            .wrap = .none,
        }),
        .status => |state| try status_dot.show(ctx, @src(), state.tone, state.name, .{}),
    }
}

pub fn new() Element {
    return elements.widget(.{ .lower = lower, .data = 0 });
}

fn lower(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    var options = window.box_options_of(node);
    options.tag = meta.tag;
    const resolved: element.Resolved = .{
        .states = .{},
        .look = .{ .fill = options.fill },
        .fill_override = options.fill_override,
        .radius = options.radius,
        .border = options.border,
    };
    try element.styled_open(ctx, id, resolved, options);
    if (ctx.metrics.unit == .pixel) {
        if (ctx.target_of(id)) |target| {
            if (ctx.hovered(target)) try hover_bar(ctx, options.height);
        }
    }
    const fired_before = window.fired.items.len;
    var position: u32 = 0;
    var child = window.first_child(node);
    while (child != .none) : (child = window.next_of(child)) {
        _ = try window.lower_at(child, position);
        position += 1;
    }
    element.box_end(ctx);
    // The row reads its press after its children: a press on a child is the child's.
    const hit = try element.interact(ctx, @src(), id, .{
        .tab = if (meta.focusable and !meta.no_tab_stop) .stop else null,
        .disabled = meta.disabled,
        .tab_index = meta.tab_index,
    });
    const child_fired = window.fired.items.len > fired_before;
    if (meta.click != .none and hit.clicked and !child_fired) {
        try window.queue(meta.click, .{ .click = hit.click_mods });
    }
}

/// A bar of a sixth of a line on the row's leading edge; the pointer passes through it.
fn hover_bar(ctx: *Context, height: element.Sizing) Error!void {
    const bar = 3 * ctx.metrics.line / 20;
    var declaration = element.box_declaration(ctx, .{
        .width = .{ .fixed = bar },
        .height = height,
        .fill = .text,
    });
    declaration.floating = .{ .attach_to = .parent, .pointer_capture_mode = .passthrough };
    const bar_id = try ctx.make_id(@src(), .none);
    try ctx.open(bar_id, declaration, .{ .color = .text, .fill_alpha_max = HOVER_BAR_ALPHA });
    ctx.close();
}
