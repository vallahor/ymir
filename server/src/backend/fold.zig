//! Layer 5 (folds and token budget): context compaction threshold from `ctx_policy` / `agent/fold`,
//! turn-end threshold and manual `/compact` triggers, hidden summary turn with permission
//! rejection, fresh product session reset (ACP `session/new` on the same child; stream-json fresh
//! child without `--resume`), verbatim-tail handoff construction (4,000-byte clipped results),
//! `compaction_start` / `compaction_end` events, Claude `--autocompact` suppression window, and
//! per-product token overhead budget constants.

const FoldController = @This();

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const agent_fold = @import("../agent/fold.zig");
const texts = @import("../prompts/texts.zig");
const descriptor = @import("descriptor.zig");
const wire = @import("wire.zig");
const Session = @import("session.zig");

/// Default auto-fold threshold ceiling on large windows (matches `agent/fold.AT_DEFAULT_MAX`).
pub const AT_DEFAULT_MAX: u64 = agent_fold.AT_DEFAULT_MAX;
/// Default verbatim conversation tokens kept in the handoff tail (spec 3.6 rule 5).
pub const DEFAULT_KEEP_TOKENS: u64 = 20_000;
/// Maximum bytes kept per tool result in the verbatim tail (spec 3.5 rule 10 & 3.6 rule 5).
pub const RESULT_CLIP_BYTES: usize = Session.RECORD_RESULT_MAX_BYTES;
/// Minimum value accepted by Claude Code's `--autocompact` flag (spec 3.6 rule 7).
pub const CLAUDE_AUTOCOMPACT_MIN: u64 = 100_000;
/// Token overhead budget for Claude Code above Ymir's system text
/// and codemode tool (spec 3.6 rule 8).
pub const OVERHEAD_BUDGET_CLAUDE: usize = 1_200;
/// Token overhead budget for Antigravity `agy` above Ymir's system text
/// and codemode tool (spec 3.6 rule 8).
pub const OVERHEAD_BUDGET_AGY: usize = 2_600;

/// Native Ymir summary header prepended to the handoff note on the fresh product session
/// (matches Odin `ANTIGRAVITY_SUMMARY_HEAD` and `agent/fold.NOTE_PREFIX`).
pub const SUMMARY_HEAD = agent_fold.NOTE_PREFIX;

/// Suffix appended to Ymir's summary prompt so the model replies only with plain markdown
/// without calling tools (spec 3.6 rule 3).
pub const COMPACT_NO_TOOLS = texts.embedded(.system, .compact_no_tools);

/// Safe byte cap for a fold handoff payload across all external backends (shared with
/// `agent/fold.NOTE_MAX_BYTES`).
pub const HANDOFF_MAX_BYTES: usize = agent_fold.NOTE_MAX_BYTES;
pub const should_prefold = agent_fold.should_prefold;
pub const idle_compact_window = agent_fold.idle_compact_window;
pub const idle_compact_due = agent_fold.idle_compact_due;

/// Heading placed before the newest verbatim entries of Ymir's record (spec 3.6 rule 5).
pub const RECENT_HEAD = Session.RECENT_HEAD;
/// Closed set of compaction controller phases.
pub const Phase = enum {
    idle,
    summarizing,
    resetting,
};

pub const LedgerSource = struct {
    context: *anyopaque,
    read_fn: *const fn (context: *anyopaque, arena: Allocator) Allocator.Error![]const u8,
};

pub const Config = struct {
    /// Explicit compaction threshold in tokens; 0 uses `agent/fold.trigger` (default max 180,000).
    at_tokens: u64 = 0,
    /// Verbatim tail budget in tokens (4 bytes per token); 0 defaults to `DEFAULT_KEEP_TOKENS`.
    keep_tokens: u64 = DEFAULT_KEEP_TOKENS,
    /// Optional override for Ymir's summary prompt (empty uses the text `system.summary_prompt`).
    summary_prompt: []const u8 = "",
    /// Optional host-written open user requests ledger block appended to fold handoffs.
    ledger: ?LedgerSource = null,
};

gpa: Allocator,
session: *Session,
config: Config,
phase: Phase = .idle,
reason: Session.CompactionReason = .threshold,
manual_pending: bool = false,
cancel_requested: bool = false,
tokens_before: u64 = 0,
summary_buf: std.ArrayList(u8) = .empty,
staged_handoff: []u8 = &.{},

pub fn init(gpa: Allocator, session: *Session, config: Config) FoldController {
    return .{
        .gpa = gpa,
        .session = session,
        .config = config,
    };
}

pub fn deinit(self: *FoldController) void {
    self.summary_buf.deinit(self.gpa);
    if (self.staged_handoff.len > 0) {
        self.gpa.free(self.staged_handoff);
        self.staged_handoff = &.{};
    }
    self.* = undefined;
}

/// Computes the effective compaction threshold for a backend window (spec 3.6 rule 1).
/// Uses `reported_window` when positive, else `window_default`. Delegates to `agent/fold.trigger`
/// so default threshold caps at `AT_DEFAULT_MAX` (180,000).
pub fn effective_threshold(
    reported_window: u64,
    window_default: u64,
    configured_at: u64,
) u64 {
    const window = if (reported_window > 0) reported_window else window_default;
    if (window == 0) return configured_at;
    return agent_fold.trigger(window, configured_at);
}

/// Computes the `--autocompact` threshold for Claude Code so the product's own compaction never
/// runs before Ymir's fold (spec 3.6 rule 7). Always at least `CLAUDE_AUTOCOMPACT_MIN` (100,000).
pub fn claude_autocompact_tokens(reported_window: u64, window_default: u64) u64 {
    const window = if (reported_window > 0) reported_window else window_default;
    return @max(window, CLAUDE_AUTOCOMPACT_MIN);
}

/// Formats `claude_autocompact_tokens` into `buf` for the `{autocompact}` argv placeholder.
pub fn format_claude_autocompact(
    buf: []u8,
    reported_window: u64,
    window_default: u64,
) error{NoSpaceLeft}![]const u8 {
    const tokens = claude_autocompact_tokens(reported_window, window_default);
    return std.fmt.bufPrint(buf, "{d}", .{tokens});
}

/// Returns the allowed token overhead budget for a wire family (spec 3.6 rule 8).
pub fn overhead_budget(wire_kind: descriptor.Wire) u64 {
    return switch (wire_kind) {
        .stream_json, .codex_app_server => OVERHEAD_BUDGET_CLAUDE,
        .acp => OVERHEAD_BUDGET_AGY,
    };
}

/// Builds the full summary prompt sent during a fold turn (spec 3.6 rule 3).
pub fn build_summary_prompt(arena: Allocator, base_override: []const u8) Allocator.Error![]u8 {
    const base = if (base_override.len > 0)
        base_override
    else
        texts.get(.system, .summary_prompt);
    return std.fmt.allocPrint(arena, "{s}{s}", .{ base, texts.get(.system, .compact_no_tools) });
}

/// Returns the hard byte cap for fold handoffs on `wire_kind`.
pub fn handoff_max_bytes(wire_kind: descriptor.Wire) usize {
    return Session.handoff_max_bytes(wire_kind);
}

/// Builds the handoff text injected once before the next prompt on the fresh session
/// (spec 3.6 rule 5): `SUMMARY_HEAD`, trimmed `summary`, `ledger`, `RECENT_HEAD`, and the newest
/// entries of `record_entries` that fit within `keep_tokens` (at 4 bytes/token) and
/// `HANDOFF_MAX_BYTES`, oldest first.
pub fn build_handoff(
    arena: Allocator,
    summary: []const u8,
    record_entries: []const []const u8,
    keep_tokens: u64,
    ledger: []const u8,
) Allocator.Error![]u8 {
    return build_handoff_capped(
        arena,
        summary,
        record_entries,
        keep_tokens,
        ledger,
        HANDOFF_MAX_BYTES,
    );
}

