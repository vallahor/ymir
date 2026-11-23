# Std patterns: write Zig the way the std does (Zig 0.17.1)

Read this when you make a file, a type, a container, an interface, an iterator or a public
API. The std is the model for their shape. Each section says what the std does, with
citations, then when to use the pattern and its pitfall. The examples are compiled in
`checks/idiom.zig` ("idiom 1" is section 1 of that file), in `checks/Source.zig` with
`checks/interface.zig` ("interface 2"), and in the other check files by their short names.

A citation such as `Io/Reader.zig:16` is a file and a line under the std folder of 0.17.1
(`std_dir` in `zig env`). The counts come from a scan of the lines of the 563 `.zig` files of
that folder; the commands for the main ones are at the end. Read the cited lines before you
copy a pattern: they are the reference, and this file is the index.

Take the structure from the std, not the case of its function names. The std writes
`camelCase` functions; the case convention is the one of the project (style-safety.md
section 6).

## 1. A file with one main type is that type

- The std: `Io/Reader.zig:1` is `const Reader = @This();`, and the fields are at the top level
  of the file (`vtable` at `Io/Reader.zig:16`, `buffer` at `Io/Reader.zig:17`). `Io.zig:41` is
  `pub const Reader = @import("Io/Reader.zig");`, so the user writes `std.Io.Reader`. The same
  form: `mem/Allocator.zig:2` with `mem.zig:22`, `zig/Ast.zig:12` with `zig.zig:30`, and
  `Build.zig:1` with `std.zig:4`.
- Counts: 143 files have a `TitleCase` name. 134 of them have top-level fields, and 134 give
  `@This()` a name at the top level. The name is the file name in 123 of the 135 lines of the
  form `const Name = @This();` (`SemanticVersion.zig:6` is `const Version = @This();`). No
  file with a `snake_case` name has a top-level field. No file `X.zig` has a
  `pub const X = struct` wrapper.
- The order: the `//!` doc comment, `const Name = @This();`, the imports, the fields, then
  nested types, constants and methods (`mem/Allocator.zig:1` to `mem/Allocator.zig:23`). 101
  of the 135 lines are in the first 12 lines of the file; the others are after the fields or
  at the end.
- The parts of a type are in a folder with its name: `Io.zig:15` makes the file the type
  `Io`, and `Io/Reader.zig` and `Io/File/Reader.zig` are its nested types.
- The langref ("Style Guide", "Names") gives the file-name rule: a file with top-level fields
  has a `TitleCase` name, and any other file has a `snake_case` name. Follow the file-name
  rule of the project where it differs.
- Use it when a file has one main type with fields. At the use:
  `const Source = @import("Source.zig");`, then `var source: Source = .empty;`.
