//! `ymir [FLAGS] [PROMPT | @FILE ...]`: one prompt through the host with no screen.
//!
//! It is a client of the wire only, as the app screen is: it creates or attaches to a session,
//! resolves fuzzy `--model` via `model/list`, writes its mode, model, and thinking effort, starts
//! one turn (with optional `@file` text blocks, piped stdin, and `@image` attachments), answers
//! every approval and dialog with no (nobody is there to answer), and waits until the session is
//! idle with no live subagent. In-loop stats, subagents, responses, interrupts, and cancels use
//! `Client`'s non-blocking async `Link` slots. With `--no-session`, the temporary session is
//! trashed via `x-ymir/session/trash` on exit.

const std = @import("std");
const ymir_client = @import("ymir_client");
const image_shrink = @import("image_shrink");
const Attachments = @import("attachments.zig");
const cli = @import("cli.zig");
const graphics = @import("graphics.zig");
const model_match = @import("model_match.zig");
const renderer = @import("renderer.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Client = ymir_client.Client;
const discover = ymir_client.discover;
const prompt_image = ymir_client.prompt_image;
const wire = ymir_client.wire;

pub const USAGE = cli.USAGE;
pub const OutputFormat = cli.OutputFormat;
pub const Mode = cli.SecurityMode;
pub const Thinking = cli.Thinking;
pub const COST_MAX = cli.COST_MAX;

/// The exit code of a run.
pub const Exit = enum(u8) { done = 0, failed = 1, usage = 2, capped = 3 };

pub const PROMPT_BYTES_MAX: u32 = 1024 * 1024;
/// Idle with no live subagent this long: the turn chain ended (a subagent's answer can start a
/// turn after an idle moment).
pub const SETTLE_MS: i64 = 1000;
/// After the cap: the longest wait for the interrupted turn to end.
pub const CAP_WAIT_MS: i64 = 30_000;
/// The longest run: past it the run ends as failed.
pub const RUN_MS_MAX: i64 = 24 * 60 * 60 * 1000;
/// The subagents of the session one run tracks.
pub const SUBAGENTS_MAX: u32 = 256;
/// The wait between two reads of the socket when nothing came.
const POLL_MS: u32 = 20;
/// The wait between two reads of `session/stats` and the subagent tree while the run goes on.
const STATS_POLL_MS: i64 = 500;
/// The host's messages one pass reads; the rest wait for the next pass.
const MESSAGES_PER_PASS_MAX: u32 = 256;
/// The passes of one run. The clock (`RUN_MS_MAX`) ends a run first: a pass with no message
/// sleeps `POLL_MS`, and a pass with messages reads at least one.
const PASSES_MAX: u64 = 1 << 40;
const PATH_BYTES_MAX = 4096;
const NOTE_BYTES_MAX = 512;
const NAME = "ymir -p";
const CAP_NOTE = "the one-shot run reached its cost cap (--max-cost)";
const NOT_ENDED = "the turn did not end";
const HOST_CLOSED = "the host closed the connection";
const RESUME_PAGES_MAX: u32 = 10;
const RESUME_PAGE_LIMIT: i64 = 50;

pub const Options = struct {
    /// The prompt text (or empty when only images are sent).
    prompt: []const u8 = "",
    images: []const wire.Image = &.{},
    format: OutputFormat = .text,
    /// Null: the project's mode.
    mode: ?Mode = null,
    /// Model spec query (exact `provider/id`, substring, or fuzzy); null: the session's model.
    model: ?[]const u8 = null,
    thinking: ?Thinking = null,
    /// US$; null: no cap.
    max_cost: ?f64 = null,
    /// The working folder: the session's project holds it.
    dir: ?[]const u8 = null,
    session: cli.SessionTarget = .new,
};

/// The file at `path`, made small enough for a prompt that has `count` images already.
fn read_image(
    io: std.Io,
    arena: Allocator,
    path: []const u8,
    count: usize,
    used: usize,
) prompt_image.Error!image_shrink.Fitted {
    if (count == prompt_image.COUNT_MAX) return error.TooMany;
    const data = try prompt_image.read_file(io, arena, path);
    return image_shrink.fit_prompt(arena, data, @as(usize, prompt_image.PROMPT_BYTES_MAX) -| used);
}

/// Returns true when `args` (without program name) asks for `-p` / `--print` before `--`.
/// Used by `ymir-server` to delegate `-p` runs.
pub fn wanted(args: []const []const u8) bool {
    return cli.wants_print_flag(args);
}

/// What a one-shot run fails with past its exit codes: the output, the wire, the JSON of a
/// reply, and a subagent list over its limit.
pub const MainError = Writer.Error || ymir_client.client.Error ||
    std.json.ParseError(std.json.Scanner) ||
    error{TooManySubagents};

/// Entrypoint for `ymir-server -p ...` (`args` without the program name).
pub fn main_run(init: std.process.Init, args: []const []const u8) MainError!u8 {
    const io = init.io;
    var stdout_buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &stdout_buffer);
    const out = &stdout.interface;
    var stderr_buffer: [1024]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(io, &stderr_buffer);
    const err_out = &stderr.interface;

    const stdin_tty = std.Io.File.stdin().isTty(io) catch false;
    const command = cli.parse(args, .{ .stdin = stdin_tty, .stdout = false }) catch |err| {
        try err_out.print(NAME ++ ": {s}\n" ++ USAGE, .{cli.describe(err)});
        try err_out.flush();
        return @backingInt(Exit.usage);
    };
    return switch (command) {
        .help => {
            try out.writeAll(USAGE);
            try out.flush();
            return @backingInt(Exit.done);
        },
        .version => {
            try out.print("ymir {s} build {s}\n", .{
                ymir_client.client.VERSION,
                ymir_client.client.BUILD_ID,
            });
            try out.flush();
            return @backingInt(Exit.done);
        },
        .list_models => |lm| main_list_models(init, lm),
        .print => |opts| main_run_print(init, opts),
        else => {
            try err_out.writeAll(NAME ++ ": a prompt is needed in print mode\n" ++ USAGE);
            try err_out.flush();
            return @backingInt(Exit.usage);
        },
    };
}

/// `--list-models [query]`: connects/starts host, calls `model/list`, prints filtered models to
/// stdout, and exits 0.
pub fn main_list_models(init: std.process.Init, lm: cli.ListModels) MainError!u8 {
    const io = init.io;
    var stdout_buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &stdout_buffer);
    const out = &stdout.interface;
    var stderr_buffer: [1024]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(io, &stderr_buffer);
    const err_out = &stderr.interface;

    var dir_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const folder = lm.dir orelse ".";
    const dir = discover.real_folder(io, folder, &dir_buffer) catch |err| {
        var text_buffer: [PATH_BYTES_MAX + 64]u8 = undefined;
        return fail(err_out, "{s}\n", .{discover.folder_error_text(&text_buffer, folder, err)});
    };

    var socket_buffer: [ymir_client.client.SOCKET_PATH_BYTES_MAX]u8 = undefined;
    const socket_path = discover.default_socket_path(&socket_buffer, init.environ_map) catch |err|
        return fail_socket(err_out, err);
    var server_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const server_path = discover.server_next_to_self(io, &server_buffer) catch |err|
        return fail(err_out, "no server next to this program: {t}\n", .{err});

    var child_env = try renderer.child_env_without_resume_token(init.gpa, init.environ_map);
    defer child_env.deinit();
    var client: Client = try .init(init.gpa, io, .{ .name = "ymir" });
    defer client.deinit();
    const host_mode: discover.HostMode = if (lm.shared_host)
        .shared
    else
        discover.host_mode_from_env(init.environ_map);
    var started: ?discover.Host = switch (host_mode) {
        .ephemeral => discover.start_ephemeral_host(&client, io, .{
            .environ_map = &child_env,
            .server_path = server_path,
            .args = &.{ "--project", dir },
        }) catch |err| return fail(err_out, "cannot start ephemeral host: {t}\n", .{err}),
        .shared => discover.connect_or_start(&client, io, socket_path, .{
            .environ_map = &child_env,
            .server_path = server_path,
            .args = &.{ "--project", dir },
            .exit_with_parent = true,
        }) catch |err| return fail(err_out, "no host at {s}: {t}\n", .{ socket_path, err }),
    };
    defer stop_started(io, &client, &started);
    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const hello = client.handshake(arena) catch |err|
        return @backingInt(try call_failed(&client, err_out, "initialize", err));
    const host = hello.host orelse return fail(err_out, "the server is not a host\n", .{});
    if (!client.serves(.@"model/list")) {
        return fail(err_out, "this host does not serve model/list\n", .{});
    }
    const project_id: ?[]const u8 = if (discover.project_of(io, host.projects, dir)) |project|
        project.id
    else
        null;
    const listed = client.call(arena, .@"model/list", .{
        .session = "",
        .project = project_id,
        .root = if (project_id == null) dir else null,
    }) catch |err| return @backingInt(try call_failed(&client, err_out, "model/list", err));

    try model_match.format_model_list(out, listed.models, lm.query);
    try out.flush();
    return @backingInt(Exit.done);
}

