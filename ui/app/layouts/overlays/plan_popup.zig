//! Subagent plan popup: page selection, layout measurement, anchoring, geometry,
//! navigation, and rendering of a subagent's own plans, assigned parent plan steps,
//! or untracked task page.

const std = @import("std");
const titan = @import("titan");
const plan_view = @import("../../pages/plan/plan_view.zig");

const Allocator = std.mem.Allocator;
const Context = titan.Context;
const ColorToken = titan.command.ColorToken;
const Icon = titan.command.Icon;
const Id = titan.Id;
const Rect = titan.metrics.Rect;
const TextRole = titan.metrics.TextRole;
const Writer = std.Io.Writer;
const elements = titan.elements;
const div = elements.div;
const Gap = titan.components.Gap;

pub const PlanState = plan_view.PlanState;
pub const StepState = plan_view.StepState;
pub const Criterion = plan_view.Criterion;
pub const Step = plan_view.Step;
pub const Plan = plan_view.Plan;

/// Fixed popup card logical dimensions so buttons never jump between plans.
pub const PLAN_POP_W: f32 = 440;
pub const PLAN_POP_H: f32 = 360;
pub const PLAN_NAV: f32 = 28;
pub const PLAN_META_H: f32 = 24;
pub const PLAN_IDS_MAX: u32 = 64;
pub const PLAN_TASK_PICK: i64 = -1;
/// Hard bound on cached wrapped lines in one popup page.
pub const WRAP_LINES_MAX: u32 = 4096;

/// EN user-visible strings (reference: src/i18n/i18n.odin:813, 910-917).
pub const TEXT_NO_OWN_PLAN = "No current own plan";
pub const TEXT_PREVIOUS = "Previous plan";
pub const TEXT_NEXT = "Next plan";
pub const TEXT_NEWEST = "This is the newest plan";
pub const TEXT_OLDEST = "This is the oldest plan";
pub const TEXT_TASK = "Task";
pub const TEXT_LAST_REPORT = "Last report";
pub const TEXT_LOADING = "Loading plan…";
pub const TEXT_UNAVAILABLE = "Planner tracking is unavailable.";

pub const Error = Allocator.Error;
pub const DrawError = titan.context.Error || Allocator.Error;

/// Snapshot of a subagent's plan-related facts passed into popup measurement and draw.
pub const SubagentFacts = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    display_title: []const u8 = "",
    display_description: []const u8 = "",
    brief: []const u8 = "",
    task: []const u8 = "",
    result: []const u8 = "",
    status: []const u8 = "",
    own_plan: i64 = 0,
    plan: i64 = 0,
    plan_step: i64 = 0,
    plan_pick: i64 = 0,
    plan_popup: bool = false,
    plans_ready: bool = false,
    plan_history: []const i64 = &.{},
    assigned_plans: []const i64 = &.{},
};

/// Pages one subagent can walk, newest first; id 0 is the task page.
pub const PlanIds = struct {
    n: u32 = 0,
    v: [PLAN_IDS_MAX + 1]i64 = @splat(0),

    /// Add a unique positive plan ID to the page list
    /// (reference: src/gui/app_plan_popup.odin:53).
    pub fn add(ids: *PlanIds, id: i64) void {
        if (id <= 0 or ids.n >= PLAN_IDS_MAX) return;
        for (ids.v[0..ids.n]) |existing| {
            if (existing == id) return;
        }
        ids.v[ids.n] = id;
        ids.n += 1;
    }

    pub fn slice(ids: *const PlanIds) []const i64 {
        return ids.v[0..ids.n];
    }
};

pub const LineRange = struct {
    start: u32,
    end: u32,
};

pub const WrapResult = struct {
    range: [2]u32,
    height: f32,
};

pub const PlanPopupRow = struct {
    y: f32 = 0,
    title: []u8 = &.{},
    meta: []u8 = &.{},
    state: StepState = .todo,
    assigned: bool = false,
};

pub const PlanScrolled = struct {
    owner: Id = .none,
    page: i64 = 0,

    pub fn eql(a: PlanScrolled, b: PlanScrolled) bool {
        return a.owner == b.owner and a.page == b.page;
    }
};

pub const LineHeights = struct {
    ui: f32 = 16,
    small: f32 = 16,
    medium: f32 = 16,

    pub fn eql(a: LineHeights, b: LineHeights) bool {
        return a.ui == b.ui and a.small == b.small and a.medium == b.medium;
    }

    pub fn for_role(h: LineHeights, role: TextRole) f32 {
        return switch (role) {
            .small => h.small,
            .h3, .h2, .h1 => h.medium,
            else => h.ui,
        };
    }

    pub fn from_context(ctx: *const Context) LineHeights {
        const ui_h = ctx.text_size(.ui, "Ag").height;
        const small_h = ctx.text_size(.small, "Ag").height;
        const med_h = ctx.text_size(.h3, "Ag").height;
        return .{
            .ui = if (ui_h > 0) ui_h else ctx.metrics.line,
            .small = if (small_h > 0) small_h else ctx.metrics.line,
            .medium = if (med_h > 0) med_h else ctx.metrics.line,
        };
    }
};

