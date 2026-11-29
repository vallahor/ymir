# Reference optimization inventory at 58617d93

This is a source comparison, not a speed measurement or a behavioral parity pass.
The IDs refer to the two earlier ledgers against 16b9b694. The letters identify the ledger
sections, **not** the current status. Present means the mechanism runs on the stated route,
not that every byte, limit, test or timing matches. Partial names the part still absent.
For a client-only row, the Zig citation identifies the server boundary, not a client port.
MCP and sandbox rows are included for inventory continuity only; no probes or changes there.

R = `src/` in `git -C /Users/vallahor/projects/odin/ymir show a0301b53d:<path>`.
Z = `server/src/` at `58617d93`. Inspect the implementation, not just the test name.
Each row gives the status, the reason on this route, then its two source sites.


**109 mechanisms: 67 present, 17 partial, 14 missing, 11 not applicable.**


## First ledger: earlier gaps

- **G01 — present.** Finished definitions: shared LRU, 256 files / 16 MiB; admitted stamp and
  query generation.
  R: code_tags/defs_cache.odin:39.
  Z: syntax/tree_finder.zig:393-413; harness/defs_cache.zig:8-24.
- **G02 — present.** Script file bytes: leased cache; stamp check, 32 MiB bound and invalidation
  at effects.
  R: harness/file_cache.odin:30-65.
  Z: harness/file_cache.zig:7-38,60-83,109-156; harness/harness.zig:667.
- **G03 — missing.** Fallback grep still calls the matcher on lines. Indexed hits are a separate
  route.
  R: harness/search_walk.odin:573-613.
  Z: harness/files.zig:2365-2372,3505,3596.
- **G04 — missing.** Post-command change detection starts plain status. No private
  untracked-cache index here.
  R: harness/structured.odin:104-175.
  Z: harness/changed_files.zig:166-178.
- **G05 — missing.** Git report builds a serial shell chain: two rev-parses, v1 status, log,
  numstat and check.
  R: git/state.odin:95-121.
  Z: codemode/helpers.zig:6030-6085.
- **G06 — partial.** Four emitted navigation hints; ranged text reads can still compute a fifth
  before the cap.
  R: agent_core/codemode.odin:172-198.
  Z: harness/files.zig:1017,1121-1140; codemode/codemode.zig:2939-2944.
- **G07 — missing.** Scout parses demanded sources inline against one counter. No bounded
  parse-ahead queue.
  R: harness/scout_query_prefetch.odin:13-19.
  Z: scout/query.zig:925-934,1278.
- **G08 — missing.** Scout loads each admitted file during enumeration. No batch of owned read
  results.
  R: harness/scout_query_prefetch.odin:206-245.
  Z: scout/query.zig:849-865,896-917.
- **G09 — missing.** Built-in grep walks candidates on one consumer; no file worker split at 64
  files.
  R: harness/search_walk.odin:484-504.
  Z: harness/files.zig:3505-3596.
- **G10 — partial.** Stream path extracts literal sites up to the effect barrier; ordinary run
  does not prelaunch.
  R: codemode/prefetch.odin:81-116.
  Z: codemode/stream.zig:831-873; codemode/prefetch.zig:32-69; codemode/codemode.zig:660.
- **G11 — partial.** LSP suppresses unchanged queried text. Not a run-end flush for all edited
  documents.
  R: agent_core/codemode.odin:132-164.
  Z: lsp/client.zig:1715-1747.
- **G12 — present.** A session borrows and returns a parser for unrelated runs; kept trees have
  their own arena.
  R: native_eval/ast.odin:27-69.
  Z: codemode/codemode.zig:639-660.
- **G13 — partial.** Live call slots and argument cap; ready result bytes counted but not the
  same start gate.
  R: codemode/codemode.odin:41-46.
  Z: harness/harness.zig:58; codemode/codemode.zig:3185-3209,3237.
- **G14 — present.** Foreground shell pool: six slots, return clean idle shells per profile; no
  reuse on stale env.
  R: harness/pool.odin:27-32.
  Z: harness/procs.zig:126-135,1423-1444,2818-2836.
- **G15 — present.** One bounded resume slot. A read detour keeps it; a later effect drops it.
  R: native_eval/resume.odin:21-42.
  Z: codemode/codemode.zig:621-637,802; codemode/resume.zig:25,132-145.
