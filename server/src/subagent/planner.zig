//! Plans in planner.db: a plan is a title and at most `PLAN_STEPS_MAX` numbered steps, each
//! with acceptance criteria, links (needs, uses), entries (task, report, review, fix) and
//! decisions. This module is the only writer. The store enforces acceptance: a step is
//! done only when every criterion is checked and passed, and only another agent or the
//! plan's owner may check it. A plan whose steps all ended is deleted at once; `plan_seq`
//! keeps ids unique, so an old id never names a new plan.

const std = @import("std");
const assert = std.debug.assert;
const sqlite = @import("../store/sqlite.zig");
const quote_write = @import("link.zig").quote_write;
pub const TaskKind = @import("run.zig").TaskKind;

pub const Db = sqlite.Db;
pub const Error = sqlite.Error || error{OutOfMemory};

pub const PLAN_STEPS_MAX: u32 = 8;
pub const CRITERIA_MAX: u32 = 8;
pub const CRITERION_BYTES_MAX: usize = 240;
pub const BRIEF_BYTES_MAX: usize = 500;
pub const BRIEF_LINES: u32 = 3;
/// The decisions plan show lists; more is a fault of the caller.
const DECISIONS_SHOWN_MAX: u32 = 256;
pub const NOTE_BYTES_MAX: usize = 500;
const STEP_NOTES_BYTES_MAX: u32 = 4096;
pub const STEP_SKILLS_MAX: u32 = 4;
const STEP_SKILL_BYTES_MAX: u32 = 64;
pub const DECISION_WHAT_MAX: usize = 200;
pub const DECISION_TEXT_MAX: usize = 500;
pub const ENTRY_BYTES_MAX: usize = 65536;
/// The end of an entry text that was above `ENTRY_BYTES_MAX`.
pub const ENTRY_CUT = "[cut: entry exceeded 64 KiB]";

/// Stored as its integer; the column CHECKs keep the range.
pub const StepState = enum(u8) { todo, active, done, skipped, blocked };
pub const PlanState = enum(u8) { open, done, dropped };
pub const LinkKind = enum(u8) { needs, uses };
pub const EntryKind = enum(u8) { task, report, review, fix };
pub const Verdict = enum(u8) { none, approve, changes };

pub fn ended(state: StepState) bool {
    return switch (state) {
        .done, .skipped => true,
        .todo, .active, .blocked => false,
    };
}

pub const StepIn = struct {
    title: []const u8,
    summary: []const u8 = "",
    who: []const u8 = "",
    accept: []const []const u8 = &.{},
    /// Steps (1-based) this one needs ended first.
    needs: []const u32 = &.{},
    /// Steps (1-based) whose work this one builds on.
    uses: []const u32 = &.{},
    /// The skill names its owner works with, one per line.
    skills: []const u8 = "",
    /// A design step comes before this step, and this step needs it.
    design: bool = false,
    /// Optional task kind; null keeps today's plan output and lets start{} pick its default.
    kind: ?TaskKind = null,
};

/// The steps a plan of `steps` gets: each design step counts.
pub fn expanded_count(steps: []const StepIn) usize {
    var count = steps.len;
    for (steps) |step| count += @intFromBool(step.design);
    return count;
}

pub const Criterion = struct {
    text: []const u8,
    /// null: not checked yet.
    pass: ?bool,
    note: []const u8,
};

pub const Step = struct {
    n: u32,
    title: []const u8,
    state: StepState,
    who: []const u8,
    /// What the step is for, as its plan gave it.
    summary: []const u8,
    brief: []const u8,
    notes: []const u8,
    /// The skill names, one per line.
    skills: []const u8,
    criteria: []Criterion,
    needs: []u32,
    /// Steps (1-based) whose work this one builds on.
    uses: []u32,
    /// Optional task kind; null when the step did not name one.
    kind: ?TaskKind = null,
};

/// A plan read with every step. Its memory is the arena given to `load`.
pub const Plan = struct {
    id: i64,
    session: []const u8,
    title: []const u8,
    summary: []const u8,
    state: PlanState,
    steps: []Step,

    /// The steps that `n` needs and that have not ended, as a bit set of step numbers.
    pub fn waits_for(plan: *const Plan, n: u32) u32 {
        comptime assert(PLAN_STEPS_MAX < @bitSizeOf(u32));
        var set: u32 = 0;
        for (plan.steps[n - 1].needs) |b| {
            if (!ended(plan.steps[b - 1].state)) set |= @as(u32, 1) << @intCast(b);
        }
        return set;
    }
};

/// What the open plan of a session still holds for the guide.
pub const Work = union(enum) {
    /// The session has no open plan.
    none,
    open: Open,

    pub const Open = struct {
        plan: i64,
        /// The steps that have not ended and whose kind edits code.
        edit_steps: u32,
    };
};

/// Why a planner write was refused: shown to the agent as text by the tool layer.
pub const Refusal = enum {
    no_plan,
    not_open,
    no_step,
    no_title,
    too_many_steps,
    bad_criterion,
    too_many_criteria,
    bad_link,
    needs_first,
    unchecked,
    failed,
    checker_not_allowed,
    bad_text,
    no_decision,
};

pub fn Result(comptime T: type) type {
    return union(enum) { ok: T, refused: Refusal };
}

/// True for an open plan with work started: an entry, a step a subagent has, or a step changed
/// since create. `plan` names the row of the plan table.
const WORK_SQL =
    \\(EXISTS(SELECT 1 FROM entry e WHERE e.plan = plan.id)
    \\ OR EXISTS(SELECT 1 FROM step s WHERE s.plan = plan.id AND
    \\ (s.who NOT IN ('', 'main') OR s.state > 1 OR (s.state = 1 AND s.n > 1)
    \\ OR s.updated > plan.created OR s.brief <> '' OR s.notes <> '')))
;

/// The session's other open plans that the create note names; more are not named.
const OTHERS_MAX: u32 = 16;

/// The session's other open plans as a create found them, oldest first.
pub const Others = struct {
    arena: std.mem.Allocator,
    /// No work was started on them: the create replaced them.
    replaced: []const i64 = &.{},
    /// Work was started on them: they stay open.
    kept: []const Kept = &.{},

    pub const Kept = struct { id: i64, title: []const u8 };
};

/// Plan ids are integers; ids stay unique after deletes through `plan_seq`.
pub fn create(
    db: Db,
    cwd: []const u8,
    session: []const u8,
    title: []const u8,
    summary: []const u8,
    steps: []const StepIn,
    now_ms: i64,
) Error!Result(i64) {
    return create_noting(db, cwd, session, title, summary, steps, now_ms, null);
}

