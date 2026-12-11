//! `ymir-tui -p PROMPT [dir]`: one prompt through the host with no screen. It is a client of
//! the wire only, as the app screen is: it creates a session, writes its mode and model, starts
//! one turn, answers every approval and dialog with no (nobody is there to answer), and waits
//! until the session is idle with no live subagent. The output is the answer (`text`), one result
//! object (`json`), or each event of the session on its own line and then the result object
//! (`stream-json`). The cost is the session's own (the `turn.completed` usages, and
//! `session/stats`) plus the session's subagent tree: `subagents/list`, the project.db rows of
//! every run under the session, each with its own usage. Both are read every `STATS_POLL_MS`, at
//! the cap and at the end. With `--max-cost`, when the cost reaches the value it interrupts the
//! session's turn and cancels each live subagent of the session.

const std = @import("std");
const ymir_client = @import("ymir_client");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Client = ymir_client.Client;
const discover = ymir_client.discover;
const wire = ymir_client.wire;

pub const USAGE = "usage: ymir -p PROMPT [--output-format text|json|stream-json] " ++
    "[--mode read-only|ask|auto|full] [--model PROVIDER/ID] [--max-cost USD] [dir]\n" ++
    "  -p PROMPT  the prompt (- = read it from stdin); --print is the same flag\n" ++
    "  --output-format  text: the answer (default); json: one result object; stream-json: " ++
    "one session API event per line, then the result object\n" ++
    "  --mode  the session's security mode (default: the project's)\n" ++
    "  --model  the model, as provider/id (default: the session's)\n" ++
    "  --max-cost USD  stop the run and its subagents when they cost this much (exit code 3)\n" ++
    "  exit codes: 0 done, 1 error (the run failed, no host), 2 usage, " ++
    "3 the cost cap stopped the run\n";

/// The exit code of a run.
pub const Exit = enum(u8) { done = 0, failed = 1, usage = 2, capped = 3 };
pub const OutputFormat = enum { text, json, @"stream-json" };
/// The security modes (the settings key `mode`).
pub const Mode = enum { @"read-only", ask, auto, full };

/// The highest `--max-cost` in US$: a guard against a typo, not a budget.
pub const COST_MAX: f64 = 1_000_000;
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

pub const Options = struct {
    /// The prompt; "-": read it from stdin.
    prompt: []const u8 = "",
    format: OutputFormat = .text,
    /// Null: the project's mode.
    mode: ?Mode = null,
    /// `provider/id`; null: the session's model.
    model: ?[]const u8 = null,
    /// US$; null: no cap.
    max_cost: ?f64 = null,
    /// The working folder: the session's project holds it.
    dir: ?[]const u8 = null,
    help: bool = false,
};

pub const ParseError = error{
    MissingValue,
    TwoPrompts,
    BadFormat,
    BadMode,
    BadModel,
    BadCost,
    UnknownFlag,
    TwoDirs,
    NoPrompt,
    EmptyPrompt,
};

const Flag = enum {
    @"-p",
    @"--print",
    @"--output-format",
    @"--mode",
    @"--model",
    @"--max-cost",
    @"-h",
    @"--help",
    @"--",
};

/// The command line (without the program name) asks for a one-shot run: `-p` or `--print`
/// before `--`.
pub fn wanted(args: []const []const u8) bool {
    for (args) |arg| {
        const flag = std.meta.stringToEnum(Flag, arg) orelse continue;
        switch (flag) {
            .@"--" => return false,
            .@"-p", .@"--print" => return true,
            else => {},
        }
    }
    return false;
}

/// The options of a command line without the program name.
pub fn parse(args: []const []const u8) ParseError!Options {
    // Help wins over errors, unless it is a value or follows the end of options.
    var at: usize = 0;
    while (at < args.len) : (at += 1) {
        const flag = std.meta.stringToEnum(Flag, args[at]) orelse continue;
        switch (flag) {
            .@"--" => break,
            .@"-h", .@"--help" => return .{ .help = true },
            .@"-p", .@"--print", .@"--output-format", .@"--mode", .@"--model", .@"--max-cost" => {
                at += 1;
            },
        }
    }
    return parse_all(args);
}

