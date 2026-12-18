//! Button: the press behavior, the button recipe, four parts with slots, and a keyed press count.

const std = @import("std");
const ymui = @import("ymui");
const tokens = @import("../tokens/tokens.zig");
const recipe = @import("../recipe.zig");
const parts = @import("../parts.zig");
const ds = @import("../ds.zig");
const catalog = @import("catalog.zig");

pub fn Button(comptime Spec: type) type {
    return struct {
        pub const Part = catalog.ButtonPart;
        pub const Variant = Spec.ButtonVariant;
        pub const Cx = ds.DsContext(Spec);
        pub const Overrides = parts.PartOverrides(Spec.ExtraColorRole, Part);
        pub const Slots = parts.PartSlots(Cx, Part);
        pub const a11y_role: ymui.command.Semantic = .button;
        pub const component_name = "button";

        pub const Response = union(enum) {
            none,
            hovered: ymui.Id,
            pressed: ymui.Id,

            pub fn is_pressed(response: Response) bool {
                return response == .pressed;
            }
        };

        /// Kept per button across frames.
        pub const Memory = struct { presses: u32 = 0 };

        pub const Options = struct {
            label: []const u8,
            key: ymui.id.Key = .none,
            tag: []const u8 = "",
            variant: ?Variant = null,
            size: ?tokens.ControlSize = null,
            disabled: bool = false,
            loading: bool = false,
            selected: bool = false,
            overrides: Overrides = .{},
            slots: Slots = .{},
        };

        pub fn show(
            cx: *Cx,
            src: std.builtin.SourceLocation,
            options: Options,
        ) parts.Error!Response {
            const variant = options.variant orelse cx.default_button_variant();
            const size = cx.control_size(options.size);
            const disabled = options.disabled or cx.scope_disabled();
            const id = try cx.core.make_id(src, options.key);
            const status = try cx.core.interact(src, id, disabled or options.loading);
            const memory = try cx.core.state_at(Memory, id, 0, .{});
            if (status.pressed()) memory.presses += 1;
            const interaction: recipe.InteractionState = .{
                .hovered = status.hovered,
                .active = status.active,
                .focused = status.focused,
                .focus_visible = status.focus_visible,
                .disabled = disabled,
                .loading = options.loading,
                .selected = options.selected,
            };
            const root = resolve(cx, variant, size, interaction, .root, &options.overrides);
            try cx.core.open_box(id, &root, .{
                .semantic = a11y_role,
                .accessible_label = options.label,
                .tag = options.tag,
                .state = interaction,
            });
            defer cx.core.close_box();
            cx.record(id, component_name, @tagName(variant), size, interaction, "root", &root);
            try cx.core.push_element_scope(id);
            defer cx.core.pop_element_scope(id);
            inline for (.{ Part.leading, Part.label, Part.trailing }) |part| {
                const style = resolve(cx, variant, size, interaction, part, &options.overrides);
                if (parts.slot_of(Cx, Part, &options.slots, part)) |slot| {
                    try slot.invoke(cx, .{ .part = part, .style = &style, .state = interaction });
                } else if (part == .label) {
                    const label_id = try cx.core.text(@src(), .none, options.label, &style);
                    cx.record(
                        label_id,
                        component_name,
                        @tagName(variant),
                        size,
                        interaction,
                        "label",
                        &style,
                    );
                }
            }
            if (status.pressed()) return .{ .pressed = id };
            if (status.hovered) return .{ .hovered = id };
            return .none;
        }

        pub fn resolve(
            cx: *Cx,
            variant: Variant,
            size: tokens.ControlSize,
            interaction: recipe.InteractionState,
            part: Part,
            overrides: *const Overrides,
        ) recipe.ResolvedStyle {
            const caller = parts.patch_of(Spec.ExtraColorRole, Part, overrides, part);
            return cx.resolve(
                Spec.ButtonRecipe,
                &cx.theme.button,
                &cx.theme.recipes.button,
                variant,
                size,
                interaction,
                part,
                caller,
            );
        }
    };
}
