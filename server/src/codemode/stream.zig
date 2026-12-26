//! Streamed codemode calls: reads start while the model still writes the script.
//!
//! The deltas of a codemode call's arguments come in as the model writes them. `Decoder` turns
//! the JSON `{"code":"..."}` into the script text as it arrives; another shape (another key, a
//! key before `code`) gives no early start, and the call runs at its end as before. At each new
//! line the prefix of the script up to that line is parsed; when it parses, each `NAME{...}`
//! call with literal arguments to a read tool starts at once, after the gate. Every call with an
//! effect (writes, processes, agents) is held: it waits for the end of the arguments, where the
//! whole script is parsed, checked and run once. The run takes the result of a started read for
//! the first equal call before any call with an effect (codemode.zig, `Prefetched`), so a read
//! never sees a state that a write of the script changed. A read the run does not take ran for
//! nothing; a read has no effect.
//!
//! In `on` mode with no policy layer, each complete top-level statement runs at once, effects
//! included, on a run thread (codemode.zig `stream_run`); the end of the call takes that run's
//! result and runs nothing twice. A policy layer, set at the start or later, lets only the
//! statements whose calls read run early: the first one with an effect waits for the end of
//! the arguments and the one pre-run check, with the statements after it.
//!
//! One codemode call while its arguments stream: the decoded script and the reads it started.

const Stream = @This();

const std = @import("std");
const assert = std.debug.assert;
const types = @import("../providers/types.zig");
const Allocator = std.mem.Allocator;
const Parser = @import("../lua/parser.zig");
const Lexer = @import("../lua/lexer.zig");
const prefetch_module = @import("prefetch.zig");
const catalog_module = @import("catalog.zig");
const codemode = @import("codemode.zig");
const trace_module = @import("trace.zig");
const helpers = @import("helpers.zig");
const query_session = @import("../runner/query_session.zig");
const checks_config = @import("checks_config.zig");
const SpecTests = @import("SpecTests.zig");
const resume_module = @import("resume.zig");
const outcome_pieces = @import("../harness/outcome_pieces.zig");
const cap = @import("../harness/cap.zig");
const seam = @import("../runner/agent.zig");

const Catalog = catalog_module.Catalog;

gpa: Allocator,
/// The texts of the started reads: they live until `destroy`.
memory: std.heap.ArenaAllocator,
catalog: Catalog,
io: std.Io,
config: Config,
decoder: Decoder = .{},
code: std.ArrayList(u8) = .empty,
/// The bytes of the script the last parse read.
parsed_len: u32 = 0,
parses: u32 = 0,
prefetched: std.ArrayList(codemode.Prefetched) = .empty,
/// The started reads and the `on` run stop with it: an interrupt, or a call that never runs.
stop: std.atomic.Value(bool) = .init(false),

// `on` mode: the run thread and what it shares with the thread that feeds the deltas.
thread: ?std.Thread = null,
started_at: std.Io.Timestamp = .zero,
run_ms: i64 = 0,
/// The start of `code`, reserved at its full size: the parser keeps pointers into it.
run_text: [*]const u8 = undefined,
/// The bytes of one delta before they go to `code`.
pending: std.ArrayList(u8) = .empty,
mutex: std.Io.Mutex = .init,
changed: std.Io.Condition = .init,
/// The bytes of `code` the run may read: up to a line end until `ended`.
published: u32 = 0,
/// No more bytes come.
ended: bool = false,
/// The final arguments replaced this stream or the answer was cut.
cut: bool = false,
/// The run thread returned.
finished: bool = false,
/// Set when `check_gate` parks on `!ended` so an approval stays held until the call ends.
holding_gate: std.Io.Event = .unset,
/// The run's texts, until `destroy`.
run_memory: std.heap.ArenaAllocator,
run: codemode.Streamed = undefined,
/// The run ran out of memory.
run_failed: bool = false,
/// Only the run thread checks policy or changes this flag.
approval_denied: bool = false,
/// The calls of the run as its observer saw them, in `run_memory`: the call's items at its
/// end. Only the run thread writes them, under `mutex`; the run's call limit bounds their
/// count.
recorded: std.ArrayList(Recorded) = .empty,
/// Set once the outer call shows while the run runs (`show_live`): each call start and end
/// goes to it as it comes, under `mutex`. Null: the calls go at the call's end.
live: ?catalog_module.Observer = null,
/// The output bytes `recorded` keeps, at most RECORDED_BYTES_MAX.
recorded_bytes: u32 = 0,

/// Reads started early per call at most.
pub const PREFETCH_MAX: u32 = 32;
/// Prefix parses per call at most: past it the rest of the script waits for the end.
pub const PARSES_MAX: u32 = 64;
/// A script past this many bytes starts nothing more early (the parse of each prefix grows).
pub const PREFETCH_SOURCE_MAX: u32 = prefetch_module.SOURCE_BYTES_MAX;
/// The longest key text the decoder reads.
const KEY_MAX: u32 = 16;
/// The longest escape: a surrogate pair, `\uD83D\uDE00`.
const ESCAPE_MAX: u32 = 12;
/// The end of a call looks at the interrupt flag at least this often while the run goes on.
const WAKE_MS: i64 = 20;
/// The output bytes (texts and details) the recorded calls of one `on` run keep; a call past
/// them keeps the cut mark in place of its output. Each text is cut to the tool limit first.
pub const RECORDED_BYTES_MAX: u32 = 1 << 20;
/// The text of a recorded call whose output did not fit in RECORDED_BYTES_MAX.
pub const RECORDED_CUT =
    std.fmt.comptimePrint(
        "[output not kept: the calls of this script passed {d} KiB of output]",
        .{RECORDED_BYTES_MAX >> 10},
    );

/// What a codemode call runs while its arguments stream (setting `codemode_stream`).
pub const Mode = enum {
    /// Each complete top-level statement runs at once, effects too, while no policy layer is
    /// set; under a layer the statements not run yet wait as in `reads`.
    on,
    /// Literal reads start early; the script runs whole at the end of the arguments.
    reads,
    /// Nothing starts before the end of the arguments.
    off,
};

/// Says whether a policy layer is set now. Asked before each streamed statement on the run
/// thread and at each delta on the agent's thread.
pub const Probe = struct {
    context: *anyopaque,
    layered: *const fn (context: *anyopaque) bool,
    /// The session's current policy mode; null: not known.
    mode: ?*const fn (context: *anyopaque) @import("../policy/layers.zig").Mode = null,
};

