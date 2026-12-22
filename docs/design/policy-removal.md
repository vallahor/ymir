# Policy and Sandbox Removal

User decision 2026-12-10 (lesson 374, superseding lesson 363 and `docs/design/access-simple.md`): ymir follows the reference agent. Tools run with full access, with no access checks, no shell access scan, no policy layers, no workspace trust gate, and no OS sandbox.

This document is the full removal plan built from a live inventory of the tree (lesson 357). It covers:

1. Full inventory with exact per-file line counts, callers, build/tool entries, settings, wire methods and fields, CLI flags, docs, tests, fixtures, lessons, and `../ymir-gui` breakage.
2. What stays and why, framed as open questions with recommendations.
3. Every model-visible string that changes, grouped into a separate final bench-arm slice (`old -> new`, lesson 371).
4. Dependency-ordered slices, one lane each, each green alone, with exact check commands and independent review focus (`fable` high).
5. The wire change for `docs/api/schema-v1.json` and `docs/wire.md`.

---

## 1. Full inventory

Numbers below come directly from the repository at `ca129f6d3`. Totals distinguish whole-file deletions from edited caller files.

### 1.1 `server/src/policy/` (19 files, 21,052 lines) and portability files (2 files, 458 lines)

All 21 files delete whole after their callers unhook and three tiny non-policy utilities move out (`rules.zig:glob_match`, shell word-splitting in `shell_tokens.zig` / `bash.zig:basename` / `bash.zig:is_assignment`, and `bash.zig:real_path`).

| File | Lines | Role | Disposition |
|---|---:|---|---|
| `server/src/policy/action.zig` | 181 | Action kinds (`exec`, `file.read`, `file.write`, `git`, `net`, ...) and layers | Delete |
| `server/src/policy/approval.zig` | 2,042 | Worker approval escalation queue (`approval` table in `project.db`), `[ymir approval item]` mail | Delete |
| `server/src/policy/audit.zig` | 614 | `policy_event` audit table writes in `session.db` | Delete |
| `server/src/policy/bash.zig` | 1,813 | Shell command parser, hard locks, `basename`, `is_assignment`, `real_path` | Delete (extract `basename`, `is_assignment`, `real_path`) |
| `server/src/policy/check.zig` | 2,288 | Tool-call-to-action check, `SECRET_FLOOR`, `TOOL_CLASSES` | Delete |
| `server/src/policy/check_test.zig` | 2,652 | Unit tests for `policy/check.zig` | Delete |
| `server/src/policy/gate.zig` | 1,699 | Runtime `PolicyGate`, `ReadRoots`, nested script checks | Delete |
| `server/src/policy/gate_test.zig` | 1,958 | Unit tests for `policy/gate.zig` | Delete |
| `server/src/policy/inline_code.zig` | 1,153 | Inline interpreter one-liner detector and refusal text | Delete |
| `server/src/policy/layers.zig` | 1,241 | Policy layer merge, `Mode` (`read-only`, `ask`, `auto`, `full`), `READ_ONLY_*` lists | Delete |
| `server/src/policy/peer.zig` | 445 | Cross-session / cross-project `cross_read` policy check | Delete |
| `server/src/policy/policy_test.zig` | 1,336 | Policy integration tests | Delete |
| `server/src/policy/prerun.zig` | 1,634 | Pre-run static AST scan of codemode literal tool calls | Delete |
| `server/src/policy/root.zig` | 46 | Module barrel | Delete |
| `server/src/policy/rules.zig` | 481 | Rule matching, `env_file`, `glob_match` | Delete (extract ~45-line `glob_match`) |
| `server/src/policy/section.zig` | 456 | `<security_policy>` prompt block and `[ymir policy]` notices | Delete |
| `server/src/policy/shell_flow.zig` | 371 | Shell control-flow analysis | Delete |
| `server/src/policy/shell_header.zig` | 83 | Shell heredoc / header parsing | Delete |
| `server/src/policy/shell_tokens.zig` | 559 | Shell lexer | Delete (extract ~120-line word splitter for `guide_phase.zig`) |
| `server/src/policy_portability_observe.zig` | 42 | Portability comparison adapter | Delete |
| `server/src/policy_portability_test.zig` | 416 | Standalone portability regression test | Delete |
| **Subtotal** | **21,510** | **21 files** | **Delete all 21** |

Note on circular dependency: `server/src/sandbox/profile.zig` imports `server/src/policy/bash.zig`, while `server/src/policy/{layers,check,gate}.zig` import `server/src/sandbox/{guard,profile,level}.zig`. Both module directories delete together once callers are unhooked.

### 1.2 `server/src/sandbox/` (11 files, 7,691 lines)

All 11 files delete whole after `vault/egress.zig` copies the ~25-line `net.zig:is_internal` private-IP check.

| File | Lines | Role | Disposition |
|---|---:|---|---|
| `server/src/sandbox/admission.zig` | 82 | Reloadable sandbox settings snapshot | Delete |
| `server/src/sandbox/bwrap.zig` | 562 | Linux `bwrap` command builder | Delete |
| `server/src/sandbox/guard.zig` | 1,390 | OS sandbox probe, `Guard`, `SecretGrant`, `HINT`, `ASK_PATH`, switch header | Delete |
| `server/src/sandbox/level.zig` | 263 | Sandbox level enum (`off`, `floor_state`, ..., `locked`) | Delete |
| `server/src/sandbox/macos_test.zig` | 954 | macOS Seatbelt integration tests | Delete |
| `server/src/sandbox/net.zig` | 450 | Network allowlist matching and `is_internal` IP classifier | Delete (move ~25-line `is_internal` to `vault/egress.zig`) |
| `server/src/sandbox/profile.zig` | 1,791 | Writable roots, hidden paths (`Profile.hide`), profile assembly | Delete |
| `server/src/sandbox/proxy.zig` | 1,056 | Local authenticated HTTP/SOCKS allowlist proxy | Delete |
| `server/src/sandbox/relay.zig` | 427 | `ymir-server net-relay` child helper | Delete |
| `server/src/sandbox/root.zig` | 26 | Module barrel | Delete |
| `server/src/sandbox/seatbelt.zig` | 690 | macOS `sandbox-exec` SBPL profile generator | Delete |
| **Subtotal** | **7,691** | **11 files** | **Delete all 11** |

### 1.3 Workspace trust, risk review, question card, backlog, hardening, home secrets, secret masking

| File | Lines | Role | Disposition |
|---|---:|---|---|
| `server/src/settings/trust.zig` | 1,721 | Workspace trust store (`trust.db`), `ProcessRoots`, `Invocation`, CLI runner | Delete |
| `server/src/settings/trust_usage.txt` | 11 | Usage text embedded by `server/src/main.zig` | Delete |
| `server/src/subagent/risk_review.zig` | 1,896 | `review_risky` diff classifier, `HeadReads`, automatic reviewer launch, shared `git()` helper | Delete (extract ~45-line `git()` helper to `server/src/subagent/git_exec.zig`) |
| `server/src/platform/secrets.zig` | 433 | Home dot-file `0o600` secret discovery (`Set`, `private_of`, `Offer`) | Delete (inline 3-line `private(stat)` check in `vault/crypto.zig`) |
| `server/src/platform/harden.zig` | 229 | Startup `RLIMIT_CORE=0`, strip `DYLD_*`/`LD_PRELOAD`/`LD_AUDIT`/`LD_LIBRARY_PATH`, macOS release `PT_DENY_ATTACH` | Open question / recommend Keep (zero friction; see Section 2) |
| `server/src/agent/secret_mask.zig` | 1,543 | Outbound regex/known-secret masking for tool output and spill files (17 importers) | Open question 2 (recommend Keep; see Section 2) |
| `server/src/runner/ask_card.zig` | 1,265 | Two parts: `Card` (`ask_user{}` via `request/dialog`) and `GrantCard` (secret-grant approval via `guard` and `home_secrets`) | Delete `GrantCard` (~180 lines); `Card` is Open question 3 (recommend Keep) |
| `server/src/subagent/backlog.zig` | 1,791 | Project user questions/tasks backlog in `planner.db` (`backlog{}`, `x-ymir/backlog/*`); policy never reads it | Not policy; move docs out of "6. Policy" (separate product decision if cut later) |
| `server/src/platform/write_target.zig` | 1,613 | Policy-bound `BoundMode.required` / `BoundInfo.policy_path` handle + atomic nofollow temp-file write | Strip `BoundMode` and `policy_path`; keep atomic write helper (see Open question 4) |

Note on approvals backlog vs project backlog:
- The **approvals backlog** (worker escalation rows waiting on parent or user approval) lives in `server/src/policy/approval.zig` (`approval` table in `project.db`) and the `approval` tool in `server/src/subagent/tools.zig:337,4394`. Both delete completely.
- `server/src/subagent/backlog.zig` (`planner.db` `backlog` table, `x-ymir/backlog/*`) stores user questions and project tasks across sessions and folds. `docs/how-ymir-works.md:561` states that policy never reads it. It only needs its docs moved out of section 6 when section 6 is deleted.

### 1.4 Per-tool root confinement

