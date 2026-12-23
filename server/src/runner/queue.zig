//! The prompts queued while a turn runs. Each entry keeps the id of its user item (the id that
//! `turn/start` answered), its author, its input, its mode and its time. A `steer` entry goes into
//! the running turn at the agent's next message boundary; a `queue` entry starts the next turn.
//! An entry stays here until the agent read it: the agent gets a copy only.

const Queue = @This();

const std = @import("std");
const assert = std.debug.assert;
const protocol = @import("../wire/protocol.zig");
const agent_module = @import("agent.zig");
const OwnedInput = @import("OwnedInput.zig");
const session = @import("../session/session.zig");
const MessageLog = @import("message_log.zig");
const sqlite = @import("../store/sqlite.zig");
const codec = @import("../wire/codec.zig");

entries: std.ArrayList(Entry) = .empty,

/// The most queued prompts of one session; over it `turn/start` answers `overloaded`.
pub const QUEUE_MAX: u32 = protocol.QUEUE_MAX;
/// The most saved rows: a full queue, and the prompt of the turn that starts.
const ROWS_MAX = QUEUE_MAX + 1;

/// Who holds the text of an entry. `waiting`: only this queue. `offered`: the agent holds an
/// unread copy, which `Agent.withdraw` takes back. Not saved: after a restart each entry waits.
pub const Handoff = enum { waiting, offered };

pub const Entry = struct {
    /// One allocation for the id, time and author strings.
    bytes: []u8,
    id: []const u8,
    prompt: OwnedInput,
    at: []const u8,
    author: protocol.Author,
    mode: protocol.TurnMode,
    /// Optional `said` row id in planner.db captured when the user submitted this prompt.
    said_id: ?i64 = null,
    /// Text for the model before a steer; made on the first try and kept while the entry waits.
    steer_prefix: ?[]u8 = null,
    handoff: Handoff = .waiting,

    pub fn deinit(entry: *Entry, gpa: std.mem.Allocator) void {
        if (entry.steer_prefix) |prefix| gpa.free(prefix);
        entry.prompt.deinit(gpa);
        gpa.free(entry.bytes);
        entry.* = undefined;
    }

    pub fn user_item(entry: *const Entry) agent_module.UserItem {
        return .{
            .id = entry.id,
            .author = entry.author,
            .mode = entry.mode,
            .input = entry.prompt.input,
        };
    }

    pub fn view(entry: *const Entry) protocol.QueueEntry {
        return .{
            .id = entry.id,
            .author = entry.author,
            .text = entry.prompt.input.text,
            .mode = entry.mode,
            .at = entry.at,
            .image_count = @intCast(entry.prompt.input.images.len),
            .handoff = switch (entry.handoff) {
                .waiting => null,
                .offered => .offered,
            },
        };
    }
};

pub fn deinit(queue: *Queue, gpa: std.mem.Allocator) void {
    for (queue.entries.items) |*entry| entry.deinit(gpa);
    queue.entries.deinit(gpa);
    queue.* = undefined;
}

pub fn len(queue: *const Queue) u32 {
    return @intCast(queue.entries.items.len);
}

pub fn full(queue: *const Queue) bool {
    return queue.entries.items.len >= QUEUE_MAX;
}

/// More than QUEUE_MAX prompts: an open found the row of a started prompt too. No other prompt gets
/// a row until one leaves.
pub fn over_full(queue: *const Queue) bool {
    return queue.entries.items.len > QUEUE_MAX;
}

/// Adds an entry at the end; the strings are copied. The caller checks `full` first.
pub fn push(
    queue: *Queue,
    gpa: std.mem.Allocator,
    id: []const u8,
    author: protocol.Author,
    input: protocol.Input,
    mode: protocol.TurnMode,
    at: []const u8,
) error{OutOfMemory}!void {
    assert(queue.entries.items.len < ROWS_MAX);
    try queue.entries.ensureUnusedCapacity(gpa, 1);
    var prompt: OwnedInput = try .init(gpa, input);
    errdefer prompt.deinit(gpa);
    const parts = [_][]const u8{ id, at, author.id, author.name, author.via };
    var total: usize = 0;
    for (parts) |part| total += part.len;
    const bytes = try gpa.alloc(u8, total);
    var slices: [parts.len][]const u8 = undefined;
    var offset: usize = 0;
    for (parts, 0..) |part, index| {
        @memcpy(bytes[offset..][0..part.len], part);
        slices[index] = bytes[offset..][0..part.len];
        offset += part.len;
    }
    queue.entries.appendAssumeCapacity(.{
        .bytes = bytes,
        .id = slices[0],
        .prompt = prompt,
        .at = slices[1],
        .author = .{ .id = slices[2], .name = slices[3], .via = slices[4] },
        .mode = mode,
    });
}