/// Executes a parsed `cli.PrintOptions` run: resolves `@file`/`@image` attachments and piped
/// stdin, connects to or starts the host, runs one turn, and returns the process exit code.
pub fn main_run_print(init: std.process.Init, parsed: cli.PrintOptions) MainError!u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    var stdout_buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &stdout_buffer);
    const out = &stdout.interface;
    var stderr_buffer: [1024]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(io, &stderr_buffer);
    const err_out = &stderr.interface;

    var dir_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const folder = parsed.dir orelse ".";
    const dir = discover.real_folder(io, folder, &dir_buffer) catch |err| {
        var text_buffer: [PATH_BYTES_MAX + 64]u8 = undefined;
        const folder_text = discover.folder_error_text(&text_buffer, folder, err);
        return fail(err_out, "{s}\n", .{folder_text});
    };

    // Resolve `@file` / `@image` attachments relative to `dir` before starting a host or turn.
    var text_blocks: std.ArrayList(u8) = .empty;
    var images: std.ArrayList(wire.Image) = .empty;
    var images_bytes: usize = 0;
    if (parsed.attachment_count > 0) {
        var work_dir = std.Io.Dir.cwd().openDir(io, dir, .{}) catch |err| {
            try err_out.print("ymir: cannot open folder {s}: {t}\n", .{ dir, err });
            try err_out.flush();
            return @backingInt(Exit.usage);
        };
        defer work_dir.close(io);

        for (parsed.attachment_slice()) |att_path| {
            if (prompt_image.path_is_image(att_path)) {
                const path = try std.fs.path.resolve(arena, &.{ dir, att_path });
                const count = images.items.len;
                const fitted = read_image(io, arena, path, count, images_bytes) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    var buffer: [NOTE_BYTES_MAX]u8 = undefined;
                    const text = prompt_image.format_error(&buffer, err, att_path);
                    // Some texts name the file already.
                    if (std.mem.find(u8, text, att_path) != null) {
                        try err_out.print("ymir: {s}\n", .{text});
                    } else {
                        try err_out.print("ymir: {s}: {s}\n", .{ att_path, text });
                    }
                    try err_out.flush();
                    return @backingInt(Exit.usage);
                };
                images_bytes += fitted.bytes.len;
                const encoder = std.base64.standard.Encoder;
                const encoded = try arena.alloc(u8, encoder.calcSize(fitted.bytes.len));
                _ = encoder.encode(encoded, fitted.bytes);
                const name = try arena.alloc(u8, Attachments.NAME_BYTES_MAX);
                try images.append(arena, .{
                    .mime_type = fitted.mime.name(),
                    .base64 = encoded,
                    .name = graphics.safe_name(name, std.fs.path.basename(att_path)),
                });
            } else {
                const txt_lim: std.Io.Limit = .limited(PROMPT_BYTES_MAX);
                const bytes = work_dir.readFileAlloc(io, att_path, arena, txt_lim) catch |err| {
                    try err_out.print("ymir: cannot read @{s}: {t}\n", .{ att_path, err });
                    try err_out.flush();
                    return @backingInt(Exit.usage);
                };
                if (text_blocks.items.len > 0) try text_blocks.appendSlice(arena, "\n\n");
                try append_file_block(arena, &text_blocks, att_path, bytes);
            }
        }
    }

    // Read piped stdin when `-p -` or stdin is not a TTY.
    var stdin_text: []const u8 = "";
    if (parsed.read_stdin) {
        var stdin_buffer: [4096]u8 = undefined;
        var stdin = std.Io.File.stdin().reader(io, &stdin_buffer);
        const limit: std.Io.Limit = .limited(PROMPT_BYTES_MAX);
        stdin_text = stdin.interface.allocRemaining(arena, limit) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => {
                const too_long = "the prompt on stdin is longer than {d} bytes\n";
                return fail(err_out, too_long, .{PROMPT_BYTES_MAX});
            },
            error.ReadFailed => return fail(err_out, "cannot read the prompt from stdin\n", .{}),
        };
    }

    // Join positional prompt parts (if any).
    var prompt_arg: []const u8 = "";
    const parts = parsed.prompt_part_slice();
    if (parts.len == 1) {
        prompt_arg = parts[0];
    } else if (parts.len > 1) {
        prompt_arg = try std.mem.join(arena, " ", parts);
    }

    // Combine: @file blocks, piped stdin, prompt argument.
    const has_stdin = std.mem.trim(u8, stdin_text, " \t\r\n").len > 0;
    const has_prompt = std.mem.trim(u8, prompt_arg, " \t\r\n").len > 0;
    if (has_stdin) {
        const piece = if (has_prompt or text_blocks.items.len > 0)
            std.mem.trimEnd(u8, stdin_text, "\r\n")
        else
            stdin_text;
        if (text_blocks.items.len > 0) try text_blocks.appendSlice(arena, "\n\n");
        try text_blocks.appendSlice(arena, piece);
    }
    if (has_prompt) {
        if (text_blocks.items.len > 0) try text_blocks.appendSlice(arena, "\n\n");
        try text_blocks.appendSlice(arena, prompt_arg);
    }

    if (std.mem.trim(u8, text_blocks.items, " \t\r\n").len == 0 and images.items.len == 0) {
        try err_out.writeAll(NAME ++ ": the prompt is empty\n" ++ USAGE);
        try err_out.flush();
        return @backingInt(Exit.usage);
    }

    var socket_buffer: [ymir_client.client.SOCKET_PATH_BYTES_MAX]u8 = undefined;
    const socket_path = discover.default_socket_path(&socket_buffer, init.environ_map) catch |err|
        return fail_socket(err_out, err);
    var server_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const server_path = discover.server_next_to_self(io, &server_buffer) catch |err|
        return fail(err_out, "no server next to this program: {t}\n", .{err});
    var child_env = try renderer.child_env_without_resume_token(init.gpa, init.environ_map);
    defer child_env.deinit();
    var client: Client = try .init(init.gpa, io, .{ .name = "ymir" });
    defer client.deinit();
    const host_mode: discover.HostMode = if (parsed.shared_host)
        .shared
    else
        discover.host_mode_from_env(init.environ_map);
    var started: ?discover.Host = switch (host_mode) {
        .ephemeral => discover.start_ephemeral_host(&client, io, .{
            .environ_map = &child_env,
            .server_path = server_path,
            .args = &.{ "--project", dir },
        }) catch |err| return fail(err_out, "cannot start ephemeral host: {t}\n", .{err}),
        .shared => discover.connect_or_start(&client, io, socket_path, .{
            .environ_map = &child_env,
            .server_path = server_path,
            .args = &.{ "--project", dir },
            .exit_with_parent = true,
        }) catch |err| return fail(err_out, "no host at {s}: {t}\n", .{ socket_path, err }),
    };
    defer stop_started(io, &client, &started);
    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    _ = client.handshake(arena_state.allocator()) catch |err|
        return @backingInt(try call_failed(&client, err_out, "initialize", err));
    // The host resolves root to its project. An absent cwd starts the runner at that root.
    const cwd: ?[]const u8 = if (parsed.dir != null) dir else blk: {
        const start_at = @import("start_at.zig");
        const preference = start_at.start_at(
            arena_state.allocator(),
            io,
            init.environ_map,
        ) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.StateUnreadable => return fail(
                    err_out,
                    "the GUI state (ymir.db or state.json in the state folder) cannot be read\n",
                    .{},
                ),
                error.PreferenceUnavailable => unavailable: {
                    try err_out.writeAll("ymir: the GUI start folder preference cannot be " ++
                        "read while the GUI writes it; the run starts in the launch folder\n");
                    break :unavailable .launch;
                },
            };
        break :blk switch (preference) {
            .launch => dir,
            .git_root => null,
        };
    };
    const project: wire.SessionCreateParams = .{
        .root = dir,
        .cwd = cwd,
    };
    const options: Options = .{
        .prompt = text_blocks.items,
        .images = images.items,
        .format = parsed.format,
        .mode = parsed.mode,
        .model = parsed.model,
        .thinking = parsed.thinking,
        .max_cost = parsed.max_cost,
        .dir = parsed.dir,
        .session = parsed.session,
    };
    const exit = try run(init.gpa, &client, options, project, out, err_out);
    try out.flush();
    try err_out.flush();
    return @backingInt(exit);
}

