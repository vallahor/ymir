# Comptime and metaprogramming (Zig 0.17.1)

Read this when you turn text into an enum, write a `switch` over many names, build a table,
write a generic type or function, or read `@typeInfo`. The examples are compiled in
`checks/comptime.zig` (`zig test checks/comptime.zig`, also with `-OReleaseFast`); "ct 3" is
section 3 of that file.

The rule: use comptime where it removes run-time work or repeated code that must stay in
step. Do not use it to hide control flow. A reader must still see each branch, each loop and
each error.

## 1. Closed sets: enum inside, text only at the edge

- A string with a closed set of values (kinds, states, modes, method and tool names, setting
  keys) is an enum inside the program. Store and pass the enum; compare with `switch`. The
  text is then compared once, a misspelt name fails the build, and a new value fails every
  switch that must handle it.
- Decode once, where the text enters (wire, settings, db row, argv), and return an error for
  unknown text (ct 1):
  - the tags are the names: `std.meta.stringToEnum(E, text)`. A tag may hold any bytes:
    `@"item/read"`. It is `StaticStringMap(E).initEnum().get(text)`: a map built at
    compile time from the tag names.
  - the names differ from the tags, or there are aliases: one
    `std.StaticStringMap(E).initComptime(.{ .{ "read-only", .read_only }, ... })`.
  - case-insensitive keys:
    `std.StaticStringMapWithEql(E, std.static_string_map.eqlAsciiIgnoreCase)`.
- Encode once, where the value leaves: `@tagName(e)` when the tags are the names; otherwise a
  `std.EnumArray(E, []const u8).init(.{ ... })`, whose `init` needs one field per tag, so a new
  tag without a name does not compile (ct 2).
- Sets and maps keyed by an enum are arrays and bit sets, with no hashing: `std.EnumSet(E) =
  .initMany(&.{ .read, .write })`, `std.EnumArray(E, u32) = .initFill(0)`, `std.EnumMap(E, V) =
  .init(.{ .read = v })` (lang 6). A lookup table indexed by the enum value:
  `std.enums.directEnumArray`.

### Text only at the edges

The edges are where text enters or leaves the program: the wire, argv, settings, a db row, a
file format, a script line, a key or text event, the screen and the log. Between them the
program holds typed values only. Text inside the core costs a compare at every decision,
lets a misspelt word pass the build, and hides the set of cases from `switch`.

- **Structured input parses whole, once.** A line or message with a verb and arguments (a
  script command, an RPC event, a key binding, a menu action) becomes one `union(enum)` at the
  edge, every argument typed: an enum, a number, a flag set as a `packed struct`, a nested
  union for "text or point". The runner switches on the union and never splits the text again.
  A bad word is a parse error, with its place in a `Diagnostics`, before any command runs
  (ct 13). Parse a whole script or message before the first effect.
- **Open sets become typed ids.** A value whose set is known only at run time (a session or
  worker id, a file path seen many times, a grammar or font name) gets a typed id where it
  enters: a fixed format parses into an integer (`s_7fb283802be627bb` is a `u64`, ct 13); other
  names are interned into one byte buffer and held as `enum(u32) { _ }` (performance-memory.md,
  "Strings by offset"). Ids compare with `==`, key maps as integers, and become text again
  only to be shown or sent.
- **Shown text is a function of the value.** A label, a menu row, a hint, a status word: an
  `EnumArray(E, []const u8)` or a `fn label(value) []const u8` with one `switch`. Text with data
  is formatted where it is drawn or written, into a frame arena or a caller buffer, never kept
  as state. A view keeps the typed value and a cache keyed by it, not the formatted text.
- **Events in, actions out.** Input events (keys, clicks, wire events) decode into a union at
  the platform edge; widgets return a typed action (`union(enum)`), and the caller switches on
  it. A command palette, a slash menu or a keymap is a table of `{ enum, label, keys }` rows: the
  label is for display and the match; the choice is the enum.
- **Where text stays text.** User content: a prompt, file text, a message body, a search query
  and the match over it (a fuzzy filter compares text, that is its job). A foreign map whose
  keys the program does not know, passed through. The edge functions themselves.

