# Test suite audit (2026-12-07)

Audit of Ymir's test suite against [docs/testing.md](../testing.md) and
[docs/design/test-suite-value.md](test-suite-value.md) on main `a56826394`.

## Measured inventory

| Surface | Count | Scale / notes |
|---|---:|---|
| Zig test blocks (total) | **7,476** | Across 759 of 1,131 `.zig` files (867,006 total lines) |
| Dedicated `*_test.zig` / `server/tests/` | **3,636** (48.6%) | 220 files, 172,686 lines |
| Inline tests inside production `.zig` files | **3,840** (51.4%) | 548 prod files; ~199,365 lines from first `test` to EOF |
| CLI conformance corpus (`server/tests/parity/`) | **327** files | 172 transcripts; runs in ~35–47 s once server builds |
| Script fixtures (`server/tests/script/`) | **18** files | Codemode script fixtures |
| Headless GUI scripts (`ui/gui/testdata/headless/`) | **314** `.txt` | **114 listed in `SKIP`** (97 `product-defect`, 15 `real-resource`, 2 `script-timing`) |

### Anti-bloat signals measured across the Zig suite

- **10 giant production files** carry 560 to 23,520 lines of inline/interleaved tests:
  - `server/src/runner/coordination.zig` (24,767 lines; 179 tests; first `test` at line 1,248)
  - `server/src/runner/process.zig` (18,057 lines; 162 tests; first `test` at line 282)
  - `server/src/harness/files.zig` (10,284 lines; 97 tests; 5,458-line test tail)
  - `server/src/runner/session_catalog.zig` (8,685 lines; 142 tests; 7,223-line test tail)
  - `server/src/workers/scheduler.zig` (6,209 lines; 58 tests; 2,269-line test tail)
  - `server/src/harness/read_defs.zig` (5,078 lines; 53 tests; 2,202-line test tail)
  - `server/src/policy/check.zig` (4,752 lines; 39 tests; 2,498-line test tail)
  - `server/src/agent/guide.zig` (4,639 lines; 70 tests; 4,066-line test tail)
  - `server/src/workers/query.zig` (3,668 lines; 42 tests; 42 separate 4-line `rules N` blocks)
  - `server/src/policy/gate.zig` (3,612 lines; 43 tests; 1,928-line test tail)
- **373 tests** carry `reference` / `parity` / `odin` in their test name (**3,644** total
  `reference:` markers/comments across the suite).
- **315 tests** are named by slice/wave/ticket IDs (`W1.x`, `S1`–`S4`, `E09`, `b1`–`b4`, `m-NNN`).
- **274 tests** touch prompt/description/SPEC/copy wording, backed by **119**
  `@embedFile("testdata/...")` golden embeds.
- **937** `std.mem.find(...) == null` assertions and **103** test names about removed/legacy/omitted
  items (mix of legitimate live-path redaction/role checks and tautological absence tombstones).
- **855** tiny test blocks (≤ 10 lines) that are strong candidates for table-driven folding.
- **35** test-only seams in production files (**15** `builtin.is_test` sites + **20** `*_for_test`
  sites).

---

## Verdict 1: Keep (high-signal backbone)

Keep these categories intact — they protect silent failure modes and give the highest signal per
second:

1. **Security, policy, sandbox, trust, and redaction (~1,281 tests):**
   `server/src/policy/{check,gate,policy_test}.zig`, `server/src/sandbox/`, `server/src/host/host_test.zig`
   (workspace trust expiry, wire limits), `server/src/harness/procs_test.zig` (secret redaction in
   spill tails, process-group kill on timeout/cancel), `server/src/runner/process.zig` policy dispatch,
   `server/src/runner/session_catalog.zig` hard-lock and MCP/plugin policy enforcement.
2. **Durable storage, migrations, and workflow recovery:**
   `server/src/store/` (SQLite WAL, schema migrations, private permissions),
   `server/src/workflow/workflow_test.zig` (journal replay, crash recovery, idempotent child start,
   concurrent WAL write lock, role gates), `server/src/runner/commitments_test.zig`.
3. **Wire framing, provider normalization, and plugin fail-closed boundaries:**
   `server/src/providers/` stream chunking and error handling, `server/src/wire/`,
   `server/src/plugin/` (C ABI + Lua VM sandbox + fail-closed custom wire), `shared/safe_root.zig`,
   `shared/Version.zig`.
