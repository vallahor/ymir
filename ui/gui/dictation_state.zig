//! Pure-Zig dictation state machines: growable 5-minute PCM sample buffer with a 4:45 soft
//! warning, warm recognizer cache lifecycle with a 10-minute idle unload timer, and interim
//! transcript snapshot state. Kept free of SDL so GUI unit tests run without linking SDL.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const RATE: usize = 16_000;
pub const MAX_SECONDS: usize = 5 * 60;
pub const SAMPLES_MAX: usize = MAX_SECONDS * RATE;
pub const WARNING_SECONDS: usize = 4 * 60 + 45;
pub const WARNING_SAMPLES: usize = WARNING_SECONDS * RATE;
pub const INITIAL_CAPACITY: usize = 16 * RATE;
pub const IDLE_UNLOAD_MS: u64 = 10 * 60 * 1000;
pub const INTERIM_INTERVAL_MS: u64 = 1_500;
pub const INTERIM_MIN_SAMPLES: usize = RATE / 2;

/// Growable f32 PCM sample buffer bounded at 5 minutes with a one-shot soft warning at 4:45.
pub const SampleBuffer = struct {
    items: []f32 = &.{},
    len: usize = 0,
    max_samples: usize = SAMPLES_MAX,
    warning_samples: usize = WARNING_SAMPLES,
    warning_triggered: bool = false,
    warning_pending: bool = false,

    pub fn deinit(self: *SampleBuffer, gpa: Allocator) void {
        gpa.free(self.items);
        self.* = .{};
    }

    /// Resets recording length and warning flags while keeping allocated capacity for reuse.
    pub fn reset(self: *SampleBuffer) void {
        self.len = 0;
        self.warning_triggered = false;
        self.warning_pending = false;
    }

    pub fn slice(self: *const SampleBuffer) []const f32 {
        return self.items[0..self.len];
    }

    pub fn is_full(self: *const SampleBuffer) bool {
        return self.len >= self.max_samples;
    }

    pub fn remaining(self: *const SampleBuffer) usize {
        return self.max_samples -| self.len;
    }

    /// Reserves writable space for at least `min_free` samples (clamped to `max_samples`),
    /// returning the available tail slice for audio capture.
    pub fn reserve_for_read(
        self: *SampleBuffer,
        gpa: Allocator,
        min_free: usize,
    ) Allocator.Error![]f32 {
        const rem = self.remaining();
        if (rem == 0) return &.{};
        const want = @min(@max(min_free, 1), rem);
        if (self.items.len < self.len + want) {
            var next_cap = if (self.items.len == 0)
                @min(INITIAL_CAPACITY, self.max_samples)
            else
                self.items.len;
            while (next_cap < self.len + want) {
                const doubled = next_cap *| 2;
                next_cap = @min(@max(doubled, self.len + want), self.max_samples);
            }
            self.items = try gpa.realloc(self.items, next_cap);
        }
        const avail_end = @min(self.items.len, self.max_samples);
        return self.items[self.len..avail_end];
    }

    /// Commits `added` samples written into the slice returned by `reserve_for_read`.
    pub fn commit(self: *SampleBuffer, added: usize) void {
        self.len = @min(self.len + added, self.max_samples);
        if (!self.warning_triggered and self.len >= self.warning_samples) {
            self.warning_triggered = true;
            self.warning_pending = true;
        }
    }

    /// Appends `data` up to `max_samples`, growing the buffer as needed. Returns samples copied.
    pub fn append_slice(
        self: *SampleBuffer,
        gpa: Allocator,
        data: []const f32,
    ) Allocator.Error!usize {
        if (data.len == 0) return 0;
        const dst = try self.reserve_for_read(gpa, data.len);
        const n = @min(dst.len, data.len);
        if (n > 0) {
            @memcpy(dst[0..n], data[0..n]);
            self.commit(n);
        }
        return n;
    }

    /// One-shot trigger that returns true once after recording crosses the 4:45 threshold.
    pub fn take_duration_warning(self: *SampleBuffer) bool {
        if (!self.warning_pending) return false;
        self.warning_pending = false;
        return true;
    }
};