Why `StaticStringMap` is fast: `initComptime` sorts the keys by length at compile time and
records where each length starts. `get` compares only the keys of the input's length, and the
whole map is constant data (`static_string_map.zig`). The Zig tokenizer finds its keywords
this way (`zig/tokenizer.zig`, `keywords`).

## 2. Dispatch on a tag with `inline else`

- `switch (tag) { inline else => |t| ... }` makes one arm per tag, with `t` known at compile
  time. Use it to reach code named after the tag: `@field(Handlers, @tagName(t))(...)` (ct 3).
  A tag without a handler is then a compile error, and each call is direct. On a union,
  `inline else => |payload, t|` gives the payload and its tag.
- The handlers can be the one list: `std.meta.DeclEnum(Handlers)` is the method enum, and each
  arm reads its argument type from the signature of the handler,
  `@typeInfo(@TypeOf(handler)).@"fn".param_types[0].?` (ct 9).
- std does this to map a tag to a declaration (`Target.zig`, `@field(Target, @tagName(f))`),
  to build a union value (`crypto/Certificate.zig`, `@unionInit(T, @tagName(tag), ...)`) and
  to compare union payloads (`meta.zig`, `eql`).
- Write explicit arms when the arms differ in shape. `inline else` is for arms that are the
  same code with a different name or type.
- Each `inline` arm is compiled once per tag. Keep its body a call, not a large block.

## 3. Code over the fields of a type

- `@typeInfo(T)` is a `std.lang.Type` with parallel slices, one entry per field:
  `.@"struct".field_names`, `.field_types`, `.field_attrs` (`attr.defaultValue(F)`),
  `.decl_names`; `.@"enum".field_names`, `.field_values`, `.tag_type`; `.@"union".field_names`,
  `.field_types`, `.tag_type`; `.@"fn".param_types`, `.return_type`; `.pointer.size`,
  `.attrs.@"const"`; `.optional.child`; `.error_set.error_names`. `@FieldType(T, name)` and
  `@field(value, name)` reach one field by a comptime name.
- Structural code for any type is one `switch (@typeInfo(T))` with an arm per kind that
  recurses into the parts. A codec for ints, enums, optionals, arrays, structs and tagged
  unions is two such functions; the type is the schema (ct 8).
- `inline for (info.field_names, info.field_types) |name, F|` expands once per field. std uses
  it for structural code that must follow the type: `meta.eql`, `hash/auto_hash.zig` (`hash`),
  `json/static.zig` (`innerParse`), `Io/Writer.zig` (`print` reads the format string at
  compile time and checks the argument count).
- Key to field: decode the key once with `std.meta.stringToEnum(std.meta.FieldEnum(T), key)`,
  then `switch` with `inline else` to get the comptime name and type: one map lookup for any
  number of fields (ct 4).
- Each unsupported case is a `@compileError` with the type name: `else => @compileError("no
  parser for " ++ @typeName(T))`. Never a silent default.

## 4. Generic types and functions

- `fn Name(comptime T: type, comptime n: u32) type { return struct { ... }; }`. The same
  arguments give the same type (memoized), so the type is a value that can be compared. Give
  it a `pub const empty: Self`, so a caller writes `var ring: Ring(u32, 8) = .empty;` (ct 5).
- Check the arguments at the top with `@compileError` and `std.fmt.comptimePrint` for the
  message: a power-of-two size, a field that must exist, a size limit. A type argument with a
  contract: `std.meta.hasFn(T, "write")`, then compare the whole signature (`@TypeOf(T.write)
  != fn (*T, []const u8) void`); the message names the type, the declaration and the expected
  signature (ct 11).
- `comptime T: type` when the caller names the type. `anytype` fits only when the type comes
  from the argument and the function inspects it (`std.meta.eql`, `print`): the signature
  then states no contract, so write the needed property in the doc comment. Project rule: a
  new API has no `anytype` parameter, and an exception has a TODO comment with the reason
  and the possible fix (style-safety.md section 5; ct 7, ct 8).
- Optional hooks: `if (comptime std.meta.hasMethod(T, "name"))` or `@hasDecl(T, "name")` (ct
  7). std looks for `jsonParse`, `jsonStringify` and `format` this way. A hook name is part of
  the contract: write it in the doc comment of the generic code.
- When to use a comptime type, a tagged union or a vtable: style-safety.md section 5.

## 5. Build data at compile time

