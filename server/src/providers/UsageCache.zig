//! Session-local storage for the selected provider account, with one refresh in flight.
const UsageCache = @This();
const std = @import("std");
const Clock = @import("../clock.zig").Clock;
const Snapshot = @import("UsageSnapshot.zig");

pub const PROVIDER_BYTES_MAX = 64;
/// A read every 30 minutes; none while the last good or refused read is younger. The Claude
/// endpoint answers 429 to bursts (reference: src/gui/app_usage.odin:22-29).
pub const TTL_MS = 30 * 60_000;
/// Match the 10 s read limit of the usage probe (reference: src/agent/usage_read.odin:130)
/// and the Antigravity CLI probe so slow TLS and Keychain reads still land.
pub const READ_TIMEOUT_MS = 10_000;
/// After a 429, a 5xx or no answer: no read for the server's Retry-After, else for the
/// backoff, doubling per failure in a row; each hold is cut to HOLD_MS_MIN..RETRY_MS_MAX
/// (reference: src/gui/app_usage.odin:30-33, 252-256).
pub const BACKOFF_MS_MIN = 60_000;
pub const BACKOFF_MS_MAX = 600_000;
pub const HOLD_MS_MIN = 10_000;
pub const RETRY_MS_MAX = 3_600_000;

pub const ProviderId = enum(u32) { _ };
pub const CredentialGeneration = enum(u64) { _ };
pub const PluginGeneration = enum(u64) { _ };
pub const Key = struct {
    provider: ProviderId,
    credential: CredentialGeneration,
    plugin: PluginGeneration,
};

pub const Scope = struct {
    project_root: []const u8,
    session: []const u8,
    provider: []const u8,
};

pub const ReadError = error{
    Canceled,
    Unavailable,
    ExecutableNotFound,
    NotSignedIn,
    TimedOut,
    CliFailed,
    InvalidResponse,
};
pub const ReadResult = union(enum) {
    /// Number of JSON bytes in the caller's buffer.
    snapshot: u32,
    retry_after_ms: u32,
    /// The HTTP status of an answer that is not 200 and not 429.
    refused: u16,
};

/// Trusted host seam. The resolver returns null for a disabled or unauthorized source.
/// Provider IDs must be unique in this reader. Generations change with credentials and plugins.
/// Neither callback retains scope or buffer slices.
pub const Reader = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        resolve: *const fn (*anyopaque, Scope) ?Key,
        /// Must stop at the monotonic deadline or on cancellation. No write beyond `buffer`.
        read: *const fn (
            *anyopaque,
            Key,
            u64,
            *[Snapshot.RESPONSE_BYTES_MAX]u8,
        ) ReadError!ReadResult,
        /// Optional: why `resolve` returned null for a known usage provider (no secret bytes).
        reason: ?*const fn (*anyopaque, Scope) Failure = null,
    };
};

pub const State = enum { unavailable, fresh, stale };
/// Why the last read failed: the provider held the reads (a retry-after answer, as a 429 or a
/// 5xx), refused them with another status, no answer came, a plan or CLI login is missing or
/// expired, the CLI executable was not found, the read timed out, the CLI failed, or the
/// response could not be parsed. `none` after a good read or for a provider with no usage source.
pub const Failure = enum {
    none,
    limited,
    refused,
    no_answer,
    no_login,
    login_expired,
    executable_not_found,
    timed_out,
    cli_failed,
    invalid_response,
};
pub const View = struct {
    authorized: bool = false,
    state: State = .unavailable,
    snapshot: ?Snapshot = null,
    failure: Failure = .none,
    /// The time left before the next read may go out; 0: none is held.
    retry_in_ms: u32 = 0,
    /// The HTTP status of the last failed read; 0: none came.
    status: u16 = 0,
};

const Flight = struct { serial: u64, deadline_ns: u64 };
const Failed = struct {
    retry_after_ms: u32 = 0,
    status: u16 = 0,
    failure: Failure = .no_answer,
};
const Outcome = union(enum) { ready: Snapshot, failed: Failed, canceled };
const Entry = struct {
    key: Key,
    last_good: ?Snapshot = null,
    fresh_until_ns: u64 = 0,
    /// No read before this: the next timed read, or the end of a hold.
    due_at_ns: u64 = 0,
    retry_at_ns: u64 = 0,
    backoff_ms: u32 = BACKOFF_MS_MIN,
    flight: ?Flight = null,
    failure: Failure = .none,
    status: u16 = 0,
};

