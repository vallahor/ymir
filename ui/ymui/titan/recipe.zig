//! Data-driven recipes: a recipe maps (variant, size, interaction state, part) to a full
//! `ResolvedStyle`. A theme compile bakes the static layers of every recipe into a
//! `BakedRecipeTable`, so a frame reads one table entry and folds only the active state layers:
//! no allocation and no string work per frame.
//!
//! Layer order: base, variant, size, static compound rules, state layers in `StateAxis` order
//! (hover and active are dropped while disabled or loading), state compound rules, caller patch.

const std = @import("std");
const levi = @import("levi");
const tokens = @import("tokens/tokens.zig");
const assert = std.debug.assert;

const Rgba = tokens.Rgba;
const ColorRole = tokens.ColorRole;
const ControlSize = tokens.ControlSize;
const CompiledTheme = tokens.CompiledTheme;

/// The most compound rules one recipe may hold.
pub const MAX_COMPOUND_RULES: u32 = 16;

pub const StateAxis = enum(u8) {
    selected,
    open,
    checked,
    indeterminate,
    hovered,
    active,
    focused,
    focus_visible,
    invalid,
    loading,
    disabled,
};

/// One bit per `StateAxis`, in the same order.
pub const InteractionState = bitpack struct(u16) {
    selected: bool = false,
    open: bool = false,
    checked: bool = false,
    indeterminate: bool = false,
    hovered: bool = false,
    active: bool = false,
    focused: bool = false,
    focus_visible: bool = false,
    invalid: bool = false,
    loading: bool = false,
    disabled: bool = false,
    _padding: u5 = 0,

    pub fn has(state: InteractionState, axis: StateAxis) bool {
        return (state.bits() >> @intCast(@backingInt(axis))) & 1 == 1;
    }

    pub fn with(state: InteractionState, axis: StateAxis) InteractionState {
        return @fromBackingInt(state.bits() | (@as(u16, 1) << @intCast(@backingInt(axis))));
    }

    pub fn bits(state: InteractionState) u16 {
        return @backingInt(state);
    }

    pub fn covers(state: InteractionState, required: InteractionState) bool {
        return state.bits() & required.bits() == required.bits();
    }

    pub fn meets(state: InteractionState, forbidden: InteractionState) bool {
        return state.bits() & forbidden.bits() != 0;
    }
};

comptime {
    assert(@typeInfo(StateAxis).@"enum".field_names.len == 11);
    for (@typeInfo(StateAxis).@"enum".field_names, 0..) |name, i| {
        assert(std.mem.eql(u8, name, @typeInfo(InteractionState).@"struct".field_names[i]));
    }
}

/// A color in a patch: a core role, a role of the design system, or a literal.
pub fn ColorRef(comptime Extra: type) type {
    return union(enum) {
        core: ColorRole,
        extra: Extra,
        literal: Rgba,
    };
}

pub const SpaceRef = union(enum) {
    token: tokens.SpaceToken,
    /// Logical pixels; cells round to whole cells.
    px: f32,
    /// The level-3 padding of the control size.
    control_pad_x,
    control_pad_y,
    control_gap,
};

pub const HeightRef = union(enum) {
    auto,
    px: f32,
    /// The level-3 height of the current control size.
    control,
    control_size: ControlSize,
};

/// A radius token, or the level-3 radius of the current control size.
pub const RadiusRef = enum(u8) { none, xs, sm, md, lg, xl, xxl, full, control };
/// A type role, or the level-3 type role of the current control size.
pub const TypeRef = enum(u8) {
    caption,
    body,
    label,
    label_strong,
    heading_sm,
    heading_md,
    heading_lg,
    code,
    control,
};

pub const CursorKind = enum(u8) { default, pointer, text, not_allowed };

