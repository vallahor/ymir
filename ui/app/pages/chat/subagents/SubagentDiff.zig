//! The git counts of the open session's subagents, for the counts slot of their sidebar rows.
//! A count is the subagent's Diff view read (`vcs/diff` with the subagent) summed with the Diff
//! view's own rule (`count_result`), so a row and the view show the same numbers.
//! The rules follow the old app's lesson docs/lessons/subagent-view/sidebar-git-counts.md,
//! whose sidebar lost and changed its counts:
//! - A count stays published while the subagent keeps its identity (its start). Age, a failed
//!   read or a refresh that waits for its turn only mark it pending.
//! - A poll reads at most `READS_MAX` subagents: the most important due one first (running or
//!   cleaning, then ended within `RECENT_MS`, then the rest), then the one that waited longest.
//! - A gone worktree keeps its last count and is not read again.
const SubagentDiff = @This();

const std = @import("std");
const ymir_client = @import("ymir_client");
const subagent_tabs = @import("subagent_tabs.zig");
const sidebar_detail = @import("../../../layouts/sidebar/sidebar_detail.zig");
const diff_view = @import("../../diff/diff_view.zig");

const assert = std.debug.assert;
const RunId = subagent_tabs.RunId;
const changes = ymir_client.diff;
const wire = ymir_client.wire;

/// Bounded git-diff cache capacity (live and recent subagents take priority when the roster
/// exceeds this count).
pub const ENTRIES_MAX: u32 = 64;
/// Git reads per poll.
pub const READS_MAX = 1;
/// Age after which the count of an active or recent subagent is read again.
pub const REFRESH_MS: i64 = 5_000;
/// Age after which the count of an old subagent is read again.
pub const OLD_REFRESH_MS: i64 = 60_000;
/// A subagent that ended this recently is still recent (its tab may be open).
pub const RECENT_MS: i64 = 10 * 60_000;

/// How soon a subagent's count matters. Reads go to the lowest class first, so a busy sidebar
/// cannot starve a running subagent.
pub const Class = enum(u8) {
    active,
    recent,
    old,

    pub fn of(state: subagent_tabs.State, meta: *const subagent_tabs.Meta, now_ms: i64) Class {
        if (state == .running or meta.cleanup != .none) return .active;
        if (meta.ended_ms <= 0 or now_ms - meta.ended_ms <= RECENT_MS) return .recent;
        return .old;
    }

    fn refresh_ms(class: Class) i64 {
        return switch (class) {
            .active, .recent => REFRESH_MS,
            .old => OLD_REFRESH_MS,
        };
    }
};

/// The line counts of one Diff view read; the test files' share is kept apart, so the Diff
/// view's hide-tests switch needs no new read.
pub const Counts = struct {
    added: u32 = 0,
    deleted: u32 = 0,
    test_added: u32 = 0,
    test_deleted: u32 = 0,
    /// The subagent shares the main checkout: the counts are the shared tree's.
    shared: bool = false,
};

/// One subagent of a poll.
pub const Candidate = struct {
    id: []const u8,
    /// The subagent's identity: a new start is another run of the subagent.
    started_ms: i64,
    class: Class,

    pub fn of(
        id: []const u8,
        state: subagent_tabs.State,
        meta: *const subagent_tabs.Meta,
        now_ms: i64,
    ) Candidate {
        return .{ .id = id, .started_ms = meta.started_ms, .class = .of(state, meta, now_ms) };
    }
};

/// The outcome of one read.
pub const Read = union(enum) {
    counts: Counts,
    /// The read failed: the last count stays, pending.
    failed,
    /// The worktree is gone: the last count stays, and it is not read again.
    gone,
};

const Entry = struct {
    id: RunId,
    started_ms: i64,
    class: Class,
    /// The wall time of the last read, failed or not.
    read_at_ms: i64,
    counts: Counts,
    /// A read gave the counts.
    ready: bool,
    /// The last read failed.
    failed: bool,
    /// A refresh is due and this poll had no read left for it.
    waiting: bool,
    gone: bool,
};

entries: [ENTRIES_MAX]Entry = undefined,
count: u32 = 0,
/// A read or a pending mark changed the rows since `take_redraw`: the frame loop draws again.
redraw: bool = false,

