//! The note sources of a runner's agent: the project hints of the launch folder, the lesson
//! hint of the project's lessons, the status of its subagents (with coordination) and the focus
//! note of a subagent or a reviewer. The navigation slot gives none.
//! Must not move after `sources`: the agent points at it.

const NoteSources = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const notes = @import("../agent/notes.zig");
const project_notes = @import("../harness/project_notes.zig");
const Hints = @import("../lessons/hints.zig");
const Push = @import("../subagent/status_push.zig");
const sqlite = @import("../store/sqlite.zig");
const subagent_db = @import("../subagent/db.zig");
const Clock = @import("../clock.zig").Clock;
const FocusState = @import("../agent/focus.zig");
const SESSION_PREFIX = @import("../subagent/actor.zig").SESSION_PREFIX;
const subagent_wire = @import("../subagent/wire.zig");
const backlog = @import("../subagent/backlog.zig");
const planner = @import("../subagent/planner.zig");
const FoldController = @import("../backend/fold.zig");
const agent_fold = @import("../agent/fold.zig");
const notice = @import("../agent/notice.zig");
const SkillSession = @import("skill_session.zig");
const Procs = @import("../harness/procs.zig");
const run_module = @import("../subagent/run.zig");
const codemode = @import("../codemode/codemode.zig");

project_hints: project_notes.Source,
lesson_hints: Hints,
/// Null: no coordination, so no subagents.
subagents: ?Subagents = null,
/// Null: a session or a consultant, which gets no focus note.
focus: ?Focus = null,
/// Optional session skill tracker for CLI backend fold survival.
skills: ?*SkillSession = null,
/// Optional harness process manager for active background job fold snapshots.
procs: ?*Procs = null,
/// Optional codemode session store for persisting live `store()` key names across folds.
session_store: ?*codemode.SessionStore = null,
/// Optional workspace directory for compact live git fold snapshots (empty: disabled).
git_cwd: []const u8 = "",
/// The focus state of a subagent or a reviewer, and the run's folder its paths are relative to.
pub const Focus = struct {
    state: FocusState,
    clock: Clock,
    io: std.Io,
    cwd: []const u8,
    /// The drift lines for the host: the agent's thread writes them, the runner's loop sends.
    drift: DriftLines = .{},
};

/// The bytes of drift lines that wait for the runner's loop; past them a line is dropped.
const DRIFT_BYTES_MAX = 16 * 1024;

/// The host's drift lines (`subagent/wire.zig`) between the agent's thread and the runner's loop.
pub const DriftLines = struct {
    mutex: std.Io.Mutex = .init,
    bytes: [DRIFT_BYTES_MAX]u8 = undefined,
    len: u32 = 0,

    fn put(lines: *DriftLines, io: std.Io, drifts: []const FocusState.Drift) void {
        lines.mutex.lockUncancelable(io);
        defer lines.mutex.unlock(io);
        for (drifts) |drift| {
            var w: std.Io.Writer = .fixed(lines.bytes[lines.len..]);
            subagent_wire.write_drift(&w, .{
                .signal = if (drift.signal) |signal| switch (signal) {
                    .idle => .idle,
                    .off_brief => .off_brief,
                    .reread => .reread,
                    .external => .external,
                } else .none,
                .level = drift.level,
                .text = drift.text,
            }) catch |err| switch (err) {
                error.WriteFailed => {
                    std.log.warn("focus: a drift line was dropped: the lines are full", .{});
                    return;
                },
            };
            lines.len += @intCast(w.buffered().len);
        }
    }

    /// Writes the waiting lines to `out` and flushes it.
    pub fn send(
        lines: *DriftLines,
        io: std.Io,
        out: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        lines.mutex.lockUncancelable(io);
        defer lines.mutex.unlock(io);
        if (lines.len == 0) return;
        try out.writeAll(lines.bytes[0..lines.len]);
        lines.len = 0;
        try out.flush();
    }
};

/// The subagents' rows of an agent with coordination: project.db, planner.db and its push state.
pub const Subagents = struct {
    gpa: Allocator,
    io: std.Io,
    clock: Clock,
    db: sqlite.Db,
    planner_db: sqlite.Db,
    push: Push,
    wait_order: bool = false,
    /// The project key for `planner_db` backlog/request rows; empty: no ledger block.
    backlog_project: []const u8 = "",
    /// The bell wait of the run's coordination; null: the sleep wait sleeps in slices.
    wake: ?Wake = null,

    pub fn init(
        gpa: Allocator,
        io: std.Io,
        clock: Clock,
        db: sqlite.Db,
        planner_db: sqlite.Db,
        me: []const u8,
    ) Subagents {
        return .{
            .gpa = gpa,
            .io = io,
            .clock = clock,
            .db = db,
            .planner_db = planner_db,
            .push = .{ .gpa = gpa, .me = me },
        };
    }
};

/// The wait of the run's bell: it returns at a ring (mail, a subagent's end) or after
/// `timeout_ms`, the same wake as the codemode waits.
pub const Wake = struct {
    context: *anyopaque,
    wait_fn: *const fn (context: *anyopaque, timeout_ms: i64) void,
};

/// The longest one bell wait of a sleep wait: then the rows are read again.
const SLEEP_SLICE_MS: i64 = 500;
/// The most wakes of one sleep wait: a ring storm ends it as elapsed.
const SLEEP_WAKES_MAX: u32 = 1 << 16;
/// The longest sender id that the mail check reads.
const SENDER_BYTES_MAX = 512;

const VTABLE: notes.Sources.VTable = .{
    .nav = notes.Sources.none.vtable.nav,
    .lesson = lesson,
    .project = project,
    .live_children = live_children,
    .status = status,
    .focus = focus_note,
    .take_steers = take_steers,
    .take_mail = take_mail,
    .fold_anchor = fold_anchor,
    .fold_ledger = fold_ledger,
    .fold_plan = fold_plan,
    .fold_runtime_state = fold_runtime_state,
    .keeper_backlog = keeper_backlog,
    .folded = folded,
    .plan_work = plan_work,
    .sleep_wait = sleep_wait,
};
pub fn deinit(note_sources: *NoteSources) void {
    note_sources.lesson_hints.deinit();
    if (note_sources.subagents) |*subagents| subagents.push.deinit();
    if (note_sources.focus) |*focus| focus.state.deinit();
}

pub fn sources(note_sources: *NoteSources) notes.Sources {
    return .{ .context = note_sources, .vtable = &VTABLE };
}

pub fn ledger_source(note_sources: *NoteSources) FoldController.LedgerSource {
    return .{ .context = note_sources, .read_fn = fold_backend_state };
}
fn from(context: *anyopaque) *NoteSources {
    return @ptrCast(@alignCast(context));
}

fn lesson(context: *anyopaque, arena: Allocator, call: notes.Call) Allocator.Error![]const u8 {
    return from(context).lesson_hints.hint(
        arena,
        call.name,
        call.args_json,
        call.text,
        call.incomplete(),
    );
}

fn project(context: *anyopaque, arena: Allocator, call: notes.Call) Allocator.Error![]const u8 {
    const source = from(context).project_hints.sources();
    return source.vtable.project(source.context, arena, call);
}

/// A failed read counts no subagents: the sleep hint is advice, not a fact the turn needs.
fn live_children(context: *anyopaque) u32 {
    const subagents = if (from(context).subagents) |*subagents| subagents else return 0;
    var arena: std.heap.ArenaAllocator = .init(subagents.gpa);
    defer arena.deinit();
    return Push.live_children(arena.allocator(), subagents.db, subagents.push.me) catch |err| {
        std.log.warn("notes: the subagents were not counted: {t}", .{err});
        return 0;
    };
}

