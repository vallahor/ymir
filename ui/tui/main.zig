//! The terminal client and its standalone diagnostics.

const std = @import("std");
const builtin = @import("builtin");
const tui = @import("tui");
const ymui = @import("ymui");
const ymir_client = @import("ymir_client");

const App = tui.App;
const Client = ymir_client.Client;
const Renderer = tui.renderer.Renderer;
const discover = ymir_client.discover;

pub const panic = std.debug.FullPanic(tui.tty.panic);
/// stderr is the terminal the screen draws on: the debug log of a Debug build (ymui logs each
/// handled key) would write over the frame, and while the app screen is up the log goes to a
/// file (`log`).
pub const std_options: std.Options = .{
    .log_level = .warn,
    .log_scope_levels = &.{.{ .scope = .ymui_drag, .level = .info }},
    .logFn = log,
};

/// The log file of the app screen, in the host's run folder of the state folder; null: the log
/// goes to stderr.
var log_file: ?std.Io.File = null;
var log_io: std.Io = undefined;
/// The bytes written to `log_file` in this run.
var log_bytes: usize = 0;
const LOG_NAME = "ymir-tui.log";
/// The most bytes of the log file in one run: past it the lines are dropped.
const LOG_BYTES_MAX: usize = 1 << 20;
/// The longest log line; a longer one is cut.
const LOG_LINE_BYTES_MAX = 1024;
/// The log can hold what the host and its sessions log: the owner reads it, no other user.
const LOG_PERMISSIONS: std.Io.File.Permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600);

const USAGE = "usage: ymir-tui [FOLDER]\n" ++
    "       ymir-tui (--inspect-events | --gallery | --bench | -p PROMPT ...)\n" ++
    "       ymir-tui usage [--scope S] [--window W] [--provider NAME] [--group G] [--json]\n" ++
    "FOLDER: the project folder; the working folder by default.\n";
const READ_BYTES_MAX = 4096;
/// The working folder and the server binary's path.
const PATH_BYTES_MAX = 4096;
/// The frames of the bench after the first one.
const BENCH_FRAMES = 200;
const BENCH_COLS = 200;
const BENCH_ROWS = 60;

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (tui.oneshot.wanted(args[1..])) return tui.oneshot.main_run(init, args[1..]);
    if (tui.usage_cli.wanted(args[1..])) return tui.usage_cli.main_run(init, args[2..]);
    if (args.len == 1) return app_screen(init, ".");
    if (args.len == 2 and !std.mem.startsWith(u8, args[1], "-")) {
        return app_screen(init, args[1]);
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--inspect-events")) {
        try inspect_events(init.gpa, init.io);
        return 0;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--gallery")) {
        try gallery(init.gpa, init.io, init.environ_map);
        return 0;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--bench")) {
        try bench(init.gpa, init.io);
        return 0;
    }
    var stderr_buffer: [256]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(init.io, &stderr_buffer);
    try stderr.interface.writeAll(USAGE);
    try stderr.interface.flush();
    return 2;
}

