# Style and safety (Zig 0.17.1)

Read this when you write asserts, set limits, shape a function, design error paths, choose a
dispatch form or name things. Rules have the form "do X when Y, because Z". The examples are
compiled in `checks/style.zig` (`zig test checks/style.zig`); "style 6" is section 6 of that
file, and "interface 2" is section 2 of `checks/interface.zig`.

Order of goals: safety, then performance, then developer experience. Fix a known defect now,
because a problem found in design costs less than the same problem found in production.

## 1. Assertions

- Use `std.debug.assert` for a **programmer error**: a state that correct code cannot reach.
  Return an **error value** for an operating error (bad input, full disk, network), because
  the caller must handle it. Never validate data from outside with an assert (style 2).
- In ReleaseFast and ReleaseSmall a failed assert is `unreachable`: the optimizer assumes the
  condition. So a wrong assert is illegal behavior in release, and a correct assert before a
  loop can remove the bounds check of every iteration.
- Assert the arguments, the result and the invariants of every function: about two asserts
  per function. A function with no assert must have none to make.
- Check one property at two places, for example before the bytes are written and after they
  are read back, because one side catches what the other side missed (style 2).
- Split `assert(a and b)` into two asserts, because the failure then names the cause. Write
  an implication as `if (a) assert(b);` (style 4).
- Assert relations between constants and the size of fixed layouts in a `comptime { }` block,
  because the check then fails the build, before any run (style 1).
- Assert what you expect and also what must not happen. Give every `if` its `else` or an
  assert for it. Test valid data, invalid data and the step where valid becomes invalid.
- Do not put a call with side effects in an assert: the argument must be free to remove.
- Tests use `std.testing.expect*`, not `assert`, because a release-mode test run does not
  detect a failed `assert`.

### Asserts in hot loops, and slow checks

- Default: `std.debug.assert`. The optimizer removes the call in release (measured here,
  ReleaseFast on aarch64: no call and no branch left for `assert(i < n)` before `items[i]`).
- Use an `inline` assert (style 10) only in a profiled hot loop whose disassembly still shows
  a call. Keep `std.debug.assert` in Debug, because an inline assert breaks stack traces.
- Put a whole-structure check (O(n) or more) behind a `slow_checks` constant that is true
  only in Debug (style 10), because a safe build that runs it per operation is too slow to
  use. Cheap asserts stay on in every safe build.

## 2. Limits and memory

- Put a limit on every loop, queue, buffer and input size. Name it as a constant with the
  unit and the qualifier last (`depth_max`, `source_size_max`) and return a clear error at
  the limit (style 6). A loop that must not end says so with a comment.
- **The steady-state path does not allocate.** Two cases:
  - A server, engine or device with known limits: take all memory at init from the `_max`
    constants and return `error.QueueFull` and the like at the limit (style 7).
  - A tool whose data grows with its input (a parser, a script heap): use an arena or `gpa`
    per lifetime, reserve before the hot loop and limit the input size.
- **Recursion.** Default: none. Use a loop with an explicit fixed-capacity stack, because the
  depth is then data with a limit and not a stack overflow (style 6). An algorithm that is
  recursive by nature (a recursive-descent parser, a tree evaluator) may recurse when all four
  hold: every call passes `depth`; `depth >= depth_max` returns an error; a comment compares
  `depth_max` times the largest frame with the stack size; a test reaches the limit
  (style 6b). The reason for the exception: an explicit stack for a grammar hides the grammar,
  and the limit already gives the bound.
- **Integer sizes.** Store `u32` or smaller in data: fields, indices, counts, handles and
  anything written to disk or sent, because it is half a pointer and the same on every
  target. Use `usize` where the language gives it: a slice `len` or index, `for (0..n)`,
  `@sizeOf`, std parameters, C `size_t`. Convert once at the boundary with `@intCast`, next to
  the limit that proves the fit (`assert(source.len <= source_size_max)`).
- `index`, `count` and `size` are three quantities: `count = index_last + 1`,
  `size = count * unit`. Convert in one named place and widen before the multiply (style 3).
- State the rounding of every division: `@divExact`, `@divFloor`, `@divTrunc`, `@divCeil`
  (stdx 3), or `std.math.divCeil` with an error for a bad divisor (style 5).