| File | Lines | Confinement mechanism | Disposition |
|---|---:|---|---|
| `server/src/codemode/unified_read.zig` | 1,688 | `ReadContext.allowed_roots` (L177), `load_confined_file` (L368-408), `read_file_under_dir` (L421-439), `"Error: path escapes workspace confinement"` (L255) | Remove root fence; allow relative and absolute paths freely |
| `server/src/codemode/unified_grep.zig` | 1,617 | Confined walk (L361-380), `"Error: path escapes workspace root"` (L298) | Remove root fence; allow relative and absolute paths freely |
| `server/src/codemode/unified_edit.zig` | 1,808 | `file_helpers.outside(path)` checks (L995, L1094), `"is outside the project. No file was written."` | Remove for main sessions; Open question 4 for worktree lanes |
| `server/src/codemode/file_helpers.zig` | 694 | `outside(path)` (L604-612) | Remove (or narrow to worktree-lane root check per Q4) |
| `server/src/codemode/capability.zig` | 230 | `SandboxProfile`, `policy_check`, `platform/secrets` checks (`HIDDEN_LINE`, `FLOOR_LINE`, `WRITE_LINE`) | Delete file or shrink to `env_secret` check only |
| `server/src/search/confine.zig` | 467 | Path-text root escape refusal (`parts_of`, `open_file`) + non-blocking regular-file open (`open_regular`) | Drop root-fence usage across callers; keep `open_regular` (no-FIFO / no-device safe open) |
| `server/src/harness/files.zig` | 6,315 | `PolicyGate`, `policy/check.zig`, `rules.env_file`, `BoundMode`, `ReadRoots`, rg/fff exclude-list gate | Remove all policy/confinement checks; keep ignore rules and `open_regular` |
| `server/src/harness/files_test.zig` | 4,730 | Policy/confinement test cases | Delete policy/confinement tests |
| `server/src/harness/library_roots.zig` | 1,451 | External read-only library root whitelist (`roots_file`, `roots.json`), imports `policy/rules.zig:glob_match` and `search/confine.zig` | Rewire `glob_match`; evaluate deleting `library_roots.zig` once reads are unconfined (reads no longer need whitelisted roots) |
| `server/src/harness/read_defs.zig` | 2,951 | Rejects defs folder outside project | Remove root fence |
| `server/src/subagent/start_scout.zig` | 1,595 | `outside_refusal` (L778), `inside` (L824), `outside` (L834) | Remove root fence |
| `server/src/runner/query_session.zig` | 797 | `confined_handle_path` (L387), `confine_checkout_path` `.unconfined` (L430) | Remove `.unconfined` refusals; keep path cleanup |
| `server/src/runner/coordination.zig` | 26,325 | Callers of `.unconfined`, `risk_review`, `policy/*`, `sandbox/*` | Remove `.unconfined` refusal branches and all policy/sandbox/risk wiring |
| `server/src/runner/query_sql.zig` | 3,036 | Callers of `.unconfined` and `policy/peer.zig` | Remove `.unconfined` refusal branches and `peer` policy checks |
| `server/src/runner/symbols.zig` | 1,500 | `search/confine.zig` symlink/root refusal | Drop root fence; keep safe regular-file open |
| `server/src/runner/finds.zig` | 232 | `PolicyGate` check on `x-ymir/fs/exists` | Drop policy check |
| `server/src/runner/obs_query.zig` | 1,699 | `search/confine.zig` root check (plus `secret_mask.zig`) | Drop root fence |
| `server/src/scout/file_query.zig` | 3,171 | `"path escapes repository root"` (L503), `search/confine.zig` | Remove root fence |
| `server/src/scout/repo_query.zig` | 5,242 | `search/confine.zig` root-relative walk | Remove root fence |
| `server/src/scout/tree.zig` | 273 | `ReadScope`, `search/confine.zig` | Remove root fence |
| `server/src/scout/dep_graph.zig` | 525 | `search/confine.zig` containment | Remove root fence |
| `server/src/scout/inventory_server.zig` | 423 | `policy/gate.zig`, `policy/layers.zig` | Remove policy check |
| `server/src/agent/fold_file.zig` | 297 | `policy/gate.zig`, `policy/layers.zig`, `search/confine.zig` | Remove policy check and root fence |
| `server/src/agent/fold_outline.zig` | 682 | `policy/gate.zig`, `policy/layers.zig` | Remove policy check |
| `server/src/agent/fold_regions.zig` | 628 | `policy/gate.zig`, `policy/layers.zig` | Remove policy check |

### 1.5 All caller files outside `policy/`, `sandbox/`, and `trust.zig`

Every server and UI file that imports `policy/*`, `sandbox/*`, `settings/trust.zig`, `platform/secrets.zig`, `subagent/risk_review.zig`, or `platform/write_target.zig`:

| Subsystem | Files (lines) | Imports to remove or rewire |
|---|---:|---|
| **Root & CLI** | `server/src/root.zig` (412), `server/src/main.zig` (253) | `policy/root`, `sandbox/root`, `settings/trust`, `platform/secrets`, `net-relay`, `--trust`, `--trust-save`, `trust_usage.txt` |
| **Agent** | `agent.zig` (7,500), `agent_test.zig` (12,486), `prompt.zig` (1,008), `guide_phase.zig` (1,602), `fold_file.zig` (297), `fold_outline.zig` (682), `fold_regions.zig` (628) | `policy/{gate,section,bash,layers,action,check,shell_tokens}`, `sandbox/guard`, `UNTRUSTED_NOTICE` |
| **Backend** | `backend/child.zig` (2,722), `backend/descriptor.zig` (1,589) | `sandbox/{guard,profile,seatbelt}`, `policy/layers` |
| **Checks** | `checks/Check.zig` (828), `checks/config.zig` (142) | `sandbox/{admission,guard,profile}`, `policy/rules` (rewire `glob_match`), `platform/write_target` |
| **Codemode** | `agent_tool.zig` (1,079), `capability.zig` (230), `catalog.zig` (350), `checks_config.zig` (694), `codemode.zig` (10,201), `codemode_test.zig` (7,589), `description.zig` (729), `file_helpers.zig` (694), `forge_helpers.zig` (2,573), `help.zig` (1,110), `helpers_test.zig` (7,116), `steps_lane.zig` (729), `stream.zig` (1,242), `unified_edit.zig` (1,808), `unified_grep.zig` (1,617), `unified_read.zig` (1,688) | `policy/{prerun,check,gate,layers,audit,bash,rules}`, `sandbox/profile`, `platform/secrets`, `risk_review` (rewire `.git`) |
| **Harness** | `bash.zig` (2,772), `catalog.zig` (448), `files.zig` (6,315), `files_test.zig` (4,730), `harness.zig` (1,040), `harness_test.zig` (4,937), `library_roots.zig` (1,451), `procs.zig` (3,794), `procs_test.zig` (2,142), `read_defs.zig` (2,951) | `sandbox/{guard,profile,proxy,net,admission}`, `policy/{gate,check,layers,rules}`, `platform/secrets`, `write_target` `BoundMode` |
| **Host** | `gui_ops.zig` (734), `host.zig` (2,741), `host_test.zig` (7,033), `peer.zig` (1,444), `project_settings.zig` (302), `runners.zig` (1,792), `serve.zig` (395), `session_read.zig` (691), `subagents.zig` (2,392) | `settings/trust`, `policy/peer`, `subagent/risk_review` (`HeadReads`, `hook`, `step`, `cancel`; rewire `.git`) |
| **LSP** | `lsp/client.zig` (3,744), `lsp/config.zig` (605), `lsp/lsp_test.zig` (2,281), `lsp/servers.zig` (437) | `sandbox/{admission,guard,profile}`, `policy/rules` (rewire `glob_match`) |
| **MCP** | `mcp/cli.zig` (535), `mcp/http.zig` (1,964), `mcp/stdio.zig` (905) | `settings/trust`, `policy/audit`, `sandbox/{guard,profile}` |
| **Platform & Store** | `platform/project.zig` (339), `store/private.zig` (306), `store/store.zig` (952) | `settings/trust`, `Consent.trust` (`trust.db`) |
| **Runner** | `CheckCatalog.zig` (350), `agent.zig` (1,407), `ask_card.zig` (1,265), `backend_driver.zig` (3,503), `claude.zig` (2,038), `claude_catalog.zig` (1,517), `claude_settings.zig` (269), `claude_settings_test.zig` (369), `claude_test.zig` (1,168), `codemode_text_golden_test.zig` (1,482), `coordination.zig` (26,325), `data_calls_test.zig` (1,351), `db_read.zig` (4,106), `finds.zig` (232), `handoff_composition_test.zig` (813), `process.zig` (16,920), `process_test.zig` (1,329), `query_session.zig` (797), `query_sql.zig` (3,036), `red_green_run.zig` (241), `runner.zig` (10,868), `runner_test.zig` (10,549), `session_catalog.zig` (2,082), `session_catalog_test.zig` (6,647), `symbols.zig` (1,500) | Every `policy/*` and `sandbox/*` module, `settings/trust`, `platform/secrets`, `subagent/risk_review`, `/ymir-sandbox`, `/ymir-mode`, `/ymir-trust`, `x-ymir/bypass`, `--invocation-trust-root`, `YMIR_TRUST*`, `YMIR_POLICY_SECTION` |
| **Scout** | `inventory_server.zig` (423), `file_query.zig` (3,171), `repo_query.zig` (5,242), `tree.zig` (273), `dep_graph.zig` (525) | `policy/{gate,layers}`, `search/confine` root fences |
| **Settings** | `table.zig` (786), `layers.zig` (3,001), `files.zig` (1,277) | `policy/layers`, `sandbox/level`, security settings keys, `shared_narrow`, untrusted layer filtering |
| **Subagent** | `link.zig` (525), `query.zig` (5,230), `requests.zig` (1,240), `run.zig` (1,550), `scheduler.zig` (4,212), `start_scout.zig` (1,595), `subagents.zig` (96), `tools.zig` (4,785), `tools_test.zig` (4,719), plus `git_facts.zig` (372), `handoff.zig` (1,771), `housekeeping.zig` (1,629), `lane_report.zig` (702), `named_code.zig` (217), `red_green.zig` (470), `resume_note.zig` (561) | `policy/{peer,approval,layers,root}`, `approval` tool (`tools.zig:337,4394`), `risk_review` (rewire `.git`) |
| **Syntax** | `syntax/install_tools.zig` (523) | `sandbox/{guard,net,profile}` |
| **Vault** | `vault/crypto.zig` (590), `vault/egress.zig` (1,900) | `platform/secrets:private` (inline 3 lines), `sandbox/net:is_internal` (move 25 lines) |
| **Workflow** | `workflow/native.zig` (2,084), `native_integrate_test.zig` (1,022), `native_lane_test.zig` (1,678), `native_strategies_test.zig` (1,993) | `subagent/risk_review` (`DiffFile`, `Limits`, `reasons`) |
| **Wire** | `methods.zig` (370), `protocol.zig` (3,043), `document.zig` (397), `envelope.zig` (369), `event.zig` (112), `golden_test.zig` (263) | `session/policy_log`, `request/approval` (see Q1), `ApprovalDecision`, `ApprovalResult`, `PolicyEvent`, `PolicyLog*`, `x-ymir/bypass` |
| **UI client & TUI** | `ui/client/wire.zig` (2,609), `client.zig` (1,280), `status.zig` (454), `timeline.zig` (2,339), `host_pipe.zig` (400), `ui/tui/oneshot.zig` (1,203), `oneshot_test.zig` (1,114), `ui/tui/main.zig` (358) | `session/policy_log`, `request/approval`, `ApprovalDecision`, `x-ymir/bypass`, `workspaceTrust`, `--mode`, `x-ymir/invocation-trust-root`, sandbox/mode status strings |

