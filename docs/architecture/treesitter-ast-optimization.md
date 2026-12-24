# Tree-sitter, AST search and dependency graph: optimization audit

Status: first slice in place (commit on `ymir/yw_5dae6475ac5d7004`, base `da05ac3b0`).
Scope: `server/src/syntax/*` and `server/src/scout/dep_graph.zig`. The ORM, `fff` and
`repo_query` code belong to a parallel lane. This report reads that code only for context.

## 1. Result

`dep_graph` `into=` over this repository (1739 files, 8 extraction workers). ReleaseFast,
best of 3 runs. The bench is `--into-only` in `server/src/query_db_bench.zig`.

| Query | Rows | Before (`da05ac3b0`) | After | Change |
|---|---:|---:|---:|---:|
| `refs` into `ui/ymui` | 102477 | 4141 ms | 3823 ms | -7.7 % |
| `calls` into `ui/ymui` | 20537 | 3689 ms | 2959 ms | -19.8 % |
| `refs` into `server/src/codemode` | 37225 | 4174 ms | 3835 ms | -8.1 % |
| `callers` into `server/src/codemode` | 12610 | 3788 ms | 3001 ms | -20.8 % |

The row counts are the same before and after: the change only removes repeated work.

Run the bench:

```sh
zig build bench_query_db -Doptimize=ReleaseFast -- 3 --into-only
```

## 2. Where the time goes (measured)

The numbers come from temporary per-phase timers in `execute_into` and per-step timers in
`extract_calls_with_parser`. They are not in the commit. The timers add overhead (a clock
read for each step of each file), so compare the columns with each other, not with section 1.
CPU time is summed over the workers.
The query is `callers` into `server/src/codemode`, in ReleaseFast.

| Step | Before | After |
|---|---:|---:|
| Phase 1, index of the `into` files: wall | 353 ms | 164 ms |
| Phase 1, parse (CPU) | 830 ms | 510 ms |
| Phase 1, defs (CPU) | 543 ms | 378 ms |
| Phase 1, import and alias facts (CPU) | 863 ms | 318 ms |
| Phase 2, extraction over all files: wall | 5027 ms | ~3100 ms |
| Phase 2, `ts_parser_parse` (CPU) | 7701 ms | 6263 ms |
| Phase 2, `defs_from_tree` (CPU) | 5302 ms | 3972 ms |
| Phase 2, calls (CPU) | 8290 ms | 2479 ms |
| Phase 2, facts and `@type` nodes (CPU) | 18116 ms | 11048 ms |
| Resolve and join: wall | ~290 ms | ~240 ms |

For `refs` into `ui/ymui` after the change: parse 5957 ms, defs 3948 ms, facts 4130 ms,
refs 10514 ms (CPU). The ref walk is the largest step for `refs` queries now.

Before the change, the fact step cost more than the parse. These are the causes:

1. `extract_import_node` made `line_text_at_byte` (a scan of the line in two directions) and
   `ts_node_start_point` for **each node** of the tree, before it looked at the node kind.
   Only import nodes use them.
2. `extract_alias_binding` made a new `TSTreeCursor` for each node with 3 or more children.
   A new cursor allocates its stack when it first moves to a child, and frees it at the end.
   That is one `malloc` and one `free` for each such node.
3. `extract_into_facts` walked the tree two times: once for the imports, once for the
   aliases (`extract_file_aliases`).
4. In `calls` mode, `extract_calls_with_config` walked the tree a third time for the same
   aliases (`extract_file_aliases`).

## 3. What changed (generic, no language branches)

This change adds no per-language branches; all new logic is in shared code paths.
(`import_node_row` at `server/src/syntax/universal.zig:3410-3583` retains a pre-existing
per-language switch tracked separately as base debt to migrate into `imports.zon`.)

- `universal.extract_import_node` is a thin wrapper: `import_node_row` finds the row, and the
  wrapper adds `line` and `text` only for a node that is an import.
- `extract_alias_binding` takes a dedicated scratch cursor (`child_cursor`, leaving the main
  traversal cursor untouched) and calls `ts_tree_cursor_reset` (new extern in `ts.zig`). One
  scratch cursor stack serves the whole file.