/// Cached formatted strings and wrapped line offsets for one popup page.
pub const PlanPopupLayout = struct {
    id: i64 = 0,
    owner: Id = .none,
    facts: u64 = 0,
    loading: bool = false,
    popup_id: []u8 = &.{},
    title: []u8 = &.{},
    meta: []u8 = &.{},
    summary: []u8 = &.{},
    generation: u64 = 0,
    font_gen: u64 = 0,
    width: f32 = 0,
    scale: f32 = 0,
    summary_h: f32 = 0,
    height: f32 = 0,
    active_y: f32 = -1,
    line_h: LineHeights = .{},
    rows: std.ArrayList(PlanPopupRow) = .empty,
    lines: std.ArrayList(LineRange) = .empty,
    summary_lines: [2]u32 = .{ 0, 0 },
    valid: bool = false,
};

pub const PlanAnchor = struct {
    owner: Id = .none,
    keep: Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    timeline: Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    scale: f32 = 0,
    font_gen: u64 = 0,

    pub fn eql(a: PlanAnchor, b: PlanAnchor) bool {
        return a.owner == b.owner and
            rect_eql(a.keep, b.keep) and
            rect_eql(a.timeline, b.timeline) and
            a.scale == b.scale and
            a.font_gen == b.font_gen;
    }
};

pub const PlanFrame = struct {
    owner: Id = .none,
    id: i64 = 0,
    keep: Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    pop: Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    view: Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    scale: f32 = 0,
};

pub const PopupState = struct {
    anchor: PlanAnchor = .{},
    frame: PlanFrame = .{},
    layout: PlanPopupLayout = .{},
    scrolled: PlanScrolled = .{},
    attempted: bool = false,
    scroll_offset: f32 = 0,

    pub fn deinit(state: *PopupState, gpa: Allocator) void {
        plan_popup_layout_destroy(gpa, &state.layout);
        state.* = .{};
    }
};

pub const PopupOutcome = struct {
    closed: bool = false,
    new_pick: ?i64 = null,
    redo_frame: bool = false,
    invalidate_plans: bool = false,
};

fn rect_eql(a: Rect, b: Rect) bool {
    return a.x == b.x and a.y == b.y and a.width == b.width and a.height == b.height;
}

fn trim_blank(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t\r\n");
}

/// True when the task-only page has a description, brief, last report, or pending planner.
pub fn task_has_content(w: *const SubagentFacts) bool {
    return trim_blank(w.display_description).len > 0 or
        trim_blank(w.brief).len > 0 or
        trim_blank(w.task).len > 0 or
        trim_blank(w.result).len > 0 or
        !w.plans_ready;
}

/// True when the subagent has at least one owned or assigned plan page.
pub fn has_any_plan(w: *const SubagentFacts) bool {
    const ids = plan_popup_ids(w);
    for (ids.slice()) |id| {
        if (id > 0) return true;
    }
    return false;
}

/// True when opening the subagent plan popup has a plan or task content to show.
pub fn can_open(w: *const SubagentFacts) bool {
    return has_any_plan(w) or task_has_content(w);
}

/// Choose the subagent's default plan or task page
/// (reference: src/gui/app_plan_popup.odin:45).
pub fn subagent_plan_default(w: *const SubagentFacts) i64 {
    if (w.own_plan != 0) return w.own_plan;
    if (w.plan != 0 and w.plan_step > 0) return w.plan;
    if (w.assigned_plans.len > 0) return w.assigned_plans[0];
    return 0;
}

/// List the subagent's owned and assigned plan pages, newest first
/// (reference: src/gui/app_plan_popup.odin:52).
pub fn plan_popup_ids(w: *const SubagentFacts) PlanIds {
    var ids: PlanIds = .{};
    ids.add(w.own_plan);
    if (w.plan_step > 0) ids.add(w.plan);
    for (w.plan_history) |id| ids.add(id);
    for (w.assigned_plans) |id| ids.add(id);
    // Insertion sort descending: larger IDs are newer.
    var i: u32 = 1;
    while (i < ids.n) : (i += 1) {
        var j = i;
        while (j > 0 and ids.v[j] > ids.v[j - 1]) : (j -= 1) {
            std.mem.swap(i64, &ids.v[j], &ids.v[j - 1]);
        }
    }
    if (w.own_plan == 0) {
        if (subagent_plan_default(w) == 0) {
            if (ids.n > 0) {
                @memmove(ids.v[1 .. ids.n + 1], ids.v[0..ids.n]);
            }
            ids.v[0] = 0;
        } else {
            ids.v[ids.n] = 0;
        }
        ids.n += 1;
    }
    return ids;
}