/// Like `build_handoff`, with an explicit total byte ceiling `cap`.
/// Preserves `SUMMARY_HEAD`, `summary`, and `ledger` first, then includes the newest verbatim
/// entries whose wire length (including `"\n\n"` separators) fits within
/// `@min(keep_tokens * 4, remaining_cap_bytes)`.
pub fn build_handoff_capped(
    arena: Allocator,
    summary: []const u8,
    record_entries: []const []const u8,
    keep_tokens: u64,
    ledger: []const u8,
    cap: usize,
) Allocator.Error![]u8 {
    const effective_keep = if (keep_tokens > 0) keep_tokens else DEFAULT_KEEP_TOKENS;
    const keep_bytes: usize = @intCast(@min(effective_keep * 4, std.math.maxInt(usize)));
    const cut_access = try agent_fold.access_cut(arena, summary);
    const cut_skills = try agent_fold.skills_cut(arena, cut_access);
    const cut_runtime = try agent_fold.runtime_state_cut(arena, cut_skills);
    const cut_touched = try agent_fold.touched_cut(arena, cut_runtime);
    const cleaned = try agent_fold.plan_cut(arena, try agent_fold.ledger_cut(arena, cut_touched));
    const trimmed = std.mem.trim(u8, cleaned, " \t\r\n");

    const ledger_total: usize = if (ledger.len > 0) 2 + ledger.len else 0;
    const summary_head = agent_fold.note_prefix();
    const base_len = summary_head.len + trimmed.len + ledger_total;
    if (base_len <= cap) {
        const rem_cap = cap - base_len;
        const recent_overhead = 2 + RECENT_HEAD.len;
        var first: usize = record_entries.len;
        if (rem_cap > recent_overhead) {
            var recent_budget = @min(keep_bytes, rem_cap - recent_overhead);
            while (first > 0) {
                const entry_cost = record_entries[first - 1].len + 2;
                if (entry_cost > recent_budget) break;
                recent_budget -= entry_cost;
                first -= 1;
            }
        }
        const recent = record_entries[first..];
        const recent_total = recent_wire_len(recent);
        const touched = if (first > 0)
            try summarize_dropped_paths(arena, record_entries[0..first])
        else
            "";
        const effective_touched = if (touched.len > 0 and
            base_len + 2 + touched.len + recent_total <= cap)
            touched
        else
            "";
        return format_handoff_with_touched(arena, trimmed, ledger, effective_touched, recent);
    }

    // Summary + ledger alone exceed `cap`: drop verbatim entries and clip summary safely
    // (never empty when `trimmed` is non-empty and `cap` allows).
    const head = if (cap < summary_head.len)
        summary_head[0..agent_fold.utf8_floor(summary_head, cap)]
    else
        summary_head;
    const after_head = cap - head.len;

    if (ledger.len == 0) {
        const clipped_summary = try agent_fold.clip_text_to_cap(arena, trimmed, after_head);
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(arena, head);
        try out.appendSlice(arena, clipped_summary);
        return out.items;
    }

    const min_summary: usize = if (trimmed.len == 0 or after_head == 0)
        0
    else
        @min(trimmed.len, @max(@min(after_head / 4, 1024), 1));
    if (ledger_total + min_summary <= after_head) {
        const summary_budget = after_head - ledger_total;
        const clipped_summary = try agent_fold.clip_text_to_cap(arena, trimmed, summary_budget);
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(arena, head);
        try out.appendSlice(arena, clipped_summary);
        try out.appendSlice(arena, "\n\n");
        try out.appendSlice(arena, ledger);
        return out.items;
    }

    const clipped_summary = try agent_fold.clip_text_to_cap(arena, trimmed, min_summary);
    const rem_for_ledger = after_head -| clipped_summary.len;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, head);
    try out.appendSlice(arena, clipped_summary);
    if (rem_for_ledger > 2) {
        const clipped_ledger = try agent_fold.clip_text_to_cap(arena, ledger, rem_for_ledger - 2);
        if (clipped_ledger.len > 0) {
            try out.appendSlice(arena, "\n\n");
            try out.appendSlice(arena, clipped_ledger);
        }
    }
    return out.items;
}

fn recent_wire_len(recent_entries: []const []const u8) usize {
    if (recent_entries.len == 0) return 0;
    var total: usize = 2 + RECENT_HEAD.len;
    for (recent_entries) |entry| total += entry.len + 2;
    return total;
}

const MAX_TOUCHED_PATHS: usize = 12;
const MAX_TOUCHED_BYTES: usize = 512;

fn summarize_dropped_paths(
    arena: Allocator,
    dropped: []const []const u8,
) Allocator.Error![]const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    for (dropped) |entry| {
        if (!std.mem.startsWith(u8, entry, "Tool call ")) continue;
        try collect_paths_from_tool_call(arena, entry, &paths);
        if (paths.items.len >= MAX_TOUCHED_PATHS) break;
    }
    if (paths.items.len == 0) return "";
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, agent_fold.TOUCHED_HEAD);
    try out.append(arena, ' ');
    for (paths.items, 0..) |p, idx| {
        const sep: []const u8 = if (idx == 0) "" else ", ";
        if (out.items.len + sep.len + p.len > MAX_TOUCHED_BYTES) break;
        try out.appendSlice(arena, sep);
        try out.appendSlice(arena, p);
    }
    if (out.items.len <= agent_fold.TOUCHED_HEAD.len + 1) return "";
    return out.items;
}

fn collect_paths_from_tool_call(
    arena: Allocator,
    entry: []const u8,
    out: *std.ArrayList([]const u8),
) Allocator.Error!void {
    const needles = [_][]const u8{
        "path=\"",
        "path = \"",
        "\"path\":\"",
        "\"path\": \"",
        "\"file_path\":\"",
        "\"file_path\": \"",
    };
    for (needles) |needle| {
        var cursor: usize = 0;
        while (cursor < entry.len and out.items.len < MAX_TOUCHED_PATHS) {
            const found = std.mem.find(u8, entry[cursor..], needle) orelse break;
            const start = cursor + found + needle.len;
            const close = std.mem.findScalar(u8, entry[start..], '"') orelse break;
            const raw = entry[start .. start + close];
            cursor = start + close + 1;
            if (is_plausible_path(raw) and !has_path(out.items, raw)) {
                try out.append(arena, raw);
            }
        }
    }
}

fn is_plausible_path(s: []const u8) bool {
    if (s.len == 0 or s.len > 160) return false;
    if (std.mem.findAny(u8, s, "\r\n\t\"'\\") != null) return false;
    return std.mem.findScalar(u8, s, '/') != null or std.mem.findScalar(u8, s, '.') != null;
}

fn has_path(items: []const []const u8, target: []const u8) bool {
    for (items) |item| if (std.mem.eql(u8, item, target)) return true;
    return false;
}

fn format_handoff_with_touched(
    arena: Allocator,
    trimmed_summary: []const u8,
    ledger: []const u8,
    touched: []const u8,
    recent_entries: []const []const u8,
) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, agent_fold.note_prefix());
    try out.appendSlice(arena, trimmed_summary);
    if (ledger.len > 0) {
        try out.appendSlice(arena, "\n\n");
        try out.appendSlice(arena, ledger);
    }
    if (touched.len > 0) {
        try out.appendSlice(arena, "\n\n");
        try out.appendSlice(arena, touched);
    }

    if (recent_entries.len > 0) {
        try out.appendSlice(arena, "\n\n");
        try out.appendSlice(arena, RECENT_HEAD);
        for (recent_entries) |entry| {
            try out.appendSlice(arena, entry);
            try out.appendSlice(arena, "\n\n");
        }
    }
    return out.items;
}