- `walk_into_facts` collects imports, bindings and aliases in one walk. Each of the two
  collectors keeps its own limit (`ROWS_PER_FILE_MAX`, `FILE_ALIASES_MAX`), so the rows are the
  same as with two walks. `finish_into_facts` always runs to finalize aliases and adds `@type`
  declarations when `type_nodes` is non-empty. `extract_into_facts` is `walk` followed by
  `finish`, for callers that need both.
- `extract_calls_with_aliases` takes the alias map from the walk. In `dep_graph`, the calls
  path runs the walk first, gives its aliases to the calls scan, then calls `finish_into_facts`,
  passing `@type` nodes only when `needs_types` is true.
- `FileAliasMap` is `pub`, because `IntoWalk` holds it.

## 4. Ranked follow-up roadmap

Measured order of the remaining CPU time (callers into codemode, after): facts and types
11.0 s, parse 6.3 s, defs 4.0 s, calls 2.5 s. For refs queries, the ref walk (10.5 s) leads.

1. **Prefilter before parse (Zoekt, Blackbird, `fff_multi_grep_ex`).** Phase 2 parses all 1739
   files. A file can only make a row when its bytes contain a needle: a name from the
   `inside` index, an import of the `into` path, or an alias of one. One Aho-Corasick or
   SIMD multi-needle pass over the mapped bytes (the `fff` content cache) can skip the parse
   for most files. The set of needles is open (names from `IntoIndex`), so it is data, not a
   per-language table. Important: the alias and re-export chains must stay correct. A file
   with no needle can still re-export a module, so keep the `imports` scan for that file, or
   add the re-export target names to the needles. Expected gain: the largest of all. Most of
   the 6.3 s parse, 4.0 s defs and 11 s facts is spent on files with no row.
2. **One walk for refs, calls, imports and aliases.** The calls walk and the ref walk are
   separate cursor walks over the same tree as the fact walk. Fuse them into one visitor that
   gives the node to each active collector (as `walk_into_facts` does now). Keep one bounded
   loop and one limit for each collector.
3. **`@type` query by byte range.** `Highlighter.type_nodes` runs the type query over the
   whole tree when any call receiver could need a type. Use `ts_query_cursor_set_byte_range` on
   the enclosing definitions of the receivers that need a type. The `defs` are already known.
4. **Keep the `into` file trees from phase 1.** The files inside `into` are parsed in phase 1
   and again in phase 2. Keep the per-file summary (defs, facts) from phase 1 in `IntoCache`
   and reuse it in phase 2.
5. **A compact per-file AST summary (SoA) that survives between scripts.** See section 6. With
   a summary keyed by `(path, mtime, size, grammar version)`, a second `into=` query reads
   summaries and does not parse. This is the rust-analyzer ItemTree idea: a change to a body
   that keeps the item names does not change the summary, so the import graph stays valid.
6. **Enclosing lookup in O(1).** `EnclosingCursor` and `ts_node_parent` loops (about 20 call
   sites in `universal.zig`) can use pre-order and post-order numbers of the defs
   (`pre[a] <= pre[n] and post[n] <= post[a]`), or a sorted interval array of the defs. That
   is the Euler-tour property that succinct trees use.
7. **Worklist propagation of aliases and types across files.** `FileAliasMap.resolve` follows
   chains inside one file. Across files, `dep_graph` resolves one hop. A semi-naive worklist
   (only the new facts of the last round join with the old facts) over the edges
   `alias -> target`, `import -> module`, and `name : type` gives the fixpoint with a bounded
   number of rounds. The rules are the same for every grammar. The node kinds and field names
   stay in `imports.zon`.

## 5. Research survey and how it applies to Ymir

Each entry gives the idea and how it applies here. Some papers give only the concept and no
code. The adaptation note says how the concept fits the Tree-sitter plus `.zon` model.

### Incremental computation and IDE indexes