/// Validate the selected plan page or fall back to the default
/// (reference: src/gui/app_plan_popup.odin:78).
pub fn subagent_plan_selected(w: *const SubagentFacts) i64 {
    if (w.plan_pick != 0) {
        const want = @max(w.plan_pick, 0);
        const ids = plan_popup_ids(w);
        for (ids.slice()) |id| {
            if (id == want) return want;
        }
    }
    return subagent_plan_default(w);
}

/// Calculate the plan step row height (reference: src/gui/app_plan_popup.odin:103).
pub fn plan_popup_pitch(line_h_ui: f32, scale: f32) f32 {
    return line_h_ui + 4 * scale;
}

/// Hash the subagent facts displayed by the popup (reference: src/gui/app_plan_popup.odin:107).
pub fn plan_popup_facts(maybe_w: ?*const SubagentFacts, status: []const u8) u64 {
    const w = maybe_w orelse return 0;
    var h = std.hash.Fnv1a_64.init();
    h.update(w.id);
    const strings = [_][]const u8{
        w.name,
        w.display_title,
        w.display_description,
        w.brief,
        w.task,
        w.result,
        status,
    };
    for (strings) |s| h.update(s);
    const ready_int: i64 = @intFromBool(w.plans_ready);
    const nums = [_]i64{ w.own_plan, w.plan, w.plan_step, ready_int };
    for (nums) |n| h.update(std.mem.asBytes(&n));
    for (w.plan_history) |id| h.update(std.mem.asBytes(&id));
    return h.final();
}

/// Check whether the subagent owns a plan (reference: src/gui/app_plan_popup.odin:123).
pub fn plan_popup_own(w: *const SubagentFacts, id: i64) bool {
    if (id == w.own_plan) return true;
    for (w.plan_history) |hist| {
        if (hist == id) return true;
    }
    return false;
}

/// A step's skills on its row, compact: " · skills: a, b"; "" when it has none
/// (reference: src/gui/app_plan_popup.odin:130).
pub fn skills_text(gpa: Allocator, step: Step) Error![]u8 {
    if (step.skills.len == 0) return gpa.dupe(u8, "");
    var out: Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    write_skills(&out.writer, " · skills: ", step.skills) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return out.toOwnedSlice();
}

/// The hover card of a step: number, title, state, owner, skills, summary, brief, criteria
/// (reference: src/gui/app_plan_popup.odin:136).
pub fn step_tip(gpa: Allocator, step: Step) Error![]u8 {
    var out: Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    write_tip(&out.writer, step) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return out.toOwnedSlice();
}

fn write_skills(w: *Writer, prefix: []const u8, skills: []const []const u8) Writer.Error!void {
    try w.writeAll(prefix);
    for (skills, 0..) |skill, i| {
        if (i > 0) try w.writeAll(", ");
        try w.writeAll(skill);
    }
}

fn write_tip(w: *Writer, step: Step) Writer.Error!void {
    try w.print("{d}. {s}\n{s}", .{ step.n, step.title, plan_view.step_state_text(step.state) });
    if (step.who.len > 0) try w.print(" · {s}", .{step.who});
    if (step.skills.len > 0) try write_skills(w, "\nSkills: ", step.skills);
    if (step.summary.len > 0) try w.print("\n{s}", .{step.summary});
    if (step.brief.len > 0) try w.print("\n{s}", .{step.brief});
    for (step.accept) |criterion| {
        const mark = if (!criterion.checked) "[ ]" else if (criterion.pass) "[x]" else "[!]";
        try w.print("\n{s} {s}", .{ mark, criterion.text });
    }
}

/// Key the popup by subagent identity (reference: src/gui/app_plan_popup.odin:230).
pub fn plan_owner(maybe_w: ?*const SubagentFacts) Id {
    const w = maybe_w orelse return .none;
    if (w.id.len == 0) return .none;
    const h = std.hash.Wyhash.hash(0x504c414e, w.id);
    const raw: u64 = if (h == 0) 1 else h;
    return @fromBackingInt(raw);
}

/// Free the cached plan popup layout (reference: src/gui/app_plan_popup.odin:431).
pub fn plan_popup_layout_destroy(gpa: Allocator, c: *PlanPopupLayout) void {
    gpa.free(c.popup_id);
    gpa.free(c.title);
    gpa.free(c.meta);
    gpa.free(c.summary);
    for (c.rows.items) |row| {
        gpa.free(row.title);
        gpa.free(row.meta);
    }
    c.rows.deinit(gpa);
    c.lines.deinit(gpa);
    c.* = .{};
}

