//! Press behavior: pointer and keyboard press, hover, active and visible focus. No look.

const std = @import("std");

pub const PressEvent = enum(u8) { none, pressed };

pub const PressInput = struct {
    hovered: bool = false,
    /// The pointer is held down on the element this frame.
    pointer_down: bool = false,
    /// The pointer went up inside the element after it went down inside.
    clicked: bool = false,
    /// Enter or Space while the element had focus.
    key_activated: bool = false,
    focused: bool = false,
    /// Focus came from the keyboard, so the ring shows.
    keyboard_focus: bool = false,
    disabled: bool = false,
    loading: bool = false,
};

pub const PressStatus = struct {
    hovered: bool = false,
    active: bool = false,
    focused: bool = false,
    focus_visible: bool = false,
    event: PressEvent = .none,

    pub fn pressed(status: PressStatus) bool {
        return status.event == .pressed;
    }
};

pub fn update(input: PressInput) PressStatus {
    const inert = input.disabled or input.loading;
    const focus_visible = input.focused and input.keyboard_focus;
    if (inert) return .{ .focused = input.focused, .focus_visible = focus_visible };
    return .{
        .hovered = input.hovered,
        .active = input.pointer_down or input.key_activated,
        .focused = input.focused,
        .focus_visible = focus_visible,
        .event = if (input.clicked or input.key_activated) .pressed else .none,
    };
}

test "titan: base press reports pointer and keyboard presses" {
    try std.testing.expect(update(.{ .hovered = true, .clicked = true }).pressed());
    try std.testing.expect(update(.{ .focused = true, .key_activated = true }).pressed());
    const held = update(.{ .hovered = true, .pointer_down = true });
    try std.testing.expect(held.active and !held.pressed());
    const off = update(.{ .hovered = true, .clicked = true, .disabled = true });
    try std.testing.expect(!off.pressed() and !off.hovered);
    try std.testing.expect(update(.{ .focused = true, .keyboard_focus = true }).focus_visible);
    try std.testing.expect(!update(.{ .focused = true }).focus_visible);
}
