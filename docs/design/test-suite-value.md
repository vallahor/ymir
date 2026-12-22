# Buy back test time without losing the tests that find wrong behavior

**Recommendation (main `272666f3`, 4 Dec 2026):** select *binaries* before compiling at handoff;
keep one full gate after integration. In the gate, split the long server run, not the server
compile. Buy down GUI process starts before cutting GUI coverage. Keep the Lua corpus: a cold
server build, not 172 assertions, is the expensive part. Do not count a deleted skip as time saved.

## What the gate paid for

Sources: `.ymir/local/runs/gate-909c6eb4/{env.txt,summary.txt,*.log}` in the main checkout;
Zig 0.17.1, `-j2`, macOS, isolated clone. Wall below is from log file times (`stat -f '%B %m'`),
not CPU time. `test.log:18-689` is the rounded build-step summary. No build for this analysis.

| Gate step | Measured wall | Signal bought |
|---|---:|---|
| Fetch + fmt | ~5 s | Reproducible inputs; style. Keep. |
| `test -Dgui` | 1,398 s (23:18) | 6,434 pass / 6,451, 17 skips. Includes linking, fixtures, native libraries and UI. |
| `conformance` | 1,083 s (18:03) | 172/172 CLI transcripts, with the ReleaseSafe server. Not a reference-binary comparison. |
| `doc_check` | 15 s | Public examples, schema/docs and native plugin build/use. Cheap external consumer. Keep. |
| `headless -Dgui` | 1,207 s (20:07) | Installed GUI + server + checker build, then isolated GUI scripts, four at once except `SERIAL`. 144 pass, 1 fail, 154 skip. No compile/run breakdown in this log. |
| **Total** | **~3,709 s (61:49)** | `headless` exit 1; this is not a green baseline. |

Headless had **299**, not 296, discovered scripts (`git ls-tree -r 909c6eb4` under headless,
`.txt` except `lib/`; also 144+1+154). The first skip lines of `headless.log` are cut off. Use
the footer and versioned files, not a count of visible `skip` lines. In `gate-ecc2bd55`, the test
step passed 6,440/6,457, still 17 skips; server run still 15 min; tab paint 4 min instead of 2.
The partial summary already records `doc_check exit 1`; do not infer the failed assertion or a
final gate time from it.

### Which binaries? Compile and run are different bills

37 emitted test binaries in the GUI gate, not 6,451 compilations. Below: test root, cases,
compile / run elapsed **per build step** in `909c6eb4`. `build.zig:266-270,435-486,592-597,
691-792,957-960,1080-1170,1222-1233,1491-1499,1559-1571` give the dependency order.

| Root (names in build order inside grouped rows) | Cases | Compile / run |
|---|---:|---|
| server/src/root | 4,121 | 1 min / 15 min; test compile 3 GB peak; also builds Debug server exe (1 min, 2 GB) and fake children/plugins |
| shared/safe_root, Version | 15, 10 | 3 s / .76 s; 1 s / .19 s |
| tools/gate: common, conformance, doc_check, smoke, headless_check, gate, preview | 1,2,0,3,5,6,0 | Compile 2,1,4,12,4,3,3 s respectively; each runs in .19–.29 s |
| tools: plugin_check, gui_pacing_probe, gui_scroll_probe, p0_driver, gui_idle, bench_arm, net_measure, codemode_bench, hostlink_probe, net_ab_bench, backend_conformance | 1,0,1,2,2,2,2,2,4,6,6 | Compile 2,2,1,2,3,2,3,2,2,3,2 s; each runs in .18–.27 s. These are driver unit tests, not live benchmarks. |
| ui/ymui, ui/client, ui/app (roots) | 622,43,1,254 | 11 s / 7 s; 5 s / 6 s; 53 s / 1 min |
| server/tests/gui_state, ui/gui/state_store, ui/gui/root | 5,38,150 | 4 s / .26 s; 14 s / .59 s; 11 s / 3 s |
| shared/io_threaded; GUI TerminalRuntime, HostConnection, skill_install | 1 skip,2,6,9 | 2 s / .18 s; 10 s / .45 s; 9 s / 3 s; 8 s / 1 s |
| GUI checks_io, rebuild_job, composer_drop_test, tab_paint_test | 2,1,1,10 | 3 s / .27 s; 2 s / .31 s; 16 s / .41 s; 18 s / 2 min |
| ui/tui/root, tools/release/main | 105,11 | 15 s / 40 s; 4 s / .22 s |

Sum of reported test compiles ≈302 s; runs ≈1,147 s. **Do not subtract either from wall to get
the other.** The DAG overlaps jobs and also builds dependencies. SQLite, grammars, SDL, fonts,
translated headers, the Debug server, etc. show reused edges within the build. Root imports
(server/test/conformance; UI app/client and their fixture variants) recur in separate links;
sharing a module declaration is not a shared compiled Zig test binary. `-Dfilter` at line 23
is a repeatable *name substring* passed to `addTest`, not a path or a prune of `test_step`.
A different filter can require another compile; even zero-test roots can compile and start.
`cache_oracle` is a separate target, not this gate's 2 min.

