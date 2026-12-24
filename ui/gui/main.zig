//! ymir, the GUI. `ymir [FOLDER]` opens the app screen: the sessions of the folder's project
//! (the working folder by default) in the sidebar and the open session's timeline, from the
//! host of this machine. `ymir --gallery` draws the ymui gallery. `--frames N` draws N frames
//! one after the other and exits 0: a smoke run with no person at the window.
//! `ymir -p PROMPT` runs the one-shot client without a window.
//!
//! Checks with no display and no person at the window:
//! - `--capture FILE` draws the gallery (`--gallery`) or the app screen of a fixture file
//!   (`--fixture FILE`: sessions and a snapshot as wire JSON, no host) offscreen at `--size WxH`
//!   logical pixels (1280x800) and `--scale N` physical pixels per logical pixel (1), until a
//!   frame asks for no refresh or for `--frames N` frames, and writes the last frame as PNG.
//! - `--conformance` runs the gallery script of the ymui conformance check on the real
//!   renderer (offscreen, the real fonts) and compares its trace with the cell trace.
//! - `--diff A B` compares two PNG captures: a pixel changed when a channel differs by more
//!   than `--tolerance N` (0). It writes the diff image to `--out FILE` and exits 1 when more
//!   than `--changed-max N` (0) pixels changed.
//!
//! `--metrics` logs waits, wakes, builds and presents. A bounded window of timing samples
//! gives percentiles. See docs/metrics/gui-render.md for zone and counter boundaries.
//! `--perf-hud` (or `YMIR_PERF_HUD=1`) draws the FPS, frame, pass, CPU and RSS overlay.
//!
//! Display flags for the window and the capture: `--reduce-motion` (every animation ends at
//! once) and `--font-scale PERCENT` (50 to 300).

const std = @import("std");
const builtin = @import("builtin");
const gui = @import("gui");
const ymui = @import("ymui");
const titan = @import("titan");
const ymir_app = @import("ymir_app");
const ymir_client = @import("ymir_client");
const oneshot = @import("oneshot");

const App = ymir_app.App;
const HostConnection = @import("HostConnection.zig");
const StorageJob = @import("StorageJob.zig");
const Renderer = gui.window.Renderer;
const Driver = ymui.testing.Driver(Renderer);
const Image = gui.png.Image;
const discover = ymir_client.discover;
const rich_view = ymir_app.rich_block_view;
const toasts = ymir_app.toasts;
const wire = ymir_client.wire;
const headless_run = @import("headless_run.zig");
const rich_export = @import("rich_export.zig");
const Startup = @import("startup.zig").Session;
const rebuild_job = @import("rebuild_job.zig");
const io_threaded = @import("io_threaded");

/// The debug log of a Debug build (ymui logs each handled key) is noise for a window.
pub const std_options: std.Options = .{
    .log_level = .warn,
    .log_scope_levels = &.{.{ .scope = .ymui_drag, .level = .info }},
};

const USAGE =
    \\usage: ymir [-c] [--frames N] [--metrics] [--perf-hud] [--size WxH] [DISPLAY] [FOLDER]
    \\       ymir -p PROMPT [--output-format text|json|stream-json] [--mode MODE]
    \\            [--model PROVIDER/ID] [--max-cost USD] [DIR]
    \\       ymir (--gallery | --fixture FILE) [--frames N] [--metrics] [--perf-hud] [--size WxH]
    \\            [DISPLAY]
    \\       ymir (--gallery | --fixture FILE) --capture FILE [--size WxH] [--scale N] [--frames N]
    \\            [DISPLAY]
    \\       --gallery takes [--page NAME]: one kit page (forms, values, choices, actions, canvas,
    \\       tables, charts, plots, themes, overlays, chat, content, structure, images,
    \\       data, shell, panels, elements)
    \\       ymir --conformance [--size WxH] [--scale N]
    \\       ymir --diff A B [--out FILE] [--tolerance N] [--changed-max N]
    \\       ymir --headless SCRIPT [-c | --new | --session ID] [--fixture FILE [--backends FILE]]
    \\            [DISPLAY] [FOLDER]
    \\-c, --continue: open the most recent session in FOLDER, if one exists.
    \\DISPLAY: [--reduce-motion] [--hover-fades] [--font-scale PERCENT]
    \\         [--no-rich-blocks]
    \\
;
/// The project folder and the server binary's path.
const PATH_BYTES_MAX = 4096;
/// The largest fixture file.
const FIXTURE_BYTES_MAX = 4 << 20;
/// The smallest capture side in logical pixels; the largest is `gui.png.SIDE_MAX` physical.
const SIDE_MIN = 64;

pub fn main(os_init: std.process.Init) u8 {
    // Windows: std's Threaded with the park fix (shared/io_threaded.zig).
    var threaded: ?io_threaded.Threaded = null;
    defer if (threaded) |*t| t.deinit();
    const init = io_threaded.process_init(os_init, &threaded);
    var stderr_buffer: [1024]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(init.io, &stderr_buffer);
    const err_out = &stderr.interface;
    // An error from the run writes its name and trace: gui.log then says why the GUI ended.
    return gui.exit_report.exit_code(err_out, run_gui(init, err_out), @errorReturnTrace());
}

fn run_gui(init: std.process.Init, err_out: *std.Io.Writer) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (oneshot.wanted(args[1..])) return oneshot.main_run(init, args[1..]);
    var stdout_buffer: [1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &stdout_buffer);
    const out = &stdout.interface;
    defer out.flush() catch {};
    var options = options_of(args[1..]) catch return fail(err_out, USAGE, .{});
    options.display.log_drag = init.environ_map.get("YMIR_LOG_DRAG") != null;
    if (init.environ_map.get("YMIR_TITLEBAR")) |value| {
        if (std.mem.eql(u8, value, "0")) options.display.unified_title = false;
    }
    var large = gui.LargePageAllocator.init(init.gpa);
    var memory = gui.frame_stats.CountingAllocator.init(init.io, large.allocator());
    if (init.environ_map.get("YMIR_PERF_HUD")) |value| {
        if (gui.perf_hud.enabled_by_env(value)) options.perf_hud = true;
    }
    const counted = options.metrics or options.perf_hud;
    const gpa = if (counted) memory.allocator() else large.allocator();
    switch (options.mode) {
        .app => return app_screen(init, gpa, err_out, out, options, &memory),
        .gallery => {
            const screen = try gpa.create(titan.gallery.Gallery);
            defer gpa.destroy(screen);
            screen.* = .{
                .inspection_clock = init.io,
                .kit = .{ .page = options.page },
            };
            return show(gpa, init.io, err_out, out, screen, options, &memory);
        },
        .fixture => {
            var arena_state: std.heap.ArenaAllocator = .init(gpa);
            defer arena_state.deinit();
            const app = try App.create(gpa);
            defer app.destroy();
            configure_window_app(app);
            load_fixture(app, init.io, arena_state.allocator(), options.fixture) catch |err|
                return fail(err_out, "ymir: {s}: {t}\n", .{ options.fixture, err });
            return show(gpa, init.io, err_out, out, app, options, &memory);
        },
        .conformance => return conformance(init.gpa, init.io, out, options),
        .diff => return diff_files(init.gpa, init.io, err_out, out, options),
        .headless => return headless_run.run(init.gpa, init.io, out, err_out, .{
            .script = options.script,
            .folder = options.folder,
            .startup = options.startup,
            .fixture = if (options.fixture.len > 0) options.fixture else null,
            .backends = if (options.backends.len > 0) options.backends else null,
            .display = options.display,
            .paint_mode = options.paint_mode,
            .real = real_of(init.environ_map),
            .environ_map = init.environ_map,
        }),
    }
}

/// `YMIR_HEADLESS_REAL=1`: a headless run talks to the real host.
fn real_of(environ_map: *const std.process.Environ.Map) bool {
    const value = environ_map.get("YMIR_HEADLESS_REAL") orelse return false;
    return std.mem.eql(u8, value, "1");
}

const Mode = enum { app, gallery, fixture, conformance, diff, headless };

