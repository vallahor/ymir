//! Scheduler calls and their answers survive in the project request and reply tables.
//! The bell only wakes the reader. A control call uses its request sequence as its reply key.
//! A cleanup_resolve call supplies its own key and takes a plain text answer.

const std = @import("std");
const Allocator = std.mem.Allocator;
const run_module = @import("run.zig");
const db_module = @import("db.zig");
const Bell = @import("bell.zig");
const Scheduler = @import("scheduler.zig");
const cleanup = @import("cleanup.zig");
const git_facts = @import("git_facts.zig");
const red_green = @import("red_green.zig");
const actor_module = @import("actor.zig");
const limits_module = @import("limits.zig");
const peer = @import("../policy/peer.zig");
const route_module = @import("route.zig");
const workflow_journal = @import("../workflow/journal.zig");
const coord_prompts = @import("../prompts/coordination.zig").requests;

const Run = run_module.Run;
const Db = db_module.Db;

/// The reserved host endpoint, not a model mail address.
pub const HOST = "host";
/// The bell name of the host's subagent scheduler, which serves the request rows. The app reads
/// its bell row: a running run whose scheduler has no live bell row shows as stopped.
pub const SCHEDULER_BELL = "scheduler";
/// Requests one serve call takes at most.
pub const SERVE_MAX: u32 = 64;

pub const Kind = enum {
    start,
    cancel,
    pause,
    @"resume",
    workflow_patch,
    /// The result of the open inline stage of workflow `id` (`deliver{}`).
    workflow_deliver,
    cleanup,
    report,
    model,
    housekeep,
    limit,
    rename,
    give,
    purge,
    peer_resolve,
    peer_projects,
    peer_sessions,
};

pub const Limit = struct {
    max: u32 = 0,
    plan: i64 = 0,
};
const housekeeping = @import("housekeeping.zig");
const lifetime = @import("lifetime.zig");
const ThinkingLevel = @import("../agent/thinking.zig").Level;

pub const MODEL_BYTES_MAX = 512;

pub fn valid_model(model: []const u8) bool {
    if (model.len > MODEL_BYTES_MAX) return false;
    const slash = std.mem.findScalar(u8, model, '/') orelse return false;
    if (slash == 0 or slash + 1 == model.len) return false;
    for (model) |byte| if (byte <= ' ' or byte == 127) return false;
    return true;
}

/// The ops of the `request` table that the scheduler serves.
pub const RowOp = enum { control, cleanup_resolve };

/// A person's decisions on a `cleanup_resolve` row.
const RESOLVE_HOWS = std.StaticStringMap(run_module.CleanupHow).initComptime(.{
    .{ "keep", .keep },
    .{ "discard", .discard },
    .{ "retry", .retry },
});

pub const CancelMode = Scheduler.CancelMode;

pub const Request = struct {
    kind: Kind,
    /// start: the run to admit (its id is set).
    run: ?Run = null,
    /// cancel, resume, give: the run id.
    id: []const u8 = "",
    /// give: the new parent run id.
    to: []const u8 = "",
    /// cancel: guarded (default), forced (requires non-empty reason), or internal (bypasses guard).
    cancel_mode: CancelMode = .guarded,
    /// resume: the text; cancel: the reason (empty: "cancelled by" the sender).
    text: []const u8 = "",
    /// cleanup: the decision on run `id`.
    how: ?run_module.CleanupHow = null,
    /// report: the status the sender's done{} gave.
    status: ?run_module.Report = null,
    /// report: the git facts of the sender's checkout; null: none were read.
    git: ?git_facts.GitFacts = null,
    red_green: ?red_green.Report = null,
    /// model: the new provider/id and effort; absent fields leave the run's picks alone.
    model: []const u8 = "",
    thinking: ?ThinkingLevel = null,
    /// rename: the new name of run `id`, in the standard form.
    name: []const u8 = "",
    housekeep: ?housekeeping.Delete = null,
    /// limit: the sender's tree runs at most `max` at once (0: back to Settings), bound to `plan`.
    limit: ?Limit = null,
    /// purge: count only, change nothing.
    dry: bool = true,
    /// peer_resolve / peer_sessions: optional project id or root path.
    project: []const u8 = "",
    /// workflow_deliver: the verb of the stage; `text` holds its result as JSON.
    verb: ?run_module.TaskKind = null,
    /// start (workflow): deduplication key scoped to the parent session; empty disables dedup.
    idempotency_key: []const u8 = "",
    /// start (workflow): revision policy (`latest` or `pinned`).
    source_revision: workflow_journal.SourceRevision = .latest,
    /// start (workflow): commit hash captured at enqueue time; empty triggers resolution.
    enqueued_commit: []const u8 = "",
};

/// Where an inline workflow stands after a start or a `deliver{}`.
pub const InlineReply = union(enum) {
    /// The next stage that the caller runs and ends with `deliver{}`.
    stage: Stage,
    /// The workflow ended; its result.
    done: []const u8,
    /// The workflow failed; its error.
    failed: []const u8,
    /// The workflow waits on a child or a timer; its end comes as mail.
    waiting,

    pub const Stage = struct {
        seq: u32,
        kind: run_module.TaskKind,
        task: []const u8,
    };
};

pub const Reply = struct {
    ok: bool,
    id: []const u8 = "",
    @"error": []const u8 = "",
    /// A resume (or the resume of a patch) waits for the cleanup check of the run: it goes
    /// when the check ends.
    held: bool = false,
    housekeep: ?HousekeepReply = null,
    peer_resolve: ?peer.ResolveResult = null,
    peer_projects: ?[]const peer.ProjectRow = null,
    peer_sessions: ?peer.SessionsResult = null,
    /// start of an inline_local workflow and workflow_deliver: the next stage or the end.
    inline_state: ?InlineReply = null,
};

/// The state of inline workflow `id` after a start or a delivered stage.
fn inline_state(
    scheduler: *Scheduler,
    arena: std.mem.Allocator,
    id: []const u8,
) std.mem.Allocator.Error!InlineReply {
    if (scheduler.actor.find(id)) |index| {
        const run = scheduler.actor.get(index);
        switch (run.state) {
            .done => return .{ .done = try arena.dupe(u8, run.result) },
            .failed, .cancelled, .died => return .{ .failed = try arena.dupe(u8, run.@"error") },
            .sleeping, .queued, .running => {},
        }
        const stage = scheduler.active_inline_stage(id) orelse return .waiting;
        return .{ .stage = .{
            .seq = stage.step_seq,
            .kind = stage.kind,
            .task = try arena.dupe(u8, stage.task),
        } };
    }
    const persisted = db_module.run_get(scheduler.db, arena, id) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    const run = persisted orelse return .{ .failed = coord_prompts.NO_SUCH_RUN };
    return switch (run.state) {
        .done => blk: {
            if (run.result.len > 0) break :blk .{ .done = run.result };
            const ans = db_module.run_answer(scheduler.db, arena, id) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            };
            break :blk .{ .done = ans orelse "" };
        },
        .failed, .cancelled, .died => .{ .failed = run.@"error" },
        .sleeping, .queued, .running => .waiting,
    };
}

pub const HousekeepReply = struct { text: []const u8, details_json: []const u8 = "" };

/// Null means the host holds the call until its delete or lookup job ends.
pub const Housekeeper = struct {
    context: *anyopaque,
    begin: *const fn (*anyopaque, Allocator, db_module.Mail, housekeeping.Delete) Scheduler.Error!?Reply,
    /// The project whose run folders a purge removes with the rows; null: the folders stay.
    folders: ?lifetime.Folders = null,
    /// Host-level peer resolution and discovery (`peer_resolve`, `peer_projects`, `peer_sessions`).
    peer: ?*const fn (*anyopaque, Allocator, db_module.Mail, Request) Scheduler.Error!?Reply = null,
    /// Optional multi-host ownership filter: when set, only matching request rows are claimed.
    owner_filter: ?db_module.RequestOwnerFilter = null,
};

