//! Build and restart ymir on REV (default `main`) on macOS, Linux and Windows:
//!   `zig build restart [-Dui=none|tui|gui|both] [-Dbuild_only] [-Drebuild]`
//!   `                  [-Drestart_out=DIR] [-Drestart_jobs=N] [-Dstate=DIR] [-- REV]`
//!   `zig build stop [-Dstate=DIR]`
//!
//!   restart [--zig ZIG] [--ui none|tui|gui|both] [--out DIR] [--jobs N] [--state DIR]
//!           [--build-only | --stop-only | --apply-out DIR --release NAME [--gui-release NAME]]
//!           [--rebuild] [--launch-cwd DIR] [REV]
//!
//! Run it from any checkout or worktree of the repository. By default it resolves `main` (falling
//! back to `HEAD` only when no `main` ref exists) and uses `--ui tui`.
//! - `none`: builds and restarts only `ymir-server` (`DIR/release-SHA`, `DIR/current`).
//! - `tui`: builds `ymir-server` + `ymir` (POSIX TUI) into `DIR/release-SHA` (`DIR/current`).
//! - `gui`: builds `ymir-server` (`DIR/release-SHA`) and `ymir-gui` (`DIR/gui-release-SHA`,
//!   `DIR/gui-current`) with `-Dui=gui` (no TUI compiled).
//! - `both`: builds `ymir-server` + `ymir` (`DIR/release-SHA`) and `ymir-gui`
//!   (`DIR/gui-release-SHA`, `DIR/gui-current`) with `-Dui=both`.
//!
//! With `--build-only`, it updates `DIR/current` (and `DIR/gui-current` for `gui`/`both`) and
//! exits without touching any running host or GUI.
//! With `--stop-only`, it cleanly stops the running host and connected clients for the state
//! folder and exits.
//! Without either flag, it hands off stop -> point pointers -> start host -> relaunch an installed
//! `ymir-gui` if found beside the server or in `DIR/gui-current` to a detached `--apply-out` child
//! of this same binary, so restarting from inside ymir survives the old host closing on macOS,
//! Linux and Windows with no shell script.
//! Exit 0 on success, 1 on failure, 2 on usage error.
const std = @import("std");
const builtin = @import("builtin");
const common = @import("common.zig");
const ymir_client = @import("ymir_client");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Client = ymir_client.Client;
const discover = ymir_client.discover;
const host_pipe = ymir_client.host_pipe;

const USAGE =
    "usage: restart [--zig ZIG] [--ui none|tui|gui|both] [--out DIR] [--jobs N] " ++
    "[--state DIR] [--build-only | --stop-only] [--rebuild] [REV]\n";
const GIT_SECONDS_MAX = 600;
const CURRENT = "current";
const GUI_CURRENT = "gui-current";
const YMIR_NAME = "ymir";
const INSTALLED_GUI_NAME = if (builtin.os.tag == .windows) "ymir-gui.exe" else "ymir-gui";
const SERVER_NAME = discover.SERVER_NAME;
const STOP_POLL_MS: u32 = 50;
const STOP_TIMEOUT_MS: u32 = 30_000;
const STOP_POLL_MAX: u32 = STOP_TIMEOUT_MS / STOP_POLL_MS;
const HANDSHAKE_TIMEOUT_MS: u32 = 5_000;
const APPLY_CHUNK_BYTES: usize = 4096;
const APPLY_READS_MAX: u32 = 4096;
/// The GUI's stderr in the state folder: an error return from its main writes the error name
/// and trace there. The run before it is in `gui.log.1`.
const GUI_LOG_NAME = "gui.log";
const GUI_LOG_PREVIOUS_NAME = "gui.log.1";
/// `gui.log.1` keeps at most this tail of the last run: the end holds the cause of an exit.
const GUI_LOG_BYTES_MAX: u32 = 1 << 20;

const Mode = enum {
    restart,
    build_only,
    stop_only,
    apply,
};

const UiMode = enum {
    none,
    tui,
    gui,
    both,

    fn has_tui(self: UiMode) bool {
        return switch (self) {
            .tui, .both => true,
            .none, .gui => false,
        };
    }

    fn has_gui(self: UiMode) bool {
        return switch (self) {
            .gui, .both => true,
            .none, .tui => false,
        };
    }
};

const Options = struct {
    mode: Mode = .restart,
    ui: UiMode = .tui,
    zig: []const u8 = "",
    out: []const u8 = "",
    jobs: u16 = 2,
    state: []const u8 = "",
    release_name: []const u8 = "",
    gui_release_name: []const u8 = "",
    launch_cwd: []const u8 = "",
    rebuild: bool = false,
    rev: ?[]const u8 = null,
};

fn parse_options(args: []const []const u8) error{Usage}!Options {
    var o: Options = .{};
    const Flag = enum {
        @"--zig",
        @"--ui",
        @"--out",
        @"--jobs",
        @"--state",
        @"--build-only",
        @"--stop-only",
        @"--rebuild",
        @"--apply-out",
        @"--release",
        @"--gui-release",
        @"--launch-cwd",
    };
    var mode_set = false;
    var ui_set = false;
    var i: usize = 1;
    while (i < args.len) {
        const arg = args[i];
        if (!std.mem.startsWith(u8, arg, "-")) {
            if (o.rev != null or arg.len == 0) return error.Usage;
            o.rev = arg;
            i += 1;
            continue;
        }
        const flag = std.meta.stringToEnum(Flag, arg) orelse return error.Usage;
        switch (flag) {
            .@"--build-only" => {
                if (mode_set) return error.Usage;
                o.mode = .build_only;
                mode_set = true;
                i += 1;
            },
            .@"--stop-only" => {
                if (mode_set) return error.Usage;
                o.mode = .stop_only;
                mode_set = true;
                i += 1;
            },
            .@"--rebuild" => {
                o.rebuild = true;
                i += 1;
            },
            .@"--zig",
            .@"--ui",
            .@"--out",
            .@"--jobs",
            .@"--state",
            .@"--apply-out",
            .@"--release",
            .@"--gui-release",
            .@"--launch-cwd",
            => {
                if (i + 1 >= args.len) return error.Usage;
                const value = args[i + 1];
                switch (flag) {
                    .@"--zig" => o.zig = value,
                    .@"--ui" => {
                        o.ui = std.meta.stringToEnum(UiMode, value) orelse return error.Usage;
                        ui_set = true;
                    },
                    .@"--out" => o.out = value,
                    .@"--jobs" => {
                        o.jobs = std.fmt.parseInt(u16, value, 10) catch return error.Usage;
                        if (o.jobs == 0) return error.Usage;
                    },
                    .@"--state" => o.state = value,
                    .@"--apply-out" => {
                        if (mode_set) return error.Usage;
                        o.mode = .apply;
                        o.out = value;
                        mode_set = true;
                    },
                    .@"--release" => o.release_name = value,
                    .@"--gui-release" => o.gui_release_name = value,
                    .@"--launch-cwd" => o.launch_cwd = value,
                    .@"--build-only", .@"--stop-only", .@"--rebuild" => unreachable,
                }
                i += 2;
            },
        }
    }
    switch (o.mode) {
        .restart, .build_only => {
            if (o.zig.len == 0 or o.gui_release_name.len > 0) return error.Usage;
        },
        .stop_only => {
            if (o.rev != null or o.rebuild or ui_set or o.gui_release_name.len > 0) {
                return error.Usage;
            }
        },
        .apply => {
            if (o.out.len == 0 or o.release_name.len == 0 or o.state.len == 0 or o.rev != null) {
                return error.Usage;
            }
        },
    }
    return o;
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var out_buffer: [4096]u8 = undefined;
    var err_buffer: [1024]u8 = undefined;
    var out_file = Io.File.stdout().writer(io, &out_buffer);
    var err_file = Io.File.stderr().writer(io, &err_buffer);
    const output: common.Output = .{ .out = &out_file.interface, .err = &err_file.interface };

    const options = parse_options(args) catch {
        try output.print_err(USAGE, .{});
        return 2;
    };
    return run_mode(arena, io, output, init.environ_map, options) catch |err| switch (err) {
        error.Fatal => 1,
        else => |e| return e,
    };
}

