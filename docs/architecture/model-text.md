# Model text: the result formats a model reads

This page is the reference of every result format that a model reads in ymir. Cite it before you change any output
that a model reads. Each claim names its code as `file:symbol`; the paths start at `server/src/` unless they say
otherwise. The page describes the code at commit fdb41fec9. The numbers come from the model-results study, measured
2026-11 (P859).

## The rule

A tool result that a model reads is **fx2**: TOON 4.4 plus named conventions
(`harness/model_text.zig`, file header). The helpers that write it are in `harness/model_text.zig`: `cell`, `key`,
`raw`, `read`, `grep`, `find`, `ls` and `clean`.

- **TOON 4.4.** The encoder is `lua/toon.zig` ("TOON 4.4 documents from values accepted by the JSON codec"). The
  delimiter is a comma by default (`lua/toon.zig:Delimiter`, `lua/toon.zig:Options`), with an indent of 2. A cell is
  quoted when it is empty, has outer blanks, holds a delimiter, a quote, a bracket or a control byte, starts with
  `-`, or reads as a number, a boolean or null (`harness/model_text.zig:cell`, `harness/model_text.zig:needs_quotes`).
- **Summary first (`sum`).** The first line is `summary: ...`, with the totals of the whole result and its scope.
- **The `shown` line.** The second line is `shown: all`, or `shown: S of T UNIT (...)` when the result is cut. The
  text in the parentheses names the argument that shows more.
- **Groups per path (`group`).** Rows are grouped per file under a quoted path key with the row count:
  `"path"[n]{fields}:`.
- **Same header (`samehdr`).** In a run of groups, only the first header names the fields. The later groups write
  `"path"[n]:` and use the same fields.
- **Raw tail (`rawtail`).** A last field written `name:raw` runs unquoted to the end of its line. Code text uses it,
  so code is never quoted or escaped (`harness/model_text.zig:raw`).
- **Empty columns dropped.** A column that is unknown in every row is left out (`harness/model_text.zig:grep`).
- **Clean bytes.** Program output goes through `harness/model_text.zig:clean`: valid UTF-8, no escape sequences, no
  control characters except tab and newline.

Two exceptions and two related rules:

- **git log is plain TOON:** `commits[N]{hash,subject}:` (`codemode/git_report.zig:render`).
- **Printed Lua values** (`text(v)`, `print`, the returned value) go through `lua/host.zig:show`. A named map holding
  a tool result or multiline string renders as `=== key ===` raw sections (`lua/host.zig:show_sections`), collapsing
  identical multiline sections under one `=== key_a, key_b (identical) ===` header and merging 2–4 overlapping
  same-schema TOON tables (≥50% shared rows in consistent relative order, strict byte savings) into one table with a
  leading `in` column (`=` for all merged tables, key names for exclusive/partial rows; `lua/host.zig:emit_named_sections`,
  `lua/host.zig:show_collapsed_map`). Other plain tables render as TOON 4.4 (`lua/toon.zig:show_value`, wrapping long
  primitive arrays and using optional-field tables for row lists), falling back to compact JSON only for empty objects
  (`{}`). A scalar prints as itself.
- **Codemode scan footer & per-key cuts:** pushed-down lazy queries (`:agg`, `:count`, `:anti_join`, `:semi_join`) append a 1-line `scan: <kind> [path="..."] complete (N files, M rows)` footer (`codemode/codemode.zig:lazy_note_partial`, `report`), and partial/truncated scans scope their `note: partial scan:` / `note: truncated input:` line by kind and path. When a multi-key response exceeds the byte budget, `codemode/trim.zig:cut_sections_fairly` keeps small keys and trailing `scan:`/`note:` footers whole and reports `; cut keys: ... (other keys complete)` in the spill notice (`backend/mcp_server.zig:format_spill_notice`, `codemode/trim.zig:fit_sections`).
- **`{structured=true}` returns data, not text.** "The structured result of a call keeps every field; scripts read
  that, not this text" (`harness/model_text.zig`, file header). A script must read fields, not parse the text.

## The selection rule

Use this rule when you add a kind of result or change a format:

1. **Correct answers first.** Pool the answers over the models. Gaps under about 4 points of the mean (10 points on
   one model) are ties.
