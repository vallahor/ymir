//! Folds: when the context grows past the trigger, the older messages become one summary note.
//! The summary request sees the folded span as text, each tool result cut to its head and tail.
//! The fold id names the span: FNV-1a 64 of its rendered text, so the same span gives the
//! same id in every run.

const std = @import("std");
const assert = std.debug.assert;
const types = @import("../providers/types.zig");
const files = @import("../harness/files.zig");
const CODEMODE_NAME = @import("../codemode/tool_names.zig").CODEMODE_NAME;
const prompts = @import("../prompts/system.zig");
const texts = @import("../prompts/texts.zig");
const Allocator = std.mem.Allocator;

const Message = types.Message;
const Writer = std.Io.Writer;

/// The fold trigger in tokens when the model's window would allow more. A 1M window's bare
/// trigger (850K) would make every later call read too much.
pub const AT_DEFAULT_MAX: u64 = 180_000;
const RESERVE_PERCENT: u64 = 15;
/// The bytes kept from a tool result in the summary request, split between head and tail.
pub const SUMMARY_RESULT_MAX: usize = 2_000;
/// Shared byte cap for rendered compaction notes and backend handoffs.
pub const NOTE_MAX_BYTES: usize = 96 * 1024;
const TRUNC_MARKER = "\n[... truncated ...]\n";
/// The embedded note prefix; `note_prefix` gives the one of this session.
pub const NOTE_PREFIX = prompts.NOTE_PREFIX;

/// The first bytes of a fold's note.
pub fn note_prefix() []const u8 {
    return texts.get(.system, .summary_note);
}

const KEEP_TOKENS = 15_000;
const RESERVE_TOKENS_MIN = 16_000;

/// The auto-fold threshold in tokens. An unknown window has no default threshold.
pub fn trigger(window: u64, at: u64) u64 {
    const share = @divFloor(window, 100) * RESERVE_PERCENT +
        @divFloor((window % 100) * RESERVE_PERCENT, 100);
    const limit = @max(window -| @max(share, RESERVE_TOKENS_MIN), @divFloor(window, 2));
    if (at == 0) return @min(limit, AT_DEFAULT_MAX);
    return if (limit == 0) at else @min(at, limit);
}

/// When a threshold fold runs. `.deliver_first` (the default, adopted after Decision 415 A/B)
/// first delivers a newest tool result to the model while the hard limit still has room, and
/// folds after; `.before_turn` folds as soon as the context passes the trigger.
pub const FoldPolicy = enum(u8) { before_turn, deliver_first };

/// The environment variable that selects a `FoldPolicy` at the runner edge.
pub const POLICY_ENV = "YMIR_FOLD_POLICY";

/// Why a threshold check folds now.
pub const FoldTriggerReason = enum(u8) { threshold_reached, deferred_due, hard_limit_imminent };

/// The outcome of one threshold check.
pub const ThresholdDecision = union(enum) {
    below_threshold,
    fold_now: FoldTriggerReason,
    defer_deliver_first: struct { hard_headroom_tokens: u64 },
};

/// Decodes a policy name at the edge; null for an unknown name.
pub fn parse_policy(raw: []const u8) ?FoldPolicy {
    return std.meta.stringToEnum(FoldPolicy, std.mem.trim(u8, raw, " \t"));
}

/// Tokens left before the hard limit (`window` less the output reserve); 0 for an unknown
/// window. A zero `output_reserve` takes `RESERVE_TOKENS_MIN`.
pub fn hard_headroom(window: u64, ctx_tokens: u64, output_reserve: u64) u64 {
    if (window == 0) return 0;
    const reserve = if (output_reserve > 0) output_reserve else RESERVE_TOKENS_MIN;
    const hard_limit = window -| reserve;
    return hard_limit -| ctx_tokens;
}

/// Decides whether a threshold check folds now, waits, or defers one turn under `policy`.
pub fn decide_threshold(
    policy: FoldPolicy,
    window: u64,
    threshold: u64,
    ctx_tokens: u64,
    output_reserve: u64,
    newest_is_tool_result: bool,
    already_deferred: bool,
) ThresholdDecision {
    if (already_deferred) return .{ .fold_now = .deferred_due };
    if (threshold == 0 or ctx_tokens <= threshold) return .below_threshold;
    switch (policy) {
        .before_turn => return .{ .fold_now = .threshold_reached },
        .deliver_first => {
            if (!newest_is_tool_result) return .{ .fold_now = .threshold_reached };
            const headroom = hard_headroom(window, ctx_tokens, output_reserve);
            if (headroom > 0) {
                return .{ .defer_deliver_first = .{ .hard_headroom_tokens = headroom } };
            }
            return .{ .fold_now = .hard_limit_imminent };
        },
    }
}

/// Proactive background pre-fold starts at 65% of the active compaction threshold.
pub const PREFOLD_RATIO_NUM: u64 = 65;
pub const PREFOLD_RATIO_DEN: u64 = 100;
/// Minimum context size before idle compaction is worthwhile (below this a cold re-read is cheap).
pub const IDLE_COMPACT_MIN_TOKENS: u64 = 100_000;
/// Lead time before prompt-cache expiry so idle compaction runs while the cache is still warm.
pub const IDLE_COMPACT_LEAD_MS: i64 = 2 * 60 * 1000;

/// True when `ctx_tokens` reached the proactive pre-fold watermark (`65%` of `at_tokens`) while
pub fn should_prefold(ctx_tokens: u64, at_tokens: u64) bool {
    if (at_tokens == 0 or ctx_tokens >= at_tokens) return false;
    const prefold_at = @divFloor(at_tokens, PREFOLD_RATIO_DEN) * PREFOLD_RATIO_NUM +
        @divFloor((at_tokens % PREFOLD_RATIO_DEN) * PREFOLD_RATIO_NUM, PREFOLD_RATIO_DEN);
    return prefold_at > 0 and ctx_tokens >= prefold_at;
}

pub const IdleWindow = struct {
    start_ms: i64,
    end_ms: i64,
};

/// Returns the warm-cache idle compaction window `[start_ms, end_ms]` for a session whose last
/// provider request happened at `last_request_ms` with a prompt cache TTL of `cache_ttl_ms`.
/// Returns null when the context is too small or the TTL is too short.
pub fn idle_compact_window(ctx_tokens: u64, last_request_ms: i64, cache_ttl_ms: i64) ?IdleWindow {
    if (ctx_tokens < IDLE_COMPACT_MIN_TOKENS) return null;
    if (last_request_ms <= 0 or cache_ttl_ms <= IDLE_COMPACT_LEAD_MS) return null;
    const end_ms = last_request_ms + cache_ttl_ms;
    return .{ .start_ms = end_ms - IDLE_COMPACT_LEAD_MS, .end_ms = end_ms };
}

/// True when `now_ms` falls inside the warm-cache idle compaction window.
pub fn idle_compact_due(
    ctx_tokens: u64,
    last_request_ms: i64,
    cache_ttl_ms: i64,
    now_ms: i64,
) bool {
    const win = idle_compact_window(ctx_tokens, last_request_ms, cache_ttl_ms) orelse return false;
    return now_ms >= win.start_ms and now_ms < win.end_ms;
}

/// Token estimate for one tool_result block, matching `message_tokens`.
pub fn result_block_tokens(text_len: usize, image_count: usize) u64 {
    const size: u64 = @as(u64, text_len) + @as(u64, image_count) * @as(u64, 6_000);
    return @divFloor(size, 4) + 4;
}

/// Format the pre-fold notice when `tokens_now` passes `threshold - notice` (and has not yet
/// passed `threshold`). Empty when off (`notice == 0`), when `threshold == 0`, or outside the
/// notice window.
pub fn notice_line(
    arena: Allocator,
    threshold: u64,
    notice: u64,
    tokens_now: i64,
) Allocator.Error![]const u8 {
    if (notice == 0 or threshold == 0 or tokens_now <= 0) return "";
    const current: u64 = @intCast(tokens_now);
    const notice_at = threshold -| notice;
    if (current <= notice_at or current > threshold) return "";
    const remaining = threshold - current;
    const rounded = @max(@divFloor(remaining + 500, 1000), 1) * 1000;
    return texts.render_alloc(arena, texts.get(.system, .fold_notice), &.{
        .{ .name = "tokens", .text = try arena.print("{d}", .{rounded}) },
    });
}

const RATIO_ESTIMATE_MIN = 20_000;

/// A measured prompt scales estimates only when the estimate is large enough.
pub fn measure_ratio(real: u64, estimate: i64, prior: f64) f64 {
    if (real == 0 or estimate < RATIO_ESTIMATE_MIN) return prior;
    return std.math.clamp(@as(f64, @floatFromInt(real)) / @as(f64, @floatFromInt(estimate)), 1, 3);
}

pub fn scale_tokens(estimate: i64, ratio: f64) i64 {
    assert(estimate >= 0);
    assert(ratio >= 1 and ratio <= 3);
    return @intFromFloat(@as(f64, @floatFromInt(estimate)) * ratio);
}

/// Convert the effective real-token keep budget to estimated tokens.
pub fn keep_budget(window: u64, at_setting: u64, keep_setting: u64, ratio: f64) u64 {
    assert(ratio >= 1);
    assert(ratio <= 3);
    const at = trigger(window, at_setting);
    const keep = if (keep_setting == 0) KEEP_TOKENS else keep_setting;
    const capped = if (at > 0 and keep >= at) @divFloor(at, 2) else keep;
    return @intFromFloat(@as(f64, @floatFromInt(@min(at, capped))) / ratio);
}

/// Keep the newest steps up to the budget without splitting a call from its results.
/// A forced fold can fall back to keeping just the newest step.
pub fn keep_from(messages: []const Message, from: usize, budget: u64, forced: bool) usize {
    assert(from <= messages.len);
    var kept: u64 = 0;
    var newest = from;
    var index = messages.len;
    while (index > from + 1) {
        index -= 1;
        const message = messages[index];
        kept += message_tokens(message);
        if (!is_step(message)) continue;
        if (newest == from) newest = index;
        if (kept >= budget) return index;
    }
    return if (forced) newest else from;
}

/// A user message that starts with a result belongs to the previous assistant step.
fn is_step(message: Message) bool {
    if (message.role == .assistant) return true;
    if (message.blocks.len == 0) return true;
    return message.blocks[0] != .tool_result;
}

/// Keep the open tool round's thinking for models that require it.
pub fn strip_end(messages: []const Message, adaptive: bool) usize {
    if (messages.len == 0 or adaptive or is_step(messages[messages.len - 1])) {
        return messages.len;
    }
    var index = messages.len - 1;
    while (index > 0 and messages[index].role != .assistant) index -= 1;
    return index;
}

