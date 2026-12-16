# Performance, memory and data layout (Zig 0.17.1)

Read this when you design a data structure, choose an allocator, write a hot loop, split work
over cores or measure speed. The examples are compiled in `checks/perf.zig`
(`zig test checks/perf.zig`); "perf 13" is section 13 of that file. A pattern here is a tool:
a measurement decides if it helps the project.

Other files own these topics: vector loops, tables and parsers are in
[simd-parsing.md](simd-parsing.md); asserts, limits and static allocation are in
[style-safety.md](style-safety.md); tasks, queues and locks are in [async-io.md](async-io.md).

## 1. Measure first

- Estimate before you design: for network, disk, memory and CPU, how much and how often.
  Optimize the slowest resource first, weighted by how often it is used, because the large
  gains are in the design and not in the profile.
- Define the workload and its expected output. Build with `-Doptimize=ReleaseFast`; ReleaseSafe
  shows the cost of the safety checks. Debug timings mean nothing.
- Run several times. Report the median, the spread, the command, the machine and the mode.
  Compare the outputs too: a faster wrong answer is not a result.
- Count allocations, live bytes and the peak with a counting wrapper around the `Allocator`
  (perf 9). Time the run without the wrapper and without `SafeAllocator`: both change it.
- A timing loop needs a monotonic clock (`std.Io.Timestamp.now(io, .awake)`), an input that
  changes per repetition and a sink (`std.mem.doNotOptimizeAway`), because the optimizer
  otherwise moves the work out of the loop or removes it (perf 16).
- Put the code under test in a `noinline` function. When two builds differ by a few percent,
  give that function a fixed alignment (`align(64)`, simd 10), because the start address
  alone can move a result that much (author comment: 3 to 5%, Apple Silicon).
- For whole programs use `hyperfine -N --warmup 3 'a' 'b'`. Profile (`perf`, Instruments,
  `samply`) before you rewrite.
- Write next to a measured constant or a workaround how it was measured and how to test that
  it is still needed, so that it can be deleted later.

## 2. Lifetimes and allocators

Write down who owns each piece of data and when it dies. Then pick the allocator (perf 6: an
arena per run and a stack buffer for scratch):

| Lifetime | Allocator |
|---|---|
| The whole program or a long-lived owner | `gpa` (`init.gpa` in main) |
| Many items that die together (a parse, a request) | `std.heap.ArenaAllocator`, reset per run |
| Temporary data in one function, known bound | `std.heap.FixedBufferAllocator` on a buffer |
| Temporary data, usually small, no hard bound | `std.heap.BufferFirstAllocator` |
| Many objects of one type, freed one by one | `std.heap.MemoryPool(T)` or a handle pool (§4) |
| Fixed capacity for the whole run | all memory at init (style-safety.md section 2) |

- `init.gpa` is `std.heap.SafeAllocator` in Debug and ReleaseSafe (leak and double-free
  checks). In ReleaseFast and ReleaseSmall it is `std.heap.c_allocator` when libc is linked,
  else `std.heap.smp_allocator`. Outside main: `var safe: std.heap.SafeAllocator =
  .init(std.heap.page_allocator, .{});` and `safe.allocator()`. `DebugAllocator` is deprecated.
- A stack buffer with a fallback: `var bfa: std.heap.BufferFirstAllocator = .init(&buffer,
  gpa);` and `bfa.allocator()`: it serves from the buffer, then from `gpa` (perf 10).
- Name the parameter by contract: `gpa` (the caller frees), `arena` (freed in bulk), `scratch`
  (never escapes). A function that takes `scratch` must not return scratch memory. Data from
  an arena must not outlive it: copy what escapes into its real owner.
- Scratch with a marker: save `fba.end_index` before temporary work and restore it after, so
  nested users of one buffer free in LIFO order (perf 10).
- Between runs `_ = arena.reset(.retain_capacity)` keeps the memory. Use
  `.{ .retain_with_limit = bytes }` when one large run must not pin its peak for the life of
  the process (perf 10).