Debug buys fast compile and diagnostic checks. Don't change the whole suite to ReleaseSafe on
the strength of a CPU-heavy draw or parse benchmark. `build.zig:272-289` deliberately builds a
safe optimized server so the >4 billion-step pattern case finishes. Compare *clean compile + run*
and warm-only wall, same counts, before choosing another mode for a root. No such A/B here.
The global Zig cache already survives worktrees; local caches, installed artifacts, package trees
and fixture paths do not. Per brief: minutes and 2–4 GB per Debug lane; merge 3–15 min. These
are operating ranges, not a measured saving for an individual change.

### Inside the server root and the goldens

TS = `.ymir/local/runs/yw_ac9c8bf1f3ea8ea3/`. `server-bin-before.log` enumerates 4,121
names. `test-times-main.log` times named tests via the runner protocol, apart from compile. It
covers **6,514**, not the same gate revision (TS fork `c1ae18dc`, including now-retired tool
roots). Server tests alone 623.1 s, app 73.0, ymui 5.9, TUI 42.5, tab paint 185.2; all 942.0 s.
Only the top 60 names were retained. Below are **lower bounds**, from summing those rows by
namespace, not estimates that allocate the 15 min by number of tests. Counts include root tests.

| Area | Cases / timed seconds at least | What to pay for |
|---|---:|---|
| agent / runner | 449 / 19.5; 794 / 52.1 | Retry, turn ownership, policy dispatch, final provider request bytes. Keep production entry and refusal paths. |
| codemode / harness | 451 / 6.0; 421 / 151.2 | VM results and visible tool text, file/process caps, cleanup. Runner's text goldens are charged to runner, not here. |
| net-run / model-run workers | 59 / 2.3; 338 / 16.9 | Durable transitions, terminal status and no effects on refused restore/cleanup. Keep real git/ref and storage cases. |
| providers / plugin | 115 / 19.1; 222 / 3.5 | Stream chunk boundaries, errors, hook limits and ABI. Byte splits are a good pure exhaustive test, not 1 process per split. |
| host / other server namespaces | 94 / 10.9; remainder unallocated | Real socket lifecycle matters at host; don't price SQLite, LSP, policy, sandbox etc. as zero for missing the list. |
| goldens (included above, not a root) | ≥19.1 s provider splits; ≥6.8 s codemode text; pixel/record cost mixed into GUI/app | Keep exact strings/data and representation-specific assertions. Per-golden total unavailable. |

TS already owns `eda0cba0` (test_times), `c6151312` (nine missing-path fixtures get their own
`.git`; ~85 s → 0.6 s for that group), `1c93b436` (start conformance-server compile beside tests).
Whole server binary before/after: **1,024 → 883 s**, both 4,105 pass, 16 skip. TS conformance:
**505 → 53 s**; the actual corpus ran in **35 / 47 s**, with the safe compile 7 min / cached.
This is a *step* saving, not 18 min or a demonstrated 452 s off the gate. TS test + conformance
samples were 1,144+505 s (`test-main.start/end`) vs 1,755+53 s (`test-overlap.log`); load and
cache state differ. Re-measure **both** steps on one host; don't budget this saving twice.

## Slowest 50 individual Zig tests

Measured in TS `test-times-main.log:2-51`, pre-fixture fix. Together **499.8 s (53% of 942 s)**;
not 499.8 s of serial gate wall. Each locator is the Zig test declaration at `272666f3` (use its
name in the TS log across revisions). Last column identifies the work in the fixture/body, not a
profiler attribution. Scripts in conformance/headless have no per-case clocks in the gate logs.

