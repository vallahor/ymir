//! Dynamic tool output, MCP spill, and scout budgets scaled from the active model's
//! `context_window`. Small-context models stay lean; large-context models receive substantially
//! more inline code/structured output while keeping raw shell/log output tighter, subject to
//! proven transport ceilings.

const std = @import("std");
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

/// Upper token bounds (inclusive) for each context tier.
pub const COMPACT_WINDOW_MAX: u64 = 64 * 1024;
pub const STANDARD_WINDOW_MAX: u64 = 200 * 1024;
pub const LARGE_WINDOW_MAX: u64 = 500 * 1024;

/// Context-window-scaled budgets for inline output, MCP spill thresholds, and scout bounds.
pub const ContextBudget = struct {
    tier: ContextTier,
    /// Inline byte cap for structured/code output (`read`, `scout`, `diff`).
    inline_code_bytes: u32,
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
                .mcp_response_bytes = 12 * 1024,
                .scout_packet_bytes_max = 16 * 1024,
                .scout_file_bytes_max = 256 * 1024,
                .scout_explicit_file_bytes_max = 512 * 1024,
                .scout_source_bytes_max = 8 * 1024 * 1024,
                .query_default_rows = 20,
                .query_inline_bytes = 8 * 1024,
                .query_body_bytes_max = 2 * 1024,
                .query_handoff_bytes_max = 6 * 1024,
            },
            .standard => .{
                .tier = .standard,
                .inline_raw_bytes = 12 * 1024,
                .inline_code_bytes = 24 * 1024,
                .mcp_response_bytes = 24 * 1024,
                .scout_packet_bytes_max = 24 * 1024,
                .scout_file_bytes_max = 512 * 1024,
                .scout_explicit_file_bytes_max = 1024 * 1024,
                .scout_source_bytes_max = 16 * 1024 * 1024,
                .query_default_rows = 40,
                .query_inline_bytes = 16 * 1024,
                .query_body_bytes_max = 4 * 1024,
                .query_handoff_bytes_max = 8 * 1024,
            },
            .large => .{
                .tier = .large,
                .inline_raw_bytes = 16 * 1024,
                .inline_code_bytes = 32 * 1024,
                .mcp_response_bytes = 32 * 1024,
                .scout_packet_bytes_max = 32 * 1024,
                .scout_file_bytes_max = 768 * 1024,
                .scout_explicit_file_bytes_max = 1536 * 1024,
                .scout_source_bytes_max = 24 * 1024 * 1024,
                .query_default_rows = 80,
                .query_inline_bytes = 24 * 1024,
                .query_body_bytes_max = 8 * 1024,
                .query_handoff_bytes_max = 12 * 1024,
            },
            .huge => .{
                .tier = .huge,
                .inline_raw_bytes = 16 * 1024,
                .inline_code_bytes = 40 * 1024,
                .mcp_response_bytes = 40 * 1024,
                .scout_packet_bytes_max = 40 * 1024,
                .scout_file_bytes_max = 1024 * 1024,
                .scout_explicit_file_bytes_max = 2 * 1024 * 1024,
                .scout_source_bytes_max = 32 * 1024 * 1024,
                .query_default_rows = 120,
                .query_inline_bytes = 32 * 1024,
                .query_body_bytes_max = 12 * 1024,
                .query_handoff_bytes_max = 16 * 1024,
            },
        };
    }

    /// Computes the context-scaled budget for `context_window` tokens.
    pub fn for_window(context_window: u64) ContextBudget {
        return for_tier(tier_for_window(context_window));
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
                .lsp, .git_state, .skill, .checkpoint, .rewind => return .code,
            },
            .helper, .subagent, .other => return .code,
        }
    }
    return if (saw_raw) .raw else .code;
}

threadlocal var thread_context_window: u64 = 0;
threadlocal var thread_transport_max: u32 = 0;

/// Scoped thread-local active model `context_window` and optional transport ceiling propagated
/// from backend drivers into codemode and scout without changing native call signatures.
pub const WindowGuard = struct {
    prev: u64,
    prev_transport_max: u32,

    pub fn enter(window: u64) WindowGuard {
        return enter_with_transport(window, 0);
    }

    pub fn enter_with_transport(window: u64, transport_max: u32) WindowGuard {
        const prev = thread_context_window;
        const prev_transport_max = thread_transport_max;
        thread_context_window = window;
        thread_transport_max = transport_max;
        return .{ .prev = prev, .prev_transport_max = prev_transport_max };
    }

    pub fn exit(self: WindowGuard) void {
        thread_context_window = self.prev;
        thread_transport_max = self.prev_transport_max;
    }
};

/// Returns the thread-local active model `context_window` (`0` when none is scoped).
pub fn active_window() u64 {
    return thread_context_window;
}

/// Returns the active thread-local `ContextBudget` (clamped when a transport ceiling is scoped),
/// or `null` when neither window nor transport ceiling is scoped.
pub fn active() ?ContextBudget {
    const window = thread_context_window;
    const transport_max = thread_transport_max;
    if (window == 0 and transport_max == 0) return null;
    const base = if (window == 0)
        ContextBudget.for_tier(.standard)
    else
        ContextBudget.for_window(window);
    return if (transport_max > 0) base.clamp_to_transport(transport_max) else base;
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
        }
        try testing.expectEqual(ContextTier.huge, active().?.tier);
        try testing.expectEqual(@as(u32, 8_400), active().?.inline_code_bytes);
    }
    try testing.expectEqual(@as(?ContextBudget, null), active());
}
