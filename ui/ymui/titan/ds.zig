//! Design systems: a comptime spec, its compiled theme and the typed context of its controls.
//!
//! A design system is a plain struct type `DS`. `With(DS)` checks it (`validate_design_system`),
//! fills every omitted declaration from `DefaultDesignSystem` (`DesignSystemSpec`) and returns
//! the controls bound to it. The variant enums, the extra color roles and the custom recipe ids
//! stay Zig enums, so a name the design system lacks is a compile error, not a fallback.

const std = @import("std");
const ymui = @import("ymui");
const tokens = @import("tokens/tokens.zig");
const recipe = @import("recipe.zig");
const recipes = @import("recipes.zig");
const catalog = @import("controls/catalog.zig");
const state = @import("state.zig");
const scope = @import("scope.zig");
const parts = @import("parts.zig");
const core_file = @import("core.zig");
const inspector = @import("inspector.zig");
const button_file = @import("controls/button.zig");
const toggle_file = @import("controls/toggle.zig");
const badge_file = @import("controls/badge.zig");

pub const Error = parts.Error;
/// The extra color roles of a design system that adds none.
pub const NoExtraColor = enum(u8) { none };
const Rgba = tokens.Rgba;
const ControlSize = tokens.ControlSize;

/// The design system of `titan.ui`: the default variants and the default recipes.
pub const DefaultDesignSystem = struct {
    pub const default_button_variant: catalog.ButtonVariant = .secondary;
    pub const default_control_size: ControlSize = .md;
};

/// Checks the declarations of `DS` with a clear message per fault.
pub fn validate_design_system(comptime DS: type) void {
    comptime {
        if (@typeInfo(DS) != .@"struct") @compileError("titan: a design system is a struct type");
        if (@hasDecl(DS, "ExtraColorRole")) {
            const info = @typeInfo(DS.ExtraColorRole);
            if (info != .@"enum") @compileError("titan: ExtraColorRole must be an enum");
            if (info.@"enum".field_names.len > 0 and !@hasDecl(DS, "derive_extra_colors")) {
                @compileError("titan: a design system with ExtraColorRole needs " ++
                    "derive_extra_colors");
            }
        }
        const Variant = if (@hasDecl(DS, "ButtonVariant"))
            DS.ButtonVariant
        else
            catalog.ButtonVariant;
        if (@typeInfo(Variant) != .@"enum") @compileError("titan: ButtonVariant must be an enum");
        if (@hasDecl(DS, "BadgeVariant") and @typeInfo(DS.BadgeVariant) != .@"enum") {
            @compileError("titan: BadgeVariant must be an enum");
        }
        if (@hasDecl(DS, "ButtonVariant") and !@hasDecl(DS, "default_button_variant")) {
            @compileError("titan: a design system with ButtonVariant needs default_button_variant");
        }
        const has_default = @hasDecl(DS, "default_button_variant");
        if (has_default and @TypeOf(DS.default_button_variant) != Variant) {
            @compileError("titan: default_button_variant must be a " ++ @typeName(Variant));
        }
        if (@hasDecl(DS, "CustomRecipes")) {
            for (@typeInfo(DS.CustomRecipes).@"struct".decl_names) |name| {
                const R = @typeInfo(@TypeOf(@field(DS.CustomRecipes, name))).@"fn".return_type.?;
                if (!@hasDecl(R, "is_titan_recipe")) {
                    @compileError("titan: CustomRecipes." ++ name ++ " must return a titan.Recipe");
                }
            }
        }
    }
}