entry: ?Entry,
serial: u64 = 0,

pub const empty: UsageCache = .{ .entry = null };

fn select(cache: *UsageCache, key: ?Key) void {
    if (key) |next| {
        if (cache.entry) |entry| {
            if (std.meta.eql(entry.key, next)) return;
        }
        cache.entry = .{ .key = next };
    } else {
        cache.entry = null;
    }
}

fn begin(cache: *UsageCache, now_ns: u64) ?Flight {
    const entry = if (cache.entry) |*entry| entry else return null;
    if (entry.flight != null or now_ns < entry.retry_at_ns or now_ns < entry.due_at_ns)
        return null;
    cache.serial += 1;
    const flight: Flight = .{
        .serial = cache.serial,
        .deadline_ns = after_ms(now_ns, READ_TIMEOUT_MS),
    };
    entry.flight = flight;
    return flight;
}

fn finish(cache: *UsageCache, flight: Flight, now_ns: u64, result: Outcome) void {
    const entry = if (cache.entry) |*entry| entry else return;
    const active = entry.flight orelse return;
    if (active.serial != flight.serial) return;
    entry.flight = null;
    if (result == .canceled) return;
    const outcome = if (now_ns >= active.deadline_ns)
        Outcome{ .failed = .{ .failure = .timed_out } }
    else
        result;
    switch (outcome) {
        .ready => |snapshot| {
            entry.last_good = snapshot;
            entry.fresh_until_ns = after_ms(now_ns, TTL_MS);
            entry.due_at_ns = entry.fresh_until_ns;
            entry.retry_at_ns = 0;
            entry.backoff_ms = BACKOFF_MS_MIN;
            entry.failure = .none;
            entry.status = 0;
        },
        .failed => |failed| {
            entry.status = failed.status;
            entry.failure = if (failed.retry_after_ms > 0 or failed.status == 429 or
                failed.status >= 500)
                .limited
            else if (failed.status != 0)
                .refused
            else
                failed.failure;
            switch (entry.failure) {
                .limited,
                .no_answer,
                .no_login,
                .executable_not_found,
                .timed_out,
                .cli_failed,
                .invalid_response,
                => {
                    const wait_ms = if (failed.retry_after_ms > 0)
                        failed.retry_after_ms
                    else
                        entry.backoff_ms;
                    const hold_ms = std.math.clamp(wait_ms, HOLD_MS_MIN, RETRY_MS_MAX);
                    entry.retry_at_ns = after_ms(now_ns, hold_ms);
                    entry.due_at_ns = entry.retry_at_ns;
                    entry.backoff_ms = @min(BACKOFF_MS_MAX, entry.backoff_ms * 2);
                },
                // A refused read holds nothing; the next timed read comes as after a good one.
                .refused => entry.due_at_ns = after_ms(now_ns, TTL_MS),
                .none, .login_expired => unreachable,
            }
        },
        .canceled => unreachable,
    }
}

fn after_ms(now_ns: u64, delay_ms: u32) u64 {
    return now_ns +| (@as(u64, delay_ms) * std.time.ns_per_ms);
}

fn view(cache: *const UsageCache, now_ns: u64) View {
    const entry = if (cache.entry) |*entry| entry else return .{};
    const held_ns = if (now_ns < entry.retry_at_ns) entry.retry_at_ns - now_ns else 0;
    const retry_in_ms = std.math.cast(u32, held_ns / std.time.ns_per_ms) orelse RETRY_MS_MAX;
    const snapshot = entry.last_good orelse return .{
        .authorized = true,
        .failure = entry.failure,
        .retry_in_ms = retry_in_ms,
        .status = entry.status,
    };
    return .{
        .authorized = true,
        .state = if (now_ns < entry.fresh_until_ns) .fresh else .stale,
        .snapshot = snapshot,
        .failure = entry.failure,
        .retry_in_ms = retry_in_ms,
        .status = entry.status,
    };
}

