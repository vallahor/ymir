//! The Plan view (opened from the add-view menu) and `/plan` in chat.
//! Reads project plans through the `plan/read` wire method, caches them by ID,
//! renders progress and steps, exports Markdown, and intercepts `/plan [id]` locally.

const std = @import("std");
const ymui = @import("ymui");
const ymir_client = @import("ymir_client");

const Allocator = std.mem.Allocator;
const Context = ymui.Context;
const ColorToken = ymui.command.ColorToken;
const Icon = ymui.command.Icon;
const Writer = std.Io.Writer;
const wire = ymir_client.wire;
const Timeline = ymir_client.timeline.Timeline;

pub const PlanState = wire.PlanState;
pub const StepState = wire.PlanStepState;

/// Maximum plans retained in the shared cache (matches server PLANS_MAX).
pub const PLANS_MAX: u32 = 100;
/// Maximum steps kept per cached plan.
pub const STEPS_MAX: u32 = 256;
/// Maximum links or criteria kept per step.
pub const STEP_ITEMS_MAX: u32 = 64;
/// Maximum other-plan IDs listed under the active plan.
pub const OTHERS_MAX: u32 = PLANS_MAX;

/// EN user-visible texts (reference: src/i18n/i18n.odin:1264-1275).
pub const TEXT_TITLE = "Plan";
pub const TEXT_NONE = "No plan yet";
pub const TEXT_NONE_BODY =
    "The agent makes one for work with several steps (plan); " ++
    "it shows here while the work goes on.";
pub const TEXT_COPY = "Copy";
pub const TEXT_COPIED = "Copied";
pub const TEXT_EXPORT = "Export";
pub const TEXT_EXPORTED_PREFIX = "Saved to ";
pub const TEXT_EXPORT_FAILED = "The plan could not be saved";
pub const TEXT_OTHERS = "Other plans of this project";
pub const TEXT_NO_OPEN = "This project has no open plan";

pub const Error = Allocator.Error;
pub const DrawError = ymui.context.Error || Allocator.Error;
pub const ChatError = ymir_client.timeline.Error;

pub const Criterion = struct {
    n: u32 = 0,
    text: []const u8,
    checked: bool = false,
    pass: bool = false,
    note: []const u8 = "",
};

pub const Step = struct {
    n: u32,
    title: []const u8,
    state: StepState = .todo,
    who: []const u8 = "",
    skills: []const []const u8 = &.{},
    summary: []const u8 = "",
    brief: []const u8 = "",
    notes: []const u8 = "",
    needs: []const u32 = &.{},
    uses: []const u32 = &.{},
    accept: []const Criterion = &.{},
};

pub const Plan = struct {
    id: i64 = 0,
    cwd: []const u8 = "",
    session: []const u8 = "",
    title: []const u8 = "",
    summary: []const u8 = "",
    state: PlanState = .open,
    updated: i64 = 0,
    steps: []const Step = &.{},
};

pub const ProgressState = enum(u8) { unknown, replaced, incomplete, complete };

pub const Progress = struct {
    state: ProgressState = .unknown,
    completed: u32 = 0,
    skipped: u32 = 0,
    blocked: u32 = 0,
    remaining: u32 = 0,
    review_pending: u32 = 0,
    review_failed: u32 = 0,
    next: u32 = 0,
};

pub const StepIcon = struct {
    icon: Icon,
    color: ColorToken,
};

pub const CacheStamp = struct {
    id: i64,
    stamp: u64,
};

pub const PollUpdate = struct {
    plan: Plan,
    stamp: u64,
};

pub const PollResult = struct {
    cwd: []const u8 = "",
    pick: i64 = 0,
    selected: i64 = 0,
    others: []const i64 = &.{},
    wanted: []const i64 = &.{},
    updates: []const PollUpdate = &.{},
    chat_pending: bool = false,
    chat_id: i64 = 0,
};

pub const PollOutcome = struct {
    changed: bool = false,
    chat_plan: ?i64 = null,
    chat_missing: ?i64 = null,
    chat_no_open: bool = false,
    chat_composer_hash: u64 = 0,
};

/// Owned copy of one cached plan; all allocations belong to the PlanView's allocator.
pub const OwnedPlan = struct {
    id: i64 = 0,
    cwd: []u8 = &.{},
    session: []u8 = &.{},
    title: []u8 = &.{},
    summary: []u8 = &.{},
    state: PlanState = .open,
    updated: i64 = 0,
    steps: []Step = &.{},
    // Backing buffers for Step slices so `as_plan` returns a plain `Plan` view.
    strings: std.ArrayList(u8) = .empty,
    skills: std.ArrayList([]const u8) = .empty,
    links: std.ArrayList(u32) = .empty,
    criteria: std.ArrayList(Criterion) = .empty,

    pub fn clone(gpa: Allocator, src: Plan) Error!OwnedPlan {
        var out: OwnedPlan = .{
            .id = src.id,
            .state = src.state,
            .updated = src.updated,
        };
        errdefer out.deinit(gpa);
        out.cwd = try gpa.dupe(u8, src.cwd);
        out.session = try gpa.dupe(u8, src.session);
        out.title = try gpa.dupe(u8, src.title);
        out.summary = try gpa.dupe(u8, src.summary);
        const step_count = @min(src.steps.len, STEPS_MAX);
        out.steps = try gpa.alloc(Step, step_count);
        for (out.steps) |*s| s.* = .{ .n = 0, .title = "" };

        // First pass: measure backing buffers so slice pointers never relocate.
        var str_bytes: usize = 0;
        var skill_count: usize = 0;
        var link_count: usize = 0;
        var crit_count: usize = 0;
        for (src.steps[0..step_count]) |s| {
            str_bytes += s.title.len + s.who.len + s.summary.len + s.brief.len + s.notes.len;
            const sk = @min(s.skills.len, STEP_ITEMS_MAX);
            skill_count += sk;
            for (s.skills[0..sk]) |skill| str_bytes += skill.len;
            link_count += @min(s.needs.len, STEP_ITEMS_MAX) + @min(s.uses.len, STEP_ITEMS_MAX);
            const cr = @min(s.accept.len, STEP_ITEMS_MAX);
            crit_count += cr;
            for (s.accept[0..cr]) |c| str_bytes += c.text.len + c.note.len;
        }
        try out.strings.ensureTotalCapacityPrecise(gpa, str_bytes);
        try out.skills.ensureTotalCapacityPrecise(gpa, skill_count);
        try out.links.ensureTotalCapacityPrecise(gpa, link_count);
        try out.criteria.ensureTotalCapacityPrecise(gpa, crit_count);

        for (src.steps[0..step_count], out.steps) |s, *dst| {
            const title = copy_str(&out.strings, s.title);
            const who = copy_str(&out.strings, s.who);
            const summary = copy_str(&out.strings, s.summary);
            const brief = copy_str(&out.strings, s.brief);
            const notes = copy_str(&out.strings, s.notes);

            const sk_start = out.skills.items.len;
            for (s.skills[0..@min(s.skills.len, STEP_ITEMS_MAX)]) |skill| {
                out.skills.appendAssumeCapacity(copy_str(&out.strings, skill));
            }
            const needs_start = out.links.items.len;
            for (s.needs[0..@min(s.needs.len, STEP_ITEMS_MAX)]) |n| {
                out.links.appendAssumeCapacity(n);
            }
            const uses_start = out.links.items.len;
            for (s.uses[0..@min(s.uses.len, STEP_ITEMS_MAX)]) |u| {
                out.links.appendAssumeCapacity(u);
            }
            const cr_start = out.criteria.items.len;
            for (s.accept[0..@min(s.accept.len, STEP_ITEMS_MAX)]) |c| {
                out.criteria.appendAssumeCapacity(.{
                    .n = c.n,
                    .text = copy_str(&out.strings, c.text),
                    .checked = c.checked,
                    .pass = c.pass,
                    .note = copy_str(&out.strings, c.note),
                });
            }
            dst.* = .{
                .n = s.n,
                .title = title,
                .state = s.state,
                .who = who,
                .skills = out.skills.items[sk_start..],
                .summary = summary,
                .brief = brief,
                .notes = notes,
                .needs = out.links.items[needs_start..uses_start],
                .uses = out.links.items[uses_start..],
                .accept = out.criteria.items[cr_start..],
            };
        }
        return out;
    }

    fn copy_str(buf: *std.ArrayList(u8), text: []const u8) []const u8 {
        if (text.len == 0) return "";
        const start = buf.items.len;
        buf.appendSliceAssumeCapacity(text);
        return buf.items[start .. start + text.len];
    }

    pub fn as_plan(owned: *const OwnedPlan) Plan {
        return .{
            .id = owned.id,
            .cwd = owned.cwd,
            .session = owned.session,
            .title = owned.title,
            .summary = owned.summary,
            .state = owned.state,
            .updated = owned.updated,
            .steps = owned.steps,
        };
    }

    pub fn deinit(owned: *OwnedPlan, gpa: Allocator) void {
        gpa.free(owned.cwd);
        gpa.free(owned.session);
        gpa.free(owned.title);
        gpa.free(owned.summary);
        gpa.free(owned.steps);
        owned.strings.deinit(gpa);
        owned.skills.deinit(gpa);
        owned.links.deinit(gpa);
        owned.criteria.deinit(gpa);
        owned.* = .{};
    }
};

