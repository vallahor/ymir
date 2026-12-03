//! gpui-kit style components built on `ymui.elements` and the existing ymui widgets.
//! Every constructor returns `Element`, so components chain with layout, paint, tooltip and event
//! methods and pass directly to `div().child(...)`. Per-frame widget options live in a fixed
//! thread-local slot store reset on every `Window.reset()`; frames after the first allocate
//! nothing.

const std = @import("std");
const buttons = @import("buttons.zig");
const command = @import("command.zig");
const component = @import("component.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const elements = @import("elements.zig");
const id_file = @import("id.zig");
const list_file = @import("list.zig");
const menu_file = @import("menu.zig");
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

/// The most stateful widget slots that one `mount` can hold.
pub const SLOTS_MAX: u32 = 512;

const STATE_HOVER: u32 = 0x434d_0001;

const Slot = union(enum) {
    styled_label: struct {
        primary: []const u8,
        options: styled_label.Options,
    },
    icon_button_fixed: struct {
        size: f32,
    },
    input: struct {
        buffer_ref: ViewIndex,
        options: Input.Options,
    },
    list_item_menu: struct {
        hint: []const u8,
    },
    list_virtual: struct {
        rows: []const list_file.Row,
        selection_ref: ViewIndex,
        ctx_ref: ViewIndex,
        options: List.VirtualOptions,
    },
    popover: struct {
        open_ref: ViewIndex,
        trigger: Element,
        options: popover_file.PopoverOptions,
    },
    menu: struct {
        open_ref: ViewIndex,
        trigger: Element,
        items: []const menu_file.Item,
        options: menu_file.MenuOptions,
    },
    tabs: struct {
        selected_ref: ViewIndex,
        items: []const []const u8,
        options: Tabs.Options,
    },
    tab_panel: struct {
        selected: u32,
        index: u32,
    },
};

const SlotStore = struct {
    generation: u64 = 0,
    len: u32 = 0,
    slots: [SLOTS_MAX]Slot = undefined,

    fn alloc(store: *SlotStore, window: *Window, value: Slot) ?u32 {
        if (store.generation != window.generation) {
            store.generation = window.generation;
            store.len = 0;
        }
        if (store.len == SLOTS_MAX) {
            window.fail_build(error.ElementsFull);
            return null;
        }
        const index = store.len;
        store.slots[index] = value;
        store.len += 1;
        return index;
    }

    fn get(store: *const SlotStore, window: *const Window, index: u32) Slot {
        assert(store.generation == window.generation);
        assert(index < store.len);
        return store.slots[index];
    }
};

threadlocal var slot_store: SlotStore = .{};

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
        const index = slot_store.alloc(window, .{ .styled_label = .{
            .primary = primary_text,
            .options = options,
        } }) orelse return .none;
        return elements.widget(.{ .lower = lower_styled_label, .data = index });
    }
};

fn lower_styled_label(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    const data = slot_store.get(window, window.widget_of(node).data).styled_label;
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

    /// Square icon button with an exact pixel side (e.g. a compact toolbar control).
    pub fn fixed(name: []const u8, icon: command.Icon, px_size: f32) Element {
        const window = elements.active_window();
        const index = slot_store.alloc(window, .{ .icon_button_fixed = .{
            .size = px_size,
        } }) orelse return .none;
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

fn lower_icon_button_fixed(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    assert(meta.icon != .none);
    const fixed_size = slot_store.get(window, window.widget_of(node).data).icon_button_fixed.size;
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
        const index = slot_store.alloc(window, .{ .input = .{
            .buffer_ref = ref,
            .options = options,
        } }) orelse return .none;
        return elements.widget(.{ .lower = lower_input, .data = index }).id(name);
    }
};

fn lower_input(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    const data = slot_store.get(window, window.widget_of(node).data).input;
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
        const index = slot_store.alloc(window, .{ .list_item_menu = .{
            .hint = hint_text,
        } }) orelse return .none;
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
    const hint_text = slot_store.get(window, window.widget_of(node).data).list_item_menu.hint;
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
                const data = slot_store.get(window, window.widget_of(node).data).list_virtual;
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
        const index = slot_store.alloc(window, .{ .list_virtual = .{
            .rows = rows,
            .selection_ref = sel_ref,
            .ctx_ref = ctx_ref,
            .options = options,
        } }) orelse return .none;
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
        const index = slot_store.alloc(window, .{ .popover = .{
            .open_ref = open_ref,
            .trigger = trigger_el,
            .options = options,
        } }) orelse return .none;
        return elements.widget(.{ .lower = lower_popover, .data = index }).id(name);
    }
};

fn lower_popover(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    const data = slot_store.get(window, window.widget_of(node).data).popover;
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
        const index = slot_store.alloc(window, .{ .menu = .{
            .open_ref = open_ref,
            .trigger = trigger_el,
            .items = items,
            .options = options,
        } }) orelse return .none;
        return elements.widget(.{ .lower = lower_menu, .data = index }).id(name);
    }
};

fn lower_menu(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    const data = slot_store.get(window, window.widget_of(node).data).menu;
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
        const index = slot_store.alloc(window, .{ .tabs = .{
            .selected_ref = sel_ref,
            .items = items,
            .options = options,
        } }) orelse return .none;
        return elements.widget(.{ .lower = lower_tabs, .data = index }).id(name);
    }

    /// Lowers its children only when `index == selected`.
    pub fn panel(name: []const u8, selected: u32, index: u32) Element {
        const window = elements.active_window();
        const slot_idx = slot_store.alloc(window, .{ .tab_panel = .{
            .selected = selected,
            .index = index,
        } }) orelse return .none;
        return elements.widget(.{ .lower = lower_tab_panel, .data = slot_idx }).id(name);
    }
};

fn lower_tabs(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    const data = slot_store.get(window, window.widget_of(node).data).tabs;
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
    const data = slot_store.get(window, window.widget_of(node).data).tab_panel;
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
