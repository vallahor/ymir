//! Named parts and replaceable slots. A component names its parts with an enum; a caller
//! patches the style of any part (`PartOverrides`) or replaces what a part draws (`PartSlots`).
//! A slot is a borrowed data pointer and a function, valid for the one call that takes it.

const std = @import("std");
const ymui = @import("ymui");
const recipe = @import("recipe.zig");

pub const Error = ymui.context.Error || error{
    StateFull,
    TypeMismatch,
    OverrideStackFull,
    ProviderStackFull,
    DesignSystemSlotsFull,
    ElementScopeFull,
};

pub fn PartOverrides(comptime Extra: type, comptime Part: type) type {
    return std.enums.EnumFieldStruct(
        Part,
        ?recipe.StylePatch(Extra),
        @as(?recipe.StylePatch(Extra), null),
    );
}

/// The caller patch of `part`, or null.
pub fn patch_of(
    comptime Extra: type,
    comptime Part: type,
    overrides: *const PartOverrides(Extra, Part),
    part: Part,
) ?*const recipe.StylePatch(Extra) {
    switch (part) {
        inline else => |tag| {
            if (@field(overrides.*, @tagName(tag))) |*patch| return patch;
            return null;
        },
    }
}

pub fn SlotContext(comptime Part: type) type {
    return struct {
        part: Part,
        style: *const recipe.ResolvedStyle,
        state: recipe.InteractionState,
    };
}

pub fn Slot(comptime Cx: type, comptime Part: type) type {
    return struct {
        data: *const anyopaque,
        render_fn: *const fn (data: *const anyopaque, cx: *Cx, slot: SlotContext(Part)) Error!void,

        pub fn invoke(slot: @This(), cx: *Cx, context: SlotContext(Part)) Error!void {
            return slot.render_fn(slot.data, cx, context);
        }
    };
}

pub fn PartSlots(comptime Cx: type, comptime Part: type) type {
    return std.enums.EnumFieldStruct(Part, ?Slot(Cx, Part), @as(?Slot(Cx, Part), null));
}

pub fn slot_of(
    comptime Cx: type,
    comptime Part: type,
    slots: *const PartSlots(Cx, Part),
    part: Part,
) ?Slot(Cx, Part) {
    switch (part) {
        inline else => |tag| return @field(slots.*, @tagName(tag)),
    }
}

/// A slot that calls `render(data, cx, slot)` with the typed data.
pub fn make_slot(
    comptime Cx: type,
    comptime Part: type,
    comptime T: type,
    data: *const T,
    comptime render: fn (data: *const T, cx: *Cx, slot: SlotContext(Part)) Error!void,
) Slot(Cx, Part) {
    const Wrap = struct {
        fn call(raw: *const anyopaque, cx: *Cx, slot: SlotContext(Part)) Error!void {
            const typed: *const T = @ptrCast(@alignCast(raw));
            return render(typed, cx, slot);
        }
    };
    return .{ .data = data, .render_fn = &Wrap.call };
}

test "titan: part overrides and slots are optional fields per part" {
    const Part = enum { root, label, icon };
    const Extra = enum { glow };
    const overrides: PartOverrides(Extra, Part) = .{ .label = .{ .type_role = .label_strong } };
    try std.testing.expect(patch_of(Extra, Part, &overrides, .root) == null);
    try std.testing.expectEqual(
        recipe.TypeRef.label_strong,
        patch_of(Extra, Part, &overrides, .label).?.type_role.?,
    );

    const Cx = struct { calls: u32 };
    const Data = struct { add: u32 };
    const render = struct {
        fn run(data: *const Data, cx: *Cx, slot: SlotContext(Part)) Error!void {
            _ = slot;
            cx.calls += data.add;
        }
    }.run;
    const data: Data = .{ .add = 3 };
    const slots: PartSlots(Cx, Part) = .{ .icon = make_slot(Cx, Part, Data, &data, render) };
    var cx: Cx = .{ .calls = 0 };
    const style: recipe.ResolvedStyle = .{};
    try std.testing.expect(slot_of(Cx, Part, &slots, .root) == null);
    try slot_of(Cx, Part, &slots, .icon).?.invoke(
        &cx,
        .{ .part = .icon, .style = &style, .state = .{} },
    );
    try std.testing.expectEqual(3, cx.calls);
}
