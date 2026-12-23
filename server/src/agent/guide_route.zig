//! Route guide hints: triggered lines for the coordination route (workflow, inline stages,
//! typed results, live children, refusals, status polling, scout clones, reviews and cleanup).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Value = std.json.Value;
const Guide = @import("guide.zig");
const prompts = @import("../prompts/guides.zig");
const texts = @import("../prompts/texts.zig");

/// Role of the session for route guide evaluation. `.none` keeps route hints inactive for
/// callers that do not supply route state.
pub const Role = enum {
    none,
    main,
    orchestrator,
    subagent,
};

/// Subagent stage verbs.
pub const Verb = enum {
    code,
    fix,
    investigate,
    design,
    docs,
    review,
    eval,
    rework,
    integrate,
    specialist,

    pub fn from_name(name: []const u8) ?Verb {
        return std.meta.stringToEnum(Verb, name);
    }

    pub fn label(self: Verb) []const u8 {
        return @tagName(self);
    }

    pub fn is_review_or_eval(self: Verb) bool {
        return switch (self) {
            .review, .eval => true,
            else => false,
        };
    }

    pub fn needs_review(self: Verb) bool {
        return switch (self) {
            .code, .fix, .integrate => true,
            else => false,
        };
    }
};

/// Refusal family that triggers `route_refused`.
pub const RefusalKind = enum {
    route,
    input,
};

/// Structured refusal details for `route_refused`.
pub const Refusal = struct {
    kind: RefusalKind,
    reason: []const u8,
    allowed_call: []const u8,
};

/// Call verb that produced a result issue for `route_result`.
pub const ResultCall = enum {
    done,
    deliver,

    pub fn label(self: ResultCall) []const u8 {
        return @tagName(self);
    }
};

/// Reported status of a `done{}` or `deliver{}` call.
pub const ResultStatus = enum {
    pass,
    issues,
    blocked,
};

/// Structured result validation failure or empty `pass_schema` state for `route_result`.
pub const ResultIssue = struct {
    verb: Verb,
    call: ResultCall = .done,
    missing_fields: []const u8 = "",
    result_form: []const u8 = "",
    status: ResultStatus = .pass,
    has_summary: bool = false,
    validated: bool = false,
};

/// A child run that ended with `pass` and may still need a review.
pub const EndedPass = struct {
    id: []const u8,
    verb: Verb,
    has_review: bool = false,
    delivered_inline: bool = false,
};

/// Cleanup refusal reason for `route_cleanup`.
pub const CleanupRefusalKind = enum {
    none,
    not_merged_not_saved,
    other,
};

/// Structured cleanup refusal details for `route_cleanup`.
pub const CleanupRefusal = struct {
    id: []const u8,
    kind: CleanupRefusalKind = .none,
};

/// Route state supplied by the host for one batch. Defaults are inactive so callers that do
/// not populate route context get zero route guide lines.
pub const RouteContext = struct {
    role: Role = .none,
    in_workflow: bool = false,
    inline_stage_open: bool = false,
    inline_verb: Verb = .code,
    c17_enabled: bool = false,
    has_live_child_for_edit: bool = false,
    live_children: []const []const u8 = &.{},
    turn_ending: bool = false,
    batch_waits: bool = false,
    seconds_since_start: ?u64 = null,
    mail_since_start: bool = false,
    refusal: ?Refusal = null,
    result_issue: ?ResultIssue = null,
    ended_pass: ?EndedPass = null,
    cleanup_refusal: ?CleanupRefusal = null,
};

/// Per-session route guide state (deduplicates repeated refusals).
pub const RouteState = struct {
    guided_refusals: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *RouteState, gpa: Allocator) void {
        for (self.guided_refusals.items) |item| gpa.free(item);
        self.guided_refusals.clearAndFree(gpa);
    }

    pub fn seen_refusal(self: *const RouteState, key: []const u8) bool {
        for (self.guided_refusals.items) |item| {
            if (std.mem.eql(u8, item, key)) return true;
        }
        return false;
    }

    pub fn record_refusal(self: *RouteState, gpa: Allocator, key: []const u8) Allocator.Error!void {
        if (self.guided_refusals.items.len >= Guide.TRACKED_MAX) return;
        const copy = try gpa.dupe(u8, key);
        errdefer gpa.free(copy);
        try self.guided_refusals.append(gpa, copy);
    }
};