/// Tracks a cached recognizer's identity and idle expiration timestamp.
pub fn WarmTracker(comptime Key: type) type {
    return struct {
        const Self = @This();

        loaded: bool = false,
        key: Key = undefined,
        last_used_ms: u64 = 0,
        idle_unload_ms: u64 = IDLE_UNLOAD_MS,

        pub fn matches(self: *const Self, key: Key) bool {
            return self.loaded and std.meta.eql(self.key, key);
        }

        pub fn mark_loaded(self: *Self, key: Key, now_ms: u64) void {
            self.loaded = true;
            self.key = key;
            self.last_used_ms = now_ms;
        }

        pub fn touch(self: *Self, now_ms: u64) void {
            if (self.loaded) self.last_used_ms = now_ms;
        }

        pub fn should_unload(self: *const Self, now_ms: u64) bool {
            return self.loaded and (now_ms -| self.last_used_ms >= self.idle_unload_ms);
        }

        pub fn mark_unloaded(self: *Self) void {
            self.loaded = false;
            self.last_used_ms = 0;
        }
    };
}

/// Manages periodic interim transcript snapshots with generation-based stale result rejection.
pub const InterimState = struct {
    text_buf: []u8 = &.{},
    generation: u64 = 0,
    last_request_ms: u64 = 0,
    last_sample_count: usize = 0,
    interval_ms: u64 = INTERIM_INTERVAL_MS,
    min_samples: usize = INTERIM_MIN_SAMPLES,

    pub fn deinit(self: *InterimState, gpa: Allocator) void {
        gpa.free(self.text_buf);
        self.* = .{};
    }

    pub fn text(self: *const InterimState) []const u8 {
        return self.text_buf;
    }

    /// Begins a new recording session: clears text and advances generation.
    pub fn begin(self: *InterimState, gpa: Allocator, now_ms: u64) void {
        self.clear(gpa);
        self.last_request_ms = now_ms;
        self.last_sample_count = 0;
    }

    /// Clears interim text and bumps generation so any in-flight decode result is ignored.
    pub fn clear(self: *InterimState, gpa: Allocator) void {
        gpa.free(self.text_buf);
        self.text_buf = &.{};
        self.generation +%= 1;
        self.last_sample_count = 0;
    }

    /// Returns true when enough time and new audio have accumulated to launch an interim decode.
    pub fn should_request(
        self: *const InterimState,
        now_ms: u64,
        sample_count: usize,
        in_flight: bool,
    ) bool {
        if (in_flight) return false;
        if (sample_count < self.min_samples) return false;
        if (sample_count <= self.last_sample_count) return false;
        return now_ms -| self.last_request_ms >= self.interval_ms;
    }

    /// Records that an interim request was launched and returns the generation token to match.
    pub fn note_requested(self: *InterimState, now_ms: u64, sample_count: usize) u64 {
        self.last_request_ms = now_ms;
        self.last_sample_count = sample_count;
        return self.generation;
    }

    /// Applies a completed interim transcript if its generation still matches.
    /// Takes ownership of `words` (frees it if stale or replaces the previous buffer).
    /// Returns true if the displayed interim text changed.
    pub fn apply(self: *InterimState, gpa: Allocator, generation: u64, words: []u8) bool {
        if (generation != self.generation) {
            gpa.free(words);
            return false;
        }
        if (std.mem.eql(u8, self.text_buf, words)) {
            gpa.free(words);
            return false;
        }
        gpa.free(self.text_buf);
        self.text_buf = words;
        return true;
    }
};

test "dictation sample buffer grows past 30s, warns once at 4:45, and caps at 5:00" {
    const gpa = std.testing.allocator;
    var buf: SampleBuffer = .{};
    defer buf.deinit(gpa);

    // 45 seconds of synthetic audio (> old 30s cap).
    var chunk: [RATE]f32 = @splat(0.25);
    for (0..45) |_| {
        const added = try buf.append_slice(gpa, &chunk);
        try std.testing.expectEqual(RATE, added);
    }
    try std.testing.expectEqual(45 * RATE, buf.len);
    try std.testing.expect(!buf.take_duration_warning());
    try std.testing.expect(!buf.is_full());

    // Advance up to 4:44 (284s): still no warning.
    for (45..284) |_| {
        _ = try buf.append_slice(gpa, &chunk);
    }
    try std.testing.expectEqual(284 * RATE, buf.len);
    try std.testing.expect(!buf.take_duration_warning());

    // Cross 4:45 (285s): one-shot warning triggers once.
    _ = try buf.append_slice(gpa, &chunk);
    try std.testing.expectEqual(WARNING_SAMPLES, buf.len);
    try std.testing.expect(buf.take_duration_warning());
    try std.testing.expect(!buf.take_duration_warning());

    // Advance to 5:00 (300s): reaches cap, no second warning, extra audio dropped.
    for (285..305) |_| {
        _ = try buf.append_slice(gpa, &chunk);
    }
    try std.testing.expectEqual(SAMPLES_MAX, buf.len);
    try std.testing.expect(buf.is_full());
    try std.testing.expect(!buf.take_duration_warning());

    // Reset prepares for the next recording and re-arms the 4:45 warning.
    buf.reset();
    try std.testing.expectEqual(@as(usize, 0), buf.len);
    try std.testing.expect(!buf.is_full());
    try std.testing.expect(!buf.take_duration_warning());
}

