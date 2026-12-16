# Async and concurrency with std.Io (Zig 0.17.1)

Read this when you use `io.async`, `io.concurrent`, `Io.Group`, `Io.Queue`, cancelation or
locks, or pass data between threads. The `async`/`await`/`suspend` keywords are gone: async
is a library API on `std.Io`, which is passed explicitly like an allocator. The examples are
compiled in `checks/async.zig` (`zig test checks/async.zig`); "async 3" is section 3 of that
file. How to split CPU work into lanes is in
[performance-memory.md](performance-memory.md) section 6.

## 1. The model

- **`io.async(f, args)` → `Future(T)`**: "this can run at the same time". The Io may run `f`
  inline before `async` returns (a single-threaded Io, or no free thread). Use it for
  independent work whose result you `await` later. The same code works on every Io (async 1,
  async 2).
- **`io.concurrent(f, args)` → `ConcurrentError!Future(T)`**: "this must run at the same
  time". Use it when tasks wait on each other (a producer and a consumer). It fails with
  `error.ConcurrencyUnavailable` when the Io cannot give a unit of concurrency; with `async`
  the program could deadlock there (async 3).
- **`future.await(io)`** returns the result. **`future.cancel(io)`** requests cancelation,
  waits and returns the result (often `error.Canceled`). Both are idempotent (async 4).
- **`Io.Group`**: many tasks of one shape, awaited as a whole (`group.async(io, f, args)`,
  `group.concurrent`, `try group.await(io)`, `group.cancel(io)`). The task functions return
  `void` or `Cancelable!void` and write results into slots that you own (async 6).
- **`Io.Select(Union)`**: several tasks, results taken as they finish (`select.await()` gives
  the first); `cancelDiscard()` ends the rest (async 5).
- **`Io.Queue(T)`**: a bounded queue over a caller buffer for many producers and consumers:
  `putOne`, `getOne`, `close`. `getOne` returns `error.Closed` after close and drain. `put(io,
  items, 0)` adds what fits without blocking (async 3, async 10).
- Sync primitives take `io`: `Io.Mutex`, `Io.Condition`, `Io.RwLock`, `Io.Semaphore`,
  `Io.Event`. Time: `io.sleep(.fromMilliseconds(n), .awake)`, `Io.Timestamp.now(io, .awake)`.
- A pool of worker threads is `Io.Group` on an `Io.Threaded` instance; a long-lived thread
  that you own is `std.Thread.spawn` + `join`.

## 2. Rules

1. Library code takes `io: std.Io` and never creates its own. `main` gets `init.io`; tests use
   `std.testing.io`. Outside main: `var threaded: std.Io.Threaded = .init(gpa, .{});`, then
   `defer threaded.deinit();` and `threaded.io()` (async 6). `std.Io.Evented` (io_uring/GCD fibers)
   is still experimental in 0.17.1 (missing epoll/IOCP parity and unresolved perf/stack caveats),
   so keep `Io.Threaded` (or a dedicated OS readiness loop) for production.
   `defer f.cancel(io) catch {};`) on the line after the call, like `errdefer` after an
   allocation. For a group: `defer group.cancel(io);`, then `try group.await(io)`.
3. Arguments are copied into the task. Pass slices, indices and pointers to data that outlives
   the await; never a pointer to a local of a frame that returns before the await.
4. Cancelation is cooperative: a task sees `error.Canceled` at its next Io call that can
   return it. A long pure loop calls `try io.checkCancel()` at intervals. Propagate
   `error.Canceled`, because it is delivered once. A function that handles it locally (it
   cleans up and returns a normal value) calls `io.recancel()` first, so the next cancelation
   point of the task returns `error.Canceled` again. A section that must finish (a commit, a
   release) blocks cancelation: `const previous = io.swapCancelProtection(.blocked);` and
   `defer _ = io.swapCancelProtection(previous);` (io 3).