/// Optional levi layout fields; a set field replaces the base field.
pub const LayoutPatch = struct {
    direction: ?levi.FlexDirection = null,
    wrap: ?levi.FlexWrap = null,
    justify_content: ?levi.JustifyContent = null,
    align_items: ?levi.AlignItems = null,
    align_self: ?levi.AlignSelf = null,
    width: ?levi.Dimension = null,
    height: ?levi.Dimension = null,
    min_width: ?levi.Dimension = null,
    min_height: ?levi.Dimension = null,
    max_width: ?levi.Dimension = null,
    max_height: ?levi.Dimension = null,
    flex_grow: ?f32 = null,
    flex_shrink: ?f32 = null,
    margin: ?levi.Edges(levi.LengthAuto) = null,
    gap_x: ?levi.Length = null,
    gap_y: ?levi.Length = null,

    pub fn apply(patch: LayoutPatch, base: levi.Style) levi.Style {
        var out = base;
        if (patch.direction) |v| out.direction = v;
        if (patch.wrap) |v| out.flex_wrap = v;
        if (patch.justify_content) |v| out.justify_content = v;
        if (patch.align_items) |v| out.align_items = v;
        if (patch.align_self) |v| out.align_self = v;
        if (patch.width) |v| out.width = v;
        if (patch.height) |v| out.height = v;
        if (patch.min_width) |v| out.min_width = v;
        if (patch.min_height) |v| out.min_height = v;
        if (patch.max_width) |v| out.max_width = v;
        if (patch.max_height) |v| out.max_height = v;
        if (patch.flex_grow) |v| out.flex_grow = v;
        if (patch.flex_shrink) |v| out.flex_shrink = v;
        if (patch.margin) |v| out.margin = v;
        if (patch.gap_x) |v| out.gap_x = v;
        if (patch.gap_y) |v| out.gap_y = v;
        return out;
    }

    pub fn merge(base: LayoutPatch, top: LayoutPatch) LayoutPatch {
        var out = base;
        inline for (@typeInfo(LayoutPatch).@"struct".field_names) |name| {
            if (@field(top, name)) |v| @field(out, name) = v;
        }
        return out;
    }
};

/// A partial style in token terms. Null fields keep the layer below.
pub fn StylePatch(comptime Extra: type) type {
    return struct {
        fill: ?Color = null,
        text_color: ?Color = null,
        icon_color: ?Color = null,
        border_color: ?Color = null,
        border: ?tokens.BorderToken = null,
        radius: ?RadiusRef = null,
        pad_x: ?SpaceRef = null,
        pad_y: ?SpaceRef = null,
        gap: ?SpaceRef = null,
        height: ?HeightRef = null,
        type_role: ?TypeRef = null,
        decor: ?tokens.TextDecor = null,
        opacity: ?f32 = null,
        shadow: ?tokens.ElevationToken = null,
        motion: ?tokens.MotionRole = null,
        cursor: ?CursorKind = null,
        layout: LayoutPatch = .{},

        pub const Color = ColorRef(Extra);
        const Patch = @This();

        /// `top` over `base`: each set field of `top` wins.
        pub fn merge(base: Patch, top: Patch) Patch {
            var out = base;
            inline for (@typeInfo(Patch).@"struct".field_names) |name| {
                if (comptime std.mem.eql(u8, name, "layout")) {
                    out.layout = base.layout.merge(top.layout);
                } else if (@field(top, name)) |v| {
                    @field(out, name) = v;
                }
            }
            return out;
        }
    };
}

pub fn CompoundRule(
    comptime Extra: type,
    comptime Variant: type,
    comptime Size: type,
    comptime Part: type,
) type {
    return struct {
        variant: ?Variant = null,
        size: ?Size = null,
        require_states: InteractionState = .{},
        forbid_states: InteractionState = .{},
        part: Part,
        patch: StylePatch(Extra),

        pub fn is_static(rule: @This()) bool {
            return rule.require_states.bits() == 0 and rule.forbid_states.bits() == 0;
        }
    };
}

/// Where a resolved token came from, for the inspector: a typed index, never text.
pub const TokenSource = enum(u8) { none, core, extra, literal };
pub const TokenRef = struct {
    source: TokenSource = .none,
    index: u16 = 0,
};

pub const StyleProvenance = struct {
    fill: TokenRef = .{},
    text: TokenRef = .{},
    border: TokenRef = .{},
    radius: ?tokens.RadiusToken = null,
};

/// The full style of one part: colors, box, typography, effects and levi layout.
pub const ResolvedStyle = struct {
    layout: levi.Style = .{},
    fill: Rgba = .{},
    text_color: Rgba = .{},
    icon_color: Rgba = .{},
    border_color: Rgba = .{},
    border_width: f32 = 0,
    overlay_border: bool = false,
    radius: f32 = 0,
    pad_x: f32 = 0,
    pad_y: f32 = 0,
    gap: f32 = 0,
    height: levi.Dimension = .auto,
    opacity: f32 = 1,
    type_role: tokens.TypeRole = .body,
    typography: tokens.ResolvedTypography = .{},
    shadow: tokens.Shadow = .none,
    motion: tokens.MotionCurve = .instant,
    cursor: CursorKind = .default,
    provenance: StyleProvenance = .{},
};