pub const CacheEntry = struct {
    plan: OwnedPlan = .{},
    stamp: u64 = 0,
    generation: u64 = 0,

    pub fn deinit(entry: *CacheEntry, gpa: Allocator) void {
        entry.plan.deinit(gpa);
        entry.* = .{};
    }
};

pub const PlanView = struct {
    cache: std.AutoArrayHashMapUnmanaged(i64, CacheEntry) = .empty,
    shown: i64 = 0,
    generation: u64 = 0,
    chat_pending: bool = false,
    chat_id: i64 = 0,
    chat_session: std.ArrayList(u8) = .empty,
    chat_composer_hash: u64 = 0,
    others: std.ArrayList(i64) = .empty,
    /// Plan chosen by clicking an entry in "Other plans"; 0 = project's current plan.
    pick: i64 = 0,
    cwd: std.ArrayList(u8) = .empty,
    requested: bool = false,
    /// Non-blocking trigger consumed by the link loop to run `plan/read`.
    read_pending: bool = false,
    /// Plan ID requested for Markdown file export; consumed by the host/GUI loop.
    export_pending: ?i64 = null,
    /// True once at least one `plan/read` succeeded for this project.
    plans_ready: bool = false,
    /// Monotonic counter for screen-only `/plan` timeline rows.
    local_row_seq: u32 = 0,

    /// Clear the plan view and its cache (reference: src/gui/app_plan.odin:48).
    pub fn deinit(view: *PlanView, gpa: Allocator) void {
        for (view.cache.values()) |*entry| entry.deinit(gpa);
        view.cache.deinit(gpa);
        view.others.deinit(gpa);
        view.chat_session.deinit(gpa);
        view.cwd.deinit(gpa);
        view.* = .{};
    }

    /// Find a plan in the shared cache (reference: src/gui/app_plan.odin:60).
    pub fn cached(view: *const PlanView, id: i64) ?Plan {
        const entry = view.cache.getPtr(id) orelse return null;
        return entry.plan.as_plan();
    }

    /// Read the generation of a cached plan (reference: src/gui/app_plan.odin:65).
    pub fn cache_generation(view: *const PlanView, id: i64) u64 {
        const entry = view.cache.getPtr(id) orelse return 0;
        return entry.generation;
    }

    /// Collect the generation stamps of cached plans (reference: src/gui/app_plan.odin:70).
    pub fn cache_stamps(view: *const PlanView, gpa: Allocator) Error![]CacheStamp {
        const keys = view.cache.keys();
        const vals = view.cache.values();
        const out = try gpa.alloc(CacheStamp, keys.len);
        for (keys, vals, out) |id, entry, *dst| {
            dst.* = .{ .id = id, .stamp = entry.stamp };
        }
        return out;
    }

    /// Request a fresh plan snapshot without blocking draw
    /// (reference: src/gui/app_plan.odin:129).
    pub fn request_read(view: *PlanView, gpa: Allocator, cwd: []const u8, force: bool) Error!void {
        if (!std.mem.eql(u8, view.cwd.items, cwd)) {
            view.cwd.clearRetainingCapacity();
            try view.cwd.appendSlice(gpa, cwd);
            view.pick = 0;
            view.shown = 0;
            view.others.clearRetainingCapacity();
            view.requested = false;
        }
        if (!view.requested or force) {
            view.requested = true;
            view.read_pending = true;
        }
    }

    /// Consume the non-blocking read flag for the wire link.
    pub fn take_read(view: *PlanView) bool {
        if (!view.read_pending) return false;
        view.read_pending = false;
        return true;
    }

    /// Consume a pending Markdown export plan ID.
    pub fn take_export(view: *PlanView) ?i64 {
        const id = view.export_pending;
        view.export_pending = null;
        return id;
    }

    /// Install changed plans and resolve a pending `/plan` chat request
    /// (reference: src/gui/app_plan.odin:77).
    pub fn poll_apply(
        view: *PlanView,
        gpa: Allocator,
        current_cwd: []const u8,
        current_session: ?[]const u8,
        poll: PollResult,
    ) Error!PollOutcome {
        var out: PollOutcome = .{};

        // Evict entries no longer in the wanted set.
        var idx = view.cache.count();
        while (idx > 0) {
            idx -= 1;
            const id = view.cache.keys()[idx];
            if (!contains_id(poll.wanted, id)) {
                var removed = view.cache.values()[idx];
                view.cache.swapRemoveAt(idx);
                removed.deinit(gpa);
                out.changed = true;
                view.generation += 1;
            }
        }

        // Install updated plans (capped at PLANS_MAX).
        for (poll.updates) |update| {
            const id = update.plan.id;
            if (id <= 0) continue;
            var cloned = try OwnedPlan.clone(gpa, update.plan);
            errdefer cloned.deinit(gpa);
            if (view.cache.getPtr(id)) |entry| {
                entry.plan.deinit(gpa);
                view.generation += 1;
                entry.* = .{
                    .plan = cloned,
                    .stamp = update.stamp,
                    .generation = view.generation,
                };
            } else {
                if (view.cache.count() >= PLANS_MAX) {
                    cloned.deinit(gpa);
                    continue;
                }
                view.generation += 1;
                try view.cache.put(gpa, id, .{
                    .plan = cloned,
                    .stamp = update.stamp,
                    .generation = view.generation,
                });
            }
            out.changed = true;
        }

        // A queued result can belong to a project or selection we already left.
        if (current_session != null and
            std.mem.eql(u8, poll.cwd, current_cwd) and
            std.mem.eql(u8, poll.cwd, view.cwd.items) and
            poll.pick == view.pick and
            view.requested)
        {
            const limit = @min(poll.others.len, OTHERS_MAX);
            const next_others = poll.others[0..limit];
            if (view.shown != poll.selected or view.others.items.len != next_others.len) {
                out.changed = true;
            } else {
                for (view.others.items, next_others) |a, b| {
                    if (a != b) {
                        out.changed = true;
                        break;
                    }
                }
            }
            view.shown = poll.selected;
            view.others.clearRetainingCapacity();
            try view.others.appendSlice(gpa, next_others);

            if (view.chat_pending and poll.chat_pending and poll.chat_id == view.chat_id) {
                view.chat_pending = false;
                if (std.mem.eql(u8, view.chat_session.items, current_session.?)) {
                    const target_id = if (view.chat_id != 0) view.chat_id else view.shown;
                    if (target_id != 0 and view.cached(target_id) != null) {
                        out.chat_plan = target_id;
                        out.chat_composer_hash = view.chat_composer_hash;
                    } else if (view.chat_id != 0) {
                        out.chat_missing = view.chat_id;
                    } else {
                        out.chat_no_open = true;
                    }
                    out.changed = true;
                }
            }
        }
        return out;
    }

    /// Convert a `plan/read` wire response into a `PollResult` and install it.
    pub fn apply_wire(
        view: *PlanView,
        gpa: Allocator,
        arena: Allocator,
        current_cwd: []const u8,
        current_session: ?[]const u8,
        result: wire.PlanReadResult,
    ) Error!PollOutcome {
        view.plans_ready = true;
        const count = @min(result.plans.len, PLANS_MAX);
        const wanted = try arena.alloc(i64, count);
        var updates: std.ArrayList(PollUpdate) = try .initCapacity(arena, count);
        var others: std.ArrayList(i64) = try .initCapacity(arena, count);

        var selected: i64 = 0;
        for (result.plans[0..count], 0..) |wp, idx| {
            wanted[idx] = wp.id;
            if (view.pick != 0 and wp.id == view.pick) {
                selected = wp.id;
            } else if (selected == 0 and view.pick == 0 and wp.state == .open) {
                selected = wp.id;
            }
        }
        if (selected == 0 and count > 0 and view.pick == 0) {
            selected = result.plans[0].id;
        }
        for (result.plans[0..count]) |wp| {
            if (wp.id != selected) others.appendAssumeCapacity(wp.id);
            const steps = try arena.alloc(Step, @min(wp.steps.len, STEPS_MAX));
            for (wp.steps[0..steps.len], steps) |ws, *dst| {
                dst.* = .{
                    .n = if (ws.step > 0) @intCast(ws.step) else 0,
                    .title = ws.title,
                    .state = ws.state,
                    .who = ws.worker orelse "",
                    .summary = ws.summary,
                    .brief = ws.brief,
                    .notes = ws.notes,
                    .needs = ws.needs,
                    .uses = ws.uses,
                };
            }
            const plan: Plan = .{
                .id = wp.id,
                .cwd = current_cwd,
                .session = wp.session,
                .title = wp.title,
                .summary = wp.summary,
                .state = wp.state,
                .steps = steps,
            };
            const stamp = plan_hash(plan);
            const existing = view.cache.getPtr(wp.id);
            if (existing == null or existing.?.stamp != stamp) {
                updates.appendAssumeCapacity(.{ .plan = plan, .stamp = stamp });
            }
        }
        return view.poll_apply(gpa, current_cwd, current_session, .{
            .cwd = current_cwd,
            .pick = view.pick,
            .selected = selected,
            .others = others.items,
            .wanted = wanted,
            .updates = updates.items,
            .chat_pending = view.chat_pending,
            .chat_id = view.chat_id,
        });
    }

    /// Record a pending `/plan` request to show in chat once fresh data arrives
    /// (reference: src/gui/app_plan.odin:331).
    pub fn show_in_chat(
        view: *PlanView,
        gpa: Allocator,
        cwd: []const u8,
        session_id: []const u8,
        composer_text: []const u8,
        id: i64,
    ) Error!bool {
        try view.request_read(gpa, cwd, true);
        view.chat_pending = true;
        view.chat_id = id;
        view.chat_session.clearRetainingCapacity();
        try view.chat_session.appendSlice(gpa, session_id);
        view.chat_composer_hash = std.hash.Wyhash.hash(0, composer_text);
        return false;
    }

    /// Collect cached plan IDs created by `worker_id` (`plan.session == worker_id`), newest first.
    pub fn owned_plans_for(
        view: *const PlanView,
        worker_id: []const u8,
        out: []i64,
    ) struct { active: i64, all: []i64 } {
        var n: usize = 0;
        var active: i64 = 0;
        if (worker_id.len == 0 or out.len == 0) return .{ .active = 0, .all = out[0..0] };
        for (view.cache.values()) |*entry| {
            if (entry.plan.session.len == 0) continue;
            if (!std.mem.eql(u8, entry.plan.session, worker_id)) continue;
            if (entry.plan.state == .open and entry.plan.id > active) active = entry.plan.id;
            if (n < out.len) {
                out[n] = entry.plan.id;
                n += 1;
            }
        }
        if (n > 1) {
            for (1..n) |i| {
                var j = i;
                while (j > 0 and out[j] > out[j - 1]) : (j -= 1) {
                    std.mem.swap(i64, &out[j], &out[j - 1]);
                }
            }
        }
        return .{ .active = active, .all = out[0..n] };
    }

    /// Collect cached plan IDs where `worker_id` owns at least one step (newest first).
    pub fn assigned_plans_for(
        view: *const PlanView,
        worker_id: []const u8,
        out: []i64,
    ) []i64 {
        var n: usize = 0;
        if (worker_id.len == 0 or out.len == 0) return out[0..0];
        for (view.cache.values()) |*entry| {
            if (n >= out.len) break;
            if (entry.plan.state == .dropped) continue;
            for (entry.plan.steps) |s| {
                if (std.mem.eql(u8, s.who, worker_id)) {
                    out[n] = entry.plan.id;
                    n += 1;
                    break;
                }
            }
        }
        // Newest first (largest ID first).
        if (n <= 1) return out[0..n];
        for (1..n) |i| {
            var j = i;
            while (j > 0 and out[j] > out[j - 1]) : (j -= 1) {
                std.mem.swap(i64, &out[j], &out[j - 1]);
            }
        }
        return out[0..n];
    }
};

