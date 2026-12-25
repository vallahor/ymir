//! The default recipes of the Titan base controls, generic over the design-system color roles
//! and variant enums. A variant name that the enum lacks is skipped, so a design system may
//! add, drop or rename variants and keep the defaults of the names it shares.

const std = @import("std");
const tokens = @import("tokens/tokens.zig");
const recipe = @import("recipe.zig");
const catalog = @import("controls/catalog.zig");

const ControlSize = tokens.ControlSize;

pub fn ButtonRecipe(comptime Extra: type, comptime Variant: type) type {
    return recipe.Recipe(Extra, Variant, ControlSize, catalog.ButtonPart);
}

pub fn ToggleRecipe(comptime Extra: type) type {
    return recipe.Recipe(Extra, catalog.ToggleVariant, ControlSize, catalog.TogglePart);
}

pub fn BadgeRecipe(comptime Extra: type, comptime Variant: type) type {
    return recipe.Recipe(Extra, Variant, ControlSize, catalog.BadgePart);
}
pub fn HoverCardRecipe(comptime Extra: type) type {
    return recipe.Recipe(Extra, catalog.HoverCardVariant, ControlSize, catalog.HoverCardPart);
}

pub fn ComboboxRecipe(comptime Extra: type) type {
    return recipe.Recipe(Extra, catalog.ComboboxVariant, ControlSize, catalog.ComboboxPart);
}

pub fn DataGridRecipe(comptime Extra: type) type {
    return recipe.Recipe(Extra, catalog.DataGridVariant, ControlSize, catalog.DataGridPart);
}
pub fn DockRecipe(comptime Extra: type) type {
    return recipe.Recipe(Extra, catalog.DockVariant, ControlSize, catalog.DockPart);
}
pub fn CodeEditorRecipe(comptime Extra: type) type {
    return recipe.Recipe(Extra, catalog.CodeEditorVariant, ControlSize, catalog.CodeEditorPart);
}
pub fn AppMenuBarRecipe(comptime Extra: type) type {
    return recipe.Recipe(Extra, catalog.AppMenuBarVariant, ControlSize, catalog.AppMenuBarPart);
}
pub fn NotificationsRecipe(comptime Extra: type) type {
    return recipe.Recipe(
        Extra,
        catalog.NotificationsVariant,
        ControlSize,
        catalog.NotificationsPart,
    );
}

fn has_variant(comptime Variant: type, comptime name: []const u8) bool {
    return @hasField(Variant, name);
}

pub fn default_button_for(
    comptime Extra: type,
    comptime Variant: type,
) ButtonRecipe(Extra, Variant) {
    const R = ButtonRecipe(Extra, Variant);
    var r: R = .{};
    r.base.set(.root, .{
        .radius = .control,
        .height = .control,
        .pad_x = .control_pad_x,
        .pad_y = .control_pad_y,
        .gap = .control_gap,
        .border = .thin,
        .border_color = .{ .core = .transparent },
        .cursor = .pointer,
        .motion = .press,
        .layout = .{ .direction = .row, .align_items = .center, .justify_content = .center },
    });
    r.base.set(.label, .{ .type_role = .control, .text_color = .{ .core = .ink } });
    r.base.set(.leading, .{ .icon_color = .{ .core = .ink_muted } });
    r.base.set(.trailing, .{ .icon_color = .{ .core = .ink_muted } });
    const Look = struct {
        name: []const u8,
        fill: tokens.ColorRole,
        border: tokens.ColorRole,
        ink: tokens.ColorRole,
    };
    const looks = [_]Look{
        .{ .name = "primary", .fill = .accent_bg, .border = .accent_border, .ink = .ink_on_accent },
        .{ .name = "secondary", .fill = .neutral_bg, .border = .border_default, .ink = .ink },
        .{ .name = "subtle", .fill = .transparent, .border = .transparent, .ink = .ink },
        .{ .name = "danger", .fill = .danger_bg, .border = .danger_bg, .ink = .ink_on_accent },
        .{ .name = "link", .fill = .transparent, .border = .transparent, .ink = .accent_fg },
    };
    inline for (looks) |look| {
        if (comptime has_variant(Variant, look.name)) {
            const patches = r.variants.getPtr(@field(Variant, look.name));
            patches.set(
                .root,
                .{ .fill = .{ .core = look.fill }, .border_color = .{ .core = look.border } },
            );
            patches.set(.label, .{ .text_color = .{ .core = look.ink } });
        }
    }
    if (comptime has_variant(Variant, "link")) {
        r.variants.getPtr(@field(Variant, "link")).getPtr(.label).decor = .{ .underline = true };
    }
    r.states.getPtr(.focus_visible).set(
        .root,
        .{ .border = .focus, .border_color = .{ .core = .focus_ring } },
    );
    r.states.getPtr(.selected).set(.root, .{ .border_color = .{ .core = .accent_border } });
    r.states.getPtr(.disabled).set(.root, .{ .opacity = 0.5, .cursor = .not_allowed });
    r.states.getPtr(.loading).set(.root, .{ .opacity = 0.8, .cursor = .default });
    r.compound = comptime button_compound(R, Variant);
    return r;
}

