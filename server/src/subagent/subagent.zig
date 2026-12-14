//! Subagent contract: codemode verb helpers (`subagent.*`) and the native provider tool
//! translation layer (`subagent{role=...}`).
//!
//! Both forms decode through one shared function into `run.Role` and `run.TaskKind`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const run_module = @import("run.zig");
const result_module = @import("result.zig");
const catalog_module = @import("../codemode/catalog.zig");
const link = @import("link.zig");
const input_check = @import("input_check.zig");
const forge_ref = @import("forge_ref.zig");
pub const strategy = @import("strategy.zig");

const Tool = catalog_module.Tool;
pub const Role = run_module.Role;
pub const SubagentRole = run_module.SubagentRole;
pub const TaskKind = run_module.TaskKind;

/// Closed set of codemode `subagent.*` helpers.
pub const Verb = enum {
    code,
    fix,
    investigate,
    design,
    docs,
    review,
    eval,
    summarize,
    specialist,
    list,
    status,
    msg,
    cancel,
    wait,
    handoff,
    cleanup,

    /// One enum switch deriving the canonical `Role` from a start verb; null for management verbs.
    pub fn start_role(verb: Verb) ?SubagentRole {
        return switch (verb) {
            .code, .fix, .investigate, .design, .docs => .subagent,
            .review, .eval, .summarize => .reviewer,
            .specialist => .specialist,
            .list, .status, .msg, .cancel, .wait, .handoff, .cleanup => null,
        };
    }

    /// Default `TaskKind` implied by a task verb; null when none is implied.
    pub fn default_kind(verb: Verb) ?TaskKind {
        return switch (verb) {
            .code => .code,
            .fix => .fix,
            .investigate => .investigate,
            .design => .design,
            .docs => .docs,
            .review => .review,
            .eval => .eval,
            .summarize => .summarize,
            .specialist, .list, .status, .msg, .cancel, .wait, .handoff, .cleanup => null,
        };
    }
};

/// Known specialist profile names. Empty until the profile store lands.
pub const KNOWN_SPECIALISTS: []const []const u8 = &.{};

pub const SUBAGENT_FIELDS = [_][]const u8{
    "role",       "kind",    "name",     "label",  "specialist", "task",     "of",
    "accept",     "checks",  "goal",     "since",  "scope",      "audience", "inline",
    "step",       "plan",    "brief",    "model",  "effort",     "worktree", "group",
    "query_skip", "query",   "lessons",  "policy", "metadata",   "issue",    "pr",
    "fix",        "request", "strategy",
};

const COMMON_PROPS =
    "\"task\":{\"description\":\"complete brief; no inherited conversation\"," ++
    "\"type\":\"string\"}," ++
    "\"name\":{\"description\":\"short name (or specialist profile name for specialist)\"," ++
    "\"type\":\"string\"}," ++
    "\"label\":{\"description\":\"optional display label\",\"type\":\"string\"}," ++
    "\"step\":{\"description\":\"plan step number\",\"type\":\"integer\"}," ++
    "\"model\":{\"description\":\"provider/id[:thinking]\",\"type\":\"string\"}," ++
    "\"worktree\":{\"type\":\"boolean\"}," ++
    "\"group\":{\"type\":\"string\"}," ++
    "\"query_skip\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":8192}," ++
    "\"query\":{\"type\":\"array\",\"items\":{\"type\":\"object\"}}," ++
    "\"accept\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}}," ++
    "\"checks\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}}," ++
    "\"goal\":{\"type\":\"string\"}," ++
    "\"since\":{\"type\":[\"string\",\"integer\"]}," ++
    "\"scope\":{\"enum\":[\"session\",\"project\"],\"type\":\"string\"}," ++
    "\"audience\":{\"enum\":[\"user\",\"agent\"],\"type\":\"string\"}," ++
    "\"inline\":{\"type\":\"boolean\"}," ++
    "\"plan\":{\"type\":[\"string\",\"integer\"]}," ++
    "\"brief\":{\"type\":\"string\"}," ++
    "\"lessons\":{\"type\":\"string\"}," ++
    "\"policy\":{\"type\":\"object\"}," ++
    "\"metadata\":{\"type\":\"object\"}," ++
    "\"issue\":{\"description\":\"GitHub issue ref (#N, owner/repo#N, or URL)\"," ++
    "\"type\":[\"string\",\"integer\"]}," ++
    "\"pr\":{\"description\":\"GitHub pull request ref (#N, owner/repo#N, or URL)\"," ++
    "\"type\":[\"string\",\"integer\"]}," ++
    "\"fix\":{\"description\":\"GitHub PR or issue ref to fix (#N, owner/repo#N, or URL)\"," ++
    "\"type\":[\"string\",\"integer\"]}," ++
    "\"request\":{\"type\":\"integer\"}," ++
    "\"strategy\":{\"type\":\"string\"}";

pub const SINGLE_SCHEMA =
    "{\"type\":\"object\",\"required\":[\"role\",\"task\"],\"properties\":{" ++
    "\"role\":{\"description\":\"subagent role\"," ++
    "\"enum\":[\"subagent\",\"reviewer\",\"specialist\"],\"type\":\"string\"}," ++
    "\"kind\":{\"description\":\"subagent only: task kind\"," ++
    "\"enum\":[\"code\",\"fix\",\"investigate\",\"design\",\"docs\",\"integrate\"]," ++
    "\"type\":\"string\"}," ++
    "\"of\":{\"description\":\"reviewer only (required): run id to review\"," ++
    "\"type\":\"string\"}," ++
    "\"specialist\":{\"description\":\"specialist profile name\",\"type\":\"string\"}," ++
    COMMON_PROPS ++ "}}";

pub const SUBAGENT_TOOL: Tool = .{
    .name = "subagent",
    .description = "Start a subagent run (in codemode use subagent.code{}, .fix{}, " ++
        ".review{of=...}, .status{}, .list{}; never subagent{}).",
    .schema_json = SINGLE_SCHEMA,
    .effect = .agents,
    .fields = &SUBAGENT_FIELDS,
    .strict = true,
};

/// Closed set of native `agent` tool actions (matching `agent.*` in codemode).
pub const AgentAction = enum {
    orchestrator,
    oracle,
    summarize,
    status,

    pub fn parse(text: []const u8) error{UnknownAction}!AgentAction {
        return std.meta.stringToEnum(AgentAction, text) orelse error.UnknownAction;
    }
};

pub const AGENT_FIELDS = [_][]const u8{
    "action",   "question",  "handoff",      "context",    "model",      "goal",
    "accept",   "limits",    "query_skip",   "query",      "name",       "effort",
    "worktree", "group",     "lessons",      "policy",     "step",       "plan",
    "of",       "since",     "audience",     "ids",        "id",         "state",
    "match",    "merged",    "has_worktree", "has_branch", "older_than", "tree",
    "orphans",  "leftovers", "offset",
};