/// `create`, and `others` gets the session's other open plans as this create found them.
pub fn create_noting(
    db: Db,
    cwd: []const u8,
    session: []const u8,
    title: []const u8,
    summary: []const u8,
    steps: []const StepIn,
    now_ms: i64,
    others: ?*Others,
) Error!Result(i64) {
    const clean_title = std.mem.trim(u8, title, " \t\r\n");
    if (clean_title.len == 0) return .{ .refused = .no_title };
    if (steps.len == 0 or expanded_count(steps) > PLAN_STEPS_MAX) {
        return .{ .refused = .too_many_steps };
    }
    for (steps, 1..) |step, n| {
        if (std.mem.trim(u8, step.title, " \t").len == 0) return .{ .refused = .no_title };
        if (step.accept.len > CRITERIA_MAX) return .{ .refused = .too_many_criteria };
        for (step.accept) |text| if (!one_line(text, CRITERION_BYTES_MAX))
            return .{ .refused = .bad_criterion };
        for (step.needs) |b| if (b < 1 or b > steps.len or b == n) return .{ .refused = .bad_link };
        for (step.uses) |b| if (b < 1 or b > steps.len or b == n) return .{ .refused = .bad_link };
    }
    try db.begin_immediate();
    var committed = false;
    defer if (!committed) db.rollback();
    if (others) |found| {
        var statement = try db.prepare("SELECT id, title, " ++ WORK_SQL ++ " FROM plan " ++
            "WHERE cwd = ?1 AND session = ?2 AND state = 0 ORDER BY id LIMIT ?3");
        defer statement.finalize();
        try statement.bind_text(1, cwd);
        try statement.bind_text(2, session);
        try statement.bind_int(3, OTHERS_MAX);
        var replaced: std.ArrayList(i64) = .empty;
        var kept: std.ArrayList(Others.Kept) = .empty;
        while (try statement.step()) {
            const other = statement.column_int(0);
            if (statement.column_int(2) == 0) {
                try replaced.append(found.arena, other);
            } else try kept.append(found.arena, .{
                .id = other,
                .title = try found.arena.dupe(u8, statement.column_text(1)),
            });
        }
        found.replaced = replaced.items;
        found.kept = kept.items;
    }
    // The session's open plans with no work started are replaced.
    {
        var statement = try db.prepare(
            "DELETE FROM plan WHERE cwd = ?1 AND session = ?2 AND state = 0 AND NOT " ++ WORK_SQL,
        );
        defer statement.finalize();
        try statement.bind_text(1, cwd);
        try statement.bind_text(2, session);
        _ = try statement.step();
        try exec_plan(db, "DELETE FROM step WHERE plan NOT IN (SELECT id FROM plan)", 0);
        try exec_plan(db, "DELETE FROM link WHERE plan NOT IN (SELECT id FROM plan)", 0);
    }
    var insert = try db.prepare(
        \\INSERT INTO plan (id, cwd, session, title, summary, created, updated) VALUES
        \\ (max(coalesce((SELECT last FROM plan_seq), 0), coalesce((SELECT max(id) FROM plan), 0)) + 1, ?1, ?2, ?3, ?4, ?5, ?5)
    );
    defer insert.finalize();
    try insert.bind_text(1, cwd);
    try insert.bind_text(2, session);
    try insert.bind_text(3, clean_title);
    try insert.bind_text(4, std.mem.trim(u8, summary, " \t\r\n"));
    try insert.bind_int(5, now_ms);
    _ = try insert.step();
    const id = db.last_insert_rowid();
    try exec_plan(db, "INSERT INTO plan_seq (k, last) VALUES (0, ?1) ON CONFLICT(k) DO UPDATE " ++
        "SET last = excluded.last", id);
    var step_insert = try db.prepare("INSERT INTO step (plan, n, title, summary, state, who, " ++
        "updated, skills, kind) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)");
    defer step_insert.finalize();
    var criterion_insert = try db.prepare(
        "INSERT INTO criterion (plan, n, k, text) VALUES (?1, ?2, ?3, ?4)",
    );
    defer criterion_insert.finalize();
    var design_insert = try db.prepare("INSERT INTO step (plan, n, title, summary, state, who, " ++
        "updated, skills) VALUES (?1, ?2, 'Design: ' || ?3, '', ?4, ?5, ?6, '')");
    defer design_insert.finalize();
    var link_insert = try db.prepare(
        "INSERT OR IGNORE INTO link (plan, a, b, kind) VALUES (?1, ?2, ?3, ?4)",
    );
    defer link_insert.finalize();
    var n: u32 = 0;
    for (steps, 0..) |step, index| {
        const step_title = std.mem.trim(u8, step.title, " \t");
        if (step.design) {
            n += 1;
            try design_insert.bind_int(1, id);
            try design_insert.bind_int(2, n);
            try design_insert.bind_text(3, step_title);
            const state: StepState = if (n == 1) .active else .todo;
            try design_insert.bind_int(4, @backingInt(state));
            try design_insert.bind_text(5, step.who);
            try design_insert.bind_int(6, now_ms);
            _ = try design_insert.step();
            design_insert.reset();
            for (DESIGN_CRITERIA, 1..) |text, k| {
                try criterion_insert.bind_int(1, id);
                try criterion_insert.bind_int(2, n);
                try criterion_insert.bind_int(3, @intCast(k));
                try criterion_insert.bind_text(4, text);
                _ = try criterion_insert.step();
                criterion_insert.reset();
            }
        }
        n += 1;
        assert(n == work_number(steps, index));
        // A step with a design step is never the first.
        const first = n == 1 and step.needs.len == 0;
        try step_insert.bind_int(1, id);
        try step_insert.bind_int(2, n);
        try step_insert.bind_text(3, step_title);
        try step_insert.bind_text(4, step.summary);
        try step_insert.bind_int(5, @backingInt(if (first) StepState.active else StepState.todo));
        try step_insert.bind_text(6, step.who);
        try step_insert.bind_int(7, now_ms);
        try step_insert.bind_text(8, step.skills);
        try step_insert.bind_text(9, if (step.kind) |kind| @tagName(kind) else "");
        _ = try step_insert.step();
        step_insert.reset();
        for (step.accept, 1..) |text, k| {
            try criterion_insert.bind_int(1, id);
            try criterion_insert.bind_int(2, n);
            try criterion_insert.bind_int(3, @intCast(k));
            try criterion_insert.bind_text(4, text);
            _ = try criterion_insert.step();
            criterion_insert.reset();
        }
        if (step.design) try insert_link(&link_insert, id, n, n - 1, .needs);
        for (step.needs) |b| {
            try insert_link(&link_insert, id, n, work_number(steps, b - 1), .needs);
        }
        for (step.uses) |b| {
            try insert_link(&link_insert, id, n, work_number(steps, b - 1), .uses);
        }
    }
    try db.commit();
    committed = true;
    return .{ .ok = id };
}

/// What the create of plan `id` did to the session's other open plans, one "\n" and line for
/// each: a plan with no work was replaced; a plan with work stays open, and each write then
/// names its plan.
pub fn write_create_note(
    db: Db,
    out: *std.Io.Writer,
    id: i64,
    others: Others,
) (Error || std.Io.Writer.Error)!void {
    for (others.replaced) |old| try out.print("\nreplaced P{d} (no work started)", .{old});
    for (others.kept) |kept| {
        try out.print("\nkept P{d} ", .{kept.id});
        try quote_write(out, kept.title);
        try out.writeAll(" (");
        try write_work(db, others.arena, out, kept.id);
        try out.print("): work started, so it stays open. While both are open, every write " ++
            "needs plan=N (plan={d} for the new plan, plan={d} for this one); show with no plan " ++
            "shows P{d}. Finish it or drop it (plan action=drop plan={d}).", .{
            id, kept.id, id, kept.id,
        });
    }
}

/// The work on open plan `id`: "steps 2, 3 active · step 1 done · 4 entries".
fn write_work(
    db: Db,
    arena: std.mem.Allocator,
    out: *std.Io.Writer,
    id: i64,
) (Error || std.Io.Writer.Error)!void {
    const plan = (try load(db, arena, id)) orelse return;
    var parts: u32 = 0;
    for ([_]StepState{ .active, .blocked, .done, .skipped }) |state| {
        var count: u32 = 0;
        for (plan.steps) |step| count += @intFromBool(step.state == state);
        if (count == 0) continue;
        if (parts > 0) try out.writeAll(" · ");
        try out.writeAll(if (count == 1) "step" else "steps");
        var listed: u32 = 0;
        for (plan.steps) |step| {
            if (step.state != state) continue;
            try out.print("{s}{d}", .{ if (listed == 0) " " else ", ", step.n });
            listed += 1;
        }
        try out.print(" {t}", .{state});
        parts += 1;
    }
    var statement = try db.prepare("SELECT count(*) FROM entry WHERE plan = ?1");
    defer statement.finalize();
    try statement.bind_int(1, id);
    const entries = if (try statement.step()) statement.column_int(0) else 0;
    if (entries > 0) {
        try out.print("{s}{d} {s}", .{
            if (parts > 0) " · " else "",
            entries,
            if (entries == 1) "entry" else "entries",
        });
        parts += 1;
    }
    if (parts == 0) try out.writeAll("work started");
}

/// The criteria of a design step: what its reviewer checks before the work step starts.
const DESIGN_CRITERIA = [_][]const u8{
    "Invariants listed",
    "Design recorded in notes",
    "Tests include failure cases",
    "Reviewer approved",
};
comptime {
    assert(DESIGN_CRITERIA.len <= CRITERIA_MAX);
}

/// The step number of input `index` (0-based) of `steps`: each design step up to it, its own
/// too, moves it by one.
pub fn work_number(steps: []const StepIn, index: usize) u32 {
    assert(index < steps.len);
    return @intCast(expanded_count(steps[0 .. index + 1]));
}

fn insert_link(
    statement: *sqlite.Statement,
    plan: i64,
    a: u32,
    b: u32,
    kind: LinkKind,
) Error!void {
    try statement.bind_int(1, plan);
    try statement.bind_int(2, a);
    try statement.bind_int(3, b);
    try statement.bind_int(4, @backingInt(kind));
    _ = try statement.step();
    statement.reset();
}

fn exec_plan(db: Db, sql: []const u8, id: i64) Error!void {
    var statement = try db.prepare(sql);
    defer statement.finalize();
    if (std.mem.find(u8, sql, "?1") != null) try statement.bind_int(1, id);
    const has_row = try statement.step();
    assert(!has_row);
}