/// Keep message indices for the transcript and omit old thinking in the request view.
pub fn strip_thinking(
    arena: Allocator,
    messages: []const Message,
    bare: usize,
) Allocator.Error![]const Message {
    assert(bare <= messages.len);
    const out = try arena.dupe(Message, messages);
    for (out[0..bare]) |*message| {
        if (message.role != .assistant) continue;
        const blocks = message.blocks;
        const trimmed = try arena.alloc(types.Block, blocks.len);
        var count: usize = 0;
        for (blocks) |block| switch (block) {
            .thinking, .redacted_thinking => {},
            .text,
            .skill_text,
            .tool_call,
            .tool_result,
            .image,
            .tool_addition,
            .tool_removal,
            .compaction,
            => {
                trimmed[count] = block;
                count += 1;
            },
        };
        message.blocks = trimmed[0..count];
    }
    return out;
}

/// Make the kept call rounds valid without changing the saved transcript.
pub fn pair_calls(arena: Allocator, messages: []const Message) Allocator.Error![]const Message {
    var out: std.ArrayList(Message) = try .initCapacity(arena, messages.len);
    var index: usize = 0;
    while (index < messages.len) : (index += 1) {
        const message = messages[index];
        if (message.role == .user) {
            try append_user_without_results(arena, &out, message);
            continue;
        }
        if (message.blocks.len == 0) continue;
        try out.append(arena, message);
        const following: ?Message = if (index + 1 < messages.len and
            messages[index + 1].role == .user) messages[index + 1] else null;
        const next = if (following) |user| user.blocks else &.{};
        var results: std.ArrayList(types.Block) = .empty;
        var cache_result = false;
        for (message.blocks) |block| {
            if (block != .tool_call) continue;
            const call = block.tool_call;
            const result = for (next) |part| {
                if (part != .tool_result) break missing_result(call.id);
                if (std.mem.eql(u8, part.tool_result.call_id, call.id)) {
                    cache_result = following.?.cache;
                    break part;
                }
            } else missing_result(call.id);
            try results.append(arena, result);
        }
        if (results.items.len > 0) {
            // If text follows the results in this message, it keeps the mark instead.
            for (next) |block| {
                if (block != .tool_result) {
                    cache_result = false;
                    break;
                }
            }
            try out.append(arena, .{ .role = .user, .blocks = results.items, .cache = cache_result });
        }
    }
    return out.items;
}

fn missing_result(id: []const u8) types.Block {
    return .{ .tool_result = .{
        .call_id = id,
        .parts = &.{.{ .text = "(no result: the call did not finish)" }},
        .is_error = true,
    } };
}

fn append_user_without_results(
    arena: Allocator,
    out: *std.ArrayList(Message),
    message: Message,
) Allocator.Error!void {
    var count: usize = 0;
    for (message.blocks) |block| if (block != .tool_result) {
        count += 1;
    };
    if (count == message.blocks.len) return out.append(arena, message);
    if (count == 0) return;
    const blocks = try arena.alloc(types.Block, count);
    var next: usize = 0;
    for (message.blocks) |block| {
        if (block == .tool_result) continue;
        blocks[next] = block;
        next += 1;
    }
    try out.append(arena, .{
        .role = .user,
        .blocks = blocks,
        .cache = message.cache,
        .mid_system = message.mid_system,
    });
}

/// The reference estimates model-visible content at four bytes per token, plus message cost.
pub fn tokens(messages: []const Message) i64 {
    var total: u64 = 0;
    for (messages) |message| total += message_tokens(message);
    return @intCast(total);
}

fn message_tokens(message: Message) u64 {
    var bytes: u64 = 0;
    var results: u64 = 0;
    var plain = message.blocks.len == 0;
    for (message.blocks) |block| switch (block) {
        .text => |value| {
            plain = true;
            bytes += value.len;
        },
        .skill_text => |skill| {
            plain = true;
            bytes += skill.text.len;
        },
        .thinking => |value| {
            bytes += value.text.len;
        },
        .redacted_thinking, .tool_removal => {},
        .tool_addition => |tool| {
            bytes += tool.name.len + tool.description.len + tool.schema.len;
        },
        .compaction => |comp| {
            bytes += comp.content.len + comp.signature.len / 4;
        },
        .image => {
            bytes += 6_000;
        },
        .tool_call => |call| {
            bytes += call.name.len + call.args_json.len + 20;
        },
        .tool_result => |result| {
            var size: u64 = 0;
            for (result.parts) |part| size += switch (part) {
                .text => |value| value.len,
                .image => 6_000,
            };
            results += @divFloor(size, 4) + 4;
        },
    };
    if (message.role == .assistant or plain or bytes > 0) results += @divFloor(bytes, 4) + 4;
    return results;
}

/// FNV-1a 64 of the rendered span.
pub fn fold_id(rendered: []const u8) u64 {
    return std.hash.Fnv1a_64.hash(rendered);
}

/// The fold id as text: "v" and the low 48 bits in 12 hex digits.
pub fn id_text(buffer: *[13]u8, id: u64) []const u8 {
    return std.mem.print(buffer, "v{x:0>12}", .{id & 0xffff_ffff_ffff}) catch unreachable;
}

const SPACE = " \t\r\n\x0b\x0c";
const Render = enum { full, summary, hook };

pub fn hook_text(arena: Allocator, messages: []const Message) Allocator.Error![]const u8 {
    var out: Writer.Allocating = .init(arena);
    render(&out.writer, messages, .hook) catch return error.OutOfMemory;
    return out.written();
}

fn write_cut(w: *Writer, text: []const u8) Writer.Error!void {
    if (text.len <= SUMMARY_RESULT_MAX) return w.writeAll(text);
    const half = @divExact(SUMMARY_RESULT_MAX, 2);
    const head = files.utf8_prefix(text, half);
    var tail = text.len - half;
    while (tail < text.len and text[tail] & 0xC0 == 0x80) tail += 1;
    try w.print("{s}\n[… {d} chars cut …]\n{s}", .{ head, tail - head.len, text[tail..] });
}

/// The id hashes the raw span, without result cuts or skill stubs.
pub fn span_id(arena: Allocator, span: []const Message) Allocator.Error!u64 {
    var out: Writer.Allocating = .init(arena);
    defer out.deinit();
    render(&out.writer, span, .full) catch return error.OutOfMemory;
    return fold_id(out.written());
}

fn render(w: *Writer, messages: []const Message, mode: Render) Writer.Error!void {
    var calls: []const types.Block = &.{};
    for (messages) |message| {
        if (message.role == .assistant) {
            calls = message.blocks;
            try w.writeAll("## assistant\n");
            for (message.blocks) |block| try render_block(w, block);
            continue;
        }
        var user_head = false;
        const legacy = if (mode == .summary) legacy_skill(message) else null;
        if (message.blocks.len == 0) try w.writeAll("## user\n");
        for (message.blocks, 0..) |block, index| {
            if (block == .tool_result) {
                user_head = false;
                try render_result(w, block.tool_result, calls, mode);
                continue;
            }
            if (mode == .summary and block == .skill_text) {
                try render_skill_stub(w, block.skill_text.provenance.name);
                user_head = false;
                continue;
            }
            if (legacy) |skill| {
                if (index == skill.block_index) {
                    try render_skill_stub(w, skill.name);
                    try w.writeAll("## user\n");
                    if (skill.request.len != 0) try w.print("{s}\n", .{skill.request});
                    user_head = true;
                    continue;
                }
            }
            if (!user_head) try w.writeAll("## user\n");
            user_head = true;
            try render_block(w, block);
        }
    }
}

fn render_block(w: *Writer, block: types.Block) Writer.Error!void {
    switch (block) {
        .text => |text| try w.print("{s}\n", .{text}),
        .skill_text => |skill| try w.print("{s}\n", .{skill.text}),
        .thinking, .redacted_thinking, .tool_addition, .tool_removal => {},
        .compaction => |comp| if (comp.content.len > 0) try w.writeAll(comp.content),
        .image => try w.writeAll("[image]\n"),
        .tool_call => |call| try w.print("→ {s} {s}\n", .{ call.name, call.args_json }),
        .tool_result => unreachable,
    }
}

fn render_result(
    w: *Writer,
    result: types.ToolResult,
    calls: []const types.Block,
    mode: Render,
) Writer.Error!void {
    const name = for (calls) |block| {
        if (block == .tool_call and std.mem.eql(u8, block.tool_call.id, result.call_id))
            break block.tool_call.name;
    } else "";
    try w.print("## result of {s}{s}\n", .{ name, if (result.is_error) " (error)" else "" });
    for (result.parts) |part| switch (part) {
        .text => |text| {
            if (mode == .full) try w.writeAll(text) else try write_cut(w, text);
            try w.writeByte('\n');
        },
        .image => try w.writeAll("[image]\n"),
    };
}

fn render_skill_stub(w: *Writer, name: []const u8) Writer.Error!void {
    try w.print("## user\n[skill {s} loaded]\n", .{name});
}

const LegacySkill = struct {
    name: []const u8,
    request: []const u8,
    instructions: []const u8,
    block_index: usize,
};

/// Old slash loads prefixed the request with a skill envelope in the first text block.
fn legacy_skill(message: Message) ?LegacySkill {
    if (message.role != .user) return null;
    for (message.blocks) |block| {
        if (block == .tool_result) return null;
    }
    for (message.blocks, 0..) |block, index| switch (block) {
        .text => |value| return legacy_envelope(value, index),
        .skill_text => return null,
        else => {},
    };
    return null;
}

fn legacy_envelope(value: []const u8, index: usize) ?LegacySkill {
    const head = "<skill name=\"";
    if (!std.mem.startsWith(u8, value, head)) return null;
    const fields = value[head.len..];
    const name, const tail = std.mem.cut(u8, fields, "\" location=\"") orelse return null;
    if (name.len == 0) return null;
    _, const body = std.mem.cut(u8, tail, "\">") orelse return null;
    _, const rest = std.mem.cut(u8, body, "\n</skill>") orelse return null;
    return .{
        .name = name,
        .request = std.mem.trim(u8, rest, SPACE),
        .instructions = value[0 .. value.len - rest.len],
        .block_index = index,
    };
}

/// Only the skill text from a folded user message may return to the provider.
pub fn retain_skills(
    arena: Allocator,
    carry: []const types.FoldSkill,
    span: []const Message,
    firsts: []const i64,
) Allocator.Error![]const types.FoldSkill {
    assert(firsts.len == 0 or firsts.len == span.len);
    var out: std.ArrayList(types.FoldSkill) = .empty;
    try out.appendSlice(arena, carry);
    for (span, 0..) |message, index| {
        if (message.role != .user) continue;
        const row = if (index < firsts.len) firsts[index] else std.math.maxInt(i64) - 1;
        if (legacy_skill(message)) |skill| {
            try out.append(arena, .{ .row = row, .block = .{ .skill_text = .{
                .text = skill.instructions,
                .provenance = .{ .name = skill.name, .action = .load },
            } } });
            continue;
        }
        for (message.blocks) |block| {
            if (block != .skill_text) continue;
            try out.append(arena, .{ .row = row, .block = block });
        }
    }
    return out.items;
}