pub const AGENT_SCHEMA =
    "{\"type\":\"object\",\"required\":[\"action\"],\"properties\":{" ++
    "\"action\":{\"description\":\"agent action\"," ++
    "\"enum\":[\"orchestrator\",\"oracle\",\"summarize\",\"status\"],\"type\":\"string\"}," ++
    "\"question\":{\"description\":\"oracle: question for the read-only consultant\"," ++
    "\"type\":\"string\"}," ++
    "\"handoff\":{\"description\":" ++
    "\"oracle: what it needs: decisions, constraints, paths and lines\"," ++
    "\"type\":\"string\"}," ++
    "\"context\":{\"description\":\"oracle: full starts from your context; default handoff\"," ++
    "\"enum\":[\"handoff\",\"full\"],\"type\":\"string\"}," ++
    "\"model\":{\"description\":\"provider/id[:thinking]\",\"type\":\"string\"}," ++
    "\"goal\":{\"description\":\"orchestrator: goal the orchestrator owns\"," ++
    "\"type\":\"string\"}," ++
    "\"accept\":{\"description\":\"orchestrator: acceptance criteria\"," ++
    "\"type\":\"array\",\"items\":{\"type\":\"string\"}}," ++
    "\"limits\":{\"description\":\"orchestrator: optional constraints\",\"type\":\"string\"}," ++
    "\"query_skip\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":8192}," ++
    "\"query\":{\"type\":\"array\"}," ++
    "\"name\":{\"type\":\"string\"}," ++
    "\"effort\":{\"enum\":[\"adaptive\",\"off\",\"minimal\",\"low\",\"medium\",\"high\"," ++
    "\"xhigh\"],\"type\":\"string\"}," ++
    "\"worktree\":{\"type\":\"boolean\"}," ++
    "\"group\":{\"type\":\"string\"}," ++
    "\"lessons\":{\"type\":\"string\"}," ++
    "\"policy\":{\"type\":\"object\"}," ++
    "\"step\":{\"type\":\"integer\"}," ++
    "\"plan\":{\"type\":[\"string\",\"integer\"]}," ++
    "\"of\":{\"description\":\"summarize: session or project\"," ++
    "\"enum\":[\"session\",\"project\"],\"type\":\"string\"}," ++
    "\"since\":{\"type\":[\"string\",\"integer\"]}," ++
    "\"audience\":{\"enum\":[\"user\",\"agent\"],\"type\":\"string\"}," ++
    "\"ids\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}}," ++
    "\"id\":{\"type\":\"string\"}," ++
    "\"state\":{\"type\":\"string\"}," ++
    "\"match\":{\"type\":\"string\"}," ++
    "\"merged\":{\"type\":\"boolean\"}," ++
    "\"has_worktree\":{\"type\":\"boolean\"}," ++
    "\"has_branch\":{\"type\":\"boolean\"}," ++
    "\"older_than\":{\"type\":[\"string\",\"integer\"]}," ++
    "\"tree\":{\"type\":\"boolean\"}," ++
    "\"orphans\":{\"type\":\"boolean\"}," ++
    "\"leftovers\":{\"type\":\"boolean\"}," ++
    "\"offset\":{\"type\":\"integer\"}}}";

pub const AGENT_DESCRIPTION =
    "Top-level agent operations (action: orchestrator, oracle, summarize, or status). " ++
    "orchestrator (main only): start an orchestrator that owns the goal; " ++
    "oracle: ask a read-only consultant one question and block until it ends; " ++
    "summarize: start a read-only summarize subagent on a cheap model; " ++
    "status: read-only list of your subagents, starts nothing.";

pub const AGENT_TOOL: Tool = .{
    .name = "agent",
    .listed = false,
    .description = AGENT_DESCRIPTION,
    .schema_json = AGENT_SCHEMA,
    .effect = .agents,
    .fields = &AGENT_FIELDS,
    .strict = true,
};

const SINGLE_TOOLS = [_]Tool{SUBAGENT_TOOL};

pub fn tool_specs() []const Tool {
    return &SINGLE_TOOLS;
}

pub const InlineStage = struct {
    kind: TaskKind,
    role: SubagentRole,
    of: []const u8,
    text: []const u8,
    details_json: []const u8,
};

pub const Decoded = union(enum) {
    ok: struct {
        role: SubagentRole,
        specialist: []const u8,
        /// Optional explicit `strategy=` parsed at the decode edge.
        strategy_ref: ?strategy.StrategyRef = null,
        /// Normalized JSON arguments ready for `Coordinator.start_with_options`.
        payload_json: []const u8,
    },
    inline_stage: InlineStage,
    refused: []const u8,
};

pub const ROLE_ERROR = "subagent: role must be one of " ++ SubagentRole.NAMES;
pub const KIND_SUBAGENT_ONLY_ERROR = "subagent: kind is only valid for role subagent";
pub const KIND_FIXED_ERROR =
    "subagent: the verb sets the kind; call subagent.<kind>{} " ++
    "(code, fix, investigate, design, docs, integrate).";
pub const KIND_REVIEW_ERROR =
    "subagent: use subagent.review{of=...} for reviews";
pub const KIND_EVAL_ERROR =
    "subagent: use subagent.eval{of=...} for eval";
pub const KIND_SUMMARIZE_ERROR =
    "subagent: use subagent.summarize{of=...} for summarize";
pub const REVIEWER_OF_REQUIRED_ERROR = "subagent: reviewer requires of=<run id>";
pub const OF_REVIEWER_ONLY_ERROR =
    "subagent: of= is only for reviewer calls (use subagent.review{of=...}, eval, or summarize).";
pub const EVAL_OF_REQUIRED_ERROR = "subagent: eval requires of=<run id>";
pub const SUMMARIZE_OF_REQUIRED_ERROR = "subagent: summarize requires of=<run id>";
pub const AGENT_SUMMARIZE_OF_ERROR =
    "agent.summarize: of must be \"session\" or \"project\"";
pub const AGENT_SUMMARIZE_AUDIENCE_ERROR =
    "agent.summarize: audience must be \"user\" or \"agent\"";

/// Closed set of scopes accepted by `agent.summarize{of=...}`.
pub const SummarizeScope = enum {
    session,
    project,

    pub fn parse(text: []const u8) error{UnknownScope}!SummarizeScope {
        return std.meta.stringToEnum(SummarizeScope, text) orelse error.UnknownScope;
    }
};

/// Closed set of audiences accepted by `agent.summarize{audience=...}`.
pub const SummarizeAudience = enum {
    user,
    agent,

    pub fn parse(text: []const u8) error{UnknownAudience}!SummarizeAudience {
        return std.meta.stringToEnum(SummarizeAudience, text) orelse error.UnknownAudience;
    }
};
pub const AGENT_ORCHESTRATOR_GOAL_ERROR =
    "agent.orchestrator: goal is required: agent.orchestrator{goal=\"...\", query_skip=\"...\"}";
pub const AGENT_ORCHESTRATOR_ACCEPT_ERROR = "agent.orchestrator: accept is required: " ++
    "agent.orchestrator{goal=\"...\", accept={\"...\"}, query_skip=\"...\"}";
pub const AGENT_ORCHESTRATOR_LIMITS_ERROR = "agent.orchestrator: limits must be a string";
/// Bounds the acceptance list that goes into the orchestrator's task.
const ACCEPT_COUNT_MAX = 32;
pub const ORCHESTRATOR_MAIN_ONLY_ERROR = "agent.orchestrator: only main starts an orchestrator";

/// `agent.orchestrator{goal, accept, limits?, ...}` as a subagent payload: role orchestrator;
/// the task is the goal, then one "- " line per acceptance criterion, then the limits.
pub const AgentOrchestrator = union(enum) {
    ok: []const u8,
    refused: []const u8,
};