/// The options of a command line without the program name, with each error found: a help flag
/// does not hide one. A literal prompt with no text is an error; a prompt on stdin (`-`) is
/// read later.
pub fn parse_all(args: []const []const u8) ParseError!Options {
    var options: Options = .{};
    var have_prompt = false;
    var flags = true;
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        const flag = (if (flags) std.meta.stringToEnum(Flag, arg) else null) orelse {
            if (flags and arg.len > 1 and arg[0] == '-') return error.UnknownFlag;
            if (options.dir != null) return error.TwoDirs;
            options.dir = arg;
            continue;
        };
        switch (flag) {
            .@"--" => {
                flags = false;
                continue;
            },
            .@"-h", .@"--help" => {
                options.help = true;
                continue;
            },
            .@"-p", .@"--print", .@"--output-format", .@"--mode", .@"--model", .@"--max-cost" => {},
        }
        if (index + 1 >= args.len) return error.MissingValue;
        index += 1;
        const value = args[index];
        switch (flag) {
            .@"-p", .@"--print" => {
                if (have_prompt) return error.TwoPrompts;
                if (std.mem.trim(u8, value, " \t\r\n").len == 0) return error.EmptyPrompt;
                options.prompt = value;
                have_prompt = true;
            },
            .@"--output-format" => {
                options.format = std.meta.stringToEnum(OutputFormat, value) orelse
                    return error.BadFormat;
            },
            .@"--mode" => {
                options.mode = std.meta.stringToEnum(Mode, value) orelse return error.BadMode;
            },
            .@"--model" => {
                const slash = std.mem.findScalar(u8, value, '/') orelse return error.BadModel;
                if (slash == 0 or slash + 1 == value.len) return error.BadModel;
                options.model = value;
            },
            .@"--max-cost" => {
                const cost = std.fmt.parseFloat(f64, value) catch return error.BadCost;
                if (!(cost > 0) or cost > COST_MAX) return error.BadCost;
                options.max_cost = cost;
            },
            .@"--", .@"-h", .@"--help" => unreachable,
        }
    }
    if (!have_prompt and !options.help) return error.NoPrompt;
    return options;
}

/// What is wrong with a command line, for a person.
pub fn describe(err: ParseError) []const u8 {
    return switch (err) {
        error.MissingValue => "a flag without its value",
        error.TwoPrompts => "more than one prompt",
        error.BadFormat => "--output-format is text, json or stream-json",
        error.BadMode => "--mode is read-only, ask, auto or full",
        error.BadModel => "--model is provider/id",
        error.BadCost => "--max-cost is a number of USD above 0",
        error.UnknownFlag => "unknown flag",
        error.TwoDirs => "more than one dir",
        error.NoPrompt => "no prompt (-p PROMPT)",
        error.EmptyPrompt => "the prompt is empty",
    };
}

/// What a one-shot run fails with past its exit codes: the output, the wire, the JSON of a
/// reply, and a subagent list over its limit.
pub const MainError = Writer.Error || ymir_client.client.Error ||
    std.json.ParseError(std.json.Scanner) ||
    error{TooManySubagents};

