//! Deterministic handoff packet renderer, collector, and codemode verb `handoff{of=}`.
//! Builds a fixed, model-friendly resume packet from stored db and git state with no model call.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Writer = std.Io.Writer;
const sqlite = @import("../store/sqlite.zig");
const store = @import("../store/store.zig");
const transcript = @import("../agent/transcript.zig");
const run_module = @import("run.zig");
const db_module = @import("db.zig");
const planner = @import("planner.zig");
const journal = @import("../workflow/journal.zig");
const git_facts = @import("git_facts.zig");
const resume_note = @import("resume_note.zig");
const branch_ledger = @import("branch_ledger.zig");
const red_green = @import("red_green.zig");
const look = @import("look.zig");
const git_exec = @import("git_exec.zig");
const query_module = @import("query.zig");
const actor_module = @import("actor.zig");
const context_budget = @import("../codemode/context_budget.zig");
const Caller = @import("tools.zig").Caller;
const CheckOrigin = @import("result.zig").Check.Origin;

/// Maximum bytes kept for a single clipped line.
pub const LINE_BYTES_MAX: usize = 200;
/// Maximum bytes kept for the clipped brief text in the goal section.
pub const BRIEF_BYTES_MAX: usize = 400;
/// Maximum bytes kept for the typed result summary.
pub const SUMMARY_BYTES_MAX: usize = 400;
/// Maximum acceptance criteria rendered in the plan step section.
pub const CRITERIA_MAX: u32 = 16;
/// Maximum checks rendered in the typed result section.
pub const RESULT_CHECKS_MAX: u32 = 10;
/// Maximum issues rendered in the typed result section.
pub const RESULT_ISSUES_MAX: u32 = 10;
/// Maximum not_checked items rendered in the typed result section.
pub const RESULT_NOT_CHECKED_MAX: u32 = 10;
/// Maximum workflow journal steps rendered.
pub const JOURNAL_STEPS_MAX: u32 = 20;
/// Maximum uncommitted file paths rendered.
pub const UNCOMMITTED_MAX: u32 = 20;
/// Maximum recorded checks rendered in the last checks section.
pub const CHECKS_MAX: u32 = 10;
/// Maximum open questions rendered.
pub const OPEN_QUESTIONS_MAX: u32 = 10;
/// Maximum decisions_needed items rendered.
pub const DECISIONS_NEEDED_MAX: u32 = 10;
/// Maximum unread mail items rendered.
pub const MAIL_MAX: u32 = 10;
/// Maximum child runs rendered in the children ledger.
pub const CHILDREN_MAX: u32 = 20;
/// Maximum residue entries rendered.
pub const RESIDUE_MAX: u32 = 20;
/// Maximum transcript messages rendered.
pub const MESSAGES_MAX: u32 = 12;

/// Closed set of transcript message roles rendered in the last messages section.
pub const MessageRole = resume_note.MessageRole;

/// Closed set of child review or evaluation verdicts shown in the children ledger.
pub const ChildVerdict = enum {
    none,
    approve,
    changes,
    pass,
    fail,
};

pub const Criterion = struct {
    n: u32,
    text: []const u8,
    pass: ?bool = null,
    note: []const u8 = "",
};

pub const PlanStep = struct {
    plan_id: i64 = 0,
    step_n: u32 = 0,
    title: []const u8 = "",
    state: planner.StepState = .todo,
    criteria: []const Criterion = &.{},
    criteria_more: u32 = 0,
};

pub const CheckEntry = struct {
    cmd: []const u8,
    exit: i64,
    origin: CheckOrigin = .claim,
};

pub const TypedResult = struct {
    status: run_module.Report = .none,
    summary: []const u8 = "",
    checks: []const CheckEntry = &.{},
    checks_more: u32 = 0,
    issues: []const []const u8 = &.{},
    issues_more: u32 = 0,
    not_checked: []const []const u8 = &.{},
    not_checked_more: u32 = 0,
};

pub const JournalStep = struct {
    n: u32,
    verb: journal.Verb,
    state: journal.State,
    child: []const u8 = "",
    cause: journal.Cause = .none,
    attempt: u32 = 1,
};

pub const GitState = struct {
    branch: []const u8 = "",
    tip: []const u8 = "",
    base: []const u8 = "",
    ahead: ?u32 = null,
    behind: ?u32 = null,
    diff_files: ?u32 = null,
    diff_add: ?u32 = null,
    diff_del: ?u32 = null,
};

pub const MailItem = struct {
    id: i64,
    from: []const u8,
    text: []const u8,
};

pub const ChildEntry = struct {
    id: []const u8,
    kind: run_module.TaskKind,
    state: run_module.State,
    verdict: ChildVerdict = .none,
};

pub const ResidueEntry = struct {
    child_id: []const u8,
    worktree: []const u8 = "",
    branch: []const u8 = "",
};

pub const MessageEntry = struct {
    role: MessageRole,
    text: []const u8,
};

/// Pure data packet rendered into a deterministic resume text with no db or io calls.
pub const Packet = struct {
    run_id: []const u8 = "",
    task: []const u8 = "",
    brief: []const u8 = "",
    role: ?run_module.Role = null,
    kind: ?run_module.TaskKind = null,
    state: ?run_module.State = null,
    end_cause: run_module.EndCause = .none,
    end_error: []const u8 = "",
    plan_step: ?PlanStep = null,
    typed_result: ?TypedResult = null,
    journal_steps: []const JournalStep = &.{},
    journal_steps_more: u32 = 0,
    git: ?GitState = null,
    uncommitted: []const []const u8 = &.{},
    uncommitted_more: u32 = 0,
    last_checks: []const CheckEntry = &.{},
    last_checks_more: u32 = 0,
    open_questions: []const []const u8 = &.{},
    open_questions_more: u32 = 0,
    decisions_needed: []const []const u8 = &.{},
    decisions_needed_more: u32 = 0,
    unread_mail: []const MailItem = &.{},
    unread_mail_more: u32 = 0,
    children: []const ChildEntry = &.{},
    children_more: u32 = 0,
    residue: []const ResidueEntry = &.{},
    residue_more: u32 = 0,
    messages: []const MessageEntry = &.{},
    messages_more: u32 = 0,
};

pub const RenderError = error{ OutOfMemory, WriteFailed };
pub const CollectError = db_module.Error || store.OpenError || journal.Error;

pub const REFUSED_ROLE =
    "handoff: only main, oracle or an orchestrator may build a handoff packet.";
pub const REFUSED_OF_REQUIRED = "handoff: of is required: handoff{of=\"<run id>\"}";
pub const REFUSED_NOT_OWNED_FMT = "handoff: {s} is not a run you own or command.";

/// Arguments for the `handoff{of=RUN}` coordination verb.
pub const Args = struct {
    of: []const u8 = "",
};

/// Context supplied by `Coordinator` for `handoff{of=RUN}`.
pub const Place = struct {
    project: sqlite.Db,
    planner: ?sqlite.Db = null,
    caller: Caller,
    io: ?Io = null,
    query: query_module.Place,
};

/// Result returned by `handoff{of=RUN}`.
pub const Result = struct {
    text: []const u8,
    details_json: []const u8 = "",
    failed: bool = false,
};

/// Executes `handoff{of=RUN}` after checking caller role and owner/ancestor admission.
pub fn run(place: Place, arena: Allocator, args: Args) CollectError!Result {
    switch (place.caller.role) {
        .main, .oracle, .orchestrator, .workflow => {},
        .subagent, .reviewer, .specialist, .consultant => return .{
            .text = REFUSED_ROLE,
            .failed = true,
        },
    }
    const target = std.mem.trim(u8, args.of, " \t\r\n");
    if (target.len == 0) return .{
        .text = REFUSED_OF_REQUIRED,
        .failed = true,
    };
    if (!try caller_owns_or_ancestor(place.project, place.caller, target)) {
        return .{
            .text = try arena.print(REFUSED_NOT_OWNED_FMT, .{target}),
            .failed = true,
        };
    }
    const session_db_path = try query_module.session_path(place.query, arena, target);
    const packet = (try collect(.{
        .project = place.project,
        .planner = place.planner,
        .io = place.io,
        .session_db_path = session_db_path,
    }, arena, target)) orelse return .{
        .text = try arena.print(REFUSED_NOT_OWNED_FMT, .{target}),
        .failed = true,
    };
    const rendered = try render(arena, &packet);
    const details = try std.json.Stringify.valueAlloc(arena, .{
        .run = target,
        .text = rendered,
    }, .{});
    return .{
        .text = rendered,
        .details_json = details,
    };
}