/// Requests a manual `/compact` fold (spec 3.6 rule 2).
/// If a turn is currently running, the request is held until turn end; if ready, it starts at once.
pub fn request_manual_fold(self: *FoldController) Allocator.Error!void {
    if (self.phase != .idle) return;
    switch (self.session.state) {
        .in_turn, .cancelling => {
            self.manual_pending = true;
        },
        .ready => {
            try self.start_fold(.manual);
        },
        else => {},
    }
}

/// Cancels an active fold summary or forwards cancellation to the
/// underlying session (spec 3.6 rule 6).
pub fn cancel(self: *FoldController) Allocator.Error!void {
    if (self.phase == .summarizing) {
        self.cancel_requested = true;
        try self.session.cancel();
        return;
    }
    if (self.phase == .resetting) {
        self.cancel_requested = true;
        try self.abort_fold(true, "");
        return;
    }
    try self.session.cancel();
}

/// Processes one stdout line from the child process, coordinating fold turns and triggers.
pub fn on_line(self: *FoldController, line: []const u8) Allocator.Error!void {
    switch (self.phase) {
        .idle => {
            const was_in_turn = (self.session.state == .in_turn);
            try self.session.on_line(line);
            if (was_in_turn and self.session.state == .ready) {
                try self.maybe_trigger_after_turn();
            }
        },
        .summarizing => {
            try self.handle_summary_line(line);
        },
        .resetting => {
            try self.session.on_line(line);
            if (self.session.state == .ready) {
                const after: u64 = @max(self.staged_handoff.len / 4, 1);
                try self.session.push_event(.{
                    .compaction_end = .{
                        .reason = self.reason,
                        .summary = self.staged_handoff,
                        .tokens_before = self.tokens_before,
                        .tokens_after = after,
                        .aborted = false,
                        .error_message = "",
                    },
                });
                try self.session.push_event(.{ .stats_updated = self.session.stats });
                self.free_staged_handoff();
                self.phase = .idle;
                self.cancel_requested = false;
                try self.session.flush_held_after_fold();
            } else if (self.session.state == .dead) {
                try self.abort_fold(false, "failed to open fresh product session");
            }
        },
    }
}

/// Handles child process exit while idle or mid-fold.
pub fn on_exit(
    self: *FoldController,
    code: ?u32,
    signal: ?u32,
    stop_reason: ?[]const u8,
) Allocator.Error!void {
    if (self.phase != .idle) {
        const aborted = self.cancel_requested;
        const why = if (aborted) "" else (stop_reason orelse "child exited during compaction");
        try self.abort_fold(aborted, why);
    }
    try self.session.on_exit(code, signal, stop_reason);
}

// ---------------------------------------------------------------------------
// Internal helpers
// ---------------------------------------------------------------------------

fn maybe_trigger_after_turn(self: *FoldController) Allocator.Error!void {
    if (self.manual_pending) {
        self.manual_pending = false;
        try self.start_fold(.manual);
        return;
    }
    const thresh = effective_threshold(
        self.session.stats.context_size,
        self.session.desc.window_default,
        self.config.at_tokens,
    );
    if (thresh > 0 and self.session.stats.context_used >= thresh) {
        try self.start_fold(.threshold);
    }
}

fn start_fold(self: *FoldController, reason: Session.CompactionReason) Allocator.Error!void {
    assert(self.phase == .idle);
    self.phase = .summarizing;
    self.reason = reason;
    self.manual_pending = false;
    self.cancel_requested = false;
    self.tokens_before = self.session.stats.context_used;
    self.summary_buf.clearRetainingCapacity();
    self.free_staged_handoff();

    try self.session.push_event(.{
        .compaction_start = .{ .reason = reason },
    });

    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const prompt_text = try build_summary_prompt(
        arena_state.allocator(),
        self.config.summary_prompt,
    );
    try self.session.send_fold_prompt(prompt_text);
}

fn handle_summary_line(self: *FoldController, line: []const u8) Allocator.Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const out = try self.session.adapter.decode(arena, line);
    for (out.lines) |reply| _ = self.session.child.write_line(reply);

    for (out.events) |ev| {
        switch (ev) {
            .text_delta => |delta| {
                // Hidden from chat; collected into `summary_buf` only (spec 3.6 rule 3).
                try self.summary_buf.appendSlice(self.gpa, delta);
            },
            .permission => |perm| {
                // Reject any permission request during summary compaction (spec 3.6 rule 3).
                const deny_out = try self.session.adapter.encode(arena, .{
                    .permission_answer = .{
                        .id = perm.id,
                        .allow = false,
                        .message = "Tools are disabled during summary compaction.",
                    },
                });
                for (deny_out.lines) |l| _ = self.session.child.write_line(l);
            },
            .turn_end => |te| {
                if (self.cancel_requested or te.stop == .cancelled) {
                    try self.abort_fold(true, "");
                    return;
                }
                if (te.stop == .@"error") {
                    const msg = if (te.message.len > 0) te.message else "compaction summary failed";
                    try self.abort_fold(false, msg);
                    return;
                }

                const trimmed = std.mem.trim(u8, self.summary_buf.items, " \t\r\n");
                if (trimmed.len == 0) {
                    try self.abort_fold(false, "empty compaction summary");
                    return;
                }

                const rec_slice = self.session.record_entries();
                const const_recs = try arena.alloc([]const u8, rec_slice.len);
                for (rec_slice, 0..) |entry, i| const_recs[i] = entry;

                const raw_ledger = if (self.config.ledger) |src|
                    try src.read_fn(src.context, arena)
                else
                    "";
                const goal = self.session.goal_anchor();
                const anchor_prefix = "Task (verbatim): ";
                const has_anchor = std.mem.startsWith(u8, raw_ledger, anchor_prefix) or
                    std.mem.find(u8, raw_ledger, "\n" ++ anchor_prefix) != null;
                const ledger = if (!has_anchor and goal.len > 0) blk: {
                    if (raw_ledger.len == 0) {
                        break :blk try std.mem.concat(arena, u8, &.{ anchor_prefix, goal });
                    }
                    break :blk try std.mem.concat(arena, u8, &.{
                        anchor_prefix, goal, "\n\n", raw_ledger,
                    });
                } else raw_ledger;
                const handoff = try build_handoff_capped(
                    arena,
                    trimmed,
                    const_recs,
                    self.config.keep_tokens,
                    ledger,
                    handoff_max_bytes(self.session.desc.wire),
                );
                try self.set_staged_handoff(handoff);
                try self.session.set_pending_handoff(handoff);
                self.session.clear_record();

                // Rule 4: open fresh product session (ACP session/new; stream-json fresh child).
                self.phase = .resetting;
                try self.session.reset_product_session_for_fold();
                return;
            },
            .err => |err_ev| {
                if (err_ev.class == .fatal) {
                    try self.abort_fold(false, err_ev.message);
                    return;
                }
            },
            else => {},
        }
    }
}

fn abort_fold(
    self: *FoldController,
    aborted: bool,
    error_message: []const u8,
) Allocator.Error!void {
    const reason = self.reason;
    const prev_phase = self.phase;
    self.phase = .idle;
    self.cancel_requested = false;
    self.summary_buf.clearRetainingCapacity();
    self.free_staged_handoff();

    // Keep the old product session intact when summary failed/aborted before reset (rule 6).
    if (prev_phase == .summarizing and self.session.child_alive) {
        self.session.state = .ready;
    }
    self.session.fold_resetting = false;

    try self.session.push_event(.{
        .compaction_end = .{
            .reason = reason,
            .summary = "",
            .tokens_before = self.tokens_before,
            .tokens_after = 0,
            .aborted = aborted,
            .error_message = error_message,
        },
    });
    try self.session.flush_held_after_fold();
}

fn set_staged_handoff(self: *FoldController, text: []const u8) Allocator.Error!void {
    const dup = try self.gpa.dupe(u8, text);
    self.free_staged_handoff();
    self.staged_handoff = dup;
}