fn contains_id(ids: []const i64, target: i64) bool {
    for (ids) |id| {
        if (id == target) return true;
    }
    return false;
}

fn plan_hash(p: Plan) u64 {
    var h = std.hash.Fnv1a_64.init();
    h.update(std.mem.asBytes(&p.id));
    const state_byte: u8 = @backingInt(p.state);
    h.update(&.{state_byte});
    h.update(p.title);
    h.update(&.{0});
    h.update(p.summary);
    h.update(&.{0});
    for (p.steps) |s| {
        h.update(std.mem.asBytes(&s.n));
        const sb: u8 = @backingInt(s.state);
        h.update(&.{sb});
        h.update(s.title);
        h.update(&.{0});
        h.update(s.who);
        h.update(&.{0});
        h.update(s.summary);
        h.update(&.{0});
        h.update(s.brief);
        h.update(&.{0});
    }
    return h.final();
}

pub fn plan_state_text(state: PlanState) []const u8 {
    return switch (state) {
        .open => "open",
        .done => "done",
        .dropped => "dropped",
    };
}

pub fn step_state_text(state: StepState) []const u8 {
    return switch (state) {
        .todo => "todo",
        .active => "active",
        .done => "done",
        .skipped => "skipped",
        .blocked => "blocked",
    };
}

fn step_ended(state: StepState) bool {
    return switch (state) {
        .done, .skipped => true,
        .todo, .active, .blocked => false,
    };
}

/// Choose the icon and color for a plan step state (reference: src/gui/app_plan.odin:143).
pub fn step_icon(state: StepState) StepIcon {
    return switch (state) {
        .done => .{ .icon = .circle_check, .color = .success },
        .active => .{ .icon = .circle_dot, .color = .accent },
        .blocked => .{ .icon = .circle_alert, .color = .warning },
        .skipped => .{ .icon = .circle, .color = .faint_text },
        .todo => .{ .icon = .circle, .color = .muted },
    };
}