/// What a stream starts with.
pub const Config = struct {
    mode: Mode = .reads,
    gate: seam.Gate = .none,
    /// The outer call owns the approval request. Its id lives until the stream is destroyed.
    call_id: []const u8 = "",
    approval: ?seam.ApprovalWait = null,
    steered: ?*const std.atomic.Value(bool) = null,
    /// The one check of the held statements before they run (`on` mode).
    prerun: ?codemode.Prerun = null,
    /// Null: no policy layer.
    probe: ?Probe = null,
    /// The coordination helpers (claim, msg, ...); null: they raise "not available".
    coordination: ?helpers.Coordination = null,
    /// Shared session query/grep handle store for cross-call qid resolution.
    virtual_handles: ?*query_session.VirtualHandleStore = null,
    /// The runner's startup proof for the local claim path.
    standalone_claims: ?codemode.StandaloneClaimant = null,
    /// The test runners and the gate of checks.json.
    checks: checks_config.Config = .{},
    /// The folder where a gate runner step writes its log and exit file: the session's spill
    /// folder, whose files go after SPILL_DAYS. "": a runner step has no log of its own.
    log_dir: []const u8 = "",
    /// The session's speculative tests{}; null: none.
    spec: ?SpecTests.Link = null,
    /// The workspace files the run's trace reads; null: no trace.
    files: ?trace_module.Files = null,
    /// The project folder of the hint lines (codemode Options.root).
    root: []const u8 = "",
    env: ?std.process.Environ.Map = null,
    /// codemode Options.notes.
    notes: bool = true,
    /// codemode Options.outcome_changed.
    outcome_changed: ?*std.atomic.Value(bool) = null,
    session_store: ?*codemode.SessionStore = null,
    /// The request's explore state (codemode Options.explore).
    explore: ?*codemode.Explore = null,
    /// The outcome pieces on (codemode Options.outcome).
    outcome: outcome_pieces.Pieces = outcome_pieces.DEFAULT,
    bash_preferred: ?bool = null,
    /// See `codemode.Options.loop_notes`.
    loop_notes: bool = false,
    /// See `codemode.Options.reject_loops`.
    reject_loops: bool = false,
    /// See `codemode.Options.takes_images`.
    takes_images: bool = true,
    /// The session's kept run (codemode Options.kept): the run thread only tests it for null;
    /// `finish` keeps the run there on the agent's thread.
    kept: ?*resume_module.Slot = null,
    /// The inline output budget the run thread scopes (codemode Options.budget_inputs).
    budget_inputs: ?codemode.BudgetInputs = null,
};

/// The JSON `{"code":"..."}` of a codemode call, decoded as its bytes arrive.
pub const Decoder = struct {
    state: State = .object,
    key: [KEY_MAX]u8 = undefined,
    key_len: u32 = 0,
    /// The bytes of an escape whose rest has not arrived.
    held: [ESCAPE_MAX]u8 = undefined,
    held_len: u32 = 0,

    pub const State = enum { object, key, key_text, colon, value, code, after_code, tail, done, declined };

    /// Decodes `bytes` and appends the script text to `out`. A shape that is not
    /// `{"code":"...` ends in `.declined`; the end of the string in `.done`.
    pub fn feed(
        decoder: *Decoder,
        gpa: Allocator,
        out: *std.ArrayList(u8),
        bytes: []const u8,
    ) Allocator.Error!void {
        var index: usize = 0;
        while (index < bytes.len) {
            switch (decoder.state) {
                .done, .tail, .declined => return,
                .code => {
                    index = try decoder.code_bytes(gpa, out, bytes, index);
                    continue;
                },
                else => {},
            }
            const c = bytes[index];
            index += 1;
            const space = c == ' ' or c == '\n' or c == '\r' or c == '\t';
            switch (decoder.state) {
                .object => decoder.state =
                    if (space) .object else if (c == '{') .key else .declined,
                .key => decoder.state = if (space) .key else if (c == '"') .key_text else .declined,
                .key_text => {
                    if (c == '"') {
                        const is_code = std.mem.eql(u8, decoder.key[0..decoder.key_len], "code");
                        decoder.state = if (is_code) .colon else .declined;
                    } else if (c == '\\' or decoder.key_len == KEY_MAX) {
                        decoder.state = .declined;
                    } else {
                        decoder.key[decoder.key_len] = c;
                        decoder.key_len += 1;
                    }
                },
                .colon => decoder.state =
                    if (space) .colon else if (c == ':') .value else .declined,
                .value => decoder.state = if (space) .value else if (c == '"') .code else .declined,
                .after_code => decoder.state = if (space) .after_code else switch (c) {
                    '}' => .done,
                    // The final argument check validates any members after code.
                    ',' => .tail,
                    else => .declined,
                },
                .code, .done, .tail, .declined => unreachable,
            }
        }
    }

    /// The string bytes from `start`: plain bytes go out as they are, an escape is decoded
    /// when all of it arrived, else held. The index after the bytes used.
    fn code_bytes(
        decoder: *Decoder,
        gpa: Allocator,
        out: *std.ArrayList(u8),
        bytes: []const u8,
        start: usize,
    ) Allocator.Error!usize {
        assert(decoder.state == .code);
        var index = start;
        if (decoder.held_len > 0) {
            // Complete the held escape one byte at a time: it is at most ESCAPE_MAX bytes.
            while (index < bytes.len and decoder.held_len < ESCAPE_MAX) {
                decoder.held[decoder.held_len] = bytes[index];
                decoder.held_len += 1;
                index += 1;
                switch (try decoder.escape(gpa, out, decoder.held[0..decoder.held_len])) {
                    .partial => {},
                    .bad => {
                        decoder.state = .declined;
                        return bytes.len;
                    },
                    .used => |used| {
                        // The escape took `used` bytes of the held ones; give back the rest.
                        const extra = decoder.held_len - used;
                        index -= extra;
                        decoder.held_len = 0;
                        break;
                    },
                }
            }
            if (decoder.held_len > 0) return index;
        }
        while (index < bytes.len) {
            const c = bytes[index];
            if (c == '"') {
                decoder.state = .after_code;
                return index + 1;
            }
            if (c != '\\') {
                const plain_end = std.mem.findAnyPos(u8, bytes, index, "\"\\") orelse bytes.len;
                try out.appendSlice(gpa, bytes[index..plain_end]);
                index = plain_end;
                continue;
            }
            const rest = bytes[index..@min(bytes.len, index + ESCAPE_MAX)];
            switch (try decoder.escape(gpa, out, rest)) {
                .used => |used| index += used,
                .bad => {
                    decoder.state = .declined;
                    return bytes.len;
                },
                .partial => {
                    @memcpy(decoder.held[0..rest.len], rest);
                    decoder.held_len = @intCast(rest.len);
                    return bytes.len;
                },
            }
        }
        return index;
    }

    const Escape = union(enum) { used: u32, partial, bad };

    /// One escape at the start of `text` (`text[0]` is the backslash).
    fn escape(
        decoder: *Decoder,
        gpa: Allocator,
        out: *std.ArrayList(u8),
        text: []const u8,
    ) Allocator.Error!Escape {
        _ = decoder;
        assert(text.len > 0 and text[0] == '\\');
        if (text.len < 2) return .partial;
        const simple: ?u8 = switch (text[1]) {
            '"' => '"',
            '\\' => '\\',
            '/' => '/',
            'b' => 8,
            'f' => 12,
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            'u' => null,
            else => return .bad,
        };
        if (simple) |byte| {
            try out.append(gpa, byte);
            return .{ .used = 2 };
        }
        if (text.len < 6) return .partial;
        const high = std.fmt.parseInt(u21, text[2..6], 16) catch return .bad;
        var point: u21 = high;
        var used: u32 = 6;
        if (high >= 0xD800 and high < 0xDC00) {
            if (text.len < 12) return .partial;
            if (text[6] != '\\' or text[7] != 'u') return .bad;
            const low = std.fmt.parseInt(u21, text[8..12], 16) catch return .bad;
            if (low < 0xDC00 or low >= 0xE000) return .bad;
            point = 0x10000 + ((high - 0xD800) << 10) + (low - 0xDC00);
            used = 12;
        } else if (high >= 0xDC00 and high < 0xE000) {
            return .bad;
        }
        var buffer: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(point, &buffer) catch return .bad;
        try out.appendSlice(gpa, buffer[0..n]);
        return .{ .used = used };
    }
};