const RestartError = error{ Fatal, OutOfMemory } || Io.Writer.Error;

fn fatal(output: common.Output, comptime format: []const u8, args: anytype) RestartError {
    output.print_err("restart: " ++ format ++ "\n", args) catch |err| switch (err) {
        error.WriteFailed => return error.Fatal,
    };
    return error.Fatal;
}

/// Writes a status line, ignoring BrokenPipe/write errors when a detached apply child's parent
/// closed during host/GUI shutdown.
fn say(
    output: common.Output,
    detached: bool,
    comptime format: []const u8,
    args: anytype,
) RestartError!void {
    output.print("restart: " ++ format ++ "\n", args) catch |err| {
        if (detached) return;
        return err;
    };
}

fn run_mode(
    arena: Allocator,
    io: Io,
    output: common.Output,
    environ: *const std.process.Environ.Map,
    options: Options,
) RestartError!u8 {
    return switch (options.mode) {
        .stop_only => run_stop_only(arena, io, output, environ, options),
        .apply => run_apply(arena, io, output, environ, options),
        .build_only, .restart => run_build_and_maybe_restart(arena, io, output, environ, options),
    };
}

fn run_stop_only(
    arena: Allocator,
    io: Io,
    output: common.Output,
    environ: *const std.process.Environ.Map,
    options: Options,
) RestartError!u8 {
    const state_dir = try resolve_state_dir(arena, output, environ, options.state);
    const outcome = try stop_running_host(arena, io, output, state_dir, false);
    switch (outcome) {
        .not_running => try say(output, false, "no host running for {s}", .{state_dir}),
        .stopped_clean => try say(
            output,
            false,
            "stopped host and connected clients ({s})",
            .{state_dir},
        ),
        .stopped_legacy => try say(
            output,
            false,
            "stopped host via verified PID ({s})",
            .{state_dir},
        ),
    }
    return 0;
}

fn run_build_and_maybe_restart(
    arena: Allocator,
    io: Io,
    output: common.Output,
    environ: *const std.process.Environ.Map,
    options: Options,
) RestartError!u8 {
    const cwd = Io.Dir.cwd();
    const repo = try git_text(arena, io, output, &.{ "git", "rev-parse", "--show-toplevel" });
    const commit = try resolve_commit(arena, io, output, repo, options.rev);
    if (commit.len < 8) return fatal(output, "resolved commit is too short: {s}", .{commit});
    const sha = commit[0..8];
    const out = if (options.out.len > 0) options.out else blk: {
        const cache = try common.user_cache_dir(arena, environ) orelse
            return fatal(output, "no user cache folder: set HOME (LOCALAPPDATA on Windows)", .{});
        break :blk try common.join(arena, &.{ cache, "ymir-gate" });
    };
    cwd.createDirPath(io, out) catch |err| return fatal(output, "{s}: {t}", .{ out, err });

    const release_name = try arena.print("release-{s}", .{sha});
    const release = try common.join(arena, &.{ out, release_name });
    const want_gui = options.ui.has_gui();
    const gui_release_name = if (want_gui) try arena.print("gui-release-{s}", .{sha}) else "";
    const gui_release = if (want_gui) try common.join(arena, &.{ out, gui_release_name }) else "";

    const have_release = !options.rebuild and release_complete(io, release, options.ui);
    const have_gui = !want_gui or (!options.rebuild and gui_release_complete(io, gui_release));
    if (have_release) try say(output, false, "reusing {s}", .{release});
    if (want_gui and have_gui) try say(output, false, "reusing {s}", .{gui_release});
    if (!have_release or !have_gui) {
        try build_releases(arena, io, output, environ, options, .{
            .repo = repo,
            .commit = commit,
            .out = out,
            .release_name = release_name,
            .release = release,
            .gui_release_name = gui_release_name,
            .gui_release = gui_release,
            .need_server = !have_release,
            .need_gui = !have_gui,
        });
    }

    if (options.mode == .build_only) {
        try point_pointer(arena, io, output, out, CURRENT, release_name);
        try say(output, false, "current -> {s}/{s}", .{ out, release_name });
        if (want_gui) {
            try point_pointer(arena, io, output, out, GUI_CURRENT, gui_release_name);
            try say(output, false, "gui-current -> {s}/{s}", .{ out, gui_release_name });
        }
        return 0;
    }

    const state_dir = try resolve_state_dir(arena, output, environ, options.state);
    return launch_detached_apply(arena, io, output, environ, .{
        .out = out,
        .release_name = release_name,
        .gui_release_name = gui_release_name,
        .state_dir = state_dir,
        .launch_cwd = repo,
        .ui = options.ui,
    });
}