/// The reply of a reply row's text. A stored row follows the rule of a stored file: an unknown
/// member, from a newer or older build, is ignored. Strings can point into `text`.
pub fn parse_reply(
    arena: std.mem.Allocator,
    text: []const u8,
) std.json.ParseError(std.json.Scanner)!Reply {
    return std.json.parseFromSliceLeaky(Reply, arena, text, .{ .ignore_unknown_fields = true });
}

/// Writes a request row and returns its sequence. Ring the scheduler after this returns.
pub fn send(
    db: Db,
    gpa: std.mem.Allocator,
    sender: []const u8,
    request: Request,
    now_ms: i64,
) db_module.Error!i64 {
    const text = try std.json.Stringify.valueAlloc(gpa, request, .{});
    defer gpa.free(text);
    try db_module.request_row_post(db, .{
        .seq = 0,
        .op = @tagName(RowOp.control),
        .sender = sender,
        .run = request.id,
        .body = text,
        .reply = "",
    }, now_ms);
    return db.last_insert_rowid();
}

/// Takes the open requests and answers each with a reply row. Returns how many it served.
pub fn serve(scheduler: *Scheduler) Scheduler.Error!u32 {
    return serve_with(scheduler, null);
}

pub fn serve_with(scheduler: *Scheduler, housekeeper: ?Housekeeper) Scheduler.Error!u32 {
    var arena_state: std.heap.ArenaAllocator = .init(scheduler.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const owner_filter = if (housekeeper) |hk| hk.owner_filter else null;
    const rows = try db_module.request_rows_take_owned(
        scheduler.db,
        arena,
        SERVE_MAX,
        owner_filter,
    );
    for (rows) |row| {
        const op = std.meta.stringToEnum(RowOp, row.op);
        if (op == .control) {
            const call: db_module.Mail = .{
                .event_kind = .call,
                .sender = row.sender,
                .id = row.seq,
                .text = row.body,
            };
            const maybe_reply = dispatch(scheduler, arena, call, housekeeper) catch |err| blk: {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                std.log.warn(
                    "subagents: request seq {d} from {s} failed: {t}",
                    .{ row.seq, row.sender, err },
                );
                const msg = arena.print("request failed: {t}", .{err}) catch "request failed";
                break :blk Reply{ .ok = false, .@"error" = msg };
            };
            if (maybe_reply) |reply| {
                answer(scheduler, arena, row.sender, row.seq, reply) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    std.log.warn(
                        "subagents: reply to seq {d} ({s}) failed: {t}",
                        .{ row.seq, row.sender, err },
                    );
                };
            }
            continue;
        }
        const why = if (op == .cleanup_resolve)
            handle_cleanup(scheduler, arena, row) catch |err| blk: {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                std.log.warn(
                    "subagents: cleanup_resolve seq {d} failed: {t}",
                    .{ row.seq, err },
                );
                break :blk arena.print("cleanup request failed: {t}", .{err}) catch
                    "cleanup request failed";
            }
        else
            try arena.print("unknown request {s}", .{row.op});
        if (row.reply.len == 0) continue;
        db_module.reply_row_put(scheduler.db, row.reply, if (why.len == 0)
            "ok"
        else
            why, scheduler.clock.wall_ms()) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            std.log.warn("subagents: cleanup reply {s} failed: {t}", .{ row.reply, err });
            continue;
        };
        if (scheduler.options.ring) |r| r.ring_fn(r.context, row.sender);
    }
    return @intCast(rows.len);
}

fn dispatch(
    scheduler: *Scheduler,
    arena: Allocator,
    mail: db_module.Mail,
    housekeeper: ?Housekeeper,
) Scheduler.Error!?Reply {
    const parsed = std.json.parseFromSliceLeaky(Request, arena, mail.text, .{
        .ignore_unknown_fields = true,
    }) catch return .{ .ok = false, .@"error" = "bad request" };
    if (parsed.kind == .purge) {
        const folders = if (housekeeper) |current| current.folders else null;
        return try purge(scheduler, arena, mail.sender, parsed.dry, folders);
    }
    if (parsed.kind == .peer_resolve or
        parsed.kind == .peer_projects or
        parsed.kind == .peer_sessions)
    {
        const current = housekeeper orelse return .{
            .ok = false,
            .@"error" = "peer discovery requires the host",
        };
        const handler = current.peer orelse return .{
            .ok = false,
            .@"error" = "peer discovery requires the host",
        };
        return handler(current.context, arena, mail, parsed);
    }
    if (parsed.kind != .housekeep) return try handle(scheduler, arena, mail.sender, parsed);
    const current = housekeeper orelse return .{
        .ok = false,
        .@"error" = "the delete could not look at the runs " ++
            "(the subagents' database does not open)",
    };
    const args = parsed.housekeep orelse return .{ .ok = false, .@"error" = "bad request" };
    return current.begin(current.context, arena, mail, args);
}

/// The maintenance of ended runs (`lifetime.run_maintenance`): a main session only, since it
/// removes the rows of every tree of the project.
fn purge(
    scheduler: *Scheduler,
    arena: Allocator,
    sender: []const u8,
    dry: bool,
    folders: ?lifetime.Folders,
) Scheduler.Error!Reply {
    if (!std.mem.startsWith(u8, sender, actor_module.SESSION_PREFIX)) return .{
        .ok = false,
        .@"error" = coord_prompts.PURGE_MAIN_ONLY,
    };
    const answered = try lifetime.run_maintenance(
        scheduler.db,
        arena,
        &scheduler.actor,
        folders,
        dry,
        scheduler.clock.wall_ms(),
    );
    return .{ .ok = true, .housekeep = .{
        .text = answered.text,
        .details_json = answered.details_json,
    } };
}

pub fn answer(
    scheduler: *Scheduler,
    arena: Allocator,
    sender: []const u8,
    call: i64,
    reply: Reply,
) Scheduler.Error!void {
    const has_extra = reply.held or
        reply.housekeep != null or
        reply.peer_resolve != null or
        reply.peer_projects != null or
        reply.peer_sessions != null or
        reply.inline_state != null;
    const text = if (has_extra)
        try std.json.Stringify.valueAlloc(arena, reply, .{ .emit_null_optional_fields = false })
    else
        try std.json.Stringify.valueAlloc(arena, .{
            .ok = reply.ok,
            .id = reply.id,
            .@"error" = reply.@"error",
        }, .{});
    try db_module.reply_row_put(
        scheduler.db,
        try db_module.control_key(arena, call),
        text,
        scheduler.clock.wall_ms(),
    );
    if (scheduler.options.ring) |r| r.ring_fn(r.context, sender);
}

/// One `request` row: "" when done, else why not.
fn handle_cleanup(
    scheduler: *Scheduler,
    arena: std.mem.Allocator,
    row: db_module.RequestRow,
) Scheduler.Error![]const u8 {
    const how = RESOLVE_HOWS.get(row.body) orelse return arena.print(
        coord_prompts.CLEANUP_UNKNOWN_HOW_FMT,
        .{row.body},
    );
    const index = scheduler.actor.find(row.run) orelse return arena.print(
        coord_prompts.NO_SUBAGENT_FMT,
        .{row.run},
    );
    cleanup.may_decide(
        scheduler.actor.get(index),
        row.sender,
        how,
    ) catch |err| return cleanup.refusal_text(err);
    scheduler.send(.{ .cleanup_decide = .{ .run = index, .how = how } }) catch |err|
        switch (err) {
            error.CleanupBusy => return Scheduler.CLEANUP_BUSY,
            else => |rest| return rest,
        };
    return "";
}

