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
        const Look = struct {
            variant: BadgeVariant,
            fill: tokens.ColorRole,
            ink: tokens.ColorRole,
        };
        const looks = [_]Look{
            .{ .variant = .ok, .fill = .badge_success_bg, .ink = .badge_success_fg },
            .{ .variant = .warn, .fill = .badge_warn_bg, .ink = .badge_warn_fg },
            .{ .variant = .failed, .fill = .badge_danger_bg, .ink = .badge_danger_fg },
        };
        for (looks) |look| {
            const patches = r.variants.getPtr(look.variant);
            patches.set(.root, .{ .fill = .{ .core = look.fill } });
            patches.set(.label, .{ .text_color = .{ .core = look.ink } });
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
    };
};

/// The controls of Ymir's design system.
pub const Ymir = titan.With(YmirDS);

/// The Ymir theme source: the Targino tokens of `ui/ymui/themes.zig`, paired with Ymir Light.
pub fn targino_source() Ymir.ThemeSource {
    return .{ .core = tokens.targino_dark_source() };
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
        try std.testing.expect(tokens.rgba_eql(theme.core.color(.badge_danger_bg), badge.fill));
        const curated = titan.themes.canonical_tokens(.targino);
        try std.testing.expectEqual(curated.raised, theme.core.color(.surface_raised));
        try std.testing.expectEqual(curated.faint, theme.core.color(.ink_faint));
        try std.testing.expectEqual(curated.danger, theme.extra_colors.get(.status_failed));
    }
    try std.testing.expectEqual(.secondary, Ymir.DesignSpec.default_button_variant);
}
