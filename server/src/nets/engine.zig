//! The engine of a net run (docs/workers.md, "Semantics", "Durability and recovery"). A run is a
//! fold of its log: each change is one event, committed to project.db before the run shows
//! it, and recovery applies the same events with the same function. The public functions here
//! own the loops and the state of a run; the block runner (blocks.zig), the store (store.zig)
//! and the helpers below are leaves. The engine reads the time only from `now_ms`, which its
//! caller gives: the wall clock in the host, a clock that a test moves by hand. It never runs
//! an effect: `round` returns the operation numbers of the effect firings, the caller runs
//! each handler with the operation id and calls `settle` with the result.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const markdown = @import("markdown.zig");
const blocks = @import("blocks.zig");
const handlers = @import("handlers.zig");
const store = @import("store.zig");
const Db = @import("../store/store.zig").Db;

const Handler = handlers.Handler;
const PlaceIndex = markdown.PlaceIndex;
const TransitionIndex = markdown.TransitionIndex;
pub const RunState = store.RunState;
pub const EventKind = store.EventKind;

pub const DIGEST_HEX: u32 = 64;
/// The bindings that one transition tries in one round.
pub const BINDINGS_MAX: u32 = 64;
pub const TIMER_S_MAX: u32 = handlers.TIMER_S_MAX;
const FIRINGS_PER_SECOND_MAX: u32 = markdown.Limit.firings_per_second.max();
const MS_PER_S: i64 = std.time.ms_per_s;

pub const Error = store.Error || error{
    /// The project has `store.LIVE_RUNS_MAX` live runs.
    TooManyRuns,
    /// The log does not fold: an event names a place, a transition, a token or an operation
    /// that the run does not have.
    BadLog,
};

/// The blocks of a net: `init` and the three blocks of a transition.
pub const Block = enum { init, when, run, done };

/// One token on a place. Its text is the canonical Lua literal, owned by the run's `gpa`.
pub const Token = struct {
    place: PlaceIndex,
    text: []const u8,
};

/// One open operation: the begin commit of an effect firing, not settled yet.
pub const Op = struct {
    /// The firing number N of the operation id `RUN.N`.
    number: u32,
    transition: TransitionIndex,
    /// The bound tokens in arc order, owned by `gpa`; each text too.
    bound: []Token,
    /// The canonical literal of the handler arguments, owned by `gpa`.
    args: []const u8,
    /// A timer's deadline; 0: none.
    deadline_ms: i64 = 0,
    /// The result of a settle whose `T.done` failed, owned by `gpa`; "": none.
    res: []const u8 = "",
};

/// What recovery does with an open operation (docs/workers.md, "Recovery").
pub const Recovery = enum {
    /// The deadline is stored: `tick` settles it.
    wait_deadline,
    /// A wait only reads: the caller waits again.
    wait_again,
    /// The caller looks for the effect by its request id, the operation id, and starts it
    /// only when it finds none.
    lookup,
    /// No lookup is possible: the engine settles it as interrupted.
    interrupted,

    pub fn of(handler: Handler) Recovery {
        return switch (handler) {
            .timer => .wait_deadline,
            .wait => .wait_again,
            .worker, .msg, .ask_user => .lookup,
            .bash, .check => .interrupted,
            // A lua firing is one commit: it never leaves an operation open.
            .lua => unreachable,
        };
    }
};

/// A run in memory: the fold of its log.
pub const Run = struct {
    /// The net texts and their parses, the id and the last failure.
    arena_state: std.heap.ArenaAllocator,
    id: []const u8,
    text: []const u8 = "",
    digest: [DIGEST_HEX]u8 = @splat('0'),
    net: markdown.Net = .{ .name = "", .purpose = "", .places = &.{}, .transitions = &.{} },
    state: RunState = .running,
    seq: u32 = 0,
    /// The firings so far: the N of the last operation id.
    firings: u32 = 0,
    since_checkpoint: u32 = 0,
    /// The marking, oldest first.
    tokens: std.ArrayList(Token) = .empty,
    ops: std.ArrayList(Op) = .empty,
    /// The clock of the last firings, a ring: the rate limit. Not in the log.
    fired_ms: [FIRINGS_PER_SECOND_MAX]i64 = @splat(0),
    fired_count: u32 = 0,
    /// The text of the last failure, in the arena; "": none.
    failure: []const u8 = "",

    pub fn init(gpa: Allocator, id: []const u8) Allocator.Error!Run {
        var run: Run = .{ .arena_state = .init(gpa), .id = "" };
        errdefer run.arena_state.deinit();
        run.id = try run.arena_state.allocator().dupe(u8, id);
        return run;
    }

    pub fn deinit(run: *Run, gpa: Allocator) void {
        for (run.tokens.items) |token| gpa.free(token.text);
        run.tokens.deinit(gpa);
        for (run.ops.items) |op| free_op(gpa, op);
        run.ops.deinit(gpa);
        run.arena_state.deinit();
        run.* = undefined;
    }

    pub fn limit(run: *const Run, which: markdown.Limit) u32 {
        return run.net.limits[@backingInt(which)];
    }

    /// The tokens on places and in open operations.
    pub fn token_count(run: *const Run) u32 {
        var count: usize = run.tokens.items.len;
        for (run.ops.items) |op| count += op.bound.len;
        return @intCast(count);
    }

    /// The tokens on `place`, oldest first, as texts.
    pub fn place_tokens(
        run: *const Run,
        arena: Allocator,
        place: PlaceIndex,
    ) Allocator.Error![]const []const u8 {
        var texts: std.ArrayList([]const u8) = .empty;
        for (run.tokens.items) |token| {
            if (token.place == place) try texts.append(arena, token.text);
        }
        return texts.items;
    }

    pub fn op_index(run: *const Run, number: u32) ?usize {
        for (run.ops.items, 0..) |op, index| {
            if (op.number == number) return index;
        }
        return null;
    }

    /// The operation id `RUN.N`.
    pub fn op_id(run: *const Run, arena: Allocator, number: u32) Allocator.Error![]const u8 {
        return arena.print("{s}.{d}", .{ run.id, number });
    }

    pub fn handler_of(run: *const Run, op: Op) Handler {
        return run.net.transitions[@backingInt(op.transition)].handler;
    }
};

fn free_op(gpa: Allocator, op: Op) void {
    free_tokens(gpa, op.bound);
    gpa.free(op.args);
    gpa.free(op.res);
}

fn free_tokens(gpa: Allocator, tokens: []Token) void {
    for (tokens) |token| gpa.free(token.text);
    gpa.free(tokens);
}

/// The sha256 of the canonical text, as 64 lower-case hex digits.
pub fn digest_of(text: []const u8) [DIGEST_HEX]u8 {
    var hash: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &hash, .{});
    return std.fmt.bytesToHex(hash, .lower);
}

// ---- The event data: text at the edge of the log.

const PlaceToken = struct {
    place: []const u8,
    token: []const u8,
    /// A bound token: its position among the tokens of its place when it was taken.
    at: u32 = 0,
};

const OpData = struct {
    number: u32,
    transition: []const u8,
    bound: []const PlaceToken,
    args: []const u8,
    deadline_ms: i64 = 0,
    res: []const u8 = "",
};

const Data = struct {
    text: []const u8 = "",
    digest: []const u8 = "",
    base: []const u8 = "",
    author: []const u8 = "",
    transition: []const u8 = "",
    block: ?Block = null,
    number: u32 = 0,
    bound: []const PlaceToken = &.{},
    args: []const u8 = "",
    deadline_ms: i64 = 0,
    outputs: []const PlaceToken = &.{},
    res: []const u8 = "",
    message: []const u8 = "",
    marking: []const PlaceToken = &.{},
    ops: []const OpData = &.{},
    firings: u32 = 0,
    /// A checkpoint: the state of the run.
    state: ?RunState = null,
};