/// Pull for the current selection. Only the session runner may mutate this cache.
/// Check authorization again after a read, before publishing the result or returning old data.
pub fn pull(
    cache: *UsageCache,
    reader: Reader,
    scope: Scope,
    clock: Clock,
    arena: std.mem.Allocator,
) View {
    const key = if (scope.provider.len == 0) null else reader.vtable.resolve(reader.context, scope);
    cache.select(key);
    if (cache.begin(clock.monotonic_ns())) |flight| {
        const outcome = read(reader, key.?, flight.deadline_ns, clock, arena);
        cache.select(reader.vtable.resolve(reader.context, scope));
        cache.finish(flight, clock.monotonic_ns(), outcome);
    }
    var result = cache.view(clock.monotonic_ns());
    if (!result.authorized and scope.provider.len > 0) {
        if (reader.vtable.reason) |reason_fn| {
            result.failure = reason_fn(reader.context, scope);
        }
    }
    return result;
}

fn read(
    reader: Reader,
    key: Key,
    deadline_ns: u64,
    clock: Clock,
    arena: std.mem.Allocator,
) Outcome {
    var bytes: [Snapshot.RESPONSE_BYTES_MAX]u8 = undefined;
    const result = reader.vtable.read(reader.context, key, deadline_ns, &bytes) catch |err|
        return switch (err) {
            error.Canceled => .canceled,
            error.Unavailable => .{ .failed = .{ .failure = .no_answer } },
            error.ExecutableNotFound => .{ .failed = .{ .failure = .executable_not_found } },
            error.NotSignedIn => .{ .failed = .{ .failure = .no_login } },
            error.TimedOut => .{ .failed = .{ .failure = .timed_out } },
            error.CliFailed => .{ .failed = .{ .failure = .cli_failed } },
            error.InvalidResponse => .{ .failed = .{ .failure = .invalid_response } },
        };
    return switch (result) {
        .snapshot => |len| blk: {
            if (len > bytes.len) break :blk .{ .failed = .{ .failure = .invalid_response } };
            const snapshot = Snapshot.decode(arena, bytes[0..len], clock.wall_ms()) catch
                break :blk .{ .failed = .{ .failure = .invalid_response } };
            break :blk .{ .ready = snapshot };
        },
        .retry_after_ms => |delay| .{ .failed = .{
            .retry_after_ms = delay,
            .status = 429,
            .failure = .limited,
        } },
        .refused => |status| .{ .failed = .{
            .status = status,
            .failure = if (status == 429 or status >= 500) .limited else .refused,
        } },
    };
}

const testing = std.testing;
const FakeClock = @import("../clock.zig").FakeClock;
const test_scope: Scope = .{ .project_root = "/project", .session = "s_1", .provider = "fake" };
const test_key: Key = .{
    .provider = @fromBackingInt(1),
    .credential = @fromBackingInt(2),
    .plugin = @fromBackingInt(3),
};

const FakeReader = struct {
    key: ?Key = test_key,
    clock: FakeClock = .{ .wall = 1000 },
    calls: u32 = 0,
    delay_ms: u32 = 0,
    result: ReadError!ReadResult = good,
    change_during_read: bool = false,

    const bytes = "{\"version\":1,\"windows\":[{\"kind\":\"balance\",\"label\":\"credits\"," ++
        "\"amount\":0,\"unit\":\"USD\"}]}";
    const good: ReadResult = .{ .snapshot = bytes.len };
    const vtable: Reader.VTable = .{ .resolve = resolve, .read = read_fake };

    fn resolve(context: *anyopaque, scope: Scope) ?Key {
        const fake: *FakeReader = @ptrCast(@alignCast(context));
        if (!std.mem.eql(u8, scope.provider, test_scope.provider)) return null;
        return fake.key;
    }

    fn read_fake(
        context: *anyopaque,
        _: Key,
        _: u64,
        buffer: *[Snapshot.RESPONSE_BYTES_MAX]u8,
    ) ReadError!ReadResult {
        const fake: *FakeReader = @ptrCast(@alignCast(context));
        fake.calls += 1;
        fake.clock.advance_ns(@as(u64, fake.delay_ms) * std.time.ns_per_ms);
        if (fake.change_during_read) fake.key.?.credential = @fromBackingInt(100);
        @memcpy(buffer[0..bytes.len], bytes);
        return fake.result;
    }

    fn pull_fake(fake: *FakeReader, cache: *UsageCache) View {
        var memory: std.heap.ArenaAllocator = .init(testing.allocator);
        defer memory.deinit();
        return cache.pull(
            .{ .context = fake, .vtable = &vtable },
            test_scope,
            fake.clock.clock(),
            memory.allocator(),
        );
    }
};