/// A sleep of the agent while its subagents run: it ends at `ms`, at mail for the agent, at the
/// end of one of its subagents, or at `stop`. Without coordination: unavailable.
fn sleep_wait(context: *anyopaque, ms: u32, stop: *const std.atomic.Value(bool)) notes.SleepEnd {
    const owner = from(context);
    if (owner.subagents == null) return .{ .why = .unavailable };
    const subagents = &owner.subagents.?;
    const start = subagents.clock.wall_ms();
    const deadline = start +| ms;
    const live_before = live_children(context);
    for (0..SLEEP_WAKES_MAX) |_| {
        const now = subagents.clock.wall_ms();
        const waited = now - start;
        if (stop.load(.acquire)) return .{ .why = .stopped, .waited_ms = waited };
        if (mail_waits(subagents)) return .{ .why = .mail, .waited_ms = waited };
        if (live_children(context) < live_before)
            return .{ .why = .subagent_ended, .waited_ms = waited };
        if (now >= deadline) return .{ .why = .elapsed, .waited_ms = waited };
        const slice = @min(deadline - now, SLEEP_SLICE_MS);
        if (subagents.wake) |wake| {
            wake.wait_fn(wake.context, slice);
        } else {
            subagents.io.sleep(.fromMilliseconds(slice), .awake) catch |err| switch (err) {
                error.Canceled => return .{ .why = .stopped, .waited_ms = waited },
            };
        }
    }
    return .{ .why = .elapsed, .waited_ms = subagents.clock.wall_ms() - start };
}

/// An unread message waits for the agent. A failed read is no mail: the sleep goes on.
fn mail_waits(subagents: *Subagents) bool {
    var buffer: [SENDER_BYTES_MAX]u8 = undefined;
    const sender = subagent_db.mail_pending(
        subagents.db,
        &buffer,
        subagents.push.me,
        "",
        0,
    ) catch |err|
        switch (err) {
            // The row is there; only its sender is too long to copy.
            error.BadRow => return true,
            else => |other| {
                std.log.warn("notes: the mail was not read: {t}", .{other});
                return false;
            },
        };
    return sender != null;
}

const STEERS_MAX = 64;

fn take_steers(context: *anyopaque, arena: Allocator) Allocator.Error![]const []const u8 {
    const owner = from(context);
    const subagents = if (owner.subagents) |*subagents| subagents else return &.{};
    const mail = subagent_db.steer_take(
        subagents.db,
        arena,
        subagents.push.me,
        STEERS_MAX,
    ) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |other| {
                std.log.warn("the orchestrator steer was not read: {t}", .{other});
                return &.{};
            },
        };
    const texts = try arena.alloc([]const u8, mail.len);
    for (mail, texts) |message, *text| {
        text.* = message.text;
        if (owner.focus) |*focus| {
            const header_end = std.mem.findScalar(u8, message.text, '\n') orelse continue;
            const task = message.text[header_end + 1 ..];
            try focus.state.rebrief(task, focus.clock.wall_ms());
        }
    }
    return texts;
}

/// The most mail one delivery takes.
pub const MAIL_MAX = 64;
/// The longest oracle handler id that `take_mail` reads.
const HANDLER_BYTES_MAX = 128;

/// The agent's unread mail, not its calls, as notices: a mail that comes while the turn is
/// busy joins its next request, not a new turn. A subagent gets its parent's mail first, then
/// the rest, as in the reference (two notices); a session gets one.
fn take_mail(context: *anyopaque, arena: Allocator) Allocator.Error![]const []const u8 {
    const subagents = if (from(context).subagents) |*subagents| subagents else return &.{};
    const me = subagents.push.me;
    return mail_notices(arena, subagents, me) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |other| {
            std.log.warn("the agent's mail was not read: {t}", .{other});
            return &.{};
        },
    };
}

/// Each group of mail is one delivery (`mail_delivery`): the parent's, then the rest.
fn mail_notices(
    arena: Allocator,
    subagents: *const Subagents,
    me: []const u8,
) (subagent_db.Error || Allocator.Error)![]const []const u8 {
    const db = subagents.db;
    const io = subagents.io;
    const order: subagent_db.MailOrder = if (subagents.wait_order)
        try subagent_db.mail_order_get(db, arena)
    else
        .{};
    const mail = try subagent_db.notice_take_ordered(db, arena, me, MAIL_MAX, order);
    if (mail.len == 0) return &.{};
    if (order.targets_json.len > 0) {
        const texts = try arena.alloc([]const u8, 1);
        texts[0] = try mail_delivery(arena, io, mail);
        return texts;
    }
    const parent = if (std.mem.startsWith(u8, me, SESSION_PREFIX))
        ""
    else
        try subagent_db.run_parent(db, arena, me) orelse "";
    var from_parent: std.ArrayList(subagent_db.Mail) = try .initCapacity(arena, mail.len);
    var rest: std.ArrayList(subagent_db.Mail) = try .initCapacity(arena, mail.len);
    for (mail) |message| {
        const parent_mail = parent.len > 0 and std.mem.eql(u8, message.sender, parent);
        if (parent_mail) {
            from_parent.appendAssumeCapacity(message);
        } else {
            rest.appendAssumeCapacity(message);
        }
    }
    var texts: std.ArrayList([]const u8) = try .initCapacity(arena, 2);
    for ([_][]const subagent_db.Mail{ from_parent.items, rest.items }) |group| {
        if (group.len > 0) texts.appendAssumeCapacity(try mail_delivery(arena, io, group));
    }
    return texts.items;
}
/// One delivery of mail as the model reads it, "\n\n" between the mails: the host's own
/// notices as they are, other mail under its `#ID from SENDER` head. When a mail holds
/// notice-like text that the host did not write, the head line of each host notice gets a
/// nonce and the intro line ends the text. "" when there is no mail.
pub fn mail_delivery(
    arena: Allocator,
    io: std.Io,
    mails: []const subagent_db.Mail,
) Allocator.Error![]const u8 {
    if (mails.len == 0) return "";
    var quoted = false;
    for (mails) |*mail| {
        const body = if (own_mail(mail)) after_head(mail.text) else mail.text;
        if (notice.like(body)) quoted = true;
    }
    var nonce_buffer: [notice.NONCE_LEN]u8 = undefined;
    const nonce = if (quoted) notice.make(io, &nonce_buffer) else "";
    var text: std.Io.Writer.Allocating = .init(arena);
    const w = &text.writer;
    for (mails, 0..) |*mail, index| {
        if (index > 0) w.writeAll("\n\n") catch return error.OutOfMemory;
        if (!own_mail(mail)) {
            mail.write_prompt(w) catch return error.OutOfMemory;
        } else if (quoted) {
            const head_end = mail.text.len - after_head(mail.text).len;
            const head = std.mem.trimEnd(u8, mail.text[0..head_end], "\n");
            w.writeAll(try notice.tag(arena, head, nonce)) catch return error.OutOfMemory;
            w.writeAll(mail.text[head.len..]) catch return error.OutOfMemory;
        } else {
            w.writeAll(mail.text) catch return error.OutOfMemory;
        }
    }
    if (quoted) {
        w.print("\n\n{s}", .{try notice.intro(arena, nonce)}) catch return error.OutOfMemory;
    }
    return text.written();
}

fn own_mail(mail: *const subagent_db.Mail) bool {
    return std.mem.eql(u8, mail.sender, subagent_db.SENDER_YMIR);
}

/// The text after the first line; "" when there is one line.
fn after_head(text: []const u8) []const u8 {
    const end = std.mem.findScalar(u8, text, '\n') orelse return "";
    return text[end + 1 ..];
}

fn fold_anchor(context: *anyopaque) []const u8 {
    const focus = if (from(context).focus) |*focus| focus else return "";
    return focus.state.anchor;
}

fn fold_ledger(context: *anyopaque, arena: Allocator) Allocator.Error![]const u8 {
    const subagents = if (from(context).subagents) |*subagents| subagents else return "";
    if (subagents.backlog_project.len == 0) return "";
    const me = subagents.push.me;
    const session = if (std.mem.startsWith(u8, me, SESSION_PREFIX))
        me[SESSION_PREFIX.len..]
    else
        me;
    return backlog.block_lines_for_session(
        subagents.planner_db,
        arena,
        subagents.backlog_project,
        session,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => "",
    };
}

