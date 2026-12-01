//! The `net{}` codemode helper (docs/nets.md): validate, start, inspect, edit, control, step,
//! drive and list durable nets in `project.db`. Each operation returns structured fields plus a
//! compact receipt string so scripts can branch on fields and emit concise evidence.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const value = @import("../lua/value.zig");
const eval = @import("../lua/eval.zig");
const lua_engine = @import("../lua/engine.zig");
const lua_host = @import("../lua/host.zig");
const catalog_module = @import("catalog.zig");
const seam = @import("../runner/agent.zig");
const clock_module = @import("../clock.zig");
const store_module = @import("../store/store.zig");
const nets = @import("../nets/root.zig");
const Check = @import("../checks/Check.zig");
const Admission = @import("../sandbox/admission.zig");
const Coordinator = @import("../workers/tools.zig");
const workers_db = @import("../workers/db.zig");
const run_module = @import("../workers/run.zig");

const markdown = nets.markdown;
const blocks = nets.blocks;
const engine = nets.engine;
const handlers = nets.handlers;
const net_store = nets.store;

const Eval = eval.Eval;
const Value = value.Value;
const TableId = value.TableId;
const LuaFailure = value.Error;
const NIL = value.NIL;

/// Upper bounds for bounded loops inside `net{}`.
const FIELDS_SCAN_MAX: u32 = 64;
const START_ROUNDS_MAX: u32 = 256;
const DRIVE_ROUNDS_MAX: u32 = 64;
const LIST_RUNS_MAX: u32 = 256;
const ARGS_ENTRIES_MAX: u32 = 64;
const ARGS_PATHS_MAX: u32 = 1024;
const ARGS_EVAL_MEM_MAX: usize = 1 << 20;
const RECEIPT_DIGEST_PREFIX: usize = 12;

/// Fallback sequence when `io` is absent so generated run ids never collide in one process.
var fallback_run_seq: std.atomic.Value(u64) = .init(1);

/// Live dependencies for `net{}`. When `db` is null, only `net{check = TEXT}` is available.
/// When effect handles (`catalog`, `checker`, `coordinator`) are present, `net{drive = RUN}`
/// runs open effect operations through the session's policy check and settles them.
pub const Runtime = struct {
    db: ?store_module.Db = null,
    gpa: ?Allocator = null,
    owner: []const u8 = "",
    clock: ?clock_module.Clock = null,
    io: ?std.Io = null,
    catalog: ?catalog_module.Catalog = null,
    workspace: []const u8 = "",
    gate: seam.Gate = .none,
    approval: ?seam.ApprovalWait = null,
    checker: ?*const Check = null,
    admission: ?*Admission = null,
    coordinator: ?*Coordinator = null,
};

/// The closed set of named fields accepted by `net{...}`.
const Field = enum {
    check,
    start,
    tokens,
    status,
    edit,
    text,
    base,
    pause,
    @"resume",
    stop,
    step,
    drive,
    list,
    expect,
};

/// The closed set of mutually exclusive actions of `net{...}`.
pub const Action = enum {
    check,
    start,
    status,
    edit,
    pause,
    resume_run,
    stop,
    step,
    drive,
    list,

    fn label(action: Action) []const u8 {
        return switch (action) {
            .check => "check",
            .start => "start",
            .status => "status",
            .edit => "edit",
            .pause => "pause",
            .resume_run => "resume",
            .stop => "stop",
            .step => "step",
            .drive => "drive",
            .list => "list",
        };
    }

    fn of_field(field: Field) ?Action {
        return switch (field) {
            .check => .check,
            .start => .start,
            .status => .status,
            .edit => .edit,
            .pause => .pause,
            .@"resume" => .resume_run,
            .stop => .stop,
            .step => .step,
            .drive => .drive,
            .list => .list,
            .tokens, .text, .base, .expect => null,
        };
    }
};

const ParsedCall = union(Action) {
    check: []const u8,
    start: struct {
        source: []const u8,
        tokens: Value,
    },
    status: []const u8,
    edit: struct {
        run_id: []const u8,
        text: []const u8,
        base: []const u8,
    },
    pause: []const u8,
    resume_run: []const u8,
    stop: []const u8,
    step: []const u8,
    drive: []const u8,
    list: void,
};

/// Dispatches a validated `net{...}` argument table.
pub fn call(
    ev: *Eval,
    runtime: Runtime,
    stop: *const std.atomic.Value(bool),
    table: TableId,
    from_lua: bool,
) LuaFailure![]const Value {
    const parsed = try parse_call(ev, table, from_lua);
    return switch (parsed) {
        .check => |source| op_check(ev, source),
        .start => |args| op_start(ev, runtime, args.source, args.tokens, from_lua),
        .status => |run_id| op_status(ev, runtime, run_id, from_lua),
        .edit => |args| op_edit(ev, runtime, args.run_id, args.text, args.base, from_lua),
        .pause => |run_id| op_control(ev, runtime, run_id, .pause, from_lua),
        .resume_run => |run_id| op_control(ev, runtime, run_id, .resume_run, from_lua),
        .stop => |run_id| op_control(ev, runtime, run_id, .stop, from_lua),
        .step => |run_id| op_step(ev, runtime, run_id, from_lua),
        .drive => |run_id| op_drive(ev, runtime, stop, run_id, from_lua),
        .list => op_list(ev, runtime, from_lua),
    };
}

