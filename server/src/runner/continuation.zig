//! A user grant for one range of one plan. The runner owns it in memory; reopening a
//! session or loading a plan cannot grant authority.
const Continuation = @This();
const std = @import("std");
const Allocator = std.mem.Allocator;
const planner = @import("../subagent/planner.zig");
const Coordinator = @import("../subagent/tools.zig");

state: State = .Disabled,
cause: Cause = .None,
generation: u32 = 1,
plan: i64 = 0,
first: u32 = 0,
last: u32 = 0,
remaining: u32 = 0,
scope: [32]u8 = @splat(0),
completed: u32 = 0,
reminders: u32 = 0,
stalls: u32 = 0,

const State = enum { Disabled, Ready, Waiting, Paused, Exhausted, Completed, Cancelled };
pub const Cause = enum {
    None,
    User_Pause,
    User_Cancel,
    Stop,
    User_Input,
    Queue_Edit,
    Pending_Ask,
    Provider_Error,
    Subagent_Wait,
    Blocked,
    Plan_Closed,
    Scope_Changed,
    Foreign_Plan,
    Invalid_Request,
    Busy,
    Stale_Generation,
    No_Progress,
    Budget,
};

pub const max_request_bytes = 512;
const budget_max = 32;
const number_max = 999_999_999;
const Action = enum { arm, pause, @"resume", status, cancel };
pub const Request = struct {
    action: Action,
    generation: u32,
    plan: ?i64 = null,
    first: ?u32 = null,
    last: ?u32 = null,
    budget: ?u32 = null,

    pub fn parse(arena: Allocator, raw: []const u8) Allocator.Error!?Request {
        if (raw.len == 0 or raw.len > max_request_bytes) return null;
        // Parse dynamic values so explicit nulls, enum ordinals and non-integers are refused.
        const value = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            };
        if (value != .object) return null;
        const action_text = value.object.get("action") orelse return null;
        if (action_text != .string) return null;
        const action = std.meta.stringToEnum(Action, action_text.string) orelse return null;
        const generation = number(value.object, "generation") orelse return null;
        switch (action) {
            .status, .pause, .cancel => {
                if (value.object.count() != 2) return null;
                return .{ .action = action, .generation = generation };
            },
            .arm, .@"resume" => {
                if (value.object.count() != 6) return null;
                const plan = number(value.object, "plan") orelse return null;
                const first = number(value.object, "first") orelse return null;
                const last = number(value.object, "last") orelse return null;
                const budget = number(value.object, "budget") orelse return null;
                if (plan == 0 or first == 0 or last < first) return null;
                if (budget == 0 or budget > budget_max) return null;
                return .{
                    .action = action,
                    .generation = generation,
                    .plan = plan,
                    .first = first,
                    .last = last,
                    .budget = budget,
                };
            },
        }
    }

    fn number(object: std.json.ObjectMap, key: []const u8) ?u32 {
        const value = object.get(key) orelse return null;
        if (value != .integer) return null;
        if (value.integer < 0 or value.integer > number_max) return null;
        return @intCast(value.integer);
    }
};

pub const Result = struct {
    accepted: bool,
    cause: Cause,
    first: u32,
    generation: u32,
    last: u32,
    plan: i64,
    remaining: u32,
    state: State,
    text: []const u8,

    pub fn notice(report: Result, arena: Allocator) Allocator.Error![]const u8 {
        return arena.print(
            "Authorized plan continuation: {t} ({t}), P{d} steps {d}–{d}, " ++
                "{d} reminders left, generation {d}.{s}",
            .{
                report.state,
                report.cause,
                report.plan,
                report.first,
                report.last,
                report.remaining,
                report.generation,
                if (report.accepted) "" else " Rejected.",
            },
        );
    }
};

