//! Durable workflow replay runtime on the shared Lua evaluator.
//! Each spawn replays the stored Lua program from the top against `workflow_step`.
//! Done steps return their journaled results with no side effects; running steps suspend
//! without holding a runner process or slot.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const sqlite = @import("../store/sqlite.zig");
const provider_types = @import("../providers/types.zig");
const branch_ledger = @import("../subagent/branch_ledger.zig");
const run_module = @import("../subagent/run.zig");
const lua_engine = @import("../lua/engine.zig");
const lua_eval = @import("../lua/eval.zig");
const lua_host = @import("../lua/host.zig");
const lua_json = @import("../lua/json.zig");
const lua_lib = @import("../lua/lib.zig");
const lua_value = @import("../lua/value.zig");
const journal = @import("journal.zig");

const Eval = lua_eval.Eval;
const Value = lua_value.Value;
const FuncId = lua_value.FuncId;
const LuaError = lua_value.Error;
const NIL = lua_value.NIL;

pub const Db = sqlite.Db;
pub const BUDGET_TEXT = "workflow: instruction budget exceeded";
pub const MAX_ATTEMPTS: u32 = 3;
pub const STEP_BUDGET: u64 = 100_000;
pub const MEM_LIMIT: usize = 16 << 20;

const RUNS_ARG_MAX: usize = 256;

pub const ChildSpec = struct {
    id: []const u8,
    request_id: []const u8 = "",
    args_json: []const u8 = "",
    task: []const u8,
    kind: run_module.TaskKind = .code,
    name: []const u8 = "",
    model: []const u8 = "",
    effort: ?provider_types.Effort = null,
    base_branch: []const u8 = "",
    handoff: []const u8 = "",
    worktree: bool = false,
    group: []const u8 = "",
};

pub const StartResult = union(enum) {
    ok: []const u8,
    refused: []const u8,
};

pub const ChildStatus = struct {
    id: []const u8,
    state: run_module.State,
    result: []const u8 = "",
    @"error": []const u8 = "",
    status: run_module.Report = .none,
    branch: []const u8 = "",
    head: []const u8 = "",
    verdict: ?branch_ledger.Verdict = null,
    end_cause: run_module.EndCause = .none,
    content_flagged: bool = false,
    reset_at_ms: ?i64 = null,
    answer: []const u8 = "",
    drift: run_module.Drift = .none,
    drift_level: u8 = 0,
    drift_text: []const u8 = "",
    turn_count: u32 = 0,
};

pub const MailItem = struct {
    id: i64,
    sender: []const u8,
    text: []const u8,
    kind: []const u8 = "",
    run: []const u8 = "",
    at: i64 = 0,
};

pub const CallbackError = error{ OutOfMemory, Failed };

pub const VerbHandler = struct {
    verb: journal.Verb,
    name: []const u8,
    call: *const fn (
        ctx: ?*anyopaque,
        arena: Allocator,
        input_json: []const u8,
    ) CallbackError!journal.Outcome,
    ctx: ?*anyopaque = null,
};

pub const Callbacks = struct {
    ctx: *anyopaque,
    start_child: *const fn (
        ctx: *anyopaque,
        arena: Allocator,
        spec: ChildSpec,
    ) CallbackError!StartResult,
    lookup_child: *const fn (
        ctx: *anyopaque,
        arena: Allocator,
        id: []const u8,
    ) CallbackError!?ChildStatus,
    list_children: *const fn (
        ctx: *anyopaque,
        arena: Allocator,
    ) CallbackError![]const ChildStatus,
    read_mail: *const fn (
        ctx: *anyopaque,
        arena: Allocator,
    ) CallbackError![]const MailItem,
    send_decide: ?*const fn (
        ctx: *anyopaque,
        arena: Allocator,
        text: []const u8,
    ) CallbackError!i64 = null,
    lookup_reply: ?*const fn (
        ctx: *anyopaque,
        arena: Allocator,
        call_id: i64,
    ) CallbackError!?[]const u8 = null,
    find_call: ?*const fn (
        ctx: *anyopaque,
        text: []const u8,
    ) CallbackError!?i64 = null,
};

pub const ExecMode = enum {
    subagents,
    inline_local,
    inline_background,
};

pub const DeliverError = journal.Error || error{
    NotFound,
    NotRunning,
};

pub const InlineStage = struct {
    step_seq: u32,
    step_key: []u8,
    verb: journal.Verb,
    kind: run_module.TaskKind,
    task: []u8,
    name: []u8,
    args_json: []u8,

    pub fn deinit(self: *InlineStage, gpa: Allocator) void {
        gpa.free(self.step_key);
        gpa.free(self.task);
        gpa.free(self.name);
        gpa.free(self.args_json);
        self.* = undefined;
    }
};

pub const Wait = struct {
    kind: run_module.WaitKind,
    arg: []u8,
    until_ms: i64 = 0,
};

pub const Result = union(enum) {
    done: []u8,
    failed: []u8,
    wait: Wait,
    stage: InlineStage,

    pub fn deinit(res: *Result, gpa: Allocator) void {
        switch (res.*) {
            .done => |s| gpa.free(s),
            .failed => |s| gpa.free(s),
            .wait => |w| gpa.free(w.arg),
            .stage => |*st| st.deinit(gpa),
        }
        res.* = undefined;
    }
};