pub fn decode_agent_orchestrator(
    arena: Allocator,
    args_json: []const u8,
) Allocator.Error!AgentOrchestrator {
    var parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .refused = "agent.orchestrator: the arguments are not JSON" },
        };
    if (parsed != .object) {
        return .{ .refused = "agent.orchestrator: arguments must be a table or object" };
    }
    const obj = &parsed.object;
    const goal = obj.get("goal") orelse return .{ .refused = AGENT_ORCHESTRATOR_GOAL_ERROR };
    if (goal != .string) return .{ .refused = AGENT_ORCHESTRATOR_GOAL_ERROR };
    if (std.mem.trim(u8, goal.string, " \t\r\n").len == 0) {
        return .{ .refused = AGENT_ORCHESTRATOR_GOAL_ERROR };
    }
    const accept = obj.get("accept") orelse return .{ .refused = AGENT_ORCHESTRATOR_ACCEPT_ERROR };
    if (accept != .array) return .{ .refused = AGENT_ORCHESTRATOR_ACCEPT_ERROR };
    const items = accept.array.items;
    if (items.len == 0) return .{ .refused = AGENT_ORCHESTRATOR_ACCEPT_ERROR };
    if (items.len > ACCEPT_COUNT_MAX) {
        return .{ .refused = "agent.orchestrator: at most 32 accept items" };
    }
    var task: std.Io.Writer.Allocating = .init(arena);
    task.writer.print("{s}\nAccept:", .{goal.string}) catch return error.OutOfMemory;
    for (items) |item| {
        if (item != .string) return .{ .refused = AGENT_ORCHESTRATOR_ACCEPT_ERROR };
        if (std.mem.trim(u8, item.string, " \t\r\n").len == 0) {
            return .{ .refused = AGENT_ORCHESTRATOR_ACCEPT_ERROR };
        }
        task.writer.print("\n- {s}", .{item.string}) catch return error.OutOfMemory;
    }
    if (obj.get("limits")) |limits| {
        if (limits != .string) return .{ .refused = AGENT_ORCHESTRATOR_LIMITS_ERROR };
        task.writer.print("\nLimits: {s}", .{limits.string}) catch return error.OutOfMemory;
    }
    _ = obj.orderedRemove("goal");
    _ = obj.orderedRemove("accept");
    _ = obj.orderedRemove("limits");
    try obj.put(arena, "task", .{ .string = task.written() });
    try obj.put(arena, "role", .{ .string = @tagName(run_module.Role.orchestrator) });
    return .{ .ok = try std.json.Stringify.valueAlloc(arena, parsed, .{}) };
}

/// A subagent start with role orchestrator: its start payload, with the role in the metadata.
pub const OrchestratorStart = union(enum) {
    not_orchestrator,
    ok: []const u8,
    refused: []const u8,
};

pub fn decode_orchestrator_start(
    arena: Allocator,
    args_json: []const u8,
) Allocator.Error!OrchestratorStart {
    var parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // decode_start gives the refusal.
            else => return .not_orchestrator,
        };
    if (parsed != .object) return .not_orchestrator;
    const obj = &parsed.object;
    const given = obj.get("role") orelse return .not_orchestrator;
    if (given != .string) return .not_orchestrator;
    const role = run_module.Role.parse(given.string) catch return .not_orchestrator;
    switch (role) {
        .orchestrator => {},
        .main, .oracle, .subagent, .reviewer, .specialist, .consultant, .workflow => {
            return .not_orchestrator;
        },
    }
    if (obj.get("metadata") != null) {
        return .{ .refused = "agent.orchestrator: metadata is set by the call" };
    }
    _ = obj.swapRemove("role");
    var metadata: std.json.ObjectMap = .empty;
    try metadata.put(arena, "role", .{ .string = @tagName(role) });
    try obj.put(arena, "metadata", .{ .object = metadata });
    if (!obj.contains("task")) try obj.put(arena, "task", .{ .string = "" });
    return .{ .ok = try std.json.Stringify.valueAlloc(arena, parsed, .{}) };
}

pub const INLINE_BOOL_ERROR = "subagent: inline must be a boolean";
pub const INLINE_SPECIALIST_ERROR = "subagent: inline=true is not supported for specialist";
pub const INLINE_SUMMARIZE_ERROR = "subagent: inline=true is not supported for summarize";

/// Stage checklist for an inline verb contract.
pub fn stage_checklist(kind: TaskKind) []const []const u8 {
    return switch (kind) {
        .code => &.{
            "Run checks (zig build check and affected tests) before deliver",
            "Run zig fmt and diff_lint on changed files",
            "Clean up scratch and build artifacts",
        },
        .fix => &.{
            "Run a reproducing test red before the fix, then green at HEAD",
            "Run checks (zig build check and affected tests), zig fmt, and diff_lint",
            "Clean up scratch and build artifacts",
        },
        .investigate => &.{
            "Gather findings with path, line, claim, and evidence",
            "Answer the question and list any open_questions",
        },
        .design => &.{
            "Write the design doc at a relative doc_path inside the checkout",
            "Define slices with title, accept, and files",
        },
        .docs => &.{
            "Run doc checks and diff_lint on changed files",
            "Clean up scratch and build artifacts",
        },
        .review => &.{
            "Inspect diff and acceptance evidence for the target run",
            "Record blockers (path, line, why) and notes (text, owner)",
        },
        .eval => &.{
            "Verify each acceptance criterion with command or file:line evidence",
            "Add a rework entry (criterion, hint) for every failed criterion",
        },
        .integrate => &.{
            "Run fast checks, zig fmt, and diff_lint on merged files",
            "Clean up scratch and build artifacts",
        },
        .summarize => &.{
            "Condense the provided facts into doing, done_since, blockers, decisions_needed, next",
            "Cite an exact item id from the facts for every done_since item; no new claims",
        },
    };
}

/// Builds the inline stage contract (checklist + result schema from result.zig).
pub fn inline_contract(
    arena: Allocator,
    kind: TaskKind,
    role: SubagentRole,
    of: []const u8,
) Allocator.Error!InlineStage {
    const checklist = stage_checklist(kind);
    const schema = result_module.pass_schema(kind);
    const deliver_form = result_module.deliver_hint(kind);

    var buf: std.Io.Writer.Allocating = .init(arena);
    const w = &buf.writer;
    if (of.len > 0) {
        w.print("inline {s} stage of {s} (nothing started)\n", .{
            @tagName(kind), of,
        }) catch return error.OutOfMemory;
    } else {
        w.print("inline {s} stage (nothing started)\n", .{
            @tagName(kind),
        }) catch return error.OutOfMemory;
    }
    w.writeAll("Checklist:\n") catch return error.OutOfMemory;
    for (checklist) |item| {
        w.print("- {s}\n", .{item}) catch return error.OutOfMemory;
    }
    w.writeAll("Required at pass: ") catch return error.OutOfMemory;
    for (schema.required_at_pass, 0..) |field, i| {
        if (i > 0) w.writeAll(", ") catch return error.OutOfMemory;
        w.writeAll(field) catch return error.OutOfMemory;
    }
    w.print("\nEnd with: {s}", .{deliver_form}) catch return error.OutOfMemory;
    const text_out = buf.written();

    const details_json = try std.json.Stringify.valueAlloc(arena, .{
        .@"inline" = true,
        .verb = @tagName(kind),
        .kind = @tagName(kind),
        .role = @tagName(role),
        .of = @as(?[]const u8, if (of.len > 0) of else null),
        .checklist = checklist,
        .schema = schema,
        .deliver = deliver_form,
        .text = text_out,
    }, .{ .emit_null_optional_fields = false });

    return .{
        .kind = kind,
        .role = role,
        .of = of,
        .text = text_out,
        .details_json = details_json,
    };
}

/// Derives the `input_check.StartVerb` from a resolved `(SubagentRole, ?TaskKind)`.
pub fn start_verb_of(sub_role: SubagentRole, resolved_kind: ?TaskKind) input_check.StartVerb {
    return switch (sub_role) {
        .specialist => .specialist,
        .reviewer => if (resolved_kind) |k| switch (k) {
            .eval => .eval,
            .summarize => .summarize,
            else => .review,
        } else .review,
        .subagent => if (resolved_kind) |k| switch (k) {
            .code => .code,
            .fix => .fix,
            .investigate => .investigate,
            .design => .design,
            .docs => .docs,
            // S9 will switch `.integrate` to `.integrate` once `resolve_role` admits
            // subagent `of=`.
            .integrate => .code,
            .review, .eval, .summarize => .code,
        } else .code,
    };
}