fn state_after(state: RunState, kind: EventKind) RunState {
    return switch (kind) {
        .started, .resumed => .running,
        .paused => .paused,
        .failed => .failed,
        .stopped => .stopped,
        .ended => .ended,
        .fired, .settled, .edited, .checkpoint, .messaged => state,
    };
}

/// Commits one event, then applies it: the log has each change before the run shows it. A
/// checkpoint follows when the events after the last one reach the limit `history`.
fn commit(
    run: *Run,
    gpa: Allocator,
    scratch: Allocator,
    db: Db,
    kind: EventKind,
    data: Data,
    now_ms: i64,
) Error!void {
    assert(kind != .checkpoint);
    try commit_one(run, gpa, scratch, db, kind, data, now_ms);
    if (run.since_checkpoint < run.limit(.history)) return;
    try commit_one(run, gpa, scratch, db, .checkpoint, try checkpoint_of(run, scratch), now_ms);
    assert(run.since_checkpoint == 0);
}

fn commit_one(
    run: *Run,
    gpa: Allocator,
    scratch: Allocator,
    db: Db,
    kind: EventKind,
    data: Data,
    now_ms: i64,
) Error!void {
    const json = try std.json.Stringify.valueAlloc(scratch, data, .{});
    try store.append(db, .{
        .run = run.id,
        .seq = run.seq + 1,
        .at_ms = now_ms,
        .kind = kind,
        .data = json,
        .state = state_after(run.state, kind),
        .name = if (kind == .started) run.net.name else "",
        .owner = if (kind == .started) data.author else "",
    });
    try apply(run, gpa, kind, data);
}

fn checkpoint_of(run: *const Run, scratch: Allocator) Allocator.Error!Data {
    const ops = try scratch.alloc(OpData, run.ops.items.len);
    for (run.ops.items, ops) |op, *data| {
        data.* = .{
            .number = op.number,
            .transition = run.net.transitions[@backingInt(op.transition)].name,
            .bound = try place_tokens_of(run, scratch, op.bound),
            .args = op.args,
            .deadline_ms = op.deadline_ms,
            .res = op.res,
        };
    }
    return .{
        .text = run.text,
        .digest = &run.digest,
        .marking = try place_tokens_of(run, scratch, run.tokens.items),
        .ops = ops,
        .firings = run.firings,
        .message = run.failure,
        .state = run.state,
    };
}

fn place_tokens_of(
    run: *const Run,
    scratch: Allocator,
    tokens: []const Token,
) Allocator.Error![]const PlaceToken {
    const out = try scratch.alloc(PlaceToken, tokens.len);
    for (tokens, out) |token, *item| item.* = .{
        .place = run.net.places[@backingInt(token.place)].name,
        .token = token.text,
    };
    return out;
}

/// Applies one event to the run: the fold. Recovery and the live path both come here.
fn apply(run: *Run, gpa: Allocator, kind: EventKind, data: Data) Error!void {
    run.seq += 1;
    run.since_checkpoint += 1;
    run.state = state_after(run.state, kind);
    switch (kind) {
        .started => {
            try set_text(run, data.text);
            try add_tokens(run, gpa, data.marking);
        },
        .fired => {
            const transition = transition_of(&run.net, data.transition) orelse
                return error.BadLog;
            run.firings = data.number;
            const bound = try take_tokens(run, gpa, data.bound);
            if (run.net.transitions[@backingInt(transition)].handler == .lua) {
                // The outputs can be the texts of the bound tokens: copy before the free.
                defer free_tokens(gpa, bound);
                try add_tokens(run, gpa, data.outputs);
                return;
            }
            errdefer free_tokens(gpa, bound);
            const args = try gpa.dupe(u8, data.args);
            errdefer gpa.free(args);
            try run.ops.append(gpa, .{
                .number = data.number,
                .transition = transition,
                .bound = bound,
                .args = args,
                .deadline_ms = data.deadline_ms,
            });
        },
        .settled => {
            const index = run.op_index(data.number) orelse return error.BadLog;
            free_op(gpa, run.ops.orderedRemove(index));
            try add_tokens(run, gpa, data.outputs);
        },
        .messaged => try add_tokens(run, gpa, data.outputs),
        .failed => {
            run.failure = try run.arena_state.allocator().dupe(u8, data.message);
            if (data.number == 0) return;
            const index = run.op_index(data.number) orelse return error.BadLog;
            const op = &run.ops.items[index];
            const res = try gpa.dupe(u8, data.res);
            gpa.free(op.res);
            op.res = res;
        },
        .edited => try edit_apply(run, data.text),
        .resumed => run.failure = "",
        .paused, .stopped, .ended => {},
        .checkpoint => try checkpoint_apply(run, gpa, data),
    }
}

/// Replaces the marking and the open operations with those of a checkpoint. The data can
/// hold the texts of the run itself (a live checkpoint): the new lists are made first, and
/// the old ones are freed after.
fn checkpoint_apply(run: *Run, gpa: Allocator, data: Data) Error!void {
    run.since_checkpoint = 0;
    try set_text(run, data.text);
    run.firings = data.firings;
    run.state = data.state orelse return error.BadLog;
    run.failure = try run.arena_state.allocator().dupe(u8, data.message);
    var old_tokens = run.tokens;
    var old_ops = run.ops;
    run.tokens = .empty;
    run.ops = .empty;
    defer {
        for (old_tokens.items) |token| gpa.free(token.text);
        old_tokens.deinit(gpa);
        for (old_ops.items) |op| free_op(gpa, op);
        old_ops.deinit(gpa);
    }
    try add_tokens(run, gpa, data.marking);
    try run.ops.ensureUnusedCapacity(gpa, data.ops.len);
    for (data.ops) |op_data| {
        const transition = transition_of(&run.net, op_data.transition) orelse
            return error.BadLog;
        const bound = try tokens_of(run, gpa, op_data.bound);
        errdefer free_tokens(gpa, bound);
        const args = try gpa.dupe(u8, op_data.args);
        errdefer gpa.free(args);
        run.ops.appendAssumeCapacity(.{
            .number = op_data.number,
            .transition = transition,
            .bound = bound,
            .args = args,
            .deadline_ms = op_data.deadline_ms,
            .res = try gpa.dupe(u8, op_data.res),
        });
    }
}

fn set_text(run: *Run, text: []const u8) Error!void {
    const arena = run.arena_state.allocator();
    const kept = try arena.dupe(u8, text);
    switch (try markdown.parse(arena, kept)) {
        .net => |net| run.net = net,
        .refused => return error.BadLog,
    }
    run.text = kept;
    run.digest = digest_of(kept);
}

/// The new text of an edit: the tokens and operations keep their places and transitions by
/// name. The edit check made sure that each one still exists.
fn edit_apply(run: *Run, text: []const u8) Error!void {
    const old = run.net;
    try set_text(run, text);
    for (run.tokens.items) |*token| {
        const name = old.places[@backingInt(token.place)].name;
        token.place = place_of(&run.net, name) orelse return error.BadLog;
    }
    for (run.ops.items) |*op| {
        const name = old.transitions[@backingInt(op.transition)].name;
        op.transition = transition_of(&run.net, name) orelse return error.BadLog;
        for (op.bound) |*token| {
            const place = old.places[@backingInt(token.place)].name;
            token.place = place_of(&run.net, place) orelse return error.BadLog;
        }
    }
}