/// Returns true when the first line of `code` is a `--- inline=true` pragma comment.
pub fn parse_inline_pragma(code: []const u8) bool {
    const bom = "\xEF\xBB\xBF";
    const stripped = if (std.mem.startsWith(u8, code, bom)) code[bom.len..] else code;
    const nl = std.mem.indexOfScalar(u8, stripped, '\n') orelse stripped.len;
    var line = stripped[0..nl];
    if (line.len > 0 and line[line.len - 1] == '\r') {
        line = line[0 .. line.len - 1];
    }
    line = std.mem.trimStart(u8, line, " \t");
    if (!std.mem.startsWith(u8, line, "---")) return false;
    const after_dashes = std.mem.trimStart(u8, line[3..], " \t");
    const pragma = "inline=true";
    if (!std.mem.startsWith(u8, after_dashes, pragma)) return false;
    const tail = std.mem.trimStart(u8, after_dashes[pragma.len..], " \t");
    return tail.len == 0 or std.mem.startsWith(u8, tail, "--");
}

pub const DryResult = union(enum) {
    ok,
    refused: []u8,

    pub fn deinit(res: *DryResult, gpa: Allocator) void {
        switch (res.*) {
            .ok => {},
            .refused => |s| gpa.free(s),
        }
        res.* = undefined;
    }
};

pub const Options = struct {
    db: Db,
    owner: []const u8,
    code: []const u8,
    args_json: []const u8 = "",
    now_ms: i64,
    callbacks: Callbacks,
    verbs: []const VerbHandler = &.{},
    step_budget: u64 = STEP_BUDGET,
    mem_limit: usize = MEM_LIMIT,
    dry_run: bool = false,
    exec_mode: ExecMode = .subagents,
};

const Runtime = struct {
    gpa: Allocator,
    opts: Options,
    steps: []const journal.Step,
    cursor: usize = 0,
    stop_checks: u64 = 0,
    budget_hit: bool = false,
    dry_matched: bool = false,
    suspend_wait: ?Wait = null,
    suspend_stage: ?InlineStage = null,
    divergence: ?[]u8 = null,
    result_text: std.ArrayList(u8) = .empty,
    text_out: std.ArrayList(u8) = .empty,
    err_text: std.ArrayList(u8) = .empty,

    fn deinit(rt: *Runtime) void {
        rt.result_text.deinit(rt.gpa);
        rt.text_out.deinit(rt.gpa);
        rt.err_text.deinit(rt.gpa);
        if (rt.divergence) |d| rt.gpa.free(d);
        if (rt.suspend_wait) |w| rt.gpa.free(w.arg);
        if (rt.suspend_stage) |*st| st.deinit(rt.gpa);
    }

    fn is_inline_mode(rt: *const Runtime) bool {
        return rt.opts.exec_mode != .subagents or parse_inline_pragma(rt.opts.code);
    }

    fn host(rt: *Runtime) lua_host.Host {
        return .{ .ctx = rt, .vtable = &HOST_VTABLE };
    }

    fn make_stage(
        gpa: Allocator,
        step_seq: u32,
        step_key: []const u8,
        verb: journal.Verb,
        kind: run_module.TaskKind,
        task: []const u8,
        name: []const u8,
        args_json: []const u8,
    ) Allocator.Error!InlineStage {
        const key_copy = try gpa.dupe(u8, step_key);
        errdefer gpa.free(key_copy);
        const task_copy = try gpa.dupe(u8, task);
        errdefer gpa.free(task_copy);
        const name_copy = try gpa.dupe(u8, name);
        errdefer gpa.free(name_copy);
        const args_copy = try gpa.dupe(u8, args_json);
        errdefer gpa.free(args_copy);
        return .{
            .step_seq = step_seq,
            .step_key = key_copy,
            .verb = verb,
            .kind = kind,
            .task = task_copy,
            .name = name_copy,
            .args_json = args_copy,
        };
    }

    fn trigger_stage(
        rt: *Runtime,
        ev: *Eval,
        step_seq: u32,
        step_key: []const u8,
        verb: journal.Verb,
        kind: run_module.TaskKind,
        task: []const u8,
        name: []const u8,
        args_json: []const u8,
    ) LuaError {
        const stage = try make_stage(
            rt.gpa,
            step_seq,
            step_key,
            verb,
            kind,
            task,
            name,
            args_json,
        );
        if (rt.suspend_stage) |*old| old.deinit(rt.gpa);
        rt.suspend_stage = stage;
        ev.stopped = true;
        return lua_eval.throw(ev, "workflow stage yielded");
    }

    fn trigger_suspend(
        rt: *Runtime,
        ev: *Eval,
        kind: run_module.WaitKind,
        arg: []const u8,
        until_ms: i64,
    ) LuaError {
        if (rt.suspend_wait) |old| rt.gpa.free(old.arg);
        rt.suspend_wait = .{
            .kind = kind,
            .arg = try rt.gpa.dupe(u8, arg),
            .until_ms = until_ms,
        };
        ev.stopped = true;
        return lua_eval.throw(ev, "workflow suspended");
    }

    fn trigger_dry_matched(rt: *Runtime, ev: *Eval) LuaError {
        rt.dry_matched = true;
        ev.stopped = true;
        return lua_eval.throw(ev, "workflow dry replay matched");
    }

    fn trigger_divergence(
        rt: *Runtime,
        ev: *Eval,
        step_n: u32,
        have: journal.Verb,
        called: journal.Verb,
    ) LuaError {
        const div_msg = try std.fmt.allocPrint(
            rt.gpa,
            "workflow: the replay diverged at step {d}: " ++
                "the journal has {s} and the program called {s}",
            .{ step_n, @tagName(have), @tagName(called) },
        );
        if (!rt.opts.dry_run) {
            if (rt.opts.callbacks.send_decide) |send_decide| {
                const call_text = try std.fmt.allocPrint(
                    ev.arena,
                    "{s}\nOptions: patch / cancel",
                    .{div_msg},
                );
                const existing_id: ?i64 = if (rt.opts.callbacks.find_call) |find_call|
                    find_call(rt.opts.callbacks.ctx, call_text) catch null
                else
                    null;
                if (existing_id) |call_id| {
                    const reply: ?[]const u8 = if (rt.opts.callbacks.lookup_reply) |lookup|
                        lookup(rt.opts.callbacks.ctx, ev.arena, call_id) catch null
                    else
                        null;
                    if (reply) |ans| {
                        const trimmed = std.mem.trim(u8, ans, " \t\r\n");
                        if (std.ascii.eqlIgnoreCase(trimmed, "cancel")) {
                            if (rt.divergence) |old| rt.gpa.free(old);
                            rt.divergence = div_msg;
                            ev.stopped = true;
                            return lua_eval.throw(ev, div_msg);
                        }
                    }
                    rt.gpa.free(div_msg);
                    var id_buf: [32]u8 = undefined;
                    const id_str = std.fmt.bufPrint(&id_buf, "{d}", .{call_id}) catch unreachable;
                    return rt.trigger_suspend(ev, .reply, id_str, 0);
                }
                if (send_decide(rt.opts.callbacks.ctx, ev.arena, call_text)) |call_id| {
                    rt.gpa.free(div_msg);
                    var id_buf: [32]u8 = undefined;
                    const id_str = std.fmt.bufPrint(&id_buf, "{d}", .{call_id}) catch unreachable;
                    return rt.trigger_suspend(ev, .reply, id_str, 0);
                } else |_| {}
            }
        }
        if (rt.divergence) |old| rt.gpa.free(old);
        rt.divergence = div_msg;
        ev.stopped = true;
        return lua_eval.throw(ev, div_msg);
    }

    /// Checks or begins step `cursor + 1`. Returns the existing step if replaying, or the newly
    /// created `StepRef` if advancing past the journal.
    fn next_step(
        rt: *Runtime,
        ev: *Eval,
        verb: journal.Verb,
        input_json: []const u8,
    ) LuaError!union(enum) { existing: journal.Step, created: journal.StepRef } {
        var hash_buf: [16]u8 = undefined;
        const args_hash = journal.hash_args(input_json, &hash_buf);
        const step_n: u32 = @intCast(rt.cursor + 1);

        if (rt.cursor < rt.steps.len) {
            const existing = rt.steps[rt.cursor];
            if (existing.verb != verb or !std.mem.eql(u8, existing.args_hash, args_hash)) {
                return rt.trigger_divergence(ev, step_n, existing.verb, verb);
            }
            rt.cursor += 1;
            return .{ .existing = existing };
        }
        if (rt.opts.dry_run) return rt.trigger_dry_matched(ev);

        const ref = journal.journal_begin(
            rt.opts.db,
            rt.opts.owner,
            verb,
            input_json,
            rt.opts.now_ms,
        ) catch |err| {
            return lua_eval.throw(ev, try ev.arena.print("workflow journal error: {t}", .{err}));
        };
        rt.cursor += 1;
        return .{ .created = ref };
    }
};