/// Starts a poll over `candidates`, the roster in its order: it forgets the subagents that left
/// and the counts of a subagent that started again, returns the indexes of at most `READS_MAX`
/// due candidates to read (lowest class first, then the longest waiting), and marks each other
/// due subagent pending.
pub fn begin(
    cache: *SubagentDiff,
    candidates: []const Candidate,
    now_ms: i64,
    picks: *[READS_MAX]u32,
) []const u32 {
    assert(candidates.len <= ENTRIES_MAX);
    var kept: u32 = 0;
    while (kept < cache.count) {
        const entry = &cache.entries[kept];
        const same = if (listed(candidates, entry.id.get())) |candidate|
            candidate.started_ms == entry.started_ms
        else
            false;
        if (same) {
            kept += 1;
        } else {
            cache.count -= 1;
            cache.entries[kept] = cache.entries[cache.count];
            cache.redraw = true;
        }
    }
    for (candidates) |candidate| {
        const index = cache.find(candidate.id) orelse continue;
        cache.entries[index].class = candidate.class;
    }
    var picked: u32 = 0;
    while (picked < READS_MAX) : (picked += 1) {
        var best: ?u32 = null;
        for (candidates, 0..) |candidate, index| {
            const at: u32 = @intCast(index);
            if (!cache.due(candidate, now_ms)) continue;
            if (std.mem.findScalar(u32, picks[0..picked], at) != null) continue;
            if (best) |other| {
                if (!cache.before(candidate, candidates[other])) continue;
            }
            best = at;
        }
        picks[picked] = best orelse break;
    }
    for (candidates, 0..) |candidate, index| {
        const at: u32 = @intCast(index);
        if (!cache.due(candidate, now_ms)) continue;
        if (std.mem.findScalar(u32, picks[0..picked], at) != null) continue;
        const entry = cache.find(candidate.id) orelse continue;
        if (!cache.entries[entry].waiting) cache.redraw = true;
        cache.entries[entry].waiting = true;
    }
    return picks[0..picked];
}

fn listed(candidates: []const Candidate, id: []const u8) ?Candidate {
    for (candidates) |candidate| {
        if (std.mem.eql(u8, candidate.id, id)) return candidate;
    }
    return null;
}

fn find(cache: *const SubagentDiff, id: []const u8) ?u32 {
    for (cache.entries[0..cache.count], 0..) |*entry, index| {
        if (std.mem.eql(u8, entry.id.get(), id)) return @intCast(index);
    }
    return null;
}

/// Never read, or its count is older than its class's refresh; a gone worktree is never due.
fn due(cache: *const SubagentDiff, candidate: Candidate, now_ms: i64) bool {
    const index = cache.find(candidate.id) orelse return true;
    const entry = &cache.entries[index];
    if (entry.gone) return false;
    return now_ms - entry.read_at_ms >= candidate.class.refresh_ms();
}

/// Whether `a` is read before `b`: the lower class, then the one never read or read longest ago.
fn before(cache: *const SubagentDiff, a: Candidate, b: Candidate) bool {
    if (a.class != b.class) return @backingInt(a.class) < @backingInt(b.class);
    return cache.read_at(a.id) < cache.read_at(b.id);
}

/// The wall time of the last read of `id`; never read: the earliest.
fn read_at(cache: *const SubagentDiff, id: []const u8) i64 {
    const index = cache.find(id) orelse return std.math.minInt(i64);
    return cache.entries[index].read_at_ms;
}

/// The read of `candidate` at `now_ms`. A failed read or a gone worktree keeps the last count.
pub fn finish(cache: *SubagentDiff, candidate: Candidate, now_ms: i64, read: Read) void {
    const index = cache.find(candidate.id) orelse add: {
        assert(cache.count < ENTRIES_MAX);
        cache.entries[cache.count] = .{
            // The id comes from the roster, which checked its length.
            .id = RunId.from(candidate.id) catch unreachable,
            .started_ms = candidate.started_ms,
            .class = candidate.class,
            .read_at_ms = now_ms,
            .counts = .{},
            .ready = false,
            .failed = false,
            .waiting = false,
            .gone = false,
        };
        cache.count += 1;
        break :add cache.count - 1;
    };
    const entry = &cache.entries[index];
    assert(entry.started_ms == candidate.started_ms);
    entry.read_at_ms = now_ms;
    entry.waiting = false;
    switch (read) {
        .counts => |counts| {
            entry.counts = counts;
            entry.ready = true;
            entry.failed = false;
            entry.gone = false;
        },
        .failed => entry.failed = true,
        .gone => {
            entry.failed = false;
            entry.gone = true;
        },
    }
    cache.redraw = true;
}

/// True once after a poll changed the rows.
pub fn take_redraw(cache: *SubagentDiff) bool {
    const redraw = cache.redraw;
    cache.redraw = false;
    return redraw;
}