fn fold_plan(context: *anyopaque, arena: Allocator) Allocator.Error![]const u8 {
    const subagents = if (from(context).subagents) |*subagents| subagents else return "";
    const me = subagents.push.me;
    if (std.mem.startsWith(u8, me, SESSION_PREFIX)) {
        const session = me[SESSION_PREFIX.len..];
        return planner.fold_block(subagents.planner_db, arena, "", session) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => "",
            };
    }
    // Subagent: surface the open plan step owned by this run (if assigned), else any open plan
    var stmt = subagents.planner_db.prepare(
        "SELECT plan, n FROM step WHERE who = ?1 AND state IN (0, 1, 4) " ++
            "ORDER BY updated DESC LIMIT 1",
    ) catch return "";
    defer stmt.finalize();
    stmt.bind_text(1, me) catch return "";
    if (stmt.step() catch false) {
        const plan_id = stmt.column_int(0);
        const step_n: u32 = @intCast(@max(stmt.column_int(1), 0));
        return planner.fold_block_for_step(subagents.planner_db, arena, plan_id, step_n) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => "",
            };
    }
    return planner.fold_block(subagents.planner_db, arena, "", me) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => "",
        };
}

/// Combines preserved goal anchor (when present), active plan snapshot, open user requests
/// ledger, active loaded skills, and live workspace runtime state for external backend fold
/// handoffs. Emits 0 bytes when all sections are empty.
fn fold_backend_state(context: *anyopaque, arena: Allocator) Allocator.Error![]const u8 {
    const owner = from(context);
    const anchor = fold_anchor(context);
    const plan_block = try fold_plan(context, arena);
    const ledger = try fold_ledger(context, arena);
    const skills_block = if (owner.skills) |sk| try sk.active_fold_block(arena) else "";
    const runtime_state = try fold_runtime_state(context, arena);
    var out: std.ArrayList(u8) = .empty;
    if (anchor.len > 0) {
        try out.appendSlice(arena, "Task (verbatim): ");
        try out.appendSlice(arena, anchor);
    }
    for ([_][]const u8{ plan_block, ledger, skills_block, runtime_state }) |part| {
        if (part.len == 0) continue;
        if (out.items.len > 0) try out.appendSlice(arena, "\n\n");
        try out.appendSlice(arena, part);
    }
    return out.items;
}

const RUNTIME_STATE_MAX_BYTES: usize = 4096;
const RUNTIME_RUNS_MAX: usize = 16;
const RUNTIME_DECISIONS_MAX: usize = 12;
const RUNTIME_CLAIMS_MAX: usize = 16;
const RUNTIME_STORE_KEYS_MAX: usize = 32;
const RUNTIME_GIT_PATHS_MAX: usize = 8;
const RUNTIME_GIT_TIMEOUT_MS: i64 = 2_000;
const RUNTIME_GIT_OUTPUT_MAX: usize = 64 * 1024;
const RUNTIME_FIELD_MAX: usize = 120;

/// Renders a compact, deterministic snapshot of live workspace state (active/unmerged subagents,
/// worktrees/workflows, recorded decisions, running background processes, held file claims,
/// populated codemode store keys, and live git status when dirty or off main). Emits 0 bytes when
/// all subsections are empty.
fn fold_runtime_state(context: *anyopaque, arena: Allocator) Allocator.Error![]const u8 {
    const owner = from(context);
    var body: std.ArrayList(u8) = .empty;

    if (owner.subagents) |*subagents| {
        try append_runtime_runs(arena, &body, subagents);
        try append_runtime_decisions(arena, &body, subagents);
        try append_runtime_claims(arena, &body, subagents);
    }
    if (owner.procs) |procs| {
        try append_runtime_procs(arena, &body, procs);
    }
    if (owner.session_store) |session_store| {
        try append_runtime_store_keys(arena, &body, owner.project_hints.io, session_store);
    }
    if (owner.git_cwd.len > 0) {
        try append_runtime_git(arena, &body, owner.project_hints.io, owner.git_cwd);
    }

    if (body.items.len == 0) return "";

    const head = agent_fold.RUNTIME_HEAD ++ "\nLive workspace state (at fold time):\n";
    const tail = "\n" ++ agent_fold.RUNTIME_END;
    const trimmed = std.mem.trimEnd(u8, body.items, "\n");
    const max_body = RUNTIME_STATE_MAX_BYTES -| (head.len + tail.len);
    const bounded = if (trimmed.len <= max_body)
        trimmed
    else
        try agent_fold.clip_text_to_cap(arena, trimmed, max_body);
    return std.mem.concat(arena, u8, &.{ head, bounded, tail });
}

const RunDataSummary = struct {
    worktree: bool = false,
    wt_branch: []const u8 = "",
    wt_path: []const u8 = "",
    cleanup: run_module.Cleanup = .none,
    role: []const u8 = "",
    workflow_name: []const u8 = "",
};

fn append_runtime_runs(
    arena: Allocator,
    out: *std.ArrayList(u8),
    subagents: *const Subagents,
) Allocator.Error!void {
    const me = subagents.push.me;
    const session = if (std.mem.startsWith(u8, me, SESSION_PREFIX))
        me[SESSION_PREFIX.len..]
    else
        me;
    var stmt = subagents.db.prepare(
        "SELECT id, name, state, data FROM run " ++
            "WHERE (parent = ?1 OR session = ?2 OR orchestrator = ?2) " ++
            "AND state IN ('queued','running','sleeping','done') " ++
            "ORDER BY created DESC LIMIT 64",
    ) catch return;
    defer stmt.finalize();
    stmt.bind_text(1, me) catch return;
    stmt.bind_text(2, session) catch return;

    var count: usize = 0;
    while (count < RUNTIME_RUNS_MAX and (stmt.step() catch false)) {
        const id = stmt.column_text(0);
        if (id.len == 0 or std.mem.eql(u8, id, me)) continue;
        const name = stmt.column_text(1);
        const state = stmt.column_text(2);
        const data_raw = stmt.column_text(3);

        const parsed = if (data_raw.len > 0)
            std.json.parseFromSliceLeaky(RunDataSummary, arena, data_raw, .{
                .ignore_unknown_fields = true,
            }) catch RunDataSummary{}
        else
            RunDataSummary{};

        const run_state = std.meta.stringToEnum(run_module.State, state) orelse continue;
        const is_live = run_state.live();
        const cleanup_open = switch (parsed.cleanup) {
            .done, .deleted => false,
            .none, .waiting, .approved, .asked => true,
        };
        const is_unmerged_done = run_state == .done and
            parsed.worktree and
            parsed.wt_branch.len > 0 and
            cleanup_open;
        if (!is_live and !is_unmerged_done) continue;

        if (count == 0) {
            if (out.items.len > 0) try out.append(arena, '\n');
            try out.appendSlice(arena, "Subagents / worktrees:\n");
        }
        try out.print(arena, "- {s}", .{id});
        const label = if (name.len > 0) name else parsed.workflow_name;
        if (label.len > 0) try out.print(arena, " ({s})", .{compact_inline(label, 48)});
        try out.print(arena, " [{t}]", .{run_state});
        const parsed_role = std.meta.stringToEnum(run_module.Role, parsed.role);
        if (parsed_role == .workflow) try out.appendSlice(arena, " [workflow]");
        if (parsed.wt_branch.len > 0) {
            try out.print(arena, " branch={s}", .{compact_inline(parsed.wt_branch, 64)});
        }
        if (parsed.wt_path.len > 0) {
            try out.print(arena, " wt={s}", .{compact_inline(parsed.wt_path, 96)});
        }
        try out.append(arena, '\n');
        count += 1;
    }
}

