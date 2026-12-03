//! The live recorded-edit counts of the open session's workers, for the counts slot of their
//! sidebar rows. A worker's own transcript gives them: the same rows as the "All recorded edits"
//! source of its Diff tab. A transcript read is a wire call (a full snapshot), so the counts
//! stay cached per worker, and a poll reads at most `READS_MAX` changed transcripts, the oldest
//! read first (src/gui/app_worker_diff.odin:84-169 at a0301b53d). A changed worker behind
//! that budget keeps its counts so far, marked pending: a transcript only grows.
const WorkerDiff = @This();

const std = @import("std");
const ymir_client = @import("ymir_client");
const worker_tabs = @import("worker_tabs.zig");
const sidebar_detail = @import("sidebar_detail.zig");
const diff_view = @import("diff_view.zig");

const assert = std.debug.assert;
const RunId = worker_tabs.RunId;
const Timeline = ymir_client.timeline.Timeline;
const changes = ymir_client.diff;

/// The roster holds at most this many workers, so no entry is evicted for a listed worker
/// (the reference keeps 128 paths for all sessions).
pub const ENTRIES_MAX = worker_tabs.WORKERS_MAX;
/// Transcript reads per poll (WORKER_DIFF_READS, src/gui/app_worker_diff.odin:15).
pub const READS_MAX = 2;

/// What tells the client that a worker's transcript grew. The reference reads the newest
/// transcript row; on the wire, each model call changes the run's usage and the host then
/// sends `worker.updated` (server/src/workers/actor.zig `Shown`), and an end, a resume or a
/// state change changes the rest. An unchanged key needs no read.
pub const Key = struct {
    state: worker_tabs.State,
    started_ms: i64,
    ended_ms: i64,
    input: i64,
    output: i64,
    ctx_tokens: i64,

    pub fn of(state: worker_tabs.State, meta: *const worker_tabs.Meta) Key {
        return .{
            .state = state,
            .started_ms = meta.started_ms,
            .ended_ms = meta.ended_ms,
            .input = meta.input,
            .output = meta.output,
            .ctx_tokens = meta.ctx_tokens,
        };
    }
};

pub const Counts = struct {
    added: u32 = 0,
    deleted: u32 = 0,
};

/// One worker of a poll: its run id and its change key.
pub const Candidate = struct {
    id: []const u8,
    key: Key,
};

const Entry = struct {
    id: RunId,
    key: Key,
    /// The poll that last read the transcript.
    read_at: u64,
    counts: Counts,
    /// The counts come from a transcript read; false: the transcript did not read.
    ready: bool,
    /// The key changed after the read and the poll had no read left for it.
    pending: bool,
};

entries: [ENTRIES_MAX]Entry = undefined,
count: u32 = 0,
poll: u64 = 0,
/// Rotating tie priority: equal ages take turns (cursor, src/gui/app_worker_diff.odin:33).
cursor: u32 = 0,
/// A read or a pending mark changed the rows since `take_redraw`, or a changed worker waits
/// for the next poll: the frame loop draws again.
redraw: bool = false,

/// Starts a poll over `candidates`, the roster in its order: it forgets the workers that left,
/// returns the indexes of at most `READS_MAX` candidates to read (never read first, then the
/// oldest read), and marks each other changed worker pending.
pub fn begin(
    cache: *WorkerDiff,
    candidates: []const Candidate,
    picks: *[READS_MAX]u32,
) []const u32 {
    assert(candidates.len <= ENTRIES_MAX);
    cache.poll += 1;
    var kept: u32 = 0;
    while (kept < cache.count) {
        if (listed(candidates, cache.entries[kept].id.get())) {
            kept += 1;
        } else {
            cache.count -= 1;
            cache.entries[kept] = cache.entries[cache.count];
        }
    }
    const roster: u32 = @intCast(candidates.len);
    var picked: u32 = 0;
    while (picked < READS_MAX) : (picked += 1) {
        var best: ?u32 = null;
        var best_age: u64 = 0;
        var best_priority: u32 = 0;
        for (candidates, 0..) |candidate, index| {
            const at: u32 = @intCast(index);
            if (!cache.changed(candidate)) continue;
            if (std.mem.findScalar(u32, picks[0..picked], at) != null) continue;
            const age = if (cache.find(candidate.id)) |entry|
                cache.poll - cache.entries[entry].read_at
            else
                std.math.maxInt(u64);
            const priority = (at + roster - cache.cursor % roster) % roster;
            if (best == null or age > best_age or (age == best_age and priority < best_priority)) {
                best = at;
                best_age = age;
                best_priority = priority;
            }
        }
        picks[picked] = best orelse break;
    }
    if (picked > 0) cache.cursor = (picks[picked - 1] + 1) % roster;
    // A transcript only grows: the counts so far stay true, pending until the next read.
    for (candidates, 0..) |candidate, index| {
        const at: u32 = @intCast(index);
        if (!cache.changed(candidate)) continue;
        if (std.mem.findScalar(u32, picks[0..picked], at) != null) continue;
        cache.redraw = true;
        const entry = cache.find(candidate.id) orelse continue;
        cache.entries[entry].pending = cache.entries[entry].ready;
    }
    return picks[0..picked];
}

