//! The conversation of one session as the provider sees it: the messages in order, owned by
//! one arena. A fold replaces the arena with a new one that holds the summary note and the
//! messages kept after it, so the memory of folded messages goes back at once.

const History = @This();

const std = @import("std");
const assert = std.debug.assert;
const types = @import("../providers/types.zig");

const Message = types.Message;
const Block = types.Block;

gpa: std.mem.Allocator,
arena: std.heap.ArenaAllocator,
messages: std.ArrayList(Message) = .empty,
has_fold: bool = false,
reasoning_from: u32 = 0,
fold_skills: []const types.FoldSkill = &.{},
/// The raw output lengths are not known before the tools run. On failure, take their arenas
/// instead of copying that output. Reclaim them when the result is copied or discarded.
retained: ?Retained = null,

const Retained = struct {
    index: u32,
    storage: std.heap.ArenaAllocator.State,
    slots: [CALLS_MAX]std.heap.ArenaAllocator.State,
    count: u32,
};

/// The most messages the history holds; a fold runs long before this.
pub const MESSAGES_MAX: u32 = 100_000;
/// The result text of a call that the cancel stopped before it ran.
pub const NOT_STARTED = "cancelled before it started";

pub fn init(gpa: std.mem.Allocator) History {
    return .{ .gpa = gpa, .arena = .init(gpa) };
}

pub fn deinit(history: *History) void {
    history.release_results();
    history.messages.deinit(history.gpa);
    history.arena.deinit();
    history.* = undefined;
}

pub fn items(history: *const History) []const Message {
    return history.messages.items;
}

/// Reserve the batch's message before its tools run. A previous failed batch has already
/// sent its Ends by the time this turn can begin a batch.
pub fn reserve_results(history: *History) error{ OutOfMemory, HistoryFull }!void {
    if (history.messages.items.len >= MESSAGES_MAX) return error.HistoryFull;
    if (history.retained) |retained| {
        const message = &history.messages.items[retained.index];
        message.* = try clone_message(history.arena.allocator(), message.*);
        history.release_results();
    }
    try history.messages.ensureUnusedCapacity(history.gpa, 1);
}

/// Take the raw result message and its arenas without allocating. `reserve_results` ran
/// before the batch. The caller moves each state and does not free it again.
pub fn keep_results(
    history: *History,
    message: Message,
    storage: std.heap.ArenaAllocator.State,
    slots: []const std.heap.ArenaAllocator.State,
) void {
    assert(history.retained == null);
    assert(slots.len <= CALLS_MAX);
    var retained: Retained = .{
        .index = @intCast(history.messages.items.len),
        .storage = storage,
        .slots = undefined,
        .count = @intCast(slots.len),
    };
    @memcpy(retained.slots[0..slots.len], slots);
    history.retained = retained;
    history.messages.appendAssumeCapacity(message);
}

fn release_results(history: *History) void {
    const retained = history.retained orelse return;
    retained.storage.promote(history.gpa).deinit();
    for (retained.slots[0..retained.count]) |state| state.promote(history.gpa).deinit();
    history.retained = null;
}

/// Appends a deep copy of `message`.
pub fn append(history: *History, message: Message) error{ OutOfMemory, HistoryFull }!void {
    if (history.messages.items.len >= MESSAGES_MAX) return error.HistoryFull;
    const copy = try clone_message(history.arena.allocator(), message);
    try history.messages.append(history.gpa, copy);
}

pub fn append_text(history: *History, role: types.Role, text: []const u8) error{
    OutOfMemory,
    HistoryFull,
}!void {
    const blocks = [_]Block{.{ .text = text }};
    try history.append(.{ .role = role, .blocks = &blocks });
}

/// Adds a text block to the last message (a user message).
pub fn add_to_last(history: *History, block: Block) error{OutOfMemory}!void {
    assert(block == .text or block == .skill_text);
    assert(history.messages.items.len > 0);
    const arena = history.arena.allocator();
    const last = &history.messages.items[history.messages.items.len - 1];
    const blocks = try arena.alloc(Block, last.blocks.len + 1);
    @memcpy(blocks[0..last.blocks.len], last.blocks);
    blocks[last.blocks.len] = try clone_block(arena, block);
    last.blocks = blocks;
}

/// Own the skill-only blocks saved by the last fold.
pub fn restore_fold_skills(
    history: *History,
    skills: []const types.FoldSkill,
) error{OutOfMemory}!void {
    history.fold_skills = try clone_fold_skills(history.arena.allocator(), skills);
}

