//! Subagent contract: codemode verb helpers (`subagent.*`) and the native provider tool
//! translation layer (`subagent{role=...}` or `subagent_<role>{...}`).
//!
//! Both forms decode through one shared function into `run.Role` and `run.TaskKind`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const run_module = @import("run.zig");
const result_module = @import("result.zig");
const catalog_module = @import("../codemode/catalog.zig");
const link = @import("link.zig");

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
    worker,
    reviewer,
    list,
    status,
    msg,
    cancel,
    wait,

    /// One enum switch deriving the canonical `Role` from a start verb; null for management verbs.
    pub fn start_role(verb: Verb) ?SubagentRole {
        return switch (verb) {
            .code, .fix, .investigate, .design, .docs, .worker => .worker,
            .review, .eval, .summarize, .reviewer => .reviewer,
            .specialist => .specialist,
            .list, .status, .msg, .cancel, .wait => null,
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
            .review, .reviewer => .review,
            .eval => .eval,
            .summarize => .summarize,
            .worker, .specialist, .list, .status, .msg, .cancel, .wait => null,
        };
    }
};

/// Native provider tool shape for subagent starts.
pub const ToolForm = enum {
    /// One tool `subagent` with required `role` enum (`worker`, `reviewer`, `specialist`).
    single,
    /// One tool per subagent role: `subagent_worker`, `subagent_reviewer`, `subagent_specialist`.
    per_role,
};

/// Selects the native provider tool form. Defaults to `.single` for every provider.
pub fn tool_form_for_provider(provider: []const u8) ToolForm {
    _ = provider;
    return .single;
}

/// Known specialist profile names. Empty until the profile store lands.
pub const KNOWN_SPECIALISTS: []const []const u8 = &.{};

pub const SUBAGENT_FIELDS = [_][]const u8{
    "role",       "kind",    "name",   "specialist", "task",  "of",
    "step",       "model",   "effort", "worktree",   "group", "scout",
    "scout_skip", "lessons", "policy", "metadata",
};

pub const WORKER_ROLE_FIELDS = [_][]const u8{
    "kind",     "name",  "task",  "step",       "model",   "effort",
    "worktree", "group", "scout", "scout_skip", "lessons", "policy",
    "metadata",
};

pub const REVIEWER_ROLE_FIELDS = [_][]const u8{
    "of",       "name",  "task",  "step",       "model",   "effort",
    "worktree", "group", "scout", "scout_skip", "lessons", "policy",
    "metadata",
};

pub const SPECIALIST_ROLE_FIELDS = [_][]const u8{
    "name",     "specialist", "task",  "step",       "model",   "effort",
    "worktree", "group",      "scout", "scout_skip", "lessons", "policy",
    "metadata",
};

const COMMON_PROPS =
    "\"task\":{\"description\":\"complete brief; no inherited conversation\"," ++
    "\"type\":\"string\"}," ++
    "\"name\":{\"description\":\"short name (or specialist profile name for specialist)\"," ++
    "\"type\":\"string\"}," ++
    "\"step\":{\"description\":\"plan step number\",\"type\":\"integer\"}," ++
    "\"model\":{\"description\":\"provider/id[:thinking]\",\"type\":\"string\"}," ++
    "\"effort\":{\"enum\":[\"adaptive\",\"off\",\"minimal\",\"low\",\"medium\",\"high\"," ++
    "\"xhigh\"],\"type\":\"string\"}," ++
    "\"worktree\":{\"type\":\"boolean\"}," ++
    "\"group\":{\"type\":\"string\"}," ++
    "\"scout\":{\"type\":\"array\",\"minItems\":1,\"maxItems\":4," ++
    "\"items\":{\"type\":\"object\"}}," ++
    "\"scout_skip\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":8192}," ++
    "\"lessons\":{\"type\":\"string\"}," ++
    "\"policy\":{\"type\":\"object\"}," ++
    "\"metadata\":{\"type\":\"object\"}";