fn one_line(text: []const u8, max: usize) bool {
    return text.len > 0 and text.len <= max and std.mem.findAny(u8, text, "\r\n") == null;
}

fn step_has_kind(db: Db) Error!bool {
    var statement = try db.prepare(
        "SELECT 1 FROM pragma_table_info('step') WHERE name = 'kind' LIMIT 1",
    );
    defer statement.finalize();
    return statement.step();
}

/// The newest open plan of `session` and the count of its open steps that edit code.
pub fn open_work(db: Db, session: []const u8) Error!Work {
    const id = id: {
        var statement = try db.prepare(
            "SELECT id FROM plan WHERE session = ?1 AND state = ?2 ORDER BY id DESC LIMIT 1",
        );
        defer statement.finalize();
        try statement.bind_text(1, session);
        try statement.bind_int(2, @backingInt(PlanState.open));
        if (!try statement.step()) return .none;
        break :id statement.column_int(0);
    };
    var edit_steps: u32 = 0;
    // A store from before the step kind names no step that edits.
    if (try step_has_kind(db)) {
        var statement = try db.prepare("SELECT state, kind FROM step WHERE plan = ?1 LIMIT ?2");
        defer statement.finalize();
        try statement.bind_int(1, id);
        try statement.bind_int(2, PLAN_STEPS_MAX);
        while (try statement.step()) {
            const state = std.enums.fromInt(StepState, statement.column_int(0)) orelse
                return error.Mismatch;
            const raw = statement.column_text(1);
            if (raw.len == 0 or ended(state)) continue;
            const kind = TaskKind.parse(raw) catch return error.Mismatch;
            switch (kind) {
                .code, .fix => edit_steps += 1,
                .review, .investigate, .design, .docs, .integrate, .eval, .summarize => {},
            }
        }
    }
    assert(edit_steps <= PLAN_STEPS_MAX);
    return .{ .open = .{ .plan = id, .edit_steps = edit_steps } };
}

/// Reads plan `id` with its steps, criteria and needs into `arena`; null when there is none.
pub fn load(db: Db, arena: std.mem.Allocator, id: i64) Error!?Plan {
    var plan: Plan = undefined;
    {
        var statement = try db.prepare(
            "SELECT session, title, state, summary FROM plan WHERE id = ?1",
        );
        defer statement.finalize();
        try statement.bind_int(1, id);
        if (!try statement.step()) return null;
        plan = .{
            .id = id,
            .session = try arena.dupe(u8, statement.column_text(0)),
            .title = try arena.dupe(u8, statement.column_text(1)),
            .state = std.enums.fromInt(
                PlanState,
                statement.column_int(2),
            ) orelse return error.Mismatch,
            .summary = try arena.dupe(u8, statement.column_text(3)),
            .steps = &.{},
        };
    }
    const has_kind = try step_has_kind(db);
    var steps: std.ArrayList(Step) = .empty;
    {
        var statement = try db.prepare(if (has_kind)
            "SELECT n, title, state, who, brief, notes, skills, summary, kind FROM step " ++
                "WHERE plan = ?1 ORDER BY n LIMIT ?2"
        else
            "SELECT n, title, state, who, brief, notes, skills, summary FROM step " ++
                "WHERE plan = ?1 ORDER BY n LIMIT ?2");
        defer statement.finalize();
        try statement.bind_int(1, id);
        try statement.bind_int(2, PLAN_STEPS_MAX);
        while (try statement.step()) {
            const kind: ?TaskKind = if (has_kind) kind: {
                const raw = statement.column_text(8);
                if (raw.len == 0) break :kind null;
                break :kind TaskKind.parse(raw) catch return error.Mismatch;
            } else null;
            try steps.append(arena, .{
                .n = @intCast(statement.column_int(0)),
                .title = try arena.dupe(u8, statement.column_text(1)),
                .state = std.enums.fromInt(
                    StepState,
                    statement.column_int(2),
                ) orelse return error.Mismatch,
                .who = try arena.dupe(u8, statement.column_text(3)),
                .summary = try arena.dupe(u8, statement.column_text(7)),
                .brief = try arena.dupe(u8, statement.column_text(4)),
                .notes = try arena.dupe(u8, statement.column_text(5)),
                .skills = try arena.dupe(u8, statement.column_text(6)),
                .criteria = &.{},
                .needs = &.{},
                .uses = &.{},
                .kind = kind,
            });
        }
    }
    assert(steps.items.len <= PLAN_STEPS_MAX);
    for (steps.items) |*step| {
        var criteria: std.ArrayList(Criterion) = .empty;
        var statement = try db.prepare(
            "SELECT text, pass, note FROM criterion WHERE plan = ?1 AND n = ?2 ORDER BY k LIMIT ?3",
        );
        defer statement.finalize();
        try statement.bind_int(1, id);
        try statement.bind_int(2, step.n);
        try statement.bind_int(3, CRITERIA_MAX);
        while (try statement.step()) {
            try criteria.append(arena, .{
                .text = try arena.dupe(u8, statement.column_text(0)),
                .pass = if (statement.column_type(1) == .null)
                    null
                else
                    statement.column_int(1) != 0,
                .note = try arena.dupe(u8, statement.column_text(2)),
            });
        }
        assert(criteria.items.len <= CRITERIA_MAX);
        step.criteria = criteria.items;
        var needs: std.ArrayList(u32) = .empty;
        var uses: std.ArrayList(u32) = .empty;
        var links = try db.prepare(
            "SELECT b, kind FROM link WHERE plan = ?1 AND a = ?2 ORDER BY kind, b LIMIT ?3",
        );
        defer links.finalize();
        try links.bind_int(1, id);
        try links.bind_int(2, step.n);
        try links.bind_int(3, 2 * PLAN_STEPS_MAX);
        while (try links.step()) {
            const b: u32 = @intCast(links.column_int(0));
            if (b < 1 or b > steps.items.len) continue;
            const kind = std.enums.fromInt(LinkKind, links.column_int(1)) orelse
                return error.Mismatch;
            switch (kind) {
                .needs => try needs.append(arena, b),
                .uses => try uses.append(arena, b),
            }
        }
        assert(needs.items.len <= PLAN_STEPS_MAX);
        assert(uses.items.len <= PLAN_STEPS_MAX);
        step.needs = needs.items;
        step.uses = uses.items;
    }
    plan.steps = steps.items;
    return plan;
}

pub const Check = struct { k: u32, pass: bool, note: []const u8 = "" };

pub const StepUpdate = struct {
    state: ?StepState = null,
    brief: []const u8 = "",
    who: []const u8 = "",
    needs: ?[]const i64 = null,
    uses: ?[]const i64 = null,
    accept: ?[]const []const u8 = null,
    notes: ?[]const u8 = null,
    skills: ?[]const []const u8 = null,
    checks: []const Check = &.{},
    /// Who checks the criteria: a run id or `main`; empty: nobody.
    checker: []const u8 = "",
    /// The checker is the plan's own session, which may check any step.
    owner: bool = false,
    /// When every step ends, keep the plan, step and link rows and mark the plan done instead of
    /// deleting them.
    keep_on_end: bool = false,
};

pub const Changed = struct {
    state: StepState,
    /// The step made active because this one ended and nothing else was active; 0: none.
    next_active: u32 = 0,
    /// Every step ended: the plan was deleted.
    plan_ended: bool = false,
};

