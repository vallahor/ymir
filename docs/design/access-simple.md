# Access: free by default

Status: design, 2026-12-10. No code changes yet.

User decisions (12-10):

- Remove the OS sandbox and about 99 % of the policy code. Keep only the basics: configurable, and active only for
  critical things.
- Default: free. No read or write confinement in any tool, no per-tool path checks, no trust gate, no approval
  flows except for the critical set.

The market puts an OS sandbox only around the shell, or runs local agents with no sandbox, allow all by default and
an ask on `.env`. Rejected: route the native tools (read, grep, query, edit) through a sandboxed shell. That loses
native speed and structured output and costs one process per call.

## 1. Target model

### 1.1 Default: free

read, grep, query, edit, write, lsp, git, scout and `run{}` reach any path that the user's account reaches. No tool
has its own path check, root fence, mode, role lock or workspace trust check. The only check is the one in
section 1.2, in one module: `server/src/access/` (new; below "the access module").

### 1.2 The critical set (on by default, one module)

| Part | Decision | Lifted by full access |
|---|---|---|
| (a) Secret floor | deny read and write | no (see 1.4) |
| (b) Destructive actions | ask | yes |
| (c) ymir state | deny write | yes |

**(a) Secret floor.** One table. The match is case insensitive, on the given path after a lexical clean (`~`, `.`,
`..`) and on the real path (links resolved). For a new file the real parent plus the name is matched. A path that
does not resolve (link loop, too deep) is denied.

- Home (`~` and the account home): `.ssh`, `.gnupg`, `.aws`, `.azure`, `.config/gcloud`, `.kube/config`,
  `.docker/config.json`, `.netrc`, `.git-credentials`, `.config/gh/hosts.yml`, `.npmrc`, `.pypirc`,
  `.cargo/credentials*`, `.password-store`, `.local/share/keyrings`, `Library/Keychains`,
  `.claude/.credentials.json`, `.codex/auth.json`.
- ymir: `~/.ymir/credentials*`, `~/.ymir/env*`, `~/.ymir/*.env`, the vault files and the auth store in the state
  folder.
- Any folder: `.env*` that is not a sample (`.example`, `.sample`, `.template`, `.dist`), as
  `server/src/policy/rules.zig:env_file` does now.
- Detected: a file in a dot entry of the home that only its owner can read
  (`server/src/platform/secrets.zig:private_of`). This catches a key under a name the table misses, and a hard link
  to a key.
- Commands: `security find-*-password` and `security dump-keychain`.

**(b) Destructive actions (ask).** Short on purpose:

1. A force push: `git push --force`, `-f`, `--force-with-lease`, or a `+` refspec.
2. On the main checkout (not a lane worktree): `git reset --hard`, `git clean` with `-f`, `git checkout -- .`,
   `git restore .`, `git stash drop` and `git stash clear`.
3. A recursive delete (`rm -r`, `rm -rf`, `find -delete`, a tool delete of a folder) whose target is `/`, the home,
   the repository root, a `.git` folder, or a folder above one of them.
4. Raw disk tools: `dd` with `of=/dev/...`, `mkfs*`, `diskutil erase*`.

**(c) ymir state (deny write).** The session and project databases, the settings files, the state folder. Without
this lock an agent could edit its own rule list.

### 1.3 Configurable: one rule list

One ordered list in the user settings (`~/.ymir/settings.json` and the session settings that the user sets):

```json
{ "rules": [
  { "deny": "file.read ~/work/clients/**" },
  { "ask": "exec terraform apply *" },
  { "allow": "exec git push --force-with-lease *" }
] }
```

- The first matching line decides, but any matching `deny` wins over an `allow`.
- A user `allow` can lift a (b) or (c) item; nothing lifts (a) but a user grant of one path (section 1.4).
- Only user scope: a `rules` key in a project or local file is ignored, with one notice line. A repository cannot
  loosen or tighten the list.
- The matcher is `server/src/policy/rules.zig` (globs, words), moved into the access module.

### 1.4 Full access

One switch per session or run: `/ymir-sandbox off` today, renamed `/ymir-access full|default` (the old command stays
as an alias for one release). Only the user flips it; an agent call that turns it on is refused. The header shows
`full access`. A lane gets it only when its parent has it and the start grants it explicitly.

