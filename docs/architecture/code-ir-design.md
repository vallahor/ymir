# CodeIr: Ymir's query-optimized code IR (design)

Status: design, backlog #3213 (also retires #3211, gives the frame for #1584).
Base: `600e21f06`. Inputs: `docs/architecture/treesitter-ast-optimization.md` (TSA),
`docs/architecture/orm-query-optimization.md` (ORM), `server/src/syntax/*`, `server/src/scout/*`,
`server/src/search/fff.zig`.

## 0. Summary

Tree-sitter (or another frontend) runs **one time for each file content**. A generic lowering step
turns the CST into a flat, pointer-free `CodeIr` buffer. All code queries (`symbols{}` defs, calls,
refs, imports, strings, comments, `into=`, `dep_graph`, ORM `:where/:agg/:inner_join`) read
`CodeIr` columns. They never call `ts_parser_parse` or run a query cursor. A buffer is a function
of `(content bytes, effective lowering schema, grammar build)` **only**: it holds no repository
context. So the same bytes can be kept in `AstCache` in memory, written to
`.ymir/local/code_ir.cache` and mmapped, and shared by equal files.

The repository context (module roots, manifests, which files exist, `resolved_path`, `via`)
lives in a separate repository index (`RepoIrIndex`). That index is built from the buffers and is
never persisted inside them.

Measured scale (this repo, 2026-12-24): 1715 code files, 56.5 MB, 1.40 M lines.
`ui/ymui` (355 Zig files, 5.24 MB, 135,887 lines) gives 22,486 defs, 44,777 calls,
342,499 refs, 2,815 imports and 11,641 distinct ref names: about **3.0 role nodes for each line**.

## 1. Non-negotiable rules and how the design meets them