fn parse_call(ev: *Eval, table: TableId, from_lua: bool) LuaFailure!ParsedCall {
    var chosen: ?Action = null;
    var action_val: Value = NIL;
    var tokens_val: Value = NIL;
    var text_val: Value = NIL;
    var base_val: Value = NIL;

    var key = NIL;
    var scanned: u32 = 0;
    while (scanned < FIELDS_SCAN_MAX) : (scanned += 1) {
        const next = value.table_next(&ev.o, table, key) orelse break;
        if (next.k.kind == .nil) break;
        key = next.k;
        if (next.k.kind != .string) continue;
        const field = std.meta.stringToEnum(Field, value.as_str(&ev.o, next.k)) orelse continue;
        if (Action.of_field(field)) |action| {
            if (chosen) |first| {
                const msg = try ev.arena.print(
                    "net: conflicting actions: {s} and {s} (choose one)",
                    .{ first.label(), action.label() },
                );
                return fail(ev, from_lua, msg);
            }
            chosen = action;
            action_val = next.v;
            continue;
        }
        switch (field) {
            .tokens => tokens_val = next.v,
            .text => text_val = next.v,
            .base => base_val = next.v,
            .expect => {},
            else => unreachable,
        }
    }
    if (scanned == FIELDS_SCAN_MAX) {
        if (value.table_next(&ev.o, table, key)) |extra| {
            if (extra.k.kind != .nil) {
                return fail(ev, from_lua, "net: too many arguments");
            }
        }
    }

    const action = chosen orelse return fail(
        ev,
        from_lua,
        "net: choose one action: check, start, status, edit, pause, " ++
            "resume, stop, step, drive or list",
    );

    if (tokens_val.kind != .nil and action != .start) {
        return fail(ev, from_lua, "net: tokens is only valid with start");
    }
    if (text_val.kind != .nil and action != .edit) {
        return fail(ev, from_lua, "net: text is only valid with edit");
    }
    if (base_val.kind != .nil and action != .edit) {
        return fail(ev, from_lua, "net: base is only valid with edit");
    }

    return switch (action) {
        .check => .{ .check = try require_non_empty_str(ev, action_val, "check", from_lua) },
        .start => blk: {
            const source = try require_non_empty_str(ev, action_val, "start", from_lua);
            if (tokens_val.kind != .nil and tokens_val.kind != .table) {
                return fail(ev, from_lua, "net: tokens must be a table {PLACE = {TOKEN, ...}}");
            }
            break :blk .{ .start = .{ .source = source, .tokens = tokens_val } };
        },
        .status => .{ .status = try require_non_empty_str(ev, action_val, "status", from_lua) },
        .edit => blk: {
            const run_id = try require_non_empty_str(ev, action_val, "edit", from_lua);
            const new_text = try require_str(ev, text_val, "text", from_lua);
            const base = try require_non_empty_str(ev, base_val, "base", from_lua);
            break :blk .{ .edit = .{ .run_id = run_id, .text = new_text, .base = base } };
        },
        .pause => .{ .pause = try require_non_empty_str(ev, action_val, "pause", from_lua) },
        .resume_run => .{
            .resume_run = try require_non_empty_str(ev, action_val, "resume", from_lua),
        },
        .stop => .{ .stop = try require_non_empty_str(ev, action_val, "stop", from_lua) },
        .step => .{ .step = try require_non_empty_str(ev, action_val, "step", from_lua) },
        .drive => .{ .drive = try require_non_empty_str(ev, action_val, "drive", from_lua) },
        .list => blk: {
            if (action_val.kind != .bool or !action_val.u.b) {
                return fail(ev, from_lua, "net: list must be true");
            }
            break :blk .list;
        },
    };
}

// ---- Actions

fn op_check(ev: *Eval, source: []const u8) LuaFailure![]const Value {
    const out = try new_table(ev);
    switch (try markdown.parse(ev.arena, source)) {
        .net => |parsed_net| {
            var canonical: Writer.Allocating = .init(ev.arena);
            markdown.print(&parsed_net, &canonical.writer) catch return error.OutOfMemory;
            const canonical_text = canonical.written();
            const digest = engine.digest_of(canonical_text);
            const receipt = try ev.arena.print(
                "net check ok {s} digest={s} places={d} transitions={d}",
                .{
                    parsed_net.name,
                    digest[0..RECEIPT_DIGEST_PREFIX],
                    parsed_net.places.len,
                    parsed_net.transitions.len,
                },
            );
            try put_bool(ev, out, "ok", true);
            try put_str(ev, out, "name", parsed_net.name);
            try put_str(ev, out, "text", canonical_text);
            try put_str(ev, out, "canonical", canonical_text);
            try put_str(ev, out, "digest", &digest);
            try put_table(ev, out, "refusals", try new_table(ev));
            try put_str(ev, out, "receipt", receipt);
            return ret2(ev, value.table_value(out), try value.str_copy(&ev.o, ev.arena, receipt));
        },
        .refused => |refusals| {
            const formatted = try format_refusals(ev.arena, source, refusals);
            const receipt = try ev.arena.print(
                "net check refused ({d}):\n{s}",
                .{ refusals.len, formatted },
            );
            try put_bool(ev, out, "ok", false);
            try put_str(ev, out, "text", formatted);
            try put_str(ev, out, "canonical", "");
            try put_str(ev, out, "digest", "");
            try put_table(ev, out, "refusals", try refusals_table(ev, refusals));
            try put_str(ev, out, "receipt", receipt);
            return ret2(ev, value.table_value(out), try value.str_copy(&ev.o, ev.arena, receipt));
        },
    }
}

fn op_start(
    ev: *Eval,
    runtime: Runtime,
    source: []const u8,
    tokens_val: Value,
    from_lua: bool,
) LuaFailure![]const Value {
    const db, const gpa = try require_store(ev, runtime, from_lua);
    const start_tokens = if (tokens_val.kind == .table)
        try decode_start_tokens(ev, tokens_val.u.t, from_lua)
    else
        &.{};
    const now_ms = current_ms(runtime);
    const run_id = try next_run_id(ev.arena, runtime, now_ms);
    const owner = if (runtime.owner.len > 0) runtime.owner else "codemode";

    const started = engine.start(
        gpa,
        ev.arena,
        db,
        run_id,
        source,
        start_tokens,
        owner,
        now_ms,
    ) catch |err| return map_engine_error(ev, err, run_id, from_lua);

    var run = switch (started) {
        .run => |r| r,
        .refused => |refusals| return fail(
            ev,
            from_lua,
            try format_refusals(ev.arena, source, refusals),
        ),
        .failed => |why| return fail(
            ev,
            from_lua,
            try ev.arena.print("net start failed: {s}", .{why}),
        ),
    };
    defer run.deinit(gpa);

    try advance_pure_rounds(&run, gpa, db, now_ms, ev, from_lua);

    const out = try run_status_table(ev, &run, null, null);
    return ret1(ev, value.table_value(out));
}