// reference: src/gui/app_usage.odin:29 (no read while the last is younger), :252 (a hold is
// cut to USAGE_RETRY_MAX_MS) and src/agent/usage_merge_test.odin:100-102 (the 1 h cap, also for
// a number that would overflow once in ms).
test "provider usage: TTL uses monotonic time; stale data survives bounded retry backoff" {
    var cache: UsageCache = .empty;
    var fake: FakeReader = .{};
    const first = fake.pull_fake(&cache);
    try testing.expectEqual(State.fresh, first.state);
    try testing.expectEqual(1000, first.snapshot.?.updated_at_ms);
    fake.clock.set_wall_ms(200_000);
    try testing.expectEqual(State.fresh, fake.pull_fake(&cache).state);
    try testing.expectEqual(1, fake.calls);
    fake.clock.advance_ns(TTL_MS * std.time.ns_per_ms);
    fake.result = .{ .retry_after_ms = std.math.maxInt(u32) };
    const stale = fake.pull_fake(&cache);
    try testing.expectEqual(State.stale, stale.state);
    try testing.expectEqual(1000, stale.snapshot.?.updated_at_ms);
    try testing.expectEqual(0, stale.snapshot.?.rows[0].data.balance.amount);
    try testing.expectEqual(2, fake.calls);
    fake.result = FakeReader.good;
    fake.clock.advance_ns((RETRY_MS_MAX - 1) * std.time.ns_per_ms);
    try testing.expectEqual(State.stale, fake.pull_fake(&cache).state);
    try testing.expectEqual(2, fake.calls);
    fake.clock.advance_ns(std.time.ns_per_ms);
    const next = fake.pull_fake(&cache);
    try testing.expectEqual(State.fresh, next.state);
    try testing.expectEqual(fake.clock.wall, next.snapshot.?.updated_at_ms);
    try testing.expectEqual(3, fake.calls);
}

test "provider usage: transient failure grows backoff and timeout cannot publish" {
    var cache: UsageCache = .empty;
    var fake: FakeReader = .{ .delay_ms = READ_TIMEOUT_MS };
    const timed = fake.pull_fake(&cache);
    try testing.expectEqual(null, timed.snapshot);
    try testing.expectEqual(Failure.timed_out, timed.failure);
    try testing.expectEqual(1, fake.calls);
    fake.delay_ms = 0;
    fake.result = error.Unavailable;
    fake.clock.advance_ns(BACKOFF_MS_MIN * std.time.ns_per_ms);
    try testing.expectEqual(State.unavailable, fake.pull_fake(&cache).state);
    try testing.expectEqual(2, fake.calls);
    fake.result = FakeReader.good;
    fake.clock.advance_ns(BACKOFF_MS_MIN * std.time.ns_per_ms);
    try testing.expectEqual(null, fake.pull_fake(&cache).snapshot);
    try testing.expectEqual(2, fake.calls);
    fake.clock.advance_ns(BACKOFF_MS_MIN * std.time.ns_per_ms);
    try testing.expectEqual(State.fresh, fake.pull_fake(&cache).state);
    try testing.expectEqual(3, fake.calls);
}

test "provider usage: cancel clears the flight without publishing or throttling" {
    var cache: UsageCache = .empty;
    cache.select(test_key);
    const flight = cache.begin(0).?;
    try testing.expectEqual(null, cache.begin(0));
    cache.finish(flight, 0, .canceled);
    const next = cache.begin(0).?;
    cache.finish(flight, 0, .{ .ready = .{ .updated_at_ms = 5 } });
    try testing.expectEqual(null, cache.view(0).snapshot);
    cache.finish(next, 0, .canceled);
    var fake: FakeReader = .{ .result = error.Canceled };
    try testing.expectEqual(State.unavailable, fake.pull_fake(&cache).state);
    fake.result = FakeReader.good;
    try testing.expectEqual(State.fresh, fake.pull_fake(&cache).state);
    try testing.expectEqual(2, fake.calls);
}

