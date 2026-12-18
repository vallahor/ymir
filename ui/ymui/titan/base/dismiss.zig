//! Dismiss behavior: close a layer on Escape, a press outside, or focus loss. No look.

const std = @import("std");

pub const DismissReason = enum(u8) { none, escape, outside_press, focus_loss };

pub const DismissPolicy = struct {
    escape: bool = true,
    outside_press: bool = true,
    focus_loss: bool = false,
};

pub const DismissInput = struct {
    escape: bool = false,
    /// A pointer went down outside the layer and outside its anchor.
    pointer_down_outside: bool = false,
    focus_left: bool = false,
};

/// The first reason that applies, in the order Escape, outside press, focus loss.
pub fn check(policy: DismissPolicy, input: DismissInput) DismissReason {
    if (policy.escape and input.escape) return .escape;
    if (policy.outside_press and input.pointer_down_outside) return .outside_press;
    if (policy.focus_loss and input.focus_left) return .focus_loss;
    return .none;
}

test "titan: base dismiss follows the policy" {
    try std.testing.expectEqual(
        DismissReason.escape,
        check(.{}, .{ .escape = true, .pointer_down_outside = true }),
    );
    try std.testing.expectEqual(
        DismissReason.outside_press,
        check(.{}, .{ .pointer_down_outside = true }),
    );
    try std.testing.expectEqual(DismissReason.none, check(.{}, .{ .focus_left = true }));
    try std.testing.expectEqual(
        DismissReason.focus_loss,
        check(.{ .focus_loss = true }, .{ .focus_left = true }),
    );
    try std.testing.expectEqual(
        DismissReason.none,
        check(.{ .escape = false }, .{ .escape = true }),
    );
}
