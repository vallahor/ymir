---
name: zig-lang
license: MIT
description: >-
  Zig 0.18 core for any task that reads or writes .zig, build.zig or build.zig.zon: the APIs that
  changed since older Zig, main and std.Io, core rules for data layout, safety, limits, memory
  and tests, and a map of references (performance, style, SIMD, C ABI, async, build).
---

# Zig 0.18
Your training data is mostly Zig 0.11 to 0.14; much of it no longer compiles. This file is the
core: read it whole, then read only the references that the task needs. When an API is unsure,
read the std source, not memory (`std_dir` in `zig env`). The examples are compiled:
`zig test checks/<file>.zig`. A citation such as "perf 13" is section 13 of `checks/perf.zig`;
"ct" is `comptime.zig`, "interface" is `interface.zig` with the type file `Source.zig`, and
`lang.zig`, `io.zig` and `stdx.zig` hold the examples of this file.

## Reference map: read the file before you write the code that it covers

- [performance-memory.md](references/performance-memory.md): when you design a data structure,
  choose an allocator, write a hot loop, split work over cores or measure speed.
- [style-safety.md](references/style-safety.md): when you write asserts, set limits, shape a
  function, design error paths, choose a dispatch form, write an interface or name things.
- [simd-parsing.md](references/simd-parsing.md): when you write a byte scanner, tokenizer,
  decoder or state machine, use `@Vector`, or build a table at compile time.
- [comptime.md](references/comptime.md): when you decode any text input (wire, settings, a
  script, input events, menus), turn text into an enum, switch over many names, write a
  generic type or function, read `@typeInfo`, or build a table or type at compile time.
- [async-io.md](references/async-io.md): when you use `io.async`, `io.concurrent`, `Io.Group`,
  `Io.Queue`, cancelation or locks, or pass data between threads.
- [c-abi.md](references/c-abi.md): when a Zig library exports functions or types to C.
- [build-test.md](references/build-test.md): when you write or change `build.zig`, add C
  sources or a library artifact, need more of the test API (fuzz, files, failures), or
  manage the build cache (clean builds, worktree cleanup).
- [std-patterns.md](references/std-patterns.md): when you make a file, a type or a public API.
- [rules.md](references/rules.md): when you write code that a core rule with a card covers
  (the list is under "Core rules"), or a review cites a rule id.
- [tiger-style.md](references/tiger-style.md): the full TigerStyle text; read a section only
  when a rule in style-safety.md needs the reasoning behind it.

## Write Zig the way the std does

Each line has its std citations, its use and its pitfall in std-patterns.md, by section.

- **A file with one main type is that type**: `const T = @This();`, top-level fields, and
  `const T = @import("T.zig");` at the use. Never a `pub const T = struct { ... }` wrapper in
  the file: every use then reads `mod.T`. A file with no fields is a namespace (sections 1
  and 2, `checks/Source.zig`).
- Name the type in its methods (`r: *Reader`); `const Self = @This();` only in a struct that
  a generic function returns (sections 3, 4). Make values with decl literals (`.empty`,
  `.init`, `.fixed(&buffer)`); a container takes the allocator per call (sections 5, 6).
- An interface is a pointer with a vtable (`std.mem.Allocator`), or a field that the
  implementation embeds and never copies (`std.Io.Reader`): section 7, style-safety.md section 5.
- Optional arguments are a last `options: Options` parameter with defaults (`.{}`). `init`
  returns the value; `deinit` ends with `self.* = undefined;`. An iterator is a struct with
  `next() ?T` (sections 8 to 10; idiom 1, idiom 2). Sections 11 to 15: typed index enums, a
  named error set per public function, target switches on `builtin`, tests, doc comments.

## Workflow

- Run `zig version` first. Pin `.minimum_zig_version` in build.zig.zon. Use the LLVM backend:
  the self-hosted backend (`-fno-llvm`) hangs on aarch64-macos with 0.17/0.18-dev.
- Iterate with a type check, not a full build: `zig build check` (watch: build-test.md section 1).
- When the change is done: the tests of the changed area (`zig build test -Dfilter=NAME`), then
  `zig fmt` on the changed files. Read the first `error:` and its `note:` lines. The project says
  when the whole suite runs (often once, when the work is integrated).