fn button_compound(comptime R: type, comptime Variant: type) []const R.Compound {
    const Hover = struct { name: []const u8, hover: tokens.ColorRole, active: tokens.ColorRole };
    const hovers = [_]Hover{
        .{ .name = "primary", .hover = .accent_bg_hover, .active = .accent_bg_active },
        .{ .name = "secondary", .hover = .neutral_bg_hover, .active = .neutral_bg_active },
        .{ .name = "subtle", .hover = .subtle_bg_hover, .active = .subtle_bg_active },
        .{ .name = "danger", .hover = .danger_bg_hover, .active = .danger_bg },
    };
    var list: [hovers.len * 2]R.Compound = undefined;
    var n: usize = 0;
    for (hovers) |h| {
        if (!has_variant(Variant, h.name)) continue;
        const v = @field(Variant, h.name);
        list[n] = .{
            .variant = v,
            .require_states = .{ .hovered = true },
            .part = .root,
            .patch = .{ .fill = .{ .core = h.hover } },
        };
        list[n + 1] = .{
            .variant = v,
            .require_states = .{ .active = true },
            .part = .root,
            .patch = .{ .fill = .{ .core = h.active } },
        };
        n += 2;
    }
    const final = list[0..n].*;
    return &final;
}

pub fn default_toggle_for(comptime Extra: type) ToggleRecipe(Extra) {
    var r: ToggleRecipe(Extra) = .{};
    r.base.set(.root, .{
        .gap = .control_gap,
        .height = .control,
        .cursor = .pointer,
        .layout = .{ .direction = .row, .align_items = .center },
    });
    r.base.set(.track, .{
        .fill = .{ .core = .toggle_off_bg },
        .border = .thin,
        .border_color = .{ .core = .toggle_off_border },
        .radius = .full,
        .pad_x = .{ .px = 2 },
        .height = .{ .px = 18 },
        .motion = .fade,
        .layout = .{ .direction = .row, .align_items = .center, .justify_content = .flex_start },
    });
    r.base.set(
        .thumb,
        .{
            .fill = .{ .core = .toggle_off_knob },
            .radius = .full,
            .height = .{ .px = 12 },
            .pad_x = .{ .px = 6 },
        },
    );
    r.base.set(.label, .{ .type_role = .control, .text_color = .{ .core = .ink } });
    r.states.getPtr(.checked).set(.track, .{
        .fill = .{ .core = .toggle_on_bg },
        .border_color = .{ .core = .toggle_on_border },
        .layout = .{ .justify_content = .flex_end },
    });
    r.states.getPtr(.checked).set(.thumb, .{ .fill = .{ .core = .toggle_on_knob } });
    r.states.getPtr(.indeterminate).set(.track, .{ .fill = .{ .core = .toggle_on_bg } });
    r.states.getPtr(.focus_visible).set(
        .track,
        .{ .border = .focus, .border_color = .{ .core = .focus_ring } },
    );
    r.states.getPtr(.disabled).set(.root, .{ .opacity = 0.5, .cursor = .not_allowed });
    r.compound = comptime &[_]ToggleRecipe(Extra).Compound{
        .{
            .require_states = .{ .hovered = true },
            .forbid_states = .{ .checked = true },
            .part = .track,
            .patch = .{ .fill = .{ .core = .neutral_bg_hover } },
        },
        .{
            .require_states = .{ .hovered = true, .checked = true },
            .part = .track,
            .patch = .{ .border_color = .{ .core = .border_focus } },
        },
    };
    return r;
}