- Zero the padding and the unused tail of every buffer that is written out, hashed or
  compared, because old bytes otherwise leak or break determinism (style 2).

## 3. Functions and control flow

- **Function length.** About 70 lines (one screen) is a trigger, not a hard limit. When a
  function passes it, ask: does it mix control flow with leaf work, and does it keep many
  variables live at once? If yes, split it: the parent keeps every `if`, `switch` and loop
  and the state; the helpers are pure and get only what they read (style 14). If no, leave
  it: a flat `switch` with short arms, a table or a test body may be long, because a split
  there scatters one decision. Do not split only for the number: a helper with eight
  parameters, or one called from one place in a hot loop, is worse than a long function.
- Split a compound condition into nested `if`/`else`, and an `else if` chain into
  `else { if { } }`, because each case is then visible and can have its own assert.
- State conditions positively: `if (index < count) { ok } else { not ok }` (style 4).
- Parenthesize mixed operator precedence (bitwise, shift, `orelse`, `catch` combined with
  comparisons or arithmetic): clearer today and required by partial operator precedence in Zig 0.18+.
- `@bitCast` reinterprets logical bit order (LSB-first, endian-agnostic), supports enums, and
  forbids vectors of pointers; use `std.mem.readInt`/`writeInt` when wire or file byte order matters.
- On Windows, prefer `std.Io`, then `std.os.windows.ntdll` over manual `kernel32` wrappers
  (`ntdll` returns `NTSTATUS` directly without `GetLastError` or hidden DLL/heap overhead).
- Declare a variable at the smallest scope, next to its use. Do not keep a copy or an alias
  of a value that can change, because the copies go out of sync.
  `?u64`, then `!u64`, because each extra case is a branch at every call site (style 13).
- Use an `options` struct when two arguments have the same type or one can be `null`, because
  the call site then names them (style 9). Pass singletons (`gpa`, `io`) by position, from
  general to specific; callbacks last.
- Write every option of a library call at the call site, because a changed default then
  cannot change the program.
- Pass a value larger than 16 bytes as `*const T` when you do not want a copy. Initialize a
  large struct in place through an out pointer (`fn init(self: *T) !void`); if one field
  needs that, its container does too (style 8).
- A precondition that held before a suspend point (`await`, a blocking `io` call, a lock) can
  be false after it: check it again.
- Do not act on an external event inside its callback. Put it in a bounded queue and take a
  batch at your own pace, because control flow then stays yours and the work per step has a
  limit.

## 4. Errors

- A function that can fail returns an error union: `fn parse(text: []const u8) ParseError!u16`.
  The error set names every failure: `const ParseError = error{ Empty, TooLarge };`. Sets
  merge with `||` (`ParseError || Allocator.Error`); `!T` alone infers the set and fits
  private helpers, while a public function names its set.
- The caller propagates with `try f()`, handles with `f() catch |err| switch (err) { ... }`
  (one arm per error, the compiler checks that none is missing), or gives a default with
  `f() catch value` when the failure is expected and harmless. `else => |rest| return rest`
  passes the other errors on, with the handled ones removed from the set (lang 7).
- The error is the only failure channel: the value of `E!T` exists only on success.
- `?T` means "absent is a normal answer" (a lookup miss, the end of a list), never "it failed".
  When the caller must tell "missing" from "broken", use `E!?T`.
- Detail for a person (line, column, the bad key) goes in a `Diagnostics` struct that the
  caller passes as `?*Diagnostics`; the function fills it and still returns the error value.
  Turn the error into text only at the edge (wire, log, display), with one `switch` over the
  set (style 15).
- At a module boundary map the callee's errors to the caller's set with
  `catch |err| switch (err) { ... }`, each arm named. Keep `anyerror` out of public APIs
  (a callback type may need it). A function-pointer field or a vtable entry also names its set:
  the callers can then switch over it.
- Write an inline merged set in a signature in parentheses: `(LoadError || Allocator.Error)!void`
  and `err: (ParseError || Allocator.Error)`. A name for the merged set reads better when it
  is used twice (style 20).
- A function that takes the errors of several callees (one place that maps them to a code or a
  text) has their merged set as its parameter type. Each callee's smaller set coerces to it,
  and the `switch` still checks every arm (style 20).