/// Read-only scope summary (reference: src/planner/progress.odin:14).
pub fn progress(p: Plan, step_filter: u32, worker: []const u8) Progress {
    var r: Progress = .{};
    if (p.id <= 0) return r;
    if (p.state == .dropped) {
        r.state = .replaced;
        return r;
    }
    if (p.steps.len == 0) return r;
    var found = false;
    for (p.steps) |s| {
        if (step_filter != 0 and s.n != step_filter) continue;
        found = true;
        if (step_filter != 0 and worker.len > 0 and s.who.len > 0 and
            !std.mem.eql(u8, s.who, worker))
        {
            r.state = .replaced;
            return r;
        }
        switch (s.state) {
            .done => r.completed += 1,
            .skipped => r.skipped += 1,
            .blocked => r.blocked += 1,
            .todo, .active => r.remaining += 1,
        }
        for (s.accept) |c| {
            if (!c.checked) {
                r.review_pending += 1;
            } else if (!c.pass) {
                r.review_failed += 1;
            }
        }
        if (r.next != 0 or (s.state != .todo and s.state != .active)) continue;
        if (worker.len > 0 and !std.mem.eql(u8, s.who, worker) and
            !(step_filter > 0 and s.who.len == 0)) continue;
        var ready = true;
        for (s.needs) |need| {
            var ended_need = false;
            for (p.steps) |dep| {
                if (dep.n == need) {
                    ended_need = step_ended(dep.state);
                    break;
                }
            }
            if (!ended_need) {
                ready = false;
                break;
            }
        }
        if (ready) r.next = s.n;
    }
    if (!found) return r;
    r.state = if (r.remaining > 0 or r.blocked > 0) .incomplete else .complete;
    return r;
}

/// Reference: src/gui/app_plan_progress.odin:8.
pub fn progress_text(gpa: Allocator, maybe_plan: ?Plan) Error![]u8 {
    const p = maybe_plan orelse return gpa.dupe(u8, "Progress unknown");
    const v = progress(p, 0, "");
    const prefix: []const u8 = switch (v.state) {
        .unknown => "Unknown · ",
        .replaced => "Replaced · ",
        .incomplete, .complete => "",
    };
    return gpa.print(
        "{s}Done {d} · Skipped {d} · Blocked {d} · Remaining {d} · " ++
            "Review pending {d} · Review failed {d}",
        .{
            prefix,      v.completed,      v.skipped,       v.blocked,
            v.remaining, v.review_pending, v.review_failed,
        },
    );
}

/// Reference: src/gui/app_plan_progress.odin:50.
pub fn progress_guidance(
    gpa: Allocator,
    maybe_plan: ?Plan,
    step_filter: u32,
    worker: []const u8,
) Error![]u8 {
    const p = maybe_plan orelse return gpa.dupe(
        u8,
        "Plan unavailable. Inspect the parent plan before choosing the next action.",
    );
    const v = progress(p, step_filter, worker);
    switch (v.state) {
        .unknown => return gpa.dupe(
            u8,
            "Scope unknown. Inspect the parent plan before choosing the next action.",
        ),
        .replaced => return gpa.dupe(
            u8,
            "Scope replaced. Check the current assignment with the supervisor.",
        ),
        .incomplete, .complete => {},
    }
    for (p.steps) |s| {
        if (step_filter > 0 and s.n != step_filter) continue;
        const fallback_blocked = v.next == 0 and s.state == .blocked and
            (worker.len == 0 or std.mem.eql(u8, s.who, worker));
        if (step_filter == 0 and s.n != v.next and !fallback_blocked) continue;
        const owner = if (s.who.len > 0) s.who else "unassigned";
        const detail = if (s.brief.len > 0) s.brief else s.summary;
        if (detail.len > 0) {
            return gpa.print(
                "Next / boundary: step {d} ({s}). Owner: {s}. {s}",
                .{ s.n, step_state_text(s.state), owner, detail },
            );
        }
        return gpa.print(
            "Next / boundary: step {d} ({s}). Owner: {s}.",
            .{ s.n, step_state_text(s.state), owner },
        );
    }
    if (v.review_failed > 0) {
        return gpa.dupe(
            u8,
            "Next / boundary: acceptance failed. The supervisor must resolve the failed checks.",
        );
    }
    if (v.review_pending > 0) {
        return gpa.dupe(
            u8,
            "Next / boundary: acceptance review pending. The supervisor must verify the checks.",
        );
    }
    if (v.state == .complete) {
        return gpa.dupe(
            u8,
            "Boundary: all scoped steps ended. Skipped work is not delivered work.",
        );
    }
    if (worker.len > 0) {
        return gpa.dupe(
            u8,
            "Boundary: no eligible owned step. Remaining work is delegated or unassigned. " ++
                "The supervisor must resolve the next assignment.",
        );
    }
    return gpa.dupe(
        u8,
        "Next / boundary: remaining work belongs to its assigned owner. " ++
            "Inspect the plan; run status is separate.",
    );
}

fn write_progress_text(w: *Writer, maybe_plan: ?Plan) Writer.Error!void {
    const p = maybe_plan orelse return w.writeAll("Progress unknown");
    const v = progress(p, 0, "");
    const prefix: []const u8 = switch (v.state) {
        .unknown => "Unknown · ",
        .replaced => "Replaced · ",
        .incomplete, .complete => "",
    };
    try w.print(
        "{s}Done {d} · Skipped {d} · Blocked {d} · Remaining {d} · " ++
            "Review pending {d} · Review failed {d}",
        .{
            prefix,      v.completed,      v.skipped,       v.blocked,
            v.remaining, v.review_pending, v.review_failed,
        },
    );
}

fn write_progress_guidance(
    w: *Writer,
    maybe_plan: ?Plan,
    step_filter: u32,
    worker: []const u8,
) Writer.Error!void {
    const p = maybe_plan orelse return w.writeAll(
        "Plan unavailable. Inspect the parent plan before choosing the next action.",
    );
    const v = progress(p, step_filter, worker);
    switch (v.state) {
        .unknown => return w.writeAll(
            "Scope unknown. Inspect the parent plan before choosing the next action.",
        ),
        .replaced => return w.writeAll(
            "Scope replaced. Check the current assignment with the supervisor.",
        ),
        .incomplete, .complete => {},
    }
    for (p.steps) |s| {
        if (step_filter > 0 and s.n != step_filter) continue;
        const fallback_blocked = v.next == 0 and s.state == .blocked and
            (worker.len == 0 or std.mem.eql(u8, s.who, worker));
        if (step_filter == 0 and s.n != v.next and !fallback_blocked) continue;
        const owner = if (s.who.len > 0) s.who else "unassigned";
        const detail = if (s.brief.len > 0) s.brief else s.summary;
        if (detail.len > 0) {
            return w.print(
                "Next / boundary: step {d} ({s}). Owner: {s}. {s}",
                .{ s.n, step_state_text(s.state), owner, detail },
            );
        }
        return w.print(
            "Next / boundary: step {d} ({s}). Owner: {s}.",
            .{ s.n, step_state_text(s.state), owner },
        );
    }
    if (v.review_failed > 0) {
        return w.writeAll(
            "Next / boundary: acceptance failed. The supervisor must resolve the failed checks.",
        );
    }
    if (v.review_pending > 0) {
        return w.writeAll(
            "Next / boundary: acceptance review pending. The supervisor must verify the checks.",
        );
    }
    if (v.state == .complete) {
        return w.writeAll(
            "Boundary: all scoped steps ended. Skipped work is not delivered work.",
        );
    }
    if (worker.len > 0) {
        return w.writeAll(
            "Boundary: no eligible owned step. Remaining work is delegated or unassigned. " ++
                "The supervisor must resolve the next assignment.",
        );
    }
    return w.writeAll(
        "Next / boundary: remaining work belongs to its assigned owner. " ++
            "Inspect the plan; run status is separate.",
    );
}