fn map_journal_error(err: workflow_journal.Error) Scheduler.Error {
    return switch (err) {
        error.VersionNewer, error.VersionOlder, error.ObjectMismatch => error.BadRow,
        else => |e| e,
    };
}

fn handle(
    scheduler: *Scheduler,
    arena: std.mem.Allocator,
    sender: []const u8,
    request: Request,
) Scheduler.Error!Reply {
    switch (request.kind) {
        .housekeep, .purge, .peer_resolve, .peer_projects, .peer_sessions => unreachable,
        .start => {
            const run = request.run orelse
                return .{ .ok = false, .@"error" = coord_prompts.START_NEEDS_RUN };
            if (run.id.len == 0)
                return .{ .ok = false, .@"error" = coord_prompts.START_NEEDS_RUN_ID };
            if (run.role == .workflow) {
                workflow_journal.ensure(scheduler.db) catch |err|
                    return map_journal_error(err);
                if (request.idempotency_key.len > 0) {
                    const existing = workflow_journal.lookup_idempotency_key(
                        scheduler.db,
                        arena,
                        run.parent,
                        request.idempotency_key,
                    ) catch |err| return map_journal_error(err);
                    if (existing) |found| {
                        if (run.exec_mode == .inline_local) return .{
                            .ok = true,
                            .id = found.run,
                            .inline_state = try inline_state(scheduler, arena, found.run),
                        };
                        return .{ .ok = true, .id = found.run };
                    }
                }
            }
            if (scheduler.actor.find(run.id) != null)
                return .{ .ok = false, .@"error" = coord_prompts.RUN_ID_IN_USE };
            // C21: a workflow that fails its dry run starts nothing and creates no run.
            if (run.role == .workflow) {
                if (try scheduler.dry_run_workflow(
                    arena,
                    run.id,
                    run.workflow_code,
                    run.workflow_args,
                    run.exec_mode,
                )) |why| return .{
                    .ok = false,
                    .@"error" = try route_module.text(arena, .workflow_dry_run, .{ .detail = why }),
                };
                const enqueued_commit = if (request.enqueued_commit.len > 0)
                    request.enqueued_commit
                else
                    try scheduler.resolve_workflow_revision(arena, run.cwd);
                const owned = try run.clone(scheduler.gpa);
                const started = scheduler.start_workflow(arena, owned, .{
                    .idempotency_key = request.idempotency_key,
                    .source_revision = request.source_revision,
                    .enqueued_commit = enqueued_commit,
                }) catch |err| switch (err) {
                    error.LimitRefused => return .{
                        .ok = false,
                        .@"error" = try arena.dupe(u8, scheduler.refused()),
                    },
                    else => |e| return e,
                };
                const run_id = switch (started) {
                    .started => run.id,
                    .existing => |ex_id| ex_id,
                };
                if (run.exec_mode == .inline_local) return .{
                    .ok = true,
                    .id = run_id,
                    .inline_state = try inline_state(scheduler, arena, run_id),
                };
                return .{ .ok = true, .id = run_id };
            }
            const owned = try run.clone(scheduler.gpa);
            _ = scheduler.start(owned) catch |err| switch (err) {
                error.LimitRefused => return .{
                    .ok = false,
                    .@"error" = try arena.dupe(u8, scheduler.refused()),
                },
                else => |e| return e,
            };
            return .{ .ok = true, .id = run.id };
        },
        .workflow_deliver => {
            const verb = request.verb orelse return .{
                .ok = false,
                .@"error" = coord_prompts.DELIVER_VERB_REQUIRED,
            };
            var delivered = scheduler.deliver_inline_stage(
                request.id,
                sender,
                verb,
                .{ .done = request.text },
                scheduler.clock.wall_ms(),
            ) catch |err| return .{ .ok = false, .@"error" = switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NotFound, error.NotOwner => coord_prompts.DELIVER_NO_SUCH_WORKFLOW,
                error.WorkflowNotLive => coord_prompts.DELIVER_WORKFLOW_ENDED,
                error.NoOpenStage, error.NotRunning => coord_prompts.DELIVER_NO_OPEN_STAGE,
                error.VerbMismatch => coord_prompts.DELIVER_VERB_MISMATCH,
                else => try arena.print(coord_prompts.DELIVER_SAVE_FAILED_FMT, .{err}),
            } };
            delivered.deinit(scheduler.gpa);
            return .{
                .ok = true,
                .id = request.id,
                .inline_state = try inline_state(scheduler, arena, request.id),
            };
        },
        .cancel, .pause, .@"resume" => {
            // A live row that no entry holds is adopted first, not refused.
            // A plain run id resumes from any session: a later session revives lost or held work.
            // Only a workflow run, found by id or by name, needs a sender that commands it.
            const person = std.mem.eql(u8, sender, cleanup.PERSON);
            const found = if (request.kind == .@"resume") blk: {
                if (try scheduler.find_for_resume(request.id)) |idx| {
                    if (scheduler.actor.get(idx).role != .workflow) break :blk idx;
                    if (person or try scheduler.commands(arena, sender, request.id)) break :blk idx;
                    break :blk null;
                }
                break :blk try scheduler.find_workflow_ref(arena, sender, request.id);
            } else try scheduler.find_or_adopt(request.id);
            const index = found orelse
                return .{ .ok = false, .@"error" = coord_prompts.NO_SUCH_RUN };
            switch (request.kind) {
                .cancel => {
                    const guard = try scheduler.check_cancel_guard(
                        arena,
                        index,
                        request.cancel_mode,
                        request.text,
                    );
                    if (guard.refusal.len > 0) {
                        return .{ .ok = false, .@"error" = guard.refusal };
                    }
                    if (guard.tip.len > 0) {
                        try scheduler.actor.get(index).set(scheduler.gpa, "wt_tip", guard.tip);
                    }
                    const reason = if (guard.reason.len != 0)
                        guard.reason
                    else if (request.text.len != 0)
                        request.text
                    else
                        try arena.print(coord_prompts.CANCELLED_BY_FMT, .{sender});
                    try scheduler.send(.{ .cancel = .{ .run = index, .reason = reason } });
                },
                .pause => try scheduler.send(.{ .pause = .{
                    .run = index,
                    .reason = request.text,
                    .cause = .manual,
                } }),
                .@"resume" => {
                    if (scheduler.actor.get(index).role == .workflow) {
                        try scheduler.wake_host_paused_descendants(index);
                    }
                    if (!person) {
                        try scheduler.reparent_if_parent_ended(arena, index, sender);
                    }
                    scheduler.send(.{ .@"resume" = .{
                        .run = index,
                        .text = request.text,
                    } }) catch |err| switch (err) {
                        error.CleanupBusy => return .{
                            .ok = false,
                            .@"error" = Scheduler.CLEANUP_BUSY,
                        },
                        else => |rest| return rest,
                    };
                },
                else => unreachable,
            }
            const resolved_id = try arena.dupe(u8, scheduler.actor.get(index).id);
            const held = request.kind == .@"resume" and scheduler.resume_waits(index);
            return .{ .ok = true, .id = resolved_id, .held = held };
        },
        .workflow_patch => {
            const person = std.mem.eql(u8, sender, cleanup.PERSON);
            const index = (try scheduler.find_workflow_ref(arena, sender, request.id)) orelse
                return .{ .ok = false, .@"error" = coord_prompts.NO_SUCH_RUN };
            if (!person and !try scheduler.commands(arena, sender, scheduler.actor.get(index).id)) {
                return .{ .ok = false, .@"error" = coord_prompts.NO_SUCH_RUN };
            }
            if (request.text.len == 0) {
                return .{
                    .ok = false,
                    .@"error" = coord_prompts.WORKFLOW_PATCH_EMPTY_CODE,
                };
            }
            if (request.text.len > run_module.WORKFLOW_CODE_MAX) {
                return .{ .ok = false, .@"error" = coord_prompts.WORKFLOW_PATCH_CODE_CAP };
            }
            const resolved_id = try arena.dupe(u8, scheduler.actor.get(index).id);
            return switch (try scheduler.patch_workflow(arena, index, request.text)) {
                .resumed => .{ .ok = true, .id = resolved_id },
                .held => .{ .ok = true, .id = resolved_id, .held = true },
                .refused => |why| .{ .ok = false, .@"error" = why },
                .save_failed => |err| .{ .ok = false, .@"error" = try arena.print(
                    coord_prompts.WORKFLOW_PATCH_SAVE_FAILED_FMT,
                    .{err},
                ) },
                .resume_failed => |err| .{ .ok = false, .@"error" = try arena.print(
                    coord_prompts.WORKFLOW_PATCH_RESUME_FAILED_FMT,
                    .{ err, resolved_id },
                ) },
            };
        },
        .model => {
            if (request.model.len > 0) {
                if (!valid_model(request.model))
                    return .{ .ok = false, .@"error" = coord_prompts.BAD_MODEL };
            } else if (request.thinking == null) {
                return .{ .ok = false, .@"error" = coord_prompts.MODEL_OR_EFFORT_REQUIRED };
            }
            const why = try scheduler.change_model(arena, sender, request.id, .{
                .model = request.model,
                .thinking = request.thinking,
            });
            if (why.len > 0) return .{ .ok = false, .@"error" = why };
            return .{ .ok = true, .id = request.id };
        },
        .rename => {
            if (request.name.len == 0)
                return .{ .ok = false, .@"error" = coord_prompts.RENAME_NEEDS_NAME };
            const why = try scheduler.rename(arena, sender, request.id, request.name);
            if (why.len > 0) return .{ .ok = false, .@"error" = why };
            return .{ .ok = true, .id = request.id };
        },
        .give => {
            const why = try scheduler.give(arena, sender, request.id, request.to);
            if (why.len > 0) return .{ .ok = false, .@"error" = why };
            return .{ .ok = true, .id = request.id };
        },
        .cleanup => {
            const how = request.how orelse return .{
                .ok = false,
                .@"error" = coord_prompts.CLEANUP_NEEDS_HOW,
            };
            const index = scheduler.actor.find(request.id) orelse return .{
                .ok = false,
                .@"error" = coord_prompts.NO_SUCH_RUN,
            };
            cleanup.may_decide(
                scheduler.actor.get(index),
                sender,
                how,
            ) catch |err| return .{ .ok = false, .@"error" = cleanup.refusal_text(err) };
            scheduler.send(.{ .cleanup_decide = .{ .run = index, .how = how } }) catch |err|
                switch (err) {
                    error.CleanupBusy => return .{ .ok = false, .@"error" = Scheduler.CLEANUP_BUSY },
                    else => |rest| return rest,
                };
            return .{ .ok = true, .id = request.id };
        },
        // A run reports for itself only: the sender is the run.
        .report => {
            const status = request.status orelse return .{
                .ok = false,
                .@"error" = coord_prompts.REPORT_NEEDS_STATUS,
            };
            const index = scheduler.actor.find(sender) orelse return .{
                .ok = false,
                .@"error" = coord_prompts.NO_SUCH_RUN,
            };
            const git = if (request.git) |facts|
                try std.json.Stringify.valueAlloc(arena, facts, .{})
            else
                "";
            try scheduler.send(.{ .report = .{
                .run = index,
                .status = status,
                .git = git,
                .red_green = if (request.red_green) |report|
                    try std.json.Stringify.valueAlloc(arena, report, .{})
                else
                    "",
            } });
            return .{ .ok = true, .id = sender };
        },
        .limit => {
            const lim = request.limit orelse return .{
                .ok = false,
                .@"error" = coord_prompts.BAD_LIMIT_REQUEST,
            };
            // Only a main session: a subagent must not undo the raise the user allowed its tree.
            if (!std.mem.startsWith(u8, sender, actor_module.SESSION_PREFIX)) return .{
                .ok = false,
                .@"error" = coord_prompts.LIMIT_MAIN_ONLY,
            };
            const root = try limits_module.tree_root(scheduler.db, arena, sender);
            const now = scheduler.clock.wall_ms();
            limits_module.tree_set(scheduler.db, arena, root, lim.max, lim.plan, now) catch |err|
                switch (err) {
                    error.Constraint => return .{
                        .ok = false,
                        .@"error" = coord_prompts.TOO_MANY_TREE_LIMITS,
                    },
                    else => |e| return e,
                };
            db_module.event_add(scheduler.db, now, "", .limit, root) catch |err|
                std.log.warn("subagents: the limit event of {s} was not written: {t}", .{
                    root,
                    err,
                });
            try scheduler.refresh_limits();
            return .{ .ok = true };
        },
    }
}