const Arguments = struct {
    mode: Mode = .app,
    /// The kit page of `--gallery --page NAME`.
    page: titan.GalleryKit.Page = .none,
    frames_max: ?u32 = null,
    folder: []const u8 = ".",
    fixture: []const u8 = "",
    /// The headless run's `--backends FILE`: the launch session's agent backends.
    backends: []const u8 = "",
    /// The PNG file of a capture: the frames go offscreen.
    capture: ?[]const u8 = null,
    /// The offscreen size in logical pixels and the physical pixels per logical pixel.
    width: u16 = 1280,
    size_given: bool = false,
    paint_mode: gui.window.PaintMode = .cached,
    height: u16 = 800,
    scale: u8 = 1,
    /// The two captures of `--diff`.
    first: []const u8 = "",
    second: []const u8 = "",
    out: ?[]const u8 = null,
    tolerance: u8 = 0,
    changed_max: u64 = 0,
    /// Write the frame stats of a window (`gui.frame_stats`) on the standard error.
    metrics: bool = false,
    /// Draw the perf HUD overlay (`gui.perf_hud`); also `YMIR_PERF_HUD=1`.
    perf_hud: bool = false,
    display: gui.settings.Display = .{},
    /// The script of `--headless`, and the session it starts in.
    script: []const u8 = "",
    startup: Startup = .normal,
    /// Use direct local SQLite WAL observation and ephemeral `ymir-server --run` over stdio.
    ephemeral: bool = false,
    /// Optional explicit host topology override (`--shared-host` or `--ephemeral-host`).
    host_mode: ?discover.HostMode = null,
    fn set_startup(options: *Arguments, startup: Startup) error{Usage}!void {
        if (options.startup != .normal) {
            if (std.meta.activeTag(options.startup) != std.meta.activeTag(startup)) {
                return error.Usage;
            }
        }
        options.startup = startup;
    }
};

/// The flags that take a value, and which mode or flag they need.
const Flag = enum {
    frames,
    capture,
    size,
    scale,
    out,
    tolerance,
    changed_max,
    font_scale,
    headless,
    session,
    page,
};

const flag_names = std.StaticStringMap(Flag).initComptime(.{
    .{ "--frames", .frames },
    .{ "--capture", .capture },
    .{ "--size", .size },
    .{ "--scale", .scale },
    .{ "--out", .out },
    .{ "--tolerance", .tolerance },
    .{ "--changed-max", .changed_max },
    .{ "--font-scale", .font_scale },
    .{ "--headless", .headless },
    .{ "--session", .session },
    .{ "--page", .page },
});

const SessionFlag = enum { @"-c", @"--continue", @"--new" };

/// The arguments after the program name.
fn options_of(args: []const []const u8) error{Usage}!Arguments {
    var options: Arguments = .{};
    var folder_given = false;
    var mode_given = false;
    var offscreen_given = false;
    var diff_given = false;
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (flag_names.get(arg)) |flag| {
            index += 1;
            if (index == args.len) return error.Usage;
            const value = args[index];
            switch (flag) {
                .frames => {
                    const frames = std.fmt.parseInt(u32, value, 10) catch return error.Usage;
                    if (frames == 0) return error.Usage;
                    options.frames_max = frames;
                },
                .capture => options.capture = value,
                .size => {
                    const width, const height = std.mem.cutScalar(u8, value, 'x') orelse
                        return error.Usage;
                    options.width = std.fmt.parseInt(u16, width, 10) catch return error.Usage;
                    options.height = std.fmt.parseInt(u16, height, 10) catch return error.Usage;
                    options.size_given = true;
                },
                .scale => {
                    options.scale = std.fmt.parseInt(u8, value, 10) catch return error.Usage;
                    offscreen_given = true;
                },
                .out => options.out = value,
                .tolerance => options.tolerance = std.fmt.parseInt(u8, value, 10) catch
                    return error.Usage,
                .changed_max => options.changed_max = std.fmt.parseInt(u64, value, 10) catch
                    return error.Usage,
                .font_scale => {
                    options.display.font_scale_percent = try gui.settings.font_scale_of(value);
                },
                .headless => {
                    // A `--fixture` before it is the headless run's fixture.
                    if (mode_given and options.mode != .fixture) return error.Usage;
                    mode_given = true;
                    options.mode = .headless;
                    options.script = value;
                },
                .session => try options.set_startup(.{ .named = value }),
                .page => {
                    const page = std.meta.stringToEnum(titan.GalleryKit.Page, value) orelse
                        return error.Usage;
                    if (page == .none) return error.Usage;
                    options.page = page;
                },
            }
            if (flag == .out or flag == .tolerance or flag == .changed_max) diff_given = true;
        } else if (std.mem.eql(u8, arg, "--gallery") or std.mem.eql(u8, arg, "--conformance")) {
            if (mode_given) return error.Usage;
            mode_given = true;
            options.mode = if (arg[2] == 'g') .gallery else .conformance;
        } else if (std.mem.eql(u8, arg, "--fixture") and options.mode == .headless) {
            // The headless run's fixture: the host's sessions the script starts with.
            if (options.fixture.len > 0 or index + 1 == args.len) return error.Usage;
            index += 1;
            options.fixture = args[index];
        } else if (std.mem.eql(u8, arg, "--backends") and options.mode == .headless) {
            if (options.backends.len > 0 or index + 1 == args.len) return error.Usage;
            index += 1;
            options.backends = args[index];
        } else if (std.mem.eql(u8, arg, "--fixture") or std.mem.eql(u8, arg, "--diff")) {
            if (mode_given) return error.Usage;
            mode_given = true;
            const values: usize = if (arg[2] == 'f') 1 else 2;
            if (args.len - index - 1 < values) return error.Usage;
            if (values == 1) {
                options.mode = .fixture;
                options.fixture = args[index + 1];
            } else {
                options.mode = .diff;
                options.first = args[index + 1];
                options.second = args[index + 2];
            }
            index += values;
        } else if (std.meta.stringToEnum(SessionFlag, arg)) |session_flag| {
            try options.set_startup(switch (session_flag) {
                .@"-c", .@"--continue" => .continue_last,
                .@"--new" => .fresh,
            });
        } else if (std.mem.eql(u8, arg, "--metrics")) {
            options.metrics = true;
        } else if (std.mem.eql(u8, arg, "--perf-hud")) {
            options.perf_hud = true;
        } else if (std.mem.eql(u8, arg, "--full-paint")) {
            options.paint_mode = .full;
        } else if (std.mem.eql(u8, arg, "--ephemeral")) {
            options.ephemeral = true;
        } else if (std.meta.stringToEnum(
            enum { @"--shared-host", @"--ephemeral-host" },
            arg,
        )) |hm| {
            options.host_mode = switch (hm) {
                .@"--shared-host" => .shared,
                .@"--ephemeral-host" => .ephemeral,
            };
        } else if (std.mem.eql(u8, arg, "--hover-fades")) {
            options.display.hover_fades = true;
        } else if (std.mem.eql(u8, arg, "--no-rich-blocks")) {
            options.display.chat_rich_blocks = false;
        } else if (std.mem.eql(u8, arg, "--reduce-motion")) {
            options.display.reduce_motion = true;
        } else if (!folder_given and !std.mem.startsWith(u8, arg, "-")) {
            options.folder = arg;
            folder_given = true;
        } else return error.Usage;
    }
    try check_options(options, folder_given, offscreen_given, diff_given);
    return options;
}