| Rank | Seconds | Test declaration (`path:line`) | Work in this test |
|---:|---:|---|---|
| 1 | 124.33 | `ui/gui/tab_paint_test.zig:1022` — composer paint: a narrower window rewraps the text with a cite chip in the first frame | 2 densities × 3 entry paths × 5 widths: 30 offscreen renderer starts, first-frame pixels |
| 2 | 61.62 | `server/src/harness/harness_test.zig:3143` — harness: a missing read shows the path relative in each read mode | missing-path candidate search in each read mode escaped fixture checkout (TS fixed) |
| 3 | 20.57 | `ui/app/pages/chat/timeline/timeline_view_test.zig:80` — timeline_view: a frame at ROWS_BIG rows lays out the changed rows and draws the rows in view | load and lay out 20,000 rows, test changed/visible rows across frames |
| 4 | 19.13 | `server/src/providers/golden.zig:410` — providers golden 3: a split at every offset and CRLF lines give the same events | replay stream at every split and CRLF variant |
| 5 | 14.67 | `ui/gui/tab_paint_test.zig:385` — palette paint: search opens under the tabs and close and session rows receive input | open offscreen palette, settle frames, feed clicks and inspect paint |
| 6 | 14.54 | `ui/gui/tab_paint_test.zig:588` — tab paint: a theme with tab_outline draws a notebook outline of one physical pixel | render notebook outline at physical pixel scale |
| 7 | 14.01 | `ui/gui/tab_paint_test.zig:448` — palette paint: Skills action and submenu center their ink at both densities | render and inspect glyph ink at both densities |
| 8 | 11.21 | `server/src/agent/tree_print.zig:493` — tree print: a git of the print that runs past the git run time limit gives the same print | deliberately slow git child reaches real deadline |
| 9 | 10.98 | `server/src/runner/session_catalog.zig:4797` — spec tests: a tests{} and a bash call on another thread race the start 200 times | 200 two-thread races between tool starts |
| 10 | 10.83 | `server/src/workers/pin.zig:345` — workers pin: on another volume the pin is a copy (RAM disk) | mount/test cross-volume pin on a RAM disk |
| 11 | 10.00 | `ui/app/services/link_test.zig:604` — worker objective: session/read display title wins over the session name and plan step | fake host socket, client connect/accept/read, session title update |
| 12 | 9.04 | `server/src/harness/harness_test.zig:3220` — harness: path guesses do not replace a piece path or name a refused candidate | missing/refused candidate path search (fixture boundary) |
| 13 | 8.78 | `ui/gui/tab_paint_test.zig:668` — tab paint: Main and a wire worker select, hover, pin and close | offscreen frames for selection, hover, pin and close |
| 14 | 8.44 | `server/src/runner/codemode_text_golden_test.zig:675` — codemode check E27-E29: unanswered LSP files do not pass the check | start fake LSPs that exit early/late and report missing answers |
| 15 | 7.59 | `server/src/runner/codemode_text_golden_test.zig:871` — codemode description examples: each published chain runs on the real tools | start actual tool fixtures for each published chain |
| 16 | 7.55 | `server/src/syntax/install_tools.zig:420` — syntax install tools: live sandbox: zig cc builds the grammar in the writable folder and cannot write outside it | compile a grammar with zig cc in a live sandbox |
| 17 | 6.82 | `server/src/runner/codemode_text_golden_test.zig:1362` — codemode text golden: each case gives the recorded provider text and is_error | run fixture corpus through catalog and compare provider text and error flag |
| 18 | 6.39 | `server/src/harness/procs_test.zig:840` — harness procs: split streams past HEAD_MAX are cut; the spill file holds stdout, [stderr], stderr | real shell emits 60,000 lines across pipes and spill file |
| 19 | 6.16 | `ui/tui/oneshot_test.zig:710` — one-shot invocation trust: cold and warm print load instructions only with the flag | multiple cold/warm one-shot processes, fake provider, trust flag |
| 20 | 6.04 | `server/src/codemode/codemode_test.zig:247` — codemode parity replay: read all large files | make million-line UTF-8 file and >8 MiB fixture; exercise real reads |
| 21 | 5.84 | `server/src/harness/files.zig:4319` — reference search: scope and failure contract | file search fixture, scopes and missing-path fallback |
| 22 | 5.55 | `server/src/host/host_test.zig:5944` — host workers: a list over the message limit keeps the link and answers with what fits | large real host reply, truncate to wire limit over a live link |
| 23 | 5.53 | `server/src/harness/harness_test.zig:2787` — harness: a path inside the root shows relative, a path outside stays absolute | relative/absolute path lookup across fixture boundary |
| 24 | 5.50 | `server/src/harness/procs_test.zig:430` — harness procs: a writer that left the session retires its pooled shell | real pooled shell and detached writer retirement |
| 25 | 5.35 | `server/src/host/host_test.zig:2248` — workspace trust: a granted session ends with its creating connection; a reopen is untrusted | connection teardown/reopen and grant expiry over host socket |
| 26 | 5.00 | `server/src/runner/chatgpt_login.zig:658` — chatgpt login: a held env lock gives its timeout text | wait for held env lock until its real timeout |
| 27 | 4.74 | `server/src/harness/procs_test.zig:741` — harness procs: a split command's spill file masks stderr's secrets, its last bytes too | large split streams; spill and redact secret tails |
| 28 | 4.73 | `server/src/harness/harness_test.zig:3075` — harness: a missing path names the nearest folder and its close names | missing-path nearest-folder walk (TS) |
| 29 | 4.51 | `server/src/harness/harness_test.zig:952` — harness bash: the 65th live group reports why its service ended | fill 64 live groups then start a 65th |
| 30 | 4.50 | `server/src/harness/harness_test.zig:2521` — harness: grep and find keep a spaced scope; a missing root or a file stays an error | multiple real grep/find operations and missing-root fallback |
| 31 | 4.36 | `ui/tui/input_test.zig:200` — a sequence over the limits is dropped and the input goes on | feed long input whole and replay *every cut* of 5,000-byte sequences |
| 32 | 4.34 | `server/src/harness/harness_test.zig:727` — harness bash: a timeout ends with the stack of the stuck process, read before the kill | hang a child, wait for timeout and capture stack before kill |
| 33 | 4.08 | `server/src/harness/procs_test.zig:1393` — harness procs: a time limit and a cancel end the command's whole group, an orphan too | real timeout/cancel with orphan and process-group cleanup |
| 34 | 3.96 | `server/src/harness/procs_test.zig:453` — harness procs: a timeout or a cancel kills a writer that left the session | timeout/cancel detached writer, check it no longer writes |
| 35 | 3.96 | `server/src/runner/process.zig:12896` — runner process: a computed inline-code call is refused at dispatch and starts nothing | exercise computed dispatch refusals in a runner rig, verify no marker created |
| 36 | 3.83 | `server/src/harness/harness_test.zig:1341` — harness bash: the facts line in each presentation, the stop texts and an empty command | real shell runs across presentations, cancellation and empty-command cases |
| 37 | 3.75 | `server/src/harness/files.zig:6987` — harness files: refused directory entries consume the visit budget | create and walk refused entries at the file-visit budget |
| 38 | 3.62 | `server/src/harness/files.zig:6972` — harness files: find lists admitted files at the visit limit | populate WALK_FILES_MAX + 1 entries (50,001 actual files) |
| 39 | 3.61 | `server/src/runner/session_catalog.zig:8116` — ledger Lua owner: ask answers before and after the script deadline | ask/answer across real script deadlines |
| 40 | 3.60 | `ui/gui/tab_paint_test.zig:1088` — composer paint: a composition on the chip line wraps again and keeps the chip | offscreen composition/chip frames and rewrap |
| 41 | 3.59 | `server/src/plugin/lua_plugin.zig:705` — lua plugin: a provider request hook maps a request body of 16 MiB | allocate/map 16 MiB request through Lua |
| 42 | 3.46 | `server/src/workers/prep.zig:1544` — workers retained restore: exact early refusals preserve source | git worktree/source fixture and multiple restore refusals |
| 43 | 3.23 | `ui/tui/oneshot_test.zig:357` — oneshot: json writes one result object; stream-json writes each event of the session, then the result | one-shot client processes for JSON and stream JSON |
| 44 | 3.20 | `ui/tui/oneshot_test.zig:414` — oneshot: a turn that fails exits 1 with the provider's error on stderr | one-shot client + failing provider, status and stderr |
| 45 | 3.07 | `server/src/runner/coordination.zig:7900` — workers retained source K: exact receiver refusals for repository, ref and identities | repository/ref/identity refusal matrix in receiver rig |
| 46 | 3.03 | `server/src/harness/harness_test.zig:972` — harness bash: a full shell pool runs a fresh command until EOF | fill the shell pool, overflow to a fresh process, close via EOF |
| 47 | 2.99 | `server/src/agent/agent_test.zig:4513` — agent provider hook: a built body over 32 MiB fails the turn before the hook | build >32 MiB provider body and verify no hook runs |
| 48 | 2.75 | `server/src/agent/agent.zig:5691` — reference: codemode output native recovery and outbound projection | 1,000 long output rows through native tool recovery, success and error paths |
| 49 | 2.73 | `server/src/harness/procs_test.zig:1259` — harness procs: the bounded group table reuses an empty group | real subprocess groups fill then reuse a bounded table slot |
| 50 | 2.72 | `server/src/runner/process.zig:9430` — runner process: guide bytes match the receiver captures | fresh coordination rig for captured model-request goldens |
## Value: where two green checks do, and do not, mean the same thing

