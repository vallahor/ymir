//! Composer drafts, one per session file (or "new:<cwd>" for a session with no file yet). They are
//! part of state.json: at most DRAFTS_MAX of DRAFT_MAX_BYTES each, and DRAFTS_TOTAL_MAX in all.
//! At a limit the new draft is refused and no draft goes; only the user discards one
//! (docs/lessons/decisions/drafts-are-not-deleted-with-no-notice.md). An empty draft is no draft.

const std = @import("std");
const state_file = @import("state.zig");

const Allocator = std.mem.Allocator;
const State = state_file.State;
const assert = std.debug.assert;

/// The one count limit, for this state and for the composer.
pub const DRAFTS_MAX: u32 = 200;
pub const DRAFT_MAX_BYTES: u32 = 64 * 1024;
/// The drafts' size in state.json (escaped, see cost): a state.json over MAX_BYTES is not read.
/// DRAFTS_MAX drafts of DRAFT_USUAL_BYTES each fit in it.
pub const DRAFTS_TOTAL_MAX: u32 = 512 * 1024;
/// The room of a usual draft with its key: a prompt of about 400 words.
pub const DRAFT_USUAL_BYTES: u32 = 2560;
pub const NEW_PREFIX = "new:";

/// The limit that refuses a new draft.
pub const Full = enum { count, bytes };
pub const PutError = Allocator.Error || error{ DraftCountFull, DraftBytesFull, DraftTooLong };

comptime {
    assert(DRAFTS_TOTAL_MAX <= state_file.MAX_BYTES / 2);
    assert(DRAFT_MAX_BYTES <= DRAFTS_TOTAL_MAX);
    assert(DRAFTS_MAX * DRAFT_USUAL_BYTES <= DRAFTS_TOTAL_MAX);
}

/// A list entry, not a map value, so the file keeps one object per draft.
pub const Draft = struct {
    /// Owned.
    key: []const u8,
    /// Owned.
    text: []const u8,
    /// A byte offset in text, on a code point start.
    caret: u32,
    /// Unix ms of the last edit: the LRU order.
    at: i64,
};

/// The key of the session on screen: its file, else its project. The caller frees it.
pub fn key_of(gpa: Allocator, session_file: []const u8, cwd: []const u8) Allocator.Error![]u8 {
    if (session_file.len > 0) return gpa.dupe(u8, session_file);
    return std.mem.concat(gpa, u8, &.{ NEW_PREFIX, cwd });
}

pub fn is_new_key(key: []const u8) bool {
    return std.mem.startsWith(u8, key, NEW_PREFIX);
}

pub fn index_of(state: *const State, key: []const u8) ?u32 {
    for (state.drafts.items, 0..) |draft, index| {
        if (std.mem.eql(u8, draft.key, key)) return @intCast(index);
    }
    return null;
}

/// The draft of key; its strings stay owned by the state.
pub fn get(state: *const State, key: []const u8) ?Draft {
    const index = index_of(state, key) orelse return null;
    return state.drafts.items[index];
}

pub fn free(gpa: Allocator, draft: Draft) void {
    gpa.free(draft.key);
    gpa.free(draft.text);
}

pub fn remove(gpa: Allocator, state: *State, key: []const u8) bool {
    const index = index_of(state, key) orelse return false;
    free(gpa, state.drafts.orderedRemove(index));
    return true;
}

/// The limit that one more draft of `need` bytes passes, beside `count` drafts of `bytes`.
pub fn full(count: usize, bytes: u64, need: u64) ?Full {
    if (count >= DRAFTS_MAX) return .count;
    if (bytes + need > DRAFTS_TOTAL_MAX) return .bytes;
    return null;
}

/// Stores the draft with the caret clamped to its text; blank text removes it. True when what is
/// saved changed (a new age alone is no change). At a limit nothing changes. A saved draft can
/// always become smaller, also in a state over a limit.
pub fn put(
    gpa: Allocator,
    state: *State,
    key: []const u8,
    text: []const u8,
    caret: i64,
    at: i64,
) PutError!bool {
    if (text.len > DRAFT_MAX_BYTES) return error.DraftTooLong;
    const need = cost(text);
    const old_cost = if (get(state, key)) |old| cost(old.text) else 0;
    const known = index_of(state, key) != null;
    const blank = std.mem.trim(u8, text, &std.ascii.whitespace).len == 0;
    if (!blank and key.len > 0 and (!known or need > old_cost)) {
        const others = state.drafts.items.len - @intFromBool(known);
        if (full(if (known) 0 else others, total_cost(state) - old_cost, need)) |limit| {
            return switch (limit) {
                .count => error.DraftCountFull,
                .bytes => error.DraftBytesFull,
            };
        }
    }
    return load(gpa, state, key, text, caret, at);
}

/// `put` for a draft that is saved already: a read of the file drops and cuts no draft, also
/// over a limit. The size limit of the file bounds the drafts.
pub fn load(
    gpa: Allocator,
    state: *State,
    key: []const u8,
    text: []const u8,
    caret_in: i64,
    at: i64,
) Allocator.Error!bool {
    if (key.len == 0) return false;
    if (std.mem.trim(u8, text, &std.ascii.whitespace).len == 0) return remove(gpa, state, key);
    var caret: usize = @intCast(std.math.clamp(caret_in, 0, @as(i64, @intCast(text.len))));
    while (caret > 0 and caret < text.len and !code_point_start(text[caret])) caret -= 1;
    const caret_u32: u32 = @intCast(caret);
    if (index_of(state, key)) |index| {
        const old = &state.drafts.items[index];
        const changed = !std.mem.eql(u8, old.text, text) or old.caret != caret_u32;
        if (!std.mem.eql(u8, old.text, text)) {
            const owned = try gpa.dupe(u8, text);
            gpa.free(old.text);
            old.text = owned;
        }
        old.caret = caret_u32;
        old.at = at;
        return changed;
    }
    try state.drafts.ensureUnusedCapacity(gpa, 1);
    const owned_key = try gpa.dupe(u8, key);
    errdefer gpa.free(owned_key);
    const owned_text = try gpa.dupe(u8, text);
    state.drafts.appendAssumeCapacity(.{
        .key = owned_key,
        .text = owned_text,
        .caret = caret_u32,
        .at = at,
    });
    return true;
}

fn code_point_start(byte: u8) bool {
    return byte & 0xc0 != 0x80;
}

pub fn total_cost(state: *const State) u64 {
    var sum: u64 = 0;
    for (state.drafts.items) |draft| sum += cost(draft.text);
    return sum;
}

/// A safe upper bound of the bytes text takes in state.json: a control character is \u00XX (6), a
/// quote or a backslash 2, a non-ASCII byte 3 (a code point past U+FFFF may be a 12-byte pair).
pub fn cost(text: []const u8) u64 {
    var sum: u64 = 0;
    for (text) |byte| {
        sum += if (byte < 0x20)
            6
        else if (byte == '"' or byte == '\\')
            2
        else if (byte >= 0x80)
            3
        else
            1;
    }
    return sum;
}
