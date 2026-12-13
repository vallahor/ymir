//! Run through tools/gui_scroll_probe.zig. Only this process's SDL queue receives input.
const std = @import("std");
const c = @import("sdl");
const gui = @import("gui");
const ymui = @import("ymui");
const app_mod = @import("ymir_app");
const wire = @import("ymir_client").wire;
const Renderer = gui.window.Renderer;

fn paint(r: *Renderer, app: *app_mod.App, ctx: *ymui.Context) !ymui.Frame {
    try r.begin_frame();
    r.sample = .{};
    const frame = try app_mod.frame(app, ctx, .{
        .metrics = r.metrics(),
        .measure = .of(r),
        .events = r.events(),
        .now_ms = r.now_ms(),
    });
    try r.end_frame(&frame);
    return frame;
}

fn receipt(stage: []const u8, r: *Renderer, app: *app_mod.App, frame: ymui.Frame) !void {
    var w: c_int = 0;
    var h: c_int = 0;
    if (!c.SDL_GetCurrentRenderOutputSize(r.sdl_renderer, &w, &h)) return error.NoDrawable;
    const work = r.last_paint;
    const calls = r.sample.calls;
    var dirty_px: u64 = 0;
    for (0..r.grid.rows) |y| for (0..r.grid.columns) |x| {
        if (r.grid.is_dirty(@intCast(x), @intCast(y))) {
            const tile = r.grid.tile_rect(@intCast(x), @intCast(y));
            dirty_px += @intCast(tile.width * tile.height);
        }
    };
    const hint = frame.scroll_hints.first() orelse return error.NoTimeline;
    std.debug.print("{s} sdl_window={d} present={d} logical={d}x{d} drawable={d}x{d}" ++
        " density={d} first={d} offset={d} dy={d} dirty={d}/{d} copied_px={d} copies={d}" ++
        " dirty_px={d} repaint_px={d} composite={d} sdl_fill={d} texture={d}" ++
        " flush={d} atlas_rgba_bytes={d}\n", .{
        stage,
        c.SDL_GetWindowID(r.window),
        r.presents,
        r.scale.logical.width,
        r.scale.logical.height,
        w,
        h,
        frame.metrics.density,
        app.view.last_first,
        hint.offset_y,
        r.cells.dy,
        work.dirty_tiles,
        work.total_tiles,
        work.scroll_pixels,
        work.scroll_copies,
        dirty_px,
        work.repaint_pixels,
        work.composites,
        calls.fill,
        calls.texture,
        calls.flush,
        calls.upload_rgba_bytes,
    });
}

// Track the second line of the fixture's user bubble. It stays visible when the
// first line scrolls out. Save its scalar coordinate before the next frame.
fn anchor_y_px(frame: ymui.Frame) !f32 {
    for (frame.commands) |cmd| {
        if (cmd.kind != .text) continue;
        if (std.mem.eql(u8, frame.bytes(cmd.kind.text.text), "and fix them"))
            return cmd.box.y * frame.metrics.density;
    }
    return error.MissingAnchor;
}