const STATUS_POLL_WINDOW_SECONDS: u64 = 30;
const NESTED_CALLS_MAX: usize = 4096;
/// Minimum distinct production checkout files mutated by hand before `route_inline` fires
/// without active coordination context.
pub const INLINE_PROD_FILES_MIN: usize = 3;
const RouteCallKind = enum {
    subagent_native,
    subagent_code,
    subagent_fix,
    subagent_investigate,
    subagent_design,
    subagent_docs,
    subagent_review,
    subagent_eval,
    subagent_rework,
    subagent_integrate,
    subagent_specialist,
    subagent_status,
    subagent_wait,
    subagent_list,
    subagent_cancel,
    subagent_handoff,
    subagent_cleanup,
    wait,
    done,
    deliver,
    edit,
    write,
    read,
    bash,
    run,
    grep,
    query,
    files,
    symbols,
    db,
    skill,
    ask_user,
};

const CALL_KIND_MAP = std.StaticStringMap(RouteCallKind).initComptime(.{
    .{ "subagent", .subagent_native },
    .{ "subagent.code", .subagent_code },
    .{ "subagent.fix", .subagent_fix },
    .{ "subagent.investigate", .subagent_investigate },
    .{ "subagent.design", .subagent_design },
    .{ "subagent.docs", .subagent_docs },
    .{ "subagent.review", .subagent_review },
    .{ "subagent.eval", .subagent_eval },
    .{ "subagent.rework", .subagent_rework },
    .{ "subagent.integrate", .subagent_integrate },
    .{ "subagent.specialist", .subagent_specialist },
    .{ "subagent.status", .subagent_status },
    .{ "subagent.wait", .subagent_wait },
    .{ "subagent.list", .subagent_list },
    .{ "subagent.cancel", .subagent_cancel },
    .{ "subagent.handoff", .subagent_handoff },
    .{ "subagent.cleanup", .subagent_cleanup },
    .{ "wait", .wait },
    .{ "done", .done },
    .{ "deliver", .deliver },
    .{ "edit", .edit },
    .{ "write", .write },
    .{ "read", .read },
    .{ "bash", .bash },
    .{ "run", .run },
    .{ "grep", .grep },
    .{ "query", .query },
    .{ "files", .files },
    .{ "symbols", .symbols },
    .{ "db", .db },
    .{ "skill", .skill },
    .{ "ask_user", .ask_user },
});

const NativeAction = enum { status, wait, list, cancel, handoff, cleanup };

/// Route-level classification of a direct or bare-global call.
pub const ParsedCall = union(enum) {
    other,
    start: Verb,
    status,
    wait,
    done,
    deliver,
    edit_call,
    read_call,
    exec_call,
};

/// Evaluates the 9 route guide kinds in priority order. Empty: none.
pub fn evaluate(
    guide: *Guide,
    arena: Allocator,
    context: Guide.Context,
    calls: []const Guide.Call,
) Allocator.Error![]const u8 {
    const route = context.route;
    if (route.role == .none and
        route.refusal == null and
        route.result_issue == null and
        route.cleanup_refusal == null and
        route.live_children.len == 0)
    {
        return "";
    }

    if (try hint_cleanup(guide, arena, route)) |line| return line;
    if (try hint_result(guide, arena, route)) |line| return line;
    if (try hint_refused(guide, arena, route)) |line| return line;
    if (try hint_children(guide, arena, route, calls)) |line| return line;
    if (try hint_inline(guide, arena, context, calls)) |line| return line;
    if (try hint_clone(guide, arena, route, calls)) |line| return line;
    if (try hint_loose(guide, arena, route, calls)) |line| return line;
    if (try hint_status(guide, arena, route, calls)) |line| return line;
    if (try hint_review(guide, arena, route, calls)) |line| return line;
    return "";
}

fn hint_cleanup(
    guide: *Guide,
    arena: Allocator,
    route: RouteContext,
) Allocator.Error!?[]const u8 {
    if (route.role != .main) return null;
    const refusal = route.cleanup_refusal orelse return null;
    if (refusal.kind != .not_merged_not_saved or refusal.id.len == 0) return null;
    if (!guide.pick(.route_cleanup)) return null;
    return try texts.render_alloc(arena, prompts.text(.route_cleanup), &.{
        .{ .name = "id", .text = refusal.id },
    });
}