fn op_status(
    ev: *Eval,
    runtime: Runtime,
    run_id: []const u8,
    from_lua: bool,
) LuaFailure![]const Value {
    const db, const gpa = try require_store(ev, runtime, from_lua);
    var run = try recover_run(ev, gpa, db, run_id, from_lua);
    defer run.deinit(gpa);

    const out = try run_status_table(ev, &run, null, null);
    return ret1(ev, value.table_value(out));
}

fn op_edit(
    ev: *Eval,
    runtime: Runtime,
    run_id: []const u8,
    new_text: []const u8,
    base: []const u8,
    from_lua: bool,
) LuaFailure![]const Value {
    const db, const gpa = try require_store(ev, runtime, from_lua);
    var run = try recover_run(ev, gpa, db, run_id, from_lua);
    defer run.deinit(gpa);

    const owner = if (runtime.owner.len > 0) runtime.owner else "codemode";
    const now_ms = current_ms(runtime);
    const edited = engine.edit(
        &run,
        gpa,
        ev.arena,
        db,
        new_text,
        base,
        owner,
        now_ms,
    ) catch |err| return map_engine_error(ev, err, run_id, from_lua);

    const out = try new_table(ev);
    try put_str(ev, out, "run", run.id);
    try put_str(ev, out, "digest", &run.digest);
    try put_str(ev, out, "state", @tagName(run.state));

    switch (edited) {
        .edited => {
            const receipt = try ev.arena.print(
                "net {s} ({s}) edited digest={s} state={t}",
                .{ run.id, run.net.name, run.digest[0..RECEIPT_DIGEST_PREFIX], run.state },
            );
            try put_bool(ev, out, "ok", true);
            try put_table(ev, out, "refusals", try new_table(ev));
            try put_str(ev, out, "text", receipt);
        },
        .refused => |why| {
            const receipt = try ev.arena.print("net {s} edit refused: {s}", .{ run.id, why });
            try put_bool(ev, out, "ok", false);
            try put_str(ev, out, "error", why);
            try put_table(ev, out, "refusals", try new_table(ev));
            try put_str(ev, out, "text", receipt);
        },
        .invalid => |refusals| {
            const formatted = try format_refusals(ev.arena, new_text, refusals);
            const receipt = try ev.arena.print(
                "net {s} edit invalid ({d}):\n{s}",
                .{ run.id, refusals.len, formatted },
            );
            try put_bool(ev, out, "ok", false);
            if (refusals.len > 0) try put_str(ev, out, "error", refusals[0].text);
            try put_table(ev, out, "refusals", try refusals_table(ev, refusals));
            try put_str(ev, out, "text", receipt);
        },
    }
    return ret1(ev, value.table_value(out));
}

fn op_control(
    ev: *Eval,
    runtime: Runtime,
    run_id: []const u8,
    which: engine.Control,
    from_lua: bool,
) LuaFailure![]const Value {
    const db, const gpa = try require_store(ev, runtime, from_lua);
    var run = try recover_run(ev, gpa, db, run_id, from_lua);
    defer run.deinit(gpa);

    const owner = if (runtime.owner.len > 0) runtime.owner else "codemode";
    const now_ms = current_ms(runtime);
    const changed = engine.control(&run, gpa, db, which, owner, now_ms) catch |err|
        return map_engine_error(ev, err, run_id, from_lua);

    if (!changed) {
        const verb: []const u8 = switch (which) {
            .pause => "pause",
            .resume_run => "resume",
            .stop => "stop",
        };
        const msg = try ev.arena.print(
            "net: cannot {s} run \"{s}\" in state \"{t}\"",
            .{ verb, run.id, run.state },
        );
        return fail(ev, from_lua, msg);
    }

    if (which == .resume_run and run.state == .running) {
        _ = engine.tick(&run, gpa, db, now_ms) catch |err|
            return map_engine_error(ev, err, run_id, from_lua);
        try advance_pure_rounds(&run, gpa, db, now_ms, ev, from_lua);
    }

    const out = try run_status_table(ev, &run, null, null);
    return ret1(ev, value.table_value(out));
}

fn op_step(
    ev: *Eval,
    runtime: Runtime,
    run_id: []const u8,
    from_lua: bool,
) LuaFailure![]const Value {
    const db, const gpa = try require_store(ev, runtime, from_lua);
    var run = try recover_run(ev, gpa, db, run_id, from_lua);
    defer run.deinit(gpa);

    const owner = if (runtime.owner.len > 0) runtime.owner else "codemode";
    const now_ms = current_ms(runtime);
    const was_paused = run.state == .paused;

    var began: std.ArrayList(u32) = .empty;
    defer began.deinit(gpa);

    const progress: engine.Progress = switch (run.state) {
        .paused => blk: {
            _ = engine.control(&run, gpa, db, .resume_run, owner, now_ms) catch |err|
                return map_engine_error(ev, err, run_id, from_lua);
            _ = engine.tick(&run, gpa, db, now_ms) catch |err|
                return map_engine_error(ev, err, run_id, from_lua);
            const p = engine.round(&run, gpa, db, now_ms, &began) catch |err|
                return map_engine_error(ev, err, run_id, from_lua);
            if (was_paused and run.state == .running) {
                _ = engine.control(&run, gpa, db, .pause, owner, now_ms) catch |err|
                    return map_engine_error(ev, err, run_id, from_lua);
            }
            break :blk p;
        },
        .running => blk: {
            _ = engine.tick(&run, gpa, db, now_ms) catch |err|
                return map_engine_error(ev, err, run_id, from_lua);
            break :blk engine.round(&run, gpa, db, now_ms, &began) catch |err|
                return map_engine_error(ev, err, run_id, from_lua);
        },
        .failed, .stopped, .ended => .not_running,
    };

    const out = try run_status_table(ev, &run, progress, null);
    return ret1(ev, value.table_value(out));
}