/// Wrap popup text and store its byte-offset line ranges
/// (reference: src/gui/app_plan_popup.odin:447).
pub fn plan_popup_wrap(
    gpa: Allocator,
    c: *PlanPopupLayout,
    ctx: ?*const Context,
    line_h: LineHeights,
    width: f32,
    text: []const u8,
    role: TextRole,
) Error!WrapResult {
    const start: u32 = @intCast(c.lines.items.len);
    if (text.len > 0) {
        var pieces: std.ArrayList(titan.text_wrap.Piece) = .empty;
        defer pieces.deinit(gpa);
        var para_it = std.mem.splitScalar(u8, text, '\n');
        var offset: u32 = 0;
        while (para_it.next()) |para| {
            if (c.lines.items.len >= WRAP_LINES_MAX) break;
            if (para.len == 0) {
                try c.lines.append(gpa, .{ .start = offset, .end = offset });
            } else if (ctx != null and ctx.?.measure != null) {
                pieces.clearRetainingCapacity();
                const run = [_]titan.text_wrap.Run{.{
                    .start = 0,
                    .len = @intCast(para.len),
                    .role = role,
                }};
                try titan.text_wrap.wrap(gpa, ctx.?.measure.?, para, &run, width, &pieces);
                for (pieces.items) |piece| {
                    if (c.lines.items.len >= WRAP_LINES_MAX) break;
                    try c.lines.append(gpa, .{
                        .start = offset + piece.start,
                        .end = offset + piece.end,
                    });
                }
            } else {
                // Fallback fixed-cell wrapping (8 px per byte) when no renderer measure exists.
                const cols: usize = @max(1, @as(usize, @intFromFloat(@max(1, width / 8))));
                var pos: usize = 0;
                while (pos < para.len and c.lines.items.len < WRAP_LINES_MAX) {
                    const end = @min(para.len, pos + cols);
                    try c.lines.append(gpa, .{
                        .start = offset + @as(u32, @intCast(pos)),
                        .end = offset + @as(u32, @intCast(end)),
                    });
                    pos = end;
                }
            }
            offset += @as(u32, @intCast(para.len)) + 1;
        }
    }
    const end: u32 = @intCast(c.lines.items.len);
    const count: f32 = @floatFromInt(end - start);
    return .{ .range = .{ start, end }, .height = count * line_h.for_role(role) };
}

pub const MeasureOptions = struct {
    width: f32,
    scale: f32 = 1,
    generation: u64 = 0,
    font_gen: u64 = 0,
    line_h: LineHeights = .{},
    subagent: ?*const SubagentFacts = null,
    loading: bool = false,
};