fn hint_result(
    guide: *Guide,
    arena: Allocator,
    route: RouteContext,
) Allocator.Error!?[]const u8 {
    switch (route.role) {
        .subagent, .main => {},
        .none, .orchestrator => return null,
    }
    const issue = route.result_issue orelse return null;
    if (issue.validated or issue.missing_fields.len == 0) return null;
    switch (issue.status) {
        .issues, .blocked => if (issue.has_summary) return null,
        .pass => {},
    }
    if (!guide.pick(.route_result)) return null;
    return try texts.render_alloc(arena, prompts.text(.route_result), &.{
        .{ .name = "verb", .text = issue.verb.label() },
        .{ .name = "fields", .text = issue.missing_fields },
        .{ .name = "call", .text = issue.call.label() },
        .{ .name = "form", .text = issue.result_form },
    });
}

fn hint_refused(
    guide: *Guide,
    arena: Allocator,
    route: RouteContext,
) Allocator.Error!?[]const u8 {
    const refusal = route.refusal orelse return null;
    if (refusal.reason.len == 0 or refusal.allowed_call.len == 0) return null;
    const key = try arena.print("{s}:{s}", .{ @tagName(refusal.kind), refusal.reason });
    if (guide.route.seen_refusal(key)) return null;
    if (!guide.pick(.route_refused)) return null;
    try guide.route.record_refusal(guide.gpa, key);
    return try texts.render_alloc(arena, prompts.text(.route_refused), &.{
        .{ .name = "reason", .text = refusal.reason },
        .{ .name = "allowed_call", .text = refusal.allowed_call },
    });
}

fn hint_children(
    guide: *Guide,
    arena: Allocator,
    route: RouteContext,
    calls: []const Guide.Call,
) Allocator.Error!?[]const u8 {
    if (route.live_children.len == 0) return null;
    var called_done = route.turn_ending;
    var waited = route.batch_waits;
    for (calls) |call| {
        const args = parse_object(arena, call.args);
        switch (classify_call(call.name, args)) {
            .done => called_done = true,
            .wait => waited = true,
            else => {},
        }
    }
    if (!called_done or waited) return null;
    if (!guide.pick(.route_children)) return null;

    var names: Writer.Allocating = .init(arena);
    var quoted: Writer.Allocating = .init(arena);
    for (route.live_children, 0..) |id, index| {
        if (index > 0) {
            names.writer.writeAll(", ") catch return error.OutOfMemory;
            quoted.writer.writeAll(", ") catch return error.OutOfMemory;
        }
        names.writer.writeAll(id) catch return error.OutOfMemory;
        Guide.quote(&quoted.writer, id) catch return error.OutOfMemory;
    }
    return try texts.render_alloc(arena, prompts.text(.route_children), &.{
        .{ .name = "ids", .text = names.written() },
        .{ .name = "quoted_ids", .text = quoted.written() },
    });
}

fn hint_inline(
    guide: *Guide,
    arena: Allocator,
    context: Guide.Context,
    calls: []const Guide.Call,
) Allocator.Error!?[]const u8 {
    const route = context.route;
    if (route.role != .main) return null;
    if (route.inline_stage_open or route.c17_enabled or route.has_live_child_for_edit) {
        return null;
    }
    // Never interrupt verified or failing batches: preserve Done, C7, and failure guidance.
    switch (guide.phase.phase) {
        .done, .checked, .failed, .hard => return null,
        .none, .explore, .changed => {},
    }

    var seen: [INLINE_PROD_FILES_MIN][]const u8 = undefined;
    var prod_count: usize = 0;
    for (guide.phase.changed.items) |path| {
        _ = record_prod_path(&seen, &prod_count, path, context.cwd);
    }

    var batch_edits_prod = false;
    for (calls) |call| {
        if (call.refused) continue;
        if (collect_call_prod_paths(arena, call, context.cwd, &seen, &prod_count)) {
            batch_edits_prod = true;
        }
        const nested_count = @min(call.nested.len, NESTED_CALLS_MAX);
        for (call.nested[0..nested_count]) |nested| {
            if (nested.refused) continue;
            if (collect_call_prod_paths(arena, nested, context.cwd, &seen, &prod_count)) {
                batch_edits_prod = true;
            }
        }
    }
    if (!batch_edits_prod) return null;

    const active_coordination = route.in_workflow or
        route.live_children.len > 0 or
        route.ended_pass != null;
    if (!active_coordination and prod_count < INLINE_PROD_FILES_MIN) return null;

    if (!guide.pick(.route_inline)) return null;
    const verb = route.inline_verb.label();
    return try texts.render_alloc(arena, prompts.text(.route_inline), &.{
        .{ .name = "verb", .text = verb },
    });
}

