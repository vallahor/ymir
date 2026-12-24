# ORM query optimization: audit, papers, and roadmap

Scope: the codemode ORM (`files{}`, `symbols{}`, `grep{}` columns, `db{}`) as served by
`server/src/scout/repo_query.zig`, `server/src/scout/file_query.zig`,
`server/src/scout/store.zig`, and `server/src/search/fff.zig`. Measured with
`zig build bench_query_db -Doptimize=ReleaseFast -- 2 --orm-only` (`server/src/query_db_bench.zig`)
on the real ymir repository.

## 1. What already exists

| Technique (source) | Where in ymir |
|---|---|
| Predicate pushdown into the scan (System R, every engine since) | `CompiledWhere` in `repo_query.zig`: the `where` compiles once into slots and runs per row before any row map exists. |
| Projection pushdown / late materialization (Abadi et al., ICDE 2007) | `entity_slot_index` binds columns to row-struct slots; `StreamDistinct` reads slots and never builds a `Row` map for grouped counts. |
| Single-pass streaming hash aggregation (DuckDB, DataFusion) | `StreamDistinct`: group keys up to 4 columns, 8 agg specs, `count`, `count_distinct(path)`, `count_if`. |
| Semi/anti-join pushdown (Bloom-join / sideways information passing) | `leaf={one_of=defs:pluck("name")}` becomes a name filter (`name_filter`) that skips files with no candidate name before parse (the "D25 name prefilter"). |
| Common scan elimination across a batch (CSE of plan prefixes) | `ScanCache` reuses one directory walk for every query of a batch whose root and glob cover the other. |
| Morsel-style parallel scan (Leis et al., SIGMOD 2014) | `run_batch_parallel` splits files across workers; each worker owns an arena and its rows. |
| Content-addressed parse cache | `AstCache` in `store.zig`: key = (entity, path, content hash), plus a stamp key (path, size, mtime) that skips the file read. Two generations, 128 MiB each. |
| fff in-memory file index, mmap content cache, Aho-Corasick multi-grep | `search/fff.zig` loads `libfff_c` in process (decision `activate-libfff-c-ai-features-in-process-inside-fff-zig-and-q.md`); `grep{}` uses fff first, then rg, then the walk (decision `search-backends-fff-first-then-rg-then-our-own-search.md`). |

## 2. Baseline and bottleneck (ReleaseFast, before this change)

The bench now prints each codemode call's wall time and the `AstCache` stats after each
case. Three baseline runs (the host was shared with other lanes; cold times vary by up to 2x):

| case | cold_ms | warm_ms |
|---|---:|---:|
| r3_t1_dirs_summary | 52.2 / 57.6 / 61.4 | 31.5 / 54.7 / 58.2 |
| r3_t2_ymui_ranking | 2075.97 / 3207.05 / 3422.27 | 4533.47 / 8255.80 / 7341.58 |
| s0426_t1_ymui_full | - | 1254.25 / 2619.85 / 1760.98 |
| s089e_t3_match_push | - | 145 / 225 / 205 |
| s089e_t1_exact | - | 1571 / 2469 / 1967 |

In r3_t2, the warm run was slower than the cold run. The breakdown showed why:

- `refs` group by name over `ui` (StreamDistinct): 4620 to 6593 ms warm.
- `calls` over `ui` with a semi-join filter: 2939 to 2989 ms warm.
- `ast_cache: entries=1749 bytes_MiB=148 rotations=6`: two generation rotations on each run.

**Cause: cache churn.** The `refs` and `calls` rows of `ui` did not fit in one 128 MiB
generation. Each run filled the active generation, rotated, and reset the other one, so a
sequential scan over the same files evicted the entries that the next run needed (the classic
LRU/FIFO sequential-flooding pattern). Warm runs parsed every file again and also paid for the
inserts.

Each cached row kept its own copy of every string: the source line in `RefRow.text` is the
same for every reference on that line, and `enclosing`, `enclosing_type`, and `name` repeat
across a file. The old `clone_entry` copied each field one by one. It also did not copy
`RefRow.qualifier`, so a cached ref kept a pointer into the per-file work arena after that
arena was reset (a latent use-after-reset).

## 3. Implemented now

### 3.1 Interned per-entry string slab in `AstCache` (dictionary encoding)

`store.zig`, `compact_entry` / `copy_cached`:

- On insert, a gpa hash map assigns each distinct string of the entry one offset in a single
  slab (dictionary encoding with an entry-local dictionary, the same idea as dictionary pages
  in Parquet/ORC and the string heaps of DuckDB/Velox). This runs before the exclusive lock, so
  the hashing runs on the scan workers in parallel. The locked step is two `memcpy`s and a
  pointer rebase.
