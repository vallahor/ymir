//! The test scheduler: a virtual clock and a bounded queue of timed tasks. Tasks fire in
//! `(due_ns, priority, tie, seq)` order; `tie` is a seeded random draw when `shuffle_ties` is
//! on, so one seed names one interleaving of tasks that fall on the same instant. Nothing here
//! sleeps or reads the real clock, and `schedule` does not allocate after `init`.

const std = @import("std");
const ymui = @import("ymui");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

pub const VirtualClock = ymui.sim.VirtualClock;
pub const NS_PER_MS: u64 = std.time.ns_per_ms;

/// What a task stands for. `frame_wake` is the harness's own wake for a frame's `wake_at_ms`.
pub const TaskKind = enum(u8) { frame_wake, timer, debounce, user };
/// Lower runs first among tasks with the same due time.
pub const Priority = enum(u8) { high, normal, low };
pub const TaskId = enum(u32) { none = std.math.maxInt(u32), _ };

pub const Task = struct {
    due_ns: u64,
    priority: Priority,
    tie: u32,
    seq: u32,
    id: TaskId,
    kind: TaskKind,
    /// A caller value that names the task (a component's timer key, a debounce channel).
    tag: u32,

    fn before(a: Task, b: Task) bool {
        if (a.due_ns != b.due_ns) return a.due_ns < b.due_ns;
        if (a.priority != b.priority) return @backingInt(a.priority) < @backingInt(b.priority);
        if (a.tie != b.tie) return a.tie < b.tie;
        return a.seq < b.seq;
    }
};

pub const Options = struct {
    tasks_max: u32 = 256,
    seed: u64 = 0,
    shuffle_ties: bool = false,
    start_ms: u64 = ymui.sim.VIRTUAL_START_MS,
};

pub const Error = error{ QueueFull, NoTask };