fn standalone_skill_load(message: Message) ?[]const u8 {
    if (message.role != .user or message.blocks.len != 1) return null;
    const block = message.blocks[0];
    if (block != .skill_text or block.skill_text.provenance.action != .load) return null;
    return block.skill_text.provenance.name;
}

/// The most recent skill payload wins. Earlier user requests and attachments still go out.
pub fn skill_view_once(
    arena: Allocator,
    messages: []const Message,
) Allocator.Error![]const Message {
    for (messages) |message| {
        if (legacy_skill(message) != null or standalone_skill_load(message) != null) break;
    } else return messages;
    var seen: std.hash_map.String(void) = .empty;
    defer seen.deinit(arena);
    const out = try arena.dupe(Message, messages);
    var index = out.len;
    while (index > 0) {
        index -= 1;
        const message = out[index];
        if (standalone_skill_load(message)) |name| {
            const entry = try seen.getOrPut(arena, name);
            if (entry.found_existing) out[index].blocks = &.{};
            continue;
        }
        const skill = legacy_skill(message) orelse continue;
        const name = try seen.getOrPut(arena, skill.name);
        if (!name.found_existing) continue;
        const blocks = try arena.dupe(types.Block, message.blocks);
        blocks[skill.block_index] = .{ .text = skill.request };
        if (skill.request.len == 0) {
            @memmove(blocks[skill.block_index .. blocks.len - 1], blocks[skill.block_index + 1 ..]);
            out[index].blocks = blocks[0 .. blocks.len - 1];
        } else out[index].blocks = blocks;
    }
    var count: usize = 0;
    for (out, messages) |message, original| {
        if (message.blocks.len == 0 and original.blocks.len > 0) continue;
        out[count] = message;
        count += 1;
    }
    return out[0..count];
}

/// A summary by rules when the model gives no usable answer.
pub fn rule_summary(arena: Allocator, span: []const Message) Allocator.Error![]const u8 {
    var out: Writer.Allocating = .init(arena);
    write_rule_summary(arena, &out.writer, span) catch return error.OutOfMemory;
    return out.written();
}

fn write_rule_summary(
    arena: Allocator,
    out: *Writer,
    span: []const Message,
) (Allocator.Error || Writer.Error)!void {
    var asks: [6][]const u8 = undefined;
    var ask_count: usize = 0;
    var commands: [8][]const u8 = undefined;
    var command_count: usize = 0;
    var changed: std.array_hash_map.String(void) = .empty;
    var counts: std.array_hash_map.String(u32) = .empty;
    var failures: usize = 0;
    var answer: []const u8 = "";
    for (span) |message| {
        var joined: std.ArrayList(u8) = .empty;
        const legacy = legacy_skill(message);
        for (message.blocks, 0..) |block, index| switch (block) {
            .text => |value| {
                if (legacy) |skill| {
                    if (index == skill.block_index) {
                        try joined.appendSlice(arena, skill.request);
                        continue;
                    }
                }
                try joined.appendSlice(arena, value);
            },
            .skill_text => {},
            .tool_result => |result| if (result.is_error) {
                failures += 1;
            },
            .tool_call => |call| {
                const count = try counts.getOrPut(arena, call.name);
                if (!count.found_existing) count.value_ptr.* = 0;
                count.value_ptr.* += 1;
                const kind = std.meta.stringToEnum(enum { write, edit, bash }, call.name);
                switch (kind orelse continue) {
                    .write, .edit => {
                        const path = try tool_arg(arena, call.args_json, "path");
                        if (path.len > 0) try changed.put(arena, path, {});
                    },
                    .bash => if (command_count < commands.len) {
                        const command = try tool_arg(arena, call.args_json, "command");
                        commands[command_count] = try cut_first_line(arena, command, 80);
                        command_count += 1;
                    },
                }
            },
            .image, .thinking, .redacted_thinking, .tool_addition, .tool_removal, .compaction => {},
        };
        const value = std.mem.trim(u8, joined.items, SPACE);
        if (value.len == 0) continue;
        switch (message.role) {
            .user => {
                const first = try cut_first_line(arena, value, 160);
                if (first.len == 0) continue;
                asks[ask_count % asks.len] = first;
                ask_count += 1;
            },
            .assistant => answer = value,
        }
    }
    if (ask_count == 0) {
        try out.writeAll("- (the work of an earlier request, continued)\n");
    } else {
        try out.writeAll("- asked: ");
        const first = ask_count -| asks.len;
        for (first..ask_count) |index| {
            if (index != first) try out.writeAll("; ");
            try out.writeAll(asks[index % asks.len]);
        }
        try out.writeByte('\n');
    }
    if (counts.count() > 0) {
        try out.writeAll("- tools: ");
        for (counts.keys(), counts.values(), 0..) |name, count, index| {
            if (index != 0) try out.writeAll(", ");
            try out.print("{s} ×{d}", .{ name, count });
        }
        if (failures > 0) try out.print(" · {d} failed", .{failures});
        try out.writeByte('\n');
    }
    if (changed.count() > 0) {
        try out.print("- changed: {s}\n", .{try std.mem.join(arena, ", ", changed.keys())});
    }
    if (command_count > 0) {
        const text = try std.mem.join(arena, " · ", commands[0..command_count]);
        try out.print("- ran: {s}\n", .{text});
    }
    if (answer.len > 0) try out.print("- answered: {s}\n", .{try cut_rule(arena, answer, 600)});
}

fn cut_first_line(arena: Allocator, text: []const u8, limit: usize) Allocator.Error![]const u8 {
    const first = std.mem.findScalar(u8, text, '\n') orelse text.len;
    return cut_rule(arena, text[0..first], limit);
}

fn cut_rule(arena: Allocator, text: []const u8, limit: usize) Allocator.Error![]const u8 {
    if (text.len <= limit) return text;
    return std.mem.concat(arena, u8, &.{ files.utf8_prefix(text, limit), "…" });
}

fn tool_arg(arena: Allocator, json: []const u8, field: []const u8) Allocator.Error![]const u8 {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return "",
        };
    if (value != .object) return "";
    const item = value.object.get(field) orelse return "";
    return if (item == .string) item.string else "";
}

pub fn request_text(
    arena: Allocator,
    span: []const Message,
    previous: []const u8,
    before: []const u8,
    instructions: []const u8,
) Allocator.Error![]const u8 {
    var out: Writer.Allocating = .init(arena);
    write_request(&out.writer, span, previous, before, instructions) catch return error.OutOfMemory;
    return out.written();
}

fn write_request(
    w: *Writer,
    span: []const Message,
    previous: []const u8,
    before: []const u8,
    instructions: []const u8,
) Writer.Error!void {
    if (previous.len > 0) {
        try w.print("<previous-summary>\n{s}\n</previous-summary>\n\n", .{previous});
    }
    try w.writeAll("<conversation>\n");
    try render(w, span, .summary);
    try w.writeAll("</conversation>\n\n");
    try w.writeAll(texts.get(.system, .summary_prompt));
    if (before.len > 0) try w.print("\n\n{s}", .{before});
    if (instructions.len > 0) {
        try w.print("\n\nAdditional focus instructions:\n{s}", .{instructions});
    }
}

// The codemode digest. A fold note ends with the codemode work of the folded span: the scripts
// with the most nested calls and the harness errors that a later script fixed, so the agent after
// the fold reuses what worked and does not repeat a slip. Code builds it from the messages, not
// the summary call. The next fold cuts the block from the previous note (codemode_cut); its items
// fill only the slots that the new span leaves free.

pub const CODEMODE_HEAD = "[codemode] your scripts before this fold:";
/// The most bytes of the block.
pub const CODEMODE_MAX: usize = 1024;
/// The scripts kept.
pub const CODEMODE_SCRIPTS: usize = 3;
/// The most bytes of a script, cut on whole lines.
pub const CODEMODE_SCRIPT_MAX: usize = 300;
/// A script with fewer nested calls is not kept.
pub const CODEMODE_MIN_CALLS: u32 = 3;
/// The errors kept.
pub const CODEMODE_ERRORS: usize = 3;
/// The most bytes of an error line.
pub const CODEMODE_ERROR_MAX: usize = 200;

/// A script's line; its code follows, each line indented by SCRIPT_INDENT.
const SCRIPT_ITEM = "- {d} calls:";
const SCRIPT_INDENT = "  ";
const ERROR_ITEM = "- fixed: ";
const CUT_MARK = "…";

/// The errors of the harness itself (a script's slip), not the project's build or test failures.
const HARNESS_ERRORS = [_][]const u8{
    "unknown field",
    "missing required field",
    "; fields: ",
    "attempt to call a nil value",
    "bad regex",
    "no such column",
};

pub const Script = struct {
    calls: u32,
    /// Cut to CODEMODE_SCRIPT_MAX.
    code: []const u8,
};

pub const Digest = struct {
    scripts: []const Script = &.{},
    errors: []const []const u8 = &.{},
};

/// The digest block of `span`, with the items of `prev` in the slots that the span leaves free.
/// "" when there is none.
pub fn codemode_digest(
    arena: Allocator,
    span: []const Message,
    prev: Digest,
) Allocator.Error![]const u8 {
    var scripts: std.ArrayList(Script) = .empty;
    var errors: std.ArrayList([]const u8) = .empty;
    // The errors that no working script followed yet.
    var pending: std.ArrayList([]const u8) = .empty;
    for (span, 0..) |message, index| {
        if (message.role != .assistant) continue;
        for (message.blocks) |block| {
            if (block != .tool_call or !std.mem.eql(u8, block.tool_call.name, CODEMODE_NAME))
                continue;
            const result = result_of(span[index + 1 ..], block.tool_call.id) orelse continue;
            if (result.is_error) {
                const failure = try harness_error(arena, result);
                if (failure.len > 0 and !has(pending.items, failure) and
                    !has(errors.items, failure))
                    try pending.append(arena, failure);
                continue;
            }
            for (pending.items) |failure|
                if (!has(errors.items, failure)) try errors.append(arena, failure);
            pending.clearRetainingCapacity();
            const count = result.script_calls;
            if (count < CODEMODE_MIN_CALLS) continue;
            const code = code_of(arena, block.tool_call.args_json);
            if (walks_list(code)) continue;
            try scripts.append(arena, .{ .calls = count, .code = try script_cut(arena, code) });
        }
    }
    // The most calls first; equal ones in span order (insertion sort is stable).
    std.sort.insertion(Script, scripts.items, {}, more_calls);
    scripts.shrinkRetainingCapacity(@min(scripts.items.len, CODEMODE_SCRIPTS));
    errors.shrinkRetainingCapacity(@min(errors.items.len, CODEMODE_ERRORS));
    for (prev.scripts) |script| {
        if (scripts.items.len >= CODEMODE_SCRIPTS or script.code.len == 0) continue;
        if (walks_list(script.code)) continue;
        const dup = for (scripts.items) |kept| {
            if (std.mem.eql(u8, kept.code, script.code)) break true;
        } else false;
        if (!dup) try scripts.append(arena, script);
    }
    for (prev.errors) |failure| {
        if (errors.items.len < CODEMODE_ERRORS and !has(errors.items, failure))
            try errors.append(arena, failure);
    }
    // Under the cap: the errors (short) first, then the scripts in order of calls.
    var left = CODEMODE_MAX - CODEMODE_HEAD.len;
    var error_lines: std.ArrayList([]const u8) = .empty;
    for (errors.items) |failure| {
        const line = try std.mem.concat(arena, u8, &.{ "\n", ERROR_ITEM, failure });
        if (line.len > left) continue;
        left -= line.len;
        try error_lines.append(arena, line);
    }
    var script_items: std.ArrayList([]const u8) = .empty;
    for (scripts.items) |script| {
        var item: std.ArrayList(u8) = .empty;
        try item.print(arena, "\n" ++ SCRIPT_ITEM, .{script.calls});
        var lines = std.mem.splitScalar(u8, script.code, '\n');
        while (lines.next()) |line| try item.print(arena, "\n" ++ SCRIPT_INDENT ++ "{s}", .{line});
        if (item.items.len > left) continue;
        left -= item.items.len;
        try script_items.append(arena, item.items);
    }
    if (error_lines.items.len == 0 and script_items.items.len == 0) return "";
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, CODEMODE_HEAD);
    for (script_items.items) |item| try out.appendSlice(arena, item);
    for (error_lines.items) |line| try out.appendSlice(arena, line);
    return out.items;
}