fn hint_clone(
    guide: *Guide,
    arena: Allocator,
    route: RouteContext,
    calls: []const Guide.Call,
) Allocator.Error!?[]const u8 {
    switch (route.role) {
        .main, .orchestrator => {},
        .none, .subagent => return null,
    }
    if (guide.scout_id.len == 0) return null;
    for (calls) |call| {
        if (call.refused) continue;
        const args = parse_object(arena, call.args) orelse continue;
        const verb = switch (classify_call(call.name, args)) {
            .start => |v| v,
            else => continue,
        };
        if (field(args, "query") != null or field(args, "query_skip") == null) continue;
        const scope = guide.scope;
        const covers = scope.len == 0 or
            std.mem.eql(u8, scope, ".") or
            std.mem.find(u8, text_of(args, "task"), scope) != null;
        if (!covers) continue;
        if (!guide.pick(.route_clone)) return null;
        var out: Writer.Allocating = .init(arena);
        texts.render(&out.writer, prompts.text(.route_clone), &.{
            .{ .name = "id", .text = guide.scout_id },
            .{ .name = "scope", .text = scope },
        }) catch return error.OutOfMemory;
        out.writer.print(
            "\nsubagent.{s}{{..., query={{{{clone=",
            .{verb.label()},
        ) catch return error.OutOfMemory;
        Guide.quote(&out.writer, guide.scout_id) catch return error.OutOfMemory;
        out.writer.writeAll("}}}") catch return error.OutOfMemory;
        return out.written();
    }
    return null;
}

fn hint_loose(
    guide: *Guide,
    arena: Allocator,
    route: RouteContext,
    calls: []const Guide.Call,
) Allocator.Error!?[]const u8 {
    if (route.role != .main or route.in_workflow) return null;
    var loose_count: usize = 0;
    var first_verb: ?Verb = null;
    for (calls) |call| {
        if (call.refused) continue;
        const args = parse_object(arena, call.args);
        const verb = switch (classify_call(call.name, args)) {
            .start => |v| v,
            else => continue,
        };
        if (verb.is_review_or_eval() and text_of(args, "of").len > 0) continue;
        if (first_verb == null) first_verb = verb;
        loose_count += 1;
    }
    const triggered = loose_count >= 2 or (loose_count >= 1 and route.live_children.len >= 1);
    if (!triggered) return null;
    if (!guide.pick(.route_loose)) return null;
    return try texts.render_alloc(arena, prompts.text(.route_loose), &.{
        .{ .name = "verb", .text = first_verb.?.label() },
    });
}

fn hint_status(
    guide: *Guide,
    arena: Allocator,
    route: RouteContext,
    calls: []const Guide.Call,
) Allocator.Error!?[]const u8 {
    switch (route.role) {
        .main, .orchestrator => {},
        .none, .subagent => return null,
    }
    var status_count: usize = 0;
    for (calls) |call| {
        if (call.refused) continue;
        const args = parse_object(arena, call.args);
        if (classify_call(call.name, args) == .status) status_count += 1;
    }
    const early_poll = status_count >= 1 and
        !route.mail_since_start and
        route.seconds_since_start != null and
        route.seconds_since_start.? <= STATUS_POLL_WINDOW_SECONDS;
    if (status_count < 2 and !early_poll) return null;
    if (!guide.pick(.route_status)) return null;
    return prompts.text(.route_status);
}

fn hint_review(
    guide: *Guide,
    arena: Allocator,
    route: RouteContext,
    calls: []const Guide.Call,
) Allocator.Error!?[]const u8 {
    switch (route.role) {
        .main, .orchestrator => {},
        .none, .subagent => return null,
    }
    const ended = route.ended_pass orelse return null;
    if (ended.id.len == 0 or ended.has_review or ended.delivered_inline) return null;
    if (!ended.verb.needs_review()) return null;
    for (calls) |call| {
        if (call.refused) continue;
        const args = parse_object(arena, call.args);
        const verb = switch (classify_call(call.name, args)) {
            .start => |v| v,
            else => continue,
        };
        if (verb.is_review_or_eval() and std.mem.eql(u8, text_of(args, "of"), ended.id)) {
            return null;
        }
    }
    if (!guide.pick(.route_review)) return null;
    return try texts.render_alloc(arena, prompts.text(.route_review), &.{
        .{ .name = "id", .text = ended.id },
        .{ .name = "verb", .text = ended.verb.label() },
    });
}