2. **Then speed.** Gaps of 20 % or more count.
3. **Then tokens.** Gaps of 3 % or more count.
4. **Then plain TOON before an extension.**
5. **Then the format that most kinds share.**

One family is worth more than the 0-20 % of tokens that a strict mix per kind would save on kinds that total under
2 % of result bytes. fx2 is the only format measured on all 15 kinds. It is never worse than the best beyond noise,
except on git log.

How to change a format:

- Make one change per bench arm, so that the effect of each change is known.
- Change the goldens in the same commit as the renderer
  (`codemode/testdata/codemode_text/golden.jsonl` and the tests of the renderer).
- Record the measurement, with the models, the cases and the tokens.

## Measured effects

Over 15 kinds and 158 results against the old text, fx2 gives a mean of +8.1 points of correct answers and
-21.5 % result tokens. Weighted by real result bytes the token ratio is 0.92: 8 % fewer tokens. Measured 2026-11
(P859).

| kind | old text | fx2 | tokens | share of result bytes |
|---|---|---|---|---|
| grep | 61.7 % | 96.0 % | -30 % | 5.1 % (the highest rate of follow-up reads) |
| read | 92.3 % | 98.7 % | +1 % | 16.5 % |
| errors | 89.3 % | 99.0 % | -17 % | |
| outline | 60.0 % | 97.0 % | -36 % | |
| git log | 96.3 % (918 tokens) | plain TOON 98.2 % (299 tokens) | -67 % | |

Mixed script results are 62.4 % of result bytes. They were not measured as a kind; the gain there is extrapolated.

The check with the renderers in the tools, measured 2026-11 (P859):

| kind | variant | GLM 5.3 flash | Sonnet 5.5 | Opus 5.5 | Claude tokens | GLM tokens |
|---|---|---|---|---|---|---|
| grep | old | 49 % | 66 % | 69 % | 1062 | 684 |
| grep | fx2 | 94 % | 97 % | 97 % | 740 | 468 |
| grep | the renderer in the tool | 83 % | 97 % | 97 % | 740 | 468 |
| read | old | 88 % | 90 % | 98 % | 1211 | 951 |
| read | fx2 | 98 % | 100 % | 100 % | 1228 | 962 |

### The extensions

Effects are the mean points of correct answers over three models, and Claude result tokens. Measured 2026-11 (P859).

| extension | rule | in TOON 4.4 | measured effect |
|---|---|---|---|
| `sum` | the first line is `summary:` with the totals and the scope | yes | +6.4 points, +2 % tokens over 7 kinds. **The largest single effect.** |
| `group` | hits grouped per file under a quoted path, `[n]` per file | yes | grep +9 points, other hit lists +3 to +16, at -2 % to -3 % tokens |
| `shown` | `shown: all` or `shown: S of T UNIT` | yes | not tested by the questions; counts only as token cost |
| `role`, `enclosing` | `role` def/call/ref/comment/string; `enclosing` the innermost definition that holds the line | yes | references +6, grep +3, occurrences +3 |
| `samehdr` | only the first group header names the fields | no | grep -7 % tokens, occurrences -6 % |
| `rawtail` | the last field `name:raw` runs unquoted to the end of the line | no | -0.3 points, -1 % tokens. **Kept** for code text: code is not quoted. |
| `split` | `dirs[D]:` and `files[F]:` inline arrays | yes | ls: equal, -9 % tokens |
| calls table | `calls[T]{n,status,tool,arg}` for errors | yes | +4 points against fx without it; +10 points and -17 % tokens against the old text |
| typed headers | `{line:int,...}` | no | -0.3 points, +4 % tokens. **Rejected.** |
| sparse line numbers | a line number on some read rows only | no | GLM -42 to -47 points on line questions. **Rejected.** |
| no column in grep | grep rows without the byte column | yes | equal or better on all three models, -3.6 % (Claude) and -5.1 % (GLM) tokens. **Adopted.** |

What the models said was missing, over 799 answers: a count or summary line (317), symbol kinds (172), what a
column means (170), truncation or completeness (84), file and folder markers (56), dates or authors in git log
(37), the source line of a diagnostic (18). fx2 answers four of them: `summary`, `role` and `enclosing`, `split`
and `shown`.