- For `std.c` and OS calls, read the definitions for each target and ABI. Type-check the
  affected roots for each supported target triple. Record the triples and exits; a cross-build
  checks types and sentinels, not runtime behavior.
- Use the default thread stack unless you need a different size. Check the target libc minimum
  and static TLS cost, then spawn and join a thread with that size on the target runtime.
- Read the source, do not guess. A bug, a crash or an unclear behavior near a call into the
  std, a library or a dependency (`zig-pkg/`, the global cache, C headers and sources): read
  the code that the call reaches, then the whole module (its doc comments and its other
  functions), then grep that code base for other uses of the same function or declaration.
  When you replace a std option default (`.default` to `.omit`), read what the default did and
  keep every input it served (std sent Basic auth from URL userinfo); test that input.
  The library uses its own API correctly: copy its pattern, and compare it with yours to find
  the fault. Do not try a change before you can name the cause from the source. Example:
  `Io.Reader.ending` is a `@constCast` of a `const`, and `readSliceShort` writes `r.seek`
  through it (a fault on Linux, where the const is read-only); `debug/Pdb.zig` copies
  `.ending_instance` into a `var` and uses that copy.
- Release modes: `zig build -Doptimize=ReleaseFast` (or `--release=fast`), `zig test
  -OReleaseFast`. In this project, only when the user asks for it; name the mode of each measurement.

## Wrong (old Zig) → right (0.18)

† marks a deprecated form that still compiles; the other old forms are compile errors. ‡:
managed `std.AutoHashMap` is supported and is not deprecated; prefer `std.AutoHashMapUnmanaged`
for new code.

