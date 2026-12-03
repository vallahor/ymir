//! gpui-kit style components built on `ymui.elements` and the existing ymui widgets.
//! Every constructor returns `Element`, so components chain with layout, paint, tooltip and event
//! methods and pass directly to `div().child(...)`. Per-frame widget options live in the
//! active `Window`'s bump buffer, cleared on every `Window.reset()`; frames after the first
//! allocate nothing.

const std = @import("std");
const buttons = @import("buttons.zig");
const command = @import("command.zig");
const component = @import("component.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const elements = @import("elements.zig");
const id_file = @import("id.zig");
const list_file = @import("list.zig");
const measured_list = @import("measured_list.zig");
const menu_file = @import("menu.zig");
const scroll_file = @import("scroll.zig");
const metrics = @import("metrics.zig");
const popover_file = @import("popover.zig");
const progress = @import("progress.zig");
const style_file = @import("style.zig");
const styled_label = @import("styled_label.zig");
const tabs_file = @import("tabs.zig");
const text_input = @import("text_input.zig");
const tooltip_file = @import("tooltip.zig");

const assert = std.debug.assert;
const Context = context.Context;
const Error = context.Error;
const Element = elements.Element;
const Id = id_file.Id;
const ViewIndex = elements.ViewIndex;
const Window = elements.Window;

pub const ToastCard = @import("kit/toast_card.zig");

/// The most stateful widget slots that one `mount` can hold.
pub const SLOTS_MAX: u32 = elements.SLOTS_MAX;

const STATE_HOVER: u32 = 0x434d_0001;

const StyledLabelSlot = struct {
    primary: []const u8,
    options: styled_label.Options,
};
const IconButtonFixedSlot = struct {
    size: f32,
};
const InputSlot = struct {
    buffer_ref: ViewIndex,
    options: Input.Options,
};
const ListItemMenuSlot = struct {
    hint: []const u8,
};
const ListVirtualSlot = struct {
    rows: []const list_file.Row,
    selection_ref: ViewIndex,
    ctx_ref: ViewIndex,
    options: List.VirtualOptions,
};
const MeasuredListSlot = struct {
    state_ref: ViewIndex,
    ctx_ref: ViewIndex,
    count: u32,
    options: MeasuredList.Options,
};
const PopoverSlot = struct {
    open_ref: ViewIndex,
    trigger: Element,
    options: popover_file.PopoverOptions,
};
const MenuSlot = struct {
    open_ref: ViewIndex,
    trigger: Element,
    items: []const menu_file.Item,
    options: menu_file.MenuOptions,
};
const TabsSlot = struct {
    selected_ref: ViewIndex,
    items: []const []const u8,
    options: Tabs.Options,
};
const TabPanelSlot = struct {
    selected: u32,
    index: u32,
};

fn variant_of(style_id: style_file.StyleId) buttons.Variant {
    return switch (style_id) {
        .tinted => .primary,
        .filled => .secondary,
        .subtle => .subtle,
        .danger => .danger,
        .icon => .icon,
        .link => .link,
        else => .secondary,
    };
}

fn queue_hit_events(
    ctx: *Context,
    window: *Window,
    meta: elements.NodeMeta,
    id: Id,
    hit: element.Interaction,
    fired: bool,
) Error!void {
    if (meta.click != .none and fired) {
        try window.queue(meta.click, .{ .click = hit.click_mods });
    }
    if (meta.hover != .none) {
        const was = try ctx.state(bool, id, STATE_HOVER, false);
        if (was.* != hit.hovered) {
            was.* = hit.hovered;
            try window.queue(meta.hover, .{ .hover = hit.hovered });
        }
    }
    if (meta.key != .none and hit.focused) {
        for (ctx.frame_events()) |*ev| {
            if (ev.handled) continue;
            const key_ev = switch (ev.data) {
                .key => |k| k,
                else => continue,
            };
            ctx.handle(ev, @src());
            try window.queue(meta.key, .{ .key = key_ev });
        }
    }
}

/// Text button wrapping `buttons.button`. Sizes: Compact 18 / Default 22 / Medium 28 / Large 32.
pub const Button = struct {
    pub fn new(name: []const u8) Element {
        return elements.widget(.{ .lower = lower_button, .data = 0 })
            .id(name)
            .style(.filled)
            .size(.default)
            .focusable()
            .semantic(.button);
    }

    pub fn primary(name: []const u8) Element {
        return new(name).primary();
    }

    pub fn secondary(name: []const u8) Element {
        return new(name).secondary();
    }

    pub fn subtle(name: []const u8) Element {
        return new(name).subtle();
    }

    pub fn danger(name: []const u8) Element {
        return new(name).danger();
    }

    pub fn link(name: []const u8) Element {
        return new(name).link();
    }
};

fn lower_button(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    const inert = meta.disabled or meta.loading;
    const hit = try element.interact(ctx, @src(), id, .{
        .tab = if (meta.no_tab_stop) null else .stop,
        .disabled = inert,
        .tab_index = meta.tab_index,
    });
    const fired = try buttons.button(ctx, @src(), meta.label, .{
        .tag = meta.tag,
        .variant = variant_of(meta.style),
        .size = meta.control_size,
        .icon = meta.icon,
        .trailing_icon = meta.trailing_icon,
        .loading = meta.loading,
        .on = meta.selected,
        .disabled = meta.disabled,
        .full_width = meta.width == .grow,
        .tab_index = meta.tab_index,
        .interaction = hit,
    });
    if (meta.tooltip_text.len > 0) {
        try tooltip_file.request_with(ctx, id, meta.tooltip_text, meta.tooltip_options);
    }
    try queue_hit_events(ctx, window, meta, id, hit, fired);
}

/// Text roles and styled labels wrapping `element.label` and `styled_label.label`.
pub const Label = struct {
    pub fn new(bytes: []const u8) Element {
        return elements.text(bytes);
    }

    pub fn ui(bytes: []const u8) Element {
        return new(bytes).text_role(.ui);
    }

    pub fn small(bytes: []const u8) Element {
        return new(bytes).text_role(.small);
    }

    pub fn mono(bytes: []const u8) Element {
        return new(bytes).text_role(.mono);
    }

    pub fn bold(bytes: []const u8) Element {
        return new(bytes).text_role(.bold);
    }

    pub fn h1(bytes: []const u8) Element {
        return new(bytes).text_role(.h1);
    }

    pub fn h2(bytes: []const u8) Element {
        return new(bytes).text_role(.h2);
    }

    pub fn h3(bytes: []const u8) Element {
        return new(bytes).text_role(.h3);
    }

    pub fn medium(bytes: []const u8) Element {
        return new(bytes).text_role(.medium);
    }

    pub fn muted(bytes: []const u8) Element {
        return new(bytes).text_color(.muted);
    }

    pub fn caption(bytes: []const u8) Element {
        return new(bytes).type_style(.caption);
    }

    pub fn styled(primary_text: []const u8, options: styled_label.Options) Element {
        const window = elements.active_window();
        const index = window.alloc_slot(StyledLabelSlot, .{
            .primary = primary_text,
            .options = options,
        }) orelse return .none;
        return elements.widget(.{ .lower = lower_styled_label, .data = index });
    }
};

fn lower_styled_label(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    const data = window.get_slot(StyledLabelSlot, window.widget_of(node).data);
    var options = data.options;
    options.key = .{ .number = @backingInt(id) };
    if (meta.tag.len > 0) options.tag = meta.tag;
    if (meta.role_set) options.role = meta.role;
    _ = styled_label.label(ctx, @src(), data.primary, options) catch |err| switch (err) {
        error.InvalidText, error.InvalidRange, error.InvalidWidth, error.LabelLimit => {
            return error.TextFull;
        },
        else => |ctx_err| return ctx_err,
    };
}

/// Standalone icon glyph wrapping `element.label` with `.icon`.
pub const Icon = struct {
    pub fn new(icon: command.Icon) Element {
        return elements.widget(.{ .lower = lower_icon, .data = 0 }).icon(icon);
    }
};

fn lower_icon(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    assert(meta.icon != .none);
    const icon_size = meta.icon_size orelse progress.icon_size_of(meta.control_size);
    const face: ?progress.SpinFace = if (meta.spin) progress.spin_face(ctx, @src()) else null;
    const glyph = if (face) |f| f.glyph else meta.icon.glyph();
    const rot = if (face) |f| f.rotation else meta.rotation;
    _ = try element.label(ctx, @src(), glyph, .{
        .key = .{ .number = @backingInt(id) },
        .tag = meta.tag,
        .accessible_label = meta.label,
        .color = if (meta.text_color != .none) meta.text_color else .text,
        .opacity = if (meta.opacity_set) meta.text_opacity else 255,
        .icon = meta.icon,
        .icon_size = icon_size,
        .rotation = rot,
        .wrap = .none,
    });
}

/// Square icon button with optional tooltip and loading spinner, wrapping `buttons.icon_only`.
pub const IconButton = struct {
    pub fn new(name: []const u8, icon: command.Icon) Element {
        return elements.widget(.{ .lower = lower_icon_button, .data = 0 })
            .id(name)
            .icon(icon)
            .style(.icon)
            .size(.default)
            .focusable()
            .semantic(.button);
    }

    /// The frameless icon button of `component.icon_button`: the icon style, the medium side.
    pub fn plain(name: []const u8, icon: command.Icon) Element {
        return elements.widget(.{ .lower = lower_plain_icon_button, .data = 0 })
            .id(name)
            .icon(icon)
            .focusable()
            .semantic(.button);
    }

    /// Square icon button with an exact pixel side (e.g. a compact toolbar control).
    pub fn fixed(name: []const u8, icon: command.Icon, px_size: f32) Element {
        const window = elements.active_window();
        const index = window.alloc_slot(IconButtonFixedSlot, .{
            .size = px_size,
        }) orelse return .none;
        return elements.widget(.{ .lower = lower_icon_button_fixed, .data = index })
            .id(name)
            .icon(icon)
            .style(.icon)
            .semantic(.button);
    }
};

fn lower_icon_button(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    assert(meta.icon != .none);
    const inert = meta.disabled or meta.loading;
    const hit = try element.interact(ctx, @src(), id, .{
        .tab = if (meta.no_tab_stop) null else .stop,
        .disabled = inert,
        .tab_index = meta.tab_index,
    });
    const variant = variant_of(meta.style);
    if (!meta.loading and !meta.spin and meta.icon_size == null) {
        const fired = try buttons.icon_only(ctx, @src(), meta.icon, .{
            .tag = meta.tag,
            .variant = variant,
            .size = meta.control_size,
            .accessible_label = if (meta.label.len > 0) meta.label else null,
            .tooltip_text = "",
            .on = meta.selected,
            .disabled = meta.disabled,
            .tab_index = meta.tab_index,
            .interaction = hit,
        });
        if (meta.tooltip_text.len > 0) {
            try tooltip_file.request_with(ctx, id, meta.tooltip_text, meta.tooltip_options);
        }
        try queue_hit_events(ctx, window, meta, id, hit, fired);
        return;
    }
    const disabled_look = meta.disabled or (meta.loading and variant != .danger);
    const states = hit.states(meta.selected, disabled_look);
    const resolved = try element.resolve_hover(ctx, @src(), id, variant.style(), states);
    const height = ctx.metrics.control_height(meta.control_size);
    const pixel = ctx.metrics.unit == .pixel;
    try element.styled_open(ctx, id, resolved, .{
        .tag = meta.tag,
        .semantic = .button,
        .accessible_label = if (meta.label.len > 0) meta.label else @tagName(meta.icon),
        .width = if (pixel) .{ .fixed = height } else .fit,
        .height = if (pixel) .{ .fixed = height } else .fit,
        .padding = if (pixel) .none else .xs,
        .align_x = .center,
        .align_y = .center,
        .overlay_border = true,
    });
    if (meta.tooltip_text.len > 0) {
        try tooltip_file.request_with(ctx, id, meta.tooltip_text, meta.tooltip_options);
    }
    const icon_size = meta.icon_size orelse progress.icon_size_of(meta.control_size);
    const spinning = meta.loading or meta.spin;
    const face: ?progress.SpinFace = if (spinning) progress.spin_face(ctx, @src()) else null;
    const draw_icon = if (meta.loading) command.Icon.loader_circle else meta.icon;
    _ = try element.label(ctx, @src(), if (face) |f| f.glyph else draw_icon.glyph(), .{
        .color = resolved.text(),
        .opacity = resolved.look.text_opacity,
        .mods = resolved.focus_mark(&ctx.metrics),
        .icon = draw_icon,
        .icon_size = icon_size,
        .rotation = if (face) |f| f.rotation else meta.rotation,
        .wrap = .none,
    });
    ctx.close();
    try queue_hit_events(ctx, window, meta, id, hit, hit.fired());
}

fn lower_plain_icon_button(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    const hit = try element.interact(ctx, @src(), id, .{
        .tab = if (meta.no_tab_stop) null else .stop,
        .disabled = meta.disabled,
        .tab_index = meta.tab_index,
    });
    const fired = try component.icon_button_at(ctx, @src(), id, hit, meta.icon, .{
        .accessible_label = if (meta.label.len > 0) meta.label else null,
        .tag = meta.tag,
        .on = meta.selected,
        .disabled = meta.disabled,
        .tab_index = meta.tab_index,
    });
    if (meta.tooltip_text.len > 0) {
        try tooltip_file.request_with(ctx, id, meta.tooltip_text, meta.tooltip_options);
    }
    try queue_hit_events(ctx, window, meta, id, hit, fired);
}

fn lower_icon_button_fixed(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    assert(meta.icon != .none);
    const fixed_size = window.get_slot(IconButtonFixedSlot, window.widget_of(node).data).size;
    const inert = meta.disabled or meta.loading;
    const hit = try element.interact(ctx, @src(), id, .{
        .tab = if (meta.no_tab_stop) null else .stop,
        .disabled = inert,
        .tab_index = meta.tab_index,
    });
    const states = hit.states(meta.selected, inert);
    const resolved = element.resolve(ctx, meta.style, .none, states);
    const pixel = ctx.metrics.unit == .pixel;
    try element.styled_open(ctx, id, resolved, .{
        .tag = meta.tag,
        .semantic = .button,
        .accessible_label = meta.label,
        .width = .{ .fixed = fixed_size },
        .height = .{ .fixed = if (pixel) fixed_size else @min(fixed_size, ctx.metrics.line) },
        .align_x = if (pixel) .center else .start,
        .align_y = .center,
    });
    const spinning = meta.loading or meta.spin;
    const face: ?progress.SpinFace = if (spinning) progress.spin_face(ctx, @src()) else null;
    const draw_icon = if (meta.loading) command.Icon.loader_circle else meta.icon;
    const icon_size: command.IconSize = meta.icon_size orelse
        if (draw_icon == .close) .small else .medium;
    _ = try element.label(ctx, @src(), if (face) |f| f.glyph else draw_icon.glyph(), .{
        .color = resolved.text(),
        .icon_size = icon_size,
        .icon = draw_icon,
        .rotation = if (face) |f| f.rotation else meta.rotation,
        .wrap = .none,
    });
    ctx.close();
    if (meta.tooltip_text.len > 0) {
        try tooltip_file.request_with(ctx, id, meta.tooltip_text, meta.tooltip_options);
    }
    try queue_hit_events(ctx, window, meta, id, hit, hit.fired());
}

/// Text input wrapping `ui/ymui/text_input.zig`.
pub const Input = struct {
    pub const Options = struct {
        accessible_label: []const u8 = "",
        placeholder: []const u8 = "",
        placeholder_focused: bool = false,
        role: metrics.TextRole = .ui,
        type_style: metrics.TypeStyle = .normal,
        multiline: bool = false,
        wrap_width: ?f32 = null,
        enter: text_input.EnterKey = .new_line,
        escape: text_input.EscapeKey = .deselect,
        lines: u16 = 1,
        min_line_height: f32 = 0,
        width: element.Sizing = .grow,
        height: ?element.Sizing = null,
        embedded: bool = false,
        fill: ?command.ColorToken = null,
        disabled: bool = false,
        read_only: bool = false,
        presentation: text_input.Presentation = .plain,
        clear_button: bool = false,
        invalid: bool = false,
        tab_index: u16 = 0,
    };

    pub fn new(
        name: []const u8,
        buffer: *text_input.TextBuffer,
        options: Options,
    ) Element {
        const window = elements.active_window();
        const ref = window.add_ref(buffer) orelse return .none;
        const index = window.alloc_slot(InputSlot, .{
            .buffer_ref = ref,
            .options = options,
        }) orelse return .none;
        return elements.widget(.{ .lower = lower_input, .data = index }).id(name);
    }
};

fn lower_input(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    const data = window.get_slot(InputSlot, window.widget_of(node).data);
    const buffer = window.ref_of(text_input.TextBuffer, data.buffer_ref);
    const o = data.options;
    const width = if (meta.width != .fit) meta.width else o.width;
    const height = if (meta.height != .fit) meta.height else o.height;
    const result = try text_input.text_input(ctx, @src(), buffer, .{
        .key = .{ .number = @backingInt(id) },
        .tag = meta.tag,
        .accessible_label = if (meta.label.len > 0) meta.label else o.accessible_label,
        .placeholder = o.placeholder,
        .placeholder_focused = o.placeholder_focused,
        .role = if (meta.role_set) meta.role else o.role,
        .type_style = if (meta.type_style != .normal) meta.type_style else o.type_style,
        .multiline = o.multiline,
        .wrap_width = o.wrap_width,
        .enter = o.enter,
        .escape = o.escape,
        .lines = o.lines,
        .min_line_height = o.min_line_height,
        .width = width,
        .height = height,
        .embedded = o.embedded,
        .fill = o.fill,
        .disabled = o.disabled or meta.disabled,
        .read_only = o.read_only,
        .presentation = o.presentation,
        .clear_button = o.clear_button,
        .invalid = o.invalid,
        .tab_index = if (meta.tab_index != 0) meta.tab_index else o.tab_index,
    });
    if (meta.tooltip_text.len > 0) {
        try tooltip_file.request_with(ctx, result.id, meta.tooltip_text, meta.tooltip_options);
    }
    if (result.changed and meta.change != .none) {
        try window.queue(meta.change, .{ .changed = true });
    }
    if (result.submitted and meta.submit != .none) {
        try window.queue(meta.submit, .submitted);
    }
}

/// A selectable list row wrapping `component.list_item` and `component.menu_item`.
pub const ListItem = struct {
    pub fn new(name: []const u8) Element {
        return elements.widget(.{ .lower = lower_list_item, .data = 0 })
            .id(name)
            .focusable()
            .semantic(.list_item);
    }

    pub fn menu(name: []const u8, title: []const u8, hint_text: []const u8) Element {
        const window = elements.active_window();
        const index = window.alloc_slot(ListItemMenuSlot, .{
            .hint = hint_text,
        }) orelse return .none;
        return elements.widget(.{ .lower = lower_list_item_menu, .data = index })
            .id(name)
            .label(title)
            .focusable()
            .semantic(.list_item);
    }
};

fn list_item_height(meta: elements.NodeMeta) f32 {
    return switch (meta.height) {
        .fixed => |h| h,
        else => 32,
    };
}

fn lower_list_item(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    const fired = try component.list_item(ctx, @src(), meta.label, .{
        .key = .{ .number = @backingInt(id) },
        .tag = meta.tag,
        .height = list_item_height(meta),
        .selected = meta.selected,
        .disabled = meta.disabled,
        .icon = meta.icon,
        .tab_index = meta.tab_index,
    });
    if (fired and meta.click != .none) {
        try window.queue(meta.click, .{ .click = .none });
    }
}

fn lower_list_item_menu(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    const hint_text = window.get_slot(ListItemMenuSlot, window.widget_of(node).data).hint;
    const fired = try component.menu_item(ctx, @src(), meta.label, hint_text, .{
        .key = .{ .number = @backingInt(id) },
        .tag = meta.tag,
        .height = list_item_height(meta),
        .selected = meta.selected,
        .disabled = meta.disabled,
        .icon = meta.icon,
        .tab_index = meta.tab_index,
    });
    if (fired and meta.click != .none) {
        try window.queue(meta.click, .{ .click = .none });
    }
}

/// Simple column list (`List.new`) and virtual scrollable list (`List.virtual`, wrapping
/// `list.zig`).
pub const List = struct {
    pub const VirtualOptions = struct {
        rows: u16 = 6,
        row_height: ?f32 = null,
        width: element.Sizing = .grow,
        mode: list_file.Mode = .single,
        disabled: bool = false,
        tab_index: u16 = 0,
        type_ahead: bool = true,
        row_semantic: command.Semantic = .list_item,
    };

    pub fn new(name: []const u8) Element {
        return elements.div().id(name).flex_col().w_full().semantic(.group);
    }

    pub fn virtual(
        comptime RowCtx: type,
        name: []const u8,
        rows: []const list_file.Row,
        selection: *list_file.Selection,
        options: VirtualOptions,
        row_ctx: *RowCtx,
        comptime row_fn: fn (ctx_ptr: *RowCtx, index: u32, slot: list_file.RowSlot) Element,
    ) Element {
        const Lower = struct {
            fn call(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
                const meta = window.meta_of(node);
                const data = window.get_slot(ListVirtualSlot, window.widget_of(node).data);
                const sel = window.ref_of(list_file.Selection, data.selection_ref);
                const user_ctx = window.ref_of(RowCtx, data.ctx_ref);
                const o = data.options;
                const list_opts: list_file.Options = .{
                    .key = .{ .number = @backingInt(id) },
                    .tag = meta.tag,
                    .disabled = o.disabled or meta.disabled,
                    .tab_index = if (meta.tab_index != 0) meta.tab_index else o.tab_index,
                    .width = if (meta.width != .fit) meta.width else o.width,
                    .rows = o.rows,
                    .row_height = o.row_height,
                    .mode = o.mode,
                    .type_ahead = o.type_ahead,
                    .row_semantic = o.row_semantic,
                };
                const list_win = list_file.list_begin(
                    ctx,
                    @src(),
                    data.rows,
                    sel,
                    list_opts,
                ) catch |err| switch (err) {
                    error.InvalidWidth, error.InvalidHeight, error.CacheFull, error.WindowFull => {
                        return error.CommandsFull;
                    },
                    else => |ctx_err| return ctx_err,
                };
                defer list_file.list_end(ctx);
                var changed = list_win.result.changed;
                var picked: ?u32 = list_win.result.activated;
                var idx = list_win.first;
                while (idx < list_win.end) : (idx += 1) {
                    const row_slot = try list_file.row_begin(
                        ctx,
                        &list_win,
                        data.rows,
                        idx,
                        sel,
                        list_opts,
                    );
                    defer list_file.row_end(ctx);
                    if (row_slot.changed) changed = true;
                    if (row_slot.click != null) picked = idx;
                    if (data.rows[idx].kind != .section) {
                        const content = row_fn(user_ctx, idx, row_slot);
                        if (content != .none) _ = try window.lower(content);
                    }
                }
                if (changed and meta.change != .none) {
                    try window.queue(meta.change, .{ .changed = true });
                }
                if (picked) |row_idx| {
                    if (meta.pick != .none) try window.queue(meta.pick, .{ .picked = row_idx });
                }
            }
        };
        const window = elements.active_window();
        const sel_ref = window.add_ref(selection) orelse return .none;
        const ctx_ref = window.add_ref(row_ctx) orelse return .none;
        const index = window.alloc_slot(ListVirtualSlot, .{
            .rows = rows,
            .selection_ref = sel_ref,
            .ctx_ref = ctx_ref,
            .options = options,
        }) orelse return .none;
        return elements.widget(.{ .lower = Lower.call, .data = index }).id(name);
    }
};

/// Variable-height virtual list over `ui/ymui/measured_list.zig` and `scroll.scroll_list_begin`
/// (`.measured` mode). Measures heights through a bounded per-list cache and runs `build_row`
/// only for the visible window `[first..end]`. Zero allocations per frame.
pub const MeasuredList = struct {
    pub const CACHE_CAPACITY: u32 = 256;
    pub const VISIBLE_MAX: u32 = 128;

    pub const State = struct {
        cache: measured_list.LayoutCache(CACHE_CAPACITY) = .{},
        heights: [VISIBLE_MAX]f32 = undefined,
        last_first: u32 = 0,
        last_end: u32 = 0,
    };

    pub const Options = struct {
        width: element.Sizing = .grow,
        height: ?f32 = null,
        gap: metrics.Space = .none,
        reveal: ?u32 = null,
        force_reveal: bool = false,
    };

    fn first_ending_at(
        cache: *measured_list.LayoutCache(CACHE_CAPACITY),
        model: *measured_list.Model,
        last: u32,
        width: f32,
        viewport_height: f32,
        gap: f32,
    ) u32 {
        var first = last;
        var sum: f64 = 0;
        var steps: u32 = 0;
        while (steps < VISIBLE_MAX) : (steps += 1) {
            const key = model.key(model, first);
            const h = cache.cached(key, width) orelse blk: {
                const measured = @max(@as(f32, 1), model.measure(model, first, width));
                cache.store(key, width, measured) catch |err| switch (err) {
                    error.CacheFull => {},
                    error.WindowFull, error.InvalidWidth, error.InvalidHeight => unreachable,
                };
                break :blk measured;
            };
            const extra = if (first < last) gap else 0;
            if (steps > 0 and sum + h + extra > viewport_height) return first + 1;
            sum += h + extra;
            if (first == 0) return 0;
            first -= 1;
        }
        return first;
    }

    pub fn new(
        comptime RowCtx: type,
        name: []const u8,
        state: *State,
        count: u32,
        row_ctx: *RowCtx,
        comptime row_key: fn (ctx: *const RowCtx, index: u32) u64,
        comptime measure_row: fn (
            user_ctx: *const RowCtx,
            ctx: *Context,
            index: u32,
            width: f32,
        ) f32,
        comptime build_row: fn (user_ctx: *RowCtx, index: u32, height: f32) Element,
        options: Options,
    ) Element {
        const Adapter = struct {
            model: measured_list.Model = .{ .key = key_fn, .measure = measure_fn },
            view_id: Id,
            measure_gen: u64,
            ctx: *Context,
            user_ctx: *const RowCtx,

            fn key_fn(model: *measured_list.Model, index: u32) measured_list.RowKey {
                const self: *@This() = @fieldParentPtr("model", model);
                return .{
                    .view_id = self.view_id,
                    .row_id = index,
                    .generation = row_key(self.user_ctx, index) ^
                        (self.measure_gen *% 0x9e37_79b9_7f4a_7c15),
                };
            }

            fn measure_fn(model: *measured_list.Model, index: u32, width: f32) f32 {
                const self: *@This() = @fieldParentPtr("model", model);
                return @max(@as(f32, 1), measure_row(self.user_ctx, self.ctx, index, width));
            }
        };

        const Lower = struct {
            fn call(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
                const meta = window.meta_of(node);
                const data = window.get_slot(MeasuredListSlot, window.widget_of(node).data);
                const st = window.ref_of(State, data.state_ref);
                const user_ctx = window.ref_of(RowCtx, data.ctx_ref);
                const o = data.options;
                const width = if (meta.width != .fit) meta.width else o.width;
                const height: element.Sizing = if (o.height) |h|
                    .{ .fixed = h }
                else if (meta.height != .fit)
                    meta.height
                else
                    .grow;

                // Read the previous frame's laid-out box before opening `id` into Clay.
                const prev_box = ctx.box_of(id);
                const has_box = if (prev_box) |b| b.width > 0 and b.height > 0 else false;
                if (o.height == null and !has_box) ctx.refresh(@src());
                const vp_w = if (has_box)
                    prev_box.?.width
                else
                    @max(@as(f32, 1), ctx.metrics.size.width);
                const vp_h = if (o.height) |h|
                    @max(@as(f32, 1), h)
                else if (has_box)
                    @max(ctx.metrics.line, prev_box.?.height)
                else
                    @max(ctx.metrics.line, ctx.metrics.size.height);

                try element.box_open(ctx, id, .{
                    .tag = meta.tag,
                    .semantic = .group,
                    .accessible_label = meta.label,
                    .direction = .column,
                    .width = width,
                    .height = height,
                    .clip_x = true,
                    .clip_y = true,
                });
                defer ctx.close();
                const gap_px: f32 = @floatFromInt(ctx.metrics.space(o.gap));

                var adapter: Adapter = .{
                    .view_id = id,
                    .measure_gen = ctx.measure_generation,
                    .ctx = ctx,
                    .user_ctx = user_ctx,
                };
                const MeasuredBounds = @FieldType(scroll_file.ScrollListOptions, "measured");
                const measured_bounds: MeasuredBounds = if (data.count == 0) null else blk: {
                    const last_first = first_ending_at(
                        &st.cache,
                        &adapter.model,
                        data.count - 1,
                        vp_w,
                        vp_h,
                        gap_px,
                    );
                    const reveal_first = if (o.reveal) |rev|
                        first_ending_at(
                            &st.cache,
                            &adapter.model,
                            @min(rev, data.count - 1),
                            vp_w,
                            vp_h,
                            gap_px,
                        )
                    else
                        0;
                    break :blk .{ .last_first = last_first, .reveal_first = reveal_first };
                };

                const win = try scroll_file.scroll_list_begin(ctx, @src(), data.count, .{
                    .key = .{ .number = @backingInt(id) },
                    .rows = 1,
                    .row_height = vp_h,
                    .width = .grow,
                    .gap = o.gap,
                    .wheel_area = id,
                    .reveal = o.reveal,
                    .force_reveal = o.force_reveal,
                    .measured = measured_bounds,
                });
                defer scroll_file.scroll_list_end(ctx);

                if (data.count == 0) {
                    st.last_first = 0;
                    st.last_end = 0;
                    st.cache.end_frame();
                    return;
                }

                // Measure visible rows starting at `win.first` until `vp_h` is filled.
                const first = @min(win.first, data.count - 1);
                var end = first;
                var y: f64 = 0;
                while (end < data.count and y < vp_h and (end - first) < VISIBLE_MAX) : (end += 1) {
                    const key = adapter.model.key(&adapter.model, end);
                    const h = st.cache.cached(key, vp_w) orelse blk: {
                        const measured = adapter.model.measure(&adapter.model, end, vp_w);
                        st.cache.store(key, vp_w, measured) catch |err| switch (err) {
                            error.CacheFull => {},
                            error.WindowFull,
                            error.InvalidWidth,
                            error.InvalidHeight,
                            => unreachable,
                        };
                        break :blk measured;
                    };
                    st.heights[end - first] = h;
                    y += h + (if (end > first) gap_px else 0);
                }
                st.last_first = first;
                st.last_end = end;

                for (first..end) |i| {
                    const row_h = st.heights[i - first];
                    const row_el = build_row(user_ctx, @intCast(i), row_h);
                    if (window.failure) |err| return err;
                    if (row_el != .none) _ = try window.lower_at(row_el, @intCast(i));
                }
                st.cache.end_frame();
            }
        };

        const window = elements.active_window();
        const state_ref = window.add_ref(state) orelse return .none;
        const ctx_ref = window.add_ref(row_ctx) orelse return .none;
        const index = window.alloc_slot(MeasuredListSlot, .{
            .state_ref = state_ref,
            .ctx_ref = ctx_ref,
            .count = count,
            .options = options,
        }) orelse return .none;
        return elements.widget(.{ .lower = Lower.call, .data = index }).id(name);
    }
};

/// Anchored popover card wrapping `ui/ymui/popover.zig`. Add body elements with `.child(...)`.
pub const Popover = struct {
    pub fn new(
        name: []const u8,
        open: *bool,
        trigger_el: Element,
        options: popover_file.PopoverOptions,
    ) Element {
        const window = elements.active_window();
        const open_ref = window.add_ref(open) orelse return .none;
        const index = window.alloc_slot(PopoverSlot, .{
            .open_ref = open_ref,
            .trigger = trigger_el,
            .options = options,
        }) orelse return .none;
        return elements.widget(.{ .lower = lower_popover, .data = index }).id(name);
    }
};

fn lower_popover(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    const data = window.get_slot(PopoverSlot, window.widget_of(node).data);
    const open = window.ref_of(bool, data.open_ref);
    const anchor = if (data.trigger != .none) try window.lower(data.trigger) else id;
    var options = data.options;
    options.key = .{ .number = @backingInt(id) };
    if (meta.tag.len > 0) options.tag = meta.tag;
    options.disabled = options.disabled or meta.disabled;
    const res = try popover_file.popover_begin(ctx, @src(), anchor, open, options);
    if (res.card != null) {
        defer popover_file.popover_end(ctx);
        var child_el = window.first_child(node);
        while (child_el != .none) : (child_el = window.next_of(child_el)) {
            _ = try window.lower(child_el);
        }
    }
    if (res.closed != null and meta.close != .none) {
        try window.queue(meta.close, .{ .closed = null });
    }
}

/// Anchored action menu wrapping `ui/ymui/menu.zig`.
pub const Menu = struct {
    pub fn new(
        name: []const u8,
        open: *bool,
        trigger_el: Element,
        items: []const menu_file.Item,
        options: menu_file.MenuOptions,
    ) Element {
        const window = elements.active_window();
        const open_ref = window.add_ref(open) orelse return .none;
        const index = window.alloc_slot(MenuSlot, .{
            .open_ref = open_ref,
            .trigger = trigger_el,
            .items = items,
            .options = options,
        }) orelse return .none;
        return elements.widget(.{ .lower = lower_menu, .data = index }).id(name);
    }
};

fn lower_menu(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    const data = window.get_slot(MenuSlot, window.widget_of(node).data);
    const open = window.ref_of(bool, data.open_ref);
    const anchor = if (data.trigger != .none) try window.lower(data.trigger) else id;
    var options = data.options;
    options.key = .{ .number = @backingInt(id) };
    if (meta.tag.len > 0) options.tag = meta.tag;
    options.disabled = options.disabled or meta.disabled;
    const res = try menu_file.menu(ctx, @src(), anchor, open, data.items, options);
    if (res.picked) |picked_idx| {
        if (meta.pick != .none) try window.queue(meta.pick, .{ .picked = picked_idx });
    }
    if (res.closed != null and meta.close != .none) {
        try window.queue(meta.close, .{ .closed = null });
    }
}

/// Tab strip and tab panel wrapping `ui/ymui/tabs.zig`.
pub const Tabs = struct {
    pub const Options = struct {
        variant: tabs_file.Variant = .underline,
        width: element.Sizing = .grow,
        size: metrics.ControlSize = .medium,
        disabled: bool = false,
        tab_index: u16 = 0,
        accessible_label: []const u8 = "",
        disabled_items: ?[]const bool = null,
        closable_items: ?[]const bool = null,
    };

    pub fn new(
        name: []const u8,
        selected: *u32,
        items: []const []const u8,
        options: Options,
    ) Element {
        const window = elements.active_window();
        const sel_ref = window.add_ref(selected) orelse return .none;
        const index = window.alloc_slot(TabsSlot, .{
            .selected_ref = sel_ref,
            .items = items,
            .options = options,
        }) orelse return .none;
        return elements.widget(.{ .lower = lower_tabs, .data = index }).id(name);
    }

    /// Lowers its children only when `index == selected`.
    pub fn panel(name: []const u8, selected: u32, index: u32) Element {
        const window = elements.active_window();
        const slot_idx = window.alloc_slot(TabPanelSlot, .{
            .selected = selected,
            .index = index,
        }) orelse return .none;
        return elements.widget(.{ .lower = lower_tab_panel, .data = slot_idx }).id(name);
    }
};

fn lower_tabs(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    const data = window.get_slot(TabsSlot, window.widget_of(node).data);
    const selected = window.ref_of(u32, data.selected_ref);
    const o = data.options;
    const res = try tabs_file.tabs(ctx, @src(), selected, data.items, .{
        .key = .{ .number = @backingInt(id) },
        .tag = meta.tag,
        .disabled = o.disabled or meta.disabled,
        .tab_index = if (meta.tab_index != 0) meta.tab_index else o.tab_index,
        .accessible_label = if (meta.label.len > 0) meta.label else o.accessible_label,
        .variant = o.variant,
        .width = if (meta.width != .fit) meta.width else o.width,
        .size = if (meta.control_size_set) meta.control_size else o.size,
        .disabled_items = o.disabled_items,
        .closable_items = o.closable_items,
    });
    if (res.changed and meta.change != .none) {
        try window.queue(meta.change, .{ .picked = selected.* });
    }
    if (res.closed) |closed_idx| {
        if (meta.close != .none) try window.queue(meta.close, .{ .closed = closed_idx });
    }
}

fn lower_tab_panel(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    const data = window.get_slot(TabPanelSlot, window.widget_of(node).data);
    if (!try tabs_file.tab_panel_begin(ctx, @src(), data.selected, data.index, .{
        .key = .{ .number = @backingInt(id) },
        .tag = meta.tag,
        .direction = .column,
        .width = if (meta.width != .fit) meta.width else .grow,
    })) return;
    defer tabs_file.tab_panel_end(ctx);
    var child_el = window.first_child(node);
    while (child_el != .none) : (child_el = window.next_of(child_el)) {
        _ = try window.lower(child_el);
    }
}