/// `ymir-tui -p ...` (`args` without the program name): the exit code. It connects to the host
/// of the state folder, or starts one that serves the working folder.
pub fn main_run(init: std.process.Init, args: []const []const u8) MainError!u8 {
    const io = init.io;
    var stdout_buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &stdout_buffer);
    const out = &stdout.interface;
    var stderr_buffer: [1024]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(io, &stderr_buffer);
    const err_out = &stderr.interface;

    var options = parse(args) catch |err| {
        try err_out.print(NAME ++ ": {s}\n" ++ USAGE, .{describe(err)});
        try err_out.flush();
        return @backingInt(Exit.usage);
    };
    if (options.help) {
        try out.writeAll(USAGE);
        try out.flush();
        return @backingInt(Exit.done);
    }
    if (std.mem.eql(u8, options.prompt, "-")) {
        var stdin_buffer: [4096]u8 = undefined;
        var stdin = std.Io.File.stdin().reader(io, &stdin_buffer);
        const limit: std.Io.Limit = .limited(PROMPT_BYTES_MAX);
        const read = stdin.interface.allocRemaining(init.arena.allocator(), limit);
        options.prompt = read catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => {
                const too_long = "the prompt on stdin is longer than {d} bytes\n";
                return fail(err_out, too_long, .{PROMPT_BYTES_MAX});
            },
            error.ReadFailed => return fail(err_out, "cannot read the prompt from stdin\n", .{}),
        };
    }
    if (std.mem.trim(u8, options.prompt, " \t\r\n").len == 0) {
        try err_out.writeAll(NAME ++ ": the prompt is empty\n" ++ USAGE);
        try err_out.flush();
        return @backingInt(Exit.usage);
    }
    var dir_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const folder = options.dir orelse ".";
    const dir = discover.real_folder(io, folder, &dir_buffer) catch |err| {
        var text_buffer: [PATH_BYTES_MAX + 64]u8 = undefined;
        const folder_text = discover.folder_error_text(&text_buffer, folder, err);
        return fail(err_out, "{s}\n", .{folder_text});
    };

    var socket_buffer: [ymir_client.client.SOCKET_PATH_BYTES_MAX]u8 = undefined;
    const found = discover.default_socket_path(&socket_buffer, init.environ_map);
    const socket_path = found catch |err| switch (err) {
        error.NoStateFolder => {
            return fail(err_out, "no state folder: set HOME or YMIR_STATE_DIR\n", .{});
        },
        error.NoSpaceLeft => return fail(err_out, "the host socket path is too long\n", .{}),
        error.RealUserStateInTest => return fail(
            err_out,
            "refusing real user state folder under test harness\n",
            .{},
        ),
    };
    var server_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const server_path = discover.server_next_to_self(io, &server_buffer) catch |err|
        return fail(err_out, "no server next to this program: {t}\n", .{err});
    var client: Client = try .init(init.gpa, io, .{ .name = "ymir-tui" });
    defer client.deinit();
    var started = discover.connect_or_start(&client, io, socket_path, .{
        .environ_map = init.environ_map,
        .server_path = server_path,
        .args = &.{ "--project", dir },
        .exit_with_parent = true,
    }) catch |err| return fail(err_out, "no host at {s}: {t}\n", .{ socket_path, err });
    // A host that this run started ends with the run; a host that was already there stays.
    defer if (started) |*host| {
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        client.close_link();
        _ = host.stop(io) catch {
            host.child.kill(io);
        };
    };
    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    _ = client.handshake(arena_state.allocator()) catch |err|
        return @backingInt(try call_failed(&client, err_out, "initialize", err));
    // The host resolves root to its project. An absent cwd starts the runner at that root.
    const cwd: ?[]const u8 = if (options.dir != null) dir else blk: {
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
    const exit = try run(init.gpa, &client, options, project, out, err_out);
    try out.flush();
    try err_out.flush();
    return @backingInt(exit);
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

    fn deinit(state: *Run) void {
        state.answer.deinit(state.gpa);
        state.failure.deinit(state.gpa);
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

    /// The run went well: its last turn completed with no error and no cap.
    fn ok(state: *const Run) bool {
        return !state.capped and state.status == .completed and state.failure.items.len == 0;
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

    /// The turn chain ended: a turn ended, none runs and no subagent lives.
    fn settled(state: *const Run) bool {
        return state.turns_done > 0 and !state.busy and state.live_subagents() == 0;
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

    /// Records the state of subagent `id` and returns its index in `subagents`.
    fn set_subagent(state: *Run, id: []const u8, live: bool) error{TooManySubagents}!u32 {
        for (state.subagents[0..state.subagent_count], 0..) |*subagent, index| {
            if (std.mem.eql(u8, subagent.id(), id)) {
                subagent.live = live;
                return @intCast(index);
            }
        }
        if (state.subagent_count == SUBAGENTS_MAX) return error.TooManySubagents;
        const subagent = &state.subagents[state.subagent_count];
        subagent.* = .{ .live = live };
        const length = @min(id.len, subagent.id_buffer.len);
        @memcpy(subagent.id_buffer[0..length], id[0..length]);
        subagent.id_len = @intCast(length);
        state.subagent_count += 1;
        return state.subagent_count - 1;
    }
};

/// The data of an event or an item as `T`; null when it is not one.
fn decode(comptime T: type, arena: Allocator, value: wire.Value) error{OutOfMemory}!?T {
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    return std.json.parseFromValueLeaky(T, arena, value, options) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

/// The status in the result object: the last turn's, or the cap. `none`: no turn ended; the
/// object has an empty string.
pub const ResultStatus = enum {
    completed,
    interrupted,
    failed,
    running,
    cost_cap,
    none,

    pub fn jsonStringify(status: ResultStatus, jw: anytype) !void {
        try jw.write(switch (status) {
            .none => "",
            else => @tagName(status),
        });
    }
};

/// The result object of `json` and the last line of `stream-json`.
const ResultLine = struct {
    type: []const u8 = "result",
    result: []const u8,
    session_id: []const u8,
    status: ResultStatus,
    /// US$: the session's and its subagents'.
    cost: f64,
    tokens: i64,
    /// The turns that ended.
    turns: u32,
    is_error: bool,
    @"error": ?[]const u8 = null,
};

const ENCODE: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };

/// Runs `options.prompt` in a new session under `root` on the host of `client` (connected and
/// initialized) and writes the output. The exit code says how the run ended.
pub fn run(
    gpa: Allocator,
    client: *Client,
    options: Options,
    project: wire.SessionCreateParams,
    out: *Writer,
    err_out: *Writer,
) !Exit {
    const io = client.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var pass_state: std.heap.ArenaAllocator = .init(gpa);
    defer pass_state.deinit();

    const created = client.call(arena, .@"session/create", project) catch |err|
        return call_failed(client, err_out, "session/create", err);
    const session = created.session.id;
    defer close_created(client, arena, session);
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
    if (options.model) |model| {
        _ = client.call(arena, .@"settings/write", .{
            .session = session,
            .scope = .session,
            .key = "model",
            .value = .{ .string = model },
        }) catch |err| return call_failed(client, err_out, "settings/write", err);
    }
    const turn: wire.TurnStartParams = .{
        .session = session,
        .input = .{ .text = options.prompt },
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
        try out.flush();
        const now = now_ms(io);
        if (now - stats_at_ms >= STATS_POLL_MS) {
            stats_at_ms = now;
            if (try read_stats(&state, client, pass)) {
                host_closed = true;
                break;
            }
            if (try read_subagents(&state, client, pass)) {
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
            cancel_subagents(&state, client, pass) catch |err| switch (err) {
                error.Closed, error.NotConnected => {
                    host_closed = true;
                    break;
                },
                else => |other| return other,
            };
        }
        if (state.interrupt_wanted) {
            state.interrupt_wanted = false;
            interrupt(client, pass, session) catch |err| switch (err) {
                error.Closed, error.NotConnected => {
                    host_closed = true;
                    break;
                },
                else => |other| return other,
            };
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

/// The most time that the close of a created session takes in all: connect, handshake, send
/// and reply. A host that never accepts or never answers holds the run no longer.
const CLOSE_DEADLINE_MS = 2_000;

fn close_created(client: *const Client, arena: Allocator, session: []const u8) void {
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
        .{ &closer, arena, client.socket_path(), session, &done },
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
    done: *std.Io.Event,
) void {
    defer done.set(closer.io);
    closer.connect(path) catch return;
    _ = closer.handshake(arena) catch return;
    _ = closer.call(arena, .@"session/close", .{ .session = session, .force = false }) catch return;
}

/// Reads what the host sent, with no wait: at most MESSAGES_PER_PASS_MAX messages. Each event
/// of the session goes into the run (and to `out` for stream-json); each opened request is
/// answered with no. Returns the messages read.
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
        try answer_no(client, arena, state.session, request);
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

/// `request/respond` with no: an approval is denied, a dialog cancelled (the agent goes on
/// without it). A request another client answered first gets an error reply; it is resolved.
fn answer_no(client: *Client, arena: Allocator, session: []const u8, request: wire.Request) !void {
    const decision: []const u8 = switch (request.kind) {
        .tool, .command, .file_change => "\"deny\"",
        .select, .confirm, .input, .editor => "{\"cancelled\":true}",
    };
    const value = try std.json.parseFromSliceLeaky(wire.Value, arena, decision, .{});
    _ = client.call(arena, .@"request/respond", .{
        .session = session,
        .request = request.request,
        .decision = value,
    }) catch |err| switch (err) {
        error.Remote => {},
        else => |other| return other,
    };
}

/// `turn/interrupt`; a session with no running turn gets an error reply: nothing to stop.
fn interrupt(client: *Client, arena: Allocator, session: []const u8) !void {
    _ = client.call(arena, .@"turn/interrupt", .{ .session = session }) catch |err| switch (err) {
        error.Remote => {},
        else => |other| return other,
    };
}

/// Cancels each live subagent of the session with `subagents/cancel`, once per subagent. The first
/// call after the cap reads `subagents/list` first: it has the subagents that no event showed yet.
/// A host that refuses a call (an older host, a subagent that ended) leaves the rest to the events.
fn cancel_subagents(state: *Run, client: *Client, arena: Allocator) !void {
    if (state.subagents_wanted) {
        state.subagents_wanted = false;
        if (try read_subagents(state, client, arena)) return error.Closed;
    }
    for (state.subagents[0..state.subagent_count]) |*subagent| {
        if (!subagent.live or subagent.cancel_sent) continue;
        subagent.cancel_sent = true;
        const params: wire.SessionParams = .{ .session = subagent.id() };
        _ = client.call(arena, .@"subagents/cancel", params) catch |err| switch (err) {
            error.Remote => {},
            else => |other| return other,
        };
    }
}

/// `session/stats` into the run: the session's own cost and tokens. True when the host closed
/// the link.
fn read_stats(state: *Run, client: *Client, arena: Allocator) error{OutOfMemory}!bool {
    if (client.call(arena, .@"session/stats", .{ .session = state.session })) |stats| {
        if (stats.cost) |cost| state.stats_cost = cost;
        state.stats_tokens = stats.tokens;
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Closed, error.NotConnected => return true,
        // The stats are a floor of the cost; the run's own sums stand without them.
        else => {},
    }
    return false;
}

/// `subagents/list` into the run: the subagent tree's totals and states. True when the host closed
/// the link.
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
        // A host that refuses the list keeps the last totals.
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
        const costs = .{ state.cost(), state.max_cost orelse 0 };
        return std.mem.print(buffer, CAP_NOTE ++ " (${d:.4} of ${d:.4})", costs) catch CAP_NOTE;
    }
    if (state.failure.items.len > 0) return state.failure.items;
    const status = state.status orelse return NOT_ENDED;
    return std.mem.print(buffer, "the turn ended {t}", .{status}) catch "the turn did not complete";
}

/// The `error` of the result object: the run's error text; with none, the cap or a turn that
/// did not end. A turn that ended interrupted or failed with no error text has no `error`: its
/// `status` and `is_error` say how it ended.
fn result_error(state: *const Run) ?[]const u8 {
    if (state.failure.items.len > 0) return state.failure.items;
    if (state.capped) return CAP_NOTE;
    if (state.status == null) return NOT_ENDED;
    return null;
}

const testing = std.testing;

/// The events one golden run feeds.
const GOLDEN_EVENTS_MAX = 16;

/// Feeds each line of `events` (an event of session "s1") to a run in `format`, ends it as the
/// run loop does and writes its result. `expected`: stdout, a line "--", then stderr.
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
    state.stats_cost = stats.value.cost orelse return error.MissingCost;
    try testing.expect(!state.over_cap());
    state.subagent_cost = 0.4;
    try testing.expect(state.over_cap());
    state.capped = true;
    state.status = .interrupted;
    try testing.expectEqual(Exit.capped, state.exit());

    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    var err_out: Writer.Allocating = .init(gpa);
    defer err_out.deinit();
    try write_result(&state, .json, &out.writer, &err_out.writer);
    const parsed = try std.json.parseFromSlice(ResultLine, gpa, out.written(), .{});
    defer parsed.deinit();
    try testing.expectEqual(ResultStatus.cost_cap, parsed.value.status);
    try testing.expectEqual(1.0, parsed.value.cost);
    try testing.expect(parsed.value.is_error);
    try testing.expectEqualStrings(
        "the one-shot run reached its cost cap (--max-cost)",
        parsed.value.@"error" orelse return error.MissingNote,
    );

    var uncapped: Run = .{ .gpa = gpa, .session = "s1", .max_cost = null };
    defer uncapped.deinit();
    uncapped.stats_cost = 1000;
    try testing.expect(!uncapped.over_cap());
}

test "oneshot: the cost is the session's own plus the subagent tree of subagents/list" {
    const events =
        "{\"session\":\"s1\",\"type\":\"turn.started\",\"at\":\"t\",\"data\":{}}\n" ++
        "{\"session\":\"s1\",\"type\":\"subagent.updated\",\"at\":\"t\",\"data\":" ++
        "{\"session\":\"yw_1\",\"state\":\"done\",\"usage\":" ++
        "{\"input\":90,\"output\":9,\"cache_read\":0,\"cache_write\":0,\"cost\":9}}}\n" ++
        "{\"session\":\"s1\",\"type\":\"turn.completed\",\"at\":\"t\",\"data\":" ++
        "{\"status\":\"completed\",\"usage\":{\"input\":10,\"output\":2,\"cost\":0.5}}}";
    // The usage of a subagent event counts for nothing: the totals come from the list.
    try expect_output(.json, null, events,
        \\{"type":"result","result":"","session_id":"s1","status":"completed","cost":0.5,"tokens":12,"turns":1,"is_error":false}
        \\--
        \\
    );
    // The tree: a top run, its child and a run with no usage; each row has its own usage.
    const listed =
        "{\"subagents\":[{\"session\":\"yw_1\",\"state\":\"done\"," ++
        "\"usage\":{\"input\":10,\"output\":2,\"cache_read\":7,\"cache_write\":7," ++
        "\"cost\":0.25}},\n" ++
        \\ {"session":"yw_2","state":"done","usage":{"input":4,"output":1,"cache_read":0,"cache_write":0,"cost":0.25}},
        \\ {"session":"yw_3","state":"queued"}]}
        ;
    try expect_output_listed(.json, null, events, listed,
        \\{"type":"result","result":"","session_id":"s1","status":"completed","cost":1,"tokens":29,"turns":1,"is_error":false}
        \\--
        \\
    );
    // Past the cap only with the subagents: the session's own US$ 0.5 is under it.
    try expect_output_listed(.json, 0.75, events, listed,
        \\{"type":"result","result":"","session_id":"s1","status":"cost_cap","cost":1,"tokens":29,"turns":1,"is_error":true,"error":"the one-shot run reached its cost cap (--max-cost)"}
        \\--
        \\
    );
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
