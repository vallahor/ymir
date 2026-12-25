//! Dynamic tool output, MCP spill, and scout budgets scaled from the active model's
//! `context_window`. Small-context models stay lean; large-context models receive substantially
//! more inline code/structured output while keeping raw shell/log output tighter, subject to
//! proven transport ceilings.

const std = @import("std");
const assert = std.debug.assert;
const output_cap = @import("../harness/cap.zig");
const NestedOp = @import("NestedOp.zig");

/// Closed context-window tier used to scale inline output, spill, and scout budgets.
pub const ContextTier = enum(u8) {
    /// Small context windows (`<= 64K` tokens).
    compact,
    /// Standard context windows (`65K..200K` tokens, also the fallback when window is unknown).
    standard,
    /// Large context windows (`201K..500K` tokens, e.g. 272K or 400K).
    large,
    /// Huge context windows (`> 500K` tokens, e.g. 1M).
    huge,
};

/// Closed payload classification for inline output caps.
pub const PayloadKind = enum(u8) {
    /// Structured or code output (`read`, `scout`, `diff`, `grep`, JSON).
    code,
    /// Raw shell/log output (`bash`, `powershell`, command output) — capped tighter than `.code`.
    raw,
};

/// Closed budget policy. `.tier` (the default) scales caps from the window tier only;
/// `.dynamic_headroom` is an A/B candidate (Decision 415) that also scales them from the tokens
/// left before the fold trigger.
pub const BudgetPolicy = enum(u8) { tier, dynamic_headroom };

/// The environment variable that selects a `BudgetPolicy` at the runner edge.
pub const POLICY_ENV = "YMIR_BUDGET_POLICY";

/// Decodes a policy name at the edge; null for an unknown name.
pub fn parse_policy(raw: []const u8) ?BudgetPolicy {
    return std.meta.stringToEnum(BudgetPolicy, std.mem.trim(u8, raw, " \t"));
}

/// Inputs to `ContextBudget.for_budget`; `0` means unknown or not scoped.
pub const BudgetInputs = struct {
    context_window: u64 = 0,
    fold_at: u64 = 0,
    ctx_tokens: u64 = 0,
    transport_max: u32 = 0,
    policy: BudgetPolicy = .tier,
};

/// Whether a payload fits its inline cap.
pub const FitStatus = union(enum) {
    fits: struct { remaining_bytes: u32 },
    exceeds: struct { overflow_bytes: u32, cap_bytes: u32 },
};

/// Fold trigger mirror of `agent/fold.zig` `trigger` (kept here so codemode does not depend
/// on the agent): the default trigger cap and the output reserve. A test in `fold.zig` checks
/// that both give the same trigger for every known window.
const FOLD_AT_DEFAULT_MAX: u64 = 180_000;
const FOLD_RESERVE_PERCENT: u64 = 15;
const FOLD_RESERVE_TOKENS_MIN: u64 = 16_000;
/// Estimated bytes per token for the dynamic headroom policy.
const BYTES_PER_TOKEN: u64 = 4;

/// The fold trigger in tokens for `window` and the configured `fold_at` (`0`: the default);
/// equal to `fold.trigger` for a known window. An unknown window uses `fold_at`, else
/// `FOLD_AT_DEFAULT_MAX` (`fold.trigger` has no trigger there).
pub fn fold_trigger_tokens(window: u64, fold_at: u64) u64 {
    if (window == 0) return if (fold_at > 0) fold_at else FOLD_AT_DEFAULT_MAX;
    const share = window / 100 * FOLD_RESERVE_PERCENT + (window % 100) * FOLD_RESERVE_PERCENT / 100;
    const limit = @max(window -| @max(share, FOLD_RESERVE_TOKENS_MIN), window / 2);
    if (fold_at == 0) return @min(limit, FOLD_AT_DEFAULT_MAX);
    if (limit == 0) return fold_at;
    return @min(fold_at, limit);
}

fn clamp_bytes(value: u64, low: u32, high: u32) u32 {
    return @intCast(std.math.clamp(value, low, high));
}

/// Upper token bounds (inclusive) for each context tier.
pub const COMPACT_WINDOW_MAX: u64 = 64 * 1024;
pub const STANDARD_WINDOW_MAX: u64 = 200 * 1024;
pub const LARGE_WINDOW_MAX: u64 = 500 * 1024;