/// Runs in a detached process group so stopping an old host/GUI that owns the caller's terminal
/// or runner cannot abort the restart mid-flight.
fn run_apply(
    arena: Allocator,
    io: Io,
    output: common.Output,
    environ: *const std.process.Environ.Map,
    options: Options,
) RestartError!u8 {
    ignore_hangup_and_pipe();

    const outcome = try stop_running_host(arena, io, output, options.state, true);
    switch (outcome) {
        .not_running => try say(output, true, "no previous host running ({s})", .{options.state}),
        .stopped_clean => try say(
            output,
            true,
            "stopped previous host and clients ({s})",
            .{options.state},
        ),
        .stopped_legacy => try say(
            output,
            true,
            "stopped previous host via PID fallback ({s})",
            .{options.state},
        ),
    }

    // Point `current` (and `gui-current`) after stopping old binaries so Windows does not reject
    // replacing locked .exe files inside `OUT/current`.
    try point_pointer(arena, io, output, options.out, CURRENT, options.release_name);
    const current_dir = try common.join(arena, &.{ options.out, CURRENT });
    try say(output, true, "current -> {s}/{s}", .{ options.out, options.release_name });
    if (options.gui_release_name.len > 0) {
        try point_pointer(arena, io, output, options.out, GUI_CURRENT, options.gui_release_name);
        try say(output, true, "gui-current -> {s}/{s}", .{ options.out, options.gui_release_name });
    }

    const server_bin = try common.join(arena, &.{ current_dir, SERVER_NAME });
    const cwd = Io.Dir.cwd();
    cwd.access(io, server_bin, .{}) catch |err|
        return fatal(output, "{s}: {t}", .{ server_bin, err });

    cwd.createDirPath(io, options.state) catch |err|
        return fatal(output, "{s}: {t}", .{ options.state, err });

    var child_env = try environ.clone(arena);
    _ = child_env.swapRemove("ZIG_LOCAL_CACHE_DIR");
    _ = child_env.swapRemove("ZIG_PROGRESS");
    try child_env.put(discover.STATE_ENV, options.state);

    var diag: discover.StartDiagnostics = .{};
    const host = discover.start_host(io, .{
        .server_path = server_bin,
        .args = &.{ "--state", options.state },
        .environ_map = &child_env,
        .cwd = options.state,
        .diagnostics = &diag,
    }) catch |err| {
        const tail = diag.tail();
        if (tail.len > 0) return fatal(output, "host failed to start ({t}): {s}", .{ err, tail });
        return fatal(output, "host failed to start: {t}", .{err});
    };
    try say(output, true, "host ready ({s})", .{host.socket_path()});

    if (options.ui == .none) {
        try say(output, true, "server restarted (-Dui=none)", .{});
    } else if (try find_installed_gui(arena, io, options.out, current_dir)) |gui_bin| {
        const launch_cwd = if (options.launch_cwd.len > 0) options.launch_cwd else options.state;
        try spawn_gui_detached(arena, io, output, .{
            .gui_bin = gui_bin,
            .launch_cwd = launch_cwd,
            .state = options.state,
            .environ = &child_env,
        });
        try say(output, true, "started {s}", .{gui_bin});
    } else {
        try say(
            output,
            true,
            "no installed {s} beside server; server restarted",
            .{INSTALLED_GUI_NAME},
        );
    }
    return 0;
}

const ApplyArgs = struct {
    out: []const u8,
    release_name: []const u8,
    gui_release_name: []const u8,
    state_dir: []const u8,
    launch_cwd: []const u8,
    ui: UiMode,
};

fn launch_detached_apply(
    arena: Allocator,
    io: Io,
    output: common.Output,
    environ: *const std.process.Environ.Map,
    apply: ApplyArgs,
) RestartError!u8 {
    const self_exe = std.process.executablePathAlloc(io, arena) catch |err|
        return fatal(output, "cannot locate restart binary: {t}", .{err});
    var argv_buf: [13][]const u8 = undefined;
    var argc: usize = 0;
    const base = [_][]const u8{
        self_exe,
        "--apply-out",
        apply.out,
        "--release",
        apply.release_name,
        "--state",
        apply.state_dir,
        "--launch-cwd",
        apply.launch_cwd,
        "--ui",
        @tagName(apply.ui),
    };
    @memcpy(argv_buf[0..base.len], &base);
    argc = base.len;
    if (apply.gui_release_name.len > 0) {
        argv_buf[argc] = "--gui-release";
        argv_buf[argc + 1] = apply.gui_release_name;
        argc += 2;
    }
    var child = std.process.spawn(io, .{
        .argv = argv_buf[0..argc],
        .environ_map = environ,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = if (builtin.os.tag == .windows) null else 0,
    }) catch |err| return fatal(output, "cannot spawn detached restart helper: {t}", .{err});

    // Forward status and error lines from the detached helper while we remain alive.
    var err_task = io.concurrent(forward_stream, .{ io, child.stderr.?, output.err }) catch null;
    forward_stream(io, child.stdout.?, output.out);
    child.stdout.?.close(io);
    child.stdout = null;
    if (err_task) |*task| task.await(io) else forward_stream(io, child.stderr.?, output.err);
    child.stderr.?.close(io);
    child.stderr = null;

    const term = child.wait(io) catch |err|
        return fatal(output, "restart helper wait failed: {t}", .{err});
    return switch (term) {
        .exited => |code| code,
        else => fatal(output, "restart helper ended abnormally: {any}", .{term}),
    };
}

fn forward_stream(io: Io, file: Io.File, writer: *Io.Writer) void {
    var buffer: [APPLY_CHUNK_BYTES]u8 = undefined;
    for (0..APPLY_READS_MAX) |_| {
        const count = file.readStreaming(io, &.{&buffer}) catch return;
        if (count == 0) return;
        writer.writeAll(buffer[0..count]) catch return;
        writer.flush() catch return;
    }
}

fn ignore_hangup_and_pipe() void {
    if (builtin.os.tag == .windows) return;
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.HUP, &action, null);
    std.posix.sigaction(.PIPE, &action, null);
}

const GuiLaunch = struct {
    gui_bin: []const u8,
    launch_cwd: []const u8,
    state: []const u8,
    environ: *const std.process.Environ.Map,
};

fn spawn_gui_detached(
    arena: Allocator,
    io: Io,
    output: common.Output,
    launch: GuiLaunch,
) RestartError!void {
    var state = Io.Dir.cwd().openDir(io, launch.state, .{}) catch |err|
        return fatal(output, "{s}: {t}", .{ launch.state, err });
    defer state.close(io);
    const log = open_gui_log(arena, io, state) catch |err|
        return fatal(output, "{s}/{s}: {t}", .{ launch.state, GUI_LOG_NAME, err });
    defer log.close(io);
    const hidden: StdHandlesHidden = .hide();
    defer hidden.restore();
    _ = std.process.spawn(io, .{
        .argv = &.{launch.gui_bin},
        .cwd = .{ .path = launch.launch_cwd },
        .environ_map = launch.environ,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .{ .file = log },
        .pgid = if (builtin.os.tag == .windows) null else 0,
    }) catch |err| return fatal(output, "cannot start GUI {s}: {t}", .{ launch.gui_bin, err });
}

const GuiLogError = Io.File.OpenError || Io.File.LengthError || Io.File.ReadPositionalError ||
    Io.Dir.RenameError || Io.File.Writer.Error || Allocator.Error;

/// Opens an empty `gui.log` for a new GUI run. The last run's log becomes `gui.log.1`, cut to its
/// last `GUI_LOG_BYTES_MAX` bytes, so the logs of ended runs stay bounded.
fn open_gui_log(arena: Allocator, io: Io, state: Io.Dir) GuiLogError!Io.File {
    try rotate_gui_log(arena, io, state);
    return state.createFile(io, GUI_LOG_NAME, .{ .truncate = true });
}

