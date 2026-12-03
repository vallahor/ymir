//! Wire handlers for durable nets (`x-ymir/net/list`, `get`, `edit`, `control`).
//! Reads and mutates runs in `project.db` through `nets/store.zig` and `nets/engine.zig`,
//! mapping closed sets through exhaustive switches with no string comparisons.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const protocol = @import("../wire/protocol.zig");
const store = @import("../store/store.zig");
const nets = @import("../nets/root.zig");
const net_store = nets.store;
const engine = nets.engine;
const handlers = nets.handlers;
const Coordinator = @import("../workers/tools.zig");

pub const Error = engine.Error;

pub const GetOutcome = union(enum) {
    found: protocol.XNetGetResult,
    not_found,
};

pub const EditOutcome = union(enum) {
    replied: struct {
        result: protocol.XNetEditResult,
        event: ?protocol.XNetUpdatedData = null,
    },
    not_found,
};

pub const ControlOutcome = union(enum) {
    replied: struct {
        result: protocol.XNetControlResult,
        event: ?protocol.XNetUpdatedData = null,
    },
    not_found,
    conflict: []const u8,
};

pub fn list(
    db: store.Db,
    arena: Allocator,
    state: ?protocol.XNetRunState,
    limit: u32,
) net_store.Error!protocol.XNetListResult {
    assert(limit >= 1 and limit <= net_store.LIST_LIMIT_MAX);
    const wanted: ?net_store.RunState = if (state) |s| store_state(s) else null;
    const rows = try net_store.list_runs(db, arena, wanted, limit);
    const out = try arena.alloc(protocol.XNetRunSummary, rows.len);
    for (rows, out) |row, *dst| {
        dst.* = .{
            .run = row.run,
            .name = row.name,
            .owner = row.owner,
            .state = wire_state(row.state),
            .started = row.started,
            .updated = row.updated,
        };
    }
    return .{ .runs = out };
}

pub fn get(
    gpa: Allocator,
    arena: Allocator,
    db: store.Db,
    run_id: []const u8,
    log_limit: u32,
) Error!GetOutcome {
    assert(run_id.len > 0);
    assert(log_limit >= 1 and log_limit <= net_store.LOG_LIMIT_MAX);
    if (try net_store.get_run(db, arena, run_id) == null) return .not_found;
    var run = try engine.recover(gpa, db, run_id);
    defer run.deinit(gpa);
    const events = try net_store.recent_events(db, arena, run_id, log_limit);
    return .{ .found = try snapshot(arena, &run, events) };
}

pub fn edit(
    gpa: Allocator,
    arena: Allocator,
    db: store.Db,
    params: protocol.XNetEditParams,
    author: []const u8,
    now_ms: i64,
) Error!EditOutcome {
    assert(params.run.len > 0);
    if (try net_store.get_run(db, arena, params.run) == null) return .not_found;
    var run = try engine.recover(gpa, db, params.run);
    defer run.deinit(gpa);
    const edited = try engine.edit(
        &run,
        gpa,
        arena,
        db,
        params.markdown,
        params.base,
        author,
        now_ms,
    );
    const digest = try arena.dupe(u8, &run.digest);
    const state = wire_state(run.state);
    switch (edited) {
        .edited => {
            const event_data = try updated_event(arena, &run, .edited);
            return .{ .replied = .{
                .result = .{
                    .ok = true,
                    .run = try arena.dupe(u8, run.id),
                    .digest = digest,
                    .state = state,
                    .refusals = &.{},
                },
                .event = event_data,
            } };
        },
        .refused => |message| {
            const kind: protocol.XNetRefusalKind = classify_refusal(&run, params.base);
            const refusals = try arena.alloc(protocol.XNetRefusal, 1);
            refusals[0] = .{
                .line = 0,
                .kind = kind,
                .text = try arena.dupe(u8, message),
            };
            return .{ .replied = .{
                .result = .{
                    .ok = false,
                    .run = try arena.dupe(u8, run.id),
                    .digest = digest,
                    .state = state,
                    .refusals = refusals,
                },
                .event = null,
            } };
        },
        .invalid => |items| {
            const refusals = try arena.alloc(protocol.XNetRefusal, items.len);
            for (items, refusals) |item, *dst| {
                dst.* = .{
                    .line = item.line,
                    .kind = .parse,
                    .text = try arena.dupe(u8, item.text),
                };
            }
            return .{ .replied = .{
                .result = .{
                    .ok = false,
                    .run = try arena.dupe(u8, run.id),
                    .digest = digest,
                    .state = state,
                    .refusals = refusals,
                },
                .event = null,
            } };
        },
    }
}

