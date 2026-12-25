//! gpui-kit style components built on `ymui.elements` and the existing ymui widgets.
//! Every constructor returns `Element`, so components chain with layout, paint, tooltip and event
//! methods and pass directly to `div().child(...)`. Per-frame widget options live in the
//! active `Window`'s bump buffer, cleared on every `Window.reset()`; frames after the first
//! allocate nothing.

const std = @import("std");
const command = @import("ymui").command;
const component = @import("ymui").component;
const context = @import("ymui").context;
const element = @import("ymui").element;
const elements = @import("ymui").elements;
const id_file = @import("ymui").id;
const progress = @import("content/progress.zig");
const style_file = @import("ymui").style;
const styled_label = @import("ymui").styled_label;
const tooltip_file = @import("overlays/tooltip.zig");

const assert = std.debug.assert;
const Context = context.Context;
const Error = context.Error;
const Element = elements.Element;

pub const Badge = @import("content/kit_badge.zig");
pub const Button = @import("controls/kit_button.zig");
pub const Clipboard = @import("controls/clipboard.zig");
pub const CutLabel = @import("content/cut_label.zig");
pub const DiffStat = @import("content/diff_stat.zig");
pub const TriStat = DiffStat.TriStat;
pub const ChipKind = @import("content/badges.zig").ChipKind;
pub const ChipState = @import("content/badges.zig").ChipState;
pub const FindBar = @import("controls/find_bar.zig");
pub const LoadingRow = @import("content/loading_row.zig");
pub const RenameField = @import("controls/rename_field.zig");
pub const StatTile = @import("content/stat_tile.zig");
pub const StatusDot = @import("content/status_dot.zig");
pub const Editor = @import("controls/editor.zig");
pub const IconButton = @import("controls/icon_button.zig");
pub const Spinner = @import("content/spinner.zig");
pub const Tag = @import("content/tag.zig");
pub const TextField = @import("controls/text_field.zig");
pub const Toggle = @import("controls/kit_toggle.zig");
pub const ListRow = @import("containers/list_row.zig");
pub const Markdown = @import("content/markdown.zig");
pub const ScriptCard = @import("content/script_card.zig");
pub const Fx2Output = @import("content/fx2_output.zig");
pub const SubagentEventCard = @import("content/subagent_event_card.zig");
pub const AgentInboxCard = @import("content/agent_inbox_card.zig");
pub const FileSummaryCard = @import("content/file_summary_card.zig");
pub const Menu = @import("overlays/menu.zig");
pub const ContextMenu = @import("overlays/context_menu.zig");
pub const NumberInput = @import("controls/number_input.zig");
pub const OverlayBar = @import("overlays/overlay_bar.zig");
pub const Picker = @import("controls/picker.zig");
pub const Popover = @import("overlays/popover.zig");
pub const PopoverList = @import("overlays/popover_list.zig");
pub const Select = @import("controls/select.zig");
pub const ToastCard = @import("overlays/toast_card.zig");
const Id = id_file.Id;
const ViewIndex = elements.ViewIndex;
const Window = elements.Window;

/// The most stateful widget slots that one `mount` can hold.
pub const SLOTS_MAX: u32 = elements.SLOTS_MAX;

pub const Checkbox = @import("controls/checkbox.zig");
pub const RadioGroup = @import("controls/radio.zig");
pub const Slider = @import("controls/slider.zig");
pub const Field = @import("controls/field.zig");
pub const Form = @import("controls/form.zig");
pub const InputGroup = @import("controls/input_group.zig");

const STATE_HOVER: u32 = 0x434d_0001;

const StyledLabelSlot = struct {
    primary: []const u8,
    options: styled_label.Options,
};
const ListItemMenuSlot = struct {
    hint: []const u8,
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
pub const Gap = @import("controls/gap.zig");
pub const IconTile = @import("controls/icon_tile.zig");
pub const TextLink = @import("controls/text_link.zig");
pub const FoldSummary = @import("containers/fold_summary.zig");
pub const SettingsRow = @import("shell/settings_row.zig");
pub const SectionHeader = @import("controls/section_header.zig");
pub const PageColumn = @import("controls/page_column.zig");
pub const SettingsPage = @import("shell/settings_page.zig");
pub const EmptyState = @import("content/empty_state.zig");
pub const Card = @import("containers/card.zig");
pub const Collapsible = @import("containers/collapsible.zig");
pub const Tabs = @import("containers/tabs.zig");
pub const Segmented = @import("controls/segmented.zig");
pub const RaisedCard = @import("containers/raised_card.zig");
pub const CenterRow = @import("controls/center_row.zig");
pub const ButtonBar = @import("controls/button_bar.zig");
pub const Chevron = @import("controls/chevron.zig");
pub const Rule = @import("controls/rule.zig");
pub const KeyHint = @import("controls/key_hint.zig");
pub const OptionRow = @import("controls/option_row.zig");
pub const ChoiceRow = @import("controls/choice_row.zig");
pub const SideRow = @import("shell/side_row.zig");
pub const TextLine = @import("controls/text_line.zig");
pub const TabBody = @import("containers/tab_body.zig");
pub const Tab = @import("containers/Tab.zig");
pub const List = @import("layout/List.zig");
pub const MeasuredList = @import("layout/MeasuredList.zig");
pub const ScrollArea = @import("layout/ScrollArea.zig");
pub const FoldEntry = @import("containers/fold_entry.zig");
pub const ShimmerLabel = @import("content/shimmer_label.zig");
pub const Dialog = @import("overlays/dialog.zig").Dialog;
pub const AlertDialog = @import("overlays/dialog.zig").AlertDialog;
pub const DialogHeader = @import("overlays/dialog_header.zig");
pub const EditMenu = @import("overlays/edit_menu.zig");
pub const Tooltip = tooltip_file.Tooltip;
pub const ToastHost = @import("overlays/toast_host.zig").ToastHost;
pub const Toasts = @import("overlays/toast_host.zig").Toasts;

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