/// Derives the `input_check.StartVerb` for a `Coordinator.start_with_options` role and task kind.
/// Returns null for non-subagent roles (e.g. orchestrator).
pub fn resolve_start_verb(role: Role, task_kind: TaskKind) ?input_check.StartVerb {
    const sub_role: SubagentRole = switch (role) {
        .subagent => .subagent,
        .reviewer => .reviewer,
        .specialist => .specialist,
        .main, .orchestrator, .workflow, .consultant, .oracle => return null,
    };
    return start_verb_of(sub_role, task_kind);
}

/// Shared decode for both native tool forms (`subagent{role=...}` and `subagent_<role>{...}`)
/// and codemode `subagent.*` start helpers.
pub fn decode_start(
    arena: Allocator,
    fixed_role: ?SubagentRole,
    fixed_kind: ?TaskKind,
    args_json: []const u8,
) Allocator.Error!Decoded {
    return decode_start_with_options(arena, fixed_role, fixed_kind, args_json, .{
        .require_scout = false,
    });
}

/// Like `decode_start`, with explicit `input_check.ValidationOptions`.
pub fn decode_start_with_options(
    arena: Allocator,
    fixed_role: ?SubagentRole,
    fixed_kind: ?TaskKind,
    args_json: []const u8,
    options: input_check.ValidationOptions,
) Allocator.Error!Decoded {
    var parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .refused = "subagent: the arguments are not JSON" },
        };
    if (parsed != .object) return .{ .refused = "subagent: arguments must be a table or object" };
    const obj = &parsed.object;

    // 1. Resolve SubagentRole (required for native `subagent{role=...}`).
    const sub_role: SubagentRole = if (fixed_role) |r| r else blk: {
        const given = obj.get("role") orelse return .{ .refused = ROLE_ERROR };
        if (given != .string or given.string.len == 0) return .{ .refused = ROLE_ERROR };
        const r = SubagentRole.parse(given.string) catch return .{ .refused = ROLE_ERROR };
        _ = obj.swapRemove("role");
        break :blk r;
    };

    // 2. Validate kind: subagent kinds for subagent role, reviewer kinds for reviewer role.
    var resolved_kind: ?TaskKind = fixed_kind;
    var explicit_kind_given = false;
    if (obj.get("kind")) |given_kind| {
        if (given_kind != .null) {
            if (sub_role == .specialist) return .{ .refused = KIND_SUBAGENT_ONLY_ERROR };
            if (fixed_kind != null) return .{ .refused = KIND_FIXED_ERROR };
            if (given_kind != .string) return .{ .refused = "subagent: kind must be a string" };
            const k = TaskKind.parse(given_kind.string) catch return .{ .refused = try arena.print(
                "subagent: kind must be one of {s}",
                .{TaskKind.NAMES},
            ) };
            if (sub_role == .reviewer) {
                switch (k) {
                    .review, .eval, .summarize => resolved_kind = k,
                    else => return .{ .refused = KIND_SUBAGENT_ONLY_ERROR },
                }
            } else {
                if (k == .review) return .{ .refused = KIND_REVIEW_ERROR };
                if (k == .eval) return .{ .refused = KIND_EVAL_ERROR };
                if (k == .summarize) return .{ .refused = KIND_SUMMARIZE_ERROR };
                resolved_kind = k;
            }
            explicit_kind_given = true;
            _ = obj.swapRemove("kind");
        } else if (fixed_kind == null) {
            _ = obj.swapRemove("kind");
        }
    }

    // 2b. Validate optional GitHub target fields (`issue`, `pr`, `fix`).
    const saved_issue = take_non_null(obj, "issue");
    const saved_pr = take_non_null(obj, "pr");
    const saved_fix = take_non_null(obj, "fix");
    const has_forge_target = saved_issue != null or saved_pr != null or saved_fix != null;
    if (has_forge_target) {
        const raw_target: forge_ref.RawTarget = .{
            .issue = if (saved_issue) |v| json_to_raw_target(v) orelse
                return .{ .refused = FORGE_TARGET_TYPE_ERROR } else null,
            .pr = if (saved_pr) |v| json_to_raw_target(v) orelse
                return .{ .refused = FORGE_TARGET_TYPE_ERROR } else null,
            .fix = if (saved_fix) |v| json_to_raw_target(v) orelse
                return .{ .refused = FORGE_TARGET_TYPE_ERROR } else null,
        };
        switch (try forge_ref.parse_target(arena, raw_target)) {
            .spec => {},
            .failure => |why| return .{ .refused = why },
        }
        const initial_verb = start_verb_of(sub_role, resolved_kind);
        if (saved_fix != null) {
            if (sub_role != .subagent or (initial_verb != .code and initial_verb != .fix)) {
                return .{ .refused = FORGE_FIX_VERB_ERROR };
            }
            if (!explicit_kind_given and (resolved_kind == null or resolved_kind == .code)) {
                resolved_kind = .fix;
            }
        } else {
            switch (initial_verb) {
                .fix, .code, .investigate, .review => {},
                else => return .{ .refused = FORGE_TARGET_VERB_ERROR },
            }
        }
    }

    // 3. Schema-check remaining fields against the resolved StartVerb (C8).
    // When re-decoding a normalized payload at the native entry (`fixed_role == null`),
    // an injected empty `"task":""` on optional-task verbs (`eval`, `summarize`) is omitted
    // so `input_check` treats it the same as an absent task.
    const start_verb = start_verb_of(sub_role, resolved_kind);
    if (fixed_role == null and (start_verb == .eval or start_verb == .summarize)) {
        if (obj.get("task")) |v| {
            if (v == .string and v.string.len == 0) _ = obj.swapRemove("task");
        }
    }
    var check_options = options;
    var injected_task = false;
    var injected_of = false;
    if (has_forge_target) {
        check_options.require_accept = false;
        check_options.require_scout = false;
        const missing_task = if (obj.get("task")) |v|
            v == .null or (v == .string and v.string.len == 0)
        else
            true;
        if (missing_task) {
            try obj.put(arena, "task", .{ .string = "github target" });
            injected_task = true;
        }
        if (start_verb == .review and obj.get("of") == null) {
            try obj.put(arena, "of", .{ .string = "github-target" });
            injected_of = true;
        }
    }
    if (try input_check.validate_json(arena, start_verb, obj.*, check_options)) |detail| {
        return .{ .refused = try input_check.refusal_text(arena, detail) };
    }
    if (injected_task) _ = obj.swapRemove("task");
    if (injected_of) _ = obj.swapRemove("of");

    if (sub_role == .reviewer and resolved_kind == null) resolved_kind = .review;
    const of_text: []const u8 = if (obj.get("of")) |of_val|
        std.mem.trim(u8, of_val.string, " \t\r\n")
    else
        "";

    // 4. Inline stage contract: starts nothing, returns checklist + pass schema.
    const is_inline = if (obj.get("inline")) |v| v.bool else false;
    if (is_inline) {
        const kind = resolved_kind orelse .code;
        if (kind == .summarize) return .{ .refused = INLINE_SUMMARIZE_ERROR };
        return .{ .inline_stage = try inline_contract(arena, kind, sub_role, of_text) };
    }

    // 5. Validate specialist profile name.
    var specialist_name: []const u8 = "";
    if (sub_role == .specialist) {
        const raw_spec = blk: {
            if (obj.get("specialist")) |v| {
                if (v == .string and !input_check.is_blank(v.string)) break :blk v.string;
            }
            if (obj.get("name")) |v| {
                if (v == .string and !input_check.is_blank(v.string)) break :blk v.string;
            }
            break :blk "";
        };
        const trimmed = std.mem.trim(u8, raw_spec, " \t\r\n");
        if (!known_specialist(trimmed)) {
            return .{ .refused = try unknown_specialist_refusal(arena, trimmed) };
        }
        specialist_name = trimmed;
    }

    // 6. Parse optional explicit `strategy=` at the decode edge.
    var parsed_strategy: ?strategy.StrategyRef = null;
    if (obj.get("strategy")) |strat_val| {
        if (strat_val != .null) {
            parsed_strategy = strategy.StrategyRef.parse(strat_val.string) catch {
                return .{
                    .refused = "subagent: strategy must be a non-empty name or file:<path>",
                };
            };
        }
        _ = obj.swapRemove("strategy");
    }

    // 7. Build normalized payload for Coordinator.start_with_options.
    if (obj.get("label")) |lbl| {
        if (sub_role != .specialist and lbl == .string and !input_check.is_blank(lbl.string)) {
            const has_name = if (obj.get("name")) |n|
                n == .string and !input_check.is_blank(n.string)
            else
                false;
            if (!has_name) try obj.put(arena, "name", lbl);
        }
        _ = obj.swapRemove("label");
    }
    _ = obj.swapRemove("inline");
    _ = obj.swapRemove("specialist");
    if (saved_issue) |v| try obj.put(arena, "issue", v);
    if (saved_pr) |v| try obj.put(arena, "pr", v);
    if (saved_fix) |v| try obj.put(arena, "fix", v);
    if (resolved_kind) |k| {
        try obj.put(arena, "kind", .{ .string = @tagName(k) });
    } else {
        _ = obj.swapRemove("kind");
    }
    if (!obj.contains("task")) try obj.put(arena, "task", .{ .string = "" });

    const payload_json = try std.json.Stringify.valueAlloc(arena, parsed, .{});
    return .{ .ok = .{
        .role = sub_role,
        .specialist = specialist_name,
        .strategy_ref = parsed_strategy,
        .payload_json = payload_json,
    } };
}