/// A patch with every token resolved against one compiled theme and one control size.
pub const ConcretePatch = struct {
    fill: ?Rgba = null,
    fill_ref: TokenRef = .{},
    text_color: ?Rgba = null,
    text_ref: TokenRef = .{},
    icon_color: ?Rgba = null,
    border_color: ?Rgba = null,
    border_ref: TokenRef = .{},
    border_width: ?f32 = null,
    radius: ?f32 = null,
    radius_token: ?tokens.RadiusToken = null,
    pad_x: ?f32 = null,
    pad_y: ?f32 = null,
    gap: ?f32 = null,
    height: ?levi.Dimension = null,
    type_role: ?tokens.TypeRole = null,
    decor: ?tokens.TextDecor = null,
    opacity: ?f32 = null,
    shadow: ?tokens.Shadow = null,
    motion: ?tokens.MotionCurve = null,
    cursor: ?CursorKind = null,
    layout: LayoutPatch = .{},

    pub fn apply(
        patch: *const ConcretePatch,
        style: *ResolvedStyle,
        core: *const CompiledTheme,
    ) void {
        if (patch.fill) |v| {
            style.fill = v;
            style.provenance.fill = patch.fill_ref;
        }
        if (patch.text_color) |v| {
            style.text_color = v;
            style.provenance.text = patch.text_ref;
        }
        if (patch.icon_color) |v| style.icon_color = v;
        if (patch.border_color) |v| {
            style.border_color = v;
            style.provenance.border = patch.border_ref;
        }
        if (patch.border_width) |v| {
            style.border_width = v;
            style.layout.border = .all(.{ .px = v });
        }
        if (patch.radius) |v| {
            style.radius = v;
            style.provenance.radius = patch.radius_token;
        }
        if (patch.pad_x) |v| {
            style.pad_x = v;
            style.layout.padding.left = .{ .px = v };
            style.layout.padding.right = .{ .px = v };
        }
        if (patch.pad_y) |v| {
            style.pad_y = v;
            style.layout.padding.top = .{ .px = v };
            style.layout.padding.bottom = .{ .px = v };
        }
        if (patch.gap) |v| {
            style.gap = v;
            style.layout.gap_x = .{ .px = v };
            style.layout.gap_y = .{ .px = v };
        }
        if (patch.height) |v| {
            style.height = v;
            style.layout.height = v;
        }
        if (patch.type_role) |v| {
            const decor = style.typography.decor;
            style.type_role = v;
            style.typography = core.semantic.typography.get(v);
            style.typography.decor = decor;
        }
        if (patch.decor) |v| style.typography.decor = v;
        if (patch.opacity) |v| style.opacity = v;
        if (patch.shadow) |v| style.shadow = v;
        if (patch.motion) |v| style.motion = v;
        if (patch.cursor) |v| style.cursor = v;
        style.layout = patch.layout.apply(style.layout);
    }
};

/// A length in logical pixels in the unit of the theme.
pub fn unit_length(core: *const CompiledTheme, px: f32) f32 {
    if (core.env.unit == .pixel) return px * core.env.ui_scale;
    if (px == 0) return 0;
    return @max(1, @round(px / tokens.PIXELS_PER_CELL));
}