pub fn DesignSystemSpec(comptime DS: type) type {
    return struct {
        pub const DesignSystem = DS;
        pub const ExtraColorRole = if (@hasDecl(DS, "ExtraColorRole"))
            DS.ExtraColorRole
        else
            NoExtraColor;
        pub const ButtonVariant = if (@hasDecl(DS, "ButtonVariant"))
            DS.ButtonVariant
        else
            catalog.ButtonVariant;
        pub const BadgeVariant = if (@hasDecl(DS, "BadgeVariant"))
            DS.BadgeVariant
        else
            catalog.BadgeVariant;
        const has_default_variant = @hasDecl(DS, "default_button_variant");
        pub const default_button_variant: ButtonVariant = if (has_default_variant)
            DS.default_button_variant
        else
            DefaultDesignSystem.default_button_variant;
        pub const default_control_size: ControlSize = if (@hasDecl(DS, "default_control_size"))
            DS.default_control_size
        else
            DefaultDesignSystem.default_control_size;
        pub const theme_extension_namespace: []const u8 = if (@hasDecl(
            DS,
            "theme_extension_namespace",
        ))
            DS.theme_extension_namespace
        else
            "";
        pub const CustomRecipes = if (@hasDecl(DS, "CustomRecipes"))
            DS.CustomRecipes
        else
            struct {};

        pub const ButtonRecipe = recipes.ButtonRecipe(ExtraColorRole, ButtonVariant);
        pub const ToggleRecipe = recipes.ToggleRecipe(ExtraColorRole);
        pub const BadgeRecipe = recipes.BadgeRecipe(ExtraColorRole, BadgeVariant);

        pub fn button_recipe() ButtonRecipe {
            if (@hasDecl(DS, "button_recipe")) return DS.button_recipe();
            return recipes.default_button_for(ExtraColorRole, ButtonVariant);
        }

        pub fn toggle_recipe() ToggleRecipe {
            if (@hasDecl(DS, "toggle_recipe")) return DS.toggle_recipe();
            return recipes.default_toggle_for(ExtraColorRole);
        }

        pub fn badge_recipe() BadgeRecipe {
            if (@hasDecl(DS, "badge_recipe")) return DS.badge_recipe();
            return recipes.default_badge_for(ExtraColorRole, BadgeVariant);
        }

        pub fn derive_extra_colors(core: *const tokens.CompiledTheme) std.EnumArray(
            ExtraColorRole,
            Rgba,
        ) {
            if (!@hasDecl(DS, "ExtraColorRole")) return .initFill(core.color(.transparent));
            return DS.derive_extra_colors(core);
        }
    };
}

/// The ids of the custom recipes of `Spec`, one per declaration of `Spec.CustomRecipes`.
pub fn ComponentId(comptime Spec: type) type {
    const names = @typeInfo(Spec.CustomRecipes).@"struct".decl_names;
    var values: [names.len]u8 = undefined;
    for (&values, 0..) |*v, i| v.* = i;
    return @Enum(u8, .exhaustive, names, &values);
}

fn CustomRecipeOf(comptime Spec: type, comptime name: []const u8) type {
    return @typeInfo(@TypeOf(@field(Spec.CustomRecipes, name))).@"fn".return_type.?;
}

/// A struct with one field per custom recipe; `table` picks the recipe or its baked table.
fn CustomStruct(comptime Spec: type, comptime table: bool) type {
    const names = @typeInfo(Spec.CustomRecipes).@"struct".decl_names;
    var types: [names.len]type = undefined;
    for (names, &types) |name, *t| {
        const R = CustomRecipeOf(Spec, name);
        t.* = if (table) recipe.BakedRecipeTable(R) else R;
    }
    return @Struct(.auto, null, names, &types, &@splat(.{}));
}

/// The editable data of a design-system theme: the core source, the extension colors and every
/// recipe. A theme file changes it; `CompiledTheme(Spec).compile_into` reads it.
pub fn ThemeBundle(comptime Spec: type) type {
    const Extra = Spec.ExtraColorRole;
    return struct {
        core: tokens.ThemeSource = .{},
        extra_colors: std.EnumArray(tokens.ThemeMode, std.EnumArray(Extra, ?tokens.ColorValue)) =
            .initFill(.initFill(null)),
        button: Spec.ButtonRecipe = Spec.button_recipe(),
        toggle: Spec.ToggleRecipe = Spec.toggle_recipe(),
        badge: Spec.BadgeRecipe = Spec.badge_recipe(),
        custom: CustomStruct(Spec, false) = default_custom(Spec),
    };
}

fn default_custom(comptime Spec: type) CustomStruct(Spec, false) {
    var out: CustomStruct(Spec, false) = undefined;
    inline for (@typeInfo(Spec.CustomRecipes).@"struct".decl_names) |name| {
        @field(out, name) = @field(Spec.CustomRecipes, name)();
    }
    return out;
}