fn append_file_block(
    arena: Allocator,
    out: *std.ArrayList(u8),
    path: []const u8,
    content: []const u8,
) error{OutOfMemory}!void {
    const fence: []const u8 = if (std.mem.find(u8, content, "```") != null) "````" else "```";
    try out.appendSlice(arena, "File: ");
    try out.appendSlice(arena, path);
    try out.append(arena, '\n');
    try out.appendSlice(arena, fence);
    try out.append(arena, '\n');
    try out.appendSlice(arena, content);
    if (content.len > 0 and content[content.len - 1] != '\n') try out.append(arena, '\n');
    try out.appendSlice(arena, fence);
}

fn fail_socket(err_out: *Writer, err: discover.SocketPathError) Writer.Error!u8 {
    return switch (err) {
        error.NoStateFolder => fail(err_out, "no state folder: set HOME or YMIR_STATE_DIR\n", .{}),
        error.NoSpaceLeft => fail(err_out, "the host socket path is too long\n", .{}),
        error.RealUserStateInTest => fail(
            err_out,
            "refusing real user state folder under test harness\n",
            .{},
        ),
    };
}

fn stop_started(io: std.Io, client: *Client, started: *?discover.Host) void {
    // A host that this run started ends with the run; a host that was already there stays.
    if (started.*) |*host| {
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        client.close_link();
        _ = host.stop(io) catch {
            host.child.kill(io);
        };
    }
}

fn fail(err_out: *Writer, comptime format: []const u8, args: anytype) Writer.Error!u8 {
    try err_out.print(NAME ++ ": " ++ format, args);
    try err_out.flush();
    return @backingInt(Exit.failed);
}

/// The subagent states of a live subagent; any other state is an ended one.
const LiveState = enum { queued, running, sleeping };

const Subagent = struct {
    id_buffer: [ymir_client.client.SESSION_ID_BYTES_MAX]u8 = undefined,
    id_len: u8 = 0,
    live: bool = false,
    /// `subagents/cancel` went out for it.
    cancel_sent: bool = false,

    fn id(subagent: *const Subagent) []const u8 {
        return subagent.id_buffer[0..subagent.id_len];
    }
};

const PendingDeny = struct {
    id: []u8,
    kind: wire.RequestKind,
};