/// The counts of subagent `id` for its sidebar row, without the test files when `hide_tests`
/// (the Diff view's switch); null: no read gave them.
pub fn shown(
    cache: *const SubagentDiff,
    id: []const u8,
    hide_tests: bool,
) ?sidebar_detail.DiffCounts {
    const index = cache.find(id) orelse return null;
    const entry = &cache.entries[index];
    if (!entry.ready) return null;
    const counts = entry.counts;
    return .{
        .added = if (hide_tests) counts.added - counts.test_added else counts.added,
        .deleted = if (hide_tests) counts.deleted - counts.test_deleted else counts.deleted,
        .ready = true,
        .pending = entry.failed or entry.waiting,
        .shared = counts.shared,
    };
}

/// The counts of a `vcs/diff` reply by the Diff view's rule: the files it lists
/// (`files_from_result`, as `install_diff`) and their sums (`DiffView.totals`).
pub fn count_result(arena: std.mem.Allocator, result: wire.VcsDiffResult) changes.Error!Counts {
    const files = try changes.files_from_result(arena, result, diff_view.FILES_MAX);
    var counts: Counts = .{ .shared = result.shared };
    for (files.files) |file| {
        counts.added +|= file.add;
        counts.deleted +|= file.del;
        if (file.is_test) {
            counts.test_added +|= file.add;
            counts.test_deleted +|= file.del;
        }
    }
    // Keep subagent totals equal to Git's even when files or omitted exceed FILES_MAX.
    if (files.files.len == diff_view.FILES_MAX and result.files.len > diff_view.FILES_MAX) {
        for (result.files[diff_view.FILES_MAX..]) |item| {
            const add: u32 = if (item.added > 0)
                @intCast(@min(item.added, std.math.maxInt(u32)))
            else
                0;
            const del: u32 = if (item.deleted > 0)
                @intCast(@min(item.deleted, std.math.maxInt(u32)))
            else
                0;
            counts.added +|= add;
            counts.deleted +|= del;
            if (item.is_test) {
                counts.test_added +|= add;
                counts.test_deleted +|= del;
            }
        }
    }
    if (files.files.len == diff_view.FILES_MAX and result.omitted.len > 0) {
        for (result.omitted) |item| {
            var seen = false;
            for (files.files) |existing| {
                if (std.mem.eql(u8, existing.path, item.path)) {
                    seen = true;
                    break;
                }
            }
            if (!seen and result.files.len > diff_view.FILES_MAX) {
                for (result.files[diff_view.FILES_MAX..]) |existing| {
                    if (std.mem.eql(u8, existing.path, item.path)) {
                        seen = true;
                        break;
                    }
                }
            }
            if (seen) continue;
            const add: u32 = if (item.added > 0)
                @intCast(@min(item.added, std.math.maxInt(u32)))
            else
                0;
            const del: u32 = if (item.removed > 0)
                @intCast(@min(item.removed, std.math.maxInt(u32)))
            else
                0;
            counts.added +|= add;
            counts.deleted +|= del;
            if (item.is_test) {
                counts.test_added +|= add;
                counts.test_deleted +|= del;
            }
        }
    }
    return counts;
}

const testing = std.testing;

const NOW_MS: i64 = 1_800_000_000_000;

fn subagent(id: []const u8, class: Class) Candidate {
    return .{ .id = id, .started_ms = 1, .class = class };
}

const SOME: Counts = .{ .added = 4, .deleted = 2 };

/// One poll at `now_ms`: each picked candidate reads `read`. The number of reads.
fn poll_once(cache: *SubagentDiff, candidates: []const Candidate, now_ms: i64, read: Read) usize {
    var picks: [READS_MAX]u32 = undefined;
    const picked = cache.begin(candidates, now_ms, &picks);
    for (picked) |index| cache.finish(candidates[index], now_ms, read);
    return picked.len;
}