fn free_staged_handoff(self: *FoldController) void {
    if (self.staged_handoff.len > 0) {
        self.gpa.free(self.staged_handoff);
        self.staged_handoff = &.{};
    }
}

// ---------------------------------------------------------------------------
// Tests (Spec 3.6 rules 1-8)
// ---------------------------------------------------------------------------

const testing = std.testing;

const FoldFakeChild = struct {
    gpa: Allocator,
    start_count: u32 = 0,
    stop_count: u32 = 0,
    last_resume: []u8 = &.{},
    last_fresh: bool = false,
    written: std.ArrayList([]u8) = .empty,

    fn init(gpa: Allocator) FoldFakeChild {
        return .{ .gpa = gpa };
    }

    fn deinit(self: *FoldFakeChild) void {
        if (self.last_resume.len > 0) self.gpa.free(self.last_resume);
        for (self.written.items) |l| self.gpa.free(l);
        self.written.deinit(self.gpa);
    }

    fn ops(self: *FoldFakeChild) Session.ChildOps {
        const Wrap = struct {
            fn start_fn(ctx: *anyopaque, opts: Session.ChildStartOptions) Session.ChildStartResult {
                const fc: *FoldFakeChild = @ptrCast(@alignCast(ctx));
                fc.start_count += 1;
                fc.last_fresh = opts.fresh_session;
                if (fc.last_resume.len > 0) {
                    fc.gpa.free(fc.last_resume);
                    fc.last_resume = &.{};
                }
                if (opts.@"resume".len > 0) {
                    fc.last_resume = fc.gpa.dupe(u8, opts.@"resume") catch &.{};
                }
                return .ok;
            }
            fn write_fn(ctx: *anyopaque, line: []const u8) bool {
                const fc: *FoldFakeChild = @ptrCast(@alignCast(ctx));
                const dup = fc.gpa.dupe(u8, line) catch return false;
                fc.written.append(fc.gpa, dup) catch {
                    fc.gpa.free(dup);
                    return false;
                };
                return true;
            }
            fn stop_fn(ctx: *anyopaque) void {
                const fc: *FoldFakeChild = @ptrCast(@alignCast(ctx));
                fc.stop_count += 1;
            }
        };
        return .{
            .ctx = self,
            .start_fn = Wrap.start_fn,
            .write_line_fn = Wrap.write_fn,
            .stop_fn = Wrap.stop_fn,
        };
    }
};

const FoldFakeAdapter = struct {
    gpa: Allocator,
    start_calls: u32 = 0,
    denied_permissions: u32 = 0,

    fn init(gpa: Allocator) FoldFakeAdapter {
        return .{ .gpa = gpa };
    }

    fn wire_adapter(self: *FoldFakeAdapter) Session.WireAdapter {
        const Wrap = struct {
            fn enc(
                ctx: *anyopaque,
                arena: Allocator,
                cmd: wire.Command,
            ) Allocator.Error!wire.Output {
                const fa: *FoldFakeAdapter = @ptrCast(@alignCast(ctx));
                var lines: std.ArrayList([]const u8) = .empty;
                switch (cmd) {
                    .start => {
                        fa.start_calls += 1;
                        try lines.append(arena, "START");
                    },
                    .prompt, .steer => |p| {
                        var buf: std.ArrayList(u8) = .empty;
                        try buf.appendSlice(arena, "PROMPT:");
                        for (p.blocks, 0..) |b, i| {
                            if (i > 0) try buf.append(arena, '|');
                            switch (b) {
                                .text => |t| try buf.appendSlice(arena, t),
                                .image => try buf.appendSlice(arena, "<img/>"),
                            }
                        }
                        try lines.append(arena, buf.items);
                    },
                    .cancel => try lines.append(arena, "CANCEL"),
                    .permission_answer => |ans| {
                        if (!ans.allow) fa.denied_permissions += 1;
                        try lines.append(
                            arena,
                            try std.fmt.allocPrint(
                                arena,
                                "PERM:{s}:{s}",
                                .{ ans.id, if (ans.allow) "allow" else "deny" },
                            ),
                        );
                    },
                    else => {},
                }
                return .{ .lines = lines.items };
            }

            fn dec(
                ctx: *anyopaque,
                arena: Allocator,
                line: []const u8,
            ) Allocator.Error!wire.Output {
                _ = ctx;
                var events: std.ArrayList(wire.Event) = .empty;
                if (std.mem.startsWith(u8, line, "READY:")) {
                    try events.append(arena, .{ .ready = .{ .session_id = line["READY:".len..] } });
                } else if (std.mem.startsWith(u8, line, "TEXT:")) {
                    try events.append(arena, .{ .text_delta = line["TEXT:".len..] });
                } else if (std.mem.startsWith(u8, line, "CONTEXT:")) {
                    var it = std.mem.splitScalar(u8, line["CONTEXT:".len..], ',');
                    const used = std.fmt.parseInt(u64, it.next() orelse "0", 10) catch 0;
                    const size = std.fmt.parseInt(u64, it.next() orelse "0", 10) catch 0;
                    try events.append(arena, .{ .context = .{ .used = used, .size = size } });
                } else if (std.mem.startsWith(u8, line, "PERM:")) {
                    try events.append(arena, .{
                        .permission = .{
                            .id = line["PERM:".len..],
                            .tool = "codemode",
                            .input = "{}",
                        },
                    });
                } else if (std.mem.eql(u8, line, "TURN_END")) {
                    try events.append(arena, .{ .turn_end = .{ .stop = .end_turn } });
                } else if (std.mem.eql(u8, line, "TURN_CANCELLED")) {
                    try events.append(arena, .{ .turn_end = .{ .stop = .cancelled } });
                } else if (std.mem.startsWith(u8, line, "TURN_ERR:")) {
                    try events.append(arena, .{
                        .turn_end = .{ .stop = .@"error", .message = line["TURN_ERR:".len..] },
                    });
                }
                return .{ .events = events.items };
            }

            fn err_line(
                ctx: *anyopaque,
                arena: Allocator,
                text: []const u8,
            ) Allocator.Error![]const wire.Event {
                _ = ctx;
                _ = arena;
                _ = text;
                return &.{};
            }
        };
        return .{
            .ctx = self,
            .encode_fn = Wrap.enc,
            .decode_fn = Wrap.dec,
            .stderr_line_fn = Wrap.err_line,
        };
    }
};

fn fold_descriptor(wire_kind: descriptor.Wire) descriptor.Descriptor {
    return .{
        .id = if (wire_kind == .stream_json) "claude-code" else "antigravity",
        .product = if (wire_kind == .stream_json) "Claude Code" else "Antigravity",
        .exe_names = &.{"fake"},
        .min_version = .{ .major = 1, .minor = 0, .patch = 0 },
        .wire = wire_kind,
        .tool_name = if (wire_kind == .stream_json) "mcp__ymir__codemode" else "mcp_ymir_codemode",
        .window_default = if (wire_kind == .stream_json) 200_000 else 1_048_576,
        .login_hint = "sign in",
        .rules_place = if (wire_kind == .stream_json) .system else .every_prompt,
        .levers = descriptor.Levers.ALL,
    };
}

fn free_session_events(gpa: Allocator, evs: []Session.OwnedEvent) void {
    for (evs) |*e| e.deinit();
    gpa.free(evs);
}

