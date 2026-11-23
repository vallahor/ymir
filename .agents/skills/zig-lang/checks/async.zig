//! Compile-verified examples for references/async-io.md (Zig 0.17.1).
//! Run: zig test checks/async.zig
const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;

fn square(x: u64) u64 {
    return x * x;
}

// 1. async + await: the result is ready only after await. `defer cancel` covers early returns.
test "async and await" {
    const io = std.testing.io;
    var a = io.async(square, .{3});
    defer _ = a.cancel(io);
    var b = io.async(square, .{4});
    defer _ = b.cancel(io);
    try std.testing.expectEqual(25, a.await(io) + b.await(io));
}

// 2. async may run inline: with the single-threaded Io the same code is sequential and
// deterministic. Library code takes `io` and works with both.
fn sum_squares(io: Io, n: u64) u64 {
    var total: u64 = 0;
    var i: u64 = 0;
    while (i < n) : (i += 1) {
        var f = io.async(square, .{i});
        total += f.await(io);
    }
    return total;
}

test "same code on threaded and single-threaded Io" {
    try std.testing.expectEqual(14, sum_squares(std.testing.io, 4));
    const single = Io.Threaded.global_single_threaded.io();
    try std.testing.expectEqual(14, sum_squares(single, 4));
}

// 3. concurrent: needs real concurrency (a producer and a consumer that block on each other).
// With async this could deadlock on an Io that runs tasks inline.
fn produce(io: Io, q: *Io.Queue(u32), n: u32) Io.Cancelable!void {
    defer q.close(io);
    for (0..n) |i| q.putOne(io, @intCast(i)) catch |err| switch (err) {
        error.Closed => return,
        error.Canceled => |e| return e,
    };
}

test "concurrent producer with a bounded queue" {
    const io = std.testing.io;
    var buffer: [4]u32 = undefined;
    var q: Io.Queue(u32) = .init(&buffer);
    var producer = io.concurrent(produce, .{ io, &q, 100 }) catch |err| switch (err) {
        error.ConcurrencyUnavailable => return error.SkipZigTest,
    };
    defer producer.cancel(io) catch {};
    var sum: u64 = 0;
    while (q.getOne(io)) |v| {
        sum += v;
    } else |err| switch (err) {
        error.Closed => {},
        error.Canceled => return err,
    }
    try producer.await(io);
    try std.testing.expectEqual(4950, sum);
}

// 4. Cancelation: cancel requests error.Canceled at the task's next Io call (a cancelation point).
fn wait_long(io: Io) Io.Cancelable!void {
    try io.sleep(.fromSeconds(60), .awake);
}

test "cancel a sleeping task" {
    const io = std.testing.io;
    var f = io.concurrent(wait_long, .{io}) catch return error.SkipZigTest;
    try std.testing.expectError(error.Canceled, f.cancel(io));
}

// 5. Select: start several tasks, take the first result, cancel the rest.
const Race = union(enum) { fast: u32, slow: Io.Cancelable!u32 };

fn fast() u32 {
    return 1;
}
fn slow(io: Io) Io.Cancelable!u32 {
    try io.sleep(.fromSeconds(60), .awake);
    return 2;
}

test "select: first result wins" {
    const io = std.testing.io;
    var buffer: [2]Race = undefined;
    var select: Io.Select(Race) = .init(io, &buffer);
    defer select.cancelDiscard(); // results own no resources
    select.concurrent(.slow, slow, .{io}) catch return error.SkipZigTest;
    select.async(.fast, fast, .{});
    const first = try select.await();
    try std.testing.expectEqual(Race{ .fast = 1 }, first);
}

// 6. Own Io instance with explicit limits (outside main, or to bound threads).
test "own Threaded Io with limits" {
    var threaded: Io.Threaded = .init(std.testing.allocator, .{
        .async_limit = .limited(2),
        .concurrent_limit = .limited(2),
    });
    defer threaded.deinit();
    const io = threaded.io();
    var group: Io.Group = .init;
    defer group.cancel(io);
    var results: [4]u64 = undefined;
    for (&results, 0..) |*r, i| group.async(io, store_square, .{ r, @as(u64, i) });
    try group.await(io);
    try std.testing.expectEqualSlices(u64, &.{ 0, 1, 4, 9 }, &results);
}

fn store_square(out: *u64, x: u64) void {
    out.* = x * x;
}

// 7. Drain: the consumer takes every queued item with one lock acquisition, then works on its
// own copy with the lock released. `push` never blocks: a full mailbox is the caller's decision.
fn Mailbox(comptime T: type, comptime capacity: u32) type {
    return struct {
        mutex: Io.Mutex = .init,
        items: [capacity]T = undefined,
        count: u32 = 0,

        const Self = @This();

        fn push(self: *Self, io: Io, item: T) bool {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (self.count == capacity) return false;
            self.items[self.count] = item;
            self.count += 1;
            return true;
        }

        fn drain(self: *Self, io: Io, out: *[capacity]T) []T {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            const count = self.count;
            @memcpy(out[0..count], self.items[0..count]);
            self.count = 0;
            return out[0..count];
        }
    };
}

