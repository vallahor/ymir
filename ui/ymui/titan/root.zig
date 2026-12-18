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
pub const cached = layout.cached.cached;
pub const CachedKey = layout.cached.CachedKey;
pub const List = layout.List;
pub const MeasuredList = layout.MeasuredList;
pub const ScrollArea = layout.ScrollArea;
pub const recipe = @import("recipe.zig");
pub const state = @import("state.zig");
pub const scope = @import("scope.zig");
pub const parts = @import("parts.zig");
pub const recipes = @import("recipes.zig");
pub const core = @import("core.zig");
pub const ds = @import("ds.zig");
pub const inspector = @import("inspector.zig");

pub const Recipe = recipe.Recipe;
pub const StylePatch = recipe.StylePatch;
pub const InteractionState = recipe.InteractionState;
pub const ResolvedStyle = recipe.ResolvedStyle;
pub const PartOverrides = parts.PartOverrides;
pub const PartSlots = parts.PartSlots;
pub const Runtime = core.Runtime;
pub const CoreContext = core.CoreContext;
pub const DefaultDesignSystem = ds.DefaultDesignSystem;
pub const validate_design_system = ds.validate_design_system;
pub const With = ds.With;
/// The controls of the default design system, for screens that need no custom one.
pub const ui = With(DefaultDesignSystem);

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
    _ = @import("tokens/tokens.zig");
    _ = @import("tokens/loader.zig");
    _ = @import("tokens/system_appearance.zig");
    _ = @import("recipe.zig");
    _ = @import("state.zig");
    _ = @import("scope.zig");
    _ = @import("parts.zig");
    _ = @import("base/root.zig");
    _ = @import("recipes.zig");
    _ = @import("core.zig");
    _ = @import("ds.zig");
    _ = @import("inspector.zig");
    _ = @import("overlays/root.zig");
    _ = @import("containers/root.zig");
    _ = @import("content/root.zig");
    _ = @import("layout/root.zig");
    _ = @import("testing/wp10b_test.zig");
    _ = @import("testing/wp10c_test.zig");
    _ = @import("testing/wp10d_test.zig");
    _ = @import("controls/root.zig");
    _ = @import("testing/story.zig");
    _ = @import("external_ds_test.zig");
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