const ReplyWait = struct {
    db: Db,
    gpa: std.mem.Allocator,
    call_id: i64,

    fn found(wait: *const ReplyWait) db_module.Error!?db_module.Mail {
        return db_module.reply_take(wait.db, wait.gpa, wait.call_id);
    }
};

/// Waits under the bell for the reply to call `call_id`; null after `timeout_ms`.
pub fn await_reply(
    db: Db,
    gpa: std.mem.Allocator,
    io: std.Io,
    bell: *Bell,
    call_id: i64,
    timeout_ms: i64,
) db_module.Error!?db_module.Mail {
    const wait: ReplyWait = .{ .db = db, .gpa = gpa, .call_id = call_id };
    return Bell.await_row(
        db_module.Mail,
        db_module.Error,
        *const ReplyWait,
        io,
        bell,
        timeout_ms,
        &wait,
        ReplyWait.found,
    );
}

const testing = std.testing;
const clock_module = @import("../clock.zig");

const NoRunners = struct {
    fn spawn(_: *anyopaque, _: *const Run) void {}
    fn kill(_: *anyopaque, _: *const Run) void {}
    fn begin(_: *anyopaque, _: u32, _: *const Run) void {}
};

test "subagents requests: a reply row with an unknown member still reads" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const reply = try parse_reply(
        arena.allocator(),
        "{\"ok\":true,\"id\":\"yw_1\",\"error\":\"\",\"later\":1}",
    );
    try testing.expect(reply.ok);
    try testing.expectEqualStrings("yw_1", reply.id);
}

/// Writes a live row of `id` that no scheduler entry holds.
fn live_row(db: Db, id: []const u8, state: run_module.State) !void {
    var run: Run = .{ .state = state, .created_ms = 1 };
    defer run.deinit(testing.allocator);
    try run.set(testing.allocator, "id", id);
    try run.set(testing.allocator, "parent", "yw_p");
    try run.set(testing.allocator, "task", "do");
    if (state == .sleeping) run.wait_kind = .message;
    try db_module.run_put(db, testing.allocator, &run, "", null);
}