pub const Cut = struct {
    rest: []const u8,
    prev: Digest,
};

const ANCHOR_LINE = "Task (verbatim): ";

/// A note may carry old skill reload advice. The skill messages decide what is loaded.
pub fn skill_lines_cut(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const head = "skill ";
    const middle = " was loaded; reload it with skill{load=\"";
    const tail = "\"} if needed";
    var output: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, SPACE);
        if (std.mem.startsWith(u8, trimmed, head) and std.mem.endsWith(u8, trimmed, tail)) {
            if (std.mem.find(u8, trimmed, middle)) |at| {
                if (at > head.len) continue;
            }
        }
        if (output.items.len > 0) try output.append(arena, '\n');
        try output.appendSlice(arena, line);
    }
    return std.mem.trim(u8, output.items, SPACE);
}

pub const LEDGER_HEAD = "Open user requests (verbatim, from the project db):";
pub const PLAN_HEAD =
    "Active plan (from planner.db, complete or resolve all open steps before finishing):";
pub const ACCESS_HEAD = "<access_control>";
pub const ACCESS_END = "</access_control>";
pub const SKILLS_HEAD = "<active_skills>";
pub const SKILLS_END = "</active_skills>";
pub const RUNTIME_HEAD = "<runtime_state>";
pub const RUNTIME_END = "</runtime_state>";
pub const TOUCHED_HEAD = "Files touched before fold:";
pub const SESSION_GOAL_MAX: usize = 2048;
/// Removes a prior host-written ledger block (from `LEDGER_HEAD` to the next blank line or end)
/// so a subsequent fold replaces it with fresh rows from the database.
pub fn ledger_cut(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    return section_cut(arena, text, LEDGER_HEAD);
}

/// Removes a prior host-written active plan block (from `PLAN_HEAD` to the next blank line or end)
/// so a subsequent fold replaces it with the live plan state from `planner.db`.
pub fn plan_cut(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    return section_cut(arena, text, PLAN_HEAD);
}

/// Removes a prior `Files touched before fold:` block so a subsequent fold replaces it cleanly.
pub fn touched_cut(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    return section_cut(arena, text, TOUCHED_HEAD);
}

/// Removes a prior `<access_control>...</access_control>` block so a subsequent fold replaces it
/// with the live TOON access summary (or omits it cleanly when both policy and sandbox are off).
pub fn access_cut(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    return tag_block_cut(arena, text, ACCESS_HEAD, ACCESS_END);
}

/// Removes a prior `<active_skills>...</active_skills>` block so a subsequent CLI backend fold
/// replaces it with currently active skills (or omits it cleanly when none are active).
pub fn skills_cut(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    return tag_block_cut(arena, text, SKILLS_HEAD, SKILLS_END);
}

/// Removes a prior `<runtime_state>...</runtime_state>` block so a subsequent fold replaces it
/// with the live workspace runtime snapshot (or omits it cleanly when empty).
pub fn runtime_state_cut(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    return tag_block_cut(arena, text, RUNTIME_HEAD, RUNTIME_END);
}

fn tag_block_cut(
    arena: Allocator,
    text: []const u8,
    open_tag: []const u8,
    close_tag: []const u8,
) Allocator.Error![]const u8 {
    const start = std.mem.find(u8, text, open_tag) orelse return text;
    const after = text[start + open_tag.len ..];
    const tail = if (std.mem.find(u8, after, close_tag)) |end|
        after[end + close_tag.len ..]
    else if (std.mem.find(u8, after, "\n\n")) |end|
        after[end..]
    else
        "";
    const head = std.mem.trimEnd(u8, text[0..start], " \t\r\n");
    const rest = std.mem.trimStart(u8, tail, " \t\r\n");
    if (head.len == 0) return rest;
    if (rest.len == 0) return head;
    return std.mem.concat(arena, u8, &.{ head, "\n\n", rest });
}
fn section_cut(
    arena: Allocator,
    text: []const u8,
    head_marker: []const u8,
) Allocator.Error![]const u8 {
    const at = std.mem.find(u8, text, head_marker) orelse return text;
    const after = text[at + head_marker.len ..];
    const tail = if (std.mem.find(u8, after, "\n\n")) |end| after[end..] else "";
    const head = std.mem.trimEnd(u8, text[0..at], " \t\r\n");
    const rest = std.mem.trimStart(u8, tail, " \t\r\n");
    if (head.len == 0) return rest;
    if (rest.len == 0) return head;
    return std.mem.concat(arena, u8, &.{ head, "\n\n", rest });
}

/// Extracts a verbatim session goal anchor from `messages` when no explicit focus anchor is set:
/// prefers an existing `ANCHOR_LINE` from a prior fold note (preserving the original goal across
/// repeated folds), otherwise falls back to the first non-summary user message text.
pub fn session_goal_from_messages(
    arena: Allocator,
    messages: []const Message,
) Allocator.Error![]const u8 {
    for (messages) |message| {
        if (message.role != .user) continue;
        for (message.blocks) |block| {
            if (block != .text) continue;
            const raw = std.mem.trim(u8, block.text, SPACE);
            if (raw.len == 0) continue;
            if (std.mem.startsWith(u8, raw, note_prefix())) {
                const after_prefix = raw[note_prefix().len..];
                if (std.mem.startsWith(u8, after_prefix, ANCHOR_LINE)) {
                    const carried = extract_carried_anchor(after_prefix[ANCHOR_LINE.len..]);
                    if (carried.len > 0) return clip_text_to_cap(arena, carried, SESSION_GOAL_MAX);
                }
                continue;
            }
            if (std.mem.startsWith(u8, raw, "[ymir ")) continue;
            const user_text = strip_leading_skill_tags(raw);
            if (user_text.len == 0) continue;
            var out: std.ArrayList(u8) = .empty;
            var lines = std.mem.splitScalar(u8, user_text, '\n');
            while (lines.next()) |line| {
                const trimmed = std.mem.trim(u8, line, " \t\r");
                if (trimmed.len == 0) continue;
                if (out.items.len > 0) try out.append(arena, '\n');
                try out.appendSlice(arena, trimmed);
                if (out.items.len >= SESSION_GOAL_MAX) break;
            }
            if (out.items.len > 0) return clip_text_to_cap(arena, out.items, SESSION_GOAL_MAX);
        }
    }
    return "";
}

/// Strips any leading `<skill ...>...</skill>` blocks injected ahead of a user prompt.
pub fn strip_leading_skill_tags(text: []const u8) []const u8 {
    var rest = std.mem.trim(u8, text, SPACE);
    while (std.mem.startsWith(u8, rest, "<skill ")) {
        const close = std.mem.find(u8, rest, "</skill>") orelse return "";
        rest = std.mem.trim(u8, rest[close + "</skill>".len ..], SPACE);
    }
    return rest;
}

/// Extracts the verbatim goal text following `Task (verbatim): `, stopping at the earliest
/// section boundary so subsequent folds never absorb summary body or host blocks.
pub fn extract_carried_anchor(after_anchor: []const u8) []const u8 {
    var end = after_anchor.len;
    const markers = [_][]const u8{
        "\n\n",
        "\n## ",
        "\n" ++ ACCESS_HEAD,
        "\n" ++ SKILLS_HEAD,
        "\n" ++ RUNTIME_HEAD,
        "\n" ++ PLAN_HEAD,
        "\n" ++ LEDGER_HEAD,
        "\n" ++ TOUCHED_HEAD,
    };
    for (markers) |marker| {
        if (std.mem.find(u8, after_anchor[0..end], marker)) |idx| {
            if (idx < end) end = idx;
        }
    }
    return std.mem.trim(u8, after_anchor[0..end], SPACE);
}

pub const Note = struct {
    body: []const u8,
    anchor: []const u8 = "",
    access: []const u8 = "",
    plan: []const u8 = "",
    ledger: []const u8 = "",
    runtime_state: []const u8 = "",
    scout: []const u8 = "",
    outline: []const u8 = "",
    digest: []const u8 = "",
    regions: []const u8 = "",
    before: []const u8 = "",
};
/// Returns the largest index `<= limit` on a UTF-8 codepoint boundary.
pub fn utf8_floor(s: []const u8, limit: usize) usize {
    if (limit >= s.len) return s.len;
    var i = limit;
    while (i > 0 and (s[i] & 0xC0) == 0x80) : (i -= 1) {}
    return i;
}

/// Returns the smallest index `>= start` on a UTF-8 codepoint boundary.
pub fn utf8_ceil(s: []const u8, start: usize) usize {
    var i = @min(start, s.len);
    while (i < s.len and (s[i] & 0xC0) == 0x80) : (i += 1) {}
    return i;
}

/// Clips `text` to strictly at most `max_bytes` on UTF-8 boundaries, preserving head and tail.
pub fn clip_text_to_cap(arena: Allocator, text: []const u8, max_bytes: usize) Allocator.Error![]u8 {
    if (text.len <= max_bytes) return arena.dupe(u8, text);
    if (max_bytes == 0) return arena.dupe(u8, "");
    if (max_bytes <= TRUNC_MARKER.len + 2) {
        const end = utf8_floor(text, max_bytes);
        if (end > 0) return arena.dupe(u8, text[0..end]);
        return arena.dupe(u8, text[0..@min(text.len, max_bytes)]);
    }
    const avail = max_bytes - TRUNC_MARKER.len;
    const head_max = avail / 2;
    const tail_max = avail - head_max;
    const head_end = utf8_floor(text, head_max);
    const tail_start = utf8_ceil(text, text.len - tail_max);
    if (head_end >= tail_start) {
        const end = utf8_floor(text, max_bytes);
        return arena.dupe(u8, text[0..end]);
    }
    return std.fmt.allocPrint(
        arena,
        "{s}{s}{s}",
        .{ text[0..head_end], TRUNC_MARKER, text[tail_start..] },
    );
}