fn clone_fold_skills(
    arena: std.mem.Allocator,
    skills: []const types.FoldSkill,
) std.mem.Allocator.Error![]const types.FoldSkill {
    const out = try arena.alloc(types.FoldSkill, skills.len);
    for (out, skills) |*target, source| {
        target.* = .{ .row = source.row, .block = try clone_block(arena, source.block) };
    }
    return out;
}

/// The history becomes `note` as one user message and the messages from `keep_from` on.
pub fn fold(
    history: *History,
    note: []const u8,
    keep_from: usize,
    skills: []const types.FoldSkill,
) error{OutOfMemory}!void {
    assert(keep_from <= history.messages.items.len);
    var next: std.heap.ArenaAllocator = .init(history.gpa);
    errdefer next.deinit();
    const arena = next.allocator();
    const kept = history.messages.items[keep_from..];
    var list: std.ArrayList(Message) = .empty;
    errdefer list.deinit(history.gpa);
    try list.ensureTotalCapacity(history.gpa, kept.len + 1);
    const note_blocks = try arena.alloc(Block, 1);
    note_blocks[0] = .{ .text = try arena.dupe(u8, note) };
    list.appendAssumeCapacity(.{ .role = .user, .blocks = note_blocks });
    for (kept) |message| list.appendAssumeCapacity(try clone_message(arena, message));
    const fold_skills = try clone_fold_skills(arena, skills);
    history.release_results();
    history.messages.deinit(history.gpa);
    history.arena.deinit();
    history.messages = list;
    history.arena = next;
    history.fold_skills = fold_skills;
    history.has_fold = true;
    history.reasoning_from = @intCast(1 + (history.reasoning_from -| keep_from));
}

/// Replaces messages before `keep_from` with a server-signed compaction assistant message,
/// keeping recent turns (and their thinking blocks when supported) intact.
pub fn fold_compaction(
    history: *History,
    compaction_blocks: []const Block,
    producer: types.Producer,
    keep_from: usize,
    skills: []const types.FoldSkill,
) error{OutOfMemory}!void {
    assert(keep_from <= history.messages.items.len);
    assert(compaction_blocks.len > 0);
    var next: std.heap.ArenaAllocator = .init(history.gpa);
    errdefer next.deinit();
    const arena = next.allocator();
    const kept = history.messages.items[keep_from..];
    var list: std.ArrayList(Message) = .empty;
    errdefer list.deinit(history.gpa);
    try list.ensureTotalCapacity(history.gpa, kept.len + 1);
    const cloned_blocks = try clone_blocks(arena, compaction_blocks);
    list.appendAssumeCapacity(.{
        .role = .assistant,
        .blocks = cloned_blocks,
        .producer = producer,
    });
    for (kept) |message| list.appendAssumeCapacity(try clone_message(arena, message));
    const fold_skills = try clone_fold_skills(arena, skills);
    history.release_results();
    history.messages.deinit(history.gpa);
    history.arena.deinit();
    history.messages = list;
    history.arena = next;
    history.fold_skills = fold_skills;
    history.has_fold = true;
    history.reasoning_from = @intCast(1 + (history.reasoning_from -| keep_from));
}

/// The messages from `from` on leave the history (a rewind). As with a fold, the kept
/// messages move to a new arena, so the memory of the others goes back at once.
pub fn truncate(history: *History, from: usize) error{OutOfMemory}!void {
    assert(from <= history.messages.items.len);
    var next: std.heap.ArenaAllocator = .init(history.gpa);
    errdefer next.deinit();
    var list: std.ArrayList(Message) = .empty;
    errdefer list.deinit(history.gpa);
    try list.ensureTotalCapacity(history.gpa, from);
    const skills = if (from > 0) history.fold_skills else &.{};
    const fold_skills = try clone_fold_skills(next.allocator(), skills);
    for (history.messages.items[0..from]) |message| list.appendAssumeCapacity(
        try clone_message(next.allocator(), message),
    );
    history.release_results();
    history.messages.deinit(history.gpa);
    history.arena.deinit();
    history.messages = list;
    history.arena = next;
    history.reasoning_from = @intCast(@min(history.reasoning_from, from));
    history.fold_skills = fold_skills;
    if (from == 0) history.has_fold = false;
}

