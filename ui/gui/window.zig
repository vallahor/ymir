//! The GUI renderer: the ymui renderer contract on an SDL3 window. A frame clears the window,
//! paints the commands (`paint.zig`) and presents. The loop sleeps in `SDL_WaitEvent` until an
//! event, a timer of the frame or a wake of the host watch. The layout unit is the logical pixel
//! (SDL window coordinates); the paint is in physical pixels, so HiDPI text and edges are sharp.
//!
//! The tests do not open a window: they cover `paint.zig` and `input.zig`, which take the SDL
//! types only. This file calls SDL and is not in a test build.

const std = @import("std");
const builtin = @import("builtin");
const ymui = @import("ymui");
const c = @import("sdl");
const paint = @import("paint.zig");
const input = @import("input.zig");

const assert = std.debug.assert;
const log = std.log.scoped(.gui);
const Frame = ymui.Frame;
const Wake = ymui.renderer.Wake;
const Rgba = ymui.command.Rgba;
const PointerShape = ymui.command.PointerShape;
const Caret = ymui.command.Caret;
const PixelRect = paint.PixelRect;

pub const Error = error{SdlFailed};
pub const WaitError = Error || ymui.event.Error || std.Thread.SpawnError || error{OutOfMemory};

pub const Options = struct {
    title: [:0]const u8 = "ymir",
    /// The first size of the window, in logical pixels.
    width: u16 = 1200,
    height: u16 = 800,
};

/// The SDL events one wait takes; the rest wake the next wait.
const EVENTS_PER_WAIT_MAX = 1024;
pub const TITLE_BYTES_MAX = 256;
/// A longer copy does not go to the clipboard: a cut copy would paste a part with no sign.
pub const CLIPBOARD_BYTES_MAX = 16 << 20;
/// A paste keeps this much of the clipboard and says that it is cut.
pub const PASTE_BYTES_MAX = 8 << 20;
/// The glyphs of the font atlas: ASCII from the space to the tilde.
const ATLAS_FIRST = 0x20;
const ATLAS_LAST = 0x7e;
const ATLAS_GLYPHS = ATLAS_LAST - ATLAS_FIRST + 1;
/// The cells one text command draws; a longer text is cut (no window is that wide).
const TEXT_CELLS_MAX = 2048;
/// The host watch's longest sleep: the most time a stop waits for the thread.
const WATCH_POLL_MS = 200;