/// What one run saw of its session.
const Run = struct {
    gpa: Allocator,
    session: []const u8,
    max_cost: ?f64,
    /// The text of the last agent message.
    answer: std.ArrayList(u8) = .empty,
    /// The last error: an agent message's or an error notice's.
    failure: std.ArrayList(u8) = .empty,
    /// The status of the last `turn.completed`.
    status: ?wire.TurnStatus = null,
    turns_done: u32 = 0,
    /// A turn runs: `turn/start` was sent, or the host says so.
    busy: bool = true,
    /// The sums of the `turn.completed` usages: a floor when `session/stats` lags.
    turn_cost: f64 = 0,
    turn_tokens: i64 = 0,
    /// `session/stats`: the session's own, read every `STATS_POLL_MS` and at the end.
    stats_cost: f64 = 0,
    stats_tokens: i64 = 0,
    /// The session's subagent tree at the last `subagents/list`: the sums of each run's own usage.
    subagent_cost: f64 = 0,
    subagent_tokens: i64 = 0,
    subagents: [SUBAGENTS_MAX]Subagent = undefined,
    subagent_count: u32 = 0,
    capped: bool = false,
    /// A turn runs past the cap: the next pass interrupts it.
    interrupt_wanted: bool = false,
    /// The cap was reached and `subagents/list` was not read yet.
    subagents_wanted: bool = false,
    /// Requests opened by the host whose `request/respond` deny has not been queued yet.
    pending_denies: std.ArrayList(PendingDeny) = .empty,

    fn deinit(state: *Run) void {
        state.answer.deinit(state.gpa);
        state.failure.deinit(state.gpa);
        for (state.pending_denies.items) |deny| state.gpa.free(deny.id);
        state.pending_denies.deinit(state.gpa);
    }

    fn queue_deny(state: *Run, request: wire.Request) error{OutOfMemory}!void {
        for (state.pending_denies.items) |existing| {
            if (std.mem.eql(u8, existing.id, request.request)) return;
        }
        const id = try state.gpa.dupe(u8, request.request);
        errdefer state.gpa.free(id);
        try state.pending_denies.append(state.gpa, .{ .id = id, .kind = request.kind });
    }

    /// The cost so far in US$: the session's own and its subagents'.
    fn cost(state: *const Run) f64 {
        return @max(state.turn_cost, state.stats_cost) + state.subagent_cost;
    }

    fn tokens(state: *const Run) i64 {
        return @max(state.turn_tokens, state.stats_tokens) + state.subagent_tokens;
    }

    fn over_cap(state: *const Run) bool {
        const max_cost = state.max_cost orelse return false;
        return state.cost() >= max_cost;
    }

    fn ok(state: *const Run) bool {
        return !state.capped and state.failure.items.len == 0 and state.status == .completed;
    }

    fn exit(state: *const Run) Exit {
        if (state.capped) return .capped;
        return if (state.ok()) .done else .failed;
    }

    fn live_subagents(state: *const Run) u32 {
        var count: u32 = 0;
        for (state.subagents[0..state.subagent_count]) |subagent| {
            if (subagent.live) count += 1;
        }
        return count;
    }

    /// The turn chain ended: a turn ended, none runs, no subagent lives, and no deny waits.
    fn settled(state: *const Run) bool {
        return state.turns_done > 0 and !state.busy and
            state.live_subagents() == 0 and state.pending_denies.items.len == 0;
    }

    fn set(state: *Run, list: *std.ArrayList(u8), text: []const u8) error{OutOfMemory}!void {
        list.clearRetainingCapacity();
        try list.appendSlice(state.gpa, text);
    }

    /// One event of the session into the run. A `request.opened` returns its request: the
    /// caller answers it with no.
    fn apply(
        state: *Run,
        arena: Allocator,
        event: wire.Event,
    ) error{ OutOfMemory, TooManySubagents }!?wire.Request {
        switch (event.type) {
            .@"turn.started" => {
                state.busy = true;
                if (state.capped) state.interrupt_wanted = true;
            },
            .@"turn.completed" => {
                const data = try decode(wire.TurnCompletedData, arena, event.data) orelse
                    return null;
                state.busy = false;
                state.turns_done += 1;
                state.status = data.status;
                state.turn_cost += data.usage.cost;
                const usage = data.usage;
                const sum = usage.input + usage.output + usage.cache_read + usage.cache_write;
                state.turn_tokens += sum;
            },
            .@"status.updated" => {
                const data = try decode(wire.StatusUpdatedData, arena, event.data) orelse
                    return null;
                state.busy = data.busy;
            },
            .@"item.completed" => {
                const item = try decode(wire.Item, arena, event.data) orelse return null;
                switch (item.kind) {
                    .agent_message => {
                        const data = try decode(wire.AgentMessageData, arena, item.data) orelse
                            return null;
                        try state.set(&state.answer, data.text);
                        const failure = data.@"x-ymir/error";
                        if (failure.len > 0) try state.set(&state.failure, failure);
                    },
                    .notice => {
                        const data = try decode(wire.NoticeData, arena, item.data) orelse
                            return null;
                        if (data.level == .@"error") try state.set(&state.failure, data.text);
                    },
                    else => {},
                }
            },
            .@"request.opened" => return try decode(wire.Request, arena, event.data),
            .@"subagent.updated" => {
                const data = try decode(wire.SubagentUpdatedData, arena, event.data) orelse
                    return null;
                const live = std.meta.stringToEnum(LiveState, data.state) != null;
                _ = try state.set_subagent(data.session, live);
            },
            else => {},
        }
        return null;
    }

    /// A `subagents/list` of the session: the subagent tree's totals (they replace the last ones)
    /// and the state of each run. The list holds the whole tree: a subagent it leaves out ended
    /// (its row went away), so it no longer counts as live.
    fn take_subagents(state: *Run, listed: wire.SubagentsListResult) error{TooManySubagents}!void {
        state.subagent_cost = 0;
        state.subagent_tokens = 0;
        var seen: std.bit_set.Static(SUBAGENTS_MAX) = .empty;
        for (listed.subagents) |info| {
            if (info.usage) |usage| {
                state.subagent_cost += usage.cost;
                state.subagent_tokens += usage.input + usage.output;
            }
            const live = std.meta.stringToEnum(LiveState, info.state) != null;
            seen.set(try state.set_subagent(info.session, live));
        }
        for (state.subagents[0..state.subagent_count], 0..) |*subagent, index| {
            if (!seen.isSet(index)) subagent.live = false;
        }
    }

    fn set_subagent(state: *Run, id: []const u8, live: bool) error{TooManySubagents}!u32 {
        for (state.subagents[0..state.subagent_count], 0..) |*subagent, index| {
            if (std.mem.eql(u8, subagent.id(), id)) {
                subagent.live = live;
                return @intCast(index);
            }
        }
        const max_id = ymir_client.client.SESSION_ID_BYTES_MAX;
        if (state.subagent_count >= SUBAGENTS_MAX or id.len > max_id) {
            return error.TooManySubagents;
        }
        const index = state.subagent_count;
        var subagent: Subagent = .{ .id_len = @intCast(id.len), .live = live };
        @memcpy(subagent.id_buffer[0..id.len], id);
        state.subagents[index] = subagent;
        state.subagent_count += 1;
        return index;
    }
};

fn decode(comptime T: type, arena: Allocator, value: wire.Value) error{OutOfMemory}!?T {
    const parse_options: std.json.ParseOptions = .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    };
    return std.json.parseFromValueLeaky(T, arena, value, parse_options) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
}

const ResultStatus = enum {
    completed,
    interrupted,
    failed,
    running,
    cost_cap,
    none,

    pub fn jsonStringify(status: ResultStatus, out: anytype) !void {
        try out.write(switch (status) {
            .none => "",
            else => @tagName(status),
        });
    }
};

/// The single JSON line of `--output-format json`, and the last line of `stream-json`.
const ResultLine = struct {
    type: []const u8 = "result",
    result: []const u8,
    session_id: []const u8,
    status: ResultStatus,
    cost: f64,
    tokens: i64,
    turns: u32,
    is_error: bool,
    @"error": ?[]const u8 = null,
};

const ENCODE: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };

