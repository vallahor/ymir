//! The GUI renderer: the ymui renderer contract on an SDL3 window. A frame clears the window,
//! paints the commands (`paint.zig`) and presents. The loop sleeps in `SDL_WaitEvent` until an
//! event, a timer of the frame or a wake of the host watch. The layout unit is the logical pixel
//! (SDL window coordinates); the paint is in physical pixels, so HiDPI text and edges are sharp.
//!
//! An offscreen renderer (a frame capture) draws with SDL's software renderer into a surface in
//! memory, at a fixed size and density, under the dummy video driver: it needs no display,
//! and `capture` reads its pixels.
//!
//! The tests do not open a window: they cover `paint.zig` and `input.zig`, which take the SDL
//! types only. This file calls SDL and is not in a test build.

const std = @import("std");
const builtin = @import("builtin");
const ymui = @import("ymui");
const c = @import("sdl");
const paint = @import("paint.zig");
const measure_cache = @import("measure_cache.zig");
const ImageStore = paint.ImageStore;
const input = @import("input.zig");
const exit_report = @import("exit_report.zig");
const font = @import("font.zig");
const png = @import("png.zig");
const frame_stats = @import("frame_stats.zig");
const damage = @import("damage.zig");
const scroll = @import("scroll.zig");
const scroll_hint = @import("scroll_hint.zig");
const replay = @import("replay.zig");
const gpu_shapes = @import("gpu_shapes.zig");
const GpuShapes = gpu_shapes.GpuShapes;
const FadeState = gpu_shapes.FadeState;
const ToastShape = @import("toast_shadow.zig").Shape;
const ShadowPainter = @import("shadow_painter.zig");
const settings = @import("settings.zig");
const pacing = @import("pacing.zig");
const power = @import("power.zig");
const memory_pressure = @import("memory_pressure.zig");
const perf_hud = @import("perf_hud.zig");
const process_metrics = @import("process_metrics.zig");
const LinkWake = @import("ymir_client").Wake;
const titlebar = @import("titlebar.zig");
const assert = std.debug.assert;
const log = std.log.scoped(.gui);
const Frame = ymui.Frame;
const Wake = ymui.renderer.Wake;
const Rgba = ymui.command.Rgba;
const PointerShape = ymui.command.PointerShape;
const Caret = ymui.command.Caret;
const PixelRect = paint.PixelRect;

pub const Error = error{SdlFailed};
pub const InitError = Error || font.Error || error{OutOfMemory};
pub const WaitError = Error || ymui.event.Error || std.Thread.SpawnError || error{
    OutOfMemory,
    RenderDeviceLost,
};

pub const Options = struct {
    title: [:0]const u8 = "ymir",
    /// The first size of the window, in logical pixels.
    width: u16 = 1200,
    height: u16 = 800,
    target: Target = .window,
    paint_mode: PaintMode = .cached,
    /// Physical pixels per logical pixel of an offscreen target; a window takes its display's.
    density: u8 = 1,
    /// The font scale.
    display: settings.Display = .{},
    /// The window's top left corner on the desktop; null lets the system choose.
    position: ?Place = null,
    /// A second window of a process whose first window started SDL: it neither starts nor
    /// ends SDL.
    shared: bool = false,
};

/// A window's place on the desktop, in logical pixels.
pub const Place = struct { x: i32, y: i32, width: i32, height: i32 };

/// The most windows that one wait takes events for besides its own (the floating windows).
pub const OTHERS_MAX = 16;

/// Where the frames go: a window on the display, or a surface in memory (a capture).
pub const Target = enum { window, offscreen };
pub const PaintMode = enum { cached, full };

pub const PaintStats = struct {
    dirty_tiles: u32 = 0,
    total_tiles: u32 = 0,
    replay_fills: u32 = 0,
    replay_images: u32 = 0,
    /// Rectangles of dirty pixels that were cleared and painted again.
    replay_regions: u32 = 0,
    /// Paint operations that the replay of those rectangles looked at.
    replay_visits: u64 = 0,
    replay_bounds: ?PixelRect = null,
    composites: u32 = 0,
    /// Pixels copied into dirty destinations instead of cleared and painted.
    scroll_pixels: u64 = 0,
    scroll_copies: u32 = 0,
    repaint_pixels: u64 = 0,
    fallback: bool = false,
    /// How the frame reached the output: a window present, or a flush to the offscreen surface.
    output: Output = .none,

    pub const Output = enum { none, present, flush };
};

/// The highest density of an offscreen target.
pub const DENSITY_MAX = 4;

/// The SDL events one wait takes; the rest wake the next wait.
const EVENTS_PER_WAIT_MAX = 1024;
pub const TITLE_BYTES_MAX = 256;
/// A longer copy does not go to the clipboard: a cut copy would paste a part with no sign.
pub const CLIPBOARD_BYTES_MAX = 16 << 20;
/// A paste keeps this much of the clipboard and says that it is cut.
pub const PASTE_BYTES_MAX = 8 << 20;
/// The atlas rows one texture update takes: the RGBA buffer of an upload holds this many.
const UPLOAD_ROWS = 64;
/// The host watch's longest sleep: the most time a stop waits for the thread.
const WATCH_POLL_MS = 200;