* **Keep both layers when they caught different failures.** In `gate-147f99b2/test.log`, app
  `queue controls: a queued prompt with images only draws chips and no bubble` failed the
  `duplicate_ids == 0` assertion. Runner `workers retained source K: confirm save, source and
  owner before any removal` failed exact `saved.cleanup_why`. A screenshot cannot prove refusal
  before removal; a runner result cannot prove unique UI IDs. Keep both at their current boundary.
* **Keep real regressions, even if consistently green now.** `b4aa5851` added “required model
  credits end a Claude worker without retry”; `edc64bf1` added “Claude subscription backs off
  after WriteFailed”; `32914a57` tested a runner acquiring a subscription slot *added by the CLI*.
  Don't collapse these to a retry-count unit test. `81414c51` changed internal net-helper status tests
  with bounded terminal tokens; `68b9a6ec` exercised the inbox example with failed handoff facts.
  A net status renderer test cannot substitute for the handler persisting the right token.
* **Keep the exact final output; merge setup, not contracts.** Parser/VM table tests locate a
  bad branch. `runner/codemode_text_golden_test.zig` exercises the native tools and snapshots
  provider-visible text and `is_error`; model-request goldens cover what is actually sent.
  Neither `vm_golden.jsonl` nor a headless tool row asserts all three. Preserve each input,
  expected byte and refusal/no-effect check. The port decision ended the *external comparison*,
  not the contract (`AGENTS.md`, `port-parity-checks-end.md`; tools already removed `a5a0a216`).