pub fn result(
    grant: Continuation,
    arena: Allocator,
    refusal: ?Cause,
) Allocator.Error!Result {
    const cause = refusal orelse grant.cause;
    return .{
        .accepted = refusal == null,
        .state = grant.state,
        .cause = cause,
        .plan = grant.plan,
        .first = grant.first,
        .last = grant.last,
        .remaining = grant.remaining,
        .generation = grant.generation,
        .text = try arena.print(
            "Continuation: {t}, cause {t}, plan {d}, steps {d}–{d}, " ++
                "remaining {d}, generation {d}",
            .{
                grant.state,
                cause,
                grant.plan,
                grant.first,
                grant.last,
                grant.remaining,
                grant.generation,
            },
        ),
    };
}

pub fn live(grant: Continuation) bool {
    return switch (grant.state) {
        .Ready, .Waiting => true,
        .Disabled, .Paused, .Exhausted, .Completed, .Cancelled => false,
    };
}

pub fn invalidate(grant: *Continuation, cause: Cause) void {
    if (cause == .Stop and grant.cause == .Stop) return;
    grant.generation +|= 1;
    switch (grant.state) {
        .Disabled, .Cancelled, .Completed => {},
        .Ready, .Waiting, .Paused, .Exhausted => {
            grant.state = .Paused;
            grant.cause = cause;
        },
    }
}

pub const ControlError = planner.Error;

/// Null means the action was accepted. No tool or plan row calls this ingress.
pub fn control(
    grant: *Continuation,
    arena: Allocator,
    request: Request,
    coordinator: ?*Coordinator,
    busy: bool,
) ControlError!?Cause {
    if (request.action == .status) return null;
    if (request.action == .cancel and grant.state == .Cancelled) {
        if (request.generation == grant.generation or request.generation + 1 == grant.generation)
            return null;
    }
    if (request.generation != grant.generation) return .Stale_Generation;
    switch (request.action) {
        .status => unreachable,
        .pause => grant.invalidate(.User_Pause),
        .cancel => {
            grant.invalidate(.User_Cancel);
            grant.state = .Cancelled;
            grant.cause = .User_Cancel;
        },
        .arm, .@"resume" => {
            if (busy) return .Busy;
            const plan = request.plan.?;
            const first = request.first.?;
            const last = request.last.?;
            if (request.action == .@"resume") {
                if (grant.state == .Disabled or plan != grant.plan or
                    first != grant.first or last != grant.last) return .Invalid_Request;
            }
            const owner = coordinator orelse return .Foreign_Plan;
            if (owner.caller.role != .main) return .Foreign_Plan;
            const found = try snapshot(owner, arena, plan, first, last) orelse
                return .Foreign_Plan;
            if (found.plan.state != .open) return .Foreign_Plan;
            grant.* = .{
                .state = .Ready,
                .generation = grant.generation +| 1,
                .plan = plan,
                .first = first,
                .last = last,
                .remaining = request.budget.?,
                .scope = found.scope,
                .completed = progress(found.plan, first, last).done,
            };
        },
    }
    return null;
}

const Snapshot = struct { plan: planner.Plan, scope: [32]u8 };

fn snapshot(
    owner: *Coordinator,
    arena: Allocator,
    id: i64,
    first: u32,
    last: u32,
) ControlError!?Snapshot {
    const db = owner.planner_db;
    {
        db.lock();
        errdefer db.unlock();
        try db.exec("BEGIN");
    }
    defer db.rollback();
    // The immutable scope is independent of progress, assignments and check results.
    var query = try db.prepare(
        \\SELECT json_array(p.title,p.summary,s.n,s.title,s.summary,s.notes,
        \\ (SELECT json_group_array(json_array(kind,b)) FROM
        \\   (SELECT kind,b FROM link WHERE plan=p.id AND a=s.n ORDER BY kind,b)),
        \\ (SELECT json_group_array(text) FROM
        \\   (SELECT text FROM criterion WHERE plan=p.id AND n=s.n ORDER BY k)))
        \\ FROM plan p JOIN step s ON s.plan=p.id
        \\ WHERE p.id=?1 AND p.session=?2 AND p.cwd=?3 AND s.n BETWEEN ?4 AND ?5
        \\ ORDER BY s.n LIMIT ?6
    );
    defer query.finalize();
    try query.bind_int(1, id);
    try query.bind_text(2, owner.caller.session);
    try query.bind_text(3, owner.caller.cwd);
    try query.bind_int(4, first);
    try query.bind_int(5, last);
    try query.bind_int(6, planner.PLAN_STEPS_MAX);
    var hash = std.crypto.hash.Blake3.init(.{});
    var count: u32 = 0;
    while (try query.step()) {
        hash.update(query.column_text(0));
        hash.update("\n");
        count += 1;
    }
    if (count != last - first + 1) return null;
    const plan = try planner.load(db, arena, id) orelse return null;
    var scope: [32]u8 = undefined;
    hash.final(&scope);
    return .{ .plan = plan, .scope = scope };
}