/// Changes one step: its state, brief, owner and criterion checks. The acceptance gate:
/// done needs every criterion checked and passed; a step's own subagent may not check it.
/// Active and done need the step's needs ended. When a step ends and nothing is active,
/// the first todo step that can start becomes active; when every step ended, the plan is
/// deleted.
pub fn set_step(
    db: Db,
    gpa: std.mem.Allocator,
    id: i64,
    n: u32,
    update: StepUpdate,
    now_ms: i64,
) Error!Result(Changed) {
    for (update.checks) |check| if (check.note.len > NOTE_BYTES_MAX)
        return .{ .refused = .bad_text };
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try db.begin_immediate();
    var committed = false;
    defer if (!committed) db.rollback();
    const plan = (try load(db, arena, id)) orelse return .{ .refused = .no_plan };
    if (plan.state != .open) return .{ .refused = .not_open };
    if (n < 1 or n > plan.steps.len) return .{ .refused = .no_step };
    const step = &plan.steps[n - 1];
    const notes = update.notes orelse "";
    if (notes.len > STEP_NOTES_BYTES_MAX) return .{ .refused = .bad_text };
    var skills: []const u8 = "";
    if (update.skills) |names| {
        if (names.len > STEP_SKILLS_MAX) return .{ .refused = .bad_text };
        for (names) |name| if (!one_line(name, STEP_SKILL_BYTES_MAX))
            return .{ .refused = .bad_text };
        skills = try std.mem.join(arena, "\n", names);
    }
    for ([_]LinkKind{ .needs, .uses }, [_]?[]const i64{ update.needs, update.uses }) |kind, list| {
        const targets = list orelse continue;
        if (targets.len > PLAN_STEPS_MAX) return .{ .refused = .bad_link };
        for (targets) |b| if (b < 1 or b > plan.steps.len or b == n)
            return .{ .refused = .bad_link };
        try replace_links(db, id, n, kind, targets);
        if (kind == .needs) {
            step.needs = try arena.alloc(u32, targets.len);
            for (step.needs, targets) |*out, b| out.* = @intCast(b);
        }
    }
    if (update.accept) |texts| {
        if (texts.len > CRITERIA_MAX) return .{ .refused = .too_many_criteria };
        const fresh = try arena.alloc(Criterion, texts.len);
        for (fresh, texts, 0..) |*criterion, criterion_text, index| {
            if (!one_line(criterion_text, CRITERION_BYTES_MAX))
                return .{ .refused = .bad_criterion };
            criterion.* = .{ .text = criterion_text, .pass = null, .note = "" };
            if (index < step.criteria.len) {
                const previous = step.criteria[index];
                if (std.mem.eql(u8, criterion_text, previous.text)) criterion.* = previous;
            }
        }
        step.criteria = fresh;
    }
    const next = update.state orelse step.state;
    if ((next == .active or next == .done) and
        plan.waits_for(n) != 0) return .{ .refused = .needs_first };
    if (update.checks.len > 0) {
        if (update.checker.len == 0 or (std.mem.eql(u8, update.checker, step.who) and
            !update.owner))
            return .{ .refused = .checker_not_allowed };
    }
    for (update.checks) |check| {
        if (check.k < 1 or check.k > step.criteria.len) return .{ .refused = .bad_criterion };
        step.criteria[check.k - 1].pass = check.pass;
        step.criteria[check.k - 1].note = check.note;
    }
    if (next == .done) {
        for (step.criteria) |criterion| {
            const pass = criterion.pass orelse return .{ .refused = .unchecked };
            if (!pass) return .{ .refused = .failed };
        }
    }
    {
        var statement = try db.prepare(
            \\UPDATE step SET state = ?1, brief = CASE WHEN ?2 = '' THEN brief ELSE ?2 END,
            \\ who = CASE WHEN ?3 = '' THEN who ELSE ?3 END, updated = ?4,
            \\ notes = CASE WHEN ?7 THEN ?8 ELSE notes END,
            \\ skills = CASE WHEN ?9 THEN ?10 ELSE skills END WHERE plan = ?5 AND n = ?6
        );
        defer statement.finalize();
        try statement.bind_int(1, @backingInt(next));
        try statement.bind_text(2, try clip_brief(arena, update.brief));
        try statement.bind_text(3, update.who);
        try statement.bind_int(4, now_ms);
        try statement.bind_int(5, id);
        try statement.bind_int(6, n);
        try statement.bind_int(7, @intFromBool(update.notes != null));
        try statement.bind_text(8, notes);
        try statement.bind_int(9, @intFromBool(update.skills != null));
        try statement.bind_text(10, skills);
        _ = try statement.step();
    }
    if (update.accept != null) try replace_criteria(db, id, n, step.criteria);
    if (update.checks.len > 0) {
        var statement = try db.prepare(
            "UPDATE criterion SET pass = ?1, note = ?2 WHERE plan = ?3 AND n = ?4 AND k = ?5",
        );
        defer statement.finalize();
        for (update.checks) |check| {
            try statement.bind_int(1, @intFromBool(check.pass));
            try statement.bind_text(2, check.note);
            try statement.bind_int(3, id);
            try statement.bind_int(4, n);
            try statement.bind_int(5, check.k);
            _ = try statement.step();
            statement.reset();
        }
    }
    step.state = next;
    var changed: Changed = .{ .state = next };
    if (ended(next)) {
        var have_active = false;
        for (plan.steps) |other| have_active = have_active or other.state == .active;
        if (!have_active) {
            // The first free step after this one, else the first free step.
            var first: u32 = 0;
            for (plan.steps) |other| {
                if (other.state != .todo or plan.waits_for(other.n) != 0) continue;
                if (first == 0) first = other.n;
                if (other.n > n) {
                    first = other.n;
                    break;
                }
            }
            if (first != 0) {
                const other = &plan.steps[first - 1];
                other.state = .active;
                changed.next_active = other.n;
                var statement = try db.prepare(
                    "UPDATE step SET state = 1, updated = ?1 WHERE plan = ?2 AND n = ?3",
                );
                defer statement.finalize();
                try statement.bind_int(1, now_ms);
                try statement.bind_int(2, id);
                try statement.bind_int(3, other.n);
                _ = try statement.step();
            }
        }
    }
    var all_ended = true;
    for (plan.steps) |other| all_ended = all_ended and ended(other.state);
    if (all_ended) {
        assert(changed.next_active == 0);
        if (update.keep_on_end) {
            var statement = try db.prepare(
                "UPDATE plan SET state = ?1, updated = ?2 WHERE id = ?3",
            );
            defer statement.finalize();
            try statement.bind_int(1, @backingInt(PlanState.done));
            try statement.bind_int(2, now_ms);
            try statement.bind_int(3, id);
            _ = try statement.step();
        } else {
            try delete_rows(db, id);
        }
        changed.plan_ended = true;
    } else {
        try exec_plan(db, "UPDATE plan SET updated = max(updated, 0) WHERE id = ?1", id);
    }
    try db.commit();
    committed = true;
    assert(changed.state == step.state);
    return .{ .ok = changed };
}

/// Closes step `step_n` of plan `plan_id` to terminal `state` (`.done` or `.skipped`), passing
/// any criteria on `.done` and keeping the plan and step rows when the last step ends.
/// Idempotent: returns `.ok` without writing when the plan or step is missing or already ended.
pub fn close_step(
    db: Db,
    arena: std.mem.Allocator,
    plan_id: i64,
    step_n: u32,
    state: StepState,
    checker: []const u8,
    note: []const u8,
    now_ms: i64,
) Error!Result(Changed) {
    assert(ended(state));
    if (plan_id == 0 or step_n == 0) return .{ .ok = .{ .state = state } };
    const found = (try load(db, arena, plan_id)) orelse return .{ .ok = .{ .state = state } };
    if (found.state != .open or step_n > found.steps.len) return .{ .ok = .{ .state = state } };
    const step = found.steps[step_n - 1];
    if (ended(step.state)) return .{ .ok = .{ .state = step.state } };
    const checks = if (state == .done and step.criteria.len > 0) blk: {
        const list = try arena.alloc(Check, step.criteria.len);
        for (list, 1..) |*check, k| check.* = .{ .k = @intCast(k), .pass = true, .note = note };
        break :blk list;
    } else &.{};
    return set_step(db, arena, plan_id, step_n, .{
        .state = state,
        .checks = checks,
        .checker = checker,
        .owner = true,
        .keep_on_end = true,
    }, now_ms);
}

/// Picks the open, unowned step number (1-based) in `plan` for a workflow stage with ordinal
/// `stage_index` and `kind`; returns 0 when no open unowned step remains.
pub fn pick_stage_step(plan: *const Plan, stage_index: u32, kind: TaskKind) u32 {
    if (plan.state != .open) return 0;
    if (stage_index >= 1 and stage_index <= plan.steps.len) {
        const s = plan.steps[stage_index - 1];
        if (!ended(s.state) and s.who.len == 0 and (s.kind == null or s.kind.? == kind)) {
            return s.n;
        }
    }
    for (plan.steps) |s| {
        if (!ended(s.state) and s.who.len == 0 and s.kind == kind) return s.n;
    }
    for (plan.steps) |s| {
        if (!ended(s.state) and s.who.len == 0) return s.n;
    }
    return 0;
}

/// A brief as a step keeps it: trimmed, at most BRIEF_LINES lines and BRIEF_BYTES_MAX bytes
/// (cut at a character, then "…").
pub fn clip_brief(arena: std.mem.Allocator, brief: []const u8) error{OutOfMemory}![]const u8 {
    var out = std.mem.trim(u8, brief, " \t\r\n");
    var lines: u32 = 0;
    for (out, 0..) |byte, index| {
        if (byte != '\n') continue;
        lines += 1;
        if (lines == BRIEF_LINES) {
            out = out[0..index];
            break;
        }
    }
    if (out.len <= BRIEF_BYTES_MAX) return out;
    var end: usize = BRIEF_BYTES_MAX;
    while (end > 0 and out[end] & 0xc0 == 0x80) end -= 1;
    return std.mem.concat(arena, u8, &.{ std.mem.trim(u8, out[0..end], " \t\r\n"), "…" });
}