* **Move repetitive text checks down, but keep an input-to-draw journey.** `ymir_tool_rows.txt`
  mixes event translation and toggle interaction with exact verbs, icons and hidden raw JSON.
  Factor the label variants into one driven app-frame table; retain a real streamed event, click,
  icon/text and disclosure assertion in headless. `ui/app/testdata/*_{pixels,cells}.txt` record
  app frames; they don't assert SDL rasterization. Keep density, clipping, hit target and resize
  in the renderer. Keep `md_mermaid`: `gate-909c6eb4/headless.log` first failed line 9, missing
  `=Prompt typed`; `ecc2bd55` waited for the diagram rather than its Source button. Replacing
  this with a pure string test would miss the frame ordering that failed in parallel.
* **Do not mock away the fault being tested.** `docs/lessons/test-real-keychain/` records a real
  login renewal from a test despite private HOME; `test-host-live-project/` records a host walking
  up to the real repo. Keep refused read/spawn counts and project-boundary tests. Fake elapsed
  time for timeout *formatting*, not for proving that a real child group/orphan is gone.
* **Low demonstrated value ≠ never failed.** The available gate summaries are snapshots, not a
  failure census. Fix commits show exercised behavior, not failure frequencies. Zero-case tool
  binaries (`doc_check`, `preview`, `gui_pacing_probe`) can do no assertion work; keep the exe
  type checks and the *actual* doc check. Keep live backends/benchmarks, cross-target checks,
  cache oracle and manual visual acceptance opt-in or on owning changes; no saving to claim
  from moving these out of a gate that doesn't run them. Failed/missing-tool skips aren't passes.

## What to do with the 154 headless skips

Account for them by revision before changing a script. `909c6eb4:ui/gui/testdata/headless/SKIP`
contains **148 reasons**. The other **6** are real-host opt-ins. At `272666f3` only **133** reasons
remain. This is not TS's earlier 194-skip baseline. Disjoint groups below; no blanket deletion.
`tools/gate/headless_check.zig:1607-1635` checks SKIP *before* setup: cost is mostly maintenance,
not 154 GUI startups. A named run bypasses SKIP, not a missing mode/fixture.

| Count | Action and membership (script stems) | Criterion |
|---:|---|---|
| 6 | **Keep opt-in**: `real_continue`, `real_new_chat`, `real_open`, `real_plain_folder`, `real_plugins_scope`, `real_prompt`. | Run with `YMIR_HEADLESS_REAL=1`, fake provider, guarded root, on host/launch changes and scheduled integration. Not failed GUI parity. |
| 15 | **Keep out of SKIP**: `a11y_status`, `compact_live_chat`, `find_tool_output`, `qa_dialog_tall`, `qa_steppers`, `rail_long`, `select_bubble_clipped`, `settings_select`, `sidebar_dots`, `sidebar_fold_height`, `terminal_colors`, `thinking`, `vis3_turn`, `vis_delegate_wait`, `worker_plan_task_page`. | Already removed from the list since the gate. No new deletion or speed credit; verify at next full gate. |
| 1 | **Delete `a11y_keys_commits.txt` and its SKIP entry only.** | Entire script is navigating the removed git commit list, including its keyboard assertions. No live pane to exercise; `zig-gui-no-git-jj-views-full-window-settings-main-tab-click-t.md`, precedent `62a981c8`. Keep keyboard tests for live lists. |
| 3 | **Rewrite only the obsolete part**: `dial`, `openai_zai_providers`, `tabs_scroll`. | No Balanced chip, no built-in Codex login on that page, no auto-opened worker tabs. Preserve supported settings/profile, Z.ai form, and wheel/visibility behavior respectively; not whole-file deletes. |
| 7 | **Keep pending product reconciliation**: `pr_detail`, `pr_error`, `pr_none`, `wave1_pr_btns`, `themes_workers`, `worker_shared_diff_source`, `rail`. | PR launcher ruling missing despite existing PR code; theme label and background roster are choices, not test bugs. Reconcile the no-history-rail decision with the active `rail_long` test before retiring `rail`. Don't ship the old UX to clear SKIP. |
| 17 | **Fix driver/host input first**: `real_approval`, `grammars_notice`, `offline_baseline`, `queue_keep`, `spend_alert`, `usage_gpt`, `usage_gpt_error`, `images`, `lua_display`, `native_executed`, `mention_symbols`, `more_profiler`, `themes_targino_source`, `tabs_follow`, `oracle`, `held_continue`, `more_payload`. | Supply the real event shape/fixture or express the same assertion in today's driver. Don't implement a GUI formatter for missing `x-ymir/lua_display`. Unsupported script commands alone don't prove a product bug. |
| 20 | **Fix on fixture-feature lanes**: `breadcrumb`, `human_agent_cards`, `a11y_keys_menus`, `btw_tabs`, `center_tabs`, `panel_keep_worker`, `plan_running`, `plan_tab`, `tabs_order`, `tabs_scroll_reverse`, `worker_chrome_cleanup`, `worker_limits`, `worker_link`, `worker_missing_cards`, `worker_plan_footer`, `worker_plan_popup`, `worker_reference_chips`, `worker_role_metadata`, `worker_waiting_status`, `workers_near`. | Fixture now runs. Check worker/planner data on the wire, then drawing/input. Fix once per shared cause; keep one full integration path and move pure variants to app tests. |
| 8 | **Keep as feature acceptance**, `p246_matrix/{answer,approval,collision,question,ready,rich,stop,worker_plan}`. | Check preconditions of the eight states; share fixture definitions, don't count eight missing first frames as eight distinct regressions. |
| 77 | **Fix with the owning GUI behavior**, all remaining names below. | SKIP is evidence of a missing observation, not proof the reference was right. Run by name, trace the first failed assertion through event → state → frame. Rewrite for an approved UX change; otherwise fix the actual behavior. |