- On a hit, `copy_cached` copies the row array and the slab, then moves each string to the
  same offset in the new slab: one copy per entry instead of one allocation per string, and
  the query arena also gets the deduplicated size.
- The string fields come from `@typeInfo(Row)` at compile time (every `[]const u8` field).
  A new text field of a row type is cached with no change here. This fixes the missing
  `qualifier` copy as a class.
- `AstCache.stats()` and a `rotations` counter show cache churn; the bench prints them.

Test: `repo_query: AstCache interns entry strings and copies every text field`
(`repo_query_test.zig`): it overwrites the source buffer after the insert, then checks every
string, the shared `text` pointer, and the exact slab and generation byte counts.

### 3.2 Bench breakdown

`query_db_bench.zig` prints each call's time and request head, and the cache stats, so a
regression can be tied to one query and to cache churn without a profiler.

### After (ReleaseFast, same command)

| case | cold_ms | warm_ms | change (warm) |
|---|---:|---:|---|
| r3_t1_dirs_summary | 73.00 | 48.39 | noise (no AST) |
| r3_t2_ymui_ranking | 3190.64 | **213.71** | 21x to 39x faster |
| - refs group by name (call 0) | | **83.15** | from 4620 to 6593 ms |
| - calls semi-join (call 3) | | **84.05** | from 2939 to 2989 ms |
| s0426_t1_ymui_full | 3890.61 | 1711.31 | 1520 ms of it is `imports` (dep_graph) |
| s0426_t1_exact_collect | 1760.39 | 1771.97 | 1530 ms of it is `imports` (dep_graph) |
| s089e_t3_match_push | 225.70 | 197.60 | noise |
| s089e_t1_exact | 1843.90 | 1869.64 | 1540 ms of it is `imports` (dep_graph) |

Cache after the whole suite: `entries=3245 bytes_MiB=200 rotations=1` (before: 6 rotations
after r3_t2 alone). The r3_t2 working set now fits in one generation: there is no rotation
in the warm runs, and every file is a hit.

## 4. Remaining bottlenecks (measured, not changed here)

1. **`from="imports"` costs about 1.5 s on each call, warm or cold.** In the bench and in
   production it goes to `dep_graph.execute_json`, which is outside this lane (owned by the
   tree-sitter lane). Next step: serve `imports` rows from `AstCache` entries
   (`Entry.imports` already exists) and keep a resolved-path table per content hash.
2. **Cold parse of `ui`: 2 to 3 s.** This is tree-sitter work. The fix is incremental:
   persist `AstCache` entries keyed by content hash (section 5, differential dataflow / IVM)
   so that a new host starts warm.
3. **Generation policy.** Two FIFO generations reset half the cache on a rotation. A hit in
   the old generation could be promoted (second chance / 2Q, Johnson and Shasha, VLDB 1994;
   S3-FIFO, Yang et al., SOSP 2023), so that a hot working set larger than one generation
   survives a rotation.
4. **Read copy on hit.** Rows are still copied into the query arena (safe against a
   concurrent reset). A reference count per generation (epoch-based reclamation) would allow
   zero-copy reads.

## 5. Papers and how they map to ymir

Status: "fetched" = the reference was found through a live search during this audit (arXiv
API); the others are well-known references cited from their venues. The arXiv and OpenAlex
title searches were rate-limited or ignored the query for most terms.

### Execution model

- **Morsel-Driven Parallelism** (Leis, Boncz, Kemper, Neumann, SIGMOD 2014,
  doi:10.1145/2588555.2610507). Small work units (morsels) pulled from a shared queue by a
  fixed worker pool, with elastic rebalancing. *Ymir:* `run_batch_parallel` splits by file;
  split large files (by byte range for `grep`, by top-level node for `symbols`) and order the
  queue by file size (largest first) to cut the tail.
- **MonetDB/X100: Hyper-Pipelining Query Execution** (Boncz, Zukowski, Nes, CIDR 2005) and
  **Everything You Always Wanted to Know About Compiled and Vectorized Queries But Were Afraid
  to Ask** (Kersten et al., VLDB 2018). Vector-at-a-time operators amortize interpretation.
  *Ymir:* `CompiledWhere` is row-at-a-time over row structs. Evaluate one predicate over the
  whole row slice of a cached entry into a selection vector (`[]u32`) before the next
  predicate; this pays off once rows come from the cache in bulk (now the common case).