fn collect_call_prod_paths(
    arena: Allocator,
    call: Guide.Call,
    cwd: []const u8,
    seen: *[INLINE_PROD_FILES_MIN][]const u8,
    count: *usize,
) bool {
    const args = parse_object(arena, call.args);
    if (classify_call(call.name, args) != .edit_call) return false;
    var edited_prod = false;
    const path = text_of(args, "path");
    if (record_prod_path(seen, count, path, cwd)) edited_prod = true;
    if (field(args, "paths")) |paths_val| {
        if (paths_val == .array) {
            const limit = @min(paths_val.array.items.len, NESTED_CALLS_MAX);
            for (paths_val.array.items[0..limit]) |item| {
                if (item == .string and record_prod_path(seen, count, item.string, cwd)) {
                    edited_prod = true;
                }
            }
        }
    }
    return edited_prod;
}

fn record_prod_path(
    seen: *[INLINE_PROD_FILES_MIN][]const u8,
    count: *usize,
    path: []const u8,
    cwd: []const u8,
) bool {
    const rel = checkout_rel_path(path, cwd) orelse return false;
    if (std.mem.endsWith(u8, rel, ".md") or Guide.test_file(rel)) return false;
    for (seen[0..count.*]) |existing| {
        if (std.mem.eql(u8, existing, rel)) return true;
    }
    if (count.* < seen.len) {
        seen[count.*] = rel;
        count.* += 1;
    }
    return true;
}

/// Classifies a direct or bare-global call into its route category.
pub fn classify_call(name: []const u8, args: ?Value) ParsedCall {
    const kind = CALL_KIND_MAP.get(name) orelse return .other;
    return switch (kind) {
        .subagent_native => blk: {
            if (Verb.from_name(text_of(args, "verb"))) |verb| break :blk .{ .start = verb };
            const action = std.meta.stringToEnum(NativeAction, text_of(args, "action")) orelse
                break :blk .other;
            break :blk switch (action) {
                .status => .status,
                .wait => .wait,
                .list, .cancel, .handoff, .cleanup => .other,
            };
        },
        .subagent_code => .{ .start = .code },
        .subagent_fix => .{ .start = .fix },
        .subagent_investigate => .{ .start = .investigate },
        .subagent_design => .{ .start = .design },
        .subagent_docs => .{ .start = .docs },
        .subagent_review => .{ .start = .review },
        .subagent_eval => .{ .start = .eval },
        .subagent_rework => .{ .start = .rework },
        .subagent_integrate => .{ .start = .integrate },
        .subagent_specialist => .{ .start = .specialist },
        .subagent_status => .status,
        .subagent_wait, .wait => .wait,
        .done => .done,
        .deliver => .deliver,
        .edit, .write => .edit_call,
        .read, .grep, .query, .files, .symbols, .db => .read_call,
        .bash, .run => .exec_call,
        .skill, .ask_user => .other,
        .subagent_list, .subagent_cancel, .subagent_handoff, .subagent_cleanup => .other,
    };
}

fn checkout_rel_path(path: []const u8, cwd: []const u8) ?[]const u8 {
    if (path.len == 0) return null;
    var rel: []const u8 = path;
    if (path[0] == '/') {
        if (cwd.len == 0) return null;
        const clean_cwd = std.mem.trimEnd(u8, cwd, "/");
        if (!std.mem.startsWith(u8, path, clean_cwd)) return null;
        const rest = path[clean_cwd.len..];
        if (rest.len == 0 or rest[0] != '/') return null;
        rel = std.mem.trimStart(u8, rest, "/");
    } else {
        var step: usize = 0;
        while (step < 64 and std.mem.startsWith(u8, rel, "./")) : (step += 1) rel = rel[2..];
        if (std.mem.startsWith(u8, rel, "../") or std.mem.eql(u8, rel, "..")) return null;
    }
    if (rel.len == 0) return null;
    if (std.mem.startsWith(u8, rel, ".ymir/local/runs/")) return null;
    if (std.mem.startsWith(u8, rel, ".ymir/local/scratch/")) return null;
    if (std.mem.startsWith(u8, rel, ".ymir/local/worktrees/")) return null;
    if (std.mem.startsWith(u8, rel, "scratch/")) return null;
    return rel;
}

fn parse_object(arena: Allocator, text: []const u8) ?Value {
    const value = std.json.parseFromSliceLeaky(Value, arena, text, .{}) catch return null;
    if (value != .object) return null;
    return value;
}

fn field(value: ?Value, name: []const u8) ?Value {
    const obj = value orelse return null;
    if (obj != .object) return null;
    return obj.object.get(name);
}

fn text_of(value: ?Value, name: []const u8) []const u8 {
    const member = field(value, name) orelse return "";
    return if (member == .string) member.string else "";
}