`real_reconnect`, `a11y_keys_tips`, `ask_queue_gap`, `authorized_continuation`, `bash_progress`, `bash_progress_nested`, `btw`, `btw_mode`,
`claim_notices`, `code_blocks`, `code_run`, `complete_reference_chip`, `context_meter_unknown`, `context_reduction_estimates`, `context_tokens`, `ctx_compress`,
`diff_copy`, `diff_files`, `diff_select`, `edit_counts`, `error_line`, `files_view`, `first_run`, `footers`,
`memory_release`, `mention_chips`, `mention_kinds`, `mention_nav`, `mention_paths`, `mic`, `mic_field`, `mic_spacing`,
`microui_planner`, `notice_batch`, `oracle_ends`, `out_links`, `palette_actions`, `plugins_client`, `providers`, `qa2_bg_events`,
`qa2_narrow`, `qa_agent_exit`, `qa_commands`, `queue_images_sessions`, `sandbox_switch`, `script_error`, `select_bubble`, `select_units`,
`settings_plugins`, `sidebar_hide`, `sidebar_menus`, `skills`, `skills_auto`, `steer_images_stop`, `storage_worktrees`, `surfaces`,
`terminal_select`, `tool_output`, `tooltip`, `vis2_agent_signal`, `vis2_worker_result`, `vis_working_holds`, `wave1_files_btns`, `wave2_menus`,
`wave3_end_shortcuts`, `wave3_order`, `worker_assigned_plan`, `worker_detail`, `worker_plan_button`, `worker_plan_history`, `worker_plan_popup_close`, `worker_stats`,
`worker_truthful_progress`, `workers`, `workers_cleanup`, `wrap_lines`, `ymir_worker_model`.
Use `docs/design/gui-gaps-lanes.md` rather than opening duplicate fix lanes. Record owner,
first failed assertion and named reproducer with each outstanding gap; remove SKIP only after
it passes named and in parallel. Keep disabled acceptance inputs outside the *green count*.

## Tiers and a file-to-test rule

| When | Proposed work | Budget / evidence |
|---|---|---|
| Edit | `zig build check` (GUI option for GUI); fmt changed Zig. No executable for a comment or design note. | Warm type check; no timing in the gate log. No test-pass claim. |
| Lane handoff | Check + fmt; run affected roots/cases once with production fixtures. Changed test must run by name, not just compile. | Today minutes + 2–4 GB. Target ≤2 min warm for a narrow UI/utility change; cold server lanes may still take minutes. |
| Merge | Check merged tree with `-Dgui`, fmt, run union of affected tests for merged areas in warm integration checkout. Always recompute impact vs merge base. | Today 3–15 min; aim ≤5 min on small merges. Merge is not held for a full gate. |
| Main gate | All 37 roots as applicable, all corpus cases, doc check and all active headless scenarios. Keep a full named-failure log and `green/<sha>` only on full pass. | 61:49 baseline; optimize *elapsed* time across steps. No smaller mandatory gate until shadow comparisons and user decision. |
| Scheduled/release | Real-host opt-ins, other OS/backend/scale matrix and independent cold build; any deferred long sweep. | Separate from full pass, publish gaps/skips. If some current gate checks move here, define a different fast verdict; don't silently change “green”. |