pub fn default_badge_for(comptime Extra: type, comptime Variant: type) BadgeRecipe(Extra, Variant) {
    var r: BadgeRecipe(Extra, Variant) = .{};
    r.base.set(.root, .{
        .radius = .full,
        .pad_x = .{ .token = .sm },
        .pad_y = .{ .token = .none },
        .height = .auto,
        .layout = .{ .direction = .row, .align_items = .center },
    });
    r.base.set(.label, .{ .type_role = .caption, .text_color = .{ .core = .ink } });
    const Look = struct { name: []const u8, fill: tokens.ColorRole, ink: tokens.ColorRole };
    const looks = [_]Look{
        .{ .name = "neutral", .fill = .neutral_bg, .ink = .ink_muted },
        .{ .name = "accent", .fill = .accent_bg, .ink = .ink_on_accent },
        .{ .name = "success", .fill = .success_bg, .ink = .ink_on_accent },
        .{ .name = "warning", .fill = .warning_bg, .ink = .canvas },
        .{ .name = "danger", .fill = .danger_bg, .ink = .ink_on_accent },
    };
    inline for (looks) |look| {
        if (comptime has_variant(Variant, look.name)) {
            const patches = r.variants.getPtr(@field(Variant, look.name));
            patches.set(.root, .{ .fill = .{ .core = look.fill } });
            patches.set(.label, .{ .text_color = .{ .core = look.ink } });
        }
    }
    r.sizes.getPtr(.lg).set(.label, .{ .type_role = .label });
    return r;
}
pub fn default_hover_card_for(comptime Extra: type) HoverCardRecipe(Extra) {
    var r: HoverCardRecipe(Extra) = .{};
    r.base.set(.trigger, .{
        .type_role = .control,
        .text_color = .{ .core = .accent_fg },
        .height = .auto,
        .cursor = .pointer,
        .layout = .{ .direction = .row, .align_items = .center },
    });
    r.base.set(.surface, .{
        .fill = .{ .core = .surface_raised },
        .text_color = .{ .core = .ink },
        .border = .thin,
        .border_color = .{ .core = .border_default },
        .radius = .md,
        .pad_x = .{ .token = .md },
        .pad_y = .{ .token = .sm },
        .gap = .{ .token = .xs },
        .height = .auto,
        .shadow = .overlay,
        .motion = .fade,
        .type_role = .control,
        .layout = .{ .direction = .column },
    });
    r.base.set(.arrow, .{
        .fill = .{ .core = .surface_raised },
        .height = .{ .px = 6 },
        .pad_x = .{ .px = 6 },
    });
    r.states.getPtr(.focus_visible).set(
        .trigger,
        .{ .border = .focus, .border_color = .{ .core = .focus_ring } },
    );
    r.states.getPtr(.disabled).set(.trigger, .{ .opacity = 0.5, .cursor = .not_allowed });
    return r;
}