fn caller_owns_or_ancestor(
    project: sqlite.Db,
    caller: Caller,
    target: []const u8,
) sqlite.Error!bool {
    switch (caller.role) {
        .main, .oracle => {
            const bare = if (std.mem.startsWith(u8, caller.id, "sup:"))
                caller.id["sup:".len..]
            else
                caller.session;
            var stmt = try project.prepare(
                \\WITH RECURSIVE chain(id, parent, session, depth) AS (
                \\  SELECT id, parent, session, 0 FROM run WHERE id = ?1
                \\  UNION ALL
                \\  SELECT r.id, r.parent, r.session, c.depth + 1
                \\  FROM run r JOIN chain c ON r.id = c.parent
                \\  WHERE c.depth < ?5
                \\)
                \\SELECT 1 FROM chain
                \\WHERE (?2 <> '' AND (parent = ?2 OR session = ?2))
                \\   OR (?3 <> '' AND (parent = ?3 OR session = ?3))
                \\   OR (?4 <> '' AND (parent = ?4 OR session = ?4))
                \\LIMIT 1
            );
            defer stmt.finalize();
            try stmt.bind_text(1, target);
            try stmt.bind_text(2, caller.id);
            try stmt.bind_text(3, bare);
            try stmt.bind_text(4, caller.session);
            try stmt.bind_int(5, actor_module.DEPTH_MAX);
            return stmt.step();
        },
        .orchestrator, .workflow => {
            if (std.mem.eql(u8, target, caller.id)) {
                var self_stmt = try project.prepare("SELECT 1 FROM run WHERE id = ?1 LIMIT 1");
                defer self_stmt.finalize();
                try self_stmt.bind_text(1, target);
                return self_stmt.step();
            }
            // A workflow owned by an orchestrator may also handoff runs belonging to that same
            // orchestrator (e.g. a follow-up rework workflow handing off a prior lane child).
            var orch_parent_buf: [128]u8 = undefined;
            var orch_parent: []const u8 = "";
            if (caller.role == .workflow) {
                var p_stmt = try project.prepare(
                    "SELECT p.id FROM run c JOIN run p ON p.id = c.parent " ++
                        "WHERE c.id = ?1 AND json_extract(p.data, '$.role') = 'orchestrator' " ++
                        "LIMIT 1",
                );
                defer p_stmt.finalize();
                try p_stmt.bind_text(1, caller.id);
                if (try p_stmt.step()) {
                    const pid = p_stmt.column_text(0);
                    if (pid.len > 0 and pid.len <= orch_parent_buf.len) {
                        @memcpy(orch_parent_buf[0..pid.len], pid);
                        orch_parent = orch_parent_buf[0..pid.len];
                    }
                }
            }
            var stmt = try project.prepare(
                \\WITH RECURSIVE chain(parent, depth) AS (
                \\  SELECT parent, 1 FROM run WHERE id = ?1
                \\  UNION ALL
                \\  SELECT r.parent, c.depth + 1 FROM run r JOIN chain c ON r.id = c.parent
                \\  WHERE c.depth < ?4
                \\)
                \\SELECT 1 FROM chain WHERE parent = ?2 OR (?3 <> '' AND parent = ?3) LIMIT 1
            );
            defer stmt.finalize();
            try stmt.bind_text(1, target);
            try stmt.bind_text(2, caller.id);
            try stmt.bind_text(3, orch_parent);
            try stmt.bind_int(4, actor_module.DEPTH_MAX);
            return stmt.step();
        },
        .subagent, .reviewer, .specialist, .consultant => return false,
    }
}

/// Appends the rendered handoff packet of `run_id` after `note`, keeping `note` bytes intact.
pub fn append_after_note(
    place: CollectPlace,
    arena: Allocator,
    run_id: []const u8,
    note: []const u8,
) error{OutOfMemory}![]const u8 {
    const packet = (collect(place, arena, run_id) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return note,
    }) orelse return note;
    const text = try render(arena, &packet);
    if (text.len == 0) return note;
    if (note.len == 0) return text;
    return arena.print("{s}\n\n{s}", .{ note, text });
}

/// Data handles supplied to `collect` to fill a `Packet` for one run.
pub const CollectPlace = struct {
    project: sqlite.Db,
    planner: ?sqlite.Db = null,
    io: ?Io = null,
    /// Optional transcript log for the target run.
    log: ?transcript.Log = null,
    /// Optional path to the target run's `session.db` when `log` is null.
    session_db_path: []const u8 = "",
};

const VERDICT_MAP = std.StaticStringMap(ChildVerdict).initComptime(.{
    .{ "approve", .approve },
    .{ "changes", .changes },
    .{ "pass", .pass },
    .{ "fail", .fail },
});

/// Collects a `Packet` for `run_id` from stored db, git, and transcript state.
/// Returns null when `run_id` is not in the project db. Missing git leaves git sections empty.
pub fn collect(
    place: CollectPlace,
    arena: Allocator,
    run_id: []const u8,
) CollectError!?Packet {
    const row = (try db_module.run_get(place.project, arena, run_id)) orelse return null;
    var packet: Packet = .{
        .run_id = row.id,
        .task = row.task,
        .brief = task_tail(row.task),
        .role = row.role,
        .kind = row.kind,
        .state = row.state,
        .end_cause = row.cause,
        .end_error = row.@"error",
    };

    try collect_plan_step(place, arena, &row, &packet);
    try collect_typed_result(place.project, arena, row.id, &packet);
    try collect_journal(place.project, arena, row.id, &packet);
    try collect_git(place.io, arena, &row, &packet);
    try collect_last_checks(place.project, arena, row.id, &packet);
    try collect_unread_mail(place.project, arena, row.id, &packet);
    try collect_children_and_residue(place, arena, &row, &packet);
    try collect_messages(place, arena, &packet);
    return packet;
}

fn task_tail(task: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, task, " \t\r\n");
    const nl = std.mem.findScalar(u8, trimmed, '\n') orelse return "";
    return std.mem.trim(u8, trimmed[nl + 1 ..], " \t\r\n");
}

fn collect_plan_step(
    place: CollectPlace,
    arena: Allocator,
    row: *const run_module.Run,
    packet: *Packet,
) error{OutOfMemory}!void {
    const plan_db = place.planner orelse return;
    if (row.plan <= 0 or row.step == 0) return;
    const plan = (planner.load(plan_db, arena, row.plan) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    }) orelse return;
    if (row.step > plan.steps.len) return;
    const step = plan.steps[row.step - 1];
    if (step.brief.len > 0) {
        packet.brief = step.brief;
    } else if (step.summary.len > 0 and packet.brief.len == 0) {
        packet.brief = step.summary;
    }
    const win = head_window(step.criteria.len, CRITERIA_MAX);
    const items = try arena.alloc(Criterion, win.shown);
    for (step.criteria[0..win.shown], items, 0..) |crit, *slot, idx| {
        slot.* = .{
            .n = @intCast(idx + 1),
            .text = crit.text,
            .pass = crit.pass,
            .note = crit.note,
        };
    }
    packet.plan_step = .{
        .plan_id = plan.id,
        .step_n = step.n,
        .title = step.title,
        .state = step.state,
        .criteria = items,
        .criteria_more = win.cut,
    };
}

fn latest_result_json(
    project: sqlite.Db,
    arena: Allocator,
    run_id: []const u8,
) (db_module.Error || store.OpenError)!?[]const u8 {
    var refusal: store.Refusal = .{};
    try store.ensure(project, store.schema.in_place.run_result, &refusal);
    var stmt = try project.prepare(
        "SELECT data FROM run_result WHERE run = ?1 ORDER BY at DESC LIMIT 1",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, run_id);
    if (!try stmt.step()) return null;
    return try arena.dupe(u8, stmt.column_text(0));
}