/// Provider-private reasoning before this message is not sent to the new model.
pub fn model_changed(history: *History) void {
    history.reasoning_from = @intCast(history.messages.items.len);
}

/// Keep call/result pairs and public text even when reasoning is not compatible.
pub fn for_provider(
    history: *const History,
    arena: std.mem.Allocator,
    messages: []const Message,
    rows: []const i64,
) error{OutOfMemory}!struct { []const Message, []const i64 } {
    assert(messages.len == history.items().len);
    if (history.reasoning_from == 0) return .{ messages, rows };
    var out: std.ArrayList(Message) = try .initCapacity(arena, messages.len);
    var kept_rows: std.ArrayList(i64) = try .initCapacity(arena, rows.len);
    for (messages[0..history.reasoning_from], 0..) |message, message_index| {
        var kept: usize = 0;
        for (message.blocks) |block| {
            if (block != .thinking and block != .redacted_thinking) kept += 1;
        }
        if (kept == 0) continue;
        if (message_index < rows.len) kept_rows.appendAssumeCapacity(rows[message_index]);
        if (kept == message.blocks.len) {
            out.appendAssumeCapacity(message);
        } else {
            const blocks = try arena.alloc(Block, kept);
            var index: usize = 0;
            for (message.blocks) |block| {
                if (block == .thinking or block == .redacted_thinking) continue;
                blocks[index] = block;
                index += 1;
            }
            assert(index == blocks.len);
            var trimmed = message;
            trimmed.blocks = blocks;
            out.appendAssumeCapacity(trimmed);
        }
    }
    out.appendSliceAssumeCapacity(messages[history.reasoning_from..]);
    kept_rows.appendSliceAssumeCapacity(rows[@min(history.reasoning_from, rows.len)..]);
    return .{ out.items, kept_rows.items };
}

/// The ids of the last assistant message's tool calls that have no result yet.
pub fn open_calls(history: *const History, out: [][]const u8) [][]const u8 {
    const messages = history.messages.items;
    if (messages.len == 0) return out[0..0];
    const last = messages[messages.len - 1];
    if (last.role != .assistant) return out[0..0];
    var count: usize = 0;
    for (last.blocks) |block| {
        if (block != .tool_call or count == out.len) continue;
        out[count] = block.tool_call.id;
        count += 1;
    }
    return out[0..count];
}

/// Every tool call of the last assistant message gets a result: the calls that never ran
/// get "cancelled before it started", so the next request is valid.
pub fn close_open_calls(history: *History) error{ OutOfMemory, HistoryFull }!void {
    var ids_buffer: [CALLS_MAX][]const u8 = undefined;
    const ids = history.open_calls(&ids_buffer);
    if (ids.len == 0) return;
    var blocks_buffer: [CALLS_MAX]Block = undefined;
    const part = [_]types.ResultPart{.{ .text = NOT_STARTED }};
    for (ids, 0..) |id, index| {
        blocks_buffer[index] = .{
            .tool_result = .{ .call_id = id, .parts = &part, .is_error = true },
        };
    }
    try history.append(.{ .role = .user, .blocks = blocks_buffer[0..ids.len] });
}

/// The most tool calls of one answer.
pub const CALLS_MAX: u32 = 64;

pub fn clone_message(arena: std.mem.Allocator, message: Message) error{OutOfMemory}!Message {
    return .{
        .role = message.role,
        .blocks = try clone_blocks(arena, message.blocks),
        .cache = message.cache,
        .mid_system = message.mid_system,
        .producer = message.producer,
    };
}

fn clone_blocks(arena: std.mem.Allocator, blocks: []const Block) error{OutOfMemory}![]const Block {
    const out = try arena.alloc(Block, blocks.len);
    for (blocks, out) |block, *copy| copy.* = try clone_block(arena, block);
    return out;
}