fn write_assigned_progress(
    w: *Writer,
    maybe_plan: ?Plan,
    step: u32,
    worker: []const u8,
) Writer.Error!void {
    var state: []const u8 = "unknown";
    if (maybe_plan) |p| {
        const v = progress(p, step, worker);
        switch (v.state) {
            .unknown => {},
            .replaced => state = "replaced",
            .incomplete, .complete => {
                for (p.steps) |s| {
                    if (s.n == step) {
                        state = step_state_text(s.state);
                        break;
                    }
                }
            },
        }
    }
    try w.print("Assigned step {d}: {s}", .{ step, state });
}

/// One-line worker progress from cached plans (reference: src/gui/app_plan_progress.odin:31).
pub fn worker_progress_text_buf(
    view: *const PlanView,
    plan_id: i64,
    plan_step: i64,
    own_plan: i64,
    worker: []const u8,
    buffer: []u8,
) []const u8 {
    var w: Writer = .fixed(buffer);
    write_worker_progress_text(&w, view, plan_id, plan_step, own_plan, worker) catch |err| switch (err) {
        error.WriteFailed => {},
    };
    return w.buffered();
}

fn write_worker_progress_text(
    w: *Writer,
    view: *const PlanView,
    plan_id: i64,
    plan_step: i64,
    own_plan: i64,
    worker: []const u8,
) Writer.Error!void {
    if (plan_step > 0) {
        const step: u32 = @intCast(plan_step);
        const maybe_plan = if (plan_id != 0) view.cached(plan_id) else null;
        try write_assigned_progress(w, maybe_plan, step, worker);
        if (maybe_plan) |p| {
            const v = progress(p, step, worker);
            if (v.review_failed > 0) {
                try w.writeAll(" · review failed");
            } else if (v.review_pending > 0) {
                try w.writeAll(" · review pending");
            }
        }
        return;
    }
    if (own_plan != 0) {
        try w.print("Own plan P{d} · ", .{own_plan});
        try write_progress_text(w, view.cached(own_plan));
        return;
    }
    if (plan_id != 0) {
        try w.print("Parent plan P{d} · scope unknown", .{plan_id});
    }
}

/// Multi-line worker progress detail for hover cards
/// (reference: src/gui/app_plan_progress.odin:73).
pub fn worker_progress_detail_buf(
    view: *const PlanView,
    plan_id: i64,
    plan_step: i64,
    own_plan: i64,
    worker: []const u8,
    buffer: []u8,
) []const u8 {
    var w: Writer = .fixed(buffer);
    write_worker_progress_detail(&w, view, plan_id, plan_step, own_plan, worker) catch |err| switch (err) {
        error.WriteFailed => {},
    };
    return w.buffered();
}

fn write_worker_progress_detail(
    w: *Writer,
    view: *const PlanView,
    plan_id: i64,
    plan_step: i64,
    own_plan: i64,
    worker: []const u8,
) Writer.Error!void {
    var head_buf: [256]u8 = undefined;
    const head = worker_progress_text_buf(view, plan_id, plan_step, own_plan, worker, &head_buf);
    if (head.len == 0) return;
    try w.writeAll(head);
    if (plan_step > 0) {
        const step: u32 = @intCast(plan_step);
        const maybe_plan = if (plan_id != 0) view.cached(plan_id) else null;
        try w.print(" · Parent plan P{d}\n", .{plan_id});
        try write_progress_guidance(w, maybe_plan, step, worker);
        if (maybe_plan) |p| {
            const v = progress(p, step, worker);
            try w.print(
                "\nReview pending {d} · Review failed {d}",
                .{ v.review_pending, v.review_failed },
            );
        }
    }
    if (own_plan != 0) {
        const maybe_plan = view.cached(own_plan);
        if (plan_step > 0) {
            try w.print("\nOwn plan P{d} · ", .{own_plan});
            try write_progress_text(w, maybe_plan);
        }
        try w.writeByte('\n');
        try write_progress_guidance(w, maybe_plan, 0, worker);
    }
}

/// Format a step's dependency links: `"needs 1, 2 · uses 3 (ask yw_1)"`.
/// Reference: src/planner/planner.odin:943.
pub fn links_text(gpa: Allocator, p: Plan, s: Step) Error![]u8 {
    if (s.needs.len == 0 and s.uses.len == 0) return gpa.dupe(u8, "");
    var out: Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    write_links(&out.writer, p, s) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return out.toOwnedSlice();
}

fn write_links(w: *Writer, p: Plan, s: Step) Writer.Error!void {
    for (s.needs, 0..) |k, i| {
        try w.writeAll(if (i == 0) "needs " else ", ");
        try w.print("{d}", .{k});
    }
    for (s.uses, 0..) |k, i| {
        const sep = if (i == 0)
            (if (s.needs.len > 0) " · uses " else "uses ")
        else
            ", ";
        try w.writeAll(sep);
        try w.print("{d}", .{k});
        if (k >= 1 and k <= p.steps.len and p.steps[k - 1].who.len > 0) {
            try w.print(" (ask {s})", .{p.steps[k - 1].who});
        }
    }
}

fn done_count(p: Plan) u32 {
    var n: u32 = 0;
    for (p.steps) |s| {
        if (s.state == .done) n += 1;
    }
    return n;
}

fn write_md_inline(w: *Writer, text: []const u8) Writer.Error!void {
    for (text) |ch| {
        try w.writeByte(if (ch == '\r' or ch == '\n') ' ' else ch);
    }
}

/// Format a plan as Markdown (reference: src/planner/planner.odin:1033).
pub fn markdown(gpa: Allocator, p: Plan) Error![]u8 {
    var out: Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    write_markdown(&out.writer, p) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return out.toOwnedSlice();
}

fn write_markdown(w: *Writer, p: Plan) Writer.Error!void {
    try w.print("# P{d} · ", .{p.id});
    try write_md_inline(w, p.title);
    try w.writeAll("\n\n");
    const epoch_s: u64 = if (p.updated > 0) @intCast(@divTrunc(p.updated, 1000)) else 0;
    const es = std.time.epoch.EpochSeconds{ .secs = epoch_s };
    const day = es.getEpochDay();
    const yd = day.calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    try w.print(
        "{s} · {d}/{d} done · {s} · updated {d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2} UTC\n\n",
        .{
            plan_state_text(p.state),
            done_count(p),
            p.steps.len,
            p.cwd,
            yd.year,
            md.month.numeric(),
            md.day_index + 1,
            ds.getHoursIntoDay(),
            ds.getMinutesIntoHour(),
        },
    );
    if (p.summary.len > 0) try w.print("{s}\n\n", .{p.summary});
    for (p.steps) |s| {
        const box: []const u8 = if (s.state == .done) "x" else " ";
        try w.print("- [{s}] **{d}. ", .{ box, s.n });
        try write_md_inline(w, s.title);
        try w.writeAll("**");
        if (s.state != .done and s.state != .todo) {
            try w.print(" _({s})_", .{step_state_text(s.state)});
        }
        if (s.who.len > 0) try w.print(" · {s}", .{s.who});
        if (s.needs.len > 0 or s.uses.len > 0) {
            try w.writeAll(" · ");
            try write_links(w, p, s);
        }
        try w.writeByte('\n');
        if (s.summary.len > 0) try w.print("  {s}\n", .{s.summary});
        for (s.accept, 0..) |c, ci| {
            const status: []const u8 = if (c.checked and c.pass)
                "x"
            else if (c.checked)
                "!"
            else
                " ";
            const cn = if (c.n > 0) c.n else @as(u32, @intCast(ci + 1));
            try w.print("  - [{s}] {d}. ", .{ status, cn });
            try write_md_inline(w, c.text);
            if (c.checked and !c.pass and c.note.len > 0) {
                try w.writeAll(" — ");
                try write_md_inline(w, c.note);
            }
            try w.writeByte('\n');
        }
        if (s.notes.len > 0) try w.print("\n  Notes:\n\n{s}\n", .{s.notes});
        if (s.brief.len > 0) {
            try w.writeAll("  > ");
            var lines = std.mem.splitScalar(u8, s.brief, '\n');
            var first = true;
            while (lines.next()) |line| {
                if (!first) try w.writeAll("\n  > ");
                first = false;
                try w.writeAll(line);
            }
            try w.writeByte('\n');
        }
    }
}