// no reference test: backend/fold.zig is a new P8 L5 module absent at a0301b53d
test "backend_fold: threshold fold hides summary, rejects perms and resets session" {
    // 1. ACP resets via session/new on the SAME child
    // (start_count stays 1, adapter start_calls becomes 2).
    {
        const desc = fold_descriptor(.acp);
        var child = FoldFakeChild.init(testing.allocator);
        defer child.deinit();
        var fake = FoldFakeAdapter.init(testing.allocator);
        var sess = try Session.init(
            testing.allocator,
            &desc,
            fake.wire_adapter(),
            child.ops(),
            .{},
        );
        defer sess.deinit();
        var fold = FoldController.init(
            testing.allocator,
            &sess,
            .{ .at_tokens = 180_000, .keep_tokens = 20_000 },
        );
        defer fold.deinit();

        try sess.open();
        try fold.on_line("READY:agy-1");
        try sess.prompt("p1", &.{.{ .text = "work item" }});
        try fold.on_line("TEXT:done step 1");
        try fold.on_line("CONTEXT:185000,1048576");
        try fold.on_line("TURN_END");

        // Threshold reached -> summarizing started automatically with NO_TOOLS suffix.
        try testing.expectEqual(Phase.summarizing, fold.phase);
        try testing.expectEqual(Session.State.folding, sess.state);
        const sent_summary_prompt = child.written.items[child.written.items.len - 1];
        try testing.expect(std.mem.indexOf(
            u8,
            sent_summary_prompt,
            COMPACT_NO_TOOLS,
        ) != null);

        // Permission request during summary is rejected; text is hidden from chat.
        try fold.on_line("PERM:perm-fold");
        try testing.expectEqual(@as(u32, 1), fake.denied_permissions);
        try fold.on_line("TEXT:## Goal\nFinish P8.");
        try fold.on_line("TURN_END");

        // ACP opens fresh session on SAME child (no child stop/restart).
        try testing.expectEqual(Phase.resetting, fold.phase);
        try testing.expectEqual(@as(u32, 1), child.start_count);
        try testing.expectEqual(@as(u32, 0), child.stop_count);
        try testing.expectEqual(@as(u32, 2), fake.start_calls);

        try fold.on_line("READY:agy-2");
        try testing.expectEqual(Phase.idle, fold.phase);
        try testing.expectEqual(Session.State.ready, sess.state);
        try testing.expectEqualStrings("agy-2", sess.session_id);

        const evs = try sess.take_events();
        defer free_session_events(testing.allocator, evs);
        var saw_start = false;
        var saw_end = false;
        var leaked_summary_delta = false;
        for (evs) |e| {
            switch (e.event) {
                .compaction_start => |cs| {
                    saw_start = true;
                    try testing.expectEqual(Session.CompactionReason.threshold, cs.reason);
                },
                .compaction_end => |ce| {
                    saw_end = true;
                    try testing.expect(!ce.aborted);
                    try testing.expectEqual(@as(u64, 185_000), ce.tokens_before);
                    try testing.expect(ce.tokens_after > 0);
                    try testing.expect(std.mem.startsWith(u8, ce.summary, SUMMARY_HEAD));
                },
                .message_delta => |d| {
                    if (std.mem.indexOf(u8, d.delta, "Finish P8.") != null) {
                        leaked_summary_delta = true;
                    }
                },
                else => {},
            }
        }
        try testing.expect(saw_start);
        try testing.expect(saw_end);
        try testing.expect(!leaked_summary_delta);

        // Next prompt gets handoff ONCE; prompt after that does NOT get it again.
        try sess.prompt("p2", &.{.{ .text = "next step" }});
        const p2_wire = child.written.items[child.written.items.len - 1];
        try testing.expect(std.mem.indexOf(u8, p2_wire, "[ymir summary]") != null);
        try testing.expect(std.mem.indexOf(u8, p2_wire, "Finish P8.") != null);
        try fold.on_line("TURN_END");

        try sess.prompt("p3", &.{.{ .text = "third step" }});
        const p3_wire = child.written.items[child.written.items.len - 1];
        try testing.expect(std.mem.indexOf(u8, p3_wire, "[ymir summary]") == null);
    }

    // 2. stream-json stops child and starts a fresh child WITHOUT --resume.
    {
        const desc = fold_descriptor(.stream_json);
        var child = FoldFakeChild.init(testing.allocator);
        defer child.deinit();
        var fake = FoldFakeAdapter.init(testing.allocator);
        var sess = try Session.init(
            testing.allocator,
            &desc,
            fake.wire_adapter(),
            child.ops(),
            .{},
        );
        defer sess.deinit();
        var fold = FoldController.init(testing.allocator, &sess, .{ .at_tokens = 180_000 });
        defer fold.deinit();

        try sess.open();
        try fold.on_line("READY:claude-old");
        try sess.prompt("p1", &.{.{ .text = "hi" }});
        try fold.on_line("CONTEXT:180000,1000000");
        try fold.on_line("TURN_END");
        try fold.on_line("TEXT:Summary note");
        try fold.on_line("TURN_END");

        try testing.expectEqual(@as(u32, 1), child.stop_count);
        try testing.expectEqual(@as(u32, 2), child.start_count);
        try testing.expect(child.last_fresh);
        try testing.expectEqualStrings("", child.last_resume);
    }
}

// no reference test: backend/fold.zig is a new P8 L5 module absent at a0301b53d
test "backend_fold: manual /compact during a turn is held until turn end" {
    const desc = fold_descriptor(.acp);
    var child = FoldFakeChild.init(testing.allocator);
    defer child.deinit();
    var fake = FoldFakeAdapter.init(testing.allocator);
    var sess = try Session.init(testing.allocator, &desc, fake.wire_adapter(), child.ops(), .{});
    defer sess.deinit();
    var fold = FoldController.init(testing.allocator, &sess, .{});
    defer fold.deinit();

    try sess.open();
    try fold.on_line("READY:s1");
    try sess.prompt("p1", &.{.{ .text = "busy" }});

    // Request manual fold mid-turn -> held, not started yet.
    try fold.request_manual_fold();
    try testing.expectEqual(Phase.idle, fold.phase);
    try testing.expect(fold.manual_pending);

    // Turn ends -> manual fold starts immediately.
    try fold.on_line("TURN_END");
    try testing.expectEqual(Phase.summarizing, fold.phase);
    try testing.expectEqual(Session.CompactionReason.manual, fold.reason);
}

// no reference test: backend/fold.zig is a new P8 L5 module absent at a0301b53d
test "backend_fold: failed or empty summary keeps old product session intact" {
    const desc = fold_descriptor(.acp);
    var child = FoldFakeChild.init(testing.allocator);
    defer child.deinit();
    var fake = FoldFakeAdapter.init(testing.allocator);
    var sess = try Session.init(testing.allocator, &desc, fake.wire_adapter(), child.ops(), .{});
    defer sess.deinit();
    var fold = FoldController.init(testing.allocator, &sess, .{});
    defer fold.deinit();

    try sess.open();
    try fold.on_line("READY:old-session-id");

    // 1. Error during summary keeps old session.
    try fold.request_manual_fold();
    try fold.on_line("TURN_ERR:rate limited");
    try testing.expectEqual(Phase.idle, fold.phase);
    try testing.expectEqual(Session.State.ready, sess.state);
    try testing.expectEqualStrings("old-session-id", sess.session_id);
    try testing.expectEqual(@as(u32, 1), fake.start_calls);

    // 2. Empty summary keeps old session.
    try fold.request_manual_fold();
    try fold.on_line("TEXT:   \n");
    try fold.on_line("TURN_END");
    try testing.expectEqual(Phase.idle, fold.phase);
    try testing.expectEqual(Session.State.ready, sess.state);
    try testing.expectEqualStrings("old-session-id", sess.session_id);

    const evs = try sess.take_events();
    defer free_session_events(testing.allocator, evs);
    var err_ends: usize = 0;
    for (evs) |e| {
        if (e.event == .compaction_end and
            !e.event.compaction_end.aborted and
            e.event.compaction_end.error_message.len > 0)
        {
            err_ends += 1;
        }
    }
    try testing.expectEqual(@as(usize, 2), err_ends);
}