- **G16 — present.** Request quoting skips plain ASCII in 16-byte groups and handles the
  remaining bytes singly.
  R: byte_scan/byte_scan.odin:32-56.
  Z: wire/codec.zig:181-219.
- **G17 — partial.** Arenas group request allocations, but request reset still frees all
  capacity.
  R: agent_core/agent_core.odin:1316.
  Z: agent/agent.zig:1360,2236,2481-2503.
- **G18 — partial.** Shared pool of 16 idle connections. Pending lookups coalesce; no DNS cache
  on reconnect.
  R: llm/http_lib.odin:64-90.
  Z: providers/transport.zig:9-31,56.
- **G19 — partial.** Secret discovery has an in-process result and background scan; no persisted
  scan restore there.
  R: platform/secrets.odin:233-250.
  Z: platform/secrets.zig:195,298-317.
- **G20 — present.** Anthropic long TTL follows live workers and survives until cold, fold or
  rewind.
  R: agent_core/context.odin:337-368.
  Z: agent/agent.zig:1954-1999,2249; providers/anthropic.zig:197.
- **G21 — present.** Warm-prompt ping uses model prices, cached usage and TTL rather than fixed
  prices.
  R: agent_core/keepwarm.odin:29-34.
  Z: agent/keepwarm.zig:60-101; agent/agent.zig:2451-2456,4228-4262.
- **G22 — present.** Post-edit prediction on its own start thread; bounded edit list, claim or
  discard on use.
  R: agent_core/codemode.odin:1082.
  Z: codemode/agent_tool.zig:446-462; codemode/SpecTests.zig:186-215,249-270.
- **G23 — partial.** Scout rejects an entire miss; on a hit it still splits and searches each
  line.
  R: harness/scout_query_lines.odin:14-31.
  Z: scout/query.zig:1209-1226.
- **G24 — partial.** LSP compares a content hash after loading bytes, not an opened document
  stamp before I/O.
  R: checks/lsp.odin:537-584.
  Z: lsp/client.zig:1483,1715-1732.
- **G25 — partial.** Loader remembers ready and failed slots; no automatic generation refresh at
  that lookup.
  R: code_tags/installed.odin:31-48.
  Z: syntax/installer.zig:39-43,463-487,529-542.
- **G26 — missing.** Agent duplicates each text delta for its event and wakes per delta, not per
  body callback.
  R: agent_core/agent_core.odin:1915-1919.
  Z: agent/agent.zig:4529-4542.
- **G27 — partial.** Job counters fall on consumption, but the arguments and ready result use the
  run arena.
  R: codemode/lua_jobs.odin:19-22.
  Z: codemode/codemode.zig:3195-3209,3220-3238.

## First ledger: earlier implementations

- **P01 — present.** Share compiled grammar queries; each parse gets its own cursor.
  R: code_tags/query_cache.odin:6-25.
  Z: syntax/tree_finder.zig:68-74,103-150.
- **P02 — present.** Read-only shell classification bypasses root lookup and post-command status.
  R: harness/structured.odin:178-184.
  Z: harness/bash.zig:981,1055-1056; harness/changed_files.zig:32-65.
- **P03 — present.** Limit grep definition expansion by shown hits and files.
  R: harness/grep_defs.odin:19-33.
  Z: harness/files.zig:2392-2395,2604-2647.
- **P04 — present.** Ask indexed search for a bounded alternate-case diagnostic before falling
  back to a walk.
  R: harness/search.odin:206-231.
  Z: harness/files.zig:3650-3659,3759-3781; search/backends.zig:53.
- **P05 — present.** Keep the watched fff content index by project across searches.
  R: harness/fff_search.odin:38-61.
  Z: search/backends.zig:464-517.
- **P06 — present.** Enable the fff mmap cache and content prefilter together.
  R: fff/fff.odin:278.
  Z: search/fff.zig:344-347,389-409.
- **P07 — present.** Search only unscanned input for newline; compact consumed prefixes in
  batches.
  R: host/line_buf.odin:17.
  Z: wire/frame.zig:75-100,115-143.