fn rotate_gui_log(arena: Allocator, io: Io, state: Io.Dir) GuiLogError!void {
    const last = state.openFile(io, GUI_LOG_NAME, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => |other| return other,
    };
    const size = last.length(io) catch |err| {
        last.close(io);
        return err;
    };
    if (size <= GUI_LOG_BYTES_MAX) {
        // Closed first: Windows refuses to rename an open file.
        last.close(io);
        return state.rename(GUI_LOG_NAME, state, GUI_LOG_PREVIOUS_NAME, io);
    }
    defer last.close(io);
    const tail = try arena.alloc(u8, GUI_LOG_BYTES_MAX);
    const count = try last.readPositionalAll(io, tail, size - GUI_LOG_BYTES_MAX);
    const previous = try state.createFile(io, GUI_LOG_PREVIOUS_NAME, .{ .truncate = true });
    defer previous.close(io);
    try previous.writeStreamingAll(io, tail[0..count]);
}

const StopOutcome = enum {
    not_running,
    stopped_clean,
    stopped_legacy,
};

fn stop_running_host(
    arena: Allocator,
    io: Io,
    output: common.Output,
    state_dir: []const u8,
    detached: bool,
) RestartError!StopOutcome {
    const sep = if (builtin.os.tag == .windows) "\\" else "/";
    const socket_path = try arena.print("{s}{s}run{s}host{s}server.sock", .{
        state_dir, sep, sep, sep,
    });
    if (builtin.os.tag != .windows) {
        Io.Dir.cwd().access(io, socket_path, .{}) catch |err| switch (err) {
            error.FileNotFound => return .not_running,
            else => {},
        };
    }
    var client: Client = try .init(arena, io, .{
        .name = "ymir-restart",
        .timeout_ms = HANDSHAKE_TIMEOUT_MS,
    });
    defer client.deinit();

    client.connect(socket_path) catch |err| switch (err) {
        error.FileNotFound, error.ConnectionRefused => return .not_running,
        else => return fatal(output, "cannot connect to host at {s}: {t}", .{ socket_path, err }),
    };

    const verified_pid = connected_peer_pid(&client);
    const handshake_ok = blk: {
        client.deadline = discover.timeout_of(io, HANDSHAKE_TIMEOUT_MS);
        defer client.deadline = null;
        _ = client.handshake(arena) catch break :blk false;
        break :blk true;
    };

    var clean = false;
    if (handshake_ok and client.served.contains(.@"x-ymir/host/shutdown")) {
        client.deadline = discover.timeout_of(io, HANDSHAKE_TIMEOUT_MS);
        defer client.deadline = null;
        if (client.call(arena, .@"x-ymir/host/shutdown", .{ .close_clients = true })) |_| {
            client.close_link();
            clean = true;
        } else |err| {
            try say(
                output,
                detached,
                "x-ymir/host/shutdown failed ({t}); falling back to verified PID",
                .{err},
            );
            if (!try stop_by_verified_pid(io, output, &client, socket_path, verified_pid)) {
                return .not_running;
            }
        }
    } else {
        if (!try stop_by_verified_pid(io, output, &client, socket_path, verified_pid)) {
            return .not_running;
        }
    }

    try wait_host_gone(io, output, &client, socket_path, verified_pid);
    return if (clean) .stopped_clean else .stopped_legacy;
}

const PeerPid = if (builtin.os.tag == .windows) u32 else std.posix.pid_t;

fn connected_peer_pid(client: *const Client) ?PeerPid {
    if (builtin.os.tag == .windows) {
        const pipe = client.pipe orelse return null;
        return host_pipe.server_pid(pipe);
    }
    const fd = client.socket_handle() orelse return null;
    return posix_peer_pid(fd);
}

fn stop_by_verified_pid(
    io: Io,
    output: common.Output,
    client: *Client,
    socket_path: []const u8,
    expected_pid: ?PeerPid,
) RestartError!bool {
    const pid = expected_pid orelse
        return fatal(output, "cannot determine peer PID for {s}", .{socket_path});
    if (pid <= 1) return fatal(output, "refusing invalid host PID {d}", .{pid});

    if (builtin.os.tag == .windows) {
        var process = host_pipe.Process.open(pid) orelse return false;
        defer process.close();
        client.connect(socket_path) catch |err| switch (err) {
            error.FileNotFound, error.ConnectionRefused => return false,
            else => return fatal(output, "cannot re-verify host pipe: {t}", .{err}),
        };
        if (connected_peer_pid(client) != pid) return false;
        client.close_link();
        if (!process.stop(STOP_TIMEOUT_MS)) {
            return fatal(output, "the old host (pid {d}) did not stop in time", .{pid});
        }
        return true;
    }

    // Reconnect to ensure the PID still owns the listening socket before signaling it.
    client.connect(socket_path) catch |err| switch (err) {
        error.FileNotFound, error.ConnectionRefused => return false,
        else => return fatal(output, "cannot re-verify host socket: {t}", .{err}),
    };
    const fresh_fd = client.socket_handle() orelse return false;
    if (posix_peer_pid(fresh_fd) != pid) return false;
    std.posix.kill(pid, .TERM) catch |err| switch (err) {
        error.ProcessNotFound => return false,
        else => return fatal(output, "cannot signal old host (pid {d}): {t}", .{ pid, err }),
    };
    var pfd = [1]std.c.pollfd{.{ .fd = fresh_fd, .events = std.c.POLL.IN, .revents = 0 }};
    _ = std.c.poll(&pfd, 1, @intCast(STOP_TIMEOUT_MS));
    client.close_link();
    _ = io;
    return true;
}

fn wait_host_gone(
    io: Io,
    output: common.Output,
    client: *Client,
    socket_path: []const u8,
    old_pid: ?PeerPid,
) RestartError!void {
    for (0..STOP_POLL_MAX) |_| {
        client.connect(socket_path) catch |err| switch (err) {
            error.FileNotFound, error.ConnectionRefused => return,
            else => {},
        };
        if (old_pid) |pid| {
            if (connected_peer_pid(client)) |current_pid| {
                if (current_pid != pid) {
                    client.close_link();
                    return;
                }
            }
        }
        client.close_link();
        io.sleep(.fromMilliseconds(STOP_POLL_MS), .awake) catch |err| switch (err) {
            error.Canceled => return fatal(output, "interrupted waiting for old host to stop", .{}),
        };
    }
    return fatal(output, "the old host at {s} still runs after {d} s", .{
        socket_path,
        STOP_TIMEOUT_MS / 1000,
    });
}