### 1.6 Build entries and tooling

`build.zig` has no standalone policy or sandbox step; both compile inside the main `server` root (`server/src/root.zig`). The tooling files that reference policy, sandbox, trust, or hardening are:

| File | Lines | References to update |
|---|---:|---|
| `server/src/root.zig` | 412 | Remove `pub const policy`, `pub const sandbox`, `settings.trust`, `platform/secrets.zig`, and their `test` references |
| `tools/gate/doc_check.zig` | 939 | Remove required heading checks for `"6. Policy"`, `docs/security.md` policy/sandbox/trust headings, `"Recovery and policy of subagents"` |
| `tools/gate/primitives.zig` | 602 | Update primitive checks matching `docs/architecture/primitives.zon` |
| `tools/verify_table.zig` | 1,331 | Remove `AREAS` entries `"policy"` and `"sandbox"`; remove deleted paths from `REVIEW_RULES` (`server/src/policy/`, `policy_portability_*`, `platform/secrets.zig`, `server/src/sandbox/`, `settings/trust.zig`); drop `.sandbox` and `.trust` `ReviewClass` entries if unused |
| `tools/repo_lint_allow.zon` | 187 | Remove dead allowlist entries for deleted files in `server/src/policy/`, `server/src/sandbox/`, `server/src/settings/trust.zig`, `server/src/subagent/risk_review.zig` |
| `tools/hostlink_probe.zig` | 2,259 | Remove policy/sandbox/trust/approval probe steps |
| `tools/merge_plan.zig` | 990 | Remove policy/sandbox/trust references if any |
| `tools/gate/smoke.zig` | 1,906 | Remove trust/sandbox flags or assertions if any |

### 1.7 Settings keys (`server/src/settings/table.zig`, `layers.zig`, `files.zig`)

| Setting key / construct | Current default | Action |
|---|---|---|
| `mode` | `"auto"` | **Remove** (`read-only`, `ask`, `auto`, `full`) |
| `sandbox` | `"on"` | **Remove** |
| `sandbox_level` | `"standard"` | **Remove** |
| `sandbox_net` | `"allowlist"` | **Remove** |
| `net_allow` | none | **Remove** |
| `sandbox_bash` | `"all"` | **Remove** |
| `policy` | none | **Remove** (and `Kind.policy`) |
| `secret_grants` | none | **Remove** |
| `policy_grants` | none | **Remove** (and `Kind.grants`) |
| `cross_read` | `"open"` | **Remove** (cross-session read policy) |
| `review_risky` | `"off"` | **Remove** |
| `review_model` | none | **Remove** |
| `review_timeout` | `15` | **Remove** |
| `x-ymir/invocation-trust-root` (`CreateKey`) | none | **Remove** |
| `shared_narrow` & untrusted layer filtering (`files.zig`, `layers.zig`) | active | **Remove** (shared `.ymir/settings.json` merges normally without trust gating) |
| `secrets` | none | **Keep if Q2 keeps secret masking**, else remove |
| `roots_file` | none | **Evaluate**: only existed to whitelist read roots outside project |
| `claim_policy`, `share_policy` | none | **Keep** (subagent file-claim coordination and session-export redaction, not access policy) |

### 1.8 CLI flags, subcommands, slash commands, and environment variables

| Surface | Location | Action |
|---|---|---|
| `ymir-server net-relay --socket PATH --listen ...` | `server/src/main.zig:22,42,236` | **Remove** |
| `ymir-server --trust DIR` / `--trust-save DIR` | `server/src/main.zig:23-24,47-48,194-209` | **Remove** |
| `ymir-server --run --invocation-trust-root DIR` | `server/src/runner/process.zig:177,209` | **Remove** |
| `ymir -p --mode read-only\|ask\|auto\|full` | `ui/tui/oneshot.zig:204,608-614` | **Remove** |
| `/ymir-sandbox on\|off` and `/ymir-sandbox level LEVEL` | `server/src/runner/runner.zig:5941-6020` | **Remove** |
| `/ymir-mode MODE` | `server/src/runner/runner.zig` | **Remove** |
| `/ymir-trust` | `server/src/runner/runner.zig` | **Remove** |
| `!!cmd` (`x-ymir/bypass`) vs `!cmd` | `server/src/runner/runner.zig`, `server/src/wire/protocol.zig:383,1821` | **Remove** (`!cmd` runs directly with no policy or sandbox) |
| `YMIR_TRUST`, `YMIR_TRUST_ROOTS`, `YMIR_TRUST_HOSTS`, `YMIR_POLICY_SECTION` | `server/src/runner/process.zig`, `server/src/settings/trust.zig` | **Remove** |
| `ymir-server plugin trust\|enable\|disable` | `server/src/main.zig:13`, `server/src/plugin/` | **Keep** (native plugin install consent, separate from workspace trust) |
| `ymir-server vault ...` | `server/src/main.zig:15`, `server/src/vault/cli.zig` | **Keep** (Open question 1) |

### 1.9 Wire methods, events, types, and fields

| Wire element | Location | Action |
|---|---|---|
| `session/policy_log` (`PolicyLogParams`, `PolicyLogResult`, `PolicyEvent`) | `methods.zig:67`, `protocol.zig:1185-1210`, `schema-v1.json:1360-1434,4007-4016` | **Remove** |
| `request/approval` (`ApprovalResult`, `ApprovalDecision`/`Decision`) | `methods.zig:113`, `protocol.zig:49,2268`, `schema-v1.json:15-23,292-295,3915-3924` | **Remove** (unless Q1 keeps it for vault egress) |
| `Request_Kind` values `"tool"`, `"command"`, `"file_change"` | `protocol.zig`, `schema-v1.json:1800-1803` | **Remove** (keep `"select"`, `"confirm"`, `"input"`, `"editor"` for Q3) |
| `Request.available_decisions` | `protocol.zig:533`, `schema-v1.json:1733-1738` | **Remove** (unless Q1 keeps `request/approval`) |
| `request/dialog` (`DialogResult`), `request/respond`, `Request_Data`, `Request_Resolved_Data` | `methods.zig:114`, `protocol.zig:2272`, `schema-v1.json:296-304,3925-3944` | **Keep** for `ask_user{}` (Open question 3) |
| `x-ymir/bypass` on `CommandData` & `CommandExecParams` | `protocol.zig:383,1821`, `docs/wire.md:595` | **Remove** |
| `workspaceTrust` & `x-ymir/hosts_pending` in `session/read` `x-ymir/state` | `host/session_read.zig:383-394`, `runner/runner.zig:4706-4713` | **Remove** |
| `Turn_Mode` (`steer`, `queue`), `Snapshot_Mode` (`auto`, `full`, `none`) | `schema-v1.json:2692,2986` | **Keep** (turn queuing and snapshot framing, not security policy) |
| `x-ymir/backlog/*`, `x-ymir/backlog.changed` | `methods.zig:140-143`, `protocol.zig:89` | **Keep** (user question/task backlog, not policy) |