pub const Renderer = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    window: *c.SDL_Window,
    sdl_renderer: *c.SDL_Renderer,
    /// The built-in font's glyphs, white on clear, in one row: the text draws from it.
    atlas: *c.SDL_Texture,
    scale: paint.Scale,
    theme: ymui.command.Theme = .default,
    event_list: ymui.EventList = .empty,
    /// The window closed or the app quit: the loop ends.
    quit_requested: bool = false,
    /// The SDL event type of the host watch's wake.
    wake_type: u32,
    text_input_on: bool = false,
    pointer: PointerShape = .default,
    cursors: std.EnumArray(PointerShape, ?*c.SDL_Cursor) = .initFill(null),
    title: [TITLE_BYTES_MAX + 1]u8 = undefined,
    title_len: u16 = 0,
    /// Started at the first wait with a handle.
    watch: ?*HostWatch = null,

    pub const support_mouse = true;
    pub const support_hover = true;
    pub const support_ime_rect = true;

    /// Opens the window. `deinit` closes it.
    pub fn init(r: *Renderer, gpa: std.mem.Allocator, io: std.Io, options: Options) Error!void {
        if (!c.SDL_Init(c.SDL_INIT_VIDEO)) return sdl_error("SDL_Init");
        errdefer c.SDL_Quit();
        const flags = c.SDL_WINDOW_RESIZABLE | c.SDL_WINDOW_HIGH_PIXEL_DENSITY;
        const window = c.SDL_CreateWindow(
            options.title,
            options.width,
            options.height,
            flags,
        ) orelse
            return sdl_error("SDL_CreateWindow");
        errdefer c.SDL_DestroyWindow(window);
        const sdl_renderer = c.SDL_CreateRenderer(window, null) orelse
            return sdl_error("SDL_CreateRenderer");
        errdefer c.SDL_DestroyRenderer(sdl_renderer);
        // Present waits for the display; without vsync (a driver that has none) it does not.
        if (!c.SDL_SetRenderVSync(sdl_renderer, 1))
            log.info("no vsync: {s}", .{std.mem.span(c.SDL_GetError())});
        if (!c.SDL_SetRenderDrawBlendMode(sdl_renderer, c.SDL_BLENDMODE_BLEND))
            return sdl_error("SDL_SetRenderDrawBlendMode");
        const wake_type = c.SDL_RegisterEvents(1);
        if (wake_type == 0) return sdl_error("SDL_RegisterEvents");
        const atlas = c.SDL_CreateTexture(
            sdl_renderer,
            c.SDL_PIXELFORMAT_RGBA8888,
            c.SDL_TEXTUREACCESS_TARGET,
            ATLAS_GLYPHS * paint.GLYPH_PIXELS,
            paint.GLYPH_PIXELS,
        ) orelse return sdl_error("SDL_CreateTexture");
        errdefer c.SDL_DestroyTexture(atlas);
        r.* = .{
            .gpa = gpa,
            .io = io,
            .window = window,
            .sdl_renderer = sdl_renderer,
            .atlas = atlas,
            .scale = .{
                .logical = .{
                    .width = @floatFromInt(options.width),
                    .height = @floatFromInt(options.height),
                },
            },
            .wake_type = wake_type,
        };
        try r.bake_atlas();
        r.take_scale();
    }

    pub fn deinit(r: *Renderer) void {
        if (r.watch) |watch| {
            watch.stop();
            r.gpa.destroy(watch);
        }
        for (std.enums.values(PointerShape)) |shape| {
            if (r.cursors.get(shape)) |cursor| c.SDL_DestroyCursor(cursor);
        }
        r.event_list.deinit(r.gpa);
        c.SDL_DestroyTexture(r.atlas);
        c.SDL_DestroyRenderer(r.sdl_renderer);
        c.SDL_DestroyWindow(r.window);
        c.SDL_Quit();
        r.* = undefined;
    }

    /// Draws the font's glyphs into the atlas: at the start, and again when the GPU lost the
    /// render targets.
    fn bake_atlas(r: *Renderer) Error!void {
        var glyphs: [ATLAS_GLYPHS + 1]u8 = undefined;
        for (glyphs[0..ATLAS_GLYPHS], 0..) |*glyph, index| glyph.* = @intCast(ATLAS_FIRST + index);
        glyphs[ATLAS_GLYPHS] = 0;
        const renderer = r.sdl_renderer;
        if (!c.SDL_SetRenderTarget(renderer, r.atlas)) return sdl_error("SDL_SetRenderTarget");
        defer _ = c.SDL_SetRenderTarget(renderer, null);
        if (!c.SDL_SetRenderDrawColor(renderer, 0, 0, 0, 0))
            return sdl_error("SDL_SetRenderDrawColor");
        if (!c.SDL_RenderClear(renderer)) return sdl_error("SDL_RenderClear");
        if (!c.SDL_SetRenderDrawColor(renderer, 0xff, 0xff, 0xff, 0xff))
            return sdl_error("SDL_SetRenderDrawColor");
        if (!c.SDL_RenderDebugText(renderer, 0, 0, &glyphs))
            return sdl_error("SDL_RenderDebugText");
        if (!c.SDL_SetTextureBlendMode(r.atlas, c.SDL_BLENDMODE_BLEND))
            return sdl_error("SDL_SetTextureBlendMode");
        // Integer scales of a bitmap font stay sharp only with the nearest pixel.
        if (!c.SDL_SetTextureScaleMode(r.atlas, c.SDL_SCALEMODE_NEAREST))
            return sdl_error("SDL_SetTextureScaleMode");
    }

    /// The window's size in logical and physical pixels and its display scale.
    fn take_scale(r: *Renderer) void {
        var width: c_int = 0;
        var height: c_int = 0;
        var pixel_width: c_int = 0;
        var pixel_height: c_int = 0;
        // A failure leaves the zeros, and `Scale.of` counts them as scale 1.
        if (!c.SDL_GetWindowSize(r.window, &width, &height)) return;
        if (!c.SDL_GetWindowSizeInPixels(r.window, &pixel_width, &pixel_height)) return;
        const logical: ymui.metrics.Size = .{
            .width = @floatFromInt(width),
            .height = @floatFromInt(height),
        };
        r.scale = .of(logical, @floatFromInt(pixel_width), c.SDL_GetWindowDisplayScale(r.window));
    }

    pub fn now_ms(r: *const Renderer) u64 {
        return @intCast(@max(std.Io.Timestamp.now(r.io, .awake).toMilliseconds(), 0));
    }

    pub fn metrics(r: *const Renderer) ymui.Metrics {
        return .pixels(r.scale.logical, r.scale.ui);
    }

    pub fn measure_text(
        r: *const Renderer,
        role: ymui.metrics.TextRole,
        text: []const u8,
    ) ymui.metrics.Size {
        return paint.measure(role, text, r.scale);
    }

    pub fn begin_frame(_: *Renderer) error{}!void {}

    pub fn end_frame(
        r: *Renderer,
        frame: *const Frame,
    ) (Error || paint.Painter(Backend).Error)!void {
        var backend: Backend = .{ .renderer = r.sdl_renderer, .atlas = r.atlas };
        try backend.color(r.theme.rgba(.background));
        if (!c.SDL_RenderClear(r.sdl_renderer)) return sdl_error("SDL_RenderClear");
        try paint.paint(frame, &backend, r.scale, r.theme.rgba(.text));
        if (!c.SDL_RenderPresent(r.sdl_renderer)) return sdl_error("SDL_RenderPresent");
        r.text_input_at(frame.extras.caret);
        r.pointer_set(frame.extras.pointer);
        r.event_list.clear();
    }

    /// Text input (and the IME) is on while a text field has the caret; the IME opens at it.
    fn text_input_at(r: *Renderer, caret: ?Caret) void {
        const item = caret orelse {
            if (r.text_input_on and !c.SDL_StopTextInput(r.window))
                log.warn("SDL_StopTextInput: {s}", .{std.mem.span(c.SDL_GetError())});
            r.text_input_on = false;
            return;
        };
        if (!r.text_input_on) {
            if (!c.SDL_StartTextInput(r.window)) {
                log.warn("SDL_StartTextInput: {s}", .{std.mem.span(c.SDL_GetError())});
                return;
            }
            r.text_input_on = true;
        }
        // SDL window coordinates: logical pixels.
        const box = paint.pixel_rect(item.box, 1);
        const area: c.SDL_Rect = .{
            .x = box.x,
            .y = box.y,
            .w = @max(box.width, 1),
            .h = @max(box.height, 1),
        };
        if (!c.SDL_SetTextInputArea(r.window, &area, 0))
            log.warn("SDL_SetTextInputArea: {s}", .{std.mem.span(c.SDL_GetError())});
    }

    fn pointer_set(r: *Renderer, shape: PointerShape) void {
        if (shape == r.pointer) return;
        const cursor = r.cursors.get(shape) orelse made: {
            const made = c.SDL_CreateSystemCursor(system_cursor(shape)) orelse return;
            r.cursors.set(shape, made);
            break :made made;
        };
        if (!c.SDL_SetCursor(cursor)) return;
        r.pointer = shape;
    }

    pub fn events(r: *const Renderer) *const ymui.EventList {
        return &r.event_list;
    }

    /// Waits for SDL events, one of `handles` (at most one: the host socket) or the timeout
    /// (null: none). With events in the list it returns `.input`, also when the handle woke,
    /// so a caller reads its handle after each wait.
    pub fn wait(r: *Renderer, timeout_ms: ?u32, handles: []const u32) WaitError!Wake {
        assert(handles.len <= 1);
        var timeout = timeout_ms;
        // Without the watch, the loop looks at the handle after each watch interval.
        var timeout_is_wake = false;
        if (handles.len == 1) {
            if (comptime HostWatch.supported) {
                try r.watch_handle(handles[0]);
            } else {
                timeout = @min(timeout orelse WATCH_POLL_MS, WATCH_POLL_MS);
                timeout_is_wake = true;
            }
        }
        var woke = false;
        var sdl_event: c.SDL_Event = undefined;
        const got = if (timeout) |limit|
            c.SDL_WaitEventTimeout(&sdl_event, @intCast(@min(limit, std.math.maxInt(i32))))
        else
            c.SDL_WaitEvent(&sdl_event);
        if (got) {
            if (try r.take(&sdl_event)) woke = true;
            for (0..EVENTS_PER_WAIT_MAX) |_| {
                if (!c.SDL_PollEvent(&sdl_event)) break;
                if (try r.take(&sdl_event)) woke = true;
            }
        } else if (timeout_is_wake) woke = true;
        if (r.event_list.events.items.len > 0 or r.quit_requested) return .input;
        if (woke) return .{ .handle = 0 };
        return .timeout;
    }

    /// One SDL event into the list; true when it is the host watch's wake.
    fn take(r: *Renderer, sdl_event: *const c.SDL_Event) WaitError!bool {
        switch (sdl_event.type) {
            c.SDL_EVENT_RENDER_TARGETS_RESET, c.SDL_EVENT_RENDER_DEVICE_RESET => {
                try r.bake_atlas();
                try r.append_size();
                return false;
            },
            else => {},
        }
        const outcome = try input.translate(&r.event_list, r.gpa, sdl_event, .{
            .pointer_mods = input.modifiers(c.SDL_GetModState()),
            .wake_type = r.wake_type,
        });
        switch (outcome) {
            .none => {},
            .resize => {
                r.take_scale();
                try r.append_size();
            },
            .paste => try r.append_paste(),
            .wake => return true,
            .quit => r.quit_requested = true,
        }
        return false;
    }

    /// A resize event: the layout and every pixel draw again.
    fn append_size(r: *Renderer) ymui.event.Error!void {
        try r.event_list.append(r.gpa, .{ .resize = r.scale.logical });
    }

    fn append_paste(r: *Renderer) WaitError!void {
        const raw: [*c]u8 = c.SDL_GetClipboardText();
        if (raw == null) return;
        defer c.SDL_free(raw);
        const text = std.mem.span(raw);
        const kept = paint.utf8_prefix(text, PASTE_BYTES_MAX);
        if (kept.len == 0) return;
        const span = try r.event_list.append_text(r.gpa, kept);
        try r.event_list.append(
            r.gpa,
            .{ .paste = .{ .text = span, .truncated = kept.len < text.len } },
        );
    }

    fn watch_handle(r: *Renderer, handle: u32) (std.Thread.SpawnError || error{OutOfMemory})!void {
        const watch = r.watch orelse started: {
            const watch = try r.gpa.create(HostWatch);
            errdefer r.gpa.destroy(watch);
            watch.* = .{ .wake_type = r.wake_type };
            watch.thread = try std.Thread.spawn(.{}, HostWatch.run, .{watch});
            r.watch = watch;
            break :started watch;
        };
        watch.handle.store(@intCast(handle), .release);
        watch.armed.store(true, .release);
    }

    /// A copy goes to the clipboard at once; a copy over CLIPBOARD_BYTES_MAX does not go.
    pub fn clipboard_set(r: *Renderer, text: []const u8) void {
        if (text.len > CLIPBOARD_BYTES_MAX) return;
        const copy = r.gpa.dupeSentinel(u8, text, 0) catch {
            log.warn("no memory for a copy of {d} bytes", .{text.len});
            return;
        };
        defer r.gpa.free(copy);
        if (!c.SDL_SetClipboardText(copy))
            log.warn("SDL_SetClipboardText: {s}", .{std.mem.span(c.SDL_GetError())});
    }

    pub fn title_set(r: *Renderer, text: []const u8) void {
        const title = paint.utf8_prefix(text, TITLE_BYTES_MAX);
        if (std.mem.eql(u8, title, r.title[0..r.title_len])) return;
        @memcpy(r.title[0..title.len], title);
        r.title[title.len] = 0;
        r.title_len = @intCast(title.len);
        if (!c.SDL_SetWindowTitle(r.window, r.title[0..title.len :0]))
            log.warn("SDL_SetWindowTitle: {s}", .{std.mem.span(c.SDL_GetError())});
    }
};