test "subagents requests: a cancel or a resume of a live row that no entry holds adopts it first" {
    const gpa = testing.allocator;
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake: clock_module.FakeClock = .{ .wall = 5 };
    var context: u8 = 0;
    var s: Scheduler = .init(gpa, t.db, fake.clock(), .{
        .runners = .{ .context = &context, .vtable = &.{
            .spawn = NoRunners.spawn,
            .kill = NoRunners.kill,
        } },
        .preparer = .{ .context = &context, .begin_fn = NoRunners.begin },
    });
    defer s.deinit();
    try live_row(t.db, "yw_c", .queued);
    const cancel = try send(t.db, gpa, "yw_p", .{ .kind = .cancel, .id = "yw_c" }, 1);
    try testing.expectEqual(@as(u32, 1), try serve(&s));
    var cancelled = (try db_module.reply_take(t.db, gpa, cancel)).?;
    defer cancelled.deinit(gpa);
    try testing.expectEqualStrings("{\"ok\":true,\"id\":\"yw_c\",\"error\":\"\"}", cancelled.text);
    try testing.expectEqual(run_module.State.cancelled, s.actor.get(s.actor.find("yw_c").?).state);
    try live_row(t.db, "yw_s", .sleeping);
    const resumed = try send(
        t.db,
        gpa,
        "yw_p",
        .{ .kind = .@"resume", .id = "yw_s", .text = "go on" },
        2,
    );
    try testing.expectEqual(@as(u32, 1), try serve(&s));
    var reply = (try db_module.reply_take(t.db, gpa, resumed)).?;
    defer reply.deinit(gpa);
    try testing.expectEqualStrings("{\"ok\":true,\"id\":\"yw_s\",\"error\":\"\"}", reply.text);
    try testing.expectEqual(run_module.State.running, s.actor.get(s.actor.find("yw_s").?).state);
}

test "subagents requests: a later session resumes an ended plain run of an earlier session" {
    const gpa = testing.allocator;
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake: clock_module.FakeClock = .{ .wall = 5 };
    var context: u8 = 0;
    var s: Scheduler = .init(gpa, t.db, fake.clock(), .{
        .runners = .{ .context = &context, .vtable = &.{
            .spawn = NoRunners.spawn,
            .kill = NoRunners.kill,
        } },
        .preparer = .{ .context = &context, .begin_fn = NoRunners.begin },
    });
    defer s.deinit();
    const ended: Run = .{
        .id = "yw_old",
        .parent = "sup:s_old",
        .state = .failed,
        .@"error" = "network error",
        .ended_ms = 3,
        .task = "do",
    };
    try db_module.run_put(t.db, gpa, &ended, "s_old", null);
    const resumed = try send(
        t.db,
        gpa,
        "sup:s_new",
        .{ .kind = .@"resume", .id = "yw_old", .text = "go on" },
        1,
    );
    try testing.expectEqual(@as(u32, 1), try serve(&s));
    var reply = (try db_module.reply_take(t.db, gpa, resumed)).?;
    defer reply.deinit(gpa);
    try testing.expectEqualStrings("{\"ok\":true,\"id\":\"yw_old\",\"error\":\"\"}", reply.text);
    try testing.expectEqual(run_module.State.running, s.actor.get(s.actor.find("yw_old").?).state);
}

// reference: src/subagent_host/set_model_test.odin:90
test "subagent model change: scheduler rejects another session and keeps the run" {
    const gpa = testing.allocator;
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var fake: clock_module.FakeClock = .{ .wall = 5 };
    var context: u8 = 0;
    var scheduler: Scheduler = .init(gpa, t.db, fake.clock(), .{
        .runners = .{ .context = &context, .vtable = &.{
            .spawn = NoRunners.spawn,
            .kill = NoRunners.kill,
        } },
        .preparer = .{ .context = &context, .begin_fn = NoRunners.begin },
    });
    defer scheduler.deinit();
    const subagent: Run = .{
        .id = "yw_1",
        .parent = "sup:s_1",
        .state = .running,
        .model = "fake/old",
    };
    try scheduler.actor.entries.ensureUnusedCapacity(gpa, 1);
    scheduler.actor.entries.appendAssumeCapacity(.{ .run = try subagent.clone(gpa) });
    try db_module.run_put(t.db, gpa, &subagent, "s_1", "keep this answer");
    const pick =
        "{\"kind\":\"model\",\"id\":\"yw_1\",\"model\":\"fake/new\",\"thinking\":\"high\"}";
    const refused = (try dispatch(&scheduler, arena, .{
        .event_kind = .call,
        .sender = "sup:s_2",
        .text = pick,
    }, null)) orelse return error.NoReply;
    try testing.expect(!refused.ok);
    try testing.expectEqualStrings("fake/old", scheduler.actor.get(0).model);
    const accepted = (try dispatch(&scheduler, arena, .{
        .event_kind = .call,
        .sender = "sup:s_1",
        .text = pick,
    }, null)) orelse return error.NoReply;
    try testing.expect(accepted.ok);
    const rows = try db_module.run_load(t.db, arena, false);
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqualStrings("fake/new", rows[0].model);
    try testing.expectEqual(.high, rows[0].thinking);
    try testing.expectEqual(.start_subagent, rows[0].thinking_from);
    try testing.expectEqual(.running, rows[0].state);
    try testing.expectEqualStrings("sup:s_1", rows[0].parent);
    try testing.expectEqualStrings("keep this answer", (try db_module.run_answer(
        t.db,
        arena,
        "yw_1",
    )).?);
}
test "subagent model change: rejects empty model without thinking" {
    const gpa = testing.allocator;
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var fake: clock_module.FakeClock = .{ .wall = 5 };
    var context: u8 = 0;
    var scheduler: Scheduler = .init(gpa, t.db, fake.clock(), .{
        .runners = .{ .context = &context, .vtable = &.{
            .spawn = NoRunners.spawn,
            .kill = NoRunners.kill,
        } },
        .preparer = .{ .context = &context, .begin_fn = NoRunners.begin },
    });
    defer scheduler.deinit();
    const subagent: Run = .{
        .id = "yw_1",
        .parent = "sup:s_1",
        .state = .running,
        .model = "fake/old",
    };
    try scheduler.actor.entries.ensureUnusedCapacity(gpa, 1);
    scheduler.actor.entries.appendAssumeCapacity(.{ .run = try subagent.clone(gpa) });
    const refused = (try dispatch(&scheduler, arena, .{
        .event_kind = .call,
        .sender = "sup:s_1",
        .text = "{\"kind\":\"model\",\"id\":\"yw_1\"}",
    }, null)) orelse return error.NoReply;
    try testing.expect(!refused.ok);
    try testing.expectEqualStrings("give model, effort or both", refused.@"error");
    try testing.expectEqualStrings("fake/old", scheduler.actor.get(0).model);
}

test "subagent start: a rename request renames the run of its parent only" {
    const gpa = testing.allocator;
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var fake: clock_module.FakeClock = .{ .wall = 5 };
    var context: u8 = 0;
    var scheduler: Scheduler = .init(gpa, t.db, fake.clock(), .{
        .runners = .{ .context = &context, .vtable = &.{
            .spawn = NoRunners.spawn,
            .kill = NoRunners.kill,
        } },
        .preparer = .{ .context = &context, .begin_fn = NoRunners.begin },
    });
    defer scheduler.deinit();
    const subagent: Run = .{
        .id = "yw_1",
        .parent = "sup:s_1",
        .name = "Unnamed subagent",
        .state = .running,
    };
    try scheduler.actor.entries.ensureUnusedCapacity(gpa, 1);
    scheduler.actor.entries.appendAssumeCapacity(.{ .run = try subagent.clone(gpa) });
    try db_module.run_put(t.db, gpa, &subagent, "s_1", null);
    const rename = "{\"kind\":\"rename\",\"id\":\"yw_1\",\"name\":\"fix parser\"}";
    const refused = (try dispatch(&scheduler, arena, .{
        .event_kind = .call,
        .sender = "sup:s_2",
        .text = rename,
    }, null)) orelse return error.NoReply;
    try testing.expect(!refused.ok);
    try testing.expectEqualStrings(
        "only the parent or a orchestrator of the subagent can rename it",
        refused.@"error",
    );
    try testing.expectEqualStrings("Unnamed subagent", scheduler.actor.get(0).name);
    const accepted = (try dispatch(&scheduler, arena, .{
        .event_kind = .call,
        .sender = "sup:s_1",
        .text = rename,
    }, null)) orelse return error.NoReply;
    try testing.expect(accepted.ok);
    try testing.expectEqualStrings("fix parser", scheduler.actor.get(0).name);
    const rows = try db_module.run_load(t.db, arena, false);
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqualStrings("fix parser", rows[0].name);
    try testing.expectEqual(.running, rows[0].state);
}