fn posix_peer_pid(fd: Io.net.Socket.Handle) ?std.posix.pid_t {
    switch (builtin.os.tag) {
        .macos => {
            const sol_local = 0;
            const local_peerpid = 2;
            var pid: std.posix.pid_t = 0;
            var size: std.c.socklen_t = @sizeOf(@TypeOf(pid));
            if (std.c.getsockopt(fd, sol_local, local_peerpid, &pid, &size) != 0) return null;
            return if (size == @sizeOf(@TypeOf(pid))) pid else null;
        },
        .linux => {
            const Cred = extern struct { pid: std.posix.pid_t, uid: u32, gid: u32 };
            var cred: Cred = undefined;
            var size: std.c.socklen_t = @sizeOf(Cred);
            if (std.c.getsockopt(fd, std.c.SOL.SOCKET, std.os.linux.SO.PEERCRED, &cred, &size) != 0)
                return null;
            return if (size == @sizeOf(Cred)) cred.pid else null;
        },
        else => return null,
    }
}

fn resolve_state_dir(
    arena: Allocator,
    output: common.Output,
    environ: *const std.process.Environ.Map,
    override: []const u8,
) RestartError![]const u8 {
    if (override.len > 0) return override;
    if (environ.get(discover.STATE_ENV)) |env_state| {
        if (env_state.len > 0) return env_state;
    }
    if (builtin.os.tag == .windows) {
        const local = environ.get("LOCALAPPDATA") orelse
            return fatal(output, "no state folder: set LOCALAPPDATA or YMIR_STATE_DIR", .{});
        if (local.len == 0)
            return fatal(output, "no state folder: set LOCALAPPDATA or YMIR_STATE_DIR", .{});
        return try arena.print("{s}\\ymir", .{local});
    }
    const home = environ.get("HOME") orelse
        return fatal(output, "no state folder: set HOME or YMIR_STATE_DIR", .{});
    if (home.len == 0) return fatal(output, "no state folder: set HOME or YMIR_STATE_DIR", .{});
    return try arena.print("{s}/.ymir", .{home});
}

fn git_text(
    arena: Allocator,
    io: Io,
    output: common.Output,
    argv: []const []const u8,
) RestartError![]const u8 {
    const r = try common.run(arena, io, argv, .{ .timeout_seconds = GIT_SECONDS_MAX });
    if (!r.ok()) return fatal(output, "{s}\n{s}", .{ r.failure orelse "git failed", r.stderr });
    return std.mem.trim(u8, r.stdout, " \t\r\n");
}

fn resolve_commit(
    arena: Allocator,
    io: Io,
    output: common.Output,
    repo: []const u8,
    explicit_rev: ?[]const u8,
) RestartError![]const u8 {
    if (explicit_rev) |rev| {
        const spec = try arena.print("{s}^{{commit}}", .{rev});
        return git_text(arena, io, output, &.{ "git", "-C", repo, "rev-parse", "--verify", spec });
    }
    const main_res = try common.run(
        arena,
        io,
        &.{ "git", "-C", repo, "rev-parse", "--verify", "main^{commit}" },
        .{ .timeout_seconds = GIT_SECONDS_MAX },
    );
    if (main_res.ok()) return std.mem.trim(u8, main_res.stdout, " \t\r\n");
    return git_text(
        arena,
        io,
        output,
        &.{ "git", "-C", repo, "rev-parse", "--verify", "HEAD^{commit}" },
    );
}

fn release_complete(io: Io, release_dir: []const u8, ui: UiMode) bool {
    var dir = Io.Dir.cwd().openDir(io, release_dir, .{}) catch return false;
    defer dir.close(io);
    dir.access(io, SERVER_NAME, .{}) catch return false;
    if (builtin.os.tag != .windows and ui.has_tui()) {
        dir.access(io, YMIR_NAME, .{}) catch return false;
    }
    return true;
}

fn gui_release_complete(io: Io, release_dir: []const u8) bool {
    var dir = Io.Dir.cwd().openDir(io, release_dir, .{}) catch return false;
    defer dir.close(io);
    dir.access(io, INSTALLED_GUI_NAME, .{}) catch return false;
    return true;
}

/// Returns the path of an installed `ymir-gui` beside the server (`current_dir/ymir-gui`) or in
/// `out_dir/gui-current/ymir-gui`, or null when no GUI binary is installed there.
fn find_installed_gui(
    arena: Allocator,
    io: Io,
    out_dir: []const u8,
    current_dir: []const u8,
) Allocator.Error!?[]const u8 {
    const cwd = Io.Dir.cwd();
    const beside = try common.join(arena, &.{ current_dir, INSTALLED_GUI_NAME });
    if (cwd.access(io, beside, .{})) |_| return beside else |_| {}
    const gui_current = try common.join(arena, &.{ out_dir, GUI_CURRENT, INSTALLED_GUI_NAME });
    if (cwd.access(io, gui_current, .{})) |_| return gui_current else |_| {}
    return null;
}

const BuildPlaces = struct {
    repo: []const u8,
    commit: []const u8,
    out: []const u8,
    release_name: []const u8,
    release: []const u8,
    gui_release_name: []const u8,
    gui_release: []const u8,
    need_server: bool,
    need_gui: bool,
};