fn collect_typed_result(
    project: sqlite.Db,
    arena: Allocator,
    run_id: []const u8,
    packet: *Packet,
) (db_module.Error || store.OpenError)!void {
    const raw = (try latest_result_json(project, arena, run_id)) orelse return;
    const val = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
    if (val != .object) return;
    const obj = val.object;

    var tr: TypedResult = .{};
    if (obj.get("status")) |sv| {
        if (sv == .string) {
            if (std.meta.stringToEnum(run_module.Report, sv.string)) |st| tr.status = st;
        }
    }
    if (obj.get("summary")) |sum| {
        if (sum == .string) tr.summary = sum.string;
    }
    if (obj.get("checks")) |cv| {
        if (cv == .array) {
            const parsed = try parse_check_entries(arena, cv.array.items, RESULT_CHECKS_MAX);
            tr.checks = parsed.items;
            tr.checks_more = parsed.more;
        }
    }
    if (obj.get("issues")) |iv| {
        const parsed = try parse_string_list(arena, iv, RESULT_ISSUES_MAX);
        tr.issues = parsed.items;
        tr.issues_more = parsed.more;
    }
    if (obj.get("not_checked")) |nv| {
        const parsed = try parse_string_list(arena, nv, RESULT_NOT_CHECKED_MAX);
        tr.not_checked = parsed.items;
        tr.not_checked_more = parsed.more;
    }
    packet.typed_result = tr;

    const nested = if (obj.get("result")) |rv| (if (rv == .object) rv.object else null) else null;
    const oq_val = if (nested) |n|
        (n.get("open_questions") orelse obj.get("open_questions"))
    else
        obj.get("open_questions");
    if (oq_val) |v| {
        const parsed = try parse_string_list(arena, v, OPEN_QUESTIONS_MAX);
        packet.open_questions = parsed.items;
        packet.open_questions_more = parsed.more;
    }
    const dn_val = if (nested) |n|
        (n.get("decisions_needed") orelse obj.get("decisions_needed"))
    else
        obj.get("decisions_needed");
    if (dn_val) |v| {
        const parsed = try parse_string_list(arena, v, DECISIONS_NEEDED_MAX);
        packet.decisions_needed = parsed.items;
        packet.decisions_needed_more = parsed.more;
    }
}

fn parse_check_entries(
    arena: Allocator,
    values: []const std.json.Value,
    max: u32,
) error{OutOfMemory}!struct { items: []const CheckEntry, more: u32 } {
    var list: std.ArrayList(CheckEntry) = .empty;
    var more: u32 = 0;
    for (values) |entry| {
        if (entry != .object) continue;
        const cmd_val = entry.object.get("cmd") orelse continue;
        if (cmd_val != .string or cmd_val.string.len == 0) continue;
        const exit_val: i64 = if (entry.object.get("exit")) |ev| switch (ev) {
            .integer => |n| n,
            else => 0,
        } else 0;
        // A row with no origin, or with one this build does not know, is a claim: the label
        // says no more than the stored row proves.
        const origin: CheckOrigin = if (entry.object.get("origin")) |ov| switch (ov) {
            .string => |word| std.meta.stringToEnum(CheckOrigin, word) orelse .claim,
            else => .claim,
        } else .claim;
        if (list.items.len < max) {
            try list.append(arena, .{ .cmd = cmd_val.string, .exit = exit_val, .origin = origin });
        } else {
            more +|= 1;
        }
    }
    return .{ .items = list.items, .more = more };
}

fn parse_string_list(
    arena: Allocator,
    value: std.json.Value,
    max: u32,
) error{OutOfMemory}!struct { items: []const []const u8, more: u32 } {
    if (value != .array) return .{ .items = &.{}, .more = 0 };
    var list: std.ArrayList([]const u8) = .empty;
    var more: u32 = 0;
    for (value.array.items) |entry| {
        if (entry != .string) continue;
        const trimmed = std.mem.trim(u8, entry.string, " \t\r\n");
        if (trimmed.len == 0) continue;
        if (list.items.len < max) {
            try list.append(arena, trimmed);
        } else {
            more +|= 1;
        }
    }
    return .{ .items = list.items, .more = more };
}

fn collect_journal(
    project: sqlite.Db,
    arena: Allocator,
    run_id: []const u8,
    packet: *Packet,
) journal.Error!void {
    const rows = try journal.journal_load(project, arena, run_id);
    if (rows.len == 0) return;
    const win = tail_window(rows.len, JOURNAL_STEPS_MAX);
    const slice = rows[win.start..];
    const items = try arena.alloc(JournalStep, slice.len);
    for (slice, items) |row, *slot| {
        slot.* = .{
            .n = row.n,
            .verb = row.verb,
            .state = row.state,
            .child = row.child,
            .cause = row.cause,
            .attempt = row.attempt,
        };
    }
    packet.journal_steps = items;
    packet.journal_steps_more = win.cut;
}

fn collect_git(
    io_opt: ?Io,
    arena: Allocator,
    row: *const run_module.Run,
    packet: *Packet,
) error{OutOfMemory}!void {
    const io = io_opt orelse return;
    const dir = if (row.wt_path.len > 0 and resume_note.path_exists(io, row.wt_path))
        row.wt_path
    else
        row.cwd;
    const info = (try resume_note.worktree_read(
        arena,
        io,
        dir,
        row.wt_branch,
        row.wt_base,
        UNCOMMITTED_MAX,
    )) orelse return;
    packet.git = .{
        .branch = info.branch,
        .tip = info.facts.head,
        .base = info.base,
        .ahead = info.ahead orelse info.facts.ahead,
        .behind = info.facts.behind,
        .diff_files = info.facts.diff_files,
        .diff_add = info.facts.diff_add,
        .diff_del = info.facts.diff_del,
    };
    packet.uncommitted = info.uncommitted;
    packet.uncommitted_more = info.uncommitted_more;
}