pub const Renderer = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    window: *c.SDL_Window,
    sdl_renderer: *c.SDL_Renderer,
    fonts: font.Fonts,
    /// The glyphs and the corner masks; each page texture has its pixels as white with the
    /// coverage as alpha.
    atlas: font.Atlas,
    /// One texture per coverage page: page 0 at init, the others on their first upload.
    atlas_textures: [font.ATLAS_PAGES_MAX]?*c.SDL_Texture,
    /// Dedicated RGBA32 texture for color emoji, created lazily on first color glyph upload.
    color_atlas_texture: ?*c.SDL_Texture = null,
    gpu_shapes: GpuShapes = .{},
    shadow_painter: ShadowPainter = .{},
    images: ImageStore = .init(.{}),
    upload_buffer: []u8,
    paint_mode: PaintMode,
    target_texture: ?*c.SDL_Texture = null,
    target_width: i32 = 0,
    target_height: i32 = 0,
    grid: damage.Grid,
    cells: scroll.Cache,
    extra_cells: [scroll_hint.MAX_REGIONS - 1]?scroll.Cache = @splat(null),
    scroll_scratch: ?*c.SDL_Texture = null,
    scratch_width: i32 = 0,
    scratch_height: i32 = 0,
    /// Effective clipped pixel bounds per command, computed during command-level tile hashing.
    cmd_bounds: std.ArrayList(PixelRect) = .empty,
    /// The dirty rectangles of a cached frame and the command indices that touch each one.
    bins: replay.Bins,
    cached_generation: u32 = 0,
    cached_coverage_generation: u64 = 0,
    last_paint: PaintStats = .{},
    scale: paint.Scale,
    /// The fonts and scales of the last measure: its generation keys the caches of measured
    measure_state: paint.MeasureState,
    measure_cache: measure_cache.Cache = .{},
    para_cache: measure_cache.ParaCache,
    placed_runs: paint.PlacedRunCache,
    theme: ymui.command.Theme = .default,
    display: settings.Display = .{},
    event_list: ymui.EventList = .empty,
    /// The window closed or the app quit: the loop ends. A floating window's close button
    /// docks its panels back.
    quit_request: ?input.Quit = null,
    window_id: c.SDL_WindowID = 0,
    /// The window started SDL and ends it.
    owns_sdl: bool = true,
    /// The SDL event type of the host watch's wake.
    wake_type: u32,
    file_dialog_open: bool = false,
    folder_dialog_open: bool = false,
    picked_folder: [std.fs.max_path_bytes]u8 = undefined,
    picked_folder_len: u16 = 0,
    text_input_on: bool = false,
    /// The IME area last sent with `SDL_SetTextInputArea`.
    ime_area: input.ImeAreaTracker = .empty,
    pointer: PointerShape = .default,
    cursors: std.EnumArray(PointerShape, ?*c.SDL_Cursor) = .initFill(null),
    title: [TITLE_BYTES_MAX + 1]u8 = undefined,
    title_len: u16 = 0,
    /// Started at the first wait with a handle.
    watch: ?*HostWatch = null,
    /// The frames of an offscreen target, in physical pixels; null for a window.
    surface: ?*c.SDL_Surface = null,
    /// The missing-glyph boxes drawn since the start or the last reset (the headless check).
    notdef_drawn: u32 = 0,
    observing: bool = false,
    sample: frame_stats.Sample = .{},
    presents: u64 = 0,
    last_present_ms: ?u64 = null,
    /// Display refresh interval in ms (clamped 4..16 ms), synced on init and display change.
    refresh_ms: u64 = ymui.renderer.FRAME_INTERVAL_MS,
    /// Always-on frame interval and GPU pass timings (`frame_stats.Timings`, no allocation).
    timings: frame_stats.Timings = .{},
    /// The perf HUD overlay (`perf_hud.zig`); off unless `--perf-hud` or `YMIR_PERF_HUD=1`.
    hud: perf_hud.Hud = .{},
    /// This process for the HUD's CPU and RSS sample; 0 until the first sample.
    hud_pid: u32 = 0,
    /// Latest logical pointer coordinates (always updated even on filtered motion).
    pointer_position: ymui.metrics.Point = .{ .x = -1, .y = -1 },
    has_pointer: bool = false,
    /// Exported hover and tracking rects from the last frame for mouse-motion filtering.
    hover_rects: std.ArrayList(ymui.metrics.Rect) = .empty,
    track_rects: std.ArrayList(ymui.metrics.Rect) = .empty,
    motion_all: bool = true,
    motion_mods: ymui.event.Modifiers = .none,
    expose_pending: bool = false,
    /// What the OS shows of the window, from its show, hide, expose, occlude, minimize and
    /// restore events. Only a `.visible` window builds and presents frames.
    window_state: pacing.WindowState = .visible,
    /// The power source from the last probe (`power.PROBE_INTERVAL_MS`), and when it ran.
    power_source: power.PowerSource = .unknown,
    power_probe_ms: ?u64 = null,
    dictation_key_released: bool = false,
    wait_events: u32 = 0,
    /// The content is under a transparent title bar (`titlebar.zig`). SDL's hit test then
    /// keeps a pointer to this renderer, which stays in place from `init` to `deinit`.
    unified_title: bool = false,
    /// The window drag rectangles of the last frame, for the hit test.
    drag: ymui.command.WindowDrag = .{},

    pub const support_mouse = true;
    pub const support_hover = true;
    pub const support_overlay_color = true;
    pub const support_images = true;
    pub const support_ime_rect = true;
    pub fn init(r: *Renderer, gpa: std.mem.Allocator, io: std.Io, options: Options) InitError!void {
        var fonts = try font.Fonts.init_system();
        errdefer fonts.deinit();
        var atlas: font.Atlas = try .init(gpa);
        errdefer atlas.deinit(gpa);
        const upload_buffer = try gpa.alloc(u8, font.ATLAS_SIDE * UPLOAD_ROWS * 4);
        errdefer gpa.free(upload_buffer);
        assert(options.density >= 1 and options.density <= DENSITY_MAX);
        if (options.target == .offscreen) {
            // No display: the window exists for the text input and the cursor calls only.
            // It overrides SDL_VIDEODRIVER: an offscreen target never takes a display.
            const driver = c.SDL_HINT_VIDEO_DRIVER;
            if (!c.SDL_SetHintWithPriority(driver, "dummy", c.SDL_HINT_OVERRIDE))
                return sdl_error("SDL_SetHintWithPriority");
        }
        // The window shows the IME's composition at the caret (compose events); the system
        // shows its candidate list. SDL reads the hint at init.
        if (!options.shared) {
            if (!c.SDL_SetHint(c.SDL_HINT_IME_IMPLEMENTED_UI, "composition"))
                log.info("SDL_SetHint IME: {s}", .{std.mem.span(c.SDL_GetError())});
            // The click that activates the window also reaches the app: a window manager with
            // focus that follows the mouse can leave the window inactive at a click.
            if (!c.SDL_SetHint(c.SDL_HINT_MOUSE_FOCUS_CLICKTHROUGH, "1"))
                log.info("SDL_SetHint click: {s}", .{std.mem.span(c.SDL_GetError())});
            if (!c.SDL_Init(c.SDL_INIT_VIDEO)) return sdl_error("SDL_Init");
        }
        errdefer if (!options.shared) c.SDL_Quit();
        const flags = switch (options.target) {
            .window => c.SDL_WINDOW_RESIZABLE | c.SDL_WINDOW_HIGH_PIXEL_DENSITY,
            .offscreen => c.SDL_WINDOW_HIDDEN,
        };
        const window = c.SDL_CreateWindow(
            options.title,
            options.width,
            options.height,
            flags,
        ) orelse return sdl_error("SDL_CreateWindow");
        errdefer c.SDL_DestroyWindow(window);
        if (options.position) |position| {
            if (!c.SDL_SetWindowPosition(window, position.x, position.y))
                log.warn("SDL_SetWindowPosition: {s}", .{std.mem.span(c.SDL_GetError())});
        }
        const window_id = c.SDL_GetWindowID(window);
        if (window_id == 0) return sdl_error("SDL_GetWindowID");
        const surface: ?*c.SDL_Surface = switch (options.target) {
            .window => null,
            .offscreen => c.SDL_CreateSurface(
                @as(c_int, options.width) * options.density,
                @as(c_int, options.height) * options.density,
                c.SDL_PIXELFORMAT_RGBA32,
            ) orelse return sdl_error("SDL_CreateSurface"),
        };
        errdefer if (surface) |item| c.SDL_DestroySurface(item);
        const created = if (surface) |item|
            c.SDL_CreateSoftwareRenderer(item)
        else
            GpuShapes.create_renderer(window) orelse c.SDL_CreateRenderer(window, null);
        const sdl_renderer = created orelse return sdl_error("SDL_CreateRenderer");
        errdefer c.SDL_DestroyRenderer(sdl_renderer);
        // Present waits for the display; without vsync (a driver that has none) it does not.
        if (surface == null and !c.SDL_SetRenderVSync(sdl_renderer, 1))
            log.info("no vsync: {s}", .{std.mem.span(c.SDL_GetError())});
        if (!c.SDL_SetRenderDrawBlendMode(sdl_renderer, c.SDL_BLENDMODE_BLEND))
            return sdl_error("SDL_SetRenderDrawBlendMode");
        var shapes = GpuShapes.init(gpa, sdl_renderer);
        errdefer shapes.deinit();
        const wake_type = c.SDL_RegisterEvents(3);
        if (wake_type == 0) return sdl_error("SDL_RegisterEvents");
        var atlas_textures: [font.ATLAS_PAGES_MAX]?*c.SDL_Texture = @splat(null);
        atlas_textures[0] = try create_atlas_texture(sdl_renderer);
        errdefer c.SDL_DestroyTexture(atlas_textures[0].?);
        atlas.request_full_upload();
        var placed_runs: paint.PlacedRunCache = try .init(gpa);
        errdefer placed_runs.deinit(gpa);
        var para_cache: measure_cache.ParaCache = try .init(gpa);
        errdefer para_cache.deinit(gpa);
        var grid: damage.Grid = undefined;
        var bins: replay.Bins = undefined;
        var cells: scroll.Cache = undefined;
        if (options.paint_mode == .cached) {
            grid = try .init(gpa);
            errdefer grid.deinit(gpa);
            cells = try .init(gpa);
            errdefer cells.deinit(gpa);
            bins = try .init(gpa);
        }
        r.* = .{
            .paint_mode = options.paint_mode,
            .grid = grid,
            .cells = cells,
            .bins = bins,
            .para_cache = para_cache,
            .placed_runs = placed_runs,
            .gpa = gpa,
            .io = io,
            .window = window,
            .window_id = window_id,
            .owns_sdl = !options.shared,
            .sdl_renderer = sdl_renderer,
            .fonts = fonts,
            .atlas = atlas,
            .atlas_textures = atlas_textures,
            .gpu_shapes = shapes,
            .upload_buffer = upload_buffer,
            .scale = options.display.scaled(.{
                .logical = .{
                    .width = @floatFromInt(options.width),
                    .height = @floatFromInt(options.height),
                },
                .density = @floatFromInt(options.density),
            }),
            .display = options.display,
            .measure_state = undefined,
            .wake_type = wake_type,
            .surface = surface,
        };
        r.take_scale();
        r.measure_state = .of(&r.fonts, r.scale);
        if (options.target == .window and options.display.unified_title and
            titlebar.unify(window))
        {
            if (c.SDL_SetWindowHitTest(window, drag_hit, r)) {
                r.unified_title = true;
            } else log.info("SDL_SetWindowHitTest: {s}", .{std.mem.span(c.SDL_GetError())});
        }
    }

    /// SDL's hit test: a press on a drag rectangle of the last frame moves the window. SDL
    /// passes window points, the layout unit.
    fn drag_hit(
        _: ?*c.SDL_Window,
        point: [*c]const c.SDL_Point,
        data: ?*anyopaque,
    ) callconv(.c) c.SDL_HitTestResult {
        const r: *const Renderer = @ptrCast(@alignCast(data orelse return c.SDL_HITTEST_NORMAL));
        if (!r.unified_title or r.fullscreen()) return c.SDL_HITTEST_NORMAL;
        const at: ymui.metrics.Point = .{
            .x = @floatFromInt(point.*.x),
            .y = @floatFromInt(point.*.y),
        };
        return if (r.drag.contains(at)) c.SDL_HITTEST_DRAGGABLE else c.SDL_HITTEST_NORMAL;
    }

    fn fullscreen(r: *const Renderer) bool {
        return c.SDL_GetWindowFlags(r.window) & c.SDL_WINDOW_FULLSCREEN != 0;
    }

    /// The width at the left of the title strip that the window buttons take, in layout units;
    /// 0 without a unified title bar or in fullscreen.
    pub fn title_inset(r: *const Renderer) f32 {
        if (!r.unified_title or r.fullscreen()) return 0;
        const end = titlebar.lights_end(r.window);
        if (end <= 0) return 0;
        return end + titlebar.LIGHTS_MARGIN;
    }

    pub fn drag_set(r: *Renderer, drag: ymui.command.WindowDrag) void {
        r.drag = drag;
    }

    pub fn deinit(r: *Renderer) void {
        if (r.unified_title) {
            titlebar.stop();
            if (!c.SDL_SetWindowHitTest(r.window, null, null))
                log.info("SDL_SetWindowHitTest: {s}", .{std.mem.span(c.SDL_GetError())});
        }
        if (r.watch) |watch| {
            watch.stop();
            r.gpa.destroy(watch);
        }
        for (std.enums.values(PointerShape)) |shape| {
            if (r.cursors.get(shape)) |cursor| c.SDL_DestroyCursor(cursor);
        }
        r.event_list.deinit(r.gpa);
        r.hover_rects.deinit(r.gpa);
        r.track_rects.deinit(r.gpa);
        r.cmd_bounds.deinit(r.gpa);
        if (r.paint_mode == .cached) {
            r.invalidate_target();
            r.bins.deinit(r.gpa);
            r.grid.deinit(r.gpa);
            r.cells.deinit(r.gpa);
            for (&r.extra_cells) |*slot| {
                if (slot.*) |*cache| {
                    cache.deinit(r.gpa);
                    slot.* = null;
                }
            }
        }
        r.placed_runs.deinit(r.gpa);
        r.para_cache.deinit(r.gpa);
        r.images.deinit(r.gpa);
        if (r.color_atlas_texture) |tex| c.SDL_DestroyTexture(tex);
        for (r.atlas_textures) |texture| {
            if (texture) |tex| c.SDL_DestroyTexture(tex);
        }
        r.atlas.deinit(r.gpa);
        r.fonts.deinit();
        r.gpa.free(r.upload_buffer);
        r.shadow_painter.deinit();
        r.gpu_shapes.deinit();
        c.SDL_DestroyRenderer(r.sdl_renderer);
        if (r.owns_sdl) c.SDL_Quit();
        r.* = undefined;
    }

    /// The GPU lost its textures: a new atlas texture gets the whole atlas at the next draw.
    fn renew_atlas_texture(r: *Renderer) Error!void {
        const texture = try create_atlas_texture(r.sdl_renderer);
        for (&r.atlas_textures) |*slot| {
            if (slot.*) |tex| c.SDL_DestroyTexture(tex);
            slot.* = null;
        }
        r.atlas_textures[0] = texture;
        if (r.color_atlas_texture) |tex| {
            c.SDL_DestroyTexture(tex);
            r.color_atlas_texture = null;
        }
        r.atlas.request_full_upload();
        r.images.invalidate_native(r.gpa);
    }

    pub fn set_vsync(r: *Renderer, enabled: bool) void {
        if (r.surface != null) return;
        const interval: c_int = if (enabled) 1 else 0;
        if (!c.SDL_SetRenderVSync(r.sdl_renderer, interval)) {
            log.info("vsync change ignored: {s}", .{std.mem.span(c.SDL_GetError())});
        }
    }

    pub fn set_ui_scale(r: *Renderer, percent: i32) void {
        const clamped: u16 = @intCast(std.math.clamp(percent, 50, 300));
        if (r.display.font_scale_percent == clamped) return;
        r.display.font_scale_percent = clamped;
        r.take_scale();
        r.invalidate_target();
    }

    /// The window's size in logical and physical pixels and its display scale.
    pub fn take_scale(r: *Renderer) void {
        // An offscreen target keeps the size and the density it was made with.
        if (r.surface != null) return;
        r.sync_display_refresh();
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
        const display_scale = c.SDL_GetWindowDisplayScale(r.window);
        r.scale = r.display.scaled(.of(logical, @floatFromInt(pixel_width), display_scale));
    }

    /// Queries the window's current display mode and updates `refresh_ms` (clamped 4..16 ms,
    /// falling back to 16 ms when unavailable).
    pub fn sync_display_refresh(r: *Renderer) void {
        if (r.surface != null) {
            r.refresh_ms = ymui.renderer.FRAME_INTERVAL_MS;
            return;
        }
        const display_id = c.SDL_GetDisplayForWindow(r.window);
        if (display_id == 0) {
            r.refresh_ms = ymui.renderer.FRAME_INTERVAL_MS;
            return;
        }
        const mode = c.SDL_GetCurrentDisplayMode(display_id);
        if (mode == null) {
            r.refresh_ms = ymui.renderer.FRAME_INTERVAL_MS;
            return;
        }
        r.refresh_ms = pacing.refresh_ms_for_hz(mode.*.refresh_rate);
    }

    /// The refresh rate of the primary display in Hz; 0 when SDL reports none (no video).
    pub fn primary_display_refresh_hz(r: *const Renderer) f32 {
        _ = r;
        const display_id = c.SDL_GetPrimaryDisplay();
        if (display_id == 0) return 0;
        const mode = c.SDL_GetCurrentDisplayMode(display_id) orelse return 0;
        return mode.*.refresh_rate;
    }

    /// Returns the latest pointer position when mouse events have been observed.
    pub fn latest_pointer(r: *const Renderer) ?ymui.metrics.Point {
        return if (r.has_pointer) r.pointer_position else null;
    }

    /// Installs a hover-rect motion filter snapshot for subsequent mouse motion filtering.
    pub fn set_motion_filter(r: *Renderer, filter: ymui.command.MotionFilter) void {
        r.motion_mods = filter.mods;
        if (!r.has_pointer and filter.pointer.x >= 0 and filter.pointer.y >= 0) {
            r.pointer_position = filter.pointer;
            r.has_pointer = true;
        }
        if (filter.motion_all) {
            r.hover_rects.clearRetainingCapacity();
            r.track_rects.clearRetainingCapacity();
            r.motion_all = true;
            return;
        }
        r.hover_rects.clearRetainingCapacity();
        r.track_rects.clearRetainingCapacity();
        r.hover_rects.appendSlice(r.gpa, filter.hover_rects) catch {
            r.motion_all = true;
            return;
        };
        r.track_rects.appendSlice(r.gpa, filter.track_rects) catch {
            r.motion_all = true;
            return;
        };
        r.motion_all = false;
    }
    pub fn zone_start(r: *const Renderer) frame_stats.Clock {
        return if (r.observing) std.Io.Timestamp.now(r.io, .awake) else null;
    }

    pub fn zone_end(r: *Renderer, zone: frame_stats.Zone, start: frame_stats.Clock) void {
        const stamp = start orelse return;
        const elapsed: u64 = @intCast(@max(stamp.untilNow(r.io, .awake).toNanoseconds(), 0));
        r.sample.ns.set(zone, r.sample.ns.get(zone) + elapsed);
    }

    /// True when the OS window currently holds input focus (src/gui/app_dialogs.odin:571).
    /// The window's place on the desktop; an offscreen target is at the origin.
    pub fn place(r: *const Renderer) Place {
        var result: Place = .{ .x = 0, .y = 0, .width = 0, .height = 0 };
        if (r.surface != null) return result;
        if (!c.SDL_GetWindowPosition(r.window, &result.x, &result.y))
            log.warn("SDL_GetWindowPosition: {s}", .{std.mem.span(c.SDL_GetError())});
        if (!c.SDL_GetWindowSize(r.window, &result.width, &result.height))
            log.warn("SDL_GetWindowSize: {s}", .{std.mem.span(c.SDL_GetError())});
        return result;
    }

    pub fn is_focused(r: *const Renderer) bool {
        if (r.surface != null) return true;
        return (c.SDL_GetWindowFlags(r.window) & c.SDL_WINDOW_INPUT_FOCUS) != 0;
    }

    /// Requests OS taskbar / Dock attention until the window regains focus
    /// (src/gui/app_dialogs.odin:639).
    pub fn flash_window(r: *Renderer) void {
        if (r.surface != null) return;
        _ = c.SDL_FlashWindow(r.window, c.SDL_FLASH_UNTIL_FOCUSED);
    }
    /// Returns the read-only native window handle (`HWND` on Windows, `null` when offscreen
    /// or on non-Windows platforms).
    pub fn native_window_handle(r: *const Renderer) ?*anyopaque {
        if (comptime builtin.os.tag != .windows) return null;
        if (r.surface != null) return null;
        const props = c.SDL_GetWindowProperties(r.window);
        if (props == 0) return null;
        return c.SDL_GetPointerProperty(props, c.SDL_PROP_WINDOW_WIN32_HWND_POINTER, null);
    }

    pub fn draw(
        r: *Renderer,
        ctx: *ymui.Context,
        screen: anytype,
        report: ?*frame_stats.Report,
        reason: frame_stats.Reason,
    ) !Frame {
        // App screens supply an Appearance size and family. The Gallery keeps defaults.
        if (@hasField(@TypeOf(screen.*), "fonts")) {
            const ui_res = r.fonts.set_family(false, screen.fonts.family(.ui));
            const code_res = r.fonts.set_family(true, screen.fonts.family(.code));
            if (r.fonts.native != null) {
                screen.fonts.set_found(.ui, ui_res.found);
                screen.fonts.set_found(.code, code_res.found);
            }
            if (ui_res.changed or code_res.changed) r.atlas.reset();
        }
        if (@hasField(@TypeOf(screen.*), "ui_font")) r.fonts.set_interface_size(screen.ui_font);
        if (@hasField(@TypeOf(screen.*), "code_font")) r.fonts.set_code_size(screen.code_font);
        const item = report orelse {
            if (!r.hud.enabled) return ymui.renderer.run_frame(ctx, r, screen);
            r.observing = true;
            defer r.observing = false;
            r.sample = .{};
            return ymui.renderer.run_frame(ctx, r, screen);
        };
        r.observing = true;
        defer r.observing = false;
        r.sample = .{};
        item.begin();
        const start = r.zone_start();
        const frame = try ymui.renderer.run_frame(ctx, r, screen);
        r.zone_end(.frame, start);
        try item.add(&frame, &r.sample, reason, r.presents, r.atlas_use());
        var w: c_int = 0;
        var h: c_int = 0;
        var vsync: c_int = 0;
        if (!c.SDL_GetCurrentRenderOutputSize(r.sdl_renderer, &w, &h))
            return sdl_error("SDL_GetCurrentRenderOutputSize");
        if (!c.SDL_GetRenderVSync(r.sdl_renderer, &vsync)) return sdl_error("SDL_GetRenderVSync");
        try item.out.print("metrics_target window logical={d}x{d} drawable={d}x{d} vsync={d}\n", .{
            r.scale.logical.width, r.scale.logical.height, w, h, vsync,
        });
        const work = r.last_paint;
        try item.out.print("metrics_paint mode={t} dirty={d} tiles={d} replay_fills={d}" ++
            " replay_images={d} composites={d} fallback={d}", .{
            r.paint_mode,       work.dirty_tiles, work.total_tiles,            work.replay_fills,
            work.replay_images, work.composites,  @intFromBool(work.fallback),
        });
        try item.out.print(" scroll_pixels={d} scroll_copies={d} repaint_pixels={d}", .{
            work.scroll_pixels, work.scroll_copies, work.repaint_pixels,
        });
        if (r.last_paint.replay_bounds) |box| try item.out.print(" bounds={d},{d},{d},{d}", .{
            box.x, box.y, box.width, box.height,
        });
        try item.out.writeByte('\n');
        try item.out.flush();
        return frame;
    }

    pub fn atlas_use(r: *const Renderer) frame_stats.AtlasUse {
        return frame_stats.atlas_use(&r.atlas);
    }

    pub fn take_dictation_key_release(r: *Renderer) bool {
        const released = r.dictation_key_released;
        r.dictation_key_released = false;
        return released;
    }

    pub fn now_ms(r: *const Renderer) u64 {
        return @intCast(@max(std.Io.Timestamp.now(r.io, .awake).toMilliseconds(), 0));
    }

    pub fn now_ns(r: *const Renderer) u64 {
        return @intCast(@max(std.Io.Timestamp.now(r.io, .awake).toNanoseconds(), 0));
    }

    pub fn metrics(r: *const Renderer) ymui.Metrics {
        return ymui.Metrics.pixels(r.scale.logical, r.scale.ui).with_density(r.scale.density);
    }

    pub fn cap_ink(
        r: *const Renderer,
        kind: ymui.metrics.LabelType,
        slot: ymui.metrics.Rect,
    ) ?ymui.context.InkBand {
        return paint.cap_ink(&r.fonts, kind, slot, r.scale);
    }

    pub fn measure_text(
        r: *Renderer,
        role: ymui.metrics.TextRole,
        text: []const u8,
    ) ymui.metrics.Size {
        return r.measure_label(.{ .role = role }, text);
    }

    pub fn measure_label(
        r: *Renderer,
        kind: ymui.metrics.LabelType,
        text: []const u8,
    ) ymui.metrics.Size {
        const start = r.zone_start();
        if (start != null) {
            r.sample.measure_calls += 1;
            r.sample.measure_bytes += text.len;
        }
        defer r.zone_end(.measure, start);
        return r.measure_cache.measure(&r.measure_state, &r.fonts, kind, text, r.scale).size;
    }

    pub fn fit_from(
        r: *Renderer,
        kind: ymui.metrics.LabelType,
        text: []const u8,
        from_byte: usize,
        max_width: f32,
    ) ymui.context.FitResult {
        const start = r.zone_start();
        if (start != null) {
            r.sample.measure_calls += 1;
        }
        defer r.zone_end(.measure, start);
        const result = r.para_cache.fit_from(
            &r.measure_state,
            &r.fonts,
            kind,
            text,
            from_byte,
            max_width,
            r.scale,
        );
        if (start != null and result.outcome != .hit) {
            r.sample.measure_bytes += text.len;
        }
        return result.fit;
    }
    pub fn para_advances(
        r: *Renderer,
        kind: ymui.metrics.LabelType,
        text: []const u8,
    ) ?[]const f32 {
        const start = r.zone_start();
        if (start != null) {
            r.sample.measure_calls += 1;
        }
        defer r.zone_end(.measure, start);
        const result = r.para_cache.advances(
            &r.measure_state,
            &r.fonts,
            kind,
            text,
            r.scale,
        );
        if (start != null and result.outcome != .hit) {
            r.sample.measure_bytes += text.len;
        }
        return result.xs;
    }

    /// A change of the density, the ui scale or the fonts since the last frame starts a new
    /// measure generation.
    pub fn measure_generation(r: *const Renderer) u32 {
        return r.measure_state.generation;
    }

    pub const TrimStats = struct {
        texture_bytes_freed: u64 = 0,
    };

    fn release_color_atlas(r: *Renderer) u64 {
        var freed: u64 = 0;
        if (r.color_atlas_texture) |tex| {
            c.SDL_DestroyTexture(tex);
            r.color_atlas_texture = null;
            freed = @as(u64, font.COLOR_ATLAS_SIDE) * font.COLOR_ATLAS_SIDE * 4;
        }
        _ = r.atlas.release_color();
        return freed;
    }

    /// Releases transient measurement, paint, shadow, and decoded image texture caches in
    /// response to OS memory pressure without altering semantic UI state.
    pub fn trim_caches(r: *Renderer, level: memory_pressure.Level) TrimStats {
        r.measure_cache.clear();
        r.para_cache.clear();
        r.placed_runs.clear();
        r.shadow_painter.clear();
        r.gpu_shapes.invalidate_fade_layer();
        const freed = r.images.trim_textures(r.gpa, level == .critical) + r.release_color_atlas();
        r.cached_generation = 0;
        return .{ .texture_bytes_freed = freed };
    }
    /// Releases transient GPU render targets and offscreen caches when the window becomes hidden
    /// or minimized. Surfaces are recreated on demand by `ensure_target` on the next visible frame.
    pub fn release_hidden_gpu_resources(r: *Renderer) void {
        r.invalidate_target();
        r.shadow_painter.clear();
        _ = r.images.trim_textures(r.gpa, false);
        _ = r.release_color_atlas();
        r.cached_generation = 0;
    }
    pub fn begin_frame(r: *Renderer) error{}!void {
        r.images.begin_frame(r.gpa);
        const before = r.measure_state.generation;
        r.measure_state.update(&r.fonts, r.scale);
        if (r.measure_state.generation != before) {
            r.placed_runs.clear();
            r.para_cache.clear();
        }
    }
    /// Keep the id in the view model and pass it to ymui; the encoded data stays here.
    pub fn register_image(
        r: *Renderer,
        bytes: []const u8,
    ) ImageStore.RegisterError!ImageStore.ImageId {
        return r.images.register(r.gpa, bytes);
    }

    pub fn image_size(r: *const Renderer, id: ImageStore.ImageId) ?ymui.metrics.Size {
        return switch (r.images.info(id) orelse return null) {
            .failed => null,
            .ready => |dimensions| dimensions.size(),
        };
    }

    /// Shows or hides the perf HUD overlay.
    pub fn toggle_perf_hud(r: *Renderer) void {
        r.hud.toggle();
    }

    fn note_hud_frame(r: *Renderer, frame: *const Frame) void {
        r.hud.note_frame(.{
            .layout_ns = r.sample.ns.get(.layout),
            .paint_ns = r.sample.ns.get(.paint),
            .nodes = frame.layout_nodes,
            .commands = @intCast(frame.commands.len),
            .atlas_resets = r.atlas.resets,
        });
    }

    /// Draws the perf HUD lines over the back buffer with SDL's debug font, before the present.
    fn draw_hud(r: *Renderer) Error!void {
        if (!r.hud.enabled) return;
        const now = r.now_ms();
        if (r.hud.due(now)) {
            if (r.hud_pid == 0) r.hud_pid = process_metrics.current_pid();
            r.hud.refresh(now, &r.timings, process_metrics.sample_one(r.hud_pid));
        }
        const renderer = r.sdl_renderer;
        var width_chars: usize = 0;
        for (0..perf_hud.LINES) |index| {
            width_chars = @max(width_chars, r.hud.line(@intCast(index)).len);
        }
        // The debug font is 8x8 logical pixels; the scale makes it sharp on HiDPI.
        const glyph: f32 = 8;
        const line_height: f32 = 10;
        const box: c.SDL_FRect = .{
            .x = @max(r.scale.logical.width - @as(f32, @floatFromInt(width_chars)) * glyph - 16, 0),
            .y = 40,
            .w = @as(f32, @floatFromInt(width_chars)) * glyph + 8,
            .h = line_height * perf_hud.LINES + 6,
        };
        if (!c.SDL_SetRenderClipRect(renderer, null)) return sdl_error("SDL_SetRenderClipRect");
        if (!c.SDL_SetRenderScale(renderer, r.scale.density, r.scale.density))
            return sdl_error("SDL_SetRenderScale");
        defer _ = c.SDL_SetRenderScale(renderer, 1, 1);
        if (!c.SDL_SetRenderDrawBlendMode(renderer, c.SDL_BLENDMODE_BLEND))
            return sdl_error("SDL_SetRenderDrawBlendMode");
        if (!c.SDL_SetRenderDrawColor(renderer, 0, 0, 0, 200)) return sdl_error("hud color");
        if (!c.SDL_RenderFillRect(renderer, &box)) return sdl_error("hud box");
        if (!c.SDL_SetRenderDrawColor(renderer, 120, 255, 140, 255)) return sdl_error("hud color");
        for (0..perf_hud.LINES) |index| {
            const y = box.y + 4 + line_height * @as(f32, @floatFromInt(index));
            if (!c.SDL_RenderDebugText(renderer, box.x + 4, y, r.hud.line(@intCast(index)).ptr))
                return sdl_error("SDL_RenderDebugText");
        }
    }

    pub fn end_frame(
        r: *Renderer,
        frame: *const Frame,
    ) (Error || paint.Painter(Backend).Error)!void {
        const frame_begin = std.Io.Timestamp.now(r.io, .awake);
        var submit_ns: u64 = 0;
        defer {
            const frame_end = std.Io.Timestamp.now(r.io, .awake);
            const gpu_ns = frame_begin.durationTo(frame_end).toNanoseconds();
            r.timings.record(frame_end, @intCast(@max(gpu_ns, 0)), submit_ns);
        }
        const paint_start = r.zone_start();
        var backend: Backend = .{
            .calls = if (r.observing) &r.sample.calls else null,
            .renderer = r.sdl_renderer,
            .atlas = &r.atlas_textures,
            .color_atlas = &r.color_atlas_texture,
            .gpu_shapes = &r.gpu_shapes,
            .shadow_painter = &r.shadow_painter,
            .upload_buffer = r.upload_buffer,
            .images = .{ .store = &r.images, .gpa = r.gpa },
        };
        r.last_paint = .{};
        const resources: paint.Resources = .{
            .fonts = &r.fonts,
            .atlas = &r.atlas,
            .notdef_drawn = &r.notdef_drawn,
            .images = .{ .store = &r.images, .gpa = r.gpa },
            .placed_runs = &r.placed_runs,
        };
        const cached = if (r.paint_mode == .full) false else r.repaint(
            frame,
            &backend,
            resources,
        ) catch |err| {
            // Do not commit a partially painted target. Restore the output and blend mode
            // before another frame; a failed replacement clear may have disabled blending.
            r.grid.invalidate();
            _ = backend.fade.reset();
            backend.base_target = null;
            try backend.restore_output();
            r.invalidate_target();
            if (!c.SDL_SetRenderDrawBlendMode(r.sdl_renderer, c.SDL_BLENDMODE_BLEND))
                return sdl_error("restore blending");
            try backend.clip(null);
            return err;
        };
        if (!cached) {
            backend.base_target = null;
            if (r.gpu_shapes.is_ready()) r.gpu_shapes.begin_direct();
            defer if (r.gpu_shapes.is_ready()) r.gpu_shapes.finish_direct();
            try backend.clear(r.theme.rgba(.background));
            try paint.paint(frame, &backend, resources, r.scale, frame.caret_color);
        }
        r.placed_runs.finish_frame();
        r.zone_end(.paint, paint_start);
        // Note the frame before the HUD draws, so its first refresh shows this frame's counters.
        if (r.hud.enabled) r.note_hud_frame(frame);
        // The HUD changes each frame: a frame with no dirty tile still presents under it.
        if (cached and r.last_paint.dirty_tiles == 0 and !r.expose_pending and !r.hud.enabled) {
            // pacing counts this frame like a presented one.
            r.last_present_ms = r.now_ms();
        } else if (r.surface == null) {
            if (cached) try r.composite_target();
            try r.draw_hud();
            const start = r.zone_start();
            // The shapes of the HUD come after the paint.
            r.gpu_shapes.send_pending();
            const submit = std.Io.Timestamp.now(r.io, .awake);
            if (!c.SDL_RenderPresent(r.sdl_renderer)) return sdl_error("SDL_RenderPresent");
            submit_ns = @intCast(@max(submit.untilNow(r.io, .awake).toNanoseconds(), 0));
            r.zone_end(.present, start);
            r.presents += 1;
            r.last_present_ms = r.now_ms();
            r.expose_pending = false;
            r.last_paint.output = .present;
        } else {
            if (cached) try r.composite_target();
            try r.draw_hud();
            // A surface has no present: the draws only have to reach its pixels.
            const submit = std.Io.Timestamp.now(r.io, .awake);
            if (!c.SDL_FlushRenderer(r.sdl_renderer)) return sdl_error("SDL_FlushRenderer");
            submit_ns = @intCast(@max(submit.untilNow(r.io, .awake).toNanoseconds(), 0));
            // The flush shows the frame, like a present: the pacing of host frames counts it.
            r.last_present_ms = r.now_ms();
            r.last_paint.output = .flush;
        }
        r.set_motion_filter(frame.motion_filter);
        r.text_input_at(frame.extras.caret);
        r.pointer_set(frame.extras.pointer);
        r.event_list.clear();
    }
    fn composite_target(r: *Renderer) Error!void {
        const start = r.zone_start();
        // The backbuffer does not survive present. Copy the complete retained target.
        try r.composite(r.target_texture.?);
        r.zone_end(.composite, start);
    }

    /// The device cannot retain pixels across a lost render target.
    pub fn invalidate_target(r: *Renderer) void {
        r.gpu_shapes.invalidate_fade_layer();
        if (r.paint_mode == .full) return;
        if (r.target_texture) |texture| c.SDL_DestroyTexture(texture);
        r.target_texture = null;
        if (r.scroll_scratch) |texture| c.SDL_DestroyTexture(texture);
        r.scroll_scratch = null;
        r.grid.invalidate();
        r.invalidate_scroll_caches();
    }
    /// SDL may accept a window but reject a texture of that size (limit or memory pressure).
    fn ensure_target(r: *Renderer, width: i32, height: i32) bool {
        if (r.target_texture != null and width == r.target_width and height == r.target_height)
            return true;
        if (r.target_texture) |old| c.SDL_DestroyTexture(old);
        r.target_texture = null;
        r.target_texture = r.new_target(width, height) orelse return false;
        r.target_width = width;
        r.target_height = height;
        return true;
    }

    fn new_target(r: *Renderer, width: i32, height: i32) ?*c.SDL_Texture {
        const texture = c.SDL_CreateTexture(
            r.sdl_renderer,
            c.SDL_PIXELFORMAT_RGBA32,
            c.SDL_TEXTUREACCESS_TARGET,
            width,
            height,
        ) orelse return null;
        if (!c.SDL_SetTextureBlendMode(texture, c.SDL_BLENDMODE_NONE) or
            !c.SDL_SetTextureScaleMode(texture, c.SDL_SCALEMODE_NEAREST))
        {
            c.SDL_DestroyTexture(texture);
            return null;
        }
        return texture;
    }

    /// Hash high-level `ymui.Command` records directly into 64x64 tiles before painting.
    /// Zero dirty tiles skips painting and presentation completely; partial damage bins and
    /// paints only the commands intersecting dirty tiles without a fixed primitive buffer limit.
    fn repaint(
        r: *Renderer,
        frame: *const Frame,
        b: *Backend,
        resources: paint.Resources,
    ) (Error || paint.Painter(Backend).Error)!bool {
        var width: i32 = 0;
        var height: i32 = 0;
        if (!c.SDL_GetCurrentRenderOutputSize(r.sdl_renderer, &width, &height))
            return sdl_error("SDL_GetCurrentRenderOutputSize");
        if (width <= 0 or height <= 0) {
            r.grid.invalidate();
            r.last_paint.fallback = true;
            return false;
        }
        const background = r.theme.rgba(.background);
        const coverage_generation = r.atlas.coverage_generation;
        const force = r.measure_state.generation != r.cached_generation or
            coverage_generation != r.cached_coverage_generation or r.target_texture == null;
        if (!r.grid.begin(@intCast(@max(width, 0)), @intCast(@max(height, 0)), background, force)) {
            r.last_paint.fallback = true;
            return false;
        }
        if (!r.ensure_target(width, height)) {
            r.grid.invalidate();
            r.last_paint.fallback = true;
            return false;
        }
        const view: PixelRect = .{ .x = 0, .y = 0, .width = width, .height = height };
        const hints = scroll_hint.resolve(frame, r.scale.density, view);
        if (r.grid.all_dirty) r.invalidate_scroll_caches();
        var scroll_regions: [scroll_hint.MAX_REGIONS]damage.ScrollRegion = undefined;
        var region_slots: [scroll_hint.MAX_REGIONS]u8 = undefined;
        var region_count: usize = 0;
        var used_slots: [scroll_hint.MAX_REGIONS]bool = @splat(false);
        for (hints.slice()) |h| {
            const slot = r.acquire_scroll_slot(h.box, &used_slots) orelse continue;
            const cache = r.scroll_cache(slot).?;
            if (cache.begin(h.box, h.offset_y, background)) {
                scroll_regions[region_count] = .{ .hint = h, .cache = cache };
                region_slots[region_count] = slot;
                region_count += 1;
            }
        }
        for (0..scroll_hint.MAX_REGIONS) |slot| {
            if (!used_slots[slot]) {
                if (r.scroll_cache(slot)) |cache| cache.invalidate();
            }
        }
        damage.hash_frame(
            &r.grid,
            frame,
            r.scale,
            frame.caret_color,
            &r.cmd_bounds,
            r.gpa,
            scroll_regions[0..region_count],
            b.gpu_active(),
        ) catch {
            r.invalidate_scroll_caches();
            r.last_paint.fallback = true;
            return false;
        };
        var moves: [scroll_hint.MAX_REGIONS]ScrollMove = undefined;
        var move_count: usize = 0;
        for (scroll_regions[0..region_count], region_slots[0..region_count]) |reg, slot| {
            if (reg.cache.finish()) {
                moves[move_count] = .{ .hint = reg.hint, .slot = slot };
                move_count += 1;
            }
        }
        const result = r.grid.finish();
        r.last_paint.total_tiles = result.total_count;
        r.last_paint.dirty_tiles = result.dirty_count;
        if (result.dirty_count != 0) {
            var active: [scroll_hint.MAX_REGIONS]ScrollMove = undefined;
            var active_count: usize = 0;
            for (moves[0..move_count]) |m| {
                if (r.has_dirty_scroll_pixels(m.slot, m.hint.box)) {
                    active[active_count] = m;
                    active_count += 1;
                }
            }
            var copies: [scroll_hint.MAX_REGIONS]Copy = undefined;
            const copy_count = try r.snapshot_overlaps(b, active[0..active_count], &copies);
            if (!c.SDL_SetRenderTarget(r.sdl_renderer, r.target_texture.?))
                return sdl_error("set cached target");
            b.base_target = r.target_texture;
            defer b.base_target = null;
            if (r.gpu_shapes.is_ready()) r.gpu_shapes.begin_direct();
            defer if (r.gpu_shapes.is_ready()) r.gpu_shapes.finish_direct();
            try b.clip(null);
            const whole = result.dirty_count == result.total_count and copy_count == 0;
            if (whole) {
                try b.clear(background);
                b.stats = &r.last_paint;
                b.stats_clip = view;
                defer {
                    b.stats = null;
                    b.stats_clip = null;
                }
                try paint.paint(frame, b, resources, r.scale, frame.caret_color);
                r.last_paint.replay_regions = 1;
                r.last_paint.replay_visits = frame.commands.len;
                r.last_paint.repaint_pixels = pixel_count(view);
            } else {
                if (!r.bins.reset(@intCast(height), damage.TILE_SIZE)) return r.give_up(b);
                if (!try r.copy_dirty(copies[0..copy_count])) return r.give_up(b);
                const binned = r.bins.fill_bounds(r.cmd_bounds.items);
                for (r.bins.regions(), 0..) |region, index| {
                    try b.clip(region);
                    try b.clear_part(region, background);
                    b.stats = &r.last_paint;
                    b.stats_clip = region;
                    defer {
                        b.stats = null;
                        b.stats_clip = null;
                    }
                    if (binned) {
                        const ops = r.bins.ops(@intCast(index));
                        try paint.paint_binned(
                            frame,
                            b,
                            resources,
                            r.scale,
                            frame.caret_color,
                            region,
                            ops,
                        );
                        r.last_paint.replay_visits += ops.len;
                    } else {
                        r.last_paint.replay_visits += try paint.paint_region_filtered(
                            frame,
                            b,
                            resources,
                            r.scale,
                            frame.caret_color,
                            region,
                            r.cmd_bounds.items,
                        );
                    }
                    try b.fade_reset();
                    r.last_paint.replay_regions += 1;
                    r.last_paint.repaint_pixels += pixel_count(region);
                }
            }
        }
        try r.grid.submit(result, b);
        r.cached_generation = r.measure_state.generation;
        r.cached_coverage_generation = r.atlas.coverage_generation;
        return true;
    }

    fn composite(r: *Renderer, texture: *c.SDL_Texture) Error!void {
        if (!c.SDL_RenderTexture(r.sdl_renderer, texture, null, null))
            return sdl_error("composite cached target");
        r.last_paint.composites += 1;
    }

    fn scroll_cache(r: *Renderer, slot: usize) ?*scroll.Cache {
        if (slot == 0) return &r.cells;
        return if (r.extra_cells[slot - 1]) |*cache| cache else null;
    }

    fn scroll_cache_const(r: *const Renderer, slot: usize) ?*const scroll.Cache {
        if (slot == 0) return &r.cells;
        return if (r.extra_cells[slot - 1]) |*cache| cache else null;
    }

    fn invalidate_scroll_caches(r: *Renderer) void {
        r.cells.invalidate();
        for (&r.extra_cells) |*slot| {
            if (slot.*) |*cache| cache.invalidate();
        }
    }

    fn acquire_scroll_slot(
        r: *Renderer,
        box: PixelRect,
        used: *[scroll_hint.MAX_REGIONS]bool,
    ) ?u8 {
        for (0..scroll_hint.MAX_REGIONS) |slot| {
            if (used[slot]) continue;
            const cache = r.scroll_cache_const(slot) orelse continue;
            if (cache.phase == .ready and std.meta.eql(cache.viewport, box)) {
                used[slot] = true;
                return @intCast(slot);
            }
        }
        for (0..scroll_hint.MAX_REGIONS) |slot| {
            if (used[slot]) continue;
            if (slot > 0 and r.extra_cells[slot - 1] == null) {
                r.extra_cells[slot - 1] = scroll.Cache.init(r.gpa) catch return null;
            }
            used[slot] = true;
            return @intCast(slot);
        }
        return null;
    }

    // A reusable cell only needs a snapshot if update_dirty will write part of it.
    fn has_dirty_scroll_pixels(r: *const Renderer, slot: u8, viewport: PixelRect) bool {
        const cache = r.scroll_cache_const(slot) orelse return false;
        const side: i32 = damage.TILE_SIZE;
        const right = viewport.x + viewport.width;
        const bottom = viewport.y + viewport.height;
        var top = viewport.y;
        while (top < bottom) {
            const end = @min(bottom, top + side - @mod(top, side));
            var left = viewport.x;
            while (left < right) {
                const edge = @min(right, left + side - @mod(left, side));
                const column: u32 = @intCast(@divFloor(left, side));
                const row: u32 = @intCast(@divFloor(top, side));
                if (r.grid.is_dirty(column, row)) {
                    var y = top;
                    while (y < end) : (y = cache.row_end(y, end)) {
                        var x = left;
                        while (x < edge) : (x = cache.column_end(x, edge)) {
                            if (cache.source_at(x, y) != null) return true;
                        }
                    }
                }
                left = edge;
            }
            top = end;
        }
        return false;
    }

    // SDL cannot sample the active render target. Save all moving region overlaps before any
    // dirty destination is cleared. The backup need not contain exposed strips.
    fn snapshot_overlaps(
        r: *Renderer,
        b: *Backend,
        active: []const ScrollMove,
        out: *[scroll_hint.MAX_REGIONS]Copy,
    ) Error!usize {
        if (active.len == 0) return 0;
        var req_w: i32 = 0;
        var sum_h: i32 = 0;
        var sources: [scroll_hint.MAX_REGIONS]PixelRect = undefined;
        for (active, 0..) |m, i| {
            const cache = r.scroll_cache_const(m.slot).?;
            var source = m.hint.box;
            source.y += @max(0, cache.dy);
            source.height -= @intCast(@abs(cache.dy));
            assert(source.height > 0);
            sources[i] = source;
            req_w = @max(req_w, m.hint.box.width);
            sum_h += source.height;
        }
        const req_h: i32 = if (active.len == 1) active[0].hint.box.height else sum_h;
        if (r.scroll_scratch == null or r.scratch_width != req_w or r.scratch_height != req_h) {
            const texture = r.new_target(req_w, req_h) orelse return 0;
            if (r.scroll_scratch) |old| c.SDL_DestroyTexture(old);
            r.scroll_scratch = texture;
            r.scratch_width = req_w;
            r.scratch_height = req_h;
        }
        if (!c.SDL_SetRenderTarget(r.sdl_renderer, r.scroll_scratch))
            return sdl_error("set scroll scratch target");
        try b.clip(null);
        var scratch_y: i32 = 0;
        for (active, 0..) |m, i| {
            const source = sources[i];
            const dst: PixelRect = .{
                .x = 0,
                .y = scratch_y,
                .width = source.width,
                .height = source.height,
            };
            if (!c.SDL_RenderTexture(
                r.sdl_renderer,
                r.target_texture,
                &frect(source),
                &frect(dst),
            )) return sdl_error("save scroll overlap");
            out[i] = .{ .source = source, .scratch_y = scratch_y, .slot = m.slot };
            scratch_y += source.height;
            r.last_paint.scroll_copies += 1;
        }
        // A target switch need not report a failed submission of the overlap copy.
        try b.flush();
        return active.len;
    }

    /// Too many dirty rectangles for the bins: paint the whole frame on the output and keep
    /// no comparison base. The copies already in the target are stale.
    fn give_up(r: *Renderer, b: *Backend) Error!bool {
        r.grid.invalidate();
        r.invalidate_scroll_caches();
        r.last_paint.fallback = true;
        try b.restore_output();
        return false;
    }

    fn scroll_row_end(r: *const Renderer, copies: []const Copy, top: i32, bottom: i32) i32 {
        var end = bottom;
        for (copies) |copied| {
            const cache = r.scroll_cache_const(copied.slot).?;
            end = @min(end, cache.row_end(top, end));
        }
        return end;
    }

    fn scroll_column_end(r: *const Renderer, copies: []const Copy, x: i32, right: i32) i32 {
        var edge = right;
        for (copies) |copied| {
            const cache = r.scroll_cache_const(copied.slot).?;
            edge = @min(edge, cache.column_end(x, edge));
        }
        return edge;
    }

    fn scroll_reuse_at(r: *const Renderer, copies: []const Copy, x: i32, y: i32) ?usize {
        for (copies, 0..) |copied, i| {
            const cache = r.scroll_cache_const(copied.slot).?;
            if (cache.source_at(x, y) != null) return i;
        }
        return null;
    }

    /// Copy the reusable scroll pixels of the dirty tiles and add the rest to the bins.
    /// False at the limit of the bins.
    fn copy_dirty(r: *Renderer, copies: []const Copy) Error!bool {
        for (0..r.grid.rows) |row| {
            const tile_y: u32 = @intCast(row);
            const first = r.grid.tile_rect(0, tile_y);
            const bottom = first.y + first.height;
            var top = first.y;
            while (top < bottom) {
                const end = if (copies.len != 0)
                    r.scroll_row_end(copies, top, bottom)
                else
                    bottom;
                var x: u32 = 0;
                while (x < r.grid.columns) {
                    if (!r.grid.is_dirty(x, tile_y)) {
                        x += 1;
                        continue;
                    }
                    var dst = r.grid.tile_rect(x, tile_y);
                    dst.y = top;
                    dst.height = end - top;
                    x += 1;
                    while (x < r.grid.columns and r.grid.is_dirty(x, tile_y)) : (x += 1) {
                        dst.width += r.grid.tile_rect(x, tile_y).width;
                    }
                    const right = dst.x + dst.width;
                    while (dst.x < right) {
                        const reuse = r.scroll_reuse_at(copies, dst.x, top);
                        var edge = right;
                        if (copies.len != 0) {
                            edge = r.scroll_column_end(copies, dst.x, right);
                            while (edge < right) {
                                if (r.scroll_reuse_at(copies, edge, top) != reuse) break;
                                edge = r.scroll_column_end(copies, edge, right);
                            }
                        }
                        dst.width = edge - dst.x;
                        if (reuse) |copy_idx| {
                            const copied = copies[copy_idx];
                            const cache = r.scroll_cache_const(copied.slot).?;
                            var src = dst;
                            src.x -= copied.source.x;
                            src.y += cache.dy - copied.source.y + copied.scratch_y;
                            if (!c.SDL_RenderTexture(
                                r.sdl_renderer,
                                r.scroll_scratch,
                                &frect(src),
                                &frect(dst),
                            )) return sdl_error("restore scroll pixels");
                            r.last_paint.scroll_pixels += pixel_count(dst);
                            r.last_paint.scroll_copies += 1;
                        } else if (!r.bins.add(dst)) return false;
                        dst.x = edge;
                    }
                }
                top = end;
            }
        }
        return true;
    }
    /// The pixels of the last frame of an offscreen target, as RGBA rows in physical pixels.
    pub fn capture(
        r: *Renderer,
        gpa: std.mem.Allocator,
    ) (Error || error{ OutOfMemory, TooLarge })!png.Image {
        return capture_surface(r.surface orelse unreachable, gpa);
    }

    pub const CapturePngError = Error || paint.Painter(Backend).Error ||
        error{ OutOfMemory, TooLarge };

    /// Paint a separate layout with the window's font scale and density, without a window,
    /// video driver change or changes to the live atlas and render target.
    pub fn capture_png(
        r: *Renderer,
        frame: *const Frame,
        size: ymui.metrics.Size,
        background: Rgba,
    ) CapturePngError!png.Image {
        var scale = r.scale;
        scale.logical = size;
        const width = size.width * scale.density;
        const height = size.height * scale.density;
        if (!(width >= 0.5 and width <= png.SIDE_MAX)) return error.TooLarge;
        if (!(height >= 0.5 and height <= png.SIDE_MAX)) return error.TooLarge;
        const surface = c.SDL_CreateSurface(
            @intFromFloat(@round(width)),
            @intFromFloat(@round(height)),
            c.SDL_PIXELFORMAT_RGBA32,
        ) orelse return sdl_error("SDL_CreateSurface");
        defer c.SDL_DestroySurface(surface);
        const software = c.SDL_CreateSoftwareRenderer(surface) orelse
            return sdl_error("SDL_CreateSoftwareRenderer");
        defer c.SDL_DestroyRenderer(software);
        if (!c.SDL_SetRenderDrawBlendMode(software, c.SDL_BLENDMODE_BLEND))
            return sdl_error("SDL_SetRenderDrawBlendMode");
        var textures: [font.ATLAS_PAGES_MAX]?*c.SDL_Texture = @splat(null);
        textures[0] = try create_atlas_texture(software);
        defer for (textures) |texture| {
            if (texture) |tex| c.SDL_DestroyTexture(tex);
        };
        var color_texture: ?*c.SDL_Texture = null;
        defer if (color_texture) |tex| c.SDL_DestroyTexture(tex);
        var atlas: font.Atlas = try .init(r.gpa);
        defer atlas.deinit(r.gpa);
        atlas.request_full_upload();
        var backend: Backend = .{
            .renderer = software,
            .atlas = &textures,
            .color_atlas = &color_texture,
            .upload_buffer = r.upload_buffer,
            .calls = null,
        };
        try backend.clear(background);
        const resources: paint.Resources = .{ .fonts = &r.fonts, .atlas = &atlas };
        try paint.paint(frame, &backend, resources, scale, frame.caret_color);
        try backend.flush();
        return capture_surface(surface, r.gpa);
    }

    fn capture_surface(
        surface: *c.SDL_Surface,
        gpa: std.mem.Allocator,
    ) (Error || error{ OutOfMemory, TooLarge })!png.Image {
        if (!c.SDL_LockSurface(surface)) return sdl_error("SDL_LockSurface");
        defer c.SDL_UnlockSurface(surface);
        const width: u32 = @intCast(surface.w);
        const height: u32 = @intCast(surface.h);
        const pitch: usize = @intCast(surface.pitch);
        const pixels = surface.pixels orelse return sdl_error("SDL_LockSurface");
        const source: [*]const u8 = @ptrCast(pixels);
        var image: png.Image = try .init(gpa, width, height);
        const row_bytes = @as(usize, width) * 4;
        for (0..height) |row| {
            const target = image.pixels[row * row_bytes ..][0..row_bytes];
            @memcpy(target, source[row * pitch ..][0..row_bytes]);
        }
        return image;
    }

    /// Text input (and the IME) is on while a text field has the caret; the IME opens at it.
    /// Every text field (composer, palette, diff find, settings) sets the frame's caret, so this
    /// is the one place that moves the candidate window; it is sent again only on a change.
    fn text_input_at(r: *Renderer, caret: ?Caret) void {
        const item = caret orelse {
            if (r.text_input_on and !c.SDL_StopTextInput(r.window))
                log.warn("SDL_StopTextInput: {s}", .{std.mem.span(c.SDL_GetError())});
            r.text_input_on = false;
            r.ime_area.reset();
            return;
        };
        if (!r.text_input_on) {
            if (!c.SDL_StartTextInput(r.window)) {
                log.warn("SDL_StartTextInput: {s}", .{std.mem.span(c.SDL_GetError())});
                return;
            }
            r.text_input_on = true;
            r.ime_area.reset();
        }
        // SDL window coordinates: logical pixels.
        const area = input.ime_area(item.box, r.scale.logical);
        if (!r.ime_area.update(area)) return;
        const rect: c.SDL_Rect = .{ .x = area.x, .y = area.y, .w = area.w, .h = area.h };
        if (!c.SDL_SetTextInputArea(r.window, &rect, area.cursor)) {
            log.warn("SDL_SetTextInputArea: {s}", .{std.mem.span(c.SDL_GetError())});
            r.ime_area.reset();
        }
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

    /// After an `.input` wake: whether it asks for a frame. A pointer move alone that changes
    /// nothing the last frame of `ctx` read (`Context.motion_matters`) moves the pointer with
    /// no frame; any other wake (other events, a float window's, a close) asks for one.
    pub fn input_due(r: *Renderer, ctx: *ymui.Context) bool {
        const items = r.event_list.events.items;
        if (items.len != 1 or items[0].data != .motion) return true;
        const motion = items[0].data.motion;
        if (ctx.motion_matters(motion)) return true;
        ctx.pointer_move(motion);
        r.event_list.clear();
        return false;
    }

    pub fn window_visibility(r: *const Renderer) pacing.Visibility {
        if (r.surface != null) return .focused;
        const flags = c.SDL_GetWindowFlags(r.window);
        // The flags agree with the events; they also hold the state before the first event.
        const state: pacing.WindowState = if (flags & c.SDL_WINDOW_HIDDEN != 0)
            .hidden
        else if (flags & c.SDL_WINDOW_MINIMIZED != 0)
            .minimized
        else if (flags & c.SDL_WINDOW_OCCLUDED != 0)
            .occluded
        else
            r.window_state;
        return pacing.visibility_of(state, flags & c.SDL_WINDOW_INPUT_FOCUS != 0);
    }

    /// The power source, probed again at most once per `power.PROBE_INTERVAL_MS`. A headless
    /// window keeps `.unknown`: its frames do not depend on the machine.
    fn power_now(r: *Renderer) power.PowerSource {
        if (r.surface != null) return .unknown;
        const now = r.now_ms();
        if (r.power_probe_ms) |last| {
            if (now -| last < power.PROBE_INTERVAL_MS) return r.power_source;
        }
        r.power_source = power.probe(r.io);
        r.power_probe_ms = now;
        return r.power_source;
    }

    pub fn frame_delay(
        r: *Renderer,
        schedule: ymui.renderer.Schedule,
        pending: pacing.Pending,
    ) ?u32 {
        return r.frame_delay_with_activity(schedule, pending, .active);
    }

    pub fn frame_delay_with_activity(
        r: *Renderer,
        schedule: ymui.renderer.Schedule,
        pending: pacing.Pending,
        activity: pacing.Activity,
    ) ?u32 {
        return pacing.delay_for_power(
            r.window_visibility(),
            activity,
            r.last_present_ms,
            r.now_ms(),
            schedule,
            pending,
            r.refresh_ms,
            r.power_now(),
        );
    }
    /// Waits for SDL events, one of `handles` (at most one: the host socket) or the timeout
    /// (null: none). With events in the list it returns `.input`, also when the handle woke,
    /// so a caller reads its handle after each wait.
    pub fn wait(r: *Renderer, timeout_ms: ?u32, handles: []const u32) WaitError!Wake {
        return r.wait_with(timeout_ms, handles, &.{});
    }

    /// `wait`, and the events of the windows of `others` (by slot; null is a free slot) go to
    /// their renderers. An event in one of them is `.input` too.
    pub fn wait_with(
        r: *Renderer,
        timeout_ms: ?u32,
        handles: []const u32,
        others: []const ?*Renderer,
    ) WaitError!Wake {
        assert(handles.len <= 1);
        assert(others.len <= OTHERS_MAX);
        var ids: [OTHERS_MAX]c.SDL_WindowID = @splat(0);
        for (others, ids[0..others.len]) |other, *id| {
            if (other) |item| id.* = item.window_id;
        }
        var timeout = timeout_ms;
        if (r.expose_pending) {
            if (r.frame_delay(.{}, .now)) |delay| timeout = @min(timeout orelse delay, delay);
        }
        if (handles.len == 1) try r.watch_handle(handles[0]);
        const deadline_ms: ?u64 = if (timeout) |limit| r.now_ms() +| limit else null;
        var woke = false;
        var exposed = false;
        r.wait_events = 0;
        while (true) {
            var sdl_event: c.SDL_Event = undefined;
            const got = if (deadline_ms) |deadline| blk: {
                const now = r.now_ms();
                const rem: i32 = @intCast(@min(deadline -| now, std.math.maxInt(i32)));
                break :blk c.SDL_WaitEventTimeout(&sdl_event, rem);
            } else c.SDL_WaitEvent(&sdl_event);
            if (got) {
                r.wait_events += 1;
                if (try r.take_routed(others, ids[0..others.len], &sdl_event, &exposed))
                    woke = true;
                for (0..EVENTS_PER_WAIT_MAX) |_| {
                    if (!c.SDL_PollEvent(&sdl_event)) break;
                    r.wait_events += 1;
                    if (try r.take_routed(others, ids[0..others.len], &sdl_event, &exposed))
                        woke = true;
                }
            }
            if (r.event_list.events.items.len > 0 or r.quit_request != null) return .input;
            for (others) |other| {
                const item = other orelse continue;
                if (item.event_list.events.items.len > 0 or item.quit_request != null)
                    return .input;
                if (item.expose_pending) return .input;
            }
            if (!got or woke or exposed or r.expose_pending) break;
            if (deadline_ms) |deadline| {
                if (r.now_ms() >= deadline) break;
            }
        }
        // Preserve an expose across the background floor. A regular frame satisfies it too.
        r.expose_pending = r.expose_pending or (exposed and r.surface == null);
        if (r.expose_pending and r.frame_delay(.{}, .now) == 0) {
            r.expose_pending = false;
            const texture = r.target_texture orelse return .input;
            if (r.paint_mode != .cached or r.grid.phase != .finished or
                r.cached_coverage_generation != r.atlas.coverage_generation or
                r.cached_generation != r.measure_generation()) return .input;
            var width: c_int = 0;
            var height: c_int = 0;
            if (!c.SDL_GetCurrentRenderOutputSize(r.sdl_renderer, &width, &height))
                return sdl_error("SDL_GetCurrentRenderOutputSize");
            if (width != r.target_width or height != r.target_height) return .input;
            r.last_paint = .{};
            try r.composite(texture);
            if (!c.SDL_RenderPresent(r.sdl_renderer)) return sdl_error("SDL_RenderPresent");
            r.presents += 1;
            r.last_present_ms = r.now_ms();
        }
        if (woke) return .{ .handle = 0 };
        return .timeout;
    }
    /// One SDL event into the list of its window's renderer: this one or one of `others`
    /// (with their window ids `ids`). An SDL event of a window that closed goes nowhere. True
    /// when it is the host watch's wake.
    fn take_routed(
        r: *Renderer,
        others: []const ?*Renderer,
        ids: []const c.SDL_WindowID,
        sdl_event: *const c.SDL_Event,
        exposed: *bool,
    ) WaitError!bool {
        switch (input.route(sdl_event, r.window_id, ids)) {
            .main => return r.take(sdl_event, exposed),
            .float => |slot| {
                const other = others[slot].?;
                var other_exposed = false;
                _ = try other.take(sdl_event, &other_exposed);
                other.expose_pending = other.expose_pending or other_exposed;
                return false;
            },
            .none => return false,
        }
    }

    /// One SDL event into the list; true when it is the host watch's wake.
    fn take(r: *Renderer, sdl_event: *const c.SDL_Event, exposed: *bool) WaitError!bool {
        if (sdl_event.type == r.wake_type + 2) {
            r.folder_dialog_open = false;
            const raw: [*:0]const u8 = @ptrCast(sdl_event.user.data1 orelse return false);
            defer c.SDL_free(sdl_event.user.data1);
            const path = std.mem.span(raw);
            @memcpy(r.picked_folder[0..path.len], path);
            r.picked_folder_len = @intCast(path.len);
            return true;
        }
        if (sdl_event.type == r.wake_type + 1) {
            r.file_dialog_open = false;
            const raw: [*:0]const u8 = @ptrCast(sdl_event.user.data1 orelse return false);
            defer c.SDL_free(sdl_event.user.data1);
            const span = try r.event_list.append_text(r.gpa, std.mem.span(raw));
            try r.event_list.append(r.gpa, .{ .drop = .{
                .path = span,
                .position = .{ .x = 0, .y = 0 },
                .source = .file_picker,
            } });
            return false;
        }
        if (window_event_of(sdl_event.type)) |event| {
            const before = r.window_state;
            r.window_state = pacing.next_window_state(before, event);
            // Back from occluded: a full frame at once. Shown and restored add one below.
            if (before != .visible and r.window_state == .visible and event == .exposed) {
                r.expose_pending = true;
                try r.append_size();
            }
        }
        switch (sdl_event.type) {
            c.SDL_EVENT_WINDOW_SHOWN, c.SDL_EVENT_WINDOW_RESTORED => {
                // A hidden window can accumulate model changes without producing a frame.
                try r.append_size();
                return false;
            },
            c.SDL_EVENT_RENDER_DEVICE_LOST => return error.RenderDeviceLost,
            c.SDL_EVENT_RENDER_TARGETS_RESET => {
                r.invalidate_target();
                try r.append_size();
                return false;
            },
            c.SDL_EVENT_RENDER_DEVICE_RESET => {
                r.invalidate_target();
                r.gpu_shapes.deinit();
                r.gpu_shapes = GpuShapes.init(r.gpa, r.sdl_renderer);
                try r.renew_atlas_texture();
                try r.append_size();
                return false;
            },
            else => {},
        }
        if (sdl_event.type == c.SDL_EVENT_KEY_UP) {
            switch (sdl_event.key.key) {
                c.SDLK_D,
                c.SDLK_LSHIFT,
                c.SDLK_RSHIFT,
                c.SDLK_LGUI,
                c.SDLK_RGUI,
                c.SDLK_LCTRL,
                c.SDLK_RCTRL,
                => {
                    r.dictation_key_released = true;
                    return true;
                },
                else => {},
            }
        }
        if (sdl_event.type == c.SDL_EVENT_MOUSE_MOTION or
            sdl_event.type == c.SDL_EVENT_MOUSE_BUTTON_DOWN or
            sdl_event.type == c.SDL_EVENT_MOUSE_BUTTON_UP or
            sdl_event.type == c.SDL_EVENT_MOUSE_WHEEL)
        {
            r.has_pointer = true;
        }
        const drag_active = sdl_event.type == c.SDL_EVENT_MOUSE_MOTION and
            sdl_event.motion.state != 0;
        const outcome = try input.translate(&r.event_list, r.gpa, sdl_event, .{
            .pointer_mods = input.modifiers(c.SDL_GetModState()),
            .wake_type = r.wake_type,
            .motion_filter = .{
                .hover_rects = r.hover_rects.items,
                .track_rects = r.track_rects.items,
                .motion_all = r.motion_all,
                .mods = r.motion_mods,
                .drag_active = drag_active,
            },
            .pointer = &r.pointer_position,
        });
        switch (outcome) {
            .none => {},
            .resize => {
                r.take_scale();
                try r.append_size();
            },
            .expose => exposed.* = true,
            .paste => try r.append_paste(),
            .wake => return true,
            .window_close => r.quit_request = .window_close,
            .app_quit => r.quit_request = .app_quit,
        }
        return false;
    }

    /// A resize event: the layout and every pixel draw again.
    fn append_size(r: *Renderer) ymui.event.Error!void {
        try r.event_list.append(r.gpa, .{ .resize = r.scale.logical });
    }

    fn append_paste(r: *Renderer) WaitError!void {
        // Finder also offers the filename as text. Prefer its local file URL.
        if (builtin.os.tag == .macos and c.SDL_HasClipboardData("public.file-url")) {
            var size: usize = 0;
            if (c.SDL_GetClipboardData("public.file-url", &size)) |raw| {
                defer c.SDL_free(raw);
                if (size > 0 and size <= 3 * std.fs.max_path_bytes + 32) {
                    const url: [*]const u8 = @ptrCast(raw);
                    try r.append_paste_drop(.clipboard_file, url[0..size]);
                    return;
                }
            }
        }
        const raw: [*c]u8 = c.SDL_GetClipboardText();
        if (raw == null) return r.append_image_paste();
        defer c.SDL_free(raw);
        const text = std.mem.span(raw);
        if (text.len == 0) return r.append_image_paste();
        const kept = paint.utf8_prefix(text, PASTE_BYTES_MAX);
        if (kept.len == 0) return;
        const span = try r.event_list.append_text(r.gpa, kept);
        try r.event_list.append(
            r.gpa,
            .{ .paste = .{ .text = span, .truncated = kept.len < text.len } },
        );
    }

    fn append_image_paste(r: *Renderer) ymui.event.Error!void {
        for ([_][*:0]const u8{ "image/png", "image/jpeg" }) |mime| {
            if (!c.SDL_HasClipboardData(mime)) continue;
            var size: usize = 0;
            const raw: [*]const u8 = @ptrCast(c.SDL_GetClipboardData(mime, &size) orelse continue);
            defer c.SDL_free(@constCast(raw));
            // Do not copy a clipboard item larger than a whole wire prompt.
            const copied = if (size <= IMAGE_PASTE_BYTES_MAX) size else 0;
            return r.append_paste_drop(.clipboard_image, raw[0..copied]);
        }
        if (builtin.os.tag == .macos) {
            for ([_][*:0]const u8{ "public.tiff", "public.heic" }) |uti| {
                if (!c.SDL_HasClipboardData(uti)) continue;
                var size: usize = 0;
                const data = c.SDL_GetClipboardData(uti, &size) orelse continue;
                defer c.SDL_free(data);
                const bytes: [*]const u8 = @ptrCast(data);
                const converted = @import("paste_image.zig").png(r.gpa, bytes[0..size]) catch |err|
                    switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.Unreadable, error.TooLarge => return r.append_paste_drop(
                            .clipboard_image,
                            "",
                        ),
                    };
                defer r.gpa.free(converted);
                return r.append_paste_drop(.clipboard_image, converted);
            }
        }
    }

    fn append_paste_drop(
        r: *Renderer,
        source: ymui.event.Drop.Source,
        bytes: []const u8,
    ) ymui.event.Error!void {
        const span = try r.event_list.append_text(r.gpa, bytes);
        try r.event_list.append(r.gpa, .{ .drop = .{
            .path = span,
            .position = .{ .x = 0, .y = 0 },
            .source = source,
        } });
    }

    pub fn pick_files(r: *Renderer, start: []const u8) void {
        if (r.file_dialog_open) return;
        r.file_dialog_open = true;
        var location: [std.fs.max_path_bytes + 1]u8 = undefined;
        const initial: ?[*:0]const u8 = if (start.len > 0 and start.len < location.len) blk: {
            @memcpy(location[0..start.len], start);
            location[start.len] = 0;
            break :blk location[0..start.len :0].ptr;
        } else null;
        const tag: *anyopaque = @ptrFromInt(r.wake_type + 1);
        c.SDL_ShowOpenFileDialog(files_picked, tag, r.window, null, 0, initial, true);
    }

    pub fn pick_folder(r: *Renderer, start: []const u8) void {
        if (r.folder_dialog_open) return;
        r.folder_dialog_open = true;
        var location: [std.fs.max_path_bytes + 1]u8 = undefined;
        assert(start.len < location.len);
        @memcpy(location[0..start.len], start);
        location[start.len] = 0;
        const initial = location[0..start.len :0];
        const tag: *anyopaque = @ptrFromInt(r.wake_type + 2);
        c.SDL_ShowOpenFolderDialog(folder_picked, tag, r.window, initial.ptr, false);
    }

    pub fn take_picked_folder(r: *Renderer) ?[]const u8 {
        if (r.picked_folder_len == 0) return null;
        const path = r.picked_folder[0..r.picked_folder_len];
        r.picked_folder_len = 0;
        return path;
    }

    fn folder_picked(tag: ?*anyopaque, files: [*c]const [*c]const u8, _: c_int) callconv(.c) void {
        var event = std.mem.zeroes(c.SDL_Event);
        event.user.type = @intCast(@intFromPtr(tag));
        if (files != null and files[0] != null) {
            const path = files[0];
            var len: usize = 0;
            while (len <= std.fs.max_path_bytes and path[len] != 0) len += 1;
            if (len <= std.fs.max_path_bytes) event.user.data1 = c.SDL_strdup(path);
        }
        if (!c.SDL_PushEvent(&event) and event.user.data1 != null) c.SDL_free(event.user.data1);
    }

    const IMAGE_PASTE_BYTES_MAX = 2 * 1024 * 1024;
    const FILE_SELECTION_MAX = 32;

    fn files_picked(tag: ?*anyopaque, files: [*c]const [*c]const u8, _: c_int) callconv(.c) void {
        var pushed: u32 = 0;
        if (files != null) {
            for (0..FILE_SELECTION_MAX) |index| {
                const path = files[index];
                if (path == null) break;
                const limit = input.TEXT_BYTES_MAX;
                var len: u32 = 0;
                while (len <= limit and path[len] != 0) len += 1;
                if (len > limit) continue;
                const copy = c.SDL_strdup(path);
                if (copy == null) break;
                var event = std.mem.zeroes(c.SDL_Event);
                event.user.type = @intCast(@intFromPtr(tag));
                event.user.data1 = copy;
                if (c.SDL_PushEvent(&event)) {
                    pushed += 1;
                } else {
                    c.SDL_free(copy);
                }
            }
        }
        if (pushed == 0) {
            var event = std.mem.zeroes(c.SDL_Event);
            event.user.type = @intCast(@intFromPtr(tag));
            _ = c.SDL_PushEvent(&event);
        }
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
        watch.handle.store(@bitCast(handle), .release);
        watch.armed.store(true, .release);
    }

    /// A copy goes to the clipboard at once; a copy over CLIPBOARD_BYTES_MAX does not go.
    pub fn clipboard_set(r: *Renderer, text: []const u8) ymui.CopyError!void {
        if (text.len > CLIPBOARD_BYTES_MAX) return error.ClipboardTooLarge;
        const copy = try r.gpa.dupeSentinel(u8, text, 0);
        defer r.gpa.free(copy);
        if (!c.SDL_SetClipboardText(copy)) {
            log.warn("SDL_SetClipboardText: {s}", .{std.mem.span(c.SDL_GetError())});
            return error.ClipboardRefused;
        }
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

/// The window state event of an SDL event type, or null for any other event.
fn window_event_of(event_type: u32) ?pacing.WindowEvent {
    return switch (event_type) {
        c.SDL_EVENT_WINDOW_SHOWN => .shown,
        c.SDL_EVENT_WINDOW_HIDDEN => .hidden,
        c.SDL_EVENT_WINDOW_EXPOSED => .exposed,
        c.SDL_EVENT_WINDOW_OCCLUDED => .occluded,
        c.SDL_EVENT_WINDOW_MINIMIZED => .minimized,
        c.SDL_EVENT_WINDOW_RESTORED => .restored,
        else => null,
    };
}

/// The atlas texture: RGBA with straight alpha, drawn one to one, so the nearest sample is
/// exact.
fn create_atlas_texture(renderer: *c.SDL_Renderer) Error!*c.SDL_Texture {
    const texture = c.SDL_CreateTexture(
        renderer,
        c.SDL_PIXELFORMAT_RGBA32,
        c.SDL_TEXTUREACCESS_STATIC,
        font.ATLAS_SIDE,
        font.ATLAS_SIDE,
    ) orelse return sdl_error("SDL_CreateTexture");
    errdefer c.SDL_DestroyTexture(texture);
    if (!c.SDL_SetTextureBlendMode(texture, c.SDL_BLENDMODE_BLEND))
        return sdl_error("SDL_SetTextureBlendMode");
    if (!c.SDL_SetTextureScaleMode(texture, c.SDL_SCALEMODE_NEAREST))
        return sdl_error("SDL_SetTextureScaleMode");
    return texture;
}

/// The RGBA32 color-emoji atlas texture, drawn one to one with straight alpha.
fn create_color_atlas_texture(renderer: *c.SDL_Renderer) Error!*c.SDL_Texture {
    const texture = c.SDL_CreateTexture(
        renderer,
        c.SDL_PIXELFORMAT_RGBA32,
        c.SDL_TEXTUREACCESS_STATIC,
        font.COLOR_ATLAS_SIDE,
        font.COLOR_ATLAS_SIDE,
    ) orelse return sdl_error("SDL_CreateTexture");
    errdefer c.SDL_DestroyTexture(texture);
    if (!c.SDL_SetTextureBlendMode(texture, c.SDL_BLENDMODE_BLEND))
        return sdl_error("SDL_SetTextureBlendMode");
    if (!c.SDL_SetTextureScaleMode(texture, c.SDL_SCALEMODE_NEAREST))
        return sdl_error("SDL_SetTextureScaleMode");
    return texture;
}
/// Ends the frame loop's wait from any thread with the event `wake_type` (`Renderer.wake_type`):
/// SDL_PushEvent is safe from any thread. A queue that refuses the event is full of events
/// already, each of which ends the wait.
pub fn push_wake(wake_type: u32) void {
    var event = std.mem.zeroes(c.SDL_Event);
    event.type = wake_type;
    _ = c.SDL_PushEvent(&event);
}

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
        .resize_nwse => c.SDL_SYSTEM_CURSOR_NWSE_RESIZE,
    };
}