pub const SINGLE_SCHEMA =
    "{\"type\":\"object\",\"required\":[\"role\",\"task\"],\"properties\":{" ++
    "\"role\":{\"description\":\"subagent role\"," ++
    "\"enum\":[\"worker\",\"reviewer\",\"specialist\"],\"type\":\"string\"}," ++
    "\"kind\":{\"description\":\"worker only: task kind\"," ++
    "\"enum\":[\"code\",\"fix\",\"investigate\",\"design\",\"docs\",\"integrate\"]," ++
    "\"type\":\"string\"}," ++
    "\"of\":{\"description\":\"reviewer only (required): run id to review\"," ++
    "\"type\":\"string\"}," ++
    "\"specialist\":{\"description\":\"specialist profile name\",\"type\":\"string\"}," ++
    COMMON_PROPS ++ "}}";

pub const WORKER_SCHEMA =
    "{\"type\":\"object\",\"required\":[\"task\"],\"properties\":{" ++
    "\"kind\":{\"description\":\"task kind\"," ++
    "\"enum\":[\"code\",\"fix\",\"investigate\",\"design\",\"docs\",\"integrate\"]," ++
    "\"type\":\"string\"}," ++
    COMMON_PROPS ++ "}}";

pub const REVIEWER_SCHEMA =
    "{\"type\":\"object\",\"required\":[\"of\",\"task\"],\"properties\":{" ++
    "\"of\":{\"description\":\"run id to review\",\"type\":\"string\"}," ++
    COMMON_PROPS ++ "}}";

pub const SPECIALIST_SCHEMA =
    "{\"type\":\"object\",\"required\":[\"name\",\"task\"],\"properties\":{" ++
    "\"specialist\":{\"description\":\"specialist profile name\",\"type\":\"string\"}," ++
    COMMON_PROPS ++ "}}";

pub const SUBAGENT_TOOL: Tool = .{
    .name = "subagent",
    .description = "Start a subagent run with an explicit role (worker, reviewer, or specialist).",
    .schema_json = SINGLE_SCHEMA,
    .effect = .agents,
    .fields = &SUBAGENT_FIELDS,
    .strict = true,
};

pub const SUBAGENT_WORKER_TOOL: Tool = .{
    .name = "subagent_worker",
    .description = "Start a worker subagent run.",
    .schema_json = WORKER_SCHEMA,
    .effect = .agents,
    .fields = &WORKER_ROLE_FIELDS,
    .strict = true,
};

pub const SUBAGENT_REVIEWER_TOOL: Tool = .{
    .name = "subagent_reviewer",
    .description = "Start a reviewer subagent run (requires of=<run id>).",
    .schema_json = REVIEWER_SCHEMA,
    .effect = .agents,
    .fields = &REVIEWER_ROLE_FIELDS,
    .strict = true,
};

pub const SUBAGENT_SPECIALIST_TOOL: Tool = .{
    .name = "subagent_specialist",
    .description = "Start a specialist subagent run from a named profile.",
    .schema_json = SPECIALIST_SCHEMA,
    .effect = .agents,
    .fields = &SPECIALIST_ROLE_FIELDS,
    .strict = true,
};

const SINGLE_TOOLS = [_]Tool{SUBAGENT_TOOL};
const PER_ROLE_TOOLS = [_]Tool{
    SUBAGENT_WORKER_TOOL,
    SUBAGENT_REVIEWER_TOOL,
    SUBAGENT_SPECIALIST_TOOL,
};

pub fn tool_specs(form: ToolForm) []const Tool {
    return switch (form) {
        .single => &SINGLE_TOOLS,
        .per_role => &PER_ROLE_TOOLS,
    };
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
        /// Normalized JSON arguments ready for `Coordinator.start_with_options`.
        payload_json: []const u8,
    },
    inline_stage: InlineStage,
    refused: []const u8,
};