fn add_tokens(run: *Run, gpa: Allocator, items: []const PlaceToken) Error!void {
    try run.tokens.ensureUnusedCapacity(gpa, items.len);
    for (items) |item| {
        const place = place_of(&run.net, item.place) orelse return error.BadLog;
        run.tokens.appendAssumeCapacity(.{ .place = place, .text = try gpa.dupe(u8, item.token) });
    }
}

fn tokens_of(run: *const Run, gpa: Allocator, items: []const PlaceToken) Error![]Token {
    const out = try gpa.alloc(Token, items.len);
    var made: usize = 0;
    errdefer free_tokens(gpa, out[0..made]);
    for (items, out) |item, *token| {
        const place = place_of(&run.net, item.place) orelse return error.BadLog;
        token.* = .{ .place = place, .text = try gpa.dupe(u8, item.token) };
        made += 1;
    }
    return out;
}

/// Takes the bound tokens off their places, each by its position on its place. The removal
/// goes from the last index to the first, so an earlier removal does not move a later one.
fn take_tokens(run: *Run, gpa: Allocator, items: []const PlaceToken) Error![]Token {
    const indices = try gpa.alloc(usize, items.len);
    defer gpa.free(indices);
    for (items, indices) |item, *index| {
        const place = place_of(&run.net, item.place) orelse return error.BadLog;
        index.* = position_index(run, place, item.at) orelse return error.BadLog;
        if (!std.mem.eql(u8, run.tokens.items[index.*].text, item.token)) return error.BadLog;
    }
    const out = try gpa.alloc(Token, items.len);
    for (indices, out) |index, *token| token.* = run.tokens.items[index];
    std.mem.sort(usize, indices, {}, std.sort.desc(usize));
    for (indices, 1..) |index, next| {
        // Two bound tokens never share a position.
        if (next < indices.len and indices[next] == index) {
            gpa.free(out);
            return error.BadLog;
        }
    }
    for (indices) |index| _ = run.tokens.orderedRemove(index);
    return out;
}

/// The index in `run.tokens` of the token at `position` among the tokens of `place`.
fn position_index(run: *const Run, place: PlaceIndex, position: u32) ?usize {
    var seen: u32 = 0;
    for (run.tokens.items, 0..) |token, index| {
        if (token.place != place) continue;
        if (seen == position) return index;
        seen += 1;
    }
    return null;
}

fn place_of(net: *const markdown.Net, name: []const u8) ?PlaceIndex {
    for (net.places, 0..) |place, index| {
        if (std.mem.eql(u8, place.name, name)) {
            const found: PlaceIndex = @fromBackingInt(@intCast(index));
            return found;
        }
    }
    return null;
}

fn transition_of(net: *const markdown.Net, name: []const u8) ?TransitionIndex {
    for (net.transitions, 0..) |transition, index| {
        if (std.mem.eql(u8, transition.name, name)) {
            const found: TransitionIndex = @fromBackingInt(@intCast(index));
            return found;
        }
    }
    return null;
}

// ---- Blocks and failures.

/// The md line of the fence of block `key` (`init` or `T.KIND`) in `text`; 0: none.
fn fence_line(text: []const u8, key: []const u8) u32 {
    var line: u32 = 1;
    var rest = text;
    while (rest.len > 0) : (line += 1) {
        const current, rest = std.mem.cutScalar(u8, rest, '\n') orelse .{ rest, "" };
        const name = std.mem.cutPrefix(u8, current, "```lua ") orelse continue;
        if (std.mem.eql(u8, name, key)) return line;
    }
    return 0;
}

/// The md line of the row of `transition` in the transitions table; 0: none.
fn row_line(text: []const u8, transition: []const u8) u32 {
    var line: u32 = 1;
    var rest = text;
    while (rest.len > 0) : (line += 1) {
        const current, rest = std.mem.cutScalar(u8, rest, '\n') orelse .{ rest, "" };
        const cells = std.mem.cutPrefix(u8, current, "| ") orelse continue;
        const name = std.mem.cutPrefix(u8, cells, transition) orelse continue;
        if (std.mem.startsWith(u8, name, " |")) return line;
    }
    return 0;
}

fn block_key(scratch: Allocator, transition: []const u8, kind: Block) Allocator.Error![]const u8 {
    if (kind == .init) return "init";
    return scratch.print("{s}.{t}", .{ transition, kind });
}

/// Runs one block of the net in `text`: its errors name the md line.
fn run_block(
    gpa: Allocator,
    scratch: Allocator,
    net: *const markdown.Net,
    text: []const u8,
    transition: []const u8,
    kind: Block,
    call: blocks.Call,
) Allocator.Error!blocks.Outcome {
    var located = call;
    located.name = try scratch.print("{s}.md", .{net.name});
    located.fence_line = fence_line(text, try block_key(scratch, transition, kind));
    return blocks.run(gpa, scratch, located);
}

/// Why a firing or a settle failed.
const Failure = struct {
    transition: []const u8,
    block: Block,
    /// The open operation whose `T.done` failed; 0: none.
    number: u32 = 0,
    res: []const u8 = "",
    message: []const u8,
    /// The message comes from the evaluator and already names the md line.
    located: bool = false,
};

/// The failure text: `NAME.md:LINE: T.KIND: MESSAGE` (docs/workers.md, "Guards and blocks").
fn failure_text(
    scratch: Allocator,
    net: *const markdown.Net,
    text: []const u8,
    failure: Failure,
) Allocator.Error![]const u8 {
    const key = try block_key(scratch, failure.transition, failure.block);
    if (failure.located) {
        // The evaluator names the chunk `NAME.md` and the md line: `NAME.md:LINE: MESSAGE`.
        const prefix = try scratch.print("{s}.md:", .{net.name});
        const after = std.mem.cutPrefix(u8, failure.message, prefix) orelse
            return failure.message;
        const line, const message = std.mem.cut(u8, after, ": ") orelse return failure.message;
        return scratch.print("{s}{s}: {s}: {s}", .{ prefix, line, key, message });
    }
    var line = fence_line(text, key);
    if (line == 0) line = row_line(text, failure.transition);
    return scratch.print("{s}.md:{d}: {s}: {s}", .{ net.name, line, key, failure.message });
}

/// The failure of a block outcome that did not return; null: it returned.
fn outcome_failure(outcome: blocks.Outcome, transition: []const u8, kind: Block) ?Failure {
    return switch (outcome) {
        .returned => null,
        .failed => |message| .{
            .transition = transition,
            .block = kind,
            .message = message,
            .located = true,
        },
        .steps => .{ .transition = transition, .block = kind, .message = blocks.STEPS_TEXT },
    };
}

/// Commits `failed`: the run stops firing.
fn fail(
    run: *Run,
    gpa: Allocator,
    scratch: Allocator,
    db: Db,
    failure: Failure,
    now_ms: i64,
) Error!void {
    try commit(run, gpa, scratch, db, .failed, .{
        .transition = failure.transition,
        .block = failure.block,
        .number = failure.number,
        .res = failure.res,
        .message = try failure_text(scratch, &run.net, run.text, failure),
    }, now_ms);
}

// ---- Start and recovery.

pub const Started = union(enum) {
    run: Run,
    /// The net does not parse: its refusals, in `arena`.
    refused: []const markdown.Refusal,
    /// `init` or a start token failed: the text, in `arena`.
    failed: []const u8,
};

pub const StartToken = struct {
    place: []const u8,
    /// The canonical Lua literal.
    token: []const u8,
};