/// Shared decode for `agent.summarize{of="session"|"project", since?, audience="user"|"agent"}`.
pub fn decode_agent_summarize(
    arena: Allocator,
    args_json: []const u8,
) Allocator.Error!Decoded {
    var parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .refused = "agent.summarize: the arguments are not JSON" },
        };
    if (parsed != .object) {
        return .{ .refused = "agent.summarize: arguments must be a table or object" };
    }
    const obj = &parsed.object;

    const of_val = obj.get("of") orelse obj.get("scope") orelse
        return .{ .refused = AGENT_SUMMARIZE_OF_ERROR };
    if (of_val != .string) return .{ .refused = AGENT_SUMMARIZE_OF_ERROR };
    const scope = SummarizeScope.parse(std.mem.trim(u8, of_val.string, " \t\r\n")) catch
        return .{ .refused = AGENT_SUMMARIZE_OF_ERROR };
    if (obj.get("of") != null and obj.get("scope") != null) {
        const s_val = obj.get("scope").?;
        if (s_val != .string) return .{ .refused = AGENT_SUMMARIZE_OF_ERROR };
        const scope_alias = SummarizeScope.parse(std.mem.trim(u8, s_val.string, " \t\r\n")) catch
            return .{ .refused = AGENT_SUMMARIZE_OF_ERROR };
        if (scope_alias != scope) return .{ .refused = AGENT_SUMMARIZE_OF_ERROR };
    }

    var audience: SummarizeAudience = .agent;
    if (obj.get("audience")) |aud_val| {
        if (aud_val != .null) {
            if (aud_val != .string) return .{ .refused = AGENT_SUMMARIZE_AUDIENCE_ERROR };
            audience = SummarizeAudience.parse(std.mem.trim(u8, aud_val.string, " \t\r\n")) catch
                return .{ .refused = AGENT_SUMMARIZE_AUDIENCE_ERROR };
        }
    }

    _ = obj.swapRemove("of");
    _ = obj.swapRemove("role");
    _ = obj.swapRemove("specialist");
    try obj.put(arena, "kind", .{ .string = "summarize" });
    try obj.put(arena, "scope", .{ .string = @tagName(scope) });
    try obj.put(arena, "audience", .{ .string = @tagName(audience) });
    if (!obj.contains("task")) try obj.put(arena, "task", .{ .string = "" });

    const payload_json = try std.json.Stringify.valueAlloc(arena, parsed, .{});
    return .{ .ok = .{
        .role = .reviewer,
        .specialist = "",
        .payload_json = payload_json,
    } };
}

const FORGE_TARGET_TYPE_ERROR =
    "Error: GitHub target (issue, pr, or fix) must be a string or integer.\n" ++
    "Next step: pass issue=\"#123\", pr=\"#456\", or fix=\"#123\".";
const FORGE_TARGET_VERB_ERROR =
    "Error: issue/pr target is only valid on fix, code, investigate, or review.\n" ++
    "Next step: use subagent.fix{issue=\"#123\"} or subagent.fix{pr=\"#456\"}.";
const FORGE_FIX_VERB_ERROR =
    "Error: fix target is only valid on subagent.code or subagent.fix.\n" ++
    "Next step: use subagent.code{fix=\"#123\"} or subagent.fix{issue=\"#123\"}.";

fn take_non_null(obj: *std.json.ObjectMap, key: []const u8) ?std.json.Value {
    const val = obj.get(key) orelse return null;
    _ = obj.swapRemove(key);
    return if (val == .null) null else val;
}

fn json_to_raw_target(val: std.json.Value) ?forge_ref.RawValue {
    return switch (val) {
        .string => |s| .{ .text = s },
        .integer => |n| .{ .number = n },
        else => null,
    };
}

fn known_specialist(name: []const u8) bool {
    for (KNOWN_SPECIALISTS) |known| {
        if (std.mem.eql(u8, known, name)) return true;
    }
    return false;
}

fn unknown_specialist_refusal(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    var known_buf: std.Io.Writer.Allocating = .init(arena);
    if (KNOWN_SPECIALISTS.len == 0) {
        known_buf.writer.writeAll("none") catch return error.OutOfMemory;
    } else {
        for (KNOWN_SPECIALISTS, 0..) |k, i| {
            if (i > 0) known_buf.writer.writeAll(", ") catch return error.OutOfMemory;
            known_buf.writer.writeAll(k) catch return error.OutOfMemory;
        }
    }
    if (name.len == 0) {
        return arena.print(
            "subagent.specialist: name is required (known: {s})",
            .{known_buf.written()},
        );
    }
    return arena.print(
        "subagent.specialist: unknown specialist {s} (known: {s})",
        .{ try link.quote_alloc(arena, name), known_buf.written() },
    );
}

const testing = std.testing;

test "subagent verbs derive role via one enum switch" {
    try testing.expectEqual(@as(?SubagentRole, .subagent), Verb.code.start_role());
    try testing.expectEqual(@as(?SubagentRole, .subagent), Verb.fix.start_role());
    try testing.expectEqual(@as(?SubagentRole, .subagent), Verb.investigate.start_role());
    try testing.expectEqual(@as(?SubagentRole, .subagent), Verb.design.start_role());
    try testing.expectEqual(@as(?SubagentRole, .subagent), Verb.docs.start_role());
    try testing.expectEqual(@as(?SubagentRole, .reviewer), Verb.review.start_role());
    try testing.expectEqual(@as(?SubagentRole, .specialist), Verb.specialist.start_role());
    try testing.expectEqual(@as(?SubagentRole, null), Verb.list.start_role());
    try testing.expectEqual(@as(?SubagentRole, null), Verb.status.start_role());
    try testing.expectEqual(@as(?SubagentRole, null), Verb.msg.start_role());
    try testing.expectEqual(@as(?SubagentRole, null), Verb.cancel.start_role());
    try testing.expectEqual(@as(?SubagentRole, null), Verb.wait.start_role());
}

test "subagent tool names match ^[a-zA-Z0-9_-]+$" {
    const specs = tool_specs();
    try testing.expectEqual(@as(usize, 1), specs.len);
    for (specs) |spec| {
        try testing.expect(spec.name.len > 0);
        for (spec.name) |c| {
            const ok = std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
            try testing.expect(ok);
        }
    }
}