const HOST_VTABLE: lua_host.Host.VTable = .{
    .out = host_out,
    .stop = host_stop,
};

fn host_out(ctx: *anyopaque, kind: lua_host.Kind, text: []const u8) std.Io.Writer.Error!void {
    const rt: *Runtime = @ptrCast(@alignCast(ctx));
    switch (kind) {
        .result => {
            rt.result_text.clearRetainingCapacity();
            rt.result_text.appendSlice(rt.gpa, text) catch return error.WriteFailed;
        },
        .text => {
            if (rt.text_out.items.len > 0) {
                rt.text_out.append(rt.gpa, '\n') catch return error.WriteFailed;
            }
            rt.text_out.appendSlice(rt.gpa, text) catch return error.WriteFailed;
        },
        .err => {
            rt.err_text.clearRetainingCapacity();
            rt.err_text.appendSlice(rt.gpa, text) catch return error.WriteFailed;
        },
        .console => {},
    }
}

fn host_stop(ctx: *anyopaque) bool {
    const rt: *Runtime = @ptrCast(@alignCast(ctx));
    if (rt.suspend_wait != null or rt.suspend_stage != null or
        rt.divergence != null or rt.dry_matched)
    {
        return true;
    }
    rt.stop_checks += 1;
    if (rt.stop_checks * lua_eval.STOP_EVERY >= rt.opts.step_budget) {
        rt.budget_hit = true;
        return true;
    }
    return false;
}

fn encode_input(ev: *Eval, args: []const Value) LuaError![]const u8 {
    if (args.len == 0 or args[0].kind == .nil) return "{}";
    const encoded = try lua_json.encode(ev, args[0..1]);
    return try ev.arena.dupe(u8, encoded);
}

fn decode_json_value(ev: *Eval, text: []const u8) LuaError!Value {
    const s = try lua_value.str_copy(&ev.o, ev.arena, text);
    return try lua_json.decode(ev, s);
}

fn get_rt(ev: *Eval) *Runtime {
    return @ptrCast(@alignCast(ev.lib_ctx.?));
}

fn field_str(ev: *Eval, t: lua_value.TableId, key: []const u8) []const u8 {
    const v = lua_value.raw_get_str(&ev.o, t, key);
    return if (v.kind == .string) lua_value.as_str(&ev.o, v) else "";
}