pub const TestScheduler = struct {
    clock: VirtualClock,
    /// A binary min-heap on `Task.before`, reserved at `init`.
    heap: std.ArrayList(Task),
    /// The tasks that the last `advance*` or `run_until_idle` call fired, in order.
    fired: std.ArrayList(Task),
    prng: std.Random.DefaultPrng,
    next_seq: u32 = 0,
    shuffle_ties: bool,
    tasks_max: u32,

    pub fn init(gpa: Allocator, options: Options) Allocator.Error!TestScheduler {
        assert(options.tasks_max > 0);
        var heap: std.ArrayList(Task) = try .initCapacity(gpa, options.tasks_max);
        errdefer heap.deinit(gpa);
        const fired: std.ArrayList(Task) = try .initCapacity(gpa, options.tasks_max);
        return .{
            .clock = .at_ms(options.start_ms),
            .heap = heap,
            .fired = fired,
            .prng = .init(options.seed),
            .shuffle_ties = options.shuffle_ties,
            .tasks_max = options.tasks_max,
        };
    }

    pub fn deinit(s: *TestScheduler, gpa: Allocator) void {
        s.heap.deinit(gpa);
        s.fired.deinit(gpa);
        s.* = undefined;
    }

    pub fn now_ns(s: *const TestScheduler) u64 {
        return s.clock.now_ns();
    }

    pub fn now_ms(s: *const TestScheduler) u64 {
        return s.clock.now_ms();
    }

    pub fn pending(s: *const TestScheduler) u32 {
        return @intCast(s.heap.items.len);
    }

    pub fn next_due_ns(s: *const TestScheduler) ?u64 {
        if (s.heap.items.len == 0) return null;
        return s.heap.items[0].due_ns;
    }

    pub fn schedule(
        s: *TestScheduler,
        kind: TaskKind,
        delay_ns: u64,
        priority: Priority,
        tag: u32,
    ) Error!TaskId {
        return s.schedule_at(kind, s.now_ns() +| delay_ns, priority, tag);
    }

    pub fn schedule_ms(s: *TestScheduler, kind: TaskKind, delay_ms: u64, tag: u32) Error!TaskId {
        return s.schedule(kind, delay_ms *| NS_PER_MS, .normal, tag);
    }

    /// A due time in the past fires at the next advance, at the current time.
    pub fn schedule_at(
        s: *TestScheduler,
        kind: TaskKind,
        due_ns: u64,
        priority: Priority,
        tag: u32,
    ) Error!TaskId {
        if (s.heap.items.len >= s.tasks_max) return error.QueueFull;
        if (s.next_seq == std.math.maxInt(u32)) return error.QueueFull;
        const seq = s.next_seq;
        s.next_seq += 1;
        const id: TaskId = @fromBackingInt(seq);
        const tie: u32 = if (s.shuffle_ties) s.prng.random().int(u32) else 0;
        s.heap.appendAssumeCapacity(.{
            .due_ns = @max(due_ns, s.now_ns()),
            .priority = priority,
            .tie = tie,
            .seq = seq,
            .id = id,
            .kind = kind,
            .tag = tag,
        });
        sift_up(s.heap.items, s.heap.items.len - 1);
        return id;
    }

    /// Restarts the debounce `tag`: a pending one is dropped, so it fires `delay_ns` after the
    /// last call.
    pub fn debounce(s: *TestScheduler, tag: u32, delay_ns: u64) Error!TaskId {
        _ = s.cancel_where(.debounce, tag);
        return s.schedule(.debounce, delay_ns, .normal, tag);
    }

    pub fn cancel(s: *TestScheduler, id: TaskId) bool {
        for (s.heap.items, 0..) |task, index| {
            if (task.id == id) {
                s.remove_at(index);
                return true;
            }
        }
        return false;
    }

    /// Drops the pending tasks of `kind` with `tag`; returns how many.
    pub fn cancel_where(s: *TestScheduler, kind: TaskKind, tag: u32) u32 {
        var kept: usize = 0;
        for (s.heap.items) |task| {
            if (task.kind == kind and task.tag == tag) continue;
            s.heap.items[kept] = task;
            kept += 1;
        }
        const dropped: u32 = @intCast(s.heap.items.len - kept);
        s.heap.shrinkRetainingCapacity(kept);
        heapify(s.heap.items);
        return dropped;
    }

    /// Fires every task due by `now + delta_ns` in order (the clock is at each task's due time
    /// when it fires), then moves the clock to the target. The result lives until the next call.
    pub fn advance(s: *TestScheduler, delta_ns: u64) []const Task {
        s.fired.clearRetainingCapacity();
        const target = s.now_ns() +| delta_ns;
        s.drain(target);
        s.clock.set_ns(target);
        return s.fired.items;
    }

    pub fn advance_ms(s: *TestScheduler, delta_ms: u64) []const Task {
        return s.advance(delta_ms *| NS_PER_MS);
    }

    /// Moves the clock to the next due task and fires every task due at that instant.
    pub fn advance_to_next_timer(s: *TestScheduler) Error![]const Task {
        s.fired.clearRetainingCapacity();
        const due = s.next_due_ns() orelse return error.NoTask;
        s.drain(due);
        return s.fired.items;
    }

    /// Fires every pending task. Tasks cannot schedule from here, so the loop ends within
    /// `tasks_max` steps.
    pub fn run_until_idle(s: *TestScheduler) []const Task {
        s.fired.clearRetainingCapacity();
        for (0..s.tasks_max) |_| {
            const due = s.next_due_ns() orelse break;
            s.drain(due);
        }
        assert(s.heap.items.len == 0);
        return s.fired.items;
    }

    fn drain(s: *TestScheduler, target_ns: u64) void {
        for (0..s.tasks_max) |_| {
            if (s.heap.items.len == 0) break;
            if (s.heap.items[0].due_ns > target_ns) break;
            const task = s.heap.items[0];
            s.remove_at(0);
            if (task.due_ns > s.now_ns()) s.clock.set_ns(task.due_ns);
            // `fired` holds at most the tasks pending at the start of the call.
            s.fired.appendAssumeCapacity(task);
        }
    }

    fn remove_at(s: *TestScheduler, index: usize) void {
        const items = s.heap.items;
        assert(index < items.len);
        const last = items.len - 1;
        items[index] = items[last];
        s.heap.shrinkRetainingCapacity(last);
        if (index < last) {
            sift_down(s.heap.items, index);
            sift_up(s.heap.items, index);
        }
    }
};

