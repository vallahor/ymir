# SIMD, parsers and byte throughput (Zig 0.17.1)

Read this when you write code that reads bytes fast: a scanner, tokenizer, decoder or state
machine. The examples are compiled in `checks/simd.zig` (`zig test checks/simd.zig`, also with
`-OReleaseFast`); "simd 2" is section 2 of that file. The benchmark method is in
[performance-memory.md](performance-memory.md) section 1.

## 1. The compiler does not vectorize the loop for you

Do not expect a plain loop to become a vector loop. Checked on 0.17.1 with `zig build-obj
-OReleaseFast -femit-asm` (measured here; x86_64 was read as assembly, not run):

| Plain loop | aarch64 | x86_64 |
|---|---|---|
| sum of `u32`, count of bytes below a limit | scalar | partial: 128-bit, unrolled |
| map (`o.* = x +% y`), search with early exit | scalar | scalar |
| byte fill, `@memset`, `@memcpy` | a `memset`/`memcpy` call | the same call |
| explicit `@Vector` code | vector code, as written | vector code, as written |

- Write the vector code by hand when a scan, a sum or a count is hot (sections 2 to 4), and
  read the disassembly of your target before you claim a gain. The gain is large: a `u32` sum
  with four vector accumulators ran about 7 times faster than the plain loop, and a byte count
  about 12 times (measured here, M4 ReleaseFast, 256 KiB buffers).
- `@memset` and `@memcpy` are calls into the `memset`/`memcpy` that the binary links (the
  system libc, or compiler_rt of Zig). Do not replace them with a loop: the compiler turns the
  loop back into the call. Replace the implementation only when a profile shows it at the
  top, and measure on the target OS.

## 2. A vector scan

Take the width from `std.simd.suggestVectorLength(T)`, which is `null` when the target has no
SIMD (then keep the scalar loop). Process whole blocks, then finish the tail with the scalar
loop (simd 1 to 3):

```zig
const lanes = std.simd.suggestVectorLength(u8) orelse 16;
const Bytes = @Vector(lanes, u8);
while (index + lanes <= bytes.len) : (index += lanes) {
    const block: Bytes = bytes[index..][0..lanes].*;
    const mask: @Int(.unsigned, lanes) = @bitCast(block < @as(Bytes, @splat(0x20)));
    if (mask != 0) return index + @ctz(mask);
}
```

- Compare a whole block, then test once: `@reduce(.Or, block < limit)` to leave the fast
  loop, or `@bitCast` the bool vector to an integer and `@ctz` it for the position (element 0
  is bit 0 on little-endian targets; `std.simd.firstTrue` is the portable form).
- Count with `std.simd.countTrues(block < limit)`: no branch per byte (simd 3).
- Use several accumulators for a reduction, because one accumulator makes each add wait for
  the add before it (simd 9).
- Consume a payload state in bulk: inside a string or a text run, scan to the first byte
  that ends the run and give the whole slice to the consumer in one call, not one table step
  and one callback per byte.
- A packed struct is an integer. View a slice of packed values as a slice of their backing
  integers to test one field in many items with a mask and one `@reduce(.Or)`, and to clear
  items with one `@memset` (simd 8). Give a hot packed struct a backing integer of 8, 16, 32
  or 64 bits and keep the padding bits zero, so that equality and hashing can use the integer.

## 3. Tables, fast paths and the state loop

- Build lookup tables at compile time with a labeled block or a function, so that one load
  replaces a chain of range checks (simd 5). Raise `@setEvalBranchQuota` in the generator when
  the compiler asks. A state machine is a `[state][256]` table built the same way (simd 6); when
  each state holds its own data, it is a `union(enum)` and a labeled `switch` (lang 2).
- Put a fast path for the most common case in front of the table, and test that the fast
  path and the table agree for every input (simd 5). The table stays the single definition.
- In the byte loop keep the state in locals and write the fields back once after the loop
  (simd 6), because the compiler may reload and store a field of `self` on every iteration
  when it cannot prove that no store in the loop aliases it.
- Give runs to the consumer, not single items: one call with a slice of plain bytes. The
  per-item work is then a loop that the consumer owns.
- Place `@branchHint(.likely)` or `.unlikely` from data about real input, and name the data
  in the comment. A guessed hint is a guess.
- Move the failure path into a `noinline` function that starts with `@branchHint(.cold)`
  (simd 7), because logging and formatting in the loop body cost code size and registers on
  the path that never fails.

## 4. Specialize at compile time

When to use a comptime type, a tagged union or a vtable: style-safety.md section 5. Enums
from text, `inline else`, field-driven code and generic types: comptime.md.

- Handler as a comptime type: `fn Scanner(comptime Handler: type) type`. The handler takes the
  event as a comptime value, so each call site compiles to the one matching arm and an event
  that the handler ignores costs nothing. Optional hooks: `if (comptime @hasDecl(Handler,
  "on_raw"))` (simd 6).
- Variants by a comptime `bool` or type: write the function once with `comptime styled: bool`
  and select the variant once per slice, not per item (simd 7).
- Use `@call(.always_inline, f, .{...})` at the one hot call site and `@call(.never_inline,
  ...)` for the rare variant, not `inline fn` on the definition, because the other callers
  then keep a normal call and the rare code does not grow the hot function (simd 7). Check
  the disassembly before you force anything.
- `@setRuntimeSafety(false)` at the top of a scope removes the bounds and overflow checks of
  that scope in safe builds. Use it only for a measured loop whose indices are proven by
  asserts outside the loop.

## 5. Prove the fast path

- Keep the scalar version as the reference and run a differential test: a seeded
  `std.Random.DefaultPrng`, every length and start offset around the vector width, the match
  at every position, and an `errdefer` that prints the failing input (simd 4). The bugs are at
  the block edge and in the tail.
- Run the tests in a release mode too (`zig test -OReleaseFast`), because a vector path can
  differ only when it is optimized.
- Add each fuzz crash as a named test with its input bytes.

## Sources

- Zig std: `simd.zig` (`suggestVectorLength`, `countTrues`, `firstTrue`), `Random.zig`.
- Measurements for this skill (2026-11-18, Zig 0.17.1, Apple M4, ReleaseFast): the assembly
  of the loops in the table of section 1 and the two timings there.
- [tiger-style.md](tiger-style.md), section "Performance": state in locals, batching.
- Ghostty (github.com/ghostty-org/ghostty, commit `3f2fe14`), under `src/`: `simd/`
  (vector width, differential tests), `terminal/stream.zig` (bulk payload, comptime handler,
  branch hints from a corpus), `terminal/parse_table.zig` (comptime state table),
  `terminal/page.zig` (operations on backing integers), `terminal/Terminal.zig` (`@call`
  modifiers), `quirks_memset.zig` (the `memset` implementation and how it was measured).