// no reference test: backend/fold.zig is a new P8 L5 module absent at a0301b53d
test "backend_fold: cancel during summary emits aborted compaction_end and keeps old session" {
    const desc = fold_descriptor(.acp);
    var child = FoldFakeChild.init(testing.allocator);
    defer child.deinit();
    var fake = FoldFakeAdapter.init(testing.allocator);
    var sess = try Session.init(testing.allocator, &desc, fake.wire_adapter(), child.ops(), .{});
    defer sess.deinit();
    var fold = FoldController.init(testing.allocator, &sess, .{});
    defer fold.deinit();

    try sess.open();
    try fold.on_line("READY:keep-me");
    try fold.request_manual_fold();
    try testing.expectEqual(Phase.summarizing, fold.phase);

    try fold.cancel();
    try fold.on_line("TURN_CANCELLED");

    try testing.expectEqual(Phase.idle, fold.phase);
    try testing.expectEqual(Session.State.ready, sess.state);
    try testing.expectEqualStrings("keep-me", sess.session_id);

    const evs = try sess.take_events();
    defer free_session_events(testing.allocator, evs);
    var saw_aborted = false;
    for (evs) |e| {
        if (e.event == .compaction_end and e.event.compaction_end.aborted) saw_aborted = true;
    }
    try testing.expect(saw_aborted);
}

// no reference test: backend/fold.zig is a new P8 L5 module absent at a0301b53d
test "backend_fold: handoff format, threshold defaults, autocompact window and overhead budgets" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Handoff keeps newest entries oldest-first up to keep*4 bytes, with 4000-byte clipped results.
    const big_res = try arena.alloc(u8, 5000);
    @memset(big_res, 'Z');
    const clipped = try Session.clip_result_text(arena, big_res, RESULT_CLIP_BYTES);
    try testing.expect(std.mem.indexOf(u8, clipped, "1000 bytes cut") != null);

    const records = [_][]const u8{
        "User: very old message that overflows small budget",
        "User: recent one",
        "Assistant: recent two",
    };
    // keep_tokens = 12 => 48 bytes budget => fits "User: recent one" (16) +
    // "Assistant: recent two" (21) = 37 <= 48,
    // drops "User: very old..." (50).
    const handoff = try build_handoff(arena, "## Done\n- A", &records, 12, "");
    const with_ledger = try build_handoff(
        arena,
        "## Done\n- A",
        &records,
        12,
        "Open user requests (verbatim, from the project db):\n#1 [open]: Ship it verbatim",
    );
    try testing.expect(std.mem.find(
        u8,
        with_ledger,
        "Open user requests (verbatim, from the project db):\n#1 [open]: Ship it verbatim",
    ) != null);
    try testing.expect(std.mem.startsWith(u8, handoff, SUMMARY_HEAD));
    try testing.expect(std.mem.indexOf(u8, handoff, "## Done\n- A") != null);
    try testing.expect(std.mem.indexOf(u8, handoff, RECENT_HEAD) != null);
    try testing.expect(std.mem.indexOf(u8, handoff, "very old message") == null);
    const idx1 = std.mem.indexOf(u8, handoff, "User: recent one").?;
    const idx2 = std.mem.indexOf(u8, handoff, "Assistant: recent two").?;
    try testing.expect(idx1 < idx2);

    // Threshold defaults (rule 1): 1M window caps at AT_DEFAULT_MAX (180,000);
    // smaller window uses 85%.
    try testing.expectEqual(@as(u64, 180_000), effective_threshold(1_048_576, 1_048_576, 0));
    try testing.expectEqual(@as(u64, 170_000), effective_threshold(0, 200_000, 0));
    try testing.expectEqual(@as(u64, 120_000), effective_threshold(1_048_576, 200_000, 120_000));

    // Auto-compaction suppression helper (rule 7): >= 100,000.
    try testing.expectEqual(@as(u64, 100_000), claude_autocompact_tokens(50_000, 50_000));
    try testing.expectEqual(@as(u64, 200_000), claude_autocompact_tokens(0, 200_000));
    try testing.expectEqual(@as(u64, 1_000_000), claude_autocompact_tokens(1_000_000, 200_000));
    var num_buf: [32]u8 = undefined;
    try testing.expectEqualStrings(
        "1000000",
        try format_claude_autocompact(&num_buf, 1_000_000, 200_000),
    );

    // Token overhead budget constants (rule 8).
    try testing.expectEqual(@as(u64, 1_200), OVERHEAD_BUDGET_CLAUDE);
    try testing.expectEqual(@as(u64, 2_600), OVERHEAD_BUDGET_AGY);
    try testing.expectEqual(@as(u64, 1_200), overhead_budget(.stream_json));
    try testing.expectEqual(@as(u64, 2_600), overhead_budget(.acp));
}