fn fill_mailbox(io: Io, mailbox: *Mailbox(u32, 8), n: u32) void {
    var next: u32 = 0;
    while (next < n) {
        if (mailbox.push(io, next)) next += 1 else std.atomic.spinLoopHint();
    }
}

test "drain: one lock per batch" {
    const io = std.testing.io;
    var mailbox: Mailbox(u32, 8) = .{};
    var producer = io.concurrent(fill_mailbox, .{ io, &mailbox, 100 }) catch |err| switch (err) {
        error.ConcurrencyUnavailable => return error.SkipZigTest,
    };
    defer producer.cancel(io);
    var batch: [8]u32 = undefined;
    var expected: u32 = 0;
    while (expected < 100) { // a real consumer waits for a wakeup between drains (section 9)
        for (mailbox.drain(io, &batch)) |v| { // the lock is not held here
            try std.testing.expectEqual(expected, v);
            expected += 1;
        }
    }
    producer.await(io);
    try std.testing.expect(mailbox.push(io, 0));
    try std.testing.expectEqual(1, mailbox.drain(io, &batch).len);
}

// 8. Snapshot: hold the shared lock only to copy what the work needs; do the derived work on
// the copy. The lock time is then a copy, whatever the work costs.
const Shared = struct {
    mutex: Io.Mutex = .init,
    cells: [64]u8 = @splat(0), // invariant under the mutex: every cell equals `generation`
    generation: u8 = 0,
};
const Snapshot = struct { cells: [64]u8, generation: u8 };

fn snapshot(io: Io, shared: *Shared, out: *Snapshot) void {
    shared.mutex.lockUncancelable(io);
    defer shared.mutex.unlock(io);
    out.cells = shared.cells;
    out.generation = shared.generation;
}

fn write_generations(io: Io, shared: *Shared, n: u8) void {
    for (0..n) |_| {
        shared.mutex.lockUncancelable(io);
        defer shared.mutex.unlock(io);
        shared.generation += 1;
        @memset(&shared.cells, shared.generation);
    }
}

test "snapshot under the lock, work unlocked" {
    const io = std.testing.io;
    var shared: Shared = .{};
    var writer = io.async(write_generations, .{ io, &shared, 200 });
    defer writer.cancel(io);
    var snap: Snapshot = undefined;
    for (0..50) |_| {
        snapshot(io, &shared, &snap);
        for (snap.cells) |cell| try std.testing.expectEqual(snap.generation, cell); // unlocked
    }
    writer.await(io);
    snapshot(io, &shared, &snap);
    try std.testing.expectEqual(200, snap.generation);
    // Background work that can wait does not block on a busy lock: it tries, or comes back.
    if (shared.mutex.tryLock()) shared.mutex.unlock(io);
}

// 9. Fixed-capacity SPSC ring with an external wakeup. One producer, one consumer, no lock and
// no allocation: each side writes only its own counter. The queue holds no wait primitive; the
// producer signals what the consumer already waits on, once per batch. The wakeup is a counter
// with a futex: the consumer reads it before the drain and waits on the value it read, so a
// signal during the drain makes the wait return at once.
fn SpscQueue(comptime T: type, comptime capacity: u32) type {
    comptime assert(std.math.isPowerOfTwo(capacity)); // so `% capacity` survives counter wrap
    return struct {
        items: [capacity]T = undefined,
        head: std.atomic.Value(u32) align(std.atomic.cache_line) = .init(0), // consumer writes
        tail: std.atomic.Value(u32) align(std.atomic.cache_line) = .init(0), // producer writes

        const Self = @This();

        fn push(self: *Self, item: T) bool { // producer only; false when full
            const tail = self.tail.load(.monotonic);
            if (tail -% self.head.load(.acquire) == capacity) return false;
            self.items[tail % capacity] = item;
            self.tail.store(tail +% 1, .release); // publishes the item
            return true;
        }

        fn pop(self: *Self) ?T { // consumer only; null when empty
            const head = self.head.load(.monotonic);
            if (head == self.tail.load(.acquire)) return null;
            const item = self.items[head % capacity];
            self.head.store(head +% 1, .release); // frees the slot
            return item;
        }
    };
}

const Channel = struct {
    queue: SpscQueue(u32, 16) = .{},
    wakeup: std.atomic.Value(u32) = .init(0),
    closed: std.atomic.Value(bool) = .init(false),

    fn signal(channel: *Channel, io: Io) void {
        _ = channel.wakeup.fetchAdd(1, .release); // publishes every push before it
        io.futexWake(u32, &channel.wakeup.raw, 1);
    }
};