test "subagents requests: a start request survives until served and gets a reply row" {
    const gpa = testing.allocator;
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake: clock_module.FakeClock = .{ .wall = 5 };
    var context: u8 = 0;
    var run: Run = .{};
    defer run.deinit(gpa);
    try run.set(gpa, "id", "yw_new");
    try run.set(gpa, "parent", "yw_p");
    try run.set(gpa, "task", "do");
    const call = try send(t.db, gpa, "yw_p", .{ .kind = .start, .run = run }, 1);
    const bad = try send(t.db, gpa, "yw_p", .{ .kind = .cancel, .id = "yw_none" }, 2);
    // Nothing answers until the scheduler serves: a delivered request is not an answer.
    try testing.expectEqual(@as(?db_module.Mail, null), try db_module.reply_take(t.db, gpa, call));
    var s: Scheduler = .init(gpa, t.db, fake.clock(), .{
        .runners = .{ .context = &context, .vtable = &.{
            .spawn = NoRunners.spawn,
            .kill = NoRunners.kill,
        } },
        .preparer = .{ .context = &context, .begin_fn = NoRunners.begin },
    });
    defer s.deinit();
    try testing.expectEqual(@as(u32, 2), try serve(&s));
    try testing.expectEqual(run_module.State.running, s.actor.get(s.actor.find("yw_new").?).state);
    var reply = (try db_module.reply_take(t.db, gpa, call)).?;
    defer reply.deinit(gpa);
    try testing.expectEqualStrings("{\"ok\":true,\"id\":\"yw_new\",\"error\":\"\"}", reply.text);
    var refused = (try db_module.reply_take(t.db, gpa, bad)).?;
    defer refused.deinit(gpa);
    try testing.expect(std.mem.find(u8, refused.text, "no such run") != null);
    try testing.expectEqual(@as(u32, 0), try serve(&s));

    // The run's done{} sets its report; a sender that is no run reports nothing.
    const reported = try send(t.db, gpa, "yw_new", .{ .kind = .report, .status = .issues }, 3);
    const stranger = try send(t.db, gpa, "yw_none", .{ .kind = .report, .status = .pass }, 4);
    try testing.expectEqual(@as(u32, 2), try serve(&s));
    try testing.expectEqual(run_module.Report.issues, s.actor.get(s.actor.find("yw_new").?).report);
    var taken = (try db_module.reply_take(t.db, gpa, reported)).?;
    defer taken.deinit(gpa);
    try testing.expectEqualStrings("{\"ok\":true,\"id\":\"yw_new\",\"error\":\"\"}", taken.text);
    var unknown = (try db_module.reply_take(t.db, gpa, stranger)).?;
    defer unknown.deinit(gpa);
    try testing.expect(std.mem.find(u8, unknown.text, "no such run") != null);
}

test "subagents requests: limit sets tree slots, unblocks queued runs and refuses subagents" {
    const gpa = testing.allocator;
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake: clock_module.FakeClock = .{ .wall = 5 };
    var context: u8 = 0;
    try limits_module.write(t.db, .{ .global = 1, .session = 1 });
    var s: Scheduler = .init(gpa, t.db, fake.clock(), .{
        .runners = .{ .context = &context, .vtable = &.{
            .spawn = NoRunners.spawn,
            .kill = NoRunners.kill,
        } },
        .preparer = .{ .context = &context, .begin_fn = NoRunners.begin },
    });
    defer s.deinit();

    var r1: Run = .{};
    defer r1.deinit(gpa);
    try r1.set(gpa, "id", "yw_1");
    try r1.set(gpa, "parent", "sup:s1");
    try r1.set(gpa, "task", "first");
    var r2: Run = .{};
    defer r2.deinit(gpa);
    try r2.set(gpa, "id", "yw_2");
    try r2.set(gpa, "parent", "sup:s1");
    try r2.set(gpa, "task", "second");
    _ = try send(t.db, gpa, "sup:s1", .{ .kind = .start, .run = r1 }, 1);
    _ = try send(t.db, gpa, "sup:s1", .{ .kind = .start, .run = r2 }, 2);
    try testing.expectEqual(@as(u32, 2), try serve(&s));
    try testing.expectEqual(run_module.State.running, s.actor.get(s.actor.find("yw_1").?).state);
    try testing.expectEqual(run_module.State.queued, s.actor.get(s.actor.find("yw_2").?).state);

    // A subagent sender is refused by the scheduler.
    const denied = try send(t.db, gpa, "yw_1", .{
        .kind = .limit,
        .limit = .{ .max = 2, .plan = 0 },
    }, 3);
    try testing.expectEqual(@as(u32, 1), try serve(&s));
    var denied_reply = (try db_module.reply_take(t.db, gpa, denied)).?;
    defer denied_reply.deinit(gpa);
    try testing.expect(std.mem.find(
        u8,
        denied_reply.text,
        "only the main session sets its tree's limit",
    ) != null);
    try testing.expectEqual(run_module.State.queued, s.actor.get(s.actor.find("yw_2").?).state);

    // The main session raises the tree limit to 2: the queued run starts right away.
    const raised = try send(t.db, gpa, "sup:s1", .{
        .kind = .limit,
        .limit = .{ .max = 2, .plan = 0 },
    }, 4);
    try testing.expectEqual(@as(u32, 1), try serve(&s));
    var raised_reply = (try db_module.reply_take(t.db, gpa, raised)).?;
    defer raised_reply.deinit(gpa);
    try testing.expectEqualStrings("{\"ok\":true,\"id\":\"\",\"error\":\"\"}", raised_reply.text);
    try testing.expectEqual(run_module.State.running, s.actor.get(s.actor.find("yw_2").?).state);
}