- A function that only checks returns `E!void`; the texts stay in the edge function. An
  outcome that is not a failure (allowed, read-only, hidden) is an enum with a method for its
  text, and a failure is an error (style 20).
- The edge function is `describe(err) []const u8` when every text is fixed. It also takes
  the `Diagnostics` and a buffer or an arena only when the text carries data.
- An interface whose implementations make the reason text has the `?*Diagnostics` in its
  signature, next to the named set: `run: *const fn (*anyopaque, ?*Diagnostics) RunError!void`.
- Nested steps (a loader that calls a parser): the outer `Diagnostics` holds the inner one as
  a field, and the outer text calls the inner text. A text that an inner step makes and that
  must stay data travels as one error with the text in `Diagnostics`. Copy it out of memory
  that the error path frees before the return (style 20).
- A result that is stored and read later (a job, a prepared tree) is a tagged union,
  `union(enum) { ready: Tree, failed: Failure }`: no value can be ready and failed at once,
  and the reader must handle both (style 16).
- A closed set of words in decoded input is an enum field. `std.json` maps the tag name (and
  the number of a tag), and an unknown word becomes a parse error at the edge (style 17).
  Elsewhere convert once with `std.meta.stringToEnum` or a `std.StaticStringMap`, then `switch`.
- "No value" is `?T`, so every value of `T` stays valid (style 18). A typed index may name a
  `none` tag, because the tag is part of its type.
- A send whose loss breaks the program (an end-of-work notice) is made infallible: reserve the
  capacity first, so the send itself has no error path. Otherwise handle its error.
- A step that must complete although its parts can fail (an end-of-work notice that writes
  rows and wakes waiters): change the in-memory state first, then run every later part, each
  one even when an earlier part failed, and log each failure. The function returns `void`.
- A security value fails closed: `try io.randomSecure(&bytes)` returns the error to the
  caller.
- Handle every error. Never `catch {}`. In a function that returns `void` (a callback, a
  thread entry, a loop handler) log it: `std.log.warn("{s} failed: {t}", .{ what, err })`, or
  one helper that logs. An error that is expected and needs no report (a full queue, a closed
  peer) gets a named arm with a short comment: `catch |err| switch (err) { error.QueueFull =>
  {}, ... }` (style 19).
- `catch unreachable` stands next to its proof. For a format into a buffer: size the buffer
  with a named constant for the longest text, and assert or comment the bound there (style 19).
- Put `errdefer` on the line after the acquire, and a blank line between acquire groups, so
  that a missing release is visible.
- Split a function that changes state into "acquire, can fail" and "commit, cannot fail".
  Write `errdefer comptime unreachable;` between them: the compiler then rejects any later
  `try` (style 11).
- Test the error paths. `std.testing.checkAllAllocationFailures` fails each allocation in
  turn (style 11). For errors that are not allocations, add named fail points that are no-ops
  outside tests (style 12).

## 5. Dispatch: decide by who chooses the implementation

- The build chooses (one handler type per binary): a `comptime Handler: type` parameter, with
  optional hooks through `@hasDecl`. There is no indirect call and each instance is
  specialized (simd 6).
- The program chooses from a closed set: a tagged union and a `switch`.
- The set is open, the type must be erased, or the call crosses the C ABI: a vtable. Use a
  vtable only then. It has two forms: a context pointer and a `*const VTable`, as
  `std.mem.Allocator` and `std.Io` do; or an interface struct that the implementation has as
  a field, as `std.Io.Reader` and `std.Io.Writer` do (the std lines: std-patterns.md section 7).

Project rule, not a restriction of Zig: do not use `anytype` parameters in new APIs. The
signature then states no contract, and a wrong argument fails inside the body. Take a
concrete type, a `comptime T: type` parameter, a tagged union or a vtable interface
(`checks/interface.zig`), by the list above. An exception needs a TODO comment at the
parameter that says why `anytype` is there and the possible fix (ct 7, ct 8).

The interface as a field (`checks/Source.zig`, interface 2 to 4). Choose this form when the
implementations share state that the common path uses, such as a buffer:

- The interface holds `vtable: *const VTable` and the shared state (`buffer`, `seek`, `end`).
  Its methods serve a call from that state, and make the indirect call only when the
  buffered bytes cannot serve it.