/// A design-system theme compiled for one environment: every recipe baked into flat tables.
pub fn CompiledTheme(comptime Spec: type) type {
    const Extra = Spec.ExtraColorRole;
    const Bundle = ThemeBundle(Spec);
    return struct {
        core: tokens.CompiledTheme,
        extra_colors: std.EnumArray(Extra, Rgba),
        recipes: Bundle,
        button: recipe.BakedRecipeTable(Spec.ButtonRecipe),
        toggle: recipe.BakedRecipeTable(Spec.ToggleRecipe),
        badge: recipe.BakedRecipeTable(Spec.BadgeRecipe),
        custom: CustomStruct(Spec, true),

        const Theme = @This();
        pub const CompileError = tokens.ResolveError;

        pub fn compile_into(
            theme: *Theme,
            source: *const Bundle,
            env: tokens.ThemeEnv,
        ) CompileError!void {
            theme.core = try .compile(&source.core, env);
            theme.extra_colors = Spec.derive_extra_colors(&theme.core);
            const mode_colors = source.core.colors.getPtrConst(env.mode);
            const palette = &source.core.primitives.palette;
            for (std.enums.values(Extra)) |role| {
                if (source.extra_colors.getPtrConst(env.mode).get(role)) |value| {
                    theme.extra_colors.set(
                        role,
                        try tokens.resolve_value(mode_colors, palette, value),
                    );
                }
            }
            theme.recipes = source.*;
            theme.button.bake(&theme.recipes.button, &theme.core, &theme.extra_colors);
            theme.toggle.bake(&theme.recipes.toggle, &theme.core, &theme.extra_colors);
            theme.badge.bake(&theme.recipes.badge, &theme.core, &theme.extra_colors);
            inline for (@typeInfo(Spec.CustomRecipes).@"struct".decl_names) |name| {
                @field(theme.custom, name).bake(
                    &@field(theme.recipes.custom, name),
                    &theme.core,
                    &theme.extra_colors,
                );
            }
        }

        pub fn compile(source: *const Bundle, env: tokens.ThemeEnv) CompileError!Theme {
            var theme: Theme = undefined;
            try compile_into(&theme, source, env);
            return theme;
        }
    };
}

/// Scoped overrides of one design system.
pub fn Overrides(comptime Spec: type) type {
    return struct {
        density: ?tokens.Density = null,
        size: ?ControlSize = null,
        disabled: ?bool = null,
        button_variant: ?Spec.ButtonVariant = null,
        text_style: scope.TextStyleOverride = .{},
    };
}