/// The plan as a short outline, one line per step: what plan show and create give.
pub fn write_outline(out: *std.Io.Writer, plan: Plan) std.Io.Writer.Error!void {
    return write_outline_of(out, plan, 0);
}

/// True when step `a` needs or uses step `b`, or `b` needs or uses `a`.
fn linked(plan: Plan, a: u32, b: u32) bool {
    if (a < 1 or b < 1 or a > plan.steps.len or b > plan.steps.len) return false;
    const first = plan.steps[a - 1];
    const second = plan.steps[b - 1];
    return std.mem.findScalar(u32, first.needs, b) != null or
        std.mem.findScalar(u32, first.uses, b) != null or
        std.mem.findScalar(u32, second.needs, a) != null or
        std.mem.findScalar(u32, second.uses, a) != null;
}

/// The outline with the line of step `only` and of each step linked to it; `only` 0 gives every
/// step. A step's subagent reads its own part: the rest of the list stays behind plan show.
pub fn write_outline_of(out: *std.Io.Writer, plan: Plan, only: u32) std.Io.Writer.Error!void {
    var done: u32 = 0;
    for (plan.steps) |step| done += @intFromBool(ended(step.state));
    try out.print("P{d} ", .{plan.id});
    try quote_write(out, plan.title);
    try out.print(" ({t}, {d}/{d} done)", .{ plan.state, done, plan.steps.len });
    if (plan.summary.len > 0) try out.print("\n  {s}", .{plan.summary});
    for (plan.steps) |step| {
        if (only > 0 and step.n != only and !linked(plan, only, step.n)) continue;
        const mark: u8 = switch (step.state) {
            .todo => ' ',
            .active => '>',
            .done => 'x',
            .skipped => '-',
            .blocked => '!',
        };
        try out.print("\n  [{c}] {d} {s}", .{ mark, step.n, step.title });
        if (step.kind) |kind| try out.print(" · kind {t}", .{kind});
        if (step.who.len > 0) try out.print(" · {s}", .{step.who});
        if (step.needs.len + step.uses.len > 0) try out.writeAll(" · ");
        for (step.needs, 0..) |need, index| {
            try out.print("{s}{d}", .{ if (index == 0) "needs " else ", ", need });
        }
        for (step.uses, 0..) |use, index| {
            const lead = if (index > 0) ", " else if (step.needs.len > 0) " · uses " else "uses ";
            try out.print("{s}{d}", .{ lead, use });
            const owner = plan.steps[use - 1].who;
            if (owner.len > 0) try out.print(" (ask {s})", .{owner});
        }
        if (step.skills.len > 0) {
            try out.writeAll(" · skills ");
            var names = std.mem.splitScalar(u8, step.skills, '\n');
            var index: u32 = 0;
            while (names.next()) |name| : (index += 1) {
                try out.print("{s}{s}", .{ if (index == 0) "" else ", ", name });
            }
        }
        if (step.criteria.len > 0) {
            var passed: u32 = 0;
            for (step.criteria) |criterion| passed += @intFromBool(criterion.pass orelse false);
            try out.print(" · {d}/{d} criteria passed", .{ passed, step.criteria.len });
        }
    }
}

/// Heading for host-written active plan blocks injected into compaction notes and handoffs.
pub const FOLD_PLAN_HEAD =
    "Active plan (from planner.db, complete or resolve all open steps before finishing):";

const FOLD_PLANS_MAX: u32 = 2;

