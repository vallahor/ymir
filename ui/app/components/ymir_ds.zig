//! YmirDS: Ymir's design system on Titan (L4). Targino-aligned semantic colors, three status
//! color roles, a quiet button variant, status badge variants and the `status_card` recipe.
//! It imports `std` and `titan` only (`zig build layer_check`).

const std = @import("std");
const titan = @import("titan");

const tokens = titan.tokens;

pub const YmirDS = struct {
    pub const ExtraColorRole = enum(u8) { status_ok, status_warn, status_failed };
    pub const ButtonVariant = enum(u8) { primary, secondary, subtle, danger, quiet };
    pub const BadgeVariant = enum(u8) { neutral, ok, warn, failed };
    pub const default_button_variant: ButtonVariant = .secondary;
    pub const theme_extension_namespace = "ymir";

    pub const StatusCardVariant = enum(u8) { standard, attention };
    pub const StatusCardPart = enum(u8) { root, header, title, actions };
    pub const StatusCardRecipe = titan.Recipe(
        ExtraColorRole,
        StatusCardVariant,
        tokens.ControlSize,
        StatusCardPart,
    );
    pub const ActionRowVariant = enum(u8) { standard, compact };
    pub const ActionRowPart = enum(u8) { root, body, title, subtitle, trailing };
    pub const ActionRowRecipe = titan.Recipe(
        ExtraColorRole,
        ActionRowVariant,
        tokens.ControlSize,
        ActionRowPart,
    );

    pub fn derive_extra_colors(core: *const tokens.CompiledTheme) std.EnumArray(
        ExtraColorRole,
        tokens.Rgba,
    ) {
        return .init(.{
            .status_ok = core.color(.success_fg),
            .status_warn = core.color(.warning_fg),
            .status_failed = core.color(.danger_fg),
        });
    }

    pub fn button_recipe() titan.recipes.ButtonRecipe(ExtraColorRole, ButtonVariant) {
        var r = titan.recipes.default_button_for(ExtraColorRole, ButtonVariant);
        const quiet = r.variants.getPtr(.quiet);
        quiet.set(.root, .{
            .fill = .{ .core = .transparent },
            .border_color = .{ .core = .transparent },
        });
        quiet.set(.label, .{ .text_color = .{ .core = .ink_muted } });
        return r;
    }

    pub fn badge_recipe() titan.recipes.BadgeRecipe(ExtraColorRole, BadgeVariant) {
        var r = titan.recipes.default_badge_for(ExtraColorRole, BadgeVariant);
        const looks = [_]struct { variant: BadgeVariant, role: ExtraColorRole }{
            .{ .variant = .ok, .role = .status_ok },
            .{ .variant = .warn, .role = .status_warn },
            .{ .variant = .failed, .role = .status_failed },
        };
        for (looks) |look| {
            const patches = r.variants.getPtr(look.variant);
            patches.set(.root, .{ .fill = .{ .extra = look.role } });
            patches.set(.label, .{ .text_color = .{ .core = .canvas } });
        }
        return r;
    }

    pub const CustomRecipes = struct {
        pub fn status_card() StatusCardRecipe {
            var r: StatusCardRecipe = .{};
            r.base.set(.root, .{
                .fill = .{ .core = .surface_raised },
                .border = .thin,
                .border_color = .{ .core = .border_default },
                .radius = .lg,
                .pad_x = .{ .token = .md },
                .pad_y = .{ .token = .md },
                .gap = .{ .token = .sm },
                .layout = .{ .direction = .column },
            });
            r.base.set(.header, .{
                .gap = .{ .token = .sm },
                .layout = .{ .direction = .row, .align_items = .center },
            });
            r.base.set(.title, .{ .type_role = .label_strong, .text_color = .{ .core = .ink } });
            r.base.set(.actions, .{ .gap = .{ .token = .sm }, .layout = .{ .direction = .row } });
            r.variants.getPtr(.attention).set(.root, .{
                .border_color = .{ .extra = .status_warn },
            });
            return r;
        }
        pub fn action_row() ActionRowRecipe {
            var r: ActionRowRecipe = .{};
            r.base.set(.root, .{
                .fill = .{ .core = .surface },
                .border = .thin,
                .border_color = .{ .core = .border_default },
                .radius = .md,
                .pad_x = .{ .token = .md },
                .pad_y = .{ .token = .sm },
                .gap = .{ .token = .sm },
                .layout = .{ .direction = .row, .align_items = .center },
            });
            r.base.set(.body, .{
                .gap = .{ .token = .xs },
                .layout = .{ .direction = .column },
            });
            r.base.set(.title, .{ .type_role = .label_strong, .text_color = .{ .core = .ink } });
            r.base.set(.subtitle, .{
                .type_role = .caption,
                .text_color = .{ .core = .ink_muted },
            });
            r.base.set(.trailing, .{
                .gap = .{ .token = .xs },
                .layout = .{ .direction = .row, .align_items = .center },
            });
            r.variants.getPtr(.compact).set(.root, .{
                .pad_x = .{ .token = .sm },
                .pad_y = .{ .token = .xs },
                .radius = .sm,
            });
            return r;
        }
    };
};

