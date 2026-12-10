# Access: free by default

Status: design, 2026-12-10, second version after review yw_95f7715394ef677c (5 blockers; section 9 maps each to its
answer). No code changes yet.

User decisions (12-10, lesson 363):

- Remove the OS sandbox and about 99 % of the policy code. Keep only the basics: configurable, and active only for
  critical things.
- Default: free. No read or write confinement in any tool, no per-tool path checks, no trust gate, no approval
  flows except for the critical set. Keep it simple.

The market puts an OS sandbox only around the shell, or runs local agents with no sandbox, allow all by default and
an ask on `.env`. Rejected: route the native tools (read, grep, query, edit) through a sandboxed shell. That loses
native speed and structured output and costs one process per call.

## 1. Target model

### 1.1 Default: free

read, grep, query, edit, write, lsp, git, scout and `run{}` reach any path that the user's account reaches. No tool
has its own path check, root fence, mode, role lock or workspace trust check. The only check is the access module,
`server/src/access/` (new; below "the access module"). Every tool call and every walk asks it.

### 1.2 The critical set (on by default, one module)

| Part | Decision | Lifted by full access | Lifted by a user rule or grant |
|---|---|---|---|
| (a) Secret floor | deny read and write | no | one path, by a user grant |
| (b) Destructive actions | ask | yes | yes (`allow` line) |
| (c) ymir state | deny write | yes | yes (`allow` line) |
| (d) Access config | deny write | **no** | **no** |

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
- Detected by mode: a path in a dot entry of the home that only its owner can read
  (`server/src/platform/secrets.zig:private_of`). This covers only paths under the home's dot entries
  (`server/src/platform/secrets.zig:99`): it catches a key under a name the table misses, not a link or a copy
  elsewhere.