/// The least context window (tokens) whose script results get `output_cap.Limits.large`. It is
/// not a tier edge: a 200K window is `.standard` and has room for the larger result.
pub const LARGE_RESULT_WINDOW_MIN: u64 = 180_000;

/// The most bytes and lines of one batch read below `LARGE_RESULT_WINDOW_MIN` and with no
/// scoped budget; under `Limits.standard`, with room for the text around it.
pub const BATCH_READ_STANDARD: output_cap.Limits = .{ .bytes = 44 * 1024, .lines = 1750 };
/// The same from `LARGE_RESULT_WINDOW_MIN` up; under `Limits.large`.
pub const BATCH_READ_LARGE: output_cap.Limits = .{ .bytes = 84 * 1024, .lines = 2800 };
/// The least room that a batch read leaves in the result that shows it.
const BATCH_ROOM: output_cap.Limits = .{ .bytes = 4 * 1024, .lines = 200 };

comptime {
    // A batch read alone never reaches the cut of `AgentTool.capped`.
    for (
        [_]output_cap.Limits{ BATCH_READ_STANDARD, BATCH_READ_LARGE },
        [_]output_cap.Limits{ .standard, .large },
    ) |batch, result| {
        assert(batch.bytes + BATCH_ROOM.bytes <= result.bytes);
        assert(batch.lines + BATCH_ROOM.lines <= result.lines);
    }
}