fn field_bool(ev: *Eval, t: lua_value.TableId, key: []const u8) bool {
    const v = lua_value.raw_get_str(&ev.o, t, key);
    return v.kind == .bool and v.u.b;
}

fn binding_subagent_start(ev: *Eval, args: []const Value, _: FuncId) LuaError![]const Value {
    const rt = get_rt(ev);
    const tbl = try lua_lib.check_table(ev, args, 0, "subagent.start");
    const task = field_str(ev, tbl, "task");
    if (task.len == 0) return lua_eval.throw(ev, "subagent.start: task is required");

    const kind_str = field_str(ev, tbl, "kind");
    const kind: run_module.TaskKind = if (kind_str.len == 0)
        .code
    else
        run_module.TaskKind.parse(kind_str) catch {
            const msg = try ev.arena.print("subagent.start: unknown kind '{s}'", .{kind_str});
            return lua_eval.throw(ev, msg);
        };

    const input_json = try encode_input(ev, args);
    const step_choice = try rt.next_step(ev, .start, input_json);

    const StartStep = struct { journal.StepRef, u32, []const u8, bool };
    const ref, const attempt, const existing_child, const was_pending = @as(
        StartStep,
        switch (step_choice) {
            .existing => |step| switch (step.state) {
                .done, .failed => {
                    const res = try decode_json_value(ev, step.result orelse "{}");
                    return lua_lib.ret1(ev, res);
                },
                .pending, .running => blk: {
                    if (rt.opts.dry_run) return rt.trigger_dry_matched(ev);
                    break :blk .{
                        .{ .run = rt.opts.owner, .n = step.n },
                        step.attempt,
                        step.child,
                        step.state == .pending,
                    };
                },
            },
            .created => |r| .{ r, 1, "", false },
        },
    );

    var req_buf: [48]u8 = undefined;
    const req_id = std.fmt.bufPrint(&req_buf, "wf.{d}.{d}", .{ ref.n, attempt }) catch unreachable;

    const inline_val = lua_value.raw_get_str(&ev.o, tbl, "inline");
    const force_subagent = inline_val.kind == .bool and !inline_val.u.b;
    if (rt.is_inline_mode() and !force_subagent) {
        if (was_pending) {
            journal.journal_mark_running(rt.opts.db, ref) catch |err| {
                const msg = try ev.arena.print("workflow journal_mark_running error: {t}", .{err});
                return lua_eval.throw(ev, msg);
            };
        }
        return rt.trigger_stage(
            ev,
            ref.n,
            req_id,
            .start,
            kind,
            task,
            field_str(ev, tbl, "name"),
            input_json,
        );
    }

    var id_buf: [19]u8 = undefined;
    const child_id = if (existing_child.len > 0)
        existing_child
    else
        run_module.request_run_id(&id_buf, rt.opts.owner, req_id);

    const start_res = rt.opts.callbacks.start_child(rt.opts.callbacks.ctx, ev.arena, .{
        .id = child_id,
        .request_id = req_id,
        .args_json = input_json,
        .task = task,
        .kind = kind,
        .name = field_str(ev, tbl, "name"),
        .model = field_str(ev, tbl, "model"),
        .worktree = field_bool(ev, tbl, "worktree"),
        .group = field_str(ev, tbl, "group"),
    }) catch |err| {
        const err_json = try std.fmt.allocPrint(
            ev.arena,
            "{{\"ok\":false,\"error\":\"start_child failed: {t}\"}}",
            .{err},
        );
        journal.journal_end(rt.opts.db, ref, .{
            .failed = .{ .cause = .@"error", .result = err_json },
        }, rt.opts.now_ms) catch |end_err| {
            std.log.warn("workflow: journal_end on start failure failed: {t}", .{end_err});
        };
        return lua_eval.throw(ev, try ev.arena.print("subagent.start failed: {t}", .{err}));
    };
    const started_id = switch (start_res) {
        .ok => |id| id,
        .refused => |why| {
            const err_json = try std.json.Stringify.valueAlloc(
                ev.arena,
                .{ .ok = false, .@"error" = why },
                .{},
            );
            journal.journal_end(rt.opts.db, ref, .{
                .failed = .{ .cause = .@"error", .result = err_json },
            }, rt.opts.now_ms) catch |end_err| {
                std.log.warn("workflow: journal_end on start refusal failed: {t}", .{end_err});
            };
            return lua_eval.throw(ev, why);
        },
    };

    journal.journal_child(rt.opts.db, ref, started_id) catch |err| {
        return lua_eval.throw(ev, try ev.arena.print("workflow journal_child error: {t}", .{err}));
    };
    const result_json = try std.fmt.allocPrint(ev.arena, "{{\"run\":\"{s}\"}}", .{started_id});
    journal.journal_end(rt.opts.db, ref, .{ .done = result_json }, rt.opts.now_ms) catch |err| {
        return lua_eval.throw(ev, try ev.arena.print("workflow journal_end error: {t}", .{err}));
    };
    return lua_lib.ret1(ev, try decode_json_value(ev, result_json));
}