pub fn find(queue: *const Queue, id: []const u8) ?usize {
    for (queue.entries.items, 0..) |entry, index| {
        if (std.mem.eql(u8, entry.id, id)) return index;
    }
    return null;
}

/// Puts the last entry at `index`; the entries from there move one place back.
pub fn place_last(queue: *Queue, index: usize) void {
    const moved = queue.entries.items[index..];
    std.mem.rotate(Entry, moved, moved.len - 1);
}

/// The nearest entry of the same mode as the one at `index`, in the direction of `move`.
pub fn neighbor(queue: *const Queue, index: usize, move: protocol.QueueMove) ?usize {
    const entries = queue.entries.items;
    const mode = entries[index].mode;
    switch (move) {
        .up => {
            var other = index;
            while (other > 0) {
                other -= 1;
                if (entries[other].mode == mode) return other;
            }
        },
        .down => for (entries[index + 1 ..], index + 1..) |entry, other| {
            if (entry.mode == mode) return other;
        },
    }
    return null;
}

/// Removes the entry at `index` and frees it.
pub fn remove(queue: *Queue, gpa: std.mem.Allocator, index: usize) void {
    var entry = queue.entries.orderedRemove(index);
    entry.deinit(gpa);
}

/// The index of the first steer that the agent has no copy of.
pub fn first_waiting_steer(queue: *const Queue) ?usize {
    for (queue.entries.items, 0..) |entry, index| {
        if (entry.mode == .steer and entry.handoff == .waiting) return index;
    }
    return null;
}

/// The index of the prompt that starts the next turn. A steer that the last turn did not read goes
/// before the prompts for a later turn. An entry that is offered while no turn runs is one that the
/// agent read: only its user item is missing.
pub fn next_prompt(queue: *const Queue) ?usize {
    var first: ?usize = null;
    for (queue.entries.items, 0..) |entry, index| {
        if (entry.handoff == .offered) continue;
        if (entry.mode == .steer) return index;
        if (first == null) first = index;
    }
    return first;
}

/// The queue as the API shows it; the strings are views of the entries.
pub fn view(
    queue: *const Queue,
    arena: std.mem.Allocator,
) error{OutOfMemory}![]const protocol.QueueEntry {
    const out = try arena.alloc(protocol.QueueEntry, queue.entries.items.len);
    for (queue.entries.items, out) |*entry, *item| item.* = entry.view();
    return out;
}

/// `view` without the entry `id`, which leaves the queue with this event.
pub fn view_without(
    queue: *const Queue,
    arena: std.mem.Allocator,
    id: []const u8,
) error{OutOfMemory}![]const protocol.QueueEntry {
    var out: std.ArrayList(protocol.QueueEntry) = try .initCapacity(arena, queue.entries.items.len);
    for (queue.entries.items) |*entry| {
        if (!std.mem.eql(u8, entry.id, id)) out.appendAssumeCapacity(entry.view());
    }
    return out.items;
}

// The session queue has an integer row id. Keep the wire id with its author so a
// restored prompt gets the same user item as the original turn/start reply.
const SavedAuthor = session.QueueAuthor;
const saved_item = "json_extract(queue.author, '$.item')";
/// The user items that the agent of the session `?` has in its history; null for the other rows.
const history_items = "(SELECT CASE WHEN instr(data, '\"ymirUserItem\":') > 0 AND " ++
    "json_valid(data) AND json_extract(data, '$.ymirUserItem.session') = ? " ++
    "THEN json_extract(data, '$.ymirUserItem.id') END FROM agent_message)";
pub const SaveError = sqlite.Error || codec.EncodeError || error{QueueTooLarge};
pub const LoadError = sqlite.Error || codec.DecodeError || std.mem.Allocator.Error ||
    error{ InvalidQueue, QueueTooLarge };