## Per kind

Each kind names its renderer, a short example and the shape that a script reads with `{structured=true}`. The
`[ymir guide]` line at the end of a codemode result is left out of the examples.

### Read page

Renderer: `harness/model_text.zig:read`, `read_tagged`, `read_as`, and `read_as_tagged`. Rows are tab-delimited and
every row has its line number plus a 2-char lowercase hex content tag (`<line>#<tag>`, from
`harness/model_text.zig:line_tag`, computed from the full untruncated disk line even when long lines are cut) so
positional `edit{}` calls can anchor line bounds against off-by-1 mistakes. Numbered line modes in
`codemode/unified_read.zig` (`format_numbered_range`, `run_tail`, `run_match`) emit `{line}#{tag}\t{text}` with the
same tag; `whole=true`, `json`, `jsonl`, and `outline` stay untagged. No line shown gives `lines: none of T`.

```text
path: src/a.go
lines: 1-16 of 16
text[16	]{line	text:raw}:
  1#a3	package a
```

Structured: `{path, first, last, total, next, lines}` (`codemode/codemode.zig:read_result_to_lua`). `lines` is a
list of strings; the line number of `lines[i]` is `first + i - 1`. `next` is absent at the end of the file. The
contract is `codemode/help.zig:RETURNS` ("read", mode `lines`). Golden cases: `read_page`, `read_range`.

### Outline and definitions

Renderer: `harness/read_defs.zig:write_outline`, with the header of a long file from
`harness/read_defs.zig:long_outline`; folders from `harness/read_defs.zig:write_folder_outline`.

```text
summary: 12 definitions in src/a.zig (240 lines, zig)
shown: all
symbols[12]{lines,kind,name}:
  10-24,function,parse
```

A file over the page limit starts with
`[P is N KB, L lines: its outline; full=true reads it all, symbols=[...] the definitions, offset/limit a range]`.

Structured: `{path, items}`. An item has `name, kind, first, last` and can have `line, label, signature, parent,
depth, path, text` (`codemode/help.zig:RETURNS`, mode `definitions`). Outline items have no `path`.
A definition body (`read{symbol=}`, `grep{body=true}`) is the line `Name · path:A-B · N lines`, then one row per line
as `{line:>6}#{tag}\t{text}`, with the tag of a read page (`harness/read_defs.zig:write_body_line`).

### grep

Renderer: `harness/model_text.zig:grep`, with `harness/model_text.zig:Hit` (`path, line, text, role, enclosing,
col, tag`). The line cell is `<line>#<tag>` with the content tag of a read page (from the whole line, also when the
text is cut), so a positional `edit{}` can anchor on a hit. The rows have no column: the structured items keep it.
Only the bench's control arm shows it (`YMIR_GREP_COL=1`). The context form (`context=N` in
`codemode/unified_grep.zig:format_context_text`) emits `  {line}#{tag}-{text}` for context lines and
`  {line}#{tag}:{text}` for match lines, hashing the full untruncated line before clipping.

```text
summary: 7 occurrences of model_text.key in 7 files
shown: all
"server/src/codemode/test_report.zig"[1]{line,role,enclosing,text:raw}:
  1058#4e,test,failures_text,try model_text.key(w, path);
"server/src/harness/files.zig"[1]:
  3892#1f,ref,where_hint,try model_text.key(w, path);
```

Structured: `{items, truncated, total?, paths?, note?}`. An item has `path, line, text` and can have `col, symbol,
kind, last, def, before, after` (`codemode/help.zig:RETURNS`, mode `lines`). With `body=true` the items are
definitions (mode `bodies`).

### find and ls

Renderers: `harness/model_text.zig:find` and `harness/model_text.zig:ls`. `harness/model_text.zig:list_line` reads
one line of this text back into paths.

```text
summary: 3 files in 2 folders
"src/"[2]: a.zig,b.zig
"./"[1]: build.zig
```

ls has no summary line, because the array counts say it: `dirs[D]: a,b` (left out when there is none), then
`files[F]: x,y`. An empty folder gives `(empty)`. A cut list adds `shown: S of T entries (limit=T shows all)`.

### query