Full access lifts (b) and (c) and the user's `ask` lines. It keeps (a) and the user's `deny` lines.

Should full access also lift the secret floor? **Recommendation: no.** The floor is the only part that guards
against an exfiltration that the user cannot undo, and no normal coding task needs a key file. A user who needs one
path grants it once (`server/src/policy/gate.zig:allow_secrets` today): the user names the path, the agent never
does. Lifting the floor with a session switch makes one click expose every key on the machine.

### 1.5 run{}

The access module checks `run{}` too: a scan of the command words and redirects
(`server/src/policy/shell_tokens.zig`, kept) finds path words for (a) and (c) and the commands of (b). This is
best effort: a path built at run time is not seen. Without the OS sandbox nothing else stops it; section 4 states
this cost.

### 1.6 Asks

An ask in the main session opens the user's card (the existing `request/approval` wire method). A lane has no
approval chain: its ask is a deny with the reason and the line "ask your parent; the user can allow it". The parent
repeats the action or asks the user. The subagent approval table goes.

### 1.7 Model-facing text

The refusals follow [model-text.md](../architecture/model-text.md#errors-and-the-failed-run-calls-table): a
`[tool error: TOOL]` block, one line per path or command. Proposed lines:

```text
~/.ssh/id_ed25519: a secret (~/.ssh); ymir does not read or write it
git push --force: a force push; the user must allow it
.ymir/settings.json: ymir state; only the user changes it
```

The goldens in `server/src/codemode/testdata/codemode_text/golden.jsonl` change in the same commit as the text.
The `<security_policy>` block in the system text goes; the refusal lines explain themselves.

## 2. Inventory

DELETE: goes away. MOVE: a small part moves into the access module. KEEP: stays. Lines and tests at base
683dbe269. Tests are counted as `test "..."` blocks.

### 2.1 server/src/policy (21 071 lines, 202 tests) and the portability files (460 lines, 3 tests)

| File | Lines | Tests | Guards | Mark |
|---|---|---|---|---|
| `action.zig` | 182 | 1 | action kinds | MOVE (trimmed: read, write, exec, git) |
| `rules.zig` | 482 | 7 | glob and word matcher, `env_file` | MOVE |
| `shell_tokens.zig` | 560 | 0 | command words, redirects, here-docs | MOVE (run{} scan) |
| `root.zig` | 47 | 0 | exports | DELETE |
| `check.zig` | 2 289 | 0 | the one check, path locks, secret table, PowerShell scan | DELETE (its secret table moves as data) |
| `check_test.zig` | 2 653 | 40 | tests of check.zig | DELETE |
| `layers.zig` | 1 242 | 0 | floor, layers, modes, roles, `floor_paths` | DELETE |
| `gate.zig` | 1 700 | 0 | the gate: decide, reads, scout, secrets offer, credential egress | DELETE (a gate of about 200 lines in the access module) |
| `gate_test.zig` | 1 959 | 43 | tests of gate.zig | DELETE |
| `policy_test.zig` | 1 337 | 37 | layers, floor, rules | DELETE |
| `prerun.zig` | 1 635 | 19 | the script pre-run check | DELETE |
| `approval.zig` | 2 043 | 14 | the subagent approval chain | DELETE |
| `audit.zig` | 615 | 6 | `policy_event` rows | DELETE (the card events in the session log stay) |
| `bash.zig` | 1 814 | 10 | the bash intent parse | DELETE |
| `inline_code.zig` | 1 154 | 12 | inline interpreter code refusal | DELETE |
| `section.zig` | 457 | 12 | `<security_policy>` text | DELETE |
| `peer.zig` | 446 | 1 | cross-session admission | DELETE |
| `shell_flow.zig`, `shell_header.zig` | 456 | 0 | shell input flow | DELETE |
| `server/src/policy_portability_test.zig`, `policy_portability_observe.zig` | 460 | 3 | portability | DELETE |

Kept by move: 1 224 lines (5.7 %). Deleted: 20 307 lines (94.3 %), 194 tests (8 move with `rules.zig` and `action.zig`). New in the access module: about 600
lines of code and 450 of tests (section 3).

### 2.2 Per-tool fences outside policy

| Place | Guards | Mark |
|---|---|---|
| `server/src/codemode/file_helpers.zig:604` outside | absolute, `..` or drive paths | DELETE |
| `server/src/codemode/unified_edit.zig:995`, `:1094` | edit outside the project | DELETE |
| `server/src/codemode/unified_read.zig:379`, `:393` | read{} relative to the root only | DELETE the fence; an absolute path opens |
| `server/src/codemode/unified_grep.zig:361`, `:371` | grep{} root only | DELETE the fence |
| `server/src/codemode/capability.zig:54` check, `:112` hidden, `:136` write | codemode io effects | DELETE; io calls the access module |
| `server/src/codemode/capability.zig:148` env_secret | `os.getenv` of credential names | KEEP (secret, not a path fence) |
| `server/src/subagent/start_scout.zig:778` outside_refusal, `:824` inside, `:834` outside | scout paths outside its roots | DELETE |
| `server/src/runner/query_session.zig:387`, `:430` | handle and checkout paths: `.unconfined` refusal | DELETE the refusal; keep the clean form |
| `server/src/runner/coordination.zig:2912`, `:2986`, `:3096`; `server/src/runner/query_sql.zig:2637`, `:2662` | callers of the above | DELETE the refusal branches |
| `server/src/lsp/client.zig:2999` | workspace symbols outside the project left out | DELETE |
| `server/src/runner/symbols.zig:423` | symbols do not follow a link out | DELETE the fence |
| `server/src/harness/read_defs.zig:1711` | defs folder outside the project | DELETE the fence |
| `server/src/harness/files.zig:2580`, `:5549`; `server/src/agent/fold_file.zig:38` | file loads ask the gate | KEEP the call, to the access module |
| `server/src/search/confine.zig` | safe open: no FIFO, link checks | KEEP the safe open; drop its use as a root fence |
| `server/src/backend/child.zig:425`, `server/src/runner/claude_catalog.zig:198` | floor globs for the model proxy and the external agent | MOVE to the secret table |
| `server/src/runner/runner.zig:5941` sandbox_command | the switch | KEEP as the full-access switch |
| `server/src/runner/runner.zig:5981` sandbox_level_command | levels | DELETE |
| `server/src/lsp/client.zig:2590`, `server/src/agent/focus.zig:693`, `server/src/runner/runner.zig:8063`, `server/src/workflow/project_workflows.zig:179` | root choice, focus signal, lane worktree place, workflow source | KEEP (not fences) |

### 2.3 Trust gate

| Place | Lines | Tests | Mark |
|---|---|---|---|
| `server/src/settings/trust.zig`, `trust_usage.txt` | 1 721 | 21 | DELETE |
| `server/src/settings/files.zig:370` and the untrusted branches; `/ymir-trust`, `--trust-save` | about 150 | 3 | DELETE |

The trust gate also stops a cloned repository's settings from starting commands (hooks, MCP servers, plugins, check
commands). Replacement: those keys are read from user scope only, like `rules`. A static rule of about 50 lines; no
consent store.