/// Context-window-scaled budgets for inline output, MCP spill thresholds, and scout bounds.
pub const ContextBudget = struct {
    tier: ContextTier,
    /// Inline byte cap for structured/code output (`read`, `scout`, `diff`).
    inline_code_bytes: u32,
    /// Pre-transport byte cap for structured Lua `read{}` data (`lines`, `content`).
    read_data_bytes: u32,
    /// Inline byte cap for raw bash/log output (strictly tighter than `inline_code_bytes`).
    inline_raw_bytes: u32,
    /// Dynamic MCP response spill threshold before clamping against any transport ceiling.
    mcp_response_bytes: u32,
    /// Rendered packet byte cap for `scout`.
    scout_packet_bytes_max: u32,
    /// Per-file syntax parse cap for directory scans in `scout`.
    scout_file_bytes_max: u32,
    /// Per-file syntax parse cap when `scout` targets an explicit file path.
    scout_explicit_file_bytes_max: u32,
    /// Total source bytes loaded in one `scout` call.
    scout_source_bytes_max: u32,
    /// Default inline row limit for `query{}` when the caller omits `limit=`.
    query_default_rows: u32,
    /// Inline rendered TOON/fx2 text byte cap for `query{}` results.
    query_inline_bytes: u32,
    /// Per-row body/snippet byte cap for `query{}` results that return code/text bodies.
    query_body_bytes_max: u32,
    /// Maximum rendered packet bytes for a `query={{clone=qid}}` subagent handoff.
    query_handoff_bytes_max: u32,
    /// The size limit of a whole script result (`AgentTool.capped`). A transport limit does not
    /// change it: the MCP server makes that one cut, and its spill file keeps the whole result.
    result_max: output_cap.Limits = .standard,
    /// The size limit of one batch read (`read{path={...}}`), always under `result_max`.
    batch_read_max: output_cap.Limits = BATCH_READ_STANDARD,

    /// Classifies `context_window` into a closed `ContextTier`. Unknown (`0`) uses `.standard`.
    pub fn tier_for_window(context_window: u64) ContextTier {
        if (context_window == 0) return .standard;
        if (context_window <= COMPACT_WINDOW_MAX) return .compact;
        if (context_window <= STANDARD_WINDOW_MAX) return .standard;
        if (context_window <= LARGE_WINDOW_MAX) return .large;
        return .huge;
    }

    /// Returns the monotonic budget table entry for `tier`.
    pub fn for_tier(tier: ContextTier) ContextBudget {
        return switch (tier) {
            .compact => .{
                .tier = .compact,
                .inline_raw_bytes = 8 * 1024,
                .inline_code_bytes = 12 * 1024,
                .read_data_bytes = 12 * 1024,
                .mcp_response_bytes = 12 * 1024,
                .scout_packet_bytes_max = 16 * 1024,
                .scout_file_bytes_max = 1024 * 1024,
                .scout_explicit_file_bytes_max = 2048 * 1024,
                .scout_source_bytes_max = 16 * 1024 * 1024,
                .query_default_rows = 30,
                .query_inline_bytes = 10 * 1024,
                .query_body_bytes_max = 3 * 1024,
                .query_handoff_bytes_max = 6 * 1024,
            },
            .standard => .{
                .tier = .standard,
                .inline_raw_bytes = 12 * 1024,
                .inline_code_bytes = 24 * 1024,
                .read_data_bytes = 24 * 1024,
                .mcp_response_bytes = 24 * 1024,
                .scout_packet_bytes_max = 24 * 1024,
                .scout_file_bytes_max = 2048 * 1024,
                .scout_explicit_file_bytes_max = 3072 * 1024,
                .scout_source_bytes_max = 32 * 1024 * 1024,
                .query_default_rows = 60,
                .query_inline_bytes = 20 * 1024,
                .query_body_bytes_max = 6 * 1024,
                .query_handoff_bytes_max = 10 * 1024,
            },
            .large => .{
                .tier = .large,
                .inline_raw_bytes = 16 * 1024,
                .inline_code_bytes = 32 * 1024,
                .read_data_bytes = 32 * 1024,
                .mcp_response_bytes = 32 * 1024,
                .scout_packet_bytes_max = 32 * 1024,
                .scout_file_bytes_max = 3072 * 1024,
                .scout_explicit_file_bytes_max = 4096 * 1024,
                .scout_source_bytes_max = 48 * 1024 * 1024,
                .query_default_rows = 100,
                .query_inline_bytes = 32 * 1024,
                .query_body_bytes_max = 10 * 1024,
                .query_handoff_bytes_max = 16 * 1024,
            },
            .huge => .{
                .tier = .huge,
                .inline_raw_bytes = 16 * 1024,
                .inline_code_bytes = 40 * 1024,
                .read_data_bytes = 40 * 1024,
                .mcp_response_bytes = 40 * 1024,
                .scout_packet_bytes_max = 40 * 1024,
                .scout_file_bytes_max = 4096 * 1024,
                .scout_explicit_file_bytes_max = 6144 * 1024,
                .scout_source_bytes_max = 64 * 1024 * 1024,
                .query_default_rows = 150,
                .query_inline_bytes = 40 * 1024,
                .query_body_bytes_max = 16 * 1024,
                .query_handoff_bytes_max = 20 * 1024,
            },
        };
    }

    /// Computes the context-scaled budget for `context_window` tokens.
    pub fn for_window(context_window: u64) ContextBudget {
        var out = for_tier(tier_for_window(context_window));
        if (context_window >= LARGE_RESULT_WINDOW_MIN) {
            out.result_max = .large;
            out.batch_read_max = BATCH_READ_LARGE;
        }
        return out;
    }

    /// The budget for `inputs`: the tier table, or with `.dynamic_headroom` caps scaled from the
    /// fold trigger and the tokens left before it; then clamped to the transport ceiling.
    pub fn for_budget(inputs: BudgetInputs) ContextBudget {
        const base = for_window(inputs.context_window);
        const scaled = switch (inputs.policy) {
            .tier => base,
            .dynamic_headroom => base.with_headroom(inputs),
        };
        return scaled.clamp_to_transport(inputs.transport_max);
    }

    fn with_headroom(base: ContextBudget, inputs: BudgetInputs) ContextBudget {
        const at = fold_trigger_tokens(inputs.context_window, inputs.fold_at);
        const remaining_before_fold = at -| inputs.ctx_tokens;
        const base_code = clamp_bytes(at *| 10 / 100 *| BYTES_PER_TOKEN, 8 * 1024, 128 * 1024);
        const base_raw = clamp_bytes(at *| 5 / 100 *| BYTES_PER_TOKEN, 4 * 1024, 64 * 1024);
        const headroom_wide = remaining_before_fold *| 50 / 100 *| BYTES_PER_TOKEN;
        const headroom_bytes: u32 = @intCast(@min(headroom_wide, std.math.maxInt(u32)));
        const inline_code = @min(base_code, @max(8 * 1024, headroom_bytes));
        const inline_raw = @min(base_raw, @max(4 * 1024, headroom_bytes / 2));
        assert(inline_raw < inline_code);
        const query_inline = @min(inline_code, @max(8 * 1024, inline_code * 3 / 4));
        var out = base;
        out.inline_code_bytes = inline_code;
        out.read_data_bytes = inline_code;
        out.inline_raw_bytes = inline_raw;
        out.mcp_response_bytes = inline_code;
        out.scout_packet_bytes_max = inline_code;
        out.query_inline_bytes = query_inline;
        out.query_body_bytes_max = @min(query_inline / 2, @max(2 * 1024, inline_code / 4));
        out.query_handoff_bytes_max = @min(inline_code / 2, 32 * 1024);
        out.batch_read_max.bytes = @min(base.batch_read_max.bytes, inline_code);
        return out;
    }

    /// Whether `bytes` of `kind` fit the inline cap, with the bytes left or over.
    pub fn check_fit(self: ContextBudget, kind: PayloadKind, bytes: u32) FitStatus {
        const cap = self.inline_bytes(kind);
        if (bytes <= cap) return .{ .fits = .{ .remaining_bytes = cap - bytes } };
        return .{ .exceeds = .{ .overflow_bytes = bytes - cap, .cap_bytes = cap } };
    }

    /// Inline byte cap for `kind` (`.raw` is strictly tighter than `.code`).
    pub fn inline_bytes(self: ContextBudget, kind: PayloadKind) u32 {
        return switch (kind) {
            .code => self.inline_code_bytes,
            .raw => self.inline_raw_bytes,
        };
    }

    /// MCP response spill cap for `kind`, clamped to `transport_max` when `transport_max > 0`.
    pub fn clamped_mcp_response_bytes(
        self: ContextBudget,
        kind: PayloadKind,
        transport_max: u32,
    ) u32 {
        const dynamic_cap = switch (kind) {
            .code => self.mcp_response_bytes,
            .raw => @min(self.inline_raw_bytes, self.mcp_response_bytes),
        };
        if (transport_max == 0) return dynamic_cap;
        return @min(dynamic_cap, transport_max);
    }

    /// Clamps inline, MCP, query, and scout output caps to fit below `transport_max` when
    /// `transport_max > 0`, reserving headroom for MCP framing and spill headers.
    pub fn clamp_to_transport(self: ContextBudget, transport_max: u32) ContextBudget {
        if (transport_max == 0) return self;
        const HEADROOM: u32 = 800;
        const safe_code: u32 = if (transport_max > HEADROOM + 2048)
            transport_max - HEADROOM
        else
            transport_max;
        const safe_body: u32 = @max(safe_code / 2, @min(safe_code, 1024));
        var out = self;
        out.mcp_response_bytes = @min(self.mcp_response_bytes, transport_max);
        out.inline_code_bytes = @min(self.inline_code_bytes, safe_code);
        out.inline_raw_bytes = @min(self.inline_raw_bytes, safe_code);
        out.scout_packet_bytes_max = @min(self.scout_packet_bytes_max, safe_code);
        out.query_inline_bytes = @min(self.query_inline_bytes, safe_code);
        out.query_body_bytes_max = @min(self.query_body_bytes_max, safe_body);
        out.query_handoff_bytes_max = @min(self.query_handoff_bytes_max, safe_code);
        out.batch_read_max.bytes = @min(self.batch_read_max.bytes, safe_code);
        return out;
    }
};