/// The rules between the flags: each flag goes with its mode only.
fn check_options(
    options: Arguments,
    folder_given: bool,
    offscreen_given: bool,
    diff_given: bool,
) error{Usage}!void {
    const folder_mode = options.mode == .app or options.mode == .headless;
    if (folder_given and !folder_mode) return error.Usage;
    switch (options.startup) {
        .normal => {},
        .continue_last => if (!folder_mode) return error.Usage,
        .fresh, .named => if (options.mode != .headless) return error.Usage,
    }
    if (diff_given and options.mode != .diff) return error.Usage;
    if (options.page != .none and options.mode != .gallery) return error.Usage;
    // The backends come with the host's state of a fixture.
    if (options.backends.len > 0 and options.fixture.len == 0) return error.Usage;
    const screen = options.mode == .gallery or options.mode == .fixture;
    if (options.capture != null and !screen) return error.Usage;
    const drawn_offscreen = options.capture != null or options.mode == .conformance;
    if (offscreen_given and !drawn_offscreen) return error.Usage;
    if (options.size_given and !drawn_offscreen and options.mode != .app and !screen)
        return error.Usage;
    // The stats are of the frames in a window.
    if (options.metrics and (drawn_offscreen or options.mode == .diff)) return error.Usage;
    // The conformance trace is of the default display.
    const display_given = !std.meta.eql(options.display, gui.settings.Display{});
    const display_mode = options.mode != .conformance and options.mode != .diff;
    if (display_given and !display_mode) return error.Usage;
    const frames = options.mode != .conformance and options.mode != .diff;
    if (options.frames_max != null and !frames) return error.Usage;
    if (options.scale < 1 or options.scale > gui.window.DENSITY_MAX) return error.Usage;
    if (options.width < SIDE_MIN or options.height < SIDE_MIN) return error.Usage;
    if (@as(u32, options.width) * options.scale > gui.png.SIDE_MAX) return error.Usage;
    if (@as(u32, options.height) * options.scale > gui.png.SIDE_MAX) return error.Usage;
}

/// A screen in a window, or offscreen into a PNG file with `--capture`.
fn show(
    gpa: std.mem.Allocator,
    io: std.Io,
    err_out: *std.Io.Writer,
    out: *std.Io.Writer,
    screen: anytype,
    options: Arguments,
    memory: *gui.frame_stats.CountingAllocator,
) !u8 {
    const title = if (options.mode == .gallery) "ymir gallery" else "ymir";
    const path = options.capture orelse {
        const renderer = try gpa.create(Renderer);
        defer gpa.destroy(renderer);
        try renderer.init(gpa, io, window_options(title, options));
        renderer.hud.enabled = options.perf_hud;
        defer renderer.deinit();
        if (@TypeOf(screen) == *titan.gallery.Gallery) {
            try prepare_gallery_image(renderer, &screen.kit);
        }
        const ctx = try ymui.Context.create(gpa, options.display.context_options());
        defer ctx.destroy(gpa);
        var report: gui.frame_stats.Report = .{ .out = err_out, .memory = memory };
        const report_or_null: ?*gui.frame_stats.Report = if (options.metrics) &report else null;
        const frames_max = options.frames_max;
        const reason = try gui.window.run(
            renderer,
            ctx,
            screen,
            frames_max,
            report_or_null,
            err_out,
        );
        // The app with no state folder is an app path: its quit goes to gui.log too.
        if (options.mode == .app) try gui.exit_report.write_quit(err_out, reason);
        try report.finish();
        return 0;
    };
    const driver = try offscreen(gpa, io, title, options);
    defer close_offscreen(gpa, driver);
    if (@TypeOf(screen) == *titan.gallery.Gallery) {
        try prepare_gallery_image(&driver.inner, &screen.kit);
    }
    const ctx = try ymui.Context.create(gpa, options.display.context_options());
    defer ctx.destroy(gpa);
    var frames: u32 = 0;
    if (options.frames_max) |limit| {
        for (0..limit) |_| _ = try ymui.renderer.run_frame(ctx, driver, screen);
        frames = limit;
    } else {
        frames = driver.settle(ctx, screen) catch |err| switch (err) {
            error.NotSettled => return fail(
                err_out,
                "ymir: the screen did not settle in {d} frames\n",
                .{ymui.testing.settle_frames_max},
            ),
            else => |other| return other,
        };
    }
    var image = try driver.inner.capture(gpa);
    defer image.deinit(gpa);
    write_png(gpa, io, path, image) catch |err|
        return fail(err_out, "ymir: {s}: {t}\n", .{ path, err });
    const size = .{ image.width, image.height };
    try out.print("{s}: {d}x{d} pixels after {d} frames\n", .{path} ++ size ++ .{frames});
    return 0;
}

fn prepare_gallery_image(renderer: *Renderer, kit: *titan.GalleryKit) !void {
    if (kit.page != .images) return;
    const gpa = renderer.gpa;
    const colors = [3][4]u8{
        .{ 36, 114, 174, 255 }, .{ 255, 177, 78, 255 }, .{ 67, 178, 143, 255 },
    };
    var sample: Image = try .init(gpa, 120, 60);
    defer sample.deinit(gpa);
    for (0..60) |y| {
        for (0..120) |x| {
            const band = @mod(@divFloor(x + 2 * y, 40), colors.len);
            sample.pixel(@intCast(x), @intCast(y)).* = colors[band];
        }
    }
    var encoded: std.Io.Writer.Allocating = .init(gpa);
    defer encoded.deinit();
    try gui.png.encode(gpa, sample, &encoded.writer);
    const id = try renderer.register_image(encoded.written());
    kit.image_source = id;
    const info = renderer.images.info(id).?;
    if (info == .ready) kit.image_size = info.ready.size();
}

/// The real renderer offscreen, with scripted events and the frame clock.
fn offscreen(gpa: std.mem.Allocator, io: std.Io, title: [:0]const u8, options: Arguments) !*Driver {
    const driver = try gpa.create(Driver);
    errdefer gpa.destroy(driver);
    driver.* = .{ .inner = undefined, .script = .{ .gpa = gpa } };
    try driver.inner.init(gpa, io, .{
        .title = title,
        .width = options.width,
        .height = options.height,
        .target = .offscreen,
        .density = options.scale,
        .paint_mode = options.paint_mode,
        .display = options.display,
    });
    return driver;
}

fn close_offscreen(gpa: std.mem.Allocator, driver: *Driver) void {
    driver.script.deinit();
    driver.inner.deinit();
    gpa.destroy(driver);
}

fn write_png(gpa: std.mem.Allocator, io: std.Io, path: []const u8, image: Image) !void {
    const file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    try rich_export.write_png_file(gpa, io, file, image);
}

fn read_png(gpa: std.mem.Allocator, io: std.Io, path: []const u8) !Image {
    const limit: std.Io.Limit = .limited(gui.png.FILE_BYTES_MAX);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, limit);
    defer gpa.free(bytes);
    return gui.png.decode(gpa, bytes);
}

/// A fixture file: what a host would send, for a capture with no host.
const Fixture = struct {
    draft: []const u8 = "",
    /// The saved drafts of other sessions, oldest first; `at` is in ms since the epoch.
    drafts: []const struct { key: []const u8, text: []const u8, at: i64 } = &.{},
    /// One clipboard image, encoded as base64, at the end of the draft.
    draft_image: ?[]const u8 = null,
    settings: []const wire.SettingValue = &.{},
    stats: ?wire.SessionStats = null,
    commands: wire.CommandsListResult = .{},
    models: wire.ModelListResult = .{},
    sessions: []const wire.SessionSummary = &.{},
    current: ?[]const u8 = null,
    snapshot: ?wire.Snapshot = null,
    focus: ?ymir_app.app.Pane = null,
    /// The project folder's name in the breadcrumb.
    project: []const u8 = "",
    /// What the sidebar shows that the host does not serve yet.
    sidebar: ymir_app.sidebar.Fixture = .{},
    /// The right pane's changed files and branches.
    diff: ?struct {
        files: []const ymir_app.diff_view.FileInput = &.{},
        head: []const u8 = "",
        base: []const u8 = "",
    } = null,
    /// The error toasts, oldest first, and the disk's free bytes.
    errors: []const []const u8 = &.{},
    disk_free: ?u64 = null,
    /// A subagent of the snapshot's roster whose tab is on screen, and its own snapshot.
    subagent_open: ?[]const u8 = null,
    subagent_snapshot: ?wire.Snapshot = null,
};