/// Runs `options` on a connected, handshaken `client`, writing output to `out` and notices to
/// `err_out`. Returns the exit code.
pub fn run(
    gpa: Allocator,
    client: *Client,
    options: Options,
    project: wire.SessionCreateParams,
    out: *Writer,
    err_out: *Writer,
) MainError!Exit {
    const io = client.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var pass_state: std.heap.ArenaAllocator = .init(gpa);
    defer pass_state.deinit();

    // Resolve fuzzy `--model` before creating a session: unknown or ambiguous exits 2;
    // host failures exit 1.
    var resolved_model: ?[]const u8 = null;
    if (options.model) |query| {
        switch (try resolve_model(client, arena, "", project, query, err_out)) {
            .resolved => |model| resolved_model = model,
            .unknown, .ambiguous => return .usage,
            .not_served, .host_failed => return .failed,
        }
    }

    // Resolve or create the target session.
    var created = false;
    const session: []const u8 = switch (options.session) {
        .new, .no_session => blk: {
            const reply = client.call(arena, .@"session/create", project) catch |err|
                return call_failed(client, err_out, "session/create", err);
            created = true;
            break :blk reply.session.id;
        },
        .continue_last => blk: {
            if (try find_latest_session(client, arena, project)) |id| break :blk id;
            const reply = client.call(arena, .@"session/create", project) catch |err|
                return call_failed(client, err_out, "session/create", err);
            created = true;
            break :blk reply.session.id;
        },
        .session => |id| id,
        .resume_picker => {
            try err_out.writeAll("ymir: -r / --resume requires an interactive terminal\n");
            try err_out.flush();
            return .usage;
        },
    };
    const trash_on_exit = created and options.session == .no_session;
    defer if (created) close_created(client, arena, session, project, trash_on_exit);

    _ = client.subscribe(arena, .{ .session = session, .snapshot = .none }) catch |err|
        return call_failed(client, err_out, "session/subscribe", err);
    if (options.mode) |mode| {
        _ = client.call(arena, .@"settings/write", .{
            .session = session,
            .scope = .session,
            .key = "mode",
            .value = .{ .string = @tagName(mode) },
        }) catch |err| return call_failed(client, err_out, "settings/write", err);
    }
    if (resolved_model) |model| {
        _ = client.call(arena, .@"settings/write", .{
            .session = session,
            .scope = .session,
            .key = "model",
            .value = .{ .string = model },
        }) catch |err| return call_failed(client, err_out, "settings/write", err);
    }
    if (options.thinking) |thinking| {
        _ = client.call(arena, .@"settings/write", .{
            .session = session,
            .scope = .session,
            .key = "thinking",
            .value = .{ .string = @tagName(thinking) },
        }) catch |err| return call_failed(client, err_out, "settings/write", err);
    }
    const turn: wire.TurnStartParams = .{
        .session = session,
        .input = .{
            .text = options.prompt,
            .images = if (options.images.len > 0) options.images else null,
        },
    };
    _ = client.call(arena, .@"turn/start", turn) catch |err|
        return call_failed(client, err_out, "turn/start", err);

    var state: Run = .{ .gpa = gpa, .session = session, .max_cost = options.max_cost };
    defer state.deinit();
    const started_ms = now_ms(io);
    var idle_since_ms: ?i64 = null;
    var capped_at_ms: i64 = 0;
    var stats_at_ms = started_ms;
    var host_closed = false;
    for (0..PASSES_MAX) |_| {
        _ = pass_state.reset(.retain_capacity);
        const pass = pass_state.allocator();
        const messages = read_messages(&state, client, pass, options.format, out);
        const read = messages catch |err| switch (err) {
            error.Closed, error.NotConnected => {
                host_closed = true;
                break;
            },
            else => |other| return other,
        };
        if (try drain_async(&state, client, pass)) {
            host_closed = true;
            break;
        }
        begin_pending_denies(&state, client, pass) catch |err| switch (err) {
            error.Closed, error.NotConnected => {
                host_closed = true;
                break;
            },
            else => |other| return other,
        };
        try out.flush();
        const now = now_ms(io);
        if (now - stats_at_ms >= STATS_POLL_MS) {
            stats_at_ms = now;
            if (try begin_stats_poll(client, session)) {
                host_closed = true;
                break;
            }
            if (try begin_subagents_poll(client, session)) {
                host_closed = true;
                break;
            }
        }
        if (!state.capped and state.over_cap()) {
            state.capped = true;
            state.interrupt_wanted = true;
            state.subagents_wanted = true;
            capped_at_ms = now;
        }
        // Past the cap no subagent goes on: each live one is cancelled, also one that starts later.
        if (state.capped) {
            begin_cancel_subagents(&state, client) catch |err| switch (err) {
                error.Closed, error.NotConnected => {
                    host_closed = true;
                    break;
                },
                else => |other| return other,
            };
        }
        if (state.interrupt_wanted) {
            const sent = begin_interrupt(client, session) catch |err| switch (err) {
                error.Closed, error.NotConnected => {
                    host_closed = true;
                    break;
                },
                else => |other| return other,
            };
            if (sent) state.interrupt_wanted = false;
        }
        if (state.capped and now - capped_at_ms > CAP_WAIT_MS) break;
        if (now - started_ms > RUN_MS_MAX) {
            try state.set(&state.failure, "the run took longer than its limit");
            break;
        }
        if (state.settled()) {
            const since = idle_since_ms orelse now;
            idle_since_ms = since;
            if (now - since >= SETTLE_MS) break;
        } else {
            idle_since_ms = null;
        }
        if (read == 0) try io.sleep(.fromMilliseconds(POLL_MS), .awake);
    }

    _ = pass_state.reset(.retain_capacity);
    client.cancel_all_async();
    if (!host_closed) host_closed = try end_session(&state, client, pass_state.allocator());
    // Each synchronous call queues events before its reply, including unsubscribe.
    for (0..ymir_client.client.PENDING_LINES_MAX) |_| {
        const message = (try client.queued_message(pass_state.allocator())) orelse break;
        if (message == .event and std.mem.eql(u8, message.event.session, session)) {
            _ = try take_event(&state, pass_state.allocator(), options.format, out, message.event);
        }
    }
    if (host_closed) try state.set(&state.failure, HOST_CLOSED);
    // The last turn's cost went over the cap as it ended.
    if (!state.capped and state.over_cap()) state.capped = true;
    try write_result(&state, options.format, out, err_out);
    return state.exit();
}

fn find_latest_session(
    client: *Client,
    arena: Allocator,
    project: wire.SessionCreateParams,
) MainError!?[]const u8 {
    if (!client.serves(.@"project/sessions")) return null;
    var cursor: ?[]const u8 = null;
    for (0..RESUME_PAGES_MAX) |_| {
        const listed = client.call(arena, .@"project/sessions", .{
            .project = project.project,
            .root = project.root,
            .limit = RESUME_PAGE_LIMIT,
            .before = cursor,
        }) catch return null;
        for (listed.sessions[0..@min(200, listed.sessions.len)]) |entry| {
            if (entry.parent == null) return entry.id;
        }
        cursor = listed.next orelse return null;
    }
    return null;
}

const ModelResolve = union(enum) {
    resolved: []const u8,
    unknown,
    ambiguous,
    not_served,
    host_failed: ymir_client.client.Error,
};

/// Resolves `query` against `model/list`. Writes a diagnostic on failure and returns a tagged
/// outcome so the caller maps unknown or ambiguous models to exit 2 and host failures to exit 1.
fn resolve_model(
    client: *Client,
    arena: Allocator,
    session: []const u8,
    project: wire.SessionCreateParams,
    query: []const u8,
    err_out: *Writer,
) MainError!ModelResolve {
    if (!client.serves(.@"model/list")) {
        if (std.mem.findScalar(u8, query, '/') != null) return .{ .resolved = query };
        try err_out.print("ymir: host does not serve model/list to resolve \"{s}\"\n", .{query});
        try err_out.flush();
        return .not_served;
    }
    const listed = client.call(arena, .@"model/list", .{
        .session = session,
        .project = project.project,
        .root = project.root,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            if (std.mem.findScalar(u8, query, '/') != null) return .{ .resolved = query };
            if (err == error.Remote) {
                try err_out.print("ymir: model/list failed: {s}\n", .{client.last_error.message()});
            } else {
                try err_out.print("ymir: model/list failed: {t}\n", .{err});
            }
            try err_out.flush();
            return .{ .host_failed = err };
        },
    };
    return switch (model_match.match(listed.models, query)) {
        .unique => |m| .{
            .resolved = try std.fmt.allocPrint(arena, "{s}/{s}", .{ m.provider, m.id }),
        },
        .ambiguous => |amb| {
            try err_out.writeAll("ymir: ");
            try model_match.format_ambiguous(err_out, query, amb);
            try err_out.flush();
            return .ambiguous;
        },
        .none => {
            try err_out.print("ymir: unknown model \"{s}\"\n", .{query});
            try err_out.flush();
            return .unknown;
        },
    };
}

/// The most time that the close of a created session takes in all: connect, handshake, send
/// and reply. A host that never accepts or never answers holds the run no longer.
const CLOSE_DEADLINE_MS = 2_000;

fn close_created(
    client: *const Client,
    arena: Allocator,
    session: []const u8,
    project: wire.SessionCreateParams,
    trash: bool,
) void {
    const io = client.io;
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    const limit: std.Io.Timeout = .{ .duration = .{
        .raw = .fromMilliseconds(CLOSE_DEADLINE_MS),
        .clock = .awake,
    } };
    var closer = Client.init(client.gpa, io, client.config) catch return;
    defer closer.deinit();
    const deadline = limit.toDeadline(io);
    closer.deadline = deadline;
    var done: std.Io.Event = .unset;
    // A connect can block (a full listen queue): the close runs as its own task, and the
    // deadline cancels it. With no task the close is skipped: it is best effort, and a call
    // here could block with no deadline.
    var task = io.concurrent(
        close_on,
        .{ &closer, arena, client.socket_path(), session, project, trash, &done },
    ) catch return;
    done.waitTimeout(io, deadline) catch |err| switch (err) {
        error.Timeout, error.Canceled => {},
    };
    task.cancel(io);
}