/// The painter's backend on the SDL renderer, in physical pixels (render scale 1).
const Backend = struct {
    renderer: *c.SDL_Renderer,
    /// The coverage page textures; a null page gets its texture on its first upload.
    atlas: *[font.ATLAS_PAGES_MAX]?*c.SDL_Texture,
    color_atlas: *?*c.SDL_Texture,
    upload_buffer: []u8,
    /// The color and alpha mod of each coverage page texture now.
    tints: [font.ATLAS_PAGES_MAX]?Rgba = @splat(null),
    /// The alpha mod of the color-emoji atlas texture now (RGB mod stays 255).
    color_tint_alpha: ?u8 = null,
    gpu_shapes: ?*GpuShapes = null,
    fade: FadeState = .{},
    base_target: ?*c.SDL_Texture = null,
    current_clip: ?PixelRect = null,
    shadow_painter: ?*ShadowPainter = null,
    local_shadow: ShadowPainter = .{},
    calls: ?*frame_stats.Calls,
    /// Optional cached-repaint stats populated during dirty-region painting.
    stats: ?*PaintStats = null,
    stats_clip: ?PixelRect = null,
    /// The store that a source image draws from.
    images: ?paint.Images = null,

    pub const Error = error{SdlFailed};

    fn clipped_bounds(b: *const Backend, rect: PixelRect) PixelRect {
        var hit = rect;
        if (b.stats_clip) |limit| hit = hit.intersect(limit);
        if (b.current_clip) |limit| hit = hit.intersect(limit);
        return hit;
    }

    fn note_fill(b: *Backend, rect: PixelRect) void {
        const stats = b.stats orelse return;
        const hit = b.clipped_bounds(rect);
        if (hit.is_empty()) return;
        stats.replay_fills += 1;
        stats.replay_bounds = join_bounds(stats.replay_bounds, hit);
    }

    fn note_image(b: *Backend, rect: PixelRect) void {
        const stats = b.stats orelse return;
        const hit = b.clipped_bounds(rect);
        if (hit.is_empty()) return;
        stats.replay_images += 1;
        stats.replay_bounds = join_bounds(stats.replay_bounds, hit);
    }

    fn join_bounds(existing: ?PixelRect, part: PixelRect) PixelRect {
        const a = existing orelse return part;
        const x = @min(a.x, part.x);
        const y = @min(a.y, part.y);
        const right = @max(a.x + a.width, part.x + part.width);
        const bottom = @max(a.y + a.height, part.y + part.height);
        return .{ .x = x, .y = y, .width = right - x, .height = bottom - y };
    }

    pub fn gpu_active(b: *const Backend) bool {
        const shapes = b.gpu_shapes orelse return false;
        return shapes.is_ready();
    }

    fn clear(b: *Backend, rgba: Rgba) Backend.Error!void {
        try b.color(rgba);
        if (!c.SDL_RenderClear(b.renderer)) return sdl_error("SDL_RenderClear");
        if (b.calls) |calls| calls.clear += 1;
    }

    fn clear_part(b: *Backend, rect: PixelRect, rgba: Rgba) Backend.Error!void {
        if (rgba.a == 255) return b.fill(rect, rgba);
        if (!c.SDL_SetRenderDrawBlendMode(b.renderer, c.SDL_BLENDMODE_NONE))
            return sdl_error("replace dirty pixels");
        try b.fill(rect, rgba);
        if (!c.SDL_SetRenderDrawBlendMode(b.renderer, c.SDL_BLENDMODE_BLEND))
            return sdl_error("blend primitives");
    }

    fn color(b: *Backend, rgba: Rgba) Backend.Error!void {
        if (!c.SDL_SetRenderDrawColor(b.renderer, rgba.r, rgba.g, rgba.b, rgba.a))
            return sdl_error("SDL_SetRenderDrawColor");
        if (b.calls) |calls| calls.draw_color += 1;
    }

    pub fn fill(b: *Backend, rect: PixelRect, rgba: Rgba) Backend.Error!void {
        try b.color(rgba);
        if (!c.SDL_RenderFillRect(b.renderer, &frect(rect))) return sdl_error("SDL_RenderFillRect");
        if (b.calls) |calls| calls.fill += 1;
        b.note_fill(rect);
    }

    pub fn gpu_shape(b: *Backend, cmd: gpu_shapes.Cmd, rect: PixelRect) Backend.Error!void {
        const shapes = b.gpu_shapes orelse return sdl_error("gpu shape without pipeline");
        if (rect.is_empty()) return;
        if (!shapes.draw_direct(b.renderer, cmd, rect, null, 1.0))
            return sdl_error("gpu shape draw");
        if (b.calls) |calls| calls.geometry += 1;
        b.note_fill(rect);
    }

    /// Draws consecutive GPU shapes in one geometry call; `rects` holds one quad per command.
    pub fn gpu_shape_batch(
        b: *Backend,
        cmds: []const gpu_shapes.Cmd,
        rects: []const PixelRect,
    ) Backend.Error!void {
        const shapes = b.gpu_shapes orelse return sdl_error("gpu shape without pipeline");
        if (!shapes.draw_direct_batch(b.renderer, cmds, rects, null, 1.0))
            return sdl_error("gpu shape batch draw");
        if (b.calls) |calls| calls.geometry += 1;
        for (rects) |rect| b.note_fill(rect);
    }
    pub fn fade_start(b: *Backend, region: PixelRect, alpha: u8) Backend.Error!void {
        const shapes = b.gpu_shapes orelse return;
        switch (b.fade.begin(region, alpha, b.current_clip)) {
            .nested, .skip => return,
            .activate => {},
        }
        var width: c_int = 0;
        var height: c_int = 0;
        if (!c.SDL_GetCurrentRenderOutputSize(b.renderer, &width, &height)) {
            b.fade.cancel_activation();
            return;
        }
        const layer = shapes.ensure_fade_layer(b.renderer, width, height) orelse {
            b.fade.cancel_activation();
            return;
        };
        if (!c.SDL_SetRenderTarget(b.renderer, layer)) return sdl_error("set fade target");
        try b.clip(region);
        if (!c.SDL_SetRenderDrawBlendMode(b.renderer, c.SDL_BLENDMODE_NONE))
            return sdl_error("clear fade layer blend");
        if (!c.SDL_SetRenderDrawColor(b.renderer, 0, 0, 0, 0))
            return sdl_error("clear fade layer color");
        if (!c.SDL_RenderFillRect(b.renderer, &frect(region)))
            return sdl_error("clear fade layer");
        if (!c.SDL_SetRenderDrawBlendMode(b.renderer, c.SDL_BLENDMODE_BLEND))
            return sdl_error("restore fade layer blend");
        if (b.calls) |calls| calls.fill += 1;
    }

    pub fn fade_end(b: *Backend) Backend.Error!void {
        switch (b.fade.end()) {
            .none => return,
            .composite => |item| try b.composite_fade(item),
        }
    }

    pub fn fade_reset(b: *Backend) Backend.Error!void {
        switch (b.fade.reset()) {
            .none => return,
            .composite => |item| try b.composite_fade(item),
        }
    }
    fn composite_fade(b: *Backend, item: FadeState.Composite) Backend.Error!void {
        const shapes = b.gpu_shapes orelse return;
        const layer = shapes.fade_layer orelse return;
        if (!c.SDL_SetRenderTarget(b.renderer, b.base_target))
            return sdl_error("restore target after fade");
        try b.clip(item.region);
        if (!c.SDL_SetTextureColorMod(layer, item.alpha, item.alpha, item.alpha))
            return sdl_error("fade layer color mod");
        if (!c.SDL_SetTextureAlphaMod(layer, item.alpha))
            return sdl_error("fade layer alpha mod");
        const rect = frect(item.region);
        if (!c.SDL_RenderTexture(b.renderer, layer, &rect, &rect))
            return sdl_error("composite fade layer");
        if (b.calls) |calls| calls.texture += 1;
        try b.clip(item.restore_clip);
    }

    pub fn shadow(
        b: *Backend,
        shape: ToastShape,
        rect: PixelRect,
        rgba: Rgba,
    ) Backend.Error!void {
        if (b.gpu_active()) {
            const cmd = ShadowPainter.gpu_cmd(shape, rgba);
            return b.gpu_shape(cmd, rect);
        }
        const painter = b.shadow_painter orelse &b.local_shadow;
        const result = painter.draw(b.renderer, shape, rect, rgba) orelse
            return sdl_error("draw toast shadow");
        b.note_fill(rect);
        const calls = b.calls orelse return;
        switch (result.drawn) {
            .hidden => {},
            .reused => calls.texture += 1,
            .uploaded => {
                calls.upload += 1;
                calls.upload_rgba_bytes += result.bytes;
                calls.texture += 1;
            },
        }
    }
    pub fn restore_output(b: *Backend) Backend.Error!void {
        if (!c.SDL_SetRenderTarget(b.renderer, null)) return sdl_error("restore output");
    }

    /// Submit queued draws before their textures or render target change.
    pub fn flush(b: *Backend) Backend.Error!void {
        if (!c.SDL_FlushRenderer(b.renderer)) return sdl_error("SDL_FlushRenderer");
        if (b.calls) |calls| calls.flush += 1;
    }

    pub fn clip(b: *Backend, rect: ?PixelRect) Backend.Error!void {
        b.current_clip = rect;
        const ok = if (rect) |item|
            c.SDL_SetRenderClipRect(
                b.renderer,
                &.{ .x = item.x, .y = item.y, .w = item.width, .h = item.height },
            )
        else
            c.SDL_SetRenderClipRect(b.renderer, null);
        if (!ok) return sdl_error("SDL_SetRenderClipRect");
        if (b.calls) |calls| calls.clip += 1;
    }
    /// Uploads `area` to either the monochrome coverage atlas or the RGBA32 color-emoji atlas.
    /// SDL draws the queued draws before it changes the texture.
    pub fn upload(b: *Backend, atlas: *const font.Atlas, area: font.Area) Backend.Error!void {
        switch (area.kind) {
            .alpha => {
                assert(area.x + area.width <= font.ATLAS_SIDE and
                    area.y + area.height <= font.ATLAS_SIDE);
                const created = b.atlas[area.page] == null;
                const texture = b.atlas[area.page] orelse blk: {
                    const tex = try create_atlas_texture(b.renderer);
                    b.atlas[area.page] = tex;
                    b.tints[area.page] = null;
                    break :blk tex;
                };
                // A new texture has undefined pixels: it takes the whole page.
                const upload_area = if (created) font.Atlas.full_page(area.page) else area;
                const pixels = atlas.page_pixels(area.page);
                const pitch = @as(usize, upload_area.width) * 4;
                var row: u16 = 0;
                for (0..font.ATLAS_SIDE) |_| {
                    if (row >= upload_area.height) break;
                    const rows: u16 = @min(UPLOAD_ROWS, upload_area.height - row);
                    for (0..rows) |index| {
                        const start = (@as(usize, upload_area.y) + row + index) * font.ATLAS_SIDE +
                            upload_area.x;
                        const out = b.upload_buffer[index * pitch ..][0..pitch];
                        for (pixels[start..][0..upload_area.width], 0..) |coverage, column| {
                            out[column * 4 ..][0..4].* = .{ 0xff, 0xff, 0xff, coverage };
                        }
                    }
                    const rect: c.SDL_Rect = .{
                        .x = upload_area.x,
                        .y = upload_area.y + row,
                        .w = upload_area.width,
                        .h = rows,
                    };
                    if (!c.SDL_UpdateTexture(texture, &rect, b.upload_buffer.ptr, @intCast(pitch)))
                        return sdl_error("SDL_UpdateTexture");
                    if (b.calls) |calls| {
                        calls.upload += 1;
                        calls.upload_rgba_bytes += rows * pitch;
                    }
                    row += rows;
                }
            },
            .color => {
                const color_pixels = atlas.color_pixels orelse return;
                assert(area.x + area.width <= font.COLOR_ATLAS_SIDE and
                    area.y + area.height <= font.COLOR_ATLAS_SIDE);
                const created = b.color_atlas.* == null;
                const texture = b.color_atlas.* orelse blk: {
                    const tex = try create_color_atlas_texture(b.renderer);
                    b.color_atlas.* = tex;
                    b.color_tint_alpha = null;
                    break :blk tex;
                };
                const stride = @as(usize, font.COLOR_ATLAS_SIDE) * 4;
                const upload_area: font.Area = if (created)
                    .{
                        .width = font.COLOR_ATLAS_SIDE,
                        .height = font.COLOR_ATLAS_SIDE,
                        .kind = .color,
                    }
                else
                    area;
                const start =
                    (@as(usize, upload_area.y) * font.COLOR_ATLAS_SIDE + upload_area.x) * 4;
                const rect: c.SDL_Rect = .{
                    .x = upload_area.x,
                    .y = upload_area.y,
                    .w = upload_area.width,
                    .h = upload_area.height,
                };
                if (!c.SDL_UpdateTexture(
                    texture,
                    &rect,
                    color_pixels[start..].ptr,
                    @intCast(stride),
                ))
                    return sdl_error("SDL_UpdateTexture");
                if (b.calls) |calls| {
                    calls.upload += 1;
                    calls.upload_rgba_bytes +=
                        @as(u64, upload_area.height) * @as(u64, upload_area.width) * 4;
                }
            },
        }
    }

    pub fn draw_source(
        b: *Backend,
        images: paint.Images,
        id: ImageStore.ImageId,
        uv: ymui.metrics.Rect,
        target: PixelRect,
    ) Backend.Error!bool {
        const crop = source_crop(images, id, uv) orelse return false;
        const texture = b.source_texture(images, id) orelse return false;
        try b.render_source(texture, crop, target);
        return true;
    }

    pub fn draw_source_rounded(
        b: *Backend,
        images: paint.Images,
        id: ImageStore.ImageId,
        uv: ymui.metrics.Rect,
        target: PixelRect,
        radius: u8,
    ) Backend.Error!bool {
        const shapes = b.gpu_shapes orelse return false;
        if (!shapes.is_ready()) return false;
        const norm = normalized_uv(uv) orelse return false;
        const texture = b.source_texture(images, id) orelse return false;
        const rad: f32 = @floatFromInt(radius);
        const cmd = gpu_shapes.image_cmd(
            .from_pixels(target),
            .{ rad, rad, rad, rad },
            .{ norm[0], norm[1] },
            .{ norm[2], norm[3] },
            .{ .r = 255, .g = 255, .b = 255, .a = 255 },
        );
        if (!shapes.draw_direct(b.renderer, cmd, cmd.bounds(), texture, 1.0))
            return sdl_error("gpu rounded image draw");
        if (b.calls) |calls| calls.geometry += 1;
        b.note_image(cmd.bounds());
        return true;
    }
    /// The device texture of a decoded image. The first use uploads its pixels.
    fn source_texture(b: *Backend, images: paint.Images, id: ImageStore.ImageId) ?*c.SDL_Texture {
        const view = images.store.resolve(id) orelse return null;
        return switch (view.texture) {
            .native => |native| @ptrCast(@alignCast(native.handle)),
            .rgba => |pixels| blk: {
                const texture = b.upload_source(view.dimensions, pixels) orelse return null;
                images.store.promote(images.gpa, id, .{
                    .handle = texture,
                    .destroy = destroy_source,
                });
                break :blk texture;
            },
        };
    }

    fn render_source(
        b: *Backend,
        texture: *c.SDL_Texture,
        crop: ymui.metrics.Rect,
        target: PixelRect,
    ) Backend.Error!void {
        const from: c.SDL_FRect = .{ .x = crop.x, .y = crop.y, .w = crop.width, .h = crop.height };
        if (!c.SDL_RenderTexture(b.renderer, texture, &from, &frect(target)))
            return sdl_error("SDL_RenderTexture image");
        if (b.calls) |calls| calls.texture += 1;
        b.note_image(target);
    }
    fn upload_source(b: *Backend, size: ImageStore.Dimensions, pixels: []const u8) ?*c.SDL_Texture {
        const width = std.math.cast(c_int, size.width) orelse return null;
        const height = std.math.cast(c_int, size.height) orelse return null;
        const pitch = std.math.cast(c_int, @as(u64, size.width) * 4) orelse return null;
        const texture = c.SDL_CreateTexture(
            b.renderer,
            c.SDL_PIXELFORMAT_RGBA32,
            c.SDL_TEXTUREACCESS_STATIC,
            width,
            height,
        ) orelse return null;
        if (!c.SDL_SetTextureBlendMode(texture, c.SDL_BLENDMODE_BLEND) or
            !c.SDL_UpdateTexture(texture, null, pixels.ptr, pitch))
        {
            c.SDL_DestroyTexture(texture);
            return null;
        }
        if (b.calls) |calls| {
            calls.upload += 1;
            calls.upload_rgba_bytes += pixels.len;
        }
        return texture;
    }

    fn destroy_source(handle: *anyopaque) void {
        // DestroyTexture flushes queued SDL draws that still use this texture.
        c.SDL_DestroyTexture(@ptrCast(@alignCast(handle)));
    }

    fn atlas_tint(b: *Backend, page: u8, rgba: Rgba) Backend.Error!void {
        if (std.meta.eql(b.tints[page], rgba)) return;
        const texture = b.atlas[page].?;
        if (!c.SDL_SetTextureColorMod(texture, rgba.r, rgba.g, rgba.b))
            return sdl_error("SDL_SetTextureColorMod");
        if (!c.SDL_SetTextureAlphaMod(texture, rgba.a))
            return sdl_error("SDL_SetTextureAlphaMod");
        if (b.calls) |calls| calls.tint += 2;
        b.tints[page] = rgba;
    }

    fn color_atlas_tint(b: *Backend, texture: *c.SDL_Texture, alpha: u8) Backend.Error!void {
        if (b.color_tint_alpha == alpha) return;
        if (!c.SDL_SetTextureColorMod(texture, 255, 255, 255))
            return sdl_error("SDL_SetTextureColorMod");
        if (!c.SDL_SetTextureAlphaMod(texture, alpha))
            return sdl_error("SDL_SetTextureAlphaMod");
        if (b.calls) |calls| calls.tint += 2;
        b.color_tint_alpha = alpha;
    }

    /// The glyphs of a text run as geometry draws from the atlas: a quad per glyph, one
    /// atlas pixel per physical pixel. Monochrome glyphs take the text tint; color emoji
    /// draw from the RGBA32 color atlas with white RGB tint and text alpha.
    pub fn glyphs(b: *Backend, items: []const paint.Glyph, rgba: Rgba) Backend.Error!void {
        assert(items.len <= paint.GLYPH_BATCH_MAX);
        if (items.len == 0) return;
        var start: usize = 0;
        while (start < items.len) {
            const kind = items[start].area.kind;
            const page = items[start].area.page;
            var end = start + 1;
            while (end < items.len and items[end].area.kind == kind and
                items[end].area.page == page) : (end += 1)
            {}
            try b.draw_glyph_run(items[start..end], kind, page, rgba);
            start = end;
        }
    }

    fn draw_glyph_run(
        b: *Backend,
        items: []const paint.Glyph,
        kind: font.AtlasKind,
        page: u8,
        rgba: Rgba,
    ) Backend.Error!void {
        const texture: *c.SDL_Texture = switch (kind) {
            .alpha => b.atlas[page] orelse return,
            .color => b.color_atlas.* orelse return,
        };
        const side: f32 = switch (kind) {
            .alpha => @floatFromInt(font.ATLAS_SIDE),
            .color => @floatFromInt(font.COLOR_ATLAS_SIDE),
        };
        // The software renderer draws each quad as a texture copy and sets the atlas tint to
        // the vertex color (SDL_SW_RenderGeometryRaw in SDL_render.c). Set the same tint first,
        // so that the cached tint stays in sync on every renderer.
        const tint: c.SDL_FColor = switch (kind) {
            .alpha => blk: {
                try b.atlas_tint(page, rgba);
                break :blk .{
                    .r = @as(f32, @floatFromInt(rgba.r)) / 255.0,
                    .g = @as(f32, @floatFromInt(rgba.g)) / 255.0,
                    .b = @as(f32, @floatFromInt(rgba.b)) / 255.0,
                    .a = @as(f32, @floatFromInt(rgba.a)) / 255.0,
                };
            },
            .color => blk: {
                try b.color_atlas_tint(texture, rgba.a);
                break :blk .{
                    .r = 1.0,
                    .g = 1.0,
                    .b = 1.0,
                    .a = @as(f32, @floatFromInt(rgba.a)) / 255.0,
                };
            },
        };
        var vertices: [paint.GLYPH_BATCH_MAX * 4]c.SDL_Vertex = undefined;
        var indices: [paint.GLYPH_BATCH_MAX * 6]c_int = undefined;
        for (items, 0..) |item, index| {
            const left: f32 = @floatFromInt(item.target.x);
            const top: f32 = @floatFromInt(item.target.y);
            const right: f32 = @floatFromInt(item.target.x + item.target.width);
            const bottom: f32 = @floatFromInt(item.target.y + item.target.height);
            const area_left = @as(f32, @floatFromInt(item.area.x)) / side;
            const area_top = @as(f32, @floatFromInt(item.area.y)) / side;
            const area_right = @as(f32, @floatFromInt(item.area.x + item.area.width)) / side;
            const area_bottom = @as(f32, @floatFromInt(item.area.y + item.area.height)) / side;
            vertices[index * 4 ..][0..4].* = .{
                vertex(left, top, area_left, area_top, tint),
                vertex(right, top, area_right, area_top, tint),
                vertex(right, bottom, area_right, area_bottom, tint),
                vertex(left, bottom, area_left, area_bottom, tint),
            };
            const base: c_int = @intCast(index * 4);
            indices[index * 6 ..][0..6].* = .{ base, base + 1, base + 2, base, base + 2, base + 3 };
        }
        const vertex_count: c_int = @intCast(items.len * 4);
        const index_count: c_int = @intCast(items.len * 6);
        if (!c.SDL_RenderGeometry(
            b.renderer,
            texture,
            &vertices,
            vertex_count,
            &indices,
            index_count,
        )) {
            // The caller can discard the failed frame and retry on a valid device.
            log.warn("SDL_RenderGeometry: {s}", .{std.mem.span(c.SDL_GetError())});
            return error.SdlFailed;
        }
        if (b.calls) |calls| calls.geometry += 1;
        if (b.stats != null) {
            for (items) |item| b.note_image(item.target);
        }
    }

    /// One textured quad from the atlas, one atlas pixel per physical pixel, in the color.
    pub fn image(b: *Backend, source: font.Area, target: PixelRect, rgba: Rgba) Backend.Error!void {
        const texture: *c.SDL_Texture = switch (source.kind) {
            .alpha => blk: {
                const tex = b.atlas[source.page] orelse return;
                try b.atlas_tint(source.page, rgba);
                break :blk tex;
            },
            .color => blk: {
                const tex = b.color_atlas.* orelse return;
                try b.color_atlas_tint(tex, rgba.a);
                break :blk tex;
            },
        };
        const from: c.SDL_FRect = .{
            .x = @floatFromInt(source.x),
            .y = @floatFromInt(source.y),
            .w = @floatFromInt(source.width),
            .h = @floatFromInt(source.height),
        };
        if (!c.SDL_RenderTexture(b.renderer, texture, &from, &frect(target))) {
            // The caller can discard the failed frame and retry on a valid device.
            log.warn("SDL_RenderTexture: {s}", .{std.mem.span(c.SDL_GetError())});
            return error.SdlFailed;
        }
        if (b.calls) |calls| calls.texture += 1;
        b.note_image(target);
    }
};
fn vertex(x: f32, y: f32, u: f32, v: f32, tint: c.SDL_FColor) c.SDL_Vertex {
    return .{ .position = .{ .x = x, .y = y }, .color = tint, .tex_coord = .{ .x = u, .y = v } };
}