// no reference test: subagent lifetime is new (user decision 2026-12-04, lesson 194)
test "subagents requests: purge counts by default, removes with dry=false and refuses subagents" {
    const gpa = testing.allocator;
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake: clock_module.FakeClock = .{ .wall = 31 * std.time.ms_per_day };
    var context: u8 = 0;
    var s: Scheduler = .init(gpa, t.db, fake.clock(), .{
        .runners = .{ .context = &context, .vtable = &.{
            .spawn = NoRunners.spawn,
            .kill = NoRunners.kill,
        } },
        .preparer = .{ .context = &context, .begin_fn = NoRunners.begin },
    });
    defer s.deinit();
    try t.db.exec("INSERT INTO run (id, parent, state, created, ended, data) VALUES " ++
        "('yw_old', 'sup:s1', 'done', 1, 2, '{\"id\":\"yw_old\"}')");
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const denied = try send(t.db, gpa, "yw_1", .{ .kind = .purge, .dry = false }, 1);
    const counted = try send(t.db, gpa, "sup:s1", .{ .kind = .purge }, 2);
    try testing.expectEqual(@as(u32, 2), try serve(&s));
    var denied_reply = (try db_module.reply_take(t.db, gpa, denied)).?;
    defer denied_reply.deinit(gpa);
    try testing.expectEqualStrings(
        "{\"ok\":false,\"id\":\"\",\"error\":\"only the main session runs the purge\"}",
        denied_reply.text,
    );
    var counted_reply = (try db_module.reply_take(t.db, gpa, counted)).?;
    defer counted_reply.deinit(gpa);
    const dry = try parse_reply(arena, counted_reply.text);
    try testing.expect(dry.ok);
    try testing.expectEqualStrings("dry run, nothing removed: 1 run would go, 0 would keep " ++
        "only their cleanup data (run row, mail, run folder).\nrows: run 1.\n" ++
        "run folders: 0 would go, 0 server files (0 bytes) would go; other files stay.\n" ++
        "subagent.cleanup{ids={...}, dry=false} removes them.", dry.housekeep.?.text);
    try testing.expectEqual(1, try run_rows(t.db, "yw_old"));

    const removed = try send(t.db, gpa, "sup:s1", .{ .kind = .purge, .dry = false }, 3);
    try testing.expectEqual(@as(u32, 1), try serve(&s));
    var removed_reply = (try db_module.reply_take(t.db, gpa, removed)).?;
    defer removed_reply.deinit(gpa);
    const real = try parse_reply(arena, removed_reply.text);
    try testing.expect(real.ok);
    try testing.expectEqualStrings("1 run removed, 0 kept only their cleanup data " ++
        "(run row, mail, run folder).\nrows: run 1.\nrun folders: 0 removed, " ++
        "0 server files (0 bytes) removed; other files stay.", real.housekeep.?.text);
    try testing.expectEqual(0, try run_rows(t.db, "yw_old"));
}

test "subagent model change: refuses credential slot label as provider" {
    const gpa = testing.allocator;
    const io = testing.io;
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    const credential_pool = @import("../providers/credential_pool.zig");
    const db_path = try credential_pool.pool_path(arena, root);
    var pool = try credential_pool.CredentialPool.open(db_path);
    defer pool.deinit();
    try pool.upsert_slot(.{
        .id = "claude1",
        .provider = "anthropic",
        .kind = .oauth_sub,
        .secret_ref = "sk-ant-oat01-fake-1",
    });

    var fake: clock_module.FakeClock = .{ .wall = 5 };
    var context: u8 = 0;
    var scheduler: Scheduler = .init(gpa, t.db, fake.clock(), .{
        .runners = .{ .context = &context, .vtable = &.{
            .spawn = NoRunners.spawn,
            .kill = NoRunners.kill,
        } },
        .preparer = .{ .context = &context, .begin_fn = NoRunners.begin },
        .state_root = root,
    });
    defer scheduler.deinit();
    const subagent: Run = .{
        .id = "yw_1",
        .parent = "sup:s_1",
        .state = .running,
        .model = "claude-subscription/claude-opus-5-5",
    };
    try scheduler.actor.entries.ensureUnusedCapacity(gpa, 1);
    scheduler.actor.entries.appendAssumeCapacity(.{ .run = try subagent.clone(gpa) });
    try db_module.run_put(t.db, gpa, &subagent, "s_1", null);

    const pick =
        "{\"kind\":\"model\",\"id\":\"yw_1\",\"model\":\"claude1/claude-opus-5-5\"," ++
        "\"thinking\":\"medium\"}";
    const refused = (try dispatch(&scheduler, arena, .{
        .event_kind = .call,
        .sender = "sup:s_1",
        .text = pick,
    }, null)) orelse return error.NoReply;
    try testing.expect(!refused.ok);
    try testing.expectEqualStrings(
        "\"claude1\" is a credential slot label, not a provider; " ++
            "use claude-subscription/claude-opus-5-5",
        refused.@"error",
    );
    try testing.expectEqualStrings(
        "claude-subscription/claude-opus-5-5",
        scheduler.actor.get(0).model,
    );
}

test "subagents requests: pause sleeps a parent with its WIP and keeps 2 live children" {
    const gpa = testing.allocator;
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake: clock_module.FakeClock = .{};
    var context: u8 = 0;
    var s: Scheduler = .init(gpa, t.db, fake.clock(), .{
        .runners = .{ .context = &context, .vtable = &.{
            .spawn = NoRunners.spawn,
            .kill = NoRunners.kill,
        } },
        .preparer = .{ .context = &context, .begin_fn = NoRunners.begin },
    });
    defer s.deinit();

    var p_run: Run = .{};
    try p_run.set(gpa, "id", "yw_p");
    try p_run.set(gpa, "parent", "sup:s1");
    try p_run.set(gpa, "wt_path", "/w/yw_p");
    try p_run.set(gpa, "wt_branch", "ymir/yw_p");
    const p = try s.start(p_run);

    var c1_run: Run = .{};
    try c1_run.set(gpa, "id", "yw_c1");
    try c1_run.set(gpa, "parent", "yw_p");
    try c1_run.set(gpa, "wt_path", "/w/yw_c1");
    try c1_run.set(gpa, "wt_branch", "ymir/yw_c1");
    const c1 = try s.start(c1_run);

    var c2_run: Run = .{};
    try c2_run.set(gpa, "id", "yw_c2");
    try c2_run.set(gpa, "parent", "yw_p");
    try c2_run.set(gpa, "wt_path", "/w/yw_c2");
    try c2_run.set(gpa, "wt_branch", "ymir/yw_c2");
    const c2 = try s.start(c2_run);

    const call_id = try send(t.db, gpa, "sup:s1", .{
        .kind = .pause,
        .id = "yw_p",
        .text = "slot pause",
    }, 1);
    try testing.expectEqual(@as(u32, 1), try serve(&s));
    var reply_row = (try db_module.reply_take(t.db, gpa, call_id)).?;
    defer reply_row.deinit(gpa);
    try testing.expectEqualStrings("{\"ok\":true,\"id\":\"yw_p\",\"error\":\"\"}", reply_row.text);

    try testing.expectEqual(run_module.State.sleeping, s.actor.get(p).state);
    try testing.expectEqual(run_module.WaitKind.paused, s.actor.get(p).wait_kind);
    try testing.expectEqualStrings("slot pause", s.actor.get(p).@"error");
    try testing.expectEqual(run_module.Cleanup.none, s.actor.get(p).cleanup);
    try testing.expectEqualStrings("ymir/yw_p", s.actor.get(p).wt_branch);
    try testing.expectEqual(run_module.State.running, s.actor.get(c1).state);
    try testing.expectEqual(run_module.State.running, s.actor.get(c2).state);
    try testing.expectEqualStrings("ymir/yw_c1", s.actor.get(c1).wt_branch);
    try testing.expectEqualStrings("ymir/yw_c2", s.actor.get(c2).wt_branch);

    const resume_id = try send(t.db, gpa, "sup:s1", .{
        .kind = .@"resume",
        .id = "yw_p",
        .text = "slot free",
    }, 2);
    try testing.expectEqual(@as(u32, 1), try serve(&s));
    var resume_row = (try db_module.reply_take(t.db, gpa, resume_id)).?;
    defer resume_row.deinit(gpa);
    try testing.expectEqualStrings("{\"ok\":true,\"id\":\"yw_p\",\"error\":\"\"}", resume_row.text);
    try testing.expectEqual(run_module.State.running, s.actor.get(p).state);
    try testing.expectEqualStrings("", s.actor.get(p).@"error");
}