/// The controls of Ymir's design system.
pub const Ymir = titan.With(YmirDS);

fn literal(hex: u24) tokens.ColorValue {
    return .{ .literal = tokens.rgb(hex) };
}

/// The Ymir theme source: Titan defaults with the dark roles set to Targino (the owner's Zed
/// theme "Targino Dark Theme", as `ui/ymui/themes.zig` names each key).
pub fn targino_source() Ymir.ThemeSource {
    var source: Ymir.ThemeSource = .{};
    const dark = source.core.colors.getPtr(.dark);
    dark.set(.canvas, literal(0x121112)); // zed background
    dark.set(.surface, literal(0x121112)); // zed panel.background
    dark.set(.surface_raised, literal(0x191319)); // zed elevated_surface.background
    dark.set(.border_default, literal(0x382536)); // zed border
    dark.set(.border_focus, literal(0x715569)); // zed panel.focused_border
    dark.set(.ink, literal(0xa98d92)); // zed text
    dark.set(.ink_muted, literal(0x7e706c)); // zed text.muted
    dark.set(.ink_faint, literal(0x5d595d)); // zed text.disabled
    dark.set(.accent_fg, literal(0x995464)); // zed text.accent
    dark.set(.subtle_bg_hover, literal(0x20151f)); // zed element.hover
    dark.set(.danger_fg, literal(0xd98592));
    dark.set(.success_fg, literal(0x82af5f));
    dark.set(.warning_fg, literal(0xaf7c55));
    return source;
}
/// Compiles Ymir's Targino theme for `env` (GUI pixel or TUI cell units).
pub fn compile_targino(env: tokens.ThemeEnv) Ymir.Theme.CompileError!Ymir.Theme {
    const source = targino_source();
    return .compile(&source, env);
}

test "ymir_ds: Targino roles and status colors resolve in both units" {
    const source = targino_source();
    for ([_]tokens.Unit{ .pixel, .cell }) |unit| {
        const theme = try Ymir.Theme.compile(&source, .{ .unit = unit });
        try std.testing.expect(tokens.rgba_eql(tokens.rgb(0x121112), theme.core.color(.canvas)));
        try std.testing.expect(tokens.rgba_eql(
            tokens.rgb(0x82af5f),
            theme.extra_colors.get(.status_ok),
        ));
        try std.testing.expect(tokens.rgba_eql(
            tokens.rgb(0xaf7c55),
            theme.extra_colors.get(.status_warn),
        ));
        const badge = theme.badge.resolve(
            &theme.recipes.badge,
            &theme.core,
            &theme.extra_colors,
            .failed,
            .sm,
            .{},
            .root,
            null,
        );
        try std.testing.expect(tokens.rgba_eql(theme.extra_colors.get(.status_failed), badge.fill));
    }
    try std.testing.expectEqual(.secondary, Ymir.DesignSpec.default_button_variant);
}