fn consume(io: Io, channel: *Channel, sum: *u64) Io.Cancelable!void {
    while (true) { // no count limit: the loop ends at `closed` or at cancelation
        const seen = channel.wakeup.load(.acquire); // before the drain
        const closed = channel.closed.load(.acquire);
        while (channel.queue.pop()) |v| sum.* += v;
        if (closed) return;
        try io.futexWait(u32, &channel.wakeup.raw, seen); // returns at once if it changed
    }
}

test "spsc ring with an external wakeup" {
    const io = std.testing.io;
    var channel: Channel = .{};
    var sum: u64 = 0;
    var consumer = io.concurrent(consume, .{ io, &channel, &sum }) catch |err| switch (err) {
        error.ConcurrencyUnavailable => return error.SkipZigTest,
    };
    defer consumer.cancel(io) catch {};
    for (0..1000) |i| {
        while (!channel.queue.push(@intCast(i))) {
            channel.signal(io); // full: the consumer must run before the next try
            std.atomic.spinLoopHint();
        }
        if (i % 8 == 7) channel.signal(io); // one wakeup per batch
    }
    channel.closed.store(true, .release);
    channel.signal(io);
    try consumer.await(io);
    try std.testing.expectEqual(499500, sum); // read after await
}

// 10. Unlock before a blocking push. The sender holds `ledger.mutex` and the consumer needs
// the same lock to make room, so a push that blocks with the lock held is a deadlock. Try
// without blocking first; when the queue is full, release the lock around the blocking push.
const Ledger = struct {
    mutex: Io.Mutex = .init,
    sent: u32 = 0,
    total: u64 = 0,
};

/// The caller holds `ledger.mutex` on entry and on return. Other tasks can change the ledger
/// during the call: check again what you read before it.
fn send_locked(io: Io, ledger: *Ledger, q: *Io.Queue(u32), message: u32) !void {
    if (try q.put(io, &.{message}, 0) == 1) return; // room: the lock stays held
    ledger.mutex.unlock(io);
    defer ledger.mutex.lockUncancelable(io);
    try q.putOne(io, message); // may block; the consumer can take the lock
}

fn apply_messages(io: Io, ledger: *Ledger, q: *Io.Queue(u32)) Io.Cancelable!void {
    while (q.getOne(io)) |message| {
        try ledger.mutex.lock(io);
        defer ledger.mutex.unlock(io);
        ledger.total += message;
    } else |err| switch (err) {
        error.Closed => {},
        error.Canceled => |e| return e,
    }
}

test "unlock before a blocking push" {
    const io = std.testing.io;
    var ledger: Ledger = .{};
    var buffer: [2]u32 = undefined;
    var q: Io.Queue(u32) = .init(&buffer);
    var consumer = io.concurrent(apply_messages, .{ io, &ledger, &q }) catch |err| switch (err) {
        error.ConcurrencyUnavailable => return error.SkipZigTest,
    };
    defer consumer.cancel(io) catch {};
    {
        try ledger.mutex.lock(io);
        defer ledger.mutex.unlock(io);
        for (0..100) |i| {
            ledger.sent += 1;
            try send_locked(io, &ledger, &q, @intCast(i));
        }
    }
    q.close(io);
    try consumer.await(io);
    try std.testing.expectEqual(100, ledger.sent);
    try std.testing.expectEqual(4950, ledger.total);
}

// 11. Wait on an Event: the setter wakes the waiter at once, and the timeout is one Io.Timeout.
fn finish_after(io: Io, done: *Io.Event, result: *u32) Io.Cancelable!void {
    try io.sleep(.fromMilliseconds(1), .awake);
    result.* = 42; // published by `set`
    done.set(io);
}

test "event instead of a sleep poll" {
    const io = std.testing.io;
    var done: Io.Event = .unset;
    var result: u32 = 0;
    var task = io.async(finish_after, .{ io, &done, &result });
    defer task.cancel(io) catch {};
    try done.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
    try std.testing.expectEqual(42, result);

    var never: Io.Event = .unset;
    try std.testing.expectError(error.Timeout, never.waitTimeout(io, .{
        .duration = .{ .raw = .fromMilliseconds(1), .clock = .awake },
    }));
}

// 12. Short parallel tasks go to a Group, one result slot per task; the Io reuses its threads.
// `async` may run a task inline when no thread is free, so the code is correct either way.
fn length_of(text: []const u8, slot: *usize) void {
    slot.* = text.len;
}

test "group of short tasks with result slots" {
    const io = std.testing.io;
    const inputs = [_][]const u8{ "a", "bb", "ccc" };
    var slots: [inputs.len]usize = @splat(0);
    var group: Io.Group = .init;
    defer group.cancel(io);
    for (inputs, &slots) |text, *slot| group.async(io, length_of, .{ text, slot });
    try group.await(io);
    try std.testing.expectEqualSlices(usize, &.{ 1, 2, 3 }, &slots);
}