test "provider usage: isolate provider, credential and plugin generations" {
    var cache: UsageCache = .empty;
    var fake: FakeReader = .{};
    try testing.expectEqual(State.fresh, fake.pull_fake(&cache).state);
    fake.result = error.Unavailable;
    fake.key.?.provider = @fromBackingInt(4);
    try testing.expectEqual(null, fake.pull_fake(&cache).snapshot);
    fake.result = FakeReader.good;
    fake.key.?.provider = test_key.provider;
    try testing.expectEqual(State.fresh, fake.pull_fake(&cache).state);
    fake.result = error.Unavailable;
    fake.key.?.credential = @fromBackingInt(5);
    try testing.expectEqual(null, fake.pull_fake(&cache).snapshot);
    fake.result = FakeReader.good;
    fake.key.?.credential = @fromBackingInt(6);
    try testing.expectEqual(State.fresh, fake.pull_fake(&cache).state);
    fake.result = error.Unavailable;
    fake.key.?.plugin = @fromBackingInt(7);
    try testing.expectEqual(null, fake.pull_fake(&cache).snapshot);
    fake.result = FakeReader.good;
    fake.key.?.plugin = @fromBackingInt(8);
    fake.change_during_read = true;
    try testing.expectEqual(null, fake.pull_fake(&cache).snapshot);
    fake.change_during_read = false;
    try testing.expectEqual(State.fresh, fake.pull_fake(&cache).state);
    fake.key = null;
    const disabled = fake.pull_fake(&cache);
    try testing.expect(!disabled.authorized);
    try testing.expectEqual(null, disabled.snapshot);
    try testing.expectEqual(8, fake.calls);
}

// reference: src/gui/app_usage.odin:28-29 (a timed read every 30 min, none while the last
// read is younger) and src/gui/app_usage_test.odin:230-240 (test_usage_poll_ok); a refused read
// (HTTP 401) holds nothing and the next timed read comes 30 min later (app_usage.odin:182).
test "provider usage: one read per 30 minutes, also after a refused read" {
    try testing.expectEqual(30 * 60_000, TTL_MS);
    var cache: UsageCache = .empty;
    var fake: FakeReader = .{};
    try testing.expectEqual(State.fresh, fake.pull_fake(&cache).state);
    fake.clock.advance_ns(60_000 * std.time.ns_per_ms);
    try testing.expectEqual(State.fresh, fake.pull_fake(&cache).state);
    try testing.expectEqual(1, fake.calls);
    fake.clock.advance_ns((@as(u64, TTL_MS) -| 60_001) * std.time.ns_per_ms);
    _ = fake.pull_fake(&cache);
    try testing.expectEqual(1, fake.calls);
    fake.clock.advance_ns(std.time.ns_per_ms);
    fake.result = .{ .refused = 401 };
    const refused = fake.pull_fake(&cache);
    try testing.expectEqual(2, fake.calls);
    try testing.expectEqual(Failure.refused, refused.failure);
    try testing.expectEqual(0, refused.retry_in_ms);
    fake.result = FakeReader.good;
    fake.clock.advance_ns((TTL_MS - 1) * std.time.ns_per_ms);
    try testing.expectEqual(State.stale, fake.pull_fake(&cache).state);
    try testing.expectEqual(2, fake.calls);
    fake.clock.advance_ns(std.time.ns_per_ms);
    try testing.expectEqual(State.fresh, fake.pull_fake(&cache).state);
    try testing.expectEqual(3, fake.calls);
}

// reference: src/gui/app_usage.odin:245-257 (a 429 waits its Retry-After, cut to 10 s..1 h;
// without one 60 s, doubling per failure in a row up to 10 min) and :258-260 (the last good
// windows stay, stale, while the reads are held).
test "provider usage: a 429 waits its retry-after and keeps the last reading" {
    var cache: UsageCache = .empty;
    var fake: FakeReader = .{};
    _ = fake.pull_fake(&cache);
    fake.clock.advance_ns(TTL_MS * std.time.ns_per_ms);
    fake.result = .{ .retry_after_ms = 120_000 };
    const limited = fake.pull_fake(&cache);
    try testing.expectEqual(State.stale, limited.state);
    try testing.expectEqual(1000, limited.snapshot.?.updated_at_ms);
    try testing.expectEqual(Failure.limited, limited.failure);
    try testing.expectEqual(120_000, limited.retry_in_ms);
    fake.clock.advance_ns(119_999 * std.time.ns_per_ms);
    const held = fake.pull_fake(&cache);
    try testing.expectEqual(1000, held.snapshot.?.updated_at_ms);
    try testing.expectEqual(2, fake.calls);
    fake.clock.advance_ns(std.time.ns_per_ms);
    fake.result = .{ .retry_after_ms = 0 };
    try testing.expectEqual(120_000, fake.pull_fake(&cache).retry_in_ms);
    try testing.expectEqual(3, fake.calls);
    fake.clock.advance_ns(120_000 * std.time.ns_per_ms);
    fake.result = .{ .retry_after_ms = 5_000 };
    try testing.expectEqual(10_000, fake.pull_fake(&cache).retry_in_ms);
    fake.clock.advance_ns(10_000 * std.time.ns_per_ms);
    fake.result = .{ .retry_after_ms = 7_200_000 };
    try testing.expectEqual(3_600_000, fake.pull_fake(&cache).retry_in_ms);
    fake.clock.advance_ns(3_600_000 * std.time.ns_per_ms);
    fake.result = .{ .refused = 503 };
    const down = fake.pull_fake(&cache);
    try testing.expectEqual(Failure.limited, down.failure);
    try testing.expectEqual(BACKOFF_MS_MAX, down.retry_in_ms);
    try testing.expectEqual(1000, down.snapshot.?.updated_at_ms);
    try testing.expectEqual(6, fake.calls);
}