**Impact selector (proposed, not supported by today's filter).** From `git diff --name-status
<base>...<tip>` take both sides of renames and deleted paths from the base. Map each to owning
root(s), reverse `@import`/`@embedFile` consumers, fixture executables, and cross-boundary checks
below. Select the **union**, not just tests whose English title resembles a directory. Use a
compiled root's test metadata for qualified-name selection; run the whole root if there's no
proven complete submapping. Pass the GUI flag where needed. Log input SHAs, files, reasons,
flags, selected names, actual pass/skip/fail. Unknown/dynamic edge, unmatched expected case,
changed build graph or stale manifest → broaden to full relevant roots; if unknown which, full
suite. A zero-match, cached wrong SHA, or skip for a required dependency is not handoff proof.

| Changed path/example | Run at handoff/merge (in addition to type check) |
|---|---|
| `server/src/providers/{adapter,transport,types}.zig` | Provider stream/golden and agent retry/rotation; workers' terminal-state handling. Shared event schema also fans out to clients. |
| `server/src/runner/process.zig`, `agent/`, `harness/`, `policy/`, `sandbox/` | Changed server tests plus native tool dispatch, receiver-body goldens, no-effect refusal, worker/one-shot trust. For shared admission logic use full server, not a `policy` title search. |
| `server/src/codemode/`, `lua/`, `server/tests/{parity,script}/`, plugin ABI | Registry/VM/golden and runner text projection, Lua plugin tests; named corpus stem for a fixture, full corpus for VM/API/CLI semantics. Headers also select real plugin/doc_check. |
| `server/src/nets/`, `workers/`, `docs/orchestration/examples/` | Net handler and internal codemode helper; run changed example through actual loader, worker retention/receiver coordination if touched. Changes to shared worker status also select GUI worker link/tab. |
| `ui/ymui/` or `ui/app/` | Kit → app frames → GUI/TUI consumers; e.g. queue change selects `queue controls`, queue frame goldens and headless queue journey. Visual geometry → tab paint and relevant visual targets. |
| `ui/gui/headless_agent.zig`, `tools/gate/headless_fixture.zig`, `headless/lib/` | All scripts consuming changed events/builder/include; if dynamic or no index, full headless. Own `.txt` → named script; explicit real mode for `# real`. |
| `shared/{store,sqlite,safe_root,pty}.zig`, `docs/api/schema-v1.json`, wire | Server and client readers + writers; `gui_state`, GUI store, HostConnection, TUI, affected tool/fixture roots and journey. Unknown fan-out → full gate. |
| `tools/gate/*.zig`, `tools/release/`, plain docs | Own driver root and a real invocation of changed behavior; `docs/configuration.md`, plugin examples or schema → doc_check and embedded consumers. Design prose alone → doc/diff check. |
| `build.zig`, `.zon`, compiler, C deps, selector itself | Full discovery, all option-gated roots and full gate. Test driver selection against base and new graph. |

### Conformance policy

`tools/gate/conformance.zig:15-23,54-86,101-136` runs 163 evaluator and 9 script-library `.lua`
files, each in its corpus directory via `ymir-server script FILE BIN`; compares stdout + stderr +
`--exit N` to `.expected`, normalizing CRLF and addresses only. This is the public CLI, not a
second VM unit test. `zig build conformance -- sock spawn` already selects filename substrings
and rejects unmatched filters. Keep the full safe run at every green gate after TS. For handoff
use named cases (`exit_code`, `stdin_env`, etc.) when the input changed; a Debug-server subset
is reasonable if already built, **not** the step-limit stress case. If TS leaves just 35–47 s
of execution, parallel corpus processes can save only seconds; isolate cwd, sockets and files
first. No reason to turn an 18 min *build+run* observation into an 18 min saving by dropping Lua.

## Ranked implementation lanes (after TS; estimates, not promises)

Rank considers frequency and confidence, not just the largest hypothetical minute count. Savings
are per **applicable** gate / lane handoff, relative to the paths above; zero on unaffected runs.
Costs overlap: do not sum compile-seconds or subtract them all from 61:49. Each owner reports
same-input before/after cold and warm wall, RSS/cache, case/skip counts and first failures.

1. **Select roots before compile.** Own `build.zig` and new `tools/test_impact.zig`. Keep
   existing full `test` step, expose stable server/app/ymui/gui/tool roots with only necessary
   fixtures. Root-select first, then use qualified cases or run the already-built whole root;
   avoid a different compile for every substring when the root runs in milliseconds. **Gate: 0;
   narrow lane: estimated 1–4 min**, plus warm merge savings, from excluding unrelated Debug
   binaries (302 s summed compiles in cold gate). Accept on server-only, GUI-only, embedded-doc,
   rename, unknown and shared-wire diffs: every expected name actually ran, unrelated compiles
   absent, no empty match; replay the failures above. Shadow against full gate across a merge batch.
2. **Run one server binary in isolated shards.** Own new `tools/test_shards.zig`; have lane 1
   expose the build hook first. Reuse TS metadata/listen protocol; partition names by measured
   duration. Keep stderr, leaks, crashes and logged errors; no recompiling one root per shard.
   Compare 1 vs 2 concurrent runs at `-j2`; try 4 only in an explicitly budgeted runner slot.
   **Gate: estimate 3–7 min** if server is critical; TS's 9–12 → ~3 min is an ideal four-way
   *run*, not gate wall. **Lane: 0 for a narrow filter, 1–5 min on broad server runs**. Exclude
   fixed ports, mounts, OS locks, mutable cwd and host-wide limits from concurrent groups. Accept
   identical name multiset, no extra skips, same seeded failure reporting, three clean repeated
   parallel runs, guarded private HOME/git roots, no surviving processes; include safe compile
   contention in the wall comparison. Fall back to serial if no net gain inside resource caps.
3. **Pay for a GUI journey once.** Own `tools/gate/headless_check.zig`, active headless scripts
   and corresponding `ui/app/*_test.zig` tables. Log per-case setup/run and cold GUI build time
   first. Factor text-only variants (pilot `ymir_tool_rows`) below the GUI process; keep one
   event-to-draw journey, timing/renderer/clipboard/real-host scenarios and SERIAL constraints.
   **Gate: estimated 1–4 min; GUI lane: 0–30 s**, conditional on replacing 10–30 equivalent
   starts at ~6–8 effective wall seconds/start (1,207 / 145 ≈8.3 s *including compile*; upper
   bound for average, not a script time). No wholesale conversion. Accept a per-assertion matrix
   and red witness for each moved assertion, identical labels/icons/absences, full script set on
   isolated roots; abandon batching if startup isn't on the critical path.
4. **Keep paint coverage, reuse renderer setup.** Own `ui/gui/tab_paint_test.zig`. Factor the
   30 setups in rank 1 by density; fresh app/context and required *first* frame per case. Keep
   old/new size, entry order, physical pixel and density assertions. **Gate: 0–1.8 min; lane:
   ~1–1.8 min if running the matrix**, based on 124 s single test; gate zero if overlapped.
   Accept same 30 inputs at 1×/2×, a stale first-frame wrap still fails, no state leak under
   reversed order; if renderer reset destroys the regression, keep separate cold starts.
5. **Cheap decision clocks; real effects once.** Own `server/src/clock.zig` or existing clock
   module and timeout fixtures in `runner/chatgpt_login.zig`, `agent/tree_print.zig`, `harness/`.
   Inject a test deadline for retry/lock text; merge repeated presentation checks at one clock.
   Keep real cancel/reap, held-lock contention and checkout boundaries, including fixture `.git`
   validation for new host tests. **Gate: 0–60 s; affected lane: 5–60 s** (TS estimate 40–60 s
   serial; ranks 8, 24, 26, 32–34). Accept exact timeout bytes plus real orphan gone before
   cleanup; no shortened flaky sleeps. Do not reimplement TS's nine fixes.
6. **Use stateful build slots, not a shared writable local cache.** Own integration/cache
   tooling and `docs/gate.md`; keep release/clean gate separate. Reuse the existing warm
   integration checkout for queued merges. Trial a single-owner persistent build slot or
   immutable verified seeds for *identical* toolchain, ABI, options, source and fixture inputs;
   resolve embedded absolute paths, reject stale outputs. No concurrent `.zig-cache`/`zig-out`
   across worktrees. **Cold gate: 0; repeat lane: estimated 0–2 min** beyond root selection
   (miss on changed root/path). Accept independent clean build matches seeded run by names and
   outcomes; poisoned/stale seed misses, disk floor 13 GiB and cache cap enforced, eviction only
   of inactive owned entries. Stop if copy + validation costs more than compile.
7. **Keep corpus full; schedule only the cheap subset early.** Own `tools/gate/conformance.zig`,
   coordinate build flags with lane 1 after TS. Measure slow cases, then bounded parallelism
   only for proven independent files; retain serial diagnostics/order and real exit status.
   **Gate: estimated 0–25 s** on the measured 35–47 s corpus after overlap, **lane: 0 by default**;
   a named Debug smoke avoids a safe compile only on lanes that otherwise request conformance.
   Accept identical 172 outputs including step limit, no unmatched filters, identical failure
   diff for a known-bad expected file. No new conformance requirement on unrelated merges.
8. **Retire unsupported acceptance debt.** Own only `a11y_keys_commits.txt` and its SKIP line
   (sequence SKIP edits with GUI integrator). This is the sole proposed whole-test deletion;
   reason and exact path under `ui/gui/testdata/headless/` above. **Gate / lane: ~0 / 0 min.**
   Accept no reachable commit-list view, no caller/fixture requires this script, one fewer
   discovery and skip, **same number of active scenarios**. The other groups have explicit
   dispositions, not authority to retire tests by age. Do not change app behavior here.

**Decisions for the user.** (1) Keep current full-green policy (recommended), or allow a named
fast gate with broader nightly coverage and a separate full-green release tag? Only the latter
could book nearly the entire 20 min headless step on non-UI tips; not a saving in lanes 1–8.
(2) Is a four-process server-test slot acceptable if measured RSS/disk and other lanes' latency
stay within budget? Default to two until measured. (3) Decide the current PR launcher, theme
label and background worker roster contracts; clarify history rail vs active `rail_long`. Pending
those choices keep the inputs, not their reference expectations as requirements. Root selection,
fixture isolation, timing and preserving exact output can proceed without any of these decisions.