fn collect_last_checks(
    project: sqlite.Db,
    arena: Allocator,
    run_id: []const u8,
    packet: *Packet,
) (db_module.Error || store.OpenError)!void {
    var refusal: store.Refusal = .{};
    try store.ensure(project, store.schema.in_place.run_test, &refusal);
    try store.ensure(project, store.schema.in_place.run_test_run, &refusal);
    var stmt = try project.prepare(
        \\SELECT data FROM run_test
        \\WHERE run = ?1 AND coalesce(json_extract(data, '$.ran'), 1) != 0
        \\ORDER BY at DESC, rowid DESC
        \\LIMIT ?2
    );
    defer stmt.finalize();
    try stmt.bind_text(1, run_id);
    try stmt.bind_int(2, db_module.ROWS_MAX);

    var rev: std.ArrayList(CheckEntry) = .empty;
    var more: u32 = 0;
    while (try stmt.step()) {
        const record = std.json.parseFromSliceLeaky(
            red_green.Record,
            arena,
            stmt.column_text(0),
            .{ .allocate = .alloc_always, .ignore_unknown_fields = true },
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (!record.ran) continue;
        if (rev.items.len < CHECKS_MAX) {
            const raw_cmd = try red_green.record_cmd(arena, record);
            const cmd = if (raw_cmd.len > 0) raw_cmd else @tagName(record.kind);
            try rev.append(arena, .{ .cmd = cmd, .exit = record.exit, .origin = .recorded });
        } else {
            more +|= 1;
        }
    }
    if (rev.items.len == 0) return;
    std.mem.reverse(CheckEntry, rev.items);
    packet.last_checks = rev.items;
    packet.last_checks_more = more;
}

fn collect_unread_mail(
    project: sqlite.Db,
    arena: Allocator,
    run_id: []const u8,
    packet: *Packet,
) db_module.Error!void {
    var stmt = try project.prepare(
        "SELECT id, sender, text FROM mail " ++
            "WHERE recipient = ?1 AND read = 0 ORDER BY id ASC LIMIT ?2",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, run_id);
    try stmt.bind_int(2, db_module.ROWS_MAX);

    var list: std.ArrayList(MailItem) = .empty;
    var more: u32 = 0;
    while (try stmt.step()) {
        if (list.items.len < MAIL_MAX) {
            try list.append(arena, .{
                .id = stmt.column_int(0),
                .from = try arena.dupe(u8, stmt.column_text(1)),
                .text = try arena.dupe(u8, stmt.column_text(2)),
            });
        } else {
            more +|= 1;
        }
    }
    packet.unread_mail = list.items;
    packet.unread_mail_more = more;
}

fn collect_children_and_residue(
    place: CollectPlace,
    arena: Allocator,
    parent_run: *const run_module.Run,
    packet: *Packet,
) (db_module.Error || store.OpenError)!void {
    var stmt = try place.project.prepare(
        "SELECT data FROM run WHERE parent = ?1 ORDER BY created ASC, id ASC LIMIT ?2",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, parent_run.id);
    try stmt.bind_int(2, db_module.ROWS_MAX);

    var children: std.ArrayList(ChildEntry) = .empty;
    var children_more: u32 = 0;
    var residue: std.ArrayList(ResidueEntry) = .empty;
    var residue_more: u32 = 0;

    while (try stmt.step()) {
        const child = run_module.Run.decode(arena, stmt.column_text(0)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (children.items.len < CHILDREN_MAX) {
            const verdict = try child_verdict(place.project, arena, &child);
            try children.append(arena, .{
                .id = child.id,
                .kind = child.kind,
                .state = child.state,
                .verdict = verdict,
            });
        } else {
            children_more +|= 1;
        }
        if (child.state.terminal()) {
            const wt = if (child.wt_path.len > 0 and
                (if (place.io) |io| resume_note.path_exists(io, child.wt_path) else true))
                child.wt_path
            else
                "";
            const br = try residue_branch(place.io, arena, parent_run, &child);
            if (wt.len > 0 or br.len > 0) {
                if (residue.items.len < RESIDUE_MAX) {
                    try residue.append(arena, .{
                        .child_id = child.id,
                        .worktree = wt,
                        .branch = br,
                    });
                } else {
                    residue_more +|= 1;
                }
            }
        }
    }
    packet.children = children.items;
    packet.children_more = children_more;
    packet.residue = residue.items;
    packet.residue_more = residue_more;
}

fn child_verdict(
    project: sqlite.Db,
    arena: Allocator,
    child: *const run_module.Run,
) (db_module.Error || store.OpenError)!ChildVerdict {
    const branch_row = branch_ledger.get(project, arena, child.id) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    if (branch_row) |row| {
        if (row.verdict) |v| return switch (v) {
            .approve => .approve,
            .changes => .changes,
        };
    }
    const raw = (try latest_result_json(project, arena, child.id)) orelse return .none;
    const val = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .none,
        };
    if (val != .object) return .none;
    if (val.object.get("result")) |rv| {
        if (rv == .object) {
            if (rv.object.get("verdict")) |vv| {
                if (vv == .string) return VERDICT_MAP.get(vv.string) orelse .none;
            }
        }
    }
    return .none;
}

fn residue_branch(
    io_opt: ?Io,
    arena: Allocator,
    parent_run: *const run_module.Run,
    child: *const run_module.Run,
) error{OutOfMemory}![]const u8 {
    if (child.wt_branch.len == 0) return "";
    const io = io_opt orelse return child.wt_branch;
    const repo_dir = if (child.wt_repo.len > 0 and resume_note.path_exists(io, child.wt_repo))
        child.wt_repo
    else if (child.cwd.len > 0 and resume_note.path_exists(io, child.cwd))
        child.cwd
    else if (parent_run.cwd.len > 0 and resume_note.path_exists(io, parent_run.cwd))
        parent_run.cwd
    else
        return "";
    const ref_name = try arena.print("refs/heads/{s}", .{child.wt_branch});
    const out = try git_exec.git(arena, io, repo_dir, &.{
        "rev-parse", "--verify", "--quiet", ref_name,
    });
    return if (out != null) child.wt_branch else "";
}

fn collect_messages(
    place: CollectPlace,
    arena: Allocator,
    packet: *Packet,
) error{OutOfMemory}!void {
    var rows_log: look.RowsLog = .{ .rows = &.{} };
    const log_opt: ?transcript.Log = if (place.log) |l|
        l
    else if (place.session_db_path.len > 0) blk: {
        const rows = look.read_rows(arena, place.session_db_path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => break :blk null,
        };
        rows_log = .{ .rows = rows };
        break :blk rows_log.log();
    } else null;
    const log = log_opt orelse return;
    const seen = try resume_note.transcript_read_messages(arena, log, MESSAGES_MAX);
    if (seen.messages.len == 0 and seen.messages_more == 0) return;
    const items = try arena.alloc(MessageEntry, seen.messages.len);
    for (seen.messages, items) |msg, *slot| {
        slot.* = .{ .role = msg.role, .text = msg.text };
    }
    packet.messages = items;
    packet.messages_more = seen.messages_more;
}

/// Renders `packet` into `arena` with no db or io access.
pub fn render(arena: Allocator, packet: *const Packet) error{OutOfMemory}![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    write(&out.writer, packet) catch return error.OutOfMemory;
    return out.written();
}

/// Writes the rendered `packet` to `w`. Empty sections print nothing.
pub fn write(w: *Writer, packet: *const Packet) Writer.Error!void {
    var wrote = false;
    if (packet.run_id.len > 0) {
        try section_sep(w, &wrote);
        try w.print("[handoff {s}]", .{packet.run_id});
    }
    try write_goal(w, &wrote, packet.task, packet.brief);
    try write_role_kind(w, &wrote, packet.role, packet.kind);
    try write_state(w, &wrote, packet.state, packet.end_cause, packet.end_error);
    if (packet.plan_step) |step| try write_plan_step(w, &wrote, step);
    if (packet.typed_result) |tr| try write_typed_result(w, &wrote, tr);
    try write_journal(w, &wrote, packet.journal_steps, packet.journal_steps_more);
    if (packet.git) |git_state| try write_git(w, &wrote, git_state);
    try write_string_section(
        w,
        &wrote,
        "Uncommitted files:",
        packet.uncommitted,
        UNCOMMITTED_MAX,
        packet.uncommitted_more,
    );
    try write_last_checks(w, &wrote, packet.last_checks, packet.last_checks_more);
    try write_string_section(
        w,
        &wrote,
        "Open questions:",
        packet.open_questions,
        OPEN_QUESTIONS_MAX,
        packet.open_questions_more,
    );
    try write_string_section(
        w,
        &wrote,
        "Decisions needed:",
        packet.decisions_needed,
        DECISIONS_NEEDED_MAX,
        packet.decisions_needed_more,
    );
    try write_unread_mail(w, &wrote, packet.unread_mail, packet.unread_mail_more);
    try write_children(w, &wrote, packet.children, packet.children_more);
    try write_residue(w, &wrote, packet.residue, packet.residue_more);
    try write_messages(w, &wrote, packet.messages, packet.messages_more);
}

fn section_sep(w: *Writer, wrote: *bool) Writer.Error!void {
    if (wrote.*) try w.writeByte('\n');
    wrote.* = true;
}

fn first_line_trimmed(text: []const u8) []const u8 {
    var trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (std.mem.findAny(u8, trimmed, "\r\n")) |at| {
        trimmed = std.mem.trimEnd(u8, trimmed[0..at], " \t");
    }
    return trimmed;
}

fn utf8_cut_end(text: []const u8, max_bytes: usize) usize {
    if (text.len <= max_bytes) return text.len;
    var end = max_bytes;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return end;
}

fn write_clipped_line(w: *Writer, text: []const u8, max_bytes: usize) Writer.Error!void {
    const line = first_line_trimmed(text);
    if (line.len <= max_bytes) return w.writeAll(line);
    const end = utf8_cut_end(line, max_bytes);
    try w.writeAll(line[0..end]);
    try w.writeAll("...");
}

fn write_clipped_inline(w: *Writer, text: []const u8, max_bytes: usize) Writer.Error!void {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    var emitted: usize = 0;
    var prev_space = false;
    var index: usize = 0;
    while (index < trimmed.len) {
        const byte = trimmed[index];
        if (byte == ' ' or byte == '\t' or byte == '\r' or byte == '\n') {
            prev_space = true;
            index += 1;
            continue;
        }
        const cp_len = std.unicode.utf8ByteSequenceLength(byte) catch 1;
        const step = @min(cp_len, trimmed.len - index);
        const need = step + @as(usize, if (prev_space and emitted > 0) 1 else 0);
        if (emitted + need > max_bytes) {
            try w.writeAll("...");
            return;
        }
        if (prev_space and emitted > 0) {
            try w.writeByte(' ');
            emitted += 1;
        }
        prev_space = false;
        try w.writeAll(trimmed[index .. index + step]);
        emitted += step;
        index += step;
    }
}

fn write_more(w: *Writer, count: u32) Writer.Error!void {
    if (count > 0) try w.print("\n  ({d} more)", .{count});
}

fn head_window(total: usize, max: u32) struct { shown: usize, cut: u32 } {
    const limit: usize = @intCast(max);
    if (total <= limit) return .{ .shown = total, .cut = 0 };
    const cut: u32 = @intCast(@min(total - limit, std.math.maxInt(u32)));
    return .{ .shown = limit, .cut = cut };
}

fn tail_window(total: usize, max: u32) struct { start: usize, cut: u32 } {
    const limit: usize = @intCast(max);
    if (total <= limit) return .{ .start = 0, .cut = 0 };
    const start = total - limit;
    const cut: u32 = @intCast(@min(start, std.math.maxInt(u32)));
    return .{ .start = start, .cut = cut };
}

fn write_goal(
    w: *Writer,
    wrote: *bool,
    task: []const u8,
    brief: []const u8,
) Writer.Error!void {
    const title = first_line_trimmed(task);
    const trimmed_brief = std.mem.trim(u8, brief, " \t\r\n");
    if (title.len == 0 and trimmed_brief.len == 0) return;
    try section_sep(w, wrote);
    try w.writeAll("Goal:");
    if (title.len > 0) {
        try w.writeAll("\n  ");
        try write_clipped_line(w, title, LINE_BYTES_MAX);
    }
    if (trimmed_brief.len > 0) {
        try w.writeAll("\n  Brief: ");
        try write_clipped_inline(w, trimmed_brief, BRIEF_BYTES_MAX);
    }
}

fn write_role_kind(
    w: *Writer,
    wrote: *bool,
    role: ?run_module.Role,
    kind: ?run_module.TaskKind,
) Writer.Error!void {
    if (role == null and kind == null) return;
    try section_sep(w, wrote);
    if (role) |r| {
        if (kind) |k| {
            try w.print("Role: {t} ({t})", .{ r, k });
        } else {
            try w.print("Role: {t}", .{r});
        }
    } else if (kind) |k| {
        try w.print("Kind: {t}", .{k});
    }
}

fn write_state(
    w: *Writer,
    wrote: *bool,
    state: ?run_module.State,
    cause: run_module.EndCause,
    end_error: []const u8,
) Writer.Error!void {
    const err_line = first_line_trimmed(end_error);
    if (state == null and cause == .none and err_line.len == 0) return;
    try section_sep(w, wrote);
    try w.writeAll("State:");
    if (state) |s| try w.print(" {t}", .{s});
    if (cause != .none) try w.print(" ({t})", .{cause});
    if (err_line.len > 0) {
        try w.writeAll(": ");
        try write_clipped_line(w, err_line, LINE_BYTES_MAX);
    }
}

fn write_plan_step(w: *Writer, wrote: *bool, step: PlanStep) Writer.Error!void {
    try section_sep(w, wrote);
    try w.print("Plan step:\n  plan {d} step {d} [{t}]", .{
        step.plan_id,
        step.step_n,
        step.state,
    });
    const title = first_line_trimmed(step.title);
    if (title.len > 0) {
        try w.writeAll(": ");
        try write_clipped_line(w, title, LINE_BYTES_MAX);
    }
    const win = head_window(step.criteria.len, CRITERIA_MAX);
    for (step.criteria[0..win.shown]) |item| {
        const mark = if (item.pass) |p| (if (p) "pass" else "fail") else "open";
        try w.print("\n  - [{s}] #{d}: ", .{ mark, item.n });
        try write_clipped_line(w, item.text, LINE_BYTES_MAX);
        const note = first_line_trimmed(item.note);
        if (note.len > 0) {
            try w.writeAll(" (");
            try write_clipped_line(w, note, LINE_BYTES_MAX);
            try w.writeByte(')');
        }
    }
    try write_more(w, win.cut +| step.criteria_more);
}

fn write_typed_result(w: *Writer, wrote: *bool, tr: TypedResult) Writer.Error!void {
    const summary = std.mem.trim(u8, tr.summary, " \t\r\n");
    const has_checks = tr.checks.len > 0 or tr.checks_more > 0;
    const has_issues = tr.issues.len > 0 or tr.issues_more > 0;
    const has_not_checked = tr.not_checked.len > 0 or tr.not_checked_more > 0;
    if (tr.status == .none and summary.len == 0 and !has_checks and
        !has_issues and !has_not_checked)
    {
        return;
    }
    try section_sep(w, wrote);
    try w.writeAll("Typed result:");
    if (tr.status != .none) try w.print("\n  status: {t}", .{tr.status});
    if (summary.len > 0) {
        try w.writeAll("\n  summary: ");
        try write_clipped_inline(w, summary, SUMMARY_BYTES_MAX);
    }
    if (has_checks) {
        try w.writeAll("\n  checks:");
        const win = head_window(tr.checks.len, RESULT_CHECKS_MAX);
        for (tr.checks[0..win.shown]) |entry| {
            try w.print("\n  - exit {d} ({t}): ", .{ entry.exit, entry.origin });
            try write_clipped_line(w, entry.cmd, LINE_BYTES_MAX);
        }
        try write_more(w, win.cut +| tr.checks_more);
    }
    if (has_issues) {
        try w.writeAll("\n  issues:");
        const win = head_window(tr.issues.len, RESULT_ISSUES_MAX);
        for (tr.issues[0..win.shown]) |item| {
            try w.writeAll("\n  - ");
            try write_clipped_line(w, item, LINE_BYTES_MAX);
        }
        try write_more(w, win.cut +| tr.issues_more);
    }
    if (has_not_checked) {
        try w.writeAll("\n  not_checked:");
        const win = head_window(tr.not_checked.len, RESULT_NOT_CHECKED_MAX);
        for (tr.not_checked[0..win.shown]) |item| {
            try w.writeAll("\n  - ");
            try write_clipped_line(w, item, LINE_BYTES_MAX);
        }
        try write_more(w, win.cut +| tr.not_checked_more);
    }
}

fn write_journal(
    w: *Writer,
    wrote: *bool,
    steps: []const JournalStep,
    more: u32,
) Writer.Error!void {
    if (steps.len == 0 and more == 0) return;
    try section_sep(w, wrote);
    try w.writeAll("Workflow journal:");
    const win = tail_window(steps.len, JOURNAL_STEPS_MAX);
    for (steps[win.start..]) |step| {
        try w.print("\n  - #{d} {t} {t}", .{ step.n, step.verb, step.state });
        if (step.cause != .none) try w.print(" ({t})", .{step.cause});
        if (step.child.len > 0) try w.print(" child={s}", .{step.child});
        if (step.attempt > 1) try w.print(" attempt={d}", .{step.attempt});
    }
    try write_more(w, win.cut +| more);
}

fn write_git(w: *Writer, wrote: *bool, git_state: GitState) Writer.Error!void {
    if (git_state.branch.len == 0 and git_state.tip.len == 0 and git_state.base.len == 0 and
        git_state.ahead == null and git_state.diff_files == null)
    {
        return;
    }
    try section_sep(w, wrote);
    try w.writeAll("Git:");
    if (git_state.branch.len > 0) try w.print("\n  branch: {s}", .{git_state.branch});
    if (git_state.tip.len > 0) {
        const short_len = @min(git_state.tip.len, git_facts.SHORT_LEN);
        try w.print("\n  tip: {s}", .{git_state.tip[0..short_len]});
    }
    if (git_state.base.len > 0) try w.print("\n  base: {s}", .{git_state.base});
    if (git_state.ahead) |ahead| {
        try w.print("\n  ahead: {d}", .{ahead});
        if (git_state.behind) |behind| {
            if (behind > 0) try w.print(" (behind {d})", .{behind});
        }
    }
    if (git_state.diff_files) |files| {
        try w.print("\n  diff: {d} files, +{d} -{d}", .{
            files,
            git_state.diff_add orelse 0,
            git_state.diff_del orelse 0,
        });
    }
}

fn write_string_section(
    w: *Writer,
    wrote: *bool,
    heading: []const u8,
    items: []const []const u8,
    max: u32,
    more: u32,
) Writer.Error!void {
    if (items.len == 0 and more == 0) return;
    try section_sep(w, wrote);
    try w.writeAll(heading);
    const win = head_window(items.len, max);
    for (items[0..win.shown]) |item| {
        try w.writeAll("\n  - ");
        try write_clipped_line(w, item, LINE_BYTES_MAX);
    }
    try write_more(w, win.cut +| more);
}

fn write_last_checks(
    w: *Writer,
    wrote: *bool,
    checks: []const CheckEntry,
    more: u32,
) Writer.Error!void {
    if (checks.len == 0 and more == 0) return;
    try section_sep(w, wrote);
    try w.writeAll("Last checks:");
    const win = tail_window(checks.len, CHECKS_MAX);
    for (checks[win.start..]) |entry| {
        try w.print("\n  - exit {d} ({t}): ", .{ entry.exit, entry.origin });
        try write_clipped_line(w, entry.cmd, LINE_BYTES_MAX);
    }
    try write_more(w, win.cut +| more);
}

fn write_unread_mail(
    w: *Writer,
    wrote: *bool,
    items: []const MailItem,
    more: u32,
) Writer.Error!void {
    if (items.len == 0 and more == 0) return;
    try section_sep(w, wrote);
    try w.writeAll("Unread mail:");
    const win = head_window(items.len, MAIL_MAX);
    for (items[0..win.shown]) |item| {
        try w.print("\n  - #{d} from {s}: ", .{ item.id, item.from });
        try write_clipped_line(w, item.text, LINE_BYTES_MAX);
    }
    try write_more(w, win.cut +| more);
}

fn write_children(
    w: *Writer,
    wrote: *bool,
    items: []const ChildEntry,
    more: u32,
) Writer.Error!void {
    if (items.len == 0 and more == 0) return;
    try section_sep(w, wrote);
    try w.writeAll("Children:");
    const win = head_window(items.len, CHILDREN_MAX);
    for (items[0..win.shown]) |child| {
        try w.print("\n  - {s} ({t}) {t}", .{ child.id, child.kind, child.state });
        if (child.verdict != .none) try w.print(" verdict={t}", .{child.verdict});
    }
    try write_more(w, win.cut +| more);
}

fn write_residue(
    w: *Writer,
    wrote: *bool,
    items: []const ResidueEntry,
    more: u32,
) Writer.Error!void {
    if (items.len == 0 and more == 0) return;
    try section_sep(w, wrote);
    try w.writeAll("Residue:");
    const win = head_window(items.len, RESIDUE_MAX);
    for (items[0..win.shown]) |item| {
        try w.print("\n  - {s}", .{item.child_id});
        if (item.worktree.len > 0) try w.print(" worktree={s}", .{item.worktree});
        if (item.branch.len > 0) try w.print(" branch={s}", .{item.branch});
    }
    try write_more(w, win.cut +| more);
}

fn write_messages(
    w: *Writer,
    wrote: *bool,
    items: []const MessageEntry,
    more: u32,
) Writer.Error!void {
    if (items.len == 0 and more == 0) return;
    try section_sep(w, wrote);
    try w.writeAll("Last messages:");
    const win = tail_window(items.len, MESSAGES_MAX);
    for (items[win.start..]) |msg| {
        try w.print("\n  - {t}: ", .{msg.role});
        try write_clipped_line(w, msg.text, LINE_BYTES_MAX);
    }
    try write_more(w, win.cut +| more);
}

/// Returns the active dynamic subagent handoff packet byte budget from `ContextBudget`.
pub fn active_handoff_bytes_max() usize {
    const budget = context_budget.active() orelse
        context_budget.ContextBudget.for_tier(.standard);
    return budget.query_handoff_bytes_max;
}

/// Formats a cloned `qid`/query packet as compact TOON 4.4 / `fx2` text (never bloated JSON),
/// bounded cleanly at line and UTF-8 boundaries to `max_bytes`.
pub fn format_query_packet_toon(
    arena: Allocator,
    qid: []const u8,
    scope: []const u8,
    raw_text: []const u8,
    max_bytes: usize,
) Allocator.Error![]const u8 {
    const cap = if (max_bytes > 0) max_bytes else active_handoff_bytes_max();
    const trimmed = std.mem.trim(u8, raw_text, " \t\r\n");

    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    const has_toon_head = std.mem.startsWith(u8, trimmed, "summary:") or
        std.mem.startsWith(u8, trimmed, "Data of ");
    if (!has_toon_head) {
        const label = if (scope.len > 0) scope else "query";
        if (qid.len > 0) {
            w.print("summary: {s} (qid={s})\n", .{ label, qid }) catch return error.OutOfMemory;
        } else {
            w.print("summary: {s}\n", .{label}) catch return error.OutOfMemory;
        }
        w.writeAll(if (trimmed.len == 0) "shown: none\n" else "shown: all\n") catch
            return error.OutOfMemory;
    }
    if (trimmed.len > 0) {
        w.writeAll(trimmed) catch return error.OutOfMemory;
        w.writeByte('\n') catch return error.OutOfMemory;
    }
    return trim_packet_toon(arena, aw.written(), cap, qid);
}

fn trim_packet_toon(
    arena: Allocator,
    text: []const u8,
    max_bytes: usize,
    qid: []const u8,
) Allocator.Error![]const u8 {
    if (max_bytes == 0 or text.len <= max_bytes) return text;
    const note = if (qid.len > 0)
        try std.fmt.allocPrint(
            arena,
            "shown: trimmed to {d}B handoff budget (continue=\"{s}\")\n",
            .{ max_bytes, qid },
        )
    else
        try std.fmt.allocPrint(
            arena,
            "shown: trimmed to {d}B handoff budget\n",
            .{max_bytes},
        );
    if (note.len >= max_bytes) return utf8_prefix(note, max_bytes);
    const keep_max = max_bytes - note.len;
    var end = utf8_prefix(text, keep_max).len;
    if (std.mem.findScalarLast(u8, text[0..end], '\n')) |nl| {
        end = nl + 1;
    } else {
        // Reserve 1 byte for '\n' so the note always starts on its own line.
        end = utf8_prefix(text, keep_max -| 1).len;
        if (end > 0) {
            return std.mem.concat(arena, u8, &.{ text[0..end], "\n", note });
        }
    }
    return std.mem.concat(arena, u8, &.{ text[0..end], note });
}

fn utf8_prefix(s: []const u8, max_bytes: usize) []const u8 {
    if (s.len <= max_bytes) return s;
    var end = max_bytes;
    while (end > 0 and (s[end] & 0xC0) == 0x80) end -= 1;
    return s[0..end];
}

const testing = std.testing;

test "subagents handoff: renders full packet matching golden" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const packet: Packet = .{
        .run_id = "yw_full_1",
        .task = "Implement deterministic handoff packet builder\nextra task line",
        .brief = "Build pure renderer, db/git collector,\ncodemode verb, and resume setting.",
        .role = .orchestrator,
        .kind = .code,
        .state = .died,
        .end_cause = .step_limit,
        .end_error = "turn reached step limit\nstack line 2",
        .plan_step = .{
            .plan_id = 4,
            .step_n = 2,
            .title = "Render deterministic handoff packet",
            .state = .active,
            .criteria = &.{
                .{
                    .n = 1,
                    .text = "Pure renderer matches golden full and minimal packets",
                    .pass = true,
                },
                .{
                    .n = 2,
                    .text = "Collector handles missing git directory",
                    .pass = false,
                    .note = "missing non-git test",
                },
                .{
                    .n = 3,
                    .text = "Verb refuses non-ancestor callers",
                    .pass = null,
                },
            },
            .criteria_more = 2,
        },
        .typed_result = .{
            .status = .issues,
            .summary = "Renderer works; non-git collector test still pending.",
            .checks = &.{
                .{ .cmd = "zig build check", .exit = 0, .origin = .recorded },
                .{ .cmd = "zig build test_server -Dfilter=\"subagents handoff\"", .exit = 1 },
            },
            .checks_more = 1,
            .issues = &.{"non-git collector test not yet run"},
            .issues_more = 1,
            .not_checked = &.{"full suite"},
            .not_checked_more = 1,
        },
        .journal_steps = &.{
            .{ .n = 1, .verb = .code, .state = .done, .child = "yw_c1" },
            .{
                .n = 2,
                .verb = .review,
                .state = .failed,
                .child = "yw_c2",
                .cause = .child_failed,
                .attempt = 2,
            },
        },
        .journal_steps_more = 3,
        .git = .{
            .branch = "ymir/yw_full_1",
            .tip = "43af357d29999999999999999999999999999999",
            .base = "main",
            .ahead = 3,
            .behind = 1,
            .diff_files = 4,
            .diff_add = 120,
            .diff_del = 18,
        },
        .uncommitted = &.{
            "server/src/subagent/handoff.zig",
            "server/src/subagent/resume_note.zig",
        },
        .uncommitted_more = 2,
        .last_checks = &.{
            .{ .cmd = "zig build check", .exit = 0, .origin = .recorded },
            .{
                .cmd = "zig build test_server -Dfilter=\"subagents handoff\"",
                .exit = 1,
                .origin = .recorded,
            },
        },
        .last_checks_more = 1,
        .open_questions = &.{"Should bench v4 trim transcript messages to 8?"},
        .open_questions_more = 1,
        .decisions_needed = &.{"Confirm default for handoff_on_resume after bench"},
        .decisions_needed_more = 1,
        .unread_mail = &.{
            .{
                .id = 42,
                .from = "yw_c1",
                .text = "finished renderer and golden test\nsecond line",
            },
        },
        .unread_mail_more = 2,
        .children = &.{
            .{ .id = "yw_c1", .kind = .code, .state = .done, .verdict = .approve },
            .{ .id = "yw_c2", .kind = .review, .state = .failed, .verdict = .changes },
            .{ .id = "yw_c3", .kind = .eval, .state = .running, .verdict = .none },
        },
        .children_more = 1,
        .residue = &.{
            .{ .child_id = "yw_c1", .branch = "ymir/yw_c1" },
            .{ .child_id = "yw_c2", .worktree = "/tmp/wt/yw_c2", .branch = "ymir/yw_c2" },
        },
        .residue_more = 1,
        .messages = &.{
            .{ .role = .user, .text = "Implement deterministic handoff packet builder\nmore" },
            .{ .role = .assistant, .text = "Reading resume_note.zig and git_facts.zig" },
            .{ .role = .tool_result, .text = "ok: 12 passed" },
        },
        .messages_more = 4,
    };

    const actual = try render(arena, &packet);
    try testing.expectEqualStrings(@embedFile("testdata/handoff_full.txt"), actual);
}