/// One call of the `on` run: what an observer of a whole run gets for it.
pub const Recorded = struct {
    number: u32,
    name: []const u8,
    args_json: []const u8,
    /// False: the call never ended (the run stopped inside it).
    ended: bool = false,
    text: []const u8 = "",
    details_json: []const u8 = "",
    failed: bool = false,
    /// The live observer got the start or the end already: the call's end does not repeat it.
    shown_start: bool = false,
    shown_end: bool = false,
};

pub fn create(
    gpa: Allocator,
    io: std.Io,
    catalog: Catalog,
    config: Config,
) Allocator.Error!*Stream {
    assert(config.mode != .off);
    const stream = try gpa.create(Stream);
    errdefer gpa.destroy(stream);
    stream.* = .{
        .gpa = gpa,
        .memory = .init(gpa),
        .run_memory = .init(gpa),
        .catalog = catalog,
        .io = io,
        .config = config,
    };
    if (config.mode == .on) try stream.start_run();
    return stream;
}

fn start_run(stream: *Stream) Allocator.Error!void {
    try stream.code.ensureTotalCapacityPrecise(stream.gpa, codemode.SOURCE_MAX);
    stream.run_text = stream.code.items.ptr;
    stream.started_at = .now(stream.io, .awake);
    stream.thread = std.Thread.spawn(.{}, run_main, .{stream}) catch {
        // No thread: the script runs whole at the end, its reads early.
        stream.config.mode = .reads;
        return;
    };
}

/// Stops the run (a call that never runs keeps the effects that ran), waits for the reads
/// the run did not take, then frees the stream.
pub fn destroy(stream: *Stream) void {
    if (stream.thread) |thread| {
        stream.end_run(true);
        thread.join();
    }
    // A run that `finish` did not report: its memory goes with the stream.
    if (stream.finished) if (stream.run.kept) |k| k.destroy();
    stream.drain();
    stream.code.deinit(stream.gpa);
    stream.pending.deinit(stream.gpa);
    stream.memory.deinit();
    stream.run_memory.deinit();
    stream.gpa.destroy(stream);
}

/// `on` mode, at the end of the call: waits for the run and gives its result in `arena`, or
/// null when the arguments are not the streamed script and no statement ran (the caller
/// runs `code` whole). `stop` interrupts the run; the effects that ran stay.
pub fn finish(
    stream: *Stream,
    arena: Allocator,
    code: ?[]const u8,
    stop: *const std.atomic.Value(bool),
) Allocator.Error!?codemode.Result {
    assert(stream.config.mode == .on);
    const same = if (code) |source| stream.matches(source) else false;
    stream.join(same, stop);
    if (stream.run_failed) return error.OutOfMemory;
    if (!same and !codemode.stream_has_effects(&stream.run)) return null;
    if (same and codemode.stream_runs_whole(&stream.run)) return null;
    if (same and try codemode.repairs_streamed(&stream.run, stream.gpa, arena, code.?)) return null;
    const result = try codemode.stream_report(&stream.run, arena, stream.code.items);
    // Some texts of the report are the run's own: they go with the stream.
    const nested = try arena.alloc(codemode.Nested, result.nested.len);
    for (nested, result.nested) |*copy, call| copy.* = .{
        .name = try arena.dupe(u8, call.name),
        .args_json = try arena.dupe(u8, call.args_json),
        .text = try arena.dupe(u8, call.text),
        .failed = call.failed,
        .refused = call.refused,
        .structured = call.structured,
        .number = call.number,
        .patch = try arena.dupe(u8, call.patch),
        .patch_omitted = call.patch_omitted,
        .created_plan = call.created_plan,
    };
    const images = try arena.alloc(types.Image, result.images.len);
    for (images, result.images) |*copy, image| copy.* = .{
        .media_type = try arena.dupe(u8, image.media_type),
        .data = try arena.dupe(u8, image.data),
        .label = if (image.label.len > 0) try arena.dupe(u8, image.label) else "",
    };
    return .{
        .text = try arena.dupe(u8, result.text),
        .details_json = try arena.dupe(u8, result.details_json),
        .failed = result.failed,
        .state_changed = result.state_changed,
        .unrecorded_effect = result.unrecorded_effect,
        .tree_before = result.tree_before,
        .tree_diff = result.tree_diff,
        .tree_after = result.tree_after,
        .tool_calls = result.tool_calls,
        .refused = result.refused,
        .nested = nested,
        .ops = result.ops,
        .ops_dropped = result.ops_dropped,
        .patch_coverage = result.patch_coverage,
        .images = images,
    };
}

pub fn matches(stream: *const Stream, code: []const u8) bool {
    if (stream.cut) return false;
    return switch (stream.decoder.state) {
        .done, .tail => std.mem.eql(u8, stream.code.items, code),
        else => false,
    };
}

/// At the provider boundary, release the held statements and wait for the run.
pub fn join(stream: *Stream, same: bool, stop: *const std.atomic.Value(bool)) void {
    const thread = stream.thread orelse return;
    if (same and !stop.load(.acquire)) {
        stream.mutex.lockUncancelable(stream.io);
        if (!resume_module.is_resume(stream.code.items)) {
            stream.published = @intCast(stream.code.items.len);
        }
        stream.ended = true;
        stream.changed.broadcast(stream.io);
        stream.mutex.unlock(stream.io);
    } else {
        stream.cut = true;
        stream.end_run(true);
    }
    stream.wait_run(stop);
    thread.join();
    stream.thread = null;
}