- **P08 — present.** Forward JSON member slices for ordinary requests and replies without
  rebuilding a tree.
  R: host/members.odin:22-56.
  Z: wire/members.zig:30-57,113; host/runners.zig:596-634,738.
- **P09 — present.** Reuse host scratch at message boundaries.
  R: host/host.odin:143.
  Z: host/host.zig:959; host/runners.zig:372,533.
- **P10 — present.** Bound recent snapshot rows and encoded bytes.
  R: host/subscribe.odin:13-18.
  Z: session/session.zig:27-40,502-533.
- **P11 — present.** Project narrow custom rows in the materialized skill-baseline query.
  R: host/snapshot_skills.odin:13-46.
  Z: session/session.zig:643-663.
- **P12 — present.** Pin exact prompt prefix and tool bytes for reuse across requests and
  restarts.
  R: agent_core/prefix_pin.odin:97-113.
  Z: agent/prompt.zig:297; agent/agent.zig:1701-1740.
- **P13 — present.** Retain digests and counters, not a second request body, for prefix
  diagnostics.
  R: agent_core/stats.odin:123-145.
  Z: agent/cache_watch.zig:55-97; agent/agent.zig:2175.
- **P14 — present.** Start eligible work during streamed arguments; settle against final source
  or discard.
  R: agent_core/cm_stream.odin:77-97.
  Z: codemode/stream.zig:831-873; codemode/agent_tool.zig:320-350.
- **P15 — present.** Share cached lines between explore excerpts, uses and test context.
  R: harness/explore.odin:370-390.
  Z: harness/explore.zig:549-578,702-732,782.
- **P16 — present.** Reuse a running language server per server/root, bounded by the session
  slots.
  R: checks/lsp.odin:127-166.
  Z: lsp/client.zig:1331-1407; lsp/servers.zig:48-54.
- **P17 — present.** Skip Scout syntax parse when source bytes cannot hold the requested name.
  R: harness/scout_query.odin:390-396.
  Z: scout/query.zig:1265-1280.
- **P18 — present.** Keep discovered library roots until directory/config stamps change.
  R: library_roots/library_roots.odin:52-54.
  Z: harness/library_roots.zig:349-366,395-422.
- **P19 — present.** Native read and grep row producers feed structured calls without a Lua row
  loop.
  R: native_eval/structured.odin:21-55.
  Z: harness/files.zig:3691-3713; codemode/codemode.zig:3757,4089.
- **P20 — present.** Reuse evaluator-owned JSON conversion buffer; enforce byte and nesting
  limits.
  R: codemode/lua_json.odin:12-29.
  Z: lua/eval.zig:247; lua/json.zig:18-26,213-219.
- **P21 — present.** Keep last payload segment breakdown in its own resettable arena.
  R: agent_core/payload.odin:77-96.
  Z: agent/agent.zig:2265,2481-2503.
- **P22 — present.** Emit strict tool schemas within the eligible count; H18 covers the refusal
  route.
  R: llm/anthropic.odin:42.
  Z: providers/anthropic.zig:18,253-266,431.
- **P23 — present.** Retire idle runners; guarded timer does not reap a runner with outstanding
  work.
  R: host/runner.odin:415-422.
  Z: host/runners.zig:37,1256-1279.
- **P24 — present.** Manage reusable client and runner slots with generation-checked references.
  R: host/host.odin:90-95.
  Z: host/host.zig:8,91,145; host/runners.zig:182-188.
- **P25 — present.** Use WAL and synchronous NORMAL on writable connections.
  R: store/store.odin:72-78.
  Z: store/store.zig:505.
- **P26 — present.** Prepare once in a batch; reset and bind each row, not a universal statement
  cache.
  R: store/query.odin:375-405.
  Z: store/ymir_db.zig:146-153; workers/planner.zig:193-207.
- **P27 — present.** Prepare worker checkout off the scheduler and apply a bounded completion on
  its owner.
  R: worker_host/prep.odin:15-37.
  Z: workers/prep.zig:44,195-245,263-303.
- **P28 — present.** Send deletion candidate checks to a job; recheck on the host when it
  completes.
  R: worker_host/housekeep.odin:501.
  Z: host/workers.zig:387-419,426-455.