### 1.10 `../ymir-gui` wire breakage inventory

`../ymir-gui/build.zig.zon` depends directly on `.ymir = .{ .path = "../ymir" }` and imports `ui/client` (`wire.zig`, `client.zig`, `status.zig`, `timeline.zig`). Removing the wire methods, settings, and slash commands above breaks **30 source files** and **11 headless test scripts** in `../ymir-gui`:

- **Compile breaks (direct `ui/client/wire.zig` imports)**:
  - `ui/app/layouts/overlays/card.zig`, `ui/app/layouts/overlays/card_arm_test.zig`: `wire.ApprovalDecision`, `request/approval` rendering and `once`/`session`/`project`/`deny` actions.
  - `ui/app/services/link.zig`, `ui/app/services/link_test.zig`: `.@"session/policy_log"` request dispatch, `/ymir-trust` prompt helper, `x-ymir/bypass` (`!!cmd`) handling, `request/approval` routing.
  - `ui/app/services/security_flow.zig`, `ui/app/pages/requests/requests_view.zig`: policy audit log view (`session/policy_log`), approval cards, pending requests list.
  - `ui/app/pages/settings/schema.zig`: mirrored wire schema expectations.
  - `ui/gui/headless_fixture.zig`: `request/approval` fixture frame.
- **Runtime / UI breaks (removed settings, slash commands, and `workspaceTrust`)**:
  - `ui/app/pages/settings/SandboxView.zig`: entire Settings -> Security sandbox panel (`sandbox`, `sandbox_net`, `sandbox_bash`, `/ymir-sandbox on|off`).
  - `ui/app/app.zig`, `ui/app/pages/settings/settings_window.zig`, `ui/app/pages/settings/settings_window_test.zig`, `ui/app/pages/settings/settings_index.zig`, `ui/app/pages/settings/SettingsPages.zig`, `ui/app/layouts/overlays/palette.zig`, `ui/app/state/state.zig`, `ui/app/state/view_key.zig`: sandbox settings rows, `review_risky`, mode/access chips.
  - `ui/app/layouts/status/status.zig`, `ui/app/layouts/status/status_more.zig`, `ui/app/pages/chat/composer/prompt_footer.zig`, `ui/app/pages/start/start_view.zig`, `ui/app/pages/start/start_view_test.zig`, `ui/app/layouts/shell/header_menu_test.zig`: access/mode chip (`Auto · sandbox`, `Ask · sandbox`, `Read-only · sandbox`), untrusted working tree banner (`Not trusted · Trust`, `draw_trust`, `take_trust`, `/ymir-trust`).
  - `ui/app/pages/chat/composer/composer.zig`, `ui/app/pages/chat/composer/composer_test.zig`: `!cmd` (`! policy and sandbox`) vs `!!cmd` (`!! no policy check, no sandbox`) hints and bypass flag.
  - `ui/app/tests/host_test.zig`, `ui/app/tests/screens_test.zig`, `ui/app/layouts/overlays/popup_test.zig`, `ui/gui/headless_run.zig`: `set_sandbox`, untrusted start-view test, `/ymir-mode`, `/ymir-trust`, `workspaceTrust` state parsing.
  - `ui/app/pages/chat/ask/ask.zig`, `ui/app/pages/chat/ask/ask_card_test.zig`, `ui/gui/headless_agent.zig`: keep working if Q3 keeps `request/dialog` and `request/respond`.
- **Broken headless testdata scripts (11 files)**:
  `ui/gui/testdata/headless/{SKIP,a11y_keys_header.txt,a11y_keys_skills.txt,btw.txt,btw_mode.txt,more_toggle.txt,sandbox_switch.txt,skills.txt,skills_auto.txt,slash_menu.txt,trust_click.txt}` plus `real_approval.txt` and `real_new_chat.txt`.

`../ymir-gui` must land a lockstep follow-up PR right after Slice 7 (wire/schema removal) to drop `SandboxView.zig`, `security_flow.zig`, approval card paths, the access/trust chips, and the obsolete headless scripts.

### 1.11 Docs, tests, fixtures, and lessons

**Docs (13 files):**

| File | Lines | Change |
|---|---:|---|
| `docs/how-ymir-works.md` | 957 | Delete section 6 (`## 6. Policy`, L456-731, 276 lines); move `The question card` and `The backlog` (if kept) into sections 3/7; renumber sections 7-8 |
| `docs/security.md` | 494 | Delete or replace with a short page covering only what remains (credential vault, outbound secret masking if kept, process hardening if kept, native plugin consent) |
| `SECURITY.md` | 53 | Rewrite "What ymir protects" / "What ymir does not protect" to match full-access tool execution |
| `docs/configuration.md` | 149 | Regenerate settings table from `server/src/settings/table.zig`; remove narrow-only layer prose |
| `docs/wire.md` | 747 | Remove `session/policy_log`, `request/approval` (per Q1), `/ymir-mode`, `/ymir-sandbox`, `/ymir-trust`, `x-ymir/bypass`, untrusted-tree and read/write policy notes |
| `docs/api/schema-v1.json` | 4,436 | Regenerate from `server/src/wire/` (see Section 5) |
| `docs/architecture/primitives.zon` | 304 | Remove `policy` primitive and `policy_before_effects` invariant; update `zero_leak_credentials` to drop `server/src/policy/` |
| `docs/subagents.md` | 48 | Rename `"Recovery and policy of subagents"` and drop policy/escalation/risk-review paragraphs |
| `docs/plugins.md` | 451 | Remove references to policy checks on plugin calls and workspace trust (keep plugin consent) |
| `docs/scripts.md` | 275 | Remove policy/sandbox notes |
| `docs/quickstart.md` | 142 | Remove `--trust`, `--mode`, sandbox notes |
| `docs/privacy.md` | 54 | Update secret masking / vault notes to match Q1 and Q2 |
| `docs/design/access-simple.md` | 693 | Add header note: superseded by lesson 374 and `docs/design/policy-removal.md` (or delete) |

**Fixtures and testdata (11 files):**

| File | Lines | Change |
|---|---:|---|
| `server/src/agent/testdata/chat_policy.json.txt` | 30 | Delete (Slice 6) |
| `server/src/wire/testdata/wire_sample.txt` | 60 | Update `initialize` capabilities and `session/read` output (Slice 7) |
| `server/src/runner/testdata/model_request/{all,chat_all,chat_codemode,chat_context,chat_mcp,chat_plugin,chat_subagent,codemode}.json.txt` | 1,648 (8 files) | Update only in Slice 8 (bench-arm gated per lesson 371) |
| `server/src/subagent/testdata/coordination_tools.tsv` | 6 | No `approval` row present; verify unchanged |