fn wait_run(stream: *Stream, stop: *const std.atomic.Value(bool)) void {
    const io = stream.io;
    stream.mutex.lockUncancelable(io);
    defer stream.mutex.unlock(io);
    // The run ends by its own limits; each turn forwards an interrupt.
    while (!stream.finished) {
        if (stop.load(.acquire)) stream.stop.store(true, .release);
        const timeout: std.Io.Timeout = .{
            .duration = .{ .raw = .fromMilliseconds(WAKE_MS), .clock = .awake },
        };
        stream.changed.waitTimeout(io, &stream.mutex, timeout) catch |e| switch (e) {
            error.Timeout => {},
            error.Canceled => stream.stop.store(true, .release),
        };
    }
}

/// No more bytes come; `stop_run` also stops the run.
fn end_run(stream: *Stream, stop_run: bool) void {
    const io = stream.io;
    stream.mutex.lockUncancelable(io);
    defer stream.mutex.unlock(io);
    stream.ended = true;
    if (stop_run) stream.stop.store(true, .release);
    stream.changed.broadcast(io);
}

const StreamBoundTool = enum { write, edit, ls };

fn check_gate(
    context: *anyopaque,
    arena: Allocator,
    name: []const u8,
    args_json: []const u8,
    number: u32,
) Allocator.Error!codemode.GateCheck {
    const stream: *Stream = @ptrCast(@alignCast(context));
    const call: seam.ToolCall = .{
        .id = stream.config.call_id,
        .name = name,
        .args = args_json,
        .stop = &stream.stop,
        .number = number,
    };
    const is_bound = std.meta.stringToEnum(StreamBoundTool, name) != null;
    if (stream.config.gate.allows_early(call)) {
        if (!is_bound) return .{};
        var bound = stream.config.gate.check_bound(arena, call);
        errdefer bound.deinit(stream.io);
        switch (bound.result) {
            .allow => {
                const target = bound.write_target;
                bound.write_target = null;
                return .{ .write_target = target, .resolved_path = bound.resolved_path };
            },
            .deny => |why| {
                bound.deinit(stream.io);
                return .{ .refused = try arena.dupe(u8, why) };
            },
            .ask => bound.deinit(stream.io),
        }
    }
    // A check that can ask must not block or publish an approval during the answer.
    stream.mutex.lockUncancelable(stream.io);
    if (!stream.ended) stream.holding_gate.set(stream.io);
    while (!stream.ended) stream.changed.waitUncancelable(stream.io, &stream.mutex);
    stream.mutex.unlock(stream.io);
    if (stream.stop.load(.acquire)) return .{ .refused = "interrupted" };
    const waiter: ?seam.ApprovalWait = if (stream.config.approval != null)
        .{ .context = stream, .wait = approval_wait }
    else
        null;
    const checked = try stream.config.gate.nested_check(
        arena,
        stream.io,
        call,
        waiter,
        &stream.approval_denied,
    );
    return .{
        .refused = checked.refused,
        .write_target = checked.write_target,
        .resolved_path = checked.resolved_path,
    };
}

fn ended_gate(context: *anyopaque, name: []const u8, args_json: []const u8, text: []const u8) void {
    const stream: *Stream = @ptrCast(@alignCast(context));
    stream.config.gate.sandbox_refused(.{
        .id = stream.config.call_id,
        .name = name,
        .args = args_json,
        .stop = &stream.stop,
    }, text);
}

/// The owner's approval wait. A stop that ends it stops the run at once, not after the next
/// forward of the turn's stop: the call that waited stays unfinished.
fn approval_wait(
    context: *anyopaque,
    approval: seam.Approval,
) Allocator.Error!seam.ApprovalWait.Outcome {
    const stream: *Stream = @ptrCast(@alignCast(context));
    const owner = stream.config.approval.?;
    const outcome = try owner.wait(owner.context, approval);
    if (outcome == .stopped) stream.stop.store(true, .release);
    return outcome;
}

fn run_main(stream: *Stream) void {
    const source: Lexer.Source = .{ .context = stream, .more = more, .ended = source_ended };
    const hold: codemode.Hold = .{ .context = stream, .check = held };
    const observer: catalog_module.Observer = .{
        .context = stream,
        .started = record_started,
        .ended = record_ended,
    };
    const options: codemode.Options = .{
        .stop = &stream.stop,
        .steered = stream.config.steered,
        .observer = observer,
        .parent_call_id = stream.config.call_id,
        .io = stream.io,
        .prerun = stream.config.prerun,
        .gate = .{
            .context = stream,
            .check = check_gate,
            .ended = ended_gate,
            .bound_mode = stream.config.gate.bound_mode(),
        },
        .coordination = stream.config.coordination,
        .virtual_handles = stream.config.virtual_handles,
        .standalone_claims = stream.config.standalone_claims,
        .checks = stream.config.checks,
        .log_dir = stream.config.log_dir,
        .spec = stream.config.spec,
        .files = stream.config.files,
        .root = stream.config.root,
        .env = stream.config.env,
        .notes = stream.config.notes,
        .outcome_changed = stream.config.outcome_changed,
        .session_store = stream.config.session_store,
        .store_allocator = stream.gpa,
        .explore = stream.config.explore,
        .outcome = stream.config.outcome,
        .bash_preferred = stream.config.bash_preferred,
        .loop_notes = stream.config.loop_notes,
        .reject_loops = stream.config.reject_loops,
        .takes_images = stream.config.takes_images,
        .kept = stream.config.kept,
        .budget_inputs = stream.config.budget_inputs,
    };
    // The run thread does not inherit the caller's thread-local budget scope.
    const guard: ?codemode.WindowGuard = if (stream.config.budget_inputs) |inputs|
        .enter_with_budget(inputs)
    else
        null;
    defer if (guard) |scope| scope.exit();
    codemode.stream_run(
        stream.gpa,
        stream.run_memory.allocator(),
        stream.catalog,
        source,
        options,
        hold,
        &stream.run,
    ) catch |e| switch (e) {
        error.OutOfMemory => stream.run_failed = true,
    };
    const io = stream.io;
    stream.mutex.lockUncancelable(io);
    defer stream.mutex.unlock(io);
    stream.run_ms = stream.started_at.untilNow(io, .awake).toMilliseconds();
    stream.finished = true;
    stream.changed.broadcast(io);
}

/// True while the run's thread has not ended its script.
pub fn running(stream: *Stream) bool {
    if (stream.thread == null) return false;
    stream.mutex.lockUncancelable(stream.io);
    defer stream.mutex.unlock(stream.io);
    return !stream.finished;
}