fn load_fixture(app: *App, io: std.Io, arena: std.mem.Allocator, path: []const u8) !void {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(FIXTURE_BYTES_MAX));
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const fixture = try std.json.parseFromSliceLeaky(Fixture, arena, bytes, options);
    app.set_project(fixture.project);
    try app.set_sessions(fixture.sessions);
    if (fixture.current) |id| try app.set_current(id);
    try ymir_app.sidebar.load_fixture(app, fixture.sidebar);
    if (fixture.snapshot) |snapshot| {
        try app.timeline.load(arena, snapshot);
        // The snapshot's roster, as `session/subscribe` gives it: the sidebar's subagent rows.
        _ = app.load_subagents(snapshot.subagents);
    }
    for (fixture.drafts) |draft| {
        app.composer.wall_ms = draft.at;
        try app.composer.put_draft(app.gpa, draft.key, draft.text, 0);
    }
    app.composer.set_text(fixture.draft);
    if (fixture.draft_image) |encoded| try load_draft_image(app, arena, encoded);
    if (fixture.settings.len > app.palette.schema.entries.len) return error.TooManySettings;
    for (fixture.settings) |setting| app.take_setting(setting);
    if (fixture.stats) |stats| app.status.set_stats(stats);
    try app.palette.fill(app.gpa, fixture.commands, fixture.models, &.{});
    if (fixture.focus) |pane| app.focus = pane;
    if (fixture.diff) |diff| try app.diff.load(diff.files, diff.head, diff.base);
    for (fixture.errors) |text| app.toasts.push_error(text, 0);
    if (fixture.disk_free) |free| app.toasts.observe_disk(free);
    const subagent = fixture.subagent_open orelse return;
    const index = app.subagents.find(subagent) orelse return error.UnknownSubagent;
    app.open_subagent(@backingInt(index));
    if (fixture.subagent_snapshot) |snapshot| {
        try app.subagent_timeline.load(arena, snapshot);
        app.set_subagent_load(subagent, .ready);
    }
}

fn load_draft_image(app: *App, arena: std.mem.Allocator, encoded: []const u8) !void {
    const decoder = std.base64.standard.Decoder;
    const image = try arena.alloc(u8, try decoder.calcSizeForSlice(encoded));
    try decoder.decode(image, encoded);
    const text = app.composer.text();
    const remaining = ymir_app.composer.TEXT_BYTES_MAX - text.len;
    const draft = try arena.alloc(u8, ymir_app.composer.TEXT_BYTES_MAX);
    const chip = try app.composer.images.insert(app.gpa, draft[text.len..][0..remaining], .{
        .source = null,
        .data = image,
        .text = text,
        .caret = @intCast(text.len),
    });
    @memcpy(draft[0..text.len], text);
    const end = text.len + chip.len;
    draft[end - 1] = '\n';
    app.composer.set_text(draft[0..end]);
}

/// The gallery script on the real renderer: its trace must equal the cell trace.
fn conformance(gpa: std.mem.Allocator, io: std.Io, out: *std.Io.Writer, options: Arguments) !u8 {
    const driver = try offscreen(gpa, io, "ymir conformance", options);
    defer close_offscreen(gpa, driver);
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var trace: std.Io.Writer.Allocating = .init(gpa);
    defer trace.deinit();
    try titan.conformance.run_gallery(ctx, driver, &driver.script, &trace.writer);
    const expected = titan.conformance.gallery_trace;
    const size = .{ options.width, options.height, options.scale };
    if (titan.conformance.first_difference(expected, trace.written())) |line| {
        try out.print("conformance at {d}x{d} scale {d}: line {d} differs\n", size ++ .{line});
        try out.print("  expected: {s}\n  actual:   {s}\n", .{
            line_of(expected, line),
            line_of(trace.written(), line),
        });
        return 1;
    }
    if (!std.mem.eql(u8, titan.conformance.gallery_clipboard, driver.clipboard_text())) {
        try out.print("conformance at {d}x{d} scale {d}: the clipboard differs: {f}\n", size ++ .{
            std.json.fmt(driver.clipboard_text(), .{}),
        });
        return 1;
    }
    const steps = titan.conformance.gallery_script.len;
    const message = "conformance at {d}x{d} scale {d}: {d} steps, " ++
        "the trace equals the cell trace\n";
    try out.print(message, size ++ .{steps});
    return 0;
}

/// Line `number` (from 1) of `text`, or "" past its end.
fn line_of(text: []const u8, number: u32) []const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    var index: u32 = 1;
    while (lines.next()) |line| : (index += 1) {
        if (index == number) return line;
    }
    return "";
}

fn diff_files(
    gpa: std.mem.Allocator,
    io: std.Io,
    err_out: *std.Io.Writer,
    out: *std.Io.Writer,
    options: Arguments,
) !u8 {
    var first = read_png(gpa, io, options.first) catch |err|
        return fail(err_out, "ymir: {s}: {t}\n", .{ options.first, err });
    defer first.deinit(gpa);
    var second = read_png(gpa, io, options.second) catch |err|
        return fail(err_out, "ymir: {s}: {t}\n", .{ options.second, err });
    defer second.deinit(gpa);
    if (first.width != second.width or first.height != second.height) {
        try out.print("the sizes differ: {d}x{d} and {d}x{d}\n", .{
            first.width,
            first.height,
            second.width,
            second.height,
        });
        return 1;
    }
    var image: ?Image = null;
    if (options.out != null) image = try .init(gpa, first.width, first.height);
    defer if (image) |*item| item.deinit(gpa);
    const result = try gui.frame_diff.diff(first, second, options.tolerance, image);
    if (options.out) |path| {
        write_png(gpa, io, path, image.?) catch |err|
            return fail(err_out, "ymir: {s}: {t}\n", .{ path, err });
    }
    try out.print("{d} of {d} pixels changed (tolerance {d}, largest channel difference {d})\n", .{
        result.changed, result.total, options.tolerance, result.channel_max,
    });
    return if (result.changed > options.changed_max) 1 else 0;
}

fn fail(
    err_out: *std.Io.Writer,
    comptime format: []const u8,
    args: anytype,
) std.Io.Writer.Error!u8 {
    try err_out.print(format, args);
    try err_out.flush();
    return 2;
}

fn window_options(title: [:0]const u8, options: Arguments) gui.window.Options {
    var window: gui.window.Options = .{
        .title = title,
        .display = options.display,
        .paint_mode = options.paint_mode,
    };
    if (options.size_given) {
        window.width = options.width;
        window.height = options.height;
    } else if (options.mode == .app) {
        window.width = 1400;
        window.height = 900;
    }
    return window;
}