/// Renders a compact, fresh-from-DB snapshot of open plan(s) for `session` (filtered by `cwd`
/// when non-empty) so the active checklist survives context folds without degradation.
pub fn fold_block(
    db: Db,
    arena: std.mem.Allocator,
    cwd: []const u8,
    session: []const u8,
) Error![]const u8 {
    if (session.len == 0) return "";
    var stmt = try db.prepare(if (cwd.len > 0)
        \\SELECT id FROM plan WHERE cwd = ?1 AND session = ?2 AND state = 0
        \\ ORDER BY updated DESC, id DESC LIMIT ?3
    else
        \\SELECT id FROM plan WHERE session = ?1 AND state = 0
        \\ ORDER BY updated DESC, id DESC LIMIT ?2
    );
    defer stmt.finalize();
    if (cwd.len > 0) {
        try stmt.bind_text(1, cwd);
        try stmt.bind_text(2, session);
        try stmt.bind_int(3, FOLD_PLANS_MAX);
    } else {
        try stmt.bind_text(1, session);
        try stmt.bind_int(2, FOLD_PLANS_MAX);
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    var total_open: u32 = 0;
    var plan_count: u32 = 0;
    while (try stmt.step()) {
        const record = (try load(db, arena, stmt.column_int(0))) orelse continue;
        if (plan_count == 0) out.writer.writeAll(FOLD_PLAN_HEAD) catch return error.OutOfMemory;
        plan_count += 1;
        total_open += write_fold_plan(&out.writer, record, 0) catch return error.OutOfMemory;
    }
    if (plan_count == 0) return "";
    out.writer.print(
        "\nRemaining: {d} open step(s). Do not finish with open steps left unresolved.",
        .{total_open},
    ) catch return error.OutOfMemory;
    return out.written();
}

/// Renders a fresh-from-DB snapshot of one step (and its unchecked criteria) for a subagent's
/// fold note when the subagent is assigned to a plan step.
pub fn fold_block_for_step(
    db: Db,
    arena: std.mem.Allocator,
    plan_id: i64,
    step_n: u32,
) Error![]const u8 {
    if (plan_id <= 0 or step_n == 0) return "";
    const record = (try load(db, arena, plan_id)) orelse return "";
    if (record.state != .open) return "";
    var out: std.Io.Writer.Allocating = .init(arena);
    _ = write_fold_plan(&out.writer, record, step_n) catch return error.OutOfMemory;
    return out.written();
}

fn write_fold_plan(out: *std.Io.Writer, plan: Plan, only_step: u32) std.Io.Writer.Error!u32 {
    try out.print("\nPlan P{d}: {s}", .{ plan.id, plan.title });
    if (plan.summary.len > 0) try out.print(" — {s}", .{plan.summary});
    var open_count: u32 = 0;
    for (plan.steps) |step| {
        if (only_step != 0 and step.n != only_step) continue;
        if (!ended(step.state)) open_count += 1;
        const mark: u8 = switch (step.state) {
            .todo => ' ',
            .active => '>',
            .done => 'x',
            .skipped => '-',
            .blocked => '!',
        };
        try out.print("\n  [{c}] {d}. {s} ({t})", .{ mark, step.n, step.title, step.state });
        if (step.who.len > 0) try out.print(" · {s}", .{step.who});
        if (!ended(step.state)) {
            for (step.criteria, 1..) |c, k| {
                const done_ok = c.pass orelse false;
                if (done_ok) continue;
                const tag = if (c.pass == null) "unchecked" else "failed";
                try out.print("\n      - [{s}] #{d}: {s}", .{ tag, k, c.text });
            }
        }
    }
    return open_count;
}

/// The step's summary, criteria with their state, and notes: what its subagent and a reviewer of
/// it get in their task.
pub fn write_step_delivery(out: *std.Io.Writer, step: Step) std.Io.Writer.Error!void {
    try out.print(
        "Step {d}: {s}\nSummary: {s}\nAcceptance checks:\n",
        .{ step.n, step.title, step.summary },
    );
    if (step.criteria.len == 0) try out.writeAll("No acceptance criteria.\n");
    for (step.criteria, 1..) |criterion, k| {
        const status = if (criterion.pass) |pass|
            (if (pass) "passed" else "failed")
        else
            "unchecked";
        try out.print("{d}. {s} ({s}", .{ k, criterion.text, status });
        if (criterion.note.len > 0) try out.print(": {s}", .{criterion.note});
        try out.writeAll(")\n");
    }
    try out.print("Notes:\n{s}", .{if (step.notes.len > 0) step.notes else "No notes yet."});
}

/// "\nDecisions:\n" and one line per decision of plan `id`, oldest first; nothing with none.
pub fn write_decisions(db: Db, out: *std.Io.Writer, id: i64) (Error || std.Io.Writer.Error)!void {
    var statement = try db.prepare("SELECT id, n, what, why, evidence, result FROM decision " ++
        "WHERE plan = ?1 ORDER BY id LIMIT ?2");
    defer statement.finalize();
    try statement.bind_int(1, id);
    try statement.bind_int(2, DECISIONS_SHOWN_MAX);
    var count: u32 = 0;
    while (try statement.step()) : (count += 1) {
        if (count == 0) try out.writeAll("\nDecisions:\n");
        try out.print("D{d}", .{statement.column_int(0)});
        const n = statement.column_int(1);
        if (n > 0) try out.print(" step {d}", .{n});
        try out.print(": {s} · why: {s} · evidence: {s}", .{
            statement.column_text(2), statement.column_text(3), statement.column_text(4),
        });
        const result = statement.column_text(5);
        if (result.len > 0) try out.print(" · result: {s}", .{result});
        try out.writeByte('\n');
    }
}

/// Deletes a plan and every row of it (the triggers take criteria, entries, decisions).
fn replace_links(db: Db, id: i64, n: u32, kind: LinkKind, targets: []const i64) Error!void {
    assert(targets.len <= PLAN_STEPS_MAX);
    var delete = try db.prepare("DELETE FROM link WHERE plan = ?1 AND a = ?2 AND kind = ?3");
    defer delete.finalize();
    try delete.bind_int(1, id);
    try delete.bind_int(2, n);
    try delete.bind_int(3, @backingInt(kind));
    _ = try delete.step();
    var insert = try db.prepare("INSERT OR IGNORE INTO link (plan,a,kind,b) VALUES (?1,?2,?3,?4)");
    defer insert.finalize();
    for (targets) |target| {
        try insert.bind_int(1, id);
        try insert.bind_int(2, n);
        try insert.bind_int(3, @backingInt(kind));
        try insert.bind_int(4, target);
        _ = try insert.step();
        insert.reset();
    }
}

fn replace_criteria(db: Db, id: i64, n: u32, criteria: []const Criterion) Error!void {
    assert(criteria.len <= CRITERIA_MAX);
    var delete = try db.prepare("DELETE FROM criterion WHERE plan = ?1 AND n = ?2");
    defer delete.finalize();
    try delete.bind_int(1, id);
    try delete.bind_int(2, n);
    _ = try delete.step();
    var insert = try db.prepare(
        "INSERT INTO criterion (plan,n,k,text,pass,note) VALUES (?1,?2,?3,?4," ++
            "CASE WHEN ?5 < 0 THEN NULL ELSE ?5 END,?6)",
    );
    defer insert.finalize();
    for (criteria, 1..) |criterion, index| {
        try insert.bind_int(1, id);
        try insert.bind_int(2, n);
        try insert.bind_int(3, @intCast(index));
        try insert.bind_text(4, criterion.text);
        try insert.bind_int(5, if (criterion.pass) |pass| @as(i64, @intFromBool(pass)) else -1);
        try insert.bind_text(6, criterion.note);
        _ = try insert.step();
        insert.reset();
    }
}

fn delete_rows(db: Db, id: i64) Error!void {
    try exec_plan(db, "DELETE FROM step WHERE plan = ?1", id);
    try exec_plan(db, "DELETE FROM link WHERE plan = ?1", id);
    try exec_plan(db, "DELETE FROM plan WHERE id = ?1", id);
}

/// Drops an open plan: it is deleted at once.
pub fn drop(db: Db, id: i64) Error!Result(void) {
    try db.begin_immediate();
    var committed = false;
    defer if (!committed) db.rollback();
    var statement = try db.prepare("SELECT state FROM plan WHERE id = ?1");
    defer statement.finalize();
    try statement.bind_int(1, id);
    if (!try statement.step()) return .{ .refused = .no_plan };
    if (statement.column_int(0) != @backingInt(PlanState.open)) {
        return .{ .refused = .not_open };
    }
    try delete_rows(db, id);
    try db.commit();
    committed = true;
    return .{ .ok = {} };
}

/// `body` when it fits an entry. A longer one keeps its start, cut at a UTF-8 boundary, and
/// ends with `ENTRY_CUT`; the marker counts toward the limit.
pub fn entry_clip(arena: std.mem.Allocator, body: []const u8) error{OutOfMemory}![]const u8 {
    if (body.len <= ENTRY_BYTES_MAX) return body;
    var end = ENTRY_BYTES_MAX - ENTRY_CUT.len;
    while (end > 0 and body[end] & 0xc0 == 0x80) end -= 1;
    return std.mem.concat(arena, u8, &.{ body[0..end], ENTRY_CUT });
}

/// Adds an entry to step `n`. A review carries a verdict; other kinds carry none.
pub fn add_entry(
    db: Db,
    id: i64,
    n: u32,
    kind: EntryKind,
    verdict: Verdict,
    body: []const u8,
    author: []const u8,
    now_ms: i64,
) Error!Result(i64) {
    if (body.len == 0 or body.len > ENTRY_BYTES_MAX) return .{ .refused = .bad_text };
    const verdict_ok = switch (kind) {
        .review => verdict != .none,
        .task, .report, .fix => verdict == .none,
    };
    if (!verdict_ok) return .{ .refused = .bad_text };
    try db.begin_immediate();
    var committed = false;
    defer if (!committed) db.rollback();
    if (try step_count(db, id)) |count| {
        if (n < 1 or n > count) return .{ .refused = .no_step };
    } else return .{ .refused = .no_plan };
    var statement = try db.prepare("INSERT INTO entry (plan, n, kind, verdict, body, author, " ++
        "created) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)");
    defer statement.finalize();
    try statement.bind_int(1, id);
    try statement.bind_int(2, n);
    try statement.bind_int(3, @backingInt(kind));
    try statement.bind_int(4, @backingInt(verdict));
    try statement.bind_text(5, body);
    try statement.bind_text(6, author);
    try statement.bind_int(7, now_ms);
    _ = try statement.step();
    const entry_id = db.last_insert_rowid();
    try db.commit();
    committed = true;
    return .{ .ok = entry_id };
}

/// The step count of an open plan; null when there is no open plan `id`.
fn step_count(db: Db, id: i64) Error!?u32 {
    var statement = try db.prepare(
        "SELECT (SELECT count(*) FROM step WHERE plan = ?1) FROM plan WHERE id = ?1 AND state = 0",
    );
    defer statement.finalize();
    try statement.bind_int(1, id);
    if (!try statement.step()) return null;
    return @intCast(statement.column_int(0));
}

/// The verdict of `author`'s latest review entry on any plan, else its verdict on its run
/// (work on no plan step); none when it wrote neither.
pub fn review_verdict(db: Db, author: []const u8) Error!Verdict {
    if (author.len == 0) return .none;
    {
        var statement = try db.prepare("SELECT verdict FROM entry WHERE kind = 2 AND " ++
            "author = ?1 ORDER BY id DESC LIMIT 1");
        defer statement.finalize();
        try statement.bind_text(1, author);
        if (try statement.step()) {
            return std.enums.fromInt(Verdict, statement.column_int(0)) orelse error.Mismatch;
        }
    }
    var statement = try db.prepare("SELECT verdict FROM run_verdict WHERE author = ?1");
    defer statement.finalize();
    try statement.bind_text(1, author);
    if (!try statement.step()) return .none;
    return std.enums.fromInt(Verdict, statement.column_int(0)) orelse error.Mismatch;
}

/// A verdict on a run with no plan step stays as long as a subagent run.
const RUN_VERDICT_KEEP_MS: i64 = 30 * 24 * 3600 * 1000;

/// The verdict of review run `author` when what it reviews is on no plan step: it belongs to
/// the run, and the latest one replaces the last. Older rows of other runs go on each write.
pub fn add_run_verdict(
    db: Db,
    author: []const u8,
    verdict: Verdict,
    body: []const u8,
    now_ms: i64,
) Error!void {
    assert(author.len != 0);
    assert(verdict != .none);
    assert(body.len != 0 and body.len <= ENTRY_BYTES_MAX);
    try db.begin_immediate();
    var committed = false;
    defer if (!committed) db.rollback();
    {
        var old = try db.prepare("DELETE FROM run_verdict WHERE created < ?1");
        defer old.finalize();
        try old.bind_int(1, now_ms - RUN_VERDICT_KEEP_MS);
        _ = try old.step();
    }
    {
        var statement = try db.prepare("INSERT OR REPLACE INTO run_verdict (author, verdict, " ++
            "body, created) VALUES (?1, ?2, ?3, ?4)");
        defer statement.finalize();
        try statement.bind_text(1, author);
        try statement.bind_int(2, @backingInt(verdict));
        try statement.bind_text(3, body);
        try statement.bind_int(4, now_ms);
        _ = try statement.step();
    }
    try db.commit();
    committed = true;
}

/// The latest review verdict of step `n`; none when no review was written.
pub fn last_verdict(db: Db, id: i64, n: u32) Error!Verdict {
    var statement = try db.prepare("SELECT verdict FROM entry WHERE plan = ?1 AND n = ?2 AND " ++
        "kind = 2 ORDER BY id DESC LIMIT 1");
    defer statement.finalize();
    try statement.bind_int(1, id);
    try statement.bind_int(2, n);
    if (!try statement.step()) return .none;
    return std.enums.fromInt(Verdict, statement.column_int(0)) orelse error.Mismatch;
}

pub const DecisionIn = struct {
    /// 0: the plan, not one step.
    n: u32 = 0,
    what: []const u8,
    why: []const u8,
    evidence: []const u8,
    result: []const u8 = "",
    author: []const u8,
};

/// Records a decision on an open plan: what (one line), why, a pointer to its evidence.
pub fn decide(db: Db, id: i64, decision: DecisionIn, now_ms: i64) Error!Result(i64) {
    if (!one_line(decision.what, DECISION_WHAT_MAX) or !one_line(decision.why, DECISION_TEXT_MAX) or
        !one_line(decision.evidence, DECISION_TEXT_MAX)) return .{ .refused = .bad_text };
    if (decision.result.len != 0 and
        !one_line(decision.result, DECISION_TEXT_MAX)) return .{ .refused = .bad_text };
    try db.begin_immediate();
    var committed = false;
    defer if (!committed) db.rollback();
    const count = (try step_count(db, id)) orelse return .{ .refused = .no_plan };
    if (decision.n > count) return .{ .refused = .no_step };
    var statement = try db.prepare("INSERT INTO decision (plan, n, what, why, evidence, result, " ++
        "author, created, updated) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?8)");
    defer statement.finalize();
    try statement.bind_int(1, id);
    try statement.bind_int(2, decision.n);
    try statement.bind_text(3, decision.what);
    try statement.bind_text(4, decision.why);
    try statement.bind_text(5, decision.evidence);
    try statement.bind_text(6, decision.result);
    try statement.bind_text(7, decision.author);
    try statement.bind_int(8, now_ms);
    _ = try statement.step();
    const decision_id = db.last_insert_rowid();
    try db.commit();
    committed = true;
    return .{ .ok = decision_id };
}

/// Sets the result of a decision ("kept", "reverted in <sha>"); empty clears it.
pub fn decision_result(
    db: Db,
    id: i64,
    decision_id: i64,
    result: []const u8,
    now_ms: i64,
) Error!Result(void) {
    if (result.len != 0 and !one_line(result, DECISION_TEXT_MAX)) return .{ .refused = .bad_text };
    var statement = try db.prepare("UPDATE decision SET result = ?1, updated = max(updated + 1, " ++
        "?2) WHERE id = ?3 AND plan = ?4");
    defer statement.finalize();
    try statement.bind_text(1, result);
    try statement.bind_int(2, now_ms);
    try statement.bind_int(3, decision_id);
    try statement.bind_int(4, id);
    _ = try statement.step();
    if (db.changes() == 0) return .{ .refused = .no_decision };
    return .{ .ok = {} };
}

const testing = std.testing;
const store = @import("../store/store.zig");

const TestPlanner = struct {
    tmp: testing.TmpDir,
    db: Db,

    fn init() !TestPlanner {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [256]u8 = undefined;
        const path = try std.mem.printSentinel(
            &buffer,
            ".zig-cache/tmp/{s}/planner.db",
            .{&tmp.sub_path},
            0,
        );
        var refusal: store.Refusal = .{};
        return .{ .tmp = tmp, .db = try store.open(.planner, path, .read_write, &refusal) };
    }

    fn deinit(t: *TestPlanner) void {
        t.db.close();
        t.tmp.cleanup();
    }
};

test "subagents planner: create activates the first step; a plan without work is replaced" {
    var t = try TestPlanner.init();
    defer t.deinit();
    const first = (try create(t.db, "/p", "s1", "First", "", &.{.{ .title = "a" }}, 10)).ok;
    const second = (try create(t.db, "/p", "s1", "Second", "", &.{
        .{ .title = "a" },
        .{ .title = "b", .needs = &.{1} },
    }, 10)).ok;
    try testing.expect(second > first);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(@as(?Plan, null), try load(t.db, arena.allocator(), first));
    const plan = (try load(t.db, arena.allocator(), second)).?;
    try testing.expectEqual(StepState.active, plan.steps[0].state);
    try testing.expectEqual(StepState.todo, plan.steps[1].state);
    try testing.expectEqualSlices(u32, &.{1}, plan.steps[1].needs);
    try testing.expectEqual(Refusal.too_many_steps, (try create(
        t.db,
        "/p",
        "s1",
        "x",
        "",
        &@as([9]StepIn, @splat(.{ .title = "a" })),
        10,
    )).refused);
    try testing.expectEqual(
        Refusal.bad_link,
        (try create(t.db, "/p", "s1", "x", "", &.{.{ .title = "a", .needs = &.{1} }}, 10)).refused,
    );
    try testing.expectEqual(Refusal.bad_criterion, (try create(
        t.db,
        "/p",
        "s1",
        "x",
        "",
        &.{.{ .title = "a", .accept = &.{"two\nlines"} }},
        10,
    )).refused);
}

test "subagents planner: create puts a design step before its work step and maps the links" {
    var t = try TestPlanner.init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const id = (try create(t.db, "/p", "s1", "Ship", "", &.{
        .{ .title = "one" },
        .{ .title = "two", .design = true, .who = "yw_a", .needs = &.{1} },
        .{ .title = "three", .uses = &.{2} },
    }, 10)).ok;
    const plan = (try load(t.db, arena.allocator(), id)).?;
    try testing.expectEqual(4, plan.steps.len);
    try testing.expectEqualStrings("Design: two", plan.steps[1].title);
    try testing.expectEqualStrings("yw_a", plan.steps[1].who);
    try testing.expectEqual(4, plan.steps[1].criteria.len);
    try testing.expectEqualStrings("Reviewer approved", plan.steps[1].criteria[3].text);
    // The design step has no links; its work step needs it and the step the input named.
    try testing.expectEqual(0, plan.steps[1].needs.len);
    try testing.expectEqualStrings("two", plan.steps[2].title);
    try testing.expectEqualSlices(u32, &.{ 1, 2 }, plan.steps[2].needs);
    try testing.expectEqualSlices(u32, &.{3}, plan.steps[3].uses);
    try testing.expectEqual(StepState.active, plan.steps[0].state);
    // Seven steps and two design steps are more than a plan has.
    var many: [7]StepIn = @splat(.{ .title = "a" });
    many[0].design = true;
    many[1].design = true;
    try testing.expectEqual(9, expanded_count(&many));
    const too_many = try create(t.db, "/p", "s1", "x", "", &many, 10);
    try testing.expectEqual(Refusal.too_many_steps, too_many.refused);
}

test "subagents planner: acceptance gate, checker rule, next step, and the plan ends" {
    var t = try TestPlanner.init();
    defer t.deinit();
    const gpa = testing.allocator;
    const id = (try create(t.db, "/p", "s1", "Plan", "", &.{
        .{ .title = "build", .who = "yw_w", .accept = &.{ "tests pass", "docs written" } },
        .{ .title = "ship", .needs = &.{1} },
    }, 10)).ok;
    try testing.expectEqual(
        Refusal.needs_first,
        (try set_step(t.db, gpa, id, 2, .{ .state = .active }, 11)).refused,
    );
    try testing.expectEqual(
        Refusal.unchecked,
        (try set_step(t.db, gpa, id, 1, .{ .state = .done }, 11)).refused,
    );
    // The step's own subagent may not check it.
    try testing.expectEqual(Refusal.checker_not_allowed, (try set_step(
        t.db,
        gpa,
        id,
        1,
        .{ .checks = &.{.{ .k = 1, .pass = true }}, .checker = "yw_w" },
        11,
    )).refused);
    try testing.expectEqual(
        Refusal.checker_not_allowed,
        (try set_step(t.db, gpa, id, 1, .{ .checks = &.{.{ .k = 1, .pass = true }} }, 11)).refused,
    );
    try testing.expectEqual(Refusal.bad_criterion, (try set_step(
        t.db,
        gpa,
        id,
        1,
        .{ .checks = &.{.{ .k = 3, .pass = true }}, .checker = "yw_r" },
        11,
    )).refused);
    // A failed check keeps the step open; the refusal is not written.
    try testing.expectEqual(Refusal.failed, (try set_step(t.db, gpa, id, 1, .{
        .state = .done,
        .checks = &.{ .{ .k = 1, .pass = true }, .{ .k = 2, .pass = false, .note = "missing" } },
        .checker = "yw_r",
    }, 11)).refused);
    _ = (try set_step(t.db, gpa, id, 1, .{
        .checks = &.{.{ .k = 1, .pass = true }},
        .checker = "yw_r",
    }, 12)).ok;
    // The owner may check its own step.
    const changed = (try set_step(t.db, gpa, id, 1, .{
        .state = .done,
        .checks = &.{.{ .k = 2, .pass = true }},
        .checker = "yw_w",
        .owner = true,
    }, 13)).ok;
    try testing.expectEqual(@as(u32, 2), changed.next_active);
    try testing.expect(!changed.plan_ended);
    const last = (try set_step(t.db, gpa, id, 2, .{ .state = .done }, 14)).ok;
    try testing.expect(last.plan_ended);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try testing.expectEqual(@as(?Plan, null), try load(t.db, arena.allocator(), id));
    try testing.expectEqual(Refusal.no_plan, (try set_step(t.db, gpa, id, 1, .{}, 15)).refused);
    // Ids are never reused after a delete.
    const again = (try create(t.db, "/p", "s1", "Next", "", &.{.{ .title = "a" }}, 16)).ok;
    try testing.expect(again > id);
}

test "subagents planner: reviews carry a verdict; decisions are one line with evidence" {
    var t = try TestPlanner.init();
    defer t.deinit();
    const id = (try create(t.db, "/p", "s1", "Plan", "", &.{.{ .title = "a" }}, 10)).ok;
    try testing.expectEqual(Verdict.none, try last_verdict(t.db, id, 1));
    try testing.expectEqual(
        Refusal.bad_text,
        (try add_entry(t.db, id, 1, .review, .none, "ok", "yw_r", 11)).refused,
    );
    try testing.expectEqual(
        Refusal.bad_text,
        (try add_entry(t.db, id, 1, .report, .approve, "ok", "yw_w", 11)).refused,
    );
    try testing.expectEqual(
        Refusal.no_step,
        (try add_entry(t.db, id, 2, .report, .none, "ok", "yw_w", 11)).refused,
    );
    _ = (try add_entry(t.db, id, 1, .review, .changes, "fix x", "yw_r", 11)).ok;
    _ = (try add_entry(t.db, id, 1, .review, .approve, "good", "yw_r", 12)).ok;
    try testing.expectEqual(Verdict.approve, try last_verdict(t.db, id, 1));
    try testing.expectEqual(Refusal.bad_text, (try decide(
        t.db,
        id,
        .{ .what = "a\nb", .why = "w", .evidence = "e", .author = "m" },
        13,
    )).refused);
    const decision_id = (try decide(t.db, id, .{
        .n = 1,
        .what = "use UDP bell",
        .why = "no polling",
        .evidence = "bell.zig",
        .author = "main",
    }, 13)).ok;
    _ = (try decision_result(t.db, id, decision_id, "kept", 14)).ok;
    try testing.expectEqual(
        Refusal.no_decision,
        (try decision_result(t.db, id, decision_id + 9, "kept", 14)).refused,
    );
    _ = (try drop(t.db, id)).ok;
    try testing.expectEqual(Refusal.no_plan, (try decide(
        t.db,
        id,
        .{ .what = "a", .why = "w", .evidence = "e", .author = "m" },
        15,
    )).refused);
}

test "subagents planner: step kind persists and a step without kind keeps today's outline" {
    var t = try TestPlanner.init();
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const id = (try create(t.db, "/p", "s1", "Ship", "", &.{
        .{ .title = "plain" },
        .{ .title = "bug", .kind = .fix, .needs = &.{1} },
    }, 10)).ok;
    const plan = (try load(t.db, arena.allocator(), id)).?;
    try testing.expectEqual(@as(?TaskKind, null), plan.steps[0].kind);
    try testing.expectEqual(@as(?TaskKind, .fix), plan.steps[1].kind);

    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    try write_outline(&out.writer, plan);
    try testing.expectEqualStrings(
        "P1 \"Ship\" (open, 0/2 done)\n" ++
            "  [>] 1 plain\n" ++
            "  [ ] 2 bug · kind fix · needs 1",
        out.written(),
    );

    // An existing v3 planner.db without the kind column reads read-only and upgrades in place.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [256]u8 = undefined;
    const path = try std.mem.printSentinel(
        &buffer,
        ".zig-cache/tmp/{s}/old_planner.db",
        .{&tmp.sub_path},
        0,
    );
    {
        var raw = try sqlite.Db.open(path, .read_write_create);
        defer raw.close();
        try raw.set_user_version(3);
        try raw.exec(
            \\CREATE TABLE plan (id INTEGER PRIMARY KEY, cwd TEXT NOT NULL,
            \\ session TEXT NOT NULL DEFAULT '', title TEXT NOT NULL,
            \\ summary TEXT NOT NULL DEFAULT '', state INTEGER NOT NULL DEFAULT 0,
            \\ created INTEGER NOT NULL, updated INTEGER NOT NULL);
            \\CREATE TABLE step (plan INTEGER NOT NULL, n INTEGER NOT NULL, title TEXT NOT NULL,
            \\ summary TEXT NOT NULL DEFAULT '', state INTEGER NOT NULL DEFAULT 0,
            \\ who TEXT NOT NULL DEFAULT '', brief TEXT NOT NULL DEFAULT '',
            \\ updated INTEGER NOT NULL, notes TEXT NOT NULL DEFAULT '',
            \\ skills TEXT NOT NULL DEFAULT '', PRIMARY KEY (plan, n));
            \\CREATE TABLE link (plan INTEGER NOT NULL, a INTEGER NOT NULL, b INTEGER NOT NULL,
            \\ kind INTEGER NOT NULL, PRIMARY KEY (plan, a, b, kind));
            \\CREATE TABLE criterion (plan INTEGER NOT NULL, n INTEGER NOT NULL, k INTEGER NOT NULL,
            \\ text TEXT NOT NULL, pass INTEGER, note TEXT NOT NULL DEFAULT '',
            \\ PRIMARY KEY (plan, n, k));
            \\INSERT INTO plan (id, cwd, session, title, created, updated)
            \\ VALUES (1, '/p', 's1', 'Legacy', 1, 1);
            \\INSERT INTO step (plan, n, title, updated) VALUES (1, 1, 'old', 1);
        );
    }
    var refusal: store.Refusal = .{};
    {
        var ro = try store.open(.planner, path, .read_only, &refusal);
        defer ro.close();
        const legacy = (try load(ro, arena.allocator(), 1)).?;
        try testing.expectEqual(@as(?TaskKind, null), legacy.steps[0].kind);
    }
    {
        var rw = try store.open(.planner, path, .read_write, &refusal);
        defer rw.close();
        try testing.expectEqual(@as(u32, 3), try rw.user_version());
        try testing.expect(try step_has_kind(rw));
        const migrated = (try load(rw, arena.allocator(), 1)).?;
        try testing.expectEqual(@as(?TaskKind, null), migrated.steps[0].kind);
    }
}
test "planner fold_block renders open steps, unchecked criteria, and remaining count" {
    var refusal: store.Refusal = .{};
    var db = try store.open(.planner, ":memory:", .read_write, &refusal);
    defer db.close();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("", try fold_block(db, arena, "/p", "s_main"));
    const id = (try create(db, "/p", "s_main", "Ship fold persistence", "Keep plan alive", &.{
        .{ .title = "Add plan block", .accept = &.{"plan survives fold"} },
        .{ .title = "Verify checks" },
    }, 100)).ok;
    const block = try fold_block(db, arena, "/p", "s_main");
    try testing.expect(std.mem.find(u8, block, FOLD_PLAN_HEAD) != null);
    try testing.expect(std.mem.find(u8, block, "Ship fold persistence") != null);
    try testing.expect(std.mem.find(u8, block, "1. Add plan block") != null);
    try testing.expect(std.mem.find(u8, block, "[unchecked] #1: plan survives fold") != null);
    try testing.expect(std.mem.find(u8, block, "Remaining: 2 open step(s)") != null);

    const step_block = try fold_block_for_step(db, arena, id, 1);
    try testing.expect(std.mem.find(u8, step_block, "1. Add plan block") != null);
    try testing.expect(std.mem.find(u8, step_block, "2. Verify checks") == null);
}