fn op_drive(
    ev: *Eval,
    runtime: Runtime,
    stop: *const std.atomic.Value(bool),
    run_id: []const u8,
    from_lua: bool,
) LuaFailure![]const Value {
    const db, const gpa = try require_store(ev, runtime, from_lua);
    var run = try recover_run(ev, gpa, db, run_id, from_lua);
    defer run.deinit(gpa);

    var settled_total: u32 = 0;
    var last_progress: engine.Progress = if (run.state == .running) .idle else .not_running;
    var attempted: std.ArrayList(u32) = .empty;
    defer attempted.deinit(gpa);
    var began: std.ArrayList(u32) = .empty;
    defer began.deinit(gpa);

    var round_index: u32 = 0;
    while (round_index < DRIVE_ROUNDS_MAX) : (round_index += 1) {
        if (stop.load(.acquire)) break;
        const now_ms = current_ms(runtime);
        const ticked = engine.tick(&run, gpa, db, now_ms) catch |err|
            return map_engine_error(ev, err, run_id, from_lua);
        settled_total += ticked;

        if (run.state == .running) {
            var pure_rounds: u32 = 0;
            while (pure_rounds < START_ROUNDS_MAX) : (pure_rounds += 1) {
                began.clearRetainingCapacity();
                last_progress = engine.round(&run, gpa, db, now_ms, &began) catch |err|
                    return map_engine_error(ev, err, run_id, from_lua);
                if (last_progress != .fired) break;
            }
        } else {
            last_progress = .not_running;
        }

        if (run.state != .running and run.state != .paused) break;

        var settled_here: u32 = ticked;
        var op_pos: usize = 0;
        var op_steps: u32 = 0;
        while (op_pos < run.ops.items.len and op_steps < DRIVE_ROUNDS_MAX) : (op_steps += 1) {
            if (stop.load(.acquire)) break;
            const op = run.ops.items[op_pos];
            // A failed T.done keeps its result until edit + resume; do not re-run the effect.
            if (op.res.len > 0 or contains_u32(attempted.items, op.number)) {
                op_pos += 1;
                continue;
            }
            const driven = try drive_one_op(&run, gpa, db, runtime, stop, op, now_ms);
            switch (driven) {
                .settled => {
                    settled_here += 1;
                    settled_total += 1;
                    // `engine.settle` removed `op_pos`, so keep `op_pos` at the next op.
                },
                .left_open => {
                    try attempted.append(gpa, op.number);
                    op_pos += 1;
                },
                .failed_settle => {
                    try attempted.append(gpa, op.number);
                    break;
                },
            }
        }
        if (settled_here == 0) break;
    }

    const out = try run_status_table(ev, &run, last_progress, settled_total);
    return ret1(ev, value.table_value(out));
}

fn op_list(
    ev: *Eval,
    runtime: Runtime,
    from_lua: bool,
) LuaFailure![]const Value {
    const db, _ = try require_store(ev, runtime, from_lua);
    net_store.ensure(db) catch |err| return fail_db(ev, from_lua, @errorName(err));
    var stmt = db.prepare(
        "SELECT id, name, owner, state, started, updated " ++
            "FROM net_run ORDER BY started DESC, id ASC",
    ) catch |err| return fail_db(ev, from_lua, @errorName(err));
    defer stmt.finalize();

    const runs_list = try new_table(ev);
    var summary: Writer.Allocating = .init(ev.arena);
    var count: i64 = 0;
    while (count < LIST_RUNS_MAX) {
        const has_row = stmt.step() catch |err| return fail_db(ev, from_lua, @errorName(err));
        if (!has_row) break;
        count += 1;
        const id = stmt.column_text(0);
        const name = stmt.column_text(1);
        const owner = stmt.column_text(2);
        const state_text = stmt.column_text(3);
        const started = stmt.column_int(4);
        const updated = stmt.column_int(5);

        const row = try new_table(ev);
        try put_str(ev, row, "run", id);
        try put_str(ev, row, "name", name);
        try put_str(ev, row, "owner", owner);
        try put_str(ev, row, "state", state_text);
        try put_int(ev, row, "started", started);
        try put_int(ev, row, "updated", updated);
        const idx_val = value.int_value(count);
        try value.raw_set(&ev.o, ev.arena, runs_list, idx_val, value.table_value(row));

        if (count > 1) summary.writer.writeByte('\n') catch return error.OutOfMemory;
        summary.writer.print("{s} ({s}) state={s} owner={s}", .{
            id,
            name,
            state_text,
            owner,
        }) catch return error.OutOfMemory;
    }
    const truncated = if (count == LIST_RUNS_MAX)
        (stmt.step() catch |err| return fail_db(ev, from_lua, @errorName(err)))
    else
        false;
    if (truncated) {
        summary.writer.writeAll("\n... (truncated)") catch return error.OutOfMemory;
    }

    const receipt = if (count == 0) "no net runs" else summary.written();
    const out = try new_table(ev);
    try put_table(ev, out, "runs", runs_list);
    try put_int(ev, out, "count", count);
    try put_bool(ev, out, "truncated", truncated);
    try put_str(ev, out, "text", receipt);
    return ret1(ev, value.table_value(out));
}

// ---- Effect driving

const DriveResult = enum { settled, left_open, failed_settle };