- **P29 — present.** Reserve cleanup before off-loop Git work; release reservation on failed
  submission.
  R: worker_host/cleanup_job.odin:50-71.
  Z: workers/cleanup.zig:244-266,312-350,369-387.
- **P30 — present.** Bound Scout recall results and targets; check expiry and evict by rank then
  age.
  R: harness/scout_store.odin:11-22.
  Z: scout/store.zig:20-35,287,498-513.
- **P31 — present.** Append new process output to bounded capture/spill storage, not a full copy
  on every wake.
  R: harness/pool.odin:316-407.
  Z: harness/procs.zig:147-154,423-456.
- **P32 — present.** Memoize project membership of folders while populating search results.
  R: agent_core/search_index.odin:61-65.
  Z: search/sources.zig:145-172.
- **P33 — present.** Index only new immutable entries and changed units using marks and stamps.
  R: agent_core/search_index.odin:89-109.
  Z: search/sources.zig:179-215,269.
- **P34 — present.** Skip lesson imports whose stored stamp and hash still match.
  R: lessons/sync.odin:76-100.
  Z: lessons/store.zig:424-448.
- **P35 — present.** Bulk-owned evaluator run memory can outlive a call when a resume slot takes
  ownership.
  R: native_eval/engine.odin:144-157.
  Z: codemode/codemode.zig:637-645; codemode/resume.zig:132-145.

## First ledger: applicability

- **N01 — not applicable.** A general cross-request SQL statement cache is not in the pin. H10 is
  a specific writer.
  R: store/store.odin:138-169.
  Z: session/session.zig:209-252,643.
- **N02 — not applicable.** Client transcript-list/title cache; server subscription instead reads
  a DB snapshot.
  R: agent/sessions.odin:33-34.
  Z: session/session.zig:396-427.
- **N03 — not applicable.** Client model-picker filter, not a server model-list cache. Boundary:
  wire method registry.
  R: agent/models.odin:99-119.
  Z: wire/methods.zig:61-69.
- **N04 — not applicable.** Client Git badge refresh, not the server's post-command changed-files
  path.
  R: git/worker.odin:13-266.
  Z: harness/changed_files.zig:166-178.
- **N05 — not applicable.** Client PR panel cache, not a session server method. Boundary: wire
  method registry.
  R: github/github.odin:329-373.
  Z: wire/methods.zig:61-69.
- **N06 — not applicable.** Client retains display items; server sends tool item data, not a
  client presentation cache.
  R: api/lua_display.odin:13-21.
  Z: runner/runner.zig:1782-1811.
- **N07 — not applicable.** Historical Lua regex row bridge is not the native engine at the pin;
  Zig caches regexes.
  R: lua_regex/regex.odin:51-77; native_eval/structured.odin:253-264.
  Z: regex/call.zig:189.
- **N08 — not applicable.** Native helpers: no embedded helper prelude to parse and cache.
  R: native_eval/registry.odin:10-24.
  Z: codemode/codemode.zig:643-660.
- **N09 — not applicable.** Both execute parsed source here; no historical VM bytecode cache
  boundary.
  R: native_eval/engine.odin:144-157.
  Z: codemode/codemode.zig:643-660.
- **N10 — not applicable.** Client fuzzy picker scoring, not server candidate ranking.
  R: trigger/rank.odin:21-54.
  Z: search/rank.zig:1-12.

## Second ledger: additional mechanisms

- **H01 — present.** Reuse the initialized MCP client for warm calls; reconnect on session loss.
  R: agent_core/mcp.odin:56-71.
  Z: mcp/client.zig:248-287.
- **H02 — present.** Retain the bounded tool catalog instead of another list RPC per call.
  R: agent_core/mcp.odin:25-28.
  Z: mcp/client.zig:197-224; mcp/tools.zig:54-104,120.
- **H03 — present.** Load rule groups once and keep compiled matching state.
  R: agent_core/rules.odin:44-83.
  Z: agent/rules.zig:124-144,148-184.
- **H04 — missing.** Skill catalog marks entries on; no cached project-fit predicate or shared
  marker walk.
  R: agent_core/skills.odin:164-202.
  Z: runner/skills.zig:73-103.
- **H05 — present.** Retain lesson signatures and citations; invalidate on lesson edits and
  suppress seen hints.
  R: agent_core/lessons.odin:184-201.
  Z: lessons/hints.zig:59-84,95-124.