test "subagents handoff: renders minimal packet and omits empty sections" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const empty: Packet = .{};
    try testing.expectEqualStrings("", try render(arena, &empty));

    const minimal: Packet = .{
        .run_id = "yw_min_1",
        .task = "Fix typo in README",
        .role = .subagent,
        .kind = .fix,
        .state = .running,
    };
    try testing.expectEqualStrings(
        "[handoff yw_min_1]\n" ++
            "Goal:\n" ++
            "  Fix typo in README\n" ++
            "Role: subagent (fix)\n" ++
            "State: running",
        try render(arena, &minimal),
    );
}

test "subagents handoff: renderer bounds slices at *_MAX with (N more)" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var files: [UNCOMMITTED_MAX + 3][]const u8 = undefined;
    for (&files, 0..) |*slot, idx| {
        slot.* = try arena.print("file_{d}.zig", .{idx + 1});
    }
    var msgs: [MESSAGES_MAX + 2]MessageEntry = undefined;
    for (&msgs, 0..) |*slot, idx| {
        slot.* = .{ .role = .user, .text = try arena.print("msg {d}", .{idx + 1}) };
    }

    const packet: Packet = .{
        .uncommitted = &files,
        .messages = &msgs,
    };
    const out = try render(arena, &packet);
    try testing.expect(std.mem.find(u8, out, "  - file_1.zig\n") != null);
    try testing.expect(std.mem.find(u8, out, "  - file_20.zig\n") != null);
    try testing.expect(std.mem.find(u8, out, "file_21.zig") == null);
    try testing.expect(std.mem.find(u8, out, "  (3 more)\n") != null);
    // Messages keep the LAST MESSAGES_MAX items.
    try testing.expect(std.mem.find(u8, out, "msg 1\n") == null);
    try testing.expect(std.mem.find(u8, out, "msg 2\n") == null);
    try testing.expect(std.mem.find(u8, out, "  - user: msg 3\n") != null);
    try testing.expect(std.mem.find(u8, out, "  - user: msg 14\n") != null);
    try testing.expect(std.mem.endsWith(u8, out, "  (2 more)"));
}

