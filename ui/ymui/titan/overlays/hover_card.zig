//! HoverCard: a card that opens after the pointer rests on its trigger for `open_delay_ms` and
//! closes `close_delay_ms` after the pointer leaves both the trigger and the card. The pointer
//! may move from the trigger onto the card (safe hover): the card stays open while either holds
//! it. Escape closes the card until the pointer leaves. The timers run on the frame clock
//! (`ymui.Context.now_ms`) and ask for a frame only at their due time, so a still card draws no
//! frame. The card floats in the tooltip layer at the place the positioner gives.

const std = @import("std");
const assert = std.debug.assert;
const ymui = @import("ymui");
const tokens = @import("../tokens/tokens.zig");
const recipe = @import("../recipe.zig");
const parts = @import("../parts.zig");
const core = @import("../core.zig");
const ds = @import("../ds.zig");
const catalog = @import("../controls/catalog.zig");
const positioner = @import("../base/positioner.zig");
const motion = @import("../base/motion.zig");
const dismiss = @import("../base/dismiss.zig");
const reduce_motion = @import("../base/reduce_motion.zig");

pub const Phase = enum(u8) { closed, opening, open, closing };

/// The open and close timers of a hover card on a clock in milliseconds.
pub const Timing = struct {
    phase: Phase = .closed,
    /// When the pending open or close is due; null when no timer runs.
    due_ms: ?u64 = null,
    /// Escape closed the card: it stays closed until the pointer leaves.
    suppressed: bool = false,

    pub const Input = struct {
        now_ms: u64,
        /// The pointer is on the trigger or on the card.
        hovered: bool,
        dismissed: bool = false,
        open_delay_ms: u32,
        close_delay_ms: u32,
    };

    /// Applies one frame of input and fires a due timer. Returns the phase after it.
    pub fn update(timing: *Timing, input: Input) Phase {
        if (input.dismissed) {
            timing.* = .{ .suppressed = input.hovered };
            return .closed;
        }
        if (timing.suppressed) {
            if (input.hovered) return .closed;
            timing.suppressed = false;
        }
        switch (timing.phase) {
            .closed => if (input.hovered) {
                timing.phase = .opening;
                timing.due_ms = input.now_ms +| input.open_delay_ms;
            },
            .opening => if (!input.hovered) {
                timing.phase = .closed;
                timing.due_ms = null;
            },
            .open => if (!input.hovered) {
                timing.phase = .closing;
                timing.due_ms = input.now_ms +| input.close_delay_ms;
            },
            .closing => if (input.hovered) {
                timing.phase = .open;
                timing.due_ms = null;
            },
        }
        if (timing.due_ms) |due_ms| {
            if (input.now_ms >= due_ms) {
                timing.phase = switch (timing.phase) {
                    .opening => .open,
                    .closing => .closed,
                    .open, .closed => unreachable,
                };
                timing.due_ms = null;
            }
        }
        if (timing.due_ms != null) assert(timing.phase == .opening or timing.phase == .closing);
        return timing.phase;
    }

    /// The card is shown: open, or open and waiting to close.
    pub fn is_shown(timing: Timing) bool {
        return timing.phase == .open or timing.phase == .closing;
    }
};

