//! Bounded LRU pool of warm session timelines and 150 ms cold-switch previous-frame hold state.
//!
//! Leaving a session moves its already-parsed `Timeline` into the pool (O(1) swap, zero clone).
//! Returning to a warm session restores it immediately with zero blocking IPC while a silent
//! background `session/subscribe` reconciles any missed events. On a cold miss, the pool tracks
//! a 150 ms previous-frame hold window so fast local switches avoid flashing an empty state.

const std = @import("std");
const ymir_client = @import("ymir_client");
const session_views = @import("session_views.zig");

const Allocator = std.mem.Allocator;
const Timeline = ymir_client.timeline.Timeline;
const Row = ymir_client.timeline.Row;
const CodeSpan = ymir_client.timeline.CodeSpan;
const wire = ymir_client.wire;
/// Maximum session id bytes accepted by the warm pool.
const SESSION_ID_MAX: usize = ymir_client.client.SESSION_ID_BYTES_MAX;
/// Default maximum warm sessions retained in memory.
pub const MAX_SESSIONS: usize = 12;
/// Default maximum heap byte budget across all warm sessions (32 MiB).
pub const MAX_BYTES: usize = 32 * 1024 * 1024;
/// Default duration (ms) to hold the previous session frame on a cold switch.
pub const HOLD_MS: u64 = 150;
/// Maximum session title bytes stored per warm entry.
pub const TITLE_BYTES_MAX: usize = 256;

pub const Config = struct {
    max_sessions: usize = MAX_SESSIONS,
    max_bytes: usize = MAX_BYTES,
    hold_ms: u64 = HOLD_MS,
};

pub const Metadata = struct {
    title: []const u8 = "",
    status: wire.SessionStatus = .idle,
    last_seq: i64 = 0,
};

pub const StoredMeta = struct {
    title_buf: [TITLE_BYTES_MAX]u8 = undefined,
    title_len: u16 = 0,
    status: wire.SessionStatus = .idle,
    last_seq: i64 = 0,

    pub fn from(meta: Metadata) StoredMeta {
        var out: StoredMeta = .{
            .status = meta.status,
            .last_seq = meta.last_seq,
        };
        out.set_title(meta.title);
        return out;
    }

    pub fn title(meta: *const StoredMeta) []const u8 {
        return meta.title_buf[0..meta.title_len];
    }

    pub fn set_title(meta: *StoredMeta, value: []const u8) void {
        const len = @min(value.len, meta.title_buf.len);
        @memcpy(meta.title_buf[0..len], value[0..len]);
        meta.title_len = @intCast(len);
    }
};

pub const Entry = struct {
    id: session_views.Id,
    timeline: Timeline,
    meta: StoredMeta,
    bytes: usize,

    pub fn deinit(entry: *Entry) void {
        entry.timeline.deinit();
        entry.* = undefined;
    }
};

/// Ownership transfer returned by `Pool.take`. Caller owns `timeline` and must free or swap it.
pub const Taken = struct {
    timeline: Timeline,
    meta: StoredMeta,
    bytes: usize,

    pub fn deinit(taken: *Taken) void {
        taken.timeline.deinit();
        taken.* = undefined;
    }
};

/// Tracks an in-flight cold session switch so the UI can hold the previous frame for up to
/// `hold_ms` (default 150 ms) before showing a loading state.
pub const ColdSwitchHold = struct {
    target: ?session_views.Id = null,
    previous: ?session_views.Id = null,
    hold_until_ms: u64 = 0,
};

/// Estimates the heap footprint retained by `timeline`, plus fixed entry overhead.
pub fn estimate_timeline_bytes(timeline: *const Timeline) usize {
    const row_bytes = timeline.rows.capacity * @sizeOf(Row);
    const store_bytes = @max(timeline.store.capacity, timeline.store.items.len);
    const span_bytes = timeline.code_spans.capacity * @sizeOf(CodeSpan);
    return @sizeOf(Entry) + row_bytes + store_bytes + span_bytes;
}