Renderer: `scout/repo_query.zig:format_rendered_text` (the `summary` and `shown` lines) and
`scout/repo_query.zig:render_toon_table` (rows grouped per path, with `samehdr` and `rawtail`). The rows of the
`files` table and grouped results are not grouped per path. Other sources use `runner/query_sql.zig:render_sql_toon`
and `scout/file_query.zig:render_toon_bounded`. The reference of the sources and the arguments is
[query.md](query.md).

```text
summary: symbols (24 rows, qid=s3-hp, partial=true, partial_reason=parses_max, coverage=mixed fallback_files=2)
shown: 24 of 24+ (next_file=72)
```

The `shown` forms: `none`, `all`, `S of T (limit=L, next=N)`, `S of T+ (next_file=F)` and `S of T (limit=L)`.
When `dep_graph` (`callers` or `imports`) includes rows produced without a Tree-sitter parse, it appends
`fallback: N file(s) used line/text fallback (<reason>)` after the table.

Structured: `{rows, count, more, text}` and can have `qid, issues, partial, truncated, groups, values, map, summary,
results` (`codemode/help.zig:RETURNS`, "query").

### Errors and the failed-run calls table

Renderer: `codemode/failure.zig:render`. It shows at most 16 calls (`codemode/failure.zig:CALLS_SHOWN`), 8 lines
that did not run (`NOT_RUN_SHOWN`) and 4 files (`FILES_SHOWN`).

```text
[tool error: read]
src/missing.go: no such file
summary: call 2 failed (line 2): read src/missing.go; 1 ok; 0 not run
calls[2]{n,status,tool,arg:raw}:
  1,ok,read,src/a.go
  2,failed,read,src/missing.go
```

A script error gives `[script error]`, the position `[string "codemode"]:N: message`, the source line with a caret
and a `hint:` line. A field error names the valid fields and a `Next step:` line. A syntax error gives
`[syntax error: no code ran]`. Golden cases: `syntax_error`, `script_error`, `unknown_global`, `tool_error`,
`tool_error_caught`, `bash_secret`, `big_output`.
When a read-only batch has >= 1 successful sibling read and >= 1 unguarded recoverable read
failure (partial success), the run succeeds (`is_error = false`) with a Line 1 TOON banner:

```text
issues[1]{line,tool,arg,error:raw}:
  1,grep,server/src/main,Error: path not found: server/src/main
```

Failed keys render explicitly as `error: <compact msg>` (never bare `[]`, `""`, or `0`). When 0
reads succeed, the run keeps `[tool error: ...]` (`is_error = true`). Unguarded failed reads
write-taint the run and refuse subsequent mutating calls unless guarded with `try(...)`.

### The trace of effects

Renderer: `codemode/trace.zig`. It writes the calls with an effect, the net change and what was verified. Limits:
`CALLS_SHOWN` 3, `ROWS_SHOWN` 40, `FILES_SHOWN` 8, `NOT_RUN_SHOWN` 8.

```text
trace[1]{line,call,outcome,effect:raw}:
  1,edit src/a.go,ok,src/a.go +1 -1
net: 1 file +1 -1: src/a.go +1 -1
verified: none in this run
```

Statements with an effect that did not run add `not_run[k]{line,code:raw}:` and a `why not run:` line. Golden case:
`expect_fail`.

A script whose calls all passed, changed no file or tree and had no effect gets no trace: the
rows would only restate the script. A check alone that passes has none; its own report says ok.

### Positional edit refusals and resume hints

Renderers: `codemode/codemode.zig:format_tag_mismatch_refusal`,
`codemode/codemode.zig:format_syntax_error_refusal`,
`codemode/unified_edit.zig:format_edit_disk_window`,
`codemode/unified_edit.zig:format_simulated_syntax_error`, and `codemode/resume.zig:stop_text`.

- **Tag mismatch refusal:** prefixes each mismatch with `edit K:` (binding `resume{edit=K}`),
  names the expected `#want` and disk `#actual` tags, nearby matching line if any, whether content
  changed since last read, and `nothing written`. Emits a bounded disk window with fresh `N#tag`
  (`EDIT_RECOVERY_LINES_MAX = 40`, `EDIT_RECOVERY_BYTES_MAX = 4096`; head+tail boundaries when
  larger) without `"re-read with read{"` prose, and records all shown ranges in `ReadHistory`.
  Omits raw-int `Retry: edit{...}` when a kept run (`resume{}`) is active.