/// Validates the net, folds `init`, adds the start tokens and commits `started`.
pub fn start(
    gpa: Allocator,
    arena: Allocator,
    db: Db,
    id: []const u8,
    text: []const u8,
    tokens: []const StartToken,
    owner: []const u8,
    now_ms: i64,
) Error!Started {
    if (try store.live_count(db) >= store.LIVE_RUNS_MAX) return error.TooManyRuns;
    const net = switch (try markdown.parse(arena, text)) {
        .net => |net| net,
        .refused => |refusals| return .{ .refused = refusals },
    };
    var canonical: Writer.Allocating = .init(arena);
    markdown.print(&net, &canonical.writer) catch return error.OutOfMemory;
    const canonical_text = canonical.written();
    var run = try Run.init(gpa, id);
    // Only a committed start keeps the run.
    var kept = false;
    defer if (!kept) run.deinit(gpa);
    run.net = net;
    var marking: std.ArrayList(PlaceToken) = .empty;
    if (net.init.len > 0) {
        const outcome = try run_block(gpa, arena, &net, canonical_text, "", .init, .{
            .block = net.init,
            .name = "",
        });
        if (outcome_failure(outcome, "", .init)) |failure| {
            return .{ .failed = try failure_text(arena, &net, canonical_text, failure) };
        }
        switch (try outputs_of(&run, arena, null, outcome.returned)) {
            .outputs => |outputs| try marking.appendSlice(arena, outputs),
            .refused => |why| return .{ .failed = try failure_text(arena, &net, canonical_text, .{
                .transition = "",
                .block = .init,
                .message = why,
            }) },
        }
    }
    for (tokens) |token| {
        if (place_of(&net, token.place) == null) {
            return .{ .failed = try arena.print("unknown place \"{s}\"", .{token.place}) };
        }
        try marking.append(arena, .{ .place = token.place, .token = token.token });
    }
    if (try marking_refusal(&run, arena, marking.items, &.{}, 0)) |why| return .{ .failed = why };
    const digest = digest_of(canonical_text);
    try commit(&run, gpa, arena, db, .started, .{
        .text = canonical_text,
        .digest = &digest,
        .marking = marking.items,
        .author = owner,
    }, now_ms);
    kept = true;
    return .{ .run = run };
}