/// Export the plan as Markdown to `<Downloads or fallback_dir>/ymir-plan-P<id>.md`.
/// Returns the written path (caller frees), or null on failure
/// (reference: src/gui/app_plan.odin:213).
pub fn export_markdown(
    gpa: Allocator,
    io: std.Io,
    p: Plan,
    home_dir: ?[]const u8,
    fallback_dir: []const u8,
    headless: bool,
) Error!?[]u8 {
    var target_dir: []const u8 = fallback_dir;
    var downloads_buf: ?[]u8 = null;
    defer if (downloads_buf) |buf| gpa.free(buf);
    if (!headless) {
        if (home_dir) |home| {
            if (home.len > 0) {
                const candidate = try gpa.print("{s}/Downloads", .{home});
                downloads_buf = candidate;
                if (std.Io.Dir.cwd().openDir(io, candidate, .{})) |opened| {
                    var dir = opened;
                    dir.close(io);
                    target_dir = candidate;
                } else |_| {}
            }
        }
    }
    if (target_dir.len == 0) return null;
    const path = try gpa.print("{s}/ymir-plan-P{d}.md", .{ target_dir, p.id });
    errdefer gpa.free(path);
    const md = try markdown(gpa, p);
    defer gpa.free(md);
    var file = std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true }) catch {
        gpa.free(path);
        return null;
    };
    defer file.close(io);
    file.writeStreamingAll(io, md) catch {
        gpa.free(path);
        return null;
    };
    return path;
}

/// Parse `/plan`, `/plan 3`, `/plan P3`, or `/planner 3`.
/// Returns `0` for the project's current plan, `> 0` for a specific plan ID, or `null`
/// (reference: src/gui/app_plan.odin:304).
pub fn parse_command(text: []const u8) ?i64 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n\x0b\x0c");
    if (!std.mem.startsWith(u8, trimmed, "/plan")) return null;
    var rest = trimmed["/plan".len..];
    if (std.mem.startsWith(u8, rest, "ner")) rest = rest["ner".len..];
    if (rest.len > 0 and !std.ascii.isWhitespace(rest[0])) return null;
    rest = std.mem.trim(u8, rest, " \t\r\n\x0b\x0c");
    if (rest.len == 0) return 0;
    if (rest[0] == 'P' or rest[0] == 'p') rest = rest[1..];
    if (rest.len == 0) return null;
    const n = std.fmt.parseInt(i64, rest, 10) catch return null;
    if (n <= 0) return null;
    return n;
}

/// Intercept `/plan` before Send or Queue (reference: src/gui/app_plan.odin:320).
/// Returns true when the command was intercepted locally so nothing leaves the app.
pub fn local_action(
    view: *PlanView,
    gpa: Allocator,
    cwd: []const u8,
    current_session: ?[]const u8,
    editing_queue: bool,
    composer_text: []const u8,
) Error!bool {
    const session = current_session orelse return false;
    if (editing_queue) return false;
    const id = parse_command(composer_text) orelse return false;
    _ = try view.show_in_chat(gpa, cwd, session, composer_text, id);
    return true;
}

/// Insert the expanded plan Markdown as a local screen-only custom row in the timeline
/// (reference: src/gui/app_plan.odin:340). Returns the appended row index.
pub fn chat_append(
    view: *PlanView,
    gpa: Allocator,
    timeline: *Timeline,
    p: Plan,
) ChatError!u32 {
    view.local_row_seq +%= 1;
    var id_buf: [32]u8 = undefined;
    const row_id = std.mem.print(&id_buf, "local_plan_{d}", .{view.local_row_seq}) catch
        unreachable;
    const title = try gpa.print("Plan P{d} · {s}", .{ p.id, p.title });
    defer gpa.free(title);
    const md = try markdown(gpa, p);
    defer gpa.free(md);
    return timeline.append_local_custom(row_id, title, md);
}

/// Draw plan steps with icons, owners, links, summaries, and briefs
/// (reference: src/gui/app_plan.odin:161).
pub fn draw_steps(
    gpa: Allocator,
    ctx: *Context,
    p: Plan,
    highlight_step: u32,
    compact: bool,
) DrawError!void {
    for (p.steps, 0..) |s, step_idx| {
        const si = step_icon(s.state);
        const title_color: ColorToken = if (highlight_step != 0 and s.n == highlight_step)
            .accent
        else if (s.state == .skipped)
            .faint_text
        else
            .text;
        _ = try ymui.column_begin(ctx, @src(), .{
            .key = .{ .number = step_idx },
            .width = .grow,
            .gap = .xs,
        });
        defer ymui.column_end(ctx);

        _ = try ymui.row_begin(ctx, @src(), .{
            .width = .grow,
            .gap = .sm,
            .align_y = .start,
        });
        _ = try ymui.label(ctx, @src(), si.icon.glyph(), .{
            .icon = si.icon,
            .color = si.color,
            .wrap = .none,
        });
        const heading = try gpa.print("{d}. {s}", .{ s.n, s.title });
        defer gpa.free(heading);
        _ = try ymui.label(ctx, @src(), heading, .{
            .color = title_color,
            .wrap = .words,
        });
        ymui.row_end(ctx);

        const meta = try step_meta_line(gpa, p, s, compact);
        defer gpa.free(meta);
        if (meta.len > 0) {
            _ = try ymui.row_begin(ctx, @src(), .{
                .width = .grow,
                .insets = .{ .left = .lg },
            });
            _ = try ymui.label(ctx, @src(), meta, .{
                .role = .small,
                .color = .faint_text,
                .wrap = .none,
            });
            ymui.row_end(ctx);
        }

        if (!compact and s.summary.len > 0) {
            _ = try ymui.row_begin(ctx, @src(), .{
                .width = .grow,
                .insets = .{ .left = .lg },
            });
            _ = try ymui.label(ctx, @src(), s.summary, .{
                .role = .small,
                .color = .muted,
                .wrap = .words,
            });
            ymui.row_end(ctx);
        }

        if (s.brief.len > 0) {
            _ = try ymui.row_begin(ctx, @src(), .{
                .width = .grow,
                .insets = .{ .left = if (compact) .lg else .xl },
                .gap = .sm,
            });
            if (!compact) {
                _ = try ymui.box_begin(ctx, @src(), .{
                    .width = .{ .fixed = if (ctx.metrics.unit == .pixel) 2 else 1 },
                    .height = .grow,
                    .fill = .border,
                });
                ymui.box_end(ctx);
            }
            _ = try ymui.label(ctx, @src(), s.brief, .{
                .role = .small,
                .color = .muted,
                .wrap = .words,
            });
            ymui.row_end(ctx);
        }
    }
}