fn build_releases(
    arena: Allocator,
    io: Io,
    output: common.Output,
    environ: *const std.process.Environ.Map,
    options: Options,
    places: BuildPlaces,
) RestartError!void {
    const cwd = Io.Dir.cwd();
    const src = common.private_root(arena, io, places.out, "restart-src") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.RootUnavailable => return fatal(output, "{s}: no new folder", .{places.out}),
    };
    defer cwd.deleteTree(io, src) catch |err| {
        output.print_err("restart: {s} not removed: {t}\n", .{ src, err }) catch |w_err| {
            switch (w_err) {
                error.WriteFailed => {},
            }
        };
    };

    if (try common.shared_clone(arena, io, places.repo, places.commit, src)) |failed| {
        return fatal(output, "clone: {s}\n{s}", .{ failed.failure orelse "failed", failed.stderr });
    }

    const build_ui: UiMode = if (!places.need_gui)
        switch (options.ui) {
            .none => .none,
            .gui => .gui,
            .tui, .both => .tui,
        }
    else if (!places.need_server)
        .gui
    else
        options.ui;
    const step_name: []const u8 = if (places.need_server) "install" else "gui";
    const ui_flag = try arena.print("-Dui={s}", .{@tagName(build_ui)});
    const staging_prefix_name = try arena.print(
        "{s}.building",
        .{if (places.need_server) places.release_name else places.gui_release_name},
    );
    const staging = try common.join(arena, &.{ places.out, staging_prefix_name });
    cwd.deleteTree(io, staging) catch |err|
        return fatal(output, "{s}: {t}", .{ staging, err });
    errdefer cwd.deleteTree(io, staging) catch |err| {
        std.log.warn("restart: {s} not removed: {t}", .{ staging, err });
    };

    var env = try environ.clone(arena);
    _ = env.swapRemove("ZIG_LOCAL_CACHE_DIR");
    _ = env.swapRemove("ZIG_PROGRESS");
    const jobs = try arena.print("-j{d}", .{options.jobs});
    const builds = [_][]const []const u8{
        &.{ options.zig, "build", "--fetch" },
        &.{
            options.zig, "build", step_name, "-Doptimize=ReleaseFast",
            ui_flag,     "-p",    staging,   jobs,
        },
    };
    for (builds) |argv| {
        try say(output, false, "{s}", .{try std.mem.join(arena, " ", argv[1..])});
        var child = std.process.spawn(io, .{
            .argv = argv,
            .cwd = .{ .path = src },
            .environ_map = &env,
            .stdin = .ignore,
        }) catch |err| return fatal(output, "{s} did not start: {t}", .{ argv[0], err });
        const term = child.wait(io) catch |err| {
            child.kill(io);
            return fatal(output, "{s}: {t}", .{ argv[0], err });
        };
        const exited_ok = switch (term) {
            .exited => |code| code == 0,
            else => false,
        };
        if (!exited_ok) return fatal(output, "zig build failed: {any}", .{term});
    }

    if (places.need_gui) {
        const gui_stage = if (places.need_server)
            try common.join(arena, &.{
                places.out,
                try arena.print("{s}.building", .{places.gui_release_name}),
            })
        else
            staging;
        if (places.need_server) {
            cwd.deleteTree(io, gui_stage) catch |err|
                return fatal(output, "{s}: {t}", .{ gui_stage, err });
            cwd.createDirPath(io, gui_stage) catch |err|
                return fatal(output, "{s}: {t}", .{ gui_stage, err });
        }
        errdefer if (places.need_server) cwd.deleteTree(io, gui_stage) catch |err| {
            std.log.warn("restart: {s} not removed: {t}", .{ gui_stage, err });
        };

        const src_bin_path = try common.join(arena, &.{ staging, "bin" });
        var src_bin = cwd.openDir(io, src_bin_path, .{}) catch |err|
            return fatal(output, "{s}: {t}", .{ src_bin_path, err });
        defer src_bin.close(io);
        var gui_dir = cwd.openDir(io, gui_stage, .{}) catch |err|
            return fatal(output, "{s}: {t}", .{ gui_stage, err });
        defer gui_dir.close(io);
        link_or_copy(io, src_bin, gui_dir, INSTALLED_GUI_NAME) catch |err|
            return fatal(output, "{s}/{s}: {t}", .{ gui_stage, INSTALLED_GUI_NAME, err });
        if (!gui_release_complete(io, gui_stage)) {
            return fatal(output, "{s}: missing {s}", .{ gui_stage, INSTALLED_GUI_NAME });
        }
        cwd.deleteTree(io, places.gui_release) catch |err|
            return fatal(output, "{s}: {t}", .{ places.gui_release, err });
        cwd.rename(gui_stage, cwd, places.gui_release, io) catch |err|
            return fatal(output, "rename {s} -> {s}: {t}", .{ gui_stage, places.gui_release, err });
        try say(output, false, "built {s}", .{places.gui_release});
    }

    if (places.need_server) {
        // Place server/TUI binaries and the fff library side by side in the release folder,
        // keeping ymir-gui exclusively in gui-release-SHA so gui-current stays authoritative.
        var stage_dir = cwd.openDir(io, staging, .{}) catch |err|
            return fatal(output, "{s}: {t}", .{ staging, err });
        defer stage_dir.close(io);
        var bin_dir = stage_dir.openDir(io, "bin", .{ .iterate = true }) catch |err|
            return fatal(output, "{s}/bin: {t}", .{ staging, err });
        defer bin_dir.close(io);
        var linked: u32 = 0;
        var it = bin_dir.iterate();
        const bin_err = "{s}/bin: {t}";
        while (it.next(io) catch |err| return fatal(output, bin_err, .{ staging, err })) |entry| {
            if (linked >= common.LIST_MAX) {
                return fatal(output, "{s}/bin: too many files", .{staging});
            }
            if (entry.kind != .file) continue;
            if (std.mem.eql(u8, entry.name, INSTALLED_GUI_NAME)) continue;
            link_or_copy(io, bin_dir, stage_dir, entry.name) catch |err|
                return fatal(output, "{s}/{s}: {t}", .{ staging, entry.name, err });
            linked += 1;
        }
        bin_dir.deleteFile(io, INSTALLED_GUI_NAME) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return fatal(output, "{s}/bin/{s}: {t}", .{
                staging, INSTALLED_GUI_NAME, err,
            }),
        };

        if (!release_complete(io, staging, options.ui)) {
            if (options.ui.has_tui() and builtin.os.tag != .windows) {
                return fatal(
                    output,
                    "{s}: missing {s} or {s}",
                    .{ staging, SERVER_NAME, YMIR_NAME },
                );
            }
            return fatal(output, "{s}: missing {s}", .{ staging, SERVER_NAME });
        }
        cwd.deleteTree(io, places.release) catch |err|
            return fatal(output, "{s}: {t}", .{ places.release, err });
        cwd.rename(staging, cwd, places.release, io) catch |err|
            return fatal(output, "rename {s} -> {s}: {t}", .{ staging, places.release, err });
        try say(output, false, "built {s} ({d} files)", .{ places.release, linked });
    }
}

const LinkError = Io.Dir.DeleteFileError || Io.Dir.HardLinkError || Io.Dir.CopyFileError;

fn link_or_copy(io: Io, from: Io.Dir, to: Io.Dir, name: []const u8) LinkError!void {
    to.deleteFile(io, name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    };
    from.hardLink(name, to, name, io, .{}) catch |err| switch (err) {
        error.OperationUnsupported, error.CrossDevice, error.AccessDenied => {
            try from.copyFile(name, to, name, io, .{});
        },
        else => |e| return e,
    };
}