// These are destination pixels on the retained target, not GPU or scanout counts.
// Clean tiles need no update. Of the dirty overlap, only scroll_pixels avoided repaint.
fn wheel_overlap(r: *const Renderer, before_y: f32, frame: ymui.Frame) !void {
    const dy = before_y - try anchor_y_px(frame);
    if (dy <= 0 or dy != @trunc(dy)) return error.NonIntegralDisplacement;
    if (r.cells.phase != .ready or dy != @as(f32, @floatFromInt(r.cells.dy)))
        return error.DisplacementMismatch;
    const viewport = r.cells.viewport;
    if (r.cells.dy >= viewport.height) return error.NoOverlap;
    // A positive scroll offset moves ink up: exclude the exposed bottom strip.
    var overlap = viewport;
    overlap.height -= r.cells.dy;
    const total: u64 = @intCast(overlap.width * overlap.height);
    var dirty: u64 = 0;
    for (0..r.grid.rows) |row| for (0..r.grid.columns) |column| {
        const x: u32 = @intCast(column);
        const y: u32 = @intCast(row);
        if (!r.grid.is_dirty(x, y)) continue;
        const common = r.grid.tile_rect(x, y).intersect(overlap);
        dirty += @intCast(common.width * common.height);
    };
    const copied = r.last_paint.scroll_pixels;
    if (dirty > total or copied > dirty) return error.InvalidOverlapCounts;
    const clean = total - dirty;
    std.debug.print("wheel_overlap viewport_px={d},{d},{d},{d} content_dy_px={d} " ++
        "total_px={d} clean_px={d} dirty_px={d} copied_px={d} " ++
        "clean_plus_copied_over_total={d}/{d} copied_over_dirty={d}/{d}\n", .{
        viewport.x, viewport.y, viewport.width, viewport.height, -r.cells.dy,
        total,      clean,      dirty,          copied,          clean + copied,
        total,      copied,     dirty,
    });
    if (dirty == 0) return error.NoDirtyOverlap;
}

// The script captures only this window while the presented frame is unchanged.
extern fn sel_registerName([*:0]const u8) *anyopaque;
// Typed Objective-C ABI for -[NSWindow windowNumber] (NSInteger, no arguments).
extern fn objc_msgSend(*anyopaque, *anyopaque) isize;
extern fn CGPreflightScreenCaptureAccess() bool;

extern const kCFRunLoopDefaultMode: *const anyopaque;
extern fn CFRunLoopRunInMode(*const anyopaque, f64, u8) i32;

fn pump() void {
    c.SDL_PumpEvents();
    if (@import("builtin").os.tag == .macos)
        _ = CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.010, 0);
    c.SDL_Delay(10);
}

fn own_cocoa_window(r: *Renderer) ?*anyopaque {
    const props = c.SDL_GetWindowProperties(r.window);
    return c.SDL_GetPointerProperty(props, c.SDL_PROP_WINDOW_COCOA_WINDOW_POINTER, null);
}

fn order_for_capture(r: *Renderer) !void {
    if (@import("builtin").os.tag != .macos) return;
    const native = own_cocoa_window(r) orelse return error.NoCocoaWindow;
    // Nonactivating SDL windows can start behind an opaque app. Order only this
    // window forward, without making it key or asking the application to activate.
    const send_void: *const fn (*anyopaque, *anyopaque) callconv(.c) void = @ptrCast(&objc_msgSend);
    send_void(native, sel_registerName("orderFrontRegardless"));
}

fn capture_marker(r: *Renderer, buf: []u8) ![]const u8 {
    if (@import("builtin").os.tag != .macos) return "not macOS\n";
    if (!CGPreflightScreenCaptureAccess()) return "Screen Recording access unavailable\n";
    const native = own_cocoa_window(r) orelse return "no Cocoa window\n";
    const id = objc_msgSend(native, sel_registerName("windowNumber"));
    if (id <= 0) return "no window number\n";
    // NSWindowOcclusionStateVisible: at least part of our own window is visible.
    const state = objc_msgSend(native, sel_registerName("occlusionState"));
    if (state & 2 == 0) return error.WindowNotVisible;
    const v = r.cells.viewport;
    return std.mem.print(buf, "{d} {d} {d} {d} {d} {d} {d}\n", .{
        id, r.target_width, r.target_height, v.x, v.y, v.width, v.height,
    });
}

fn pause(r: *Renderer, comptime phase: []const u8) !void {
    // Let Cocoa commit its pending layer transaction. Do not draw a different frame.
    const start = c.SDL_GetTicks();
    while (c.SDL_GetTicks() - start < 500) pump();
    var buf: [128]u8 = undefined;
    const io = r.io;
    const cwd = std.Io.Dir.cwd();
    try cwd.writeFile(io, .{ .sub_path = phase ++ ".ready", .data = try capture_marker(r, &buf) });
    for (0..500) |_| {
        cwd.access(io, phase ++ ".ack", .{}) catch |err| switch (err) {
            error.FileNotFound => {
                pump();
                continue;
            },
            else => return err,
        };
        return;
    }
    return error.CaptureTimeout;
}