fn step_meta_line(gpa: Allocator, p: Plan, s: Step, compact: bool) Error![]u8 {
    var out: Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var parts: u8 = 0;
    if (compact or (s.state != .todo and s.state != .done)) {
        out.writer.writeAll(step_state_text(s.state)) catch return error.OutOfMemory;
        parts += 1;
    }
    if (s.who.len > 0) {
        if (parts > 0) out.writer.writeAll(" · ") catch return error.OutOfMemory;
        out.writer.writeAll(s.who) catch return error.OutOfMemory;
        parts += 1;
    }
    const links = try links_text(gpa, p, s);
    defer gpa.free(links);
    if (links.len > 0) {
        if (parts > 0) out.writer.writeAll(" · ") catch return error.OutOfMemory;
        out.writer.writeAll(links) catch return error.OutOfMemory;
    }
    return out.toOwnedSlice();
}

pub const DrawAction = enum(u8) {
    none,
    copied,
    export_requested,
    selected_other,
};

/// Draw the Plan view: empty state, or header (title, state, progress, Copy, Export),
/// scrollable progress/guidance/summary/steps, and selectable other plans
/// (reference: src/gui/app_plan.odin:222).
pub fn draw(
    view: *PlanView,
    gpa: Allocator,
    ctx: *Context,
    cwd: []const u8,
    width: f32,
) DrawError!DrawAction {
    try view.request_read(gpa, cwd, false);

    const root = try ymui.column_begin(ctx, @src(), .{
        .tag = "plan_view",
        .width = .grow,
        .height = .grow,
        .clip_x = true,
        .clip_y = true,
    });
    defer ymui.column_end(ctx);

    const plan = view.cached(view.shown) orelse {
        _ = try ymui.column_begin(ctx, @src(), .{
            .tag = "plan_empty",
            .width = .grow,
            .height = .grow,
            .align_x = .center,
            .align_y = .center,
            .padding = .lg,
        });
        defer ymui.column_end(ctx);
        _ = try ymui.empty_state(ctx, @src(), TEXT_NONE, .{
            .icon = .list_todo,
            .description = TEXT_NONE_BODY,
        });
        return .none;
    };

    var action: DrawAction = .none;
    const prog = try progress_text(gpa, plan);
    defer gpa.free(prog);

    // Header bar: "P3 · Title", "open · Done ...", Copy, Export.
    const pad_x: f32 = @floatFromInt(ctx.metrics.space(.md));
    const gap_x: f32 = @floatFromInt(ctx.metrics.space(.sm));
    const copy_w = ctx.text_size(.ui, TEXT_COPY).width + 44;
    const export_w = ctx.text_size(.ui, TEXT_EXPORT).width + 44;
    const title_w = @max(40, width - 2 * pad_x - 2 * gap_x - copy_w - export_w);
    const header_id = try ymui.row_begin(ctx, @src(), .{
        .tag = "plan_header",
        .width = .grow,
        .padding = .md,
        .gap = .sm,
        .align_y = .center,
    });
    _ = try ymui.column_begin(ctx, @src(), .{
        .width = .{ .fixed = title_w },
        .gap = .xs,
        .clip_x = true,
    });
    const header_title = try gpa.print("P{d} · {s}", .{ plan.id, plan.title });
    defer gpa.free(header_title);
    _ = try ymui.label(ctx, @src(), header_title, .{
        .role = .h3,
        .color = .strong,
        .wrap = .none,
    });
    const header_meta = try gpa.print("{s} · {s}", .{ plan_state_text(plan.state), prog });
    defer gpa.free(header_meta);
    _ = try ymui.label(ctx, @src(), header_meta, .{
        .role = .small,
        .color = .faint_text,
        .wrap = .none,
    });
    ymui.column_end(ctx);

    if (try ymui.buttons.button(ctx, @src(), TEXT_COPY, .{
        .tag = "plan_copy",
        .icon = .copy,
        .size = .compact,
    })) {
        const md = try markdown(gpa, plan);
        defer gpa.free(md);
        try ctx.copy(md);
        action = .copied;
    }
    if (try ymui.buttons.button(ctx, @src(), TEXT_EXPORT, .{
        .tag = "plan_export",
        .icon = .download,
        .size = .compact,
    })) {
        view.export_pending = plan.id;
        action = .export_requested;
    }
    ymui.row_end(ctx);

    // Hairline border under header bar.
    _ = try ymui.box_begin(ctx, @src(), .{
        .width = .grow,
        .height = .{ .fixed = if (ctx.metrics.unit == .pixel) 1 else 0 },
        .fill = .border,
    });
    ymui.box_end(ctx);

    const content_h = estimate_body_height(ctx, plan, view.others.items.len);
    const pane_w = @max(1, width);
    const root_h = if (ctx.box_of(root)) |rect| rect.height else ctx.metrics.size.height;
    const hdr_h = if (ctx.box_of(header_id)) |rect| rect.height else ctx.metrics.line * 3;
    const scroll_h = @max(1, root_h - hdr_h - 1);
    _ = try ymui.scroll_area.scroll_area_begin(ctx, @src(), .{
        .tag = "plan_scroll",
        .key = .{ .text = cwd },
        .width = .{ .fixed = pane_w },
        .height = .{ .fixed = scroll_h },
        .content_size = .{ .width = @max(1, pane_w - 2), .height = content_h },
    });
    defer ymui.scroll_area.scroll_area_end(ctx);

    _ = try ymui.column_begin(ctx, @src(), .{
        .width = .grow,
        .padding = .md,
        .gap = .md,
    });
    defer ymui.column_end(ctx);

    _ = try ymui.label(ctx, @src(), prog, .{ .role = .small, .color = .text, .wrap = .words });
    const guidance = try progress_guidance(gpa, plan, 0, "");
    defer gpa.free(guidance);
    _ = try ymui.label(ctx, @src(), guidance, .{ .role = .small, .color = .muted, .wrap = .words });
    if (plan.summary.len > 0) {
        _ = try ymui.label(ctx, @src(), plan.summary, .{
            .role = .small,
            .color = .muted,
            .wrap = .words,
        });
    }

    try draw_steps(gpa, ctx, plan, 0, false);

    if (view.others.items.len > 0) {
        _ = try ymui.label(ctx, @src(), TEXT_OTHERS, .{
            .tag = "plan_others",
            .role = .small,
            .color = .faint_text,
            .wrap = .none,
        });
        for (view.others.items) |other_id| {
            const other = view.cached(other_id) orelse continue;
            var tag_buf: [32]u8 = undefined;
            const row_tag = std.mem.print(&tag_buf, "plan_other_{d}", .{other.id}) catch
                unreachable;
            const label = try gpa.print(
                "P{d} · {s} · {s}",
                .{ other.id, other.title, plan_state_text(other.state) },
            );
            defer gpa.free(label);
            if (try ymui.list_item(ctx, @src(), label, .{
                .key = .{ .number = @bitCast(other.id) },
                .tag = row_tag,
                .icon = .list_todo,
            })) {
                view.pick = other.id;
                view.shown = other.id;
                try view.request_read(gpa, cwd, true);
                action = .selected_other;
                ctx.refresh(@src());
            }
        }
    }
    return action;
}

fn estimate_body_height(ctx: *const Context, p: Plan, others_count: usize) f32 {
    const line = ctx.metrics.line;
    var rows: f32 = 4;
    if (p.summary.len > 0) rows += 2;
    for (p.steps) |s| {
        rows += 2.2;
        if (s.summary.len > 0) rows += 1.5;
        if (s.brief.len > 0) rows += 1.5;
    }
    if (others_count > 0) rows += 1.5 + @as(f32, @floatFromInt(others_count)) * 1.6;
    return rows * line + 4 * line;
}

const PLAN_SUMMARY_CLIP_MAX: usize = 120;
const PLAN_JSON_BUF_MAX: usize = 16 * 1024;

pub const PlanToolAction = enum(u8) {
    create,
    step,
    list,
    show,
    other,

    pub fn parse(raw: []const u8) PlanToolAction {
        return std.meta.stringToEnum(PlanToolAction, raw) orelse .other;
    }
};

