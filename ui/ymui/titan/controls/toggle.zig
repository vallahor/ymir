//! Toggle (a switch): the press and toggle behaviors, the toggle recipe, four parts with slots,
//! and its value in keyed state when the caller does not own it. A track slot draws the whole
//! track (its thumb too); a thumb slot draws only the thumb inside the default track.

const std = @import("std");
const ymui = @import("ymui");
const tokens = @import("../tokens/tokens.zig");
const recipe = @import("../recipe.zig");
const parts = @import("../parts.zig");
const ds = @import("../ds.zig");
const base_toggle = @import("../base/toggle.zig");
const catalog = @import("catalog.zig");

pub fn Toggle(comptime Spec: type) type {
    return struct {
        pub const Part = catalog.TogglePart;
        pub const Cx = ds.DsContext(Spec);
        pub const Overrides = parts.PartOverrides(Spec.ExtraColorRole, Part);
        pub const Slots = parts.PartSlots(Cx, Part);
        pub const a11y_role: ymui.command.Semantic = .toggle;
        pub const component_name = "toggle";

        /// The value after this frame, so an uncontrolled toggle is readable.
        pub const Response = union(enum) {
            unchanged: base_toggle.ToggleValue,
            changed: base_toggle.ToggleValue,

            pub fn value(response: Response) base_toggle.ToggleValue {
                return switch (response) {
                    .unchanged, .changed => |v| v,
                };
            }

            pub fn checked(response: Response) bool {
                return response.value() == .on;
            }
        };

        pub const Options = struct {
            label: []const u8,
            key: ymui.id.Key = .none,
            tag: []const u8 = "",
            /// The caller's value; null keeps the value in keyed state, starting at `initial`.
            value: ?*bool = null,
            initial: bool = false,
            size: ?tokens.ControlSize = null,
            disabled: bool = false,
            overrides: Overrides = .{},
            slots: Slots = .{},
        };

        pub fn show(
            cx: *Cx,
            src: std.builtin.SourceLocation,
            options: Options,
        ) parts.Error!Response {
            const size = cx.control_size(options.size);
            const disabled = options.disabled or cx.scope_disabled();
            const id = try cx.core.make_id(src, options.key);
            const status = try cx.core.interact(src, id, disabled);
            // A caller-owned value never touches the keyed state store.
            var owned: base_toggle.Toggle = .{};
            const kept: *base_toggle.Toggle = if (options.value) |value| blk: {
                owned.value = .from_bool(value.*);
                break :blk &owned;
            } else try cx.core.state_at(
                base_toggle.Toggle,
                id,
                0,
                .{ .value = .from_bool(options.initial) },
            );
            const event = kept.activate(status.pressed(), disabled);
            if (options.value) |value| value.* = kept.checked();
            const interaction: recipe.InteractionState = .{
                .hovered = status.hovered,
                .active = status.active,
                .focused = status.focused,
                .focus_visible = status.focus_visible,
                .disabled = disabled,
                .checked = kept.checked(),
                .indeterminate = kept.value == .indeterminate,
            };
            const root = resolve(cx, size, interaction, .root, &options.overrides);
            try cx.core.open_box(id, &root, .{
                .semantic = a11y_role,
                .accessible_label = options.label,
                .tag = options.tag,
                .state = interaction,
            });
            defer cx.core.close_box();
            cx.record(id, component_name, "standard", size, interaction, "root", &root);
            try cx.core.push_element_scope(id);
            defer cx.core.pop_element_scope(id);
            const track = resolve(cx, size, interaction, .track, &options.overrides);
            const thumb = resolve(cx, size, interaction, .thumb, &options.overrides);
            const label = resolve(cx, size, interaction, .label, &options.overrides);
            if (parts.slot_of(Cx, Part, &options.slots, .track)) |slot| {
                try slot.invoke(cx, .{ .part = .track, .style = &track, .state = interaction });
            } else {
                try show_track(cx, size, interaction, &track, &thumb, &options.slots);
            }
            if (parts.slot_of(Cx, Part, &options.slots, .label)) |slot| {
                try slot.invoke(cx, .{ .part = .label, .style = &label, .state = interaction });
            } else {
                _ = try cx.core.text(@src(), .none, options.label, &label);
            }
            return switch (event) {
                .none => .{ .unchanged = kept.value },
                .changed => .{ .changed = kept.value },
            };
        }

        /// The default track with the thumb, or the thumb slot, inside it.
        fn show_track(
            cx: *Cx,
            size: tokens.ControlSize,
            interaction: recipe.InteractionState,
            track: *const recipe.ResolvedStyle,
            thumb: *const recipe.ResolvedStyle,
            slots: *const Slots,
        ) parts.Error!void {
            const track_id = try cx.core.open_part(@src(), .none, track);
            defer cx.core.close_box();
            cx.record(track_id, component_name, "standard", size, interaction, "track", track);
            if (parts.slot_of(Cx, Part, slots, .thumb)) |slot| {
                try slot.invoke(cx, .{ .part = .thumb, .style = thumb, .state = interaction });
                return;
            }
            const thumb_id = try cx.core.open_part(@src(), .none, thumb);
            defer cx.core.close_box();
            cx.record(thumb_id, component_name, "standard", size, interaction, "thumb", thumb);
        }

        fn resolve(
            cx: *Cx,
            size: tokens.ControlSize,
            interaction: recipe.InteractionState,
            part: Part,
            overrides: *const Overrides,
        ) recipe.ResolvedStyle {
            const caller = parts.patch_of(Spec.ExtraColorRole, Part, overrides, part);
            return cx.resolve(
                Spec.ToggleRecipe,
                &cx.theme.toggle,
                &cx.theme.recipes.toggle,
                .standard,
                size,
                interaction,
                part,
                caller,
            );
        }
    };
}