pub fn control(
    gpa: Allocator,
    arena: Allocator,
    db: store.Db,
    params: protocol.XNetControlParams,
    author: []const u8,
    now_ms: i64,
    /// Ends the worker runs of the open worker operations on a stop; null: none to end.
    coordinator: ?*Coordinator,
) Error!ControlOutcome {
    assert(params.run.len > 0);
    if (try net_store.get_run(db, arena, params.run) == null) return .not_found;
    var run = try engine.recover(gpa, db, params.run);
    defer run.deinit(gpa);
    if (params.action == .stop) if (coordinator) |owner| {
        try handlers.cancel_open_workers(arena, owner, &run);
    };
    switch (params.action) {
        .pause, .@"resume", .stop => {
            const which: engine.Control = switch (params.action) {
                .pause => .pause,
                .@"resume" => .resume_run,
                .stop => .stop,
                .step => unreachable,
            };
            const changed = try engine.control(&run, gpa, db, which, author, now_ms);
            if (!changed) {
                return .{ .conflict = try arena.print(
                    "cannot {s} net run in state {s}",
                    .{ @tagName(params.action), @tagName(run.state) },
                ) };
            }
            const kind: protocol.XNetEventKind = switch (params.action) {
                .pause => .paused,
                .@"resume" => if (run.state == .failed) .failed else .resumed,
                .stop => .stopped,
                .step => unreachable,
            };
            const event_data = try updated_event(arena, &run, kind);
            return .{ .replied = .{
                .result = try control_result(arena, &run, null),
                .event = event_data,
            } };
        },
        .step => {
            if (run.state != .paused) {
                return .{ .conflict = try arena.print(
                    "cannot step net run in state {s}: pause it first",
                    .{@tagName(run.state)},
                ) };
            }
            var began: std.ArrayList(u32) = .empty;
            defer began.deinit(gpa);
            const progress = try engine.step(&run, gpa, db, now_ms, &began);
            const event_kind: ?protocol.XNetEventKind = switch (progress) {
                .fired => .fired,
                .ended => .ended,
                .failed => .failed,
                .idle, .rate_limited, .not_running => null,
            };
            const event_data: ?protocol.XNetUpdatedData = if (event_kind) |kind|
                try updated_event(arena, &run, kind)
            else
                null;
            return .{ .replied = .{
                .result = try control_result(arena, &run, wire_progress(progress)),
                .event = event_data,
            } };
        },
    }
}

fn classify_refusal(run: *const engine.Run, base: []const u8) protocol.XNetRefusalKind {
    switch (run.state) {
        .stopped, .ended => return .not_live,
        .running, .paused, .failed => {},
    }
    if (!std.mem.eql(u8, base, &run.digest)) return .stale;
    return .in_use;
}

fn control_result(
    arena: Allocator,
    run: *const engine.Run,
    progress: ?protocol.XNetProgress,
) Allocator.Error!protocol.XNetControlResult {
    return .{
        .run = try arena.dupe(u8, run.id),
        .state = wire_state(run.state),
        .digest = try arena.dupe(u8, &run.digest),
        .net_seq = run.seq,
        .firings = run.firings,
        .progress = progress,
        .@"error" = try arena.dupe(u8, run.failure),
    };
}

fn updated_event(
    arena: Allocator,
    run: *const engine.Run,
    kind: protocol.XNetEventKind,
) Allocator.Error!protocol.XNetUpdatedData {
    return .{
        .run = try arena.dupe(u8, run.id),
        .name = try arena.dupe(u8, run.net.name),
        .kind = kind,
        .state = wire_state(run.state),
        .digest = try arena.dupe(u8, &run.digest),
        .net_seq = run.seq,
        .firings = run.firings,
        .@"error" = try arena.dupe(u8, run.failure),
    };
}