- The implementation has the field `interface: Source` and one `const vtable`. A vtable
  function gets `*Source` and finds its own struct from the address of the field:
  `const chunks: *Chunks = @alignCast(@fieldParentPtr("interface", source));`.
- The caller passes `&chunks.interface`. Code that reads takes `*Source`, so one function
  serves every implementation and the tests.
- Never copy the interface out of the implementation (`var copy = chunks.interface;`). The
  address of a copy is not inside an implementation, so `@fieldParentPtr` gives a wrong
  pointer: illegal behavior that no build mode checks (interface 3).
- An owner holds the implementation by value and takes `&owner.input.interface` for each
  call. A `*Source` that the owner stored at init points into the old place after the owner
  moves (interface 4).
- A constant instance (`.empty`) is a value: each user writes `var source: Source = .empty;`.
  Never share one instance through `@constCast`: a constant can be in read-only memory, and
  the methods write the fields. `std.Io.Reader.ending` has this fault (SKILL.md, Workflow;
  interface 1).
- The error set of the interface is closed (`error{ EndOfStream, ReadFailed }`). The
  implementation keeps the cause in a field of its own, as `std.Io.File.Reader.err` does
  (interface 2).

## 6. Names, files, comments

- One case convention per project: follow it. Zig std uses `camelCase` functions,
  `snake_case` variables and `TitleCase` types; TigerStyle uses `snake_case` functions,
  variables and files. The checks of this skill use `snake_case` functions.
- No abbreviations. Units and qualifiers go last, most significant word first:
  `latency_ms_max` sorts next to `latency_ms_min`. `gpa` or `arena`, not `allocator`, because
  the name says who frees.
- Related names get the same length (`source`/`target`, not `src`/`dest`). A helper takes the
  name of its caller as a prefix: `read_sector`, `read_sector_callback`.
- One name has one meaning in the whole project.
- Use the terms of Zig and its std: a `u21` is a `code_point` (`std.unicode`), a byte is a
  `byte`, a user-perceived character is a `grapheme`. The reader looks for the std name.
- Order: the important part first. In a struct: fields, then types, then methods.
- A file is a struct. When a file holds one main type, the file is that type:
  `const Source = @This();`, top-level fields, and `const Source = @import("Source.zig");` at
  the use; never a `pub const Source = struct { ... }` wrapper inside the file. The order in
  the file, the namespace case and the std citations are in std-patterns.md sections 1 and 2
  (`checks/Source.zig`, interface 1). Zig names a file with top-level fields in `TitleCase`
  (`Source.zig`); follow the file-name rule of the project.
- Comments say why, in full sentences. A test starts with its goal and its method. A number
  that was measured once gets a comment with the method and the machine.
- `zig fmt`, 4 spaces, at most 100 columns, braces unless the `if` fits on one line. A trailing
  comma after the last item (struct literal, field list, arguments, array, switch prongs) makes
  `zig fmt` put one item per line: add it when the line passes 100 columns; leave it out to keep
  a short list on one line.

## Sources

- [tiger-style.md](tiger-style.md), by section: "Safety" (sections 1 to 4 here: asserts,
  limits, static memory, recursion, explicit sizes, function length, control flow, errors);
  "Performance" (batching, state in locals); "Naming Things" (section 6); "Cache
  Invalidation" (aliases, in-place init, buffer bleed, `errdefer` grouping, simplest return
  type, suspend points); "Off-By-One Errors" (index, count, size; division); "Style By The
  Numbers" (formatting); "Technical Debt" (fix defects now).
- This skill differs from TigerStyle in four places, on purpose: bounded recursion is allowed
  with the four conditions; 70 lines is a trigger and not a hard limit; `usize` is used where
  the language gives it; the case convention is the one of the project.
- Zig std: `debug.zig` (`assert`), `testing.zig` (`checkAllAllocationFailures`).
- Ghostty (github.com/ghostty-org/ghostty, commit `3f2fe14`), under `src/`: `quirks.zig`
  (inline assert), `build_config.zig` (slow checks), `tripwire.zig` (fail points),
  `terminal/Screen.zig` (`errdefer comptime unreachable`), `datastruct/circ_buf.zig` (asserts
  as bounds hints).