fn binding_wait(ev: *Eval, args: []const Value, _: FuncId) LuaError![]const Value {
    const rt = get_rt(ev);
    const input_json = try encode_input(ev, args);
    const step_choice = try rt.next_step(ev, .wait, input_json);

    const ref: journal.StepRef = switch (step_choice) {
        .existing => |step| switch (step.state) {
            .done, .failed => {
                const res = try decode_json_value(ev, step.result orelse "{}");
                return lua_lib.ret1(ev, res);
            },
            .pending, .running => blk: {
                if (rt.opts.dry_run) return rt.trigger_dry_matched(ev);
                break :blk .{ .run = rt.opts.owner, .n = step.n };
            },
        },
        .created => |r| r,
    };

    // Collect requested run ids from `runs` (or `ids`), or empty for all children.
    var wanted: std.ArrayList([]const u8) = .empty;
    if (args.len > 0 and args[0].kind == .table) {
        const tbl = args[0].u.t;
        const list_val = blk: {
            const r_val = lua_value.raw_get_str(&ev.o, tbl, "runs");
            if (r_val.kind == .table) break :blk r_val;
            const i_val = lua_value.raw_get_str(&ev.o, tbl, "ids");
            if (i_val.kind == .table) break :blk i_val;
            break :blk NIL;
        };
        if (list_val.kind == .table) {
            var idx: i64 = 1;
            while (idx <= RUNS_ARG_MAX) : (idx += 1) {
                const item = lua_value.raw_get(&ev.o, list_val.u.t, lua_value.int_value(idx));
                if (item.kind == .nil) break;
                if (item.kind != .string) {
                    return lua_eval.throw(ev, "wait: runs entries must be strings");
                }
                try wanted.append(ev.arena, lua_value.as_str(&ev.o, item));
            }
        }
    }

    var statuses: std.ArrayList(ChildStatus) = .empty;
    if (wanted.items.len > 0) {
        for (wanted.items) |id| {
            const st = rt.opts.callbacks.lookup_child(
                rt.opts.callbacks.ctx,
                ev.arena,
                id,
            ) catch |err| {
                return lua_eval.throw(ev, try ev.arena.print("wait lookup failed: {t}", .{err}));
            };
            if (st) |status| {
                if (status.state.live()) {
                    return rt.trigger_suspend(ev, .subagent, id, 0);
                }
                try statuses.append(ev.arena, status);
            } else {
                const msg = try ev.arena.print("wait: {s} is not a child of this workflow", .{id});
                const err_json = try std.json.Stringify.valueAlloc(
                    ev.arena,
                    .{ .ok = false, .@"error" = msg },
                    .{},
                );
                journal.journal_end(rt.opts.db, ref, .{
                    .failed = .{ .cause = .@"error", .result = err_json },
                }, rt.opts.now_ms) catch |end_err| {
                    std.log.warn("workflow: journal_end on wait refusal failed: {t}", .{end_err});
                };
                return lua_eval.throw(ev, msg);
            }
        }
    } else {
        const all = rt.opts.callbacks.list_children(rt.opts.callbacks.ctx, ev.arena) catch |err| {
            return lua_eval.throw(ev, try ev.arena.print("wait list_children failed: {t}", .{err}));
        };
        for (all) |status| {
            if (status.state.live()) {
                return rt.trigger_suspend(ev, .children, "", 0);
            }
            try statuses.append(ev.arena, status);
        }
    }

    // All waited runs are terminal: serialize typed result, end journal row, and return.
    const JsonRun = struct {
        id: []const u8,
        state: []const u8,
        result: []const u8,
        @"error": []const u8,
        status: []const u8,
        branch: []const u8,
        head: []const u8,
        verdict: []const u8,
    };
    var out_runs = try ev.arena.alloc(JsonRun, statuses.items.len);
    for (statuses.items, 0..) |st, i| {
        out_runs[i] = .{
            .id = st.id,
            .state = @tagName(st.state),
            .result = st.result,
            .@"error" = st.@"error",
            .status = if (st.status == .none) "" else @tagName(st.status),
            .branch = st.branch,
            .head = st.head,
            .verdict = if (st.verdict) |v| @tagName(v) else "",
        };
    }
    const result_json = try std.json.Stringify.valueAlloc(ev.arena, .{ .runs = out_runs }, .{});
    journal.journal_end(rt.opts.db, ref, .{ .done = result_json }, rt.opts.now_ms) catch |err| {
        return lua_eval.throw(ev, try ev.arena.print("workflow journal_end error: {t}", .{err}));
    };
    return lua_lib.ret1(ev, try decode_json_value(ev, result_json));
}

fn binding_sleep(ev: *Eval, args: []const Value, _: FuncId) LuaError![]const Value {
    const rt = get_rt(ev);
    const tbl = try lua_lib.check_table(ev, args, 0, "sleep");
    const ms_val = lua_value.raw_get_str(&ev.o, tbl, "ms");
    const ms = lua_eval.to_integer_strict(&ev.o, ms_val) orelse {
        return lua_eval.throw(ev, "sleep: ms integer is required");
    };

    const input_json = try encode_input(ev, args);
    const step_choice = try rt.next_step(ev, .sleep, input_json);

    const ref: journal.StepRef, const created_ms: i64 = switch (step_choice) {
        .existing => |step| switch (step.state) {
            .done, .failed => {
                const res = try decode_json_value(ev, step.result orelse "{}");
                return lua_lib.ret1(ev, res);
            },
            .pending, .running => blk: {
                if (rt.opts.dry_run) return rt.trigger_dry_matched(ev);
                break :blk .{ .{ .run = rt.opts.owner, .n = step.n }, step.created };
            },
        },
        .created => |r| .{ r, rt.opts.now_ms },
    };

    const until_ms = created_ms + @max(ms, 0);
    if (ms > 0 and rt.opts.now_ms < until_ms) {
        return rt.trigger_suspend(ev, .timer, "", until_ms);
    }

    const result_json = try std.fmt.allocPrint(
        ev.arena,
        "{{\"ok\":true,\"until_ms\":{d}}}",
        .{until_ms},
    );
    journal.journal_end(rt.opts.db, ref, .{ .done = result_json }, rt.opts.now_ms) catch |err| {
        return lua_eval.throw(ev, try ev.arena.print("workflow journal_end error: {t}", .{err}));
    };
    return lua_lib.ret1(ev, try decode_json_value(ev, result_json));
}