| Old | 0.18 |
|---|---|
| `std.ArrayList(T).init(gpa)`, `ArrayListUnmanaged` | `var l: std.ArrayList(T) = .empty;` (no stored allocator) |
| `l.append(x)`, `l.deinit()` | `try l.append(gpa, x)`, `l.deinit(gpa)`: allocator per call |
| `std.json.Array.init(gpa)` | `var a: std.json.Array = .empty; try a.append(gpa, v);` |
| `packed struct(u8)` / `packed union` | `bitpack struct(u8)` / `bitpack union` |
| `a catch null != null` (mixed precedence) | `(a catch null) != null` (`zig fmt --upgrade` upgrades files) |
| `const s = std.ascii.lowerString(&buf, in);` | `const s = buf[0..in.len]; std.ascii.lowerString(s, in);` (`void`, exact len) |
| `term.success()` (`std.process.Child.Term`) | `term.eql(.success)` (`Term.success` is `const .{ .exited = 0 }`) |
| `walker.deinit()` (`std.Io.Dir.Walker`) | `walker.deinit(io)` |
| `AutoHashMap(K, V).init(gpa)` ‡ | `std.AutoHashMapUnmanaged(K, V) = .empty`, `put(gpa, k, v)` |
| `AutoArrayHashMapUnmanaged`, `StaticBitSet`† | `std.array_hash_map.Auto`, `std.bit_set.Static` |
| `PriorityQueue.init(gpa, ctx)`, `add` | `= .empty`, `push(gpa, x)`, `pop()`: least item first |
| `std.fifo.LinearFifo` | `std.Deque(T) = .empty`, `pushBack(gpa, x)`, `popFront()` |
| `std.BoundedArray` | `std.ArrayList(T).initBuffer(&buffer)` + `appendAssumeCapacity` |
| `std.io.getStdOut().writer()` | `std.Io.File.stdout().writer(io, &buffer)`, then `&w.interface` |
| `std.io.fixedBufferStream` | `var w: std.Io.Writer = .fixed(&buf);` + `w.buffered()` |
| `list.writer()` | `std.Io.Writer.Allocating = .init(gpa)`, `&aw.writer`, `aw.written()` |
| `std.fs.cwd()` | `std.Io.Dir.cwd()`; every file, network and time call takes `io` |
| `dir.readFileAlloc(gpa, path, max)` | `dir.readFileAlloc(io, path, gpa, .limited(max))` |
| `std.time.Timer`, `milliTimestamp` | `std.Io.Timestamp.now(io, .awake)`, `.untilNow(io, .awake)` |
| `std.Thread.Mutex` | `var m: std.Io.Mutex = .init; try m.lock(io); m.unlock(io);` |
| `std.Thread.sleep(ns)` | `try io.sleep(.fromMilliseconds(1), .awake)` |
| `std.net`, `crypto.random` | `std.Io.net` (needs `io`); `io.random(&b)`, `io.randomSecure(&b)` |
| `@setCold(true)` | `@branchHint(.cold)` as the first statement of the block |
| `@cImport(...)`, `b.addTranslateC(...)` | explicit Zig `extern` C-ABI module (or external `translate-c` pkg) |
| `DebugAllocator` †, `GeneralPurposeAllocator` | `init.gpa` (main); `std.heap.SafeAllocator` |
| `argsAlloc`, `getenv` | `init.minimal.args.toSlice(arena)`, `init.environ_map.get(k)` |
| `builtin.mode == .Debug` | `.debug`, `.safe`, `.fast`, `.small` |
| `@Type(.{ .int = ... })` | `@Int(.unsigned, 12)`, `@Struct`, `@Union`, `@Enum`, `@Tuple` |
| `.@"struct".fields`, `meta.fields` | `.@"struct".field_names`, `.field_types`, `.field_attrs` |
| `std.builtin.Type` † | `std.lang.Type`: parallel slices per field (comptime.md section 3) |
| `@intFromEnum`, `@enumFromInt` † | `@backingInt(e)`, `@fromBackingInt(n)` (`bitpack` structs too) |
| `[_]u8{0} ** n`, `"ab" ** 3` | `@splat(0)` with a result type: `**` is removed, `++` stays |
| `std.mem.indexOf*` † | `std.mem.find`, `findScalar`, `findLast`, `findPos`, `findAny` |
| `std.mem.copyForwards`, `copyBackwards` † | `@memmove(dest, source)`: the regions may overlap |
| `std.fmt.bufPrint`, `allocPrint` † | `std.mem.print(&buf, fmt, args)`, `gpa.print(fmt, args)` |
| `dupeZ(u8, s)`, `bufPrintZ` | `gpa.dupeSentinel(u8, s, 0)`, `std.mem.printSentinel(&b, f, a, 0)` |
| `refAllDeclsRecursive(@This())` | `std.testing.refAllDecls(@This())` in each file with tests |
| `format(self, fmt, opts, w)` | `fn format(self: T, w: *std.Io.Writer) std.Io.Writer.Error!void` |
| `usingnamespace`, `async`/`await` | removed: re-export each decl; use `io.async`, `Io.Group` |
| `var n: u32 = undefined; n += 1;` | `var n: u32 = 0;` (compiles; the read is illegal behavior) |

## main and Io

```zig
const std = @import("std");

pub fn main(init: std.process.Init) !u8 {
    const io = init.io; // passed explicitly, like an allocator; `init.gpa` is the allocator
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file = std.Io.File.stdout().writer(io, &stdout_buffer);
    const out = &stdout_file.interface;
    try out.print("{d} args\n", .{args.len});
    try out.flush();
    return 0;
}
```

- Library code takes `io: std.Io` and `gpa: std.mem.Allocator` as parameters; it makes neither.
- A function that reads or writes takes `*std.Io.Reader` or `*std.Io.Writer`. A file gives
  them (`var fr = file.reader(io, &buffer);`, then `&fr.interface`), memory gives
  `.fixed(bytes)`, and `std.Io.Writer.Discarding` drops the bytes. `r.takeDelimiter('\n')`
  returns a line or null; `takeInt` and `writeInt` take the type and the byte order (io 1, io 2).
- `std.debug.print` locks stderr and drops write errors: for debugging, not for output. Verbs:
  `{d}` number, `{s}` string, `{x}` hex, `{c}` byte, `{f}` calls `format`, `{any}`, `{t}` tag,
  `{q}` quoted, `{B}` byte size, `{?d}` optional, `{!d}` error union; pad with `{d:>4}`, `{x:0>4}`.