- **rust-analyzer and Salsa.** Salsa is a demand-driven memo store. Each query result has
  the revision that last changed it, and early cut-off stops the work when a recomputed input
  equals the old value. rust-analyzer splits each file into an *ItemTree* (the items and
  imports, with no bodies) and the *DefMap* (name resolution of the crate). A change inside a
  function body does not change the ItemTree, so the DefMap is not computed again. Sources:
  https://github.com/salsa-rs/salsa,
  https://rust-analyzer.github.io/blog/2020/07/20/three-architectures-for-responsive-ide.html.
  *Ymir:* `IntoWalk` is the start of an ItemTree for each file: imports, bindings and aliases
  with no bodies. Keep it with a hash of the content and let `dep_graph` reuse it (roadmap 4
  and 5). The early cut-off: when the new summary is equal to the old one, keep the old graph
  edges.
- **Clangd background index and Dex.** Clangd keeps a symbol index for each file, sharded on
  disk, and Dex is a search over posting lists for trigrams, scopes and kinds. A query
  intersects the posting lists and then scores the results. Source:
  https://clangd.llvm.org/design/indexing. *Ymir:* the same shape fits `symbols{}` with
  `where.name`. Make posting lists from the trigrams of each name to the def rows. A name
  filter with `contains` or `prefix` then reads only the rows of the matching names.

### Candidate pruning before parsing

- **Russ Cox, "Regular Expression Matching with a Trigram Index"** (Google Code Search):
  convert the query into a boolean expression of trigrams, and read only the files whose
  trigram sets satisfy it. https://swtch.com/~rsc/regexp/regexp4.html.
- **Zoekt** (Sourcegraph): positional trigram index, and a check of the candidates with the
  real matcher. https://github.com/sourcegraph/zoekt/blob/main/doc/design.md.
- **GitHub Blackbird**: ngram index sharded by Git blob, with deduplicated content.
  https://github.blog/2023-02-06-the-technology-behind-githubs-new-code-search/.
- **Aho and Corasick, "Efficient string matching"**, CACM 1975, doi 10.1145/360825.360855:
  one automaton finds all needles in one pass over the text.
- **Graf and Lemire, "Binary Fuse Filters: Fast and Smaller Than Xor Filters"**, ACM JEA 2022,
  doi 10.1145/3510449: a static set membership filter at about 1.13 times the minimum space,
  with three memory reads per query.
  *Ymir:* for each file, keep a binary fuse filter of its identifier tokens (made once from the
  bytes, with no grammar). An `into=` query tests the needle names against each filter and
  parses only the files that can match. A filter has no false negatives, so the result stays
  correct. In the same process, an Aho-Corasick pass (or the `fff` multi-grep) over the bytes
  of the content cache does the same without a stored filter (roadmap 1).

### Name resolution as a graph

- **Néron, Tolmach, Visser and Wachsmuth, "A Theory of Name Resolution"**, ESOP 2015, doi
  10.1007/978-3-662-46669-8_9. Scope graphs: scopes are nodes, edges are lexical parent,
  import and declaration links, and a reference resolves to a path in the graph, with a rule
  for which path wins.
- **"Specializing Scope Graph Resolution Queries"**, SLE 2022, doi 10.1145/3567512.3567523:
  compile the resolution query into a specialized search, which is faster than the general
  one.
- **Creager and van Antwerpen, "Stack Graphs: Name Resolution at Scale"**, EVCS 2023, doi
  10.4230/OASIcs.EVCS.2023.8, and https://github.blog/2021-12-09-introducing-stack-graphs/.
  Each file gives a stack-graph fragment from Tree-sitter rules (the rules are data, written
  in the TSG language). Paths are partly resolved inside each file and joined at query time,
  so a change to one file does not invalidate the other fragments.
  *Ymir:* this is the model that fits our rule. The rules that give scopes, definitions and
  references are data in `imports.zon` (node kinds, field names), and the Zig code builds the
  graph in the same way for every grammar. Today the `into=` resolver is a one-hop version: a
  binding or an alias points to an import target. Next: keep the edges of each file
  (`IntoWalk` plus the defs) as a fragment, and join the fragments with a worklist at query
  time (roadmap 5 and 7).