/// Classifies a codemode run's output using its closed `NestedOp.Tool` union.
/// Returns `.raw` only when the run executed shell/test-runner commands without structured
/// code/file/search/scout tools.
pub fn classify_ops(ops: []const NestedOp) PayloadKind {
    var saw_raw = false;
    for (ops) |op| {
        switch (op.tool) {
            .builtin => |kind| switch (kind) {
                .bash, .powershell => saw_raw = true,
                .read, .grep, .find, .ls, .edit, .write => return .code,
            },
            .mcp => return .code,
            .native => |kind| switch (kind) {
                .test_run => saw_raw = true,
                .git_state, .skill => return .code,
            },
            .helper, .subagent, .other => return .code,
        }
    }
    return if (saw_raw) .raw else .code;
}

threadlocal var thread_inputs: BudgetInputs = .{};

/// Scoped thread-local active model `context_window`, optional transport ceiling, and budget
/// policy inputs propagated from backend drivers into codemode and scout without changing native
/// call signatures.
pub const WindowGuard = struct {
    prev: BudgetInputs,

    pub fn enter(window: u64) WindowGuard {
        return enter_with_transport(window, 0);
    }

    pub fn enter_with_transport(window: u64, transport_max: u32) WindowGuard {
        return enter_with_budget(.{ .context_window = window, .transport_max = transport_max });
    }

    pub fn enter_with_budget(inputs: BudgetInputs) WindowGuard {
        const prev = thread_inputs;
        thread_inputs = inputs;
        return .{ .prev = prev };
    }

    pub fn exit(self: WindowGuard) void {
        thread_inputs = self.prev;
    }
};