pub fn default_combobox_for(comptime Extra: type) ComboboxRecipe(Extra) {
    var r: ComboboxRecipe(Extra) = .{};
    r.base.set(.root, .{ .gap = .{ .token = .xs }, .layout = .{ .direction = .column } });
    r.base.set(.input, .{
        .fill = .{ .core = .surface },
        .text_color = .{ .core = .ink },
        .border = .thin,
        .border_color = .{ .core = .border_default },
        .radius = .control,
        .height = .control,
        .pad_x = .control_pad_x,
        .pad_y = .control_pad_y,
        .type_role = .control,
        .layout = .{ .direction = .row, .align_items = .center },
    });
    r.base.set(.popup, .{
        .fill = .{ .core = .surface_raised },
        .border = .thin,
        .border_color = .{ .core = .border_default },
        .radius = .md,
        .pad_y = .{ .token = .xs },
        .height = .auto,
        .shadow = .overlay,
        .layout = .{ .direction = .column },
    });
    r.base.set(.item, .{
        .text_color = .{ .core = .ink },
        .pad_x = .control_pad_x,
        .height = .control,
        .type_role = .control,
        .cursor = .pointer,
        .layout = .{ .direction = .row, .align_items = .center },
    });
    r.base.set(.empty, .{
        .text_color = .{ .core = .ink_muted },
        .pad_x = .control_pad_x,
        .height = .control,
        .type_role = .control,
        .layout = .{ .direction = .row, .align_items = .center },
    });
    r.states.getPtr(.focus_visible).set(
        .input,
        .{ .border = .focus, .border_color = .{ .core = .focus_ring } },
    );
    r.states.getPtr(.hovered).set(.item, .{ .fill = .{ .core = .subtle_bg_hover } });
    r.states.getPtr(.selected).set(.item, .{
        .fill = .{ .core = .accent_bg },
        .text_color = .{ .core = .ink_on_accent },
    });
    r.states.getPtr(.disabled).set(.item, .{ .opacity = 0.5, .cursor = .not_allowed });
    r.states.getPtr(.disabled).set(.input, .{ .opacity = 0.5, .cursor = .not_allowed });
    r.states.getPtr(.loading).set(.empty, .{ .opacity = 0.7 });
    return r;
}