### Propagation of constants, aliases and types

- **Wegman and Zadeck, "Constant Propagation with Conditional Branches"**, TOPLAS 1991, doi
  10.1145/103135.103136 (SCCP): an optimistic worklist over SSA edges and flow edges. A value
  moves only down a lattice (unknown, constant, varying), so it ends after a bounded number
  of steps.
- **"Lazy Sparse Conditional Constant Propagation in the Sea of Nodes"**, 2024, doi
  10.1145/3679007.3685059.
- **Steensgaard, "Points-to Analysis in Almost Linear Time"**, POPL 1996, doi
  10.1145/237721.237727: union-find over assignments gives an alias analysis in almost linear
  time. It is not exact, but it is fast and simple.
  *Ymir:* there is no SSA, but the same lattice works on names. For each file, the value of a
  name is `unknown`, `alias(target)`, `module(path)` or `conflict`. `FileAliasMap.put_alias`
  already does this: a second, different target makes the entry `conflict` (the empty name).
  Across files, use union-find (Steensgaard) on `alias = target` edges to make the classes,
  then resolve each class one time. With a bounded worklist, the result has no per-language
  code.

### Datalog for code graphs

- **Scholz, Jordan, Subotić and Westmann, "On Fast Large-Scale Program Analysis in Datalog"**,
  CC 2016, doi 10.1145/2892208.2892226 (Soufflé): compile the Datalog rules into C++ loops
  over indexed relations, and evaluate them semi-naively.
- **"Flan: An Expressive and Efficient Datalog Compiler for Program Analysis"**, POPL 2024,
  doi 10.1145/3632928.
  *Ymir:* the `into=` join is a fixed set of rules: `calls(f, g) :- call(f, n), resolves(n,
  g)`, `resolves(n, g) :- alias(n, m), resolves(m, g)`. Semi-naive evaluation means that each
  round joins only the new tuples (delta) with the old relation. The ORM (`:inner_join`,
  `where`) is the place for these joins. The rows that the extraction gives are the base
  relations.

### Trees as flat arrays

- **Munro and Raman, "Succinct Representation of Balanced Parentheses and Static Trees"**,
  SIAM J. Comput. 2001, doi 10.1137/S0097539799364092. **"A simple optimal representation for
  balanced parentheses"**, TCS 2006, doi 10.1016/j.tcs.2006.09.014. **"Balanced parentheses
  strike back"** (Sadakane and Navarro, SODA 2010; journal version *"Fully-Functional Static and
  Dynamic Succinct Trees"*, ACM TALG 2014). LOUDS and DFUDS store a tree in
  2 bits per node with O(1) parent, child and subtree size.
  *Ymir:* the full succinct encoding is not necessary at our sizes. The useful part is the
  pre-order numbering: a node is inside a def when `def.first <= node < def.end` in pre-order
  (or by byte range). Store defs and summary nodes in pre-order in a `MultiArrayList`, with a
  `subtree_end: u32`. Then "enclosing def" is a binary search, and "is inside" is two
  compares, with no `ts_node_parent` walks (roadmap 6).

### Incremental parsing