fn append_runtime_decisions(
    arena: Allocator,
    out: *std.ArrayList(u8),
    subagents: *const Subagents,
) Allocator.Error!void {
    const me = subagents.push.me;
    const is_session = std.mem.startsWith(u8, me, SESSION_PREFIX);
    const session = if (is_session) me[SESSION_PREFIX.len..] else me;

    var count: usize = 0;

    // 1. Planner decisions (planner.db).
    const planner_sql = if (is_session)
        "SELECT d.id, d.plan, d.n, d.what, d.why, d.result " ++
            "FROM decision d JOIN plan p ON p.id = d.plan " ++
            "WHERE p.session = ?1 ORDER BY d.updated DESC, d.id DESC LIMIT 12"
    else
        "SELECT d.id, d.plan, d.n, d.what, d.why, d.result " ++
            "FROM decision d WHERE d.author = ?1 ORDER BY d.updated DESC, d.id DESC LIMIT 12";
    if (subagents.planner_db.prepare(planner_sql)) |stmt_val| {
        var stmt = stmt_val;
        defer stmt.finalize();
        if (stmt.bind_text(1, if (is_session) session else me)) |_| {
            while (count < RUNTIME_DECISIONS_MAX and (stmt.step() catch false)) {
                if (count == 0) {
                    if (out.items.len > 0) try out.append(arena, '\n');
                    try out.appendSlice(arena, "Decisions:\n");
                }
                const id = stmt.column_int(0);
                const plan_id = stmt.column_int(1);
                const step_n = stmt.column_int(2);
                const what = compact_inline(stmt.column_text(3), RUNTIME_FIELD_MAX);
                const why = compact_inline(stmt.column_text(4), RUNTIME_FIELD_MAX);
                const res = compact_inline(stmt.column_text(5), 80);
                try out.print(arena, "- D{d} (plan {d}", .{ id, plan_id });
                if (step_n > 0) try out.print(arena, " step {d}", .{step_n});
                try out.print(arena, "): {s}", .{what});
                if (why.len > 0) try out.print(arena, " — {s}", .{why});
                if (res.len > 0) try out.print(arena, " => {s}", .{res});
                try out.append(arena, '\n');
                count += 1;
            }
        } else |_| {}
    } else |_| {}

    // 2. Project session decisions (project.db).
    if (count < RUNTIME_DECISIONS_MAX) {
        if (subagents.db.prepare(
            "SELECT key, question, answer FROM decision " ++
                "WHERE session = ?1 ORDER BY id DESC LIMIT 12",
        )) |stmt_val| {
            var stmt = stmt_val;
            defer stmt.finalize();
            if (stmt.bind_text(1, session)) |_| {
                while (count < RUNTIME_DECISIONS_MAX and (stmt.step() catch false)) {
                    if (count == 0) {
                        if (out.items.len > 0) try out.append(arena, '\n');
                        try out.appendSlice(arena, "Decisions:\n");
                    }
                    const key = compact_inline(stmt.column_text(0), 48);
                    const question = compact_inline(stmt.column_text(1), RUNTIME_FIELD_MAX);
                    const answer = compact_inline(stmt.column_text(2), RUNTIME_FIELD_MAX);
                    if (key.len > 0) {
                        try out.print(arena, "- [{s}] {s} -> {s}\n", .{ key, question, answer });
                    } else {
                        try out.print(arena, "- {s} -> {s}\n", .{ question, answer });
                    }
                    count += 1;
                }
            } else |_| {}
        } else |_| {}
    }
}

fn append_runtime_claims(
    arena: Allocator,
    out: *std.ArrayList(u8),
    subagents: *const Subagents,
) Allocator.Error!void {
    const me = subagents.push.me;
    const session = if (std.mem.startsWith(u8, me, SESSION_PREFIX))
        me[SESSION_PREFIX.len..]
    else
        me;

    var seen: std.ArrayList([]const u8) = .empty;
    var count: usize = 0;

    // 1. Live kv `bus` holds (primary claim store).
    if (subagent_db.bus_load(subagents.db, arena)) |bus| {
        for (bus.holds.items) |hold| {
            if (count >= RUNTIME_CLAIMS_MAX) break;
            if (!std.mem.eql(u8, hold.who, me) and !std.mem.eql(u8, hold.who, session)) continue;
            if (contains_str(seen.items, hold.pattern)) continue;
            try seen.append(arena, hold.pattern);
            if (count == 0) {
                if (out.items.len > 0) try out.append(arena, '\n');
                try out.appendSlice(arena, "File claims:\n");
            }
            try out.print(arena, "- {s}\n", .{compact_inline(hold.pattern, RUNTIME_FIELD_MAX)});
            count += 1;
        }
    } else |_| {}

    // 2. SQL `claim` table rows (when populated directly).
    if (count < RUNTIME_CLAIMS_MAX) {
        if (subagents.db.prepare(
            "SELECT pattern, note FROM claim " ++
                "WHERE owner = ?1 OR owner = ?2 ORDER BY at DESC LIMIT 16",
        )) |stmt_val| {
            var stmt = stmt_val;
            defer stmt.finalize();
            if (stmt.bind_text(1, me)) |_| {
                if (stmt.bind_text(2, session)) |_| {
                    while (count < RUNTIME_CLAIMS_MAX and (stmt.step() catch false)) {
                        const pattern = try arena.dupe(u8, stmt.column_text(0));
                        if (pattern.len == 0 or contains_str(seen.items, pattern)) continue;
                        try seen.append(arena, pattern);
                        const note = compact_inline(stmt.column_text(1), 80);
                        if (count == 0) {
                            if (out.items.len > 0) try out.append(arena, '\n');
                            try out.appendSlice(arena, "File claims:\n");
                        }
                        if (note.len > 0) {
                            try out.print(arena, "- {s} ({s})\n", .{
                                compact_inline(pattern, RUNTIME_FIELD_MAX),
                                note,
                            });
                        } else {
                            try out.print(arena, "- {s}\n", .{
                                compact_inline(pattern, RUNTIME_FIELD_MAX),
                            });
                        }
                        count += 1;
                    }
                } else |_| {}
            } else |_| {}
        } else |_| {}
    }
}

