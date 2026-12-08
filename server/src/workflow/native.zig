//! Native Zig durable workflows (`plain` and `solo`) backed by `workflow_step`.
//!
//! Each step replays from the top against `journal.zig`. Done steps return their journaled
//! records with zero callback re-invocation. Running child steps suspend with `runtime.Wait`
//! and resume when `lookup_child` reports a terminal child state.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const run_module = @import("../subagent/run.zig");
const journal = @import("journal.zig");
const runtime = @import("runtime.zig");

/// Built-in native workflows implemented directly in Zig.
pub const NativeWorkflow = enum {
    plain,
    solo,

    pub fn parse(name: []const u8) ?NativeWorkflow {
        return std.meta.stringToEnum(NativeWorkflow, name);
    }
};

/// Closed set of typed causes why a native workflow ended in `blocked`.
pub const BlockCause = enum {
    worker_failed,
    worker_issues,
    dirty_tree,
    main_branch,
    check_failed,
    no_checks,
    refused,
};

const MainBranch = enum {
    main,
    master,
};

/// Returns true when `branch` names a protected default integration branch.
pub fn is_main_branch(branch: []const u8) bool {
    return std.meta.stringToEnum(MainBranch, branch) != null;
}

/// Typed git worktree snapshot supplied by the host boundary.
pub const TreeState = struct {
    branch: []const u8,
    dirty: bool,

    pub fn on_main_branch(state: TreeState) bool {
        return is_main_branch(state.branch);
    }
};

/// Typed target identifying the completed child worktree for tree inspection and checks.
pub const CheckTarget = struct {
    child_id: []const u8,
    branch: []const u8 = "",
    head: []const u8 = "",
};

/// Typed outcome of running the project check command.
pub const CheckResult = union(enum) {
    passed: void,
    failed: struct {
        exit_code: i32,
        output: []const u8 = "",
    },
    missing_config: void,
};

pub const DecodeError = error{
    OutOfMemory,
    InvalidOutcome,
};

const OutcomeTag = enum {
    passed,
    blocked,
};

/// Terminal typed outcome produced by a native workflow.
pub const Outcome = union(enum) {
    passed: []const u8,
    blocked: struct {
        cause: BlockCause,
        detail: []const u8,
    },

    pub fn deinit(self: *Outcome, gpa: Allocator) void {
        switch (self.*) {
            .passed => |s| gpa.free(s),
            .blocked => |b| gpa.free(b.detail),
        }
        self.* = undefined;
    }

    /// Encodes the outcome as canonical JSON for `runtime.Result.done`.
    pub fn encode_json(self: Outcome, gpa: Allocator) Allocator.Error![]u8 {
        return switch (self) {
            .passed => |summary| std.json.Stringify.valueAlloc(gpa, .{
                .status = @tagName(OutcomeTag.passed),
                .summary = summary,
            }, .{}),
            .blocked => |b| std.json.Stringify.valueAlloc(gpa, .{
                .status = @tagName(OutcomeTag.blocked),
                .cause = @tagName(b.cause),
                .detail = b.detail,
            }, .{}),
        };
    }

    /// Decodes a canonical JSON outcome produced by `encode_json`.
    pub fn decode_json(gpa: Allocator, text: []const u8) DecodeError!Outcome {
        const Wire = struct {
            status: []const u8 = "",
            summary: []const u8 = "",
            cause: []const u8 = "",
            detail: []const u8 = "",
        };
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const wire = std.json.parseFromSliceLeaky(
            Wire,
            arena_state.allocator(),
            text,
            .{ .ignore_unknown_fields = true },
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidOutcome,
        };
        const tag = std.meta.stringToEnum(OutcomeTag, wire.status) orelse
            return error.InvalidOutcome;
        return switch (tag) {
            .passed => .{ .passed = try gpa.dupe(u8, wire.summary) },
            .blocked => .{ .blocked = .{
                .cause = std.meta.stringToEnum(BlockCause, wire.cause) orelse
                    return error.InvalidOutcome,
                .detail = try gpa.dupe(u8, wire.detail),
            } },
        };
    }
};