/// Resolves the tokens of `patch` against `core` and the design-system colors.
pub fn concretize(
    comptime Extra: type,
    patch: *const StylePatch(Extra),
    core: *const CompiledTheme,
    extra_colors: *const std.EnumArray(Extra, Rgba),
    size: ControlSize,
) ConcretePatch {
    const Resolve = struct {
        fn color(
            c: ColorRef(Extra),
            cr: *const CompiledTheme,
            ec: *const std.EnumArray(Extra, Rgba),
        ) struct { Rgba, TokenRef } {
            return switch (c) {
                .core => |role| .{
                    cr.semantic.colors.get(role),
                    .{ .source = .core, .index = @backingInt(role) },
                },
                .extra => |role| .{
                    ec.get(role),
                    .{ .source = .extra, .index = @intCast(@backingInt(role)) },
                },
                .literal => |v| .{ v, .{ .source = .literal } },
            };
        }
        fn space(s: SpaceRef, cr: *const CompiledTheme, sz: ControlSize) f32 {
            return switch (s) {
                .token => |t| cr.semantic.space.get(t),
                .px => |v| unit_length(cr, v),
                .control_pad_x => cr.component.control_pad_x.get(sz),
                .control_pad_y => cr.component.control_pad_y.get(sz),
                .control_gap => cr.component.control_gap.get(sz),
            };
        }
    };
    var out: ConcretePatch = .{ .layout = patch.layout };
    if (patch.fill) |c| out.fill, out.fill_ref = Resolve.color(c, core, extra_colors);
    if (patch.text_color) |c| out.text_color, out.text_ref = Resolve.color(c, core, extra_colors);
    if (patch.icon_color) |c| out.icon_color = Resolve.color(c, core, extra_colors)[0];
    if (patch.border_color) |c| out.border_color, out.border_ref = Resolve.color(
        c,
        core,
        extra_colors,
    );
    if (patch.border) |b| out.border_width = core.semantic.border.get(b);
    if (patch.radius) |r| {
        const token: tokens.RadiusToken = switch (r) {
            .control => core.component.control_radius.get(size),
            inline else => |tag| @field(tokens.RadiusToken, @tagName(tag)),
        };
        out.radius = core.semantic.radius.get(token);
        out.radius_token = token;
    }
    if (patch.pad_x) |s| out.pad_x = Resolve.space(s, core, size);
    if (patch.pad_y) |s| out.pad_y = Resolve.space(s, core, size);
    if (patch.gap) |s| out.gap = Resolve.space(s, core, size);
    if (patch.height) |h| out.height = switch (h) {
        .auto => .auto,
        .px => |v| .{ .px = unit_length(core, v) },
        .control => .{ .px = core.component.control_height.get(size) },
        .control_size => |s| .{ .px = core.component.control_height.get(s) },
    };
    if (patch.type_role) |t| out.type_role = switch (t) {
        .control => core.component.control_type.get(size),
        inline else => |tag| @field(tokens.TypeRole, @tagName(tag)),
    };
    out.decor = patch.decor;
    out.opacity = patch.opacity;
    if (patch.shadow) |e| out.shadow = core.semantic.elevation.get(e);
    if (patch.motion) |m| out.motion = core.semantic.motion.get(m);
    out.cursor = patch.cursor;
    return out;
}

pub fn Recipe(
    comptime Extra: type,
    comptime Variant: type,
    comptime Size: type,
    comptime Part: type,
) type {
    comptime assert(Size == ControlSize);
    return struct {
        base: Patches = .initFill(.{}),
        variants: std.EnumArray(Variant, Patches) = .initFill(.initFill(.{})),
        sizes: std.EnumArray(Size, Patches) = .initFill(.initFill(.{})),
        states: std.EnumArray(StateAxis, Patches) = .initFill(.initFill(.{})),
        compound: []const Compound = &.{},

        pub const ExtraColorRole = Extra;
        pub const VariantEnum = Variant;
        pub const SizeEnum = Size;
        pub const PartEnum = Part;
        pub const Patch = StylePatch(Extra);
        pub const Patches = std.EnumArray(Part, Patch);
        pub const Compound = CompoundRule(Extra, Variant, Size, Part);
        pub const is_titan_recipe = true;
    };
}