fn drive_one_op(
    run: *engine.Run,
    gpa: Allocator,
    db: store_module.Db,
    runtime: Runtime,
    stop: *const std.atomic.Value(bool),
    op: engine.Op,
    now_ms: i64,
) Allocator.Error!DriveResult {
    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    const handler = run.handler_of(op);
    const op_id = try run.op_id(scratch, op.number);
    const policy: handlers.Policy = .{
        .gate = runtime.gate,
        .asker = runtime.approval,
        .stop = stop,
    };

    const record: ?handlers.Record = switch (handler) {
        .bash => blk: {
            const io = runtime.io orelse break :blk null;
            const cat = runtime.catalog orelse break :blk null;
            if (runtime.workspace.len == 0) break :blk null;
            if (!std.fs.path.isAbsolute(runtime.workspace)) {
                break :blk .{ .outcome = .refused, .tail = "bash: workspace is not absolute" };
            }
            const parsed = try decode_bash_args(gpa, scratch, op.args);
            const args = switch (parsed) {
                .ok => |a| a,
                .err => |why| break :blk .{ .outcome = .refused, .tail = why },
            };
            break :blk try handlers.bash(scratch, io, policy, cat, runtime.workspace, args, op_id);
        },
        .check => blk: {
            const io = runtime.io orelse break :blk null;
            const checker = runtime.checker orelse break :blk null;
            const admission = runtime.admission orelse break :blk null;
            const parsed = try decode_check_args(gpa, scratch, op.args);
            const paths = switch (parsed) {
                .ok => |p| p,
                .err => |why| break :blk .{ .outcome = .refused, .tail = why },
            };
            break :blk try handlers.check(scratch, io, policy, checker, admission, paths, op_id);
        },
        .worker => blk: {
            const io = runtime.io orelse break :blk null;
            const coordinator = runtime.coordinator orelse break :blk null;
            var id_buf: [19]u8 = undefined;
            const caller_id = coordinator.caller.id;
            const expected_run_id = run_module.request_run_id(&id_buf, caller_id, op_id);
            const existing = workers_db.run_get(db, scratch, expected_run_id) catch |err|
                switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => null,
                };
            if (existing) |row| {
                if (row.state.terminal()) {
                    break :blk try handlers.worker_end(scratch, io, row);
                }
                break :blk null;
            }
            const parsed = try decode_worker_args(gpa, scratch, op.args);
            const args = switch (parsed) {
                .ok => |a| a,
                .err => |why| break :blk .{ .outcome = .refused, .tail = why },
            };
            const started = try handlers.worker_start(scratch, policy, coordinator, args, op_id);
            // A running worker settles later once its run row reaches a terminal state.
            if (started.outcome == .ok and started.status == .running) break :blk null;
            break :blk started;
        },
        // Timers settle through `engine.tick` once their deadline passes.
        .timer => null,
        // Plug-in points for msg, ask_user, and wait once their native handlers merge.
        .msg, .ask_user, .wait => null,
        .lua => unreachable,
    };

    const rec = record orelse return .left_open;
    const res = try engine.res_of_record(scratch, rec);
    const settled = engine.settle(run, gpa, db, op.number, res, now_ms) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .failed_settle,
    };
    return switch (settled) {
        .settled => .settled,
        .failed => .failed_settle,
        .unknown => .left_open,
    };
}

// ---- Op argument decoding on the one Lua evaluator

const BashKey = enum { cmd, cwd, timeout };
const CheckKey = enum { paths };
const WorkerKey = enum { task, model };

const DecodedBash = union(enum) { ok: handlers.BashArgs, err: []const u8 };
const DecodedCheck = union(enum) { ok: []const []const u8, err: []const u8 };
const DecodedWorker = union(enum) { ok: handlers.WorkerArgs, err: []const u8 };

const EvalArgsState = struct {
    arena: Allocator,
    kind: enum { bash, check, worker },
    bash: DecodedBash = .{ .err = "bash: invalid arguments" },
    check: DecodedCheck = .{ .err = "check: invalid arguments" },
    worker: DecodedWorker = .{ .err = "worker: invalid arguments" },
};

const ARGS_HOST: lua_host.Host.VTable = .{ .out = args_host_out, .stop = args_host_stop };

fn args_host_out(_: *anyopaque, _: lua_host.Kind, _: []const u8) Writer.Error!void {}

fn args_host_stop(_: *anyopaque) bool {
    return false;
}