/// Runs the app until the window closes. Connects to the private or default host.
fn app_screen(
    init: std.process.Init,
    gpa: std.mem.Allocator,
    err_out: *std.Io.Writer,
    out: *std.Io.Writer,
    options: Arguments,
    memory: *gui.frame_stats.CountingAllocator,
) !u8 {
    const folder = options.folder;
    const io = init.io;
    var persistence = try @import("state_store").Persistence.open(
        gpa,
        io,
        init.environ_map,
        false,
    );
    defer persistence.close(io);
    const root = persistence.root orelse {
        // No state root means there is no default host socket either. Keep the window usable.
        const offline = try App.create(gpa);
        defer offline.destroy();
        try offline.window_themes.start(gpa, io, init.environ_map.get("HOME"));
        configure_window_app(offline);
        offline.composer.set_notice(.failure, "No state folder. Offline; state not saved.", .{});
        return show(gpa, io, err_out, out, offline, options, memory);
    };
    var folder_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const project_folder = discover.real_folder(io, folder, &folder_buffer) catch |err| {
        var text_buffer: [PATH_BYTES_MAX + 64]u8 = undefined;
        const text = discover.folder_error_text(&text_buffer, folder, err);
        return fail(err_out, "ymir: {s}\n", .{text});
    };
    const connection = try gpa.create(HostConnection);
    defer gpa.destroy(connection);
    const host_mode = options.host_mode orelse discover.host_mode_from_env(init.environ_map);
    connection.* = if (options.ephemeral)
        try HostConnection.init_ephemeral(gpa, io, root, project_folder, options.startup, null)
    else
        try HostConnection.init_with_mode(
            gpa,
            io,
            if (host_mode == .shared) .shared_host else .ephemeral_host,
            root,
            project_folder,
            options.startup,
        );
    defer connection.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const app = try App.create(gpa);
    defer app.destroy();
    app.composer.image_io = io;
    app.pulls.project = true;
    app.view.chat_rich_blocks = options.display.chat_rich_blocks and
        persistence.state.settings.chat_rich_blocks;
    app.view.rich_export_enabled = true;
    app.set_project(std.fs.path.basename(project_folder));
    app.set_project_root(project_folder);
    var scratch_buf: [PATH_BYTES_MAX]u8 = undefined;
    if (HostConnection.scratch_folder_path(
        root,
        init.environ_map.get("HOME"),
        &scratch_buf,
    )) |scratch| {
        app.set_no_project_root(scratch);
    } else |err| std.log.debug("Scratch folder path skipped: {t}", .{err});
    configure_window_app(app);
    app.system_reduce_motion = gui.settings.system_reduce_motion();
    try app.window_themes.start(gpa, io, init.environ_map.get("HOME"));
    // The About page shows this path; with no path it shows "ymir".
    var exe_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const exe_len = std.process.executablePath(io, &exe_buffer) catch 0;
    app.settings_window.set_executable(exe_buffer[0..exe_len], init.environ_map.get("HOME") orelse "");
    try persistence.restore(app, project_folder);
    try persistence.restore_queues(io, app);
    try persistence.restore_subagents(io, app);
    set_rebuild_source(app, io, init.environ_map);
    app.alert_state.env_override = ymir_app.dialogs.AlertState.parse_env(
        init.environ_map.get("YMIR_NOTIFY"),
    );
    scan_startup_crashes(gpa, io, persistence.directory(), persistence.root, &app.toasts);
    // Settings → About (src/gui/app_settings_nav.odin:508-509): this program and the state
    // folder. The arguments, the environment and the state root live until the process ends.
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    app.settings_window.about = .{
        .exe_path = if (args.len > 0) args[0] else "",
        .state_dir = persistence.root orelse "",
        .home_dir = init.environ_map.get("HOME") orelse "",
    };
    const renderer = try gpa.create(Renderer);
    defer gpa.destroy(renderer);
    try renderer.init(gpa, io, window_options("ymir", options));
    renderer.hud.enabled = options.perf_hud;
    defer renderer.deinit();
    const ctx = try ymui.Context.create(gpa, options.display.context_options());
    defer ctx.destroy(gpa);
    ctx.clipboard = gui.input.clipboard;
    const is_headless = options.mode == .headless or
        options.capture != null or
        options.frames_max != null;
    const window_handle = renderer.native_window_handle();
    var notify_bridge = gui.native_notify.Bridge.init(
        gui.native_notify.Backend.native(),
        is_headless,
    );
    notify_bridge.window_handle = window_handle;
    defer notify_bridge.deinit();
    const native_menu = gui.native_menu;
    var menu_bridge = native_menu.Bridge.init(
        native_menu.Backend.native(),
        is_headless,
    );
    defer menu_bridge.deinit(gpa);
    var menu_desc_buf: [native_menu.DEFAULT_YMIR_DESCRIPTORS_MAX]native_menu.MenuDescriptor =
        undefined;
    if (native_menu.describe_default_menus(&menu_desc_buf)) |menu_descs| {
        _ = menu_bridge.sync_descriptors(gpa, menu_descs, window_handle) catch |err| {
            std.log.warn("Native menu sync failed: {t}", .{err});
        };
    } else |err| {
        std.log.warn("Default menu description failed: {t}", .{err});
    }
    var report: gui.frame_stats.Report = .{ .out = err_out, .memory = memory };
    const report_or_null: ?*gui.frame_stats.Report = if (options.metrics) &report else null;
    const reason = while (true) {
        switch (try app_loop(renderer, ctx, app, connection, &arena_state, .{
            .frames_max = options.frames_max,
            .persistence = &persistence,
            .report = report_or_null,
            .memory = if (options.perf_hud) memory else null,
            .err_out = err_out,
            .project_folder = project_folder,
            .state_dir = persistence.directory(),
            .state_root = persistence.root,
            .environ = init.environ_map,
            .notify_bridge = &notify_bridge,
        })) {
            .quit => |reason| break reason,
            .reload => {
                // Rebuild & reload: the state is saved, then the new binary takes this process
                // (src/gui/app_rebuild.odin:151, dev_exec). It returns only when that failed.
                persistence.save_on_exit(io, gpa, app, app.project_root());
                const why = reload_in_place(io, app, project_folder);
                app.rebuild.reload_failed(&app.composer, why, renderer.now_ms());
            },
        }
    };
    try gui.exit_report.write_quit(err_out, reason);
    persistence.save_on_exit(io, gpa, app, app.project_root());
    try report.finish();
    return 0;
}
/// Shared window defaults: keys start in the prompt, and skills live in their own menu instead of
/// the `/` command list.
pub fn configure_window_app(app: *App) void {
    app.focus = .composer;
    app.palette.skill_rows = false;
}

/// Rebuild & reload's folder: YMIR_SRC, else the checkout this binary was built from
/// (src/gui/app_rebuild.odin:42, dev_init). The command works when it holds build.zig.
fn set_rebuild_source(app: *App, io: std.Io, environ: *const std.process.Environ.Map) void {
    const from_environ = environ.get("YMIR_GUI_SRC") orelse environ.get("YMIR_SRC") orelse "";
    const folder = if (from_environ.len > 0)
        from_environ
    else
        @import("gui_build_options").source_root;
    const Rebuild = ymir_app.Rebuild;
    var buffer: [PATH_BYTES_MAX]u8 = undefined;
    const build_file = std.mem.print(&buffer, "{s}/" ++ Rebuild.BUILD_FILE, .{folder}) catch {
        app.rebuild.set_source(folder, false);
        return;
    };
    const found = if (std.Io.Dir.cwd().access(io, build_file, .{})) true else |_| false;
    app.rebuild.set_source(folder, found);
}

/// Runs this program's binary again in this process, on the open session and the project
/// folder (src/gui/app_rebuild.odin:162). Returns why it did not.
fn reload_in_place(io: std.Io, app: *const App, project_folder: []const u8) []const u8 {
    var exe_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const exe_len = std.process.executablePath(io, &exe_buffer) catch |err| return @errorName(err);
    var argv_buffer: [4][]const u8 = undefined;
    var argv: std.ArrayList([]const u8) = .initBuffer(&argv_buffer);
    argv.appendAssumeCapacity(exe_buffer[0..exe_len]);
    if (app.current()) |session| argv.appendSliceAssumeCapacity(&.{ "--session", session });
    argv.appendAssumeCapacity(project_folder);
    const err = std.process.replace(io, .{ .argv = argv.items });
    return @errorName(err);
}

/// How the frame loop ended: a quit with its reason, or Rebuild & reload asks a restart.
const LoopEnd = union(enum) {
    quit: gui.exit_report.QuitReason,
    reload,
};

/// The reason of a quit that the quit dialog's state allows.
fn quit_of(go: ymir_app.QuitDialog.Go) gui.exit_report.QuitReason {
    return switch (go) {
        .guard => .quit_dialog,
        .host_closing => .host_closing,
    };
}

const Loop = struct {
    frames_max: ?u32,
    persistence: *@import("state_store").Persistence,
    report: ?*gui.frame_stats.Report,
    /// The allocator boundary that counts the perf HUD's allocations per frame; null when off.
    memory: ?*gui.frame_stats.CountingAllocator = null,
    err_out: *std.Io.Writer,
    project_folder: []const u8,
    state_dir: ?std.Io.Dir,
    state_root: ?[]const u8,
    environ: *const std.process.Environ.Map,
    notify_bridge: *gui.native_notify.Bridge,
};

fn reveal_file(io: std.Io, arena: std.mem.Allocator, root: []const u8, relative: []const u8) void {
    if (builtin.os.tag != .macos) return;
    const path = @import("file_reveal.zig").reveal_path(io, arena, root, relative) catch |err| {
        std.log.warn("Cannot reveal project file: {t}", .{err});
        return;
    };
    finder_reveal(io, arena, path);
}