| Rule | Mechanism |
|---|---|
| No per-language code in `.zig` | Lowering reads only node kind names, field names and role tables from `.zon` (§4). The Zig visitor is one loop over CST nodes. #3211, `CALL_NODE_KINDS`, `value_kinds()` and `BUILTINS[*].tests` move to `.zon` (§4.3). |
| `std.zig.Ast`-style layout | `MultiArrayList(IrNode)` in pre-order, 1-byte `Tag`, typed `u32` indices, `none = maxInt(u32)`, `extra: []u32`, one string slab (§2). |
| Pointer-free, persistable | Each section is a `u32`/`u8` array at an aligned offset in one byte buffer. `View` is a transient set of typed slices over the buffer (§2.5, §3). |
| Pluggable frontends | `Frontend` vtable that writes through `Builder` (§5). Tree-sitter, approximate (#1584, `proved=false`), and later native. |
| Search acceleration | Binary Fuse 8 filter over name hashes + 64 B zone map in each buffer. Roaring `FileId` postings, re-export edges and an import-resolution memo in `RepoIrIndex` (§6). |
| Contracts unchanged | Slices 1-3 materialize the **same** `universal.*Row` structs. `CompiledWhere`, `StreamDistinct`, the renderers and the truncation notes do not change. Differential tests are required (§8). |

## 2. Data layout

### 2.1 Indices

```zig
pub const NodeIndex = enum(u32) { root = 0, none = std.math.maxInt(u32), _ };
/// File-local interned string. 0 is always "" (so "" needs no special case).
pub const StringId = enum(u32) { empty = 0, none = std.math.maxInt(u32), _ };
pub const ExtraIndex = enum(u32) { none = std.math.maxInt(u32), _ };
/// Stable for the life of one RepoIrIndex generation (see §6.3); never stored in a buffer.
pub const FileId = enum(u32) { none = std.math.maxInt(u32), _ };
pub const SubRange = extern struct { start: ExtraIndex, end: ExtraIndex };
```

### 2.2 Node

```zig
pub const Tag = enum(u8) {
    file,     // index 0, subtree_end = node_count
    def,      // sub = Finder.DefKind
    import,   // sub = universal.ImportKind
    binding,  // a name that an import binds (universal.Binding)
    alias,    // file alias (universal.FileAlias)
    typed,    // name : type (universal.TypedName)
    call,     // sub = CallNodeKind {call, new_expr}
    ref,      // sub = universal.RefKind
    string,
    comment,  // sub = universal.CommentKind
};

pub const Flags = packed struct(u8) {
    in_test: bool,     // precomputed TestBlocks membership (exact current semantics)
    is_member: bool,   // RefRow.is_member
    is_module: bool,   // FileAlias.is_module
    exported: bool,    // re-export / export_from edge source
    has_extra: bool,
    _: u3 = 0,
};

pub const IrNode = struct {
    tag: Tag,                 // 1 B
    flags: Flags,             // 1 B
    sub: u8,                  // 1 B, tag-specific closed enum (backing int)
    name: StringId,           // 4 B
    start_byte: u32,          // 4 B
    subtree_end: NodeIndex,   // 4 B, exclusive pre-order end: inside(n, a) = a < n < end[a]
    parent: NodeIndex,        // 4 B, nearest enclosing `def` (none at top level)
    data: Data,               // 8 B
};
pub const Data = extern struct { a: u32, b: u32 };
comptime { std.debug.assert(@sizeOf(Data) == 8); }
```

As SoA there is no padding: **27 B for each node**. The `line` column is left out on purpose:
`line = line_of(start_byte)` is a binary search over `line_starts` (4 B for each line). A
`where{line=...}` predicate is changed one time into a `start_byte` range, then compared on the
column. This saves about 17 MB on this repository.

`data` for each tag (`a`, `b`):

| Tag | `name` | `a` | `b` | extra (when `has_extra`) |
|---|---|---|---|---|
| def | def name | `end_line` | `ExtraIndex` -> `DefExtra` | `{ end_byte, sig_start, sig_len, _ }` |
| import | "" | target `StringId` | alias `StringId` | - |
| binding | bound name | original `StringId` | import `NodeIndex` | - |
| alias | alias name | raw target `StringId` | resolved `StringId` | - |
| typed | name | type_name `StringId` | `ExtraIndex` -> `{ resolved_type, scope_end_byte, scope_end_line }` | |
| call | callee text | resolved_callee `StringId` (file-local alias expansion) | import `NodeIndex` that binds the callee head, or none | - |
| ref | name | qualifier `StringId` | `none` | - |
| string | "" | value `StringId` | end_byte | - |
| comment | "" | end_byte | `none` | - |

Derived at materialization, never stored: `line`, `text` (the source line), `signature`
(a byte range), `enclosing` (= `name[parent]`), `enclosing_type` (walk `parent` up to the first
def whose kind passes `universal.is_enclosing_type_kind`, at most `DEPTH_MAX = 64` hops),
`test_block` (= `flags.in_test` when the header has `test_known`, else null), `leaf`/`receiver`
(split of the callee string, same function as today), `path`/`dir` (from `FileId`).
`resolved_path`, `via`, `module`, `resolved_dir`, `is_external` come from `RepoIrIndex` (§6),
because they depend on the repository and not on the file.

Ordering invariant: the nodes are sorted by `(start_byte asc, end_byte desc, tag asc)`, with a
stack to set `subtree_end`. CST ranges are laminar (two ranges nest or do not overlap), so the
result is a valid pre-order tree. A call `a.b()` contains its ref `b`. The ref is a child of the
call.

### 2.3 Strings

- `string_offsets: []u32` (count + 1 entries), `string_slab: []const u8`, and
  `string_hashes: []u64` (Wyhash of the bytes, seed fixed by the format version).
- Interned: identifiers only (names, callees, qualifiers, targets, aliases, type names, short
  string values <= 256 B). A longer string value is stored as a byte range.
- **No line text is stored.** `text` and `signature` are slices of the source, read at
  materialization through `SourceView` (§7.4). Today the cached rows copy each source line. That
  would make the IR about as large as the source.
- `StringId` equality is exact inside one file. Across files the key is the 64-bit hash,
  confirmed with a byte compare on a hit (needed only for joins that output a match).

### 2.4 Buffer sections (one per column)

| # | Section | Element | Count |
|---|---|---|---|
| 0 | `tag` | `u8` | nodes |
| 1 | `flags` | `u8` | nodes |
| 2 | `sub` | `u8` | nodes |
| 3 | `name` | `u32` | nodes |
| 4 | `start_byte` | `u32` | nodes |
| 5 | `subtree_end` | `u32` | nodes |
| 6 | `parent` | `u32` | nodes |
| 7 | `data` | `[2]u32` | nodes |
| 8 | `extra` | `u32` | extra_len |
| 9 | `string_offsets` | `u32` | strings + 1 |
| 10 | `string_hashes` | `u64` | strings |
| 11 | `string_slab` | `u8` | string_bytes |
| 12 | `line_starts` | `u32` | lines |
| 13 | `test_ranges` | `[2]u32` (first, last line) | ranges |
| 14 | `filter` | Binary Fuse 8 (§6.1) | filter_len bytes |

Each section starts at an 8-byte aligned offset. A `u8` column is padded.

### 2.5 Header and zone map

```zig
pub const FORMAT_VERSION: u16 = 1;
pub const SECTION_COUNT = 15;
pub const Section = extern struct { offset: u32, len: u32 };
// lower_v0: the S1 bridge that encodes the rows of the existing extractors (§11).
pub const Frontend = enum(u8) { lower_v0 = 0, tree_sitter = 1, approximate = 2 };
// Sections, in buffer order: tags, flags, subs, names, starts, parents, subtree_ends,
// datas, extra, string_offsets, string_bytes, string_hashes, line_starts, test_ranges, filter.

pub const Zone = extern struct {          // 64 B
    min_line: u32,
    max_line: u32,
    def_kind_mask: u64,                   // bit = @intFromEnum(DefKind)
    import_kind_mask: u16,
    ref_kind_mask: u8,
    comment_kind_mask: u8,
    zone_flags: u32,                      // has_test_block, has_reexport, has_member_ref, ...
    counts: [TAG_COUNT]u32,               // nodes of each Tag, in Tag order (10 tags)
};

pub const Header = extern struct {        // 288 B
    magic: [8]u8,                         // "YMIRCIR\x01"
    version: u16,
    endian: u8,                           // 1 = little; anything else: reject
    frontend: u8,                         // Frontend; an unknown value is rejected
    flags: u32,                           // proved, test_known, into_known, truncated bit per
                                          // role (§7.5); the padding bits must be 0
    schema_hash: u64,                     // merged lowering schema + active queries (§4.4)
    grammar_hash: u64,                    // grammar id, ABI, symbol and field tables,
                                          // MANIFEST sha256 for a built-in grammar
    content_hash: u64,                    // Wyhash(content)
    item_hash: u64,                       // hash of imports, exports, top-level def names+kinds
    content_len: u32,
    total_len: u32,
    node_count: u32,
    string_count: u32,
    extra_len: u32,
    line_count: u32,
    test_range_count: u32,
    filter_len: u32,
    sections: [SECTION_COUNT]Section,     // 120 B
    zone: Zone,                           // 64 B
    body_checksum: u64,                   // Wyhash over bytes [288..total_len)
    _reserved: [16]u8,                    // pads the header to 288 B; written as 0
};
comptime {
    std.debug.assert(@sizeOf(Zone) == 64);
    std.debug.assert(@sizeOf(Header) == 288);
}
```

`View` (transient, built in O(1) from a validated buffer):

```zig
pub const View = struct {
    header: *const Header,
    tags: []const Tag, flags: []const Flags, subs: []const u8,
    names: []const StringId, start_bytes: []const u32,
    subtree_ends: []const NodeIndex, parents: []const NodeIndex, data: []const Data,
    extra: []const u32, string_offsets: []const u32, string_hashes: []const u64,
    string_slab: []const u8, line_starts: []const u32, test_ranges: []const [2]u32,
    filter: []const u8,
    pub fn string(v: View, id: StringId) []const u8 { ... }
    pub fn line_of(v: View, byte: u32) u32 { ... }        // binary search, 1-based
    pub fn inside(v: View, n: NodeIndex, a: NodeIndex) bool { ... } // two compares
};
```

The builder writes through `std.MultiArrayList(IrNode)`. `finish()` copies each
`slice.items(.field)` into its section. The same `View` type serves a heap buffer, an
`AstCache` buffer and an mmapped record.

### 2.6 Byte budget

| Part | Cost | `ui/ymui` (413 k nodes, 136 k lines) | Whole repo (estimate, ~4.2 M nodes) |
|---|---|---:|---:|
| Nodes | 27 B/node | 11.2 MB | 113 MB |
| `line_starts` | 4 B/line | 0.54 MB | 5.6 MB |
| Strings | distinct ids x (len + 12 B) | ~0.5 MB | ~8 MB |
| `extra` | 16 B/def, 12 B/typed | ~0.4 MB | ~4 MB |
| Filter | ~9 bits/distinct key, >= 32 B | ~25 KB | ~0.4 MB |
| Header | 288 B/file | 0.1 MB | 0.5 MB |
| **Total** | | **~12.8 MB** | **~132 MB** |

Today the `ui` refs + calls rows alone took 148 MiB of `AstCache` (ORM §2). Targets:
`ui/ymui` <= 14 MiB, whole repo <= 160 MiB in memory and <= 200 MiB on disk. One buffer serves
all six entities. Today each file can have up to 6 `AstCache` entries.

Rejected: a `line` column (+17 MB); stored line text (about +1x the source); a 2-bit succinct
tree (LOUDS/BP): too complex at our sizes, and `subtree_end` already gives O(1) containment;
a leaf table without `subtree_end` for refs: -4 B/ref, deferred until a profile asks for it.

## 3. Ownership and invariants

- **Owner:** each buffer is one `[]align(8) const u8`. The owner is an `AstCache` generation
  arena, a `DiskCache` mmap region, or a query arena (cache miss with no insert). A `View` never
  owns memory and never outlives the owner's pin (§9).
- **Immutable** after `Builder.finish()`. No code writes to a buffer after that.
- **Validation:** a buffer from memory that this process built is trusted (debug `assert`s
  only). A buffer from disk runs `validate()` one time before its first `View`, in O(n):
  1. Header: magic, version, endian, `total_len`, every section inside `total_len`, aligned,
     and with the length its count needs.
  2. `body_checksum`.
  3. Each node: `tag` in range, `sub` in range for its tag, `name/data` `StringId < string_count`
     or none, `NodeIndex` fields `< node_count` or none, `i < subtree_end[i] <= subtree_end[parent chain]`,
     `parent[i] < i` and `tag[parent[i]] == .def`, `start_byte < content_len`.
  4. `string_offsets` monotone and the last one equals `string_bytes`; `line_starts` monotone.
  A failure drops the record (it is re-lowered). Validation never panics on bad input.
- **Determinism:** the same `(content, schema_hash, grammar_hash, FORMAT_VERSION)` gives
  byte-identical buffers. Strings are interned in first-seen pre-order, and a hash map never
  decides the order. A test checks this (S1).

## 4. Lowering schema (`.zon`, generic)

### 4.1 Where it lives

The existing `server/src/syntax/imports.zon` and its loader (`import_config.zig`) are the
language rule file. The design **keeps the file name and override paths**
(`~/.ymir/syntax/imports.zon`, `<repo>/.ymir/syntax/imports.zon`), so no user override breaks.
`LangRule` gets a nested `lower: LowerRule = .{}` and the file gets a top-level
`defaults: LowerRule` that every language inherits.

Fix that comes with it: today `merge_zon` replaces the **whole** `LangRule` of a `lang`. A
project override that adds one field would erase the default lowering rules. Replace it with
`merge_rule(base, over)`: an `inline for` over `@typeInfo(LangRule).@"struct".fields` (and the
nested `LowerRule`) that copies only the fields where `over` differs from the field default.
This is generic and comptime, and it needs no change when a field is added.

### 4.2 `LowerRule` schema

```zig
pub const LowerRule = struct {
    /// CST kinds that are calls; replaces CALL_NODE_KINDS in universal.zig.
    call_nodes: []const []const u8 = &.{},
    new_nodes: []const []const u8 = &.{},
    callee_fields: []const []const u8 = &.{ "function", "name", "method" },
    /// Member/scoped access: a node kind and its object/property fields.
    member_nodes: []const MemberRule = &.{},
    /// The existing ref_ident_nodes / ref_ident_parents / def_decl_nodes move here.
    ref_ident_nodes: []const []const u8 = &.{"identifier"},
    ref_ident_parents: []const []const u8 = &.{},
    def_decl_nodes: []const []const u8 = &.{},
    /// Imports; replaces import_node_row's switch (#3211). The first rule that matches wins.
    import_rules: []const ImportRule = &.{},
    /// Declarations that give a name a type (replaces the `@type` capture pass).
    typed_rules: []const TypedRule = &.{},
    string_nodes: []const []const u8 = &.{},
    comment_nodes: []const CommentRule = &.{},
    /// Replaces tree_finder.value_kinds(): a const/var takes the kind of its value.
    value_kinds: bool = false,
    /// Replaces grammars.BUILTINS[*].tests (TestBlocks.Form moves as data, same fields).
    tests: ?TestForm = null,
    /// Approximate frontend (#1584), only read when no grammar is installed.
    approx: ApproxRule = .{},
};

pub const ImportRule = struct {
    node: []const u8,                          // CST node kind
    text_prefix: []const u8 = "",              // node text must start with it
    callee_in: []const CalleeKind = &.{},      // call nodes: callee text -> kind; empty: any
    target: TargetFrom = .first_string,
    target_field: []const u8 = "",
    target_fallback_node: bool = false,        // field missing -> node text; else no row
    unquote: bool = false,
    trim: []const u8 = " \t\r\n",
    alias: AliasFrom = .none,
    alias_field: []const u8 = "",
    alias_binding_nodes: []const []const u8 = &.{}, // for .enclosing_binding
    kind: universal.ImportKind = .import,      // output enum; zon names it by tag
    kind_when_field: []const FieldKind = &.{}, // e.g. node "export_statement" -> .export_from
};
pub const TargetFrom = enum { first_string, field, node_text };
pub const AliasFrom = enum { none, field, enclosing_binding };
pub const CalleeKind = struct { callee: []const u8, kind: ?universal.ImportKind }; // null: no row
```

`universal.ImportKind` stays the row contract (`zig_import`, `use`, `include`, ...). The value
names are output data. No Zig code branches on a language to choose one.

### 4.3 Retiring #3211 and the other per-language tables

Each arm of `import_node_row` (`server/src/syntax/universal.zig:3410-3598`) becomes one or two
`ImportRule` entries:

| Arm | `.zon` rule |
|---|---|
| zig | `.{ .node = "builtin_function", .text_prefix = "@import", .alias = .enclosing_binding, .alias_binding_nodes = .{"variable_declaration"}, .kind = .zig_import }` |
| go | `.{ .node = "import_spec", .target = .field, .target_field = "path", .unquote = true, .alias = .field, .alias_field = "name" }` |
| rust | `.{ .node = "use_declaration", .target = .field, .target_field = "argument", .target_fallback_node = true, .trim = " \t\r\n;", .kind = .use }` |
| python | `import_statement` field `name` and `import_from_statement` field `module_name`, both `.target_fallback_node = true` |
| js/ts/tsx | `import_statement` and `export_statement` (`.kind = .export_from`) field `source` unquoted; `call_expression` with `.callee_in = .{ .{ .callee = "import", .kind = .dynamic }, .{ .callee = "require", .kind = .require }, .{ .callee = "require_relative", .kind = null } }` |
| c/cpp | `.{ .node = "preproc_include", .target = .field, .target_field = "path", .trim = " \t\"<>", .kind = .include }` |
| lua | `function_call`, `.callee_in = .{ .{ .callee = "require", .kind = .require } }` |
| java / csharp / php | `import_declaration` / `using_directive` (`.using`) / `namespace_use_declaration` (`.use`), `.target = .node_text, .trim = " \t\r\n;"` |
| ruby | `call`, `.callee_in` = `require`, `require_relative` -> `.require`; `import` -> null |
| odin (today's `import_nodes` path) | `.{ .node = "import_declaration", .target = .field, ... }` (`extract_rule_import_target` becomes the generic `.field` reader) |

The same slice moves `CALL_NODE_KINDS` (`universal.zig:2870`) into `defaults.call_nodes`,
`value_kinds()` (`tree_finder.zig:243`) into `lower.value_kinds`, and `BUILTINS[*].tests`
(`grammars.zig:93`) into `lower.tests`. Then `grammars.zig` keeps only the grammar binding:
the language function, the extensions, and the embedded query files. Those are data, embedded
with `@embedFile`. The outline queries (`queries/*/outline.scm`) stay data files. They run at
lowering time only.

Differential acceptance for #3211: for each language fixture in `universal_test.zig` and
`dep_graph_test.zig`, the import rows of the old function and of the rule engine are equal.
Then the old function is deleted. A `diff_lint`/test check fails if `switch (builtin)`
comes back in `universal.zig`.

### 4.4 `schema_hash`

`schema_hash = Wyhash(FORMAT_VERSION ++ std.zon.stringify(effective merged ConfigFile) ++
outline query bytes of the grammar)`. It is computed one time when the config loads. A changed
user override changes the hash, so every record of that language is stale and is lowered again
lazily. The loader faults (`ImportConfig.fault_note`) stay as they are: a bad override is
ignored, and the note shows in the result.

## 5. Frontends

```zig
pub const FrontendVTable = struct {
    /// Writes nodes through `b`; returns false when it cannot lower this file (next frontend).
    lower: *const fn (ctx: *anyopaque, b: *Builder, source: []const u8, rule: *const LangRule)
        Allocator.Error!bool,
    id: Frontend,
};

pub const Builder = struct {
    pub fn intern(b: *Builder, bytes: []const u8) Allocator.Error!StringId;
    pub fn open(b: *Builder, tag: Tag, sub: u8, name: StringId, start_byte: u32, end_byte: u32)
        Allocator.Error!NodeIndex;   // pushes on the range stack; sets parent from the def stack
    pub fn leaf(b: *Builder, ...) Allocator.Error!NodeIndex;
    pub fn set_data(b: *Builder, n: NodeIndex, data: Data) void;
    pub fn add_extra(b: *Builder, words: []const u32) Allocator.Error!ExtraIndex;
    pub fn mark_test_ranges(b: *Builder, ranges: []const TestBlocks.Range) Allocator.Error!void;
    pub fn finish(b: *Builder, gpa: Allocator, meta: Meta) Allocator.Error![]align(8) u8;
};
```

Frontends do not sort. They give nodes in any order; `finish` sorts by
`(start_byte, -end_byte, tag)`, builds `subtree_end` with one stack pass, sets `in_test` with one
merge pass over `test_ranges`, then writes the sections, the zone, the filter and the checksum.

1. **Tree-sitter (primary).** One `TSTreeCursor` walk over the tree (the fused visitor of TSA §4
   item 2). Each node kind is looked up one time per grammar in a `KindTable`: a
   `[]RoleSet` indexed by `ts_node_symbol` (`u16`), built from the `.zon` names with
   `ts_language_symbol_for_name`. The walk then compares integers, not strings. The defs come
   from the outline query, which runs one time on the same tree (data from
   `queries/*/outline.scm`). `ts_tree_delete` runs right after `finish`. After lowering, no
   `TSTree` stays.
2. **Approximate (#1584).** For a file with no installed grammar. It uses the existing generic
   `line_finder` defs, `extract_imports_with_fallback`'s line rules, and one generic
   identifier-run scanner. Comment and string markers come from `lower.approx` in `.zon`; with
   no entry, the scanner treats everything as code. The header has `proved = false` and
   `test_known = false`. The rows get `via = text` and `test_block = null`. The query result
   says that the rows are not proved (the existing footer).
3. **Native (later).** For example `std.zig.Parse`. The adapter maps `@tagName(node_tag)` through
   the **same** `.zon` kind names, so it needs no new operator and no language branch. It must
   give the same buffer as the tree-sitter frontend for the fixtures (a differential test), or
   it does not ship.

## 6. Search and graph acceleration

### 6.1 Binary Fuse 8 filter (in each buffer)

- Keys: the `string_hashes` of every def name, call callee leaf, ref name, import target and
  alias, alias target and binding name (deduplicated: the distinct identifier set of the file).
- Construction: Graf and Lemire 2022 (arXiv:2201.01174), 3-wise, 8-bit fingerprints,
  `segment_length = 2^k`, size factor about 1.125 for n >= 10^3 and larger for small n.
  Construction retries with a new seed when peeling fails (bounded to 8 tries; after that the
  filter is "always maybe", which is correct but slower).
- When n <= 16, the "filter" is the sorted list of the `u32` low halves of the hashes (exact
  up to 32-bit collisions, smaller than a fuse filter).
- Probe: 3 reads, about 0.4 % false positives, **no false negatives**. A false positive only
  makes a file a candidate. The column scan then gives no row.
- Code: `server/src/code_ir/binary_fuse.zig`, generic over the key hash.

### 6.2 Zone map (in each buffer)

`Zone` (§2.5) answers without node access:
- `where{kind="struct"}` -> skip the file when its bit is not in `def_kind_mask`.
- `test_block=false/true` -> `zone_flags.has_test_block` together with `counts`.
- `where{line={between=..}}` -> `min_line/max_line`.
- `:count()` with only file-level and kind predicates -> sum of `counts`, no node scan.

### 6.3 `RepoIrIndex` (in memory, not persisted in v1)

```zig
pub const RepoIrIndex = struct {
    generation: u64,
    rwlock: std.Io.RwLock = .init,
    /// path -> FileId; ids are stable for the process life; freed ids reused only at rebuild.
    file_ids: std.hash_map.String(FileId),
    files: std.MultiArrayList(FileEntry), // path, dir id, ir ref, zone, item_hash, lang id
    /// name hash -> postings for each role.
    names: std.hash_map.Auto(u64, NamePostings),
    reexports: std.ArrayList(ReexportEdge),       // from import nodes with flags.exported
    resolved: std.hash_map.Auto(ResolveKey, ResolvedImport), // (importer dir id, target hash)
};
pub const NamePostings = struct { defs: Roaring, calls: Roaring, refs: Roaring, imports: Roaring };
```

- `FileId` is **not** the fff `FileItem` index. That index can change on an fff rescan, and a
  posting would then point to the wrong file. fff gives the enumeration and the stamps
  (`size`, `modified` from `FileItem`, `server/src/search/fff.zig:125`). `RepoIrIndex` gives
  stable ids. A Roaring chunk key is the high 16 bits of the id. For this repo (< 65,536 files)
  each set is one array container (<= 4096 ids) or one 8 KiB bitmap: real Roaring with no
  special case.
- Incremental update for each changed file (DBSP-style delta): remove the old buffer's
  postings (iterate its role nodes), add the new ones. When `item_hash` is equal, the
  re-export edges and the def postings of top-level items are not changed (early cut-off,
  rust-analyzer ItemTree). Only the call and ref postings get the delta.
- `resolved` memoizes `import_config` resolution. It is cleared when a manifest file
  (`build.zig`, `go.mod`, `tsconfig.json`, `package.json`, `Cargo.toml`, `composer.json`, which
  are `ManifestKind` in `.zon`) changes, or when a file is created or deleted under a search root.
- File-local partial resolution (Stack Graphs idea): the `binding`, `alias` and `typed` nodes
  are the "fragment" of each file. A query joins fragments: `call.b` (import node) ->
  `resolved` -> target file -> the def postings of that file. The worklist over
  `alias -> target -> re-export` edges is bounded by `REEXPORT_DEPTH_MAX = 8` (today's value).

## 7. Query execution

### 7.1 Data flow

```
files{} universe (fff FileItems + path/glob)  ->  FileId list
   |  ensure_ir: stamp hit? -> AstCache(IR) -> DiskCache -> lower (morsel workers)
   v
file pruning: path trie / zone map / fuse probe / Roaring postings  ->  candidate FileIds
   v
per file, vectorized: tags == T (@Vector(32, u8) compare) -> selection vector []u32
   -> predicate kernels on columns (StringId set, start_byte range, sub mask, flags)
   v
late materialization: only rows past where/order/limit -> universal.*Row
   (path, line_of, text from SourceView, enclosing, enclosing_type, test_block, resolved_*)
   v
unchanged: CompiledWhere fallback, StreamDistinct, render, truncation notes
```

### 7.2 Predicate pushdown

`CompiledWhere` compiles each predicate to one of these, in order:
1. **File-level** (`path`, `dir`, `lang`, kind masks, line range): evaluated on `FileEntry`/`Zone`.
2. **Dictionary-level** (`name`, `callee`, `leaf`, `qualifier`, `enclosing` with `eq`, `one_of`,
   `prefix`, `contains`, `match`, ...): evaluated one time for each **distinct** `StringId` of
   the file into a bitset over string ids. The node kernel is then `bitset[name[i]]`.
   `eq`/`one_of` first probe the fuse filter with the needle hashes and skip the file on a miss.
3. **Column kernels** (`kind`, `test_block`, `is_member`, `line`): byte or integer compares
   over the selection vector.
4. Anything else (computed columns, `text` predicates): materialize the survivors, then run the
   existing row-level `CompiledWhere`. This is always correct.

### 7.3 Joins and aggregation

- Semi-join `leaf={one_of=defs:pluck("name")}`: the right side becomes a hash set of 64-bit
  name hashes. Each file is skipped unless the fuse filter maybe holds one of them (or the
  union of their `calls` postings holds the file).
- `:inner_join` on a name column: hash join on 64-bit hashes, confirmed with bytes before a row
  is output.
- `:agg(group="name")`: `StreamDistinct` groups by the global hash, so it needs no string copy.
  `count_distinct(path)` reads `FileId`. A group by `kind`/`test_block` uses a perfect-hash array
  (ORM §5).

### 7.4 `SourceView` (for `text` and `signature` only)

It gives the bytes of a file for materialization: the fff mmap content cache when it is
loaded, else one read. It checks `content_len` and the stamp against the buffer header. When
the stamp is unknown, it hashes the bytes (Wyhash, about 0.5 ms for 5 MB). On a mismatch, the
file is lowered again and the scan of that file restarts. A query that does not select `text`
or `signature` (counts, aggregates, `pluck("name")`) never opens the source.

### 7.5 Caps and truncation, exactly as today

The buffer stores the **unfiltered superset** up to the hard caps (`tree_finder.NODES_MAX`,
`REFS_MAX`, `ROWS_PER_FILE_MAX`, `FILE_ALIASES_MAX`). Each role whose cap was reached sets its
bit in `Header.flags`. The per-query caps that apply **after** a filter today
(`extract_refs_filtered`, `callee` filters, `matches_max`) run in the operator, in the same
order, so the rows and the notes are equal. The differential tests in §8 check this, cap by cap.

### 7.6 `into=` / `dep_graph` on CodeIr

1. Phase 1: the `into` files' buffers give `IntoIndex` (def nodes + reexports), with no parse.
2. Needles = the def names of `into` + the module names and paths of `into` + the names that
   re-export into it (from `RepoIrIndex.reexports`, so a file with no needle but with a
   re-export stays in the chain).
3. Candidates = union of `calls`/`refs` postings of the needles, plus the files whose `imports`
   postings reach an `into` path.
4. For each candidate: a selection over `call` or `ref` nodes, the alias and binding join
   (the buffer's `alias`/`binding` nodes, which replace `FileAliasMap` work), the type join
   (`typed` nodes in byte scope), then `Via` from the same resolver code. `Via.name` uses the
   `defs` postings: the name is defined only in `into` files.
5. `from="imports"` reads `import` nodes + `resolved` and does not call
   `dep_graph.execute_json`'s parse path (ORM §4 item 1).

### 7.7 `ast_query` (`from="ast"`)

An arbitrary S-expression pattern needs the full CST, which CodeIr does not store. That entity
stays the one opt-in path that parses at query time. CodeIr makes it cheaper: the literal
identifiers of the pattern probe the fuse filter (ast-grep/Semgrep prefilter), and the
`inside`/`not_inside`/enclosing filters read `parent`/`subtree_end` and do not walk
`ts_node_parent`. A "full CST" lowering mode (all named nodes, `sub` = grammar symbol id) is
deferred: it costs about 10x the memory.

## 8. Migration and differential equivalence

- **Lowering v0 (S1):** the first tree-sitter frontend calls the **existing** extractors one
  time on the one tree, unfiltered and with the hard caps (`defs_from_tree_with_metadata`,
  `walk_into_facts` + `finish_into_facts` with type nodes, `extract_calls_with_aliases`,
  `extract_refs`, strings, comments, `TestBlocks`), and encodes their rows. So the rows are equal
  by construction, and the gain comes from caching, persistence and indexing.
  `lower_v0.zig` is deleted in S4, after the single-pass schema visitor gives equal buffers.
- **Runtime switch** `code_ir = .off | .shadow | .on`, read from the host settings at start.
  `.shadow` runs both paths and counts row differences in `AstCache.stats()` (the bench prints
  them). Default `.off` in S1 and S2, `.on` after the S3 acceptance.
- **Materializer bridge:** `materialize.zig` gives `[]universal.SymbolRow|CallRow|RefRow|
  ImportRow|StringRow|CommentRow` and `IntoFacts`. Everything downstream is unchanged until S5.
- **Equivalence helper:** `expect_rows_equal(Row, legacy, ir)`: an `inline for` over
  `@typeInfo(Row)` fields, order-sensitive, with the first difference in the message.
  A new field in a row type is compared with no change to the test.
- **Corpora:** every fixture of `universal_test.zig`, `syntax_test.zig`, `dep_graph_test.zig`,
  `repo_query_test.zig`, `scout_test.zig`, plus a repo-wide mode
  `zig build bench_query_db -Doptimize=ReleaseFast -- 1 --code-ir-diff` (whole repo, every
  entity, the 4 `into=` bench queries). Acceptance for each slice: **0 differences**.
- **Invariant tests:** pre-order and `subtree_end` nesting; `parent` is a def ancestor;
  determinism (lower two times, byte-equal); round trip (serialize -> load -> `validate` ->
  `View` equal); fuzz (`std.testing.fuzz` flips bytes, truncates, sets bad offsets) ->
  `validate` rejects and never panics.

## 9. Persistence, invalidation, concurrency

### 9.1 `AstCache` integration

`Entry` gets one more variant: `code_ir: []align(8) const u8`, key
`(entity = .code_ir, path_hash, data_len, data_hash)`, plus the existing stamp key. Insert is
one `memcpy` (no string rebase: the buffer has no pointers). A hit in S1 copies the one buffer
into the query arena (safe against a generation reset, as today). S5 adds pins: each
generation has an atomic reader count, and `reset` of a generation waits until it is 0
(bounded wait, then a copy fallback). With pins, a hit is zero-copy.

### 9.2 `.ymir/local/code_ir.cache`

- Layout: a 4 KiB superblock (`magic`, `FORMAT_VERSION`, endian, `created`, `live_bytes`,
  `dead_bytes`) and then an append-only log of records. Each record is a 64 B record header
  (`path_hash`, `FileStamp` packed {size, mtime, ctime, inode}, `content_hash`, `content_len`,
  `schema_hash`, `grammar_hash`, `record_len`, `record_checksum`) followed by the 8-aligned
  `CodeIr` buffer.
- Open: mmap read-only, then scan the record headers to build the in-memory index
  (`path_hash -> record`, last record wins). For about 1,700 records this takes about 1 ms.
  A torn tail (bad checksum or a length past the end) is truncated at the last good record.
- Lookup: by stamp (no read, no hash), then by content key. A record with another
  `schema_hash`, `grammar_hash` or `FORMAT_VERSION` is a miss and counts as dead.
- Write: **one writer thread**, fed by a bounded channel (256 records; when it is full, the
  newest record is dropped, never blocked on). It appends, then remaps. A host lock file
  (`code_ir.cache.lock`) gives one writer for each repo; a second host opens the file read-only.
- Compaction: when `dead_bytes > live_bytes` or the file is larger than 512 MiB, write the live
  records to `code_ir.cache.tmp`, `fsync`, rename. Readers keep the old mmap until their pins
  are 0.
- Invalidation: an fff watcher event drops the stamp entry for the path. `FORMAT_VERSION`,
  `schema_hash` and `grammar_hash` make old records stale on read. No record is trusted before
  `validate()`.
- No absolute paths in the file: path hashes only. The paths come from the live file list.

### 9.3 Concurrency bounds

| Resource | Bound |
|---|---|
| Lowering workers | the existing extraction pool (8); one parser and one `Builder` arena for each worker |
| Live `TSTree`s | <= workers (each tree is deleted right after `finish`) |
| `Builder` memory per file | <= 64 MiB; past it, lowering stops, sets the truncation bits, and finishes |
| `AstCache` | the existing `BYTES_MAX` (256 MiB) and 2 generations; IR entries count their `total_len` |
| Disk writer queue | 256 records, drop-newest |
| `RepoIrIndex` | `RwLock`; updates are batched per watcher debounce; queries read one `generation` |
| Re-export worklist | `REEXPORT_DEPTH_MAX = 8` rounds |

### 9.4 Failure modes

| Failure | Behavior |
|---|---|
| Corrupt or torn record | `validate` or checksum fails -> drop, re-lower, `dead_bytes += len` |
| Bad `.zon` override | existing fault note; the embedded defaults stay; `schema_hash` reflects the effective config |
| No grammar | approximate frontend, `proved=false`, `via=text`, `test_block=null` |
| Grammar update | `grammar_hash` miss -> re-lower lazily |
| Stamp collision (same size, mtime, ctime, inode) | the same risk as `AstCache` today; the watcher and `SourceView`'s length check limit it |
| 64-bit hash collision | joins confirm bytes; filters only add candidates |
| OOM while lowering | that file uses the legacy extractor path for this query; nothing is cached |
| Cap reached | truncation bits -> the same notes as today |
| Second host on the same repo | read-only cache, no writes |

## 10. Rejected alternatives

- **Keep `TSTree`s resident:** about 10-20x the memory of CodeIr, and still a cursor walk for
  each query.
- **`resolved_path` inside the buffer:** it depends on manifests and on other files, so it would
  break content addressing and sharing.
- **One global persisted string interner:** it couples the invalidation of all files.
  File-local ids + 64-bit hashes keep each record independent.
- **SQLite or LMDB for the cache:** overhead for each row and no zero-copy `View`. One mmapped
  log is enough for this working set.
- **Bloom filters:** larger and slower than Binary Fuse for a static set.
- **Trigram index over content for symbol queries:** that is `grep{}`/fff's domain. The
  identifier filter is exact for names and smaller.
- **Salsa-style general query framework:** too heavy here. `item_hash` early cut-off plus the
  per-file delta gives the gain that matters.
- **Per-language lowering modules:** forbidden by the project rules, and not necessary: §4.3
  shows each arm as data.

## 11. Vertical slices

Common checks for each slice: `zig build check -Dui=none`, `zig fmt --check`, narrow tests
(`zig build test_server_unit -Dfixtures=false -Dfilter=<name>`), `zig build diff_lint
-Dbase=<base>`, ReleaseFast bench before and after
(`zig build bench_query_db -Doptimize=ReleaseFast -- 3 --orm-only` and `-- 3 --into-only`).

### S1: CodeIr core, v0 lowering, AstCache, materializer (`symbols{}` only)

- Scope: `server/src/code_ir/{CodeIr,builder,validate,materialize,lower_v0,binary_fuse}.zig`;
  `AstCache.Entry.code_ir`; `repo_query` reads IR for defs/calls/refs/imports/strings/comments
  when `code_ir != .off`. Zone and filter are built but not used for pruning yet.
- Tests: `code_ir: layout sizes` (`@sizeOf(Header) == 288`, `Zone == 64`); pre-order and
  `subtree_end` invariants; determinism; round trip; validate fuzz; the binary fuse has no false
  negatives over 10^5 random keys and a false-positive rate < 0.6 %; `expect_rows_equal` over all
  corpora; `--code-ir-diff` reports 0 differences on this repo.
- Bench: warm `r3_t2_ymui_ranking` <= 213 ms (no regression); `AstCache` bytes after the
  ORM suite <= 100 MiB (from 200 MiB); cold r3_t2 <= +10 % over today (3190 ms).

### S2: Persistence and invalidation

- Scope: `server/src/code_ir/disk_cache.zig` (§9.2), the fff stamp source and watcher
  invalidation, `item_hash`, the writer thread and compaction.
- Tests: restart reads records with no parse (count the parses = 0); torn tail -> truncated, the
  rows stay correct; a flipped byte -> the record is dropped and lowered again; a changed
  `schema_hash` or `grammar_hash` -> a miss; a second opener is read-only; no absolute path bytes
  in the file (scan for `/Users`, `/home`).
- Bench: **new host process**, the first run of r3_t2 <= 400 ms (from 3190 ms cold); cache
  file <= 200 MiB for this repo; open + index build <= 20 ms.

### S3: Pruning, postings, `into=` / `dep_graph` / `imports` on CodeIr

- Scope: `repo_index.zig` (`RepoIrIndex`, Roaring, the `resolved` memo, re-export edges),
  fuse and zone pruning in `repo_query`, `dep_graph` phases 1 and 2 on IR (§7.6), `from="imports"`
  from IR. `code_ir` defaults to `.on` after this slice's acceptance.
- Tests: all `dep_graph_test.zig` on the IR path; `--code-ir-diff` over the 4 `into=` bench
  queries with 0 differences in rows, `via`, `resolved_*` and notes; re-export chain test (a
  barrel file with no needle stays in the chain); a manifest change clears `resolved`; Roaring
  unit tests (array <-> bitmap conversion at 4096).
- Bench (warm): `callers into server/src/codemode` <= 250 ms (from 3001 ms); `calls into ui/ymui`
  <= 300 ms (from 2959 ms); `refs into ui/ymui` (102,477 rows) <= 600 ms (from 3823 ms);
  `from="imports"` <= 100 ms (from about 1.5 s). Cold with a disk cache: each <= warm + 150 ms.

### S4: Single-pass schema lowering; retire #3211 and the other `.zig` language tables

- Scope: `lower_ts.zig` (one cursor walk, the `KindTable` per grammar, `.zon` roles) replaces
  `lower_v0.zig`; `LowerRule` in `imports.zon` with field-wise `merge_rule`; `import_node_row`
  switch, `CALL_NODE_KINDS`, `value_kinds()`, `BUILTINS[*].tests` move to `.zon` (§4.3); the
  typed rules replace the `@type` highlight capture pass. `FORMAT_VERSION` stays; `schema_hash`
  changes.
- Tests: v0 buffer == v1 buffer (byte-equal, or row-equal after materialization) for every
  corpus file and for the whole repo; a project override `.ymir/syntax/imports.zon` that adds
  one `import_rules` entry for a new node kind works with no rebuild and keeps the default
  fields of that language; a test that fails if `switch (builtin)` or a hardcoded call-kind
  map comes back in `server/src/syntax/universal.zig`; #3211 closed.
- Bench: cold lowering of the whole repo (8 workers) <= 60 % of today's extraction CPU
  (TSA §2: parse 6.3 s + defs 4.0 s + facts 11.0 s + calls 2.5 s); the parse is the floor.

### S5: Vectorized ORM bridge, zero-copy pins, approximate frontend, `ast_query` prefilter

- Scope: selection vectors and dictionary-level predicates in `CompiledWhere` (§7.2), hash joins
  on name hashes, late materialization after `order`/`limit`, `AstCache` generation pins
  (zero-copy hits), `lower_approx.zig` (#1584) with `lower.approx` in `.zon`, `ast_query` fuse
  prefilter and IR `inside`/enclosing filters.
- Tests: all `repo_query_test.zig` / `file_query_test.zig` / `scout_test.zig`; a dictionary
  predicate is evaluated one time for each distinct string (counter); a file with no grammar
  gives rows with `proved=false`, `via=text` and `test_block=null`, and the result marks them as
  not proved; pin test: a reset waits for a reader and a reader never sees a reused buffer.
- Bench (warm): `r3_t2_ymui_ranking` <= 120 ms; `s0426_t1_ymui_full` <= 250 ms (from 1711 ms);
  `symbols{kind="refs", path="ui/ymui"}:count()` <= 5 ms (zone counts only);
  `where{name="X"}` over the whole repo <= 10 ms (postings + one file scan).

## 12. Open questions (for the lead)

1. Is `.shadow` allowed in `.on` builds for a few days (the cost is 2x the CPU on misses only)?
2. Must the persisted cache be shared between worktrees of one repo (content-addressed records
   allow it), or stay one cache for each checkout?
3. Is the `zig_import` value of `ImportKind` a stable public value (the design keeps it as row data)?

### Recorded answers (2026-12-24)

1. **Shadow mode:** opt-in only (unit tests, `--code-ir-diff`, or explicit flag) — never enabled by default in `.on` production or benchmark runs so misses do not pay 2x CPU silently.
2. **Cache scope:** one `.ymir/local/code_ir.cache` per checkout in S2 (simpler locking, zero cross-worktree contention); cross-worktree sharing remains a clean future opt-in because records are content-addressed with no absolute paths.
3. **`ImportKind.zig_import`:** stable public row value (keeps existing `symbols{kind="imports"}` contract and `universal_test.zig` assertions), emitted strictly from `.zon` rule data in S4 with zero per-language `.zig` branches.
