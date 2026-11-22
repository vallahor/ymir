//! Composer drafts, one per session file (or "new:<cwd>" for a session with no file yet). They are
//! part of state.json: at most DRAFTS_MAX of DRAFT_MAX_BYTES each, and DRAFTS_TOTAL_MAX in all;
//! the least recently edited go first. An empty draft is no draft.

const std = @import("std");
const state_file = @import("state.zig");

const Allocator = std.mem.Allocator;
const State = state_file.State;
const assert = std.debug.assert;

pub const DRAFTS_MAX: u32 = 50;
pub const DRAFT_MAX_BYTES: u32 = 64 * 1024;
/// The drafts' size in state.json (escaped, see cost): a state.json over MAX_BYTES is not read.
pub const DRAFTS_TOTAL_MAX: u32 = 512 * 1024;
pub const NEW_PREFIX = "new:";

comptime {
    assert(DRAFTS_TOTAL_MAX <= state_file.MAX_BYTES / 2);
    assert(DRAFT_MAX_BYTES <= DRAFTS_TOTAL_MAX);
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

/// Stores the draft: text cut to DRAFT_MAX_BYTES on a code point, the caret clamped to it; blank
/// text removes it. True when what is saved changed (a new age alone is no change).
pub fn put(
    gpa: Allocator,
    state: *State,
    key: []const u8,
    text_in: []const u8,
    caret_in: i64,
    at: i64,
) Allocator.Error!bool {
    if (key.len == 0) return false;
    if (std.mem.trim(u8, text_in, &std.ascii.whitespace).len == 0) return remove(gpa, state, key);
    var length: usize = @min(text_in.len, DRAFT_MAX_BYTES);
    while (length > 0 and length < text_in.len and !code_point_start(text_in[length])) length -= 1;
    const text = text_in[0..length];
    var caret: usize = @intCast(std.math.clamp(caret_in, 0, @as(i64, @intCast(text.len))));
    while (caret > 0 and caret < text.len and !code_point_start(text[caret])) caret -= 1;
    const caret_u32: u32 = @intCast(caret);
    if (index_of(state, key)) |index| {
        const old = &state.drafts.items[index];
        var changed = !std.mem.eql(u8, old.text, text) or old.caret != caret_u32;
        if (!std.mem.eql(u8, old.text, text)) {
            const owned = try gpa.dupe(u8, text);
            gpa.free(old.text);
            old.text = owned;
        }
        old.caret = caret_u32;
        old.at = at;
        if (trim(gpa, state, key)) changed = true;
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
    _ = trim(gpa, state, key);
    return true;
}

fn code_point_start(byte: u8) bool {
    return byte & 0xc0 != 0x80;
}

/// Evicts the least recently edited drafts (never keep, the one just written) until the count and
/// the size are in bounds. True when one went.
fn trim(gpa: Allocator, state: *State, keep: []const u8) bool {
    var evicted = false;
    // Each pass removes one draft, so the loop ends within the count.
    for (0..state.drafts.items.len) |_| {
        if (state.drafts.items.len <= DRAFTS_MAX and total_cost(state) <= DRAFTS_TOTAL_MAX) break;
        const index = oldest(state, keep) orelse break;
        free(gpa, state.drafts.orderedRemove(index));
        evicted = true;
    }
    return evicted;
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

/// The least recently edited draft other than keep (the smaller key on equal ages).
fn oldest(state: *const State, keep: []const u8) ?u32 {
    var found: ?u32 = null;
    for (state.drafts.items, 0..) |draft, index| {
        if (std.mem.eql(u8, draft.key, keep)) continue;
        if (found) |best_index| {
            const best = state.drafts.items[best_index];
            const older = draft.at < best.at or (draft.at == best.at and std.mem.lessThan(
                u8,
                draft.key,
                best.key,
            ));
            if (!older) continue;
        }
        found = @intCast(index);
    }
    return found;
}