/// Measure and cache the plan or task page (reference: src/gui/app_plan_popup.odin:154).
pub fn plan_popup_measure(
    gpa: Allocator,
    c: *PlanPopupLayout,
    ctx: ?*const Context,
    p: Plan,
    options: MeasureOptions,
) Error!void {
    const w = options.subagent;
    const owner = plan_owner(w);
    const status = if (w != null and p.id == 0) w.?.status else "";
    const facts = plan_popup_facts(w, status);
    const same = c.valid and
        c.id == p.id and
        c.owner == owner and
        c.facts == facts and
        c.generation == options.generation and
        c.loading == options.loading;
    if (same and
        c.width == options.width and
        c.scale == options.scale and
        c.font_gen == options.font_gen and
        c.line_h.eql(options.line_h))
    {
        return;
    }

    if (!same) {
        plan_popup_layout_destroy(gpa, c);
        c.owner = owner;
        c.facts = facts;
        c.loading = options.loading;
        c.popup_id = try gpa.print("plan.{d}", .{p.id});
        if (options.loading) {
            c.title = try gpa.print("P{d}", .{p.id});
            const msg = if (w == null or w.?.plans_ready) TEXT_LOADING else TEXT_UNAVAILABLE;
            c.summary = try gpa.dupe(u8, msg);
        } else if (p.id != 0) {
            c.title = try gpa.dupe(u8, p.title);
            const own = w == null or plan_popup_own(w.?, p.id);
            var done: u32 = 0;
            var shown: u32 = 0;
            for (p.steps) |s| {
                const explicit = w != null and
                    p.id == w.?.plan and
                    w.?.plan_step > 0 and
                    @as(i64, s.n) == w.?.plan_step;
                const mine = w != null and
                    (std.mem.eql(u8, s.who, w.?.id) or (explicit and s.who.len == 0));
                if (!own and (!mine or p.state == .dropped)) continue;
                shown += 1;
                if (s.state == .done) done += 1;
                const sk = try skills_text(gpa, s);
                defer gpa.free(sk);
                const row_title = try gpa.print("- {s}{s}", .{ s.title, sk });
                errdefer gpa.free(row_title);
                const row_meta = try step_tip(gpa, s);
                errdefer gpa.free(row_meta);
                try c.rows.append(gpa, .{
                    .title = row_title,
                    .meta = row_meta,
                    .state = s.state,
                    .assigned = mine,
                });
            }
            c.meta = try gpa.print(
                "P{d} · {s} · {d}/{d}",
                .{ p.id, plan_view.plan_state_text(p.state), done, shown },
            );
            if (own) c.summary = try gpa.dupe(u8, p.summary);
        } else if (w) |subagent| {
            const title_src = if (subagent.display_title.len > 0)
                subagent.display_title
            else if (subagent.name.len > 0)
                subagent.name
            else
                TEXT_TASK;
            c.title = try gpa.dupe(u8, title_src);
            c.meta = try gpa.dupe(u8, status);
            var sb: Writer.Allocating = .init(gpa);
            errdefer sb.deinit();
            const desc = trim_blank(subagent.display_description);
            if (desc.len > 0) {
                sb.writer.writeAll(desc) catch return error.OutOfMemory;
            }
            const task = trim_blank(if (subagent.brief.len > 0) subagent.brief else subagent.task);
            if (task.len > 0) {
                if (sb.written().len > 0) {
                    sb.writer.writeAll("\n\n") catch return error.OutOfMemory;
                }
                sb.writer.print("{s}: {s}", .{ TEXT_TASK, task }) catch
                    return error.OutOfMemory;
            }
            const report = trim_blank(subagent.result);
            if (report.len > 0) {
                if (sb.written().len > 0) {
                    sb.writer.writeAll("\n\n") catch return error.OutOfMemory;
                }
                sb.writer.print("{s}: {s}", .{ TEXT_LAST_REPORT, report }) catch
                    return error.OutOfMemory;
            }
            if (!subagent.plans_ready) {
                if (sb.written().len > 0) {
                    sb.writer.writeAll("\n\n") catch return error.OutOfMemory;
                }
                sb.writer.writeAll(TEXT_UNAVAILABLE) catch return error.OutOfMemory;
            }
            c.summary = try sb.toOwnedSlice();
        } else {
            c.title = try gpa.dupe(u8, TEXT_NO_OWN_PLAN);
        }
    }

    c.id = p.id;
    c.generation = options.generation;
    c.width = options.width;
    c.scale = options.scale;
    c.font_gen = options.font_gen;
    c.line_h = options.line_h;
    c.valid = true;

    c.lines.clearRetainingCapacity();
    const wrapped = try plan_popup_wrap(
        gpa,
        c,
        ctx,
        options.line_h,
        options.width,
        c.summary,
        .small,
    );
    c.summary_lines = wrapped.range;
    c.summary_h = wrapped.height;

    var y = c.summary_h + (if (c.summary_h > 0 and c.rows.items.len > 0)
        8 * options.scale
    else
        0);
    const pitch = plan_popup_pitch(options.line_h.ui, options.scale);
    c.active_y = -1;
    for (c.rows.items) |*row| {
        row.y = y;
        if (c.active_y < 0 and row.state == .active) c.active_y = y;
        y += pitch;
    }
    if (c.active_y < 0) {
        for (c.rows.items) |row| {
            if (row.state == .todo) {
                c.active_y = row.y;
                break;
            }
        }
    }
    c.height = y;
}

/// Set the body offset below the plan header (reference: src/gui/app_plan_popup.odin:271).
pub fn plan_popup_body_top(scale: f32) f32 {
    return (12 + PLAN_NAV + 4 + PLAN_META_H + 6) * scale;
}

/// Place the plan popup close button under the Next button
/// (reference: src/gui/app_plan_popup.odin:427).
pub fn plan_popup_close_rect(pop: Rect, scale: f32) Rect {
    return .{
        .x = pop.x + pop.width - 12 * scale - PLAN_NAV * scale + (PLAN_NAV - 24) * scale / 2,
        .y = pop.y + (12 + PLAN_NAV + 4) * scale,
        .width = 24 * scale,
        .height = 24 * scale,
    };
}

/// Publish the active subagent's popup anchor; returns true if a redo frame is needed
/// (reference: src/gui/app_plan_popup.odin:235).
pub fn plan_anchor_publish(
    state: *PopupState,
    maybe_w: ?*const SubagentFacts,
    keep: Rect,
    timeline: Rect,
    scale: f32,
    font_gen: u64,
) bool {
    const next: PlanAnchor = .{
        .owner = plan_owner(maybe_w),
        .keep = keep,
        .timeline = timeline,
        .scale = scale,
        .font_gen = font_gen,
    };
    const redo = !next.eql(state.anchor) and
        maybe_w != null and
        maybe_w.?.plan_popup and
        next.keep.width > 0;
    state.anchor = next;
    return redo;
}