test "provider usage: a failed read says why, and how long its hold lasts" {
    // reference: src/gui/app_usage.odin:245-257 (a 429 or 5xx holds the reads; no answer is a
    // failure) and 514-524 (the popover's note gives the hold's time left).
    var cache: UsageCache = .empty;
    var fake: FakeReader = .{};
    const good = fake.pull_fake(&cache);
    try testing.expectEqual(Failure.none, good.failure);
    try testing.expectEqual(0, good.retry_in_ms);
    fake.clock.advance_ns(TTL_MS * std.time.ns_per_ms);
    fake.result = .{ .retry_after_ms = 20_000 };
    const limited = fake.pull_fake(&cache);
    try testing.expectEqual(State.stale, limited.state);
    try testing.expectEqual(Failure.limited, limited.failure);
    try testing.expectEqual(20_000, limited.retry_in_ms);
    fake.clock.advance_ns(2_000 * std.time.ns_per_ms);
    try testing.expectEqual(18_000, fake.pull_fake(&cache).retry_in_ms);
    fake.clock.advance_ns(18_000 * std.time.ns_per_ms);
    fake.result = error.Unavailable;
    const silent = fake.pull_fake(&cache);
    try testing.expectEqual(Failure.no_answer, silent.failure);
    try testing.expectEqual(2 * BACKOFF_MS_MIN, silent.retry_in_ms);
    fake.clock.advance_ns(2 * BACKOFF_MS_MIN * std.time.ns_per_ms);
    fake.result = FakeReader.good;
    const again = fake.pull_fake(&cache);
    try testing.expectEqual(State.fresh, again.state);
    try testing.expectEqual(Failure.none, again.failure);
}

test "provider usage: a read slower than 3 s still lands" {
    var cache: UsageCache = .empty;
    var fake: FakeReader = .{ .delay_ms = 4_000 };
    const view_result = fake.pull_fake(&cache);
    try testing.expectEqual(State.fresh, view_result.state);
    try testing.expect(view_result.snapshot != null);
    try testing.expectEqual(1, fake.calls);
}

test "provider usage: distinct ReadError and invalid snapshot map to Failure tags" {
    const Case = struct { err: ReadError, expected: Failure };
    const cases = [_]Case{
        .{ .err = error.Unavailable, .expected = .no_answer },
        .{ .err = error.ExecutableNotFound, .expected = .executable_not_found },
        .{ .err = error.NotSignedIn, .expected = .no_login },
        .{ .err = error.TimedOut, .expected = .timed_out },
        .{ .err = error.CliFailed, .expected = .cli_failed },
        .{ .err = error.InvalidResponse, .expected = .invalid_response },
    };
    for (cases) |case| {
        var cache: UsageCache = .empty;
        var fake: FakeReader = .{ .result = case.err };
        const view_result = fake.pull_fake(&cache);
        try testing.expectEqual(State.unavailable, view_result.state);
        try testing.expectEqual(case.expected, view_result.failure);
        try testing.expectEqual(@as(u32, BACKOFF_MS_MIN), view_result.retry_in_ms);
    }

    // Oversized or malformed snapshot payload maps to .invalid_response instead of .no_answer.
    var cache: UsageCache = .empty;
    var fake: FakeReader = .{ .result = .{ .snapshot = Snapshot.RESPONSE_BYTES_MAX + 1 } };
    const oversized = fake.pull_fake(&cache);
    try testing.expectEqual(State.unavailable, oversized.state);
    try testing.expectEqual(Failure.invalid_response, oversized.failure);
}