/// Returns the thread-local active model `context_window` (`0` when none is scoped).
pub fn active_window() u64 {
    return thread_inputs.context_window;
}

/// The scoped inputs, to enter again (`WindowGuard.enter_with_budget`) on a worker thread: a
/// task of `std.Io.Group` does not see the budget of the thread that started it.
pub fn active_inputs() BudgetInputs {
    return thread_inputs;
}

/// Returns the thread-local budget policy (`.tier` when none is scoped).
pub fn active_policy() BudgetPolicy {
    return thread_inputs.policy;
}

/// Returns the active thread-local `ContextBudget` (clamped when a transport ceiling is scoped),
/// or `null` when no window, transport ceiling, or non-default policy is scoped.
pub fn active() ?ContextBudget {
    const inputs = thread_inputs;
    if (inputs.context_window == 0 and inputs.transport_max == 0 and inputs.policy == .tier) {
        return null;
    }
    return ContextBudget.for_budget(inputs);
}

const testing = std.testing;

test "codemode context_budget: tiers, monotonicity, raw < code, and transport clamping" {
    const compact = ContextBudget.for_window(32_768);
    const compact_edge = ContextBudget.for_window(65_536);
    const standard_default = ContextBudget.for_window(0);
    const standard_128k = ContextBudget.for_window(128_000);
    const standard_200k = ContextBudget.for_window(200_000);
    const large_400k = ContextBudget.for_window(400_000);
    const huge_1m = ContextBudget.for_window(1_048_576);

    try testing.expectEqual(ContextTier.compact, compact.tier);
    try testing.expectEqual(ContextTier.compact, compact_edge.tier);
    try testing.expectEqual(ContextTier.standard, standard_default.tier);
    try testing.expectEqual(ContextTier.standard, standard_128k.tier);
    try testing.expectEqual(ContextTier.standard, standard_200k.tier);
    try testing.expectEqual(ContextTier.large, large_400k.tier);
    try testing.expectEqual(ContextTier.huge, huge_1m.tier);

    const ordered = [_]ContextBudget{ compact, standard_200k, large_400k, huge_1m };
    for (ordered) |b| {
        // Raw bash/log output is always strictly tighter than code/structured output.
        try testing.expect(b.inline_raw_bytes < b.inline_code_bytes);
        try testing.expectEqual(b.inline_code_bytes, b.inline_bytes(.code));
        try testing.expectEqual(b.inline_raw_bytes, b.inline_bytes(.raw));
        try testing.expect(b.scout_explicit_file_bytes_max >= b.scout_file_bytes_max);
    }

    // Every budget field is monotonic across compact -> standard -> large -> huge.
    for (ordered[0 .. ordered.len - 1], ordered[1..]) |lo, hi| {
        try testing.expect(lo.inline_raw_bytes <= hi.inline_raw_bytes);
        try testing.expect(lo.inline_code_bytes < hi.inline_code_bytes);
        try testing.expect(lo.mcp_response_bytes < hi.mcp_response_bytes);
        try testing.expect(lo.scout_packet_bytes_max < hi.scout_packet_bytes_max);
        try testing.expect(lo.scout_file_bytes_max < hi.scout_file_bytes_max);
        try testing.expect(lo.scout_explicit_file_bytes_max < hi.scout_explicit_file_bytes_max);
        try testing.expect(lo.scout_source_bytes_max < hi.scout_source_bytes_max);
        try testing.expect(lo.query_default_rows < hi.query_default_rows);
        try testing.expect(lo.query_inline_bytes < hi.query_inline_bytes);
        try testing.expect(lo.query_body_bytes_max < hi.query_body_bytes_max);
        try testing.expect(lo.query_handoff_bytes_max < hi.query_handoff_bytes_max);
    }

    // Transport ceiling clamping respects proven hard limits and leaves smaller caps intact.
    try testing.expectEqual(
        @as(u32, 40 * 1024),
        huge_1m.clamped_mcp_response_bytes(.code, 64 * 1024),
    );
    try testing.expectEqual(
        @as(u32, 16 * 1024),
        huge_1m.clamped_mcp_response_bytes(.raw, 64 * 1024),
    );
    try testing.expectEqual(
        @as(u32, 20 * 1024),
        huge_1m.clamped_mcp_response_bytes(.code, 20 * 1024),
    );
    try testing.expectEqual(
        @as(u32, 16 * 1024),
        huge_1m.clamped_mcp_response_bytes(.raw, 20 * 1024),
    );
    try testing.expectEqual(
        @as(u32, 10 * 1024),
        compact.clamped_mcp_response_bytes(.code, 10 * 1024),
    );
    try testing.expectEqual(
        @as(u32, 8 * 1024),
        compact.clamped_mcp_response_bytes(.raw, 10 * 1024),
    );
    try testing.expectEqual(
        @as(u32, 40 * 1024),
        huge_1m.clamped_mcp_response_bytes(.code, 0),
    );
}