const TestMemoryLog = struct {
    rows: []const []const u8,

    fn log(m: *TestMemoryLog) transcript.Log {
        return .{ .context = m, .newest_fn = newest };
    }

    fn newest(context: ?*anyopaque, visit: transcript.Visit) error{LogFailed}!void {
        const m: *TestMemoryLog = @ptrCast(@alignCast(context.?));
        var index = m.rows.len;
        while (index > 0) {
            index -= 1;
            if (!visit.row(@intCast(index + 1), m.rows[index])) return;
        }
    }
};

fn test_git(arena: Allocator, io: Io, cwd: []const u8, args: []const []const u8) !void {
    const out = try git_exec.git(arena, io, cwd, args);
    if (out == null) return error.GitFailed;
}

test "subagents handoff: collector fills packet from db, planner, journal, mail, git, log" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const repo = try std.fs.path.join(arena, &.{ root, "repo" });
    try tmp.dir.createDirPath(io, "repo");

    // Initialize a real git repo with base branch main, a feature branch ahead by 1,
    // a dirty file, and an ended child branch residue.
    try test_git(arena, io, repo, &.{ "init", "-b", "main" });
    try test_git(arena, io, repo, &.{ "config", "user.name", "Test" });
    try test_git(arena, io, repo, &.{ "config", "user.email", "test@example.com" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/base.txt", .data = "base\n" });
    try test_git(arena, io, repo, &.{ "add", "base.txt" });
    try test_git(arena, io, repo, &.{ "commit", "-m", "initial" });
    try test_git(arena, io, repo, &.{ "branch", "ymir/yw_child_1" });
    try test_git(arena, io, repo, &.{ "checkout", "-b", "ymir/yw_col_1" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/feature.zig", .data = "const x = 1;\n" });
    try test_git(arena, io, repo, &.{ "add", "feature.zig" });
    try test_git(arena, io, repo, &.{ "commit", "-m", "add feature" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/dirty.zig", .data = "const y = 2;\n" });

    const proj_path = try std.fs.path.joinZ(arena, &.{ root, "project.db" });
    const plan_path = try std.fs.path.joinZ(arena, &.{ root, "planner.db" });
    var refusal: store.Refusal = .{};
    var proj_db = try store.open(.project, proj_path, .read_write, &refusal);
    defer proj_db.close();
    var plan_db = try store.open(.planner, plan_path, .read_write, &refusal);
    defer plan_db.close();

    const plan_id = switch (try planner.create(
        plan_db,
        repo,
        "s_col",
        "Handoff collector plan",
        "",
        &.{
            .{
                .title = "Build collector",
                .accept = &.{"Reads plan criteria and git facts"},
            },
        },
        1000,
    )) {
        .ok => |id| id,
        .refused => return error.PlanRefused,
    };
    _ = try planner.set_step(plan_db, gpa, plan_id, 1, .{
        .brief = "Fill all 14 handoff sections from db and git.",
    }, 1001);

    var parent_run: run_module.Run = .{
        .id = "yw_col_1",
        .parent = "sup:s_col",
        .cwd = repo,
        .wt_path = repo,
        .wt_branch = "ymir/yw_col_1",
        .wt_base = "main",
        .task = "Collect handoff state\nignored task body when step brief exists",
        .role = .orchestrator,
        .kind = .code,
        .state = .died,
        .cause = .step_limit,
        .@"error" = "reached step limit",
        .plan = plan_id,
        .step = 1,
        .created_ms = 1000,
        .ended_ms = 2000,
    };
    try db_module.run_put(proj_db, gpa, &parent_run, "s_col", null);

    var child_run: run_module.Run = .{
        .id = "yw_child_1",
        .parent = "yw_col_1",
        .cwd = repo,
        .wt_branch = "ymir/yw_child_1",
        .wt_base = "main",
        .task = "Child task",
        .role = .subagent,
        .kind = .code,
        .state = .done,
        .created_ms = 1100,
        .ended_ms = 1500,
    };
    try db_module.run_put(proj_db, gpa, &child_run, "s_col", null);
    try branch_ledger.record_run_end(
        proj_db,
        "yw_child_1",
        "ymir/yw_child_1",
        "deadbeef",
        1,
        1500,
    );
    _ = try branch_ledger.set_verdict_at(
        proj_db,
        "yw_child_1",
        .approve,
        "yw_rev_1",
        "looks good",
        1600,
    );

    try db_module.result_put(
        proj_db,
        "yw_col_1",
        1900,
        "{\"status\":\"issues\",\"summary\":\"Partial collector pass\"," ++
            "\"checks\":[{\"cmd\":\"zig build check\",\"exit\":0,\"origin\":\"recorded\"}," ++
            "{\"cmd\":\"./test.sh\",\"exit\":0}]," ++
            "\"issues\":[\"one open issue\"],\"not_checked\":[\"full gate\"]," ++
            "\"kind\":\"investigate\",\"result\":{\"open_questions\":[\"Which default?\"]," ++
            "\"decisions_needed\":[\"Pick bench cutoff\"]}}",
    );

    const step_ref = try journal.journal_begin(proj_db, "yw_col_1", .code, "{}", 1200);
    try journal.journal_child(proj_db, step_ref, "yw_child_1");
    try journal.journal_end(proj_db, step_ref, .{ .done = "ok" }, 1500);

    try red_green.save(proj_db, arena, "yw_col_1", 1800, .{
        .kind = .check,
        .cmd = "zig build check",
        .exit = 0,
        .ok = true,
        .ran = true,
    });

    const mail_id = try db_module.mail_send(proj_db, .{
        .event_kind = .message,
        .sender = "yw_child_1",
        .recipient = "yw_col_1",
        .text = "child finished\nline 2",
    }, 1700);

    const log_rows = [_][]const u8{
        \\{"role":"user","content":[{"type":"text","text":"Start handoff work\nmore"}]}
        ,
        \\{"role":"assistant","content":[{"type":"text","text":"Inspecting files"}]}
        ,
        \\{"role":"toolResult","toolCallId":"c1","content":[{"type":"text","text":"0 errors"}]}
        ,
    };
    var mem_log: TestMemoryLog = .{ .rows = &log_rows };

    const packet = (try collect(.{
        .project = proj_db,
        .planner = plan_db,
        .io = io,
        .log = mem_log.log(),
    }, arena, "yw_col_1")) orelse return error.MissingPacket;

    try testing.expectEqualStrings("yw_col_1", packet.run_id);
    try testing.expectEqualStrings("Fill all 14 handoff sections from db and git.", packet.brief);
    try testing.expectEqual(@as(?run_module.Role, .orchestrator), packet.role);
    try testing.expectEqual(@as(?run_module.TaskKind, .code), packet.kind);
    try testing.expectEqual(@as(?run_module.State, .died), packet.state);
    try testing.expectEqual(run_module.EndCause.step_limit, packet.end_cause);
    try testing.expect(packet.plan_step != null);
    try testing.expectEqual(@as(usize, 1), packet.plan_step.?.criteria.len);
    try testing.expect(packet.typed_result != null);
    try testing.expectEqual(run_module.Report.issues, packet.typed_result.?.status);
    try testing.expectEqual(@as(usize, 1), packet.journal_steps.len);
    try testing.expect(packet.git != null);
    try testing.expectEqualStrings("ymir/yw_col_1", packet.git.?.branch);
    try testing.expectEqualStrings("main", packet.git.?.base);
    try testing.expectEqual(@as(?u32, 1), packet.git.?.ahead);
    try testing.expectEqual(@as(usize, 1), packet.uncommitted.len);
    try testing.expectEqualStrings("dirty.zig", packet.uncommitted[0]);
    try testing.expectEqual(@as(usize, 1), packet.last_checks.len);
    try testing.expectEqual(CheckOrigin.recorded, packet.last_checks[0].origin);
    // A stored row keeps its origin; a row stored without one is a claim.
    const result_checks = packet.typed_result.?.checks;
    try testing.expectEqual(@as(usize, 2), result_checks.len);
    try testing.expectEqual(CheckOrigin.recorded, result_checks[0].origin);
    try testing.expectEqual(CheckOrigin.claim, result_checks[1].origin);
    try testing.expectEqual(@as(usize, 1), packet.open_questions.len);
    try testing.expectEqualStrings("Which default?", packet.open_questions[0]);
    try testing.expectEqual(@as(usize, 1), packet.decisions_needed.len);
    try testing.expectEqualStrings("Pick bench cutoff", packet.decisions_needed[0]);
    try testing.expectEqual(@as(usize, 1), packet.unread_mail.len);
    try testing.expectEqual(mail_id, packet.unread_mail[0].id);
    try testing.expectEqual(@as(usize, 1), packet.children.len);
    try testing.expectEqual(ChildVerdict.approve, packet.children[0].verdict);
    try testing.expectEqual(@as(usize, 1), packet.residue.len);
    try testing.expectEqualStrings("ymir/yw_child_1", packet.residue[0].branch);
    try testing.expectEqual(@as(usize, 3), packet.messages.len);
    try testing.expectEqual(MessageRole.tool_result, packet.messages[2].role);

    // Mail must remain unread after collecting.
    try testing.expectEqual(@as(u32, 1), try db_module.mail_unread(proj_db, "yw_col_1"));
}

test "subagents handoff: collector leaves git sections empty when directory has no git" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const plain_dir = try std.fs.path.join(arena, &.{ root, "nogit" });
    try tmp.dir.createDirPath(io, "nogit");
    // Stop git from walking up from `.zig-cache/tmp` into the enclosing repository.
    try tmp.dir.writeFile(io, .{ .sub_path = "nogit/.git", .data = "not-a-git-repo\n" });

    const proj_path = try std.fs.path.joinZ(arena, &.{ root, "project.db" });
    var refusal: store.Refusal = .{};
    var proj_db = try store.open(.project, proj_path, .read_write, &refusal);
    defer proj_db.close();

    var r: run_module.Run = .{
        .id = "yw_nogit_1",
        .parent = "sup:s_ng",
        .cwd = plain_dir,
        .task = "No git task\nbody brief line",
        .role = .subagent,
        .kind = .docs,
        .state = .done,
        .created_ms = 1000,
    };
    try db_module.run_put(proj_db, gpa, &r, "s_ng", null);

    const packet = (try collect(.{
        .project = proj_db,
        .io = io,
    }, arena, "yw_nogit_1")) orelse return error.MissingPacket;
    try testing.expect(packet.git == null);
    try testing.expectEqual(@as(usize, 0), packet.uncommitted.len);
    try testing.expectEqualStrings("body brief line", packet.brief);

    const rendered = try render(arena, &packet);
    try testing.expectEqualStrings(
        "[handoff yw_nogit_1]\n" ++
            "Goal:\n" ++
            "  No git task\n" ++
            "  Brief: body brief line\n" ++
            "Role: subagent (docs)\n" ++
            "State: done",
        rendered,
    );
    try testing.expectEqual(@as(?Packet, null), try collect(.{
        .project = proj_db,
        .io = io,
    }, arena, "yw_missing"));
}

test "subagents handoff: trim_packet_toon separates note onto fresh line for single-line text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const long_line: [160]u8 = @splat('a');
    const trimmed = try trim_packet_toon(arena, &long_line, 90, "q1-hh");
    try testing.expect(trimmed.len <= 90);
    const want_note = "\nshown: trimmed to 90B handoff budget (continue=\"q1-hh\")\n";
    try testing.expect(std.mem.find(u8, trimmed, want_note) != null);
}

test "subagents handoff: workflow under orchestrator can handoff sibling workflow child" {
    const gpa = testing.allocator;
    var t = try db_module.TestDb.init();
    defer t.deinit();

    var orch: run_module.Run = .{
        .id = "yw_orch_1",
        .parent = "sup:s_ho",
        .role = .orchestrator,
        .state = .running,
        .created_ms = 1000,
    };
    try db_module.run_put(t.db, gpa, &orch, "s_ho", null);
    var wf1: run_module.Run = .{
        .id = "yw_wf_1",
        .parent = "yw_orch_1",
        .role = .workflow,
        .state = .failed,
        .created_ms = 1001,
    };
    try db_module.run_put(t.db, gpa, &wf1, "s_ho", null);
    var child1: run_module.Run = .{
        .id = "yw_child_1",
        .parent = "yw_wf_1",
        .role = .subagent,
        .state = .done,
        .created_ms = 1002,
    };
    try db_module.run_put(t.db, gpa, &child1, "s_ho", null);
    var wf2: run_module.Run = .{
        .id = "yw_wf_2",
        .parent = "yw_orch_1",
        .role = .workflow,
        .state = .running,
        .created_ms = 1003,
    };
    try db_module.run_put(t.db, gpa, &wf2, "s_ho", null);
    var foreign: run_module.Run = .{
        .id = "yw_foreign_1",
        .parent = "sup:s_other",
        .role = .subagent,
        .state = .done,
        .created_ms = 1004,
    };
    try db_module.run_put(t.db, gpa, &foreign, "s_other", null);
    const caller: Caller = .{ .id = "yw_wf_2", .session = "s_ho", .cwd = "", .role = .workflow };
    try testing.expect(try caller_owns_or_ancestor(t.db, caller, "yw_child_1"));
    try testing.expect(!try caller_owns_or_ancestor(t.db, caller, "yw_foreign_1"));
}