/// The crop of a ready image in its source pixels; null when the image cannot draw.
fn source_crop(
    images: paint.Images,
    id: ImageStore.ImageId,
    uv: ymui.metrics.Rect,
) ?ymui.metrics.Rect {
    return switch (images.store.info(id) orelse return null) {
        .failed => null,
        .ready => |dimensions| paint.source_rect(dimensions, uv),
    };
}
fn normalized_uv(uv: ymui.metrics.Rect) ?[4]f32 {
    if (!std.math.isFinite(uv.x) or !std.math.isFinite(uv.y)) return null;
    if (!std.math.isFinite(uv.width) or !std.math.isFinite(uv.height)) return null;
    const left = std.math.clamp(uv.x, 0, 1);
    const top = std.math.clamp(uv.y, 0, 1);
    const right = std.math.clamp(uv.x + uv.width, 0, 1);
    const bottom = std.math.clamp(uv.y + uv.height, 0, 1);
    if (right <= left or bottom <= top) return null;
    return .{ left, top, right, bottom };
}

const ScrollMove = struct { hint: scroll_hint.Pixels, slot: u8 };
const Copy = struct { source: PixelRect, scratch_y: i32, slot: u8 };

fn pixel_count(rect: PixelRect) u64 {
    assert(!rect.is_empty());
    return @as(u64, @intCast(rect.width)) * @as(u64, @intCast(rect.height));
}