fn send(r: *Renderer, e: *c.SDL_Event) !void {
    if (!c.SDL_PushEvent(e)) return error.QueueRejected;
    if (try r.wait(500, &.{}) != .input) return error.NoInput;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    var r: Renderer = undefined;
    try r.init(gpa, init.io, .{
        .width = 1200,
        .height = 680,
        .display = .{ .reduce_motion = true, .font_scale_percent = 200 },
    });
    defer r.deinit();
    try order_for_capture(&r);
    r.observing = true;
    var app: app_mod.App = .init(gpa);
    defer app.deinit();
    const Fixture = struct {
        sessions: []const wire.SessionSummary,
        current: []const u8,
        snapshot: wire.Snapshot,
    };
    const bytes = @embedFile("testdata/app_fixture.json");
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const arena = init.arena.allocator();
    const fixture = try std.json.parseFromSliceLeaky(Fixture, arena, bytes, options);
    try app.set_sessions(fixture.sessions);
    try app.set_current(fixture.current);
    try app.timeline.load(init.arena.allocator(), fixture.snapshot);
    app.focus = .composer;
    const ctx = try ymui.Context.create(gpa, r.display.context_options());
    defer ctx.destroy(gpa);
    _ = try paint(&r, &app, ctx);
    _ = try r.wait(50, &.{});
    _ = try paint(&r, &app, ctx);
    app.view.cursor = 0;
    _ = try paint(&r, &app, ctx);
    const id = c.SDL_GetWindowID(r.window);
    if (id == 0) return error.NoWindow;
    const list = ctx.box_of(ctx.find_tag("timeline") orelse return error.NoTimeline) orelse
        return error.NoTimeline;
    var event = std.mem.zeroes(c.SDL_Event);
    event.wheel = .{
        .type = c.SDL_EVENT_MOUSE_WHEEL,
        .windowID = id,
        .mouse_x = list.x + 2,
        .mouse_y = list.y + 2,
        .y = -1,
    };
    try send(&r, &event);
    // Visit both positions with real wheel input before measuring either one.
    _ = try paint(&r, &app, ctx);
    if (app.view.last_first != 1) return error.NoWheel;
    event.wheel.y = 1;
    try send(&r, &event);
    _ = try paint(&r, &app, ctx);
    const ready = try paint(&r, &app, ctx);
    try receipt("ready", &r, &app, ready);
    if (app.view.last_first != 0 or r.last_paint.dirty_tiles != 0 or
        r.sample.calls.upload != 0) return error.NotSettled;
    const before_y = try anchor_y_px(ready);
    try pause(&r, "before");
    event.wheel.y = -1;
    try send(&r, &event);
    const wheel = try paint(&r, &app, ctx);
    try receipt("wheel", &r, &app, wheel);
    try pause(&r, "after");
    try wheel_overlap(&r, before_y, wheel);
    const work = r.last_paint;
    if (app.view.last_first != 1 or work.fallback or work.scroll_pixels == 0 or
        work.scroll_copies == 0 or work.repaint_pixels == 0 or r.sample.calls.upload != 0)
        return error.NoWarmReuse;

    event.text = .{ .type = c.SDL_EVENT_TEXT_INPUT, .windowID = id, .text = "x" };
    try send(&r, &event);
    try receipt("edit", &r, &app, try paint(&r, &app, ctx));
    if (!std.mem.eql(u8, app.composer.text(), "x")) return error.NoComposerEdit;
    if (!c.SDL_SetWindowSize(r.window, 1201, 680)) return error.ResizeFailed;
    for (0..10) |_| {
        _ = try r.wait(100, &.{});
        if (r.scale.logical.width == 1201) break;
    } else return error.ResizeFailed;
    try receipt("resize", &r, &app, try paint(&r, &app, ctx));
}