fn run_args_literal(
    gpa: Allocator,
    state: *EvalArgsState,
    literal: []const u8,
) Allocator.Error!void {
    const source = try state.arena.print("return {s}", .{literal});
    _ = lua_engine.run(gpa, .{ .ctx = state, .vtable = &ARGS_HOST }, source, .{
        .chunk = "=net_args",
        .mem_limit = ARGS_EVAL_MEM_MAX,
        .lib_ctx = state,
        .on_return = extract_args,
        .prelude_sites = false,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.LuaError, error.WriteFailed => return,
    };
}

fn extract_args(ev: *eval.Eval, results: []const Value) LuaFailure!void {
    const state: *EvalArgsState = @ptrCast(@alignCast(ev.lib_ctx.?));
    const first = if (results.len > 0) results[0] else NIL;
    if (first.kind != .table) return;
    switch (state.kind) {
        .bash => state.bash = try extract_bash(state.arena, &ev.o, first.u.t),
        .check => state.check = try extract_check(state.arena, &ev.o, first.u.t),
        .worker => state.worker = try extract_worker(state.arena, &ev.o, first.u.t),
    }
}

fn extract_bash(
    arena: Allocator,
    objects: *const value.Objects,
    table: TableId,
) Allocator.Error!DecodedBash {
    var cmd: []const u8 = "";
    var cwd: []const u8 = "";
    var timeout_s: u32 = handlers.TIMEOUT_S_DEFAULT;
    var key = NIL;
    var count: u32 = 0;
    while (count < ARGS_ENTRIES_MAX) : (count += 1) {
        const next = value.table_next(objects, table, key) orelse break;
        if (next.k.kind == .nil) break;
        key = next.k;
        if (next.k.kind != .string) continue;
        const k_str = value.as_str(objects, next.k);
        const field = std.meta.stringToEnum(BashKey, k_str) orelse continue;
        switch (field) {
            .cmd => {
                if (next.v.kind != .string) return .{ .err = "bash: cmd must be a string" };
                cmd = try arena.dupe(u8, value.as_str(objects, next.v));
            },
            .cwd => {
                if (next.v.kind != .string) return .{ .err = "bash: cwd must be a string" };
                cwd = try arena.dupe(u8, value.as_str(objects, next.v));
            },
            .timeout => {
                const max_f: f64 = @floatFromInt(handlers.TIMEOUT_S_MAX);
                const raw: i64 = switch (next.v.kind) {
                    .int => next.v.u.i,
                    .float => blk: {
                        const f = next.v.u.f;
                        if (!std.math.isFinite(f) or f < 1 or f > max_f) {
                            return .{ .err = "bash: timeout must be 1 to 3600 seconds" };
                        }
                        break :blk @intFromFloat(@round(f));
                    },
                    else => return .{ .err = "bash: timeout must be a number" },
                };
                if (raw < 1 or raw > handlers.TIMEOUT_S_MAX) {
                    return .{ .err = "bash: timeout must be 1 to 3600 seconds" };
                }
                timeout_s = @intCast(raw);
            },
        }
    }
    if (count == ARGS_ENTRIES_MAX) {
        if (value.table_next(objects, table, key)) |extra| {
            if (extra.k.kind != .nil) return .{ .err = "bash: too many arguments" };
        }
    }
    if (cmd.len == 0) return .{ .err = "bash: cmd is required" };
    return .{ .ok = .{ .cmd = cmd, .cwd = cwd, .timeout_s = timeout_s } };
}

fn extract_check(
    arena: Allocator,
    objects: *const value.Objects,
    table: TableId,
) Allocator.Error!DecodedCheck {
    var paths: std.ArrayList([]const u8) = .empty;
    var key = NIL;
    var count: u32 = 0;
    while (count < ARGS_ENTRIES_MAX) : (count += 1) {
        const next = value.table_next(objects, table, key) orelse break;
        if (next.k.kind == .nil) break;
        key = next.k;
        if (next.k.kind != .string) continue;
        const k_str = value.as_str(objects, next.k);
        const field = std.meta.stringToEnum(CheckKey, k_str) orelse continue;
        switch (field) {
            .paths => {
                if (next.v.kind != .table) {
                    return .{ .err = "check: paths must be a list of strings" };
                }
                const n = value.raw_len(objects, next.v.u.t);
                if (n > ARGS_PATHS_MAX) return .{ .err = "check: too many paths" };
                var i: i64 = 1;
                while (i <= n) : (i += 1) {
                    const item = value.raw_get(objects, next.v.u.t, value.int_value(i));
                    if (item.kind != .string) {
                        return .{ .err = "check: paths entries must be strings" };
                    }
                    try paths.append(arena, try arena.dupe(u8, value.as_str(objects, item)));
                }
            },
        }
    }
    if (count == ARGS_ENTRIES_MAX) {
        if (value.table_next(objects, table, key)) |extra| {
            if (extra.k.kind != .nil) return .{ .err = "check: too many arguments" };
        }
    }
    return .{ .ok = paths.items };
}

fn extract_worker(
    arena: Allocator,
    objects: *const value.Objects,
    table: TableId,
) Allocator.Error!DecodedWorker {
    var task: []const u8 = "";
    var model: []const u8 = "";
    var key = NIL;
    var count: u32 = 0;
    while (count < ARGS_ENTRIES_MAX) : (count += 1) {
        const next = value.table_next(objects, table, key) orelse break;
        if (next.k.kind == .nil) break;
        key = next.k;
        if (next.k.kind != .string) continue;
        const k_str = value.as_str(objects, next.k);
        const field = std.meta.stringToEnum(WorkerKey, k_str) orelse continue;
        switch (field) {
            .task => {
                if (next.v.kind != .string) return .{ .err = "worker: task must be a string" };
                task = try arena.dupe(u8, value.as_str(objects, next.v));
            },
            .model => {
                if (next.v.kind != .string) return .{ .err = "worker: model must be a string" };
                model = try arena.dupe(u8, value.as_str(objects, next.v));
            },
        }
    }
    if (count == ARGS_ENTRIES_MAX) {
        if (value.table_next(objects, table, key)) |extra| {
            if (extra.k.kind != .nil) return .{ .err = "worker: too many arguments" };
        }
    }
    if (task.len == 0) return .{ .err = "worker: task is required" };
    return .{ .ok = .{ .task = task, .model = model } };
}

fn decode_bash_args(
    gpa: Allocator,
    arena: Allocator,
    literal: []const u8,
) Allocator.Error!DecodedBash {
    var state: EvalArgsState = .{ .arena = arena, .kind = .bash };
    try run_args_literal(gpa, &state, literal);
    return state.bash;
}

fn decode_check_args(
    gpa: Allocator,
    arena: Allocator,
    literal: []const u8,
) Allocator.Error!DecodedCheck {
    var state: EvalArgsState = .{ .arena = arena, .kind = .check };
    try run_args_literal(gpa, &state, literal);
    return state.check;
}

fn decode_worker_args(
    gpa: Allocator,
    arena: Allocator,
    literal: []const u8,
) Allocator.Error!DecodedWorker {
    var state: EvalArgsState = .{ .arena = arena, .kind = .worker };
    try run_args_literal(gpa, &state, literal);
    return state.worker;
}

// ---- Shared helpers

fn advance_pure_rounds(
    run: *engine.Run,
    gpa: Allocator,
    db: store_module.Db,
    now_ms: i64,
    ev: *Eval,
    from_lua: bool,
) LuaFailure!void {
    var began: std.ArrayList(u32) = .empty;
    defer began.deinit(gpa);
    var rounds: u32 = 0;
    while (rounds < START_ROUNDS_MAX) : (rounds += 1) {
        const progress = engine.round(run, gpa, db, now_ms, &began) catch |err|
            return map_engine_error(ev, err, run.id, from_lua);
        if (progress != .fired) break;
    }
}

fn decode_start_tokens(
    ev: *Eval,
    table: TableId,
    from_lua: bool,
) LuaFailure![]const engine.StartToken {
    var list: std.ArrayList(engine.StartToken) = .empty;
    var key = NIL;
    var places_seen: u32 = 0;
    const places_max = markdown.PLACES_MAX + 1;
    while (places_seen < places_max) : (places_seen += 1) {
        const next = value.table_next(&ev.o, table, key) orelse break;
        if (next.k.kind == .nil) break;
        key = next.k;
        if (next.k.kind != .string) {
            return fail(ev, from_lua, "net: tokens keys must be place names (strings)");
        }
        const place_name = value.as_str(&ev.o, next.k);
        if (next.v.kind != .table) {
            const msg = try ev.arena.print("net: tokens.{s} must be a list of tokens", .{
                place_name,
            });
            return fail(ev, from_lua, msg);
        }
        const items_table = next.v.u.t;
        const max_tokens = markdown.Limit.tokens.max();
        var item_key = NIL;
        var total_entries: u32 = 0;
        while (total_entries <= max_tokens) : (total_entries += 1) {
            const entry = value.table_next(&ev.o, items_table, item_key) orelse break;
            if (entry.k.kind == .nil) break;
            item_key = entry.k;
            if (entry.k.kind != .int or entry.k.u.i < 1) {
                const msg = try ev.arena.print("net: tokens.{s} must be a list of tokens", .{
                    place_name,
                });
                return fail(ev, from_lua, msg);
            }
        }
        if (total_entries > max_tokens) {
            const msg = try ev.arena.print("net: tokens.{s} exceeds {d} tokens", .{
                place_name,
                max_tokens,
            });
            return fail(ev, from_lua, msg);
        }
        const len = value.raw_len(&ev.o, items_table);
        if (len != @as(i64, @intCast(total_entries))) {
            const msg = try ev.arena.print("net: tokens.{s} must be a list of tokens", .{
                place_name,
            });
            return fail(ev, from_lua, msg);
        }
        var idx: i64 = 1;
        while (idx <= len) : (idx += 1) {
            const tok = value.raw_get(&ev.o, items_table, value.int_value(idx));
            switch (try blocks.literal(ev.arena, &ev.o, tok)) {
                .literal => |lit| try list.append(ev.arena, .{
                    .place = try ev.arena.dupe(u8, place_name),
                    .token = lit,
                }),
                .not_token => |reason| {
                    const msg = try ev.arena.print("net: tokens.{s}[{d}]: {s}", .{
                        place_name,
                        idx,
                        reason.text(),
                    });
                    return fail(ev, from_lua, msg);
                },
            }
        }
    }
    if (places_seen == places_max) {
        if (value.table_next(&ev.o, table, key)) |extra| {
            if (extra.k.kind != .nil) {
                return fail(ev, from_lua, "net: too many places in tokens");
            }
        }
    }
    return list.items;
}

fn require_store(
    ev: *Eval,
    runtime: Runtime,
    from_lua: bool,
) LuaFailure!struct { store_module.Db, Allocator } {
    const db = runtime.db orelse return fail(
        ev,
        from_lua,
        "net: project database is not available in this server",
    );
    const gpa = runtime.gpa orelse return fail(
        ev,
        from_lua,
        "net: allocator is not available in this server",
    );
    return .{ db, gpa };
}

fn recover_run(
    ev: *Eval,
    gpa: Allocator,
    db: store_module.Db,
    run_id: []const u8,
    from_lua: bool,
) LuaFailure!engine.Run {
    return engine.recover(gpa, db, run_id) catch |err| switch (err) {
        error.BadLog => {
            if (!run_exists(db, run_id)) {
                const msg = try ev.arena.print("net: unknown run \"{s}\"", .{run_id});
                return fail(ev, from_lua, msg);
            }
            const msg = try ev.arena.print("net: corrupted log for run \"{s}\"", .{run_id});
            return fail(ev, from_lua, msg);
        },
        else => return map_engine_error(ev, err, run_id, from_lua),
    };
}

fn run_exists(db: store_module.Db, run_id: []const u8) bool {
    net_store.ensure(db) catch return false;
    var stmt = db.prepare("SELECT 1 FROM net_run WHERE id = ?1") catch return false;
    defer stmt.finalize();
    stmt.bind_text(1, run_id) catch return false;
    return stmt.step() catch false;
}

fn map_engine_error(
    ev: *Eval,
    err: engine.Error,
    run_id: []const u8,
    from_lua: bool,
) LuaFailure {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooManyRuns => fail(
            ev,
            from_lua,
            try ev.arena.print(
                "net: too many live runs (at most {d})",
                .{net_store.LIVE_RUNS_MAX},
            ),
        ),
        error.BadLog => fail(
            ev,
            from_lua,
            try ev.arena.print("net: corrupted log for run \"{s}\"", .{run_id}),
        ),
        else => fail_db(ev, from_lua, @errorName(err)),
    };
}