test "subagent shared decode enforces role, kind (subagent-only), of (reviewer), and specialist" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Missing role in single form -> refused
    switch (try decode_start(arena, null, null, "{\"task\":\"hi\"}")) {
        .refused => |msg| try testing.expectEqualStrings(ROLE_ERROR, msg),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }
    // Unknown role -> refused
    switch (try decode_start(arena, null, null, "{\"role\":\"boss\",\"task\":\"hi\"}")) {
        .refused => |msg| try testing.expectEqualStrings(ROLE_ERROR, msg),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }
    // Subagent with kind=fix -> ok
    const subagent_fix = "{\"role\":\"subagent\",\"kind\":\"fix\"," ++
        "\"task\":\"hi\",\"accept\":[\"ok\"]}";
    switch (try decode_start(arena, null, null, subagent_fix)) {
        .ok => |dec| {
            try testing.expectEqual(SubagentRole.subagent, dec.role);
            try testing.expect(std.mem.find(u8, dec.payload_json, "\"kind\":\"fix\"") != null);
        },
        .refused, .inline_stage => return error.TestExpectedEqual,
    }
    // N8: fixed_kind verb (subagent.code{kind=...}) refuses explicit kind
    switch (try decode_start(arena, .subagent, .code, "{\"kind\":\"fix\",\"task\":\"hi\"}")) {
        .refused => |msg| try testing.expectEqualStrings(KIND_FIXED_ERROR, msg),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }
    // Subagent with kind=review -> refused
    switch (try decode_start(arena, .subagent, null, "{\"kind\":\"review\",\"task\":\"hi\"}")) {
        .refused => |msg| try testing.expectEqualStrings(KIND_REVIEW_ERROR, msg),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }
    // Reviewer without of= -> refused with typed missing_field
    switch (try decode_start(arena, .reviewer, null, "{\"task\":\"check\"}")) {
        .refused => |msg| try testing.expectEqualStrings(
            "subagent.review: of is required: of=\"<child_id>\" reviews a finished child run. " ++
                "To review main-checkout changes without a child, use " ++
                "subagent.investigate{task=...}. " ++
                "Form: subagent.review{task, of, query|query_skip}.",
            msg,
        ),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }
    // Reviewer with kind= -> refused
    const rev_kind =
        "{\"role\":\"reviewer\",\"of\":\"yw_1\",\"kind\":\"code\",\"task\":\"check\"}";
    switch (try decode_start(arena, null, null, rev_kind)) {
        .refused => |msg| try testing.expectEqualStrings(KIND_SUBAGENT_ONLY_ERROR, msg),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }
    // Reviewer with of= -> ok
    const rev_ok = "{\"role\":\"reviewer\",\"of\":\"yw_1\",\"task\":\"check\"}";
    switch (try decode_start(arena, null, null, rev_ok)) {
        .ok => |dec| {
            try testing.expectEqual(SubagentRole.reviewer, dec.role);
            try testing.expect(std.mem.find(u8, dec.payload_json, "\"kind\":\"review\"") != null);
        },
        .refused, .inline_stage => return error.TestExpectedEqual,
    }
    // Specialist with unknown name -> refused with known list
    const spec_unk = "{\"name\":\"sec-audit\",\"task\":\"audit\"}";
    switch (try decode_start(arena, .specialist, null, spec_unk)) {
        .refused => |msg| {
            try testing.expect(std.mem.find(u8, msg, "sec-audit") != null);
            try testing.expect(std.mem.find(u8, msg, "known: none") != null);
        },
        .ok, .inline_stage => return error.TestExpectedEqual,
    }
    // Specialist with kind= -> refused
    const spec_kind = "{\"name\":\"x\",\"kind\":\"code\",\"task\":\"audit\"}";
    switch (try decode_start(arena, .specialist, null, spec_kind)) {
        .refused => |msg| try testing.expectEqualStrings(KIND_SUBAGENT_ONLY_ERROR, msg),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }
}

test "orch-verbs eval: verb eval, task kind eval, and decode_start" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const verb = std.meta.stringToEnum(Verb, "eval") orelse return error.TestExpectedEqual;
    try testing.expectEqual(SubagentRole.reviewer, verb.start_role().?);
    const kind = try TaskKind.parse("eval");
    try testing.expectEqual(kind, verb.default_kind().?);

    // Missing of= -> refused with typed missing_field.
    switch (try decode_start(arena, .reviewer, .eval, "{}")) {
        .refused => |msg| try testing.expectEqualStrings(
            "subagent.eval: of is required: of=\"<run id>\". " ++
                "Form: subagent.eval{task, of, query|query_skip}.",
            msg,
        ),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }
    // Subagent with kind="eval" -> refused with exact text.
    switch (try decode_start(arena, .subagent, null, "{\"kind\":\"eval\",\"task\":\"x\"}")) {
        .refused => |msg| try testing.expectEqualStrings(KIND_EVAL_ERROR, msg),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }
    // Valid eval start preserves kind="eval" and fills empty task.
    switch (try decode_start(arena, .reviewer, .eval, "{\"of\":\"yw_1\",\"goal\":\"ship\"}")) {
        .ok => |dec| {
            try testing.expectEqual(SubagentRole.reviewer, dec.role);
            try testing.expect(std.mem.find(u8, dec.payload_json, "\"kind\":\"eval\"") != null);
            try testing.expect(std.mem.find(u8, dec.payload_json, "\"of\":\"yw_1\"") != null);
            try testing.expect(std.mem.find(u8, dec.payload_json, "\"task\":\"\"") != null);
        },
        .refused, .inline_stage => return error.TestExpectedEqual,
    }
}

test "orch-flow: inline=true returns checklist and pass schema for all 7 verbs and keeps of rules" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const verbs = [_]struct {
        verb: Verb,
        args: []const u8,
        want_req: []const u8,
        want_check: []const u8,
    }{
        .{
            .verb = .code,
            .args = "{\"inline\":true}",
            .want_req = "checks",
            .want_check = "diff_lint",
        },
        .{
            .verb = .fix,
            .args = "{\"inline\":true}",
            .want_req = "red_green",
            .want_check = "red before the fix",
        },
        .{
            .verb = .investigate,
            .args = "{\"inline\":true}",
            .want_req = "answer",
            .want_check = "findings",
        },
        .{
            .verb = .design,
            .args = "{\"inline\":true}",
            .want_req = "doc_path",
            .want_check = "slices",
        },
        .{
            .verb = .docs,
            .args = "{\"inline\":true}",
            .want_req = "checks",
            .want_check = "diff_lint",
        },
        .{
            .verb = .review,
            .args = "{\"inline\":true,\"of\":\"yw_1\"}",
            .want_req = "verdict",
            .want_check = "blockers",
        },
        .{
            .verb = .eval,
            .args = "{\"inline\":true,\"of\":\"yw_1\"}",
            .want_req = "criteria",
            .want_check = "rework",
        },
    };
    for (verbs) |c| {
        const dec = try decode_start(arena, c.verb.start_role(), c.verb.default_kind(), c.args);
        switch (dec) {
            .inline_stage => |stage| {
                try testing.expectEqual(c.verb.default_kind().?, stage.kind);
                try testing.expect(std.mem.find(u8, stage.text, "(nothing started)") != null);
                try testing.expect(std.mem.find(u8, stage.text, c.want_req) != null);
                try testing.expect(std.mem.find(u8, stage.text, c.want_check) != null);
                try testing.expect(std.mem.find(u8, stage.details_json, "\"inline\":true") != null);
            },
            .ok, .refused => return error.TestExpectedEqual,
        }
    }
    // review and eval inline=true still require of=.
    switch (try decode_start(arena, .reviewer, .review, "{\"inline\":true}")) {
        .refused => |msg| try testing.expectEqualStrings(
            "subagent.review: of is required: of=\"<child_id>\" reviews a finished child run. " ++
                "To review main-checkout changes without a child, use " ++
                "subagent.investigate{task=...}. " ++
                "Form: subagent.review{task, of, query|query_skip}.",
            msg,
        ),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }
    switch (try decode_start(arena, .reviewer, .eval, "{\"inline\":true}")) {
        .refused => |msg| try testing.expectEqualStrings(
            "subagent.eval: of is required: of=\"<run id>\". " ++
                "Form: subagent.eval{task, of, query|query_skip}.",
            msg,
        ),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }
    // specialist inline=true is refused with typed inline_unsupported.
    switch (try decode_start(arena, .specialist, null, "{\"inline\":true,\"name\":\"x\"}")) {
        .refused => |msg| try testing.expectEqualStrings(
            "subagent.specialist: inline=true needs a profile kind; none is known. " ++
                "Form: subagent.specialist{name, task, query|query_skip}.",
            msg,
        ),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }
    // non-boolean inline is refused with typed wrong_type.
    switch (try decode_start(arena, .subagent, .code, "{\"inline\":\"yes\"}")) {
        .refused => |msg| try testing.expectEqualStrings(
            "subagent.code: inline must be a boolean. " ++
                "Form: subagent.code{task, accept, query|query_skip}.",
            msg,
        ),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }
    // inline=false strips inline and proceeds to normal spawn.
    switch (try decode_start(
        arena,
        .subagent,
        .code,
        "{\"inline\":false,\"task\":\"do it\",\"accept\":[\"ok\"]}",
    )) {
        .ok => |dec| {
            try testing.expect(std.mem.find(u8, dec.payload_json, "\"inline\"") == null);
            try testing.expect(std.mem.find(u8, dec.payload_json, "\"kind\":\"code\"") != null);
        },
        .refused, .inline_stage => return error.TestExpectedEqual,
    }
}