// no reference test: the old app's sidebar-git-counts lesson names the rule, its test is a
//   git fixture (see link_test.zig and host_test.zig)
test "subagent diff: a running subagent is read before recent and old ones; old ones wait longer" {
    var cache: SubagentDiff = .{};
    var candidates = [_]Candidate{
        subagent("old", .old), subagent("recent", .recent), subagent("run", .active),
    };
    var picks: [READS_MAX]u32 = undefined;
    const first = cache.begin(&candidates, NOW_MS, &picks);
    try testing.expectEqualSlices(u32, &.{2}, first);
    cache.finish(candidates[2], NOW_MS, .{ .counts = SOME });
    const second = cache.begin(&candidates, NOW_MS, &picks);
    try testing.expectEqualSlices(u32, &.{1}, second);
    cache.finish(candidates[1], NOW_MS, .{ .counts = SOME });
    // The old subagent waited for the higher-priority ones: it reads next.
    try testing.expectEqualSlices(u32, &.{0}, cache.begin(&candidates, NOW_MS, &picks));
    cache.finish(candidates[0], NOW_MS, .{ .counts = SOME });
    // After REFRESH_MS the active and recent subagents are due again; the old one is not.
    const later_active = cache.begin(&candidates, NOW_MS + REFRESH_MS, &picks);
    try testing.expectEqualSlices(u32, &.{2}, later_active);
    cache.finish(candidates[2], NOW_MS + REFRESH_MS, .{ .counts = SOME });
    const later_recent = cache.begin(&candidates, NOW_MS + REFRESH_MS, &picks);
    try testing.expectEqualSlices(u32, &.{1}, later_recent);
    cache.finish(candidates[1], NOW_MS + REFRESH_MS, .{ .counts = SOME });
    try testing.expectEqual(0, poll_once(&cache, &candidates, NOW_MS + REFRESH_MS, .failed));
    const old = candidates[0..1];
    try testing.expectEqual(1, poll_once(&cache, old, NOW_MS + OLD_REFRESH_MS, .failed));
}

test "subagent diff: a count stays while the start stays; a late or failed read marks it pending" {
    var cache: SubagentDiff = .{};
    const ids = [_][]const u8{ "w0", "w1", "w2", "w3" };
    var candidates: [ids.len]Candidate = undefined;
    for (&candidates, ids) |*candidate, id| candidate.* = subagent(id, .active);
    var now = NOW_MS;
    for (0..ids.len) |_| {
        try testing.expectEqual(1, poll_once(&cache, &candidates, now, .{ .counts = SOME }));
    }
    // All four are due; one read fits and fails. Every count stays: the read one failed, the
    // others wait for their turn.
    now += REFRESH_MS;
    try testing.expectEqual(1, poll_once(&cache, &candidates, now, .failed));
    for (ids) |id| {
        const counts = cache.shown(id, false) orelse return error.TestExpectedCounts;
        try testing.expectEqual(4, counts.added);
        try testing.expectEqual(2, counts.deleted);
        try testing.expect(counts.ready and counts.pending);
    }
    // The remaining three good reads clear their marks.
    for (0..3) |_| {
        try testing.expectEqual(1, poll_once(&cache, &candidates, now, .{ .counts = SOME }));
    }
    for (ids[1..]) |id| {
        const counts = cache.shown(id, false) orelse return error.TestExpectedCounts;
        try testing.expect(!counts.pending);
    }
    const next = now + REFRESH_MS;
    try testing.expectEqual(1, poll_once(&cache, &candidates, next, .{ .counts = SOME }));
    const first_counts = cache.shown(ids[0], false) orelse return error.TestExpectedCounts;
    try testing.expect(!first_counts.pending);
    // A new start is another run: its old count goes.
    candidates[0].started_ms = 2;
    var picks: [READS_MAX]u32 = undefined;
    _ = cache.begin(&candidates, now + REFRESH_MS, &picks);
    try testing.expectEqual(null, cache.shown("w0", false));
    // A subagent that left the roster leaves the cache.
    _ = cache.begin(&.{}, now, &picks);
    try testing.expectEqual(null, cache.shown("w1", false));
}

test "subagent diff: a gone worktree keeps its last count and is not read again" {
    var cache: SubagentDiff = .{};
    const candidates = [_]Candidate{subagent("w", .active)};
    try testing.expectEqual(1, poll_once(&cache, &candidates, NOW_MS, .{ .counts = SOME }));
    try testing.expectEqual(1, poll_once(&cache, &candidates, NOW_MS + REFRESH_MS, .gone));
    const kept = cache.shown("w", false) orelse return error.CountDropped;
    try testing.expectEqual(4, kept.added);
    try testing.expect(!kept.pending);
    try testing.expectEqual(0, poll_once(&cache, &candidates, NOW_MS + OLD_REFRESH_MS, .failed));
    // A read that never gave counts shows none.
    const fresh = [_]Candidate{subagent("new", .active)};
    try testing.expectEqual(1, poll_once(&cache, &fresh, NOW_MS, .failed));
    try testing.expectEqual(null, cache.shown("new", false));
}