fn run_status_table(
    ev: *Eval,
    run: *const engine.Run,
    progress: ?engine.Progress,
    settled: ?u32,
) LuaFailure!TableId {
    const out = try new_table(ev);
    try put_str(ev, out, "run", run.id);
    try put_str(ev, out, "name", run.net.name);
    try put_str(ev, out, "purpose", run.net.purpose);
    try put_str(ev, out, "state", @tagName(run.state));
    try put_str(ev, out, "digest", &run.digest);
    try put_int(ev, out, "seq", run.seq);
    try put_int(ev, out, "firings", run.firings);
    if (progress) |p| try put_str(ev, out, "progress", @tagName(p));
    if (settled) |s| try put_int(ev, out, "settled", s);

    const places_tbl = try new_table(ev);
    for (run.net.places, 0..) |place, idx| {
        const place_idx: markdown.PlaceIndex = @fromBackingInt(@intCast(idx));
        var count: i64 = 0;
        for (run.tokens.items) |tok| {
            if (tok.place == place_idx) count += 1;
        }
        try put_int(ev, places_tbl, place.name, count);
    }
    try put_table(ev, out, "places", places_tbl);

    const open_tbl = try new_table(ev);
    for (run.ops.items, 1..) |op, one_based| {
        const entry = try new_table(ev);
        const op_id = try run.op_id(ev.arena, op.number);
        const transition = run.net.transitions[@backingInt(op.transition)];
        try put_str(ev, entry, "id", op_id);
        try put_int(ev, entry, "number", op.number);
        try put_str(ev, entry, "transition", transition.name);
        try put_str(ev, entry, "handler", @tagName(transition.handler));
        if (op.deadline_ms > 0) try put_int(ev, entry, "deadline_ms", op.deadline_ms);
        try value.raw_set(
            &ev.o,
            ev.arena,
            open_tbl,
            value.int_value(@intCast(one_based)),
            value.table_value(entry),
        );
    }
    try put_table(ev, out, "open", open_tbl);

    if (run.failure.len > 0) {
        try put_str(ev, out, "error", run.failure);
    }

    const receipt = try format_run_receipt(ev.arena, run, progress, settled);
    try put_str(ev, out, "text", receipt);
    return out;
}

fn format_run_receipt(
    arena: Allocator,
    run: *const engine.Run,
    progress: ?engine.Progress,
    settled: ?u32,
) Allocator.Error![]const u8 {
    var out: Writer.Allocating = .init(arena);
    const w = &out.writer;
    w.print("net {s} ({s}) state={t} digest={s}", .{
        run.id,
        run.net.name,
        run.state,
        run.digest[0..RECEIPT_DIGEST_PREFIX],
    }) catch return error.OutOfMemory;
    if (progress) |p| w.print(" progress={t}", .{p}) catch return error.OutOfMemory;
    if (settled) |s| w.print(" settled={d}", .{s}) catch return error.OutOfMemory;
    w.writeAll(" places={") catch return error.OutOfMemory;
    for (run.net.places, 0..) |place, idx| {
        if (idx > 0) w.writeAll(", ") catch return error.OutOfMemory;
        const place_idx: markdown.PlaceIndex = @fromBackingInt(@intCast(idx));
        var count: u32 = 0;
        for (run.tokens.items) |tok| {
            if (tok.place == place_idx) count += 1;
        }
        w.print("{s}={d}", .{ place.name, count }) catch return error.OutOfMemory;
    }
    w.print("}} open={d}", .{run.ops.items.len}) catch return error.OutOfMemory;
    if (run.failure.len > 0) {
        w.print(" error={s}", .{run.failure}) catch return error.OutOfMemory;
    }
    for (run.ops.items) |op| {
        const transition = run.net.transitions[@backingInt(op.transition)];
        w.print("\n  op {s}.{d} {s} ({t})", .{
            run.id,
            op.number,
            transition.name,
            transition.handler,
        }) catch return error.OutOfMemory;
    }
    return out.written();
}