/// The outer call shows while the run runs: the calls so far go to `observer` now, the later
/// ones as they come, until the join. Null: no more live calls.
pub fn show_live(stream: *Stream, observer: ?catalog_module.Observer) void {
    stream.mutex.lockUncancelable(stream.io);
    defer stream.mutex.unlock(stream.io);
    stream.live = observer;
    const live = observer orelse return;
    for (stream.recorded.items) |*record| {
        if (!record.shown_start) {
            live.started(live.context, record.number, record.name, record.args_json);
            record.shown_start = true;
        }
        if (record.ended and !record.shown_end) {
            live.ended(
                live.context,
                record.number,
                record.name,
                record.text,
                record.details_json,
                record.failed,
            );
            record.shown_end = true;
        }
    }
}

/// The calls of the `on` run, in run order, after `finish`; they live until `destroy`.
pub fn recorded_calls(stream: *const Stream) []const Recorded {
    assert(stream.thread == null);
    return stream.recorded.items;
}

/// The run thread starts a call: a record, unless memory ran out (its item does not show).
fn record_started(
    context: *anyopaque,
    number: u32,
    name: []const u8,
    args_json: []const u8,
) void {
    const stream: *Stream = @ptrCast(@alignCast(context));
    const arena = stream.run_memory.allocator();
    stream.mutex.lockUncancelable(stream.io);
    defer stream.mutex.unlock(stream.io);
    const added = if (stream.add_record(arena, number, name, args_json)) true else |e| switch (e) {
        error.OutOfMemory => false,
    };
    const live = stream.live orelse return;
    live.started(live.context, number, name, args_json);
    if (added) stream.recorded.items[stream.recorded.items.len - 1].shown_start = true;
}

fn add_record(
    stream: *Stream,
    arena: Allocator,
    number: u32,
    name: []const u8,
    args_json: []const u8,
) Allocator.Error!void {
    try stream.recorded.ensureUnusedCapacity(arena, 1);
    const record: Recorded = .{
        .number = number,
        .name = try arena.dupe(u8, name),
        .args_json = try arena.dupe(u8, args_json),
    };
    stream.recorded.appendAssumeCapacity(record);
}

/// The run thread ends a call: its record keeps the text, cut to the tool limit, and the
/// details, while the run's records hold less than RECORDED_BYTES_MAX; past it the cut mark.
fn record_ended(
    context: *anyopaque,
    number: u32,
    name: []const u8,
    text: []const u8,
    details_json: []const u8,
    failed: bool,
) void {
    const stream: *Stream = @ptrCast(@alignCast(context));
    stream.mutex.lockUncancelable(stream.io);
    defer stream.mutex.unlock(stream.io);
    const records = stream.recorded.items;
    const last: ?*Recorded = if (records.len > 0) &records[records.len - 1] else null;
    if (stream.live) |live| {
        live.ended(live.context, number, name, text, details_json, failed);
        if (last) |record| {
            if (record.number == number) record.shown_end = true;
        }
    }
    const record = last orelse return;
    if (record.number != number or record.ended) return;
    record.ended = true;
    record.failed = failed;
    record.text = RECORDED_CUT;
    const arena = stream.run_memory.allocator();
    const kept = cap.cap_text(arena, text, "") catch |e| switch (e) {
        error.OutOfMemory => return,
    };
    const bytes = kept.len + details_json.len;
    if (bytes > RECORDED_BYTES_MAX - stream.recorded_bytes) return;
    const kept_text = arena.dupe(u8, kept) catch |e| switch (e) {
        error.OutOfMemory => return,
    };
    const kept_details = arena.dupe(u8, details_json) catch |e| switch (e) {
        error.OutOfMemory => return,
    };
    stream.recorded_bytes += @intCast(bytes);
    record.text = kept_text;
    record.details_json = kept_details;
}

/// The run's source: waits for a line end past `known`, the end or a stop.
fn more(context: *anyopaque, known: usize) []const u8 {
    const stream: *Stream = @ptrCast(@alignCast(context));
    const io = stream.io;
    stream.mutex.lockUncancelable(io);
    defer stream.mutex.unlock(io);
    // Each wake follows a delta, the end or a stop.
    while (stream.published <= known and !stream.ended and !stream.stop.load(.acquire)) {
        stream.changed.waitUncancelable(io, &stream.mutex);
    }
    return stream.run_text[0..stream.published];
}

/// The `len` bytes of the source are all of it: the arguments ended and all were given.
fn source_ended(context: *anyopaque, len: usize) bool {
    const stream: *Stream = @ptrCast(@alignCast(context));
    stream.mutex.lockUncancelable(stream.io);
    defer stream.mutex.unlock(stream.io);
    return stream.ended and len == stream.published;
}

fn held(context: *anyopaque) bool {
    const stream: *Stream = @ptrCast(@alignCast(context));
    const probe = stream.config.probe orelse return false;
    return probe.layered(probe.context);
}

/// `on` mode, after `finish`: the pre-run refusal of the streamed run when `code` is its
/// script, for codemode's `Options.prerun_known`; null: none.
pub fn prerun_refused(stream: *const Stream, code: []const u8) ?[]const u8 {
    if (stream.config.mode != .on or !stream.matches(code)) return null;
    const text = stream.run.prerun_refused;
    return if (text.len > 0) text else null;
}

/// The started reads, for codemode's `Options.prefetched`.
pub fn reads(stream: *Stream) []codemode.Prefetched {
    return stream.prefetched.items;
}

/// Each started call is waited for once (the catalog's rule): the ones the run did not take.
fn drain(stream: *Stream) void {
    var scratch: std.heap.ArenaAllocator = .init(stream.gpa);
    defer scratch.deinit();
    for (stream.prefetched.items) |*call| {
        if (call.used) continue;
        call.used = true;
        // The result is dropped either way; the wait only ends the call.
        _ = stream.catalog.wait(call.id, scratch.allocator()) catch |e| switch (e) {
            error.OutOfMemory => continue,
        };
        _ = scratch.reset(.retain_capacity);
    }
}

/// One delta of the arguments. A delta that cannot be used ends the early starts only: the
/// call still runs whole at its end.
pub fn feed(stream: *Stream, delta: []const u8) Allocator.Error!void {
    errdefer {
        stream.decoder.state = .declined;
        stream.end_run(true);
    }
    if (stream.decoder.state == .declined) return;
    if (stream.config.mode == .on) return stream.feed_run(delta);
    const before = stream.code.items.len;
    try stream.decoder.feed(stream.gpa, &stream.code, delta);
    if (stream.code.items.len > codemode.SOURCE_MAX) {
        stream.decoder.state = .declined;
        return;
    }
    if (stream.code.items.len == before) return;
    try stream.prefetch(before);
}

