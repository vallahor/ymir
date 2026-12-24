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
const db_module = @import("../subagent/db.zig");
const run_module = @import("../subagent/run.zig");
const lua_ast = @import("../lua/ast.zig");
const lua_engine = @import("../lua/engine.zig");
const lua_eval = @import("../lua/eval.zig");
const lua_host = @import("../lua/host.zig");
const lua_json = @import("../lua/json.zig");
const lua_lib = @import("../lua/lib.zig");
const lua_math = @import("../lua/lib_math.zig");
const lua_meta = @import("../lua/meta.zig");
const lua_parser = @import("../lua/parser.zig");
const lua_value = @import("../lua/value.zig");
const data_helpers = @import("../codemode/data_helpers.zig");
const journal = @import("journal.zig");
const specializations = @import("specializations.zig");
const planner_steps_max = @import("../subagent/planner.zig").PLAN_STEPS_MAX;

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
/// Maximum nesting depth for child workflows started via `workflow.start{}`.
pub const NESTED_DEPTH_MAX: u32 = 8;
pub const NO_REPORT_FALLBACK_ERROR = "turn ended without done{} after host nudge";
pub const NO_REPORT_DIAG_WITH_TEXT =
    "child ended with plain text without calling done{} after host nudge; " ++
    "final text preserved in result/answer";
pub const NO_REPORT_DIAG_EMPTY =
    "child ended without calling done{} after host nudge; no output captured";

const RUNS_ARG_MAX: usize = 256;

pub const ChildSpec = struct {
    id: []const u8,
    request_id: []const u8 = "",
    args_json: []const u8 = "",
    task: []const u8,
    kind: run_module.TaskKind = .code,
    /// 1-based ordinal of this `subagent.start` stage in the workflow (0: unknown).
    stage_index: u32 = 0,
    name: []const u8 = "",
    model: []const u8 = "",
    effort: ?provider_types.Effort = null,
    base_branch: []const u8 = "",
    handoff: []const u8 = "",
    from: []const u8 = "",
    /// The earlier run of the same stage: it resumes with `task`. When it cannot resume, the new
    /// run starts from its branch.
    rework: []const u8 = "",
    worktree: bool = false,
    group: []const u8 = "",
    /// Execution target: empty or `"local"` runs locally; any other value names a remote host.
    target: []const u8 = "",
    specialization: []const u8 = "",
    instructions: []const u8 = "",
    prompt_mode: specializations.PromptMode = .append,
    commands: []const []const u8 = &.{},
    skills: []const []const u8 = &.{},
};
/// Child workflow spec for `Callbacks.start_workflow` or `Callbacks.dispatch_remote`.
pub const WorkflowChildSpec = struct {
    id: []const u8,
    request_id: []const u8 = "",
    name: []const u8 = "",
    path: []const u8 = "",
    code: []const u8 = "",
    args_json: []const u8 = "{}",
    /// The whole call; `model`, `effort` and `models` can be next to `args`.
    call_json: []const u8 = "{}",
    target: []const u8 = "",
    depth: u32 = 1,
};

/// Work unit passed to `Callbacks.dispatch_remote` for non-local execution targets.
pub const RemoteSpec = union(enum) {
    child: ChildSpec,
    workflow: WorkflowChildSpec,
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
    safe_to_repeat: bool = false,
    side_effect_kind: journal.SideEffectKind = .none,
};

pub const RevisionCheck = enum {
    ok,
    changed,
    missing_enqueued,
    missing_current,
};

pub const RevisionError = journal.Error || CallbackError;
pub const GitHeadError = Allocator.Error || error{GitFailed};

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
    current_revision: ?*const fn (
        ctx: *anyopaque,
        arena: Allocator,
    ) CallbackError![]const u8 = null,
    start_workflow: ?*const fn (
        ctx: *anyopaque,
        arena: Allocator,
        spec: WorkflowChildSpec,
    ) CallbackError!StartResult = null,
    dispatch_remote: ?*const fn (
        ctx: *anyopaque,
        arena: Allocator,
        target: []const u8,
        spec: RemoteSpec,
    ) CallbackError!StartResult = null,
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
    /// 1-based ordinal of this `subagent.start` stage in the workflow (0: unknown).
    stage_index: u32 = 0,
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
    any_child: bool = false,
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
    source_revision: journal.SourceRevision = .latest,
    enqueued_commit: []const u8 = "",
    current_commit: []const u8 = "",
    /// Nesting depth of this workflow run (0 = top-level).
    depth: u32 = 0,
};

/// Evaluates whether a workflow run may execute under its configured `source_revision` policy.
/// Loads `workflow_run_meta` for `owner` when present and fills missing options defaults from it.
pub fn check_source_revision(
    db: Db,
    arena: Allocator,
    owner: []const u8,
    opts_rev: journal.SourceRevision,
    opts_enqueued: []const u8,
    opts_current: []const u8,
    cb_ctx: *anyopaque,
    current_cb: ?*const fn (ctx: *anyopaque, arena: Allocator) CallbackError![]const u8,
) RevisionError!RevisionCheck {
    const meta = try journal.load_run_meta(db, arena, owner);
    const effective_rev: journal.SourceRevision = if (opts_rev != .latest)
        opts_rev
    else if (meta) |m|
        m.source_revision
    else
        .latest;
    const effective_enqueued: []const u8 = if (opts_enqueued.len > 0)
        opts_enqueued
    else if (meta) |m|
        m.enqueued_commit
    else
        "";

    return switch (effective_rev) {
        .latest => .ok,
        .pinned => blk: {
            if (effective_enqueued.len == 0) break :blk .missing_enqueued;
            const resolved_current: []const u8 = if (opts_current.len > 0)
                opts_current
            else if (current_cb) |cb|
                try cb(cb_ctx, arena)
            else
                "";
            if (resolved_current.len == 0) break :blk .missing_current;
            if (!std.mem.eql(u8, effective_enqueued, resolved_current)) break :blk .changed;
            break :blk .ok;
        },
    };
}

/// Returns the user-visible refusal detail for a non-ok `RevisionCheck`.
pub fn revision_refusal_message(check: RevisionCheck) []const u8 {
    return switch (check) {
        .ok => "",
        .changed => "workflow: source_revision_changed: " ++
            "current commit differs from enqueued_commit",
        .missing_enqueued => "workflow: source_revision_changed: " ++
            "pinned revision requires enqueued_commit",
        .missing_current => "workflow: source_revision_changed: " ++
            "pinned revision could not resolve current commit",
    };
}

/// If the latest journal step is still `.pending` or `.running`, marks it `.failed` with
/// `Cause.source_revision_changed`.
pub fn fail_open_step_on_revision_change(
    db: Db,
    arena: Allocator,
    steps: []const journal.Step,
    detail: []const u8,
    now_ms: i64,
) journal.Error!void {
    if (steps.len == 0) return;
    const last = steps[steps.len - 1];
    switch (last.state) {
        .pending, .running => {
            const fail_json = try std.json.Stringify.valueAlloc(arena, .{
                .ok = false,
                .cause = @tagName(journal.Cause.source_revision_changed),
                .@"error" = detail,
            }, .{});
            try journal.journal_end(
                db,
                .{ .run = last.run, .n = last.n },
                .{ .failed = .{ .cause = .source_revision_changed, .result = fail_json } },
                now_ms,
            );
        },
        .done, .failed => {},
    }
}