fn append_runtime_store_keys(
    arena: Allocator,
    out: *std.ArrayList(u8),
    io: std.Io,
    session_store: *codemode.SessionStore,
) Allocator.Error!void {
    var keys: std.ArrayList([]const u8) = .empty;
    {
        session_store.mutex.lockUncancelable(io);
        defer session_store.mutex.unlock(io);
        if (session_store.values.count() == 0) return;
        var it = session_store.values.keyIterator();
        while (it.next()) |key_ptr| {
            const key = std.mem.trim(u8, key_ptr.*, " \t\r\n");
            if (key.len == 0) continue;
            try keys.append(arena, try arena.dupe(u8, key));
        }
    }
    if (keys.items.len == 0) return;
    std.mem.sort([]const u8, keys.items, {}, struct {
        fn less_than(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.less_than);
    if (out.items.len > 0) try out.append(arena, '\n');
    try out.appendSlice(arena, "Store keys: ");
    const shown = @min(keys.items.len, RUNTIME_STORE_KEYS_MAX);
    for (keys.items[0..shown], 0..) |key, i| {
        if (i > 0) try out.appendSlice(arena, ", ");
        try out.appendSlice(arena, compact_inline(key, RUNTIME_FIELD_MAX));
    }
    if (keys.items.len > shown) {
        try out.print(arena, " (+{d} more)", .{keys.items.len - shown});
    }
    try out.append(arena, '\n');
}

const RunningJob = struct {
    number: u32,
    pid: i32,
    cmd: []const u8,
};

fn append_runtime_procs(
    arena: Allocator,
    out: *std.ArrayList(u8),
    procs: *Procs,
) Allocator.Error!void {
    var jobs: std.ArrayList(RunningJob) = .empty;
    {
        procs.mutex.lockUncancelable(procs.io);
        defer procs.mutex.unlock(procs.io);
        for (&procs.slots) |*slot| {
            if (!slot.job) continue;
            switch (slot.phase) {
                .start_pending, .command_pending, .running => {
                    const raw_cmd = if (slot.command_start <= slot.command.items.len)
                        slot.command.items[slot.command_start..]
                    else
                        slot.command.items;
                    try jobs.append(arena, .{
                        .number = slot.job_number,
                        .pid = slot.pid.load(.acquire),
                        .cmd = try arena.dupe(u8, compact_inline(raw_cmd, RUNTIME_FIELD_MAX)),
                    });
                },
                .free, .warming, .warm, .ended, .releasing => {},
            }
        }
    }
    if (jobs.items.len == 0) return;

    std.mem.sort(RunningJob, jobs.items, {}, struct {
        fn less_than(_: void, a: RunningJob, b: RunningJob) bool {
            return a.number < b.number;
        }
    }.less_than);

    if (out.items.len > 0) try out.append(arena, '\n');
    try out.appendSlice(arena, "Background processes:\n");
    for (jobs.items) |job| {
        try out.print(arena, "- job #{d}", .{job.number});
        if (job.pid > 1) try out.print(arena, " (pid {d})", .{job.pid});
        if (job.cmd.len > 0) try out.print(arena, ": {s}", .{job.cmd});
        try out.append(arena, '\n');
    }
}

fn append_runtime_git(
    arena: Allocator,
    out: *std.ArrayList(u8),
    io: std.Io,
    cwd: []const u8,
) Allocator.Error!void {
    const timeout: std.Io.Timeout = .{ .duration = .{
        .raw = .fromMilliseconds(RUNTIME_GIT_TIMEOUT_MS),
        .clock = .awake,
    } };
    const res = std.process.run(arena, io, .{
        .argv = &.{
            "git",
            "-C",
            cwd,
            "status",
            "--porcelain=v2",
            "--branch",
            "--untracked-files=normal",
        },
        .stdout_limit = .limited(RUNTIME_GIT_OUTPUT_MAX),
        .stderr_limit = .limited(4096),
        .timeout = timeout.toDeadline(io),
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => {
            io.recancel();
            return;
        },
        else => return,
    };
    if (!res.term.eql(.success)) return;

    var branch: []const u8 = "";
    var short_sha: []const u8 = "";
    var dirty_count: usize = 0;
    var dirty_paths: std.ArrayList([]const u8) = .empty;

    var lines = std.mem.splitScalar(u8, res.stdout, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "# branch.head ")) {
            branch = std.mem.trim(u8, line["# branch.head ".len..], " \t");
        } else if (std.mem.startsWith(u8, line, "# branch.oid ")) {
            const oid = std.mem.trim(u8, line["# branch.oid ".len..], " \t");
            if (!std.mem.eql(u8, oid, "(initial)")) {
                short_sha = oid[0..@min(oid.len, 7)];
            }
        } else if (line[0] == '1' or line[0] == '2' or line[0] == 'u' or line[0] == '?') {
            dirty_count += 1;
            if (dirty_paths.items.len < RUNTIME_GIT_PATHS_MAX) {
                if (porcelain_v2_path(line)) |path| {
                    try dirty_paths.append(arena, compact_inline(path, 80));
                }
            }
        }
    }

    const on_main = std.mem.eql(u8, branch, "main") or std.mem.eql(u8, branch, "master");
    if (dirty_count == 0 and (branch.len == 0 or on_main)) return;

    if (out.items.len > 0) try out.append(arena, '\n');
    try out.appendSlice(arena, "Git: ");
    if (branch.len > 0) {
        try out.appendSlice(arena, branch);
    } else {
        try out.appendSlice(arena, "HEAD");
    }
    if (short_sha.len > 0) try out.print(arena, " @ {s}", .{short_sha});
    if (dirty_count > 0) {
        try out.print(arena, " ({d} dirty", .{dirty_count});
        if (dirty_paths.items.len > 0) {
            try out.appendSlice(arena, ": ");
            for (dirty_paths.items, 0..) |path, idx| {
                if (idx > 0) try out.appendSlice(arena, ", ");
                try out.appendSlice(arena, path);
            }
            if (dirty_count > dirty_paths.items.len) {
                try out.print(arena, ", +{d} more", .{dirty_count - dirty_paths.items.len});
            }
        }
        try out.append(arena, ')');
    } else {
        try out.appendSlice(arena, " (clean)");
    }
    try out.append(arena, '\n');
}

fn porcelain_v2_path(line: []const u8) ?[]const u8 {
    if (line.len < 3) return null;
    if (line[0] == '?') return std.mem.trim(u8, line[2..], " \t");
    // Format: `1 XY sub mH mI mW hH hI <path>` (8 space-separated fields before path)
    // `2 XY sub mH mI mW hH hI Xscore <path>\t<origPath>` (9 fields before path)
    // `u XY sub m1 m2 m3 mW h1 h2 h3 <path>` (10 fields before path)
    const skip: usize = switch (line[0]) {
        '1' => 8,
        '2' => 9,
        'u' => 10,
        else => return null,
    };
    var spaces: usize = 0;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        if (line[i] == ' ') {
            spaces += 1;
            if (spaces == skip) {
                const rest = line[i + 1 ..];
                if (line[0] == '2') {
                    if (std.mem.findScalar(u8, rest, '\t')) |tab| return rest[0..tab];
                }
                return rest;
            }
        }
    }
    return null;
}

fn compact_inline(raw: []const u8, max_bytes: usize) []const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    const first_line = if (std.mem.findAny(u8, trimmed, "\r\n")) |nl|
        std.mem.trimEnd(u8, trimmed[0..nl], " \t")
    else
        trimmed;
    if (first_line.len <= max_bytes) return first_line;
    return first_line[0..agent_fold.utf8_floor(first_line, max_bytes)];
}

fn contains_str(list: []const []const u8, value: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, value)) return true;
    return false;
}
fn keeper_backlog(context: *anyopaque) ?notes.KeeperBacklog {
    const subagents = if (from(context).subagents) |*subagents| subagents else return null;
    if (subagents.backlog_project.len == 0) return null;
    const me = subagents.push.me;
    if (std.mem.startsWith(u8, me, "yw_")) return null;
    const session = if (std.mem.startsWith(u8, me, SESSION_PREFIX))
        me[SESSION_PREFIX.len..]
    else
        me;
    return .{
        .db = subagents.planner_db,
        .project = subagents.backlog_project,
        .session = session,
    };
}
/// then acts as it does in a session with no plan.
fn plan_work(context: *anyopaque) notes.PlanWork {
    const subagents = if (from(context).subagents) |*subagents| subagents else return .none;
    const me = subagents.push.me;
    if (!std.mem.startsWith(u8, me, SESSION_PREFIX)) return .none;
    return planner.open_work(subagents.planner_db, me[SESSION_PREFIX.len..]) catch |err| {
        std.log.warn("notes: the plan was not read: {t}", .{err});
        return .none;
    };
}

fn folded(context: *anyopaque) void {
    const owner = from(context);
    owner.lesson_hints.on_fold();
    const focus = if (owner.focus) |*focus| focus else return;
    focus.state.folded();
}

fn focus_note(
    context: *anyopaque,
    arena: Allocator,
    calls: []const notes.Call,
) Allocator.Error![]const u8 {
    const focus = if (from(context).focus) |*focus| focus else return "";
    const always = try project_notes.load_focus(arena, focus.io, focus.cwd);
    var drifts: std.ArrayList(FocusState.Drift) = .empty;
    const line = try focus.state.note(
        arena,
        focus.cwd,
        calls,
        always,
        focus.clock.wall_ms(),
        &drifts,
    );
    if (drifts.items.len > 0) focus.drift.put(focus.io, drifts.items);
    return line;
}

/// A failed read pushes no line; the next push compares with the last one that worked.
fn status(context: *anyopaque, arena: Allocator) Allocator.Error![]const u8 {
    const subagents = if (from(context).subagents) |*subagents| subagents else return "";
    return subagents.push.lines(
        arena,
        subagents.db,
        subagents.planner_db,
        subagents.clock.wall_ms(),
    ) catch |err| switch (err) {
        error.OutOfMemory => |oom| return oom,
        else => |other| {
            std.log.warn("notes: the subagent status was not read: {t}", .{other});
            return "";
        },
    };
}

const testing = std.testing;
const store = @import("../store/store.zig");
const subagents_db = @import("../subagent/db.zig");
const FakeClock = @import("../clock.zig").FakeClock;

test "note sources: with subagents the sleep hint counts live children and status lines come" {
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, ":memory:", .read_write, &refusal);
    defer db.close();
    var planner_db = try store.open(.planner, ":memory:", .read_write, &refusal);
    defer planner_db.close();
    var clock: FakeClock = .{ .wall = 10_000 };
    var note_sources: NoteSources = .{
        .project_hints = .{ .io = testing.io, .root = "/nowhere" },
        .lesson_hints = .init(testing.allocator, testing.io, clock.clock(), null, "/nowhere"),
        .subagents = .init(
            testing.allocator,
            testing.io,
            clock.clock(),
            db,
            planner_db,
            "sup:s_1",
        ),
    };
    defer note_sources.deinit();
    const agent_sources = note_sources.sources();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try subagents_db.run_put(
        db,
        testing.allocator,
        &.{ .id = "yw_1", .parent = "sup:s_1", .state = .running },
        "s_1",
        null,
    );
    try testing.expectEqual(1, agent_sources.vtable.live_children(agent_sources.context));
    try testing.expectEqualStrings(
        "",
        try agent_sources.vtable.status(agent_sources.context, arena),
    );
    try subagents_db.run_put(
        db,
        testing.allocator,
        &.{ .id = "yw_1", .parent = "sup:s_1", .state = .sleeping },
        "s_1",
        null,
    );
    clock.wall += Push.PUSH_MS;
    try testing.expectEqualStrings(
        "[ymir status] yw_1: sleeping",
        try agent_sources.vtable.status(agent_sources.context, arena),
    );
}