fn close_on(
    closer: *Client,
    arena: Allocator,
    path: []const u8,
    session: []const u8,
    project: wire.SessionCreateParams,
    trash: bool,
    done: *std.Io.Event,
) void {
    defer done.set(closer.io);
    closer.connect(path) catch return;
    _ = closer.handshake(arena) catch return;
    _ = closer.call(arena, .@"session/close", .{ .session = session, .force = false }) catch |err| {
        std.log.debug("oneshot close_on session/close: {t}", .{err});
    };
    if (trash and closer.serves(.@"x-ymir/session/trash")) {
        _ = closer.call(arena, .@"x-ymir/session/trash", .{
            .session = session,
            .project = project.project,
            .root = project.root,
            .force = true,
        }) catch |err| {
            std.log.debug("oneshot close_on session/trash: {t}", .{err});
        };
    }
}

/// Reads what the host sent, with no wait: at most MESSAGES_PER_PASS_MAX messages. Each event
/// of the session goes into the run (and to `out` for stream-json); each opened request is
/// answered with no asynchronously over the Link. Returns the messages read.
fn read_messages(
    state: *Run,
    client: *Client,
    arena: Allocator,
    format: OutputFormat,
    out: *Writer,
) !u32 {
    var count: u32 = 0;
    for (0..MESSAGES_PER_PASS_MAX) |_| {
        const message = (try client.poll_message(arena)) orelse return count;
        count += 1;
        const event = switch (message) {
            .event => |event| event,
            // An approval or a dialog also comes as `request.opened`: it is answered there.
            .request, .host_closing, .unknown => continue,
        };
        if (!std.mem.eql(u8, event.session, state.session)) continue;
        const request = try take_event(state, arena, format, out, event) orelse continue;
        try state.queue_deny(request);
    }
    return count;
}

/// One event of the session: its line on `out` for stream-json, then into the run.
fn take_event(
    state: *Run,
    arena: Allocator,
    format: OutputFormat,
    out: *Writer,
    event: wire.Event,
) !?wire.Request {
    if (format == .@"stream-json") {
        try std.json.Stringify.value(event, ENCODE, out);
        try out.writeByte('\n');
    }
    return state.apply(arena, event);
}

/// Drains all completed or timed-out async Link replies for the run loop. True when the host
/// closed the link.
fn drain_async(
    state: *Run,
    client: *Client,
    arena: Allocator,
) (ymir_client.client.Error || error{TooManySubagents})!bool {
    client.poll_async_ready() catch |err| switch (err) {
        error.Closed, error.NotConnected => return true,
        else => |other| return other,
    };
    for (0..ymir_client.client.ASYNC_SLOTS_MAX) |_| {
        const view = client.peek_async() orelse break;
        switch (view.kind) {
            .session_stats => {
                if (client.take_async(arena, view.id, .@"session/stats")) |stats| {
                    if (stats.cost) |cost| state.stats_cost = cost;
                    state.stats_tokens = stats.tokens;
                } else |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Closed, error.NotConnected => return true,
                    else => {},
                }
            },
            .subagents_list => {
                if (client.take_async(arena, view.id, .@"subagents/list")) |listed| {
                    try state.take_subagents(listed);
                } else |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Closed, error.NotConnected => return true,
                    else => {},
                }
            },
            .request_respond => {
                if (try drain_void_async(client, arena, view.id, .@"request/respond")) return true;
            },
            .turn_interrupt => {
                if (try drain_void_async(client, arena, view.id, .@"turn/interrupt")) return true;
            },
            .subagents_cancel => {
                if (try drain_void_async(client, arena, view.id, .@"subagents/cancel")) return true;
            },
            else => client.cancel_async_id(view.id),
        }
    }
    return false;
}

/// Consumes a completed or timed-out void async reply. Only `error.Remote` is ignored (already
/// resolved, no running turn, or ended subagent); `Closed`/`NotConnected` report link closure;
/// `Timeout`, `BadMessage`, and other wire errors fail the run.
fn drain_void_async(
    client: *Client,
    arena: Allocator,
    id: i64,
    comptime method: wire.Method,
) ymir_client.client.Error!bool {
    _ = client.take_async(arena, id, method) catch |err| switch (err) {
        error.Remote => return false,
        error.Closed, error.NotConnected => return true,
        else => |other| return other,
    };
    return false;
}

/// Sends `request/respond` with no for pending requests. Stops on `error.Backlog` so any
/// unanswered requests stay queued and retry on the next pass.
fn begin_pending_denies(state: *Run, client: *Client, arena: Allocator) !void {
    var sent: usize = 0;
    defer if (sent > 0) {
        for (state.pending_denies.items[0..sent]) |deny| state.gpa.free(deny.id);
        state.pending_denies.replaceRangeAssumeCapacity(0, sent, &.{});
    };
    for (state.pending_denies.items) |deny| {
        const queued = try begin_answer_no(client, arena, state.session, deny.id, deny.kind);
        if (!queued) break;
        sent += 1;
    }
}

/// Queues `request/respond` with no over the async Link. Returns false on `error.Backlog` when
/// all async slots are busy so the caller retries on the next pass.
fn begin_answer_no(
    client: *Client,
    arena: Allocator,
    session: []const u8,
    request_id: []const u8,
    kind: wire.RequestKind,
) !bool {
    const decision: []const u8 = switch (kind) {
        .tool, .command, .file_change => "\"deny\"",
        .select, .confirm, .input, .editor => "{\"cancelled\":true}",
    };
    const value = try std.json.parseFromSliceLeaky(wire.Value, arena, decision, .{});
    _ = client.begin_async(.request_respond, .@"request/respond", .{
        .session = session,
        .request = request_id,
        .decision = value,
    }, .{}) catch |err| switch (err) {
        error.Backlog => return false,
        error.Remote => return true,
        else => |other| return other,
    };
    return true;
}

/// Queues `turn/interrupt` over the async Link. Returns false on `error.Backlog` so the caller
/// retries on the next pass.
fn begin_interrupt(client: *Client, session: []const u8) !bool {
    if (client.has_async(.turn_interrupt)) return true;
    const params: wire.TurnInterruptParams = .{ .session = session };
    _ = client.begin_async(.turn_interrupt, .@"turn/interrupt", params, .{}) catch |err| {
        return switch (err) {
            error.Backlog => false,
            error.Remote => true,
            else => |other| other,
        };
    };
    return true;
}

/// Queues `subagents/cancel` over the async Link for each live subagent of the session.
fn begin_cancel_subagents(state: *Run, client: *Client) !void {
    if (state.subagents_wanted) {
        state.subagents_wanted = false;
        if (try begin_subagents_poll(client, state.session)) return error.Closed;
    }
    for (state.subagents[0..state.subagent_count]) |*subagent| {
        if (!subagent.live or subagent.cancel_sent) continue;
        const params: wire.SessionParams = .{ .session = subagent.id() };
        _ = client.begin_async(.subagents_cancel, .@"subagents/cancel", params, .{}) catch |err| {
            switch (err) {
                // Wait for free async slots on the next pass rather than dropping cancels.
                error.Backlog => return,
                error.Remote => {},
                else => |other| return other,
            }
        };
        subagent.cancel_sent = true;
    }
}

/// Starts an async `session/stats` poll if none is already in flight. True on closed link.
fn begin_stats_poll(client: *Client, session: []const u8) error{OutOfMemory}!bool {
    if (client.has_async(.session_stats)) return false;
    const params: wire.SessionParams = .{ .session = session };
    _ = client.begin_async(.session_stats, .@"session/stats", params, .{}) catch |err| {
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Closed, error.NotConnected => return true,
            else => {},
        }
    };
    return false;
}