/// The app screen until Ctrl+C or the end of the terminal. It connects to the host of the state
/// folder, or starts one that serves `folder`.
fn app_screen(init: std.process.Init, folder: []const u8) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    var stderr_buffer: [1024]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(io, &stderr_buffer);
    const err_out = &stderr.interface;

    var socket_buffer: [ymir_client.client.SOCKET_PATH_BYTES_MAX]u8 = undefined;
    const socket_path = discover.default_socket_path(&socket_buffer, init.environ_map) catch |err| switch (err) {
        error.NoStateFolder => return fail(err_out, "ymir-tui: no state folder: set HOME or YMIR_STATE_DIR\n", .{}),
        error.NoSpaceLeft => return fail(err_out, "ymir-tui: the host socket path is too long\n", .{}),
    };
    var cwd_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const cwd = discover.real_folder(io, folder, &cwd_buffer) catch |err| {
        var text_buffer: [PATH_BYTES_MAX + 64]u8 = undefined;
        const text = discover.folder_error_text(&text_buffer, folder, err);
        return fail(err_out, "ymir-tui: {s}\n", .{text});
    };
    var server_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const server_path = try discover.server_next_to_self(io, &server_buffer);

    var client: Client = try .init(gpa, io, .{ .name = "ymir-tui" });
    defer client.deinit();
    _ = try discover.connect_or_start(&client, io, socket_path, .{
        .server_path = server_path,
        .args = &.{ "--project", cwd },
    });
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const hello = try client.handshake(arena_state.allocator());
    const host = hello.host orelse return fail(err_out, "ymir-tui: the server at {s} is not a host\n", .{socket_path});
    // A host that another client started for another folder: the folder goes as `root`, and
    // the host registers it.
    const project: ymir_client.wire.SessionCreateParams =
        if (discover.project_of(io, host.projects, cwd)) |found|
            .{ .project = try init.arena.allocator().dupe(u8, found.id) }
        else
            .{ .root = cwd };
    var app = App.init(gpa, project, std.fs.path.basename(cwd));
    defer app.deinit();
    app.start(&client, arena_state.allocator()) catch |err| app.report(&client, err);
    _ = arena_state.reset(.retain_capacity);

    var renderer: Renderer = undefined;
    try renderer.init(gpa, io, 1, 1, .{});
    defer renderer.deinit();
    try renderer.open_terminal(.{ .alternate_screen = false, .mouse = false, .focus = false });
    try open_log(io, socket_path);
    defer close_log();
    try renderer.probe();
    try app_loop(&renderer, &app, &client, &arena_state);
    return 0;
}

/// The log goes to `ymir-tui.log` next to the host's socket while the screen is up; a run
/// starts the file again. Only the owner reads and writes it, and a run writes at most
/// `LOG_BYTES_MAX` bytes.
fn open_log(io: std.Io, socket_path: []const u8) !void {
    const folder = std.fs.path.dirname(socket_path) orelse return error.NoLogFolder;
    var path_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const separator = std.fs.path.sep;
    const path = try std.mem.print(&path_buffer, "{s}{c}{s}", .{ folder, separator, LOG_NAME });
    const file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true, .permissions = LOG_PERMISSIONS });
    errdefer file.close(io);
    // A file of an earlier run keeps its mode at create.
    if (builtin.os.tag != .windows) try file.setPermissions(io, LOG_PERMISSIONS);
    log_file = file;
    log_io = io;
    log_bytes = 0;
}

fn close_log() void {
    const file = log_file orelse return;
    log_file = null;
    file.close(log_io);
}

fn log(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    const file = log_file orelse return std.log.defaultLog(level, scope, format, args);
    const prefix = comptime if (scope == .default) "" else "(" ++ @tagName(scope) ++ ")";
    if (log_bytes >= LOG_BYTES_MAX) return;
    var line: [LOG_LINE_BYTES_MAX]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&line);
    // A line past the buffer keeps its start.
    writer.print(level.asText() ++ prefix ++ ": " ++ format ++ "\n", args) catch {};
    const text = writer.buffered()[0..@min(writer.buffered().len, LOG_BYTES_MAX - log_bytes)];
    log_bytes += text.len;
    // The log has no other place to report its own write failure.
    file.writeStreamingAll(log_io, text) catch return;
}

fn fail(err_out: *std.Io.Writer, comptime format: []const u8, args: anytype) std.Io.Writer.Error!u8 {
    try err_out.print(format, args);
    try err_out.flush();
    return 1;
}