### 2.4 server/src/sandbox (7 702 lines, 82 tests)

| File | Lines | Tests |
|---|---|---|
| `guard.zig` | 1 391 | 14 |
| `profile.zig` | 1 792 | 15 |
| `seatbelt.zig` | 691 | 5 |
| `bwrap.zig` | 563 | 9 |
| `proxy.zig` | 1 057 | 4 |
| `relay.zig` | 428 | 4 |
| `net.zig` | 451 | 4 |
| `level.zig` | 264 | 7 |
| `macos_test.zig` | 955 | 20 |
| `admission.zig`, `root.zig` | 110 | 0 |

41 files outside the folder import it: the run{} harness (`harness/bash.zig`, `harness/procs.zig`), the backend
child and descriptor, lsp, MCP stdio, tool installs, checks, the runner and `vault/egress.zig` (it uses the host
allowlist parser of `net.zig`). Section 4 compares keep and delete.

## 3. Line counts

| Area | Now | Removed | Added | After |
|---|---|---|---|---|
| server/src/policy and portability | 21 531 | 21 531 | 0 | 0 |
| server/src/access (new: table, rules, run{} scan, gate, tests) | 0 | 0 | ~2 270 (1 224 moved, ~600 new code, ~450 new tests) | ~2 270 |
| server/src/sandbox (recommended: delete) | 7 702 | 7 702 | 0 | 0 |
| settings/trust and its branches | ~1 870 | ~1 870 | ~50 | ~50 |
| per-tool fences and caller wiring (49 policy and 41 sandbox importers) | n/a | ~3 000 to 5 000 (estimate) | ~300 | n/a |