/// Starts an async `subagents/list` poll if none is already in flight. True on closed link.
fn begin_subagents_poll(client: *Client, session: []const u8) error{OutOfMemory}!bool {
    if (client.has_async(.subagents_list)) return false;
    const params: wire.SessionParams = .{ .session = session };
    _ = client.begin_async(.subagents_list, .@"subagents/list", params, .{}) catch |err| {
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Closed, error.NotConnected => return true,
            else => {},
        }
    };
    return false;
}

/// Final `session/stats` read at end of run. True when the host closed the link.
fn read_stats(state: *Run, client: *Client, arena: Allocator) error{OutOfMemory}!bool {
    if (client.call(arena, .@"session/stats", .{ .session = state.session })) |stats| {
        if (stats.cost) |cost| state.stats_cost = cost;
        state.stats_tokens = stats.tokens;
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Closed, error.NotConnected => return true,
        else => {},
    }
    return false;
}

/// Final `subagents/list` read at end of run. True when the host closed the link.
fn read_subagents(
    state: *Run,
    client: *Client,
    arena: Allocator,
) error{ OutOfMemory, TooManySubagents }!bool {
    if (client.call(arena, .@"subagents/list", .{ .session = state.session })) |listed| {
        try state.take_subagents(listed);
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Closed, error.NotConnected => return true,
        else => {},
    }
    return false;
}

/// `session/stats` and `subagents/list` into the run, then `session/unsubscribe`; the session
/// can then close after the result is printed. True when the host closed the link.
fn end_session(
    state: *Run,
    client: *Client,
    arena: Allocator,
) error{ OutOfMemory, TooManySubagents }!bool {
    if (try read_stats(state, client, arena)) return true;
    if (try read_subagents(state, client, arena)) return true;
    // The wait for the reply also takes the events that come before it.
    const id = client.unsubscribe(state.session) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Closed, error.NotConnected => return true,
        else => return false,
    };
    _ = client.wait_reply(arena, .@"session/unsubscribe", id) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Closed, error.NotConnected => return true,
        else => {},
    };
    return false;
}

fn write_result(state: *const Run, format: OutputFormat, out: *Writer, err_out: *Writer) !void {
    var note_buffer: [NOTE_BYTES_MAX]u8 = undefined;
    switch (format) {
        .text => {
            if (state.answer.items.len > 0) try out.print("{s}\n", .{state.answer.items});
            if (!state.ok()) try err_out.print(NAME ++ ": {s}\n", .{note(state, &note_buffer)});
        },
        .json, .@"stream-json" => {
            const last: ResultStatus = if (state.status) |status| switch (status) {
                .running => .running,
                .completed => .completed,
                .interrupted => .interrupted,
                .failed => .failed,
            } else .none;
            const status: ResultStatus = if (state.capped) .cost_cap else last;
            const line: ResultLine = .{
                .result = state.answer.items,
                .session_id = state.session,
                .status = status,
                .cost = state.cost(),
                .tokens = state.tokens(),
                .turns = state.turns_done,
                .is_error = !state.ok(),
                .@"error" = result_error(state),
            };
            try std.json.Stringify.value(line, ENCODE, out);
            try out.writeByte('\n');
        },
    }
    try out.flush();
    try err_out.flush();
}

/// Why the run did not go well: the stderr line of `text`.
fn note(state: *const Run, buffer: []u8) []const u8 {
    if (state.capped) {
        const cap = state.max_cost.?;
        const fmt = CAP_NOTE ++ " (${d:.4} of ${d:.4})";
        const text = std.mem.print(buffer, fmt, .{ state.cost(), cap });
        return text catch CAP_NOTE;
    }
    if (state.failure.items.len > 0) return state.failure.items;
    const status = state.status orelse return NOT_ENDED;
    const text = std.mem.print(buffer, "the turn ended {s}", .{@tagName(status)});
    return text catch @tagName(status);
}

/// The `error` field of the JSON result object: null when the run passed or when a turn ended
/// with a non-completed status and no error text.
fn result_error(state: *const Run) ?[]const u8 {
    if (state.capped) return CAP_NOTE;
    if (state.failure.items.len > 0) return state.failure.items;
    return if (state.status == null) NOT_ENDED else null;
}

const testing = std.testing;
const GOLDEN_EVENTS_MAX = 128;

/// Feeds newline-delimited wire events through `take_event` and `write_result` and compares the
/// result. `expected`: stdout, a line "--", then stderr.
fn expect_output(
    format: OutputFormat,
    max_cost: ?f64,
    events: []const u8,
    expected: []const u8,
) !void {
    try expect_output_listed(format, max_cost, events, null, expected);
}

/// `expect_output`, then `listed` (a `subagents/list` result) into the run before the result.
fn expect_output_listed(
    format: OutputFormat,
    max_cost: ?f64,
    events: []const u8,
    listed: ?[]const u8,
    expected: []const u8,
) !void {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    var err_out: Writer.Allocating = .init(gpa);
    defer err_out.deinit();
    var state: Run = .{ .gpa = gpa, .session = "s1", .max_cost = max_cost };
    defer state.deinit();
    var lines = std.mem.splitScalar(u8, events, '\n');
    for (0..GOLDEN_EVENTS_MAX) |_| {
        const line = lines.next() orelse break;
        const event = try std.json.parseFromSliceLeaky(wire.Event, arena, line, .{});
        _ = try take_event(&state, arena, format, &out.writer, event);
    } else return error.TooManyEvents;
    if (listed) |text| {
        const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
        try state.take_subagents(
            try std.json.parseFromSliceLeaky(wire.SubagentsListResult, arena, text, options),
        );
    }
    if (state.over_cap()) state.capped = true;
    try write_result(&state, format, &out.writer, &err_out.writer);
    const got = try std.mem.concat(gpa, u8, &.{ out.written(), "--\n", err_out.written() });
    defer gpa.free(got);
    try testing.expectEqualStrings(expected, got);
}

test "oneshot: a run with no ended turn has an empty status and the error that says so" {
    const events =
        \\{"session":"s1","type":"turn.started","at":"t","data":{}}
    ;
    try expect_output(.text, null, events,
        \\--
        \\ymir -p: the turn did not end
        \\
    );
    try expect_output(.json, null, events,
        \\{"type":"result","result":"","session_id":"s1","status":"","cost":0,"tokens":0,"turns":0,"is_error":true,"error":"the turn did not end"}
        \\--
        \\
    );
    try expect_output(.@"stream-json", null, events,
        \\{"session":"s1","type":"turn.started","at":"t","data":{}}
        \\{"type":"result","result":"","session_id":"s1","status":"","cost":0,"tokens":0,"turns":0,"is_error":true,"error":"the turn did not end"}
        \\--
        \\
    );
}

test "oneshot: a run that --max-cost stops has the cap note: with the costs on stderr, alone in error" {
    const events =
        \\{"session":"s1","type":"turn.started","at":"t","data":{}}
        \\{"session":"s1","type":"item.completed","at":"t","data":{"id":"i1","kind":"agent_message","status":"completed","data":{"text":"half"}}}
        \\{"session":"s1","type":"turn.completed","at":"t","data":{"status":"interrupted","usage":{"input":10,"output":2,"cost":1.5}}}
    ;
    try expect_output(.text, 1.0, events,
        \\half
        \\--
        \\ymir -p: the one-shot run reached its cost cap (--max-cost) ($1.5000 of $1.0000)
        \\
    );
    try expect_output(.json, 1.0, events,
        \\{"type":"result","result":"half","session_id":"s1","status":"cost_cap","cost":1.5,"tokens":12,"turns":1,"is_error":true,"error":"the one-shot run reached its cost cap (--max-cost)"}
        \\--
        \\
    );
    try expect_output(.@"stream-json", 1.0, events, events ++ "\n" ++
        \\{"type":"result","result":"half","session_id":"s1","status":"cost_cap","cost":1.5,"tokens":12,"turns":1,"is_error":true,"error":"the one-shot run reached its cost cap (--max-cost)"}
        \\--
        \\
    );
}