fn frect(rect: PixelRect) c.SDL_FRect {
    return .{
        .x = @floatFromInt(rect.x),
        .y = @floatFromInt(rect.y),
        .w = @floatFromInt(rect.width),
        .h = @floatFromInt(rect.height),
    };
}

/// Wakes the frame loop when the host link has lines or closed: a thread waits on the link's
/// wake handle (`LinkWake.wait_ready`), and pushes an SDL event
/// (SDL_PushEvent is safe from any thread). The loop arms it before each wait and one wake
/// disarms it, so a link that stays readable does not flood the queue. It lives on the heap:
/// the thread holds its address until `stop` joins it.
const HostWatch = struct {
    /// The link's wake handle as 32 bits (`Client.wait_handle`).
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
            const ready = watch.wait_once() catch |err| {
                log.err("host watch: wait: {t}", .{err});
                return;
            };
            if (!ready) continue;
            if (!watch.armed.swap(false, .acq_rel)) continue;
            var wake: c.SDL_Event = std.mem.zeroes(c.SDL_Event);
            wake.type = watch.wake_type;
            if (!c.SDL_PushEvent(&wake))
                log.warn("host watch: SDL_PushEvent: {s}", .{std.mem.span(c.SDL_GetError())});
        }
    }

    /// One wait of at most WATCH_POLL_MS; true when the link has lines or closed. Not armed:
    /// the loop has not read the last wake yet, so it only sleeps.
    fn wait_once(watch: *HostWatch) error{SystemResources}!bool {
        if (!watch.armed.load(.acquire)) {
            if (builtin.os.tag == .windows) {
                Sleep(WATCH_POLL_MS);
            } else {
                _ = std.posix.poll(&.{}, WATCH_POLL_MS) catch return error.SystemResources;
            }
            return false;
        }
        const bits: u32 = @bitCast(watch.handle.load(.acquire));
        return LinkWake.wait_ready(bits, WATCH_POLL_MS);
    }
};