- Casts take the type from the destination: `const small: u16 = @intCast(n);`, or inline
  `@as(u16, @intCast(n))`. A decl literal resolves in the result type, also through `?T` and
  `E!T`: `= .empty`, `.fixed(&buf)`, `.{ .limit = .of(8) }`, `= try .initCapacity(gpa, 4)`
  (lang 3).
- An untyped `const flag = 1;` is a `comptime_int` that takes the result type (`bits |= flag`).
  Give it a type (`const flag: c_int = 1;`) where the expression has none: `if (c) flag else 4`,
  `var v = flag;`, `flag << shift` (stdx 4).
- `std.fs.path` has a function per OS form (`resolveAllocPosix`, `resolveAllocWindows`,
  `isAbsoluteWindows`, `dirnamePosix`) that runs on any host: one test covers both forms (probe).
- `for (items, 0..) |item, i|`, `for (0..n) |i|`, `for (&out, a, b) |*o, x, y|` (equal lengths).
  `@splat(@splat('.'))` fills a nested array; `text[i..][0..n]` is a start and a length;
  `const key, const value = std.mem.cutScalar(u8, text, '=').?;` splits once (lang 4).
- `switch` is exhaustive. A labeled `switch` with `continue :sw next` is a dispatch loop. With
  a union operand (`sw: switch (State{ .start = {} })`, `continue :sw .{ .digits = 0 }`) it is
  a state machine whose states hold their own data (lang 2).

## Core rules

Goals, in order: safety, then performance, then developer experience.

- Ids: each rule has one (D2, S5, T13, H4). Cite the id in a report, a review or a brief.
- Levels are in the verb. "Never", "must", "no" and D1 to D6: a break needs a recorded user
  exception. A plain imperative: follow it, or name the rule and the reason in the report.
  "Prefer", "about" and "by default": a default; a comment with the reason may change it.
- `[ymir]` marks a rule of this project, not of Zig.
- Cards: D2, D5, D6, S4, S5, C2, C10, C12, M3, T3 and T13 have a card in
  [rules.md](references/rules.md): the wrong and the right form (compiled in
  `checks/rules.zig`), the closed list of exceptions, the reason, and a command that finds a
  break in a diff. Read the card before you write code that its rule covers.

### Data layout (enforced)

A change that breaks one of these (D1 to D6) is wrong even when it compiles and passes tests.
Fix it, or get an explicit exception from the user and record it with the reason.

1. Many-item records (nodes, tokens, instructions) live in `std.MultiArrayList(T)` or parallel
   arrays, never one allocation per item. Children are `u32` indices; variable-size children
   go in one shared `extra` array.
2. A field that refers to another object is a typed index (`enum(u32) { none = maxInt(u32), _ }`)
   or a generational handle, never `*T`, `?*T` or `[]*T`. Resolve it at the use site.
3. Frames and stacks are arrays: a frame names its caller by index, and locals are a range in
   one shared slot array.
4. A pointer may live in a parameter or a local for one call, while nothing can grow or free
   the storage. It must not stay in a field that outlives the call, cross a thread or point
   into a growable array. A stored callback (a context pointer with a function pointer) is a
   stored pointer: store the value, an enum or a typed index, and resolve it at the use site.
5. Data that comes in variants is a `union(enum)` with a `switch`: each variant holds only its
   own fields, the switch is exhaustive, and many values go in `std.MultiArrayList(U)` (tags
   and payloads in two arrays). Lock the size with `comptime assert(@sizeOf(U) == N)`. Put the
   methods on the union: `|*payload|` changes it in place, `u == .tag` tests the variant,
   `std.meta.Tag(U)` is the tag enum, and `inline else => |payload, tag|` serves variants of
   one shape (lang 1).
6. Text lives only at the edges (wire, argv, settings, db, file formats, script lines, input
   events, screen, log). Decode it once where it enters: a closed set is an enum, structured
   input (a command, an event, a binding) is a `union(enum)` with typed arguments, an open set
   (ids, names) is a typed id, and an unknown word is an error there. Inside, pass and `switch`
   on those values: no `mem.eql` decisions, no string kinds, states or ids in fields or map keys.
   Text is made again only where it leaves, from the value. User content (a prompt, file text,
   a search query) stays text (comptime.md section 1, ct 13).