- An arena or a fixed buffer grows only its most recent allocation in place. Two lists that
  grow in turns from one arena copy on every growth and leave the old blocks dead. Reserve the
  final capacity first, or grow one list at a time (perf 11).
- Reserve when the bound is known (`initCapacity`, `ensureUnusedCapacity`, then
  `appendAssumeCapacity`), because the fail point then is in the setup and the hot path cannot
  fail (perf 12).
- Fixed storage: `std.ArrayList(T).initBuffer(&buffer)`. Use `appendBounded` (an error at the
  limit) when the input decides the count, and `appendAssumeCapacity` when an assert proves
  it. In Debug, `lockPointers()` / `unlockPointers()` on both `std.ArrayList` and `std.HashMap`
  catches invalidation while item pointers or slices are borrowed; on `ArrayList`, non-allocating
  shifts (`orderedRemove`, `pop`) also trip the lock (perf 12).
- `deinit` of a container does not free what its items own.
- `ArenaAllocator` is thread safe when its child is. One arena per thread is simpler and
  faster.
- Very large blocks that must be zero and can sit idle: take anonymous pages from the OS
  (`std.posix.mmap`; they arrive zeroed) and give idle ones back with `madvise` while you keep
  the address. A pool of such blocks keeps its free list outside the items, because a link
  written into a free item commits its page (`std.heap.MemoryPool` writes one). Do this only
  when resident memory is a measured problem. No compiled example; see Sources.

## 3. Data layout: arrays and indices, not pointers

Store data in arrays, refer to it by `u32` index, and encode kinds with tags instead of
pointer graphs. Reasons:

- A pointer into a growable array goes stale when the array grows. An index survives growth.
- An index is 4 bytes and a pointer 8: more items fit in a cache line.
- Arrays of plain data copy, save and free in one step: no per-node free, no cycles.

### The required layout

These four rules are enforced (SKILL.md). A change that breaks one is wrong even when it
compiles and passes tests.

1. **Many-item collections are struct-of-arrays.** Nodes, tokens, instructions and similar
   records live in `std.MultiArrayList(T)` or parallel arrays, not in a slice of large structs
   and never one allocation per item. Children are `u32` indices; variable-size children go
   in one shared `extra: std.ArrayList(u32)` (perf 2). A plain slice of structs is right only
   for small records that are always read whole.
2. **Handles between objects.** A field that refers to another object of the program is a
   typed index `enum(u32) { _ }` (perf 1) or a generational handle (perf 3), never `*T`, `?*T`
   or `[]*T`. Resolve the handle at the use site and do not store the result.
3. **Frames and stacks are arrays.** Call frames live in one array and name their caller by
   `parent: FrameIndex`; locals are a `base` + count range in one shared slot array (perf 8).
4. **Pointers live for one call.** A parameter or a local may be a pointer while nothing can
   grow or free the storage (`*Ast`, a `[]const u8` of the input). Allocator and `Io`
   interfaces and the internals of std containers are also pointers. Not allowed: a pointer
   in a field that outlives the call, crosses a thread or points into a growable array.

Review before commit; each hit needs a reason from rule 4 or from the exception below:

```sh
rg -n '^\s+\w+:\s*\??\*(const )?[\w.]+(\s*=[^,]*)?,\s*(//.*)?$' src   # pointer fields
rg -n '\[\](const )?\*' src                                              # pointer slices
rg -n 'gpa\.create\(|arena\.create\(' src                              # one object per call
```


### The exception: a cached pointer

A field may hold a pointer as a cache when all four conditions hold (perf 14):

1. The storage never grows or moves while the pointer lives (a fixed block, not a list).
2. One owner holds the pointer. It is not shared, saved or sent to a thread.
3. Every change of position goes through one function that refreshes the pointer.
4. An assert compares the pointer with the value computed from the index.

The index stays the source of truth; the pointer only saves a lookup. Use it only for a
measured hot path. The second allowed stored pointer is an opaque handle given to C
([c-abi.md](c-abi.md)).

### Patterns

