//! The GUI client's renderer on SDL3: the pixel painter of the ymui commands (`paint`), the
//! SDL events as ymui events (`input`) and the window with its frame loop (`window`). It
//! imports no server code; the app screens and the wire client come from `ui/app` and
//! `ui/client` (the headless fixture decodes its lines with the client's decoder).

const std = @import("std");

pub const font = @import("font.zig");
pub const gpu_shapes = @import("gpu_shapes.zig");
pub const paint = @import("paint.zig");
pub const measure_cache = @import("measure_cache.zig");
pub const ImageStore = @import("image_store.zig");
pub const input = @import("input.zig");
pub const window = @import("window.zig");
pub const png = @import("png.zig");
pub const frame_diff = @import("frame_diff.zig");
pub const SoftCanvas = @import("soft_canvas.zig");
pub const frame_stats = @import("frame_stats.zig");
pub const exit_report = @import("exit_report.zig");
pub const memory_limits = @import("memory_limits.zig");
pub const LargePageAllocator = @import("LargePageAllocator.zig");
pub const settings = @import("settings.zig");
pub const headless = @import("headless.zig");
pub const headless_agent = @import("headless_agent.zig");
pub const headless_fixture = @import("headless_fixture.zig");
pub const system_font = @import("system_font.zig");
pub const memory_pressure = @import("memory_pressure.zig");
pub const pacing = @import("pacing.zig");
pub const power = @import("power.zig");
pub const process_metrics = @import("process_metrics.zig");
pub const perf_hud = @import("perf_hud.zig");
pub const apple_speech = @import("apple_speech.zig");
pub const a11y_platform = @import("a11y_platform.zig");
pub const UpdateCheck = @import("UpdateCheck.zig");
pub const ScratchWatch = @import("ScratchWatch.zig");
pub const dictation_state = @import("dictation_state.zig");
pub const native_menu = @import("native_menu.zig");
pub const native_notify = @import("native_notify.zig");
test {
    // Not `window`: it calls SDL, and the tests link no SDL.
    _ = font;
    _ = gpu_shapes;
    _ = paint;
    _ = ImageStore;
    _ = @import("paste_image.zig");
    _ = input;
    _ = png;
    _ = SoftCanvas;
    _ = frame_stats;
    _ = exit_report;
    _ = @import("exit_report_test.zig");
    _ = LargePageAllocator;
    _ = settings;
    _ = headless;
    _ = headless_agent;
    _ = headless_fixture;
    _ = @import("pacing.zig");
    _ = @import("power.zig");
    _ = @import("scroll.zig");
    _ = @import("scroll_hint.zig");
    _ = @import("damage.zig");
    _ = @import("replay.zig");
    _ = @import("paint_test.zig");
    _ = @import("key_hint_ink_test.zig");
    _ = @import("measure_cache_test.zig");
    _ = @import("input_test.zig");
    _ = @import("font_test.zig");
    _ = @import("system_font_test.zig");
    _ = @import("golden_test.zig");
    _ = memory_pressure;
    _ = process_metrics;
    _ = perf_hud;
    _ = apple_speech;
    _ = a11y_platform;
    _ = @import("a11y_platform_test.zig");
    _ = UpdateCheck;
    _ = ScratchWatch;
    _ = dictation_state;
    _ = native_menu;
    _ = native_notify;
}