/// Draw on key, resize and host events. Ctrl+C and the end of the terminal exit the loop.
fn app_loop(
    renderer: *Renderer,
    app: *App,
    client: *Client,
    arena_state: *std.heap.ArenaAllocator,
) !void {
    var screen: tui.Screen = .{};
    const terminal = &renderer.terminal.?;
    while (!renderer.input_ended) {
        defer _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        var again = false;
        const changed = try app.read_host(client, arena, &again);
        const events = &renderer.event_list;
        if (renderer.take_stop()) renderer.stop();
        const redraw = changed or events.events.items.len > 0 or renderer.clear_next;
        for (events.events.items) |item| {
            if (tui.renderer.is_quit(item.data)) {
                try tui.Screen.finish(terminal, renderer.front.rows);
                return;
            }
            const quit = app.input(client, arena, item.data, events) catch |err| failed: {
                app.report(client, err);
                break :failed false;
            };
            if (quit) {
                try tui.Screen.finish(terminal, renderer.front.rows);
                return;
            }
        }
        events.clear();
        // A call may have queued events while it waited for its reply.
        const updated = try app.read_host(client, arena, &again);
        const clock = @import("ymir_app").ProviderUsage.Clock.read(client.io);
        const usage_changed = try app.update_usage(client, clock);
        if (redraw or updated or usage_changed) {
            try screen.draw(arena, terminal, app, .{
                .columns = renderer.front.cols,
                .rows = renderer.front.rows,
            }, renderer.options.paint.method);
            renderer.clear_next = false;
        }
        var handles: [1]u32 = undefined;
        const ready: []const u32 = if (client.socket_handle()) |handle| ready: {
            handles[0] = @intCast(handle);
            break :ready &handles;
        } else &.{};
        const delay = if (app.session_len > 0) app.status.usage.wait_ms(clock) else null;
        _ = try renderer.wait(if (again) 0 else delay, ready);
    }
}

const DEPTH_SETTING_HELP = tui.diff.DEPTH_SETTING ++ " must be truecolor, 256, 16 or none\n";

/// The color depth: the setting when it is set, else from the environment. Null: the setting
/// has an unknown value.
fn depth_of(environ: *const std.process.Environ.Map) ?tui.diff.Depth {
    if (environ.get(tui.diff.DEPTH_SETTING)) |value| return tui.diff.depth_from_setting(value);
    return tui.diff.depth_from_environment(
        environ.get("NO_COLOR"),
        environ.get("COLORTERM"),
        environ.get("TERM"),
        environ.get("TERM_PROGRAM"),
    );
}

/// Draw the gallery until Ctrl+C.
fn gallery(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) !void {
    const depth = depth_of(environ) orelse return error.BadColorSetting;
    var renderer: tui.renderer.Renderer = undefined;
    try renderer.init(gpa, io, 1, 1, .{ .depth = depth });
    defer renderer.deinit();
    try renderer.open_terminal(.{});
    try renderer.probe();
    const ctx = try ymui.Context.create(gpa, .{ .log_drag = environ.get("YMIR_LOG_DRAG") != null });
    defer ctx.destroy(gpa);
    var screen: ymui.gallery.Gallery = .{ .inspection_clock = io };
    try tui.renderer.run(&renderer, ctx, &screen);
}

/// The cost of a gallery frame at 200 × 60 cells, off screen: the first frame, frames with one
/// toggle changed, and a frame with no change. Build is the elements and the Clay layout.
fn bench(gpa: std.mem.Allocator, io: std.Io) !void {
    var renderer: tui.renderer.Renderer = undefined;
    try renderer.init(gpa, io, BENCH_COLS, BENCH_ROWS, .{});
    defer renderer.deinit();
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var screen: ymui.gallery.Gallery = .{};

    var stdout_buffer: [1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &stdout_buffer);
    const out = &stdout.interface;
    try out.print("tui bench: gallery {d}x{d} cells, {t} build\n", .{ BENCH_COLS, BENCH_ROWS, @import("builtin").mode });

    const first_ns = try timed_frame(io, ctx, &renderer, &screen);
    try out.print("first frame: {d} bytes, {d} cells, build {d} us, paint {d} us, diff {d} us\n", .{
        renderer.last.bytes,
        renderer.last.cells,
        (first_ns - renderer.last.paint_ns - renderer.last.diff_ns) / 1000,
        renderer.last.paint_ns / 1000,
        renderer.last.diff_ns / 1000,
    });
    var bytes: u64 = 0;
    var build_ns: u64 = 0;
    var paint_ns: u64 = 0;
    var diff_ns: u64 = 0;
    for (0..BENCH_FRAMES) |_| {
        screen.wrap = !screen.wrap;
        const total_ns = try timed_frame(io, ctx, &renderer, &screen);
        bytes += renderer.last.bytes;
        build_ns += total_ns - renderer.last.paint_ns - renderer.last.diff_ns;
        paint_ns += renderer.last.paint_ns;
        diff_ns += renderer.last.diff_ns;
    }
    try out.print("one toggle changed, mean of {d}: {d} bytes, build {d} us, paint {d} us, diff {d} us\n", .{
        BENCH_FRAMES,
        bytes / BENCH_FRAMES,
        build_ns / BENCH_FRAMES / 1000,
        paint_ns / BENCH_FRAMES / 1000,
        diff_ns / BENCH_FRAMES / 1000,
    });
    _ = try timed_frame(io, ctx, &renderer, &screen);
    try out.print("no change: {d} bytes\n", .{renderer.last.bytes});
    try out.flush();
}