pub fn HoverCard(comptime Spec: type) type {
    return struct {
        pub const Part = catalog.HoverCardPart;
        pub const Variant = catalog.HoverCardVariant;
        pub const Cx = ds.DsContext(Spec);
        pub const Overrides = parts.PartOverrides(Spec.ExtraColorRole, Part);
        pub const Slots = parts.PartSlots(Cx, Part);
        pub const a11y_role: ymui.command.Semantic = .dialog;
        /// The role of the trigger: a link that names the card.
        pub const trigger_role: ymui.command.Semantic = .link;
        pub const component_name = "hover_card";

        /// What the card does this frame. `open` carries where the card is.
        pub const Response = union(enum) {
            closed,
            opening,
            open: positioner.Placement,
            closing,
        };

        /// The kept timers and the enter and exit motion of one hover card.
        pub const Memory = struct {
            timing: Timing = .{},
            presence: motion.Presence = .{},
            stepped_ms: u64 = 0,
            /// The card box of the last frame, for safe hover and placement.
            surface: ymui.Id = .none,
        };

        pub const Options = struct {
            /// The trigger text; also the accessible name of the card.
            label: []const u8,
            /// The card text, drawn when no surface slot is set.
            content: []const u8 = "",
            key: ymui.id.Key = .none,
            tag: []const u8 = "",
            variant: ?Variant = null,
            size: ?tokens.ControlSize = null,
            disabled: bool = false,
            open_delay_ms: u32 = 500,
            close_delay_ms: u32 = 300,
            side: positioner.Side = .bottom,
            @"align": positioner.Align = .center,
            /// The card size before its first layout.
            surface_size: positioner.Size = .{ .w = 240, .h = 80 },
            motion: reduce_motion.MotionPolicy = .full,
            overrides: Overrides = .{},
            slots: Slots = .{},
        };

        pub fn show(
            cx: *Cx,
            src: std.builtin.SourceLocation,
            options: Options,
        ) parts.Error!Response {
            const size = cx.control_size(options.size);
            const variant = options.variant orelse .standard;
            const disabled = options.disabled or cx.scope_disabled();
            const ui = cx.core.ui;
            const id = try cx.core.make_id(src, options.key);
            const status = try cx.core.interact(src, id, disabled);
            const memory = try cx.core.state_at(Memory, id, 0, .{});

            var surface_hovered = false;
            if (memory.timing.is_shown()) {
                if (ui.box_of(memory.surface)) |box| surface_hovered = ui.pointer_in(box);
            }
            const escape = memory.timing.is_shown() and take_escape(ui);
            const reason = dismiss.check(
                .{ .escape = true, .outside_press = false },
                .{ .escape = escape },
            );
            const phase = memory.timing.update(.{
                .now_ms = ui.now_ms,
                .hovered = !disabled and (status.hovered or surface_hovered),
                .dismissed = reason != .none,
                .open_delay_ms = options.open_delay_ms,
                .close_delay_ms = options.close_delay_ms,
            });
            if (memory.timing.due_ms) |due_ms| ui.wake_at(due_ms, @src());

            const elapsed = ui.now_ms -| memory.stepped_ms;
            const dt_ms: u32 = @intCast(@min(elapsed, std.math.maxInt(u32)));
            memory.stepped_ms = ui.now_ms;
            _ = memory.presence.step(dt_ms, options.motion);
            if (memory.timing.is_shown()) {
                memory.presence.show(options.motion);
            } else {
                memory.presence.hide(options.motion);
            }
            if (memory.presence.is_animating()) ui.refresh(@src());

            const interaction: recipe.InteractionState = .{
                .hovered = status.hovered,
                .focused = status.focused,
                .focus_visible = status.focus_visible,
                .disabled = disabled,
                .open = memory.timing.is_shown(),
            };
            const trigger = resolve(cx, variant, size, interaction, .trigger, &options.overrides);
            {
                try cx.core.open_box(id, &trigger, .{
                    .semantic = trigger_role,
                    .accessible_label = options.label,
                    .tag = options.tag,
                    .state = interaction,
                });
                defer cx.core.close_box();
                cx.record(
                    id,
                    component_name,
                    @tagName(variant),
                    size,
                    interaction,
                    "trigger",
                    &trigger,
                );
                try cx.core.push_element_scope(id);
                defer cx.core.pop_element_scope(id);
                if (parts.slot_of(Cx, Part, &options.slots, .trigger)) |slot| {
                    try slot.invoke(cx, .{
                        .part = .trigger,
                        .style = &trigger,
                        .state = interaction,
                    });
                } else {
                    _ = try cx.core.text(@src(), .none, options.label, &trigger);
                }
            }

            var placement: positioner.Placement = .{
                .rect = .{},
                .side = options.side,
                .flipped = false,
                .shifted = false,
            };
            if (memory.presence.is_mounted()) {
                const anchor = ui.box_of(id) orelse ymui.metrics.Rect{};
                const card_size: positioner.Size = if (ui.box_of(memory.surface)) |box|
                    .{ .w = box.width, .h = box.height }
                else
                    options.surface_size;
                placement = positioner.place(
                    .{ .x = anchor.x, .y = anchor.y, .w = anchor.width, .h = anchor.height },
                    card_size,
                    .{ .w = ui.metrics.size.width, .h = ui.metrics.size.height },
                    .{ .side = options.side, .@"align" = options.@"align" },
                );
                memory.surface = try show_surface(
                    cx,
                    size,
                    variant,
                    interaction,
                    &options,
                    memory,
                    id,
                    placement,
                );
            } else {
                memory.surface = .none;
            }
            return switch (phase) {
                .closed => .closed,
                .opening => .opening,
                .open => .{ .open = placement },
                .closing => .closing,
            };
        }

        /// The floating card: the arrow, then the content or the surface slot.
        fn show_surface(
            cx: *Cx,
            size: tokens.ControlSize,
            variant: Variant,
            interaction: recipe.InteractionState,
            options: *const Options,
            memory: *const Memory,
            trigger_id: ymui.Id,
            placement: positioner.Placement,
        ) parts.Error!ymui.Id {
            var surface = resolve(cx, variant, size, interaction, .surface, &options.overrides);
            surface.opacity *= memory.presence.value();
            const arrow = resolve(cx, variant, size, interaction, .arrow, &options.overrides);
            var card = core.box_options(cx.core.ui, &surface, .{
                .semantic = a11y_role,
                .accessible_label = options.label,
                .tag = options.tag,
                .state = interaction,
            });
            // The surface opens after the trigger box closed, in the parent's id scope: a key made
            // from the trigger id keeps two cards of one parent apart.
            card.key = .{ .number = @backingInt(trigger_id) };
            const surface_id = try ymui.layer.Overlay.new()
                .layer(.tooltip)
                .origin(.{ .x = placement.rect.x, .y = placement.rect.y })
                .card(card)
                .begin(cx.core.ui, @src());
            defer ymui.layer.Overlay.end(cx.core.ui);
            cx.record(
                surface_id,
                component_name,
                @tagName(variant),
                size,
                interaction,
                "surface",
                &surface,
            );
            if (parts.slot_of(Cx, Part, &options.slots, .arrow)) |slot| {
                try slot.invoke(cx, .{ .part = .arrow, .style = &arrow, .state = interaction });
            } else {
                const arrow_id = try cx.core.open_part(@src(), .none, &arrow);
                cx.core.close_box();
                cx.record(
                    arrow_id,
                    component_name,
                    @tagName(variant),
                    size,
                    interaction,
                    "arrow",
                    &arrow,
                );
            }
            if (parts.slot_of(Cx, Part, &options.slots, .surface)) |slot| {
                try slot.invoke(cx, .{ .part = .surface, .style = &surface, .state = interaction });
            } else if (options.content.len > 0) {
                _ = try cx.core.text(@src(), .none, options.content, &surface);
            }
            return surface_id;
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
                Spec.HoverCardRecipe,
                &cx.theme.hover_card,
                &cx.theme.recipes.hover_card,
                variant,
                size,
                interaction,
                part,
                caller,
            );
        }
    };
}