4. **Core runtime behavior:**
   `server/src/harness/harness_test.zig` (edit/read/grep/find real edge cases),
   `server/src/codemode/{codemode_test,helpers_test}.zig` (VM semantics, helper behavior, outcome
   stops), `server/src/agent/agent_test.zig` (retry, folding, turn ownership), `server/src/lsp/lsp_test.zig`
   (protocol lifecycle), `server/src/scout/scout_test.zig` (non-duplicate query semantics).
5. **CLI conformance corpus (`server/tests/parity/`) and `doc_check`:**
   172 CLI transcripts (~35–47 s runtime) and `doc_check` (15 s, including `primitives.zon`
   validation and live C plugin compile/check).
6. **Core UI layout, state, and interaction invariants:**
   `ui/app/pages/chat/timeline/timeline_view_test.zig` (incremental layout cache correctness),
   `ui/app/pages/chat/composer/composer_test.zig` (editing, mentions, wrapping), `ui/ymui/` layout/wrap/scroll math,
   `ui/tui/oneshot_test.zig` (cost cap, invocation trust).

---

## Verdict 2: Cut / prune (brittle copy pins, tombstones, dead skips, port duplicates)

These tests create maintenance churn whenever wording or surfaces evolve, or sit dead in `SKIP`,
without protecting real runtime behavior:

### 2.1 Full byte-for-byte prompt & description copy pins + zero-oracle formula pins
- **`server/src/agent/prompt.zig:692-753`:**
  - Lines 692–710: 5 full byte-for-byte `testdata/system_*.txt` pins (`main`, `supervisor`,
    `worker`, `reviewer`, `oracle`).
  - Lines 712–724: redundant substring checks on `PROMPT_MAIN` / `PROMPT_ORCHESTRATOR` plus
    tautological absence of vanished wording (`"supervisor"`, `"If no supervisor is available"`).
  - Lines 726–745: zero-oracle formula echo (`PROMPT_HEAD ++ "\n" ++ OUTCOME_TPL ++ PROMPT_WORKER ++ "\n\n" ++ PROMPT_STYLE`)
    recomputing the production concatenation from the same constants.
  - Lines 747–753: 5-line switch pin of `Role.form()`.
  - **Action:** delete the 5 `testdata/system_*.txt` byte pins and the constant-echo/tautological
    tests. Keep 2–3 structural workflow tests (untrusted-tree notice, outcome piece toggles, scratch
    rule only for spawned roles).
- **`server/src/codemode/description.zig:453-564`:**
  - 7 `testdata/description_*.txt` byte pins (`main`, `supervisor`, `worker`, `oracle`, etc.) plus
    redundant single-sentence pins (`"plus is only for numbers"`, `"exact clauses and order"`,
    `"Alias: start{" == null`).
  - **Action:** delete the `testdata/description_*.txt` byte pins and single-sentence/vanished-alias
    pins. Keep 2–3 structural tests proving role-gated sections (main/orchestrator get delegation
    guidance; worker gets report helper and no delegation; oracle gets neither; tools-only omits
    direct clauses) plus `codemode_text_golden_test.zig:882` (published example chains actually run).

### 2.2 Tautological absence tombstones for retired verbs and copy
- **`server/src/workers/tools_test.zig:274, 654, 666, 837, 877`:** separate tests verifying exact
  removal text for long-retired verbs (`worker_start{}`, `start{}`, `consult{}`) and retired
  reference control keys.
  - **Action:** once SURFACE S5–S8 settles, replace per-verb tombstones with 1–2 live boundary tests:
    (a) calling an unknown global in codemode fails pre-run without starting a child, and (b)
    unknown/strict fields on active coordination calls (`subagent.*`, `agent.*`, `workflow.*`)
    fail closed with the valid field list.
- **Audit the 103 removed/legacy-named tests and 937 `std.mem.find(...) == null` lines:**
  - **Keep** live-path absence checks (secret redaction in spill files, denied paths omitted from
    search/scout, worker role denied delegation tools, hidden/test files excluded by scout).
  - **Cut** tombstones checking that deleted prose, renamed roles (`"supervisor"`), or retired
    aliases (`"Alias: start{"`, `"worker_start"`) no longer appear in static strings.

### 2.3 Duplicate reference-port parity tests (373 tests)
- Per user decision `port-parity-checks-end.md`, the Zig suite is now the baseline.
- Top concentrations: `server/src/runner/session_catalog.zig` (53),
  `server/src/runner/coordination.zig` (45), `server/src/scout/scout_test.zig` (35),
  `server/src/agent/agent_test.zig` (11), `server/src/scout/query.zig` (11),
  `server/src/harness/files.zig` (10), `server/src/scout/reference_scan_test.zig` (7).