fn timed_frame(io: std.Io, ctx: *ymui.Context, renderer: *tui.renderer.Renderer, screen: *ymui.gallery.Gallery) !u64 {
    const started = std.Io.Timestamp.now(io, .awake);
    _ = try ymui.renderer.run_frame(ctx, renderer, screen);
    const ended = std.Io.Timestamp.now(io, .awake);
    return @intCast(@max(started.durationTo(ended).toNanoseconds(), 0));
}

/// Print the events until Ctrl+C or q.
fn inspect_events(gpa: std.mem.Allocator, io: std.Io) !void {
    var terminal: tui.tty.Tty = undefined;
    try terminal.open(.{});
    defer terminal.close();
    var parser = tui.input.Parser.init();
    defer parser.deinit(gpa);
    var events: ymui.EventList = .empty;
    defer events.deinit(gpa);

    try terminal.write("event inspector: Ctrl+C or q quits\r\n");
    try append_size(gpa, &terminal, &events);
    var read_buffer: [READ_BYTES_MAX]u8 = undefined;
    var line_buffer: [512]u8 = undefined;
    // One pass per wake, until the user quits.
    while (true) {
        const now_ms = std.Io.Timestamp.now(io, .awake).toMilliseconds();
        var timeout_ms: ?u32 = null;
        if (parser.deadline_ms()) |deadline| timeout_ms = @intCast(std.math.clamp(deadline - now_ms, 0, 1000));
        const ready = try terminal.wait(timeout_ms, &.{});
        const woke_ms = std.Io.Timestamp.now(io, .awake).toMilliseconds();
        if (ready.input) {
            // The terminal is gone: nothing more comes.
            const count = (try terminal.read(&read_buffer)) orelse return;
            try parser.feed(gpa, read_buffer[0..count], woke_ms, &events);
        }
        if (ready.resize) try append_size(gpa, &terminal, &events);
        try parser.flush(gpa, woke_ms, &events);
        for (parser.take_replies()) |reply| {
            var w: std.Io.Writer = .fixed(&line_buffer);
            try write_reply(&w, reply);
            try w.writeAll("\r\n");
            try terminal.write(w.buffered());
        }
        var quit = false;
        for (events.events.items, 0..) |item, index| {
            var w: std.Io.Writer = .fixed(&line_buffer);
            events.describe(@intCast(index), &w) catch {};
            try terminal.write(w.buffered());
            try terminal.write("\r\n");
            if (is_quit(item.data)) quit = true;
        }
        events.clear();
        try terminal.flush();
        if (quit) return;
    }
}

fn append_size(gpa: std.mem.Allocator, terminal: *tui.tty.Tty, events: *ymui.EventList) !void {
    const size = try terminal.size();
    try events.append(gpa, .{ .resize = .{ .width = @floatFromInt(size.columns), .height = @floatFromInt(size.rows) } });
}

fn is_quit(data: ymui.event.Data) bool {
    const key = switch (data) {
        .key => |key| key,
        else => return false,
    };
    if (key.code != .codepoint) return false;
    if (key.codepoint == 'c' and key.mods.ctrl) return true;
    return key.codepoint == 'q' and @as(u8, @bitCast(key.mods)) == 0;
}

fn write_reply(w: *std.Io.Writer, reply: tui.input.Reply) std.Io.Writer.Error!void {
    switch (reply) {
        .primary_attributes => try w.writeAll("reply primary_attributes"),
        .mode_report => |report| try w.print("reply mode {d} state {d}", .{ report.mode, report.state }),
        .kitty_keyboard => |flags| try w.print("reply kitty_keyboard flags {d}", .{flags}),
        .cursor_position => |position| try w.print("reply cursor_position {d},{d}", .{ position.row, position.column }),
    }
}