- **H06 — present.** Check active/pending skill state before reading the body.
  R: agent_core/skill_payload.odin:155-185.
  Z: runner/skill_session.zig:275-304.
- **H07 — partial.** MCP receive caps message count and single-message bytes, not cumulative
  reply bytes.
  R: mcp/protocol.odin:72-88.
  Z: mcp/client.zig:302-328.
- **H08 — present.** Publish a validated plugin registry generation and use it on warm dispatch.
  R: plugin_host/host.odin:161-181.
  Z: plugin/host.zig:683-750,1101-1105.
- **H09 — present.** During reload, skip disabled plugin packages before computing the
  fingerprint.
  R: plugin_host/host.odin:305-323.
  Z: plugin/host.zig:508-542.
- **H10 — present.** Keep last committed sequence. Query the maximum only to recover a
  conflicting insert.
  R: runner/runner.odin:407-425.
  Z: session/session.zig:179,209-215,239-252.
- **H11 — present.** Ephemeral events bypass DB; commit event and item image together, then
  forward encoded bytes.
  R: runner/runner.odin:384-389.
  Z: runner/runner.zig:1488-1510; session/session.zig:219-252.
- **H12 — missing.** Nested tool lookup scans open tools; completion shifts a suffix instead of
  deleting by key.
  R: runner/translate.odin:157-166.
  Z: runner/runner.zig:1815-1855.
- **H13 — present.** Mark the shared system head or the last tool, not a variable session tail.
  R: agent_core/prompt.odin:111-137.
  Z: providers/anthropic.zig:197-200,216-235,275; agent/agent.zig:1686-1697.
- **H14 — partial.** ID index for cleanup, but repeat parent walks for candidates and leftovers.
  R: worker_observe/cleanup_index.odin:41-48.
  Z: workers/housekeeping.zig:277-306,593-621.
- **H15 — present.** Reuse native plugin by ID and fingerprint, including failed validation after
  load.
  R: plugin_host/host.odin:511-543.
  Z: plugin/host.zig:754-792,803-830.
- **H16 — present.** Bound retries; honor retry-after or exponential jitter; gate replay before
  waiting.
  R: agent_core/recover.odin:29-32.
  Z: providers/recover.zig:244-254,283-300; providers/transport.zig:762-795.
- **H17 — present.** Remember the model that refused the Responses cache key and retry without
  the body field.
  R: agent_core/recover.odin:144-157.
  Z: providers/transport.zig:442-472,762-795; providers/responses.zig:64-68.
- **H18 — present.** Remember a model's strict-tool refusal and retry without strict; distinct
  from request cap.
  R: agent_core/recover.odin:160-175.
  Z: providers/recover.zig:153-179; providers/transport.zig:762-795.
- **H19 — present.** Accumulate fragments per open tool and settle arguments before dispatch.
  R: llm/message.odin:343-354.
  Z: providers/stream.zig:109-131; agent/agent.zig:3030-3040.
- **H20 — present.** Custom stream callbacks batch frames at 32 frames or 64 KiB and cap total
  stream bytes.
  R: llm/http_frames.odin:10-13.
  Z: plugin/custom_wire.zig:20-22,276-279,306-333.
- **H21 — missing.** POSIX launch still forks, sets up the child and reads an exec error pipe
  instead of spawnp.
  R: spawn/session_posix.odin:65-109.
  Z: process/child_posix.zig:144-181,242-270,305-332.
- **H22 — present.** Mac guard retains nesting probe state and reuses an installed signed helper.
  R: platform/sandbox_darwin.odin:18-35.
  Z: sandbox/guard.zig:243-269,310-322,345-366.
- **H23 — present.** Defer dirty running-to-running usage saves for two seconds. Transitions,
  failures and pending answers do not wait.
  R: worker_host/scheduler.odin:39,364-397.
  Z: workers/scheduler.zig:147,558-579,745-753.
- **H24 — present.** Disabled guide returns before the initial tree fingerprint; on still takes a
  baseline.
  R: agent_core/guide.odin:230-236.
  Z: agent/guide.zig:226-229,245-250.