fn listed(candidates: []const Candidate, id: []const u8) bool {
    for (candidates) |candidate| {
        if (std.mem.eql(u8, candidate.id, id)) return true;
    }
    return false;
}

fn find(cache: *const WorkerDiff, id: []const u8) ?u32 {
    for (cache.entries[0..cache.count], 0..) |*entry, index| {
        if (std.mem.eql(u8, entry.id.get(), id)) return @intCast(index);
    }
    return null;
}

/// The worker was never read, or its transcript grew since the read.
fn changed(cache: *const WorkerDiff, candidate: Candidate) bool {
    const entry = cache.find(candidate.id) orelse return true;
    return !std.meta.eql(cache.entries[entry].key, candidate.key);
}

/// The read of `candidate`: its counts, or null when the transcript did not read.
pub fn finish(cache: *WorkerDiff, candidate: Candidate, counts: ?Counts) void {
    const index = cache.find(candidate.id) orelse add: {
        assert(cache.count < ENTRIES_MAX);
        cache.count += 1;
        break :add cache.count - 1;
    };
    cache.entries[index] = .{
        // The id comes from the roster, which checked its length.
        .id = RunId.from(candidate.id) catch unreachable,
        .key = candidate.key,
        .read_at = cache.poll,
        .counts = counts orelse .{},
        .ready = counts != null,
        .pending = false,
    };
    cache.redraw = true;
}

/// True once after a poll changed the rows or left a changed worker for the next poll.
pub fn take_redraw(cache: *WorkerDiff) bool {
    const redraw = cache.redraw;
    cache.redraw = false;
    return redraw;
}

/// The counts of worker `id` for its sidebar row; null: no transcript read gave them.
pub fn shown(cache: *const WorkerDiff, id: []const u8) ?sidebar_detail.DiffCounts {
    const index = cache.find(id) orelse return null;
    const entry = &cache.entries[index];
    if (!entry.ready) return null;
    return .{
        .added = entry.counts.added,
        .deleted = entry.counts.deleted,
        .ready = true,
        .pending = entry.pending,
    };
}

/// The recorded-edit totals of `source`, the same files as the Diff tab's recorded source.
pub fn recorded_counts(
    arena: std.mem.Allocator,
    source: *const Timeline,
    root: []const u8,
) changes.Error!Counts {
    const files = try changes.recorded_files(arena, source, root, diff_view.FILES_MAX);
    var counts: Counts = .{};
    for (files) |file| {
        counts.added +|= file.add;
        counts.deleted +|= file.del;
    }
    return counts;
}

const testing = std.testing;

fn key_at(input: i64) Key {
    return .{
        .state = .running,
        .started_ms = 1,
        .ended_ms = 0,
        .input = input,
        .output = 0,
        .ctx_tokens = 0,
    };
}

/// One poll: each picked candidate reads `counts`. The number of reads.
fn poll_once(cache: *WorkerDiff, candidates: []const Candidate, counts: Counts) usize {
    var picks: [READS_MAX]u32 = undefined;
    const picked = cache.begin(candidates, &picks);
    for (picked) |index| cache.finish(candidates[index], counts);
    return picked.len;
}

