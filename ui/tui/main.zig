//! The terminal client and its standalone diagnostics.

const std = @import("std");
const builtin = @import("builtin");
const tui = @import("tui");
const ymir_client = @import("ymir_client");

const App = tui.App;
const Client = ymir_client.Client;
const Renderer = tui.renderer.Renderer;
const discover = ymir_client.discover;
const assert = std.debug.assert;

pub const panic = std.debug.FullPanic(tui.tty.panic);
/// stderr is the terminal the screen draws on: while the app screen is up the log goes to a
/// file (`log`).
pub const std_options: std.Options = .{
    .log_level = .warn,
    .logFn = log,
};

/// The log file of the app screen, in the host's run folder of the state folder; null: the log
/// goes to stderr.
var log_file: ?std.Io.File = null;
var log_io: std.Io = undefined;
/// The bytes written to `log_file` in this run.
var log_bytes: usize = 0;
const LOG_NAME = "ymir.log";
/// The most bytes of the log file in one run: past it the lines are dropped.
const LOG_BYTES_MAX: usize = 1 << 20;
/// The longest log line; a longer one is cut.
const LOG_LINE_BYTES_MAX = 1024;
/// The log can hold what the host and its sessions log: the owner reads it, no other user.
const LOG_PERMISSIONS: std.Io.File.Permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600);

const READ_BYTES_MAX = 4096;
/// The working folder and the server binary's path.
const PATH_BYTES_MAX = 4096;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const rest = if (args.len > 0) args[1..] else args;
    const tty_state: tui.cli.Tty = .{
        .stdin = std.Io.File.stdin().isTty(io) catch false,
        .stdout = std.Io.File.stdout().isTty(io) catch false,
    };
    const command = tui.cli.parse(rest, tty_state) catch |err| {
        var stderr_buffer: [1024]u8 = undefined;
        var stderr = std.Io.File.stderr().writer(io, &stderr_buffer);
        try stderr.interface.print("ymir: {s}\n{s}", .{ tui.cli.describe(err), tui.cli.USAGE });
        try stderr.interface.flush();
        return 2;
    };
    return switch (command) {
        .help => {
            var stdout_buffer: [2048]u8 = undefined;
            var stdout = std.Io.File.stdout().writer(io, &stdout_buffer);
            try stdout.interface.writeAll(tui.cli.USAGE);
            try stdout.interface.flush();
            return 0;
        },
        .version => {
            var stdout_buffer: [256]u8 = undefined;
            var stdout = std.Io.File.stdout().writer(io, &stdout_buffer);
            try stdout.interface.print("ymir {s} build {s}\n", .{
                ymir_client.client.VERSION,
                ymir_client.client.BUILD_ID,
            });
            try stdout.interface.flush();
            return 0;
        },
        .inspect_events => {
            try inspect_events(init.gpa, io);
            return 0;
        },
        .subcommand => |sub| run_subcommand(init, sub),
        .list_models => |lm| tui.oneshot.main_list_models(init, lm),
        .print => |opts| tui.oneshot.main_run_print(init, opts),
        .tui => |launch| app_screen(init, launch),
    };
}