Exception: a field may cache a pointer into storage that never moves, for a measured hot path,
with one owner, one refresh function and an assert against the index. The conditions and the
review commands are in performance-memory.md section 3.

### Safety and asserts

- S1. Assert arguments, results and invariants, about two asserts per function. One property per
  assert; write an implication as `if (a) assert(b);`.
- S2. `assert` is for programmer errors only. Data from outside gets an error value. In ReleaseFast
  a failed assert is `unreachable`, so a wrong assert is illegal behavior.
- S3. Lock layouts and relations between constants: `comptime { assert(@sizeOf(Value) == 16); }`.
- S4. A function that can fail returns an error union `E!T`; a public function names its error
  set (`error{ Empty, TooLarge }`, merged with `||`). `?T` is "absent is normal"; detail for a
  person goes in a `?*Diagnostics` the caller passes (style-safety.md section 4).
- S5. Handle every error: `try`, `errdefer` on the line after the acquire (a statement, with no
  capture), `catch |err| switch (err)` with named arms and `else => |rest| return rest` for
  the errors that pass through (lang 7). Never `catch {}` and never `_ =` on an error union.
- S6. After the last fallible step of a state change: `errdefer comptime unreachable;`. Reserve
  the memory for the result before the step that takes or commits (read a row, mark mail
  delivered): an allocation that fails after it loses the data.
- S7. One owner per release. If a callee releases on its own failure (`defer unlock`), the caller
  keeps no armed `errdefer` that releases again: after a failed commit the lock was left twice.
- S8. A stored result that can fail is a tagged union with a `ready` and a `failed` case; "no
  value" is `?T`, so every value of `T` stays valid (style-safety.md section 4).

### Control flow, limits and names

- C1. To wait, block on `Io.Event`, `Io.Condition` or a future, with one `Io.Timeout`. Short
  parallel tasks go to `io.async` or `Io.Group` with one result slot each; every child process
  gets a timeout (async-io.md section 3).
- C2. Put a limit on every loop, queue, buffer and input. Name it with the unit and the qualifier
  last (`depth_max`, `timeout_ms_max`) and return a clear error at the limit. A retry (an
  interrupted call, "again", busy) is a loop: count it and fail at the limit.
- C3. Check before the effect: admit the call before you read, open or run anything for it, and
  use the object that was checked (the open handle, the resolved path), not a second lookup.
  Change stored state only after the receiver has the effect.
- C4. A value read from another module's record keeps that record's type (a signed exit stays
  signed); do not declare a narrower copy.
- C5. A pid, process group, fd number or port that you keep after its owner ended can name a new
  owner. Do not signal, attach or grant access from the kept number alone: keep the handle, or
  prove the identity again at the use.
- C6. A stop or deadline check that runs after an effect was accepted returns the effect's result
  (the receipt), not the stop.
- C7. No recursion by default: use a loop with a fixed-capacity stack. Recursion needs a `depth`
  argument, an error at `depth_max` and a test that reaches the limit.
- C8. The parent function keeps the branches, the loops and the state; helpers are pure leaves.
  Check this when a function passes about 70 lines; a flat `switch` or a table may be long.
- C9. Write positive conditions (`if (index < count)`) and nested `if`/`else`, not compound ones.
- C10. Store `u32` or smaller (fields, indices, counts). Use `usize` only where the language gives
  it (slice `len`, `for (0..n)`, std and C APIs). Convert once with `@intCast`, next to the
  limit that proves the fit. State the rounding: `@divExact`, `@divFloor`, `@divTrunc`, `@divCeil`.
  A float constant is `1.0 / 3.0`: `1 / 3` is an integer division and gives 0.
- C11. Names: no abbreviations; `gpa` or `arena`, not `allocator`. `[ymir]` `snake_case`
  functions and variables, `PascalCase` types, `SCREAMING_SNAKE_CASE` constants (`DEPTH_MAX`),
  `_` inside compound words. At most 100 columns; comments say why (style-safety.md section 6).
  Name an outside source in a comment (where it comes from, why); never call code a copy.
- C12. `[ymir]` No `anytype` parameter in a new API (the exception: style-safety.md section 5).

### Memory and allocators

