//! Titan (L3): the UI framework that the app design system (`ui/app/components/`) and the
//! screens (`ui/app/`) import. It works for the GUI and the TUI: it has no SDL or GPU code. It
//! re-exports the core (L1) types a screen needs, so `ui/app/` can import `titan` only
//! (docs/design/titan-design-system.md section 9.1). `zig build layer_check` keeps the
//! import directions.

const std = @import("std");
const ymui = @import("ymui");

pub const levi = @import("levi");

pub const base = @import("base/root.zig");
pub const tokens = @import("tokens/root.zig");
pub const controls = @import("controls/root.zig");
pub const overlays = @import("overlays/root.zig");
pub const containers = @import("containers/root.zig");
pub const shell = @import("shell/root.zig");
pub const content = @import("content/root.zig");
pub const layout = @import("layout/root.zig");
pub const testing = @import("testing/root.zig");

pub const metrics = ymui.metrics;
pub const event = ymui.event;
pub const command = ymui.command;
pub const id = ymui.id;
pub const a11y = ymui.a11y;
pub const focus = ymui.focus;
pub const scroll = ymui.scroll;
pub const text_edit = ymui.text_edit;
pub const text_wrap = ymui.text_wrap;
pub const animation = ymui.animation;
pub const renderer = ymui.renderer;
pub const view = ymui.view;
pub const zones = ymui.zones;

pub const Context = ymui.Context;
pub const Id = ymui.Id;
/// The key of a retained state slot or a keyed child.
pub const Key = ymui.id.Key;
/// A keyboard key of an input event.
pub const KeyEvent = ymui.event.Key;
pub const Event = ymui.Event;
pub const EventList = ymui.EventList;
pub const Metrics = ymui.Metrics;
pub const Rect = ymui.metrics.Rect;
pub const Size = ymui.metrics.Size;
pub const Point = ymui.metrics.Point;
pub const Unit = ymui.metrics.Unit;
pub const Color = ymui.command.Rgba;

test {
    std.testing.refAllDecls(@This());
}
test "titan: levi re-export exposes Style, LayoutStore, LayoutEnv, and BoxRect" {
    const style = levi.Style.flex_row().w_px(100).h_px(20);
    const env: levi.LayoutEnv = .{ .scale_factor = 1.0, .rem_px = 16.0 };
    const box: levi.BoxRect = .{ .x = 0, .y = 0, .width = 100, .height = 20 };
    try std.testing.expectEqual(levi.Display.flex, style.display);
    try std.testing.expectEqual(@as(f32, 16.0), env.rem(1.0));
    try std.testing.expect(box.contains(10, 10));
    _ = levi.LayoutStore;
    _ = levi.BoxExtra;
    _ = levi.MeasureKey;
    _ = levi.solve;
    _ = levi.round_tree;
}