fn run_subcommand(init: std.process.Init, sub: tui.cli.SubcommandCall) !u8 {
    const io = init.io;
    switch (sub.kind) {
        .usage => return tui.usage_cli.main_run(init, sub.args),
        .auth => {
            var stderr_buffer: [256]u8 = undefined;
            var stderr = std.Io.File.stderr().writer(io, &stderr_buffer);
            try stderr.interface.writeAll("ymir auth: not available yet\n");
            try stderr.interface.flush();
            return 2;
        },
        .vault, .mcp, .pool, .plugin, .update, .script => {
            var stderr_buffer: [512]u8 = undefined;
            var stderr = std.Io.File.stderr().writer(io, &stderr_buffer);
            const err_out = &stderr.interface;
            var server_buffer: [PATH_BYTES_MAX]u8 = undefined;
            const server_path = discover.server_next_to_self(io, &server_buffer) catch |err| {
                return fail(err_out, "ymir: cannot find ymir-server next to ymir: {t}\n", .{err});
            };
            const arena = init.arena.allocator();
            const argv = try arena.alloc([]const u8, 2 + sub.args.len);
            argv[0] = server_path;
            argv[1] = @tagName(sub.kind);
            @memcpy(argv[2..], sub.args);
            var child_env = try tui.renderer.child_env_without_resume_token(
                arena,
                init.environ_map,
            );
            var child = std.process.spawn(io, .{
                .argv = argv,
                .stdin = .inherit,
                .stdout = .inherit,
                .stderr = .inherit,
                .environ_map = &child_env,
            }) catch |err| {
                return fail(err_out, "ymir: cannot start {s}: {t}\n", .{ server_path, err });
            };
            const term = child.wait(io) catch |err| {
                return fail(err_out, "ymir: failed waiting for ymir-server: {t}\n", .{err});
            };
            return switch (term) {
                .exited => |code| code,
                .signal => |sig| 128 +% @as(u8, @truncate(@backingInt(sig))),
                else => 1,
            };
        },
    }
}

const RefusalKind = enum { home, state };

fn home_from_env(environ_map: *const std.process.Environ.Map) ?[]const u8 {
    if (builtin.os.tag == .windows) {
        if (environ_map.get("USERPROFILE")) |profile| {
            if (profile.len > 0) return profile;
        }
    }
    if (environ_map.get("HOME")) |home_env| {
        if (home_env.len > 0) return home_env;
    }
    return null;
}

fn check_refused_folder(
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    cwd: []const u8,
) ?RefusalKind {
    if (home_from_env(environ_map)) |home_env| {
        var home_buf: [PATH_BYTES_MAX]u8 = undefined;
        if (discover.real_folder(io, home_env, &home_buf)) |home_real| {
            if (std.mem.eql(u8, cwd, home_real)) return .home;
        } else |_| {}
    }
    var state_raw_buf: [PATH_BYTES_MAX]u8 = undefined;
    const state_raw: ?[]const u8 = if (environ_map.get(discover.STATE_ENV)) |env_state|
        if (env_state.len > 0) env_state else null
    else if (builtin.os.tag == .windows) blk: {
        const local = environ_map.get("LOCALAPPDATA") orelse break :blk null;
        if (local.len == 0) break :blk null;
        break :blk std.mem.print(&state_raw_buf, "{s}\\ymir", .{local}) catch null;
    } else if (home_from_env(environ_map)) |home_env|
        std.mem.print(&state_raw_buf, "{s}/.ymir", .{home_env}) catch null
    else
        null;
    if (state_raw) |path| {
        var state_buf: [PATH_BYTES_MAX]u8 = undefined;
        if (discover.real_folder(io, path, &state_buf)) |state_real| {
            if (discover.is_within(cwd, state_real)) return .state;
        } else |_| {}
    }
    return null;
}