test "backend_fold: prompts during fold or reset dispatch after compaction" {
    // 1. ACP: prompt arriving during .summarizing is held, compaction_end + zeroed stats_updated
    //    emit first, then the held prompt dispatches onto the fresh session with the handoff.
    {
        const desc = fold_descriptor(.acp);
        var child = FoldFakeChild.init(testing.allocator);
        defer child.deinit();
        var fake = FoldFakeAdapter.init(testing.allocator);
        var sess = try Session.init(
            testing.allocator,
            &desc,
            fake.wire_adapter(),
            child.ops(),
            .{},
        );
        defer sess.deinit();
        var fold = FoldController.init(testing.allocator, &sess, .{ .at_tokens = 180_000 });
        defer fold.deinit();

        try sess.open();
        try fold.on_line("READY:agy-1");
        try sess.prompt("p1", &.{.{ .text = "first turn" }});
        try fold.on_line("CONTEXT:209274,1048576");
        try fold.on_line("TURN_END");
        try testing.expectEqual(Phase.summarizing, fold.phase);
        try testing.expectEqual(Session.State.folding, sess.state);

        // User sends a prompt while auto-fold is summarizing.
        const written_before = child.written.items.len;
        try sess.prompt("p2", &.{.{ .text = "continue after fold" }});
        try testing.expectEqual(written_before, child.written.items.len);

        // Summary finishes -> resetting -> fresh session READY.
        try fold.on_line("TEXT:## Done\nWrapped wave 3.");
        try fold.on_line("TURN_END");
        try testing.expectEqual(Phase.resetting, fold.phase);
        try fold.on_line("READY:agy-2");

        // Fold is idle, session is now in_turn running p2 with handoff attached.
        try testing.expectEqual(Phase.idle, fold.phase);
        try testing.expectEqual(Session.State.in_turn, sess.state);
        try testing.expectEqual(@as(usize, 0), sess.steer_queue_len());
        const p2_wire = child.written.items[child.written.items.len - 1];
        try testing.expect(std.mem.find(u8, p2_wire, "continue after fold") != null);
        try testing.expect(std.mem.find(u8, p2_wire, "[ymir summary]") != null);

        // compaction_end and cleared stats_updated must precede p2's agent_start.
        const evs = try sess.take_events();
        defer free_session_events(testing.allocator, evs);
        var compact_idx: ?usize = null;
        var zero_stats_idx: ?usize = null;
        var p2_start_idx: ?usize = null;
        for (evs, 0..) |e, idx| {
            switch (e.event) {
                .compaction_end => |ce| {
                    try testing.expect(!ce.aborted);
                    compact_idx = idx;
                },
                .stats_updated => |st| {
                    if (compact_idx != null and st.context_used == 0) zero_stats_idx = idx;
                },
                .agent_start => {
                    if (compact_idx != null) p2_start_idx = idx;
                },
                else => {},
            }
        }
        try testing.expect(compact_idx != null);
        try testing.expect(zero_stats_idx != null);
        try testing.expect(p2_start_idx != null);
        try testing.expect(compact_idx.? < p2_start_idx.?);
    }

    // 2. ACP: prompt arriving during .resetting also waits for compaction_end before dispatch.
    {
        const desc = fold_descriptor(.acp);
        var child = FoldFakeChild.init(testing.allocator);
        defer child.deinit();
        var fake = FoldFakeAdapter.init(testing.allocator);
        var sess = try Session.init(
            testing.allocator,
            &desc,
            fake.wire_adapter(),
            child.ops(),
            .{},
        );
        defer sess.deinit();
        var fold = FoldController.init(testing.allocator, &sess, .{ .at_tokens = 180_000 });
        defer fold.deinit();

        try sess.open();
        try fold.on_line("READY:agy-1");
        try sess.prompt("p1", &.{.{ .text = "first" }});
        try fold.on_line("CONTEXT:200000,1048576");
        try fold.on_line("TURN_END");
        try fold.on_line("TEXT:## Goal\nReset case.");
        try fold.on_line("TURN_END");
        try testing.expectEqual(Phase.resetting, fold.phase);

        try sess.prompt("p2", &.{.{ .text = "arrived during reset" }});
        try fold.on_line("READY:agy-2");
        try testing.expectEqual(Phase.idle, fold.phase);
        try testing.expectEqual(Session.State.in_turn, sess.state);
        const p2_wire = child.written.items[child.written.items.len - 1];
        try testing.expect(std.mem.find(u8, p2_wire, "arrived during reset") != null);
        try testing.expect(std.mem.find(u8, p2_wire, "[ymir summary]") != null);
    }

    // 3. stream-json: prompt during .summarizing is NOT written to folding child stdin,
    //    and dispatches on the fresh child after READY.
    {
        const desc = fold_descriptor(.stream_json);
        var child = FoldFakeChild.init(testing.allocator);
        defer child.deinit();
        var fake = FoldFakeAdapter.init(testing.allocator);
        var sess = try Session.init(
            testing.allocator,
            &desc,
            fake.wire_adapter(),
            child.ops(),
            .{},
        );
        defer sess.deinit();
        var fold = FoldController.init(testing.allocator, &sess, .{ .at_tokens = 180_000 });
        defer fold.deinit();

        try sess.open();
        try fold.on_line("READY:c1");
        try sess.prompt("p1", &.{.{ .text = "first" }});
        try fold.on_line("CONTEXT:190000,1000000");
        try fold.on_line("TURN_END");
        const written_before = child.written.items.len;
        try sess.prompt("p2", &.{.{ .text = "during stream fold" }});
        try testing.expectEqual(written_before, child.written.items.len);

        try fold.on_line("TEXT:Stream summary");
        try fold.on_line("TURN_END");
        try fold.on_line("READY:c2");
        try testing.expectEqual(Phase.idle, fold.phase);
        try testing.expectEqual(Session.State.in_turn, sess.state);
        const p2_wire = child.written.items[child.written.items.len - 1];
        try testing.expect(std.mem.find(u8, p2_wire, "during stream fold") != null);
    }

    // 4. Failed summary (abort_fold) still dispatches a prompt held during .summarizing.
    {
        const desc = fold_descriptor(.acp);
        var child = FoldFakeChild.init(testing.allocator);
        defer child.deinit();
        var fake = FoldFakeAdapter.init(testing.allocator);
        var sess = try Session.init(
            testing.allocator,
            &desc,
            fake.wire_adapter(),
            child.ops(),
            .{},
        );
        defer sess.deinit();
        var fold = FoldController.init(testing.allocator, &sess, .{ .at_tokens = 180_000 });
        defer fold.deinit();

        try sess.open();
        try fold.on_line("READY:agy-1");
        try sess.prompt("p1", &.{.{ .text = "first" }});
        try fold.on_line("CONTEXT:190000,1000000");
        try fold.on_line("TURN_END");
        try sess.prompt("p2", &.{.{ .text = "after failed fold" }});
        try fold.on_line("TURN_ERR:model failed");

        try testing.expectEqual(Phase.idle, fold.phase);
        try testing.expectEqual(Session.State.in_turn, sess.state);
        const p2_wire = child.written.items[child.written.items.len - 1];
        try testing.expect(std.mem.find(u8, p2_wire, "after failed fold") != null);
    }
}

// no reference test: backend/fold.zig is a new P8 L5 module absent at a0301b53d
test "backend_fold: handoff caps large keep_tokens across all wires" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 100 entries x ~2.5 KB = ~250 KB of verbatim conversation.
    const pad = try arena.alloc(u8, 2500);
    @memset(pad, 'a');
    var entries: std.ArrayList([]const u8) = .empty;
    for (0..100) |i| {
        const entry = try std.fmt.allocPrint(arena, "User: turn-{d:0>3} {s}", .{ i, pad });
        try entries.append(arena, entry);
    }
    const summary = "## Goal\nShip the fix.\n\n## Done\n- Verified root cause.";
    const ledger =
        "Open user requests (verbatim, from the project db):\n#1 [open]: Fix handoff cap";

    // 1. Every external wire (.acp, .stream_json, .codex_app_server) bounds total handoff
    //    strictly <= HANDOFF_MAX_BYTES even with keep_tokens=65_000.
    const wires = [_]descriptor.Wire{ .acp, .stream_json, .codex_app_server };
    for (wires) |w| {
        const cap = handoff_max_bytes(w);
        try testing.expectEqual(HANDOFF_MAX_BYTES, cap);
        const handoff = try build_handoff_capped(
            arena,
            summary,
            entries.items,
            65_000,
            ledger,
            cap,
        );
        try testing.expect(handoff.len <= HANDOFF_MAX_BYTES);
        try testing.expect(std.mem.startsWith(u8, handoff, SUMMARY_HEAD));
        try testing.expect(std.mem.find(u8, handoff, summary) != null);
        try testing.expect(std.mem.find(u8, handoff, ledger) != null);
        try testing.expect(std.mem.find(u8, handoff, RECENT_HEAD) != null);
        try testing.expect(std.mem.find(u8, handoff, "User: turn-099 ") != null);
        try testing.expect(std.mem.find(u8, handoff, "User: turn-000 ") == null);
        const idx98 = std.mem.find(u8, handoff, "User: turn-098 ").?;
        const idx99 = std.mem.find(u8, handoff, "User: turn-099 ").?;
        try testing.expect(idx98 < idx99);
    }

    // Direct `build_handoff` also enforces `HANDOFF_MAX_BYTES`.
    const direct_handoff = try build_handoff(arena, summary, entries.items, 65_000, ledger);
    try testing.expect(direct_handoff.len <= HANDOFF_MAX_BYTES);
    try testing.expect(std.mem.find(u8, direct_handoff, "User: turn-099 ") != null);
    try testing.expect(std.mem.find(u8, direct_handoff, "User: turn-000 ") == null);

    // 2. When summary + ledger themselves exceed cap, summary is clipped safely (never empty)
    //    while SUMMARY_HEAD and ledger stay intact within the cap.
    const huge_summary = try arena.alloc(u8, HANDOFF_MAX_BYTES + 16 * 1024);
    @memset(huge_summary, 'S');
    @memcpy(huge_summary[0..14], "SUMMARY_START ");
    @memcpy(huge_summary[huge_summary.len - 12 ..], " SUMMARY_END");
    const clipped_handoff = try build_handoff_capped(
        arena,
        huge_summary,
        entries.items,
        65_000,
        ledger,
        HANDOFF_MAX_BYTES,
    );
    try testing.expect(clipped_handoff.len <= HANDOFF_MAX_BYTES);
    try testing.expect(std.mem.startsWith(u8, clipped_handoff, SUMMARY_HEAD));
    try testing.expect(std.mem.find(u8, clipped_handoff, "SUMMARY_START") != null);
    try testing.expect(std.mem.find(u8, clipped_handoff, "SUMMARY_END") != null);
    try testing.expect(std.mem.find(u8, clipped_handoff, ledger) != null);
    try testing.expect(std.mem.find(u8, clipped_handoff, RECENT_HEAD) == null);

    // 3. End-to-end FoldController across all wires applies HANDOFF_MAX_BYTES with
    //    keep_tokens=65_000 and preserves the next user prompt intact after compaction.
    for (wires) |w| {
        const desc = fold_descriptor(w);
        var child = FoldFakeChild.init(testing.allocator);
        defer child.deinit();
        var fake = FoldFakeAdapter.init(testing.allocator);
        var sess = try Session.init(
            testing.allocator,
            &desc,
            fake.wire_adapter(),
            child.ops(),
            .{},
        );
        defer sess.deinit();
        var fold = FoldController.init(testing.allocator, &sess, .{
            .at_tokens = 180_000,
            .keep_tokens = 65_000,
        });
        defer fold.deinit();

        try sess.open();
        try fold.on_line("READY:s-1");

        // Populate > 200 KB of conversation record across turns.
        for (0..85) |i| {
            const turn_msg = try std.fmt.allocPrint(arena, "step-{d:0>3} {s}", .{ i, pad });
            try sess.prompt("p", &.{.{ .text = turn_msg }});
            if (i == 84) try fold.on_line("CONTEXT:190000,1000000");
            try fold.on_line("TURN_END");
        }
        try testing.expectEqual(Phase.summarizing, fold.phase);

        try fold.on_line("TEXT:## Goal\nCompact safely");
        try fold.on_line("TURN_END");
        try testing.expectEqual(Phase.resetting, fold.phase);
        try testing.expect(fold.staged_handoff.len > 0);
        try testing.expect(fold.staged_handoff.len <= HANDOFF_MAX_BYTES);
        try testing.expect(std.mem.find(u8, fold.staged_handoff, "Compact safely") != null);
        try testing.expect(
            std.mem.find(u8, fold.staged_handoff, "Task (verbatim): step-000 ") != null,
        );
        try testing.expect(std.mem.find(u8, fold.staged_handoff, "User: step-084 ") != null);
        try testing.expect(std.mem.find(u8, fold.staged_handoff, "User: step-000 ") == null);
        try testing.expect(std.mem.find(u8, fold.staged_handoff, "step-001 ") == null);

        try fold.on_line("READY:s-2");
        try sess.prompt("p-next", &.{.{ .text = "NEW_USER_MESSAGE_TAIL" }});
        const sent = child.written.items[child.written.items.len - 1];
        try testing.expect(std.mem.endsWith(u8, sent, "NEW_USER_MESSAGE_TAIL"));
        try testing.expect(sent.len <= Session.prompt_safe_bytes(w) + 16);
    }
}