fn binding_decide(ev: *Eval, args: []const Value, _: FuncId) LuaError![]const Value {
    const rt = get_rt(ev);
    const tbl = try lua_lib.check_table(ev, args, 0, "decide");
    const question = field_str(ev, tbl, "question");
    if (question.len == 0) return lua_eval.throw(ev, "decide: question is required");

    var options: std.ArrayList([]const u8) = .empty;
    const opts_val = lua_value.raw_get_str(&ev.o, tbl, "options");
    if (opts_val.kind != .nil) {
        if (opts_val.kind != .table) {
            return lua_eval.throw(ev, "decide: options must be a list of strings");
        }
        var idx: i64 = 1;
        while (idx <= RUNS_ARG_MAX) : (idx += 1) {
            const item = lua_value.raw_get(&ev.o, opts_val.u.t, lua_value.int_value(idx));
            if (item.kind == .nil) break;
            if (item.kind != .string) {
                return lua_eval.throw(ev, "decide: options must be a list of strings");
            }
            try options.append(ev.arena, lua_value.as_str(&ev.o, item));
        }
    }

    const input_json = try encode_input(ev, args);
    const step_choice = try rt.next_step(ev, .decide, input_json);

    const DecideStep = struct { journal.StepRef, []const u8 };
    const ref, const existing_call = @as(DecideStep, switch (step_choice) {
        .existing => |step| switch (step.state) {
            .done, .failed => {
                const res = try decode_json_value(ev, step.result orelse "\"\"");
                return lua_lib.ret1(ev, res);
            },
            .pending, .running => blk: {
                if (rt.opts.dry_run) return rt.trigger_dry_matched(ev);
                break :blk .{ .{ .run = rt.opts.owner, .n = step.n }, step.child };
            },
        },
        .created => |r| .{ r, "" },
    });

    if (existing_call.len > 0) {
        const call_id = std.fmt.parseInt(i64, existing_call, 10) catch {
            return lua_eval.throw(ev, "decide: invalid stored call id");
        };
        const lookup = rt.opts.callbacks.lookup_reply orelse {
            return lua_eval.throw(ev, "decide: reply lookup unavailable");
        };
        const answer = lookup(rt.opts.callbacks.ctx, ev.arena, call_id) catch |err| {
            const msg = try ev.arena.print("decide reply lookup failed: {t}", .{err});
            return lua_eval.throw(ev, msg);
        };
        if (answer) |ans| {
            const result_json = try std.json.Stringify.valueAlloc(ev.arena, ans, .{});
            journal.journal_end(
                rt.opts.db,
                ref,
                .{ .done = result_json },
                rt.opts.now_ms,
            ) catch |err| {
                const msg = try ev.arena.print("workflow journal_end error: {t}", .{err});
                return lua_eval.throw(ev, msg);
            };
            return lua_lib.ret1(ev, try lua_value.str_copy(&ev.o, ev.arena, ans));
        }
        return rt.trigger_suspend(ev, .reply, existing_call, 0);
    }

    const send_decide = rt.opts.callbacks.send_decide orelse {
        return lua_eval.throw(ev, "decide: mail callback unavailable");
    };
    const call_text = blk: {
        if (options.items.len == 0) break :blk question;
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(ev.arena, question);
        try out.appendSlice(ev.arena, "\nOptions: ");
        for (options.items, 0..) |opt, i| {
            if (i > 0) try out.appendSlice(ev.arena, " / ");
            try out.appendSlice(ev.arena, opt);
        }
        break :blk out.items;
    };
    const call_id = send_decide(rt.opts.callbacks.ctx, ev.arena, call_text) catch |err| {
        return lua_eval.throw(ev, try ev.arena.print("decide mail failed: {t}", .{err}));
    };
    var id_buf: [32]u8 = undefined;
    const id_str = std.fmt.bufPrint(&id_buf, "{d}", .{call_id}) catch unreachable;
    journal.journal_child(rt.opts.db, ref, id_str) catch |err| {
        return lua_eval.throw(ev, try ev.arena.print("workflow journal_child error: {t}", .{err}));
    };
    return rt.trigger_suspend(ev, .reply, id_str, 0);
}

