//! Badge: a short status text. No behavior; the badge recipe and two parts with slots.

const std = @import("std");
const ymui = @import("ymui");
const tokens = @import("../tokens/tokens.zig");
const recipe = @import("../recipe.zig");
const parts = @import("../parts.zig");
const ds = @import("../ds.zig");
const catalog = @import("catalog.zig");

pub fn Badge(comptime Spec: type) type {
    return struct {
        pub const Part = catalog.BadgePart;
        pub const Variant = Spec.BadgeVariant;
        pub const Cx = ds.DsContext(Spec);
        pub const Overrides = parts.PartOverrides(Spec.ExtraColorRole, Part);
        pub const Slots = parts.PartSlots(Cx, Part);
        pub const a11y_role: ymui.command.Semantic = .status;
        pub const component_name = "badge";

        pub const Response = enum(u8) { shown };

        pub const Options = struct {
            label: []const u8,
            variant: Variant,
            key: ymui.id.Key = .none,
            tag: []const u8 = "",
            size: ?tokens.ControlSize = null,
            overrides: Overrides = .{},
            slots: Slots = .{},
        };

        pub fn show(
            cx: *Cx,
            src: std.builtin.SourceLocation,
            options: Options,
        ) parts.Error!Response {
            const size = cx.control_size(options.size);
            const id = try cx.core.make_id(src, options.key);
            const interaction: recipe.InteractionState = .{ .disabled = cx.scope_disabled() };
            const root = resolve(cx, options.variant, size, interaction, .root, &options.overrides);
            const label = resolve(
                cx,
                options.variant,
                size,
                interaction,
                .label,
                &options.overrides,
            );
            try cx.core.open_box(id, &root, .{
                .semantic = a11y_role,
                .accessible_label = options.label,
                .tag = options.tag,
                .state = interaction,
            });
            defer cx.core.close_box();
            cx.record(
                id,
                component_name,
                @tagName(options.variant),
                size,
                interaction,
                "root",
                &root,
            );
            try cx.core.push_element_scope(id);
            defer cx.core.pop_element_scope(id);
            if (parts.slot_of(Cx, Part, &options.slots, .label)) |slot| {
                try slot.invoke(cx, .{ .part = .label, .style = &label, .state = interaction });
            } else {
                _ = try cx.core.text(@src(), .none, options.label, &label);
            }
            return .shown;
        }

        fn resolve(
            cx: *Cx,
            variant: Variant,
            size: tokens.ControlSize,
            interaction: recipe.InteractionState,
            part: Part,
            overrides: *const Overrides,
        ) recipe.ResolvedStyle {
            const caller = parts.patch_of(Spec.ExtraColorRole, Part, overrides, part);
            return cx.resolve(
                Spec.BadgeRecipe,
                &cx.theme.badge,
                &cx.theme.recipes.badge,
                variant,
                size,
                interaction,
                part,
                caller,
            );
        }
    };
}