/// The app screen until Ctrl+C or the end of the terminal. It connects to the host of the state
/// folder, or starts one that serves `launch.folder`.
fn app_screen(init: std.process.Init, launch: tui.cli.TuiLaunch) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    var stderr_buffer: [1024]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(io, &stderr_buffer);
    const err_out = &stderr.interface;

    var socket_buffer: [ymir_client.client.SOCKET_PATH_BYTES_MAX]u8 = undefined;
    const socket_path = discover.default_socket_path(
        &socket_buffer,
        init.environ_map,
    ) catch |err| switch (err) {
        error.NoStateFolder => return fail(
            err_out,
            if (builtin.os.tag == .windows)
                "ymir: no state folder: set LOCALAPPDATA or YMIR_STATE_DIR\n"
            else
                "ymir: no state folder: set HOME or YMIR_STATE_DIR\n",
            .{},
        ),
        error.NoSpaceLeft => return fail(
            err_out,
            "ymir: the host socket path is too long\n",
            .{},
        ),
        error.RealUserStateInTest => return fail(
            err_out,
            "ymir: refusing real user state folder under test harness\n",
            .{},
        ),
    };
    var cwd_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const cwd = discover.real_folder(io, launch.folder, &cwd_buffer) catch |err| {
        var text_buffer: [PATH_BYTES_MAX + 64]u8 = undefined;
        const text = discover.folder_error_text(&text_buffer, launch.folder, err);
        return fail(err_out, "ymir: {s}\n", .{text});
    };
    if (check_refused_folder(io, init.environ_map, cwd)) |refusal| {
        return switch (refusal) {
            .home => fail(
                err_out,
                "ymir: cannot run in the home folder ({s}); run inside a project folder\n",
                .{cwd},
            ),
            .state => fail(
                err_out,
                "ymir: cannot run in the state folder ({s}); run inside a project folder\n",
                .{cwd},
            ),
        };
    }
    var server_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const server_path = try discover.server_next_to_self(io, &server_buffer);

    var child_env = try tui.renderer.child_env_without_resume_token(gpa, init.environ_map);
    defer child_env.deinit();

    var owned_host: ?discover.Host = null;
    defer if (owned_host) |*owned| {
        _ = owned.stop(io) catch |err| {
            std.log.debug("tui ephemeral host stop failed: {t}", .{err});
        };
    };
    var client: Client = try .init(gpa, io, .{ .name = "ymir" });
    defer client.deinit();
    var diagnostics: discover.StartDiagnostics = .{};
    const host_mode: discover.HostMode = if (launch.shared_host)
        .shared
    else
        discover.host_mode_from_env(init.environ_map);
    switch (host_mode) {
        .ephemeral => {
            owned_host = discover.start_ephemeral_host(&client, io, .{
                .environ_map = &child_env,
                .server_path = server_path,
                .args = &.{ "--project", cwd },
                .diagnostics = &diagnostics,
            }) catch |err| {
                const detail = diagnostics.tail();
                if (detail.len > 0) return fail(err_out, "ymir: {s}\n", .{detail});
                return fail(err_out, "ymir: cannot start ephemeral host: {t}\n", .{err});
            };
        },
        .shared => {
            _ = discover.connect_or_start(&client, io, socket_path, .{
                .environ_map = &child_env,
                .server_path = server_path,
                .args = &.{ "--exit-when-empty", "--project", cwd },
                .diagnostics = &diagnostics,
            }) catch |err| {
                const detail = diagnostics.tail();
                if (detail.len > 0) return fail(err_out, "ymir: {s}\n", .{detail});
                return fail(
                    err_out,
                    "ymir: cannot connect to host at {s}: {t}\n",
                    .{ socket_path, err },
                );
            };
        },
    }
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const hello = try client.handshake(arena_state.allocator());
    const host = hello.host orelse return fail(
        err_out,
        "ymir: the server at {s} is not a host\n",
        .{socket_path},
    );
    // A host that another client started for another folder: the folder goes as `root`, and
    // the host registers it. Always pass `cwd` so a subfolder of a Git repo keeps its cwd.
    const project: ymir_client.wire.SessionCreateParams =
        if (discover.project_of(io, host.projects, cwd)) |found|
            .{ .project = try init.arena.allocator().dupe(u8, found.id), .cwd = cwd }
        else
            .{ .root = cwd, .cwd = cwd };
    const home = home_from_env(init.environ_map) orelse "";
    var app = App.init(gpa, project, cwd, home);
    defer app.deinit();
    app.clipboard = .system;
    const outcome = app.start(&client, arena_state.allocator(), launch) catch |err| {
        const message = if (err == error.Remote) client.last_error.message() else @errorName(err);
        return fail_start(err_out, message);
    };
    switch (outcome) {
        .ok => {},
        .unknown_model => |query| {
            try err_out.print("ymir: unknown model \"{s}\"\n", .{query});
            try err_out.flush();
            return 2;
        },
        .ambiguous_model => |amb| {
            try err_out.writeAll("ymir: ");
            try tui.model_match.format_ambiguous(err_out, amb.query, amb.matches);
            try err_out.flush();
            return 2;
        },
    }
    _ = arena_state.reset(.retain_capacity);

    const env_depth = tui.diff.depth_from_environment(
        init.environ_map.get("NO_COLOR"),
        init.environ_map.get("COLORTERM"),
        init.environ_map.get("TERM"),
        init.environ_map.get("TERM_PROGRAM"),
    );
    const depth = if (init.environ_map.get(tui.diff.DEPTH_SETTING)) |setting|
        tui.diff.depth_from_setting(setting) orelse env_depth
    else
        env_depth;
    const osc_status = tui.renderer.osc_status_enabled(
        init.environ_map.get("NO_COLOR"),
        init.environ_map.get("TERM"),
    );
    var renderer: Renderer = undefined;
    try renderer.init(gpa, io, 1, 1, .{ .depth = depth, .osc_status = osc_status });
    defer renderer.deinit();
    renderer.set_resume_token(init.environ_map.get(tui.renderer.OSC7577_ENV));
    try renderer.open_terminal(.{ .alternate_screen = false, .mouse = true });
    try open_log(io, socket_path);
    defer close_log();
    try renderer.probe();
    const external: ExternalEditor = .{
        .command = init.environ_map.get("VISUAL") orelse init.environ_map.get("EDITOR"),
        .folder = std.fs.path.dirname(socket_path) orelse return error.NoLogFolder,
        .environ_map = &child_env,
    };
    return switch (try app_loop(&renderer, &app, &client, &arena_state, external)) {
        .quit => if (app.link_try == 0) 0 else fail_link(err_out, &app),
        .start_failed => fail_start(err_out, app.notice()),
    };
}