- **Action:** keep unique behavioral regressions (strip obsolete `reference:` naming when touched),
  and delete parity-mirror tests whose exact invariant is already tested by the module's primary
  unit/integration tests.

### 2.4 Permanently skipped headless GUI scripts (114 of 314 scripts in `SKIP`)
- `ui/gui/testdata/headless/SKIP` currently skips **114** scripts: **97** `product-defect`, **15**
  `real-resource`, **2** `script-timing`.
- **Action:** do not park broken or obsolete scripts in `SKIP` indefinitely. Triage the 97
  `product-defect` scripts into:
  - **Delete** scripts testing retired pre-redesign UI flows or duplicated by faster `ui/app/` unit
    tests;
  - **Fix & unskip** only genuine user-critical GUI regressions (tracking each under an open lane).

---

## Verdict 3: Consolidate / speed up (same coverage, less bloat & wall time)

### 3.1 Extract inline tests out of giant production files (3,840 inline tests)
- 51.4% of all tests live inside production `.zig` files (~199k lines of test tails).
- Start with the worst offenders where tests dwarf or interleave with production logic:
  1. `server/src/runner/coordination.zig` (24,767 lines → split tests to `coordination_test.zig`)
  2. `server/src/runner/process.zig` (18,057 lines → split tests to `process_test.zig`)
  3. `server/src/runner/session_catalog.zig` (8,685 lines → `session_catalog_test.zig`)
  4. `server/src/harness/files.zig` (10,284 lines → `files_test.zig`)
  5. `server/src/agent/guide.zig` (4,639 lines → `guide_test.zig`)
- Also remove interleaved `test` blocks from the middle of production code (`coordination.zig:1248`,
  `process.zig:282`) so production files read top-to-bottom cleanly.

### 3.2 Fold repetitive micro-tests into table-driven capability tests (855 tests ≤ 10 lines)
- `server/src/workers/query.zig:3109+`: **42** separate 4-line `query map: rules 1..42` test blocks
  → fold into 2–3 table-driven tests (`filter/order/limit rules`, `joins/relations`, `errors`).
- `server/src/plugin/custom_wire_test.zig`: **38** tiny Lua/native tests → table-driven matrix over
  `[_]Runtime{ .lua, .native }`.
- `ui/app/tests/screens_test.zig:66-98`: **8** separate 4-line wide/narrow × cells/pixels sidebar tests →
  1 table-driven test.
- `ui/app/pages/chat/timeline/timeline_find_test.zig` (**23** tiny tests), `ui/app/layouts/overlays/popup_test.zig` (**19** tiny tests),
  `ui/tui/cells_test.zig` (**15** tiny tests) → group by capability in table-driven cases.

### 3.3 Collapse slice/ticket-numbered tests into capability tests (315 tests)
- `server/src/workflow/workflow_test.zig` (50 `W1.1..W3.x` tests),
  `server/src/lsp/lsp_test.zig` (28), `server/src/runner/coordination.zig` (28),
  `server/src/lessons/store.zig` (24): rename/organize by capability (lifecycle, replay, locking,
  policy) and combine overlapping fixture setups so future changes extend an existing case instead
  of spawning `W4.1`.

### 3.4 Trim combinatorial slow loops (biggest gate wall-time wins)
Measured in `docs/design/test-suite-value.md` + confirmed in this audit:
1. **`ui/gui/tab_paint_test.zig:1022` (124.3 s):** runs 2 densities × 3 entry paths × 5 widths = 30
   full offscreen SDL renderer starts. **Fix:** reuse one offscreen renderer across widths, or test
   2 representative widths × 1 density for wrap + 1 density-scale check (~10 s, saves ~110 s).
2. **`ui/app/pages/chat/timeline/timeline_view_test.zig:80` (20.6 s):** lays out `ROWS_BIG` (20,000 rows) in Debug.
   **Fix:** prove O(visible) incremental layout with 1,500–2,000 rows in Debug; keep 20,000-row
   scale measurements in ReleaseFast benches.
3. **`server/src/providers/golden.zig:410` (19.1 s):** splits streams at *every* byte offset.
   **Fix:** test critical structural boundaries (UTF-8 multibyte, CRLF split, SSE `\n\n` boundary,
   JSON escape/chunk boundary, 1-byte chunks on a compact fixture) instead of every offset of every
   large transcript.