/// Folds the log of run `id` from its last checkpoint.
pub fn recover(gpa: Allocator, db: Db, id: []const u8) Error!Run {
    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const loaded = try store.load(db, scratch, id);
    if (loaded.events.len == 0) return error.BadLog;
    const first = loaded.events[0];
    switch (first.kind) {
        .started, .checkpoint => {},
        else => return error.BadLog,
    }
    var run = try Run.init(gpa, id);
    errdefer run.deinit(gpa);
    run.seq = first.seq - 1;
    for (loaded.events) |event| {
        const data = std.json.parseFromSliceLeaky(Data, scratch, event.data, .{
            .ignore_unknown_fields = true,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.BadLog,
        };
        try apply(&run, gpa, event.kind, data);
    }
    assert(run.seq == loaded.last_seq);
    return run;
}

pub const Pending = struct {
    number: u32,
    handler: Handler,
    recovery: Recovery,
};

/// Settles each open `bash` and `check` operation as interrupted, since no lookup is
/// possible, and returns the other open operations with what recovery does with each.
pub fn recover_effects(
    run: *Run,
    gpa: Allocator,
    arena: Allocator,
    db: Db,
    now_ms: i64,
) Error![]const Pending {
    var pending: std.ArrayList(Pending) = .empty;
    var interrupted: std.ArrayList(u32) = .empty;
    for (run.ops.items) |op| {
        const handler = run.handler_of(op);
        const recovery = Recovery.of(handler);
        switch (recovery) {
            .interrupted => try interrupted.append(arena, op.number),
            .wait_deadline, .wait_again, .lookup => try pending.append(arena, .{
                .number = op.number,
                .handler = handler,
                .recovery = recovery,
            }),
        }
    }
    const res = try res_of_record(arena, .{ .outcome = .interrupted });
    for (interrupted.items) |number| {
        switch (try settle(run, gpa, db, number, res, now_ms)) {
            .settled => {},
            .failed, .unknown => break,
        }
    }
    return pending.items;
}

// ---- Firing.

pub const Progress = enum {
    /// At least one transition fired: call again.
    fired,
    /// Nothing can fire now; operations are open.
    idle,
    /// Nothing could fire and no operation was open: the run ended.
    ended,
    /// The rate limit holds the next firing: call again one second after the oldest of the
    /// last firings.
    rate_limited,
    /// A block or a limit failed the run.
    failed,
    /// The run is not running.
    not_running,
};

/// One round: the transitions in table order, each as often as it can fire. The operation
/// number of each effect firing (not a timer) goes to `began`; the caller runs its handler.
pub fn round(
    run: *Run,
    gpa: Allocator,
    db: Db,
    now_ms: i64,
    began: *std.ArrayList(u32),
) Error!Progress {
    if (run.state != .running) return .not_running;
    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    var fired: u32 = 0;
    for (0..run.net.transitions.len) |index| {
        const which: TransitionIndex = @fromBackingInt(@intCast(index));
        var tried: u32 = 0;
        // Each firing takes at least one token: the token limit bounds the firings.
        var firings: u32 = 0;
        while (firings <= run.limit(.tokens)) : (firings += 1) {
            if (run.ops.items.len >= run.limit(.open)) break;
            const found = try find_binding(run, gpa, scratch, which, &tried);
            const binding = switch (found) {
                .none => break,
                .binding => |binding| binding,
                .failed => |failure| {
                    try fail(run, gpa, scratch, db, failure, now_ms);
                    return .failed;
                },
            };
            if (!rate_open(run, now_ms)) return .rate_limited;
            const fire_result = try fire(run, gpa, scratch, which, binding, now_ms);
            switch (fire_result) {
                .failed => |failure| {
                    try fail(run, gpa, scratch, db, failure, now_ms);
                    return .failed;
                },
                .ready => |data| {
                    note_firing(run, now_ms);
                    try commit(run, gpa, scratch, db, .fired, data, now_ms);
                    fired += 1;
                    if (data.args.len > 0 and
                        run.net.transitions[@backingInt(which)].handler != .timer)
                    {
                        try began.append(gpa, data.number);
                    }
                },
            }
            _ = scratch_state.reset(.retain_capacity);
        }
    }
    if (fired > 0) return .fired;
    if (run.ops.items.len > 0) return .idle;
    try commit(run, gpa, scratch, db, .ended, .{
        .marking = try place_tokens_of(run, scratch, run.tokens.items),
    }, now_ms);
    return .ended;
}

/// Fires at most one firing of the first enabled transition of a paused run (docs/workers.md,
/// "The whole process"). The run stays paused unless it fails or ends.
pub fn step(
    run: *Run,
    gpa: Allocator,
    db: Db,
    now_ms: i64,
    began: *std.ArrayList(u32),
) Error!Progress {
    if (run.state != .paused) return .not_running;
    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    for (0..run.net.transitions.len) |index| {
        if (run.ops.items.len >= run.limit(.open)) break;
        const which: TransitionIndex = @fromBackingInt(@intCast(index));
        var tried: u32 = 0;
        const found = try find_binding(run, gpa, scratch, which, &tried);
        const binding = switch (found) {
            .none => continue,
            .binding => |binding| binding,
            .failed => |failure| {
                try fail(run, gpa, scratch, db, failure, now_ms);
                return .failed;
            },
        };
        if (!rate_open(run, now_ms)) return .rate_limited;
        const fire_result = try fire(run, gpa, scratch, which, binding, now_ms);
        switch (fire_result) {
            .failed => |failure| {
                try fail(run, gpa, scratch, db, failure, now_ms);
                return .failed;
            },
            .ready => |data| {
                note_firing(run, now_ms);
                try commit(run, gpa, scratch, db, .fired, data, now_ms);
                if (data.args.len > 0 and
                    run.net.transitions[@backingInt(which)].handler != .timer)
                {
                    try began.append(gpa, data.number);
                }
                return .fired;
            },
        }
    }
    if (run.ops.items.len > 0) return .idle;
    try commit(run, gpa, scratch, db, .ended, .{
        .marking = try place_tokens_of(run, scratch, run.tokens.items),
    }, now_ms);
    return .ended;
}

fn rate_open(run: *const Run, now_ms: i64) bool {
    const per_second = run.limit(.firings_per_second);
    if (run.fired_count < per_second) return true;
    const oldest = run.fired_ms[(run.fired_count - per_second) % FIRINGS_PER_SECOND_MAX];
    return now_ms - oldest >= MS_PER_S;
}

fn note_firing(run: *Run, now_ms: i64) void {
    run.fired_ms[run.fired_count % FIRINGS_PER_SECOND_MAX] = now_ms;
    run.fired_count +%= 1;
}

const Binding = struct {
    /// The bound tokens with their positions, in arc order.
    bound: []const PlaceToken,
    /// The `tok` literal of the blocks.
    tok: []const u8,
};

const Found = union(enum) {
    none,
    binding: Binding,
    failed: Failure,
};

/// The first binding of `transition`, oldest first, whose guard returns `true`. A binding is
/// one window of `weight` tokens per input arc; the first arc changes slowest.
fn find_binding(
    run: *const Run,
    gpa: Allocator,
    scratch: Allocator,
    transition: TransitionIndex,
    tried: *u32,
) Error!Found {
    const t = run.net.transitions[@backingInt(transition)];
    const counts = try scratch.alloc(u32, t.input.len);
    const starts = try scratch.alloc(u32, t.input.len);
    for (t.input, counts, starts) |arc, *count, *first| {
        count.* = @intCast((try run.place_tokens(scratch, arc.place)).len);
        if (count.* < arc.weight) return .none;
        first.* = 0;
    }
    while (tried.* < BINDINGS_MAX) {
        tried.* += 1;
        const binding = try binding_of(run, scratch, t, starts);
        if (t.when.len == 0) return .{ .binding = binding };
        const outcome = try run_block(gpa, scratch, &run.net, run.text, t.name, .when, .{
            .block = t.when,
            .name = "",
            .tok = binding.tok,
        });
        if (outcome_failure(outcome, t.name, .when)) |failure| return .{ .failed = failure };
        if (outcome.returned.is_true) return .{ .binding = binding };
        // The next window: the last arc moves first.
        var arc = t.input.len;
        while (arc > 0) {
            arc -= 1;
            if (starts[arc] + t.input[arc].weight < counts[arc]) {
                starts[arc] += 1;
                break;
            }
            starts[arc] = 0;
        } else return .none;
    }
    return .none;
}

fn binding_of(
    run: *const Run,
    scratch: Allocator,
    t: markdown.Transition,
    starts: []const u32,
) Allocator.Error!Binding {
    var bound: std.ArrayList(PlaceToken) = .empty;
    var texts: std.ArrayList([]const u8) = .empty;
    for (t.input, starts) |arc, first| {
        const name = run.net.places[@backingInt(arc.place)].name;
        const tokens = try run.place_tokens(scratch, arc.place);
        for (0..arc.weight) |offset| {
            const position: u32 = first + @as(u32, @intCast(offset));
            const token = tokens[position];
            try bound.append(scratch, .{ .place = name, .token = token, .at = position });
            try texts.append(scratch, tokens[position]);
        }
    }
    return .{ .bound = bound.items, .tok = try tok_literal(scratch, &run.net, t, texts.items) };
}

/// The order of the input arcs by place name: the keys of `tok` in canonical order.
const ArcOrder = struct {
    places: []const markdown.Place,
    input: []const markdown.Arc,

    fn before(order: ArcOrder, a: usize, b: usize) bool {
        const left = order.places[@backingInt(order.input[a].place)].name;
        const right = order.places[@backingInt(order.input[b].place)].name;
        return std.mem.order(u8, left, right) == .lt;
    }
};

/// The canonical literal of `tok`: `tok.PLACE` is the token (weight 1) or the list of
/// tokens (weight N). `texts` holds the bound tokens in arc order.
fn tok_literal(
    scratch: Allocator,
    net: *const markdown.Net,
    t: markdown.Transition,
    texts: []const []const u8,
) Allocator.Error![]const u8 {
    const order = try scratch.alloc(usize, t.input.len);
    const offsets = try scratch.alloc(usize, t.input.len);
    var offset: usize = 0;
    for (order, offsets, t.input, 0..) |*slot, *start_at, arc, index| {
        slot.* = index;
        start_at.* = offset;
        offset += arc.weight;
    }
    assert(offset == texts.len);
    std.mem.sort(usize, order, ArcOrder{ .places = net.places, .input = t.input }, ArcOrder.before);
    var tok: Writer.Allocating = .init(scratch);
    write_tok(&tok.writer, net, t, texts, order, offsets) catch return error.OutOfMemory;
    return tok.written();
}

fn write_tok(
    w: *Writer,
    net: *const markdown.Net,
    t: markdown.Transition,
    texts: []const []const u8,
    order: []const usize,
    offsets: []const usize,
) Writer.Error!void {
    try w.writeByte('{');
    for (order, 0..) |arc_index, written| {
        const arc = t.input[arc_index];
        const window = texts[offsets[arc_index]..][0..arc.weight];
        if (written > 0) try w.writeAll(", ");
        try w.print("{s} = ", .{net.places[@backingInt(arc.place)].name});
        if (arc.weight == 1) {
            try w.writeAll(window[0]);
            continue;
        }
        try w.writeByte('{');
        for (window, 0..) |text, position| {
            if (position > 0) try w.writeAll(", ");
            try w.writeAll(text);
        }
        try w.writeByte('}');
    }
    try w.writeByte('}');
}

const Fired = union(enum) {
    /// The data of the `fired` event.
    ready: Data,
    failed: Failure,
};

/// The `fired` event of `transition` with `binding`, from its run block: the outputs of a
/// `lua` transition, the arguments and the deadline of an effect.
fn fire(
    run: *const Run,
    gpa: Allocator,
    scratch: Allocator,
    transition: TransitionIndex,
    binding: Binding,
    now_ms: i64,
) Error!Fired {
    const t = run.net.transitions[@backingInt(transition)];
    const number = run.firings + 1;
    const is_lua = t.handler == .lua;
    // The parser lets only a lua transition with one input token go without a run block: it
    // copies the token to each output place.
    if (t.run.len == 0) {
        assert(is_lua and binding.bound.len == 1);
        const outputs = try copies(run, scratch, t, binding.bound[0].token);
        if (try marking_refusal(run, scratch, outputs, binding.bound, 0)) |why| {
            return .{ .failed = .{ .transition = t.name, .block = .run, .message = why } };
        }
        return .{ .ready = .{
            .transition = t.name,
            .number = number,
            .bound = binding.bound,
            .outputs = outputs,
        } };
    }
    const outcome = try run_block(gpa, scratch, &run.net, run.text, t.name, .run, .{
        .block = t.run,
        .name = "",
        .tok = binding.tok,
        .op = if (is_lua) "" else try run.op_id(scratch, number),
    });
    if (outcome_failure(outcome, t.name, .run)) |failure| return .{ .failed = failure };
    if (is_lua) {
        const outputs = switch (try outputs_of(run, scratch, transition, outcome.returned)) {
            .outputs => |outputs| outputs,
            .refused => |why| return .{ .failed = .{
                .transition = t.name,
                .block = .run,
                .message = why,
            } },
        };
        if (try marking_refusal(run, scratch, outputs, binding.bound, 0)) |why| {
            return .{ .failed = .{ .transition = t.name, .block = .run, .message = why } };
        }
        return .{ .ready = .{
            .transition = t.name,
            .number = number,
            .bound = binding.bound,
            .outputs = outputs,
        } };
    }
    const parsed = switch (handlers.parse_args(t.handler, outcome.returned)) {
        .args => |args| args,
        .refused => |why| return .{ .failed = .{
            .transition = t.name,
            .block = .run,
            .message = try why.text(scratch, t.handler),
        } },
    };
    const deadline_ms = switch (parsed) {
        .timer => |timer_args| handlers.timer_deadline_ms(now_ms, timer_args),
        else => 0,
    };
    return .{ .ready = .{
        .transition = t.name,
        .number = number,
        .bound = binding.bound,
        .args = outcome.returned.literal,
        .deadline_ms = deadline_ms,
    } };
}

/// Parses a stored canonical `op.args` literal into typed handler arguments through the one
/// Lua evaluator (for `N4` / host effect runners).
pub fn parse_op_args(
    gpa: Allocator,
    arena: Allocator,
    handler: Handler,
    args_literal: []const u8,
) Allocator.Error!handlers.ParsedArgs {
    assert(handler != .lua);
    if (args_literal.len == 0) return .{ .refused = .not_table };
    const block = try std.mem.concat(arena, u8, &.{ "return ", args_literal, "\n" });
    const outcome = try blocks.run(gpa, arena, .{
        .block = block,
        .name = "args",
    });
    return switch (outcome) {
        .returned => |returned| handlers.parse_args(handler, returned),
        .failed, .steps => .{ .refused = .not_table },
    };
}

const OutputsOf = union(enum) {
    outputs: []const PlaceToken,
    refused: []const u8,
};

/// The outputs table `{PLACE = {TOKEN, ...}}` of a block, in the order of the output places
/// of `transition` (null: `init`, any place, in key order).
fn outputs_of(
    run: *const Run,
    scratch: Allocator,
    transition: ?TransitionIndex,
    returned: blocks.Returned,
) Allocator.Error!OutputsOf {
    if (returned.not_token) |reason| return .{ .refused = reason.text() };
    if (!returned.is_table or returned.other_keys) {
        return .{ .refused = "the outputs must be a table of places" };
    }
    const owner = if (transition) |which| run.net.transitions[@backingInt(which)].name else "init";
    var outputs: std.ArrayList(PlaceToken) = .empty;
    for (returned.fields) |field| {
        const place = place_of(&run.net, field.key);
        const allowed = if (transition) |which| output_of(run, which, place) else place != null;
        if (!allowed) return .{ .refused = try scratch.print(
            "\"{s}\" is not an output place of {s}",
            .{ field.key, owner },
        ) };
        const items = field.items orelse return .{ .refused = try scratch.print(
            "the value of \"{s}\" must be a list of tokens",
            .{field.key},
        ) };
        for (items) |item| try outputs.append(scratch, .{ .place = field.key, .token = item });
    }
    const which = transition orelse return .{ .outputs = outputs.items };
    // The order of the output places of the transition: the fold does not depend on the
    // order of the table keys.
    var ordered: std.ArrayList(PlaceToken) = .empty;
    for (run.net.transitions[@backingInt(which)].output) |place| {
        const name = run.net.places[@backingInt(place)].name;
        for (outputs.items) |item| {
            if (std.mem.eql(u8, item.place, name)) try ordered.append(scratch, item);
        }
    }
    return .{ .outputs = ordered.items };
}

fn output_of(run: *const Run, transition: TransitionIndex, place: ?PlaceIndex) bool {
    const found = place orelse return false;
    for (run.net.transitions[@backingInt(transition)].output) |output| {
        if (output == found) return true;
    }
    return false;
}

/// The limit that new tokens on places would break: the token size, a capacity, the tokens
/// of the run. `leaving_places` leaves places in this commit; `leaving_ops` closes open ops.
fn marking_refusal(
    run: *const Run,
    scratch: Allocator,
    adding: []const PlaceToken,
    leaving_places: []const PlaceToken,
    leaving_ops: usize,
) Allocator.Error!?[]const u8 {
    const token_bytes = run.limit(.token_bytes);
    for (adding) |item| {
        // A list item that is not a token has no literal.
        if (item.token.len == 0) return "a token must be a boolean, a number, a string or a table";
        if (item.token.len > token_bytes) return try scratch.print(
            "a token of \"{s}\" has more than {d} bytes",
            .{ item.place, token_bytes },
        );
    }
    assert(run.token_count() >= leaving_places.len + leaving_ops);
    const total = run.token_count() - leaving_places.len - leaving_ops + adding.len;
    if (total > run.limit(.tokens)) {
        return try scratch.print("the run holds more than {d} tokens", .{run.limit(.tokens)});
    }
    for (run.net.places, 0..) |place, index| {
        if (place.capacity == markdown.CAPACITY_NONE) continue;
        const which: PlaceIndex = @fromBackingInt(@intCast(index));
        var count: usize = 0;
        for (run.tokens.items) |token| {
            if (token.place == which) count += 1;
        }
        for (leaving_places) |item| {
            if (std.mem.eql(u8, item.place, place.name)) {
                assert(count > 0);
                count -= 1;
            }
        }
        for (adding) |item| {
            if (std.mem.eql(u8, item.place, place.name)) count += 1;
        }
        if (count > place.capacity) return try scratch.print(
            "the place \"{s}\" is full (capacity {d})",
            .{ place.name, place.capacity },
        );
    }
    return null;
}

/// A transition with no `done` block: each output place gets the result. A lua transition
/// with no `run` block: each output place gets the input token.
fn copies(
    run: *const Run,
    scratch: Allocator,
    t: markdown.Transition,
    res: []const u8,
) Allocator.Error![]const PlaceToken {
    const out = try scratch.alloc(PlaceToken, t.output.len);
    for (t.output, out) |place, *item| item.* = .{
        .place = run.net.places[@backingInt(place)].name,
        .token = res,
    };
    return out;
}

// ---- Settle, timers and controls.

pub const Settled = enum {
    /// The outputs are on their places and the operation is closed.
    settled,
    /// `T.done` or a limit failed: the operation stays open with its result.
    failed,
    /// No open operation has this number, or the run is stopped or ended.
    unknown,
};

/// The settle commit of operation `number` with the result literal `res`: `T.done` gives the
/// outputs, or each output place gets `res`.
pub fn settle(
    run: *Run,
    gpa: Allocator,
    db: Db,
    number: u32,
    res: []const u8,
    now_ms: i64,
) Error!Settled {
    switch (run.state) {
        .running, .paused, .failed => {},
        .stopped, .ended => return .unknown,
    }
    const index = run.op_index(number) orelse return .unknown;
    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const op = run.ops.items[index];
    const t = run.net.transitions[@backingInt(op.transition)];
    const settled = try settle_outputs(run, gpa, scratch, op, res);
    const outputs = switch (settled) {
        .ready => |outputs| outputs,
        .failed => |message| {
            try fail(run, gpa, scratch, db, .{
                .transition = t.name,
                .block = .done,
                .number = number,
                .res = res,
                .message = message.text,
                .located = message.located,
            }, now_ms);
            return .failed;
        },
    };
    try commit(run, gpa, scratch, db, .settled, .{
        .number = number,
        .res = res,
        .outputs = outputs,
    }, now_ms);
    return .settled;
}

/// Settles each open operation as interrupted before a stop (docs/workers.md, "The whole process").
/// A worker's status is `cancelled`. An operation whose `T.done` failed keeps its result.
fn interrupt_open(run: *Run, gpa: Allocator, scratch: Allocator, db: Db, now_ms: i64) Error!void {
    var numbers: std.ArrayList(u32) = .empty;
    for (run.ops.items) |op| {
        if (op.res.len == 0) try numbers.append(scratch, op.number);
    }
    for (numbers.items) |number| {
        const index = run.op_index(number) orelse continue;
        const res = switch (run.handler_of(run.ops.items[index])) {
            .bash, .check => try res_of_record(scratch, .{ .outcome = .interrupted }),
            .worker => try res_of_record(scratch, .{
                .outcome = .interrupted,
                .status = .cancelled,
            }),
            .msg => try res_of_msg(scratch, .{ .outcome = .interrupted }),
            .ask_user => try res_of_ask_user(scratch, .{ .outcome = .interrupted }),
            .wait => try res_of_wait(scratch, .{ .outcome = .interrupted }),
            .timer => "{outcome = \"interrupted\"}",
            .lua => unreachable,
        };
        // A failed `T.done` fails the run; the stop still ends it.
        _ = try settle(run, gpa, db, number, res, now_ms);
    }
}

const SettleOutputs = union(enum) {
    ready: []const PlaceToken,
    failed: struct { text: []const u8, located: bool = false },
};

/// The outputs of a settle: from `T.done`, or `res` on each output place; then the limits.
fn settle_outputs(
    run: *const Run,
    gpa: Allocator,
    scratch: Allocator,
    op: Op,
    res: []const u8,
) Error!SettleOutputs {
    const t = run.net.transitions[@backingInt(op.transition)];
    var outputs: []const PlaceToken = undefined;
    if (t.done.len > 0) {
        const texts = try scratch.alloc([]const u8, op.bound.len);
        for (op.bound, texts) |token, *text| text.* = token.text;
        const outcome = try run_block(gpa, scratch, &run.net, run.text, t.name, .done, .{
            .block = t.done,
            .name = "",
            .tok = try tok_literal(scratch, &run.net, t, texts),
            .res = res,
            .op = try run.op_id(scratch, op.number),
        });
        if (outcome_failure(outcome, t.name, .done)) |failure| {
            return .{ .failed = .{ .text = failure.message, .located = failure.located } };
        }
        outputs = switch (try outputs_of(run, scratch, op.transition, outcome.returned)) {
            .outputs => |found| found,
            .refused => |why| return .{ .failed = .{ .text = why } },
        };
    } else {
        outputs = try copies(run, scratch, t, res);
    }
    if (try marking_refusal(run, scratch, outputs, &.{}, op.bound.len)) |why| {
        return .{ .failed = .{ .text = why } };
    }
    return .{ .ready = outputs };
}

/// Settles each timer whose deadline the clock reached. A deadline in the past (after a
/// restart) settles once, at once. Returns the number of timers it settled.
pub fn tick(run: *Run, gpa: Allocator, db: Db, now_ms: i64) Error!u32 {
    var settled: u32 = 0;
    var index: usize = 0;
    while (index < run.ops.items.len) {
        switch (run.state) {
            .running, .paused => {},
            .failed, .stopped, .ended => return settled,
        }
        const op = run.ops.items[index];
        const due = run.handler_of(op) == .timer and op.deadline_ms <= now_ms;
        if (!due or op.res.len > 0) {
            index += 1;
            continue;
        }
        var scratch_state: std.heap.ArenaAllocator = .init(gpa);
        defer scratch_state.deinit();
        const res = try res_of_timer(
            scratch_state.allocator(),
            handlers.timer_result(op.deadline_ms),
        );
        switch (try settle(run, gpa, db, op.number, res, now_ms)) {
            .settled => settled += 1,
            .failed, .unknown => return settled,
        }
    }
    return settled;
}

/// The earliest deadline of an open timer; null: none.
pub fn next_deadline(run: *const Run) ?i64 {
    var earliest: ?i64 = null;
    for (run.ops.items) |op| {
        if (run.handler_of(op) != .timer or op.res.len > 0) continue;
        if (earliest == null or op.deadline_ms < earliest.?) earliest = op.deadline_ms;
    }
    return earliest;
}

pub const Control = enum { pause, resume_run, stop };

/// Pauses, resumes or stops the run; false: the state does not allow it. A resume settles
/// again each operation whose `T.done` failed, on the same result: the effect does not run
/// again.
pub fn control(
    run: *Run,
    gpa: Allocator,
    db: Db,
    which: Control,
    author: []const u8,
    now_ms: i64,
) Error!bool {
    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const kind: EventKind = switch (which) {
        .pause => if (run.state == .running) .paused else return false,
        .resume_run => switch (run.state) {
            .paused, .failed => .resumed,
            .running, .stopped, .ended => return false,
        },
        .stop => switch (run.state) {
            .running, .paused, .failed => .stopped,
            .stopped, .ended => return false,
        },
    };
    if (kind == .stopped) try interrupt_open(run, gpa, scratch, db, now_ms);
    try commit(run, gpa, scratch, db, kind, .{ .author = author }, now_ms);
    if (kind != .resumed) return true;
    var index: usize = 0;
    while (index < run.ops.items.len) {
        const op = run.ops.items[index];
        if (op.res.len == 0) {
            index += 1;
            continue;
        }
        const res = try scratch.dupe(u8, op.res);
        switch (try settle(run, gpa, db, op.number, res, now_ms)) {
            .settled => {},
            .failed, .unknown => return true,
        }
    }
    return true;
}

pub const Put = union(enum) {
    put,
    /// The run is stopped or ended.
    not_live,
    /// The place is not in the `## Inbox` table.
    no_inbox,
    /// The token breaks a limit of the run: the text.
    refused: []const u8,
};

/// Puts one token on an inbox place: a message to the run (docs/workers.md, "Inbox"). A paused
/// or failed run keeps the token until it runs again.
pub fn put_message(
    run: *Run,
    gpa: Allocator,
    arena: Allocator,
    db: Db,
    place: []const u8,
    token: []const u8,
    author: []const u8,
    now_ms: i64,
) Error!Put {
    switch (run.state) {
        .running, .paused, .failed => {},
        .stopped, .ended => return .not_live,
    }
    const which = place_of(&run.net, place) orelse return .no_inbox;
    if (run.net.places[@backingInt(which)].inbox == null) return .no_inbox;
    const adding = [_]PlaceToken{.{ .place = place, .token = token }};
    if (try marking_refusal(run, arena, &adding, &.{}, 0)) |why| return .{ .refused = why };
    try commit(run, gpa, arena, db, .messaged, .{ .author = author, .outputs = &adding }, now_ms);
    return .put;
}

pub const Edited = union(enum) {
    edited,
    /// The edit is based on another digest, or the new text breaks the run: the text.
    refused: []const u8,
    /// The new text does not parse.
    invalid: []const markdown.Refusal,
};

/// Commits a new text when `base` is the current digest. The marking and the open operations
/// stay; a place with tokens and a transition with open operations must stay.
pub fn edit(
    run: *Run,
    gpa: Allocator,
    arena: Allocator,
    db: Db,
    text: []const u8,
    base: []const u8,
    author: []const u8,
    now_ms: i64,
) Error!Edited {
    switch (run.state) {
        .running, .paused, .failed => {},
        .stopped, .ended => return .{ .refused = "the run is not live" },
    }
    if (!std.mem.eql(u8, base, &run.digest)) return .{ .refused = try arena.print(
        "stale edit: the net is at {s} and the edit is based on {s}; read it again",
        .{ &run.digest, base },
    ) };
    const net = switch (try markdown.parse(arena, text)) {
        .net => |net| net,
        .refused => |refusals| return .{ .invalid = refusals },
    };
    for (run.net.places, 0..) |place, index| {
        const which: PlaceIndex = @fromBackingInt(@intCast(index));
        var count: usize = 0;
        for (run.tokens.items) |token| {
            if (token.place == which) count += 1;
        }
        for (run.ops.items) |op| {
            for (op.bound) |token| {
                if (token.place == which) count += 1;
            }
        }
        if (count == 0) continue;
        if (place_of(&net, place.name) != null) continue;
        return .{ .refused = try arena.print(
            "the place \"{s}\" holds {d} tokens",
            .{ place.name, count },
        ) };
    }
    for (run.net.transitions, 0..) |transition, index| {
        var open: u32 = 0;
        for (run.ops.items) |op| {
            if (@backingInt(op.transition) == index) open += 1;
        }
        if (open == 0) continue;
        const next_index = transition_of(&net, transition.name) orelse return .{
            .refused = try arena.print(
                "the transition \"{s}\" has {d} open operations",
                .{ transition.name, open },
            ),
        };
        const next = net.transitions[@backingInt(next_index)];
        const same = next.handler == transition.handler and
            same_inputs(&run.net, transition.input, &net, next.input);
        if (same) continue;
        return .{ .refused = try arena.print(
            "the transition \"{s}\" has {d} open operations",
            .{ transition.name, open },
        ) };
    }
    var canonical: Writer.Allocating = .init(arena);
    markdown.print(&net, &canonical.writer) catch return error.OutOfMemory;
    const digest = digest_of(canonical.written());
    try commit(run, gpa, arena, db, .edited, .{
        .text = canonical.written(),
        .digest = &digest,
        .base = base,
        .author = author,
    }, now_ms);
    return .edited;
}

fn same_inputs(
    old_net: *const markdown.Net,
    old_arcs: []const markdown.Arc,
    new_net: *const markdown.Net,
    new_arcs: []const markdown.Arc,
) bool {
    if (old_arcs.len != new_arcs.len) return false;
    for (old_arcs, new_arcs) |old_arc, new_arc| {
        if (old_arc.weight != new_arc.weight) return false;
        const old_name = old_net.places[@backingInt(old_arc.place)].name;
        const new_name = new_net.places[@backingInt(new_arc.place)].name;
        if (!std.mem.eql(u8, old_name, new_name)) return false;
    }
    return true;
}

// ---- Results.

/// The `res` literal of any effect handler result, with sorted keys (docs/workers.md, "Handlers").
pub fn res_of(arena: Allocator, result: handlers.Result) Allocator.Error![]const u8 {
    return switch (result) {
        .record => |record| res_of_record(arena, record),
        .msg => |given| res_of_msg(arena, given),
        .ask_user => |given| res_of_ask_user(arena, given),
        .wait => |given| res_of_wait(arena, given),
        .timer => |given| res_of_timer(arena, given),
    };
}

/// The `res` literal of a handler record (`bash`, `check`, `worker`): sorted keys.
pub fn res_of_record(arena: Allocator, record: handlers.Record) Allocator.Error![]const u8 {
    var text: Writer.Allocating = .init(arena);
    write_record(&text.writer, record) catch return error.OutOfMemory;
    return text.written();
}

/// The `res` literal of a `msg` result: `{id, outcome, state[, tail]}` with sorted keys.
pub fn res_of_msg(arena: Allocator, result: handlers.MsgResult) Allocator.Error![]const u8 {
    var text: Writer.Allocating = .init(arena);
    write_msg(&text.writer, result) catch return error.OutOfMemory;
    return text.written();
}

/// The `res` literal of an `ask_user` result: `{answer, outcome[, tail]}` with sorted keys.
pub fn res_of_ask_user(
    arena: Allocator,
    result: handlers.AskUserResult,
) Allocator.Error![]const u8 {
    var text: Writer.Allocating = .init(arena);
    write_ask_user(&text.writer, result) catch return error.OutOfMemory;
    return text.written();
}

/// The `res` literal of a `wait` result: `{ended, outcome[, tail]}` with sorted keys.
pub fn res_of_wait(arena: Allocator, result: handlers.WaitResult) Allocator.Error![]const u8 {
    var text: Writer.Allocating = .init(arena);
    write_wait(&text.writer, result) catch return error.OutOfMemory;
    return text.written();
}

/// The `res` literal of a `timer` result: `{at = N}`.
pub fn res_of_timer(arena: Allocator, result: handlers.TimerResult) Allocator.Error![]const u8 {
    return arena.print("{{at = {d}}}", .{result.at});
}

fn write_msg(w: *Writer, result: handlers.MsgResult) Writer.Error!void {
    try w.print("{{id = {d}, outcome = \"{t}\", state = ", .{ result.id, result.outcome });
    const state = switch (result.state) {
        .none => "",
        .queued, .delivered, .answered, .resumed, .undeliverable => @tagName(result.state),
    };
    try blocks.write_string(w, state);
    if (result.tail.len > 0 or result.outcome != .ok) {
        try w.writeAll(", tail = ");
        try blocks.write_string(w, result.tail);
    }
    try w.writeByte('}');
}

fn write_ask_user(w: *Writer, result: handlers.AskUserResult) Writer.Error!void {
    try w.writeAll("{answer = ");
    try blocks.write_string(w, result.answer);
    try w.print(", outcome = \"{t}\"", .{result.outcome});
    if (result.tail.len > 0 or result.outcome != .ok) {
        try w.writeAll(", tail = ");
        try blocks.write_string(w, result.tail);
    }
    try w.writeByte('}');
}

fn write_wait(w: *Writer, result: handlers.WaitResult) Writer.Error!void {
    try w.writeAll("{ended = {");
    for (result.ended, 0..) |entry, index| {
        if (index > 0) try w.writeAll(", ");
        try w.writeAll("{run = ");
        try blocks.write_string(w, entry.run);
        try w.writeAll(", status = ");
        const status = switch (entry.status) {
            .none, .running => "",
            .pass, .issues, .blocked, .failed, .cancelled => @tagName(entry.status),
        };
        try blocks.write_string(w, status);
        try w.writeByte('}');
    }
    try w.print("}}, outcome = \"{t}\"", .{result.outcome});
    if (result.tail.len > 0 or result.outcome != .ok) {
        try w.writeAll(", tail = ");
        try blocks.write_string(w, result.tail);
    }
    try w.writeByte('}');
}

fn write_record(w: *Writer, record: handlers.Record) Writer.Error!void {
    try w.writeAll("{branch = ");
    try blocks.write_string(w, record.branch);
    try w.print(", dirty = {}, exit = {d}, failed = {d}, kind = \"{t}\", ms = {d}, ", .{
        record.dirty,
        record.exit_code,
        record.counts.failed,
        record.check_kind,
        record.duration_ms,
    });
    try w.print("outcome = \"{t}\", passed = {d}, run = ", .{
        record.outcome,
        record.counts.passed,
    });
    try blocks.write_string(w, record.run);
    try w.print(", skipped = {d}, status = ", .{record.counts.skipped});
    const status = switch (record.status) {
        .none, .running => "",
        .pass, .issues, .blocked, .failed, .cancelled => @tagName(record.status),
    };
    try blocks.write_string(w, status);
    try w.writeAll(", tail = ");
    try blocks.write_string(w, record.tail);
    try w.writeAll(", tip = ");
    try blocks.write_string(w, record.tip);
    try w.writeAll(", worktree = ");
    try blocks.write_string(w, record.worktree);
    try w.writeByte('}');
}