fn rows(db: session.Db) sqlite.Error!i64 {
    var statement = try db.prepare("SELECT count(*) FROM queue");
    defer statement.finalize();
    if (!try statement.step()) return error.Sqlite;
    return statement.column_int(0);
}

/// Saves the row of `user`. It stays until the user item is in the transcript.
pub fn save(
    user: agent_module.UserItem,
    arena: std.mem.Allocator,
    db: session.Db,
    position: i64,
    at_ms: i64,
) SaveError!void {
    if (try rows(db) >= ROWS_MAX) return error.QueueTooLarge;
    var encoded: std.Io.Writer.Allocating = .init(arena);
    try codec.encode(&encoded.writer, SavedAuthor{ .item = user.id, .author = user.author });
    var images: std.Io.Writer.Allocating = .init(arena);
    try codec.encode(&images.writer, user.input.images);
    var statement = try db.prepare(
        "INSERT INTO queue (pos, mode, author, text, images, at) VALUES (?, ?, ?, ?, ?, ?)",
    );
    defer statement.finalize();
    try statement.bind_int(1, position);
    try statement.bind_text(2, @tagName(user.mode));
    try statement.bind_text(3, encoded.written());
    try statement.bind_text(4, user.input.text);
    try statement.bind_text(5, images.written());
    try statement.bind_int(6, at_ms);
    _ = try statement.step();
}

/// Writes the order and the modes of the entries to their rows. The rows exchange the positions
/// that they have: the row of a prompt that starts now is not an entry, and keeps its place.
pub fn save_order(queue: *const Queue, db: session.Db) sqlite.Error!void {
    const entries = queue.entries.items;
    assert(entries.len <= ROWS_MAX);
    var buffer: [ROWS_MAX]i64 = undefined;
    const positions = buffer[0..entries.len];
    for (entries, positions) |entry, *position| {
        var row = try db.prepare("SELECT pos FROM queue WHERE " ++ saved_item ++ " = ?");
        defer row.finalize();
        try row.bind_text(1, entry.id);
        position.* = if (try row.step()) row.column_int(0) else 0;
    }
    std.mem.sort(i64, positions, {}, std.sort.asc(i64));
    var least: i64 = 0;
    for (entries, positions) |entry, saved| {
        const position = @max(saved, least);
        least = position + 1;
        // A row can hold large images: write only those that change.
        var row = try db.prepare("UPDATE queue SET pos = ?1, mode = ?2 WHERE " ++ saved_item ++
            " = ?3 AND (pos <> ?1 OR mode <> ?2)");
        defer row.finalize();
        try row.bind_int(1, position);
        try row.bind_text(2, @tagName(entry.mode));
        try row.bind_text(3, entry.id);
        _ = try row.step();
    }
}

pub fn discard(db: session.Db, id: []const u8) sqlite.Error!void {
    var statement = try db.prepare("DELETE FROM queue WHERE " ++ saved_item ++ " = ?");
    defer statement.finalize();
    try statement.bind_text(1, id);
    _ = try statement.step();
}

/// Deletes the row of a prompt that the agent did not accept. A prompt that is already in its
/// history keeps the row: the next open shows it and does not send it again.
pub fn discard_unread(db: session.Db, session_id: []const u8, id: []const u8) sqlite.Error!void {
    if (!try MessageLog.has_table(db)) return discard(db, id);
    var statement = try db.prepare("DELETE FROM queue WHERE " ++ saved_item ++ " = ? AND " ++
        "coalesce(" ++ saved_item ++ " IN " ++ history_items ++ ", 0) = 0");
    defer statement.finalize();
    try statement.bind_text(1, id);
    try statement.bind_text(2, session_id);
    _ = try statement.step();
}

/// True when the user item `id` is in the transcript.
pub fn delivered(db: session.Db, id: []const u8) sqlite.Error!bool {
    var statement = try db.prepare("SELECT 1 FROM item WHERE id = ? AND kind = 'user_message'");
    defer statement.finalize();
    try statement.bind_text(1, id);
    return statement.step();
}