/// Place the plan popup inside the available view and measure its content
/// (reference: src/gui/app_plan_popup.odin:275).
pub fn plan_popup_geometry(
    gpa: Allocator,
    state: *PopupState,
    plans: *const plan_view.PlanView,
    ctx: ?*const Context,
    keep: Rect,
    tl: Rect,
    w: *const SubagentFacts,
    scale: f32,
    font_gen: u64,
    line_h: LineHeights,
) Error!PlanFrame {
    const ids = plan_popup_ids(w);
    const id = subagent_plan_selected(w);
    if (id == 0 and ids.n <= 1 and !task_has_content(w)) return .{};
    const maybe_plan = plans.cached(id);
    const loading = maybe_plan == null and id != 0;
    const page: Plan = maybe_plan orelse .{ .id = id };
    const pw = @min(PLAN_POP_W * scale, tl.width - 16 * scale);
    if (pw <= 120 * scale) return .{};
    const pad = 12 * scale;
    const iw = pw - 2 * pad;
    const below = keep.y < tl.y + tl.height / 2;
    const available = if (below) tl.y + tl.height - keep.y - keep.height else keep.y - tl.y;
    const max_ph = @min(PLAN_POP_H * scale, available - 16 * scale);
    const top = plan_popup_body_top(scale);
    if (max_ph <= top + pad + 24 * scale) return .{};
    try plan_popup_measure(gpa, &state.layout, ctx, page, .{
        .width = iw,
        .scale = scale,
        .generation = plans.generation,
        .font_gen = font_gen,
        .line_h = line_h,
        .subagent = w,
        .loading = loading,
    });
    const ph = if (id == 0 and ids.n <= 1) blk: {
        const lines = state.layout.summary_lines[1] - state.layout.summary_lines[0];
        const gaps: f32 = if (lines > 1) @as(f32, @floatFromInt(lines - 1)) * 4 * scale else 0;
        const body_h = @max(24 * scale, state.layout.height + gaps + 4 * scale);
        break :blk @min(max_ph, top + pad + body_h);
    } else max_ph;
    const min_x = tl.x + 8 * scale;
    const max_x = @max(min_x, tl.x + tl.width - pw - 8 * scale);
    const raw_x = keep.x + (keep.width - pw) / 2;
    const pop_x = std.math.clamp(raw_x, min_x, max_x);
    const pop_y = if (below) keep.y + keep.height + 8 * scale else keep.y - ph - 8 * scale;
    const pop: Rect = .{ .x = pop_x, .y = pop_y, .width = pw, .height = ph };
    const view: Rect = .{
        .x = pop.x + pad,
        .y = pop.y + top,
        .width = iw,
        .height = ph - top - pad,
    };
    return .{
        .owner = plan_owner(w),
        .id = id,
        .keep = keep,
        .pop = pop,
        .view = view,
        .scale = scale,
    };
}

/// Prepare the plan popup frame before base controls
/// (reference: src/gui/app_plan_popup.odin:243).
pub fn plan_popup_prepare(
    gpa: Allocator,
    state: *PopupState,
    plans: *const plan_view.PlanView,
    ctx: ?*const Context,
    maybe_w: ?*const SubagentFacts,
    settings_open: bool,
    panel_maxed: bool,
    scale: f32,
    font_gen: u64,
    line_h: LineHeights,
) Error!void {
    state.frame = .{};
    state.attempted = maybe_w != null and maybe_w.?.plan_popup;
    const anchor = state.anchor;
    const w = maybe_w orelse return;
    if (w.plan_popup and
        can_open(w) and
        !settings_open and
        !panel_maxed and
        anchor.owner == plan_owner(w) and
        anchor.keep.width > 0 and
        anchor.scale == scale and
        anchor.font_gen == font_gen)
    {
        state.frame = try plan_popup_geometry(
            gpa,
            state,
            plans,
            ctx,
            anchor.keep,
            anchor.timeline,
            w,
            scale,
            font_gen,
            line_h,
        );
    }
}

/// Draw a plan navigation button with its tooltip (reference: src/gui/app_plan_popup.odin:415).
pub fn plan_nav_button(
    ctx: *Context,
    tag: []const u8,
    icon: Icon,
    enabled: bool,
    tip: []const u8,
) DrawError!bool {
    const clicked = try titan.IconButton.button(ctx, @src(), icon, .{
        .tag = tag,
        .key = .{ .text = tag },
        .disabled = !enabled,
        .tooltip_text = tip,
        .accessible_label = tip,
    });
    return clicked and enabled;
}