- A table: a labeled block that fills an array and breaks with it (ct 6). It runs once in the
  compiler and the result is in read-only data. Byte tables and state tables: simd-parsing.md
  section 3.
- A type from data (0.17 reify builtins): `@Enum(Tag, .exhaustive, names, values)`,
  `@Struct(.auto, null, names, &types, &attrs)`, `@Union(.auto, TagEnum, names, types,
  &@splat(.{}))`, `@Tuple`, `@Int`, `@Pointer`, `@Fn`, `@EnumLiteral()`. The names and types
  come from the `@typeInfo` of a source type; a field default is `.{ .default_value_ptr =
  &@as(?F, null) }` (ct 10: `Partial(T)` and `OneOf(T)`). std builds
  `std.meta.FieldEnum` with `@Enum` and the struct-of-arrays entry of `MultiArrayList` with
  `@Struct`. Prefer the std builders (`FieldEnum`, `DeclEnum`, `EnumFieldStruct`) to your own.
- Text from a type: `return comptime text: { ... }` joins one `std.fmt.comptimePrint` piece
  per field (the name, `@typeName(F)`, `attr.defaultValue(F)`) into one constant string, so a
  usage or schema text follows the struct (ct 12).
- Lock what the comptime code assumes: `comptime { assert(@sizeOf(Method) == 1); }`, and a
  test that each tag round-trips through decode and encode (ct 1).
- `@inComptime()` selects a path that the compiler can evaluate, when one function serves both
  (`crypto/sha2.zig`, `hash/xxhash.zig`). Rare; most code does not need it.

## 6. Costs and limits

- Comptime runs in the compiler. A comptime loop of more than 1000 backward branches stops the
  build with an eval branch quota error: set `@setEvalBranchQuota(n)` in the generator
  with `n` from the input size, as std does (`initComptime`: `10 * len * log2(len)`;
  `EnumArray.initDefault`: `2 * fields`). Not a big constant "to be safe".
- `inline for`, `inline else` and every distinct generic argument list make more machine code.
  For a large set (hundreds of tags) use a table or a map lookup, not an expanded switch, and
  measure code size (`-OReleaseSmall`, `size` of the object) when unsure.
- A large comptime computation is paid on each build. Keep the generator simple; move a
  table of thousands of entries to a generated source file when the build becomes slow.
- Speed claims: measure in ReleaseFast (performance-memory.md section 1). Keep the simple
  version as the reference and test that the map and a linear compare agree (ct 1 test).

## Review checklist

- Past the edge, a closed set of names is an enum value and every compare is a `switch`.
- Search outside the edge modules: `rg -n 'mem\.(eql|startsWith|endsWith)\(u8' src/`. Each hit
  is an edge, a compare over user content, or a missing enum. A chain of `if (eql(...)) ...
  else if (eql(...))` is a missing enum.
- A struct field such as `kind`, `state`, `mode`, `status`, `type`, `action` or an `id` typed
  `[]const u8` is a missing enum or typed id. So is a map keyed by such a string.
- A structured line or event is parsed into a union once, before the first effect; nothing
  splits it again later.
- Two lists that must stay in step (names and handlers, enum and strings): one derives from
  the other, or the compiler checks that they match.
- An `inline` arm is a call; a long body lives in the function that the arm calls.
- `anytype` has its contract in the doc comment; an unsupported type ends in a `@compileError`.
- `@setEvalBranchQuota` takes its number from the input size.

## Sources

- Zig 0.17.1 std (`zig env` lib_dir): `static_string_map.zig` (`initComptime`, `get`,
  `getLongestPrefix`), `lang.zig` (`Type`), `meta.zig` (`stringToEnum`, `FieldEnum`,
  `DeclEnum`, `eql`, `hasFn`, `hasMethod`),
  `enums.zig` (`EnumArray`, `EnumFieldStruct`, `directEnumArray`), `multi_array_list.zig`
  (`Entry` from `@Struct`), `Target.zig` and `crypto/Certificate.zig` (`inline else`),
  `json/static.zig` (`innerParse`, `jsonParse` hook), `hash/auto_hash.zig`, `Io/Writer.zig`
  (`print`), `zig/tokenizer.zig` (`keywords`), `crypto/sha2.zig` (`@inComptime`).
