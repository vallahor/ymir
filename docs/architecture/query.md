# query{}: the typed query call

This page is the reference of `query{}` at commit 28b6795a3. It is for contributors and for the model docs. Each
claim names its code as `file:symbol`.

## What query is

`query{}` is one typed call. It takes the arguments `from`, `where`, `select`, `group`, `agg`, `having`, `order`,
`limit`, `offset`, `to`, `paths=qid` and `queries`, and maps them to a native backend
(`server/src/runner/coordination.zig:classify_query`). The backends are:

- fff file search and tree-sitter for the repository entities (`server/src/scout/repo_query.zig:try_fff_prefilter_sources`,
  `server/src/syntax/universal.zig:RepoEntity`);
- file parsers for structured files (`server/src/scout/file_query.zig:FileTable`);
- git for history and the work tree (`server/src/scout/git_query.zig:GitTable`);
- the import and call graph (`server/src/scout/dep_graph.zig:GraphTable`);
- the harness observability data: logs, processes, diagnostics (`server/src/runner/obs_query.zig:ObsTable`);
- the ymir store, as typed entities (`server/src/runner/query_sql.zig:YmirEntity`).

The closed set of backends is `server/src/runner/query_session.zig:VirtualBackend` (`sql`, `repo`, `file`, `graph`,
`git`, `obs`). The model never writes an SQL string and no SQLite virtual table exists. The store backend builds its
statement from the typed entity map (`server/src/subagent/query.zig:entities`); `db=` reads another ymir database
through the same typed arguments (`server/src/runner/query_sql.zig:run_generic_db`).

The text result is TOON with the named conventions of `server/src/harness/model_text.zig`. The data result has
`rows`, `count`, `more`, `text`, and when they apply `qid`, `issues`, `partial` and `truncated` (`contract("query")`).

Routing order (`server/src/runner/coordination.zig:classify_query`):

1. `queries` goes to the batch router (`server/src/runner/coordination.zig:classify_batch`).
2. `db` goes to the store backend.
3. `recall` and `continue` go to the backend that owns the handle.
4. `from` names a table: `server/src/runner/coordination.zig:classify_entity` checks the file tables, the graph tables,
   the git tables, the obs tables and the repository entities, in this order. Then `from` can name a handle. Last, it
   can name a store entity.

Two names exist in two backends:

- `imports` is a graph table. With an AST key (`server/src/runner/coordination.zig:has_ast_dispatch_key`) it is the
  repository entity.
- `branches` is a git table and a store entity. The git check comes first, so `from="branches"` reads git branches.

## Sources

The default columns are the columns that a row shows when `select` is absent. A `where`, `group` or `order` clause can
name them.

### Repository entities (RepoEntity)

Code: `server/src/syntax/universal.zig:RepoEntity`, columns in `server/src/scout/repo_query.zig:entity_columns`.

| from | default columns |
| --- | --- |
| `files` | path, lang, bytes, lines, ext, frecency |
| `symbols` | path, line, end_line, name, kind, enclosing, signature, text |
| `calls` | path, line, callee, enclosing, text |
| `strings` | path, line, value, enclosing, text |
| `comments` | path, line, text, enclosing, kind |
| `imports` | path, line, target, alias, text |
| `refs` | path, line, name, enclosing, kind, text |
| `headings` | path, line, level, text, parent |
| `code_blocks` | path, line, end_line, lang, text, heading |
| `links` | path, line, text, target, heading |
| `pairs` | path, line, key, key_path, value, kind |
| `ast` | path, line, end_line, node_kind, enclosing, text |

On `ast`, `where={kind=...}` reads as `node_kind` (`server/src/scout/repo_query.zig:validate_entity_fields`).

### Structured files (FileTable)

Code: `server/src/scout/file_query.zig:FileTable`, columns in `server/src/scout/file_query.zig:default_columns_for`.