fn sdl_error(what: []const u8) Error {
    log.err("{s}: {s}", .{ what, std.mem.span(c.SDL_GetError()) });
    return error.SdlFailed;
}

fn system_cursor(shape: PointerShape) c.SDL_SystemCursor {
    return switch (shape) {
        .default => c.SDL_SYSTEM_CURSOR_DEFAULT,
        .text => c.SDL_SYSTEM_CURSOR_TEXT,
        .hand => c.SDL_SYSTEM_CURSOR_POINTER,
        .grab => c.SDL_SYSTEM_CURSOR_MOVE,
        .resize_horizontal => c.SDL_SYSTEM_CURSOR_EW_RESIZE,
        .resize_vertical => c.SDL_SYSTEM_CURSOR_NS_RESIZE,
    };
}

/// The painter's backend on the SDL renderer, in physical pixels (render scale 1).
const Backend = struct {
    renderer: *c.SDL_Renderer,
    atlas: *c.SDL_Texture,

    pub const Error = error{SdlFailed};

    fn color(b: *Backend, rgba: Rgba) Backend.Error!void {
        if (!c.SDL_SetRenderDrawColor(b.renderer, rgba.r, rgba.g, rgba.b, rgba.a))
            return sdl_error("SDL_SetRenderDrawColor");
    }

    pub fn fill(b: *Backend, rect: PixelRect, rgba: Rgba) Backend.Error!void {
        try b.color(rgba);
        if (!c.SDL_RenderFillRect(b.renderer, &frect(rect))) return sdl_error("SDL_RenderFillRect");
    }

    pub fn clip(b: *Backend, rect: ?PixelRect) Backend.Error!void {
        const ok = if (rect) |item|
            c.SDL_SetRenderClipRect(
                b.renderer,
                &.{ .x = item.x, .y = item.y, .w = item.width, .h = item.height },
            )
        else
            c.SDL_SetRenderClipRect(b.renderer, null);
        if (!ok) return sdl_error("SDL_SetRenderClipRect");
    }

    /// One textured quad per cell from the atlas; a codepoint outside the atlas draws as '?'.
    pub fn text(
        b: *Backend,
        x: i32,
        y: i32,
        glyph_scale: u8,
        rgba: Rgba,
        bytes: []const u8,
    ) Backend.Error!void {
        if (!c.SDL_SetTextureColorMod(b.atlas, rgba.r, rgba.g, rgba.b))
            return sdl_error("SDL_SetTextureColorMod");
        if (!c.SDL_SetTextureAlphaMod(b.atlas, rgba.a)) return sdl_error("SDL_SetTextureAlphaMod");
        const size: i32 = @as(i32, paint.GLYPH_PIXELS) * glyph_scale;
        var cell: i32 = 0;
        for (bytes) |byte| {
            if (byte & 0xc0 == 0x80) continue;
            if (cell >= TEXT_CELLS_MAX) break;
            defer cell += 1;
            if (byte == ATLAS_FIRST) continue;
            const glyph: u8 = if (byte > ATLAS_FIRST and byte <= ATLAS_LAST) byte else '?';
            const source: c.SDL_FRect = .{
                .x = @floatFromInt(@as(u32, glyph - ATLAS_FIRST) * paint.GLYPH_PIXELS),
                .y = 0,
                .w = paint.GLYPH_PIXELS,
                .h = paint.GLYPH_PIXELS,
            };
            const target = frect(.{ .x = x + cell * size, .y = y, .width = size, .height = size });
            if (!c.SDL_RenderTexture(b.renderer, b.atlas, &source, &target))
                return sdl_error("SDL_RenderTexture");
        }
    }
};

