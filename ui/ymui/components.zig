//! gpui-kit style components built on `ymui.elements` and the existing ymui widgets.
//! Every constructor returns `Element`, so components chain with layout, paint, tooltip and event
//! methods and pass directly to `div().child(...)`. Per-frame widget options live in the
//! active `Window`'s bump buffer, cleared on every `Window.reset()`; frames after the first
//! allocate nothing.

const std = @import("std");
const command = @import("command.zig");
const component = @import("component.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const elements = @import("elements.zig");
const id_file = @import("id.zig");
const menu_file = @import("menu.zig");
const progress = @import("progress.zig");
const style_file = @import("style.zig");
const styled_label = @import("styled_label.zig");
const tooltip_file = @import("kit/tooltip.zig");

const assert = std.debug.assert;
const Context = context.Context;
const Error = context.Error;
const Element = elements.Element;

pub const Badge = @import("kit/badge.zig");
pub const Button = @import("kit/button.zig");
pub const Clipboard = @import("kit/clipboard.zig");
pub const DiffStat = @import("kit/diff_stat.zig");
pub const Editor = @import("kit/editor.zig");
pub const IconButton = @import("kit/icon_button.zig");
pub const Spinner = @import("kit/spinner.zig");
pub const Tag = @import("kit/tag.zig");
pub const TextField = @import("kit/text_field.zig");
pub const Toggle = @import("kit/toggle.zig");
pub const ListRow = @import("kit/list_row.zig");
pub const Markdown = @import("kit/markdown.zig");
pub const NumberInput = @import("kit/number_input.zig");
pub const OverlayBar = @import("kit/overlay_bar.zig");
pub const Picker = @import("kit/picker.zig");
pub const Popover = @import("kit/popover.zig");
pub const Select = @import("kit/select.zig");
pub const ToastCard = @import("kit/toast_card.zig");
const Id = id_file.Id;
const ViewIndex = elements.ViewIndex;
const Window = elements.Window;

/// The most stateful widget slots that one `mount` can hold.
pub const SLOTS_MAX: u32 = elements.SLOTS_MAX;

pub const Checkbox = @import("checkbox.zig");
pub const RadioGroup = @import("radio.zig");
pub const Slider = @import("slider.zig");
pub const Field = @import("field.zig");
pub const Form = @import("form.zig");
pub const InputGroup = @import("input_group.zig");

const STATE_HOVER: u32 = 0x434d_0001;

const StyledLabelSlot = struct {
    primary: []const u8,
    options: styled_label.Options,
};
const ListItemMenuSlot = struct {
    hint: []const u8,
};
const MenuSlot = struct {
    open_ref: ViewIndex,
    trigger: Element,
    items: []const menu_file.Item,
    options: menu_file.MenuOptions,
};

/// Queues the click, hover and key listeners of a widget that read its own input `hit`.
pub fn queue_hit_events(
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

    /// The icon of a file type; the plain file icon for none.
    pub fn file(file_icon: ?command.FileIcon) Element {
        const data: u32 = if (file_icon) |kind| @as(u32, @backingInt(kind)) + 1 else 0;
        return elements.widget(.{ .lower = lower_icon, .data = data }).icon(.file);
    }
};

fn lower_icon(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    assert(meta.icon != .none);
    const icon_size = meta.icon_size orelse progress.icon_size_of(meta.control_size);
    const face: ?Spinner.Face = if (meta.spin)
        Spinner.face(ctx, @src(), Spinner.PERIOD_MS)
    else
        null;
    const glyph = if (face) |f| f.glyph else meta.icon.glyph();
    const rot = if (face) |f| f.rotation else meta.rotation;
    const file_data = window.widget_of(node).data;
    const file_icon: ?command.FileIcon = if (file_data > 0)
        @fromBackingInt(@as(u8, @intCast(file_data - 1)))
    else
        null;
    _ = try element.label(ctx, @src(), glyph, .{
        .key = .{ .number = @backingInt(id) },
        .tag = meta.tag,
        .accessible_label = meta.label,
        .role = if (meta.role_set) meta.role else .ui,
        .color = if (meta.text_color != .none) meta.text_color else .text,
        .opacity = if (meta.opacity_set) meta.text_opacity else 255,
        .icon = meta.icon,
        .icon_size = icon_size,
        .rotation = rot,
        .file_icon = file_icon,
        .wrap = .none,
    });
}

// The kit: one component per file in `kit/`.
pub const Gap = @import("kit/gap.zig");
pub const IconTile = @import("kit/icon_tile.zig");
pub const TextLink = @import("kit/text_link.zig");
pub const FoldSummary = @import("kit/fold_summary.zig");
pub const SettingsRow = @import("kit/settings_row.zig");
pub const SectionHeader = @import("kit/section_header.zig");
pub const PageColumn = @import("kit/page_column.zig");
pub const SettingsPage = @import("kit/settings_page.zig");
pub const EmptyState = @import("kit/empty_state.zig");
pub const Card = @import("kit/card.zig");
pub const Collapsible = @import("kit/collapsible.zig");
pub const Tabs = @import("kit/tabs.zig");
pub const Segmented = @import("kit/segmented.zig");
pub const RaisedCard = @import("kit/raised_card.zig");
pub const CenterRow = @import("kit/center_row.zig");
pub const ButtonBar = @import("kit/button_bar.zig");
pub const Chevron = @import("kit/chevron.zig");
pub const Rule = @import("kit/rule.zig");
pub const KeyHint = @import("kit/key_hint.zig");
pub const OptionRow = @import("kit/option_row.zig");
pub const ChoiceRow = @import("kit/choice_row.zig");
pub const SideRow = @import("kit/side_row.zig");
pub const TextLine = @import("kit/text_line.zig");
pub const TabBody = @import("kit/tab_body.zig");
pub const Tab = @import("kit/Tab.zig");
pub const List = @import("kit/List.zig");
pub const MeasuredList = @import("kit/MeasuredList.zig");
pub const ScrollArea = @import("kit/ScrollArea.zig");
pub const FoldEntry = @import("kit/fold_entry.zig");
pub const ShimmerLabel = @import("kit/shimmer_label.zig");
pub const Dialog = @import("kit/dialog.zig").Dialog;
pub const AlertDialog = @import("kit/dialog.zig").AlertDialog;
pub const DialogHeader = @import("kit/dialog_header.zig");
pub const EditMenu = @import("kit/edit_menu.zig");
pub const Tooltip = tooltip_file.Tooltip;
pub const ToastHost = @import("kit/toast_host.zig").ToastHost;
pub const Toasts = @import("kit/toast_host.zig").Toasts;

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