- **Syntax error refusal:** prefixes `edit K: positional edit would introduce a syntax error in
  <path> at simulated line L:C (<MISSING "tok" | ERROR>, errors B -> A; nothing written; pass
  force=true if intentional)`. Section 1 prints ~5 simulated lines WITHOUT `#tag` plus a
  column-aligned `^ MISSING "<tok>"` / `^ ERROR` caret (noting disk line shift when earlier edits
  moved lines). Section 2 prints `disk range` or `disk boundaries` with fresh `N#tag` and records
  shown ranges in `ReadHistory`. Omits `Retry:` when `resume{}` is active.
- **Resume stop hint:** emits `return resume{run="rN", edit=K, lines={"a#tag", "b#tag"},
  replace=[=e[<fixed text>]=e]}` (or `return resume{run="rN", lines={a, b},
  replace=[=e[<its fix>]=e]}`) using tagged raw strings `[=e[...]=e]`.
### git

Renderer: `codemode/git_report.zig:render`. The status lines are plain lines; the log is plain TOON.

```text
main @ 1a2b3c4d5
status: 0
shown: 3 newest (log=6 shows more)
commits[3]{hash,subject}:
  1a2b3c4d5,Add the model text reference
diff (uncommitted): 0 files, +0 -0
check: clean
```

Structured report (`git{}`): `{text}` and can have `branch, head, upstream, base, fork, ahead, behind, rev, message,
status, log, diff, check, hunks, blame, show, symbols, audit, history` (`codemode/help.zig:RETURNS`, "git").
Unified command (`git{"status", "-s"}` / `git{args={...}, dir?}`): `{ok, exit, text, stdout, stderr, truncated?}`.
### tests and headless

Renderer: `codemode/test_report.zig:report_text`, through `write_report` and `failures_text`. The first line is the
summary: `ok N tests`, `ok N tests (C cached: ...)`, `FAIL F of T tests`, `FAIL 0 tests ran` or
`FAIL: the tests did not run: ...`. It adds the leaks (`, 0 leaks` when a pass tracks them). Then come the
failures: `name: message` lines for the failures without a file, then rows per file
`{line,test,message,[in],[last_change],code:raw}`. `codemode/test_report.zig:attach_snippets` adds source lines (±8)
around the failing lines.

Structured: the fields `ok, passed, ran, cached, failed, failures, leaks, log`.

### check

Renderer: `checks/report.zig:unit` and `checks/report.zig:write_line`; language servers through
`lsp/client.zig:render_diagnostics`. This kind is not fx2 (see Gaps).

```text
zig: 1 errors, 0 warnings, 0 other (exit 1, 2.3 s)
src/a.zig:12:5: [in function parse] error: expected ';'
```

A clean unit gives `LABEL: no problems (T s)`. Structured: three values `ok, report, items`
(`codemode/helpers.zig:lua_check`). An item has `path, line, severity, message` and can have `col, symbol,
symbol_kind, signature, source` (`codemode/help.zig:RETURNS`, "check").

### Printed values

Renderer: `lua/host.zig:show`, with `lua/toon.zig` for tables and the cut of `lua/host.zig:show_copy`.

```text
nil
42
{"a":1,"b":[2,3],"c":"x"}
[3]{n,name}:
  1,a
  2,"b,c"
  -3,""
[{"name":"a"},{"extra":true,"name":"b"}]
```

The keys are sorted. Objects with different keys stay JSON. A large value is cut with a note:
`… N more items (T in all): print a part or pick fields`, `N more keys (T in all): pick fields`, or a string cut
as `text… (SIZE in all)`. A function prints as `<function>`. Golden cases: `text_values`, `text_toon`,
`text_mixed_array`, `return_only`, `text_and_return`, `text_non_utf8`.

### Workflow completion

Renderer: `workflow/return_format.zig:format_completion`, at most 4 KiB (`workflow/return_format.zig:cap_payload`).