pub fn default_data_grid_for(comptime Extra: type) DataGridRecipe(Extra) {
    var r: DataGridRecipe(Extra) = .{};
    r.base.set(.root, .{
        .fill = .{ .core = .surface },
        .border = .thin,
        .border_color = .{ .core = .border_default },
        .height = .auto,
        .layout = .{ .direction = .column },
    });
    r.base.set(.header, .{
        .fill = .{ .core = .surface_sunken },
        .height = .control,
        .layout = .{ .direction = .row, .align_items = .center },
    });
    r.base.set(.header_cell, .{
        .text_color = .{ .core = .ink },
        .type_role = .label_strong,
        .pad_x = .{ .token = .sm },
        .height = .control,
        .cursor = .pointer,
        .layout = .{ .direction = .row, .align_items = .center },
    });
    r.base.set(.resize_handle, .{
        .fill = .{ .core = .border_default },
        .height = .control,
        .cursor = .pointer,
    });
    r.base.set(.body, .{ .height = .auto, .layout = .{ .direction = .column } });
    r.base.set(.row, .{ .layout = .{ .direction = .row, .align_items = .center } });
    r.base.set(.cell, .{
        .text_color = .{ .core = .ink },
        .type_role = .control,
        .pad_x = .{ .token = .sm },
        .layout = .{ .direction = .row, .align_items = .center },
    });
    r.states.getPtr(.hovered).set(.header_cell, .{ .fill = .{ .core = .neutral_bg_hover } });
    r.states.getPtr(.hovered).set(.row, .{ .fill = .{ .core = .subtle_bg_hover } });
    r.states.getPtr(.hovered).set(.resize_handle, .{ .fill = .{ .core = .accent_border } });
    r.states.getPtr(.active).set(.resize_handle, .{ .fill = .{ .core = .accent_bg } });
    r.states.getPtr(.selected).set(.row, .{ .fill = .{ .core = .accent_bg } });
    r.states.getPtr(.selected).set(.cell, .{ .text_color = .{ .core = .ink_on_accent } });
    r.states.getPtr(.focus_visible).set(
        .cell,
        .{ .border = .focus, .border_color = .{ .core = .focus_ring } },
    );
    r.states.getPtr(.focus_visible).set(
        .header_cell,
        .{ .border = .focus, .border_color = .{ .core = .focus_ring } },
    );
    return r;
}
pub fn default_dock_for(comptime Extra: type) DockRecipe(Extra) {
    var r: DockRecipe(Extra) = .{};
    r.base.set(.root, .{
        .fill = .{ .core = .surface },
        .border = .thin,
        .border_color = .{ .core = .border_default },
        .layout = .{ .direction = .row },
    });
    r.base.set(.split, .{ .layout = .{ .direction = .row } });
    r.base.set(.divider, .{ .fill = .{ .core = .border_default }, .cursor = .pointer });
    r.base.set(.area, .{ .fill = .{ .core = .surface }, .layout = .{ .direction = .column } });
    r.base.set(.tab_bar, .{
        .fill = .{ .core = .surface_sunken },
        .layout = .{ .direction = .row, .align_items = .center },
    });
    r.base.set(.tab, .{
        .text_color = .{ .core = .ink },
        .type_role = .control,
        .pad_x = .{ .token = .sm },
        .height = .control,
        .cursor = .pointer,
        .layout = .{ .direction = .row, .align_items = .center },
    });
    r.base.set(.zoom, .{
        .text_color = .{ .core = .ink },
        .type_role = .control,
        .pad_x = .{ .token = .sm },
        .height = .control,
        .cursor = .pointer,
        .layout = .{ .direction = .row, .align_items = .center },
    });
    r.base.set(.body, .{ .layout = .{ .direction = .column } });
    r.states.getPtr(.hovered).set(.tab, .{ .fill = .{ .core = .neutral_bg_hover } });
    r.states.getPtr(.hovered).set(.zoom, .{ .fill = .{ .core = .neutral_bg_hover } });
    r.states.getPtr(.hovered).set(.divider, .{ .fill = .{ .core = .accent_border } });
    r.states.getPtr(.active).set(.divider, .{ .fill = .{ .core = .accent_bg } });
    r.states.getPtr(.selected).set(.tab, .{
        .fill = .{ .core = .surface },
        .type_role = .label_strong,
    });
    r.states.getPtr(.focus_visible).set(
        .tab,
        .{ .border = .focus, .border_color = .{ .core = .focus_ring } },
    );
    r.states.getPtr(.focus_visible).set(
        .zoom,
        .{ .border = .focus, .border_color = .{ .core = .focus_ring } },
    );
    return r;
}
pub fn default_code_editor_for(comptime Extra: type) CodeEditorRecipe(Extra) {
    var r: CodeEditorRecipe(Extra) = .{};
    r.base.set(.root, .{
        .fill = .{ .core = .surface },
        .border = .thin,
        .border_color = .{ .core = .border_default },
        .layout = .{ .direction = .column },
    });
    r.base.set(.line, .{ .layout = .{ .direction = .row, .align_items = .center } });
    r.base.set(.gutter, .{
        .fill = .{ .core = .surface_sunken },
        .pad_x = .{ .token = .sm },
        .layout = .{ .direction = .row, .align_items = .center },
    });
    r.base.set(.line_number, .{ .text_color = .{ .core = .ink_muted }, .type_role = .code });
    r.base.set(.diagnostic, .{ .text_color = .{ .core = .ink_muted }, .type_role = .code });
    r.base.set(.content, .{
        .text_color = .{ .core = .ink },
        .type_role = .code,
        .pad_x = .{ .token = .sm },
        .layout = .{ .direction = .row, .align_items = .center },
    });
    r.base.set(.caret, .{ .fill = .{ .core = .accent_bg }, .pad_x = .{ .token = .xxs } });
    r.base.set(.selection, .{
        .fill = .{ .core = .accent_bg },
        .text_color = .{ .core = .accent_fg },
        .type_role = .code,
    });
    r.states.getPtr(.selected).set(.line, .{ .fill = .{ .core = .neutral_bg_hover } });
    r.states.getPtr(.selected).set(.line_number, .{ .text_color = .{ .core = .ink } });
    r.states.getPtr(.focus_visible).set(
        .root,
        .{ .border = .focus, .border_color = .{ .core = .focus_ring } },
    );
    return r;
}