/// A bell wait that moves the fake clock by its timeout, as a wait with no ring does.
const FakeWake = struct {
    clock: *FakeClock,
    waits: u32 = 0,

    fn wake(fake: *FakeWake) Wake {
        return .{ .context = fake, .wait_fn = wait };
    }

    fn wait(context: *anyopaque, timeout_ms: i64) void {
        const fake: *FakeWake = @ptrCast(@alignCast(context));
        fake.waits += 1;
        fake.clock.wall += timeout_ms;
    }
};

// no reference test: git grep -n -i -E 'sleep_poll|shell sleep|bare sleep' a0301b53d -- src
// (only the sleep hint, no early wake)
test "note sources: mail wake: a sleep wait ends early on mail and else at its time" {
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, ":memory:", .read_write, &refusal);
    defer db.close();
    var planner_db = try store.open(.planner, ":memory:", .read_write, &refusal);
    defer planner_db.close();
    var clock: FakeClock = .{ .wall = 10_000 };
    var fake_wake: FakeWake = .{ .clock = &clock };
    var note_sources: NoteSources = .{
        .project_hints = .{ .io = testing.io, .root = "/nowhere" },
        .lesson_hints = .init(testing.allocator, testing.io, clock.clock(), null, "/nowhere"),
        .subagents = .init(testing.allocator, testing.io, clock.clock(), db, planner_db, "sup:s_1"),
    };
    defer note_sources.deinit();
    note_sources.subagents.?.wake = fake_wake.wake();
    const agent_sources = note_sources.sources();
    try subagents_db.run_put(
        db,
        testing.allocator,
        &.{ .id = "yw_1", .parent = "sup:s_1", .state = .running },
        "s_1",
        null,
    );
    var stop: std.atomic.Value(bool) = .init(false);
    // No mail: the wait ends at its time, in bell slices.
    const elapsed = agent_sources.vtable.sleep_wait(agent_sources.context, 2_000, &stop);
    try testing.expectEqual(notes.SleepEnd.Why.elapsed, elapsed.why);
    try testing.expectEqual(2_000, elapsed.waited_ms);
    try testing.expectEqual(4, fake_wake.waits);
    // Mail for the agent: the wait ends at once.
    _ = try subagents_db.mail_send(db, .{
        .event_kind = .message,
        .sender = "yw_1",
        .recipient = "sup:s_1",
        .text = "done",
    }, clock.wall);
    const mail = agent_sources.vtable.sleep_wait(agent_sources.context, 30_000, &stop);
    try testing.expectEqual(notes.SleepEnd.Why.mail, mail.why);
    try testing.expectEqual(0, mail.waited_ms);
    // A stop ends the wait before any slice.
    stop.store(true, .release);
    const stopped = agent_sources.vtable.sleep_wait(agent_sources.context, 30_000, &stop);
    try testing.expectEqual(notes.SleepEnd.Why.stopped, stopped.why);
}

test "note sources: a subagent's focus state gives the focus note of a batch; without one none" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    // The project keeps docs/ on every task: its reads are not outside the task.
    try tmp.dir.createDirPath(testing.io, ".ymir");
    try tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = project_notes.FILE, .data = "{\"focus\":[\"docs/\"]}" },
    );
    var clock: FakeClock = .{ .wall = 10_000 };
    var note_sources: NoteSources = .{
        .project_hints = .{ .io = testing.io, .root = cwd },
        .lesson_hints = .init(testing.allocator, testing.io, clock.clock(), null, cwd),
        .focus = .{ .state = .init(
            testing.allocator,
            .subagent,
            clock.wall,
        ), .clock = clock.clock(), .io = testing.io, .cwd = cwd },
    };
    defer note_sources.deinit();
    try note_sources.focus.?.state.set_anchor("Fix a.zig.");
    const agent_sources = note_sources.sources();
    const docs: notes.Call = .{
        .name = "grep",
        .args_json = "{\"path\":\"docs/x.md\"}",
        .text = "",
        .is_error = false,
    };
    const other: notes.Call = .{
        .name = "grep",
        .args_json = "{\"path\":\"src/b.zig\"}",
        .text = "",
        .is_error = false,
    };
    for (0..FocusState.NOTE_GAP) |_| try testing.expectEqualStrings(
        "",
        try agent_sources.vtable.focus(agent_sources.context, arena, &.{docs}),
    );
    var line: []const u8 = "";
    for (0..24) |_| line = try agent_sources.vtable.focus(agent_sources.context, arena, &.{other});
    try testing.expectEqualStrings("[ymir focus] 24 reads outside the files your task names " ++
        "since your last edit, test or commit; task: Fix a.zig.", line);
    // The crossed level waits as a drift line for the host, sent once.
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try note_sources.focus.?.drift.send(testing.io, &out.writer);
    try testing.expectEqualStrings("{\"type\":\"ymir_drift\",\"signal\":\"off_brief\",\"level\":1," ++
        "\"text\":\"24 reads outside the files your task names since your last edit, test or " ++
        "commit; task: Fix a.zig..\"}\n", out.written());
    const sent = out.written().len;
    try note_sources.focus.?.drift.send(testing.io, &out.writer);
    try testing.expectEqual(sent, out.written().len);
}

test "note sources: without coordination no subagent counts and no status line" {
    var clock: FakeClock = .{ .wall = 10_000 };
    var note_sources: NoteSources = .{
        .project_hints = .{ .io = testing.io, .root = "/nowhere" },
        .lesson_hints = .init(testing.allocator, testing.io, clock.clock(), null, "/nowhere"),
    };
    defer note_sources.deinit();
    const agent_sources = note_sources.sources();
    try testing.expectEqual(0, agent_sources.vtable.live_children(agent_sources.context));
    try testing.expectEqualStrings(
        "",
        try agent_sources.vtable.status(agent_sources.context, testing.allocator),
    );
    try testing.expectEqualStrings(
        "",
        try agent_sources.vtable.focus(agent_sources.context, testing.allocator, &.{}),
    );
}

test "note sources: the plan work of a session counts its open edit steps; a subagent has none" {
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, ":memory:", .read_write, &refusal);
    defer db.close();
    var planner_db = try store.open(.planner, ":memory:", .read_write, &refusal);
    defer planner_db.close();
    var clock: FakeClock = .{ .wall = 10_000 };
    const gpa = testing.allocator;
    var note_sources: NoteSources = .{
        .project_hints = .{ .io = testing.io, .root = "/nowhere" },
        .lesson_hints = .init(gpa, testing.io, clock.clock(), null, "/nowhere"),
        .subagents = .init(gpa, testing.io, clock.clock(), db, planner_db, "sup:s_1"),
    };
    defer note_sources.deinit();
    const session = note_sources.sources();
    try testing.expectEqual(notes.PlanWork.none, session.vtable.plan_work(session.context));
    const created = try planner.create(planner_db, "/p", "s_1", "Ship", "", &.{
        .{ .title = "code a", .kind = .code },
        .{ .title = "review a", .kind = .review },
        .{ .title = "fix b", .kind = .fix },
        .{ .title = "plain" },
    }, 10);
    if (created != .ok) return error.TestUnexpectedResult;
    const id = created.ok;
    try testing.expectEqual(
        notes.PlanWork{ .open = .{ .plan = id, .edit_steps = 2 } },
        session.vtable.plan_work(session.context),
    );
    // A step that ended is not open.
    const ended = try planner.set_step(planner_db, gpa, id, 1, .{ .state = .done }, 20);
    if (ended != .ok) return error.TestUnexpectedResult;
    try testing.expectEqual(
        notes.PlanWork{ .open = .{ .plan = id, .edit_steps = 1 } },
        session.vtable.plan_work(session.context),
    );
    // A subagent reads no plan of its own: it keeps the guide of a session with no plan.
    var child_sources: NoteSources = .{
        .project_hints = .{ .io = testing.io, .root = "/nowhere" },
        .lesson_hints = .init(gpa, testing.io, clock.clock(), null, "/nowhere"),
        .subagents = .init(gpa, testing.io, clock.clock(), db, planner_db, "yw_1"),
    };
    defer child_sources.deinit();
    const child = child_sources.sources();
    try testing.expectEqual(notes.PlanWork.none, child.vtable.plan_work(child.context));
}