- **Efficiently Compiling Efficient Query Plans for Modern Hardware** (Neumann, VLDB 2011).
  Data-centric code generation. *Ymir:* comptime specialization per row type (as
  `compact_entry` does) is the Zig form: `inline for` over row fields gives a typed,
  branch-free evaluator per entity with no runtime column lookup.
- **Materialization Strategies in a Column-Oriented DBMS** (Abadi, Myers, DeWitt, Madden,
  ICDE 2007). Late materialization. *Ymir:* already used for StreamDistinct; extend it to
  `select` + `limit` (build JSON only for the rows that survive `order`/`limit`).

### Filters, indexes, and skipping

- **Xor Filters: Faster and Smaller Than Bloom and Cuckoo Filters** (Graf, Lemire, JEA 2020;
  arXiv:1912.08258, fetched) and **Binary Fuse Filters: Fast and Smaller Than Xor Filters**
  (Graf, Lemire, JEA 2022; arXiv:2201.01174, fetched). Static membership filters at about 9 bits
  per key with 0.4% false positives. *Ymir:* one filter per cached entry over its
  `name`/`callee`/`leaf` values; a semi-join (`leaf={one_of=...}`) or a `name=` query tests the
  filter and skips the entry copy and the row loop. Build at insert (static set: fits Xor/Fuse).
- **Ribbon filter: practically smaller than Bloom and Xor** (Dillinger, Walzer, 2021;
  arXiv:2103.02515, fetched) and **Adaptive Cuckoo Filters** (Mitzenmacher et al., 2017;
  arXiv:1704.06818, fetched). Ribbon fits offline persisted indexes; Adaptive Cuckoo reacts to
  repeated false positives on hot queries and removes them.
- **Zone maps / small materialized aggregates** (Moerkotte, VLDB 1998). Min/max per block.
  *Ymir:* per-entry min/max of `line`, row count, and a `has_test_block` bit let
  `where{line={between=...}}`, `test_block=false`, and `count` answer or skip without rows.
- **Better bitmap performance with Roaring bitmaps** (Chambi, Lemire, Kaser, Godin, SPE 2016;
  arXiv:1402.6407, fetched), **Consistently faster and smaller compressed bitmaps with Roaring**
  (Lemire et al., SPE 2016; arXiv:1603.06549, fetched), and **Roaring Bitmaps: Implementation of
  an Optimized Software Library** (Lemire et al., 2017; arXiv:1709.07821, fetched). *Ymir:* a
  file-id posting set per interned name ("files that define or call X") makes `callers`,
  `refs name=` and semi-joins an intersection of bitmaps; the file id is the fff `FileItem` index.
- **Partitioned Elias-Fano Indexes** (Ottaviano, Venturini, SIGIR 2014). Compressed sorted
  posting lists with fast `next_geq`. *Ymir:* the persisted form of the same postings when
  they move to disk; Roaring stays the in-memory form.
- **The Adaptive Radix Tree: ARTful Indexing for Main-Memory Databases** (Leis, Kemper,
  Neumann, ICDE 2013). *Ymir:* a path trie (prefix = directory) answers `path=` / `dir=` /
  `prefix` predicates and the `ScanCache` "root covers root" test in O(depth) instead of a
  string compare per file; fff already holds the flat `FileItem` list to build it from.
- **A Critical Analysis of Learned Indexes / Benchmarking Learned Indexes** (Marcus et al.,
  VLDB 2020; arXiv:2508.03471 fetched for the 2025 benchmark). Not a fit: ymir keys are
  strings with no useful distribution; noted for completeness.

### Scans and SIMD

- **BitWeaving: Fast Scans for Main Memory Data Processing** (Li, Patel, SIGMOD 2013) and
  **ByteSlice** (Feng, Lo, Kao, Wang, SIGMOD 2015). Bit/byte-sliced columns so one SIMD
  instruction compares many codes. *Ymir:* after dictionary encoding (3.1), enum-like
  columns (`kind`, `test_block`) are a few bits; a byte-sliced side array per entry lets
  `where{kind=...}` run as a `@Vector` compare over the entry.
- **Hyperscan: A Fast Multi-pattern Regex Matcher for Modern CPUs** (Wang et al., NSDI 2019)
  and the Teddy SIMD literal matcher (used by Rust `aho-corasick`/ripgrep). *Ymir:* fff's
  `fff_multi_grep_ex` already gives a single-pass multi-literal search; feed it the literal
  prefixes of a `grep{pattern={...}}` list and of `contains`/`one_of` string predicates as a
  file prefilter before parse.