pub fn default_app_menu_bar_for(comptime Extra: type) AppMenuBarRecipe(Extra) {
    var r: AppMenuBarRecipe(Extra) = .{};
    r.base.set(.root, .{
        .fill = .{ .core = .surface_sunken },
        .border = .thin,
        .border_color = .{ .core = .border_default },
        .layout = .{ .direction = .row, .align_items = .center },
    });
    r.base.set(.title, .{
        .text_color = .{ .core = .ink },
        .type_role = .control,
        .pad_x = .{ .token = .sm },
        .height = .control,
        .cursor = .pointer,
        .layout = .{ .direction = .row, .align_items = .center },
    });
    r.base.set(.popup, .{
        .fill = .{ .core = .surface },
        .border = .thin,
        .border_color = .{ .core = .border_default },
        .radius = .sm,
        .shadow = .overlay,
        .layout = .{ .direction = .column },
    });
    r.base.set(.item, .{
        .text_color = .{ .core = .ink },
        .type_role = .control,
        .pad_x = .{ .token = .sm },
        .height = .control,
        .cursor = .pointer,
        .layout = .{ .direction = .row, .align_items = .center },
    });
    r.base.set(.shortcut, .{
        .text_color = .{ .core = .ink_muted },
        .type_role = .caption,
        .pad_x = .{ .token = .md },
    });
    r.base.set(.check, .{ .text_color = .{ .core = .accent_fg }, .type_role = .control });
    r.base.set(.separator, .{ .fill = .{ .core = .border_default }, .pad_y = .{ .token = .xxs } });
    r.states.getPtr(.hovered).set(.title, .{ .fill = .{ .core = .neutral_bg_hover } });
    r.states.getPtr(.selected).set(.title, .{ .fill = .{ .core = .neutral_bg_hover } });
    r.states.getPtr(.open).set(
        .title,
        .{ .fill = .{ .core = .surface }, .type_role = .label_strong },
    );
    r.states.getPtr(.selected).set(.item, .{ .fill = .{ .core = .neutral_bg_hover } });
    r.states.getPtr(.disabled).set(
        .item,
        .{ .text_color = .{ .core = .ink_faint }, .cursor = .default },
    );
    return r;
}

pub fn default_notifications_for(comptime Extra: type) NotificationsRecipe(Extra) {
    var r: NotificationsRecipe(Extra) = .{};
    r.base.set(.root, .{ .layout = .{ .direction = .column } });
    r.base.set(.toast, .{
        .fill = .{ .core = .surface },
        .border = .thin,
        .border_color = .{ .core = .border_default },
        .radius = .sm,
        .shadow = .overlay,
        .pad_x = .{ .token = .md },
        .pad_y = .{ .token = .sm },
        .layout = .{ .direction = .column },
    });
    r.base.set(.title, .{ .text_color = .{ .core = .ink }, .type_role = .label_strong });
    r.base.set(.body, .{ .text_color = .{ .core = .ink_muted }, .type_role = .control });
    r.base.set(.action, .{
        .text_color = .{ .core = .accent_fg },
        .type_role = .control,
        .pad_x = .{ .token = .sm },
        .height = .control,
        .cursor = .pointer,
        .layout = .{ .direction = .row, .align_items = .center },
    });
    r.base.set(.close, .{
        .text_color = .{ .core = .ink_muted },
        .type_role = .control,
        .pad_x = .{ .token = .sm },
        .height = .control,
        .cursor = .pointer,
        .layout = .{ .direction = .row, .align_items = .center },
    });
    r.states.getPtr(.hovered).set(.action, .{ .fill = .{ .core = .neutral_bg_hover } });
    r.states.getPtr(.hovered).set(.close, .{ .fill = .{ .core = .neutral_bg_hover } });
    r.states.getPtr(.focus_visible).set(
        .action,
        .{ .border = .focus, .border_color = .{ .core = .focus_ring } },
    );
    r.states.getPtr(.focus_visible).set(
        .close,
        .{ .border = .focus, .border_color = .{ .core = .focus_ring } },
    );
    return r;
}