test "backend_fold: summary prompt and handoff preserve user language and warn about stale tags" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const prompt = try build_summary_prompt(arena, "");
    try testing.expect(std.mem.find(u8, prompt, "User language:") != null);

    const handoff = try build_handoff(
        arena,
        "## Constraints\n- User language: Portuguese",
        &.{"[User]: Olá, continue."},
        0,
        "",
    );
    try testing.expect(std.mem.find(u8, handoff, "user's language") != null);
    try testing.expect(
        std.mem.find(u8, handoff, "Pre-fold line numbers and #tags are stale") != null,
    );
    try testing.expect(std.mem.find(u8, handoff, "User language: Portuguese") != null);
}

test "backend_fold: preserves verbatim goal, active skills, and runtime state without duplication" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const StateCtx = struct {
        version: u32 = 1,
        fn read(ctx: *anyopaque, a: Allocator) Allocator.Error![]const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return std.fmt.allocPrint(
                a,
                "<active_skills>\nActive loaded skills: zig-lang\n" ++
                    "<skill name=\"zig-lang\">v{d}</skill>\n</active_skills>\n\n" ++
                    "<runtime_state>\nLive workspace state (at fold time):\n" ++
                    "Git: feat/fold @ 1234567 (1 dirty: a.zig)\n</runtime_state>",
                .{self.version},
            );
        }
    };
    var state_ctx: StateCtx = .{};

    const desc = fold_descriptor(.acp);
    var child = FoldFakeChild.init(testing.allocator);
    defer child.deinit();
    var fake = FoldFakeAdapter.init(testing.allocator);
    var sess = try Session.init(
        testing.allocator,
        &desc,
        fake.wire_adapter(),
        child.ops(),
        .{},
    );
    defer sess.deinit();
    var fold = FoldController.init(testing.allocator, &sess, .{
        .at_tokens = 100_000,
        .keep_tokens = 40,
        .ledger = .{ .context = &state_ctx, .read_fn = StateCtx.read },
    });
    defer fold.deinit();

    try sess.open();
    try fold.on_line("READY:s-1");
    try sess.prompt("p1", &.{.{
        .text = "<skill name=\"zig-lang\">Use Zig 0.17.</skill>\n" ++
            "Ship cache-preserving fold survival.",
    }});
    try fold.on_line("TEXT:working");
    try fold.on_line("CONTEXT:120000,1000000");
    try fold.on_line("TURN_END");
    try testing.expectEqual(Phase.summarizing, fold.phase);

    try fold.on_line("TEXT:## Progress\nFold 1 summary.");
    try fold.on_line("TURN_END");
    try testing.expectEqual(Phase.resetting, fold.phase);
    try testing.expect(std.mem.find(
        u8,
        fold.staged_handoff,
        "Task (verbatim): Ship cache-preserving fold survival.",
    ) != null);
    try testing.expectEqualStrings("Ship cache-preserving fold survival.", sess.goal_anchor());
    try testing.expect(
        std.mem.find(u8, fold.staged_handoff, "Active loaded skills: zig-lang") != null,
    );
    try testing.expect(std.mem.find(u8, fold.staged_handoff, "Git: feat/fold @ 1234567") != null);
    try fold.on_line("READY:s-2");
    try testing.expectEqual(Phase.idle, fold.phase);

    // Fold 2: model echoes stale <active_skills> and <runtime_state> in summary;
    // build_handoff_capped strips stale copies and preserves original goal verbatim.
    state_ctx.version = 2;
    try sess.prompt("p2", &.{.{ .text = "Continue to phase 2." }});
    try fold.on_line("TEXT:working 2");
    try fold.on_line("CONTEXT:125000,1000000");
    try fold.on_line("TURN_END");
    try testing.expectEqual(Phase.summarizing, fold.phase);

    try fold.on_line(
        "TEXT:## Progress\nFold 2 summary.\n\n<active_skills>\nstale v1\n</active_skills>\n\n" ++
            "<runtime_state>\nstale git\n</runtime_state>",
    );
    try fold.on_line("TURN_END");
    try testing.expectEqual(Phase.resetting, fold.phase);
    const h2 = fold.staged_handoff;
    try testing.expect(h2.len <= HANDOFF_MAX_BYTES);
    try testing.expect(
        std.mem.find(u8, h2, "Task (verbatim): Ship cache-preserving fold survival.") != null,
    );
    try testing.expect(std.mem.find(u8, h2, "stale v1") == null);
    try testing.expect(std.mem.find(u8, h2, "stale git") == null);
    try testing.expect(std.mem.find(u8, h2, "<skill name=\"zig-lang\">v2</skill>") != null);

    // Verify dropped tool-call paths are summarized when record entries overflow keep_tokens.
    const big_pad = try arena.alloc(u8, 200);
    @memset(big_pad, 'x');
    const overflow_res = try std.mem.concat(arena, u8, &.{
        "Tool result codemode: huge payload that overflows small keep budget ",
        big_pad,
    });
    const recs = [_][]const u8{
        "Tool call codemode: read{path=\"server/src/agent/fold.zig\"}",
        overflow_res,
        "User: latest follow-up",
    };
    const with_paths = try build_handoff(arena, "## Done\n- A", &recs, 16, "");
    try testing.expect(std.mem.find(
        u8,
        with_paths,
        "Files touched before fold: server/src/agent/fold.zig",
    ) != null);
}