| from | default columns |
| --- | --- |
| `json` | path, key, type, value, depth |
| `jsonl` | path, line, key, fields, raw |
| `sections` | path, line, end_line, level, heading, frontmatter_key, snippet |
| `zon` | path, line, key, value, type |
| `toml` | path, line, section, key, value, type |
| `csv` | path, line, raw (and the header columns of the file) |
| `env` | path, line, key, masked_value, is_set |

`env` never shows a raw value: `masked_value` holds the masked text.

### Graph tables (GraphTable)

Code: `server/src/scout/dep_graph.zig:GraphTable`, columns in `server/src/scout/dep_graph.zig:execute`.

| from | default columns |
| --- | --- |
| `imports` | path, line, target, kind, resolved_path |
| `callers` | path, line, enclosing, callee, snippet |

`callers` takes `callee=` as a filter.

### Git tables (GitTable)

Code: `server/src/scout/git_query.zig:GitTable`, columns in the `*_COLS` constants of the same file. The arguments
`rev`, `range`, `base`, `staged`, `path`, `paths`, `symbol`, `from_line`, `to_line` and `window` are in
`server/src/scout/git_query.zig:QueryRequest`.

`commits` reads the newest `window` commits: 50, or 200 when the query has a `where` and no `window`; 200 is the
maximum. When the history has older commits, the summary line names the window:
`summary: 0 commits rows in the newest 200 commits (older commits not read; window=200 is the maximum)`.

| from | default columns | code |
| --- | --- | --- |
| `commits` | hash, short_hash, author, email, date, subject, files_count, insertions, deletions | `server/src/scout/git_query.zig:COMMITS_COLS` |
| `diff` | path, status, add, del, old_path | `server/src/scout/git_query.zig:DIFF_COLS` |
| `hunks` | path, old_start, old_lines, new_start, new_lines, header, snippet | `server/src/scout/git_query.zig:HUNKS_COLS` |
| `blame` | path, line, hash, short_hash, author, date, text | `server/src/scout/git_query.zig:BLAME_COLS` |
| `status` | path, index_status, worktree_status, code, staged, untracked | `server/src/scout/git_query.zig:STATUS_COLS` |
| `branches` | name, current, hash, short_hash, upstream, subject | `server/src/scout/git_query.zig:BRANCHES_COLS` |
| `git_coupled` | file_a, file_b, co_changes, commits_a, commits_b, coupling | `server/src/scout/git_query.zig:COUPLED_COLS` |
| `git_churn` | path, commits, add, del, churn, last_commit_at | `server/src/scout/git_query.zig:CHURN_COLS` |
| `symbol_history` | hash, short_hash, author, date, subject, path, snippet | `server/src/scout/git_query.zig:SYMBOL_HISTORY_COLS` |

`blame` and `symbol_history` need `path`; `symbol_history` also needs `symbol`.

### Observability tables (ObsTable)

Code: `server/src/runner/obs_query.zig:ObsTable`.

| from | default columns | code |
| --- | --- | --- |
| `logs` | path, line, level, ts, msg, norm_msg, raw (and logger, code on the lines that name them) | `server/src/runner/obs_query.zig:LOG_DEFAULT_COLS`, `server/src/runner/obs_query.zig:LOG_OPTIONAL_COLS` |
| `procs` | pid, ppid, pgid, state, name, cmd, job, owned | `server/src/runner/obs_query.zig:PROC_DEFAULT_COLS` |
| `diagnostics` | source, path, line, col, severity, code, message | `server/src/runner/obs_query.zig:DIAG_DEFAULT_COLS` |

`procs` lists the processes of the harness, not every process of the OS.

### Store entities (YmirEntity)

Code: `server/src/runner/query_sql.zig:YmirEntity`; the shown columns are the `shown` lists of
`server/src/subagent/query.zig:entities`.