extern "kernel32" fn Sleep(dwMilliseconds: u32) callconv(.winapi) void;

/// The frame loop of a screen: draw, wait, and draw again only when an event came or a timer
/// is due. It runs until the window closes, or for `frames_max` frames (a smoke run). A
/// `report` gets the time, the draws and the atlas use of each frame (`--metrics`).
/// Live resize: while the user drags a window edge, AppKit runs its own loop inside SDL's event
/// pump, so `Renderer.wait` returns only when the mouse goes up and the window shows the old
/// frame stretched. SDL calls event watches from inside that loop and marks those exposes with
/// data1 = 1 (SDL_events.h, SDL_EVENT_WINDOW_EXPOSED); the watch draws a frame at the new size
/// there (src/gui/app_live_resize.odin:6). It is registered only for the time of one `wait`.
pub fn LiveResize(comptime Screen: type) type {
    return struct {
        const Live = @This();

        renderer: *Renderer,
        ctx: *ymui.Context,
        screen: *Screen,
        err_out: ?*std.Io.Writer = null,
        drawing: bool = false,

        pub fn filter(_: *const Live) c.SDL_EventFilter {
            return &watch;
        }

        /// `Renderer.wait` with the watch registered.
        pub fn wait(live: *Live, timeout_ms: ?u32, handles: []const u32) WaitError!Wake {
            return live.wait_with(timeout_ms, handles, &.{});
        }

        /// `Renderer.wait_with` with the watch registered.
        pub fn wait_with(
            live: *Live,
            timeout_ms: ?u32,
            handles: []const u32,
            others: []const ?*Renderer,
        ) WaitError!Wake {
            const added = c.SDL_AddEventWatch(live.filter(), live);
            if (!added) log.warn("live resize watch: {s}", .{std.mem.span(c.SDL_GetError())});
            defer if (added) c.SDL_RemoveEventWatch(live.filter(), live);
            return live.renderer.wait_with(timeout_ms, handles, others);
        }

        fn watch(userdata: ?*anyopaque, event: [*c]c.SDL_Event) callconv(.c) bool {
            const live: *Live = @ptrCast(@alignCast(userdata orelse return true));
            if (event.*.type != c.SDL_EVENT_WINDOW_EXPOSED) return true;
            if (event.*.window.data1 != 1 or live.drawing) return true;
            const r = live.renderer;
            if (event.*.window.windowID != c.SDL_GetWindowID(r.window)) return true;
            live.drawing = true;
            defer live.drawing = false;
            r.take_scale();
            r.append_size() catch |err| {
                log.warn("live resize: {t}", .{err});
                return true;
            };
            _ = r.draw(live.ctx, live.screen, null, .input) catch |err| switch (err) {
                error.LayoutFailed => {
                    _ = recover_layout(r, live.ctx, live.err_out);
                    r.event_list.clear();
                },
                else => log.warn("live resize frame: {t}", .{err}),
            };
            return true;
        }
    };
}