- **H25 — present.** Keep a bounded encoded record at nested edit completion for the parent
  result.
  R: agent_core/codemode.odin:327-362.
  Z: codemode/RetainedPatches.zig:106-179,198-210; codemode/codemode.zig:3273,6428.
- **H26 — missing.** Server computes optional highlights on stream throttle and completion; not
  text-only events.
  R: runner/runner.odin:644-658.
  Z: runner/runner.zig:1719-1736,1749-1762.
- **H27 — not applicable.** Layout and tool grouping are client work. The server sends item data,
  not layout.
  R: gui/app_markdown.odin:692-693.
  Z: runner/runner.zig:1726-1746,1792-1811.
- **H28 — partial.** Reuse skill list across prompts but retain superseded catalog memory on
  reload.
  R: agent_core/skills.odin:40-52.
  Z: runner/process.zig:929,3348-3373.
- **H29 — present.** Leave pending skill bodies until a request rewrite is needed; then filter
  marked text.
  R: agent_core/skill_payload.odin:13-20.
  Z: agent/agent.zig:1789-1801,1853-1860; runner/skill_session.zig:666-686.
- **H30 — partial.** Cache file types and recheck capabilities, but first tooling census runs
  during runner wiring.
  R: agent_core/agent_core.odin:1661-1665.
  Z: runner/process.zig:1398-1405; runner/session_catalog.zig:443-465.
- **H31 — missing.** Terminal worker records stay in the actor array; scheduler still scans them.
  R: worker_host/scheduler.odin:363-371.
  Z: workers/actor.zig:300-358,915-929; workers/scheduler.zig:745.
- **H32 — missing.** Copy args into the slot, copy text/details/nav back out, then destroy the
  slot arena.
  R: agent_core/codemode.odin:526-550,593-624.
  Z: harness/harness.zig:598-610,638-658.
- **H33 — partial.** Replace descriptor arena as a unit, not a reserved 128 MiB generation for
  all package data.
  R: plugin_host/host.odin:34-161.
  Z: plugin/registry.zig:60-93; plugin/host.zig:683-750.
- **H34 — present.** Stable fold mark and current message-end mark map to Anthropic blocks.
  R: agent_core/context.odin:264-267.
  Z: agent/agent.zig:1814-1835,1853-1860; providers/anthropic.zig:314-351.
- **H35 — partial.** Deduplicate instruction bodies when emitting; overall digest still frames
  every input.
  R: agent_core/prompt.odin:133-139.
  Z: agent/prompt.zig:183-191,199-210,258-265.
- **H36 — missing.** Copy final text to last_text and message_text before publishing and clearing
  the latter.
  R: runner/runner.odin:671-681.
  Z: runner/runner.zig:2057-2064.
- **H37 — present.** First fff search opens the watched content index; later searches reuse it
  for the root.
  R: harness/fff_search.odin:38-62.
  Z: search/backends.zig:465-517.

## Serial observations from the second ledger

These observations use the earlier S numbers. They cross-reference the mechanisms above;
counting them again would inflate the 109. None measures elapsed time at this pin.

| ID | What remains on the request or tool path |
|---|---|
| S1 | The event writer now caches last_seq; see `session/session.zig:209-252`. |
| S2 | H25 retains encoded patches at edit completion instead of rebuilding them twice. |
| S3 | `agent/agent.zig:3280-3289` masks nested arguments. Keep that protection. |
| S4 | H32 still copies into and out of a slot arena. Measure bytes, not call count alone. |
| S5 | H24 skips the initial fingerprint when the guide is off. |
| S6 | H30 caches the census, but `codemode/tooling.zig:209-219` still waits for Git. |
| S7 | H36 still copies final text; H26 covers the optional final highlight pass. |
| S8 | H26 still highlights accumulated stream text when configured. |
| S9 | H12 still scans the open-tool list and shifts entries on removal. |
| S10 | H23 now coalesces running-worker saves. Status transitions do not wait. |
| S11 | `runner/process.zig:4265-4310` collects instructions; H35 deduplicates output. |
| S12 | `agent/agent.zig:4586-4587` checks arguments. Both servers must validate input. |
| S13 | `agent/agent.zig:1175-1228` saves new transcript rows. Shared work, not a gap. |
| S14 | `agent/agent.zig:1809-1860` builds the request view. Neither arm avoids all copying. |