fn render_note_raw(arena: Allocator, note: Note) Allocator.Error![]const u8 {
    var body: std.ArrayList(u8) = .empty;
    try body.appendSlice(arena, note.body);
    const sections = [_][]const u8{
        note.access,
        note.plan,
        note.ledger,
        note.runtime_state,
        note.scout,
        note.outline,
        note.digest,
        note.regions,
        note.before,
    };
    for (sections) |section| {
        if (section.len == 0) continue;
        try body.appendSlice(arena, "\n\n");
        try body.appendSlice(arena, section);
    }
    if (note.anchor.len == 0) {
        return std.mem.concat(arena, u8, &.{ note_prefix(), body.items });
    }
    var output: std.ArrayList(u8) = .empty;
    try output.appendSlice(arena, note_prefix());
    try output.appendSlice(arena, ANCHOR_LINE);
    try output.appendSlice(arena, note.anchor);
    if (body.items.len > 0) {
        var wrote_sep = false;
        var lines = std.mem.splitScalar(u8, body.items, '\n');
        while (lines.next()) |line| {
            if (line.len == 0 and lines.index == null) break;
            if (std.mem.startsWith(u8, std.mem.trim(u8, line, SPACE), ANCHOR_LINE)) continue;
            if (!wrote_sep) {
                try output.appendSlice(arena, "\n\n");
                try output.appendSlice(arena, line);
                wrote_sep = true;
            } else {
                try output.print(arena, "\n{s}", .{line});
            }
        }
    }
    return output.items;
}

pub fn note_text(arena: Allocator, note: Note) Allocator.Error![]const u8 {
    return note_text_capped(arena, note, NOTE_MAX_BYTES);
}

/// Renders `note` bounded strictly to `max_bytes`, dropping lower-priority trailing auxiliary
/// sections (`before`, `regions`, `digest`, `outline`, `scout`) before clipping `body`.
pub fn note_text_capped(
    arena: Allocator,
    note: Note,
    max_bytes: usize,
) Allocator.Error![]const u8 {
    const full = try render_note_raw(arena, note);
    if (full.len <= max_bytes) return full;

    var trimmed = note;
    if (trimmed.before.len > 0) {
        trimmed.before = "";
        const candidate = try render_note_raw(arena, trimmed);
        if (candidate.len <= max_bytes) return candidate;
    }
    if (trimmed.regions.len > 0) {
        trimmed.regions = "";
        const candidate = try render_note_raw(arena, trimmed);
        if (candidate.len <= max_bytes) return candidate;
    }
    if (trimmed.digest.len > 0) {
        trimmed.digest = "";
        const candidate = try render_note_raw(arena, trimmed);
        if (candidate.len <= max_bytes) return candidate;
    }
    if (trimmed.outline.len > 0) {
        trimmed.outline = "";
        const candidate = try render_note_raw(arena, trimmed);
        if (candidate.len <= max_bytes) return candidate;
    }
    if (trimmed.scout.len > 0) {
        trimmed.scout = "";
        const candidate = try render_note_raw(arena, trimmed);
        if (candidate.len <= max_bytes) return candidate;
    }
    // Core note (`NOTE_PREFIX`, `anchor`, `body`, `access`, `plan`, `ledger`, `runtime_state`)
    // exceeds cap.
    const core_with_runtime = (try render_note_raw(arena, .{
        .body = "X",
        .anchor = trimmed.anchor,
        .access = trimmed.access,
        .plan = trimmed.plan,
        .ledger = trimmed.ledger,
        .runtime_state = trimmed.runtime_state,
    })).len - 1;
    if (core_with_runtime < max_bytes) {
        const clipped_body = try clip_text_to_cap(
            arena,
            trimmed.body,
            max_bytes - core_with_runtime,
        );
        return render_note_raw(arena, .{
            .body = clipped_body,
            .anchor = trimmed.anchor,
            .access = trimmed.access,
            .plan = trimmed.plan,
            .ledger = trimmed.ledger,
            .runtime_state = trimmed.runtime_state,
        });
    }

    if (trimmed.runtime_state.len > 0) {
        trimmed.runtime_state = "";
        const candidate = try render_note_raw(arena, trimmed);
        if (candidate.len <= max_bytes) return candidate;
    }

    const core_overhead = (try render_note_raw(arena, .{
        .body = "X",
        .anchor = trimmed.anchor,
        .access = trimmed.access,
        .plan = trimmed.plan,
        .ledger = trimmed.ledger,
    })).len - 1;
    if (core_overhead < max_bytes) {
        const clipped_body = try clip_text_to_cap(arena, trimmed.body, max_bytes - core_overhead);
        return render_note_raw(arena, .{
            .body = clipped_body,
            .anchor = trimmed.anchor,
            .access = trimmed.access,
            .plan = trimmed.plan,
            .ledger = trimmed.ledger,
        });
    }

    // Extreme case: `NOTE_PREFIX` + `anchor` + `access` + `plan` + `ledger` reached cap.
    const anchor_plan_overhead = (try render_note_raw(arena, .{
        .body = "X",
        .anchor = trimmed.anchor,
        .access = trimmed.access,
        .plan = trimmed.plan,
    })).len - 1;
    if (anchor_plan_overhead < max_bytes) {
        const rem = max_bytes - anchor_plan_overhead;
        const body_keep: usize = if (trimmed.body.len == 0)
            0
        else
            @min(trimmed.body.len, @max(@min(rem / 4, 1024), 1));
        const clipped_body = try clip_text_to_cap(arena, trimmed.body, body_keep);
        const rem_ledger = rem -| clipped_body.len;
        const clipped_ledger = if (trimmed.ledger.len > 0 and rem_ledger > 2)
            try clip_text_to_cap(arena, trimmed.ledger, rem_ledger - 2)
        else
            "";
        return render_note_raw(arena, .{
            .body = clipped_body,
            .anchor = trimmed.anchor,
            .access = trimmed.access,
            .plan = trimmed.plan,
            .ledger = clipped_ledger,
        });
    }

    const anchor_overhead = (try render_note_raw(arena, .{
        .body = "X",
        .anchor = trimmed.anchor,
        .access = trimmed.access,
    })).len - 1;
    if (anchor_overhead < max_bytes) {
        const rem = max_bytes - anchor_overhead;
        const body_keep: usize = if (trimmed.body.len == 0)
            0
        else
            @min(trimmed.body.len, @max(@min(rem / 4, 1024), 1));
        const clipped_body = try clip_text_to_cap(arena, trimmed.body, body_keep);
        const rem_plan = rem -| clipped_body.len;
        const clipped_plan = if (trimmed.plan.len > 0 and rem_plan > 2)
            try clip_text_to_cap(arena, trimmed.plan, rem_plan - 2)
        else
            "";
        return render_note_raw(arena, .{
            .body = clipped_body,
            .anchor = trimmed.anchor,
            .access = trimmed.access,
            .plan = clipped_plan,
        });
    }

    const fallback = try render_note_raw(arena, trimmed);
    return clip_text_to_cap(arena, fallback, max_bytes);
}

/// `text` without the digest block (from its head to the first empty line or the end), trimmed,
/// and the block's items.
pub fn codemode_cut(arena: Allocator, text: []const u8) Allocator.Error!Cut {
    const at = std.mem.find(u8, text, CODEMODE_HEAD) orelse return .{ .rest = text, .prev = .{} };
    var block = text[at + CODEMODE_HEAD.len ..];
    const end = std.mem.find(u8, block, "\n\n");
    const tail = if (end) |e| block[e..] else "";
    if (end) |e| block = block[0..e];
    var scripts: std.ArrayList(Script) = .empty;
    var errors: std.ArrayList([]const u8) = .empty;
    var code: std.ArrayList(u8) = .empty;
    var current: ?usize = null;
    var lines = std.mem.splitScalar(u8, block, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, SCRIPT_INDENT) and current != null) {
            if (code.items.len > 0) try code.append(arena, '\n');
            try code.appendSlice(arena, line[SCRIPT_INDENT.len..]);
        } else if (std.mem.startsWith(u8, line, ERROR_ITEM)) {
            try flush_code(arena, scripts.items, current, &code);
            current = null;
            try errors.append(arena, line[ERROR_ITEM.len..]);
        } else if (std.mem.startsWith(u8, line, "- ")) {
            try flush_code(arena, scripts.items, current, &code);
            var fields = std.mem.tokenizeAny(u8, line, " \t");
            _ = fields.next();
            const count = std.fmt.parseInt(u32, fields.next() orelse "", 10) catch 0;
            try scripts.append(arena, .{ .calls = count, .code = "" });
            current = scripts.items.len - 1;
        }
    }
    if (current) |index| assert(index < scripts.items.len);
    try flush_code(arena, scripts.items, current, &code);
    const head = std.mem.trimEnd(u8, text[0..at], " \t\r\n");
    const rest = std.mem.trim(u8, try std.mem.concat(arena, u8, &.{ head, tail }), " \t\r\n");
    return .{ .rest = rest, .prev = .{ .scripts = scripts.items, .errors = errors.items } };
}

fn flush_code(
    arena: Allocator,
    scripts: []Script,
    current: ?usize,
    code: *std.ArrayList(u8),
) Allocator.Error!void {
    if (current) |index| scripts[index].code = try arena.dupe(u8, code.items);
    code.clearRetainingCapacity();
}

fn more_calls(_: void, a: Script, b: Script) bool {
    return a.calls > b.calls;
}

fn has(items: []const []const u8, text: []const u8) bool {
    for (items) |item| if (std.mem.eql(u8, item, text)) return true;
    return false;
}

/// The result of call `id` in the messages after its call, up to the next prompt.
fn result_of(after: []const Message, id: []const u8) ?types.ToolResult {
    for (after) |message| {
        var results = false;
        for (message.blocks) |block| {
            if (block != .tool_result) continue;
            results = true;
            if (std.mem.eql(u8, block.tool_result.call_id, id)) return block.tool_result;
        }
        if (message.role == .user and !results) return null;
    }
    return null;
}

/// The script's code: the `code` argument, "" when the arguments do not parse.
fn code_of(arena: Allocator, args_json: []const u8) []const u8 {
    const Args = struct { code: []const u8 = "" };
    const args = std.json.parseFromSliceLeaky(
        Args,
        arena,
        args_json,
        .{ .ignore_unknown_fields = true },
    ) catch return "";
    return args.code;
}