- Detected by identity: at session start the module records the device and inode of each regular file under the
  table entries (bounded, as the secrets scan is now) and checks the opened handle's device and inode before it
  returns bytes. This catches a hard link to a key anywhere. A key made after the scan is caught by its path; a hard
  link to it is caught after the next scan (a change of a floor folder's time starts one).
- Commands: `security find-*-password` and `security dump-keychain`.

**(b) Destructive actions (ask).** Short on purpose:

1. A force push: `git push --force`, `-f`, `--force-with-lease`, or a `+` refspec.
2. On the main checkout (not a lane worktree): `git reset --hard`, `git clean` with `-f`, `git checkout -- .`,
   `git restore .`, `git stash drop` and `git stash clear`.
3. A recursive delete (`rm -r`, `rm -rf`, `find -delete`, a tool delete of a folder) whose target is `/`, the home,
   the repository root, a `.git` folder, or a folder above one of them.
4. Raw disk tools: `dd` with `of=/dev/...`, `mkfs*`, `diskutil erase*`.

**(c) ymir state (deny write).** The session and project databases and the settings files other than (d).

**(d) Access config (deny write, never lifted).** The full-access switch, the rule list, the secret grants and the
per-repository process confirmations (section 1.9). They live in one user-scope file, `<state>/access.json`, and
nowhere else: `rules`, `secret_grants`, `policy_grants` and `sandbox` leave `settings.json`. Section 1.8 says how a
change takes effect.

### 1.3 Configurable: one rule list

One ordered list in `<state>/access.json`, user scope only:

```json
{ "rules": [
  { "deny": "file.read ~/work/clients/**" },
  { "ask": "exec terraform apply *" },
  { "allow": "exec git push --force-with-lease *" }
] }
```

- The first matching line decides, but any matching `deny` wins over an `allow`.
- An `allow` can lift a (b) or (c) item; nothing lifts (a) but a user grant of one path; nothing lifts (d).
- A `rules` key in a project, local or session settings file is ignored, with one notice line. A repository cannot
  loosen or tighten the list.
- The matcher is a copy of `server/src/policy/rules.zig` (globs, words) in the access module.

### 1.4 Full access

One switch per session or run: `/ymir-sandbox off` today, renamed `/ymir-access full|default` (the old command stays
as an alias for one release). Only the user flips it; an agent call that turns it on is refused, as
`server/src/runner/runner.zig:5958` refuses an agent's `off` now. The header shows `full access`. A lane gets it
only when its parent has it and the start grants it explicitly.

Full access lifts (b), (c) and the user's `ask` lines. It keeps (a), (d) and the user's `deny` lines.

Should full access also lift the secret floor? **Recommendation: no.** The floor is the only part that guards
against an exfiltration that the user cannot undo, and no normal coding task needs a key file. A user who needs one
path grants it once: the user names the path, the agent never does. Lifting the floor with a session switch makes
one click expose every key on the machine.

### 1.5 run{}

The access module checks `run{}` too: a scan of the command words and redirects (a copy of
`server/src/policy/shell_tokens.zig`) finds path words for (a), (c) and (d) and the commands of (b). This is best
effort, stated in the UI and the docs:

- a path built at run time, a script file, or a program that opens keys by itself is not seen;
- a word that names an ancestor of a floor folder (`grep -r x ~`, `tar czf a.tgz ~`, `rsync -a ~/ host:`,
  `find / -name id_rsa`) cannot be pruned inside the program. The scan refuses a recursive reader or archiver
  (`grep -r`, `rg`, `find`, `tar`, `zip`, `rsync`, `cp -r`) whose path word is `/`, the home or an ancestor of a floor
  folder, with the line "a walk over ~ reads its secrets; name a folder below it". Any other program on such a word
  passes.

### 1.6 Walks

One rule: **a walk never enters a floor folder.** One place: `access.walk_excludes(root)` in the access module gives
the real paths of the floor entries under `root` (empty for a root under no floor entry, which is the common case:
a project). Every walker takes its excludes from this call and from no other list:

| Walker | How it applies the excludes |
|---|---|
| `server/src/codemode/unified_grep.zig` builtin walk | skips an excluded folder before it opens it |
| fff index (`try_fff_discover`, `server/src/codemode/unified_grep.zig:628`) | the index root's excludes; a hit under one is dropped before the read |
| rg backend | one `--glob '!<path>/**'` per exclude |
| `server/src/scout/file_query.zig:718` walk_directory, `server/src/scout/repo_query.zig`, `server/src/scout/tree.zig` | skip, as the builtin walk |
| `server/src/runner/symbols.zig`, `server/src/harness/read_defs.zig` | skip |
| lsp workspace symbols | a hit under an exclude is dropped; the language server's own reads are outside ymir (best effort, as run{}) |

This replaces today's refusal of a search from a folder that holds the home (`server/src/policy/check.zig:2118`)
and `server/src/policy/gate.zig:search_excludes`. Test: a fixture home with `.ssh/id_test` and `src/a.txt`, both
holding the word `needle`; grep (builtin, fff, rg), query `files`, scout and the symbol walk from the fixture home
find `src/a.txt` and never `.ssh/id_test`.

### 1.7 Asks

An ask in the main session opens the user's card (the existing `request/approval` wire method). A lane has no
approval chain: its ask is a deny with the reason and the line "ask your parent; the user can allow it". The parent
repeats the action or asks the user. The subagent approval table goes.

### 1.8 Self-escalation

With no OS sandbox, `run{}` writes any file the user can write. Today the switch, the grants and the rules live in
settings files that the server reads again on a change: `server/src/sandbox/admission.zig:19-23` and `:56-79` read
`sandbox` again on each command; `server/src/runner/runner.zig:5965` writes the switch and
`server/src/runner/runner.zig:3338-3379` the grants into session or project files. An agent could write those files
and give itself full access or a grant.

The fix, in three parts:

1. **Never lifted.** (d) covers `<state>/access.json` for every tool and the run{} scan, also under full access.
2. **No silent reload.** The module reads `access.json` once at start. After that a change takes effect only through
   a user wire call (`/ymir-access`, a grant card's Allow, a settings write of the access keys from a drive client
   with a user author) which writes the file and the module's memory together. A change on disk that the module did
   not write is not applied: the module shows one card, "access settings changed on disk: apply?", and applies the
   file only on the user's Allow. A file that does not parse keeps the values in memory.
3. **Lanes.** A lane's access comes from its parent at start; a lane cannot write `access.json` (d) or call the user
   wire methods.

**The limit.** A local client of the server socket counts as the session's user
(`server/src/host/host.zig:2001`: a local drive client may call the admin methods). Code that runs in `run{}` with
the user's rights can connect to that socket, or edit `access.json` with a path that the word scan does not see,
and answer "apply" by the same route. No check inside the server process is a boundary against such code: only an
OS sandbox, a separate OS user or a container is. This design stops the model's tools and the visible run{} words;
it does not stop a program written to escape. The docs state this.

### 1.9 Project keys that start a process

Today an untrusted tree drops every project key that is not one of eight security keys
(`server/src/settings/layers.zig:1531-1549`), and other routes check the trust on their own. Without the trust
gate, a cloned repository could start a process on open through these routes:

| Route | Where |
|---|---|
| `languages` (language servers, formatters) | `server/src/settings/table.zig:568` |
| `checks`, `gate` (check commands) | `server/src/settings/table.zig:504`, `:505` |
| `env` (for example `PATH`, `LD_PRELOAD` of every child) | `server/src/settings/table.zig:436` |
| `roots_file` and `.ymir/roots.d` (library roots, run by bash) | `server/src/settings/table.zig:447`, `server/src/runner/process.zig:5210` |
| `backends` (executable path of an agent CLI) | `server/src/settings/table.zig:640` |
| `auto_download` (compiles grammars) | `server/src/settings/table.zig:589` |
| Claude project settings, CLAUDE.md, `.mcp.json` (hooks run commands) | `server/src/runner/claude.zig:182-185` |
| MCP servers of the project | `server/src/mcp/config.zig:483` (its own per-server trust bit) |
| Workflow files | `server/src/runner/coordination.zig:12088` |

The simplest rule: **a project or local key that starts a process is read only after one user confirmation per
repository.** The table marks these keys with one field (`starts_process`); the routes without a key (Claude
sources, workflow files, project MCP servers) ask the same confirmation. The confirmation is a card at the first use
("this repository's settings start programs: allow?"), stored per canonical repository root in `access.json` (d),
so a repository cannot confirm itself. Every other project key applies with no confirmation. This replaces the
trust store, `/ymir-trust` and `--trust-save` with one list and one card. The MCP per-server trust bit stays, as it
is per server, not per tree.

### 1.10 External agent CLIs

Today the external agents get their limits from the OS sandbox and from Claude's own permission settings:

| Lever | Where | After |
|---|---|---|
| Model proxy profile: hides the project, the state and the floor folders from the proxy process | `server/src/backend/child.zig:425-454` (model_proxy_profile) | gone with the sandbox |
| Claude hide list from the floor | `server/src/runner/claude_catalog.zig:198-219` | gone with the sandbox |
| agy argv `--dangerously-skip-permissions` | `server/src/backend/products.zig:179` | drop the flag; agy's permission requests go to the access module |
| Claude permission JSON (deny and ask lists from the policy layers, `disableBypassPermissionsMode`) | `server/src/runner/claude_settings.zig:40-84` | built from the access module: (a) and (d) as deny entries, (b) and the user's asks as ask entries |
| Claude permission prompt (`can_use_tool` over `--permission-prompt-tool stdio`) | `server/src/runner/claude.zig:1326` | answered by the access module for the tool input's paths and command words |
| Claude untrusted sources (`--setting-sources user`, `--strict-mcp-config`) | `server/src/runner/claude.zig:182-185` | kept, keyed by the confirmation of section 1.9 |

What is lost, plainly: the OS no longer hides the floor folders from the external CLIs and the model proxy. Their
file tools meet the access module through their permission requests; their shell tools meet only the word scan, as
ymir's own run{} does. Decision 12-05 ([agy is a proxy](../lessons/decisions/agy-is-a-proxy-its-sandbox-equals-ymir-s-own.md))
asks that agy get no more access than ymir's own runs. This holds: ymir's run{} also loses the OS sandbox, and both
meet the same table. It no longer holds in the stronger sense that the OS enforced it. If agy cannot route its file
reads through permission requests (to check in slice 3), agy runs only under full access, with a notice; the design
keeps no OS profile for it alone. The user confirms this change to decision 12-05 before slice 6.

### 1.11 Model-facing text

The refusals follow [model-text.md](../architecture/model-text.md#errors-and-the-failed-run-calls-table): a
`[tool error: TOOL]` block, one line per path or command. Proposed lines:

```text
~/.ssh/id_ed25519: a secret (~/.ssh); ymir does not read or write it
git push --force: a force push; the user must allow it
.ymir/settings.json: ymir state; only the user changes it
~/.ymir/access.json: access settings; only the user changes them, with /ymir-access
grep -r ~: a walk over ~ reads its secrets; name a folder below it
```

The goldens in `server/src/codemode/testdata/codemode_text/golden.jsonl` change in the same commit as the text.
The `<security_policy>` block in the system text goes; the refusal lines explain themselves.

## 2. Inventory

DELETE: goes away. COPY: slice 1 copies it into the access module; the original goes when its last importer does.
CHANGE: stays, rewired. KEEP: stays. Lines and tests at base 683dbe269; tests are `test "..."` blocks.

### 2.1 server/src/policy (21 071 lines, 202 tests) and the portability files (460 lines, 3 tests)

| File | Lines | Tests | Guards | Mark |
|---|---|---|---|---|
| `action.zig` | 182 | 1 | action kinds | COPY (trimmed: read, write, exec, git), then DELETE |
| `rules.zig` | 482 | 7 | glob and word matcher, `env_file` | COPY, then DELETE |
| `shell_tokens.zig` | 560 | 0 | command words, redirects, here-docs | COPY, then DELETE |
| `root.zig` | 47 | 0 | exports | DELETE |
| `check.zig` | 2 289 | 0 | the one check, path locks, secret table, PowerShell scan | DELETE |
| `check_test.zig` | 2 653 | 40 | tests of check.zig | DELETE |
| `layers.zig` | 1 242 | 0 | floor, layers, modes, roles, `floor_paths` | DELETE |
| `gate.zig` | 1 700 | 0 | the gate | DELETE (a gate of about 200 lines in the access module) |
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

All 21 531 lines and 205 tests go; the access module holds the 1 224 copied lines and 8 copied tests.

### 2.2 Per-tool fences and walks outside policy

| Place | Guards | Mark |
|---|---|---|
| `server/src/codemode/file_helpers.zig:604` outside | absolute, `..` or drive paths | DELETE |
| `server/src/codemode/unified_edit.zig:995`, `:1094` | edit outside the project | DELETE |
| `server/src/codemode/unified_read.zig:379`-`:407` | read{} relative to the root only | DELETE the fence |
| `server/src/codemode/unified_grep.zig:361`-`:380` | grep{} root only | DELETE the fence; walk excludes from the module |
| `server/src/codemode/capability.zig:54` check, `:112` hidden, `:136` write | codemode io effects | CHANGE: call the module |
| `server/src/codemode/capability.zig:148` env_secret | `os.getenv` of credential names | KEEP |
| `server/src/subagent/start_scout.zig:778` outside_refusal, `:824` inside, `:834` outside | scout paths outside its roots | DELETE |
| `server/src/runner/query_session.zig:387`, `:430` | `.unconfined` refusal | DELETE the refusal; keep the clean form |
| `server/src/runner/coordination.zig:2912`, `:2986`, `:3096`; `server/src/runner/query_sql.zig:2637`, `:2662` | callers of the above | DELETE the refusal branches |
| `server/src/lsp/client.zig:2999` | workspace symbols outside the project left out | CHANGE: walk excludes only |
| `server/src/runner/symbols.zig:423` | symbols do not follow a link out | CHANGE: walk excludes |
| `server/src/harness/read_defs.zig:1711` | defs folder outside the project | CHANGE: walk excludes |
| `server/src/scout/file_query.zig:718`, `server/src/scout/repo_query.zig`, `server/src/scout/tree.zig` | root-relative walks | CHANGE: walk excludes |
| `server/src/harness/files.zig:2580`, `:5549`; `server/src/agent/fold_file.zig:38` | file loads ask the gate | CHANGE: call the module |
| `server/src/search/confine.zig` | safe open: no FIFO, link checks | KEEP the safe open; drop its use as a root fence |
| `server/src/runner/runner.zig:5941` sandbox_command | the switch | CHANGE: `/ymir-access`, writes `access.json` |
| `server/src/runner/runner.zig:5981` sandbox_level_command | levels | DELETE |
| `server/src/runner/runner.zig:3341` store_secret_grant | grants into settings files | CHANGE: grants into `access.json` |
| `server/src/lsp/client.zig:2590`, `server/src/agent/focus.zig:693`, `server/src/runner/runner.zig:8063`, `server/src/workflow/project_workflows.zig:179` | root choice, focus signal, lane worktree place, workflow source | KEEP (not fences) |

### 2.3 External agents

| Place | Guards | Mark |
|---|---|---|
| `server/src/backend/child.zig:401-497` model_proxy_profile | OS hide list of the model proxy | DELETE (slice 6) |
| `server/src/runner/claude_catalog.zig:190-219` | OS hide list of Claude | DELETE (slice 6) |
| `server/src/backend/products.zig:179` | agy runs with `--dangerously-skip-permissions` | CHANGE: drop the flag (slice 3) |
| `server/src/runner/claude_settings.zig:44` build | Claude deny and ask lists from the layers | CHANGE: from the module (slice 2) |
| `server/src/runner/claude.zig:1319` control_request | Claude `can_use_tool` answered by the policy | CHANGE: the module answers (slice 2) |
| `server/src/runner/claude.zig:182-185` | untrusted Claude sources | CHANGE: keyed by the 1.9 confirmation (slice 5) |

### 2.4 Trust gate

| Place | Lines | Tests | Mark |
|---|---|---|---|
| `server/src/settings/trust.zig`, `trust_usage.txt` | 1 721 | 21 | DELETE |
| `server/src/settings/layers.zig:1531-1549` and the untrusted branches of `server/src/settings/files.zig` | about 150 | 3 | CHANGE: the `starts_process` rule |
| `server/src/runner/coordination.zig:12088`, `server/src/runner/process.zig:5210` | trust checks of workflow files and library roots | CHANGE: the confirmation |

### 2.5 server/src/sandbox (7 702 lines, 82 tests)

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

41 files outside the folder import it: the run{} harness (`server/src/harness/bash.zig`,
`server/src/harness/procs.zig`), the backend child and descriptor, lsp, MCP stdio, tool installs, checks, the runner
and `server/src/vault/egress.zig` (it uses the host allowlist parse of `net.zig`).

## 3. Line counts

| Area | Now | Removed | Added | After |
|---|---|---|---|---|
| server/src/policy and portability | 21 531 | 21 531 | 0 | 0 |
| server/src/access (new: table, rules, run{} scan, walks, gate, config file, tests) | 0 | 0 | ~2 500 (1 224 copied, ~700 new code, ~550 new tests) | ~2 500 |
| server/src/sandbox (recommended: delete) | 7 702 | 7 702 | 0 | 0 |
| settings/trust and its branches | ~1 870 | ~1 870 | ~120 | ~120 |
| per-tool fences, external agents and caller wiring (49 policy and 41 sandbox importers) | n/a | ~3 000 to 5 000 (estimate) | ~400 | n/a |

Old access code: about 31.1k lines; after: about 2.6k plus caller wiring, about 92 % less. Each slice reports its
real `git diff --stat`.

## 4. Sandbox for run{}: keep as opt-in, or delete

| | Keep as opt-in (default off) | Delete |
|---|---|---|
| Lines | ~7 300 kept (levels go: about 400) | 0 (the `net.zig` allowlist parse, about 200 lines, moves to the vault) |
| Tests | ~75 kept; `macos_test.zig` runs only on macOS, bwrap tests need user namespaces | 0 |
| Upkeep | two OS backends (macOS `sandbox-exec` is a deprecated interface; Linux distributions restrict user namespaces), a relay subcommand, a network proxy with tokens, hide lists synced with the secret table, 41 importers | none |
| What it gives | run{} writes held to the workspace; a host allowlist for run{}; the model proxy and Claude run with the floor hidden; a real boundary against code in run{} (section 1.8 limit) | none of these; section 1.10 states the loss for external agents |

**Recommendation: delete `server/src/sandbox` entirely.** With the default off, few users turn it on, but every
change to run{}, the backend child, lsp or MCP must keep both paths green on two OSes. A user who needs a real
boundary runs ymir in a container, a VM or as a separate OS user, which covers every tool and costs ymir no code.
The cost is the loss in sections 1.8 and 1.10; the user confirms it before slice 6.

## 5. Slices

Each slice is green alone: red tests first, then `zig build check`, the named `-Dfilter` tests,
`zig build diff_lint -Dbase=<base>` and `zig fmt` on the changed files. A test of removed behavior goes in the
slice that removes the behavior; no test guards a removed name.

1. **Access module, no callers.** New `server/src/access/`: the secret table with paths and identities, (b), (c),
   (d), the rule list and `access.json`, the run{} scan, `walk_excludes`, full access. It copies `rules.zig`,
   `action.zig` and `shell_tokens.zig` and moves no file, so every importer still builds.
   Tests (about 40): link, `..`, case, symlinked home, new file in a linked folder, link loop, hard link outside the
   home (identity), `.env.example`; each (b) item and its near miss (`git push`, `rm -rf ./build`); rule order and
   any deny; full access lifts (b), (c) and asks, not (a) or (d); a grant opens one path only; (d) refuses a write to
   `access.json` under full access; a disk change of `access.json` is not applied until confirmed; the scan finds
   redirects, here-docs and `grep -r ~`; `walk_excludes` of a fixture home.
   Removed: 0. Check: `zig build test -Dfilter="access:"`.
2. **The gate switch.** The agent gate, the codemode pre-run and io, harness file loads, the fold, run{}, Claude's
   permission JSON and `can_use_tool` call the module, not `server/src/policy/check.zig`. Asks: the main card; a
   lane's ask is a deny. Lane full access comes from the parent's grant at start. `/ymir-access`, grants and rules
   write `access.json`; the `rules`, `secret_grants`, `policy_grants` and `sandbox` keys leave the settings table.
   Tests added: lane ask is a deny with the parent line; a lane without the grant has no full access; a lane with a
   parent grant has it; a grant card's Allow opens one path; run{} of `cat ~/.ssh/id` is refused; run{} writing
   `access.json` is refused under full access; a project `rules` key is ignored with a notice; Claude's settings JSON
   lists the floor. Tests deleted: the caller tests of the old gate's behavior (prerun, approval chain, modes,
   roles, `<security_policy>`, inline code) in `server/src/agent/agent_test.zig`, `server/src/runner/runner_test.zig`,
   `server/src/runner/process.zig`, `server/src/codemode/codemode_test.zig`, `server/src/settings/layers.zig`,
   `server/src/subagent/tools_test.zig`, `server/src/runner/claude_settings_test.zig`; each is listed by name in the
   commit. Removed: about 1 500 lines of wiring and tests. Check: `access:`, codemode, runner, agent and settings
   filters.
3. **Fences and walks.** Delete the section 2.2 fences; every walker takes `walk_excludes`; agy drops
   `--dangerously-skip-permissions` and its permission requests go to the module (or agy needs full access, 1.10).
   Tests added: read{}, grep{}, query{}, edit{}, write{}, lsp, git and scout on an absolute path outside the project
   succeed; each refuses `~/.ssh/config` with the same line; the walk fixture of 1.6 for builtin, fff, rg, query,
   scout and symbols. Tests deleted: `server/src/codemode/unified_read.zig` "confinement rejection",
   the outside cases of `server/src/codemode/file_helpers_test.zig`, the outside count of
   `server/src/lsp/lsp_test.zig`, the link test of `server/src/runner/symbols.zig`, the out-of-project case of
   `server/src/subagent/tools_test.zig`. Removed: about 600 lines. Check: codemode, scout, lsp, runner filters.
4. **Delete policy.** After slices 2 and 3 no file imports `server/src/policy`; a search proves it. Delete the
   folder and the portability files. Tests deleted: the 205 in those files. Removed: 21 531 lines. Check:
   `zig build check`, `zig build verify_table -Dbase=<base>`.
5. **Trust to one confirmation.** The `starts_process` field and the card of 1.9; delete the trust store,
   `/ymir-trust` and `--trust-save`. Tests added: a project `languages` entry starts no server before the
   confirmation and starts it after; a project hook in Claude's project settings does not load before it; the
   confirmation is stored in `access.json` and a repository's own file cannot add it. Tests deleted: the 21 in
   `server/src/settings/trust.zig` and the trust cases of `server/src/settings/files.zig`. Removed: about 1 800 lines.
   Check: settings and runner filters.
6. **Delete sandbox.** After the user confirms 1.8, 1.10 and the change to decision 12-05. The allowlist parse moves
   to the vault; the model proxy and Claude hide lists go. Tests added: run{} runs unwrapped; the model proxy starts
   with no OS profile. Tests deleted: the 82 in the folder and the sandbox tests of `server/src/backend/child.zig`,
   `server/src/harness/procs_test.zig`, `server/src/runner/runner_test.zig`. Removed: 7 702 plus about 1 500 lines of
   wiring. Check: `zig build check`, runner and backend filters.
7. **Docs.** [how-ymir-works.md](../how-ymir-works.md#6-policy) section 6 rewritten as "Access"; the security doc;
   the settings table. Check: `zig build doc_check`.

Slices 4, 5 and 6 are independent after slice 3; shared files (`server/src/runner/runner.zig`,
`server/src/runner/session_catalog.zig`, `server/src/settings/table.zig`) need care in parallel lanes.

## 6. The full-access lane yw_4cdc496f04713cc1

Head dd9c44048, 2 commits, in review. It adds an access value (`confined`, `full`) to the codemode capability
profile, set from the sandbox switch in `server/src/runner/session_catalog.zig` (session_access). With `full`, read,
grep and edit reach outside the root, and each outside path meets the hidden-path check.

In the new model reads and writes are free in every session, so `confined` has no meaning left. Keep:

- the idea of one access value per session, set only by the user: slice 1 owns it as the full-access switch;
- its tests of outside reads and edits: they move into slice 3.

**Recommendation:** do not merge the lane. Its plumbing into `unified_read`, `unified_grep` and `unified_edit` is
deleted again in slice 3. Close it with a pointer to this design.

## 7. Risks

- **Secret reach.** A file that the table, the mode detection and the identity set miss is readable, and the model
  can send it out through run{}, `http{}` or an MCP tool.
- **Code in run{}.** No OS sandbox: a program in run{} can read keys, edit `access.json` or drive the server socket
  (section 1.8). The word scan is best effort.
- **External agents.** No OS hiding for the model proxy and Claude (section 1.10).
- **One place, one bug.** A fault in the access module opens every tool. Slice 1 covers each path form; slice 3
  runs each tool against the same table.
- **Check to open race.** A link changed after the check must not redirect the open: the safe open of
  `server/src/search/confine.zig` plus the identity check on the opened handle.
- **Names on macOS and Windows.** Case-insensitive file systems, Windows short names (`PROGRA~1`), junctions,
  drive-relative paths and alternate data streams (`file:stream`) must resolve before the match.
- **Cloned repositories.** The `starts_process` list must stay complete; a new key that starts a process without
  the field is a hole. The settings table test fails when a key of kind `languages`, `file` or `backends` lacks it.
- **Lanes.** A child never gets full access that its parent does not have; the grant is explicit per start.
- **Prompt injection.** Files anywhere are read with no ask; their text can steer the model.
- **Lost roles.** Read-only reviewers and consultants are no longer enforced; if needed, a role carries a default
  rule line (`deny file.write **`) in the same list, with no new code.

## 8. What the independent review must check

1. One module decides access; a search for path checks outside `server/src/access/` finds only KEEP rows.
2. One secret table; the Claude permission JSON, the run{} scan and the walks read it.
3. The slice 1 tests cover link, `..`, case, symlinked home, new file in a linked folder, link loop, hard link and
   full access.
4. Full access lifts (b), (c) and user asks only; nothing lifts (d); only a user grant of one path lifts (a).
5. No disk change of `access.json` takes effect without a user wire call or a confirmation.
6. Every walker takes `walk_excludes`; the walk fixture passes for each backend.
7. Every project key that starts a process has `starts_process`; the confirmation is stored only in `access.json`.
8. Each slice is green alone; no test names a removed symbol; deleted tests are listed per commit.
9. The refusal texts follow the model text reference; the goldens change in the same commit.

## 9. Review yw_95f7715394ef677c: blockers and answers

| Blocker | Answer |
|---|---|
| 1. Self-escalation through settings files re-read on change | (d) access config, never lifted; one file; no silent reload; the socket limit stated (1.2, 1.8) |
| 2. External agent levers missing; agy skips permissions; decision 12-05 | rows in 2.3; slice work in slices 2, 3, 5, 6; the loss and the 12-05 change stated (1.10) |
| 3. Hard-link claim false; wide walks | the mode detection scoped to home dot entries; an identity set for hard links; one walk rule and one place with a test; run{} ancestor words best effort (1.2, 1.5, 1.6) |
| 4. Untrusted tree drops all non-security keys; process keys not listed | every route listed; one `starts_process` rule and one confirmation per repository (1.9) |
| 5. Slice order | slice 1 copies, moves nothing; the gate switch before the fences; per-tool tests with the fences; caller tests with the slice that removes the behavior; the project rules test when the list goes live (slice 2); new tests for lane ask, lane full access, grant, state lock, config lock and the run{} scan (5) |