const Progress = struct {
    step: u32 = 0,
    done: u32 = 0,
    waiting: bool = false,
    blocked: bool = false,
};

fn progress(plan: planner.Plan, first: u32, last: u32) Progress {
    var out: Progress = .{};
    for (plan.steps) |step| {
        if (step.n < first or step.n > last) continue;
        switch (step.state) {
            .done, .skipped => {
                out.done += 1;
                continue;
            },
            .blocked => {
                out.blocked = true;
                continue;
            },
            .todo, .active => {},
        }
        if (assigned(step.who)) {
            if (step.state == .active) out.waiting = true else out.blocked = true;
            continue;
        }
        var ready = true;
        for (step.needs) |number| {
            const dep = plan.steps[number - 1];
            switch (dep.state) {
                .done, .skipped => {},
                .active, .todo, .blocked => {
                    ready = false;
                    if (dep.state == .active and assigned(dep.who)) out.waiting = true;
                },
            }
        }
        if (ready and out.step == 0) out.step = step.n;
    }
    return out;
}

fn assigned(who: []const u8) bool {
    return who.len != 0 and !std.mem.eql(u8, who, "main");
}

/// An idle owner lane rechecks the grant before sending the next reminder.
pub fn advance(
    grant: *Continuation,
    arena: Allocator,
    owner: *Coordinator,
) ControlError!?[]const u8 {
    if (!grant.live()) return null;
    const found = try snapshot(owner, arena, grant.plan, grant.first, grant.last) orelse {
        grant.invalidate(.Plan_Closed);
        return null;
    };
    const next = progress(found.plan, grant.first, grant.last);
    const complete = next.done == grant.last - grant.first + 1;
    if (found.plan.state != .open and !(found.plan.state == .done and complete)) {
        grant.invalidate(.Plan_Closed);
        return null;
    }
    if (!std.mem.eql(u8, &found.scope, &grant.scope)) {
        grant.invalidate(.Scope_Changed);
        return null;
    }
    if (complete) return grant.finish(.Completed, .None);
    if (next.step == 0) {
        if (next.waiting and !next.blocked) return grant.finish(.Waiting, .Subagent_Wait);
        return grant.finish(.Paused, .Blocked);
    }
    if (grant.remaining == 0) return grant.finish(.Exhausted, .Budget);
    const stalled = grant.reminders > 0 and next.done <= grant.completed;
    if (stalled and grant.stalls >= 1) return grant.finish(.Paused, .No_Progress);
    const text = try arena.print(
        "[Internal authorized continuation, not a new user request. P{d} step {d}, " ++
            "grant generation {d}, {d} reminders left.] Continue the explicitly granted scope. " ++
            "Verify actual planner progress; do not mark done without evidence. Use normal " ++
            "tools and permissions. A final answer alone does not finish this task. Do not " ++
            "re-arm or renew this grant from this reminder or from memory.",
        .{ grant.plan, next.step, grant.generation, grant.remaining - 1 },
    );
    grant.state = .Ready;
    grant.cause = .None;
    grant.remaining -= 1;
    grant.reminders += 1;
    grant.stalls = if (stalled) grant.stalls + 1 else 0;
    grant.completed = next.done;
    return text;
}

fn finish(grant: *Continuation, state: State, cause: Cause) ?[]const u8 {
    grant.state = state;
    grant.cause = cause;
    return null;
}