/// Settings → Storage's Show: the state root, or its pasted texts.
fn reveal_storage(
    io: std.Io,
    arena: std.mem.Allocator,
    root: []const u8,
    item: @FieldType(App, "storage_page").Item,
) void {
    if (builtin.os.tag != .macos) return;
    const path = switch (item) {
        .sessions => root,
        .pastes => std.fs.path.join(arena, &.{ root, "pastes" }) catch |err| {
            std.log.warn("Cannot reveal the pasted texts: {t}", .{err});
            return;
        },
    };
    finder_reveal(io, arena, path);
}

fn finder_reveal(io: std.Io, arena: std.mem.Allocator, path: []const u8) void {
    const result = std.process.run(arena, io, .{
        .argv = &.{ "/usr/bin/open", "-R", "--", path },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
        .timeout = @import("ymir_client").discover.timeout_of(io, 1000),
    }) catch |err| {
        std.log.warn("Cannot start Finder: {t}", .{err});
        return;
    };
    if (result.term != .exited or result.term.exited != 0) {
        std.log.warn("Finder did not reveal {s}", .{path});
    }
}

/// Scans `<state_dir>/crashes` for unseen `.txt` crash files on startup and posts a toast
/// (src/gui/app_toasts.odin:108, 210).
fn scan_startup_crashes(
    gpa: std.mem.Allocator,
    io: std.Io,
    state_dir: ?std.Io.Dir,
    state_root: ?[]const u8,
    toast_list: *toasts.Toasts,
) void {
    const dir = state_dir orelse return;
    const root = state_root orelse return;
    var crash_dir = dir.openDir(io, "crashes", .{ .iterate = true }) catch return;
    defer crash_dir.close(io);
    var dir_path_buf: [PATH_BYTES_MAX]u8 = undefined;
    const crash_path = std.mem.print(&dir_path_buf, "{s}/crashes", .{root}) catch return;
    var newest_buf: [toasts.PATH_BYTES_MAX]u8 = undefined;
    const found = toasts.scan_unseen_crashes(gpa, io, crash_dir, crash_path, &newest_buf);
    if (found.count > 0) toast_list.push_crash_notice(found.count, found.path, 0);
}
/// The frame loop of the app screen. It draws when an event came, a timer is due or the host
/// changed the app; after each frame it does what the frame asked (`link.perform`); before each
/// wait it reads what the host sent, with no wait. The host watch wakes the wait when the host
/// socket has bytes. It ends when the window closes, or after `frames_max` frames.
fn app_loop(
    renderer: *Renderer,
    ctx: *ymui.Context,
    app: *App,
    connection: *HostConnection,
    arena_state: *std.heap.ArenaAllocator,
    loop: Loop,
) !LoopEnd {
    var github: @import("github_loader.zig") = .{ .source = .{
        .mode = if (loop.environ.get("YMIR_GITHUB_FAKE")) |folder|
            .{ .fixtures = .{ .folder = folder } }
        else
            .{ .live = loop.environ },
        .origin = .{ .project = loop.project_folder },
    } };
    defer github.deinit(renderer.io);
    var mic: @import("Microphone.zig") = .{};
    defer mic.deinit(app.gpa, renderer.io);
    var update_check: gui.UpdateCheck = .{};
    defer update_check.deinit(renderer.io);
    var scratch_watch: gui.ScratchWatch = .{};
    defer scratch_watch.deinit(app.gpa, renderer.io);
    var github_root: [std.fs.max_path_bytes]u8 = undefined;
    var terminals: @import("TerminalRuntime.zig") = .{};
    defer terminals.deinit(app.gpa);
    var skills_ctrl: @import("skills_job.zig").Controller = .{};
    defer skills_ctrl.deinit();
    // Rebuild & reload's build. Its memory is the page allocator's: a build that still runs when
    // the window closes is left to end with the process.
    var build_job: ?*rebuild_job.Job = null;
    defer if (build_job) |job| job.thread.detach();
    app.terminals.available = @TypeOf(terminals).supported;
    if (loop.state_root) |root| app.composer.set_paste_dir(root);
    const home = loop.environ.get("HOME");
    app.install_skills.available = home != null;
    app.client_settings.notify_env = loop.environ.get("YMIR_NOTIFY") != null;
    var applied_ui_scale: i32 = app.client_settings.ui_scale;
    var applied_vsync_off: bool = app.client_settings.vsync_off;
    if (applied_vsync_off) renderer.set_vsync(false);
    if (renderer.display.font_scale_percent == 100 and applied_ui_scale != 100) {
        renderer.set_ui_scale(applied_ui_scale);
    }
    const frames_max = loop.frames_max;
    var schedule: ymui.renderer.Schedule = .{ .input = true };
    // A frame is due at once: the host or the last intent changed the app.
    var pending: ?gui.frame_stats.Reason = .initial;
    var frames: u32 = 0;
    var last_input_ms: u64 = renderer.now_ms();
    var pressure_monitor: gui.memory_pressure.Monitor = .{};
    pressure_monitor.start();
    defer pressure_monitor.stop();
    var proc_sampler: gui.process_metrics.Sampler = .{};
    var proc_next_ms: u64 = 0;
    var image_jobs: @import("ImageJobs.zig") = .{};
    defer image_jobs.deinit(renderer.gpa, renderer.io);
    var storage_job: ?StorageJob = null;
    defer if (storage_job) |*job| job.deinit(renderer.io);
    // The open folder chooser is for Settings > Plugins, not for a project.
    var picking_plugin = false;
    var budget_logged = false;
    var was_hidden = false;
    var floats: @import("float_windows.zig") = .{
        .display = renderer.display,
        .paint_mode = renderer.paint_mode,
    };
    defer floats.deinit(app.gpa);
    // The program's loop: it ends when the quit guard approves or after `frames_max`.
    while (true) {
        if (app.quit_dialog.go) |go| return .{ .quit = quit_of(go) };
        if (renderer.quit_request) |request| {
            if (app.request_quit(renderer.now_ms())) {
                return .{ .quit = gui.exit_report.of_request(request) };
            }
            renderer.quit_request = null;
            pending = .input;
        }
        if (app.quit_dialog.phase == .pausing and
            app.quit_dialog.stop_settled(renderer.now_ms(), ymir_app.QuitDialog.QUIT_STOP_MAX_MS))
            return .{ .quit = .pause_settled };
        defer _ = arena_state.reset(.{
            .retain_with_limit = gui.memory_limits.FRAME_ARENA_KEPT_BYTES,
        });
        const arena = arena_state.allocator();
        if (renderer.take_picked_folder()) |path| {
            if (picking_plugin) {
                // Settings > Plugins asked for the folder: it installs.
                picking_plugin = false;
                app.settings_window.plugins.chosen(path);
            } else if (connection.open_folder(app, arena, path)) {
                const mode = github.source.mode;
                github.deinit(renderer.io);
                app.pulls.deinit();
                app.pulls = .{ .project = true };
                const root = app.project_root();
                @memcpy(github_root[0..root.len], root);
                github = .{ .source = .{
                    .mode = mode,
                    .origin = .{ .project = github_root[0..root.len] },
                } };
            }
            pending = .intent;
        }
        const folder = app.project_root();
        if (renderer.take_dictation_key_release()) {
            if (app.composer.dictation_key_up(renderer.now_ms())) pending = .input;
        }
        floats.update(app);
        const origin = renderer.place();
        app.window_origin = .{ .x = @floatFromInt(origin.x), .y = @floatFromInt(origin.y) };
        if (app.take_dock_redraw()) pending = pending orelse .intent;
        const main_drew = renderer.frame_delay(schedule, .of(pending)) == 0;
        if (main_drew) drew: {
            const reason: gui.frame_stats.Reason = pending orelse
                if (schedule.input) .input else .deadline;
            @import("session_path.zig").find(app, renderer.io, .{ .project = folder });
            app.composer.dialog_open = renderer.file_dialog_open or renderer.folder_dialog_open;
            app.wall_ms = std.Io.Timestamp.now(renderer.io, .real).toMilliseconds();
            const allocations_before =
                if (loop.memory) |memory| memory.snapshot().allocations else 0;
            const frame = renderer.draw(ctx, app, loop.report, reason) catch |err| switch (err) {
                // A full budget after the build (the commands, a canvas) must not end the
                // program. The window keeps its last frame; the next event draws again.
                error.ElementsFull, error.CommandsFull, error.StateFull, error.TextFull => {
                    if (!budget_logged) std.log.warn("the frame is over its budget: {t}", .{err});
                    budget_logged = true;
                    renderer.event_list.clear();
                    schedule = .{};
                    pending = if (frames_max != null) .forced else null;
                    frames += 1;
                    if (frames_max) |limit| {
                        if (frames >= limit) return .{ .quit = .frames_max };
                    }
                    break :drew;
                },
                error.LayoutFailed => {
                    const grew = ctx.recover_layout_error(app.gpa, loop.err_out);
                    renderer.event_list.clear();
                    schedule = if (grew) .{ .input = true } else .{};
                    pending = if (frames_max != null) .forced else if (grew) .intent else null;
                    frames += 1;
                    if (frames_max) |limit| {
                        if (frames >= limit) return .{ .quit = .frames_max };
                    }
                    break :drew;
                },
                else => |other| return other,
            };
            if (loop.memory) |memory| {
                renderer.hud.note_allocations(memory.snapshot().allocations - allocations_before);
            }
            const image_opened = @import("composer_image.zig").open(app, renderer);
            if (app.take_folder_picker()) {
                picking_plugin = false;
                renderer.pick_folder(folder);
            }
            if (app.settings_window.plugins.take_pick()) {
                picking_plugin = true;
                renderer.pick_folder(folder);
            }
            if (app.composer.pick_files) {
                app.composer.pick_files = false;
                renderer.pick_files(folder);
            }
            const web_urls = [_]?[:0]const u8{
                app.pulls.take_url(),
                app.view.take_web_url(),
                app.files.markdown.take_web_url(),
                app.pulls.take_url(),
                app.status.usage.take_web_url(),
            };
            for (web_urls) |maybe_url| {
                const url = maybe_url orelse continue;
                const sdl = @import("sdl");
                if (!sdl.SDL_OpenURL(url.ptr)) {
                    const sdl_error = std.mem.span(sdl.SDL_GetError());
                    std.log.warn("Could not open web link: {s}", .{sdl_error});
                }
            }
            const export_request = app.view.take_rich_export();
            if (export_request) |request| {
                var path: [toasts.PATH_BYTES_MAX]u8 = undefined;
                _ = rich_export.export_block(renderer, ctx, app, &frame, request, .{
                    .project_folder = folder,
                    .now_ms = renderer.now_ms(),
                    .path = &path,
                });
            }
            schedule = .after_frame_interval(&frame, renderer.now_ms(), renderer.refresh_ms);
            if (app.client_settings.ui_scale != applied_ui_scale) {
                applied_ui_scale = app.client_settings.ui_scale;
                renderer.set_ui_scale(applied_ui_scale);
                pending = .intent;
            }
            if (app.client_settings.vsync_off != applied_vsync_off) {
                applied_vsync_off = app.client_settings.vsync_off;
                renderer.set_vsync(!applied_vsync_off);
            }
            if (app.files.take_reveal()) |relative| {
                reveal_file(renderer.io, arena, folder, relative);
            }
            const Persistence = @import("state_store").Persistence;
            if (app.storage_page.take_drop()) {
                if (loop.state_dir) |dir| {
                    const now = std.Io.Timestamp.now(renderer.io, .real);
                    try Persistence.drop_pastes(renderer.io, arena, dir, now);
                }
                app.storage_page.state = .requested;
            }
            if (app.storage_page.take_show()) |item| {
                if (loop.state_root) |root| reveal_storage(renderer.io, arena, root, item);
            }
            if (app.settings_window.take_reveal_state()) {
                if (builtin.os.tag == .macos) {
                    if (loop.state_root) |root| finder_reveal(renderer.io, arena, root);
                }
            }
            const plan_exported = app.perform_plan_export(renderer.io, home, folder, false);
            const session_exported = app.perform_session_export(
                renderer.io,
                home,
                loop.state_root orelse folder,
                false,
            );
            const fonts_loaded = load_system_font_catalog(app, arena);
            const checks_changed = @import("checks_io.zig").perform(
                app,
                renderer.io,
                arena,
                loop.environ,
            );
            if (app.take_alert()) |notice| {
                const action = app.alert_state.evaluate(
                    app.notify_mode,
                    ymir_app.dialogs.window_focused(false, renderer.is_focused()),
                    notice.background,
                    renderer.now_ms(),
                );
                if (action.flash) renderer.flash_window();
                if (action.system_notify) {
                    _ = loop.notify_bridge.send(.{
                        .title = notice.title(),
                        .body = notice.body(),
                    });
                }
            }
            const build_changed = perform_rebuild(
                app,
                renderer.io,
                &build_job,
                loop.state_dir,
                renderer.now_ms(),
            );
            if (app.rebuild.take_reload()) return .reload;
            // A click on a failed build's note: the log in the default app.
            if (app.rebuild.take_open_log()) if (loop.state_root) |root| {
                open_build_log(arena, root);
            };
            const skill_added = try skills_ctrl.tick(app, ctx, renderer.io, loop.environ, home);
            pending = if (app.intent != .none or export_request != null or
                plan_exported or session_exported or image_opened or skill_added or
                fonts_loaded or checks_changed or build_changed)
                .intent
            else if (frames_max != null) .forced else null;
            frames += 1;
            const before = app.host_status.state;
            const had_diff = app.diff_pending and app.panels.shown(.right);
            const had_host_work = ymir_app.link.has_pending_work(app);
            connection.perform(app, arena, renderer.now_ms());
            if (had_diff and !app.diff_pending) pending = .intent;
            if (app.host_status.state != before) pending = .host;
            if (had_host_work and !ymir_app.link.has_pending_work(app)) pending = .intent;
            // New subagent counts draw; a subagent behind the read budget gets the next poll.
            if (app.subagent_diff.take_redraw()) pending = .intent;
            // Paths answered by the host: draw again with them.
            if (app.paths.take_changed()) pending = .intent;
            // A started sign-in's page (Settings > Providers) opens in the browser.
            if (app.palette.providers.take_web_url()) |url| {
                const sdl = @import("sdl");
                if (!sdl.SDL_OpenURL(url.ptr)) {
                    const sdl_error = std.mem.span(sdl.SDL_GetError());
                    std.log.warn("Could not open web link: {s}", .{sdl_error});
                }
            }
            if (frames_max) |limit| {
                if (frames >= limit) return .{ .quit = .frames_max };
            }
        }
        // A floating window opens or closes after the frame that changed the tree, and it
        // draws when the main window drew (the app changed) or its own frame is due.
        try floats.sync(app.gpa, renderer.io, app);
        const floats_changed = main_drew or app.take_dock_redraw();
        if (try floats.draw(app, ctx, floats_changed, loop.err_out)) {
            pending = pending orelse .intent;
        }
        try floats.sync(app.gpa, renderer.io, app);
        app.toasts.live_ms = renderer.now_ms();
        if (connection.pump(app, arena, renderer.now_ms())) pending = .host;
        if (app.quit_dialog.go) |go| return .{ .quit = quit_of(go) };
        if (github.pump(&app.pulls, app.gpa, renderer.io, renderer.now_ms())) pending = .intent;
        if (image_jobs.pump(app, renderer)) pending = .intent;
        const wake_type = renderer.wake_type;
        if (StorageJob.pump(&storage_job, renderer.io, app, loop.state_dir, wake_type)) {
            pending = .intent;
        }
        if (try terminals.pump(&app.terminals, app.gpa, renderer.io, arena, .{
            .folder = folder,
            .environ = loop.environ,
            .mode = .window,
        })) pending = .intent;
        const voice_home = home orelse loop.environ.get("USERPROFILE");
        const loop_now = renderer.now_ms();
        if (mic.pump(app, renderer.io, voice_home, loop_now)) pending = .intent;
        if (mic.take_duration_warning()) {
            app.toasts.push(
                .info,
                "Voice recording reaches the 5-minute limit in 15 seconds.",
                loop_now + toasts.ERROR_MS,
            );
            pending = .intent;
        }
        if (app.client_settings.update_check and !update_check.started) {
            update_check.start(app.gpa, renderer.io, .{
                .enabled = true,
                .current_version = ymir_client.client.VERSION,
                .update_url = app.client_settings.update_url(),
            });
        }
        if (update_check.poll_notice(renderer.io)) |notice| {
            app.toasts.push(.info, notice, loop_now + toasts.ERROR_MS);
            pending = .intent;
        }
        scratch_watch.tick(app.gpa, renderer.io, loop_now, &.{folder});
        if (scratch_watch.poll_warning(app.gpa, renderer.io)) |warning| {
            app.toasts.push(.info, warning, loop_now + toasts.ERROR_MS);
            pending = .intent;
        }
        pressure_monitor.poll(loop_now);
        if (pressure_monitor.take_pressure()) |level| {
            _ = renderer.trim_caches(level);
            pending = .forced;
        }
        const visibility = renderer.window_visibility();
        const is_hidden = visibility == .hidden;
        if (is_hidden and !was_hidden) {
            renderer.release_hidden_gpu_resources();
        }
        was_hidden = is_hidden;
        const activity = gui.pacing.activity_of(visibility, last_input_ms, loop_now);
        const throttled = is_hidden or (visibility != .focused and activity == .idle);
        connection.set_throttled(throttled);
        if (loop_now >= proc_next_ms) {
            proc_next_ms = loop_now + if (throttled) @as(u64, 10_000) else @as(u64, 2_000);
            if (connection.active_runner_pid()) |pid| {
                if (proc_sampler.update(pid, loop_now)) |metric| {
                    var metric_buf: [gui.process_metrics.FORMATTED_BYTES_MAX]u8 = undefined;
                    const formatted = gui.process_metrics.format_metric(metric, &metric_buf);
                    app.status.set_runner_metrics(formatted);
                }
            } else {
                proc_sampler.reset();
                app.status.set_runner_metrics("");
            }
        }
        const clock = ymir_app.ProviderUsage.Clock.read(renderer.io);
        var handles: [1]u32 = undefined;
        var handle_count: usize = 0;
        if (connection.wait_handle(app)) |handle| {
            handles[0] = handle;
            handle_count = 1;
        }
        const due = renderer.frame_delay_with_activity(schedule, .of(pending), activity);
        const active_poll_ms = @TypeOf(terminals).POLL_MS;
        const poll_ms: u32 = @intCast(gui.pacing.poll_interval(
            active_poll_ms,
            gui.pacing.BACKGROUND_IDLE_INTERVAL_MS,
            visibility,
            activity,
        ));
        var timeout_ms = if (github.future != null or terminals.running() or
            mic.stream != null or mic.future != null or app.composer.voice == .permission)
            @min(due orelse poll_ms, poll_ms)
        else
            due;
        if (app.current() != null) if (app.status.usage.wait_ms(clock)) |delay| {
            timeout_ms = @min(timeout_ms orelse delay, delay);
        };
        if (connection.mode.is_host() and HostConnection.online(app)) {
            if (connection.client.diff_wait_ms()) |delay| {
                timeout_ms = @min(timeout_ms orelse delay, delay);
            }
            if (connection.client.catalog_wait_ms()) |delay| {
                timeout_ms = @min(timeout_ms orelse delay, delay);
            }
        }
        if (connection.wait_ms(app, loop_now)) |delay| {
            timeout_ms = @min(timeout_ms orelse delay, delay);
        }
        if (floats.delay()) |delay| timeout_ms = @min(timeout_ms orelse delay, delay);
        const changed = main_drew or pending != null;
        const kept = loop.persistence;
        if (kept.save_running(renderer.io, app.gpa, app, changed, loop_now)) |delay| {
            timeout_ms = @min(timeout_ms orelse delay, delay);
        }
        if (loop.report) |report| try report.wait(timeout_ms);
        // A live edge drag draws its frames from inside this wait.
        const others = floats.renderers();
        var live: gui.window.LiveResize(App) = .{
            .renderer = renderer,
            .ctx = ctx,
            .screen = app,
            .err_out = loop.err_out,
        };
        const wake = try live.wait_with(timeout_ms, handles[0..handle_count], &others);
        if (loop.report) |report| try report.wake(wake, renderer.wait_events, renderer.presents);
        if (wake == .input) {
            last_input_ms = renderer.now_ms();
            if (renderer.input_due(ctx)) schedule.input = true;
        }
    }
}