// reference: src/one_shot/one_shot_test.odin:148
test "oneshot: the cap checks the session and subagent total and is off by default" {
    const gpa = testing.allocator;
    var state: Run = .{ .gpa = gpa, .session = "s1", .max_cost = 1.0 };
    defer state.deinit();
    const stats = try std.json.parseFromSlice(wire.SessionStats, gpa, "{\"cost\":0.6}", .{});
    defer stats.deinit();
    if (stats.value.cost) |cost| state.stats_cost = cost;
    try testing.expect(!state.over_cap());
    state.subagent_cost = 0.4;
    try testing.expect(state.over_cap());

    var uncapped: Run = .{ .gpa = gpa, .session = "s1", .max_cost = null };
    defer uncapped.deinit();
    uncapped.stats_cost = 999;
    try testing.expect(!uncapped.over_cap());
}

test "oneshot: a failed turn with an error message carries the message in both formats" {
    const events =
        "{\"session\":\"s1\",\"type\":\"turn.started\",\"at\":\"t\",\"data\":{}}\n" ++
        "{\"session\":\"s1\",\"type\":\"item.completed\",\"at\":\"t\",\"data\":{" ++
        "\"id\":\"i1\",\"kind\":\"agent_message\",\"status\":\"failed\"," ++
        "\"data\":{\"text\":\"\",\"x-ymir/error\":\"provider down\"}}}\n" ++
        "{\"session\":\"s1\",\"type\":\"turn.completed\",\"at\":\"t\",\"data\":{" ++
        "\"status\":\"failed\",\"usage\":{\"input\":10,\"output\":0,\"cost\":0}}}";
    const json_res =
        "{\"type\":\"result\",\"result\":\"\",\"session_id\":\"s1\"," ++
        "\"status\":\"failed\",\"cost\":0,\"tokens\":10,\"turns\":1," ++
        "\"is_error\":true,\"error\":\"provider down\"}\n--\n";
    try expect_output(.text, null, events, "--\nymir -p: provider down\n");
    try expect_output(.json, null, events, json_res);
    try expect_output(.@"stream-json", null, events, events ++ "\n" ++ json_res);
}

test "oneshot: subagent cost and tokens add to the session's own and count toward --max-cost" {
    const events =
        "{\"session\":\"s1\",\"type\":\"turn.started\",\"at\":\"t\",\"data\":{}}\n" ++
        "{\"session\":\"s1\",\"type\":\"turn.completed\",\"at\":\"t\",\"data\":{" ++
        "\"status\":\"completed\",\"usage\":{\"input\":10,\"output\":2,\"cost\":0.5}}}";
    const listed =
        "{\"subagents\":[" ++
        "{\"session\":\"yw_1\",\"state\":\"done\"," ++
        "\"usage\":{\"input\":10,\"output\":2,\"cost\":0.3}}," ++
        "{\"session\":\"yw_2\",\"state\":\"done\"," ++
        "\"usage\":{\"input\":4,\"output\":1,\"cost\":0.2}}]}";
    const ok_res =
        "{\"type\":\"result\",\"result\":\"\",\"session_id\":\"s1\"," ++
        "\"status\":\"completed\",\"cost\":1,\"tokens\":29,\"turns\":1,\"is_error\":false}\n--\n";
    try expect_output_listed(.json, null, events, listed, ok_res);
    // Past the cap only with the subagents: the session's own US$ 0.5 is under it.
    const cap_res =
        "{\"type\":\"result\",\"result\":\"\",\"session_id\":\"s1\"," ++
        "\"status\":\"cost_cap\",\"cost\":1,\"tokens\":29,\"turns\":1," ++
        "\"is_error\":true,\"error\":\"the one-shot run reached its cost cap (--max-cost)\"}\n" ++
        "--\n";
    try expect_output_listed(.json, 0.75, events, listed, cap_res);
}

test "oneshot: a subagent that a later subagents/list leaves out is ended" {
    var state: Run = .{ .gpa = testing.allocator, .session = "s1", .max_cost = null };
    defer state.deinit();
    try state.take_subagents(.{ .subagents = &.{
        .{ .session = "yw_1", .state = "running" },
        .{ .session = "yw_2", .state = "sleeping" },
    } });
    try testing.expectEqual(@as(u32, 2), state.live_subagents());
    try state.take_subagents(.{ .subagents = &.{.{ .session = "yw_1", .state = "running" }} });
    try testing.expectEqual(@as(u32, 1), state.live_subagents());
    try testing.expectEqual(@as(u32, 2), state.subagent_count);
    try testing.expectEqualStrings("yw_2", state.subagents[1].id());
    try testing.expect(!state.subagents[1].live);
    try state.take_subagents(.{ .subagents = &.{} });
    try testing.expectEqual(@as(u32, 0), state.live_subagents());
}

test "oneshot: each subagents/list replaces the subagent totals and sets the subagent states" {
    var state: Run = .{ .gpa = testing.allocator, .session = "s1", .max_cost = null };
    defer state.deinit();
    const usage: wire.Usage = .{ .input = 3, .output = 1, .cost = 0.5 };
    try state.take_subagents(.{ .subagents = &.{
        .{ .session = "yw_1", .state = "running", .usage = usage },
        .{ .session = "yw_2", .state = "running", .usage = usage },
    } });
    try testing.expectEqual(@as(f64, 1), state.subagent_cost);
    try testing.expectEqual(@as(i64, 8), state.subagent_tokens);
    try testing.expectEqual(@as(u32, 2), state.live_subagents());
    try state.take_subagents(.{ .subagents = &.{
        .{ .session = "yw_1", .state = "done", .usage = usage },
        .{ .session = "yw_2", .state = "cancelled", .usage = usage },
    } });
    try testing.expectEqual(@as(f64, 1), state.subagent_cost);
    try testing.expectEqual(@as(i64, 8), state.subagent_tokens);
    try testing.expectEqual(@as(u32, 0), state.live_subagents());
}

test "oneshot: an interrupted turn with no error text is an error with no error field" {
    const events =
        \\{"session":"s1","type":"turn.started","at":"t","data":{}}
        \\{"session":"s1","type":"item.completed","at":"t","data":{"id":"i1","kind":"agent_message","status":"completed","data":{"text":"half"}}}
        \\{"session":"s1","type":"turn.completed","at":"t","data":{"status":"interrupted","usage":{"input":10,"output":2,"cost":0.5}}}
    ;
    try expect_output(.text, null, events,
        \\half
        \\--
        \\ymir -p: the turn ended interrupted
        \\
    );
    try expect_output(.json, null, events,
        \\{"type":"result","result":"half","session_id":"s1","status":"interrupted","cost":0.5,"tokens":12,"turns":1,"is_error":true}
        \\--
        \\
    );
    try expect_output(.@"stream-json", null, events, events ++ "\n" ++
        \\{"type":"result","result":"half","session_id":"s1","status":"interrupted","cost":0.5,"tokens":12,"turns":1,"is_error":true}
        \\--
        \\
    );
}

/// A call before the turn failed: its method and why on `err_out`.
fn call_failed(
    client: *const Client,
    err_out: *Writer,
    method: []const u8,
    err: ymir_client.client.Error,
) !Exit {
    switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Remote => {
            try err_out.print(NAME ++ ": {s}: {s}\n", .{ method, client.last_error.message() });
        },
        else => try err_out.print(NAME ++ ": {s}: {t}\n", .{ method, err }),
    }
    try err_out.flush();
    return .failed;
}

fn now_ms(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
}