- **Ghezzi and Mandrioli, "Augmenting Parsers to Support Incrementality"**, JACM 1980, doi
  10.1145/322203.322215. **"Incremental Scannerless Generalized LR Parsing"**, SPLASH 2019,
  doi 10.1145/3359061.3361085. Tree-sitter applies this with `ts_tree_edit` and an old tree
  that is given to `ts_parser_parse` (https://tree-sitter.github.io/tree-sitter/using-parsers).
  *Ymir:* `dep_graph` parses from zero each time and does not keep trees. Incremental
  parsing helps only with a resident tree cache and the file edits from the watcher. The
  summary cache (roadmap 5) gives most of the gain with less memory, because a summary is much
  smaller than a tree.

### Structural search engines

- **ast-grep** and **Semgrep**: a pattern is compiled into a tree matcher, and a text
  prefilter of the pattern's literal tokens skips files before the parse
  (https://ast-grep.github.io/advanced/core-concepts.html). *Ymir:* the same prefilter
  applies to `ast_query.zig` and `tree_finder.zig`. Get the literal identifiers from the query
  and test them against the bytes before the parse.
- **Tree-sitter query cursors.** `ts_query_disable_pattern` (already used for the type query
  in `da05ac3b0`), `ts_query_cursor_set_byte_range` and `ts_query_cursor_set_max_start_depth`
  limit the work of a query. One query with all the capture names, used one time, costs less
  than a walk for each capture.

## 6. `std.zig.Ast`: the layout of the Zig compiler's AST, and a summary layout for Ymir

Source: `lib/std/zig/Ast.zig` of the installed Zig. The Zig parser uses these techniques:

- `nodes: NodeList.Slice` with `NodeList = std.MultiArrayList(Node)` (line 33): structure of
  arrays. A scan of the tags reads only the tag array.
- `Node` has `tag` (a 1-byte enum), `main_token: TokenIndex` (`u32`) and `data: Data`.
  `assert(@sizeOf(Data) == 8)` (line 3015, under `if (!std.debug.runtime_safety)`) holds `Data` to two `u32` fields.
- `TokenIndex = u32` (line 36) and `OptionalTokenIndex = enum(u32) { none = maxInt(u32), _ }`
  (line 39): typed indices with a special "none" value, and no pointers.
- `extra_data: []u32` (line 22): a node with more than two children puts them in one shared
  `u32` array, and `Data` holds an `ExtraIndex` (line 2942) or a `SubRange` (`start`, `end`,
  line 3921) into it.
- The tokens are a second `MultiArrayList` (`tag`, `start`), and the source text is not copied.
  The text of a token is `source[start..]` until its end, found again by the tokenizer.
- The compiler then interns types and values in the `InternPool`: one flat array, with a
  `u32` index for each distinct item, so an equal item is an equal integer.

The Ymir summary for each file (roadmap 5) can use the same layout with the generic
Tree-sitter data:

```zig
const SummaryNodeIndex = enum(u32) { none = std.math.maxInt(u32), _ };
const NameId = enum(u32) { none = std.math.maxInt(u32), _ }; // interned identifier text

const SummaryNode = struct {
    role: Role, // enum(u8): def, import, alias, binding, call, ref, typed
    kind: u16, // Tree-sitter symbol id (ts_node_symbol), not a string
    name: NameId,
    target: NameId, // import target, alias target, callee leaf or type name
    start_byte: u32,
    subtree_end: SummaryNodeIndex, // pre-order end: "is inside" is two compares
    parent_def: SummaryNodeIndex,
};
// nodes: std.MultiArrayList(SummaryNode); names: one byte buffer + offsets (intern table);
// extra: []u32 for the members of a qualified name (SubRange into `extra`).
```

- `role` is a closed set, so it is an enum. The grammar node kind is the Tree-sitter symbol
  id, which is a `u16` in the grammar. No string kinds are stored.
- The names are interned once for each file (or for each query) into `NameId`. A join on
  names is an integer compare, and a `where.name` filter is a lookup in the intern table.
- In pre-order with `subtree_end`, the enclosing def and the test block of a row are found
  with a binary search, and not with `ts_node_parent`.
- The rows of `symbols{}` (defs, calls, refs, imports) are views on the columns. The ORM can
  read `name` and `role` and not the other columns. A filter on `role == .call` reads one
  byte for each node.
- Size: about 24 bytes for each summary node. The summary has only the role nodes, which are
  about 5 to 10 percent of the Tree-sitter nodes. So the summary is much smaller than the
  tree, and it can stay in memory for all the files of a repository.

## 7. Checks

- `zig fmt --check` on the changed `.zig` files.
- `zig build check -Dui=none`.
- `zig build test_server_unit -Dfixtures=false -Dfilter=` with `dep_graph`, `universal`,
  `highlight`, `symbols` and `ast_`.
- `zig build diff_lint -Dbase=353a0e6df`: 0 fail, 0 review.
- ReleaseFast bench, before and after (section 1).

Not checked: the GUI and TUI, the full test suite, and other repositories than this one.