fn sift_up(items: []Task, start: usize) void {
    var index = start;
    while (index > 0) {
        const parent = (index - 1) / 2;
        if (!items[index].before(items[parent])) break;
        std.mem.swap(Task, &items[index], &items[parent]);
        index = parent;
    }
}

fn sift_down(items: []Task, start: usize) void {
    var index = start;
    while (true) {
        const left = index * 2 + 1;
        if (left >= items.len) break;
        var least = left;
        const right = left + 1;
        if (right < items.len and items[right].before(items[left])) least = right;
        if (!items[least].before(items[index])) break;
        std.mem.swap(Task, &items[index], &items[least]);
        index = least;
    }
}

fn heapify(items: []Task) void {
    var index = items.len / 2;
    while (index > 0) {
        index -= 1;
        sift_down(items, index);
    }
}

test "TestScheduler: orders by due time, priority, then schedule order" {
    const gpa = std.testing.allocator;
    var s: TestScheduler = try .init(gpa, .{ .tasks_max = 8 });
    defer s.deinit(gpa);
    const start = s.now_ms();
    _ = try s.schedule(.user, 20 * NS_PER_MS, .normal, 3);
    _ = try s.schedule(.user, 10 * NS_PER_MS, .low, 2);
    _ = try s.schedule(.user, 10 * NS_PER_MS, .high, 1);
    const dropped = try s.schedule(.user, 5 * NS_PER_MS, .normal, 9);
    try std.testing.expect(s.cancel(dropped));
    try std.testing.expectEqual(0, s.advance_ms(9).len);
    const fired = try s.advance_to_next_timer();
    try std.testing.expectEqual(2, fired.len);
    try std.testing.expectEqual(1, fired[0].tag);
    try std.testing.expectEqual(2, fired[1].tag);
    try std.testing.expectEqual(start + 10, s.now_ms());
    try std.testing.expectEqual(3, s.run_until_idle()[0].tag);
    try std.testing.expectEqual(start + 20, s.now_ms());
    try std.testing.expectError(error.NoTask, s.advance_to_next_timer());
}

test "TestScheduler: a seed names one tie interleaving; the queue is bounded" {
    const gpa = std.testing.allocator;
    var orders: [2][4]u32 = undefined;
    for (&orders) |*order| {
        var s: TestScheduler = try .init(gpa, .{ .tasks_max = 4, .seed = 7, .shuffle_ties = true });
        defer s.deinit(gpa);
        for (0..4) |tag| _ = try s.schedule(.user, NS_PER_MS, .normal, @intCast(tag));
        try std.testing.expectError(error.QueueFull, s.schedule(.user, 0, .normal, 9));
        for (s.advance_ms(1), order) |task, *slot| slot.* = task.tag;
    }
    try std.testing.expectEqualSlices(u32, &orders[0], &orders[1]);
}

test "TestScheduler: debounce fires once after the last call" {
    const gpa = std.testing.allocator;
    var s: TestScheduler = try .init(gpa, .{});
    defer s.deinit(gpa);
    _ = try s.debounce(1, 300 * NS_PER_MS);
    try std.testing.expectEqual(0, s.advance_ms(200).len);
    _ = try s.debounce(1, 300 * NS_PER_MS);
    try std.testing.expectEqual(0, s.advance_ms(299).len);
    const fired = s.advance_ms(1);
    try std.testing.expectEqual(1, fired.len);
    try std.testing.expectEqual(TaskKind.debounce, fired[0].kind);
    try std.testing.expectEqual(0, s.pending());
}