| from | default columns |
| --- | --- |
| `runs` | id, name, state, plan, step, created |
| `events` | seq, at, run, kind, text |
| `mail` | id, at, sender, recipient, text |
| `messages` | n, at, role, tool, model |
| `settings`, `session_settings`, `kv` | key, value |
| `lessons` | id, topic, title |
| `plans` | id, title, state |
| `steps` | plan, n, title, state, who |
| `criteria` | plan, n, k, text, pass |
| `entries` | id, plan, n, kind, author |
| `decisions` | id, plan, n, what, author |
| `plan_runs` | plan, step, run, role, state |
| `plan_sessions` | plan, session, role |
| `reports` | run, at, status, summary |
| `checks` | run, at, kind, ok, exit |
| `projects` | id, root, name, sessions, locked |
| `sessions` | id, title, project, status, updated, locked |
| `branches` (with `db=` only, see above) | run, branch, ahead, disposition, verdict |
| `reviews` | id, lane, reviewer, verdict, text, at |
| `created` | run, kind, path, created_at, removed_at |
| `backlog`, `requests` | id, kind, state, run, text, decision, updated |
| `commitments` | id, kind, state_tag, source_tag, run, text, updated |
| `commitment_parts` | commitment, kind, state_tag, run, commit, updated |
| `strategies` | kind, strategy, runs, passed, false_passes, false_pass_rate, median_turns, mean_turns, median_wall_ms, mean_wall_ms, median_stall_ms, mean_stall_ms, tokens, cost, ready_for_comparison |

## Arguments and operators

**where.** `where` is a table of columns. A plain value is equality: `where={ext="zig"}`. A table value names
operators: `where={name={icontains="send"}}`. The keys `any` and `not` combine conditions
(`server/src/scout/repo_query.zig:WhereLogic`). Each backend has its closed set of operators:

| backend | operators | code |
| --- | --- | --- |
| repository | eq, ne, gt, lt, ge, le, like, in, one_of, any_of, not_in, null, contains, icontains, prefix, starts_with, suffix, ends_with, between, any, not | `server/src/scout/repo_query.zig:WhereOp` |
| file, graph, git, obs | eq, ne, in, one_of, any_of, not_in, contains, icontains, starts_with, ends_with, gt, gte, lt, lte | `server/src/scout/file_query.zig:WhereOp` |
| store | ne, gt, lt, ge, le, like, in, one_of, any_of, not_in, null, contains, icontains, prefix, starts_with, suffix, ends_with, between, any, not | `server/src/runner/query_sql.zig:SqlWhereOp` |

`icontains` is `contains` with ASCII case folded. In the store, `one_of` and `any_of` read as `in`, `starts_with` as
`prefix`, and `ends_with` as `suffix` (`server/src/runner/query_sql.zig:SqlWhereOp`).

**group and agg.** `group` names columns. `agg` names output columns and their operation:
`agg={n={count="*"}}`. The short forms `agg="count"` and `agg={"count(*)"}` also work. The operations:

- repository: count, sum, avg, min, max (`server/src/scout/repo_query.zig:AggOp`);
- file, graph, git, obs: count, sum, min, max (`server/src/scout/file_query.zig:AggOp`);
- store: count, sum, avg, min, max (`server/src/subagent/query.zig:AggFunc`).

`having` filters the groups on the repository and store backends.

**order.** `order` is a column or a list. `-x` and `x desc` sort down; `+x`, `x` and `x asc` sort up
(`server/src/scout/query_next.zig:order_column`). `order` can also name `count` and the `agg` outputs.

**select, limit, offset, format.** `select` picks the columns. `limit` and `offset` page the rows. `format` is one of
table, rows, map, values, grouped, summary (`server/src/scout/repo_query.zig:Format`,
`server/src/subagent/query.zig:Format`).

**partial.** On the store backend, `partial=true` turns an unknown argument into an issue and runs the rest; without
it the call fails (`server/src/runner/query_sql.zig:run_single`).