fn clone_block(arena: std.mem.Allocator, block: Block) error{OutOfMemory}!Block {
    return switch (block) {
        .text => |text| .{ .text = try arena.dupe(u8, text) },
        .skill_text => |skill| .{ .skill_text = .{
            .text = try arena.dupe(u8, skill.text),
            .provenance = .{
                .action = skill.provenance.action,
                .name = try arena.dupe(u8, skill.provenance.name),
            },
        } },
        .thinking => |thinking| .{ .thinking = .{
            .text = try arena.dupe(u8, thinking.text),
            .signature = try arena.dupe(u8, thinking.signature),
        } },
        .redacted_thinking => |data| .{ .redacted_thinking = try arena.dupe(u8, data) },
        .tool_call => |call| .{ .tool_call = .{
            .id = try arena.dupe(u8, call.id),
            .name = try arena.dupe(u8, call.name),
            .args_json = try arena.dupe(u8, call.args_json),
            .args_error = try arena.dupe(u8, call.args_error),
            .args_note = try arena.dupe(u8, call.args_note),
        } },
        .tool_result => |result| blk: {
            const parts = try arena.alloc(types.ResultPart, result.parts.len);
            for (result.parts, parts) |part, *out| out.* = switch (part) {
                .text => |text| .{ .text = try arena.dupe(u8, text) },
                .image => |image| .{ .image = try clone_image(arena, image) },
            };
            const file_calls = try arena.alloc(Block, result.file_calls.len);
            for (result.file_calls, file_calls) |call_block, *out| {
                assert(call_block == .tool_call);
                out.* = try clone_block(arena, call_block);
            }
            break :blk .{ .tool_result = .{
                .call_id = try arena.dupe(u8, result.call_id),
                .parts = parts,
                .is_error = result.is_error,
                .details = try arena.dupe(u8, result.details),
                .completed_ms = result.completed_ms,
                .script_calls = result.script_calls,
                .ops = try arena.dupe(types.NestedOp, result.ops),
                .ops_dropped = result.ops_dropped,
                .file_calls = file_calls,
                .refused = result.refused,
            } };
        },
        .image => |image| .{ .image = try clone_image(arena, image) },
        .tool_addition => |tool| .{ .tool_addition = .{
            .guide_role = tool.guide_role,
            .name = try arena.dupe(u8, tool.name),
            .description = try arena.dupe(u8, tool.description),
            .schema = try arena.dupe(u8, tool.schema),
            .strict = tool.strict,
            .route_name = try arena.dupe(u8, tool.route_name),
            .codemode_only = tool.codemode_only,
        } },
        .compaction => |comp| .{ .compaction = .{
            .content = try arena.dupe(u8, comp.content),
            .signature = try arena.dupe(u8, comp.signature),
        } },
        .tool_removal => |name| .{ .tool_removal = try arena.dupe(u8, name) },
    };
}

fn clone_image(arena: std.mem.Allocator, image: types.Image) error{OutOfMemory}!types.Image {
    return .{
        .media_type = try arena.dupe(u8, image.media_type),
        .data = try arena.dupe(u8, image.data),
        .label = if (image.label.len > 0) try arena.dupe(u8, image.label) else "",
    };
}

const testing = std.testing;

test "agent history: append, fold and the results of calls that never ran" {
    var history: History = .init(testing.allocator);
    defer history.deinit();
    try history.append_text(.user, "first");
    const producer = types.Producer.from_model("anthropic/claude-opus-4-7");
    const call = [_]Block{.{ .tool_call = .{ .id = "c1", .name = "bash", .args_json = "{}" } }};
    try history.append(.{ .role = .assistant, .blocks = &call, .producer = producer });
    try testing.expectEqual(producer, history.items()[1].producer);
    try history.close_open_calls();
    try testing.expectEqual(@as(usize, 3), history.items().len);
    const result = history.items()[2].blocks[0].tool_result;
    try testing.expectEqualStrings("c1", result.call_id);
    try testing.expectEqualStrings(NOT_STARTED, result.parts[0].text);
    try testing.expect(result.is_error);
    try history.fold("[ymir summary] note", 1, &.{});
    try testing.expectEqual(@as(usize, 3), history.items().len);
    try testing.expectEqualStrings("[ymir summary] note", history.items()[0].blocks[0].text);
    try testing.expectEqualStrings("c1", history.items()[1].blocks[0].tool_call.id);
    try testing.expectEqual(producer, history.items()[1].producer);
    try history.add_to_last(.{ .text = "notice" });
    try testing.expectEqualStrings("notice", history.items()[2].blocks[1].text);
    // A rewind keeps the messages before its mark, in a new arena.
    try history.truncate(2);
    try testing.expectEqual(@as(usize, 2), history.items().len);
    try testing.expectEqualStrings("[ymir summary] note", history.items()[0].blocks[0].text);
    try testing.expectEqualStrings("c1", history.items()[1].blocks[0].tool_call.id);
    try testing.expectEqual(producer, history.items()[1].producer);
}