- **Typed index:** `const NodeIndex = enum(u32) { none = std.math.maxInt(u32), _ };`. Distinct
  types catch mixups at compile time. Use the `none` tag and not `?NodeIndex`, because the
  optional is 4 bytes larger (perf 1).
- **Tagged union for variants:** `union(enum)` gives each variant only its own fields, and
  `switch` with payload capture is exhaustive. A value is the largest payload plus the tag,
  not the sum of all fields (16 bytes against 24 in perf 18): keep the common variants small
  and put a large, rare payload out of line by index. `std.MultiArrayList(U)` stores the tags
  and the payloads in two arrays, so a scan by kind reads one byte per item (perf 18).
- **Struct of arrays:** a loop over `list.items(.tag)` reads one byte per item, not the whole
  item (perf 2).
- **Small node + extra array:** a node is `{ tag, token, data: { lhs, rhs } }`. A node with
  more children stores `count, child...` in the shared `extra` array and keeps the start index
  in `rhs` (perf 2).
- **Strings by offset:** all bytes in one `std.ArrayList(u8)`; a string is an offset. Intern
  with `std.HashMapUnmanaged(StringId, void, Context, ...)` and `getOrPutContextAdapted`: look
  up by `[]const u8`, store the id. Do not key a map by slices into a buffer that grows: the
  keys dangle after the next growth (perf 4).
- **Lock the layout:** `comptime assert(@sizeOf(T) == 16);`, flags in a `packed struct(u8)`
  (it compares with `==` and converts with `@backingInt` and `@fromBackingInt`, lang 5), `u8`
  tags, `u32` counts. A layout change then fails the build, not the benchmark (perf 5).
- **Hot and cold split:** keep the fields that the hot loop reads in one array; move rare
  fields (debug names, source positions) to a side array with the same index.
- **One block, typed offsets:** when a subsystem has a fixed capacity, compute its layout as a
  pure function of the capacity (`std.mem.alignForward` per member), take one allocation and
  refer to members by a typed offset from the base. The block then copies with one `@memcpy`,
  moves and saves to disk, and no pointer needs a fixup (perf 13).
- **Zero is empty:** design each record so that all-zero bytes mean "empty", and state it
  with a `comptime assert`. A zeroed block is then valid with no init loop, and a clear is
  one `@memset` (perf 13).
- **Summary flag:** keep one flag per row or block that says "an item here may need the slow
  path". It may stay true with nothing left, but it must never be false when such an item
  exists. Test the flag, then do one bulk operation instead of per-item work; verify "no
  false negative" in Debug (perf 13).
- **Side table for rare data:** keep the item small with one flag, and store the rare payload
  in a table keyed by the offset or id of the item. Only flagged items pay. A move of the item
  must move its entry.
- **Hash maps:** managed `std.AutoHashMap` (also `StringHashMap`, `HashMap`) is supported
  and is not deprecated. Prefer `std.AutoHashMapUnmanaged` for new code: it starts as
  `.empty`, takes the allocator per call and stores none. Do not rewrite an existing managed
  map, unless a measurement shows that the unmanaged form is faster there (`checks/probe.zig`,
  "array list and hash map").
- **Dense maps and small sets:** `std.array_hash_map.Auto(K, V)` (also `.String(V)`,
  `.Custom`) when you iterate the entries: keys and values are arrays, in insertion order.
  `std.EnumSet(E)` or `std.bit_set.Static(n)` for a set over a small domain: one integer, no
  allocation. Each starts as `.empty` (perf 17, stdx 1).
- **Block-local allocators:** when a one-block layout needs dynamic parts inside the block,
  the allocator must also live in the block: a bitmap allocator that gives out fixed-size
  chunks as offsets, or a fixed-capacity open-addressing hash map whose storage is a slice of
  the block (with backward-shift deletion, because a map that cannot grow cannot clean
  tombstones). Neither holds a pointer or an `Allocator`, so the block still copies with one
  `@memcpy`. The capacity is part of the layout: a full block is an error that the owner
  handles. There is no compiled example here; read the implementations in Sources first.

## 4. Handles: identity that survives reuse