- **Volnitsky substring search** (used in ClickHouse `LIKE`). A 2-byte hash table of the
  needle for fast single-pattern search in short strings. *Ymir:* `contains`/`icontains`
  over interned values; with the dictionary, test each distinct string once per entry and
  map the result to rows (dictionary-level predicate evaluation, as in Velox and DuckDB).
- **Parsing Gigabytes of JSON per Second** (Langdale, Lemire, VLDB Journal 2019;
  arXiv:1902.08318, fetched) and **A Speculative Parallel DFA Membership Test for Multicore,
  SIMD and Cloud Computing Environments** (arXiv:1210.5093, fetched). Two-stage SIMD structural
  indexing and speculative parallel DFA scanning. *Ymir:* `files{}:parse_files({json=true})`,
  `db{}` JSON columns, and parallel regex prefiltering over large files.
- **FSST: Fast Random Access String Compression** (Boncz, Neumann, Leis, VLDB 2020).
  *Ymir:* compress the per-entry slab (source line text dominates) for a persisted cache;
  in memory, deduplication already removes most of the volume.

### Joins and aggregation

- **Bloom join / predicate transfer** (Mackert, Lohman, VLDB 1986; Yang et al., Predicate
  Transfer, CIDR 2024). *Ymir:* the name filter of the semi-join is a set built from the
  defining query; a Binary Fuse filter of that set replaces the hash set when the set is
  large, and is tested against the per-entry filter (above) to skip whole files.
- **Leapfrog Triejoin: a worst-case optimal join algorithm** (Veldhuizen, 2012;
  arXiv:1210.0481, fetched), **Worst-Case Optimal Radix Triejoin** (arXiv:1912.12747, fetched),
  and **Factorized and Vectorized Execution: Optimizing Analytical and Semantic Queries over
  Relations** (arXiv:2609.09002, fetched). Multi-way joins over sorted/radix tries and
  factorized vectors avoid intermediate Cartesian blowup on many-to-many joins. *Ymir:*
  multi-way ORM joins (`defs` + `imports` + `calls`/`refs`) and chained `:inner_join` pipelines
  keep factorized vectors until final projection/aggregation.
- **Perfect hash aggregation** (DuckDB, Raasveldt and Mühleisen). When the group key is a
  small dictionary, index an array by the code. *Ymir:* group by `kind` or `test_block` in
  `StreamDistinct` needs no hash map.

### Incremental computation

- **Differential Dataflow** (McSherry, Murray, Isaacs, Isard, CIDR 2013) and **DBSP:
  Automatic Incremental View Maintenance for Rich Query Languages** (Budiu et al., VLDB 2023).
  *Ymir:* the fff watcher already reports changed files; keep per-query group states as
  deltas keyed by file (StreamDistinct already counts per file), so that a repeated query
  re-scans only changed files and subtracts/adds their contributions.

### fff tricks (github.com/dmtrKovalenko/fff)

- In-memory `FileItem` index (path, size, mtime, git status, frecency, `is_binary`): use as
  the `files{}` row source and as the `AstCache` stamp source, so a warm `symbols{}` scan
  does no `stat` per file.
- mmap content cache: hash the mmapped content for the `AstCache` key without a read copy.
- Live watcher: invalidate stamp keys on change events (enables section "Incremental").
- `fff_multi_grep_ex` (Aho-Corasick, SIMD prefilter): prefilter files for semi-joins and
  `name=` queries before parse (see Hyperscan above).

## 6. Ranked roadmap

1. `imports` through `AstCache` instead of `dep_graph.execute_json` per call (about 1.5 s
   per call today; out of this lane's file scope).
2. Per-entry name filter (Binary Fuse) plus zone stats: skip entry copies for semi-joins and
   point lookups.
3. Second-chance promotion between generations, and a persisted content-hash cache for a
   warm start.
4. Selection-vector predicate evaluation over cached row slices; dictionary-level
   `contains`/`match` evaluation.
5. Roaring file-id postings per interned name, built from fff `FileItem` ids.
6. Incremental group state driven by the fff watcher (differential dataflow).

## 7. Checks

- `zig build check -Dui=none`: pass.
- `zig build test_server_unit -Dfixtures=false -Dfilter=repo_query`: 83 passed, 1 skipped.
- `zig build test_server_unit -Dfixtures=false -Dfilter=file_query`: 25 passed.
- `zig build test_server_unit -Dfixtures=false -Dfilter=fff`: fails in
  `search/fff_release.zig` ("the marker names the version ..."): the `fake_fff` fixture file
  is not found in this worktree. That test and file are not touched by this change.
- `zig fmt --check` on the changed files; `zig build diff_lint -Dbase=d05351eb3`.