/// The first line of a codemode error when the harness raised it (HARNESS_ERRORS), without its
/// location; else "".
fn harness_error(arena: Allocator, result: types.ToolResult) Allocator.Error![]const u8 {
    var joined: std.ArrayList(u8) = .empty;
    for (result.parts) |part| if (part == .text) try joined.appendSlice(arena, part.text);
    const text = joined.items;
    var body: []const u8 = "";
    for ([_][]const u8{ "[script error]\n", "[tool error: " }) |head| {
        const at = std.mem.find(u8, text, head) orelse continue;
        body = text[at + head.len ..];
        // A command's own failure.
        if (std.mem.startsWith(u8, body, "bash]")) return "";
        if (head[1] == 't') {
            const newline = std.mem.findScalar(u8, body, '\n');
            body = if (newline) |n| body[n + 1 ..] else "";
        }
        break;
    }
    if (std.mem.findScalar(u8, body, '\n')) |n| body = body[0..n];
    // [string "codemode"]:12: msg
    if (std.mem.startsWith(u8, body, "[string \"")) {
        if (std.mem.find(u8, body, "\"]:")) |q| {
            const after = body[q + 3 ..];
            var digits: usize = 0;
            while (digits < after.len and std.ascii.isDigit(after[digits])) digits += 1;
            if (std.mem.startsWith(u8, after[digits..], ": ")) body = after[digits + 2 ..];
        }
    }
    body = std.mem.trim(u8, body, " \t\r\n");
    for (HARNESS_ERRORS) |key| {
        if (std.mem.find(u8, body, key) != null) return files.utf8_prefix(body, CODEMODE_ERROR_MAX);
    }
    return "";
}

/// Whether `code` walks a list or a table with a loop. The digest leaves such a script out: the
/// agent after the fold copies the form of these scripts, and the form to copy is `xs:map(fn)`.
fn walks_list(code: []const u8) bool {
    for ([_][]const u8{ " in ipairs", " in pairs", " in next," }) |iterator| {
        if (std.mem.find(u8, code, iterator) != null) return true;
    }
    return false;
}
/// `code` without empty lines, cut to CODEMODE_SCRIPT_MAX bytes on whole lines, with a CUT_MARK
/// line when cut. A first line over the cap is cut itself.
fn script_cut(arena: Allocator, code: []const u8) Allocator.Error![]const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var iterator = std.mem.splitScalar(u8, std.mem.trim(u8, code, " \t\r\n"), '\n');
    while (iterator.next()) |line| {
        if (std.mem.trim(u8, line, " \t\r").len == 0) continue;
        try lines.append(arena, std.mem.trimEnd(u8, line, " \t\r"));
    }
    const whole = try std.mem.join(arena, "\n", lines.items);
    if (whole.len <= CODEMODE_SCRIPT_MAX) return whole;
    const room = CODEMODE_SCRIPT_MAX - CUT_MARK.len - 1;
    var out: std.ArrayList(u8) = .empty;
    for (lines.items) |line| {
        if (out.items.len + line.len + 1 > room) {
            if (out.items.len == 0)
                try out.print(arena, "{s}\n", .{files.utf8_prefix(line, room - 1)});
            break;
        }
        try out.print(arena, "{s}\n", .{line});
    }
    assert(out.items.len <= room);
    try out.appendSlice(arena, CUT_MARK);
    assert(out.items.len <= CODEMODE_SCRIPT_MAX);
    return out.items;
}

const testing = std.testing;

test "agent fold: trigger, kept step, id and the head and tail cut" {
    try testing.expectEqual(AT_DEFAULT_MAX, trigger(1_000_000, 0));
    try testing.expectEqual(@as(u64, 170_000), trigger(200_000, 0));
    try testing.expectEqual(0, trigger(0, 0));
    try testing.expectEqual(48_000, trigger(64_000, 0));
    try testing.expectEqual(4_000, trigger(8_000, 0));
    // A set `at` replaces the default, also past AT_DEFAULT_MAX, and stays under the share.
    try testing.expectEqual(@as(u64, 24_000), trigger(200_000, 24_000));
    try testing.expectEqual(@as(u64, 500_000), trigger(1_000_000, 500_000));
    try testing.expectEqual(@as(u64, 170_000), trigger(200_000, 900_000));
    try testing.expectEqual(@as(u64, 24_000), trigger(0, 24_000));
    try testing.expectEqual(48_000, trigger(64_000, 60_000));

    const call = [_]types.Block{
        .{ .tool_call = .{ .id = "c1", .name = "bash", .args_json = "{}" } },
    };
    const messages = [_]Message{
        .{ .role = .user, .blocks = &.{.{ .text = "go" }} },
        .{ .role = .assistant, .blocks = &.{.{ .text = "a" }} },
        .{ .role = .assistant, .blocks = &call },
        .{ .role = .user, .blocks = &.{.{ .text = "r" }} },
    };
    try testing.expectEqual(3, keep_from(&messages, 0, 1, false));
    try testing.expectEqual(0, keep_from(messages[0..1], 0, 1, false));
    try testing.expectEqual(0, keep_from(&messages, 0, 100, false));
    try testing.expectEqual(3, keep_from(&messages, 0, 100, true));

    // FNV-1a 64 of "a" is af63dc4c8601ec8c.
    try testing.expectEqual(@as(u64, 0xaf63dc4c8601ec8c), fold_id("a"));
    var id_buffer: [13]u8 = undefined;
    try testing.expectEqualStrings("vdc4c8601ec8c", id_text(&id_buffer, fold_id("a")));

    var big: [5_000]u8 = undefined;
    @memset(&big, 'x');
    big[0] = 'H';
    big[big.len - 1] = 'T';
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try write_cut(&out.writer, &big);
    const cut = out.written();
    try testing.expect(cut[0] == 'H' and cut[cut.len - 1] == 'T');
    try testing.expect(std.mem.find(u8, cut, "[… 3000 chars cut …]") != null);
    try testing.expectEqual(@as(usize, 2_000 + "\n[… 3000 chars cut …]\n".len), cut.len);
}

const UNKNOWN = "[script error]\n[string \"codemode\"]:1: tests: unknown field verbose; fields: " ++
    "packages, names, seconds\nhint: x";

/// A span of codemode calls and their results.
const Span = struct {
    arena: Allocator,
    messages: std.ArrayList(Message) = .empty,

    fn add(
        span: *Span,
        id: []const u8,
        code: []const u8,
        count: u32,
        failed: bool,
        out: []const u8,
    ) !void {
        const call = try span.arena.alloc(types.Block, 1);
        call[0] = .{ .tool_call = .{
            .id = id,
            .name = CODEMODE_NAME,
            .args_json = try std.json.Stringify.valueAlloc(span.arena, .{ .code = code }, .{}),
        } };
        const parts = try span.arena.alloc(types.ResultPart, 1);
        parts[0] = .{ .text = out };
        const result = try span.arena.alloc(types.Block, 1);
        result[0] = .{ .tool_result = .{
            .call_id = id,
            .parts = parts,
            .is_error = failed,
            .script_calls = count,
        } };
        try span.messages.append(span.arena, .{ .role = .assistant, .blocks = call });
        try span.messages.append(span.arena, .{ .role = .user, .blocks = result });
    }
};

test "agent fold: the digest keeps scripts with the most calls and fixed harness errors" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var span: Span = .{ .arena = arena };
    var long: std.ArrayList(u8) = .empty;
    for (0..40) |index| try long.print(arena, "text(read{{path=\"f{d}\"}})\n", .{index});
    try span.add("c1", "a()\nb()", 5, false, "ok");
    try span.add("c2", "one()", 1, false, "ok");
    try span.add("c3", "tests{packages={'p'}, verbose=true}", 0, true, UNKNOWN);
    try span.add("c4", "tests{packages={'p'}, verbose=1}", 0, true, UNKNOWN);
    try span.add(
        "c5",
        "run{cmd='make'}",
        1,
        true,
        "[tool error: bash]\nFAIL: no such column; fields: x\n[exit 1 · 3 ms]",
    );
    try span.add("c6", "x()\n\n\ny()", 8, false, "ok");
    try span.add("c7", long.items, 4, false, "ok");
    try span.add("c8", "c()", 3, false, "ok");
    try span.add(
        "c9",
        "grep{x=1}",
        0,
        true,
        "[script error]\n[string \"codemode\"]:1: attempt to call a nil value (global 'grep')",
    );
    const got = try codemode_digest(arena, span.messages.items, .{});
    try testing.expect(got.len <= CODEMODE_MAX);
    // The most calls first; empty lines go.
    try testing.expect(std.mem.startsWith(u8, got, CODEMODE_HEAD ++ "\n- 8 calls:\n  x()\n  " ++
        "y()\n- 5 calls:\n  a()\n  b()\n- 4 calls:\n  text(read{path=\"f0\"})\n"));
    // A slip fixed by a later script, once.
    try testing.expect(std.mem.endsWith(
        u8,
        got,
        "\n  …\n- fixed: tests: unknown field verbose; fields: packages, names, seconds",
    ));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, got, "- fixed: "));
    // The 4th script, a script under 3 calls, a slip not fixed and a command's failure stay out.
    for ([_][]const u8{ "c()", "one()", "grep", "no such column" }) |gone|
        try testing.expect(std.mem.find(u8, got, gone) == null);
    // The long script: whole lines, under its cap.
    const start = std.mem.find(u8, got, "- 4 calls:\n").? + "- 4 calls:\n".len;
    const long_item = got[start..std.mem.find(u8, got, "- fixed").?];
    try testing.expect(long_item.len <= CODEMODE_SCRIPT_MAX + 40);
    try testing.expectEqual(
        std.mem.count(u8, long_item, "\n") - 1,
        std.mem.count(u8, long_item, "})\n"),
    );

    // Nothing to keep: no block, no head.
    try testing.expectEqualStrings("", try codemode_digest(arena, &.{}, .{}));
    try testing.expectEqualStrings(
        "",
        try codemode_digest(arena, span.messages.items[2..10], .{}),
    );

    // The cut: the text around it and the items back; a block from them alone is the same.
    const cut = try codemode_cut(
        arena,
        try std.mem.concat(arena, u8, &.{ "before\n\n", got, "\n\nafter" }),
    );
    try testing.expectEqualStrings("before\n\nafter", cut.rest);
    try testing.expectEqual(@as(usize, 3), cut.prev.scripts.len);
    try testing.expectEqual(@as(usize, 1), cut.prev.errors.len);
    try testing.expectEqualStrings(got, try codemode_digest(arena, &.{}, cut.prev));
    try testing.expectEqualStrings(
        "no block here",
        (try codemode_cut(arena, "no block here")).rest,
    );

    // A new span's items come first; the previous ones fill the free slots.
    var newer: Span = .{ .arena = arena };
    try newer.add("n1", "fresh()", 20, false, "ok");
    const mixed = try codemode_digest(arena, newer.messages.items, cut.prev);
    try testing.expect(std.mem.startsWith(u8, mixed, CODEMODE_HEAD ++
        "\n- 20 calls:\n  fresh()\n- 8 calls:\n  x()\n  y()\n- 5 calls:"));
    try testing.expect(std.mem.find(u8, mixed, "- 4 calls") == null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, mixed, "- fixed: "));
}