pub const PlanStepVerb = enum(u8) {
    done,
    active,
    blocked,
    todo,
    skipped,
    other,

    pub fn parse(raw: []const u8) PlanStepVerb {
        return std.meta.stringToEnum(PlanStepVerb, raw) orelse .other;
    }

    pub fn label(verb: PlanStepVerb) []const u8 {
        return switch (verb) {
            .done => "Done",
            .active => "Started",
            .blocked => "Blocked",
            .todo => "Todo",
            .skipped => "Skipped",
            .other => "Updated",
        };
    }
};

/// True when `name` is the planner tool (`plan` or `ymir_plan`).
pub fn is_plan_tool(name: []const u8) bool {
    return std.mem.eql(u8, name, "plan") or std.mem.eql(u8, name, "ymir_plan");
}

/// Format a plan tool call's chat summary line from its JSON arguments and text output.
/// reference: src/agent/plan_ui.odin:9 (plan_chat_summary).
pub fn tool_summary(
    buf: []u8,
    tool_input: []const u8,
    output: []const u8,
    fallback_title: []const u8,
) []const u8 {
    var action: PlanToolAction = .other;
    var step_verb: PlanStepVerb = .other;
    var step_num: i64 = 0;
    var create_title: []const u8 = "";
    var create_steps_count: usize = 0;

    var json_mem: [PLAN_JSON_BUF_MAX]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&json_mem);
    if (tool_input.len > 0) {
        if (std.json.parseFromSlice(std.json.Value, fba.allocator(), tool_input, .{})) |parsed| {
            if (parsed.value == .object) {
                const obj = parsed.value.object;
                if (obj.get("action")) |v| if (v == .string) {
                    action = PlanToolAction.parse(v.string);
                };
                if (obj.get("state")) |v| if (v == .string) {
                    step_verb = PlanStepVerb.parse(v.string);
                };
                if (obj.get("step")) |v| {
                    if (v == .integer) step_num = v.integer;
                }
                if (obj.get("title")) |v| if (v == .string) {
                    create_title = v.string;
                };
                if (obj.get("steps")) |v| if (v == .array) {
                    create_steps_count = v.array.items.len;
                };
            }
        } else |_| {}
    }

    var first: []const u8 = "";
    var header: []const u8 = "";
    var step_title_buf: [256]u8 = undefined;
    var step_title: []const u8 = "";
    var plans: usize = 0;

    var mark_buf: [32]u8 = undefined;
    const step_mark = if (action == .step and step_num > 0)
        std.mem.print(&mark_buf, " step {d} \"", .{step_num}) catch ""
    else
        "";

    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        if (first.len == 0) first = line;
        if (line.len > 2 and line[0] == 'P' and line[1] >= '0' and line[1] <= '9' and
            std.mem.find(u8, line, " \"") != null)
        {
            plans += 1;
            if (header.len == 0) header = line;
        }
        if (action == .step and step_title.len == 0 and step_mark.len > 0) {
            if (std.mem.find(u8, line, step_mark)) |at| {
                const tail = line[at + step_mark.len ..];
                if (std.mem.find(u8, tail, "\": ")) |end| {
                    step_title = std.mem.print(
                        &step_title_buf,
                        "{d} {s}",
                        .{ step_num, tail[0..end] },
                    ) catch "";
                }
            }
        }
        if (action == .step and line.len > 4 and line[0] == '[' and line[2] == ']') {
            var title = std.mem.trim(u8, line[3..], " \t");
            const sp = std.mem.findScalar(u8, title, ' ') orelse title.len;
            const n = std.fmt.parseInt(i64, title[0..sp], 10) catch 0;
            if (n == step_num and n > 0) {
                if (std.mem.find(u8, title, " · ")) |end| title = title[0..end];
                const kept = title[0..@min(title.len, step_title_buf.len)];
                @memcpy(step_title_buf[0..kept.len], kept);
                step_title = step_title_buf[0..kept.len];
            }
        }
    }

    if (action == .list and plans > 0) {
        return std.mem.print(buf, "Plans · {d} plans", .{plans}) catch fallback_title;
    }
    if (action == .step and step_title.len > 0) {
        const verb = step_verb.label();
        if (std.mem.find(u8, output, "every step ended:") != null) {
            return std.mem.print(buf, "{s}: {s} · plan done", .{ verb, step_title }) catch
                fallback_title;
        }
        return std.mem.print(buf, "{s}: {s}", .{ verb, step_title }) catch fallback_title;
    }
    if (header.len > 0) {
        const sp = std.mem.findScalar(u8, header, ' ') orelse header.len;
        const id = header[0..sp];
        if (action == .create) {
            const nl = std.mem.findScalar(u8, create_title, '\n') orelse create_title.len;
            return std.mem.print(
                buf,
                "Plan {s}: {s} · {d} steps",
                .{ id, create_title[0..nl], create_steps_count },
            ) catch fallback_title;
        }
        if (std.mem.findLast(u8, header, ", ")) |comma| {
            var progress_str = header[comma + 2 ..];
            if (std.mem.endsWith(u8, progress_str, ")")) {
                progress_str = progress_str[0 .. progress_str.len - 1];
            }
            return std.mem.print(buf, "Plan {s} · {s}", .{ id, progress_str }) catch
                fallback_title;
        }
        return std.mem.print(buf, "Plan {s}", .{id}) catch fallback_title;
    }
    if (first.len > 0) {
        const lim = @min(first.len, @min(PLAN_SUMMARY_CLIP_MAX, buf.len));
        @memcpy(buf[0..lim], first[0..lim]);
        return buf[0..lim];
    }
    return fallback_title;
}

const testing = std.testing;

// reference: src/agent/plan_ui.odin:9
test "plan view: tool_summary formats create, step, show, and list lines" {
    var buf: [256]u8 = undefined;
    const create_args =
        "{\"action\":\"create\",\"title\":\"Parser\",\"steps\":[\"Scout\",\"Implement\"]}";
    const create_out =
        "P81 \"Parser\" (open, 0/2 done)\n  [>] 1 Scout\n  [ ] 2 Implement";
    try testing.expectEqualStrings(
        "Plan P81: Parser · 2 steps",
        tool_summary(&buf, create_args, create_out, "plan"),
    );

    const step_args = "{\"action\":\"step\",\"step\":1,\"state\":\"done\"}";
    const step_out =
        "Updated\nP81 \"Parser\" (open, 1/2 done)\n  [x] 1 Scout\n  [>] 2 Implement";
    try testing.expectEqualStrings(
        "Done: 1 Scout",
        tool_summary(&buf, step_args, step_out, "plan"),
    );

    const done_out = "P81 step 2 \"Implement\": done; every step ended: plan completed";
    const step2_args = "{\"action\":\"step\",\"step\":2,\"state\":\"done\"}";
    try testing.expectEqualStrings(
        "Done: 2 Implement · plan done",
        tool_summary(&buf, step2_args, done_out, "plan"),
    );

    const show_args = "{\"action\":\"show\"}";
    const show_out = "P81 \"Parser\" (open, 1/2 done)\n  [x] 1 Scout\n  [>] 2 Implement";
    try testing.expectEqualStrings(
        "Plan P81 · 1/2 done",
        tool_summary(&buf, show_args, show_out, "plan"),
    );

    const list_args = "{\"action\":\"list\"}";
    const list_out = "P81 \"Parser\" (open, 1/2 done)\nP82 \"Lexer\" (open, 0/1 done)";
    try testing.expectEqualStrings(
        "Plans · 2 plans",
        tool_summary(&buf, list_args, list_out, "plan"),
    );

    try testing.expect(is_plan_tool("plan"));
    try testing.expect(is_plan_tool("ymir_plan"));
    try testing.expect(!is_plan_tool("bash"));
}