test "subagents requests: workflow resume wakes host_restart child and keeps manual pause" {
    const gpa = testing.allocator;
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake: clock_module.FakeClock = .{};
    var context: u8 = 0;
    var s: Scheduler = .init(gpa, t.db, fake.clock(), .{
        .runners = .{ .context = &context, .vtable = &.{
            .spawn = NoRunners.spawn,
            .kill = NoRunners.kill,
        } },
        .preparer = .{ .context = &context, .begin_fn = NoRunners.begin },
    });
    defer s.deinit();
    var wf_run: Run = .{
        .role = .workflow,
        .state = .sleeping,
        .wait_kind = .children,
    };
    try wf_run.set(gpa, "id", "yw_wf");
    try wf_run.set(gpa, "parent", "sup:s1");
    try wf_run.set(gpa, "workflow_code", "return 'done'");
    try s.actor.entries.append(gpa, .{ .run = wf_run, .saved = .sleeping });
    try s.persist(0);

    var host_paused: Run = .{
        .state = .sleeping,
        .wait_kind = .paused,
        .pause_cause = .host_restart,
    };
    try host_paused.set(gpa, "id", "yw_hp");
    try host_paused.set(gpa, "parent", "yw_wf");
    try s.actor.entries.append(gpa, .{ .run = host_paused, .saved = .sleeping });
    try s.persist(1);

    var manual_paused: Run = .{
        .state = .sleeping,
        .wait_kind = .paused,
        .pause_cause = .manual,
    };
    try manual_paused.set(gpa, "id", "yw_mp");
    try manual_paused.set(gpa, "parent", "yw_wf");
    try s.actor.entries.append(gpa, .{ .run = manual_paused, .saved = .sleeping });
    try s.persist(2);

    const call_id = try send(t.db, gpa, "sup:s1", .{
        .kind = .@"resume",
        .id = "yw_wf",
        .text = "resume",
    }, 10);
    try testing.expectEqual(@as(u32, 1), try serve(&s));
    var reply_row = (try db_module.reply_take(t.db, gpa, call_id)).?;
    defer reply_row.deinit(gpa);
    try testing.expect(std.mem.find(u8, reply_row.text, "\"ok\":true") != null);
    try testing.expectEqual(run_module.State.running, s.actor.get(1).state);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(2).state);
    try testing.expectEqual(run_module.PauseCause.manual, s.actor.get(2).pause_cause);
}

test "subagents requests: main resuming orphaned grandchild reparents it to main" {
    const gpa = testing.allocator;
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake: clock_module.FakeClock = .{};
    var context: u8 = 0;
    var s: Scheduler = .init(gpa, t.db, fake.clock(), .{
        .runners = .{ .context = &context, .vtable = &.{
            .spawn = NoRunners.spawn,
            .kill = NoRunners.kill,
        } },
        .preparer = .{ .context = &context, .begin_fn = NoRunners.begin },
    });
    defer s.deinit();
    try db_module.run_put(t.db, gpa, &.{
        .id = "yw_orch",
        .parent = "sup:s1",
        .role = .orchestrator,
        .state = .done,
        .ended_ms = 100,
    }, "s1", null);

    // Ended grandchild under yw_orch.
    var child: Run = .{
        .state = .done,
        .ended_ms = 200,
        .cleanup = .waiting,
    };
    try child.set(gpa, "id", "yw_gc");
    try child.set(gpa, "parent", "yw_orch");
    try child.set(gpa, "wt_path", "/w/yw_gc");
    try s.actor.entries.append(gpa, .{ .run = child, .saved = .done });
    try s.persist(0);

    const call_id = try send(t.db, gpa, "sup:s1", .{
        .kind = .@"resume",
        .id = "yw_gc",
        .text = "finish checks",
    }, 300);
    try testing.expectEqual(@as(u32, 1), try serve(&s));
    var reply_row = (try db_module.reply_take(t.db, gpa, call_id)).?;
    defer reply_row.deinit(gpa);
    try testing.expect(std.mem.find(u8, reply_row.text, "\"ok\":true") != null);
    try testing.expectEqualStrings("sup:s1", s.actor.get(0).parent);
    try testing.expectEqual(run_module.State.running, s.actor.get(0).state);

    // Live intermediate ancestor (main -> O1 running -> O2 done -> C done) blocks reparent to main.
    try db_module.run_put(t.db, gpa, &.{
        .id = "yw_o1_live",
        .parent = "sup:s1",
        .role = .orchestrator,
        .state = .running,
    }, "s1", null);
    try db_module.run_put(t.db, gpa, &.{
        .id = "yw_o2_done",
        .parent = "yw_o1_live",
        .role = .orchestrator,
        .state = .done,
        .ended_ms = 250,
    }, "s1", null);
    var deep: Run = .{
        .state = .done,
        .ended_ms = 260,
        .cleanup = .waiting,
    };
    try deep.set(gpa, "id", "yw_deep_gc");
    try deep.set(gpa, "parent", "yw_o2_done");
    try deep.set(gpa, "wt_path", "/w/yw_deep_gc");
    try s.actor.entries.append(gpa, .{ .run = deep, .saved = .done });
    try s.persist(1);

    const call_id2 = try send(t.db, gpa, "sup:s1", .{
        .kind = .@"resume",
        .id = "yw_deep_gc",
        .text = "check",
    }, 310);
    try testing.expectEqual(@as(u32, 1), try serve(&s));
    var reply2 = (try db_module.reply_take(t.db, gpa, call_id2)).?;
    defer reply2.deinit(gpa);
    try testing.expect(std.mem.find(u8, reply2.text, "\"ok\":true") != null);
    try testing.expectEqualStrings("yw_o2_done", s.actor.get(1).parent);
}

test "subagents requests: serve_with isolates per-row dispatch errors without dropping later replies" {
    const gpa = testing.allocator;
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake: clock_module.FakeClock = .{ .wall = 100 };
    var context: u8 = 0;
    var s: Scheduler = .init(gpa, t.db, fake.clock(), .{
        .runners = .{ .context = &context, .vtable = &.{
            .spawn = NoRunners.spawn,
            .kill = NoRunners.kill,
        } },
        .preparer = .{ .context = &context, .begin_fn = NoRunners.begin },
    });
    defer s.deinit();

    // Create a broken workflow_run_meta object (wrong schema) so row 1 fails with BadRow in handle(.start),
    // while row 2 is a normal cancel request that must still receive a reply instead of timing out with NoReply.
    try t.db.exec("CREATE TABLE workflow_run_meta(broken INT)");
    const bad_wf = try send(t.db, gpa, "sup:s1", .{
        .kind = .start,
        .run = .{
            .id = "yw_bad_wf",
            .parent = "sup:s1",
            .role = .workflow,
            .workflow_code = "return 'ok'",
        },
    }, 100);
    const second_call = try send(t.db, gpa, "sup:s1", .{
        .kind = .cancel,
        .id = "yw_missing",
    }, 101);

    try testing.expectEqual(@as(u32, 2), try serve(&s));

    var r1 = (try db_module.reply_take(t.db, gpa, bad_wf)).?;
    defer r1.deinit(gpa);
    try testing.expect(std.mem.find(u8, r1.text, "\"ok\":false") != null);
    try testing.expect(std.mem.find(u8, r1.text, "request failed:") != null);

    var r2 = (try db_module.reply_take(t.db, gpa, second_call)).?;
    defer r2.deinit(gpa);
    try testing.expect(std.mem.find(u8, r2.text, "\"ok\":false") != null);
}

fn run_rows(db: Db, id: []const u8) !i64 {
    var statement = try db.prepare("SELECT count(*) FROM run WHERE id = ?1");
    defer statement.finalize();
    try statement.bind_text(1, id);
    _ = try statement.step();
    return statement.column_int(0);
}