/// Typed result of one replay pass of a native workflow.
pub const StepResult = union(enum) {
    done: Outcome,
    wait: runtime.Wait,
    failed: []u8,

    pub fn deinit(self: *StepResult, gpa: Allocator) void {
        switch (self.*) {
            .done => |*o| o.deinit(gpa),
            .wait => |w| gpa.free(w.arg),
            .failed => |s| gpa.free(s),
        }
        self.* = undefined;
    }

    /// Transfers this step result into a scheduler-compatible `runtime.Result`.
    pub fn into_runtime_result(self: *StepResult, gpa: Allocator) Allocator.Error!runtime.Result {
        switch (self.*) {
            .done => |*o| {
                const encoded = try o.encode_json(gpa);
                o.deinit(gpa);
                self.* = undefined;
                return .{ .done = encoded };
            },
            .wait => |w| {
                self.* = undefined;
                return .{ .wait = w };
            },
            .failed => |msg| {
                self.* = undefined;
                return .{ .failed = msg };
            },
        }
    }
};

/// Typed host callbacks for native workflows, composing `runtime.Callbacks`.
pub const NativeCallbacks = struct {
    ctx: *anyopaque,
    start_child: *const fn (
        ctx: *anyopaque,
        arena: Allocator,
        spec: runtime.ChildSpec,
    ) runtime.CallbackError!runtime.StartResult,
    lookup_child: *const fn (
        ctx: *anyopaque,
        arena: Allocator,
        id: []const u8,
    ) runtime.CallbackError!?runtime.ChildStatus,
    tree_ctx: ?*anyopaque = null,
    inspect_tree: ?*const fn (
        ctx: *anyopaque,
        arena: Allocator,
        target: CheckTarget,
    ) runtime.CallbackError!TreeState = null,
    run_check: ?*const fn (
        ctx: *anyopaque,
        arena: Allocator,
        target: CheckTarget,
    ) runtime.CallbackError!CheckResult = null,

    pub fn from_runtime(
        base: runtime.Callbacks,
        tree_ctx: ?*anyopaque,
        inspect_tree: ?*const fn (
            ctx: *anyopaque,
            arena: Allocator,
            target: CheckTarget,
        ) runtime.CallbackError!TreeState,
        run_check: ?*const fn (
            ctx: *anyopaque,
            arena: Allocator,
            target: CheckTarget,
        ) runtime.CallbackError!CheckResult,
    ) NativeCallbacks {
        return .{
            .ctx = base.ctx,
            .start_child = base.start_child,
            .lookup_child = base.lookup_child,
            .tree_ctx = tree_ctx,
            .inspect_tree = inspect_tree,
            .run_check = run_check,
        };
    }

    fn effective_tree_ctx(self: NativeCallbacks) *anyopaque {
        return self.tree_ctx orelse self.ctx;
    }
};

/// Inputs for one native workflow replay pass.
pub const Options = struct {
    db: journal.Db,
    owner: []const u8,
    workflow: NativeWorkflow,
    task: []const u8,
    kind: run_module.TaskKind = .code,
    name: []const u8 = "",
    model: []const u8 = "",
    worktree: bool = false,
    group: []const u8 = "",
    now_ms: i64,
    callbacks: NativeCallbacks,
};

/// Resolved workflow definition: custom Lua overrides a native workflow of the same name.
pub const WorkflowDef = union(enum) {
    custom_lua: []const u8,
    native: NativeWorkflow,
};

/// Lookup hook for user-defined custom Lua workflows.
pub const CustomLookup = struct {
    ctx: *anyopaque,
    find: *const fn (ctx: *anyopaque, name: []const u8) ?[]const u8,

    pub fn lookup(self: CustomLookup, name: []const u8) ?[]const u8 {
        return self.find(self.ctx, name);
    }
};

/// Selects a workflow by name: a custom Lua workflow overrides a native workflow of the same
/// name; when absent, falls back to `NativeWorkflow.parse(name)`.
pub fn select_workflow(name: []const u8, custom_lookup: ?CustomLookup) ?WorkflowDef {
    if (custom_lookup) |lookup| {
        if (lookup.lookup(name)) |code| {
            return .{ .custom_lua = code };
        }
    }
    if (NativeWorkflow.parse(name)) |builtin| {
        return .{ .native = builtin };
    }
    return null;
}

/// Maps a requested `TaskKind` to the matching durable journal `Verb`.
pub fn verb_for_kind(kind: run_module.TaskKind) journal.Verb {
    return switch (kind) {
        .code => .code,
        .fix => .fix,
        .review => .review,
        .investigate => .investigate,
        .design => .design,
        .docs => .docs,
        .integrate => .integrate,
        .eval => .eval,
        .summarize => .start,
    };
}