/// `on` mode: publish complete lines from incomplete arguments. The closing delta waits
/// for `join` to admit the whole source so the pre-run checks see it before its statements run.
fn feed_run(stream: *Stream, delta: []const u8) Allocator.Error!void {
    if (stream.decoder.state == .done) return;
    stream.pending.clearRetainingCapacity();
    try stream.decoder.feed(stream.gpa, &stream.pending, delta);
    const fits = stream.code.items.len + stream.pending.items.len <= codemode.SOURCE_MAX;
    if (stream.decoder.state == .declined or !fits) {
        // The run stops; `finish` runs the call whole when no statement ran.
        stream.decoder.state = .declined;
        stream.end_run(true);
        return;
    }
    // Only this thread writes `code`, in the capacity reserved at the start: it never moves.
    stream.code.appendSliceAssumeCapacity(stream.pending.items);
    // After the code, more members (`params`) may follow: the rest waits for `join`.
    switch (stream.decoder.state) {
        .done, .tail => return,
        else => {},
    }
    const line_end = if (std.mem.findScalarLast(u8, stream.code.items, '\n')) |i| i + 1 else 0;
    // A resume call waits for its whole arguments: none of it runs here (the call runs
    // whole at its end). A script that names `params` waits too: they come after the code.
    const waits = resume_module.is_resume(stream.code.items) or names_params(stream.code.items);
    const end: u32 = if (waits) stream.published else @intCast(line_end);
    const io = stream.io;
    stream.mutex.lockUncancelable(io);
    defer stream.mutex.unlock(io);
    if (end > stream.published) stream.published = end;
    stream.changed.broadcast(io);
}

/// The script names `params` as a Lua identifier outside strings and comments: its run needs
/// the call's `params`, which come after the code.
pub fn names_params(code: []const u8) bool {
    var i: usize = 0;
    // Each step advances `i` by at least one byte.
    while (i < code.len) {
        const byte = code[i];
        switch (byte) {
            '\'', '"' => i = skip_short_string(code, i, byte),
            '-' => {
                if (i + 1 < code.len and code[i + 1] == '-') {
                    i = skip_comment(code, i + 2);
                } else {
                    i += 1;
                }
            },
            '[' => {
                if (Lexer.scan_long_open(code, i)) |open| {
                    i = Lexer.skip_long_close(code, open) orelse code.len;
                } else {
                    i += 1;
                }
            },
            else => {
                if (is_ident_start(byte)) {
                    const start = i;
                    i += 1;
                    while (i < code.len and is_name_byte(code[i])) : (i += 1) {}
                    if (std.mem.eql(u8, code[start..i], "params")) return true;
                } else if (std.ascii.isDigit(byte)) {
                    i += 1;
                    while (i < code.len and is_name_byte(code[i])) : (i += 1) {}
                } else {
                    i += 1;
                }
            },
        }
    }
    return false;
}

fn is_ident_start(byte: u8) bool {
    return std.ascii.isAlphabetic(byte) or byte == '_';
}

fn is_name_byte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

fn skip_short_string(code: []const u8, start: usize, quote: u8) usize {
    var i = start + 1;
    while (i < code.len) {
        const byte = code[i];
        if (byte == quote) return i + 1;
        if (byte == '\\') {
            i += 1;
            if (i < code.len) {
                const esc = code[i];
                if ((esc == '\r' or esc == '\n') and i + 1 < code.len and
                    (code[i + 1] == '\r' or code[i + 1] == '\n') and code[i + 1] != esc)
                {
                    i += 2;
                } else {
                    i += 1;
                }
            }
            continue;
        }
        if (byte == '\n' or byte == '\r') return i;
        i += 1;
    }
    return code.len;
}

fn skip_comment(code: []const u8, start: usize) usize {
    if (Lexer.scan_long_open(code, start)) |open| {
        return Lexer.skip_long_close(code, open) orelse code.len;
    }
    var i = start;
    while (i < code.len and code[i] != '\n' and code[i] != '\r') : (i += 1) {}
    return i;
}

/// Starts literal reads up to the latest complete line, if this delta added one.
fn prefetch(stream: *Stream, before: usize) Allocator.Error!void {
    if (stream.parses >= PARSES_MAX or stream.prefetched.items.len >= PREFETCH_MAX) return;
    if (before > PREFETCH_SOURCE_MAX) return;
    const delta = stream.code.items[before..];
    const line_end = std.mem.findScalarLast(u8, delta, '\n') orelse return;
    const end = before + line_end;
    if (end <= stream.parsed_len or end > PREFETCH_SOURCE_MAX) return;
    stream.parsed_len = @intCast(end);
    stream.parses += 1;
    try stream.start_reads(stream.code.items[0..end]);
}

/// Parses `prefix`; when it parses, starts its literal read calls not started yet.
fn start_reads(stream: *Stream, prefix: []const u8) Allocator.Error!void {
    if (prefix.len > PREFETCH_SOURCE_MAX) return;
    var parser: Parser = undefined;
    parser.init(stream.gpa);
    defer parser.deinit();
    // A prefix that ends inside a statement or a block does not parse: it waits for more.
    if (!try parser.parse(prefix, .{ .preserve_expressions = true })) return;
    var scratch: std.heap.ArenaAllocator = .init(stream.gpa);
    defer scratch.deinit();
    const calls = try prefetch_module.sites(scratch.allocator(), &parser.ast, stream.catalog);
    const arena = stream.memory.allocator();
    for (calls) |call| {
        if (stream.prefetched.items.len >= PREFETCH_MAX) return;
        const name = @tagName(call.tool);
        if (stream.started(name, call.args, call.structured)) continue;
        if (!stream.config.gate.allows_early(.{ .id = "", .name = name, .args = call.args }))
            continue;
        const args = try arena.dupe(u8, call.args);
        try stream.prefetched.ensureUnusedCapacity(arena, 1);
        const started_ms = std.Io.Timestamp.now(stream.io, .awake).toMilliseconds();
        const id = stream.catalog.start(
            name,
            args,
            call.structured,
            &stream.stop,
        ) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.UnknownTool => continue,
        };
        stream.prefetched.appendAssumeCapacity(.{
            .name = name,
            .args_json = args,
            .id = id,
            .structured = call.structured,
            .started_ms = started_ms,
        });
    }
}

fn started(stream: *const Stream, name: []const u8, args: []const u8, structured: bool) bool {
    for (stream.prefetched.items) |call| {
        if (call.structured == structured and std.mem.eql(u8, call.name, name) and
            std.mem.eql(u8, call.args_json, args)) return true;
    }
    return false;
}

const testing = std.testing;
// reference: src/codemode/prefetch_bench_test.odin:11
test "reference contract: parse the prefetch workload" {
    const source = "local p=\"src/\" .. \"main.odin\"; text(read{path=p});" ++
        " text(grep{path=\"src\",pattern=\"proc\"})";
    const rounds = 1000;
    const gpa = testing.allocator;
    var parser: Parser = undefined;
    parser.init(gpa);
    defer parser.deinit();
    const start = std.Io.Timestamp.now(testing.io, .awake);
    var count: usize = 0;
    for (0..rounds) |_| {
        try testing.expect(try parser.parse(source, .{ .preserve_expressions = true }));
        var memory: std.heap.ArenaAllocator = .init(gpa);
        defer memory.deinit();
        count += (try prefetch_module.sites(memory.allocator(), &parser.ast, null)).len;
    }
    const elapsed = start.durationTo(std.Io.Timestamp.now(testing.io, .awake));
    try @import("../metric.zig").line(
        "Prefetch extraction cost: {d:.3} us, candidates {d} (1000 iterations)",
        .{ @as(f64, @floatFromInt(elapsed.nanoseconds)) / 1e6, count / rounds },
    );
}