fn refusals_table(ev: *Eval, refusals: []const markdown.Refusal) LuaFailure!TableId {
    const list = try new_table(ev);
    for (refusals, 1..) |ref, idx| {
        const item = try new_table(ev);
        try put_int(ev, item, "line", ref.line);
        try put_str(ev, item, "kind", @tagName(ref.kind));
        try put_str(ev, item, "text", ref.text);
        const idx_val = value.int_value(@intCast(idx));
        try value.raw_set(&ev.o, ev.arena, list, idx_val, value.table_value(item));
    }
    return list;
}

fn format_refusals(
    arena: Allocator,
    source: []const u8,
    refusals: []const markdown.Refusal,
) Allocator.Error![]const u8 {
    const net_name = title_net_name(source);
    var out: Writer.Allocating = .init(arena);
    const w = &out.writer;
    for (refusals, 0..) |ref, idx| {
        if (idx > 0) w.writeByte('\n') catch return error.OutOfMemory;
        w.print("{s}.md:{d}: {s}", .{
            net_name,
            ref.line,
            ref.text,
        }) catch return error.OutOfMemory;
    }
    return out.written();
}

fn title_net_name(source: []const u8) []const u8 {
    const prefix = "# net ";
    if (!std.mem.startsWith(u8, source, prefix)) return "net";
    const rest = source[prefix.len..];
    const line_end = std.mem.findAny(u8, rest, "\r\n") orelse rest.len;
    const candidate = std.mem.trim(u8, rest[0..line_end], " ");
    if (candidate.len == 0 or candidate.len > markdown.NET_NAME_BYTES_MAX) return "net";
    for (candidate) |c| {
        const ok = std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '_' or c == '-';
        if (!ok) return "net";
    }
    return candidate;
}

fn current_ms(runtime: Runtime) i64 {
    if (runtime.clock) |clock| return clock.wall_ms();
    if (runtime.io) |io| {
        const now = std.Io.Clock.real.now(io);
        return @intCast(@divFloor(now.nanoseconds, std.time.ns_per_ms));
    }
    return 0;
}

fn next_run_id(arena: Allocator, runtime: Runtime, now_ms: i64) Allocator.Error![]const u8 {
    var bytes: [8]u8 = undefined;
    if (runtime.io) |io| {
        io.random(&bytes);
    } else {
        const seq = fallback_run_seq.fetchAdd(1, .monotonic);
        const a = @as(u64, @bitCast(now_ms)) *% 0x9E3779B97F4A7C15;
        const b = seq *% 0xBF58476D1CE4E5B9;
        const mixed = a ^ b;
        std.mem.writeInt(u64, &bytes, mixed, .big);
    }
    const hex = std.fmt.bytesToHex(bytes, .lower);
    return arena.print("net_{s}", .{&hex});
}

fn contains_u32(slice: []const u32, needle: u32) bool {
    for (slice) |item| {
        if (item == needle) return true;
    }
    return false;
}

fn require_non_empty_str(
    ev: *Eval,
    v: Value,
    field: []const u8,
    from_lua: bool,
) LuaFailure![]const u8 {
    const s = try require_str(ev, v, field, from_lua);
    if (s.len == 0) {
        const msg = try ev.arena.print("net: {s} must be a non-empty string", .{field});
        return fail(ev, from_lua, msg);
    }
    return s;
}

fn require_str(ev: *Eval, v: Value, field: []const u8, from_lua: bool) LuaFailure![]const u8 {
    if (v.kind != .string) {
        const msg = try ev.arena.print("net: {s} must be a string", .{field});
        return fail(ev, from_lua, msg);
    }
    return value.as_str(&ev.o, v);
}

fn fail(ev: *Eval, from_lua: bool, msg: []const u8) LuaFailure {
    if (from_lua) return eval.throw_at_caller(ev, msg);
    return eval.throw(ev, msg);
}

fn fail_db(ev: *Eval, from_lua: bool, err_name: []const u8) LuaFailure {
    const msg = try ev.arena.print("net: database error ({s})", .{err_name});
    return fail(ev, from_lua, msg);
}

fn new_table(ev: *Eval) LuaFailure!TableId {
    return value.new_table(&ev.o, ev.arena, 0, .none);
}

fn bool_value(b: bool) Value {
    return .{ .kind = .bool, .u = .{ .b = b } };
}

fn put_bool(ev: *Eval, table: TableId, key: []const u8, b: bool) LuaFailure!void {
    try value.raw_set_str(&ev.o, ev.arena, table, key, bool_value(b));
}

fn put_int(ev: *Eval, table: TableId, key: []const u8, n: i64) LuaFailure!void {
    try value.raw_set_str(&ev.o, ev.arena, table, key, value.int_value(n));
}

fn put_str(ev: *Eval, table: TableId, key: []const u8, s: []const u8) LuaFailure!void {
    try value.raw_set_str(&ev.o, ev.arena, table, key, try value.str_copy(&ev.o, ev.arena, s));
}

fn put_table(ev: *Eval, table: TableId, key: []const u8, child: TableId) LuaFailure!void {
    try value.raw_set_str(&ev.o, ev.arena, table, key, value.table_value(child));
}

fn ret1(ev: *Eval, v: Value) LuaFailure![]const Value {
    const out = try ev.arena.alloc(Value, 1);
    out[0] = v;
    return out;
}

fn ret2(ev: *Eval, first: Value, second: Value) LuaFailure![]const Value {
    const out = try ev.arena.alloc(Value, 2);
    out[0] = first;
    out[1] = second;
    return out;
}