/// Bounded LRU cache of warm session timelines and cold-switch previous-frame hold state.
pub const Pool = struct {
    gpa: Allocator,
    config: Config = .{},
    /// LRU-ordered entries: index 0 is least recently used, tail is most recently used.
    entries: std.ArrayList(Entry) = .empty,
    total_bytes: usize = 0,
    hold: ColdSwitchHold = .{},

    pub fn init(gpa: Allocator) Pool {
        return .{ .gpa = gpa };
    }

    pub fn init_with(gpa: Allocator, config: Config) Pool {
        return .{ .gpa = gpa, .config = config };
    }

    pub fn deinit(pool: *Pool) void {
        pool.clear();
        pool.entries.deinit(pool.gpa);
        pool.* = undefined;
    }

    pub fn clear(pool: *Pool) void {
        for (pool.entries.items) |*entry| entry.deinit();
        pool.entries.clearRetainingCapacity();
        pool.total_bytes = 0;
    }

    pub fn count(pool: *const Pool) usize {
        return pool.entries.items.len;
    }

    pub fn bytes(pool: *const Pool) usize {
        return pool.total_bytes;
    }

    pub fn contains(pool: *const Pool, id: []const u8) bool {
        return pool.find_index(id) != null;
    }

    pub fn peek(pool: *const Pool, id: []const u8) ?*const Entry {
        const index = pool.find_index(id) orelse return null;
        return &pool.entries.items[index];
    }

    /// Promotes `id` to the MRU end without removing it. Returns false if `id` is not cached.
    pub fn touch(pool: *Pool, id: []const u8) bool {
        const index = pool.find_index(id) orelse return false;
        const last = pool.entries.items.len - 1;
        if (index != last) {
            const entry = pool.entries.orderedRemove(index);
            pool.entries.appendAssumeCapacity(entry);
        }
        return true;
    }

    /// Moves `timeline` into the warm pool under `id` at the MRU end, evicting LRU entries as
    /// needed to satisfy both `max_sessions` and `max_bytes`.
    ///
    /// On return (whether cached or rejected as oversized), `timeline.*` is reset to an empty
    /// `Timeline` owned by `pool.gpa`. Returns `true` if the entry was retained in the pool.
    pub fn put(
        pool: *Pool,
        id: []const u8,
        timeline: *Timeline,
        meta: Metadata,
    ) Allocator.Error!bool {
        if (id.len == 0 or id.len > SESSION_ID_MAX) {
            timeline.deinit();
            timeline.* = .init(pool.gpa);
            return false;
        }
        // Replace any existing entry for this session first so its bytes are freed before checking.
        _ = pool.evict(id);

        const entry_bytes = estimate_timeline_bytes(timeline);
        if (pool.config.max_sessions == 0 or entry_bytes > pool.config.max_bytes) {
            timeline.deinit();
            timeline.* = .init(pool.gpa);
            return false;
        }

        // Make room for one entry before moving ownership.
        try pool.entries.ensureUnusedCapacity(pool.gpa, 1);
        while (pool.entries.items.len >= pool.config.max_sessions or
            pool.total_bytes + entry_bytes > pool.config.max_bytes)
        {
            if (pool.entries.items.len == 0) break;
            pool.evict_index(0);
        }

        var moved: Timeline = .init(pool.gpa);
        std.mem.swap(Timeline, &moved, timeline);
        var stored_meta = StoredMeta.from(meta);
        if (stored_meta.last_seq == 0) stored_meta.last_seq = moved.last_seq;
        pool.entries.appendAssumeCapacity(.{
            .id = .of(id),
            .timeline = moved,
            .meta = stored_meta,
            .bytes = entry_bytes,
        });
        pool.total_bytes += entry_bytes;
        return true;
    }

    /// Removes and returns the cached entry for `id` (transferring ownership to the caller).
    pub fn take(pool: *Pool, id: []const u8) ?Taken {
        const index = pool.find_index(id) orelse return null;
        const entry = pool.entries.orderedRemove(index);
        pool.total_bytes -|= entry.bytes;
        return .{
            .timeline = entry.timeline,
            .meta = entry.meta,
            .bytes = entry.bytes,
        };
    }

    /// Evicts `id` from the pool, freeing its timeline buffers. Returns true if it was present.
    pub fn evict(pool: *Pool, id: []const u8) bool {
        const index = pool.find_index(id) orelse return false;
        pool.evict_index(index);
        return true;
    }

    /// Applies a live background wire event to a warm cached session so it stays fresh.
    /// Evicts the entry on `.resync` or any timeline error so a stale snapshot is never served.
    /// Returns true if the pool state changed.
    pub fn apply_live_event(pool: *Pool, scratch: Allocator, event: wire.Event) bool {
        const index = pool.find_index(event.session) orelse return false;
        if (event.type == .resync) {
            pool.evict_index(index);
            return true;
        }
        var entry = &pool.entries.items[index];
        if (event.seq) |seq| {
            if (seq <= entry.timeline.last_seq) return false;
        }
        if (event.type == .@"session.updated") {
            if (std.json.parseFromValueLeaky(
                wire.SessionUpdatedData,
                scratch,
                event.data,
                .{ .ignore_unknown_fields = true },
            )) |data| {
                if (data.title) |title| entry.meta.set_title(title);
                if (data.status) |status| entry.meta.status = status;
            } else |_| {}
        }
        const change = entry.timeline.apply(scratch, event) catch {
            pool.evict_index(index);
            return true;
        };
        if (change == .resync) {
            pool.evict_index(index);
            return true;
        }
        entry.meta.last_seq = entry.timeline.last_seq;
        entry.meta.status = entry.timeline.session_status;
        const next_bytes = estimate_timeline_bytes(&entry.timeline);
        pool.total_bytes = pool.total_bytes -| entry.bytes + next_bytes;
        entry.bytes = next_bytes;

        // If this entry grew past the pool budget, evict it or older LRU entries.
        if (next_bytes > pool.config.max_bytes) {
            pool.evict_index(index);
            return true;
        }
        while (pool.total_bytes > pool.config.max_bytes and pool.entries.items.len > 1) {
            const victim: usize = if (index == 0) 1 else 0;
            pool.evict_index(victim);
        }
        return change == .applied;
    }

    /// Releases cached sessions in response to OS memory pressure.
    /// Under `.critical` (`critical == true`), all entries are evicted.
    /// Under `.warn` (`critical == false`), the oldest half of entries (at least one) is evicted
    /// and total bytes are reduced to at most half of `max_bytes`.
    /// Returns the number of estimated bytes freed.
    pub fn trim_under_pressure(pool: *Pool, critical: bool) usize {
        const before = pool.total_bytes;
        if (critical) {
            pool.clear();
            return before;
        }
        if (pool.entries.items.len == 0) return 0;
        const target_count = pool.entries.items.len / 2;
        const target_bytes = pool.config.max_bytes / 2;
        while (pool.entries.items.len > target_count or
            (pool.entries.items.len > 0 and pool.total_bytes > target_bytes))
        {
            pool.evict_index(0);
        }
        return before -| pool.total_bytes;
    }

    /// Commits a cold-switch destination and arms the previous-frame hold window (`now + hold_ms`).
    pub fn begin_cold_switch(
        pool: *Pool,
        previous_id: ?[]const u8,
        target_id: []const u8,
        now_ms: u64,
    ) void {
        if (target_id.len == 0 or target_id.len > SESSION_ID_MAX) {
            pool.cancel_hold();
            return;
        }
        const prev: ?session_views.Id = if (previous_id) |p| blk: {
            if (p.len == 0 or p.len > SESSION_ID_MAX) break :blk null;
            if (std.mem.eql(u8, p, target_id)) break :blk null;
            break :blk .of(p);
        } else null;
        pool.hold = .{
            .target = .of(target_id),
            .previous = prev,
            .hold_until_ms = if (prev != null) now_ms +| pool.config.hold_ms else 0,
        };
    }

    /// True while a cold switch is active and `now_ms` is still within the hold window.
    pub fn should_hold_previous(pool: *const Pool, now_ms: u64) bool {
        if (pool.hold.target == null or pool.hold.previous == null) return false;
        return now_ms < pool.hold.hold_until_ms;
    }

    /// Remaining hold milliseconds for frame wake scheduling, or null if not holding.
    pub fn hold_remaining_ms(pool: *const Pool, now_ms: u64) ?u32 {
        if (!pool.should_hold_previous(now_ms)) return null;
        return @intCast(@min(pool.hold.hold_until_ms - now_ms, std.math.maxInt(u32)));
    }

    /// Returns the committed cold-switch destination session id, if any.
    pub fn pending_target(pool: *const Pool) ?[]const u8 {
        const target = &(pool.hold.target orelse return null);
        return target.text();
    }

    /// Returns the previous session id whose frame is being held, if any.
    pub fn held_previous(pool: *const Pool) ?[]const u8 {
        const prev = &(pool.hold.previous orelse return null);
        return prev.text();
    }

    /// Clears the cold-switch hold if it was waiting for `session_id`.
    pub fn complete_cold_switch(pool: *Pool, session_id: []const u8) void {
        const target = &(pool.hold.target orelse return);
        if (std.mem.eql(u8, target.text(), session_id)) pool.cancel_hold();
    }

    /// Cancels any active cold-switch hold state.
    pub fn cancel_hold(pool: *Pool) void {
        pool.hold = .{};
    }

    fn find_index(pool: *const Pool, id: []const u8) ?usize {
        for (pool.entries.items, 0..) |*entry, index| {
            if (std.mem.eql(u8, entry.id.text(), id)) return index;
        }
        return null;
    }

    fn evict_index(pool: *Pool, index: usize) void {
        var removed = pool.entries.orderedRemove(index);
        pool.total_bytes -|= removed.bytes;
        removed.deinit();
    }
};