test "orch-verbs summarize: verb summarize, task kind summarize, and decode helpers" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqual(SubagentRole.reviewer, Verb.summarize.start_role().?);
    try testing.expectEqual(TaskKind.summarize, Verb.summarize.default_kind().?);
    try testing.expectEqual(TaskKind.summarize, try TaskKind.parse("summarize"));

    // Missing task/of/scope is refused with typed empty_task.
    switch (try decode_start(arena, .reviewer, .summarize, "{}")) {
        .refused => |msg| try testing.expectEqualStrings(
            "subagent.summarize: task is required and must not be blank: " ++
                "task=\"<complete brief>\". Form: subagent.summarize{task|of, audience?, scope?}.",
            msg,
        ),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }
    // Subagent role with kind=summarize is refused.
    switch (try decode_start(arena, .subagent, null, "{\"kind\":\"summarize\",\"task\":\"x\"}")) {
        .refused => |msg| try testing.expectEqualStrings(KIND_SUMMARIZE_ERROR, msg),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }
    // Valid subagent.summarize passes kind=summarize and since.
    switch (try decode_start(arena, .reviewer, .summarize, "{\"of\":\"yw_9\",\"since\":100}")) {
        .ok => |dec| {
            try testing.expectEqual(SubagentRole.reviewer, dec.role);
            try testing.expect(
                std.mem.find(u8, dec.payload_json, "\"kind\":\"summarize\"") != null,
            );
            try testing.expect(std.mem.find(u8, dec.payload_json, "\"of\":\"yw_9\"") != null);
            try testing.expect(std.mem.find(u8, dec.payload_json, "\"since\":100") != null);
        },
        .refused, .inline_stage => return error.TestExpectedEqual,
    }
    // agent.summarize validates of and audience closed sets.
    switch (try decode_agent_summarize(arena, "{\"of\":\"bad\"}")) {
        .refused => |msg| try testing.expectEqualStrings(AGENT_SUMMARIZE_OF_ERROR, msg),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }
    switch (try decode_agent_summarize(arena, "{\"of\":\"session\",\"audience\":\"bad\"}")) {
        .refused => |msg| try testing.expectEqualStrings(AGENT_SUMMARIZE_AUDIENCE_ERROR, msg),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }
    switch (try decode_agent_summarize(arena, "{\"of\":\"project\",\"audience\":\"user\"}")) {
        .ok => |dec| {
            try testing.expectEqual(SubagentRole.reviewer, dec.role);
            try testing.expect(std.mem.find(u8, dec.payload_json, "\"scope\":\"project\"") != null);
            try testing.expect(std.mem.find(u8, dec.payload_json, "\"audience\":\"user\"") != null);
        },
        .refused, .inline_stage => return error.TestExpectedEqual,
    }
}

test "orch-verbs summarize: rework inline=true refused for summarize" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    switch (try decode_start(arena, .reviewer, .summarize, "{\"inline\":true,\"of\":\"yw_1\"}")) {
        .refused => |msg| try testing.expectEqualStrings(
            "subagent: inline=true is not supported for summarize",
            msg,
        ),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }
}

test "subagent: decode_start rejects of= on subagent and specialist roles" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    switch (try decode_start(arena, .subagent, .code, "{\"task\":\"x\",\"of\":\"w1\"}")) {
        .refused => |msg| try testing.expect(std.mem.find(u8, msg, "unknown field of") != null),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }
    switch (try decode_start(
        arena,
        .specialist,
        null,
        "{\"name\":\"sec\",\"task\":\"x\",\"of\":\"w1\"}",
    )) {
        .refused => |msg| try testing.expect(std.mem.find(u8, msg, "unknown field of") != null),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }
}