/// Starts the build that Rebuild & reload asks, and gives an ended build to the app; a failed
/// build's output goes to <state>/build.log (src/gui/app_rebuild.odin:128). True when the app
/// changed.
fn perform_rebuild(
    app: *App,
    io: std.Io,
    build_job: *?*rebuild_job.Job,
    state_dir: ?std.Io.Dir,
    now_ms: u64,
) bool {
    if (app.rebuild.take_build()) {
        const gpa = std.heap.page_allocator;
        const source = app.rebuild.source();
        const run = rebuild_job.run_zig_build;
        build_job.* = rebuild_job.Job.start(run, gpa, io, source) catch |err| {
            std.log.warn("Cannot start the build: {t}", .{err});
            app.rebuild.start_failed(&app.composer, now_ms);
            return true;
        };
    }
    const job = build_job.* orelse return false;
    if (!job.ended()) return false;
    build_job.* = null;
    const outcome = job.finish() catch |err| {
        std.log.warn("The build did not run: {t}", .{err});
        app.rebuild.start_failed(&app.composer, now_ms);
        return true;
    };
    defer std.heap.page_allocator.free(outcome.output);
    if (!outcome.success) {
        var written = false;
        if (state_dir) |dir| {
            if (dir.writeFile(io, .{ .sub_path = "build.log", .data = outcome.output })) {
                written = true;
            } else |err| {
                std.log.warn("Cannot write build.log: {t}", .{err});
            }
        }
        app.rebuild.set_log(written);
    }
    app.rebuild.done(&app.composer, outcome.success, outcome.output, app.reload_busy(), now_ms);
    return true;
}