test "codemode context_budget: a window of 180K tokens or more lifts the result and batch limits" {
    const Limits = output_cap.Limits;
    for ([_]u64{ 0, 32_768, 128_000, LARGE_RESULT_WINDOW_MIN - 1 }) |window| {
        const small = ContextBudget.for_window(window);
        try testing.expectEqual(Limits.standard, small.result_max);
        try testing.expectEqual(BATCH_READ_STANDARD, small.batch_read_max);
    }
    for ([_]u64{ LARGE_RESULT_WINDOW_MIN, 200_000, 400_000, 1_048_576 }) |window| {
        const large = ContextBudget.for_window(window);
        try testing.expectEqual(Limits.large, large.result_max);
        try testing.expectEqual(BATCH_READ_LARGE, large.batch_read_max);

        // A smaller transport limit binds the batch, and the MCP server cuts the whole result.
        const narrow = large.clamp_to_transport(9_200);
        try testing.expectEqual(Limits.large, narrow.result_max);
        try testing.expectEqual(8_400, narrow.batch_read_max.bytes);
        const wide = large.clamp_to_transport(200 * 1024);
        try testing.expectEqual(Limits.large, wide.result_max);
        try testing.expectEqual(BATCH_READ_LARGE, wide.batch_read_max);
    }
    // The headroom policy binds a batch read with its own inline cap, not with the tier's.
    for ([_]struct { u64, u32 }{
        .{ 64_000, 19_200 },
        .{ 128_000, 43_520 },
        .{ 0, BATCH_READ_STANDARD.bytes },
    }) |case| {
        const window, const batch_bytes = case;
        const scaled = ContextBudget.for_budget(.{
            .context_window = window,
            .policy = .dynamic_headroom,
        });
        try testing.expectEqual(batch_bytes, scaled.batch_read_max.bytes);
        try testing.expect(batch_bytes <= scaled.inline_code_bytes);
    }
    // It still binds near the end of the window.
    const tight = ContextBudget.for_budget(.{
        .context_window = 200_000,
        .ctx_tokens = 190_000,
        .policy = .dynamic_headroom,
    });
    try testing.expectEqual(tight.inline_code_bytes, tight.batch_read_max.bytes);
}

