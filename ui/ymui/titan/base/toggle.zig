//! Toggle behavior: on, off and indeterminate values. No look.

const std = @import("std");

pub const ToggleValue = enum(u8) {
    off,
    on,
    indeterminate,

    /// The value after one activation: indeterminate goes to on.
    pub fn next(value: ToggleValue) ToggleValue {
        return switch (value) {
            .off, .indeterminate => .on,
            .on => .off,
        };
    }

    pub fn from_bool(on: bool) ToggleValue {
        return if (on) .on else .off;
    }
};

pub const ToggleEvent = enum(u8) { none, changed };

pub const Toggle = struct {
    value: ToggleValue = .off,

    pub fn activate(toggle: *Toggle, pressed: bool, disabled: bool) ToggleEvent {
        if (!pressed or disabled) return .none;
        toggle.value = toggle.value.next();
        return .changed;
    }

    pub fn checked(toggle: Toggle) bool {
        return toggle.value == .on;
    }
};

test "titan: base toggle cycles values and ignores disabled presses" {
    var t: Toggle = .{ .value = .indeterminate };
    try std.testing.expectEqual(ToggleEvent.changed, t.activate(true, false));
    try std.testing.expect(t.checked());
    try std.testing.expectEqual(ToggleEvent.none, t.activate(true, true));
    try std.testing.expectEqual(ToggleEvent.none, t.activate(false, false));
    _ = t.activate(true, false);
    try std.testing.expectEqual(ToggleValue.off, t.value);
}