fn binding_state_mail(ev: *Eval, _: []const Value, _: FuncId) LuaError![]const Value {
    const rt = get_rt(ev);
    // State readers are not journaled: each replay reads current state.
    const items = rt.opts.callbacks.read_mail(rt.opts.callbacks.ctx, ev.arena) catch |err| {
        return lua_eval.throw(ev, try ev.arena.print("state.mail failed: {t}", .{err}));
    };
    const arr = try lua_value.new_table(&ev.o, ev.arena, @intCast(items.len), .none);
    for (items, 0..) |m, i| {
        const entry = try lua_value.new_table(&ev.o, ev.arena, 0, .none);
        try lua_value.raw_set_str(&ev.o, ev.arena, entry, "id", lua_value.int_value(m.id));
        const sender_s = try lua_value.str_copy(&ev.o, ev.arena, m.sender);
        const text_s = try lua_value.str_copy(&ev.o, ev.arena, m.text);
        const kind_s = try lua_value.str_copy(&ev.o, ev.arena, m.kind);
        const run_s = try lua_value.str_copy(&ev.o, ev.arena, m.run);
        try lua_value.raw_set_str(&ev.o, ev.arena, entry, "sender", sender_s);
        try lua_value.raw_set_str(&ev.o, ev.arena, entry, "text", text_s);
        try lua_value.raw_set_str(&ev.o, ev.arena, entry, "kind", kind_s);
        try lua_value.raw_set_str(&ev.o, ev.arena, entry, "run", run_s);
        try lua_value.raw_set_str(&ev.o, ev.arena, entry, "at", lua_value.int_value(m.at));
        const idx_v = lua_value.int_value(@intCast(i + 1));
        try lua_value.raw_set(&ev.o, ev.arena, arr, idx_v, lua_value.table_value(entry));
    }
    return lua_lib.ret1(ev, lua_value.table_value(arr));
}

fn binding_pluggable_verb(ev: *Eval, args: []const Value, f: FuncId) LuaError![]const Value {
    const rt = get_rt(ev);
    const ni = ev.o.native_index(@backingInt(f));
    const vals = ev.o.natives.items(.vals)[ni];
    assert(vals.len == 1 and vals[0].kind == .int);
    const handler_idx: usize = @intCast(vals[0].u.i);
    const handler = rt.opts.verbs[handler_idx];

    const input_json = try encode_input(ev, args);
    const step_choice = try rt.next_step(ev, handler.verb, input_json);

    const ref: journal.StepRef = switch (step_choice) {
        .existing => |step| switch (step.state) {
            .done, .failed => {
                const res = try decode_json_value(ev, step.result orelse "{}");
                return lua_lib.ret1(ev, res);
            },
            .pending, .running => blk: {
                if (rt.opts.dry_run) return rt.trigger_dry_matched(ev);
                const r: journal.StepRef = .{ .run = rt.opts.owner, .n = step.n };
                if (step.attempt >= MAX_ATTEMPTS) {
                    const fail_json =
                        "{\"ok\":false,\"error\":" ++
                        "\"step exceeded max attempts after host restart\"}";
                    journal.journal_end(rt.opts.db, r, .{
                        .failed = .{ .cause = .host_restart, .result = fail_json },
                    }, rt.opts.now_ms) catch |err| {
                        const msg = try ev.arena.print("workflow journal_end error: {t}", .{err});
                        return lua_eval.throw(ev, msg);
                    };
                    return lua_lib.ret1(ev, try decode_json_value(ev, fail_json));
                }
                _ = journal.journal_retry(rt.opts.db, r, rt.opts.now_ms) catch |err| {
                    const msg = try ev.arena.print("workflow journal_retry error: {t}", .{err});
                    return lua_eval.throw(ev, msg);
                };
                break :blk r;
            },
        },
        .created => |r| r,
    };

    const outcome = handler.call(handler.ctx, ev.arena, input_json) catch |err| {
        const fail_json = try std.fmt.allocPrint(
            ev.arena,
            "{{\"ok\":false,\"error\":\"{s} failed: {t}\"}}",
            .{ handler.name, err },
        );
        journal.journal_end(rt.opts.db, ref, .{
            .failed = .{ .cause = .@"error", .result = fail_json },
        }, rt.opts.now_ms) catch |end_err| {
            std.log.warn("workflow: journal_end on verb failure failed: {t}", .{end_err});
        };
        return lua_lib.ret1(ev, try decode_json_value(ev, fail_json));
    };
    journal.journal_end(rt.opts.db, ref, outcome, rt.opts.now_ms) catch |err| {
        return lua_eval.throw(ev, try ev.arena.print("workflow journal_end error: {t}", .{err}));
    };
    const res_json = switch (outcome) {
        .done => |s| s,
        .failed => |f_out| f_out.result,
    };
    return lua_lib.ret1(ev, try decode_json_value(ev, res_json));
}

fn setup_env(ev: *Eval) LuaError!void {
    const rt = get_rt(ev);
    const g = ev.globals;

    // Strip non-workflow globals from base setup.
    for ([_][]const u8{
        "debug", "load", "loadfile", "dofile", "collectgarbage", "coroutine", "store",
    }) |name| {
        try lua_value.raw_set_str(&ev.o, ev.arena, g, name, NIL);
    }
    try lua_value.raw_set_str(&ev.o, ev.arena, ev.string_lib, "dump", NIL);

    // args global
    if (rt.opts.args_json.len > 0) {
        const decoded = try decode_json_value(ev, rt.opts.args_json);
        try lua_value.raw_set_str(&ev.o, ev.arena, g, "args", decoded);
    } else {
        const empty = try lua_value.new_table(&ev.o, ev.arena, 0, .none);
        try lua_value.raw_set_str(&ev.o, ev.arena, g, "args", lua_value.table_value(empty));
    }

    // subagent table
    const subagent = try lua_value.new_table(&ev.o, ev.arena, 0, .none);
    try lua_lib.set_fn(ev, subagent, "start", binding_subagent_start);
    try lua_value.raw_set_str(&ev.o, ev.arena, g, "subagent", lua_value.table_value(subagent));

    // wait, sleep, and decide globals
    try lua_lib.set_fn(ev, g, "wait", binding_wait);
    try lua_lib.set_fn(ev, g, "sleep", binding_sleep);
    try lua_lib.set_fn(ev, g, "decide", binding_decide);

    // state table (read-only readers, not journaled)
    const state_tbl = try lua_value.new_table(&ev.o, ev.arena, 0, .none);
    try lua_lib.set_fn(ev, state_tbl, "mail", binding_state_mail);
    try lua_value.raw_set_str(&ev.o, ev.arena, g, "state", lua_value.table_value(state_tbl));

    // Pluggable deterministic verbs (ORCH-FIX)
    for (rt.opts.verbs, 0..) |handler, i| {
        const func = try lua_lib.builtin(ev, handler.name, binding_pluggable_verb);
        const ni = ev.o.native_index(@backingInt(func.u.func));
        const vals = try ev.arena.alloc(Value, 1);
        vals[0] = lua_value.int_value(@intCast(i));
        ev.o.natives.items(.vals)[ni] = vals;
        try lua_value.raw_set_str(&ev.o, ev.arena, g, handler.name, func);
    }
}