fn frect(rect: PixelRect) c.SDL_FRect {
    return .{
        .x = @floatFromInt(rect.x),
        .y = @floatFromInt(rect.y),
        .w = @floatFromInt(rect.width),
        .h = @floatFromInt(rect.height),
    };
}

/// Wakes the frame loop when the host socket has bytes or closed: a thread polls the socket
/// and pushes an SDL event (SDL_PushEvent is safe from any thread). The loop arms it before
/// each wait and one wake disarms it, so a socket that stays readable does not flood the queue.
/// It lives on the heap: the thread holds its address until `stop` joins it.
const HostWatch = struct {
    pub const supported = builtin.os.tag != .windows;

    handle: std.atomic.Value(i32) = .init(-1),
    armed: std.atomic.Value(bool) = .init(false),
    stopping: std.atomic.Value(bool) = .init(false),
    wake_type: u32,
    /// Only the owner's thread reads it.
    thread: ?std.Thread = null,

    fn stop(watch: *HostWatch) void {
        watch.stopping.store(true, .release);
        if (watch.thread) |thread| thread.join();
        watch.thread = null;
    }

    /// The thread's loop: it ends when `stop` asks; each pass waits at most WATCH_POLL_MS.
    fn run(watch: *HostWatch) void {
        while (!watch.stopping.load(.acquire)) {
            const armed = watch.armed.load(.acquire);
            var fds = [1]std.posix.pollfd{.{
                .fd = watch.handle.load(.acquire),
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            // Not armed: the loop has not read the last wake yet, so only sleep.
            const ready = std.posix.poll(
                if (armed) &fds else fds[0..0],
                WATCH_POLL_MS,
            ) catch |err| {
                log.err("host watch: poll: {t}", .{err});
                return;
            };
            if (ready == 0) continue;
            if (!watch.armed.swap(false, .acq_rel)) continue;
            var wake: c.SDL_Event = std.mem.zeroes(c.SDL_Event);
            wake.type = watch.wake_type;
            if (!c.SDL_PushEvent(&wake))
                log.warn("host watch: SDL_PushEvent: {s}", .{std.mem.span(c.SDL_GetError())});
        }
    }
};

/// The frame loop of a screen: draw, wait, and draw again only when an event came or a timer
/// is due. It runs until the window closes, or for `frames_max` frames (a smoke run).
pub fn run(r: *Renderer, ctx: *ymui.Context, screen: anytype, frames_max: ?u32) !void {
    var schedule: ymui.renderer.Schedule = .{ .input = true };
    var frames: u32 = 0;
    // The program's loop: it ends when the window closes, after `frames_max` or on an error.
    while (!r.quit_requested) {
        if (schedule.due(r.now_ms())) {
            const frame = try ymui.renderer.run_frame(ctx, r, screen);
            schedule = .after_frame(&frame, r.now_ms());
            frames += 1;
            if (frames_max) |limit| {
                if (frames >= limit) return;
            }
        }
        // A smoke run draws its frames one after the other.
        const timeout_ms: ?u32 = if (frames_max != null) 0 else schedule.timeout_ms(r.now_ms());
        const wake = try r.wait(timeout_ms, &.{});
        schedule.input = wake == .input or frames_max != null;
    }
}