/// Draw and navigate a subagent's plan or task pages
/// (reference: src/gui/app_plan_popup.odin:296).
pub fn subagent_plan_popup(
    gpa: Allocator,
    state: *PopupState,
    ctx: *Context,
    keep: Rect,
    maybe_w: ?*const SubagentFacts,
    composer_empty: bool,
) DrawError!PopupOutcome {
    var outcome: PopupOutcome = .{};
    defer {
        const closed_or_absent = maybe_w == null or
            !maybe_w.?.plan_popup or
            keep.width <= 0 or
            outcome.closed;
        if (closed_or_absent) {
            plan_popup_layout_destroy(gpa, &state.layout);
            state.scrolled = .{};
            state.scroll_offset = 0;
        }
    }

    const w = maybe_w orelse return outcome;
    if (!w.plan_popup or keep.width <= 0) return outcome;
    if (!can_open(w)) {
        outcome.closed = true;
        outcome.redo_frame = true;
        return outcome;
    }

    // Escape dismisses before drawing.
    for (ctx.frame_events()) |*ev| {
        if (ev.handled or ev.data != .key) continue;
        const key = ev.data.key;
        if (key.action == .press and key.code == .escape) {
            ctx.handle(ev, @src());
            outcome.closed = true;
            outcome.redo_frame = true;
            return outcome;
        }
    }

    const f = state.frame;
    if (f.owner != plan_owner(w) or f.id != subagent_plan_selected(w)) {
        for (ctx.frame_events()) |*ev| {
            if (ev.handled or ev.data != .mouse) continue;
            const mouse = ev.data.mouse;
            if (mouse.action != .press) continue;
            if (!keep.contains(mouse.position)) {
                outcome.closed = true;
                outcome.redo_frame = true;
                return outcome;
            }
        }
        if (!state.attempted) outcome.redo_frame = true;
        return outcome;
    }

    // Outside click (not inside pop or keep) dismisses before drawing.
    for (ctx.frame_events()) |*ev| {
        if (ev.handled or ev.data != .mouse) continue;
        const mouse = ev.data.mouse;
        if (mouse.action != .press) continue;
        if (!f.pop.contains(mouse.position) and !f.keep.contains(mouse.position)) {
            outcome.closed = true;
            outcome.redo_frame = true;
            return outcome;
        }
    }

    const c = &state.layout;
    const id = f.id;
    const scale = f.scale;
    const pop = f.pop;
    const view = f.view;

    const ids = plan_popup_ids(w);
    var at: ?u32 = null;
    for (ids.slice(), 0..) |candidate, idx| {
        if (candidate == id) {
            at = @intCast(idx);
            break;
        }
    }
    const older = at != null and at.? + 1 < ids.n;
    const newer = at != null and at.? > 0;

    // Left / Right keyboard navigation when no non-empty text field holds focus.
    var go_older = false;
    var go_newer = false;
    if (ctx.focus == .none or composer_empty) {
        for (ctx.frame_events()) |*ev| {
            if (ev.handled or ev.data != .key) continue;
            const key = ev.data.key;
            if (key.action != .press or !key.mods.is_none()) continue;
            if (key.code == .left) {
                ctx.handle(ev, @src());
                if (older) go_older = true;
            } else if (key.code == .right) {
                ctx.handle(ev, @src());
                if (newer) go_newer = true;
            }
        }
    }

    _ = try titan.Overlay.new()
        .layer(.menu)
        .origin(.{ .x = pop.x, .y = pop.y })
        .card(.{
            .tag = "subagent_plan_popup",
            .direction = .column,
            .width = .{ .fixed = pop.width },
            .height = .{ .fixed = pop.height },
            .padding = .md,
            .gap = .menu_row_gap,
            .fill = .surface,
            .border = .thin,
            .border_color = .border_focus,
            .radius = .card,
            .clip_x = true,
            .clip_y = true,
        })
        .begin(ctx, @src());
    defer titan.Overlay.end(ctx);

    const show_nav = ids.n > 1;
    if (show_nav) {
        // Header row: [previous] {title} [next]
        var header_tree = elements.open(ctx);
        const header = try header_tree.begin_free(ctx, div().at(@src()).w(.grow).items_center()
            .gap(.sm));
        if (try plan_nav_button(
            ctx,
            "plan_popup_prev",
            .chevron_left,
            older,
            if (older) TEXT_PREVIOUS else TEXT_OLDEST,
        )) {
            go_older = true;
        }
        var title_tree = elements.open(ctx);
        const title_box = try title_tree.lower_id(ctx, div().at(@src()).tag("plan_popup_title")
            .w(.grow).justify_center().overflow_x_hidden()
            .child(elements.text(c.title).text_role(.h3).text_color(.strong)
            .whitespace_nowrap()));
        title_tree.close();
        try titan.Tooltip.new(title_box).text(c.title).side(.above).show(ctx);
        if (try plan_nav_button(
            ctx,
            "plan_popup_next",
            .chevron_right,
            newer,
            if (newer) TEXT_NEXT else TEXT_NEWEST,
        )) {
            go_newer = true;
        }
        header.end(ctx);

        if ((go_older or go_newer) and at != null) {
            const target = ids.v[if (go_older) at.? + 1 else at.? - 1];
            const def = subagent_plan_default(w);
            outcome.new_pick = if (target == def)
                0
            else if (target != 0)
                target
            else
                PLAN_TASK_PICK;
            outcome.invalidate_plans = true;
            outcome.redo_frame = true;
        }

        // Meta row: centered meta + Close at the right end.
        var meta_tree = elements.open(ctx);
        const meta_text = div().tag("plan_popup_meta").w(.grow).justify_center()
            .overflow_x_hidden()
            .child(elements.text(c.meta).text_role(.small).text_color(.muted)
            .whitespace_nowrap());
        const close_w = titan.IconButton.side_of(&ctx.metrics, .default);
        const meta = try meta_tree.begin_free(ctx, div().at(@src()).w(.grow).items_center()
            .gap(.sm).child(Gap.w(close_w)).child(meta_text));
        if (try titan.IconButton.button(ctx, @src(), .close, .{
            .tag = "subagent_plan_close",
            .accessible_label = "Close",
        })) {
            outcome.closed = true;
            outcome.redo_frame = true;
        }
        meta.end(ctx);
    } else {
        // Single page: centered title with Close at right and no nav arrows.
        const close_w = titan.IconButton.side_of(&ctx.metrics, .default);
        var header_tree = elements.open(ctx);
        const header = try header_tree.begin_free(ctx, div().at(@src()).w(.grow).items_center()
            .gap(.sm).child(Gap.w(close_w)));
        var title_tree = elements.open(ctx);
        const title_box = try title_tree.lower_id(ctx, div().at(@src()).tag("plan_popup_title")
            .w(.grow).justify_center().overflow_x_hidden()
            .child(elements.text(c.title).text_role(.h3).text_color(.strong)
            .whitespace_nowrap()));
        title_tree.close();
        try titan.Tooltip.new(title_box).text(c.title).side(.above).show(ctx);
        if (try titan.IconButton.button(ctx, @src(), .close, .{
            .tag = "subagent_plan_close",
            .accessible_label = "Close",
        })) {
            outcome.closed = true;
            outcome.redo_frame = true;
        }
        header.end(ctx);

        if (c.meta.len > 0) {
            var meta_tree = elements.open(ctx);
            try meta_tree.lower(ctx, div().at(@src()).tag("plan_popup_meta").w(.grow)
                .justify_center().overflow_x_hidden()
                .child(elements.text(c.meta).text_role(.small).text_color(.muted)
                .whitespace_nowrap()));
            meta_tree.close();
        }
    }

    // Auto-scroll to active step once per (owner, page).
    const pitch = plan_popup_pitch(c.line_h.ui, scale);
    const target_scroll: PlanScrolled = .{ .owner = f.owner, .page = id };
    if (!c.loading and !state.scrolled.eql(target_scroll)) {
        state.scrolled = target_scroll;
        state.scroll_offset = 0;
        if (c.active_y >= 0 and c.active_y + pitch > view.height) {
            state.scroll_offset = @max(c.active_y - view.height / 3, 0);
        }
    }

    // Scrollable body: summary lines then step rows.
    const body_w = @max(1, view.width);
    const body_h = @max(1, view.height);
    const summary_count = c.summary_lines[1] - c.summary_lines[0];
    const summary_gaps: f32 = if (summary_count > 1)
        @as(f32, @floatFromInt(summary_count - 1)) * 4 * scale
    else
        0;
    const content_h = @max(1, c.height + summary_gaps);
    const bar_w = if (content_h > body_h) titan.ScrollArea.bar_thickness(ctx) else 0;
    _ = try titan.ScrollArea.begin(ctx, @src(), .{
        .tag = "subagent_plan_body",
        .key = .{ .text = c.popup_id },
        .width = .{ .fixed = body_w },
        .height = .{ .fixed = body_h },
        .content_size = .{ .width = @max(1, body_w - bar_w), .height = content_h },
    });
    defer titan.ScrollArea.end(ctx);

    var body_tree = elements.open(ctx);
    const body = div().flex_col().w(.grow).gap(.xs);
    if (c.summary.len > 0) {
        for (c.lines.items[c.summary_lines[0]..c.summary_lines[1]]) |lr| {
            const line_text = if (lr.end <= c.summary.len and lr.start <= lr.end)
                c.summary[lr.start..lr.end]
            else
                "";
            _ = body.child(elements.text(if (line_text.len > 0) line_text else " ")
                .text_role(.small).text_color(.muted).whitespace_nowrap());
        }
    }
    const column = try body_tree.begin_free(ctx, body);
    defer column.end(ctx);

    var rows_tree = elements.open(ctx);
    defer rows_tree.close();
    for (c.rows.items, 0..) |row, ri| {
        const si = plan_view.step_icon(row.state);
        const row_id = try rows_tree.lower_id(ctx, div().key(ri).w(.grow).gap(.sm).px(.xs)
            .bg(if (row.assigned) .hover else .none).rounded(.round).items_center()
            .overflow_x_hidden()
            .child(elements.text(si.icon.glyph()).icon(si.icon).text_color(si.color)
                .whitespace_nowrap())
            .child(elements.text(row.title).text_color(if (row.assigned) .accent_text else .text)
            .whitespace_nowrap()));
        if (row.meta.len > 0) {
            try titan.Tooltip.new(row_id).text(row.meta).side(.above).show(ctx);
        }
    }

    return outcome;
}