5. Use `async` by default and `concurrent` only when progress needs both sides to run. Handle
   `ConcurrencyUnavailable` with a fallback or a clear error.
6. Results go to slots that the caller owns (one per task, padded to a cache line for hot
   data) or come back through `await`. Read them only after `await`: that is the publication
   point.
7. A task allocates from a thread-safe allocator (`std.heap.smp_allocator`, `SafeAllocator`,
   an arena over one of those) or from its own arena.
8. Limit the work: the Threaded Io starts threads up to `async_limit` (default: CPU count
   minus 1) and `concurrent_limit` (default: no limit). Set both when you start many tasks:
   `Io.Threaded.init(gpa, .{ .async_limit = .limited(n), .concurrent_limit = .limited(m) })`.

## 3. When to use it

| Need | Use |
|---|---|
| Split CPU work over cores | `Io.Group` + `group.async`, one result slot per lane |
| Several independent I/O calls | `io.async` each, then await all |
| A pipeline, or a producer and a consumer | `io.concurrent` + `Io.Queue` |
| The first of several results, a timeout, a race | `Io.Select`, or `future.cancel` |
| A deterministic or sequential run of the same code | `Io.Threaded.global_single_threaded.io()` |
| A long-lived thread that you own (a worker loop) | `std.Thread.spawn` + `join` |
| Wait until another task finishes or a flag is set | `Io.Event` (`set`, `waitTimeout`) |
| Wait until a shared state changes (room in a buffer) | `Io.Condition` + `Io.Mutex` |
| Run a child process to its end | `std.process.run` with `.timeout` and output limits |

- To wait for a change, block on an `Io.Event` or an `Io.Condition`; the side that changes the
  state wakes the waiter at once (async 11). A timeout is one `Io.Timeout`:
  `.{ .duration = ... }`, or `.{ .deadline = ... }` when several waits share one deadline.
- To wait for a future up to a deadline, the task sets an `Io.Event` when its result is
  ready; the caller calls `event.waitTimeout(io, .{ .deadline = ... })`, then `await` on
  success, or `cancel` on `error.Timeout` (async 11).
- Short tasks of one request (several reads, one call per slot) go to `io.async` or an
  `Io.Group` with one result slot each: the Io reuses its threads, and `async` runs the task
  inline when no thread is free (async 12). A thread that must never run a task inline (an
  event-loop thread) uses `concurrent`.
- To stop a task, cancel its future or its group (`f.cancel(io)`, `group.cancel(io)`); the
  task gets `error.Canceled` at its next Io call. Cancelation reaches only Io calls: work
  that blocks outside Io (a C library, an own kernel wait) needs its own stop signal.
- Every blocking child process gets a timeout. `std.process.run` takes `.timeout` and
  `stdout_limit`/`stderr_limit`; a child with no timeout can hold a pool thread forever.

Do not use async for:

- Tiny tasks. A task costs a thread wake-up and a handoff: a round trip through two
  `Io.Queue(u32)` between two concurrent tasks costs about 5 to 7 µs (measured here, M4
  ReleaseFast, Threaded Io). Batch the work so that each task runs much longer than that.
- Control flow inside one thread (generators, coroutines with many switches). With the
  Threaded Io each switch is an OS thread handoff. Use an explicit state machine, or measure.

## 4. Shared state and queues

These rules hold for any lock and any queue between tasks or threads.

- **Drain once per lock acquisition.** A consumer that handles every queued item takes all of
  them under one lock and then works on its own copy, because a pop per item pays one lock,
  one bounds check and one wakeup per item (async 7).
- **Snapshot under the lock, then work unlocked.** Under a shared lock, only copy what the
  work needs into state that you own. Release the lock, then do the derived work, because
  the lock time is then the time of a copy, whatever the work costs (async 8). Background
  work that can wait uses `mutex.tryLock()` and tries again later; it does not block on a
  busy lock.