/// Replays a native workflow against `workflow_step` and returns a `runtime.Result`.
pub fn replay(gpa: Allocator, opts: Options) Allocator.Error!runtime.Result {
    var stepped = try step(gpa, opts);
    errdefer stepped.deinit(gpa);
    return stepped.into_runtime_result(gpa);
}

/// Replays a native workflow against `workflow_step` and returns a typed `StepResult`.
pub fn step(gpa: Allocator, opts: Options) Allocator.Error!StepResult {
    assert(opts.owner.len > 0);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const steps = journal.journal_load(opts.db, arena, opts.owner) catch |err| {
        const msg = try std.fmt.allocPrint(gpa, "workflow journal load failed: {t}", .{err});
        return .{ .failed = msg };
    };

    var runner: Runner = .{
        .gpa = gpa,
        .arena = arena,
        .opts = opts,
        .steps = steps,
    };
    return switch (opts.workflow) {
        .plain => runner.run_plain(),
        .solo => runner.run_solo(),
    };
}

const WorkInput = struct {
    workflow: []const u8,
    kind: []const u8,
    task: []const u8,
    name: []const u8,
    model: []const u8,
    worktree: bool,
    group: []const u8,
};

const WorkRecord = struct {
    child_id: []const u8 = "",
    state: []const u8 = "",
    report: []const u8 = "",
    result: []const u8 = "",
    @"error": []const u8 = "",
    branch: []const u8 = "",
    head: []const u8 = "",
    refused: []const u8 = "",
};

const WorkEval = struct {
    child_id: []const u8,
    state: run_module.State,
    report: run_module.Report,
    result: []const u8,
    @"error": []const u8,
    branch: []const u8,
    head: []const u8,
    refused: []const u8,
};

const CheckInput = struct {
    workflow: []const u8,
    child_id: []const u8,
    branch: []const u8,
    head: []const u8,
};

const CheckRecord = struct {
    status: []const u8 = "",
    cause: []const u8 = "",
    branch: []const u8 = "",
    dirty: bool = false,
    exit_code: i32 = 0,
    detail: []const u8 = "",
};

const StepAdvance = union(enum) {
    existing: journal.Step,
    created: journal.StepRef,
    failed: []u8,
};

const WorkStepOutcome = union(enum) {
    done: WorkEval,
    wait: runtime.Wait,
    failed: []u8,
};