const testing = std.testing;

fn make_timeline(gpa: Allocator, text: []const u8, seq: i64) !Timeline {
    var tl: Timeline = .init(gpa);
    errdefer tl.deinit();
    try tl.set_document(text, &.{});
    tl.last_seq = seq;
    return tl;
}

test "warm_session: LRU promotion keeps touched entries and evicts oldest past max_sessions" {
    const gpa = testing.allocator;
    var pool: Pool = .init_with(gpa, .{ .max_sessions = 3, .max_bytes = MAX_BYTES });
    defer pool.deinit();

    var tl_a = try make_timeline(gpa, "alpha", 1);
    defer tl_a.deinit();
    var tl_b = try make_timeline(gpa, "beta", 2);
    defer tl_b.deinit();
    var tl_c = try make_timeline(gpa, "gamma", 3);
    defer tl_c.deinit();
    var tl_d = try make_timeline(gpa, "delta", 4);
    defer tl_d.deinit();

    try testing.expect(try pool.put("s_a", &tl_a, .{ .title = "A", .last_seq = 1 }));
    try testing.expect(try pool.put("s_b", &tl_b, .{ .title = "B", .last_seq = 2 }));
    try testing.expect(try pool.put("s_c", &tl_c, .{ .title = "C", .last_seq = 3 }));
    try testing.expectEqual(@as(usize, 3), pool.count());

    // Promote s_a to MRU so s_b becomes LRU.
    try testing.expect(pool.touch("s_a"));
    try testing.expect(!pool.touch("s_missing"));

    // Inserting s_d evicts s_b (the LRU entry), keeping s_c, s_a, s_d.
    try testing.expect(try pool.put("s_d", &tl_d, .{ .title = "D", .last_seq = 4 }));
    try testing.expectEqual(@as(usize, 3), pool.count());
    try testing.expect(!pool.contains("s_b"));
    try testing.expect(pool.contains("s_a"));
    try testing.expect(pool.contains("s_c"));
    try testing.expect(pool.contains("s_d"));

    var taken = pool.take("s_a").?;
    defer taken.deinit();
    try testing.expectEqualStrings("A", taken.meta.title());
    try testing.expectEqual(@as(i64, 1), taken.meta.last_seq);
    try testing.expectEqualStrings("alpha", taken.timeline.row(0).body);
    try testing.expectEqual(@as(usize, 2), pool.count());
}