pub const ROLE_ERROR = "subagent: role must be one of " ++ SubagentRole.NAMES;
pub const KIND_WORKER_ONLY_ERROR = "subagent: kind is only valid for role worker";
pub const KIND_FIXED_ERROR =
    "subagent: kind is already set by this verb; use subagent.worker{kind=...} to pick a kind";
pub const KIND_REVIEW_ERROR =
    "subagent: use role reviewer (or subagent.review{of=...}) for reviews";
pub const KIND_EVAL_ERROR =
    "subagent: use role reviewer (or subagent.eval{of=...}) for eval";
pub const KIND_SUMMARIZE_ERROR =
    "subagent: use role reviewer (or subagent.summarize{of=...}) for summarize";
pub const REVIEWER_OF_REQUIRED_ERROR = "subagent: reviewer requires of=<run id>";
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

/// Shared decode for both native tool forms (`subagent{role=...}` and `subagent_<role>{...}`)
/// and codemode `subagent.*` start helpers.
pub fn decode_start(
    arena: Allocator,
    fixed_role: ?SubagentRole,
    fixed_kind: ?TaskKind,
    args_json: []const u8,
) Allocator.Error!Decoded {
    var parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .refused = "subagent: the arguments are not JSON" },
        };
    if (parsed != .object) return .{ .refused = "subagent: arguments must be a table or object" };
    const obj = &parsed.object;

    // 0. Check optional inline boolean flag.
    var is_inline = false;
    if (obj.get("inline")) |given_inline| {
        if (given_inline != .null) {
            if (given_inline != .bool) return .{ .refused = INLINE_BOOL_ERROR };
            is_inline = given_inline.bool;
        }
    }

    // 1. Resolve SubagentRole (required).
    const sub_role: SubagentRole = if (fixed_role) |r| blk: {
        if (obj.get("role")) |given| {
            if (given != .string) return .{ .refused = ROLE_ERROR };
            const parsed_role = SubagentRole.parse(given.string) catch
                return .{ .refused = ROLE_ERROR };
            if (parsed_role != r) return .{ .refused = try arena.print(
                "subagent: role {s} conflicts with {t}",
                .{ try link.quote_alloc(arena, given.string), r },
            ) };
        }
        break :blk r;
    } else blk: {
        const given = obj.get("role") orelse return .{ .refused = ROLE_ERROR };
        if (given != .string or given.string.len == 0) return .{ .refused = ROLE_ERROR };
        break :blk SubagentRole.parse(given.string) catch return .{ .refused = ROLE_ERROR };
    };

    // 2. Validate kind: worker role only, and refused when the verb fixes the kind.
    var resolved_kind: ?TaskKind = fixed_kind;
    if (obj.get("kind")) |given_kind| {
        if (given_kind != .null) {
            if (sub_role != .worker) return .{ .refused = KIND_WORKER_ONLY_ERROR };
            if (fixed_kind != null) return .{ .refused = KIND_FIXED_ERROR };
            if (given_kind != .string) return .{ .refused = "subagent: kind must be a string" };
            const k = TaskKind.parse(given_kind.string) catch return .{ .refused = try arena.print(
                "subagent: kind must be one of {s}",
                .{TaskKind.NAMES},
            ) };
            if (k == .review) return .{ .refused = KIND_REVIEW_ERROR };
            if (k == .eval) return .{ .refused = KIND_EVAL_ERROR };
            if (k == .summarize) return .{ .refused = KIND_SUMMARIZE_ERROR };
            resolved_kind = k;
        }
    }

    // 3. Validate reviewer requires of=.
    var of_text: []const u8 = "";
    if (obj.get("of")) |of_val| {
        if (of_val == .string) of_text = std.mem.trim(u8, of_val.string, " \t\r\n");
    }
    if (sub_role == .reviewer) {
        const of_err = if (fixed_kind == .eval)
            EVAL_OF_REQUIRED_ERROR
        else if (fixed_kind == .summarize)
            SUMMARIZE_OF_REQUIRED_ERROR
        else
            REVIEWER_OF_REQUIRED_ERROR;
        if (of_text.len == 0) return .{ .refused = of_err };
        if (resolved_kind == null) resolved_kind = .review;
    }

    // 4. Inline stage contract: starts nothing, returns checklist + pass schema.
    if (is_inline) {
        if (sub_role == .specialist) return .{ .refused = INLINE_SPECIALIST_ERROR };
        const kind = resolved_kind orelse .code;
        if (kind == .summarize) return .{ .refused = INLINE_SUMMARIZE_ERROR };
        return .{ .inline_stage = try inline_contract(arena, kind, sub_role, of_text) };
    }

    // 5. Validate specialist profile name.
    var specialist_name: []const u8 = "";
    if (sub_role == .specialist) {
        const raw_spec = blk: {
            if (obj.get("specialist")) |v| {
                if (v == .string and v.string.len > 0) break :blk v.string;
            }
            if (obj.get("name")) |v| {
                if (v == .string and v.string.len > 0) break :blk v.string;
            }
            break :blk "";
        };
        const trimmed = std.mem.trim(u8, raw_spec, " \t\r\n");
        if (trimmed.len == 0) {
            return .{ .refused = try unknown_specialist_refusal(arena, "") };
        }
        if (!known_specialist(trimmed)) {
            return .{ .refused = try unknown_specialist_refusal(arena, trimmed) };
        }
        specialist_name = trimmed;
    }

    // 6. Build normalized payload for Coordinator.start_with_options.
    _ = obj.swapRemove("inline");
    _ = obj.swapRemove("role");
    _ = obj.swapRemove("specialist");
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

    const of_val = obj.get("of") orelse return .{ .refused = AGENT_SUMMARIZE_OF_ERROR };
    if (of_val != .string) return .{ .refused = AGENT_SUMMARIZE_OF_ERROR };
    const scope = SummarizeScope.parse(std.mem.trim(u8, of_val.string, " \t\r\n")) catch
        return .{ .refused = AGENT_SUMMARIZE_OF_ERROR };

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
    try testing.expectEqual(@as(?SubagentRole, .worker), Verb.code.start_role());
    try testing.expectEqual(@as(?SubagentRole, .worker), Verb.fix.start_role());
    try testing.expectEqual(@as(?SubagentRole, .worker), Verb.investigate.start_role());
    try testing.expectEqual(@as(?SubagentRole, .worker), Verb.design.start_role());
    try testing.expectEqual(@as(?SubagentRole, .worker), Verb.docs.start_role());
    try testing.expectEqual(@as(?SubagentRole, .worker), Verb.worker.start_role());
    try testing.expectEqual(@as(?SubagentRole, .reviewer), Verb.review.start_role());
    try testing.expectEqual(@as(?SubagentRole, .reviewer), Verb.reviewer.start_role());
    try testing.expectEqual(@as(?SubagentRole, .specialist), Verb.specialist.start_role());
    try testing.expectEqual(@as(?SubagentRole, null), Verb.list.start_role());
    try testing.expectEqual(@as(?SubagentRole, null), Verb.status.start_role());
    try testing.expectEqual(@as(?SubagentRole, null), Verb.msg.start_role());
    try testing.expectEqual(@as(?SubagentRole, null), Verb.cancel.start_role());
    try testing.expectEqual(@as(?SubagentRole, null), Verb.wait.start_role());
}