test "note sources: a script's read miss outside the error flag gets its lesson line" {
    const lesson_mod = @import("../lessons/lesson.zig");
    const lesson_store = @import("../lessons/store.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "src/a.zig", .data = "pub fn a() void {}\n" },
    );
    const top = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, ":memory:", .read_write, &refusal);
    defer db.close();
    var clock: FakeClock = .{ .wall = 1767323100000 };
    var s = try lesson_store.open(db, null, testing.io, top, lesson_mod.DEFAULT_DIR, null);
    const saved = (try lesson_store.write(arena, &s, .{
        .topic = "render",
        .title = "Atlas overflow",
        .symptom = "quokka renderer glyph atlas overflowed beyond texture bounds",
        .cause = "the atlas never grows",
        .fix = "grow the atlas",
        .cites = &.{"src/a.zig"},
        .set = .initMany(&.{ .topic, .title, .symptom, .cause, .fix, .cites }),
    }, clock.wall)).saved;
    var note_sources: NoteSources = .{
        .project_hints = .{ .io = testing.io, .root = top },
        .lesson_hints = .init(testing.allocator, testing.io, clock.clock(), db, top),
    };
    defer note_sources.deinit();
    const agent_sources = note_sources.sources();
    var call: notes.Call = .{
        .name = "codemode",
        .args_json = "{}",
        .text = "alpha\n\n[script error]\n" ++
            "error: quokka renderer glyph atlas overflowed beyond texture\n",
        .is_error = false,
    };
    try testing.expectEqualStrings(
        "",
        try agent_sources.vtable.lesson(agent_sources.context, arena, call),
    );
    call.unflagged = .read_miss;
    try testing.expectEqualStrings(
        try Hints.line(arena, saved.id, clock.wall, "Atlas overflow", "grow the atlas"),
        try agent_sources.vtable.lesson(agent_sources.context, arena, call),
    );
}

test "note sources: folded clears lesson hints seen even without focus" {
    const lesson_mod = @import("../lessons/lesson.zig");
    const lesson_store = @import("../lessons/store.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "src/a.zig", .data = "pub fn a() void {}\n" },
    );
    const top = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, ":memory:", .read_write, &refusal);
    defer db.close();
    var clock: FakeClock = .{ .wall = 1767323100000 };
    var s = try lesson_store.open(db, null, testing.io, top, lesson_mod.DEFAULT_DIR, null);
    const saved = (try lesson_store.write(arena, &s, .{
        .topic = "render",
        .title = "Atlas overflow",
        .symptom = "quokka renderer glyph atlas overflowed beyond texture bounds",
        .cause = "the atlas never grows",
        .fix = "grow the atlas",
        .cites = &.{"src/a.zig"},
        .set = .initMany(&.{ .topic, .title, .symptom, .cause, .fix, .cites }),
    }, clock.wall)).saved;

    // Session without `focus`: folded() must still reset lesson_hints seen state.
    var note_sources: NoteSources = .{
        .project_hints = .{ .io = testing.io, .root = top },
        .lesson_hints = .init(testing.allocator, testing.io, clock.clock(), db, top),
    };
    defer note_sources.deinit();
    try testing.expect(note_sources.focus == null);
    const agent_sources = note_sources.sources();
    const fail_call: notes.Call = .{
        .name = "bash",
        .args_json = "{}",
        .text = "error: quokka renderer glyph atlas overflowed beyond texture\n",
        .is_error = true,
    };
    const want = try Hints.line(arena, saved.id, clock.wall, "Atlas overflow", "grow the atlas");
    try testing.expectEqualStrings(
        want,
        try agent_sources.vtable.lesson(agent_sources.context, arena, fail_call),
    );
    // Repeat before fold does not spam.
    try testing.expectEqualStrings(
        "",
        try agent_sources.vtable.lesson(agent_sources.context, arena, fail_call),
    );
    try testing.expect(note_sources.lesson_hints.loaded);
    // Context fold resets seen state while keeping signature cache loaded.
    agent_sources.vtable.folded(agent_sources.context);
    try testing.expect(note_sources.lesson_hints.loaded);
    // Same failure after fold resurfaces the lesson.
    try testing.expectEqualStrings(
        want,
        try agent_sources.vtable.lesson(agent_sources.context, arena, fail_call),
    );
}

test "note sources: fold_plan and backend ledger_source surface active plan and step" {
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, ":memory:", .read_write, &refusal);
    defer db.close();
    var planner_db = try store.open(.planner, ":memory:", .read_write, &refusal);
    defer planner_db.close();
    var clock: FakeClock = .{ .wall = 10_000 };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    _ = (try planner.create(planner_db, "/proj", "s_1", "Keep goals intact", "", &.{
        .{ .title = "Step one", .who = "yw_child_1", .accept = &.{"all tests pass"} },
        .{ .title = "Step two" },
    }, 100)).ok;

    // Main session gets full active plan in fold_plan and backend ledger_source.
    var main_ns: NoteSources = .{
        .project_hints = .{ .io = testing.io, .root = "/nowhere" },
        .lesson_hints = .init(testing.allocator, testing.io, clock.clock(), null, "/nowhere"),
        .subagents = .init(testing.allocator, testing.io, clock.clock(), db, planner_db, "sup:s_1"),
    };
    defer main_ns.deinit();
    const main_src = main_ns.sources();
    const main_plan = try main_src.vtable.fold_plan(main_src.context, arena);
    try testing.expect(std.mem.find(u8, main_plan, "Keep goals intact") != null);
    try testing.expect(std.mem.find(u8, main_plan, "Remaining: 2 open step(s)") != null);
    const backend_ls = main_ns.ledger_source();
    const backend_state = try backend_ls.read_fn(backend_ls.context, arena);
    try testing.expect(std.mem.find(u8, backend_state, "Keep goals intact") != null);

    // Subagent assigned to step 1 gets its step + criteria in fold_plan.
    var child_ns: NoteSources = .{
        .project_hints = .{ .io = testing.io, .root = "/nowhere" },
        .lesson_hints = .init(testing.allocator, testing.io, clock.clock(), null, "/nowhere"),
        .subagents = .init(
            testing.allocator,
            testing.io,
            clock.clock(),
            db,
            planner_db,
            "yw_child_1",
        ),
    };
    defer child_ns.deinit();
    const child_src = child_ns.sources();
    const child_plan = try child_src.vtable.fold_plan(child_src.context, arena);
    try testing.expect(std.mem.find(u8, child_plan, "1. Step one") != null);
    try testing.expect(std.mem.find(u8, child_plan, "all tests pass") != null);
    try testing.expect(std.mem.find(u8, child_plan, "2. Step two") == null);
}

