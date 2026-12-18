//! Design systems: a comptime spec, its compiled theme and the typed context of its controls.
//!
//! A design system is a plain struct type `DS`. `With(DS)` checks it (`validate_design_system`),
//! fills every omitted declaration from `DefaultDesignSystem` (`DesignSystemSpec`) and returns
//! the controls bound to it. The variant enums, the extra color roles and the custom recipe ids
//! stay Zig enums, so a name the design system lacks is a compile error, not a fallback.

const std = @import("std");
const ymui = @import("ymui");
const tokens = @import("tokens/tokens.zig");
const loader = @import("tokens/loader.zig");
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
const hover_card_file = @import("overlays/hover_card.zig");
const combobox_file = @import("controls/combobox.zig");
const data_grid_file = @import("containers/data_grid.zig");
const dock_file = @import("shell/dock.zig");
const code_editor_file = @import("content/code_editor.zig");
const app_menu_bar_file = @import("overlays/app_menu_bar.zig");
const notifications_file = @import("overlays/notifications.zig");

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
        pub const HoverCardRecipe = recipes.HoverCardRecipe(ExtraColorRole);
        pub const ComboboxRecipe = recipes.ComboboxRecipe(ExtraColorRole);
        pub const DataGridRecipe = recipes.DataGridRecipe(ExtraColorRole);
        pub const DockRecipe = recipes.DockRecipe(ExtraColorRole);
        pub const CodeEditorRecipe = recipes.CodeEditorRecipe(ExtraColorRole);
        pub const AppMenuBarRecipe = recipes.AppMenuBarRecipe(ExtraColorRole);
        pub const NotificationsRecipe = recipes.NotificationsRecipe(ExtraColorRole);

        pub fn code_editor_recipe() CodeEditorRecipe {
            if (@hasDecl(DS, "code_editor_recipe")) return DS.code_editor_recipe();
            return recipes.default_code_editor_for(ExtraColorRole);
        }

        pub fn app_menu_bar_recipe() AppMenuBarRecipe {
            if (@hasDecl(DS, "app_menu_bar_recipe")) return DS.app_menu_bar_recipe();
            return recipes.default_app_menu_bar_for(ExtraColorRole);
        }

        pub fn notifications_recipe() NotificationsRecipe {
            if (@hasDecl(DS, "notifications_recipe")) return DS.notifications_recipe();
            return recipes.default_notifications_for(ExtraColorRole);
        }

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
        pub fn hover_card_recipe() HoverCardRecipe {
            if (@hasDecl(DS, "hover_card_recipe")) return DS.hover_card_recipe();
            return recipes.default_hover_card_for(ExtraColorRole);
        }

        pub fn combobox_recipe() ComboboxRecipe {
            if (@hasDecl(DS, "combobox_recipe")) return DS.combobox_recipe();
            return recipes.default_combobox_for(ExtraColorRole);
        }

        pub fn data_grid_recipe() DataGridRecipe {
            if (@hasDecl(DS, "data_grid_recipe")) return DS.data_grid_recipe();
            return recipes.default_data_grid_for(ExtraColorRole);
        }
        pub fn dock_recipe() DockRecipe {
            if (@hasDecl(DS, "dock_recipe")) return DS.dock_recipe();
            return recipes.default_dock_for(ExtraColorRole);
        }

        pub fn derive_extra_colors(core: *const tokens.CompiledTheme) std.EnumArray(
            ExtraColorRole,
            Rgba,
        ) {
            if (!@hasDecl(DS, "ExtraColorRole") or
                @typeInfo(ExtraColorRole).@"enum".field_names.len == 0)
            {
                return .initFill(core.color(.transparent));
            }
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
        hover_card: Spec.HoverCardRecipe = Spec.hover_card_recipe(),
        combobox: Spec.ComboboxRecipe = Spec.combobox_recipe(),
        data_grid: Spec.DataGridRecipe = Spec.data_grid_recipe(),
        dock: Spec.DockRecipe = Spec.dock_recipe(),
        code_editor: Spec.CodeEditorRecipe = Spec.code_editor_recipe(),
        app_menu_bar: Spec.AppMenuBarRecipe = Spec.app_menu_bar_recipe(),
        notifications: Spec.NotificationsRecipe = Spec.notifications_recipe(),
        custom: CustomStruct(Spec, false) = default_custom(Spec),
        const Bundle = @This();
        pub const LoadError = loader.ParseError || loader.DecodeError || tokens.ResolveError;

        /// Applies every entry of a theme file: core tokens, `recipes.<button|toggle|badge>...`,
        /// `extensions.<ns>.colors.<mode>.<role>` and `extensions.<ns>.recipes.<custom>...`.
        /// On any error `bundle` is unchanged and `diag` names the entry.
        pub fn load(
            bundle: *Bundle,
            arena: std.mem.Allocator,
            format: loader.Format,
            bytes: []const u8,
            diag: *loader.Diagnostics,
        ) LoadError!void {
            const entries = try loader.parse_entries(arena, format, bytes, diag);
            var candidate = bundle.*;
            for (entries, 0..) |*entry, i| {
                candidate.apply_entry(entry.path(), entry.value) catch |err| {
                    diag.set(loader.reason_of(err), @intCast(i), entry.segments[0]);
                    return err;
                };
            }
            try candidate.validate(diag);
            bundle.* = candidate;
        }

        fn apply_entry(
            bundle: *Bundle,
            path: []const []const u8,
            value: loader.Value,
        ) loader.DecodeError!void {
            if (try loader.apply_core(&bundle.core, path, value)) return;
            const section = std.meta.stringToEnum(loader.Section, path[0]) orelse
                return error.UnknownSection;
            switch (section) {
                .recipes => {
                    if (path.len < 2) return error.PathTooShort;
                    const Builtin = enum {
                        button,
                        toggle,
                        badge,
                        hover_card,
                        combobox,
                        data_grid,
                        dock,
                        code_editor,
                        app_menu_bar,
                        notifications,
                    };
                    const rest = path[2..];
                    switch (try loader.name_of(Builtin, path[1])) {
                        .button => try loader.apply_recipe(
                            Spec.ButtonRecipe,
                            &bundle.button,
                            rest,
                            value,
                        ),
                        .toggle => try loader.apply_recipe(
                            Spec.ToggleRecipe,
                            &bundle.toggle,
                            rest,
                            value,
                        ),
                        .badge => try loader.apply_recipe(
                            Spec.BadgeRecipe,
                            &bundle.badge,
                            rest,
                            value,
                        ),
                        .hover_card => try loader.apply_recipe(
                            Spec.HoverCardRecipe,
                            &bundle.hover_card,
                            rest,
                            value,
                        ),
                        .combobox => try loader.apply_recipe(
                            Spec.ComboboxRecipe,
                            &bundle.combobox,
                            rest,
                            value,
                        ),
                        .data_grid => try loader.apply_recipe(
                            Spec.DataGridRecipe,
                            &bundle.data_grid,
                            rest,
                            value,
                        ),
                        .dock => try loader.apply_recipe(
                            Spec.DockRecipe,
                            &bundle.dock,
                            rest,
                            value,
                        ),
                        .code_editor => try loader.apply_recipe(
                            Spec.CodeEditorRecipe,
                            &bundle.code_editor,
                            rest,
                            value,
                        ),
                        .app_menu_bar => try loader.apply_recipe(
                            Spec.AppMenuBarRecipe,
                            &bundle.app_menu_bar,
                            rest,
                            value,
                        ),
                        .notifications => try loader.apply_recipe(
                            Spec.NotificationsRecipe,
                            &bundle.notifications,
                            rest,
                            value,
                        ),
                    }
                },
                .extensions => {
                    if (path.len < 3) return error.PathTooShort;
                    const namespace = Spec.theme_extension_namespace;
                    // Shared theme files may carry blocks for other design systems; ignore
                    // foreign namespaces cleanly (docs/design/titan-design-system.md §2.4).
                    if (namespace.len == 0 or !std.mem.eql(u8, path[1], namespace)) {
                        return;
                    }
                    const Kind = enum { colors, recipes };
                    switch (try loader.name_of(Kind, path[2])) {
                        .colors => try loader.apply_extra_color(
                            Extra,
                            &bundle.extra_colors,
                            path[3..],
                            value,
                        ),
                        .recipes => {
                            if (path.len < 4) return error.PathTooShort;
                            try bundle.apply_custom(path[3], path[4..], value);
                        },
                    }
                },
                else => return error.UnknownSection,
            }
        }

        fn apply_custom(
            bundle: *Bundle,
            name: []const u8,
            rest: []const []const u8,
            value: loader.Value,
        ) loader.DecodeError!void {
            const names = @typeInfo(Spec.CustomRecipes).@"struct".decl_names;
            if (comptime names.len == 0) return error.UnknownName;
            switch (try loader.name_of(ComponentId(Spec), name)) {
                inline else => |id| try loader.apply_recipe(
                    CustomRecipeOf(Spec, @tagName(id)),
                    &@field(bundle.custom, @tagName(id)),
                    rest,
                    value,
                ),
            }
        }

        /// Resolves both modes once, so an alias cycle is a load error, not a frame error.
        fn validate(bundle: *const Bundle, diag: *loader.Diagnostics) tokens.ResolveError!void {
            try loader.validate(&bundle.core, diag);
            const palette = &bundle.core.primitives.palette;
            for (std.enums.values(tokens.ThemeMode)) |mode| {
                const mode_colors = bundle.core.colors.getPtrConst(mode);
                for (std.enums.values(Extra)) |role| {
                    const value = bundle.extra_colors.getPtrConst(mode).get(role) orelse continue;
                    _ = tokens.resolve_value(mode_colors, palette, value) catch |err| {
                        diag.set(.alias_cycle, 0, @tagName(role));
                        return err;
                    };
                }
            }
        }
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
        hover_card: recipe.BakedRecipeTable(Spec.HoverCardRecipe),
        combobox: recipe.BakedRecipeTable(Spec.ComboboxRecipe),
        data_grid: recipe.BakedRecipeTable(Spec.DataGridRecipe),
        dock: recipe.BakedRecipeTable(Spec.DockRecipe),
        code_editor: recipe.BakedRecipeTable(Spec.CodeEditorRecipe),
        app_menu_bar: recipe.BakedRecipeTable(Spec.AppMenuBarRecipe),
        notifications: recipe.BakedRecipeTable(Spec.NotificationsRecipe),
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
            theme.hover_card.bake(&theme.recipes.hover_card, &theme.core, &theme.extra_colors);
            theme.combobox.bake(&theme.recipes.combobox, &theme.core, &theme.extra_colors);
            theme.data_grid.bake(&theme.recipes.data_grid, &theme.core, &theme.extra_colors);
            theme.dock.bake(&theme.recipes.dock, &theme.core, &theme.extra_colors);
            theme.code_editor.bake(&theme.recipes.code_editor, &theme.core, &theme.extra_colors);
            theme.app_menu_bar.bake(&theme.recipes.app_menu_bar, &theme.core, &theme.extra_colors);
            theme.notifications.bake(
                &theme.recipes.notifications,
                &theme.core,
                &theme.extra_colors,
            );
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
        theme: ?*const CompiledTheme(Spec) = null,
        theme_slot: ?u8 = null,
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

        pub const OverrideGuard = struct {
            scope_guard: scope.Guard,
            prev_theme: *const Theme,
        };

        pub fn push_overrides(cx: *Cx, overrides: Overrides(Spec)) Error!OverrideGuard {
            const variant_index: ?u16 = if (overrides.button_variant) |v|
                @intCast(std.enums.EnumIndexer(Spec.ButtonVariant).indexOf(v))
            else
                null;
            const guard = try cx.core.runtime.scope.push(.{
                .density = overrides.density,
                .default_size = overrides.size,
                .disabled = overrides.disabled,
                .text_style = overrides.text_style,
                .ds = if (variant_index != null or overrides.theme_slot != null) .{
                    .ds_id = ds_id(),
                    .theme_slot = overrides.theme_slot,
                    .default_variant = variant_index,
                } else null,
            });
            const prev_theme = cx.theme;
            if (overrides.theme) |next_theme| cx.theme = next_theme;
            return .{ .scope_guard = guard, .prev_theme = prev_theme };
        }

        pub fn pop_overrides(cx: *Cx, guard: OverrideGuard) void {
            cx.core.runtime.scope.pop(guard.scope_guard);
            cx.theme = guard.prev_theme;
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
        pub const HoverCard = hover_card_file.HoverCard(Spec);
        pub const Combobox = combobox_file.Combobox(Spec);
        pub const DataGrid = data_grid_file.DataGrid(Spec);
        pub const Dock = dock_file.Dock(Spec);
        pub const CodeEditor = code_editor_file.CodeEditor(Spec);
        pub const AppMenuBar = app_menu_bar_file.AppMenuBar(Spec);
        pub const Notifications = notifications_file.Notifications(Spec);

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
test "titan: a disabled or loading button takes no hover or press look" {
    const Plain = With(struct {});
    const theme = try Plain.Theme.compile(&.{}, .{});
    const Probe = struct {
        fn fill(t: *const Plain.Theme, interaction: recipe.InteractionState) Rgba {
            return t.button.resolve(
                &t.recipes.button,
                &t.core,
                &t.extra_colors,
                .primary,
                .md,
                interaction,
                .root,
                null,
            ).fill;
        }
    };
    // The hover and press rules of the primary button are dynamic compound rules.
    try std.testing.expect(!tokens.rgba_eql(
        Probe.fill(&theme, .{}),
        Probe.fill(&theme, .{ .hovered = true }),
    ));
    try std.testing.expect(tokens.rgba_eql(
        Probe.fill(&theme, .{ .disabled = true }),
        Probe.fill(&theme, .{ .disabled = true, .hovered = true, .active = true }),
    ));
    try std.testing.expect(tokens.rgba_eql(
        Probe.fill(&theme, .{ .loading = true }),
        Probe.fill(&theme, .{ .loading = true, .hovered = true, .active = true }),
    ));
}