fn recover_layout(r: *Renderer, ctx: *ymui.Context, err_out: ?*std.Io.Writer) bool {
    if (err_out) |out| return ctx.recover_layout_error(r.gpa, out);
    var stderr_buffer: [1024]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(r.io, &stderr_buffer);
    return ctx.recover_layout_error(r.gpa, &stderr.interface);
}

pub fn run(
    r: *Renderer,
    ctx: *ymui.Context,
    screen: anytype,
    frames_max: ?u32,
    report: ?*frame_stats.Report,
    err_out: ?*std.Io.Writer,
) !exit_report.QuitReason {
    var schedule: ymui.renderer.Schedule = .{ .input = true };
    var frames: u32 = 0;
    // The program's loop: it ends when the window closes, after `frames_max` or on an error.
    while (true) {
        if (r.quit_request) |request| return exit_report.of_request(request);
        const pending: pacing.Pending = if (frames_max != null) .now else .none;
        if (r.frame_delay(schedule, pending) == 0) drew: {
            const reason: frame_stats.Reason = if (frames == 0)
                .initial
            else if (frames_max != null)
                .forced
            else if (schedule.input) .input else .deadline;
            const frame = r.draw(ctx, screen, report, reason) catch |err| switch (err) {
                error.LayoutFailed => {
                    const grew = recover_layout(r, ctx, err_out);
                    r.event_list.clear();
                    schedule = if (grew) .{ .input = true } else .{};
                    frames += 1;
                    if (frames_max) |limit| {
                        if (frames >= limit) return .frames_max;
                    }
                    break :drew;
                },
                else => |other| return other,
            };
            schedule = .after_frame_interval(&frame, r.now_ms(), r.refresh_ms);
            frames += 1;
            if (frames_max) |limit| {
                if (frames >= limit) return .frames_max;
            }
        }
        const timeout_ms = r.frame_delay(schedule, pending);
        if (report) |item| try item.wait(timeout_ms);
        const wake = try r.wait(timeout_ms, &.{});
        if (report) |item| try item.wake(wake, r.wait_events, r.presents);
        if (wake == .input and r.input_due(ctx)) schedule.input = true;
    }
}