When slots are freed and reused, add a generation: `Handle = packed struct(u64) { index: u32,
generation: u32 }`. A remove increments the generation of the slot, so an old handle fails
`get` and does not reach the new item (perf 3).

- A handle is identity, not ownership: the pool owns the items.
- Generations wrap (`+%=`); 32 bits are enough for most pools. Use a separate durable id for
  data that is saved or that crosses processes.
- Threads, callbacks and queues carry handles or ids, never pointers to pool items.

## 5. Hot loops

- Batch: check the whole batch once (lengths, limits, permissions), then run a tight loop
  with no error path and no per-item validation (perf 15). Take a lock, a syscall or an
  allocation once per batch, not once per item.
- Pass slices and scalars to standalone functions, not `self`, because the values then stay
  in registers. In a method, copy the fields to locals before the loop and write them back
  once after it.
- Use a labeled `switch` with `continue :label next` for an interpreter loop: one indirect
  jump per operation (`checks/probe.zig`, "labeled switch").
- Put `@branchHint(.unlikely)` or `.cold` on error and slow paths, and keep them out of line.
- Do not allocate, hash or format per iteration when a precomputed index can do the work.
- `@prefetch(p, .{ .rw = .read, .locality = 3, .cache = .data })`: write every option.
- An assert before the loop is also a hint to the optimizer (style-safety.md section 1).
- The compiler does not make a full-width vector loop from a plain loop. For scans, sums and
  counts over large data, write `@Vector` code (simd-parsing.md).

## 6. Work on several cores

Design the job so that N lanes run the same code on their own part of the data, and one step
combines the results. Most parallel bugs come from shared mutable state, so remove it by
construction. The task API (`Io.Group`, futures, limits) is in async-io.md.

- **Split by lane:** lane `i` of `n` takes one contiguous range and writes one result slot.
  Pad each slot to `std.atomic.cache_line`, so that lanes do not share a line (perf 7).
- **Uneven work:** lanes take chunks from one `std.atomic.Value(u32)` with
  `fetchAdd(chunk, .monotonic)` (perf 7).
- **The join is the publication point:** read the results only after `group.await(io)` or
  `thread.join()`. Another thread waits by blocking on an `Io.Event` or `Io.Condition`
  (async-io.md section 3).
- **Memory per lane:** one arena or scratch buffer per lane; no shared allocator in the loop.
- Parallel work needs enough work per lane to pay for the scheduling. Measure one lane
  against N on small and large inputs, and check that the output is identical (a float sum
  can change with the order).

## Sources

- Zig std: `heap.zig`, `heap/ArenaAllocator.zig`, `heap/BufferFirstAllocator.zig`,
  `heap/SafeAllocator.zig`, `heap/memory_pool.zig`, `array_list.zig`, `multi_array_list.zig`,
  `hash_map.zig`, `array_hash_map.zig`, `atomic.zig`, `start.zig` (the choice of `init.gpa`).
- The Zig compiler: `lib/std/zig/Ast.zig` (nodes + `extra_data`), `src/InternPool.zig`.
- Andrew Kelley: "Programming Without Pointers", "A Practical Guide to Applying Data-Oriented
  Design". Ryan Fleury: "Untangling Lifetimes: The Arena Allocator", "Multi-Core by Default".
- [tiger-style.md](tiger-style.md), section "Performance": the design sketch and batching.
- Ghostty (github.com/ghostty-org/ghostty, commit `3f2fe14`), under `src/`:
  - one block, offsets, zero is empty, summary flags: `terminal/page.zig`, `terminal/size.zig`;
  - cached pointer: `terminal/Screen.zig` (the cursor);
  - block-local allocators: `terminal/bitmap_allocator.zig`, `terminal/hash_map.zig`,
    `terminal/ref_counted_set.zig`;
  - OS pages and the pool with an outside free list: `terminal/mem.zig`,
    `datastruct/untouched_pool.zig`;
  - side tables: `terminal/hyperlink.zig`; benchmark alignment:
    `benchmark/TerminalStream.zig`.