/// Takes the first Escape press of the frame that no element took.
fn take_escape(ui: *ymui.Context) bool {
    for (ui.frame_events()) |*event| {
        if (event.handled) continue;
        switch (event.data) {
            .key => |key| if (key.code == .escape) {
                ui.handle(event, @src());
                return true;
            },
            else => {},
        }
    }
    return false;
}

test "titan: hover card timing opens after the delay and keeps the card under the pointer" {
    var timing: Timing = .{};
    const delays: Timing.Input = .{
        .now_ms = 0,
        .hovered = false,
        .open_delay_ms = 500,
        .close_delay_ms = 300,
    };
    var input = delays;
    input.hovered = true;
    try std.testing.expectEqual(Phase.opening, timing.update(input));
    try std.testing.expectEqual(500, timing.due_ms.?);
    input.now_ms = 499;
    try std.testing.expectEqual(Phase.opening, timing.update(input));
    input.now_ms = 500;
    try std.testing.expectEqual(Phase.open, timing.update(input));
    try std.testing.expectEqual(null, timing.due_ms);
    // The pointer leaves the trigger: the close timer runs; back on the card it stops.
    input.hovered = false;
    input.now_ms = 600;
    try std.testing.expectEqual(Phase.closing, timing.update(input));
    input.hovered = true;
    input.now_ms = 700;
    try std.testing.expectEqual(Phase.open, timing.update(input));
    input.hovered = false;
    input.now_ms = 800;
    try std.testing.expectEqual(Phase.closing, timing.update(input));
    input.now_ms = 1100;
    try std.testing.expectEqual(Phase.closed, timing.update(input));
    // A short hover never opens the card.
    input.hovered = true;
    input.now_ms = 2000;
    try std.testing.expectEqual(Phase.opening, timing.update(input));
    input.hovered = false;
    input.now_ms = 2100;
    try std.testing.expectEqual(Phase.closed, timing.update(input));
    try std.testing.expectEqual(null, timing.due_ms);
    // Escape closes the card until the pointer leaves.
    timing = .{ .phase = .open };
    input.hovered = true;
    input.dismissed = true;
    try std.testing.expectEqual(Phase.closed, timing.update(input));
    input.dismissed = false;
    input.now_ms = 5000;
    try std.testing.expectEqual(Phase.closed, timing.update(input));
    input.hovered = false;
    try std.testing.expectEqual(Phase.closed, timing.update(input));
    input.hovered = true;
    try std.testing.expectEqual(Phase.opening, timing.update(input));
}