test "codemode context_budget: WindowGuard nests cleanly and classify_ops separates raw bash" {
    try testing.expectEqual(@as(u64, 0), active_window());
    try testing.expectEqual(@as(?ContextBudget, null), active());
    {
        const outer = WindowGuard.enter(1_048_576);
        defer outer.exit();
        try testing.expectEqual(@as(u64, 1_048_576), active_window());
        try testing.expectEqual(ContextTier.huge, active().?.tier);
        {
            const inner = WindowGuard.enter(32_768);
            defer inner.exit();
            try testing.expectEqual(ContextTier.compact, active().?.tier);
        }
        try testing.expectEqual(ContextTier.huge, active().?.tier);
    }
    try testing.expectEqual(@as(u64, 0), active_window());

    const bash_only = [_]NestedOp{.{
        .tool = .{ .builtin = .bash },
        .outcome = .ok,
        .duration_ms = 1,
        .bytes_in = 10,
        .bytes_out = 200,
    }};
    try testing.expectEqual(PayloadKind.raw, classify_ops(&bash_only));

    const mixed = [_]NestedOp{
        .{
            .tool = .{ .builtin = .bash },
            .outcome = .ok,
            .duration_ms = 1,
            .bytes_in = 10,
            .bytes_out = 200,
        },
        .{
            .tool = .mcp,
            .outcome = .ok,
            .duration_ms = 1,
            .bytes_in = 10,
            .bytes_out = 200,
        },
    };
    try testing.expectEqual(PayloadKind.code, classify_ops(&mixed));
    try testing.expectEqual(PayloadKind.code, classify_ops(&.{}));
}

test "codemode context_budget: clamp_to_transport and nested WindowGuard.enter_with_transport" {
    const huge = ContextBudget.for_window(1_048_576);
    // transport_max == 0 leaves budget unchanged.
    try testing.expectEqual(huge, huge.clamp_to_transport(0));

    // Antigravity 9_200 B cap reserves 800 B headroom -> safe_code = 8_400 B.
    const clamped = huge.clamp_to_transport(9_200);
    try testing.expectEqual(ContextTier.huge, clamped.tier);
    try testing.expectEqual(@as(u32, 9_200), clamped.mcp_response_bytes);
    try testing.expectEqual(@as(u32, 8_400), clamped.inline_code_bytes);
    try testing.expectEqual(@as(u32, 40 * 1024), clamped.read_data_bytes);
    try testing.expectEqual(@as(u32, 8_400), clamped.inline_raw_bytes);
    try testing.expectEqual(@as(u32, 8_400), clamped.query_inline_bytes);
    try testing.expectEqual(@as(u32, 8_400), clamped.scout_packet_bytes_max);
    try testing.expect(clamped.query_body_bytes_max <= clamped.inline_code_bytes);

    // Small transport cap below HEADROOM + 2048 uses transport_max directly.
    const tiny = huge.clamp_to_transport(2_048);
    try testing.expectEqual(@as(u32, 2_048), tiny.mcp_response_bytes);
    try testing.expectEqual(@as(u32, 2_048), tiny.inline_code_bytes);
    try testing.expectEqual(@as(u32, 2_048), tiny.inline_raw_bytes);

    // Nesting WindowGuard.enter_with_transport restores both window and transport_max.
    try testing.expectEqual(@as(?ContextBudget, null), active());
    {
        const outer = WindowGuard.enter_with_transport(1_048_576, 9_200);
        defer outer.exit();
        const outer_b = active().?;
        try testing.expectEqual(ContextTier.huge, outer_b.tier);
        try testing.expectEqual(@as(u32, 8_400), outer_b.inline_code_bytes);
        try testing.expectEqual(@as(u32, 9_200), outer_b.mcp_response_bytes);
        {
            const inner = WindowGuard.enter(1_048_576);
            defer inner.exit();
            const inner_b = active().?;
            try testing.expectEqual(@as(u32, 40 * 1024), inner_b.inline_code_bytes);
            try testing.expectEqual(@as(u32, 40 * 1024), inner_b.mcp_response_bytes);
        }
        // Outer transport cap restored.
        try testing.expectEqual(@as(u32, 8_400), active().?.inline_code_bytes);
        {
            // window == 0 with transport_max > 0 falls back to .standard clamped.
            const trans_only = WindowGuard.enter_with_transport(0, 9_200);
            defer trans_only.exit();
            const tb = active().?;
            try testing.expectEqual(ContextTier.standard, tb.tier);
            try testing.expectEqual(@as(u32, 8_400), tb.inline_code_bytes);
            try testing.expectEqual(@as(u32, 24 * 1024), tb.read_data_bytes);
        }
        try testing.expectEqual(ContextTier.huge, active().?.tier);
        try testing.expectEqual(@as(u32, 8_400), active().?.inline_code_bytes);
    }
    try testing.expectEqual(@as(?ContextBudget, null), active());
}