- M1. Every function that allocates takes the allocator, named by contract: `gpa` (the caller
  frees), `arena` (freed in bulk), `scratch` (never escapes).
- M2. One lifetime, one owner: `var arena: std.heap.ArenaAllocator = .init(gpa);` with
  `defer arena.deinit();`, and `_ = arena.reset(.retain_capacity);` between runs.
- M3. The steady-state path does not allocate. Reserve first (`ensureUnusedCapacity`, then
  `appendAssumeCapacity`) or take the memory at init (`initBuffer` + `appendBounded`).
- M4. Hot loops: check the whole batch once, then loop with no error path. The compiler does not
  make a full-width vector loop from a plain loop: write `@Vector` code for a hot scan.

### Tests

- T1. Reference every file with tests from a test root, directly or through a `test` block. Prove
  reachability through the normal build root, not a direct file test. Filter for the new test;
  require its name and a nonzero pass count, or observe its intended failure before the fix.
- T2. Run each option-gated test set with its required build flags. Check the run summary for its
  suite-specific pass count or named passes. A compile, skip or whole-build count is not proof.
- T3. Return a named error when a fixture lookup fails, not `orelse unreachable` or `.?`. Run a
  missing-key case and use `expectError` to check that it fails without a panic.
- T4. Use `std.testing.allocator` (fails on a leak or a double free) and `std.testing.io`.
- T5. A test reaches no real user state (`HOME`, keychain, the live project folder). Inject the
  reader or the command and refuse the real one in test builds. A fixture that starts a host
  makes its own `.git` boundary and ends its children at teardown.
- T6. A skipped test is listed with its reason. A skip for a missing component (a library, a
  tool, a variable) is a gap, not a pass.
- T7. `[ymir]` Retired on 2026-12-03 (AGENTS.md "Handoff and review"): a new test needs no origin
  marker. The markers in the tree stay.
- T8. `try std.testing.expectEqual(3, actual);`: expected first; a literal takes the type of
  `actual`.
- T9. Use `std.testing.expect*`, not `assert`: a release test run does not detect a failed `assert`.
- T10. Cover the error paths: `try std.testing.checkAllAllocationFailures(gpa, function, .{args});`.
- T11. A fast path (SIMD, table, cache) keeps its simple version as the reference. Test both on
  seeded random input (`std.Random.DefaultPrng`), also with `-OReleaseFast`.
- T12. A test must fail without its fix: remove the production hunk, run the test by name, keep the
  red log, then restore. A test that still passes proves nothing; fix the test.
- T13. Do not make an existing check easier: an exact comparison stays exact (not `startsWith`, not
  the two ends of a string), and an assertion or a fixture step is not removed. The fixture
  installs what production installs, through the same entry point.

### Before handoff: read your own diff

Reviews of this project found the same faults again and again. `[ymir]` Run
`zig build diff_lint -Dbase=<base>` first: it fails on H1 and on `catch {}`, and it lists the
candidates of H2 and H4 (fix each, or name it with the reason in the report). Then read
`git diff <base>...HEAD` once and fix each of the others (H1 to H9) in the changed lines.
rules.md "Find a break in a diff" has a command for H3, H5 and H7:

1. A line over 100 bytes, also a test name or a string literal (split it with `++`; `zig fmt`
   does not split it).
2. A new `anytype`, `anyerror`, `catch {}`, or a `pub fn` with an inferred error set (`!T`).
3. A new field that holds a pointer, a slice of pointers or a callback.
4. A new `std.mem.eql` decision on a closed set, or a kind, state or id stored as text.
5. A new loop, retry, queue, buffer or input with no named limit and no error at the limit.
6. A read, open or run that comes before its admission check, or a second lookup after it.
7. A new or changed test that you did not see fail, or an expectation that became weaker.
8. Text that a model or a user sees: compare its bytes with the source of the wording, on the
   refusal and error paths too, not only on the normal case.
9. Fix the class, not the case. After a fix, search the code base for sibling call sites of the
   same helper, guard or pattern, and fix or list each one. When a type, a field, an enum
   variant or a result shape changes, list every consumer and check each. Update each
   hand-kept mirror (tables, docs, ledgers, wire texts, the client side of a wire) and its
   test. Prefer one test at the shared choke point over one test per site.