/// The baked form of recipe type `R` for one compiled theme.
pub fn BakedRecipeTable(comptime R: type) type {
    const Variant = R.VariantEnum;
    const Part = R.PartEnum;
    const Extra = R.ExtraColorRole;
    const variant_count = std.enums.values(Variant).len;
    const size_count = std.enums.values(ControlSize).len;
    const part_count = std.enums.values(Part).len;
    const axis_count = std.enums.values(StateAxis).len;
    return struct {
        rest: [variant_count][size_count][part_count]ResolvedStyle,
        states: [size_count][axis_count][part_count]ConcretePatch,
        /// Rule indexes into `recipe.compound` that need a state test at resolve time.
        dynamic: [MAX_COMPOUND_RULES]u8,
        dynamic_len: u8,

        const Table = @This();

        pub fn bake(
            table: *Table,
            recipe: *const R,
            core: *const CompiledTheme,
            extra_colors: *const std.EnumArray(Extra, Rgba),
        ) void {
            assert(recipe.compound.len <= MAX_COMPOUND_RULES);
            for (std.enums.values(ControlSize), 0..) |size, si| {
                for (std.enums.values(Part), 0..) |part, pi| {
                    for (std.enums.values(Variant), 0..) |variant, vi| {
                        const variant_patch = recipe.variants.get(variant).get(part);
                        var patch = recipe.base.get(part).merge(variant_patch);
                        patch = patch.merge(recipe.sizes.get(size).get(part));
                        for (recipe.compound) |rule| {
                            if (!rule.is_static() or rule.part != part) continue;
                            if (rule.variant) |v| if (v != variant) continue;
                            if (rule.size) |s| if (s != size) continue;
                            patch = patch.merge(rule.patch);
                        }
                        var style: ResolvedStyle = .{
                            .typography = core.semantic.typography.get(.body),
                            .text_color = core.semantic.colors.get(.ink),
                        };
                        const concrete = concretize(Extra, &patch, core, extra_colors, size);
                        concrete.apply(&style, core);
                        table.rest[vi][si][pi] = style;
                    }
                    for (std.enums.values(StateAxis), 0..) |axis, ai| {
                        const state_patch = recipe.states.get(axis).get(part);
                        table.states[si][ai][pi] = concretize(
                            Extra,
                            &state_patch,
                            core,
                            extra_colors,
                            size,
                        );
                    }
                }
            }
            table.dynamic_len = 0;
            for (recipe.compound, 0..) |rule, i| {
                if (rule.is_static()) continue;
                table.dynamic[table.dynamic_len] = @intCast(i);
                table.dynamic_len += 1;
            }
        }

        pub fn resolve(
            table: *const Table,
            recipe: *const R,
            core: *const CompiledTheme,
            extra_colors: *const std.EnumArray(Extra, Rgba),
            variant: Variant,
            size: ControlSize,
            state: InteractionState,
            part: Part,
            caller: ?*const R.Patch,
        ) ResolvedStyle {
            const vi = std.enums.EnumIndexer(Variant).indexOf(variant);
            const si = std.enums.EnumIndexer(ControlSize).indexOf(size);
            const pi = std.enums.EnumIndexer(Part).indexOf(part);
            var style = table.rest[vi][si][pi];
            // A disabled or loading control takes no pointer look: hover and press are off for
            // the state layers and for the compound rules alike.
            var effective = state;
            if (state.disabled or state.loading) {
                effective.hovered = false;
                effective.active = false;
            }
            if (effective.bits() != 0) {
                for (std.enums.values(StateAxis), 0..) |axis, ai| {
                    if (!effective.has(axis)) continue;
                    table.states[si][ai][pi].apply(&style, core);
                }
            }
            for (table.dynamic[0..table.dynamic_len]) |rule_index| {
                const rule = recipe.compound[rule_index];
                if (rule.part != part) continue;
                if (rule.variant) |v| if (v != variant) continue;
                if (rule.size) |s| if (s != size) continue;
                if (!effective.covers(rule.require_states)) continue;
                if (effective.meets(rule.forbid_states)) continue;
                const concrete = concretize(Extra, &rule.patch, core, extra_colors, size);
                concrete.apply(&style, core);
            }
            if (caller) |patch| {
                const concrete = concretize(Extra, patch, core, extra_colors, size);
                concrete.apply(&style, core);
            }
            return style;
        }
    };
}

/// Recipe telemetry for one frame; `end_frame` returns it and starts the next frame at zero.
pub const RecipeMetrics = struct {
    lookups: u32 = 0,
    caller_patches: u32 = 0,
    theme_compiles: u32 = 0,
    theme_cache_overflow: u32 = 0,
    recipe_ns: u64 = 0,

    pub fn end_frame(metrics: *RecipeMetrics) RecipeMetrics {
        const frame = metrics.*;
        metrics.* = .{};
        return frame;
    }

    pub fn ns_per_lookup(metrics: RecipeMetrics) u64 {
        if (metrics.lookups == 0) return 0;
        return @divTrunc(metrics.recipe_ns, metrics.lookups);
    }
};