const Runner = struct {
    gpa: Allocator,
    arena: Allocator,
    opts: Options,
    steps: []const journal.Step,
    cursor: usize = 0,

    fn run_plain(r: *Runner) Allocator.Error!StepResult {
        const work = switch (try r.run_work_step()) {
            .done => |w| w,
            .wait => |w| return .{ .wait = w },
            .failed => |msg| return .{ .failed = msg },
        };
        return r.finish_work_only(work);
    }

    fn run_solo(r: *Runner) Allocator.Error!StepResult {
        const work = switch (try r.run_work_step()) {
            .done => |w| w,
            .wait => |w| return .{ .wait = w },
            .failed => |msg| return .{ .failed = msg },
        };
        if (try r.blocked_from_work(work)) |blocked| {
            return .{ .done = blocked };
        }
        return r.run_check_step(work);
    }

    fn finish_work_only(r: *Runner, work: WorkEval) Allocator.Error!StepResult {
        if (try r.blocked_from_work(work)) |blocked| {
            return .{ .done = blocked };
        }
        const summary = if (work.result.len > 0) work.result else "passed";
        return .{ .done = .{ .passed = try r.gpa.dupe(u8, summary) } };
    }

    fn blocked_from_work(r: *Runner, work: WorkEval) Allocator.Error!?Outcome {
        if (work.refused.len > 0) {
            return .{ .blocked = .{
                .cause = .refused,
                .detail = try r.gpa.dupe(u8, work.refused),
            } };
        }
        switch (work.state) {
            .done => {},
            .failed, .cancelled, .died, .queued, .running, .sleeping => {
                const detail = if (work.@"error".len > 0)
                    work.@"error"
                else if (work.result.len > 0)
                    work.result
                else
                    @tagName(work.state);
                return .{ .blocked = .{
                    .cause = .worker_failed,
                    .detail = try r.gpa.dupe(u8, detail),
                } };
            },
        }
        return switch (work.report) {
            .pass => null,
            .issues, .blocked, .none => blk: {
                const detail = if (work.result.len > 0)
                    work.result
                else if (work.@"error".len > 0)
                    work.@"error"
                else
                    @tagName(work.report);
                break :blk .{ .blocked = .{
                    .cause = .worker_issues,
                    .detail = try r.gpa.dupe(u8, detail),
                } };
            },
        };
    }

    fn advance_step(
        r: *Runner,
        verb: journal.Verb,
        input_json: []const u8,
    ) Allocator.Error!StepAdvance {
        var hash_buf: [16]u8 = undefined;
        const args_hash = journal.hash_args(input_json, &hash_buf);
        const step_n: u32 = @intCast(r.cursor + 1);

        if (r.cursor < r.steps.len) {
            const existing = r.steps[r.cursor];
            if (existing.verb != verb or !std.mem.eql(u8, existing.args_hash, args_hash)) {
                const msg = try std.fmt.allocPrint(
                    r.gpa,
                    "workflow: the replay diverged at step {d}: " ++
                        "the journal has {s} and the program called {s}",
                    .{ step_n, @tagName(existing.verb), @tagName(verb) },
                );
                return .{ .failed = msg };
            }
            r.cursor += 1;
            return .{ .existing = existing };
        }

        const ref = journal.journal_begin(
            r.opts.db,
            r.opts.owner,
            verb,
            input_json,
            r.opts.now_ms,
        ) catch |err| {
            const msg = try std.fmt.allocPrint(
                r.gpa,
                "workflow journal_begin failed: {t}",
                .{err},
            );
            return .{ .failed = msg };
        };
        return .{ .created = ref };
    }

    fn run_work_step(r: *Runner) Allocator.Error!WorkStepOutcome {
        const verb = verb_for_kind(r.opts.kind);
        const input_json = try std.json.Stringify.valueAlloc(r.arena, WorkInput{
            .workflow = @tagName(r.opts.workflow),
            .kind = @tagName(r.opts.kind),
            .task = r.opts.task,
            .name = r.opts.name,
            .model = r.opts.model,
            .worktree = r.opts.worktree,
            .group = r.opts.group,
        }, .{});

        const advance = try r.advance_step(verb, input_json);
        const StepInfo = struct { journal.StepRef, u32, []const u8 };
        const ref, const attempt, const recorded_child = @as(StepInfo, switch (advance) {
            .failed => |msg| return .{ .failed = msg },
            .existing => |st| switch (st.state) {
                .done, .failed => {
                    const parsed = r.decode_work_record(st.result orelse "{}") catch {
                        const msg = try r.gpa.dupe(
                            u8,
                            "workflow: invalid journaled work step record",
                        );
                        return .{ .failed = msg };
                    };
                    return .{ .done = parsed };
                },
                .pending, .running => .{
                    .{ .run = r.opts.owner, .n = st.n },
                    st.attempt,
                    st.child,
                },
            },
            .created => |created| .{ created, 1, "" },
        });

        var req_buf: [48]u8 = undefined;
        const req_id = std.fmt.bufPrint(&req_buf, "wf.{d}.{d}", .{ ref.n, attempt }) catch
            unreachable;

        var id_buf: [19]u8 = undefined;
        const derived_id = run_module.request_run_id(&id_buf, r.opts.owner, req_id);

        const child_id: []const u8, const initial_status: ?runtime.ChildStatus =
            if (recorded_child.len > 0)
                .{ recorded_child, null }
            else switch (try r.ensure_child_started(ref, derived_id, req_id, input_json)) {
                .started => |s| .{ s.child_id, s.status },
                .refused => |work_eval| return .{ .done = work_eval },
                .failed => |msg| return .{ .failed = msg },
            };

        const status = initial_status orelse blk: {
            const looked = r.opts.callbacks.lookup_child(
                r.opts.callbacks.ctx,
                r.arena,
                child_id,
            ) catch |err| {
                const msg = try std.fmt.allocPrint(
                    r.gpa,
                    "workflow lookup_child failed: {t}",
                    .{err},
                );
                return .{ .failed = msg };
            };
            break :blk looked orelse {
                const msg = try std.fmt.allocPrint(
                    r.gpa,
                    "workflow: child run {s} was not found",
                    .{child_id},
                );
                return .{ .failed = msg };
            };
        };

        if (status.state.live()) {
            return .{ .wait = .{
                .kind = .worker,
                .arg = try r.gpa.dupe(u8, child_id),
                .until_ms = 0,
            } };
        }

        const record: WorkRecord = .{
            .child_id = status.id,
            .state = @tagName(status.state),
            .report = @tagName(status.status),
            .result = status.result,
            .@"error" = status.@"error",
            .branch = status.branch,
            .head = status.head,
        };
        const record_json = try std.json.Stringify.valueAlloc(r.arena, record, .{});
        const journal_outcome: journal.Outcome = switch (status.state) {
            .done => .{ .done = record_json },
            .failed, .cancelled, .died, .queued, .running, .sleeping => .{
                .failed = .{ .cause = .child_failed, .result = record_json },
            },
        };
        journal.journal_end(r.opts.db, ref, journal_outcome, r.opts.now_ms) catch |err| {
            const msg = try std.fmt.allocPrint(r.gpa, "workflow journal_end failed: {t}", .{err});
            return .{ .failed = msg };
        };

        return .{ .done = .{
            .child_id = status.id,
            .state = status.state,
            .report = status.status,
            .result = status.result,
            .@"error" = status.@"error",
            .branch = status.branch,
            .head = status.head,
            .refused = "",
        } };
    }

    const EnsureChildResult = union(enum) {
        started: struct {
            child_id: []const u8,
            status: ?runtime.ChildStatus,
        },
        refused: WorkEval,
        failed: []u8,
    };

    fn ensure_child_started(
        r: *Runner,
        ref: journal.StepRef,
        derived_id: []const u8,
        req_id: []const u8,
        input_json: []const u8,
    ) Allocator.Error!EnsureChildResult {
        // Recover cleanly when a crash occurred after `start_child` returned and before
        // `journal_child` committed: look up the deterministic run id first.
        const existing = r.opts.callbacks.lookup_child(
            r.opts.callbacks.ctx,
            r.arena,
            derived_id,
        ) catch |err| {
            const msg = try std.fmt.allocPrint(r.gpa, "workflow lookup_child failed: {t}", .{err});
            return .{ .failed = msg };
        };
        if (existing) |st| {
            journal.journal_child(r.opts.db, ref, st.id) catch |err| {
                const msg = try std.fmt.allocPrint(
                    r.gpa,
                    "workflow journal_child failed: {t}",
                    .{err},
                );
                return .{ .failed = msg };
            };
            return .{ .started = .{ .child_id = st.id, .status = st } };
        }

        const start_res = r.opts.callbacks.start_child(r.opts.callbacks.ctx, r.arena, .{
            .id = derived_id,
            .request_id = req_id,
            .args_json = input_json,
            .task = r.opts.task,
            .kind = r.opts.kind,
            .name = r.opts.name,
            .model = r.opts.model,
            .worktree = r.opts.worktree,
            .group = r.opts.group,
        }) catch |err| {
            const msg = try std.fmt.allocPrint(r.gpa, "workflow start_child failed: {t}", .{err});
            return .{ .failed = msg };
        };

        const started_id = switch (start_res) {
            .ok => |id| id,
            .refused => |why| {
                const record_json = try std.json.Stringify.valueAlloc(r.arena, WorkRecord{
                    .child_id = derived_id,
                    .state = @tagName(run_module.State.failed),
                    .report = @tagName(run_module.Report.none),
                    .refused = why,
                }, .{});
                journal.journal_end(r.opts.db, ref, .{
                    .failed = .{ .cause = .refused, .result = record_json },
                }, r.opts.now_ms) catch |err| {
                    const msg = try std.fmt.allocPrint(
                        r.gpa,
                        "workflow journal_end failed: {t}",
                        .{err},
                    );
                    return .{ .failed = msg };
                };
                return .{ .refused = .{
                    .child_id = derived_id,
                    .state = .failed,
                    .report = .none,
                    .result = "",
                    .@"error" = "",
                    .branch = "",
                    .head = "",
                    .refused = why,
                } };
            },
        };

        journal.journal_child(r.opts.db, ref, started_id) catch |err| {
            const msg = try std.fmt.allocPrint(r.gpa, "workflow journal_child failed: {t}", .{err});
            return .{ .failed = msg };
        };
        return .{ .started = .{ .child_id = started_id, .status = null } };
    }

    fn decode_work_record(r: *Runner, raw: []const u8) error{ OutOfMemory, BadRecord }!WorkEval {
        const rec = std.json.parseFromSliceLeaky(
            WorkRecord,
            r.arena,
            raw,
            .{ .ignore_unknown_fields = true },
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.BadRecord,
        };
        const state = std.meta.stringToEnum(run_module.State, rec.state) orelse
            return error.BadRecord;
        const report = std.meta.stringToEnum(run_module.Report, rec.report) orelse
            return error.BadRecord;
        return .{
            .child_id = rec.child_id,
            .state = state,
            .report = report,
            .result = rec.result,
            .@"error" = rec.@"error",
            .branch = rec.branch,
            .head = rec.head,
            .refused = rec.refused,
        };
    }

    fn run_check_step(r: *Runner, work: WorkEval) Allocator.Error!StepResult {
        const input_json = try std.json.Stringify.valueAlloc(r.arena, CheckInput{
            .workflow = @tagName(r.opts.workflow),
            .child_id = work.child_id,
            .branch = work.branch,
            .head = work.head,
        }, .{});

        const advance = try r.advance_step(.check, input_json);
        const ref: journal.StepRef = switch (advance) {
            .failed => |msg| return .{ .failed = msg },
            .existing => |st| switch (st.state) {
                .done, .failed => return r.outcome_from_check_record(st.result orelse "{}"),
                .pending, .running => blk: {
                    const step_ref: journal.StepRef = .{ .run = r.opts.owner, .n = st.n };
                    if (st.attempt >= runtime.MAX_ATTEMPTS) {
                        const fail_json =
                            "{\"status\":\"blocked\",\"cause\":\"check_failed\"," ++
                            "\"detail\":\"check step exceeded max attempts after host restart\"}";
                        journal.journal_end(r.opts.db, step_ref, .{
                            .failed = .{ .cause = .host_restart, .result = fail_json },
                        }, r.opts.now_ms) catch |err| {
                            const msg = try std.fmt.allocPrint(
                                r.gpa,
                                "workflow journal_end failed: {t}",
                                .{err},
                            );
                            return .{ .failed = msg };
                        };
                        return .{ .failed = try r.gpa.dupe(
                            u8,
                            "workflow: check step exceeded max attempts after host restart",
                        ) };
                    }
                    _ = journal.journal_retry(r.opts.db, step_ref, r.opts.now_ms) catch |err| {
                        const msg = try std.fmt.allocPrint(
                            r.gpa,
                            "workflow journal_retry failed: {t}",
                            .{err},
                        );
                        return .{ .failed = msg };
                    };
                    break :blk step_ref;
                },
            },
            .created => |created| created,
        };

        const inspect_fn = r.opts.callbacks.inspect_tree orelse {
            return r.fail_check_step(ref, "workflow: inspect_tree callback is required");
        };
        const target: CheckTarget = .{
            .child_id = work.child_id,
            .branch = work.branch,
            .head = work.head,
        };
        const tree_ctx = r.opts.callbacks.effective_tree_ctx();
        const tree = inspect_fn(tree_ctx, r.arena, target) catch |err| {
            const msg = try std.fmt.allocPrint(
                r.arena,
                "workflow inspect_tree failed: {t}",
                .{err},
            );
            return r.fail_check_step(ref, msg);
        };

        if (tree.dirty) {
            return r.finish_check_blocked(
                ref,
                tree,
                .dirty_tree,
                0,
                "worktree has uncommitted changes",
            );
        }
        if (tree.on_main_branch()) {
            const detail = try std.fmt.allocPrint(
                r.arena,
                "refusing to run checks on protected branch {s}",
                .{tree.branch},
            );
            return r.finish_check_blocked(ref, tree, .main_branch, 0, detail);
        }

        const check_res: CheckResult = if (r.opts.callbacks.run_check) |check_fn|
            check_fn(tree_ctx, r.arena, target) catch |err| {
                const msg = try std.fmt.allocPrint(
                    r.arena,
                    "workflow run_check failed: {t}",
                    .{err},
                );
                return r.fail_check_step(ref, msg);
            }
        else
            .missing_config;

        return switch (check_res) {
            .missing_config => r.finish_check_blocked(
                ref,
                tree,
                .no_checks,
                0,
                "no project check command configured",
            ),
            .failed => |f| blk: {
                const detail = if (f.output.len > 0)
                    f.output
                else
                    try std.fmt.allocPrint(
                        r.arena,
                        "check failed with exit code {d}",
                        .{f.exit_code},
                    );
                break :blk r.finish_check_blocked(ref, tree, .check_failed, f.exit_code, detail);
            },
            .passed => blk: {
                const summary = if (work.result.len > 0) work.result else "passed";
                const record_json = try std.json.Stringify.valueAlloc(r.arena, CheckRecord{
                    .status = @tagName(OutcomeTag.passed),
                    .branch = tree.branch,
                    .dirty = false,
                    .detail = summary,
                }, .{});
                journal.journal_end(
                    r.opts.db,
                    ref,
                    .{ .done = record_json },
                    r.opts.now_ms,
                ) catch |err| {
                    const msg = try std.fmt.allocPrint(
                        r.gpa,
                        "workflow journal_end failed: {t}",
                        .{err},
                    );
                    return .{ .failed = msg };
                };
                break :blk .{ .done = .{ .passed = try r.gpa.dupe(u8, summary) } };
            },
        };
    }

    fn finish_check_blocked(
        r: *Runner,
        ref: journal.StepRef,
        tree: TreeState,
        cause: BlockCause,
        exit_code: i32,
        detail: []const u8,
    ) Allocator.Error!StepResult {
        const record_json = try std.json.Stringify.valueAlloc(r.arena, CheckRecord{
            .status = @tagName(OutcomeTag.blocked),
            .cause = @tagName(cause),
            .branch = tree.branch,
            .dirty = tree.dirty,
            .exit_code = exit_code,
            .detail = detail,
        }, .{});
        journal.journal_end(r.opts.db, ref, .{ .done = record_json }, r.opts.now_ms) catch |err| {
            const msg = try std.fmt.allocPrint(r.gpa, "workflow journal_end failed: {t}", .{err});
            return .{ .failed = msg };
        };
        return .{ .done = .{ .blocked = .{
            .cause = cause,
            .detail = try r.gpa.dupe(u8, detail),
        } } };
    }

    fn fail_check_step(
        r: *Runner,
        ref: journal.StepRef,
        message: []const u8,
    ) Allocator.Error!StepResult {
        const fail_json = try std.json.Stringify.valueAlloc(r.arena, .{
            .ok = false,
            .@"error" = message,
        }, .{});
        journal.journal_end(r.opts.db, ref, .{
            .failed = .{ .cause = .@"error", .result = fail_json },
        }, r.opts.now_ms) catch |err| {
            std.log.warn("workflow: journal_end on check error failed: {t}", .{err});
        };
        return .{ .failed = try r.gpa.dupe(u8, message) };
    }

    fn outcome_from_check_record(r: *Runner, raw: []const u8) Allocator.Error!StepResult {
        const WireCheck = struct {
            status: []const u8 = "",
            cause: []const u8 = "",
            detail: []const u8 = "",
            @"error": []const u8 = "",
        };
        const rec = std.json.parseFromSliceLeaky(
            WireCheck,
            r.arena,
            raw,
            .{ .ignore_unknown_fields = true },
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                return .{ .failed = try r.gpa.dupe(
                    u8,
                    "workflow: invalid journaled check step record",
                ) };
            },
        };
        if (rec.status.len == 0 and rec.@"error".len > 0) {
            return .{ .failed = try r.gpa.dupe(u8, rec.@"error") };
        }
        const tag = std.meta.stringToEnum(OutcomeTag, rec.status) orelse {
            return .{ .failed = try r.gpa.dupe(
                u8,
                "workflow: unknown journaled check step status",
            ) };
        };
        return switch (tag) {
            .passed => .{ .done = .{ .passed = try r.gpa.dupe(u8, rec.detail) } },
            .blocked => blk: {
                const cause = std.meta.stringToEnum(BlockCause, rec.cause) orelse {
                    return .{ .failed = try r.gpa.dupe(
                        u8,
                        "workflow: unknown journaled check block cause",
                    ) };
                };
                break :blk .{ .done = .{ .blocked = .{
                    .cause = cause,
                    .detail = try r.gpa.dupe(u8, rec.detail),
                } } };
            },
        };
    }
};