test "dictation warm tracker reuses loaded recognizer and unloads after 10 minutes idle" {
    const Key = struct { model: u8, lang: u8 };
    const MockEngine = struct {
        tracker: WarmTracker(Key) = .{},
        loads: usize = 0,
        unloads: usize = 0,
        decodes: usize = 0,

        fn decode(self: *@This(), key: Key, now_ms: u64) void {
            if (!self.tracker.matches(key)) {
                if (self.tracker.loaded) self.unloads += 1;
                self.loads += 1;
                self.tracker.mark_loaded(key, now_ms);
            } else {
                self.tracker.touch(now_ms);
            }
            self.decodes += 1;
        }

        fn tick_idle(self: *@This(), now_ms: u64) bool {
            if (!self.tracker.should_unload(now_ms)) return false;
            self.unloads += 1;
            self.tracker.mark_unloaded();
            return true;
        }
    };

    var engine: MockEngine = .{};
    const k1: Key = .{ .model = 1, .lang = 0 };
    const k2: Key = .{ .model = 2, .lang = 0 };

    // First recording loads model.
    engine.decode(k1, 1_000);
    try std.testing.expectEqual(@as(usize, 1), engine.loads);
    try std.testing.expectEqual(@as(usize, 0), engine.unloads);

    // Second recording with same key reuses warm model without reloading.
    engine.decode(k1, 60_000);
    try std.testing.expectEqual(@as(usize, 1), engine.loads);
    try std.testing.expectEqual(@as(usize, 2), engine.decodes);

    // Idle check at 9m 59s after last use: still warm.
    try std.testing.expect(!engine.tick_idle(60_000 + IDLE_UNLOAD_MS - 1));
    try std.testing.expect(engine.tracker.loaded);
    try std.testing.expectEqual(@as(usize, 0), engine.unloads);

    // Idle check at 10m 00s after last use: unloads.
    try std.testing.expect(engine.tick_idle(60_000 + IDLE_UNLOAD_MS));
    try std.testing.expect(!engine.tracker.loaded);
    try std.testing.expectEqual(@as(usize, 1), engine.unloads);

    // Subsequent decode reloads, and switching key unloads old + loads new.
    engine.decode(k1, 700_000);
    try std.testing.expectEqual(@as(usize, 2), engine.loads);
    engine.decode(k2, 705_000);
    try std.testing.expectEqual(@as(usize, 3), engine.loads);
    try std.testing.expectEqual(@as(usize, 2), engine.unloads);
}

test "dictation interim state updates periodically and clears cleanly on cancel" {
    const gpa = std.testing.allocator;
    var interim: InterimState = .{};
    defer interim.deinit(gpa);

    interim.begin(gpa, 1_000);
    try std.testing.expectEqualStrings("", interim.text());
    try std.testing.expect(!interim.should_request(1_500, INTERIM_MIN_SAMPLES, false));
    try std.testing.expect(!interim.should_request(3_000, INTERIM_MIN_SAMPLES - 1, false));
    try std.testing.expect(interim.should_request(2_500, INTERIM_MIN_SAMPLES, false));

    const gen1 = interim.note_requested(2_500, INTERIM_MIN_SAMPLES);
    try std.testing.expect(!interim.should_request(4_000, INTERIM_MIN_SAMPLES * 2, true));
    try std.testing.expect(interim.apply(gpa, gen1, try gpa.dupe(u8, "hello world")));
    try std.testing.expectEqualStrings("hello world", interim.text());

    // Launch a second interim decode, then cancel before it returns.
    const gen2 = interim.note_requested(4_500, INTERIM_MIN_SAMPLES * 2);
    interim.clear(gpa);
    try std.testing.expectEqualStrings("", interim.text());

    // Stale result from canceled recording is discarded and freed without leak.
    try std.testing.expect(!interim.apply(gpa, gen2, try gpa.dupe(u8, "stale text")));
    try std.testing.expectEqualStrings("", interim.text());
}