test "warm_session: byte budget evicts LRU entries and rejects oversized single entry" {
    const gpa = testing.allocator;
    var sample = try make_timeline(gpa, "1234567890", 1);
    const one_bytes = estimate_timeline_bytes(&sample);
    sample.deinit();

    // Budget fits 2 entries, not 3.
    var pool: Pool = .init_with(gpa, .{
        .max_sessions = 12,
        .max_bytes = one_bytes * 2 + 64,
    });
    defer pool.deinit();

    var tl1 = try make_timeline(gpa, "1234567890", 1);
    defer tl1.deinit();
    var tl2 = try make_timeline(gpa, "1234567890", 2);
    defer tl2.deinit();
    var tl3 = try make_timeline(gpa, "1234567890", 3);
    defer tl3.deinit();

    try testing.expect(try pool.put("s_1", &tl1, .{ .last_seq = 1 }));
    try testing.expect(try pool.put("s_2", &tl2, .{ .last_seq = 2 }));
    try testing.expectEqual(@as(usize, 2), pool.count());

    // Third entry exceeds byte budget and evicts s_1.
    try testing.expect(try pool.put("s_3", &tl3, .{ .last_seq = 3 }));
    try testing.expectEqual(@as(usize, 2), pool.count());
    try testing.expect(!pool.contains("s_1"));
    try testing.expect(pool.contains("s_2"));
    try testing.expect(pool.contains("s_3"));
    try testing.expect(pool.bytes() <= pool.config.max_bytes);

    // Oversized entry exceeding max_bytes is not retained and does not leak.
    const big_text = try gpa.alloc(u8, one_bytes * 4);
    defer gpa.free(big_text);
    @memset(big_text, 'x');
    var tl_big = try make_timeline(gpa, big_text, 4);
    defer tl_big.deinit();
    try testing.expect(!try pool.put("s_big", &tl_big, .{ .last_seq = 4 }));
    try testing.expect(!pool.contains("s_big"));
    try testing.expectEqual(@as(usize, 2), pool.count());
}