pub fn replay(gpa: Allocator, opts: Options) error{OutOfMemory}!Result {
    var step_arena: std.heap.ArenaAllocator = .init(gpa);
    defer step_arena.deinit();
    const steps = journal.journal_load(opts.db, step_arena.allocator(), opts.owner) catch |err| {
        const msg = try std.fmt.allocPrint(gpa, "workflow journal load failed: {t}", .{err});
        return .{ .failed = msg };
    };

    var rt: Runtime = .{
        .gpa = gpa,
        .opts = opts,
        .steps = steps,
    };
    defer rt.deinit();

    const end = lua_engine.run(gpa, rt.host(), opts.code, .{
        .chunk = "=workflow",
        .mem_limit = opts.mem_limit,
        .setup = setup_env,
        .lib_ctx = &rt,
        .prelude_sites = false,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            const msg = try std.fmt.allocPrint(gpa, "workflow runtime error: {t}", .{err});
            return .{ .failed = msg };
        },
    };

    if (rt.divergence) |msg| {
        rt.divergence = null;
        return .{ .failed = msg };
    }
    if (rt.suspend_wait) |w| {
        rt.suspend_wait = null;
        return .{ .wait = w };
    }
    if (rt.suspend_stage) |st| {
        rt.suspend_stage = null;
        return .{ .stage = st };
    }
    if (rt.budget_hit) {
        return .{ .failed = try gpa.dupe(u8, BUDGET_TEXT) };
    }
    return switch (end) {
        .done => .{ .done = try gpa.dupe(
            u8,
            if (rt.result_text.items.len > 0) rt.result_text.items else rt.text_out.items,
        ) },
        .failed, .stopped, .exited => .{ .failed = try gpa.dupe(
            u8,
            if (rt.err_text.items.len > 0) rt.err_text.items else "workflow failed",
        ) },
    };
}

/// Dry-replays `opts.code` against the existing journal with no side effects.
/// Returns `.ok` when the program matches the entire journaled prefix; otherwise returns
/// `.refused` naming the first differing step (or the error).
pub fn dry_replay(gpa: Allocator, opts: Options) error{OutOfMemory}!DryResult {
    var step_arena: std.heap.ArenaAllocator = .init(gpa);
    defer step_arena.deinit();
    const steps = journal.journal_load(opts.db, step_arena.allocator(), opts.owner) catch |err| {
        const msg = try std.fmt.allocPrint(gpa, "workflow journal load failed: {t}", .{err});
        return .{ .refused = msg };
    };

    var dry_opts = opts;
    dry_opts.dry_run = true;
    var rt: Runtime = .{
        .gpa = gpa,
        .opts = dry_opts,
        .steps = steps,
    };
    defer rt.deinit();

    const end = lua_engine.run(gpa, rt.host(), opts.code, .{
        .chunk = "=workflow",
        .mem_limit = opts.mem_limit,
        .setup = setup_env,
        .lib_ctx = &rt,
        .prelude_sites = false,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            const msg = try std.fmt.allocPrint(gpa, "workflow runtime error: {t}", .{err});
            return .{ .refused = msg };
        },
    };

    if (rt.divergence) |msg| {
        rt.divergence = null;
        return .{ .refused = msg };
    }
    if (rt.dry_matched) return .ok;
    if (rt.budget_hit) return .{ .refused = try gpa.dupe(u8, BUDGET_TEXT) };
    if (end != .done) {
        return .{ .refused = try gpa.dupe(
            u8,
            if (rt.err_text.items.len > 0) rt.err_text.items else "workflow failed",
        ) };
    }
    if (rt.cursor < rt.steps.len) {
        const step_n: u32 = @intCast(rt.cursor + 1);
        const msg = try std.fmt.allocPrint(
            gpa,
            "workflow: the replay diverged at step {d}: " ++
                "the journal has {s} and the program called end",
            .{ step_n, @tagName(rt.steps[rt.cursor].verb) },
        );
        return .{ .refused = msg };
    }
    return .ok;
}

/// Completes a running inline workflow stage step in `workflow_step` so the next `replay`
/// receives the delivered payload deterministically.
pub fn deliver_inline_stage(
    db: Db,
    gpa: Allocator,
    owner: []const u8,
    step_seq: u32,
    outcome: journal.Outcome,
    now_ms: i64,
) DeliverError!void {
    _ = gpa;
    if (owner.len == 0 or step_seq == 0) return error.NotFound;
    const ref: journal.StepRef = .{ .run = owner, .n = step_seq };
    const state = (try journal.journal_state(db, ref)) orelse return error.NotFound;
    if (state != .running) return error.NotRunning;
    try journal.journal_end(db, ref, outcome, now_ms);
}