test "codemode context_budget: policy parse, check_fit, and dynamic headroom budgets" {
    try testing.expectEqual(BudgetPolicy.tier, parse_policy("tier").?);
    try testing.expectEqual(BudgetPolicy.dynamic_headroom, parse_policy(" dynamic_headroom ").?);
    try testing.expectEqual(@as(?BudgetPolicy, null), parse_policy("dynamic"));

    const standard = ContextBudget.for_tier(.standard);
    switch (standard.check_fit(.code, 1024)) {
        .fits => |f| try testing.expectEqual(@as(u32, 23 * 1024), f.remaining_bytes),
        .exceeds => return error.TestUnexpectedResult,
    }
    switch (standard.check_fit(.raw, 13 * 1024)) {
        .fits => return error.TestUnexpectedResult,
        .exceeds => |e| {
            try testing.expectEqual(@as(u32, 1024), e.overflow_bytes);
            try testing.expectEqual(@as(u32, 12 * 1024), e.cap_bytes);
        },
    }

    // `.tier` equals the window table clamped to the transport ceiling.
    const tier = ContextBudget.for_budget(.{ .context_window = 1_048_576, .ctx_tokens = 170_000 });
    try testing.expectEqual(ContextBudget.for_window(1_048_576), tier);
    try testing.expectEqual(
        ContextBudget.for_window(1_048_576).clamp_to_transport(9_200),
        ContextBudget.for_budget(.{ .context_window = 1_048_576, .transport_max = 9_200 }),
    );

    // Fresh 1M session: fold trigger 180K tokens, base caps 72_000 / 36_000 B.
    const fresh = ContextBudget.for_budget(.{
        .context_window = 1_048_576,
        .policy = .dynamic_headroom,
    });
    try testing.expectEqual(@as(u32, 72_000), fresh.inline_code_bytes);
    try testing.expectEqual(@as(u32, 36_000), fresh.inline_raw_bytes);
    try testing.expectEqual(@as(u32, 72_000), fresh.mcp_response_bytes);
    try testing.expectEqual(@as(u32, 54_000), fresh.query_inline_bytes);
    try testing.expectEqual(@as(u32, 18_000), fresh.query_body_bytes_max);
    try testing.expectEqual(@as(u32, 32 * 1024), fresh.query_handoff_bytes_max);
    try testing.expectEqual(@as(u32, 150), fresh.query_default_rows);

    // Near the fold trigger the caps shrink to the floors; raw stays below code.
    const near = ContextBudget.for_budget(.{
        .context_window = 1_048_576,
        .ctx_tokens = 179_000,
        .policy = .dynamic_headroom,
    });
    try testing.expectEqual(@as(u32, 8 * 1024), near.inline_code_bytes);
    try testing.expectEqual(@as(u32, 4 * 1024), near.inline_raw_bytes);
    try testing.expect(near.query_body_bytes_max <= near.query_inline_bytes);

    // The transport ceiling still wins over dynamic caps.
    const agy = ContextBudget.for_budget(.{
        .context_window = 1_048_576,
        .transport_max = 9_200,
        .policy = .dynamic_headroom,
    });
    try testing.expectEqual(@as(u32, 8_400), agy.inline_code_bytes);
    try testing.expectEqual(@as(u32, 9_200), agy.mcp_response_bytes);

    // The guard scopes the policy and restores the previous inputs.
    try testing.expectEqual(@as(?ContextBudget, null), active());
    {
        const guard = WindowGuard.enter_with_budget(.{
            .context_window = 1_048_576,
            .policy = .dynamic_headroom,
        });
        defer guard.exit();
        try testing.expectEqual(BudgetPolicy.dynamic_headroom, active_policy());
        try testing.expectEqual(@as(u32, 72_000), active().?.inline_code_bytes);
        {
            const inner = WindowGuard.enter(1_048_576);
            defer inner.exit();
            try testing.expectEqual(BudgetPolicy.tier, active_policy());
            try testing.expectEqual(@as(u32, 40 * 1024), active().?.inline_code_bytes);
        }
        try testing.expectEqual(@as(u32, 72_000), active().?.inline_code_bytes);
    }
    try testing.expectEqual(BudgetPolicy.tier, active_policy());
    try testing.expectEqual(@as(?ContextBudget, null), active());
}