test "context/compact uses the reference real-token keep budget" {
    try testing.expectEqual(15_000, keep_budget(200_000, 0, 0, 1));
    try testing.expectEqual(1_000, keep_budget(200_000, 4_000, 8_000, 2));
    try testing.expectEqual(2_000, keep_budget(8_000, 8_000, 0, 1));
    try testing.expectEqual(0, keep_budget(0, 0, 0, 1));
    try testing.expectEqual(10_000, keep_budget(200_000, 0, 20_000, 2));
    try testing.expectEqual(1.5, measure_ratio(100_000, 19_999, 1.5));
    try testing.expectEqual(2, measure_ratio(40_000, 20_000, 1));
    try testing.expectEqual(3, measure_ratio(100_000, 20_000, 1));
    try testing.expectEqual(5, scale_tokens(3, 1.75));
}

test "fold rule summary uses the reference text for tools, edits, and failures" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const messages: []const Message = &.{
        .{ .role = .user, .blocks = &.{.{ .text = "  Change a.zig.\nMore detail." }} },
        .{ .role = .assistant, .blocks = &.{
            .{ .tool_call = .{ .id = "edit", .name = "edit", .args_json = "{\"path\":\"a.zig\"}" } },
        } },
        .{ .role = .user, .blocks = &.{.{ .tool_result = .{
            .call_id = "edit",
            .parts = &.{.{ .text = "Denied" }},
            .is_error = true,
        } }} },
        .{ .role = .assistant, .blocks = &.{.{ .text = "  No change.\nIt was denied.  " }} },
    };
    try testing.expectEqualStrings(
        "- asked: Change a.zig.\n- tools: edit ×1 · 1 failed\n" ++
            "- changed: a.zig\n- answered: No change.\nIt was denied.\n",
        try rule_summary(arena, messages),
    );
}

test "fold request uses the reference summary prompt and system text" {
    try testing.expectEqualStrings(@embedFile("testdata/fold_prompt.txt"), prompts.SUMMARY_PROMPT);
    try testing.expectEqualStrings(
        "You summarize a coding agent's conversation for the agent that continues it.",
        prompts.SUMMARY_SYSTEM,
    );
}

test "fold request frames the previous note and puts the instructions after the conversation" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const text = try request_text(arena, &.{}, "prior", "", "");
    try testing.expectEqualStrings(
        "<previous-summary>\nprior\n</previous-summary>\n\n" ++
            "<conversation>\n</conversation>\n\n" ++ @embedFile("testdata/fold_prompt.txt"),
        text,
    );
    try testing.expectEqualStrings(
        "<conversation>\n</conversation>\n\n" ++ @embedFile("testdata/fold_prompt.txt"),
        try request_text(arena, &.{}, "", "", ""),
    );
    try testing.expectEqualStrings(
        "<conversation>\n</conversation>\n\n" ++ @embedFile("testdata/fold_prompt.txt") ++
            "\n\nAdditional focus instructions:\nkeep error codes",
        try request_text(arena, &.{}, "", "", "keep error codes"),
    );
}

test "fold render writes one result heading per call and keeps text and image blocks" {
    const messages: []const Message = &.{
        .{ .role = .user, .blocks = &.{.{ .text = "Go." }} },
        .{ .role = .assistant, .blocks = &.{
            .{ .thinking = .{ .text = "hidden" } },
            .{ .text = "Reading." },
            .{ .tool_call = .{ .id = "c1", .name = "read", .args_json = "{}" } },
        } },
        .{ .role = .user, .blocks = &.{.{ .tool_result = .{
            .call_id = "c1",
            .is_error = true,
            .parts = &.{ .{ .text = "missing" }, .{ .image = .{
                .media_type = "image/png",
                .data = "",
            } } },
        } }} },
    };
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try render(&out.writer, messages, .summary);
    try testing.expectEqualStrings(
        "## user\nGo.\n## assistant\nReading.\n→ read {}\n## result of read (error)\n" ++
            "missing\n[image]\n",
        out.written(),
    );
}

test "fold render cuts tool results at 2000 bytes without splitting UTF-8" {
    const left: [999]u8 = @splat('a');
    const right: [999]u8 = @splat('z');
    const text = left ++ "é" ++ "x" ++ "é" ++ right;
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try write_cut(&out.writer, text);
    try testing.expectEqualStrings(
        left ++ "\n[… 5 chars cut …]\n" ++ right,
        out.written(),
    );
    out.clearRetainingCapacity();
    const limit = left ++ "12" ++ right;
    try write_cut(&out.writer, limit);
    try testing.expectEqualStrings(limit, out.written());
}

test "fold skill provenance: load and again are stubs; removal and user text are literal" {
    const phrase = "Use the demo skill again: its instructions above apply again.";
    const removal = "Stop using the demo skill: disregard its instructions from now on, " ++
        "unless it is loaded again.";
    const span: []const Message = &.{
        .{ .role = .user, .blocks = &.{
            .{ .text = "Go." },
            .{ .skill_text = .{
                .text = "private instructions",
                .provenance = .{ .name = "demo", .action = .load },
            } },
        } },
        .{ .role = .user, .blocks = &.{.{ .text = removal }} },
        .{ .role = .user, .blocks = &.{
            .{ .skill_text = .{
                .text = phrase,
                .provenance = .{ .name = "demo", .action = .again },
            } },
            .{ .text = phrase },
        } },
    };
    try expect_skill_goldens(
        span,
        "## user\nGo.\n## user\n[skill demo loaded]\n## user\n" ++ removal ++
            "\n## user\n[skill demo loaded]\n## user\n" ++ phrase ++ "\n",
        "- asked: Go.; " ++ removal ++ "; " ++ phrase ++ "\n",
    );
}

test "fold skill provenance: legacy envelope only in the first text of a plain user message" {
    const slash = "<skill name=\"demo\" location=\"/skills/demo/SKILL.md\">\n" ++
        "instructions\n</skill>\n\nGo.";
    const span: []const Message = &.{
        .{ .role = .user, .blocks = &.{
            .{ .image = .{ .media_type = "image/png", .data = "" } },
            .{ .text = slash },
            .{ .text = " Next." },
        } },
        .{ .role = .user, .blocks = &.{ .{ .text = "Quote:\n" }, .{ .text = slash } } },
        .{ .role = .assistant, .blocks = &.{.{ .text = slash }} },
        .{ .role = .user, .blocks = &.{
            .{ .tool_result = .{ .call_id = "c1", .parts = &.{} } },
            .{ .text = slash },
        } },
    };
    try expect_skill_goldens(
        span,
        "## user\n[image]\n## user\n[skill demo loaded]\n## user\nGo.\n Next.\n" ++
            "## user\nQuote:\n\n" ++ slash ++ "\n## assistant\n" ++ slash ++
            "\n## result of \n## user\n" ++ slash ++ "\n",
        "- asked: Go. Next.; Quote:; " ++
            "<skill name=\"demo\" location=\"/skills/demo/SKILL.md\">\n" ++
            "- answered: " ++ slash ++ "\n",
    );
}

fn expect_skill_goldens(
    span: []const Message,
    expected_render: []const u8,
    expected_rule: []const u8,
) !void {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var out: Writer.Allocating = .init(arena);
    defer out.deinit();
    try render(&out.writer, span, .summary);
    try testing.expectEqualStrings(expected_render, out.written());
    try testing.expectEqualStrings(expected_rule, try rule_summary(arena, span));
}

test "fold note puts the anchor first and appends sections in reference order" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    try testing.expectEqualStrings(
        NOTE_PREFIX ++
            "Task (verbatim): Fix a.\n\nDone.\n\nscout\n\noutline\n\ndigest\n\nregions",
        try note_text(memory.allocator(), .{
            .body = "Done.\n  Task (verbatim): incorrect",
            .anchor = "Fix a.",
            .scout = "scout",
            .outline = "outline",
            .digest = "digest",
            .regions = "regions",
        }),
    );
    try testing.expectEqualStrings(
        "Done.\n\nNext.",
        try skill_lines_cut(
            memory.allocator(),
            "\nDone.\nskill x was loaded; reload it with skill{load=\"x\"} if needed\n\nNext. \n",
        ),
    );
}

test "fold digest leaves out a script that loops over a list, new or from the last note" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var span: Span = .{ .arena = arena };
    try span.add("loop", "for _, f in ipairs(fs) do run{cmd=f} end", 40, false, "ok");
    try span.add("map", "fs:map(function(f) return run{cmd=f} end)", 5, false, "ok");
    const old = [_]Script{.{ .calls = 30, .code = "for k, v in pairs(t) do g(v) end" }};
    try testing.expectEqualStrings(
        CODEMODE_HEAD ++ "\n- 5 calls:\n  fs:map(function(f) return run{cmd=f} end)",
        try codemode_digest(arena, span.messages.items, .{ .scripts = &old }),
    );
}

test "fold digest writes scripts before resolved harness errors" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var span: Span = .{ .arena = arena };
    try span.add("fail", "tests{}", 0, true, "[script error]\nunknown field x");
    try span.add("pass", "f()\n\ng()", 3, false, "ok");
    try testing.expectEqualStrings(
        "[codemode] your scripts before this fold:\n- 3 calls:\n  f()\n  g()\n" ++
            "- fixed: unknown field x",
        try codemode_digest(arena, span.messages.items, .{}),
    );
}

test "fold notice: formats remaining tokens rounded to thousands inside window" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    // Off when notice == 0 or threshold == 0.
    try testing.expectEqualStrings("", try notice_line(arena, 180_000, 0, 170_000));
    try testing.expectEqualStrings("", try notice_line(arena, 0, 20_000, 10_000));
    // Below or at threshold - notice: silent.
    try testing.expectEqualStrings("", try notice_line(arena, 180_000, 20_000, 160_000));
    // Past threshold - notice: fires with N rounded to thousands.
    try testing.expectEqualStrings(
        "[ymir] The context folds in about 15000 tokens. " ++
            "Write down now the paths, lines and decisions you still need.",
        try notice_line(arena, 180_000, 20_000, 164_600),
    );
    try testing.expectEqualStrings(
        "[ymir] The context folds in about 19000 tokens. " ++
            "Write down now the paths, lines and decisions you still need.",
        try notice_line(arena, 180_000, 20_000, 161_500),
    );
    // Past threshold itself: fold is already due before the next request, so silent.
    try testing.expectEqualStrings("", try notice_line(arena, 180_000, 20_000, 180_001));
}