**Superseded lessons (in `docs/lessons/` and SQLite `lessons`):**
Mark superseded by lesson 374 (do not silently drop historical decisions; record supersession):
- **Lesson 22** (prompt bar access chip shows `sandbox` only when on)
- **Lesson 55** (carried items `--trust` and `-p` `start_at`)
- **Lesson 87** (hard-locked literal write or edit not refused before run)
- **Lesson 105** (scout external file metadata needs `read_scope`)
- **Lesson 121** (sandbox levels slider `off` through `locked`)
- **Lesson 156** (`sandbox_net` keeps allowlist value)
- **Lesson 201** & **Lesson 207** (model proxy sandbox equals ymir's own)
- **Lesson 214** (untrusted workspace notice text and clickable Trust action)
- **Lesson 219** (cross-session `cross_read` policy lock)
- **Lesson 271** (`workflow.run path=` reads only inside workspace)
- **Lesson 274** (empty caller policy in coordinator-worker chain fail-closed deny)
- **Lesson 363** (access free by default with one critical set — superseded by lesson 374)

Lessons that **remain active**: lesson 299 (credential vault & streaming redaction, subject to Q1/Q2), lesson 357 (surface removal inventory), lesson 364 (product goal), lesson 367 (bloat cut decisions), lesson 371 (model-visible text changes only via bench arms), lesson 374 (follow reference agent, full access).

---

## 2. What stays and why (open questions and recommendations)

Each item below is outside policy/sandbox proper, or touches a real operational invariant. Each needs a quick user confirmation before the affected slice lands.

### Q1. Credentials and the encrypted vault (`server/src/vault/`, 9 files, 10,230 lines)

- **Why it is not policy:** The vault stores encrypted user secrets (`AES-256-GCM`), hands models opaque handles instead of raw keys, injects credentials at HTTPS egress (`http{vault_secret=...}`), and redacts responses (`vault/redact.zig`). Lesson 367 noted it stays pending explanation because MCP/HTTP egress uses it.
- **Coupling to sever:**
  1. `server/src/vault/crypto.zig:9,185,195` imports `platform/secrets.zig:private` solely to assert `(stat.mode & 0o077) == 0`. Inline that 3-line check.
  2. `server/src/vault/egress.zig:23,356` imports `sandbox/net.zig:is_internal` solely to block SSRF of injected credentials to loopback/private IPs. Move that ~25-line IP check into `vault/egress.zig`.
  3. `server/src/vault/egress.zig:59-160` defines `ApprovalCard` / `ApprovalChoice` for human-only credential egress approval via `request/approval`.
- **Options:**
  - **A (Recommended):** Keep `server/src/vault/`, sever its two imports (`platform/secrets.zig`, `sandbox/net.zig`), and replace vault egress approval cards with either pre-granted CLI grants (`ymir-server vault grant`) or `request/dialog` (`confirm`), so `request/approval` can be removed from the wire completely.
  - **B:** Keep `server/src/vault/` and keep a minimal `request/approval` wire method exclusively for vault egress.
  - **C:** Remove `server/src/vault/` in a separate bloat cut if `http{vault_secret=...}` is not needed.

### Q2. Secret masking in tool output (`server/src/agent/secret_mask.zig`, 1,543 lines; `settings.secrets`) and process hardening (`server/src/platform/harden.zig`, 229 lines)

- **Why they are not access policy:**
  - `secret_mask.zig` (17 importers across `agent/`, `codemode/`, `harness/`, `host/`, `runner/`, `scout/`, `subagent/`) never blocks, denies, or prompts on any tool call. It passively masks recognized token shapes and `settings.secrets` values before tool output or spill files go to an external LLM provider.
  - `platform/harden.zig` (229 lines, called once at `server/src/main.zig:163`) sets `RLIMIT_CORE = 0`, strips `DYLD_*`/`LD_PRELOAD`/`LD_AUDIT`/`LD_LIBRARY_PATH` from inherited child environments, and sets `PT_DENY_ATTACH` on macOS release builds. It never restricts any tool or path.
- **Options:**
  - **A (Recommended):** Keep both `secret_mask.zig` (plus `settings.secrets` and `vault/redact.zig`) and `platform/harden.zig`. Both are silent, zero-friction, and prevent accidental secret leaks in crashes or provider payloads.
  - **B:** Keep `vault/redact.zig` only; delete `secret_mask.zig` (1,543 lines + 17 call sites) and `platform/harden.zig` (229 lines) for maximum simplicity.

### Q3. `request/dialog` for questions the model asks the user (`server/src/runner/ask_card.zig` `Card`, `ask_user{}`)

- **Why it is not policy:** `ask_user{}` lets the model ask the user structured clarification questions (single choice, multi-choice, confirm, number, rank, free text) mid-turn without ending the turn, and records answers in `ask_log` / `decisions{}`. Policy never reads `ask_user{}` answers (`docs/how-ymir-works.md:542`).
- **Coupling to sever:** Delete `GrantCard` (`ask_card.zig:26-44,290-431` and its tests) along with imports of `sandbox/guard.zig` and `platform/secrets.zig`. `Card` (`ask_user{}`) has zero policy or sandbox dependencies.
- **Options:**
  - **A (Recommended):** Keep `request/dialog`, `request/respond` (for dialogs), and `ask_card.zig` `Card` (`ask_user{}`). Remove `GrantCard` and `request/approval`.
  - **B:** Remove `request/dialog` and `ask_user{}` too; the model asks questions in plain assistant text and ends its turn.

### Q4. `"path escapes workspace"` behavior of `edit{}` and `write{}` (worktree lanes need their own root)

- **Why this needs care:**
  - **Reads (`read{}`, `grep{}`, `query{}`, `find`, `stat`)** must be completely unconfined: a user or agent routinely inspects sibling repos (`../ymir-gui`), `~/.ymir/`, scratch directories, or `/usr/include`.
  - **Writes (`edit{}`, `write{}`) in a main session** should also be unconfined so the agent can edit sibling repos or user config files when asked.
  - **Writes (`edit{}`, `write{}`) in a worktree subagent lane** have a concrete correctness hazard: parallel lanes run in isolated Git worktrees (`.ymir/local/worktrees/<lane>`). A model that accidentally passes an absolute path to the main checkout (taken from a brief or log) or a `../` path silently mutates the main checkout or a sibling lane, defeating worktree isolation and `claim{}`.
- **Options:**
  - **A (Recommended):** Unconfine all reads everywhere and unconfine `edit{}`/`write{}` in main sessions. Keep a tiny (~30-line) worktree-isolation check in `unified_edit.zig` / `harness/files.zig` that applies **only** when the caller is a worktree subagent lane (`role == .subagent` with an isolated worktree root), refusing native writes targeting paths outside its worktree (unless under `$YMIR_SCRATCH` or the run output folder). Strip `BoundMode.required` and `policy_path` from `platform/write_target.zig`, keeping atomic temp-file replacement so interrupted writes never corrupt files.
  - **B:** Remove every path check from `edit{}` and `write{}` everywhere (including worktree lanes); rely strictly on `cwd`, `claim{}`, and prompt discipline.

### Q5. Process groups and kill on cancel (`server/src/process/`, 9 files, 3,563 lines)

- **Why it is lifecycle, not policy:** `server/src/process/` (`child.zig`, `child_posix.zig`, `child_windows.zig`, `child_test.zig`, `command_line.zig`, `command_line_test.zig`, `group_records.zig`, `proc_tree.zig`, `root.zig`) puts every spawned child in its own POSIX session / process group (`setsid` / Linux `pidfd`) or Windows Job Object (`KILL_ON_JOB_CLOSE`) and cleanly sends `SIGTERM` then `SIGKILL` to the whole tree on cancel, timeout, or runner exit. It has **zero** imports from `policy/` or `sandbox/`.
- **Recommendation:** **Keep `server/src/process/` intact** (all 9 files, 3,563 lines).

---

## 3. Model-visible text (separate final slice, `old -> new`)

Per lesson 371, live text a model reads (system prompt, tool descriptions, `help()`, `signature()`, `contract()`, error-as-prompt, golden request fixtures) must not be changed silently during code-deletion slices. All live model-visible text changes belong in **Slice 8**, evaluated as one bench arm (5 runs) with golden updates, and merged only if the bench is not worse.

### 3.1 Live strings changed in Slice 8 (`old -> new`)

| Location | Surface | Old | New |
|---|---|---|---|
| `server/src/codemode/description.zig:35` & `server/src/codemode/agent_tool.zig:102` (plus 8 `runner/testdata/model_request/*.json.txt` goldens) | Codemode tool description | `Bounded Lua 5.4 over Ymir bare globals. Native permissions and validation still apply; this is not a transaction and completed effects are not rolled back.` | `Bounded Lua 5.4 over Ymir bare globals. Validation still applies; this is not a transaction and completed effects are not rolled back.` |
| `server/src/codemode/description.zig:59` | Codemode tool description | `structured run{} nonzero exits return ok=false/exit without raising, but admission/refusal still raises.` | `structured run{} nonzero exits return ok=false/exit without raising; invalid arguments still raise.` |
| `server/src/codemode/description.zig:101` | Codemode tool description | `(run{} stays for builds and project scripts; inline interpreter one-liners are blocked in run{}, use Lua)` | `(run{} stays for builds and project scripts; prefer Lua over inline interpreter one-liners)` |
| `server/src/harness/catalog.zig:276` | Direct `bash` tool description (`tools_mode="all"`) | `Run a bash command in the working folder (sandboxed). timeout: seconds ...` | `Run a bash command in the working folder. timeout: seconds ...` |
| `server/src/codemode/help.zig:111-114` | `signature("disk")` / `help` | `...reads stay inside the ls read scope of dir. With floor=N, raises when free disk is below N GiB.` | `...With floor=N, raises when free disk is below N GiB.` |
| `server/src/codemode/help.zig:119` | `signature("remove")` / `help` | `Refuses links (lstat) and checks bash policy on the equivalent rm -rf.` | `Refuses links (lstat).` |
| `server/src/codemode/help.zig:144` | `signature("git")` / `help` | `...policy-gated, no shell):` | `...native, no shell):` |
| `server/src/codemode/help.zig:271` | `help("query")` | `- Structured Files (zero shell-out, confined): json, jsonl, sections, zon, toml, ...` | `- Structured Files (zero shell-out): json, jsonl, sections, zon, toml, ...` |
| `server/src/codemode/help.zig:350-351` | `signature("workflow.run")` / `help` | `...(path inside the workspace after symlink resolution, read with the caller's read policy, 64 KiB cap).` | `...(path to a Lua file, 64 KiB cap).` |
| `server/src/codemode/help.zig:383-384` | `signature("stat")` / `help` | `...facts of the path itself (a link is not followed) under the read policy; a missing path is exists=false, a refused path raises.` | `...facts of the path itself (a link is not followed); a missing path is exists=false.` |
| `server/src/codemode/help.zig:386-387` | `signature("disk_free")` / `help` | `...the space of the path's volume under the list policy; raises where statvfs is not available.` | `...the space of the path's volume; raises where statvfs is not available.` |
| `server/src/codemode/help.zig:682-783` | `contract()` / `signature()` for `subagent.*` | Field lists include `"policy"` | Remove `"policy"` from `subagent.*` field lists |
| `server/src/codemode/unified_read.zig:255-256` | Error-as-prompt | `Error: path escapes workspace confinement: {s}\nNext step: pass a relative path inside the workspace root.` | Removed (unconfined reads; only empty/NUL path returns `InvalidPath`) |
| `server/src/codemode/unified_grep.zig:298-299` | Error-as-prompt | `Error: path escapes workspace root: {s}\nNext step: pass a relative path inside the workspace root.` | Removed (unconfined grep) |
| `server/src/codemode/unified_edit.zig:478,993,997-998,1099-1100` | Error-as-prompt | `Error: edit{}: "{s}" is outside the project. No file was written.\nNext step: use a relative path inside the workspace.` | Main session: removed. Worktree lane (if Q4A): `Error: edit{}: "{s}" is outside this worktree ({s}). No file was written.\nNext step: pass a path inside your worktree.` |
| `server/src/scout/file_query.zig:503` | Error-as-prompt | `path escapes repository root: "{s}"` | Removed |
| `server/src/agent/prompt.zig:88` | `<language_style>` prompt block | `Style never changes security rules, permissions or task requirements.` | Evaluate in bench arm: `Style never changes task requirements.` (keep old line if bench regresses) |
| `server/src/runner/codemode_text_golden_test.zig:889-895` | Golden test | Asserts `policy/inline_code.zig` refusal example | Remove `inline_code` assertion; update golden expectations |

### 3.2 Dead-path model notices removed with their modules (Slices 2–6)

These strings can never fire once policy, sandbox, and workspace trust are removed, so they delete directly with their owning modules (no live prompt change):

- `server/src/agent/prompt.zig:267-271`: `<workspace_trust>...</workspace_trust>` (`UNTRUSTED_NOTICE`, Slice 2).
- `server/src/codemode/capability.zig:24-32,58`: `HIDDEN_LINE`, `FLOOR_LINE`, `WRITE_LINE`, sandbox path refusal (Slice 3).
- `server/src/runner/ask_card.zig:294-298`: `DENIED_BEFORE`, `DENIED`, `NOT_SAVED`, `SUBAGENT_NOTE` for `GrantCard` (Slice 3).
- `server/src/runner/agent.zig:691,743`: `"Blocked: the policy asks before {s} {s}, and a script cannot ask..."` (Slice 4).
- `server/src/runner/session_catalog.zig:1545,1577,1659`: `"the policy does not allow reads here"`, `"ymir sandbox: ... is refused by a net policy rule."` (Slice 4).
- `server/src/codemode/codemode.zig:1733,2753`: `"the statements before the policy layer ran..."`, `"ymir: {s} is hidden by the sandbox..."` (Slice 5).
- `server/src/harness/bash.zig:73,550,1982`: `"ymir: no OS sandbox here..."`, `"the sandbox cannot start this command..."` (Slice 5).
- `server/src/subagent/tools.zig:337`: `approval` tool description and schema (Slice 5).
- `server/src/policy/section.zig:20-23,195-198`: `<security_policy>...</security_policy>` and `[ymir policy] The security policy changed...` (Slice 6).
- `server/src/policy/approval.zig:279`: `[ymir approval item] ` mail prefix (Slice 6).
- `server/src/sandbox/guard.zig:680-689,723-726,808-830`: `HINT`, `ASK_PATH`, sandbox switch/refusal notices (Slice 6).
- `server/src/policy/prerun.zig`, `server/src/policy/inline_code.zig`, `server/src/policy/gate.zig`, `server/src/policy/check.zig`: all pre-run, inline-code, hard-lock, and rule refusal texts (Slice 6).

---

## 4. Slices (one lane each, each green alone)

Ordered strictly by dependency: shared utility extraction and top-level callers first, then middle-layer callers, then whole-module deletion, then wire/schema/UI/docs, then the bench-arm model-text slice.

**Rule for every slice:** **No guard tests for removed names.** Delete obsolete tests cleanly; never add tests asserting that deleted settings, commands, wire methods, or symbols do not exist.

### Summary table

| Slice | Goal | Files touched / deleted | Est. deleted lines | Added lines |
|---|---|---|---:|---:|
| **Slice 1** | Extract shared helpers (`glob`, `git_exec`, `shell_words`, `vault` helpers) + delete `risk_review.zig` | ~28 edited, 1 deleted, 3 tiny helpers added | ~2,550 | ~240 |
| **Slice 2** | Delete workspace trust (`trust.zig`, `trust_usage.txt`) & all callers | ~19 edited, 2 deleted | ~3,400 | ~20 |
| **Slice 3** | Remove per-tool root confinement, `platform/secrets.zig`, `ask_card.zig` `GrantCard`, `capability.zig` | ~22 edited, 1–2 deleted | ~2,600 | ~60 |
| **Slice 4** | Unhook `policy/` & `sandbox/` from top-level callers (`runner/`, `host/`, `settings/`, `main.zig`, `oneshot.zig`) | ~27 edited | ~5,500 | ~100 |
| **Slice 5** | Unhook `policy/` & `sandbox/` from middle-layer callers (`agent/`, `backend/`, `checks/`, `codemode/`, `harness/`, `lsp/`, `mcp/`, `scout/`, `subagent/`, `syntax/`) | ~35 edited | ~3,500 | ~40 |
| **Slice 6** | Delete `server/src/policy/` (19), `server/src/sandbox/` (11), `policy_portability_*` (2), `chat_policy.json.txt` + clean `root.zig` & lint/verify tables | 3 edited, 33 deleted | ~29,250 | ~10 |
| **Slice 7** | Wire, `schema-v1.json`, `ui/client`, `ui/tui`, docs, `doc_check`, `primitives.zon` (+ lockstep `../ymir-gui` PR) | ~26 edited, 0–1 deleted | ~1,400 | ~150 |
| **Slice 8** | Model-visible text + golden fixtures (bench-arm gated, lesson 371) | 16 edited (incl. 8 goldens) | ~120 | ~60 |
| **Total** | | **~36–38 deleted files** | **~48,320** | **~680** |

### Slice 1 — Extract shared utilities, decouple `vault/`, delete `risk_review.zig`

- **Files:**
  - Add: `server/src/platform/glob.zig` (~45 lines from `policy/rules.zig:glob_match`), `server/src/subagent/git_exec.zig` (~45 lines from `risk_review.zig:git`), `server/src/platform/shell_words.zig` (~120 lines: word splitter + `basename` + `is_assignment` + `real_path` for `guide_phase.zig`, `agent.zig:4053`, `runner.zig:6260`).
  - Delete: `server/src/subagent/risk_review.zig` (1,896 lines).
  - Edit: `server/src/vault/crypto.zig` (inline 3-line `private(stat)`), `server/src/vault/egress.zig` (move ~25-line `is_internal`), `server/src/checks/config.zig`, `server/src/codemode/checks_config.zig`, `server/src/harness/files.zig`, `server/src/harness/library_roots.zig`, `server/src/lsp/config.zig`, `server/src/agent/guide_phase.zig`, `server/src/agent/agent.zig`, `server/src/runner/runner.zig`, `server/src/host/subagents.zig`, `server/src/host/host_test.zig`, `server/src/runner/coordination.zig`, `server/src/runner/process.zig`, `server/src/runner/red_green_run.zig`, `server/src/codemode/forge_helpers.zig`, `server/src/codemode/steps_lane.zig`, `server/src/subagent/{git_facts,handoff,housekeeping,lane_report,named_code,red_green,requests,resume_note,run,scheduler,subagents,tools,tools_test}.zig`, `server/src/workflow/{native,native_integrate_test,native_lane_test,native_strategies_test}.zig`, `server/src/settings/{table,layers}.zig` (drop `review_risky`, `review_model`, `review_timeout`), `docs/configuration.md` (match `table.zig` so `settings doc` test passes).
- **Deleted lines:** ~2,550 (1,896 in `risk_review.zig` + ~650 in callers/tests).
- **Checks:**
  - `zig build check`
  - `zig build verify_table -Dbase=main`
  - `zig build test_server -Dfilter="vault"`
  - `zig build test_server -Dfilter="subagents"`
  - `zig build test_server -Dfilter="workflow"`
  - `zig build test_server -Dfilter="guide phase"`
  - `zig build test_server -Dfilter="settings doc"`
  - `zig build doc_check`
  - `zig build diff_lint -Dbase=main`
- **Independent review (`fable` high) focus:**
  - Verify `vault/egress.zig:is_internal` covers identical IPv4/IPv6 loopback, RFC1918, link-local, CGNAT, and IPv4-mapped IPv6 ranges (no SSRF regression on credentialed HTTP).
  - Verify `vault/crypto.zig` mode assertion remains strict (`0o077` mask on POSIX).
  - Verify `subagent/scheduler.zig` releases `done{}` end notices directly with no lingering held-review state.

### Slice 2 — Remove workspace trust

- **Files:**
  - Delete: `server/src/settings/trust.zig` (1,721 lines), `server/src/settings/trust_usage.txt` (11 lines).
  - Edit: `server/src/root.zig`, `server/src/main.zig` (drop `--trust`, `--trust-save`), `server/src/settings/{files,layers,table}.zig` (drop `CreateKey`, `shared_narrow`, untrusted layer rules), `server/src/store/{private,store}.zig` (drop `Consent.trust` / `trust.db`), `server/src/platform/project.zig`, `server/src/mcp/cli.zig`, `server/src/host/{gui_ops,host,host_test,project_settings,runners,serve,session_read}.zig`, `server/src/runner/{process,process_test,runner,runner_test}.zig` (drop `/ymir-trust`, `--invocation-trust-root`, `YMIR_TRUST*`, legacy trust tables; temporarily emit static `{"root":"","trusted":true}` in `session/read` until Slice 7 updates the wire/client), `server/src/agent/prompt.zig` (drop `UNTRUSTED_NOTICE` / `untrusted_root`), `server/src/codemode/agent_tool.zig`, `ui/tui/oneshot.zig` (drop `x-ymir/invocation-trust-root`), `ui/tui/oneshot_test.zig`, `docs/configuration.md`.
- **Deleted lines:** ~3,400 (1,732 whole files + ~1,670 across callers/tests).
- **Checks:**
  - `zig build check`
  - `zig build verify_table -Dbase=main`
  - `zig build test_server -Dfilter="settings"`
  - `zig build test_server -Dfilter="host"`
  - `zig build test_server -Dfilter="runner"`
  - `zig build test_server -Dfilter="store"`
  - `zig build test_ui -Dfilter="oneshot"`
  - `zig build doc_check`
  - `zig build diff_lint -Dbase=main`
- **Independent review (`fable` high) focus:**
  - Verify `store/private.zig` keeps `0o600` / ownership checks intact for `mcp.db` and `plugins.db`.
  - Verify `settings/files.zig` still merges `global -> project_shared -> project -> session` cleanly and preserves unknown keys on write.
  - Verify `plugin trust` CLI/host consent is completely untouched.

### Slice 3 — Remove per-tool root confinement and `platform/secrets.zig`

- **Files:**
  - Delete: `server/src/platform/secrets.zig` (433 lines), `server/src/codemode/capability.zig` (230 lines, or strip to `env_secret` if kept).
  - Edit: `server/src/root.zig`, `server/src/runner/ask_card.zig` (delete `GrantCard` ~180 lines, keep `Card` per Q3), `server/src/codemode/{unified_read,unified_grep,unified_edit,file_helpers,catalog,codemode}.zig`, `server/src/search/confine.zig` (keep `open_regular`, drop root-fence helpers), `server/src/platform/write_target.zig` (drop `BoundMode` & `policy_path`, keep atomic nofollow replacement), `server/src/harness/{files,files_test,catalog,harness,procs,read_defs,library_roots}.zig`, `server/src/subagent/start_scout.zig`, `server/src/runner/{query_session,coordination,query_sql,symbols,obs_query,finds,process,session_catalog_test}.zig`, `server/src/scout/{file_query,repo_query,tree,dep_graph}.zig`, `server/src/agent/fold_file.zig`.
  - Note: keep live prompt/description strings unchanged in this slice (Slice 8 owns them).
- **Deleted lines:** ~2,600 (663 whole files + ~1,940 across callers/tests).
- **Checks:**
  - `zig build check`
  - `zig build verify_table -Dbase=main`
  - `zig build test_server -Dfilter="unified_read"`
  - `zig build test_server -Dfilter="unified_grep"`
  - `zig build test_server -Dfilter="unified_edit"`
  - `zig build test_server -Dfilter="harness files"`
  - `zig build test_server -Dfilter="scout"`
  - `zig build test_server -Dfilter="ask card"`
  - `zig build test_server -Dfilter="write target"`
  - `zig build diff_lint -Dbase=main`
- **Independent review (`fable` high) focus:**
  - Verify `open_regular` still rejects FIFOs/devices so a read on a named pipe cannot hang a runner thread.
  - Verify atomic temp-file writes in `write_target.zig` never leave partial files on error.
  - If Q4A is selected, verify worktree subagent lanes still refuse native `edit{}`/`write{}` targeting files outside their worktree (while main sessions write freely).

### Slice 4 — Unhook `policy/` and `sandbox/` from top-level callers

- **Files:**
  - Edit: `server/src/main.zig` (drop `net-relay`), `server/src/runner/{process,process_test,runner,runner_test,agent,coordination,session_catalog,session_catalog_test,claude,claude_catalog,claude_settings,claude_settings_test,claude_test,backend_driver,CheckCatalog,finds,db_read,query_sql,data_calls_test,handoff_composition_test}.zig`, `server/src/host/peer.zig`, `server/src/settings/{table,layers,files}.zig` (drop `mode`, `sandbox`, `sandbox_level`, `sandbox_net`, `net_allow`, `sandbox_bash`, `policy`, `secret_grants`, `policy_grants`, `cross_read`), `ui/tui/oneshot.zig` (drop `--mode`), `ui/tui/oneshot_test.zig`, `docs/configuration.md`.
  - Top-level callers stop constructing `Policy`, `PolicyGate`, `Guard`, `Profile`, `Proxy`, `Approval`, `Audit`, `Section`, `Admission` and pass null/default options to lower subsystems; remove `/ymir-sandbox`, `/ymir-mode`, `x-ymir/bypass`, `session/policy_log` handler (return empty list temporarily until Slice 7 removes the wire method, or coordinate with Slice 7).
- **Deleted lines:** ~5,500 across runner/host/settings/tests.
- **Checks:**
  - `zig build check`
  - `zig build verify_table -Dbase=main`
  - `zig build test_server -Dfilter="runner"`
  - `zig build test_server -Dfilter="session catalog"`
  - `zig build test_server -Dfilter="claude"`
  - `zig build test_server -Dfilter="settings"`
  - `zig build test_ui -Dfilter="oneshot"`
  - `zig build doc_check`
  - `zig build diff_lint -Dbase=main`
- **Independent review (`fable` high) focus:**
  - Verify `runner.zig` turn loop, `request/dialog` (`ask_user{}`), `command/exec` (`!cmd`), and subagent start/wait/done paths remain race-free and leak-free after removing approval waits and policy audit hooks.
  - Verify `vault` HTTP egress and `secret_mask` (if kept per Q1/Q2) still execute on every tool result and spill file.

### Slice 5 — Unhook `policy/` and `sandbox/` from middle-layer callers

- **Files:**
  - Edit: `server/src/agent/{agent,agent_test,fold_file,fold_outline,fold_regions}.zig`, `server/src/backend/{child,descriptor}.zig`, `server/src/checks/Check.zig`, `server/src/codemode/{codemode,codemode_test,helpers_test,stream}.zig`, `server/src/harness/{bash,files,files_test,harness,harness_test,procs,procs_test}.zig`, `server/src/lsp/{client,lsp_test,servers}.zig`, `server/src/mcp/{http,stdio}.zig`, `server/src/scout/inventory_server.zig`, `server/src/subagent/{link,query,requests,run,tools,tools_test}.zig` (drop `approval` tool at `tools.zig:337,4394`), `server/src/syntax/install_tools.zig`, `server/src/runner/codemode_text_golden_test.zig` (remove `policy/inline_code.zig` import only; defer text edits to Slice 8).
- **Deleted lines:** ~3,500 across middle-layer modules and tests.
- **Checks:**
  - `zig build check`
  - `zig build verify_table -Dbase=main`
  - `zig build test_server -Dfilter="agent"`
  - `zig build test_server -Dfilter="codemode"`
  - `zig build test_server -Dfilter="harness"`
  - `zig build test_server -Dfilter="procs"`
  - `zig build test_server -Dfilter="subagents"`
  - `zig build test_server -Dfilter="backend"`
  - `zig build test_server -Dfilter="mcp"`
  - `zig build test_server -Dfilter="lsp"`
  - `zig build diff_lint -Dbase=main`
- **Independent review (`fable` high) focus:**
  - Verify `grep{pattern="@import.*(policy|sandbox)", path="server/src"}` returns zero hits outside `server/src/policy/`, `server/src/sandbox/`, `server/src/policy_portability_*`, and `server/src/root.zig`.
  - Verify `harness/procs.zig` still isolates process groups via `server/src/process/` and still applies `secret_mask` / `vault/redact` on streams and spills.
  - Verify `backend/child.zig` and `mcp/stdio.zig` spawn cleanly without sandbox wrappers.

### Slice 6 — Delete `server/src/policy/`, `server/src/sandbox/`, and portability files

- **Files:**
  - Delete: all 19 files in `server/src/policy/` (21,052 lines), all 11 files in `server/src/sandbox/` (7,691 lines), `server/src/policy_portability_observe.zig` (42 lines), `server/src/policy_portability_test.zig` (416 lines), `server/src/agent/testdata/chat_policy.json.txt` (30 lines).
  - Edit: `server/src/root.zig` (remove `policy` and `sandbox` exports and test refs), `tools/verify_table.zig` (remove `policy`/`sandbox` areas and deleted `REVIEW_RULES` paths), `tools/repo_lint_allow.zon` (remove deleted paths).
- **Deleted lines:** ~29,250 (29,231 whole files + ~20 lines in `root.zig` / tools).
- **Checks:**
  - `zig build check`
  - `zig build verify_table -Dbase=main`
  - `zig build test_tools`
  - `zig build test_server -Dfilter="bench request: "`
  - `zig build diff_lint -Dbase=main`
- **Independent review (`fable` high) focus:**
  - Verify zero orphan files, zero dead `verify_table.zig` / `repo_lint_allow.zon` entries, and clean compilation on `zig build check`.

### Slice 7 — Wire, `docs/api/schema-v1.json`, `ui/client`, `ui/tui`, docs, and `doc_check`

- **Files:**
  - Edit wire & clients: `server/src/wire/{methods,protocol,document,envelope,event,golden_test}.zig`, `server/src/wire/testdata/wire_sample.txt`, `server/src/host/session_read.zig` & `server/src/runner/runner.zig` (drop `workspaceTrust` / `x-ymir/hosts_pending` emission), `docs/api/schema-v1.json`, `ui/client/{wire,client,client_test,status,timeline,host_pipe}.zig`, `ui/tui/{main,oneshot,oneshot_test,screen}.zig`.
  - Edit docs & gate tools: `docs/how-ymir-works.md`, `docs/security.md`, `SECURITY.md`, `docs/wire.md`, `docs/configuration.md`, `docs/subagents.md`, `docs/plugins.md`, `docs/scripts.md`, `docs/quickstart.md`, `docs/privacy.md`, `docs/architecture/primitives.zon`, `docs/design/access-simple.md`, `tools/gate/{doc_check,primitives,smoke}.zig`, `tools/hostlink_probe.zig`.
  - Coordinate lockstep PR in `../ymir-gui` (30 source files + 11 headless test scripts listed in Section 1.10).
- **Deleted lines:** ~1,400 across wire, UI client/TUI, and docs.
- **Checks:**
  - `zig build check`
  - `zig build verify_table -Dbase=main`
  - `zig build test_server -Dfilter="wire"`
  - `zig build test_ui`
  - `zig build test_tools`
  - `zig build doc_check`
  - `zig build diff_lint -Dbase=main`
- **Independent review (`fable` high) focus:**
  - Verify `docs/api/schema-v1.json` matches `server/src/wire/` byte-for-byte, `docs/wire.md` lists every schema method/event/error kind, and `zig build doc_check` passes with 0 failures.
  - Verify `ui/client` and `ui/tui` handle `request/dialog` (`ask_user{}`) cleanly after `request/approval` is removed.

### Slice 8 (Final, bench-arm gated per lesson 371) — Model-visible text and goldens

- **Files:**
  - Edit: `server/src/codemode/{description,agent_tool,help,unified_read,unified_grep,unified_edit}.zig`, `server/src/harness/catalog.zig`, `server/src/scout/file_query.zig`, `server/src/agent/prompt.zig` (if L88 changes), `server/src/runner/codemode_text_golden_test.zig`, and the 8 golden files under `server/src/runner/testdata/model_request/`.
- **Deleted / changed lines:** ~120 deleted, ~60 added.
- **Checks:**
  - `zig build check`
  - `zig build verify_table -Dbase=main`
  - `zig build test_server -Dfilter="bench request: "`
  - `zig build test_server -Dfilter="the recorded scripts give the recorded text and calls"`
  - `zig build test_server -Dfilter="codemode"`
  - `zig build doc_check`
  - `zig build diff_lint -Dbase=main`
  - **Bench arm (lesson 371):** 5 runs comparing baseline vs Slice 8; land only if pass rate, time, and token counts are not worse.
- **Independent review (`fable` high) focus:**
  - Re-run the full live-surface inventory (lesson 357) over VM globals, tool descriptions, `help()`, `signature()`, `contract()`, prompt text, error-as-prompt strings, and goldens to verify zero stale policy/sandbox/confinement claims remain.

---

## 5. Wire change (`docs/api/schema-v1.json` and `docs/wire.md`)

### 5.1 What `docs/wire.md` specifies today

- **Single source of truth (`docs/wire.md:7-8, 741-747`):** `server/src/wire/methods.zig`, `server/src/wire/protocol.zig`, `server/src/wire/errors.zig`, and `docs/api/schema-v1.json` define the wire. `zig build doc_check` fails whenever `docs/api/schema-v1.json` contains a method, event, or error kind not listed in `docs/wire.md`.
- **Wire id (`server/src/host/host.zig:wire_id`, `docs/wire.md:745-747`):** `server_info.wire` is the 64-bit FNV-1a hash of `docs/api/schema-v1.json`. Any schema edit changes `server_info.wire` automatically so clients built against an older schema detect the change. `protocol_version` stays `1`; do not freeze the hash.
- **Extensions (`docs/wire.md:585, 602`):** `x-ymir/*` fields and methods are explicitly experimental and unversioned in v1; unknown `x-ymir/*` fields are ignored by clients. Removing `x-ymir/bypass`, `x-ymir/hosts_pending`, and `x-ymir/invocation-trust-root` requires no protocol version bump.

### 5.2 Exact changes to `docs/api/schema-v1.json`

Assuming Q1A (vault egress uses pre-granted CLI grants or `request/dialog` confirm) and Q3A (`request/dialog` stays for `ask_user{}`):

1. **Remove from `x-methods`:**
   - `"session/policy_log"` (`schema-v1.json:4007-4016`)
   - `"request/approval"` (`schema-v1.json:3915-3924`) *(keep if Q1B is chosen)*
2. **Remove from `$defs`:**
   - `"Policy_Event"` (`schema-v1.json:1360-1404`)
   - `"Policy_Log_Params"` (`schema-v1.json:1405-1423`)
   - `"Policy_Log_Result"` (`schema-v1.json:1424-1434`)
   - `"Approval_Result"` (`schema-v1.json:15-23`) *(keep if Q1B)*
   - `"Decision"` (`schema-v1.json:292-295`) *(keep if Q1B)*
3. **Narrow `$defs.Request_Kind` (`schema-v1.json:1800-1803`):**
   - Old: `["tool", "command", "file_change", "select", "confirm", "input", "editor"]`
   - New: `["select", "confirm", "input", "editor"]` *(if Q1B, retain `"tool"`)*
4. **Narrow `$defs.Request` (`schema-v1.json:1731-1780`):**
   - Remove `"available_decisions"` (`schema-v1.json:1733-1738`) *(keep if Q1B)*.
   - Keep `"request"`, `"session"`, `"kind"`, `"title"`, `"message"`, `"options"`, `"default"`, `"item"`, `"reason"`, `"x-ymir/timeout_ms"`.
5. **Keep unchanged in `docs/api/schema-v1.json`:**
   - `"request/dialog"`, `"request/respond"`, `"Dialog_Result"`, `"Request_Data"`, `"Request_Resolved_Data"`, `"Respond_Params"` (used by `ask_user{}`).
   - `"Turn_Mode"` (`["steer", "queue"]`) and `"Snapshot_Mode"` (`["auto", "full", "none"]`) — unrelated to security mode.
   - `"x-ymir/backlog/*"` and `"x-ymir/backlog.changed"` — project user questions/tasks backlog, not policy.
6. **Note on fields outside `schema-v1.json` `$defs`:**
   - `x-ymir/bypass` (`server/src/wire/protocol.zig:383,1821`) is not emitted in `$defs.Command_Data` / `$defs.Command_Exec_Params` today; remove it from `protocol.zig`, `ui/client/wire.zig`, and `docs/wire.md:595`.
   - `workspaceTrust` and `x-ymir/hosts_pending` are emitted inside `session/read`'s `x-ymir/state` JSON (`server/src/host/session_read.zig:383-394`, `server/src/runner/runner.zig:4706-4713`); remove them there, in `ui/client/`, and in `../ymir-gui`.

### 5.3 Exact updates to `docs/wire.md`

- **Methods table (`docs/wire.md:158, 237-238`):** remove `session/policy_log` and `request/approval` (keep `request/dialog` and `request/respond`).
- **Turn/slash commands (`docs/wire.md:250-253`):** remove `/ymir-mode`, `/ymir-sandbox on|off`, and `/ymir-trust` paragraphs (keep `/reload_settings`).
- **Method notes (`docs/wire.md:218, 226, 309, 356-359, 375, 490`):** remove references to untrusted trees, read policy, write policy, and compiler sandbox/allowlist.
- **Requests to the user (`docs/wire.md:567-581`):** narrow section to `request/dialog` (`select`, `confirm`, `input`, `editor`) and `DialogResult` (`{value}` or `{cancelled: true}`); drop approval decisions (`once`, `session`, `project`, `deny`, `cancel`) unless Q1B keeps vault egress on `request/approval`.
- **The `x-ymir` fields table (`docs/wire.md:595`):** remove the `x-ymir/bypass` row.