**Handles: continue, recall, from=qid.** A result that has more rows returns a handle.

- `continue=qid` reads the next page. On the repository backend it reads the rest of the page, then the next files
  (`server/src/scout/repo_query_test.zig` "repo_query: continue drains next_offset before advancing next_file_index without row loss").
- `recall=id` prints a stored result again.
- `from=qid` refines a stored result with new `where`, `select` or `order`.

A store or virtual handle is `q<seq>-<2 characters>` (`server/src/runner/query_session.zig:format_qid`). The session
keeps 64 store handles (`server/src/runner/query_session.zig:QID_CAPACITY`) and 64 virtual handles, the oldest out
first, with at most 256 paths each (`server/src/runner/query_session.zig:VirtualHandleStore`,
`server/src/runner/query_session.zig:HANDLE_PATHS_MAX`). A repository handle is `s<seq>-<2 characters>`
(`server/src/runner/coordination.zig:looks_like_scout_handle`).

**Pipes.** Two forms take the paths of an earlier result (`server/src/runner/coordination.zig:resolve_pipeline`):

- `query{from=r.qid, to="imports"}` (or `pipe=`) runs the table `to` on the paths of `r.qid`.
- `query{from="symbols", paths=r.qid}` (or `path=r.qid`) runs `from` on the paths of `r.qid`.

A handle with no paths gives an empty result. An unknown handle fails and names the handle.

**queries.** `queries={a={...}, b={...}}` runs several queries in one call
(`server/src/runner/coordination.zig:classify_batch`). One batch cannot mix store and repository items. Virtual items
run as their own queries, keyed by name (`server/src/runner/query_dispatch_test.zig` "query dispatch: queries batch runs virtual entries as own queries keyed by name").
A query inside `queries` cannot have its own `queries`.

## Recovery

An error is a prompt: it says what is wrong, and its `Next step:` line is the model's own query with only the wrong
part changed (`server/src/scout/query_next.zig:render_call`, `server/src/scout/query_next.zig:fault_error`).

- **Unknown table.** The error names the close table and the valid tables. The Next step sets `from` (or `to`, `pipe`)
  to the close name (`server/src/runner/coordination.zig:unknown_table_error`,
  `server/src/scout/query_next.zig:unknown_source_error`).
- **Unknown column.** A `where`, `group` or `order` column that the source does not have fails, and the error lists
  the valid columns (`server/src/scout/query_next.zig:find_unknown_column`,
  `server/src/scout/query_next.zig:unknown_column_error`). A close name (1 edit, or 2 edits in a name of 6 bytes or
  more) replaces the column in the Next step; a weaker match removes it
  (`server/src/scout/query_next.zig:close_column`, `server/src/scout/query_next.zig:TWO_EDITS_LEN_MIN`). An unknown
  `select` column stays a note.
- **Unknown operator.** The Next step uses the close operator, or drops the condition
  (`server/src/scout/query_next.zig:fix_operator`).
- **Unknown argument.** The Next step uses the close argument name, or drops it.
- **Aliases.** A clear alias of a column reads as the column, with an issue of kind `column_alias`: on the repository
  entities `size` reads as `bytes` (`server/src/scout/repo_query.zig:COLUMN_ALIASES`,
  `server/src/scout/repo_query.zig:resolve_column_aliases`). The store maps safe names per entity, for example `from`
  to `sender` on `mail` (`server/src/runner/query_sql.zig:map_ymir_alias`).
- **The 0-row column check.** The column check runs before the filter, so a wrong column fails also when the source
  has no rows (`server/src/scout/file_query.zig:run_pipeline`; `server/src/runner/query_dispatch_test.zig` "query: unknown where column on an empty source fails with the column list").
- **Fallback rows.** When an exact repository query finds 0 rows, the result shows near rows as `fallback_rows`;
  `rows` and `count` stay 0 (`server/src/scout/repo_query.zig:encode_outcome_json`). A file with no grammar gets rows
  from the line scanner (`server/src/scout/repo_query.zig:append_fallback_rows`).
