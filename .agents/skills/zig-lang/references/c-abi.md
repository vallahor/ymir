# A C ABI for a Zig library (Zig 0.17.1)

Read this when a Zig library exports functions or types to C or to another language. The
examples are compiled in `checks/cabi.zig` (`zig test checks/cabi.zig`); "cabi 3" is section 3
of that file. The ABI is a contract: after a release you can add to it, but not change it.

## 1. Shape of an exported function

- Keep the C layer in its own files, each a thin wrapper over the Zig API, because slices,
  error unions and `comptime` cannot cross the boundary and the Zig API should keep them.
- Every function is `callconv(.c)` and returns one `Result = enum(c_int)`: `success = 0`,
  errors negative (cabi 1). Results go through out pointers. A Zig error never crosses: map
  each one, for example `catch return .out_of_memory`.
- Every pointer from C is optional (`?*T`) and is checked first, because a null must give
  `.invalid_value` and not a crash. Write a defined value to the out pointer on every failure
  path (cabi 4).
- An object is an opaque handle (`?*T` in Zig, an opaque struct pointer in the header) with
  `_new` and `_free`; `_free(NULL)` does nothing (cabi 4). This is the allowed case for one
  allocation per object and a stored pointer: the pointer is the handle that C holds.
- Variable-size output: the caller passes a buffer and its capacity. The function always
  writes the needed length and returns `.out_of_space` when the data does not fit, so a null
  buffer is the size query (cabi 5).
- Export in one place, and only when the file is the root of the artifact:
  `comptime { if (@import("root") == @This()) @export(&f, .{ .name = "lib_f" }); }` (cabi 6).
  A Zig program that imports the module then gets no C symbols.

## 2. Data from C is data from outside

- An enum value from C can be any integer. Convert with `std.enums.fromInt(E, raw) orelse
  return .invalid_value` (cabi 2). Do not use `@fromBackingInt` on a raw value, and do not
  put the check behind `std.debug.runtime_safety`: a bug of the caller must not become
  illegal behavior in release.
- Use `extern struct` for every struct in the API, `c_int` for enums and for flags that the
  header declares as `int`, and `usize` for C `size_t`.
- Strings: a pointer plus a length, or a documented NUL-terminated `[*:0]const u8`. Say in
  the doc comment who owns the bytes and until when.

## 3. Structs that can grow: sized structs

A struct that can get new fields starts with `size: usize`, which the caller sets to its
`sizeof` (cabi 3):

- Reject a `size` below the end of the first released layout.
- An input larger than the struct of the library comes from a newer caller. Accept it only
  when the extra bytes are all zero, because zero means "default".
- Read each field through a helper that returns zero when the struct of the caller is too
  small to have it. Never copy or assign the whole struct: the memory of the caller can end
  before yours.
- Add new fields only at the end, at or after the previous `@sizeOf`, never in tail padding
  (C does not zero padding). The default of every new field is zero.

## 4. Keep the contract

- Lock the ABI in tests: `@sizeOf`, `@offsetOf` and the integer value of each enum tag
  (cabi 7). A larger API also commits a generated description of all types and compares the
  header against it.
- Additions only: new functions, new enum tags at the end, new struct fields per section 3.
  A feature that is compiled out keeps its functions and returns `.unsupported`, so that the
  header and the symbol list do not depend on build options.
- Memory: the library frees what the library allocated. If the caller can supply an
  allocator, take a C struct of function pointers plus a context pointer and wrap it in a
  `std.mem.Allocator`.
- The library artifact and its header: [build-test.md](build-test.md) section 1.

## Sources

- Zig std: `enums.zig` (`fromInt`).
- Linux `openat2(2)` / `struct open_how`: the origin of the sized-struct rule.
- Ghostty `libghostty-vt` (github.com/ghostty-org/ghostty, commit `3f2fe14`), under `src/`:
  `terminal/c/result.zig` (result enum), `lib_vt.zig` (export at the root), `lib/struct.zig`
  (sized structs), `lib/allocator.zig` (allocator from C), `terminal/c/abi_test.zig` and
  `terminal/c/types.schema.json` (ABI description under test).