/// Resolves the current HEAD commit hash in `cwd` using `git -C <cwd> rev-parse HEAD`.
pub fn resolve_git_head(gpa: Allocator, io: std.Io, cwd: []const u8) GitHeadError![]u8 {
    assert(cwd.len > 0);
    const out = std.process.run(gpa, io, .{
        .argv = &.{ "git", "-C", cwd, "rev-parse", "HEAD" },
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.GitFailed,
    };
    defer gpa.free(out.stdout);
    defer gpa.free(out.stderr);
    if (out.term != .exited or out.term.exited != 0) return error.GitFailed;
    const trimmed = std.mem.trim(u8, out.stdout, " \t\r\n");
    if (trimmed.len == 0) return error.GitFailed;
    return try gpa.dupe(u8, trimmed);
}

const Runtime = struct {
    remote_children: std.ArrayList([]u8) = .empty,
    gpa: Allocator,
    opts: Options,
    steps: []const journal.Step,
    cursor: usize = 0,
    stage_index: u32 = 0,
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
        for (rt.remote_children.items) |id| rt.gpa.free(id);
        rt.remote_children.deinit(rt.gpa);
        rt.text_out.deinit(rt.gpa);
        rt.err_text.deinit(rt.gpa);
        if (rt.divergence) |d| rt.gpa.free(d);
        if (rt.suspend_wait) |w| rt.gpa.free(w.arg);
        if (rt.suspend_stage) |*st| st.deinit(rt.gpa);
    }
    fn has_remote_child(rt: *const Runtime, id: []const u8) bool {
        for (rt.remote_children.items) |cid| {
            if (std.mem.eql(u8, cid, id)) return true;
        }
        return false;
    }
    fn is_remote_target(target: []const u8) bool {
        const Local = enum { local };
        return target.len > 0 and std.meta.stringToEnum(Local, target) == null;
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
        stage_index: u32,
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
            .stage_index = stage_index,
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
        stage_index: u32,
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
            stage_index,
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
        return rt.trigger_suspend_ex(ev, kind, arg, until_ms, false);
    }

    fn trigger_suspend_ex(
        rt: *Runtime,
        ev: *Eval,
        kind: run_module.WaitKind,
        arg: []const u8,
        until_ms: i64,
        any_child: bool,
    ) LuaError {
        if (rt.suspend_wait) |old| rt.gpa.free(old.arg);
        rt.suspend_wait = .{
            .kind = kind,
            .arg = try rt.gpa.dupe(u8, arg),
            .until_ms = until_ms,
            .any_child = any_child,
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
        // The same verb reached here with another arguments hash: name the arguments, because
        // "the journal has start and the program called start" does not say what changed.
        const div_msg = if (have == called)
            try std.fmt.allocPrint(
                rt.gpa,
                "workflow: the replay diverged at step {d}: " ++
                    "the journal has {s} and the program called {s} with different arguments",
                .{ step_n, @tagName(have), @tagName(called) },
            )
        else
            try std.fmt.allocPrint(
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

    const StepChoice = union(enum) { existing: journal.Step, created: journal.StepRef };

    /// Checks or begins step `cursor + 1`. Returns the existing step if replaying, or the newly
    /// created `StepRef` if advancing past the journal.
    fn next_step(
        rt: *Runtime,
        ev: *Eval,
        verb: journal.Verb,
        input_json: []const u8,
    ) LuaError!StepChoice {
        return rt.next_step_with_policy(ev, verb, input_json, false);
    }

    fn next_step_with_policy(
        rt: *Runtime,
        ev: *Eval,
        verb: journal.Verb,
        input_json: []const u8,
        safe_to_repeat: bool,
    ) LuaError!StepChoice {
        var hash_buf: [16]u8 = undefined;
        const args_hash = journal.hash_args(input_json, &hash_buf);
        const step_n: u32 = @intCast(rt.cursor + 1);

        if (rt.cursor < rt.steps.len) {
            const existing = rt.steps[rt.cursor];
            if (existing.verb != verb or !std.mem.eql(u8, existing.args_hash, args_hash)) {
                const replaceable_tail = rt.cursor + 1 == rt.steps.len and
                    existing.state != .done and
                    !existing.has_side_effect() and
                    existing.child.len == 0;
                if (replaceable_tail) {
                    if (rt.opts.dry_run) return rt.trigger_dry_matched(ev);
                    const ref: journal.StepRef = .{ .run = rt.opts.owner, .n = existing.n };
                    journal.journal_reset_step(
                        rt.opts.db,
                        ref,
                        verb,
                        input_json,
                        safe_to_repeat,
                        rt.opts.now_ms,
                    ) catch |err| {
                        return lua_eval.throw(
                            ev,
                            try ev.arena.print("workflow journal error: {t}", .{err}),
                        );
                    };
                    rt.cursor += 1;
                    return .{ .created = ref };
                }
                return rt.trigger_divergence(ev, step_n, existing.verb, verb);
            }
            if (existing.state == .done) rt.stop_checks = 0;
            rt.cursor += 1;
            return .{ .existing = existing };
        }

        if (rt.opts.dry_run) return rt.trigger_dry_matched(ev);
        const ref = journal.journal_begin_with_policy(
            rt.opts.db,
            rt.opts.owner,
            verb,
            input_json,
            safe_to_repeat,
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

fn encode_start_input(
    ev: *Eval,
    tbl: lua_value.TableId,
    preset_kind: ?run_module.TaskKind,
) LuaError![]const u8 {
    if (preset_kind) |pk| {
        const copy = try lua_value.new_table(&ev.o, ev.arena, 0, .object);
        var it: lua_json.Entries = .{};
        while (it.next(&ev.o, tbl)) |entry| {
            try lua_value.raw_set(&ev.o, ev.arena, copy, entry.k, entry.v);
        }
        const kind_val = try lua_value.str_copy(&ev.o, ev.arena, @tagName(pk));
        try lua_value.raw_set_str(&ev.o, ev.arena, copy, "kind", kind_val);
        const copy_args = [_]Value{lua_value.table_value(copy)};
        return encode_input(ev, &copy_args);
    }
    const raw_args = [_]Value{lua_value.table_value(tbl)};
    return encode_input(ev, &raw_args);
}

fn decode_json_value(ev: *Eval, text: []const u8) LuaError!Value {
    const s = try lua_value.str_copy(&ev.o, ev.arena, text);
    return try lua_json.decode(ev, s);
}

fn get_rt(ev: *Eval) *Runtime {
    return @ptrCast(@alignCast(ev.lib_ctx.?));
}

const WAIT_ANSWER_MAX_BYTES: usize = 4096;
const WAIT_ANSWER_TRUNC_SUFFIX = "\n...[truncated]";

fn bound_answer(arena: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    if (raw.len <= WAIT_ANSWER_MAX_BYTES) return raw;
    var cut = WAIT_ANSWER_MAX_BYTES - WAIT_ANSWER_TRUNC_SUFFIX.len;
    while (cut > 0 and (raw[cut] & 0xC0) == 0x80) : (cut -= 1) {}
    return std.fmt.allocPrint(arena, "{s}{s}", .{ raw[0..cut], WAIT_ANSWER_TRUNC_SUFFIX });
}

/// The most bytes of one child body that a join gives a workflow.
pub const CHILD_BODY_BYTES_MAX: usize = 256 << 10;

/// The body that the child `id` filed with done{}: the newest `handoffs` row of the run, cut at
/// `CHILD_BODY_BYTES_MAX` with the query that reads the rest. `fallback` (the one line that the
/// run row keeps) answers when the run filed no handoff, and when the handoff does not read:
/// the read adds detail and must not fail the join.
pub fn child_body(
    db: Db,
    arena: Allocator,
    id: []const u8,
    fallback: []const u8,
) Allocator.Error![]const u8 {
    const filed = db_module.handoff_latest(db, arena, id) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            std.log.warn("workflow: the handoff of {s} did not read: {t}", .{ id, err });
            return fallback;
        },
    };
    const handoff = filed orelse return fallback;
    const body = handoff.body;
    if (body.len == 0) return fallback;
    if (body.len <= CHILD_BODY_BYTES_MAX) return body;
    var cut = CHILD_BODY_BYTES_MAX;
    while (cut > 0 and (body[cut] & 0xC0) == 0x80) : (cut -= 1) {}
    return arena.print(
        "{s}\n...[cut at {d} of {d} bytes; db{{from=\"handoffs\", where={{run=\"{s}\"}}, " ++
            "full=true}} gives the whole body]",
        .{ body[0..cut], cut, body.len, id },
    );
}

fn field_str(ev: *Eval, t: lua_value.TableId, key: []const u8) []const u8 {
    const v = lua_value.raw_get_str(&ev.o, t, key);
    return if (v.kind == .string) lua_value.as_str(&ev.o, v) else "";
}
fn opt_field_str_list(
    ev: *Eval,
    tbl: lua_value.TableId,
    key: []const u8,
    fn_name: []const u8,
    max_items: usize,
) LuaError![]const []const u8 {
    const v = lua_value.raw_get_str(&ev.o, tbl, key);
    if (v.kind == .nil) return &.{};
    if (v.kind != .table) {
        const msg = try ev.arena.print("{s}: {s} must be a list of strings", .{ fn_name, key });
        return lua_eval.throw(ev, msg);
    }
    var items: std.ArrayList([]const u8) = .empty;
    var idx: i64 = 1;
    while (idx <= @as(i64, @intCast(max_items + 1))) : (idx += 1) {
        const item = lua_value.raw_get(&ev.o, v.u.t, lua_value.int_value(idx));
        if (item.kind == .nil) break;
        if (items.items.len >= max_items) {
            const msg = try ev.arena.print(
                "{s}: {s} exceeds limit of {d}",
                .{ fn_name, key, max_items },
            );
            return lua_eval.throw(ev, msg);
        }
        if (item.kind != .string) {
            const msg = try ev.arena.print("{s}: {s} entries must be strings", .{ fn_name, key });
            return lua_eval.throw(ev, msg);
        }
        try items.append(ev.arena, lua_value.as_str(&ev.o, item));
    }
    return items.items;
}

fn opt_field_str(
    ev: *Eval,
    t: lua_value.TableId,
    key: []const u8,
    fn_name: []const u8,
) LuaError![]const u8 {
    const v = lua_value.raw_get_str(&ev.o, t, key);
    if (v.kind == .nil) return "";
    if (v.kind != .string) {
        const msg = try ev.arena.print("{s}: {s} must be a string", .{ fn_name, key });
        return lua_eval.throw(ev, msg);
    }
    return lua_value.as_str(&ev.o, v);
}

fn field_bool(ev: *Eval, t: lua_value.TableId, key: []const u8) bool {
    const v = lua_value.raw_get_str(&ev.o, t, key);
    return v.kind == .bool and v.u.b;
}

/// Whether a run of `kind` gets its own worktree when the start names none: a run that edits
/// code does, so parallel lanes of one workflow do not share one checkout.
pub fn worktree_default(kind: run_module.TaskKind) bool {
    return switch (kind) {
        .code, .fix => true,
        .review, .investigate, .design, .docs, .integrate, .eval, .summarize => false,
    };
}

/// The `worktree` of a start: the given boolean, else the default of `kind`.
fn start_worktree(ev: *Eval, t: lua_value.TableId, kind: run_module.TaskKind) bool {
    const given = lua_value.raw_get_str(&ev.o, t, "worktree");
    if (given.kind == .bool) return given.u.b;
    return worktree_default(kind);
}

fn format_side_effect_fail_json(
    arena: Allocator,
    kind: journal.SideEffectKind,
) Allocator.Error![]u8 {
    const kind_sql = kind.to_sql();
    const err_msg = try std.fmt.allocPrint(
        arena,
        "step failed after recorded side effect ({s}); set safe_to_repeat=true to allow retry",
        .{kind_sql},
    );
    return std.json.Stringify.valueAlloc(arena, .{
        .ok = false,
        .cause = @tagName(journal.Cause.failed_after_side_effect),
        .side_effect = kind_sql,
        .@"error" = err_msg,
    }, .{});
}

fn binding_subagent_start(ev: *Eval, args: []const Value, f: FuncId) LuaError![]const Value {
    const rt = get_rt(ev);
    const ni = ev.o.native_index(@backingInt(f));
    const vals = ev.o.natives.items(.vals)[ni];
    const preset_kind: ?run_module.TaskKind = if (vals.len == 1 and vals[0].kind == .int)
        std.enums.fromInt(run_module.TaskKind, vals[0].u.i).?
    else
        null;
    const fn_name = if (preset_kind) |pk|
        try ev.arena.print("subagent.{s}", .{@tagName(pk)})
    else
        "subagent.start";

    const tbl = try lua_lib.check_table(ev, args, 0, fn_name);
    const task = field_str(ev, tbl, "task");
    if (task.len == 0) {
        const msg = try ev.arena.print("{s}: task is required", .{fn_name});
        return lua_eval.throw(ev, msg);
    }

    const kind: run_module.TaskKind = if (preset_kind) |pk| blk: {
        const kind_val = lua_value.raw_get_str(&ev.o, tbl, "kind");
        if (kind_val.kind != .nil) {
            if (kind_val.kind != .string) {
                const msg = try ev.arena.print(
                    "{s}: conflicting kind (expected '{s}')",
                    .{ fn_name, @tagName(pk) },
                );
                return lua_eval.throw(ev, msg);
            }
            const given = lua_value.as_str(&ev.o, kind_val);
            if (given.len > 0) {
                const parsed = run_module.TaskKind.parse(given) catch null;
                if (parsed == null or parsed.? != pk) {
                    const msg = try ev.arena.print(
                        "{s}: conflicting kind '{s}' (expected '{s}')",
                        .{ fn_name, given, @tagName(pk) },
                    );
                    return lua_eval.throw(ev, msg);
                }
            }
        }
        break :blk pk;
    } else blk: {
        const kind_str = field_str(ev, tbl, "kind");
        break :blk if (kind_str.len == 0)
            .code
        else
            run_module.TaskKind.parse(kind_str) catch {
                const msg = try ev.arena.print(
                    "subagent.start: unknown kind '{s}' (valid: {s})",
                    .{ kind_str, run_module.TaskKind.NAMES },
                );
                return lua_eval.throw(ev, msg);
            };
    };
    const of_str = try opt_field_str(ev, tbl, "of", fn_name);
    if (kind == .eval and of_str.len == 0) {
        const msg = try ev.arena.print(
            "{s}: of is required for eval stages (example: {s}{{task=\"...\", of=run_id}})",
            .{ fn_name, fn_name },
        );
        return lua_eval.throw(ev, msg);
    }
    const effort_str = try opt_field_str(ev, tbl, "effort", fn_name);
    const effort: ?provider_types.Effort = if (effort_str.len == 0)
        null
    else
        std.meta.stringToEnum(provider_types.Effort, effort_str) orelse {
            const msg = try ev.arena.print(
                "{s}: unknown effort '{s}' (expected low, medium, high, or xhigh)",
                .{ fn_name, effort_str },
            );
            return lua_eval.throw(ev, msg);
        };
    const base_branch = try opt_field_str(ev, tbl, "base_branch", fn_name);
    const handoff = try opt_field_str(ev, tbl, "handoff", fn_name);
    const from = try opt_field_str(ev, tbl, "from", fn_name);
    const rework = try opt_field_str(ev, tbl, "rework", fn_name);
    const target = try opt_field_str(ev, tbl, "target", fn_name);

    rt.stage_index += 1;
    const stage_index = rt.stage_index;

    const step_safe = field_bool(ev, tbl, "safe_to_repeat");
    const spec_name = try opt_field_str(ev, tbl, "specialization", fn_name);
    const spec_instructions = try opt_field_str(ev, tbl, "instructions", fn_name);
    const spec_mode_str = try opt_field_str(ev, tbl, "prompt_mode", fn_name);
    const spec_mode = specializations.PromptMode.parse(spec_mode_str) catch {
        const msg = try ev.arena.print(
            "{s}: unknown prompt_mode '{s}' (valid: append, replace)",
            .{ fn_name, spec_mode_str },
        );
        return lua_eval.throw(ev, msg);
    };
    const spec_commands = try opt_field_str_list(
        ev,
        tbl,
        "commands",
        fn_name,
        specializations.COMMANDS_MAX,
    );
    const spec_skills = try opt_field_str_list(
        ev,
        tbl,
        "skills",
        fn_name,
        specializations.SKILLS_MAX,
    );
    const inline_val = lua_value.raw_get_str(&ev.o, tbl, "inline");
    const force_subagent = inline_val.kind == .bool and !inline_val.u.b;
    const is_inline = rt.is_inline_mode() and !force_subagent;

    const input_json = try encode_start_input(ev, tbl, preset_kind);
    const step_choice = try rt.next_step_with_policy(ev, .start, input_json, step_safe);

    const StartStep = struct { journal.StepRef, u32, []const u8, bool };
    const ref, const attempt, const existing_child, const was_pending = @as(
        StartStep,
        switch (step_choice) {
            .existing => |step| switch (step.state) {
                .done, .failed => {
                    if (Runtime.is_remote_target(target) and
                        step.child.len > 0)
                    {
                        try rt.remote_children.append(rt.gpa, try rt.gpa.dupe(u8, step.child));
                    }
                    const res = try decode_json_value(ev, step.result orelse "{}");
                    return lua_lib.ret1(ev, res);
                },
                .pending, .running => blk: {
                    if (rt.opts.dry_run) return rt.trigger_dry_matched(ev);
                    const r: journal.StepRef = .{ .run = rt.opts.owner, .n = step.n };
                    if (!is_inline and step.has_side_effect() and !step.safe_to_repeat) {
                        const retry_res = journal.journal_retry_guarded(
                            rt.opts.db,
                            r,
                            MAX_ATTEMPTS,
                            rt.opts.now_ms,
                        ) catch |err| {
                            const msg = try ev.arena.print(
                                "workflow journal_retry_guarded error: {t}",
                                .{err},
                            );
                            return lua_eval.throw(ev, msg);
                        };
                        switch (retry_res) {
                            .failed_after_side_effect => |se_kind| {
                                const fail_json = try format_side_effect_fail_json(
                                    ev.arena,
                                    se_kind,
                                );
                                journal.journal_end(rt.opts.db, r, .{
                                    .failed = .{
                                        .cause = .failed_after_side_effect,
                                        .result = fail_json,
                                    },
                                }, rt.opts.now_ms) catch |err| {
                                    const msg = try ev.arena.print(
                                        "workflow journal_end error: {t}",
                                        .{err},
                                    );
                                    return lua_eval.throw(ev, msg);
                                };
                                return lua_lib.ret1(ev, try decode_json_value(ev, fail_json));
                            },
                            .exhausted, .retried => {},
                        }
                    }
                    break :blk .{
                        r,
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

    if (is_inline) {
        if (was_pending) {
            journal.journal_mark_running(rt.opts.db, ref) catch |err| {
                const msg = try ev.arena.print("workflow journal_mark_running error: {t}", .{err});
                return lua_eval.throw(ev, msg);
            };
        }
        return rt.trigger_stage(
            ev,
            ref.n,
            stage_index,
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

    const child_spec: ChildSpec = .{
        .id = child_id,
        .request_id = req_id,
        .args_json = input_json,
        .task = task,
        .kind = kind,
        .stage_index = stage_index,
        .name = field_str(ev, tbl, "name"),
        .model = field_str(ev, tbl, "model"),
        .effort = effort,
        .base_branch = base_branch,
        .handoff = handoff,
        .from = from,
        .rework = rework,
        .worktree = start_worktree(ev, tbl, kind),
        .group = field_str(ev, tbl, "group"),
        .target = target,
        .specialization = spec_name,
        .instructions = spec_instructions,
        .prompt_mode = spec_mode,
        .commands = spec_commands,
        .skills = spec_skills,
    };
    const is_remote = Runtime.is_remote_target(target);
    const start_call = if (is_remote) blk: {
        const dispatch = rt.opts.callbacks.dispatch_remote orelse {
            const why = try ev.arena.print(
                "{s}: remote target \"{s}\" requested but no remote dispatch transport is wired",
                .{ fn_name, target },
            );
            break :blk @as(CallbackError!StartResult, .{ .refused = why });
        };
        break :blk dispatch(rt.opts.callbacks.ctx, ev.arena, target, .{ .child = child_spec });
    } else rt.opts.callbacks.start_child(rt.opts.callbacks.ctx, ev.arena, child_spec);
    const start_res = start_call catch |err| {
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
        return lua_eval.throw(ev, try ev.arena.print("{s} failed: {t}", .{ fn_name, err }));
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
    if (is_remote) {
        try rt.remote_children.append(rt.gpa, try rt.gpa.dupe(u8, started_id));
    }

    journal.journal_record_side_effect(
        rt.opts.db,
        ref,
        .child_started,
        started_id,
        rt.opts.now_ms,
    ) catch |err| {
        const msg = try ev.arena.print("workflow side_effect error: {t}", .{err});
        return lua_eval.throw(ev, msg);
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
fn binding_workflow_start(ev: *Eval, args: []const Value, _: FuncId) LuaError![]const Value {
    const rt = get_rt(ev);
    const fn_name = "workflow.start";
    const tbl = try lua_lib.check_table(ev, args, 0, fn_name);
    const wf_name = try opt_field_str(ev, tbl, "name", fn_name);
    const wf_path = try opt_field_str(ev, tbl, "path", fn_name);
    const wf_code = try opt_field_str(ev, tbl, "code", fn_name);
    if (wf_name.len == 0 and wf_path.len == 0 and wf_code.len == 0) {
        return lua_eval.throw(ev, "workflow.start: name, path, or code is required");
    }
    if (rt.opts.depth >= NESTED_DEPTH_MAX) {
        const msg = try ev.arena.print(
            "workflow.start: nesting depth limit ({d}) reached",
            .{NESTED_DEPTH_MAX},
        );
        return lua_eval.throw(ev, msg);
    }
    const target = try opt_field_str(ev, tbl, "target", fn_name);
    const wf_args_val = lua_value.raw_get_str(&ev.o, tbl, "args");
    const wf_args_json: []const u8 = if (wf_args_val.kind == .nil)
        "{}"
    else if (wf_args_val.kind == .table)
        try encode_input(ev, &.{wf_args_val})
    else
        return lua_eval.throw(ev, "workflow.start: args must be a table");

    const step_safe = field_bool(ev, tbl, "safe_to_repeat");
    const input_json = try encode_input(ev, args);
    const step_choice = try rt.next_step_with_policy(ev, .workflow, input_json, step_safe);

    const WfStep = struct { journal.StepRef, u32, []const u8 };
    const ref, const attempt, const existing_child = @as(
        WfStep,
        switch (step_choice) {
            .existing => |step| switch (step.state) {
                .done, .failed => {
                    if (Runtime.is_remote_target(target) and
                        step.child.len > 0)
                    {
                        try rt.remote_children.append(rt.gpa, try rt.gpa.dupe(u8, step.child));
                    }
                    const res = try decode_json_value(ev, step.result orelse "{}");
                    return lua_lib.ret1(ev, res);
                },
                .pending, .running => blk: {
                    if (rt.opts.dry_run) return rt.trigger_dry_matched(ev);
                    const r: journal.StepRef = .{ .run = rt.opts.owner, .n = step.n };
                    if (step.has_side_effect() and !step.safe_to_repeat) {
                        const retry_res = journal.journal_retry_guarded(
                            rt.opts.db,
                            r,
                            MAX_ATTEMPTS,
                            rt.opts.now_ms,
                        ) catch |err| {
                            const msg = try ev.arena.print(
                                "workflow journal_retry_guarded error: {t}",
                                .{err},
                            );
                            return lua_eval.throw(ev, msg);
                        };
                        switch (retry_res) {
                            .failed_after_side_effect => |se_kind| {
                                const fail_json = try format_side_effect_fail_json(
                                    ev.arena,
                                    se_kind,
                                );
                                journal.journal_end(rt.opts.db, r, .{
                                    .failed = .{
                                        .cause = .failed_after_side_effect,
                                        .result = fail_json,
                                    },
                                }, rt.opts.now_ms) catch |err| {
                                    const msg = try ev.arena.print(
                                        "workflow journal_end error: {t}",
                                        .{err},
                                    );
                                    return lua_eval.throw(ev, msg);
                                };
                                return lua_lib.ret1(ev, try decode_json_value(ev, fail_json));
                            },
                            .exhausted, .retried => {},
                        }
                    }
                    break :blk .{ r, step.attempt, step.child };
                },
            },
            .created => |r| .{ r, 1, "" },
        },
    );

    var req_buf: [48]u8 = undefined;
    const req_id = std.fmt.bufPrint(&req_buf, "wf.{d}.{d}", .{ ref.n, attempt }) catch unreachable;
    var id_buf: [19]u8 = undefined;
    const child_id = if (existing_child.len > 0)
        existing_child
    else
        run_module.request_run_id(&id_buf, rt.opts.owner, req_id);

    const wf_spec: WorkflowChildSpec = .{
        .id = child_id,
        .request_id = req_id,
        .name = wf_name,
        .path = wf_path,
        .code = wf_code,
        .args_json = wf_args_json,
        .call_json = input_json,
        .target = target,
        .depth = rt.opts.depth + 1,
    };
    const is_remote = Runtime.is_remote_target(target);
    const start_call = if (is_remote) blk: {
        const dispatch = rt.opts.callbacks.dispatch_remote orelse {
            const why = try ev.arena.print(
                "workflow.start: remote target \"{s}\" requested with no remote transport",
                .{target},
            );
            break :blk @as(CallbackError!StartResult, .{ .refused = why });
        };
        break :blk dispatch(rt.opts.callbacks.ctx, ev.arena, target, .{ .workflow = wf_spec });
    } else blk: {
        const starter = rt.opts.callbacks.start_workflow orelse {
            break :blk @as(
                CallbackError!StartResult,
                .{ .refused = "workflow.start: nested workflow start is not wired" },
            );
        };
        break :blk starter(rt.opts.callbacks.ctx, ev.arena, wf_spec);
    };
    const start_res = start_call catch |err| {
        const err_json = try std.fmt.allocPrint(
            ev.arena,
            "{{\"ok\":false,\"error\":\"start_workflow failed: {t}\"}}",
            .{err},
        );
        journal.journal_end(rt.opts.db, ref, .{
            .failed = .{ .cause = .@"error", .result = err_json },
        }, rt.opts.now_ms) catch |end_err| {
            std.log.warn("workflow: journal_end on nested start failure failed: {t}", .{end_err});
        };
        return lua_eval.throw(ev, try ev.arena.print("{s} failed: {t}", .{ fn_name, err }));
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
                std.log.warn("workflow: journal_end on nested refusal failed: {t}", .{end_err});
            };
            return lua_eval.throw(ev, why);
        },
    };
    if (is_remote) {
        try rt.remote_children.append(rt.gpa, try rt.gpa.dupe(u8, started_id));
    }
    journal.journal_record_side_effect(
        rt.opts.db,
        ref,
        .child_started,
        started_id,
        rt.opts.now_ms,
    ) catch |err| {
        return lua_eval.throw(ev, try ev.arena.print("workflow side_effect error: {t}", .{err}));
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

const WaitMode = enum {
    all,
    any,
};

fn binding_wait(ev: *Eval, args: []const Value, _: FuncId) LuaError![]const Value {
    const rt = get_rt(ev);
    const input_json = try encode_input(ev, args);
    const step_choice = try rt.next_step(ev, .wait, input_json);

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

    // Collect requested run ids from `runs` (or `ids`), optional `mode` ("all"|"any"),
    // and optional `timeout_ms` (BEAM receive-after semantics).
    var wanted: std.ArrayList([]const u8) = .empty;
    var has_runs_arg = false;
    var mode: WaitMode = .all;
    var timeout_ms: ?i64 = null;
    if (args.len > 0 and args[0].kind == .table) {
        const tbl = args[0].u.t;
        const mode_val = lua_value.raw_get_str(&ev.o, tbl, "mode");
        if (mode_val.kind != .nil) {
            if (mode_val.kind != .string) {
                return lua_eval.throw(ev, "wait: mode must be 'all' or 'any'");
            }
            mode = std.meta.stringToEnum(WaitMode, lua_value.as_str(&ev.o, mode_val)) orelse {
                return lua_eval.throw(ev, "wait: unknown mode (valid: all, any)");
            };
        }
        const to_val = lua_value.raw_get_str(&ev.o, tbl, "timeout_ms");
        if (to_val.kind != .nil) {
            const parsed = lua_eval.to_integer_strict(&ev.o, to_val) orelse {
                return lua_eval.throw(ev, "wait: timeout_ms must be an integer");
            };
            if (parsed < 0) {
                return lua_eval.throw(ev, "wait: timeout_ms must be non-negative");
            }
            timeout_ms = parsed;
        }
        const list_val = blk: {
            const r_val = lua_value.raw_get_str(&ev.o, tbl, "runs");
            if (r_val.kind == .table) break :blk r_val;
            const i_val = lua_value.raw_get_str(&ev.o, tbl, "ids");
            if (i_val.kind == .table) break :blk i_val;
            break :blk NIL;
        };
        if (list_val.kind == .table) {
            has_runs_arg = true;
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

    const until_ms: i64 = if (timeout_ms) |t| created_ms +| t else 0;
    const timed_out = timeout_ms != null and rt.opts.now_ms >= until_ms;

    var statuses: std.ArrayList(ChildStatus) = .empty;
    var pending: std.ArrayList([]const u8) = .empty;
    if (has_runs_arg) {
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
                    try pending.append(ev.arena, id);
                } else {
                    try statuses.append(ev.arena, status);
                }
            } else if (rt.has_remote_child(id)) {
                try pending.append(ev.arena, id);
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
                try pending.append(ev.arena, status.id);
            } else {
                try statuses.append(ev.arena, status);
            }
        }
        for (rt.remote_children.items) |rid| {
            var seen = false;
            for (statuses.items) |st| {
                if (std.mem.eql(u8, st.id, rid)) {
                    seen = true;
                    break;
                }
            }
            if (!seen) {
                for (pending.items) |pid| {
                    if (std.mem.eql(u8, pid, rid)) {
                        seen = true;
                        break;
                    }
                }
            }
            if (!seen) try pending.append(ev.arena, rid);
        }
    }

    const should_suspend = switch (mode) {
        .all => pending.items.len > 0 and !timed_out,
        .any => pending.items.len > 0 and statuses.items.len == 0 and !timed_out,
    };
    if (should_suspend) {
        if (mode == .any) {
            const wait_arg = if (has_runs_arg)
                try std.mem.join(ev.arena, ",", pending.items)
            else
                "";
            return rt.trigger_suspend_ex(ev, .children, wait_arg, until_ms, true);
        }
        if (has_runs_arg) {
            return rt.trigger_suspend_ex(ev, .subagent, pending.items[0], until_ms, false);
        }
        return rt.trigger_suspend_ex(ev, .children, "", until_ms, false);
    }

    const JsonRun = struct {
        id: []const u8,
        state: []const u8,
        cause: []const u8,
        result: []const u8,
        @"error": []const u8,
        diagnostic: []const u8,
        status: []const u8,
        branch: []const u8,
        head: []const u8,
        verdict: []const u8,
        answer: []const u8,
    };
    var out_runs = try ev.arena.alloc(JsonRun, statuses.items.len);
    for (statuses.items, 0..) |st, i| {
        const fallback_text = if (st.end_cause == .no_report and st.answer.len > 0)
            st.answer
        else
            st.result;
        const body = try child_body(rt.opts.db, ev.arena, st.id, fallback_text);
        const err_text = if (st.end_cause == .no_report and st.@"error".len == 0)
            NO_REPORT_FALLBACK_ERROR
        else
            st.@"error";
        const diagnostic = if (st.end_cause == .no_report)
            if (body.len > 0 or st.answer.len > 0)
                NO_REPORT_DIAG_WITH_TEXT
            else
                NO_REPORT_DIAG_EMPTY
        else
            "";
        out_runs[i] = .{
            .id = st.id,
            .state = @tagName(st.state),
            .cause = if (st.end_cause == .none) "" else @tagName(st.end_cause),
            .result = body,
            .@"error" = err_text,
            .diagnostic = diagnostic,
            .status = if (st.status == .none) "" else @tagName(st.status),
            .branch = st.branch,
            .head = st.head,
            .verdict = if (st.verdict) |v| @tagName(v) else "",
            .answer = try bound_answer(ev.arena, st.answer),
        };
    }
    const ready_run: ?JsonRun = if (mode == .any and out_runs.len > 0) out_runs[0] else null;
    const is_timed_out = timed_out and pending.items.len > 0 and
        (mode == .all or out_runs.len == 0);
    const elapsed_ms: i64 = @max(@as(i64, 0), rt.opts.now_ms -| created_ms);
    const result_json = try std.json.Stringify.valueAlloc(ev.arena, .{
        .runs = out_runs,
        .ready = ready_run,
        .pending = pending.items,
        .timed_out = is_timed_out,
        .elapsed_ms = elapsed_ms,
    }, .{ .emit_null_optional_fields = false });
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

    const until_ms = created_ms +| @max(ms, 0);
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

fn format_decide_call_text(
    arena: std.mem.Allocator,
    question: []const u8,
    options: []const []const u8,
) std.mem.Allocator.Error![]const u8 {
    if (options.len == 0) return question;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, question);
    try out.appendSlice(arena, "\nOptions: ");
    for (options, 0..) |opt, i| {
        if (i > 0) try out.appendSlice(arena, " / ");
        try out.appendSlice(arena, opt);
    }
    return out.items;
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

    const call_text = try format_decide_call_text(ev.arena, question, options.items);
    const step_safe = field_bool(ev, tbl, "safe_to_repeat");
    const input_json = try encode_input(ev, args);
    const step_choice = try rt.next_step_with_policy(ev, .decide, input_json, step_safe);

    const DecideStep = struct { journal.StepRef, []const u8 };
    const ref, const existing_call = @as(DecideStep, switch (step_choice) {
        .existing => |step| switch (step.state) {
            .done, .failed => {
                const res = try decode_json_value(ev, step.result orelse "\"\"");
                return lua_lib.ret1(ev, res);
            },
            .pending, .running => blk: {
                if (rt.opts.dry_run) return rt.trigger_dry_matched(ev);
                const r: journal.StepRef = .{ .run = rt.opts.owner, .n = step.n };
                if (step.child.len > 0) break :blk .{ r, step.child };

                if (rt.opts.callbacks.find_call) |find_call| {
                    const existing_id = find_call(rt.opts.callbacks.ctx, call_text) catch |err| {
                        const msg = try ev.arena.print("decide find_call failed: {t}", .{err});
                        return lua_eval.throw(ev, msg);
                    };
                    if (existing_id) |call_id| {
                        const id_str = try std.fmt.allocPrint(ev.arena, "{d}", .{call_id});
                        journal.journal_record_side_effect(
                            rt.opts.db,
                            r,
                            .mail_sent,
                            id_str,
                            rt.opts.now_ms,
                        ) catch |err| {
                            const msg = try ev.arena.print(
                                "workflow side_effect error: {t}",
                                .{err},
                            );
                            return lua_eval.throw(ev, msg);
                        };
                        journal.journal_child(rt.opts.db, r, id_str) catch |err| {
                            const msg = try ev.arena.print(
                                "workflow journal_child error: {t}",
                                .{err},
                            );
                            return lua_eval.throw(ev, msg);
                        };
                        break :blk .{ r, id_str };
                    }
                }

                const retry_res = journal.journal_retry_guarded(
                    rt.opts.db,
                    r,
                    MAX_ATTEMPTS,
                    rt.opts.now_ms,
                ) catch |err| {
                    const msg = try ev.arena.print(
                        "workflow journal_retry_guarded error: {t}",
                        .{err},
                    );
                    return lua_eval.throw(ev, msg);
                };
                switch (retry_res) {
                    .failed_after_side_effect => |se_kind| {
                        const fail_json = try format_side_effect_fail_json(ev.arena, se_kind);
                        journal.journal_end(rt.opts.db, r, .{
                            .failed = .{
                                .cause = .failed_after_side_effect,
                                .result = fail_json,
                            },
                        }, rt.opts.now_ms) catch |err| {
                            const msg = try ev.arena.print(
                                "workflow journal_end error: {t}",
                                .{err},
                            );
                            return lua_eval.throw(ev, msg);
                        };
                        return lua_lib.ret1(ev, try decode_json_value(ev, fail_json));
                    },
                    .exhausted => {
                        const fail_json =
                            "{\"ok\":false,\"error\":" ++
                            "\"step exceeded max attempts after host restart\"}";
                        journal.journal_end(rt.opts.db, r, .{
                            .failed = .{ .cause = .host_restart, .result = fail_json },
                        }, rt.opts.now_ms) catch |err| {
                            const msg = try ev.arena.print(
                                "workflow journal_end error: {t}",
                                .{err},
                            );
                            return lua_eval.throw(ev, msg);
                        };
                        return lua_lib.ret1(ev, try decode_json_value(ev, fail_json));
                    },
                    .retried => break :blk .{ r, "" },
                }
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
    journal.journal_record_side_effect(
        rt.opts.db,
        ref,
        .mail_sent,
        "pending",
        rt.opts.now_ms,
    ) catch |err| {
        const msg = try ev.arena.print("workflow side_effect error: {t}", .{err});
        return lua_eval.throw(ev, msg);
    };
    const call_id = send_decide(rt.opts.callbacks.ctx, ev.arena, call_text) catch |err| {
        return lua_eval.throw(ev, try ev.arena.print("decide mail failed: {t}", .{err}));
    };
    var id_buf: [32]u8 = undefined;
    const id_str = std.fmt.bufPrint(&id_buf, "{d}", .{call_id}) catch unreachable;
    journal.journal_record_side_effect(
        rt.opts.db,
        ref,
        .mail_sent,
        id_str,
        rt.opts.now_ms,
    ) catch |err| {
        const msg = try ev.arena.print("workflow side_effect error: {t}", .{err});
        return lua_eval.throw(ev, msg);
    };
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

    const arg_safe_to_repeat = if (args.len > 0 and args[0].kind == .table)
        field_bool(ev, args[0].u.t, "safe_to_repeat")
    else
        false;
    const step_safe = handler.safe_to_repeat or arg_safe_to_repeat;

    const input_json = try encode_input(ev, args);
    const step_choice = try rt.next_step_with_policy(ev, handler.verb, input_json, step_safe);

    const ref: journal.StepRef = switch (step_choice) {
        .existing => |step| switch (step.state) {
            .done, .failed => {
                const res = try decode_json_value(ev, step.result orelse "{}");
                return lua_lib.ret1(ev, res);
            },
            .pending, .running => blk: {
                if (rt.opts.dry_run) return rt.trigger_dry_matched(ev);
                const r: journal.StepRef = .{ .run = rt.opts.owner, .n = step.n };
                const retry_res = journal.journal_retry_guarded(
                    rt.opts.db,
                    r,
                    MAX_ATTEMPTS,
                    rt.opts.now_ms,
                ) catch |err| {
                    const msg = try ev.arena.print(
                        "workflow journal_retry_guarded error: {t}",
                        .{err},
                    );
                    return lua_eval.throw(ev, msg);
                };
                switch (retry_res) {
                    .failed_after_side_effect => |se_kind| {
                        const fail_json = try format_side_effect_fail_json(ev.arena, se_kind);
                        journal.journal_end(rt.opts.db, r, .{
                            .failed = .{
                                .cause = .failed_after_side_effect,
                                .result = fail_json,
                            },
                        }, rt.opts.now_ms) catch |err| {
                            const msg = try ev.arena.print(
                                "workflow journal_end error: {t}",
                                .{err},
                            );
                            return lua_eval.throw(ev, msg);
                        };
                        return lua_lib.ret1(ev, try decode_json_value(ev, fail_json));
                    },
                    .exhausted => {
                        const fail_json =
                            "{\"ok\":false,\"error\":" ++
                            "\"step exceeded max attempts after host restart\"}";
                        journal.journal_end(rt.opts.db, r, .{
                            .failed = .{ .cause = .host_restart, .result = fail_json },
                        }, rt.opts.now_ms) catch |err| {
                            const msg = try ev.arena.print(
                                "workflow journal_end error: {t}",
                                .{err},
                            );
                            return lua_eval.throw(ev, msg);
                        };
                        return lua_lib.ret1(ev, try decode_json_value(ev, fail_json));
                    },
                    .retried => {},
                }
                break :blk r;
            },
        },
        .created => |r| r,
    };

    if (handler.side_effect_kind != .none) {
        journal.journal_record_side_effect(
            rt.opts.db,
            ref,
            handler.side_effect_kind,
            handler.name,
            rt.opts.now_ms,
        ) catch |err| {
            const msg = try ev.arena.print("workflow side_effect error: {t}", .{err});
            return lua_eval.throw(ev, msg);
        };
    }

    const outcome = handler.call(handler.ctx, ev.arena, input_json) catch |err| {
        const guard = journal.journal_step_guard(rt.opts.db, ev.arena, ref) catch |gerr| blk: {
            std.log.warn("workflow: journal_step_guard on verb error failed: {t}", .{gerr});
            break :blk journal.StepGuard{};
        };
        const use_side_effect_cause =
            guard.has_side_effect() and !(step_safe or guard.safe_to_repeat);
        const fail_json = if (use_side_effect_cause)
            try format_side_effect_fail_json(ev.arena, guard.side_effect)
        else
            try std.fmt.allocPrint(
                ev.arena,
                "{{\"ok\":false,\"error\":\"{s} failed: {t}\"}}",
                .{ handler.name, err },
            );
        const fail_cause: journal.Cause = if (use_side_effect_cause)
            .failed_after_side_effect
        else
            .@"error";
        journal.journal_end(rt.opts.db, ref, .{
            .failed = .{ .cause = fail_cause, .result = fail_json },
        }, rt.opts.now_ms) catch |end_err| {
            std.log.warn("workflow: journal_end on verb failure failed: {t}", .{end_err});
        };
        return lua_lib.ret1(ev, try decode_json_value(ev, fail_json));
    };

    const recorded_outcome: journal.Outcome = switch (outcome) {
        .done => outcome,
        .failed => |f_out| blk: {
            if (f_out.cause == .refused) break :blk outcome;
            const guard = journal.journal_step_guard(rt.opts.db, ev.arena, ref) catch |gerr| gblk: {
                std.log.warn("workflow: journal_step_guard on verb fail failed: {t}", .{gerr});
                break :gblk journal.StepGuard{};
            };
            if (guard.has_side_effect() and !(step_safe or guard.safe_to_repeat)) {
                const res = if (f_out.result.len > 0)
                    f_out.result
                else
                    try format_side_effect_fail_json(ev.arena, guard.side_effect);
                break :blk .{ .failed = .{ .cause = .failed_after_side_effect, .result = res } };
            }
            break :blk outcome;
        },
    };
    journal.journal_end(rt.opts.db, ref, recorded_outcome, rt.opts.now_ms) catch |err| {
        return lua_eval.throw(ev, try ev.arena.print("workflow journal_end error: {t}", .{err}));
    };
    const res_json = switch (recorded_outcome) {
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

    // A replay runs the program again from its first line, so math.random must give the same
    // numbers each time: its seed comes from the owner, not from the run.
    lua_math.seed(ev, std.hash.Wyhash.hash(0, rt.opts.owner));

    // args global
    if (rt.opts.args_json.len > 0) {
        const decoded = try decode_json_value(ev, rt.opts.args_json);
        try lua_value.raw_set_str(&ev.o, ev.arena, g, "args", decoded);
    } else {
        const empty = try lua_value.new_table(&ev.o, ev.arena, 0, .none);
        try lua_value.raw_set_str(&ev.o, ev.arena, g, "args", lua_value.table_value(empty));
    }

    // subagent table: start plus one verb alias per TaskKind
    const subagent = try lua_value.new_table(&ev.o, ev.arena, 0, .none);
    try lua_lib.set_fn(ev, subagent, "start", binding_subagent_start);
    for (std.enums.values(run_module.TaskKind)) |tk| {
        const verb_name = @tagName(tk);
        const fn_name = try ev.arena.print("subagent.{s}", .{verb_name});
        const func = try lua_lib.builtin(ev, fn_name, binding_subagent_start);
        const ni = ev.o.native_index(@backingInt(func.u.func));
        const vals = try ev.arena.alloc(Value, 1);
        vals[0] = lua_value.int_value(@backingInt(tk));
        ev.o.natives.items(.vals)[ni] = vals;
        try lua_value.raw_set_str(&ev.o, ev.arena, subagent, verb_name, func);
    }
    const subagent_mt = try lua_value.new_table(&ev.o, ev.arena, 0, .none);
    try lua_lib.set_fn(ev, subagent_mt, "__index", binding_subagent_unknown_verb);
    lua_meta.set_metatable(ev, subagent, subagent_mt);
    try lua_value.raw_set_str(&ev.o, ev.arena, g, "subagent", lua_value.table_value(subagent));
    // Nested workflow table: `workflow.start{name=|path=|code=, args?, target?}`
    const wf_tbl = try lua_value.new_table(&ev.o, ev.arena, 0, .none);
    try lua_lib.set_fn(ev, wf_tbl, "start", binding_workflow_start);
    try lua_value.raw_set_str(&ev.o, ev.arena, g, "workflow", lua_value.table_value(wf_tbl));

    // wait, sleep, and decide globals
    try lua_lib.set_fn(ev, g, "wait", binding_wait);
    try lua_lib.set_fn(ev, g, "sleep", binding_sleep);
    try lua_lib.set_fn(ev, g, "decide", binding_decide);

    // The data helpers of codemode scripts (filter, map, count, ...): pure built-ins with no
    // journal step, so a replay gives the same values.
    try data_helpers.register(ev);
    ev.on_table_method = data_helpers.table_method;
    ev.on_nil_method = data_helpers.nil_method;
    ev.on_value_method = data_helpers.value_method;

    // state table (read-only readers, not journaled)
    const state_tbl = try lua_value.new_table(&ev.o, ev.arena, 0, .none);
    try lua_lib.set_fn(ev, state_tbl, "mail", binding_state_mail);
    try lua_value.raw_set_str(&ev.o, ev.arena, g, "state", lua_value.table_value(state_tbl));

    // Catch common mistaken global verb names (`oracle`, `explore`) with clear errors.
    for ([_][]const u8{ "oracle", "explore" }) |bad_verb| {
        const func = try lua_lib.builtin(ev, bad_verb, binding_unknown_global_verb);
        const ni = ev.o.native_index(@backingInt(func.u.func));
        const vals = try ev.arena.alloc(Value, 1);
        vals[0] = try lua_value.str_copy(&ev.o, ev.arena, bad_verb);
        ev.o.natives.items(.vals)[ni] = vals;
        try lua_value.raw_set_str(&ev.o, ev.arena, g, bad_verb, func);
    }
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
fn binding_subagent_unknown_verb(
    ev: *Eval,
    args: []const Value,
    _: FuncId,
) LuaError![]const Value {
    const key = if (args.len >= 2 and args[1].kind == .string)
        lua_value.as_str(&ev.o, args[1])
    else
        "";
    const msg = try ev.arena.print(
        "subagent: unknown verb '{s}' (valid: start, {s})",
        .{ key, run_module.TaskKind.NAMES },
    );
    return lua_eval.throw(ev, msg);
}

fn binding_unknown_global_verb(
    ev: *Eval,
    _: []const Value,
    f: FuncId,
) LuaError![]const Value {
    const ni = ev.o.native_index(@backingInt(f));
    const vals = ev.o.natives.items(.vals)[ni];
    const name = if (vals.len == 1 and vals[0].kind == .string)
        lua_value.as_str(&ev.o, vals[0])
    else
        "unknown";
    const msg = try ev.arena.print(
        "unknown workflow verb '{s}': use subagent.investigate{{task=...}} " ++
            "or subagent.<kind>{{task=...}} (valid: {s})",
        .{ name, run_module.TaskKind.NAMES },
    );
    return lua_eval.throw(ev, msg);
}

pub fn replay(gpa: Allocator, opts: Options) error{OutOfMemory}!Result {
    var step_arena: std.heap.ArenaAllocator = .init(gpa);
    defer step_arena.deinit();
    const arena = step_arena.allocator();
    const steps = journal.journal_load(opts.db, arena, opts.owner) catch |err| {
        const msg = try std.fmt.allocPrint(gpa, "workflow journal load failed: {t}", .{err});
        return .{ .failed = msg };
    };

    const rev_check = check_source_revision(
        opts.db,
        arena,
        opts.owner,
        opts.source_revision,
        opts.enqueued_commit,
        opts.current_commit,
        opts.callbacks.ctx,
        opts.callbacks.current_revision,
    ) catch |err| {
        const msg = try std.fmt.allocPrint(
            gpa,
            "workflow source revision check failed: {t}",
            .{err},
        );
        return .{ .failed = msg };
    };
    switch (rev_check) {
        .ok => {},
        .changed, .missing_enqueued, .missing_current => {
            const detail = revision_refusal_message(rev_check);
            if (!opts.dry_run) {
                fail_open_step_on_revision_change(
                    opts.db,
                    arena,
                    steps,
                    detail,
                    opts.now_ms,
                ) catch |err| {
                    const msg = try std.fmt.allocPrint(
                        gpa,
                        "workflow journal_end failed: {t}",
                        .{err},
                    );
                    return .{ .failed = msg };
                };
            }
            return .{ .failed = try gpa.dupe(u8, detail) };
        },
    }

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

/// One statically declared `subagent.start{...}` stage in a workflow program.
pub const StageSpec = struct { title: []const u8, kind: run_module.TaskKind };

const StageField = enum { kind, name, task };
const StageTable = enum { subagent };
const StageVerb = enum { start };

/// Parses `code` and extracts up to `PLAN_STEPS_MAX` `subagent.start{...}` stages in source order.
pub fn extract_stages(
    gpa: Allocator,
    arena: Allocator,
    code: []const u8,
) Allocator.Error![]const StageSpec {
    var parser: lua_parser = undefined;
    parser.init(gpa);
    defer parser.deinit();
    if (!try parser.parse(code, .{ .chunk = "=workflow" })) return &.{};
    const ast = &parser.ast;
    const kinds = ast.nodes.items(.kind);
    var out: std.ArrayList(StageSpec) = .empty;
    for (kinds, 0..) |nk, idx| {
        if (nk != .call or out.items.len >= planner_steps_max) continue;
        const call = ast.full(@intCast(idx));
        const callee = ast.full(call.a);
        if (callee.kind != .index or callee.v == 0) continue;
        const base = ast.full(callee.a);
        if (base.kind != .global) continue;
        if (std.meta.stringToEnum(StageTable, ast.name_text(base.name)) != .subagent) continue;
        if (std.meta.stringToEnum(StageVerb, ast.str_text(@intCast(callee.v))) != .start) continue;
        const args = ast.span_ids(call.list);
        var kind: run_module.TaskKind = .code;
        var name: []const u8 = "";
        var task: []const u8 = "";
        if (args.len == 1 and kinds[args[0]] == .table) {
            const tbl = ast.full(args[0]);
            for (ast.span_ids(tbl.list), ast.span_ids(tbl.list2)) |val_id, key_id| {
                if (key_id == 0) continue;
                const kn = ast.full(key_id);
                if (kn.kind != .string) continue;
                const key = ast.str_text(@intCast(kn.v));
                const field = std.meta.stringToEnum(StageField, key) orelse continue;
                const text = stage_expr_str(ast, val_id, 0) orelse continue;
                switch (field) {
                    .kind => kind = run_module.TaskKind.parse(text) catch .code,
                    .name => name = text,
                    .task => task = text,
                }
            }
        }
        const pick = first_line_cap(name);
        const title = if (pick.len > 0) pick else blk: {
            const t = first_line_cap(task);
            break :blk if (t.len > 0) t else @tagName(kind);
        };
        try out.append(arena, .{ .title = try arena.dupe(u8, title), .kind = kind });
    }
    return out.items;
}

fn stage_expr_str(ast: *const lua_ast.Ast, id: lua_ast.NodeId, depth: u8) ?[]const u8 {
    if (id == 0 or depth >= 8) return null;
    const node = ast.full(id);
    return switch (node.kind) {
        .string => ast.str_text(@intCast(node.v)),
        .paren => stage_expr_str(ast, node.a, depth + 1),
        .local => blk: {
            const v = ast.vars.items[@intCast(node.v)];
            if (v.flags.assigned or v.value == 0) break :blk null;
            break :blk stage_expr_str(ast, v.value, depth + 1);
        },
        .binary => switch (node.op) {
            .@"or" => stage_expr_str(ast, node.a, depth + 1) orelse
                stage_expr_str(ast, node.b, depth + 1),
            .concat => stage_expr_str(ast, node.a, depth + 1),
            else => null,
        },
        else => null,
    };
}

fn first_line_cap(raw: []const u8) []const u8 {
    const nl = std.mem.indexOfAny(u8, raw, "\r\n") orelse raw.len;
    const trimmed = std.mem.trim(u8, raw[0..nl], " \t");
    if (trimmed.len <= 120) return trimmed;
    var end: usize = 120;
    while (end > 0 and (trimmed[end] & 0xc0) == 0x80) end -= 1;
    return trimmed[0..end];
}

const testing = std.testing;

/// Callbacks of a replay that starts no child and reads no mail.
const TestCallbacks = struct {
    fn start_child(_: *anyopaque, _: Allocator, spec: ChildSpec) CallbackError!StartResult {
        return .{ .ok = spec.id };
    }
    fn lookup_child(_: *anyopaque, _: Allocator, _: []const u8) CallbackError!?ChildStatus {
        return null;
    }
    fn list_children(_: *anyopaque, _: Allocator) CallbackError![]const ChildStatus {
        return &.{};
    }
    fn read_mail(_: *anyopaque, _: Allocator) CallbackError![]const MailItem {
        return &.{};
    }
    fn callbacks(self: *TestCallbacks) Callbacks {
        return .{
            .ctx = self,
            .start_child = start_child,
            .lookup_child = lookup_child,
            .list_children = list_children,
            .read_mail = read_mail,
        };
    }
};

test "workflow runtime: a workflow script has the data helpers of codemode" {
    const gpa = testing.allocator;
    var tdb = try db_module.TestDb.init();
    defer tdb.deinit();
    var host_callbacks: TestCallbacks = .{};
    var res = try replay(gpa, .{
        .db = tdb.db,
        .owner = "yw_00000000000009a1",
        .code =
        \\local rows = { {name="a", ok=true}, {name="b"}, {name="c", ok=true} }
        \\local names = map(filter(rows, "ok"), "name")
        \\local groups = group_by(rows, function(row) return row.ok and "pass" or "open" end)
        \\return table.concat(names, ",") .. ":" .. count(rows, "ok") .. ":" ..
        \\  #groups.open .. ":" .. table.concat(sort_by(keys(groups)), ",") .. ":" ..
        \\  #uniq({1, 1, 2}) .. ":" .. #split("a,b", ",") .. ":" ..
        \\  #flat_map(rows, function(row) return { row.name, row.name } end)
        ,
        .now_ms = 10_000,
        .callbacks = host_callbacks.callbacks(),
    });
    defer res.deinit(gpa);
    switch (res) {
        .done => |text| try testing.expectEqualStrings("a,c:2:1:open,pass:2:2:6", text),
        .failed => |text| {
            std.debug.print("workflow failed: {s}\n", .{text});
            return error.TestUnexpectedResult;
        },
        .wait, .stage => return error.TestUnexpectedResult,
    }
}

test "workflow runtime: math.random gives the same numbers in each replay of one workflow" {
    const gpa = testing.allocator;
    var tdb = try db_module.TestDb.init();
    defer tdb.deinit();
    var host_callbacks: TestCallbacks = .{};
    var texts: [3][]u8 = undefined;
    var made: usize = 0;
    defer for (texts[0..made]) |text| gpa.free(text);
    const owners = [texts.len][]const u8{
        "yw_00000000000009a3", "yw_00000000000009a3", "yw_00000000000009a4",
    };
    for (owners) |owner| {
        var res = try replay(gpa, .{
            .db = tdb.db,
            .owner = owner,
            .code = "return math.random(0) .. ' ' .. math.random(0)",
            .now_ms = 10_000,
            .callbacks = host_callbacks.callbacks(),
        });
        defer res.deinit(gpa);
        if (res != .done) return error.TestUnexpectedResult;
        texts[made] = try gpa.dupe(u8, res.done);
        made += 1;
    }
    try testing.expectEqualStrings(texts[0], texts[1]);
    try testing.expect(!std.mem.eql(u8, texts[0], texts[2]));
}

test "workflow runtime: the same verb with other arguments names the arguments in the divergence" {
    const gpa = testing.allocator;
    var tdb = try db_module.TestDb.init();
    defer tdb.deinit();
    const owner = "yw_00000000000009a2";
    const step = try journal.journal_begin(tdb.db, owner, .sleep, "{\"ms\":100}", 10_000);
    try journal.journal_end(tdb.db, step, .{ .done = "{\"ok\":true}" }, 10_100);
    var host_callbacks: TestCallbacks = .{};

    // The same verb, another argument: the text names the arguments.
    var same_verb = try replay(gpa, .{
        .db = tdb.db,
        .owner = owner,
        .code = "sleep{ms=250}\nreturn 'ok'",
        .now_ms = 10_200,
        .callbacks = host_callbacks.callbacks(),
    });
    defer same_verb.deinit(gpa);
    try testing.expect(same_verb == .failed);
    try testing.expectEqualStrings(
        "workflow: the replay diverged at step 1: " ++
            "the journal has sleep and the program called sleep with different arguments",
        same_verb.failed,
    );

    var dry = try dry_replay(gpa, .{
        .db = tdb.db,
        .owner = owner,
        .code = "sleep{ms=250}\nreturn 'ok'",
        .now_ms = 10_200,
        .callbacks = host_callbacks.callbacks(),
    });
    defer dry.deinit(gpa);
    try testing.expect(dry == .refused);
    try testing.expectEqualStrings(same_verb.failed, dry.refused);

    // Another verb: the text names the two verbs, as before.
    var other_verb = try replay(gpa, .{
        .db = tdb.db,
        .owner = owner,
        .code = "local a = subagent.start{task=\"other\"}\nreturn a.run",
        .now_ms = 10_200,
        .callbacks = host_callbacks.callbacks(),
    });
    defer other_verb.deinit(gpa);
    try testing.expect(other_verb == .failed);
    try testing.expectEqualStrings(
        "workflow: the replay diverged at step 1: " ++
            "the journal has sleep and the program called start",
        other_verb.failed,
    );
}