// reference: src/gui/app_worker_diff_test.odin:718
//   (test_worker_recorded_append_budget_preserves_counts)
test "worker diff: a poll reads at most two transcripts; the other changed ones keep counts" {
    var cache: WorkerDiff = .{};
    const ids = [_][]const u8{ "append-0", "append-1", "append-2", "append-3", "append-4" };
    var candidates: [ids.len]Candidate = undefined;
    for (&candidates, ids) |*candidate, id| candidate.* = .{ .id = id, .key = key_at(1) };
    const edits: Counts = .{ .added = 4, .deleted = 2 };
    try testing.expectEqual(2, poll_once(&cache, &candidates, edits));
    try testing.expectEqual(2, poll_once(&cache, &candidates, edits));
    try testing.expectEqual(1, poll_once(&cache, &candidates, edits));
    for (0..3) |_| {
        // Every producer appends before the next poll. Only two reads fit; the others keep
        // their counts, pending.
        for (&candidates) |*candidate| candidate.key.input += 1;
        try testing.expectEqual(2, poll_once(&cache, &candidates, edits));
        var provisional: u32 = 0;
        for (candidates) |candidate| {
            const counts = cache.shown(candidate.id) orelse return error.TestExpectedCounts;
            try testing.expect(counts.ready);
            try testing.expectEqual(4, counts.added);
            try testing.expectEqual(2, counts.deleted);
            if (counts.pending) provisional += 1;
        }
        try testing.expectEqual(3, provisional);
        for (0..3) |_| try testing.expect(poll_once(&cache, &candidates, edits) <= READS_MAX);
        for (candidates) |candidate| {
            const counts = cache.shown(candidate.id) orelse return error.TestExpectedCounts;
            try testing.expect(counts.ready and !counts.pending);
        }
    }
}

// reference: src/gui/app_worker_diff_test.odin:605
//   (test_worker_recorded_append_and_stable_ticks)
test "worker diff: the counts stay cached while the transcript did not grow" {
    var cache: WorkerDiff = .{};
    var candidates = [_]Candidate{.{ .id = "recorded", .key = key_at(1) }};
    try testing.expectEqual(1, poll_once(&cache, &candidates, .{ .added = 4, .deleted = 2 }));
    // Stable poll ticks read nothing: the change key is unchanged.
    var reads: usize = 0;
    for (0..20) |_| reads += poll_once(&cache, &candidates, .{ .added = 9, .deleted = 9 });
    try testing.expectEqual(0, reads);
    const kept = cache.shown("recorded") orelse return error.TestExpectedCounts;
    try testing.expectEqual(4, kept.added);
    try testing.expectEqual(2, kept.deleted);
    try testing.expect(kept.ready and !kept.pending);
    // An appended edit reads again.
    candidates[0].key.input += 1;
    try testing.expectEqual(1, poll_once(&cache, &candidates, .{ .added = 5, .deleted = 2 }));
    const grown = cache.shown("recorded") orelse return error.TestExpectedCounts;
    try testing.expectEqual(5, grown.added);
    try testing.expectEqual(2, grown.deleted);
}

// reference: src/gui/app_worker_diff_test.odin:271
//   (test_worker_recorded_missing_then_readable_and_same_length)
test "worker diff: a transcript that does not read gives no counts until it changes" {
    var cache: WorkerDiff = .{};
    var candidates = [_]Candidate{.{ .id = "recorded", .key = key_at(1) }};
    var picks: [READS_MAX]u32 = undefined;
    try testing.expectEqual(1, cache.begin(&candidates, &picks).len);
    cache.finish(candidates[0], null);
    // Missing is not a ready zero.
    try testing.expectEqual(null, cache.shown("recorded"));
    try testing.expectEqual(0, cache.begin(&candidates, &picks).len);
    candidates[0].key.state = .done;
    try testing.expectEqual(1, poll_once(&cache, &candidates, .{ .added = 4, .deleted = 2 }));
    const read = cache.shown("recorded") orelse return error.TestExpectedCounts;
    try testing.expectEqual(4, read.added);
    // A worker that left the roster leaves the cache.
    try testing.expectEqual(0, poll_once(&cache, &.{}, .{}));
    try testing.expectEqual(null, cache.shown("recorded"));
}