- **Fixed-capacity SPSC queue with an external wakeup.** Between exactly one producer and one
  consumer, use a ring with a comptime capacity: no allocation after init, and `push`
  returns `false` when the ring is full, so the producer decides what to do. The wakeup
  lives outside the queue: the producer signals what the consumer already waits on (its event
  loop, or a wake counter), once per batch. With a counter the producer does `fetchAdd` and
  `io.futexWake`; the consumer reads the counter before it drains and then calls
  `io.futexWait` with the value it read, which returns at once when a signal came during the
  drain (async 9). Use `Io.Event` for a one-time signal: it has no safe reset while the other
  side runs.
- **Unlock before a blocking push.** A sender that holds lock L and finds the queue full must
  not block with L held when the consumer needs L to make room: that is a deadlock. Try a
  push that does not block; when the queue is full, wake the consumer, release L, do the
  blocking push and take L again (async 10). Then check again what you read under L before
  the call, because other tasks ran meanwhile.

```zig
// async 7: one lock for the whole batch; the caller works on `out` with the lock released.
fn drain(self: *Self, io: Io, out: *[capacity]T) []T {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    const count = self.count;
    @memcpy(out[0..count], self.items[0..count]);
    self.count = 0;
    return out[0..count];
}

// async 10: the caller holds `ledger.mutex` on entry and on return.
fn send_locked(io: Io, ledger: *Ledger, q: *Io.Queue(u32), message: u32) !void {
    if (try q.put(io, &.{message}, 0) == 1) return; // room: the lock stays held
    ledger.mutex.unlock(io);
    defer ledger.mutex.lockUncancelable(io);
    try q.putOne(io, message); // can block; the consumer can take the lock
}
```

## 5. Patterns

```zig
// Fan out independent work, await all (async 1)
var a = io.async(square, .{3});
defer _ = a.cancel(io);
var b = io.async(square, .{4});
defer _ = b.cancel(io);
const total = a.await(io) + b.await(io);

// Producer and consumer (async 3); `produce` closes `q` at its end
var buffer: [4]u32 = undefined;
var q: Io.Queue(u32) = .init(&buffer);
var producer = try io.concurrent(produce, .{ io, &q, 100 });
defer producer.cancel(io) catch {};
while (q.getOne(io)) |v| use(v) else |err| switch (err) {
    error.Closed => {},
    error.Canceled => return err,
}
try producer.await(io);

// The first result wins (async 5)
var results: [2]Race = undefined;
var select: Io.Select(Race) = .init(io, &results);
defer select.cancelDiscard();
try select.concurrent(.slow, slow, .{io});
select.async(.fast, fast, .{});
const first = try select.await();
```

## 6. Backends on 0.17.1

- `Io.Threaded`: a thread pool that works on every target; `std.testing.io` and `init.io`
  use it.
- `Io.Evented` (fibers; `Io.fiber.supported` on aarch64 and x86_64): Linux → `Io.Uring`, BSD
  → `Io.Kqueue`, macOS → `Io.Dispatch`. On macOS neither `Dispatch` nor `Kqueue` compiles in
  0.17.1 (`no member named 'net_accept'`, `no field named 'fileWriteStreaming'`): use
  `Io.Threaded` there, and check again on a new Zig version before you rely on fibers.

## Sources

- Zig std: `Io.zig` (`async`, `concurrent`, `Future`, `Group`, `Select`, `Queue`, `Mutex`,
  `Event`, cancelation), `Io/Threaded.zig` (limits), `atomic.zig` (`Value`, `cache_line`).
- Measurement for this skill (Apple M4, ReleaseFast): the queue round trip in section 3.
- Ghostty (github.com/ghostty-org/ghostty, commit `3f2fe14`), under `src/`, for section 4:
  `datastruct/blocking_queue.zig` (fixed ring, `drain`), `termio/mailbox.zig` (external
  wakeup, unlock before the blocking push), `renderer/generic.zig` (snapshot under the lock),
  `renderer/Thread.zig` (`tryLock` for background work).