fn decode_in_pieces(text: []const u8, piece: usize) !struct { code: []u8, state: Decoder.State } {
    var decoder: Decoder = .{};
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(testing.allocator);
    var index: usize = 0;
    while (index < text.len) : (index += piece) {
        try decoder.feed(testing.allocator, &out, text[index..@min(text.len, index + piece)]);
    }
    return .{ .code = try out.toOwnedSlice(testing.allocator), .state = decoder.state };
}

test "codemode stream: the code string decodes in any pieces, escapes held until whole" {
    const args =
        \\ { "code" : "print(\"a\\tb\")\nx = '\u00e9\ud83d\ude00'" }
    ;
    const want = "print(\"a\\tb\")\nx = '\u{e9}\u{1F600}'";
    for ([_]usize{ 1, 2, 3, 5, 7, args.len }) |piece| {
        const got = try decode_in_pieces(args, piece);
        defer testing.allocator.free(got.code);
        try testing.expectEqualStrings(want, got.code);
        try testing.expectEqual(Decoder.State.done, got.state);
    }
}

test "codemode stream: another shape gives no early start" {
    for (
        [_][]const u8{
            "{\"other\":1,\"code\":\"x\"}",
            "[\"code\"]",
            "{\"code\":1}",
            "{\"code\":\"\\q\"}",
            "{\"code\":\"\\udc00\"}",
        },
    ) |args| {
        const got = try decode_in_pieces(args, 1);
        defer testing.allocator.free(got.code);
        try testing.expectEqual(Decoder.State.declined, got.state);
    }
}

const PrefetchFixture = struct {
    const Tool = catalog_module.Tool;
    const CallId = catalog_module.CallId;

    tools: []const Tool,
    starts: usize = 0,

    fn catalog(fixture: *PrefetchFixture) Catalog {
        return .{ .context = fixture, .vtable = &.{ .list = list, .start = start, .wait = wait } };
    }

    fn list(context: *anyopaque) []const Tool {
        const fixture: *PrefetchFixture = @ptrCast(@alignCast(context));
        return fixture.tools;
    }

    fn start(
        context: *anyopaque,
        _: []const u8,
        _: []const u8,
        _: catalog_module.StartOptions,
        _: *const std.atomic.Value(bool),
    ) catalog_module.StartError!CallId {
        const fixture: *PrefetchFixture = @ptrCast(@alignCast(context));
        const id: CallId = @fromBackingInt(@intCast(fixture.starts));
        fixture.starts += 1;
        return id;
    }

    fn wait(_: *anyopaque, _: CallId, _: Allocator) Allocator.Error!catalog_module.Result {
        return .{ .text = "" };
    }
};

// reference: src/codemode/prefetch_syntax_test.odin:95
test "reference contract: prefetch schema misses" {
    const tools = [_]catalog_module.Tool{.{
        .name = "read",
        .description = "",
        .schema_json = "{\"properties\":{\"path\":{},\"limit\":{}}," ++
            "\"required\":[\"path\"]}",
        .strict = true,
        .effect = .read,
    }};
    const cases = [_][]const u8{
        "read{pth=\"a\"}",
        "read{path=\"a\",ignored=1}",
        "read{limit=1}",
        "git{dir=\"a\",cwd=\"b\"}",
    };
    const gpa = testing.allocator;
    var parser: Parser = undefined;
    parser.init(gpa);
    defer parser.deinit();
    for (cases) |source| {
        try testing.expect(try parser.parse(source, .{}));
        var fixture: PrefetchFixture = .{ .tools = &tools };
        const stream = try Stream.create(gpa, testing.io, fixture.catalog(), .{
            .mode = .reads,
        });
        defer stream.destroy();
        try stream.start_reads(source);
        errdefer std.debug.print("prefetched from {s}: {any}\n", .{ source, stream.reads() });
        try testing.expectEqual(0, fixture.starts);
    }
}

