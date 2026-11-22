//! ymir, the GUI. `ymir [FOLDER]` opens the app screen: the sessions of the folder's project
//! (the working folder by default) in the sidebar and the open session's timeline, from the
//! host of this machine. `ymir --gallery` draws the ymui gallery. `--frames N` draws N frames
//! one after the other and exits 0: a smoke run with no person at the window.

const std = @import("std");
const builtin = @import("builtin");
const gui = @import("gui");
const ymui = @import("ymui");
const ymir_app = @import("ymir_app");
const ymir_client = @import("ymir_client");

const App = ymir_app.App;
const Client = ymir_client.Client;
const Renderer = gui.window.Renderer;
const discover = ymir_client.discover;
const link = ymir_app.link;

/// The debug log of a Debug build (ymui logs each handled key) is noise for a window.
pub const std_options: std.Options = .{ .log_level = .warn };

const USAGE = "usage: ymir [--frames N] [FOLDER] | ymir --gallery [--frames N]\n";
/// The project folder and the server binary's path.
const PATH_BYTES_MAX = 4096;
/// The host watch needs a socket that `poll` takes: not on Windows yet.
const WATCH_HOST = builtin.os.tag != .windows;

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var stderr_buffer: [1024]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(init.io, &stderr_buffer);
    const err_out = &stderr.interface;
    const options = options_of(args[1..]) catch return fail(err_out, USAGE, .{});
    if (options.gallery) {
        try gallery(init.gpa, init.io, options.frames_max);
        return 0;
    }
    return app_screen(init, err_out, options.folder, options.frames_max);
}

const Arguments = struct {
    gallery: bool = false,
    frames_max: ?u32 = null,
    folder: []const u8 = ".",
};

/// The arguments after the program name.
fn options_of(args: []const []const u8) error{Usage}!Arguments {
    var options: Arguments = .{};
    var folder_given = false;
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--gallery")) {
            options.gallery = true;
        } else if (std.mem.eql(u8, arg, "--frames")) {
            index += 1;
            if (index == args.len) return error.Usage;
            const frames = std.fmt.parseInt(u32, args[index], 10) catch return error.Usage;
            if (frames == 0) return error.Usage;
            options.frames_max = frames;
        } else if (!folder_given and !std.mem.startsWith(u8, arg, "-")) {
            options.folder = arg;
            folder_given = true;
        } else return error.Usage;
    }
    if (options.gallery and folder_given) return error.Usage;
    return options;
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

fn gallery(gpa: std.mem.Allocator, io: std.Io, frames_max: ?u32) !void {
    var renderer: Renderer = undefined;
    try renderer.init(gpa, io, .{ .title = "ymir gallery" });
    defer renderer.deinit();
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var screen: ymui.gallery.Gallery = .{};
    try gui.window.run(&renderer, ctx, &screen, frames_max);
}

/// The app screen until the window closes. It connects to the host of the state folder, or
/// starts one that serves `folder`.
fn app_screen(
    init: std.process.Init,
    err_out: *std.Io.Writer,
    folder: []const u8,
    frames_max: ?u32,
) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    var socket_buffer: [ymir_client.client.SOCKET_PATH_BYTES_MAX]u8 = undefined;
    const socket_path = discover.default_socket_path(
        &socket_buffer,
        init.environ_map,
    ) catch |err| switch (err) {
        error.NoStateFolder => return fail(
            err_out,
            "ymir: no state folder: set HOME or YMIR_STATE_DIR\n",
            .{},
        ),
        error.NoSpaceLeft => return fail(err_out, "ymir: the host socket path is too long\n", .{}),
    };
    var folder_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const folder_len = std.Io.Dir.cwd().realPathFile(io, folder, &folder_buffer) catch |err|
        return fail(err_out, "ymir: {s}: {t}\n", .{ folder, err });
    const project_folder = folder_buffer[0..folder_len];
    var server_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const server_path = try discover.server_next_to_self(io, &server_buffer);

    var client: Client = try .init(gpa, io, .{ .name = "ymir" });
    defer client.deinit();
    _ = try discover.connect_or_start(&client, io, socket_path, .{
        .server_path = server_path,
        .args = &.{ "--project", project_folder },
    });
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const hello = try client.handshake(arena_state.allocator());
    const host = hello.host orelse return fail(
        err_out,
        "ymir: the server at {s} is not a host\n",
        .{socket_path},
    );
    const project_ref = discover.project_of(io, host.projects, project_folder) orelse
        return fail(
            err_out,
            "ymir: the host at {s} serves no project at {s}\n",
            .{ socket_path, project_folder },
        );
    const project = try init.arena.allocator().dupe(u8, project_ref.id);
    var app: App = .init(gpa);
    defer app.deinit();
    try link.load_sessions(&app, &client, arena_state.allocator(), project);
    _ = arena_state.reset(.retain_capacity);

    var renderer: Renderer = undefined;
    try renderer.init(gpa, io, .{});
    defer renderer.deinit();
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    try app_loop(&renderer, ctx, &app, &client, &arena_state, project, frames_max);
    return 0;
}

/// The frame loop of the app screen. It draws when an event came, a timer is due or the host
/// changed the app; after each frame it does what the frame asked (`link.perform`); before each
/// wait it reads what the host sent, with no wait. The host watch wakes the wait when the host
/// socket has bytes. It ends when the window closes, or after `frames_max` frames.
fn app_loop(
    renderer: *Renderer,
    ctx: *ymui.Context,
    app: *App,
    client: *Client,
    arena_state: *std.heap.ArenaAllocator,
    project: []const u8,
    frames_max: ?u32,
) !void {
    var schedule: ymui.renderer.Schedule = .{ .input = true };
    // A frame is due at once: the host or the last intent changed the app.
    var dirty = true;
    var frames: u32 = 0;
    // The program's loop: it ends when the window closes, after `frames_max` or on an error.
    while (!renderer.quit_requested) {
        defer _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        if (dirty or schedule.due(renderer.now_ms())) {
            const frame = try ymui.renderer.run_frame(ctx, renderer, app);
            schedule = .after_frame(&frame, renderer.now_ms());
            dirty = app.intent != .none or frames_max != null;
            frames += 1;
            link.perform(app, client, arena, project) catch |err| switch (err) {
                error.Closed, error.NotConnected => try link.relink(app, client, arena, project),
                else => |other| return other,
            };
            if (frames_max) |limit| {
                if (frames >= limit) return;
            }
        }
        if (try link.read_host(app, client, arena, project)) dirty = true;
        var handles: [1]u32 = undefined;
        var handle_count: usize = 0;
        if (comptime WATCH_HOST) {
            if (client.socket_handle()) |handle| {
                handles[0] = @intCast(handle);
                handle_count = 1;
            }
        }
        const timeout_ms: ?u32 = if (dirty) 0 else schedule.timeout_ms(renderer.now_ms());
        const wake = try renderer.wait(timeout_ms, handles[0..handle_count]);
        if (wake == .input) schedule.input = true;
    }
}