test "S7 C8: decode_start enforces every InputRefusal value and preserves legitimate verb fields" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. unknown_field (including role on codemode verb and arbitrary typos).
    const bogus_json = "{\"task\":\"t\",\"accept\":[\"c\"],\"bogus\":1}";
    switch (try decode_start(arena, .subagent, .code, bogus_json)) {
        .refused => |msg| try testing.expectEqualStrings(
            "subagent.code: unknown field bogus. " ++
                "Form: subagent.code{task, accept, query|query_skip}.",
            msg,
        ),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }
    const role_json = "{\"task\":\"t\",\"accept\":[\"c\"],\"role\":\"subagent\"}";
    switch (try decode_start(arena, .subagent, .code, role_json)) {
        .refused => |msg| try testing.expect(std.mem.find(u8, msg, "unknown field role") != null),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }

    // 2. missing_field (of on review/eval, name on specialist).
    switch (try decode_start(arena, .reviewer, .review, "{\"task\":\"check\"}")) {
        .refused => |msg| try testing.expectEqualStrings(
            "subagent.review: of is required: of=\"<child_id>\" reviews a finished child run. " ++
                "To review main-checkout changes without a child, use " ++
                "subagent.investigate{task=...}. " ++
                "Form: subagent.review{task, of, query|query_skip}.",
            msg,
        ),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }
    switch (try decode_start(arena, .specialist, null, "{\"task\":\"audit\"}")) {
        .refused => |msg| try testing.expectEqualStrings(
            "subagent.specialist: name is required: name=\"<profile name>\". " ++
                "Form: subagent.specialist{name, task, query|query_skip}.",
            msg,
        ),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }

    // 3. wrong_type (non-string task, non-object metadata, non-object/string policy).
    switch (try decode_start(arena, .subagent, .code, "{\"task\":42,\"accept\":[\"c\"]}")) {
        .refused => |msg| try testing.expectEqualStrings(
            "subagent.code: task must be a string. " ++
                "Form: subagent.code{task, accept, query|query_skip}.",
            msg,
        ),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }
    const bad_meta = "{\"task\":\"t\",\"accept\":[\"c\"],\"metadata\":1}";
    switch (try decode_start(arena, .subagent, .code, bad_meta)) {
        .refused => |msg| try testing.expect(
            std.mem.find(u8, msg, "metadata must be an object") != null,
        ),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }
    const bad_policy = "{\"task\":\"t\",\"accept\":[\"c\"],\"policy\":true}";
    switch (try decode_start(arena, .subagent, .code, bad_policy)) {
        .refused => |msg| try testing.expect(
            std.mem.find(u8, msg, "policy must be an object or a string") != null,
        ),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }

    // 4. bad_enum (effort, lessons, audience, scope).
    const bad_effort = "{\"task\":\"t\",\"accept\":[\"c\"],\"effort\":\"max\"}";
    switch (try decode_start(arena, .subagent, .code, bad_effort)) {
        .refused => |msg| try testing.expectEqualStrings(
            "subagent.code: effort=max is not valid; allowed: low, medium, high, xhigh. " ++
                "Form: subagent.code{task, accept, query|query_skip}.",
            msg,
        ),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }
    const bad_aud = "{\"of\":\"y\",\"audience\":\"boss\"}";
    switch (try decode_start(arena, .reviewer, .summarize, bad_aud)) {
        .refused => |msg| try testing.expect(
            std.mem.find(u8, msg, "audience=boss is not valid; allowed: user, agent.") != null,
        ),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }

    // 5. empty_task (including Unicode whitespace NBSP / em space).
    const blank_uni = "{\"task\":\"\\u00a0\\u2000\",\"accept\":[\"c\"]}";
    switch (try decode_start(arena, .subagent, .code, blank_uni)) {
        .refused => |msg| try testing.expectEqualStrings(
            "subagent.code: task is required and must not be blank: task=\"<complete brief>\". " ++
                "Form: subagent.code{task, accept, query|query_skip}.",
            msg,
        ),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }

    // 6. no_accept (subagent verbs non-inline).
    switch (try decode_start(arena, .subagent, .docs, "{\"task\":\"write docs\"}")) {
        .refused => |msg| try testing.expectEqualStrings(
            "subagent.docs: accept is required: accept={\"<check that proves it>\"}. " ++
                "Form: subagent.docs{task, accept, query|query_skip}.",
            msg,
        ),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }

    // 7. no_scout (when require_scout = true).
    switch (try decode_start_with_options(
        arena,
        .subagent,
        .investigate,
        "{\"task\":\"find bug\"}",
        .{ .require_scout = true },
    )) {
        .refused => |msg| try testing.expectEqualStrings(
            "subagent.investigate: start requires a query handoff or a nonempty " ++
                "query_skip reason: query={{clone=\"<qid>\"}} or query_skip=\"<why>\". " ++
                "Form: subagent.investigate{task, query|query_skip}.",
            msg,
        ),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }

    // 8. inline_unsupported (specialist with inline=true).
    const inline_spec = "{\"name\":\"sec\",\"task\":\"t\",\"inline\":true}";
    switch (try decode_start(arena, .specialist, null, inline_spec)) {
        .refused => |msg| try testing.expectEqualStrings(
            "subagent.specialist: inline=true needs a profile kind; none is known. " ++
                "Form: subagent.specialist{name, task, query|query_skip}.",
            msg,
        ),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }

    // 9. model_not_allowed (via ValidationOptions.allowed_models).
    const allowed = [_][]const u8{ "a/1", "b/2" };
    switch (try decode_start_with_options(
        arena,
        .subagent,
        .code,
        "{\"task\":\"t\",\"accept\":[\"c\"],\"model\":\"bad/x\"}",
        .{ .require_scout = false, .allowed_models = &allowed },
    )) {
        .refused => |msg| try testing.expectEqualStrings(
            "subagent.code: model bad/x is not allowed; allowed: a/1, b/2 " ++
                "(settings verb_models). " ++
                "Form: subagent.code{task, accept, query|query_skip}.",
            msg,
        ),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }

    // Legitimate verb fields pass: group, policy (object or string), metadata,
    // eval goal/accept/checks, and summarize scope/since/audience with optional task.
    switch (try decode_start(
        arena,
        .subagent,
        .code,
        "{\"task\":\"t\",\"accept\":[\"zig build check\"],\"group\":\"g1\"," ++
            "\"policy\":{\"rules\":[]},\"metadata\":{\"k\":\"v\"}}",
    )) {
        .ok => {},
        .refused, .inline_stage => return error.TestExpectedEqual,
    }
    switch (try decode_start(
        arena,
        .reviewer,
        .eval,
        "{\"of\":\"yw_1\",\"goal\":\"ship\",\"accept\":[\"c1\"],\"checks\":[\"zig build check\"]}",
    )) {
        .ok => {},
        .refused, .inline_stage => return error.TestExpectedEqual,
    }
    switch (try decode_start(
        arena,
        .reviewer,
        .summarize,
        "{\"scope\":\"session\",\"since\":0,\"audience\":\"user\"}",
    )) {
        .ok => {},
        .refused, .inline_stage => return error.TestExpectedEqual,
    }
}

test "S7 C8: native subagent kind=integrate starts without of= and preserves kind" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    switch (try decode_start(
        arena,
        null,
        null,
        "{\"role\":\"subagent\",\"kind\":\"integrate\"," ++
            "\"task\":\"merge\",\"accept\":[\"zig build test\"]}",
    )) {
        .ok => |dec| {
            try testing.expectEqual(SubagentRole.subagent, dec.role);
            try testing.expect(std.mem.indexOf(u8, dec.payload_json, "\"kind\":\"integrate\"") != null);
        },
        .refused, .inline_stage => return error.TestExpectedEqual,
    }

    switch (try decode_start(
        arena,
        null,
        null,
        "{\"role\":\"subagent\",\"kind\":\"integrate\",\"task\":\"merge\"}",
    )) {
        .refused => |msg| try testing.expectEqualStrings(
            "subagent.code: accept is required: accept={\"<check that proves it>\"}. " ++
                "Form: subagent.code{task, accept, query|query_skip}.",
            msg,
        ),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }
}

test "subagent: fields include query, request, strategy and summarize takes scope" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{ "query", "request", "strategy" }) |field| {
        var found = false;
        for (SUBAGENT_FIELDS) |f| {
            if (std.mem.eql(u8, f, field)) {
                found = true;
                break;
            }
        }
        try testing.expect(found);
        const needle = try arena.print("\"{s}\":", .{field});
        try testing.expect(std.mem.indexOf(u8, SINGLE_SCHEMA, needle) != null);
    }

    // decode_agent_summarize accepts `scope` as alias for `of`.
    switch (try decode_agent_summarize(arena, "{\"scope\":\"session\",\"audience\":\"user\"}")) {
        .ok => |dec| {
            try testing.expectEqual(SubagentRole.reviewer, dec.role);
            try testing.expect(
                std.mem.indexOf(u8, dec.payload_json, "\"scope\":\"session\"") != null,
            );
            try testing.expect(
                std.mem.indexOf(u8, dec.payload_json, "\"audience\":\"user\"") != null,
            );
        },
        .refused, .inline_stage => return error.TestExpectedEqual,
    }

    // Conflicting `of` and `scope` is refused.
    switch (try decode_agent_summarize(arena, "{\"of\":\"session\",\"scope\":\"project\"}")) {
        .refused => {},
        .ok, .inline_stage => return error.TestExpectedEqual,
    }
}

test "subagent decode_start: label is accepted as optional display hint and omitted from payload" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    switch (try decode_start_with_options(
        arena,
        .subagent,
        .code,
        "{\"task\":\"Edit server/src/agent/prompt.zig\",\"accept\":[\"zig build check\"]," ++
            "\"label\":\"prompt-slice\"}",
        .{ .require_scout = true },
    )) {
        .ok => |dec| {
            const has_name = std.mem.find(
                u8,
                dec.payload_json,
                "\"name\":\"prompt-slice\"",
            ) != null;
            try testing.expect(has_name);
            try testing.expect(std.mem.find(u8, dec.payload_json, "\"label\"") == null);
        },
        .refused, .inline_stage => return error.TestExpectedEqual,
    }
}