// reference: src/codemode/prefetch_test.odin:8
test "ledger prefetch: literal reads before the edit have canonical arguments" {
    const source =
        "local x = \"a\"\n-- edit{path=\"in a comment\"}\n" ++
        "local s = \"run{}\"\n" ++
        "text(read{path = \"src/a.odin\", offset = 10, limit = -1})\n" ++
        "local h = grep({pattern = [=[a\\.b]=], path = 'src', " ++
        "[\"in\"] = {\"x\", 'y'}, ignoreCase = true})\n" ++
        \\read{path = x}
        \\read({path = "q"}, {structured = true})
        \\read{path = "c.odin", outline = true}
        \\git{}
        \\git{log = 3}
        \\grep{path = "a" .. "b"}
        \\edit{path = "e"}
        \\read{path = "after"}
        ;
    const tools = [_]catalog_module.Tool{
        .{ .name = "read", .description = "", .schema_json = "{}", .effect = .read },
        .{ .name = "grep", .description = "", .schema_json = "{}", .effect = .read },
        .{ .name = "git_state", .description = "", .schema_json = "{}", .effect = .read },
        .{ .name = "edit", .description = "", .schema_json = "{}", .effect = .write },
    };
    var fixture: PrefetchFixture = .{ .tools = &tools };
    const stream = try Stream.create(testing.allocator, testing.io, fixture.catalog(), .{
        .mode = .reads,
    });
    defer stream.destroy();
    try stream.start_reads(source);
    const want = [_][]const u8{
        "read {\"limit\":-1,\"offset\":10,\"path\":\"src/a.odin\"}",
        "grep {\"ignoreCase\":true,\"in\":[\"x\",\"y\"],\"path\":\"src\",\"pattern\":\"a\\\\.b\"}",
        "read {\"path\":\"a\"}",
        "read {\"path\":\"q\",\"raw\":true}",
        "read {\"outline\":true,\"path\":\"c.odin\"}",
        "git_state {}",
        "git_state {\"log\":3}",
        "grep {\"path\":\"ab\"}",
    };
    const calls = stream.reads();
    errdefer std.debug.print("prefetch calls: {any}\n", .{calls});
    try testing.expectEqual(want.len, calls.len);
    for (want, calls) |expected, got| {
        var buffer: [256]u8 = undefined;
        try testing.expectEqualStrings(
            expected,
            try std.mem.print(&buffer, "{s} {s}", .{ got.name, got.args_json }),
        );
    }
}
// reference: src/codemode/prefetch_syntax_test.odin:14
test "ledger prefetch: AST boundaries" {
    const cases = [_]struct { source: []const u8, want: []const []const u8 = &.{} }{
        .{
            .source = "local p=(\"src/\" .. \"main.odin\"); local n=(12); " ++
                "read{path=p,offset=n}",
            .want = &.{"read {\"offset\":12,\"path\":\"src/main.odin\"}"},
        },
        .{
            .source = "local p=\"a\";local p=(p .. \"b\");read{path=p}",
            .want = &.{"read {\"path\":\"ab\"}"},
        },
        .{
            .source = "local p=\"a\";read{path=p};p=\"b\";read{path=p}",
            .want = &.{"read {\"path\":\"a\"}"},
        },
        .{ .source = "local p=\"a\";local p=missing;read{path=p}" },
        .{ .source = "local read=function() end;read{path=\"a\"}" },
        .{ .source = "local p=\"a\";do local p=\"b\";read{path=p} end;read{path=p}" },
        .{ .source = "if true then read{path=\"a\"} end;read{path=\"b\"}" },
        .{ .source = "for i=1,2 do read{path=\"a\"} end;read{path=\"b\"}" },
        .{ .source = "while false do read{path=\"a\"} end;read{path=\"b\"}" },
        .{ .source = "local function f() read{path=\"a\"} end;read{path=\"b\"}" },
        .{ .source = "function f() read{path=\"a\"} end;read{path=\"b\"}" },
        .{
            .source = "local f=function() read{path=\"never\"} end;read{path=\"active\"}",
            .want = &.{"read {\"path\":\"active\"}"},
        },
        .{ .source = "local a,b=\"a\",\"b\";read{path=a}" },
        .{
            .source = "local states, tracking, attempts = {}, {}, {};" ++
                "read{path=\"a\"};read{path=\"b\"};",
            .want = &.{},
        },
        .{
            .source = "read{path=\"a\"};gate{};read{path=\"b\"}",
            .want = &.{"read {\"path\":\"a\"}"},
        },
        .{ .source = "local p=unknown();read{path=p};read{path=\"b\"}" },
        .{
            .source = "unknown(read{path=\"a\"});read{path=\"b\"}",
            .want = &.{"read {\"path\":\"a\"}"},
        },
        .{ .source = "read{path=unknown()};read{path=\"b\"}" },
        .{ .source = "local x=false and read{path=\"never\"};read{path=\"b\"}" },
        .{ .source = "local x=true or read{path=\"never\"};read{path=\"b\"}" },
        .{ .source = "local t={path=\"a\"};read(t)" },
        .{ .source = "local path=\"other\";read{[path]=\"a\"}" },
        .{
            .source = "((read)){[\"path\"]=(\"a\" .. \"b\")}",
            .want = &.{"read {\"path\":\"ab\"}"},
        },
        .{ .source = "read({path=\"a\"},edit{path=\"b\"});read{path=\"c\"}" },
        .{ .source = "read({path=\"a\"},{structured=true,limit=3})" },
        .{ .source = "read({path=\"a\"},{structured=\"yes\"})" },
        .{ .source = "read{path=\"a\",[1]=\"mixed\"}" },
        .{
            .source = "read{path=\"a\",path=\"b\",offset=nil}",
            .want = &.{"read {\"path\":\"b\"}"},
        },
        .{
            .source = "read{path=\"a\"}; -- edit{}\nlocal s=[==[edit{};" ++
                "read{path=\"fake\"}]==];read{path=\"b\"}",
            .want = &.{ "read {\"path\":\"a\"}", "read {\"path\":\"b\"}" },
        },
        .{ .source = "read{path=\"a\"}; if" },
        .{ .source = "read{path=\"a\",limit=1.5}" },
    };
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();
    for (cases) |case| {
        errdefer std.debug.print("prefetch source: {s}\n", .{case.source});
        try expect_prefetch_sites(&parser, case.source, case.want);
    }
    const source_bytes_max = 16 * 1024;
    const oversized: [source_bytes_max + 1]u8 = @splat('x');
    var too_many_nodes: [source_bytes_max]u8 = undefined;
    for (0..source_bytes_max / 4) |index| {
        too_many_nodes[index * 4 ..][0..4].* = "f();".*;
    }
    const left: [80]u8 = @splat('(');
    const right: [80]u8 = @splat(')');
    const deep = left ++ "read{path=\"a\"}" ++ right;
    for ([_][]const u8{ &oversized, &too_many_nodes, deep }) |source| {
        try expect_prefetch_sites(&parser, source, &.{});
    }
}

fn expect_prefetch_sites(parser: *Parser, source: []const u8, want: []const []const u8) !void {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const parsed = try parser.parse(source, .{ .preserve_expressions = true });
    const sites = if (parsed)
        try prefetch_module.sites(memory.allocator(), &parser.ast, null)
    else
        &.{};
    try testing.expectEqual(want.len, sites.len);
    for (want, sites) |expected, site| {
        var buffer: [256]u8 = undefined;
        const got = try std.mem.print(&buffer, "{t} {s}", .{ site.tool, site.args });
        try testing.expectEqualStrings(expected, got);
    }
}

test "codemode stream: names_params ignores strings and comments and catches real identifiers" {
    for ([_][]const u8{
        "local s = \"params\"",
        "local s = 'params'",
        "local s = \"escaped \\\"params\\\" quote\"",
        "local s = \"line\\\nparams\"",
        "local s = [[params]]",
        "local s = [=[a ]] params]=]",
        "local s = [==[json-rpc \"params\" payload]==]\ntests{}\n",
        "local s = [=[unclosed params",
        "-- params\nlocal x = 1",
        "--[[ multi\nparams\nline ]] local x = 1",
        "--[=[ nested ]] params ]=] local x = 1",
        "local s = [=wf[nested [=[params]=] and [=inner[params]=inner]]=wf]",
        "--[=doc[ tagged comment params ]=doc] local x = 1",
        "--[= short comment params\nlocal x = 1",
        "local my_params = params1 + 0params",
    }) |source| {
        errdefer std.debug.print("unexpected params hit: {s}\n", .{source});
        try testing.expect(!names_params(source));
    }
    for ([_][]const u8{
        "return params",
        "local x = params.a",
        "local s = \"a\\\\\" .. params",
        "local s = [=[a ]]=] .. params.x",
        "local s = [=wf[a ]=inner] ]=wf] .. params.x",
        "-- comment\nlocal x = params",
        "--[[ comment ]] return params.k",
        "--[=doc[ comment ]=doc] return params.k",
        "--[=\nreturn params",
        "local s = \"unclosed\nreturn params",
    }) |source| {
        errdefer std.debug.print("missed real params: {s}\n", .{source});
        try testing.expect(names_params(source));
    }
}
