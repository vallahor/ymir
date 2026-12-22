//! The dock's floating windows: one SDL window, renderer and context for each floating
//! window of the dock tree. They live in the main window's process and loop and use its host
//! link; the main renderer's wait gives each of them its own events (`Renderer.wait_with`).

const std = @import("std");
const ymui = @import("ymui");
const ymir_app = @import("ymir_app");
const gui = @import("gui");
const window = gui.window;
const input = gui.input;
const settings = gui.settings;

const App = ymir_app.App;
const Renderer = window.Renderer;
const dock = ymir_app.dock;
const assert = std.debug.assert;

const FloatWindows = @This();

comptime {
    assert(dock.FLOATS_MAX <= window.OTHERS_MAX);
    // Floating-window Renderers live on the heap so `app_loop` stays small on the main stack.
    assert(@sizeOf(FloatWindows) <= 256);
}

/// The smallest window side, in logical pixels.
const SIDE_MIN = 64;

const Slot = struct {
    renderer: Renderer,
    /// Owned: made at the window's open, destroyed at its close.
    ctx: *ymui.Context,
    schedule: ymui.renderer.Schedule,
};

/// Heap-allocated per open floating window so `app_loop` keeps `Renderer` arrays off the stack.
slots: [dock.FLOATS_MAX]?*Slot = @splat(null),
display: settings.Display,
paint_mode: window.PaintMode,

pub fn deinit(windows: *FloatWindows, gpa: std.mem.Allocator) void {
    for (0..dock.FLOATS_MAX) |slot| {
        if (windows.slots[slot] != null) windows.close(gpa, @intCast(slot));
    }
    windows.* = undefined;
}

/// Opens a window for each new floating window of the tree and closes each window that the
/// tree closed.
pub fn sync(
    windows: *FloatWindows,
    gpa: std.mem.Allocator,
    io: std.Io,
    app: *const App,
) window.InitError!void {
    for (app.dock.floats, 0..) |float, number| {
        const slot: u32 = @intCast(number);
        const shown = float.root != .none;
        const open = windows.slots[slot] != null;
        if (shown == open) continue;
        if (shown) {
            try windows.open_slot(gpa, io, slot, float.rect);
        } else {
            windows.close(gpa, slot);
        }
    }
}

fn open_slot(
    windows: *FloatWindows,
    gpa: std.mem.Allocator,
    io: std.Io,
    slot: u32,
    rect: dock.WindowRect,
) window.InitError!void {
    assert(windows.slots[slot] == null);
    const item = try gpa.create(Slot);
    errdefer gpa.destroy(item);
    try item.renderer.init(gpa, io, .{
        .title = "ymir",
        .width = side(rect.width),
        .height = side(rect.height),
        .paint_mode = windows.paint_mode,
        .display = windows.display,
        .position = .{ .x = rect.x, .y = rect.y, .width = rect.width, .height = rect.height },
        .shared = true,
    });
    errdefer item.renderer.deinit();
    item.ctx = try ymui.Context.create(gpa, windows.display.context_options());
    item.ctx.clipboard = input.clipboard;
    item.schedule = .{ .input = true };
    windows.slots[slot] = item;
}

fn side(length: i32) u16 {
    return @intCast(std.math.clamp(length, SIDE_MIN, std.math.maxInt(u16)));
}

fn close(windows: *FloatWindows, gpa: std.mem.Allocator, slot: u32) void {
    const item = windows.slots[slot] orelse unreachable;
    item.ctx.destroy(gpa);
    item.renderer.deinit();
    gpa.destroy(item);
    windows.slots[slot] = null;
}

/// The renderers by slot for the main renderer's wait.
pub fn renderers(windows: *FloatWindows) [dock.FLOATS_MAX]?*Renderer {
    var result: [dock.FLOATS_MAX]?*Renderer = @splat(null);
    for (&result, windows.slots) |*out, maybe_item| {
        if (maybe_item) |item| out.* = &item.renderer;
    }
    return result;
}

/// What the windows' events asked: a closed window docks its panels back, and a moved or
/// resized window keeps its new place in the tree.
pub fn update(windows: *FloatWindows, app: *App) void {
    for (windows.slots, 0..) |maybe_item, number| {
        const item = maybe_item orelse continue;
        const slot: u32 = @intCast(number);
        if (item.renderer.quit_request != null) {
            item.renderer.quit_request = null;
            app.dock_float_close(slot);
            continue;
        }
        const place = item.renderer.place();
        const rect: dock.WindowRect = .{
            .x = place.x,
            .y = place.y,
            .width = place.width,
            .height = place.height,
        };
        if (!std.meta.eql(rect, app.dock.floats[slot].rect)) app.dock_float_place(slot, rect);
    }
}

/// The milliseconds until the first window's frame is due; null: none is due.
pub fn delay(windows: *FloatWindows) ?u32 {
    var result: ?u32 = null;
    for (windows.slots) |maybe_item| {
        const item = maybe_item orelse continue;
        const pending = item.renderer.expose_pending;
        const due = item.renderer.frame_delay(item.schedule, if (pending) .now else .none) orelse
            continue;
        result = @min(result orelse due, due);
    }
    return result;
}

/// Draws each window whose frame is due, with the theme of the main window's `main_ctx` and
/// the app's fonts; `changed` (the main window drew) makes each window due. True when a
/// window's frame changed what the main window shows.
pub fn draw(
    windows: *FloatWindows,
    app: *App,
    main_ctx: *const ymui.Context,
    changed: bool,
    err_out: *std.Io.Writer,
) !bool {
    var main_due = false;
    for (windows.slots, 0..) |maybe_item, number| {
        const item = maybe_item orelse continue;
        const renderer = &item.renderer;
        const events = renderer.event_list.events.items.len;
        if (events > 0 and renderer.input_due(item.ctx)) item.schedule.input = true;
        const pending = changed or renderer.expose_pending;
        if (renderer.frame_delay(item.schedule, if (pending) .now else .none) != 0) continue;
        item.ctx.options.theme = main_ctx.options.theme;
        const ui = renderer.fonts.set_family(false, app.fonts.family(.ui));
        const code = renderer.fonts.set_family(true, app.fonts.family(.code));
        if (ui.changed or code.changed) renderer.atlas.reset();
        renderer.fonts.set_interface_size(app.ui_font);
        renderer.fonts.set_code_size(app.code_font);
        var screen = app.float_screen(@intCast(number));
        const frame = ymui.renderer.run_frame(item.ctx, renderer, &screen) catch |err| {
            const grew = switch (err) {
                // The window keeps its last frame; the next event draws again.
                error.ElementsFull, error.CommandsFull, error.StateFull, error.TextFull => full: {
                    std.log.warn("a floating frame is over its budget: {t}", .{err});
                    break :full false;
                },
                error.LayoutFailed => item.ctx.recover_layout_error(renderer.gpa, err_out),
                else => |other| return other,
            };
            renderer.event_list.clear();
            item.schedule = if (grew) .{ .input = true } else .{};
            continue;
        };
        item.schedule = .after_frame_interval(&frame, renderer.now_ms(), renderer.refresh_ms);
        if (app.take_dock_redraw() or app.intent != .none) main_due = true;
    }
    return main_due;
}