const TestExtra = enum(u8) { glow };
const TestVariant = enum(u8) { solid, quiet };
const TestPart = enum(u8) { root, label };
const TestRecipe = Recipe(TestExtra, TestVariant, ControlSize, TestPart);

fn test_recipe() TestRecipe {
    var r: TestRecipe = .{};
    r.base.set(
        .root,
        .{
            .fill = .{ .core = .surface },
            .radius = .control,
            .height = .control,
            .pad_x = .control_pad_x,
        },
    );
    r.variants.getPtr(.solid).set(.root, .{ .fill = .{ .core = .accent_bg } });
    r.variants.getPtr(.quiet).set(.root, .{ .fill = .{ .extra = .glow } });
    r.states.getPtr(.hovered).set(.root, .{ .fill = .{ .core = .accent_bg_hover } });
    r.states.getPtr(.disabled).set(.root, .{ .opacity = 0.5 });
    r.states.getPtr(.focus_visible).set(
        .root,
        .{ .border = .focus, .border_color = .{ .core = .focus_ring } },
    );
    r.compound = &.{
        .{ .variant = .solid, .size = .lg, .part = .root, .patch = .{ .radius = .full } },
        .{
            .variant = .solid,
            .require_states = .{ .selected = true },
            .part = .root,
            .patch = .{ .fill = .{ .core = .success_bg } },
        },
    };
    return r;
}

test "titan: recipe bakes layers in order and folds state layers" {
    const core = try CompiledTheme.compile(&.{}, .{});
    const extra: std.EnumArray(TestExtra, Rgba) = .init(.{ .glow = tokens.rgb(0xff00ff) });
    const recipe = test_recipe();
    var table: BakedRecipeTable(TestRecipe) = undefined;
    table.bake(&recipe, &core, &extra);

    const rest = table.resolve(&recipe, &core, &extra, .solid, .md, .{}, .root, null);
    try std.testing.expect(tokens.rgba_eql(core.color(.accent_bg), rest.fill));
    try std.testing.expectEqual(core.component.control_height.get(.md), rest.height.px);
    try std.testing.expectEqual(TokenSource.core, rest.provenance.fill.source);

    const quiet = table.resolve(&recipe, &core, &extra, .quiet, .md, .{}, .root, null);
    try std.testing.expect(tokens.rgba_eql(tokens.rgb(0xff00ff), quiet.fill));
    try std.testing.expectEqual(TokenSource.extra, quiet.provenance.fill.source);

    const hover = table.resolve(
        &recipe,
        &core,
        &extra,
        .solid,
        .md,
        .{ .hovered = true },
        .root,
        null,
    );
    try std.testing.expect(tokens.rgba_eql(core.color(.accent_bg_hover), hover.fill));

    const off = table.resolve(
        &recipe,
        &core,
        &extra,
        .solid,
        .md,
        .{ .hovered = true, .disabled = true },
        .root,
        null,
    );
    try std.testing.expect(tokens.rgba_eql(core.color(.accent_bg), off.fill));
    try std.testing.expectEqual(0.5, off.opacity);

    const large = table.resolve(&recipe, &core, &extra, .solid, .lg, .{}, .root, null);
    try std.testing.expectEqual(tokens.RadiusToken.full, large.provenance.radius.?);
    const picked = table.resolve(
        &recipe,
        &core,
        &extra,
        .solid,
        .md,
        .{ .selected = true },
        .root,
        null,
    );
    try std.testing.expect(tokens.rgba_eql(core.color(.success_bg), picked.fill));

    const patch: TestRecipe.Patch = .{ .fill = .{ .literal = tokens.rgb(0x010203) } };
    const patched = table.resolve(
        &recipe,
        &core,
        &extra,
        .solid,
        .md,
        .{ .hovered = true },
        .root,
        &patch,
    );
    try std.testing.expect(tokens.rgba_eql(tokens.rgb(0x010203), patched.fill));
}

test "titan: interaction state bits follow the state axis order" {
    const s: InteractionState = .{ .hovered = true };
    try std.testing.expect(s.has(.hovered));
    try std.testing.expect(!s.has(.active));
    try std.testing.expect(s.with(.disabled).has(.disabled));
    try std.testing.expect((InteractionState{
        .hovered = true,
        .checked = true,
    }).covers(.{ .checked = true }));
}