- Pitfall: a `pub const Source = struct { ... }` wrapper inside `Source.zig`. Every use then
  reads `source.Source`, and the whole body takes one more indent. The langref ("Avoid
  Redundant Names in Fully-Qualified Namespaces") says to "avoid redundant name segments", and
  that "files also act as part of the fully-qualified namespace". A generic type cannot be a
  file, because a file takes no parameters: see section 4.
- Compiled: `checks/Source.zig`, interface 1.

## 2. A namespace file: when a file is not a type

- The std: `std.zig:94` is `pub const mem = @import("mem.zig");`. `mem.zig`, `fmt.zig` and
  `math.zig` have no top-level field: each holds free functions, constants and several types.
  A namespace gives a type file its public name (`mem.zig:22`: `pub const Allocator =
  @import("mem/Allocator.zig");`). A namespace can name itself (`mem.zig:1`: `const mem =
  @This();`).
- A generic type is in a namespace file, because it is a function: `array_list.zig:632`,
  which `std.zig:52` gives the name `std.ArrayList`.
- 9 files with a `TitleCase` name have no field. They are a type with no state
  (`heap/PageAllocator.zig:15` is its constant vtable) or a set of constants.
- Use it when a file holds several types of the same weight, free functions or generic types.
- Pitfall: a namespace file that holds one type and nothing else: make the file the type.
  When one type grows to most of a namespace file, move it to its own file and keep the name
  in the namespace with one `pub const T = @import("T.zig");` line.

## 3. The name of the type, not `Self`

- The std names the receiver for the type. `Io/Reader.zig:181` is `pub fn discard(r: *Reader,
  limit: Limit) Error!usize`: 70 of the 72 public functions at the top level of that file
  have `r: *Reader` or `r: *const Reader` as the first parameter. `Io/Writer.zig` has
  `w: *Writer` in 73 of 80, `zig/Ast.zig` has `tree` in 91 of 94 (`zig/Ast.zig:329`), and
  `Io/File.zig` has `file: File` in 30 of 34.
- `const Self = @This();` is in the std 102 times. 3 are at the top level of a file
  (`Random/ChaCha.zig:8`). 99 are inside a struct, and 83 of these are in a struct that a
  function returns, where the type has no other name (`array_list.zig:639`,
  `hash_map.zig:516`, `mem.zig:3229`). 11 of the other 16 are in crypto and hash code.
- Use it: a file that is a type and a named struct use their name
  (`fn take_line(source: *Source)`). Write `const Self = @This();` only inside
  `fn List(comptime T: type) type { return struct { ... }; }`.
- Pitfall: `self: *Self` in a file with nested types. The signature does not say which type
  it is, and a search for the type name does not find its methods.
- Compiled: `checks/Source.zig` (the name), ct 5 (`Self` in a generic type).

## 4. A generic type is a function that returns a struct

- The std: `array_list.zig:632` is `pub fn Aligned(comptime T: type, comptime alignment:
  ?mem.Alignment) type`, and `array_list.zig:638` is its `return struct {`. `std.zig:52` is
  `pub fn ArrayList(comptime T: type) type`, which returns `array_list.Aligned(T, null)`.
  `multi_array_list.zig:20` has the same form. The function checks its arguments first:
  `hash_map.zig:514` rejects a wrong load percentage with `@compileError`.
- The function has a `TitleCase` name, because it returns a type (langref, "Names").
- Use it for a container or an algorithm over a type. The parameter is `comptime T: type`,
  which the caller states, and not `anytype`.
- Pitfall: each different argument list makes a new type and new machine code (comptime.md
  section 6). A value that does not change the layout is a field, not a type parameter.
- Compiled: ct 5, ct 11.

## 5. Decl literals and default field values

- The std gives each way to make a value a name in the type. A constant:
  `array_list.zig:656` (`pub const empty: Self`), `Io.zig:1719` (`pub const init: Mutex`). A
  function: `Io/Writer.zig:125` (`pub fn fixed(buffer: []u8) Writer`), `Io.zig:736`
  (`pub fn limited(n: usize) Limit`). The user writes the result type and the short name:
  `var list: std.ArrayList(u8) = .empty;` (the std has 230 lines with `= .empty;`).
- A field has a default when it has one natural start value: `Io/Writer.zig:18`
  (`end: usize = 0`), `zig/Ast.zig:23` (`mode: Mode = .zig`).
- Use it: `.empty` for a container, `.init` or `init(...)` for state, a named function for
  each other form (`.fixed(&buffer)`). Give the variable or the field its type.
- Pitfall: a default on every field of a container. Then `.{}` makes a value that no
  declaration of the type names. The std moves away from it: `hash_map.zig:505` says "Default
  initialization of this struct is deprecated; use `.empty` instead." Defaults belong to
  options (section 8) and to fields with a start value.
- Pitfall: a constant instance of a type with state is a value to copy: see section 7.
- Compiled: lang 3, `checks/Source.zig` (`empty`, `init`).

## 6. Containers take the allocator per call

- The std: `array_list.zig:1026` is `pub fn append(self: *Self, gpa: Allocator, item: T)`,
  and `array_list.zig:690` is `pub fn deinit(self: *Self, gpa: Allocator) void`.
  `hash_map.zig:1023` is `put` with an allocator, and `zig/Ast.zig:133` is
  `pub fn deinit(tree: *Ast, gpa: Allocator) void`. The list that stores its allocator is
  deprecated (`array_list.zig:10`). The managed hash map (`hash_map.zig:135`) holds the
  unmanaged one (`hash_map.zig:142`) and is not deprecated.
- Use it for every struct that owns memory: no allocator field. Each function that can
  allocate or free takes `gpa`.
- Pitfall: `std.zig:49` says "The same allocator must be used throughout its entire
  lifetime." The type does not check this: one owner passes one `gpa`.
- Compiled: stdx 1, probe.

## 7. Interfaces: two vtable forms

Use an interface only for an open set of implementations (style-safety.md section 5, with
the rules for each form).

- A pointer and a vtable, passed by value. `mem/Allocator.zig:22` and `mem/Allocator.zig:23`
  are `ptr: *anyopaque` and `vtable: *const VTable`; `Io.zig:25` and `Io.zig:26` are
  `userdata: ?*anyopaque` and `vtable: *const VTable`. The implementation makes the value
  from its own address: `heap/ArenaAllocator.zig:34` returns `.{ .ptr = arena, .vtable =
  &.{ ... } }`. Use this form when the interface has no state of its own.
- The interface as a field. `Io/Reader.zig:16` and `Io/Reader.zig:17` are the `vtable` and
  the shared `buffer`: most calls use the buffer and make no indirect call. The
  implementation has the interface as a field (`Io/File/Reader.zig:27`: `interface:
  Io.Reader,`; `Io/Writer.zig:2646`: `writer: Writer,` in `Allocating`). A vtable function
  finds the implementation from the address of the field (`Io/File/Reader.zig:200`:
  `@alignCast(@fieldParentPtr("interface", io_reader))`). The caller passes
  `&file_reader.interface`: the std has 63 lines of this form. Use this form when the
  implementations share state that the common path uses.
- Pitfall: a copy of the interface field. `@fieldParentPtr` on the address of the copy gives
  a wrong pointer, and no build mode checks it (interface 3). An owner takes
  `&owner.reader.interface` for each call and does not store it (interface 4).
- Pitfall: one constant instance that is shared for writes. `Io/Reader.zig:145` is
  `pub const ending: *Reader = @constCast(&ending_instance);`. A method that writes a field
  through this pointer faults where constants are read-only. Copy the value:
  `debug/Pdb.zig:451` puts `.ending_instance` in a field of its own.
- Compiled: perf 9 (a pointer and a vtable: an allocator that wraps another),
  `checks/Source.zig` and interface 2 to 4 (the field form).

## 8. Options structs

- The std: `Io/Dir.zig:464` is `pub const OpenOptions = struct {`, and each field has a
  default (`Io/Dir.zig:468`: `access_sub_paths: bool = true,`). The options are the last
  parameter (`Io/Dir.zig:484`: `pub fn openDir(dir: Dir, io: Io, sub_path: []const u8,
  options: OpenOptions)`), and a call that wants the defaults passes `.{}`
  (`crypto/Certificate/Bundle.zig:241`). The std has 157 structs with a name that ends in
  `Options`.
- Use it for arguments that most callers do not set, and for two arguments of one type that
  a caller can swap.
- Pitfall: a default for a field that has no safe value. Leave that field without a default:
  the caller must then write it.
- Compiled: style 9 (no defaults: the call names each argument), lang 3 (defaults).

## 9. `init` and `deinit`

- The std: `heap/ArenaAllocator.zig:46` is `pub fn init(child_allocator: Allocator)
  ArenaAllocator`: `init` returns the value, and the caller chooses where it lives.
  `heap/ArenaAllocator.zig:51` is the `deinit` of the pair.
- `deinit` frees, then makes the value undefined: `zig/Ast.zig:133` to `zig/Ast.zig:139`
  ends with `tree.* = undefined;` at `zig/Ast.zig:138`, and `array_list.zig:693` is
  `self.* = undefined;`. 100 lines of the std end with `.* = undefined;`.
- A function that builds in steps releases the earlier steps on failure:
  `zig/Ast.zig:168` is `errdefer tokens_slice.deinit(gpa);`, and `json/static.zig:115` is
  `errdefer parsed.arena.deinit();`.
- Use it: `var thing: Thing = try .init(gpa);` with `defer thing.deinit(gpa);` on the next
  line. In `init`, the `errdefer` is on the line after each acquire.
- Pitfall: `init` returns by value, so the value moves. A pointer to the value, or into it,
  that `init` stored is wrong after the return (interface 4).
- Compiled: idiom 2.

## 10. Iterators

- The std: an iterator is a struct with the position and a `next` that returns an optional.
  `process/Args.zig:62` is `pub fn next(it: *Iterator) ?[:0]const u8`, and `mem.zig:3232` is
  `pub fn next(self: *Self) ?[]const T`. The use is `Build.zig:1640`:
  `while (it.next()) |p| {`. An iterator that can fail returns `Error!?T`
  (`Io/Dir.zig:205`), and the use is `Io/Dir.zig:1433`: `while (try top.iter.next(io))
  |entry| {`.
- Use it for a sequence that is computed step by step: fields of a line, entries of a
  folder, arguments. It needs no allocation and no callback.
- Pitfall: the lifetime of an item. `process/Args.zig:59` says "Returned slice is pointing to
  the iterator's internal buffer": the item is valid until the next call. State the lifetime
  in the doc comment of `next`. Do not change the collection while an iterator is open.
- Compiled: idiom 1.

## 11. Typed indices and one `extra` array

- The std: `zig/Ast.zig:33` is `pub const NodeList = std.MultiArrayList(Node);`, and a node
  refers to another node by `Node.Index`, an `enum(u32)` (`zig/Ast.zig:2920`). "No node" is a
  value of a second enum, not an optional: `zig/Ast.zig:39` to `zig/Ast.zig:41` is
  `OptionalTokenIndex` with `none = std.math.maxInt(u32)` and `_`, and `zig/Ast.zig:43` is its
  `unwrap`, which returns `?TokenIndex`.
- Data of variable size is in one array: `zig/Ast.zig:22` is `extra_data: []u32`,
  `zig/Ast.zig:2910` is `ExtraIndex`, and `zig/Ast.zig:305` (`extraData`) reads a struct from
  it by its fields.
- Use it for every reference between items of one store (the data-layout rules of SKILL.md).
- Pitfall: an index that is a plain integer. `zig/Ast.zig:36` is `pub const TokenIndex =
  u32;`, so the compiler accepts a byte offset in its place. Make each index an enum.
- Compiled: perf 1, perf 2, perf 13.

## 12. Error sets have names

- The std: a type names its base set (`Io/Writer.zig:91`: `pub const Error = error{`;
  `mem/Allocator.zig:14`), and a function with more errors names the merged set
  (`Io/Reader.zig:285`: `pub const LimitedAllocError = Allocator.Error || ShortError ||
  error{StreamTooLong};`, which `Io/Reader.zig:296` returns). By `grep`, no public function at
  the top level of `Io/Reader.zig`, `Io/Writer.zig`, `mem/Allocator.zig`, `zig/Ast.zig` or
  `Io/File.zig` has an inferred set (`!T`).
- The set of an interface is small and closed, and the cause stays in the implementation:
  `Io/Reader.zig:113` says "See the `Reader` implementation for detailed diagnostics."
- Use it for every public function. A private helper can use `!T`.
- Pitfall: an inferred set in a public signature. The set then changes with the body, and
  the callers that `switch` on it break or miss a case.
- Compiled: style 15, style 20, interface 2.

## 13. Target differences are decided at compile time

- The std: a file takes the target once, at the top (`Io/Threaded.zig:3`: `const builtin =
  @import("builtin");`; `Io/Threaded.zig:4`: `const native_os = builtin.os.tag;`), and
  decides in a constant (`process.zig:256`: `pub const can_replace = switch (native_os) {`).
  199 files import `builtin`. `testing.zig:1265` uses `builtin.is_test` in the same way.
- Use it: one named constant or one function per difference, and code that reads the
  constant. Do not spread `if (builtin.os.tag == .windows)` over the callers.
- Pitfall: an `else` arm gives a new target a value that nobody chose. List the tags where a
  wrong value is costly.

## 14. Tests are in the file of the code

- The std: 282 of the 563 files hold tests. A test with the name of a declaration is a
  doctest: `Io/Writer.zig:149` is `test failing {`, next to the declaration `failing`. The
  langref says that the identifier "must refer to another declaration in scope". The std has
  509 doctests and 1372 tests with a string name.
- A root file reaches the tests of its declarations with `std.zig:243`: `test {`, then
  `testing.refAllDecls(@This());`. A long test file is beside the code and is imported from
  a test block (`fs.zig:20`: `_ = @import("fs/test.zig");`).
- Use it: tests below the code that they cover, a doctest for the main use of a declaration.
- Pitfall: `refAllDecls` is not recursive. `testing.zig:1264` references the declarations of
  one type, so each file with tests needs its own call, or an import from a test block. A
  test in a file that nothing references does not run.
- Compiled: idiom 1 (a doctest), stdx 3 (`refAllDecls`).

## 15. Doc comments

- The std: a file starts with `//!`, which documents the file as a type or a namespace
  (`Io.zig:1`, `mem/Allocator.zig:1`; 159 files). `///` documents the declaration or the
  field that follows (`mem/Allocator.zig:17`). The doc comment of a function states the
  contract in fixed words: `array_list.zig:1025` ("Invalidates element pointers if additional
  memory is needed."), `array_list.zig:1035` ("Asserts that the list can hold one additional
  item.").
- Use it: `//!` for what the file is and how to use it; `///` for what the caller must know
  (what is asserted, what is invalidated, who frees, how long a result is valid).
- Pitfall: the langref makes a doc comment in an unexpected place a compile error, and a
  `//!` comment must be "at the start of a namespace, before any expressions". A comment about
  the implementation is a `//` comment.

## 16. More patterns of the same kind

- Variants by suffix. `array_list.zig:1026` is `append` (takes `gpa`, can fail),
  `array_list.zig:1036` is `appendAssumeCapacity` (asserts the room, cannot fail) and
  `array_list.zig:1046` is `appendBounded` (no allocator, an error when full). Reserve once,
  then use the variant with no error path (perf 12).
- A rename keeps the old name for a time, with a doc comment that names the new one:
  `std.zig:43` is ``/// Deprecated; use `array_hash_map.String`.`` above the alias at
  `std.zig:44`. The std has 237 such comments: when an API is unsure, read them for the
  current name. They are the `†` rows of the table in SKILL.md.
- The head of a file: `const std = @import("std");`, `const builtin = @import("builtin");`,
  then short names for what the file uses often (`multi_array_list.zig:1` to
  `multi_array_list.zig:7`). 171 files have `const assert = std.debug.assert;`.
- A type prints itself with a `format` method that takes the writer:
  `SemanticVersion.zig:153` is `pub fn format(self: Version, w: *std.Io.Writer)
  std.Io.Writer.Error!void`; `{f}` calls it (probe).

## How to check a citation or a count

Run these in the std folder (`std_dir` in `zig env`), with `LC_ALL=C` so that `[A-Z]` matches
only capital letters:

- A citation: `sed -n '16p' Io/Reader.zig`.
- Files with a `TitleCase` name: `find . -name '[A-Z]*.zig' | wc -l`.
- Type files: `grep -rlE '^const [A-Z][A-Za-z0-9_]* = @This\(\);' . | wc -l`.
- `Self`: `grep -rn 'const Self = @This();' . | wc -l`.
- Options structs: `grep -rnE 'pub const [A-Za-z]*Options = struct' . | wc -l`.
- The end of a `deinit`: `grep -rnE '\.\* = undefined;$' . | wc -l`.
- A receiver count takes each `pub fn` at column 0 of the file and its first parameter, which
  is on the same line or on the next one.
- Doctests: `grep -rnE '^test [A-Za-z_][A-Za-z0-9_.]* \{' . | wc -l`.

## Sources

- Zig 0.17.1 std, the files cited above; the langref of the same release ("Doc Comments",
  "Doctests", "Style Guide").
- style-safety.md sections 5 and 6, comptime.md sections 4 and 6, performance-memory.md
  section 3: the project rules that use these patterns.