test "subagent diff: hide-tests leaves the test files out of the shown count" {
    var cache: SubagentDiff = .{};
    const candidates = [_]Candidate{subagent("w", .active)};
    const counts: Counts = .{ .added = 949, .deleted = 33, .test_added = 9, .test_deleted = 3 };
    try testing.expectEqual(1, poll_once(&cache, &candidates, NOW_MS, .{ .counts = counts }));
    const all = cache.shown("w", false) orelse return error.TestExpectedCounts;
    try testing.expectEqual(949, all.added);
    try testing.expectEqual(33, all.deleted);
    const no_tests = cache.shown("w", true) orelse return error.TestExpectedCounts;
    try testing.expectEqual(940, no_tests.added);
    try testing.expectEqual(30, no_tests.deleted);
}

test "subagent diff: count_result sums omitted files and splits test counts" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const result: wire.VcsDiffResult = .{
        .diff = "diff --git a/src/a.zig b/src/a.zig\n--- a/src/a.zig\n+++ b/src/a.zig\n" ++
            "@@ -1,3 +1,4 @@\n-old1\n-old2\n-old3\n+n1\n+n2\n+n3\n+n4\n",
        .files = &.{
            .{ .path = "src/a.zig", .status = .modified, .added = 4, .deleted = 3 },
        },
        .omitted = &.{
            .{ .path = "src/big.zig", .added = 1200, .removed = 400 },
            .{ .path = "src/big_test.zig", .added = 50, .removed = 10, .is_test = true },
            .{ .path = "assets/logo.png", .binary = true },
        },
        .truncated = true,
    };
    const counts = try count_result(arena.allocator(), result);
    try testing.expectEqual(1254, counts.added);
    try testing.expectEqual(413, counts.deleted);
    try testing.expectEqual(50, counts.test_added);
    try testing.expectEqual(10, counts.test_deleted);

    var cache: SubagentDiff = .{};
    const candidates = [_]Candidate{subagent("w", .active)};
    try testing.expectEqual(1, poll_once(&cache, &candidates, NOW_MS, .{ .counts = counts }));
    const no_tests = cache.shown("w", true) orelse return error.TestExpectedCounts;
    try testing.expectEqual(1204, no_tests.added);
    try testing.expectEqual(403, no_tests.deleted);

    // Past FILES_MAX, extra omitted files still contribute to git totals.
    var many_files: [diff_view.FILES_MAX]wire.VcsDiffFile = undefined;
    for (&many_files, 0..) |*entry, i| {
        entry.* = .{
            .path = try std.fmt.allocPrint(arena.allocator(), "f_{d}.zig", .{i}),
            .status = .modified,
            .added = 1,
            .deleted = 0,
        };
    }
    const over = try count_result(arena.allocator(), .{
        .diff = "",
        .files = &many_files,
        .omitted = &.{
            .{ .path = "extra_a.zig", .added = 100, .removed = 20 },
            .{ .path = "extra_test.zig", .added = 7, .removed = 2, .is_test = true },
        },
        .truncated = true,
    });
    try testing.expectEqual(diff_view.FILES_MAX + 107, over.added);
    try testing.expectEqual(22, over.deleted);
    try testing.expectEqual(7, over.test_added);
    try testing.expectEqual(2, over.test_deleted);

    // Past FILES_MAX in stats_only replies (all entries in `files`, empty `diff`), overflow
    // entries in `files[FILES_MAX..]` still contribute to totals.
    var more_files: [diff_view.FILES_MAX + 2]wire.VcsDiffFile = undefined;
    for (more_files[0..diff_view.FILES_MAX], 0..) |*entry, i| {
        entry.* = .{
            .path = try std.fmt.allocPrint(arena.allocator(), "s_{d}.zig", .{i}),
            .status = .modified,
            .added = 1,
            .deleted = 0,
        };
    }
    more_files[diff_view.FILES_MAX] = .{
        .path = "overflow_src.zig",
        .status = .modified,
        .added = 40,
        .deleted = 10,
    };
    more_files[diff_view.FILES_MAX + 1] = .{
        .path = "overflow_test.zig",
        .status = .added,
        .is_test = true,
        .added = 12,
        .deleted = 3,
    };
    const over_stats = try count_result(arena.allocator(), .{
        .diff = "",
        .files = &more_files,
    });
    try testing.expectEqual(diff_view.FILES_MAX + 52, over_stats.added);
    try testing.expectEqual(13, over_stats.deleted);
    try testing.expectEqual(12, over_stats.test_added);
    try testing.expectEqual(3, over_stats.test_deleted);
}