Old access code: about 31.1k lines; after: about 2.3k plus caller wiring. About 93 % less; about 96 % of the old
policy and sandbox lines go (all but the 1 224 moved lines). Each slice reports its real `git diff --stat`.

## 4. Sandbox for run{}: keep as opt-in, or delete

| | Keep as opt-in (default off) | Delete |
|---|---|---|
| Lines | ~7 300 kept (levels go: about 400) | 0 (move the `net.zig` allowlist parse, about 200 lines, to the vault) |
| Tests | ~75 kept; `macos_test.zig` runs only on macOS, bwrap tests need user namespaces | 0 |
| Upkeep | two OS backends (macOS `sandbox-exec` is a deprecated interface; Linux distributions restrict user namespaces), a relay subcommand, a network proxy with tokens, profile hide lists synced with the secret table, 41 importers | none |
| What it gives | run{} writes held to the workspace; a host allowlist for run{}; the model proxy and the external agent CLIs run with home secrets hidden | none; run{} reaches what the user reaches; the secret floor in run{} is the word scan only |

**Recommendation: delete `server/src/sandbox` entirely.** With the default off, few users turn it on, but every
change to run{}, the backend child, lsp or MCP must still keep both paths green on two OSes. The guard it gives is
narrow: run{} only, and not the native tools, which run in the server process. A user who needs isolation runs ymir
in a container or a VM, which covers every tool and costs ymir no code. Before the delete, `vault/egress.zig` gets
its own copy of the allowlist parse.

## 5. Slices

Each slice is red first (its new tests fail on the base) and runs `zig build check`, the named `-Dfilter` tests,
`zig build diff_lint -Dbase=<base>` and `zig fmt` on the changed files. Removed tests are deleted with their code;
no test guards a removed name.