test "note sources: fold_runtime_state emits 0 bytes when empty and captures live workspace state" {
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, ":memory:", .read_write, &refusal);
    defer db.close();
    var planner_db = try store.open(.planner, ":memory:", .read_write, &refusal);
    defer planner_db.close();
    var clock: FakeClock = .{ .wall = 10_000 };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Empty NoteSources (including empty SessionStore) emits 0 bytes.
    var empty_store: codemode.SessionStore = .{};
    defer empty_store.deinit(testing.allocator);
    var empty_ns: NoteSources = .{
        .project_hints = .{ .io = testing.io, .root = "/nowhere" },
        .lesson_hints = .init(testing.allocator, testing.io, clock.clock(), null, "/nowhere"),
        .subagents = .init(
            testing.allocator,
            testing.io,
            clock.clock(),
            db,
            planner_db,
            "sup:s_rt",
        ),
        .session_store = &empty_store,
    };
    defer empty_ns.deinit();
    const empty_src = empty_ns.sources();
    try testing.expectEqualStrings(
        "",
        try empty_src.vtable.fold_runtime_state(empty_src.context, arena),
    );
    const empty_ls = empty_ns.ledger_source();
    try testing.expectEqualStrings("", try empty_ls.read_fn(empty_ls.context, arena));
    // 2. Seed live/unmerged runs, decisions, claims, skill, job, and dirty git repo.
    try db.exec(
        "INSERT INTO run (id, parent, name, state, created, ended, data, session, orchestrator)" ++
            " VALUES ('yw_live', 'sup:s_rt', 'lane-live', 'running', 100, 0, " ++
            "'{\"worktree\":true,\"wt_branch\":\"ymir/yw_live\",\"wt_path\":\"/wt/live\"}'," ++
            " 's_rt', 's_rt')," ++
            "('yw_unmerged', 'sup:s_rt', 'lane-done', 'done', 90, 95, " ++
            "'{\"worktree\":true,\"wt_branch\":\"ymir/yw_unmerged\",\"cleanup\":\"waiting\"}'," ++
            " 's_rt', 's_rt')," ++
            "('yw_clean', 'sup:s_rt', 'lane-merged', 'done', 80, 85, " ++
            "'{\"worktree\":true,\"wt_branch\":\"ymir/yw_clean\",\"cleanup\":\"done\"}'," ++
            " 's_rt', 's_rt')," ++
            "('yw_plain', 'sup:s_rt', 'lane-plain', 'done', 70, 75, '{\"worktree\":false}'," ++
            " 's_rt', 's_rt');",
    );
    try db.exec(
        "INSERT INTO decision (at, session, key, question, answer) VALUES " ++
            "(100, 's_rt', 'cache', 'Where to store fold blocks?', 'In message 0 only');",
    );
    try db.exec(
        "INSERT INTO claim (owner, pattern, at, note) VALUES " ++
            "('sup:s_rt', 'server/src/agent/fold.zig', 100, 'fold work');",
    );
    const plan_id = (try planner.create(planner_db, "/proj", "s_rt", "Fold plan", "", &.{
        .{ .title = "Implement" },
    }, 100)).ok;
    _ = try planner.decide(planner_db, plan_id, .{
        .n = 1,
        .what = "Use tags",
        .why = "Clean re-fold cut",
        .evidence = "Tests",
        .author = "sup:s_rt",
    }, 101);

    // Seed a temp skill + active SkillSession.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "SKILL.md",
        .data = "---\nname: zig-lang\n---\nUse Zig 0.17.\n",
    });
    const skill_path = try tmp.dir.realPathFileAlloc(testing.io, "SKILL.md", arena);
    const skill_mod = @import("skills.zig");
    const skill_entries = [_]skill_mod.Entry{
        .{
            .info = .{ .name = "zig-lang", .path = skill_path, .on = false },
            .hidden = false,
            .sub = false,
        },
    };
    var skill_sess: SkillSession = .init(testing.allocator, testing.io, &skill_entries);
    defer skill_sess.deinit();
    try testing.expect(!(try skill_sess.call(arena, "{\"load\":\"zig-lang\"}")).failed);

    // Seed a temp git repo on a feature branch with one dirty file.
    try tmp.dir.createDirPath(testing.io, "repo");
    const repo_path = try tmp.dir.realPathFileAlloc(testing.io, "repo", arena);
    const git_exec = @import("../subagent/git_exec.zig");
    _ = try git_exec.git(arena, testing.io, repo_path, &.{ "init", "-b", "feat/fold-test" });
    _ = try git_exec.git(
        arena,
        testing.io,
        repo_path,
        &.{ "config", "user.email", "t@example.com" },
    );
    _ = try git_exec.git(arena, testing.io, repo_path, &.{ "config", "user.name", "Test" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "repo/init.txt", .data = "hi\n" });
    _ = try git_exec.git(arena, testing.io, repo_path, &.{ "add", "init.txt" });
    _ = try git_exec.git(arena, testing.io, repo_path, &.{ "commit", "-m", "init" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "repo/dirty.zig", .data = "const x = 1;\n" });

    // Seed a running background job (and an ended job that must be excluded) in Procs.
    var procs: Procs = undefined;
    procs.io = testing.io;
    procs.mutex = .init;
    for (&procs.slots) |*slot| slot.* = .{};
    procs.slots[0].job = true;
    procs.slots[0].phase = .running;
    procs.slots[0].job_number = 1;
    procs.slots[0].pid = .init(4242);
    try procs.slots[0].command.appendSlice(arena, "sleep 30");
    procs.slots[1].job = true;
    procs.slots[1].phase = .ended;
    procs.slots[1].job_number = 2;
    try procs.slots[1].command.appendSlice(arena, "echo done");

    var live_store: codemode.SessionStore = .{};
    defer live_store.deinit(testing.allocator);
    for ([_][]const u8{ "zeta", "alpha", "mid" }) |k| {
        try live_store.values.put(
            testing.allocator,
            try testing.allocator.dupe(u8, k),
            try testing.allocator.dupe(u8, "\"v\""),
        );
    }

    var live_ns: NoteSources = .{
        .project_hints = .{ .io = testing.io, .root = repo_path },
        .lesson_hints = .init(testing.allocator, testing.io, clock.clock(), null, repo_path),
        .subagents = .init(
            testing.allocator,
            testing.io,
            clock.clock(),
            db,
            planner_db,
            "sup:s_rt",
        ),
        .skills = &skill_sess,
        .procs = &procs,
        .session_store = &live_store,
        .git_cwd = repo_path,
    };
    defer live_ns.deinit();
    const live_src = live_ns.sources();
    const rt = try live_src.vtable.fold_runtime_state(live_src.context, arena);
    try testing.expect(std.mem.startsWith(u8, rt, agent_fold.RUNTIME_HEAD));
    try testing.expect(std.mem.endsWith(u8, rt, agent_fold.RUNTIME_END));
    try testing.expect(
        std.mem.find(u8, rt, "yw_live (lane-live) [running] branch=ymir/yw_live") != null,
    );
    try testing.expect(
        std.mem.find(u8, rt, "yw_unmerged (lane-done) [done] branch=ymir/yw_unmerged") != null,
    );
    try testing.expect(std.mem.find(u8, rt, "yw_clean") == null);
    try testing.expect(std.mem.find(u8, rt, "yw_plain") == null);
    try testing.expect(std.mem.find(u8, rt, "Use tags") != null);
    try testing.expect(
        std.mem.find(u8, rt, "[cache] Where to store fold blocks? -> In message 0 only") != null,
    );
    try testing.expect(std.mem.find(u8, rt, "server/src/agent/fold.zig (fold work)") != null);
    try testing.expect(std.mem.find(u8, rt, "job #1") != null);
    try testing.expect(std.mem.find(u8, rt, "sleep 30") != null);
    try testing.expect(std.mem.find(u8, rt, "Store keys: alpha, mid, zeta") != null);
    try testing.expect(std.mem.find(u8, rt, "Git: feat/fold-test @ ") != null);
    try testing.expect(std.mem.find(u8, rt, "1 dirty: dirty.zig") != null);

    // Backend ledger_source includes both active skills and runtime state.
    const live_ls = live_ns.ledger_source();
    const backend_state = try live_ls.read_fn(live_ls.context, arena);
    try testing.expect(std.mem.find(u8, backend_state, "Active loaded skills: zig-lang") != null);
    try testing.expect(std.mem.find(u8, backend_state, "Use Zig 0.17.") != null);
    try testing.expect(std.mem.find(u8, backend_state, agent_fold.RUNTIME_HEAD) != null);

    // runtime_state_cut strips the block cleanly for deduplication on repeated folds.
    const stripped = try agent_fold.runtime_state_cut(arena, backend_state);
    try testing.expect(std.mem.find(u8, stripped, agent_fold.RUNTIME_HEAD) == null);
    try testing.expect(std.mem.find(u8, stripped, "Active loaded skills: zig-lang") != null);
}