- **more and partial.** `more` is true when a next page exists. `partial` is true when the scan missed rows; the
  summary line names the reason (`server/src/scout/repo_query.zig:Partial`): `file_bytes_max`, `walk`,
  `scan_rows_max`, `parses_max` or `deadline`. The file, graph, git and obs tables set `truncated` instead.

**Caps.** The caps are in two `Bounds` types:

- `server/src/scout/query.zig:Bounds` for the repository scan: at most 20,000 entries, 16 MiB of source and 64 parsed
  files per call. A scan stops at 32,768 rows (`server/src/scout/repo_query.zig:SCAN_ROWS_MAX`).
- `server/src/scout/file_query.zig:Bounds` for the file, graph and git tables: at most 256 files, 2 MiB per file,
  16 MiB in total, 10,000 rows, 4,096 folders and `limit` 500. The obs tables read at most 64 files and 1,024 folders
  (`server/src/runner/obs_query.zig:DEFAULT_BOUNDS`). The default row count and the inline byte caps come from the
  context budget of the model.

## Index truth

The index gives the same numbers as the file tools:

- **symbols line is the name line.** `line` is the first line of the definition that holds its name, so an attribute
  or decorator line above it does not count (`server/src/syntax/universal.zig:decl_line`;
  `server/src/scout/repo_query_test.zig` "query: symbols line is the declaration line, after attributes and decorators").
- **files.lines is the read total.** A newline ends a line, and a last line with no newline counts too, as in the
  total of `read{}` (`server/src/scout/repo_query.zig:count_lines`, `server/src/scout/repo_query.zig:measure_file`;
  `server/src/scout/repo_query_test.zig` "query: files lines equals the read total for a file that ends in a newline").
- **read and edit refuse unknown fields.** Other tools drop an unknown field with a note; `read`, `edit` and `plan`
  refuse it and name the valid fields, because a dropped field changes what they do
  (`server/src/codemode/tool_fields.zig:Refuses`).

## How to add a source

1. Write the tests first and see them fail: a table test in the backend test file, a routing test in
   `server/src/runner/query_dispatch_test.zig`, and a test of the unknown-column error on the new table.
2. Add the name to the closed enum of its backend (for example `server/src/runner/obs_query.zig:ObsTable`). Do not
   compare strings inside the server.
3. Route it: `server/src/runner/coordination.zig:classify_entity` for a virtual table. Add the name to
   `server/src/runner/coordination.zig:ALL_UNIFIED_TABLES` so that the did-you-mean finds it.
4. Give it a default column list and pass its rows through `server/src/scout/file_query.zig:run_pipeline`. The
   pipeline gives `where`, `group`, `agg`, `order`, `limit`, the column check and the TOON text.
5. Keep within `Bounds`: set `truncated` (or a `Partial` reason) when a cap stops the read.
6. Update the contract text: the table lists in `server/src/codemode/description.zig:HEAD_FAILURES`,
   `server/src/codemode/help.zig:SIGNATURES`, `server/src/codemode/hint.zig:QUERY_ENTITY_NAMES` and
   `server/src/runner/coordination.zig:unknown_table_error`.
7. Update the goldens that show the contract text
   (`server/src/codemode/testdata/codemode_text/golden.jsonl`) and this page.

## Open items

These items are planned. A lane builds them now; they do not exist at 28b6795a3:

- **S4: relative time.** `where` values such as a time before now on date columns.
- **S5: more files columns.** `kind`, `mtime`, `ignored` and `tree_size` on `files`.
- **S6: pipe keys.** `on=` and `keep=` on a pipe, to name the join column and the kept columns.

Deferred: native process and network listener tables (procs and ports of the OS). Today `procs` lists only the
processes of the harness.