fn snapshot(
    arena: Allocator,
    run: *const engine.Run,
    events: []const net_store.Event,
) Allocator.Error!protocol.XNetGetResult {
    const places = try arena.alloc(protocol.XNetPlace, run.net.places.len);
    for (run.net.places, 0..) |place, index| {
        const which: nets.markdown.PlaceIndex = @fromBackingInt(@intCast(index));
        const raw_tokens = try run.place_tokens(arena, which);
        const tokens = try arena.alloc([]const u8, raw_tokens.len);
        for (raw_tokens, tokens) |tok, *dst| dst.* = try arena.dupe(u8, tok);
        places[index] = .{
            .name = try arena.dupe(u8, place.name),
            .capacity = place.capacity,
            .note = try arena.dupe(u8, place.note),
            .tokens = tokens,
        };
    }

    const open = try arena.alloc(protocol.XNetOpenOp, run.ops.items.len);
    for (run.ops.items, open) |op, *dst| {
        const transition = run.net.transitions[@backingInt(op.transition)];
        const bound = try arena.alloc(protocol.XNetBoundToken, op.bound.len);
        for (op.bound, bound) |tok, *out_tok| {
            const place = run.net.places[@backingInt(tok.place)];
            out_tok.* = .{
                .place = try arena.dupe(u8, place.name),
                .token = try arena.dupe(u8, tok.text),
            };
        }
        dst.* = .{
            .id = try run.op_id(arena, op.number),
            .number = op.number,
            .transition = try arena.dupe(u8, transition.name),
            .handler = wire_handler(transition.handler),
            .bound = bound,
            .args = try arena.dupe(u8, op.args),
            .deadline_ms = op.deadline_ms,
            .res = try arena.dupe(u8, op.res),
        };
    }

    const log = try arena.alloc(protocol.XNetLogEntry, events.len);
    for (events, log) |ev, *dst| {
        dst.* = .{
            .seq = ev.seq,
            .at = ev.at_ms,
            .kind = wire_event_kind(ev.kind),
            .data = .{ .json = ev.data },
        };
    }

    return .{
        .run = try arena.dupe(u8, run.id),
        .name = try arena.dupe(u8, run.net.name),
        .purpose = try arena.dupe(u8, run.net.purpose),
        .state = wire_state(run.state),
        .digest = try arena.dupe(u8, &run.digest),
        .seq = run.seq,
        .firings = run.firings,
        .markdown = try arena.dupe(u8, run.text),
        .places = places,
        .open = open,
        .@"error" = try arena.dupe(u8, run.failure),
        .log = log,
    };
}

fn wire_state(state: net_store.RunState) protocol.XNetRunState {
    return switch (state) {
        .running => .running,
        .paused => .paused,
        .failed => .failed,
        .stopped => .stopped,
        .ended => .ended,
    };
}

fn store_state(state: protocol.XNetRunState) net_store.RunState {
    return switch (state) {
        .running => .running,
        .paused => .paused,
        .failed => .failed,
        .stopped => .stopped,
        .ended => .ended,
    };
}

fn wire_event_kind(kind: net_store.EventKind) protocol.XNetEventKind {
    return switch (kind) {
        .started => .started,
        .fired => .fired,
        .settled => .settled,
        .failed => .failed,
        .edited => .edited,
        .paused => .paused,
        .resumed => .resumed,
        .stopped => .stopped,
        .ended => .ended,
        .checkpoint => .checkpoint,
        .messaged => .messaged,
    };
}

fn wire_handler(handler: handlers.Handler) protocol.XNetHandler {
    return switch (handler) {
        .bash => .bash,
        .check => .check,
        .worker => .worker,
        .msg => .msg,
        .ask_user => .ask_user,
        .wait => .wait,
        .timer => .timer,
        .lua => .lua,
    };
}

fn wire_progress(progress: engine.Progress) protocol.XNetProgress {
    return switch (progress) {
        .fired => .fired,
        .idle => .idle,
        .ended => .ended,
        .rate_limited => .rate_limited,
        .failed => .failed,
        .not_running => .not_running,
    };
}