/// The user quit while the host was lost: the line says how to go on with the session.
fn fail_link(err_out: *std.Io.Writer, app: *const App) std.Io.Writer.Error!u8 {
    if (app.session_len == 0) return fail(err_out, "ymir: the host is not connected\n", .{});
    return fail(
        err_out,
        "ymir: the host is not connected; continue with: ymir --session {s}\n",
        .{app.session()},
    );
}

fn fail_start(err_out: *std.Io.Writer, message: []const u8) std.Io.Writer.Error!u8 {
    if (std.mem.find(u8, message, "not a project folder") != null) {
        return fail(err_out, "ymir: {s}; run inside a project folder\n", .{message});
    }
    return fail(err_out, "ymir: {s}\n", .{message});
}

/// The log goes to `ymir-tui.log` next to the host's socket while the screen is up; a run
/// starts the file again. Only the owner reads and writes it, and a run writes at most
/// `LOG_BYTES_MAX` bytes.
fn open_log(io: std.Io, socket_path: []const u8) !void {
    const folder = std.fs.path.dirname(socket_path) orelse return error.NoLogFolder;
    // A new state folder does not have it yet.
    try std.Io.Dir.cwd().createDirPath(io, folder);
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

/// The window title, the notice of a change while the window has no focus, then the busy
/// progress: a turn that ends rings before its progress clears.
fn signal_terminal(renderer: *Renderer, app: *App) void {
    var buffer: [tui.renderer.TITLE_BYTES_MAX]u8 = undefined;
    renderer.title_set(app.window_title(&buffer));
    if (app.take_alert()) |alert| renderer.notify(app.alert_text(alert, &buffer));
    renderer.blocked_set(app.blocked_kind());
    renderer.progress_set(app.busy and app.link_try == 0);
}
fn draw_frame(
    screen: *tui.Screen,
    arena: std.mem.Allocator,
    renderer: *Renderer,
    app: *App,
    clock: ymir_client.ProviderUsage.Clock,
) !void {
    screen.images.io = renderer.io;
    screen.images.protocol = renderer.image_protocol;
    screen.images.cell = renderer.cell_pixels;
    screen.draw(
        arena,
        &renderer.terminal.?,
        app,
        &renderer.front,
        &renderer.back,
        renderer.clear_next,
        renderer.options.method,
        renderer.options.depth,
        @divFloor(clock.unix_ms, 1000),
        clock.elapsed_ms,
    ) catch |err| switch (err) {
        error.TerminalLost => renderer.input_ended = true,
        else => return err,
    };
}

/// The host is closing: one last frame shows the notice, then the loop ends.
fn leave(
    screen: *tui.Screen,
    arena: std.mem.Allocator,
    renderer: *Renderer,
    app: *App,
    client: *Client,
) !void {
    try draw_frame(screen, arena, renderer, app, ymir_client.ProviderUsage.Clock.read(client.io));
    if (renderer.input_ended) return;
    tui.Screen.finish(&renderer.terminal.?, renderer.front.rows) catch |err| switch (err) {
        error.TerminalLost => renderer.input_ended = true,
        else => return err,
    };
}

const LoopEnd = enum { quit, start_failed };

/// Ctrl+G: the program that edits the prompt, and the folder of the prompt file.
const ExternalEditor = struct {
    /// `$VISUAL`, else `$EDITOR`: a shell command, the file path is its last argument.
    command: ?[]const u8,
    /// The host's run folder, next to the log: only the owner reads it.
    folder: []const u8,
    /// Child process environment with `OSC7577_TOKEN` stripped.
    environ_map: *const std.process.Environ.Map,
};
const PROMPT_FILE_PREFIX = "ymir-tui-prompt-";

/// Ctrl+G: the prompt goes to a file, the editor gets the terminal, and the file it wrote
/// becomes the prompt. The wait has no timeout: the editor ends when the user ends it.
fn edit_externally(
    renderer: *Renderer,
    app: *App,
    io: std.Io,
    arena: std.mem.Allocator,
    external: ExternalEditor,
) !void {
    const command = external.command orelse return app.end_external_edit(.no_editor);
    var random: [8]u8 = undefined;
    io.random(&random);
    var path_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const path = try std.mem.print(&path_buffer, "{s}{c}" ++ PROMPT_FILE_PREFIX ++ "{x}.md", .{
        external.folder,
        std.fs.path.sep,
        &random,
    });
    const dir = std.Io.Dir.cwd();
    try dir.writeFile(io, .{
        .sub_path = path,
        .data = app.editor.text(),
        .flags = .{ .exclusive = true, .permissions = LOG_PERMISSIONS },
    });
    defer dir.deleteFile(io, path) catch |err| std.log.warn("prompt file: {t}", .{err});
    const argv: []const []const u8 = if (builtin.os.tag == .windows) blk: {
        const comspec = external.environ_map.get("ComSpec") orelse
            external.environ_map.get("COMSPEC") orelse "cmd.exe";
        const cmdline = try std.mem.concat(arena, u8, &.{ command, " \"", path, "\"" });
        break :blk &.{ comspec, "/c", cmdline };
    } else blk: {
        // `sh` splits the command as a shell does: `$VISUAL` may hold arguments.
        const script = try std.mem.concat(arena, u8, &.{ command, " \"$1\"" });
        break :blk &.{ "/bin/sh", "-c", script, "ymir-tui", path };
    };
    const term = run: {
        renderer.emit_resume(.@"suspend");
        tui.tty.restore();
        // The editor may draw anywhere: the next frame draws the whole screen.
        defer renderer.clear_next = true;
        defer renderer.emit_resume(.@"resume");
        defer if (!tui.tty.take_back()) std.log.warn("raw mode after the editor failed", .{});
        var child = std.process.spawn(io, .{
            .argv = argv,
            .environ_map = external.environ_map,
        }) catch |err| {
            std.log.warn("editor: {t}", .{err});
            break :run null;
        };
        tui.tty.ignore_interrupts();
        break :run child.wait(io) catch |err| {
            std.log.warn("editor: {t}", .{err});
            break :run null;
        };
    };
    const ok = if (term) |end| switch (end) {
        .exited => |code| code == 0,
        else => false,
    } else false;
    if (!ok) return app.end_external_edit(.failed);
    const limit: std.Io.Limit = .limited(App.PROMPT_BYTES_MAX + 2);
    const text = try dir.readFileAlloc(io, path, arena, limit);
    // An editor ends the file with a line break; the prompt does not.
    const trimmed = if (std.mem.endsWith(u8, text, "\r\n"))
        text[0 .. text.len - 2]
    else if (std.mem.endsWith(u8, text, "\n"))
        text[0 .. text.len - 1]
    else
        text;
    try app.end_external_edit(.{ .done = trimmed });
}

/// The wait after the first failed try to link to the host again; each next wait is twice as
/// long, up to the maximum. The tries have no limit: the user ends them with the quit keys.
const RECONNECT_DELAY_MS = 250;
const RECONNECT_DELAY_MS_MAX = 4000;

/// The link to the host.
const Link = union(enum) {
    up,
    /// The link ended: `tries` tries failed, the next one is at `at_ms`.
    lost: struct { tries: u32, at_ms: i64 },
};

fn clock_ms(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
}

/// `App.read_host` while the link is up; the end of the link starts the tries.
fn read_link(
    app: *App,
    client: *Client,
    arena: std.mem.Allocator,
    again: *bool,
    link: *Link,
) !bool {
    if (link.* != .up) return false;
    return app.read_host(client, arena, again) catch |err| switch (err) {
        error.Closed, error.NotConnected => {
            link.* = .{ .lost = .{ .tries = 0, .at_ms = clock_ms(client.io) } };
            app.link_try = 1;
            return true;
        },
        else => |rest| return rest,
    };
}

/// One try to link again, when its time came. True when the screen changed.
fn relink(app: *App, client: *Client, arena: std.mem.Allocator, link: *Link) !bool {
    const lost = switch (link.*) {
        .up => return false,
        .lost => |lost| lost,
    };
    const now_ms = clock_ms(client.io);
    if (now_ms < lost.at_ms) return false;
    if (client.reconnect(arena)) |_| {
        link.* = .up;
        try app.relinked(client);
        return true;
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => std.log.warn("reconnect: {t}", .{err}),
    }
    // A try that failed after the connect leaves no half-open link.
    client.close_link();
    const tries = lost.tries +| 1;
    const doublings: u5 = @intCast(@min(tries - 1, 4));
    const delay_ms = @min(@as(i64, RECONNECT_DELAY_MS) << doublings, RECONNECT_DELAY_MS_MAX);
    link.* = .{ .lost = .{ .tries = tries, .at_ms = now_ms + delay_ms } };
    app.link_try = tries +| 1;
    return true;
}

/// Draw on key, resize and host events. Ctrl+C or Ctrl+D on an empty prompt and the end of
/// the terminal exit the loop; so
/// do the failed load of the session the launch opened and the host when it closes.
fn app_loop(
    renderer: *Renderer,
    app: *App,
    client: *Client,
    arena_state: *std.heap.ArenaAllocator,
    external: ExternalEditor,
) !LoopEnd {
    var screen: tui.Screen = .{};
    defer screen.deinit(app.gpa);
    screen.images.start_run(renderer.io);
    const terminal = &renderer.terminal.?;
    var link: Link = .up;
    // The activity frame drawn last: a new tick of the running turn draws again.
    var drawn_tick: ?u64 = null;
    // Coalesce high-frequency streaming deltas to ~60 FPS while keeping input/idle frames instant.
    const STREAM_FRAME_INTERVAL_MS: i64 = 16;
    const ARENA_RETAIN_BYTES: usize = 4 << 20;
    var last_draw_ms: i64 = -STREAM_FRAME_INTERVAL_MS;
    var pending_redraw = false;
    while (!renderer.input_ended) {
        defer _ = arena_state.reset(.{ .retain_with_limit = ARENA_RETAIN_BYTES });
        const arena = arena_state.allocator();
        var again = false;
        const relinked = try relink(app, client, arena, &link);
        const changed = try read_link(app, client, arena, &again, &link) or relinked;
        if (app.host_closing) {
            try leave(&screen, arena, renderer, app, client);
            return .quit;
        }
        if (app.start_state == .failed) {
            finish_ignoring_loss(terminal, renderer.front.rows) catch |err| return err;
            return .start_failed;
        }
        const events = &renderer.event_list;
        if (renderer.take_stop()) renderer.stop();
        var had_input = false;
        const items = events.events.items;
        for (items, 0..) |item, index| {
            const hover_before = app.hover;
            const batch: App.Batch = if (index + 1 < items.len) switch (items[index + 1].data) {
                .key => .more_keys,
                else => .last,
            } else .last;
            const outcome = app.input(client, arena, item.data, events, batch) catch |err| failed: {
                app.report(client, err);
                break :failed .stay;
            };
            const is_noop_motion = item.data == .motion and std.meta.eql(hover_before, app.hover);
            if (!is_noop_motion) had_input = true;
            switch (outcome) {
                .stay => {},
                .quit => {
                    try finish_ignoring_loss(terminal, renderer.front.rows);
                    return .quit;
                },
                .edit_externally => try edit_externally(renderer, app, client.io, arena, external),
                .copy_reply, .copy_script => if (switch (outcome) {
                    .copy_script => app.last_script(),
                    else => app.last_reply(),
                }) |text| {
                    renderer.clipboard_set(text);
                    tui.renderer.clipboard_copy_wayland(
                        client.io,
                        arena,
                        external.environ_map,
                        text,
                    );
                },
            }
        }
        const redraw = changed or had_input or renderer.clear_next;
        events.clear();
        // A call may have queued events while it waited for its reply.
        const updated = try read_link(app, client, arena, &again, &link);
        if (app.host_closing) {
            try leave(&screen, arena, renderer, app, client);
            return .quit;
        }
        if (app.start_state == .failed) {
            try finish_ignoring_loss(terminal, renderer.front.rows);
            return .start_failed;
        }
        signal_terminal(renderer, app);
        const clock = ymir_client.ProviderUsage.Clock.read(client.io);
        const usage_changed = link == .up and try app.update_usage(client, clock);
        app.track_turn(clock.elapsed_ms);
        // No turn clock shows while the link is down.
        const turn_started_ms = if (link == .up) app.turn_started_ms else null;
        const turn_tick = if (turn_started_ms) |started_ms|
            tui.activity.tick(started_ms, clock.elapsed_ms)
        else
            null;
        const ticked = turn_tick != drawn_tick;
        const wants_draw = pending_redraw or redraw or updated or usage_changed or ticked;
        const elapsed_since_draw = clock.elapsed_ms - last_draw_ms;
        const immediate = had_input or renderer.clear_next or !app.busy or
            app.open_request() != null or elapsed_since_draw >= STREAM_FRAME_INTERVAL_MS;
        const defer_drain = again and !had_input and elapsed_since_draw < STREAM_FRAME_INTERVAL_MS;
        if (wants_draw and immediate and !defer_drain) {
            try draw_frame(&screen, arena, renderer, app, clock);
            if (renderer.input_ended) return .quit;
            renderer.clear_next = false;
            drawn_tick = turn_tick;
            last_draw_ms = clock.elapsed_ms;
            pending_redraw = false;
        } else if (wants_draw) {
            pending_redraw = true;
        }
        var handles: [1]u32 = undefined;
        const ready: []const u32 = if (client.wait_handle()) |handle| ready: {
            handles[0] = handle;
            break :ready &handles;
        } else &.{};
        // While the link is down nothing moves the times of the usage: an old one would end
        // each wait at once.
        const usage_delay = if (link == .up and app.session_len > 0)
            app.status.usage.wait_ms(clock)
        else
            null;
        // A reply of `open` that does not come ends at its deadline.
        const reply_delay = switch (link) {
            .up => client.async_wait_ms(),
            .lost => |lost| std.math.lossyCast(u32, @max(0, lost.at_ms - clock_ms(client.io))),
        };
        const link_delay = if (reply_delay) |reply_ms|
            @min(reply_ms, usage_delay orelse reply_ms)
        else
            usage_delay;
        // The tick of a running turn wakes the loop; it stops when the turn completes.
        const tick_delay = if (turn_started_ms) |started_ms|
            tui.activity.wait_ms(started_ms, clock.elapsed_ms)
        else
            null;
        var delay: ?u32 = if (tick_delay) |tick_ms|
            @min(tick_ms, link_delay orelse tick_ms)
        else
            link_delay;
        if (pending_redraw) {
            const rem: u32 = @intCast(@max(0, STREAM_FRAME_INTERVAL_MS - elapsed_since_draw));
            delay = if (delay) |d| @min(d, rem) else rem;
        }
        _ = try renderer.wait(if (again) 0 else delay, ready);
    }
    return .quit;
}
fn finish_ignoring_loss(terminal: *tui.tty.Tty, rows: u16) tui.tty.Error!void {
    tui.Screen.finish(terminal, rows) catch |err| switch (err) {
        error.TerminalLost => {},
        else => return err,
    };
}

/// Print the events until Ctrl+C or q.
fn inspect_events(gpa: std.mem.Allocator, io: std.Io) !void {
    var terminal: tui.tty.Tty = undefined;
    try terminal.open(.{});
    defer terminal.close();
    var parser = tui.input.Parser.init();
    defer parser.deinit(gpa);
    var events: tui.event.EventList = .empty;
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
        const ready = terminal.wait(timeout_ms, &.{}) catch |err| switch (err) {
            error.TerminalLost => return,
            else => return err,
        };
        if (ready.hangup) return;
        const woke_ms = std.Io.Timestamp.now(io, .awake).toMilliseconds();
        if (ready.input) {
            // The terminal is gone: nothing more comes.
            const count = (try terminal.read(&read_buffer)) orelse return;
            try parser.feed(gpa, read_buffer[0..count], woke_ms, &events);
        }
        if (ready.resize) append_size(gpa, &terminal, &events) catch |err| switch (err) {
            error.TerminalLost => return,
            else => return err,
        };
        try parser.flush(gpa, woke_ms, &events);
        for (parser.take_replies()) |reply| {
            var w: std.Io.Writer = .fixed(&line_buffer);
            try write_reply(&w, reply);
            try w.writeAll("\r\n");
            terminal.write(w.buffered()) catch |err| switch (err) {
                error.TerminalLost => return,
                else => return err,
            };
        }
        var quit = false;
        for (events.events.items, 0..) |item, index| {
            var w: std.Io.Writer = .fixed(&line_buffer);
            events.describe(@intCast(index), &w) catch {};
            terminal.write(w.buffered()) catch |err| switch (err) {
                error.TerminalLost => return,
                else => return err,
            };
            terminal.write("\r\n") catch |err| switch (err) {
                error.TerminalLost => return,
                else => return err,
            };
            if (is_quit(item.data)) quit = true;
        }
        events.clear();
        terminal.flush() catch |err| switch (err) {
            error.TerminalLost => return,
            else => return err,
        };
        if (quit) return;
    }
}

fn append_size(gpa: std.mem.Allocator, terminal: *tui.tty.Tty, events: *tui.event.EventList) !void {
    const size = try terminal.size();
    try events.append(gpa, .{ .resize = .{ .width = @floatFromInt(size.columns), .height = @floatFromInt(size.rows) } });
}

fn is_quit(data: tui.event.Data) bool {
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
        .kitty_graphics => |supported| try w.print("reply kitty_graphics {}", .{supported}),
        .terminal => |terminal| try w.print("reply terminal {t}", .{terminal}),
        .kitty_keyboard => |flags| try w.print("reply kitty_keyboard flags {d}", .{flags}),
        .cursor_position => |position| try w.print("reply cursor_position {d},{d}", .{ position.row, position.column }),
    }
}