| Slice | Change | Removed lines | Tests added | Tests deleted | Check |
|---|---|---|---|---|---|
| 1. Access module | `server/src/access/`: secret table, state lock, destructive list, rule list, run{} scan, full-access value; moves `rules.zig`, `action.zig`, `shell_tokens.zig`. No caller yet. | 0 | ~30: link, `..`, case, symlinked home, new file in a linked folder, link loop, hard link (owner-only mode), `.env.example`; each destructive item and a near miss (`push --force` vs `push`, `rm -rf ./build`); rule order and any deny; full access lifts (b) and (c), not (a) | 0 | `zig build test -Dfilter="access:"` |
| 2. Route to it | the agent gate, codemode io, harness file loads, fold, run{} call the access module; the card for asks; a lane ask is a deny | ~500 caller wiring | ~8: each tool (read, grep, query, edit, write, lsp, git, run{}) refuses `~/.ssh/config` with the same line | 0 | `access:` plus the codemode and runner filters |
| 3. Delete policy | all of `server/src/policy` but the moved files, the portability files, the policy wiring in runner, subagent, settings | 20 307 + ~2 000 | 0 | 194 in policy, 3 portability, and the caller tests of removed behavior (named policy, prerun, approval, section, inline code) in `agent_test.zig`, `runner_test.zig`, `process.zig`, `codemode_test.zig`, `settings/layers.zig`, `subagent/tools_test.zig` | `zig build check`, `zig build verify_table -Dbase=<base>` |
| 4. Delete fences | section 2.2 DELETE rows | ~600 | ~5: read{}, grep{}, query{}, edit{} and scout on an absolute path outside the project succeed | the confinement tests: `unified_read.zig` "confinement rejection", `file_helpers_test.zig` outside cases, `lsp_test.zig` "outside" count, `symbols.zig` link test, `subagent/tools_test.zig` out-of-project | codemode, scout, lsp, runner filters |
| 5. Delete trust | section 2.3; command keys from user scope only | ~1 870 | ~2: a project `rules` key and a project hook are ignored with a notice | 21 in `trust.zig`, 3 in `settings/files.zig` | settings and runner filters |
| 6. Delete sandbox | section 4; the allowlist parse moves to the vault; the switch is renamed | 7 702 + ~1 500 caller wiring | ~2: run{} runs unwrapped; `/ymir-access full` from an agent is refused | 82 in sandbox, the sandbox tests in `backend/child.zig`, `harness/procs_test.zig`, `runner_test.zig` | `zig build check`, runner and backend filters |
| 7. Docs | [how-ymir-works.md](../how-ymir-works.md#6-policy) section 6 rewritten as "Access"; the security doc; the settings table (`mode`, `sandbox`, `sandbox_level`, `sandbox_net` go; `rules` and the access switch come) | doc lines | 0 | 0 | `zig build doc_check` |

Slices 3 to 6 are independent after slice 2 and can run in parallel lanes, with care for shared files
(`runner/runner.zig`, `runner/session_catalog.zig`, `settings/table.zig`).

## 6. The full-access lane yw_4cdc496f04713cc1

Head dd9c44048, 2 commits, in review. It adds an access value (`confined`, `full`) to the codemode capability
profile, set from the sandbox switch in `session_catalog.zig` (session_access). With `full`, read, grep and edit
reach outside the root, and each outside path meets the hidden-path check.

In the new model reads and writes are free in every session, so `confined` has no meaning left. Keep:

- the idea of one access value per session, set only by the user, wired in `session_catalog.zig`: slice 1 owns it
  now, as the full-access switch;
- its tests of outside reads and edits: they move into slice 4 as the red tests.

**Recommendation:** do not merge the lane. Its plumbing into `unified_read`, `unified_grep` and `unified_edit` is
deleted again in slices 2 and 4. Close it with a pointer to this design.

## 7. Risks

- **Secret reach.** Every file that the table and the owner-only detection miss is readable, and the model can send
  it out through run{}, `http{}` or an MCP tool. World-readable tokens under unknown names are the gap.
- **run{} is unguarded.** With no sandbox, the word scan is the only check of a command; a path built at run time,
  a script file or a program that reads keys by itself passes. The UI and the docs must say this.
- **Self-change.** The state lock (c) stops an agent from editing its own rules; full access lifts (c), so under
  full access an agent can change settings. Acceptable: the user chose full access.
- **One place, one bug.** A fault in the access module opens every tool. The slice 1 tests cover each path form;
  slice 2 runs each tool against the same table.
- **Check to open race.** A link changed after the check must not redirect the open: open the resolved path with
  the safe open of `server/src/search/confine.zig`.
- **Names on macOS and Windows.** Case-insensitive file systems, Windows short names (`PROGRA~1`), junctions,
  drive-relative paths and alternate data streams (`file:stream`) must resolve before the match.
- **Wide walks.** grep or query from `/` or `~` must prune floor folders before the walk, not filter hits after.
- **Cloned repositories.** Without the trust gate, the user-scope rule for command keys (section 2.3) is the only
  guard against a repository that starts a command on open.
- **Lanes.** A child never gets full access that its parent does not have; the grant is explicit per start.
- **Prompt injection.** Files anywhere are read with no ask; their text can steer the model.
- **Lost roles.** Read-only reviewers and consultants are no longer enforced; their prompt says it. If needed, a
  role can carry a default rule line (`deny file.write **`) in the same rule list, with no new code.

## 8. What the independent review must check

1. One module decides access; a search for path checks outside `server/src/access/` finds only the KEEP rows of
   section 2.
2. The secret table is one list; the model proxy, the external agent hide list and the run{} scan read it.
3. The slice 1 tests cover link, `..`, case, symlinked home, new file in a linked folder, link loop, hard link and
   full access.
4. Full access lifts (b), (c) and user asks only; no code path lifts (a) without a user grant of one path.
5. An agent cannot turn full access on; a lane gets it only by an explicit parent grant, never when the parent
   lacks it.
6. A `rules` key and the command keys in a project or local file have no effect.
7. Each destructive item asks, and its near miss does not (no ask on `git push`, `rm -rf build/`).
8. No test names a removed symbol; the deleted tests are listed in each slice commit.
9. The refusal texts follow the model text reference; the goldens change in the same commit.