/// Opens <state>/build.log in the default app (src/gui/app_rebuild.odin:178, dev_open_log).
fn open_build_log(arena: std.mem.Allocator, state_root: []const u8) void {
    const sdl = @import("sdl");
    const url = std.fmt.allocPrintSentinel(arena, "file://{s}/build.log", .{state_root}, 0) catch {
        std.log.warn("Cannot open build.log: out of memory", .{});
        return;
    };
    if (!sdl.SDL_OpenURL(url.ptr)) {
        std.log.warn("Could not open build.log: {s}", .{std.mem.span(sdl.SDL_GetError())});
    }
}

fn load_system_font_catalog(app: *App, arena: std.mem.Allocator) bool {
    if (!app.fonts.take_catalog_request()) return false;
    const system_font = gui.system_font;
    if (!system_font.available) {
        app.fonts.set_catalog(app.gpa, &.{}) catch return false;
        return true;
    }
    const cat = system_font.ym_fonts_catalog_open() orelse {
        app.fonts.set_catalog(app.gpa, &.{}) catch return false;
        return true;
    };
    defer system_font.ym_fonts_catalog_close(cat);
    const Entry = @TypeOf(app.fonts).Entry;
    const count = system_font.ym_fonts_catalog_count(cat);
    const items = arena.alloc(Entry, count) catch return false;
    var filled: usize = 0;
    for (0..count) |i| {
        const idx: c_uint = @intCast(i);
        const name_z = system_font.ym_fonts_catalog_name(cat, idx) orelse continue;
        items[filled] = .{
            .name = std.mem.span(name_z),
            .mono = system_font.ym_fonts_catalog_mono(cat, idx),
        };
        filled += 1;
    }
    app.fonts.set_catalog(app.gpa, items[0..filled]) catch return false;
    return true;
}
test "configure_window_app: focuses composer and enables Skills menu" {
    const app = try App.create(std.testing.allocator);
    defer app.destroy();
    configure_window_app(app);
    try std.testing.expectEqual(.composer, app.focus);
    try std.testing.expect(!app.palette.skill_rows);
}