/// Points `OUT/pointer_name` at `OUT/release_name`: atomic symlink rename on POSIX, or folder
/// copies on Windows where symlinks require extra privileges.
fn point_pointer(
    arena: Allocator,
    io: Io,
    output: common.Output,
    out: []const u8,
    pointer_name: []const u8,
    release_name: []const u8,
) RestartError!void {
    var out_dir = Io.Dir.cwd().openDir(io, out, .{}) catch |err|
        return fatal(output, "{s}: {t}", .{ out, err });
    defer out_dir.close(io);
    if (builtin.os.tag == .windows) {
        out_dir.deleteTree(io, pointer_name) catch |err|
            return fatal(output, "{s}/{s}: {t}", .{ out, pointer_name, err });
        out_dir.createDir(io, pointer_name, .default_dir) catch |err|
            return fatal(output, "{s}/{s}: {t}", .{ out, pointer_name, err });
        var release_dir = out_dir.openDir(io, release_name, .{ .iterate = true }) catch |err|
            return fatal(output, "{s}/{s}: {t}", .{ out, release_name, err });
        defer release_dir.close(io);
        var target_dir = out_dir.openDir(io, pointer_name, .{}) catch |err|
            return fatal(output, "{s}/{s}: {t}", .{ out, pointer_name, err });
        defer target_dir.close(io);
        var copied: u32 = 0;
        var it = release_dir.iterate();
        while (it.next(io) catch |err|
            return fatal(output, "{s}: {t}", .{ release_name, err })) |e|
        {
            if (copied >= common.LIST_MAX) {
                return fatal(output, "{s}: too many files", .{release_name});
            }
            if (e.kind != .file) continue;
            release_dir.copyFile(e.name, target_dir, e.name, io, .{}) catch |err|
                return fatal(output, "{s}/{s}: {t}", .{ pointer_name, e.name, err });
            copied += 1;
        }
        return;
    }
    const next = try arena.print("{s}.next", .{pointer_name});
    out_dir.deleteFile(io, next) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return fatal(output, "{s}/{s}: {t}", .{ out, next, err }),
    };
    out_dir.symLink(io, release_name, next, .{ .is_directory = true }) catch |err|
        return fatal(output, "{s}/{s}: {t}", .{ out, next, err });
    out_dir.rename(next, out_dir, pointer_name, io) catch |err|
        return fatal(output, "{s}/{s}: {t}", .{ out, pointer_name, err });
}

/// Windows: clear inheritability on this process's standard handles around spawning a detached GUI
/// child so pipes from the caller do not stay open after `restart` exits.
const StdHandlesHidden = struct {
    const COUNT = 3;
    handles: [COUNT]?std.os.windows.HANDLE = @splat(null),
    flags: [COUNT]std.os.windows.OBJECT.HANDLE_FLAG = @splat(.{}),

    fn hide() StdHandlesHidden {
        var hidden: StdHandlesHidden = .{};
        if (builtin.os.tag != .windows) return hidden;
        const windows = std.os.windows;
        const parameters = windows.peb().ProcessParameters;
        const standard = [COUNT]?windows.HANDLE{
            parameters.hStdInput,
            parameters.hStdOutput,
            parameters.hStdError,
        };
        for (standard, 0..) |maybe_handle, index| {
            const handle = maybe_handle orelse continue;
            var flag: windows.OBJECT.HANDLE_FLAG = .{};
            const size = @sizeOf(windows.OBJECT.HANDLE_FLAG);
            if (windows.ntdll.NtQueryObject(handle, .HandleFlag, &flag, size, null) != .SUCCESS)
                continue;
            if (!flag.INHERIT) continue;
            var private = flag;
            private.INHERIT = false;
            const set = windows.ntdll.NtSetInformationObject(
                handle,
                .HandleFlag,
                &private,
                size,
            );
            if (set != .SUCCESS) continue;
            hidden.handles[index] = handle;
            hidden.flags[index] = flag;
        }
        return hidden;
    }

    fn restore(hidden: *const StdHandlesHidden) void {
        if (builtin.os.tag != .windows) return;
        const windows = std.os.windows;
        for (hidden.handles, &hidden.flags) |maybe_handle, *flag| {
            const handle = maybe_handle orelse continue;
            const size = @sizeOf(windows.OBJECT.HANDLE_FLAG);
            _ = windows.ntdll.NtSetInformationObject(handle, .HandleFlag, flag, size);
        }
    }
};

test "restart: parse_options handles modes, flags and rejects invalid combinations" {
    const testing = std.testing;

    const base = try parse_options(&.{ "restart", "--zig", "/usr/bin/zig" });
    try testing.expectEqual(Mode.restart, base.mode);
    try testing.expectEqualStrings("/usr/bin/zig", base.zig);
    try testing.expectEqual(@as(?[]const u8, null), base.rev);
    try testing.expectEqual(@as(u16, 2), base.jobs);
    try testing.expect(!base.rebuild);

    const build_only = try parse_options(&.{
        "restart", "--zig",        "/usr/bin/zig",
        "--out",   "/tmp/out",     "--jobs",
        "4",       "--build-only", "--rebuild",
        "HEAD",
    });
    try testing.expectEqual(Mode.build_only, build_only.mode);
    try testing.expectEqualStrings("/tmp/out", build_only.out);
    try testing.expectEqual(@as(u16, 4), build_only.jobs);
    try testing.expect(build_only.rebuild);
    try testing.expectEqualStrings("HEAD", build_only.rev.?);

    const stop_only = try parse_options(&.{ "restart", "--stop-only", "--state", "/tmp/st" });
    try testing.expectEqual(Mode.stop_only, stop_only.mode);
    try testing.expectEqualStrings("/tmp/st", stop_only.state);

    const gui_opt = try parse_options(&.{
        "restart", "--zig", "zig", "--ui", "gui", "--build-only",
    });
    try testing.expectEqual(Mode.build_only, gui_opt.mode);
    try testing.expectEqual(UiMode.gui, gui_opt.ui);

    const both_opt = try parse_options(&.{ "restart", "--zig", "zig", "--ui", "both" });
    try testing.expectEqual(UiMode.both, both_opt.ui);

    const none_opt = try parse_options(&.{ "restart", "--zig", "zig", "--ui", "none" });
    try testing.expectEqual(UiMode.none, none_opt.ui);

    const apply = try parse_options(&.{
        "restart",       "--apply-out",  "/tmp/out",
        "--release",     "release-1234", "--gui-release",
        "gui-release-1", "--state",      "/tmp/st",
        "--launch-cwd",  "/tmp/repo",
    });
    try testing.expectEqual(Mode.apply, apply.mode);
    try testing.expectEqualStrings("/tmp/out", apply.out);
    try testing.expectEqualStrings("release-1234", apply.release_name);
    try testing.expectEqualStrings("gui-release-1", apply.gui_release_name);
    try testing.expectEqualStrings("/tmp/st", apply.state);
    try testing.expectEqualStrings("/tmp/repo", apply.launch_cwd);

    // Missing --zig for build modes.
    try testing.expectError(error.Usage, parse_options(&.{"restart"}));
    try testing.expectError(error.Usage, parse_options(&.{ "restart", "--build-only" }));
    // Mutually exclusive modes.
    try testing.expectError(error.Usage, parse_options(&.{
        "restart", "--zig", "zig", "--build-only", "--stop-only",
    }));
    // Invalid stop_only combinations.
    try testing.expectError(error.Usage, parse_options(&.{
        "restart", "--stop-only", "main",
    }));
    try testing.expectError(error.Usage, parse_options(&.{
        "restart", "--stop-only", "--rebuild",
    }));
    try testing.expectError(error.Usage, parse_options(&.{
        "restart", "--stop-only", "--ui", "gui",
    }));
    // Missing apply fields or bad --ui.
    try testing.expectError(error.Usage, parse_options(&.{
        "restart", "--apply-out", "/tmp/out",
    }));
    try testing.expectError(error.Usage, parse_options(&.{
        "restart", "--zig", "zig", "--ui", "other",
    }));
    try testing.expectError(error.Usage, parse_options(&.{
        "restart", "--zig", "zig", "--gui-release", "gui-release-1",
    }));
    // Bad jobs, extra rev, unknown flag.
    try testing.expectError(error.Usage, parse_options(&.{
        "restart", "--zig", "zig", "--jobs", "0",
    }));
    try testing.expectError(error.Usage, parse_options(&.{
        "restart", "--zig", "zig", "main", "HEAD",
    }));
    try testing.expectError(error.Usage, parse_options(&.{
        "restart", "--zig", "zig", "--bogus",
    }));
}

