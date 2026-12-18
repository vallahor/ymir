//! The part and default variant enums of the Titan base controls. A design system may replace
//! a variant enum (`ButtonVariant`, `BadgeVariant`); the part enums are fixed per control.

pub const ButtonPart = enum(u8) { root, label, leading, trailing };
pub const TogglePart = enum(u8) { root, track, thumb, label };
pub const BadgePart = enum(u8) { root, label };
pub const HoverCardPart = enum(u8) { trigger, surface, arrow };
pub const ComboboxPart = enum(u8) { root, input, popup, item, empty };
pub const DataGridPart = enum(u8) {
    root,
    header,
    header_cell,
    resize_handle,
    body,
    row,
    cell,
};
pub const DockPart = enum(u8) { root, split, divider, area, tab_bar, tab, zoom, body };
pub const CodeEditorPart = enum(u8) {
    root,
    gutter,
    line_number,
    diagnostic,
    content,
    line,
    caret,
    selection,
};
pub const AppMenuBarPart = enum(u8) { root, title, popup, item, shortcut, check, separator };
pub const NotificationsPart = enum(u8) { root, toast, title, body, action, close };

pub const ButtonVariant = enum(u8) { primary, secondary, subtle, danger, link };
pub const ToggleVariant = enum(u8) { standard };
pub const BadgeVariant = enum(u8) { neutral, accent, success, warning, danger };
pub const HoverCardVariant = enum(u8) { standard };
pub const ComboboxVariant = enum(u8) { standard };
pub const DataGridVariant = enum(u8) { standard };
pub const DockVariant = enum(u8) { standard };
pub const CodeEditorVariant = enum(u8) { standard };
pub const AppMenuBarVariant = enum(u8) { standard };
pub const NotificationsVariant = enum(u8) { standard };