test "warm_session: trim_under_pressure halves on warn and clears on critical" {
    const gpa = testing.allocator;
    var pool: Pool = .init_with(gpa, .{ .max_sessions = 12, .max_bytes = MAX_BYTES });
    defer pool.deinit();

    const ids = [_][]const u8{ "s_1", "s_2", "s_3", "s_4" };
    for (ids, 1..) |id, seq| {
        var tl = try make_timeline(gpa, "hello warm cache", @intCast(seq));
        defer tl.deinit();
        try testing.expect(try pool.put(id, &tl, .{ .last_seq = @intCast(seq) }));
    }
    try testing.expectEqual(@as(usize, 4), pool.count());

    // Warn trims oldest half (s_1, s_2), keeping MRU half (s_3, s_4).
    const freed_warn = pool.trim_under_pressure(false);
    try testing.expect(freed_warn > 0);
    try testing.expectEqual(@as(usize, 2), pool.count());
    try testing.expect(!pool.contains("s_1"));
    try testing.expect(!pool.contains("s_2"));
    try testing.expect(pool.contains("s_3"));
    try testing.expect(pool.contains("s_4"));

    // Critical evicts all remaining entries.
    const freed_crit = pool.trim_under_pressure(true);
    try testing.expect(freed_crit > 0);
    try testing.expectEqual(@as(usize, 0), pool.count());
    try testing.expectEqual(@as(usize, 0), pool.bytes());
}

test "warm_session: live events update cached entry and resync or evict drops it" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var pool: Pool = .init(gpa);
    defer pool.deinit();

    var tl = try make_timeline(gpa, "initial", 1);
    defer tl.deinit();
    try testing.expect(try pool.put("s_live", &tl, .{ .title = "Old", .last_seq = 1 }));
    const ev_item = try std.json.parseFromSliceLeaky(wire.Event, arena.allocator(),
        \\{"session":"s_live","seq":2,"type":"item.completed",
        \\ "data":{"id":"i_2","kind":"agent_message","status":"completed",
        \\ "data":{"text":"Updated live"}}}
    , .{ .ignore_unknown_fields = true });
    try testing.expect(pool.apply_live_event(arena.allocator(), ev_item));
    const entry = pool.peek("s_live").?;
    try testing.expectEqual(@as(u32, 2), entry.timeline.row_count());
    try testing.expectEqualStrings("Updated live", entry.timeline.row(1).body);

    // A resync event evicts the cached session so reopen fetches a clean snapshot.
    const ev_resync: wire.Event = .{
        .session = "s_live",
        .seq = 5,
        .type = .resync,
        .data = .null,
    };
    try testing.expect(pool.apply_live_event(arena.allocator(), ev_resync));
    try testing.expect(!pool.contains("s_live"));
}

test "warm_session: 150 ms cold-switch hold expires cleanly and supports cancellation" {
    const gpa = testing.allocator;
    var pool: Pool = .init(gpa);
    defer pool.deinit();

    try testing.expect(!pool.should_hold_previous(1000));
    try testing.expectEqual(@as(?u32, null), pool.hold_remaining_ms(1000));

    // Cold switch from s_prev -> s_next at t = 1000 ms arms hold until 1150 ms.
    pool.begin_cold_switch("s_prev", "s_next", 1000);
    try testing.expectEqualStrings("s_next", pool.pending_target().?);
    try testing.expectEqualStrings("s_prev", pool.held_previous().?);
    try testing.expect(pool.should_hold_previous(1000));
    try testing.expect(pool.should_hold_previous(1149));
    try testing.expectEqual(@as(?u32, 1), pool.hold_remaining_ms(1149));

    // At exactly 1150 ms, the hold expires.
    try testing.expect(!pool.should_hold_previous(1150));
    try testing.expectEqual(@as(?u32, null), pool.hold_remaining_ms(1150));

    // Completing a different session does not cancel the active hold.
    pool.begin_cold_switch("s_prev", "s_next", 2000);
    pool.complete_cold_switch("s_other");
    try testing.expect(pool.should_hold_previous(2050));

    // Completing the destination session clears the hold immediately.
    pool.complete_cold_switch("s_next");
    try testing.expect(!pool.should_hold_previous(2050));
    try testing.expectEqual(@as(?[]const u8, null), pool.pending_target());

    // Explicit cancel clears an active hold.
    pool.begin_cold_switch("s_prev", "s_next", 3000);
    pool.cancel_hold();
    try testing.expect(!pool.should_hold_previous(3010));

    // Cold open with no previous session commits target but does not hold a previous frame.
    pool.begin_cold_switch(null, "s_first", 4000);
    try testing.expectEqualStrings("s_first", pool.pending_target().?);
    try testing.expect(!pool.should_hold_previous(4000));
}