4. **`server/src/runner/session_catalog.zig:4797` (11.0 s):** 200 two-thread start races.
   **Fix:** 20 synchronized barrier races give higher contention in ~1 s.
5. **`ui/tui/input_test.zig:200` (4.4 s):** replays *every cut* of 5,000-byte sequences.
   **Fix:** test boundary cuts (0, 1, CSI prefix, limit-1, limit, limit+1, end).

---

## Verdict 4: Remove invasive test-only seams in production (35 sites)

### True invasive seams (remove / refactor)
1. **`ui/app/pages/chat/composer/mention.zig:1604-1610, 1679-1682, 1836-1839`:** `pub fn reset_inline_scan_stats()`,
   `pub fn inline_scan_stats()`, and `if (builtin.is_test) test_inline_scan_stats...` inside hot
   production scan loops. **Fix:** remove the global test counters; test observable scan results or
   pass an explicit counter only if production telemetry uses it.
2. **`server/src/runner/backend_driver.zig:683`:** `pub fn start_mcp_for_test(...)` called from
   `server/src/runner/process.zig:16912`. **Fix:** remove the `_for_test` wrapper and exercise the
   normal lifecycle seam or keep the helper inside the test file.
3. **`server/src/host/host.zig:244`:** `disk_free_bytes: ?u64 = if (builtin.is_test) DISK_FREE_TEST_BYTES else null`
   in production options struct. **Fix:** default to `null` in prod and pass `DISK_FREE_TEST_BYTES`
   explicitly in test fixtures.
4. **`server/src/process/child.zig:500` (`run_for_test`) & `server/src/process/command_line.zig:65`
   (`split_for_test`):** private test-only wrappers sitting in production files; move to `*_test.zig`
   when extracting tests.

### Defense-in-depth `builtin.is_test` kill-switches (refactor to explicit boundaries over time)
- `server/src/runner/claude_login.zig:339, 406` (blocks keychain/CLI runs in tests + `test_refused_*` counters)
- `server/src/runner/codex_login.zig:423` (blocks CLI runs in tests)
- `server/src/runner/provider_check.zig:233` (blocks CLI probe in tests)
- `server/src/runner/process.zig:1815, 2955, 2979` (disables live HTTP transport & default catalogs dir in tests)
- `ui/app/pages/source_control/GitHubSource.zig:386` (blocks live `curl` in tests)

These protect against accidental live network/keychain side effects in tests, so do **not** drop
the safety guard blindly — replace each with an injected offline/null transport or runner seam at
construction (making the offline contract explicit in production config rather than implicit via
`builtin.is_test`).

---

## Recommended execution order (incremental, low-risk lanes)

Execute as small, independent cleanup lanes after SURFACE S5–S8 and the `workers → subagent`
rename settle:

1. **Wave 1 (Fastest ROI, lowest risk — ~150 s gate savings + zero copy churn):**
   - Prune `prompt.zig` and `description.zig` byte-for-byte copy pins & zero-oracle formula tests;
     remove their `testdata/system_*.txt` and `testdata/description_*.txt` fixtures.
   - Trim the 5 combinatorial slow loops (`tab_paint_test.zig`, `timeline_view_test.zig`,
     `providers/golden.zig`, `session_catalog.zig`, `input_test.zig`).
2. **Wave 2 (Production hygiene — invasive seams + `diff_lint` guard):**
   - Remove the 4 true invasive prod seams (`mention.zig` scan stats, `backend_driver.zig`
     `start_mcp_for_test`, `host.zig` `disk_free_bytes` default, private `*_for_test` helpers).
   - Add `review`-level rules in `tools/diff_lint.zig` for `builtin.is_test` and `*_for_test` in
     non-test files, plus a file-size warning when adding tests inline to prod files > 2,000 lines.
3. **Wave 3 (De-bloat giant prod files + fold micro-tests):**
   - Extract inline tests from `coordination.zig`, `process.zig`, `session_catalog.zig`,
     `files.zig`, and `guide.zig` into sibling `*_test.zig` files.
   - Fold `query.zig` (42 → 3), `custom_wire_test.zig` (38 → table), and `screens_test.zig`
     micro-tests; prune verified duplicate `reference:` parity tests.
4. **Wave 4 (Headless `SKIP` zero-out):**
   - Triage the 97 `product-defect` entries in `ui/gui/testdata/headless/SKIP`: delete obsolete
     scripts and unskip/fix real regressions alongside the UI queue.