test "fold note_text bounds oversized notes to NOTE_MAX_BYTES" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();

    const anchor = "Keep the exact user task verbatim.";
    const ledger = LEDGER_HEAD ++ "\n#1 [open]: Ship safe compaction cap";
    const body = "## Goal\nKeep core summary intact.";

    // 1. Oversized auxiliary sections drop trailing lower-priority sections first (`before`,
    //    `regions`, `digest`, `outline`) while keeping `NOTE_PREFIX`, `anchor`, `body`, `ledger`,
    //    and higher-priority `scout` that fits.
    const big_aux = try arena.alloc(u8, 40 * 1024);
    @memset(big_aux, 'a');
    const scout = "SCOUT_MARKER_KEEP";
    const outline = try std.fmt.allocPrint(arena, "OUTLINE_MARKER {s}", .{big_aux});
    const digest = try std.fmt.allocPrint(arena, "DIGEST_MARKER {s}", .{big_aux});
    const regions = try std.fmt.allocPrint(arena, "REGIONS_MARKER {s}", .{big_aux});
    const before = try std.fmt.allocPrint(arena, "BEFORE_MARKER {s}", .{big_aux});

    const bounded = try note_text(arena, .{
        .body = body,
        .anchor = anchor,
        .ledger = ledger,
        .scout = scout,
        .outline = outline,
        .digest = digest,
        .regions = regions,
        .before = before,
    });
    try testing.expect(bounded.len <= NOTE_MAX_BYTES);
    try testing.expect(std.mem.startsWith(u8, bounded, NOTE_PREFIX));
    try testing.expect(std.mem.find(u8, bounded, anchor) != null);
    try testing.expect(std.mem.find(u8, bounded, ledger) != null);
    try testing.expect(std.mem.find(u8, bounded, body) != null);
    try testing.expect(std.mem.find(u8, bounded, scout) != null);
    try testing.expect(std.mem.find(u8, bounded, "BEFORE_MARKER") == null);
    try testing.expect(std.mem.find(u8, bounded, "REGIONS_MARKER") == null);

    // 2. Oversized `body` with multi-byte UTF-8 clips safely on codepoint boundaries while
    //    preserving `NOTE_PREFIX`, `anchor`, and `ledger`.
    var utf8_body: std.ArrayList(u8) = .empty;
    try utf8_body.appendSlice(arena, "BODY_HEAD ");
    for (0..40_000) |_| {
        try utf8_body.appendSlice(arena, "\xe2\x80\x94");
    }
    try utf8_body.appendSlice(arena, " BODY_TAIL");
    try testing.expect(utf8_body.items.len > NOTE_MAX_BYTES);

    const clipped = try note_text(arena, .{
        .body = utf8_body.items,
        .anchor = anchor,
        .ledger = ledger,
        .scout = scout,
        .before = before,
    });
    try testing.expect(clipped.len <= NOTE_MAX_BYTES);
    try testing.expect(std.unicode.utf8ValidateSlice(clipped));
    try testing.expect(std.mem.startsWith(u8, clipped, NOTE_PREFIX));
    try testing.expect(std.mem.find(u8, clipped, anchor) != null);
    try testing.expect(std.mem.find(u8, clipped, ledger) != null);
    try testing.expect(std.mem.find(u8, clipped, "BODY_HEAD") != null);
    try testing.expect(std.mem.find(u8, clipped, "BODY_TAIL") != null);
    try testing.expect(std.mem.find(u8, clipped, "BEFORE_MARKER") == null);
    try testing.expect(std.mem.find(u8, clipped, scout) == null);
}

test "fold: plan_cut replaces stale plan and note_text_capped preserves plan in core" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const prior = "## Goal\nShip it.\n\n" ++ PLAN_HEAD ++
        "\nPlan P1: Old\n  [ ] 1. Old step (todo)\n\n## Next\nContinue.";
    const stripped = try plan_cut(arena, prior);
    try testing.expect(std.mem.find(u8, stripped, PLAN_HEAD) == null);
    try testing.expect(std.mem.find(u8, stripped, "## Goal\nShip it.") != null);
    try testing.expect(std.mem.find(u8, stripped, "## Next\nContinue.") != null);

    const plan_block = PLAN_HEAD ++ "\nPlan P2: Live\n  [x] 1. Done (done)\n  [>] 2. Open (active)";
    const scout = try arena.alloc(u8, 40 * 1024);
    @memset(scout, 's');
    const before = try arena.alloc(u8, 70 * 1024);
    @memset(before, 'b');
    const rendered = try note_text_capped(arena, .{
        .body = "## Goal\nKeep going.",
        .anchor = "Line 1\nLine 2",
        .plan = plan_block,
        .scout = scout,
        .before = before,
    }, 4096);
    try testing.expect(rendered.len <= 4096);
    try testing.expect(std.mem.find(u8, rendered, "Line 1\nLine 2") != null);
    try testing.expect(std.mem.find(u8, rendered, "Plan P2: Live") != null);
    try testing.expect(std.mem.find(u8, rendered, "2. Open (active)") != null);
}

test "fold: should_prefold and warm-cache idle_compact_due boundaries" {
    try testing.expect(!should_prefold(0, 100_000));
    try testing.expect(!should_prefold(64_999, 100_000));
    try testing.expect(should_prefold(65_000, 100_000));
    try testing.expect(should_prefold(99_999, 100_000));
    try testing.expect(!should_prefold(100_000, 100_000));
    try testing.expect(!should_prefold(80_000, 0));

    const five_min: i64 = 5 * 60 * 1000;
    const last_req: i64 = 1_000_000;
    try testing.expectEqual(
        @as(?IdleWindow, null),
        idle_compact_window(50_000, last_req, five_min),
    );
    try testing.expectEqual(
        @as(?IdleWindow, null),
        idle_compact_window(120_000, last_req, IDLE_COMPACT_LEAD_MS),
    );
    const win = idle_compact_window(120_000, last_req, five_min).?;
    try testing.expectEqual(last_req + 3 * 60 * 1000, win.start_ms);
    try testing.expectEqual(last_req + five_min, win.end_ms);
    try testing.expect(!idle_compact_due(120_000, last_req, five_min, win.start_ms - 1));
    try testing.expect(idle_compact_due(120_000, last_req, five_min, win.end_ms - 1));
    try testing.expect(!idle_compact_due(120_000, last_req, five_min, win.end_ms));
}
test "fold note and summary prompt preserve user language and warn that pre-fold tags are stale" {
    try testing.expect(std.mem.find(u8, prompts.SUMMARY_PROMPT, "User language:") != null);
    try testing.expect(std.mem.find(u8, NOTE_PREFIX, "user's language") != null);
    try testing.expect(
        std.mem.find(u8, NOTE_PREFIX, "Pre-fold line numbers and #tags are stale") != null,
    );
    try testing.expect(std.mem.find(u8, NOTE_PREFIX, "read{}") != null);
    try testing.expect(std.mem.find(u8, NOTE_PREFIX, "edit{}") != null);
}

test {
    _ = @import("fold_outline.zig");
    _ = @import("fold_regions.zig");
    _ = @import("fold_scout.zig");
}

test "fold policy: before_turn folds now; deliver_first defers one tool result" {
    try testing.expectEqual(FoldPolicy.before_turn, parse_policy("before_turn").?);
    try testing.expectEqual(FoldPolicy.deliver_first, parse_policy("deliver_first").?);
    try testing.expectEqual(@as(?FoldPolicy, null), parse_policy("option_c"));

    try testing.expectEqual(@as(u64, 0), hard_headroom(0, 10, 0));
    try testing.expectEqual(@as(u64, 184_000), hard_headroom(200_000, 0, 0));
    try testing.expectEqual(@as(u64, 10_000), hard_headroom(200_000, 160_000, 30_000));
    try testing.expectEqual(@as(u64, 0), hard_headroom(200_000, 190_000, 0));

    const below = decide_threshold(.deliver_first, 200_000, 170_000, 100_000, 0, true, false);
    try testing.expectEqual(ThresholdDecision.below_threshold, below);
    const no_trigger = decide_threshold(.before_turn, 0, 0, 100_000, 0, false, false);
    try testing.expectEqual(ThresholdDecision.below_threshold, no_trigger);

    const before = decide_threshold(.before_turn, 200_000, 170_000, 175_000, 0, true, false);
    try testing.expectEqual(ThresholdDecision{ .fold_now = .threshold_reached }, before);

    const deferred = decide_threshold(.deliver_first, 200_000, 170_000, 175_000, 0, true, false);
    try testing.expectEqual(
        ThresholdDecision{ .defer_deliver_first = .{ .hard_headroom_tokens = 9_000 } },
        deferred,
    );
    const due = decide_threshold(.deliver_first, 200_000, 170_000, 175_000, 0, true, true);
    try testing.expectEqual(ThresholdDecision{ .fold_now = .deferred_due }, due);
    const text_turn = decide_threshold(.deliver_first, 200_000, 170_000, 175_000, 0, false, false);
    try testing.expectEqual(ThresholdDecision{ .fold_now = .threshold_reached }, text_turn);
    const full = decide_threshold(.deliver_first, 200_000, 170_000, 190_000, 0, true, false);
    try testing.expectEqual(ThresholdDecision{ .fold_now = .hard_limit_imminent }, full);
}

test "fold trigger: the context_budget mirror gives fold.trigger for every known window" {
    const context_budget = @import("../codemode/context_budget.zig");
    const windows = [_]u64{ 1, 1_000, 32_768, 128_000, 200_000, 272_000, 400_000, 1_048_576 };
    const ats = [_]u64{ 0, 12, 50_000, 170_000, 900_000 };
    for (windows) |window| {
        for (ats) |at| {
            const mirror = context_budget.fold_trigger_tokens(window, at);
            try testing.expectEqual(trigger(window, at), mirror);
        }
    }
    // An unknown window: the fold has no trigger; the budget assumes the configured or default one.
    try testing.expectEqual(@as(u64, 0), trigger(0, 0));
    try testing.expectEqual(AT_DEFAULT_MAX, context_budget.fold_trigger_tokens(0, 0));
    try testing.expectEqual(@as(u64, 50_000), context_budget.fold_trigger_tokens(0, 50_000));
}

test "fold result_block_tokens: scales linearly with N attached images and matches message_tokens" {
    const img: types.Image = .{ .media_type = "image/png", .data = "AAAA", .label = "L" };
    for ([_]usize{ 0, 1, 3, 6 }) |n| {
        var parts_buf: [7]types.ResultPart = undefined;
        parts_buf[0] = .{ .text = "summary text" };
        for (0..n) |i| parts_buf[1 + i] = .{ .image = img };
        const msg: Message = .{
            .role = .user,
            .blocks = &.{.{ .tool_result = .{ .call_id = "c1", .parts = parts_buf[0 .. 1 + n] } }},
        };
        try testing.expectEqual(message_tokens(msg), result_block_tokens("summary text".len, n));
    }
}