test "restart: release_complete checks ymir-server, POSIX TUI, and GUI binaries" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    try testing.expect(!release_complete(io, root, .none));
    try testing.expect(!release_complete(io, root, .tui));
    try testing.expect(!release_complete(io, root, .gui));
    try testing.expect(!gui_release_complete(io, root));
    try tmp.dir.writeFile(io, .{ .sub_path = SERVER_NAME, .data = "srv" });
    try testing.expect(release_complete(io, root, .none));
    try testing.expect(release_complete(io, root, .gui));
    if (builtin.os.tag == .windows) {
        try testing.expect(release_complete(io, root, .tui));
    } else {
        try testing.expect(!release_complete(io, root, .tui));
        try testing.expect(!release_complete(io, root, .both));
        try tmp.dir.writeFile(io, .{ .sub_path = YMIR_NAME, .data = "ymir" });
        try testing.expect(release_complete(io, root, .tui));
        try testing.expect(release_complete(io, root, .both));
    }
    try tmp.dir.writeFile(io, .{ .sub_path = INSTALLED_GUI_NAME, .data = "gui" });
    try testing.expect(gui_release_complete(io, root));
}

test "restart: find_installed_gui locates ymir-gui beside server or in gui-current" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const out_dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.createDir(io, CURRENT, .default_dir);
    const current_dir = try common.join(arena, &.{ out_dir, CURRENT });

    const absent = try find_installed_gui(arena, io, out_dir, current_dir);
    try testing.expectEqual(@as(?[]const u8, null), absent);

    // Installed by GUI restart in gui-current.
    const gui_cur_rel = GUI_CURRENT ++ "/" ++ INSTALLED_GUI_NAME;
    try tmp.dir.createDir(io, GUI_CURRENT, .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = gui_cur_rel, .data = "gui" });
    const from_gui_current = (try find_installed_gui(arena, io, out_dir, current_dir)).?;
    try testing.expect(std.mem.endsWith(u8, from_gui_current, gui_cur_rel));

    // A binary sitting directly beside ymir-server in current takes precedence.
    const current_rel = CURRENT ++ "/" ++ INSTALLED_GUI_NAME;
    try tmp.dir.writeFile(io, .{ .sub_path = current_rel, .data = "gui2" });
    const from_current = (try find_installed_gui(arena, io, out_dir, current_dir)).?;
    try testing.expect(std.mem.endsWith(u8, from_current, CURRENT ++ "/" ++ INSTALLED_GUI_NAME));
}

test "restart: point_pointer atomically switches current and gui-current between releases" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    try tmp.dir.createDir(io, "release-aaaa1111", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "release-aaaa1111/marker", .data = "a" });
    try tmp.dir.createDir(io, "release-bbbb2222", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "release-bbbb2222/marker", .data = "b" });
    try tmp.dir.createDir(io, "gui-release-aaaa1111", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "gui-release-aaaa1111/marker", .data = "ga" });

    var out_buf: [256]u8 = undefined;
    var err_buf: [256]u8 = undefined;
    var out_w = Io.Writer.fixed(&out_buf);
    var err_w = Io.Writer.fixed(&err_buf);
    const output: common.Output = .{ .out = &out_w, .err = &err_w };

    try point_pointer(arena, io, output, root, CURRENT, "release-aaaa1111");
    const first = try tmp.dir.readFileAlloc(io, "current/marker", arena, .limited(64));
    try testing.expectEqualStrings("a", first);

    try point_pointer(arena, io, output, root, CURRENT, "release-bbbb2222");
    const second = try tmp.dir.readFileAlloc(io, "current/marker", arena, .limited(64));
    try testing.expectEqualStrings("b", second);

    try point_pointer(arena, io, output, root, GUI_CURRENT, "gui-release-aaaa1111");
    const gui_first = try tmp.dir.readFileAlloc(io, "gui-current/marker", arena, .limited(64));
    try testing.expectEqualStrings("ga", gui_first);
}

test "restart: stop_running_host reports not_running on an empty state folder" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    var out_buf: [256]u8 = undefined;
    var err_buf: [256]u8 = undefined;
    var out_w = Io.Writer.fixed(&out_buf);
    var err_w = Io.Writer.fixed(&err_buf);
    const output: common.Output = .{ .out = &out_w, .err = &err_w };

    const outcome = try stop_running_host(arena, io, output, root, false);
    try testing.expectEqual(StopOutcome.not_running, outcome);
}

test "restart: the GUI log starts empty and keeps the bounded tail of the last run" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // The last run wrote more than the bound; its end holds the error of its exit.
    const ending = "error: WindowLost\n";
    const big = try arena.alloc(u8, GUI_LOG_BYTES_MAX + 64);
    @memset(big[0..64], 'x');
    @memset(big[64..], 'y');
    @memcpy(big[big.len - ending.len ..], ending);
    try tmp.dir.writeFile(io, .{ .sub_path = GUI_LOG_NAME, .data = big });

    const log = try open_gui_log(arena, io, tmp.dir);
    try log.writeStreamingAll(io, "run 2\n");
    log.close(io);
    const previous = try tmp.dir.readFileAlloc(io, GUI_LOG_PREVIOUS_NAME, arena, .unlimited);
    try testing.expectEqual(GUI_LOG_BYTES_MAX, previous.len);
    try testing.expect(std.mem.endsWith(u8, previous, ending));
    try testing.expectEqual(null, std.mem.findScalar(u8, previous, 'x'));
    const current = try tmp.dir.readFileAlloc(io, GUI_LOG_NAME, arena, .unlimited);
    try testing.expectEqualStrings("run 2\n", current);

    // A log under the bound moves whole; the new one is empty.
    const again = try open_gui_log(arena, io, tmp.dir);
    again.close(io);
    const moved = try tmp.dir.readFileAlloc(io, GUI_LOG_PREVIOUS_NAME, arena, .unlimited);
    try testing.expectEqualStrings("run 2\n", moved);
    const fresh = try tmp.dir.readFileAlloc(io, GUI_LOG_NAME, arena, .unlimited);
    try testing.expectEqual(0, fresh.len);
}