```text
summary: workflow fix (wf-12) done (3/3 phases)
revision: 1a2b3c4d5
phases[3]{n,verb,state,cause,attempt,child}:
  1,plan,done,-,1,-
```

A cut phase list adds `shown: S of T phases (use query{from="runs",where={id="ID"}} for full details)`.
The last 4 `check` steps that failed or were skipped give one line each, after the `revision` line (or after the
`summary` line when there is no revision) and before the phases (`workflow/return_format.zig:write_check_notes`).
The reason is the first line of the check output, at most 240 bytes (`workflow/journal.zig:check_note`):

```text
check step 3 failed (exit 1): src/a.zig:1: error: expected ';'
check step 3 skipped: no project check command configured
```

A failed check with no exit code omits ` (exit N)`.

`workflow.status` of a workflow run adds one line after the head line and before the `event` lines
(`runner/coordination.zig:status_lines_write`). The reason is the error of a failed step, or the line of the last
ended `check` step when it failed or was skipped; with no reason the line ends after the state:

```text
workflow lane: step 4 start done · check step 3 skipped: no project check command configured
```

### Other users of the helpers

These renderers also write fx2 or TOON text:

- `harness/files.zig:where_hint`: the paths of a hint.
- `subagent/handoff.zig`: the qid packet of a handoff, as TOON.
- `scout/render.zig`: scout hits as `"path"[n]{line,text:raw}:` tables.
- `syntax/universal.zig:callee_of`: normalizes chained/fluent call receivers (`a().b().c()`) to
  `.c` (no embedded arguments or newlines) and strips leading `*`/`&` from type-call callees.

## Gaps

The code differs from the rule here. This is a list only; nothing here is fixed.

- **Count grep text.** Calls without an option in `codemode/codemode.zig:has_native_grep_options` go to
  `codemode/unified_grep.zig`. Its hits and file lists use `model_text.zig:grep` and `model_text.zig:find`, but its
  count mode writes `path: N` lines with no `summary` line. A count on the native search route writes the same
  lines (`model_text.zig:grep_counts`). A cut find counts only the folders it shows.
- **Ignored fields.** `grep({regex=true, ...}, {structured=false})` prints
  `(ignored unknown field regex; fields: ...)` before the result, in plain text.
- **No match.** `harness/files.zig:grep` gives `No matches` (`harness/files.zig:NO_MATCHES`) with a hint in plain
  text, not `summary:` and `shown: none`.
- **query symbols & files (updated 2026-12, P1109, 5-model A/B rounds 1-2):** `scout/repo_query.zig:render_toon_table` now omits duplicate `signature` when identical to `text:raw`, omits all-empty `enclosing`, omits default `files` `ext` and all-zero `frecency`, formats default `files` `mtime` as UTC `YYYY-MM-DD HH:MM`, and prints `continue="<qid>"` for pagination; `codemode/codemode.zig:attach_symbol_line_tags` renders `symbols{context=N}` as strict TOON `[total_lines]{hit,line,...}` (`>` hit / `-` context) with preserved indentation.
- **check.** `checks/report.zig:unit`, `checks/report.zig:write_line` and `lsp/client.zig:render_diagnostics` write
  plain lines `path:line:col: [in ...] error: message`, not fx2 rows grouped per path.
- **Trailers.** Read and grep texts in codemode can end with `[in NAME A-B]` lines and a `hint:` line. These are
  outside the fx2 conventions.

## Not proven

- About 70 % of result bytes (mixed script results 62.4 %, run output 7.4 %) were not measured as kinds. The gain
  there is extrapolated.
- The questions are single-turn extraction. Nothing shows fewer follow-up reads, fewer turns or more tasks done. The
  same-task bench with fx2 shipped passes in 148.6 s with 20 model calls, level with the earlier rows.
- Among the top formats most gaps are inside the noise (fx2 against a summary-only variant on grep and occurrences,
  fx2 against plain TOON on about nine kinds).
- git log (3 cases) and check (7 cases) are too small to decide on accuracy.
- No ablation separates the fx2 parts. The jump from the old text to the old text with a summary line suggests that
  the count line carries much of the gain.
- The questions do not test completeness (`shown`) or definition rows (`role`). Those parts count only as token
  cost.