test "subagent tool names match ^[a-zA-Z0-9_-]+$ and default form is single" {
    try testing.expectEqual(ToolForm.single, tool_form_for_provider("anthropic"));
    try testing.expectEqual(ToolForm.single, tool_form_for_provider("openai"));
    try testing.expectEqual(ToolForm.single, tool_form_for_provider("google"));
    for ([_]ToolForm{ .single, .per_role }) |form| {
        const specs = tool_specs(form);
        try testing.expect(specs.len > 0);
        for (specs) |spec| {
            try testing.expect(spec.name.len > 0);
            for (spec.name) |c| {
                const ok = std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
                try testing.expect(ok);
            }
        }
    }
}

test "subagent shared decode enforces role, kind (worker-only), of (reviewer), and specialist" {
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
    // Worker with kind=fix -> ok
    const worker_fix = "{\"role\":\"worker\",\"kind\":\"fix\",\"task\":\"hi\"}";
    switch (try decode_start(arena, null, null, worker_fix)) {
        .ok => |dec| {
            try testing.expectEqual(SubagentRole.worker, dec.role);
            try testing.expect(std.mem.find(u8, dec.payload_json, "\"kind\":\"fix\"") != null);
        },
        .refused, .inline_stage => return error.TestExpectedEqual,
    }
    // N8: fixed_kind verb (subagent.code{kind=...}) refuses explicit kind
    switch (try decode_start(arena, .worker, .code, "{\"kind\":\"fix\",\"task\":\"hi\"}")) {
        .refused => |msg| try testing.expectEqualStrings(KIND_FIXED_ERROR, msg),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }
    // Worker with kind=review -> refused
    switch (try decode_start(arena, .worker, null, "{\"kind\":\"review\",\"task\":\"hi\"}")) {
        .refused => |msg| try testing.expectEqualStrings(KIND_REVIEW_ERROR, msg),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }
    // Reviewer without of= -> refused
    switch (try decode_start(arena, .reviewer, null, "{\"task\":\"check\"}")) {
        .refused => |msg| try testing.expectEqualStrings(REVIEWER_OF_REQUIRED_ERROR, msg),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }
    // Reviewer with kind= -> refused
    const rev_kind =
        "{\"role\":\"reviewer\",\"of\":\"yw_1\",\"kind\":\"code\",\"task\":\"check\"}";
    switch (try decode_start(arena, null, null, rev_kind)) {
        .refused => |msg| try testing.expectEqualStrings(KIND_WORKER_ONLY_ERROR, msg),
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
        .refused => |msg| try testing.expectEqualStrings(KIND_WORKER_ONLY_ERROR, msg),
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

    // Missing of= -> refused with exact text.
    switch (try decode_start(arena, .reviewer, .eval, "{}")) {
        .refused => |msg| try testing.expectEqualStrings(EVAL_OF_REQUIRED_ERROR, msg),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }
    // Worker with kind="eval" -> refused with exact text.
    switch (try decode_start(arena, .worker, null, "{\"kind\":\"eval\",\"task\":\"x\"}")) {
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
        .refused => |msg| try testing.expectEqualStrings(REVIEWER_OF_REQUIRED_ERROR, msg),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }
    switch (try decode_start(arena, .reviewer, .eval, "{\"inline\":true}")) {
        .refused => |msg| try testing.expectEqualStrings(EVAL_OF_REQUIRED_ERROR, msg),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }
    // specialist inline=true is refused.
    switch (try decode_start(arena, .specialist, null, "{\"inline\":true,\"name\":\"x\"}")) {
        .refused => |msg| try testing.expectEqualStrings(INLINE_SPECIALIST_ERROR, msg),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }
    // non-boolean inline is refused.
    switch (try decode_start(arena, .worker, .code, "{\"inline\":\"yes\"}")) {
        .refused => |msg| try testing.expectEqualStrings(INLINE_BOOL_ERROR, msg),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }
    // inline=false strips inline and proceeds to normal spawn.
    switch (try decode_start(arena, .worker, .code, "{\"inline\":false,\"task\":\"do it\"}")) {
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

    // Missing of= is refused.
    switch (try decode_start(arena, .reviewer, .summarize, "{}")) {
        .refused => |msg| try testing.expectEqualStrings(SUMMARIZE_OF_REQUIRED_ERROR, msg),
        .ok, .inline_stage => return error.TestExpectedEqual,
    }
    // Worker role with kind=summarize is refused.
    switch (try decode_start(arena, .worker, null, "{\"kind\":\"summarize\",\"task\":\"x\"}")) {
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