/// The ids of the queue rows that the agent of `session_id` has in its history: the last runner
/// died before it published their user items. A fork has the rows of its parent, with the
/// parent's session.
pub fn read_by_agent(
    arena: std.mem.Allocator,
    db: session.Db,
    session_id: []const u8,
) (sqlite.Error || std.mem.Allocator.Error)![]const []const u8 {
    if (!try MessageLog.has_table(db)) return &.{};
    var statement = try db.prepare("SELECT " ++ saved_item ++ " FROM queue WHERE " ++ saved_item ++
        " IN " ++ history_items ++ " ORDER BY pos, id LIMIT ?");
    defer statement.finalize();
    try statement.bind_text(1, session_id);
    try statement.bind_int(2, ROWS_MAX);
    var ids: std.ArrayList([]const u8) = .empty;
    while (try statement.step()) {
        try ids.append(arena, try arena.dupe(u8, statement.column_text(0)));
    }
    return ids.items;
}

pub fn restore(queue: *Queue, gpa: std.mem.Allocator, db: session.Db) LoadError!void {
    assert(queue.len() == 0);
    // A crash after the item commit but before the queue deletion must not replay it.
    try db.exec("DELETE FROM queue WHERE EXISTS (SELECT 1 FROM item WHERE id = " ++
        saved_item ++ ")");
    var statement = try db.prepare("SELECT mode, author, text, images, at FROM queue " ++
        "ORDER BY pos, id LIMIT ?");
    defer statement.finalize();
    try statement.bind_int(1, ROWS_MAX + 1);
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    for (0..ROWS_MAX + 1) |_| {
        if (!try statement.step()) return;
        if (queue.entries.items.len == ROWS_MAX) return error.QueueTooLarge;
        const mode = std.meta.stringToEnum(protocol.TurnMode, statement.column_text(0)) orelse
            return error.InvalidQueue;
        const author_json = statement.column_text(1);
        const text = statement.column_text(2);
        const images_json = statement.column_text(3);
        if (author_json.len + text.len + images_json.len > protocol.MESSAGE_BYTES_MAX)
            return error.QueueTooLarge;
        const arena = scratch.allocator();
        const author = try codec.decode(SavedAuthor, arena, author_json, null);
        const images = try codec.decode([]const protocol.Image, arena, images_json, null);
        if (author.item.len == 0 or images.len > protocol.INPUT_IMAGES_MAX)
            return error.InvalidQueue;
        var buffer: [24]u8 = undefined;
        const at = session.rfc3339_ms(&buffer, statement.column_int(4));
        const input: protocol.Input = .{ .text = text, .images = images };
        try queue.push(gpa, author.item, author.author, input, mode, at);
        _ = scratch.reset(.retain_capacity);
    }
    unreachable;
}

const testing = std.testing;

test "runner queue: push, find, next prompt, remove" {
    const gpa = testing.allocator;
    var queue: Queue = .{};
    defer queue.deinit(gpa);
    const author: protocol.Author = .{ .id = "u1", .name = "Ana", .via = "local" };
    try queue.push(gpa, "q1", author, .{ .text = "later" }, .queue, "T");
    try queue.push(gpa, "q2", author, .{ .text = "now" }, .steer, "T");
    try testing.expectEqual(@as(u32, 2), queue.len());
    try testing.expectEqual(@as(?usize, 1), queue.find("q2"));
    // The steer goes first, but not when the agent read it.
    try testing.expectEqual(1, queue.next_prompt());
    try testing.expectEqualStrings("Ana", queue.entries.items[1].author.name);
    queue.entries.items[1].handoff = .offered;
    try testing.expectEqual(0, queue.next_prompt());
    queue.remove(gpa, 0);
    try testing.expectEqual(null, queue.next_prompt());
    queue.remove(gpa, 0);
    try testing.expectEqual(@as(u32, 0), queue.len());
}

test "runner queue: full at QUEUE_MAX" {
    const gpa = testing.allocator;
    var queue: Queue = .{};
    defer queue.deinit(gpa);
    const author: protocol.Author = .{ .id = "u1", .name = "", .via = "local" };
    var index: u32 = 0;
    while (index < QUEUE_MAX) : (index += 1) {
        try testing.expect(!queue.full());
        try queue.push(gpa, "q", author, .{ .text = "t" }, .queue, "T");
    }
    try testing.expect(queue.full());
}