/// The context of the controls of `Spec`: the non-generic core context and the active theme.
pub fn DsContext(comptime Spec: type) type {
    const Theme = CompiledTheme(Spec);
    const Extra = Spec.ExtraColorRole;
    return struct {
        core: *core_file.CoreContext,
        theme: *const Theme,

        const Cx = @This();
        pub const DesignSpec = Spec;
        pub fn ds_id() state.TypeId {
            return state.type_id(Spec);
        }

        pub fn use_state(cx: *Cx, comptime T: type, initial: T) Error!*T {
            return cx.core.use_state(T, initial);
        }

        pub fn use_keyed_state(cx: *Cx, comptime T: type, tag: u32, initial: T) Error!*T {
            return cx.core.state_at(T, cx.core.current_element(), tag, initial);
        }

        pub fn push_overrides(cx: *Cx, overrides: Overrides(Spec)) Error!scope.Guard {
            const variant_index: ?u16 = if (overrides.button_variant) |v|
                @intCast(std.enums.EnumIndexer(Spec.ButtonVariant).indexOf(v))
            else
                null;
            return cx.core.runtime.scope.push(.{
                .density = overrides.density,
                .default_size = overrides.size,
                .disabled = overrides.disabled,
                .text_style = overrides.text_style,
                .ds = if (variant_index != null) .{
                    .ds_id = ds_id(),
                    .default_variant = variant_index,
                } else null,
            });
        }

        pub fn pop_overrides(cx: *Cx, guard: scope.Guard) void {
            cx.core.runtime.scope.pop(guard);
        }

        pub fn default_button_variant(cx: *const Cx) Spec.ButtonVariant {
            const scoped = cx.core.runtime.scope.default_variant(ds_id());
            const index = scoped orelse return Spec.default_button_variant;
            return std.enums.EnumIndexer(Spec.ButtonVariant).keyForIndex(index);
        }

        pub fn control_size(cx: *const Cx, wanted: ?ControlSize) ControlSize {
            const scoped = cx.core.runtime.scope.default_size();
            return wanted orelse scoped orelse Spec.default_control_size;
        }

        pub fn scope_disabled(cx: *const Cx) bool {
            return cx.core.runtime.scope.disabled();
        }

        pub fn extra_color(cx: *const Cx, role: Extra) Rgba {
            return cx.theme.extra_colors.get(role);
        }

        /// Resolves one part of a built-in or custom recipe and counts the lookup.
        pub fn resolve(
            cx: *Cx,
            comptime R: type,
            table: *const recipe.BakedRecipeTable(R),
            source: *const R,
            variant: R.VariantEnum,
            size: ControlSize,
            interaction: recipe.InteractionState,
            part: R.PartEnum,
            caller: ?*const R.Patch,
        ) recipe.ResolvedStyle {
            const start = cx.core.timer_start();
            const style = table.resolve(
                source,
                &cx.theme.core,
                &cx.theme.extra_colors,
                variant,
                size,
                interaction,
                part,
                caller,
            );
            cx.core.timer_stop(start, caller != null);
            return style;
        }

        /// Resolves a part of the custom recipe `id`.
        pub fn resolve_custom(
            cx: *Cx,
            comptime id: ComponentId(Spec),
            variant: CustomRecipeOf(Spec, @tagName(id)).VariantEnum,
            size: ControlSize,
            interaction: recipe.InteractionState,
            part: CustomRecipeOf(Spec, @tagName(id)).PartEnum,
            caller: ?*const CustomRecipeOf(Spec, @tagName(id)).Patch,
        ) recipe.ResolvedStyle {
            const R = CustomRecipeOf(Spec, @tagName(id));
            return cx.resolve(
                R,
                &@field(cx.theme.custom, @tagName(id)),
                &@field(cx.theme.recipes.custom, @tagName(id)),
                variant,
                size,
                interaction,
                part,
                caller,
            );
        }

        /// Records where one part of a control got its look.
        pub fn record(
            cx: *Cx,
            element_id: ymui.Id,
            component: []const u8,
            variant: []const u8,
            size: ControlSize,
            interaction: recipe.InteractionState,
            part: []const u8,
            style: *const recipe.ResolvedStyle,
        ) void {
            const p = &style.provenance;
            cx.core.record(.{
                .element_id = element_id,
                .component = component,
                .variant = variant,
                .size = size,
                .state = interaction,
                .part = part,
                .fill_token = inspector.token_name(Extra, p.fill),
                .text_token = inspector.token_name(Extra, p.text),
                .border_token = inspector.token_name(Extra, p.border),
                .radius_token = p.radius,
                .fill = style.fill,
            });
        }
    };
}

/// The controls and types of the design system `DS`.
pub fn With(comptime DS: type) type {
    comptime validate_design_system(DS);
    const Spec = DesignSystemSpec(DS);
    return struct {
        pub const DesignSystem = DS;
        pub const DesignSpec = Spec;
        pub const Theme = CompiledTheme(Spec);
        pub const ThemeSource = ThemeBundle(Spec);
        pub const ThemeRegistry = scope.ThemeRegistry(Theme, ThemeSource);
        pub const ScopeOverrides = Overrides(Spec);
        pub const Context = DsContext(Spec);
        pub const StylePatch = recipe.StylePatch(Spec.ExtraColorRole);
        pub const CustomId = ComponentId(Spec);

        pub fn PartOverrides(comptime Part: type) type {
            return parts.PartOverrides(Spec.ExtraColorRole, Part);
        }

        pub fn PartSlots(comptime Part: type) type {
            return parts.PartSlots(Context, Part);
        }

        pub const Button = button_file.Button(Spec);
        pub const Toggle = toggle_file.Toggle(Spec);
        pub const Badge = badge_file.Badge(Spec);

        pub fn context(core: *core_file.CoreContext, theme: *const Theme) Context {
            return .{ .core = core, .theme = theme };
        }
    };
}

test "titan: design system spec fills defaults and keeps custom enums" {
    const Plain = With(struct {});
    try std.testing.expect(Plain.DesignSpec.ButtonVariant == catalog.ButtonVariant);
    try std.testing.expectEqual(
        catalog.ButtonVariant.secondary,
        Plain.DesignSpec.default_button_variant,
    );
    const theme = try Plain.Theme.compile(&.{}, .{});
    const style = theme.button.resolve(
        &theme.recipes.button,
        &theme.core,
        &theme.extra_colors,
        .primary,
        .md,
        .{},
        .root,
        null,
    );
    try std.testing.expect(tokens.rgba_eql(theme.core.color(.accent_bg), style.fill));
}
