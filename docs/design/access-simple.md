# Access: free by default

Status: design, 2026-12-10, seventh version (fifth review yw_abe40eb7a325a038 and sixth review
yw_c0673aa29d667827 also answered; part (e) follows `docs/design/vault-lean.md` section 6.4). Review yw_95f7715394ef677c (5 blockers), re-review
yw_01a0cf39c2469581 (4 blockers), third review yw_4ec3b6d0f1325424 (2 blockers) and fourth review
yw_f1d9c57ef3bf4fd6 (4 blockers) are answered; section 9 maps each
blocker to its answer. No code changes yet.

User decisions (12-10, lessons 363 and 367):

- Remove the OS sandbox and about 99 % of the policy code. Keep only the basics: configurable, and active only for
  critical things.
- Default: free. No read or write confinement in any tool, no per-tool path checks, no trust gate, no approval
  flows except for the critical set. Keep it simple.
- `server/src/lsp` is deleted by its own cut (lesson 367); MCP stays.

The market puts an OS sandbox only around the shell, or runs local agents with no sandbox, allow all by default and
an ask on `.env`. Rejected: route the native tools (read, grep, query, edit) through a sandboxed shell. That loses
native speed and structured output and costs one process per call.

## 1. Target model

### 1.1 Default: free

read, grep, query, edit, write, git, scout and `run{}` reach any path that the user's account reaches. No tool has
its own path check, root fence, mode, role lock or workspace trust check. The only check is the access module,
`server/src/access/` (new; below "the access module"). Every tool call and every walk asks it.

### 1.2 The critical set (on by default, one module)

| Part | Decision | Lifted by full access | Lifted by a user rule or grant |
|---|---|---|---|
| (a) Secret floor | deny read and write | no | one path, by a user grant |
| (b) Destructive actions | ask | yes | yes (`allow` line) |
| (c) ymir state | deny write | yes | yes (`allow` line) |
| (d) Access config | deny write | **no** | **no** |
| (e) Credential egress | deny unless the host is on the list of the secret | no | no: only `ymir-server vault set` by the user changes the list |

**(a) Secret floor.** One table. The match is case insensitive, on the given path after a lexical clean (`~`, `.`,
`..`) and on the real path (links resolved). For a new file the real parent plus the name is matched. A path that
does not resolve (link loop, too deep) is denied.

- Home (`~` and the account home): `.ssh`, `.gnupg`, `.aws`, `.azure`, `.config/gcloud`, `.kube/config`,
  `.docker/config.json`, `.netrc`, `.git-credentials`, `.config/gh/hosts.yml`, `.npmrc`, `.pypirc`,
  `.cargo/credentials*`, `.password-store`, `.local/share/keyrings`, `Library/Keychains`,
  `.claude/.credentials.json`, `.codex/auth.json`.
- ymir: `~/.ymir/credentials*`, `~/.ymir/env*`, `~/.ymir/*.env`, the vault files and the auth store in the state
  folder.
- Any folder (name patterns): `.env*` that is not a sample (`.example`, `.sample`, `.template`, `.dist`), as
  `server/src/policy/rules.zig:env_file` does now; `.netrc`, `.npmrc`, `.pypirc` and `.git-credentials` by name.
- Detected by mode: a path in a dot entry of the home that only its owner can read
  (`server/src/platform/secrets.zig:private_of`). This covers only paths under the home's dot entries
  (`server/src/platform/secrets.zig:99`): it catches a key under a name the table misses, not a link or a copy
  elsewhere.
- Detected by identity: at host start the module records the device and inode of each regular file under the
  table's home entries (bounded, as the secrets scan is now). `check_path` stats the path (links followed) and
  matches its device and inode against this set for every tool path, every walk entry and every rg or fff hit; a
  tool that opens the file also matches the opened handle before it returns bytes. This catches a hard link to a
  key anywhere, also one that rg or fff opened by themselves. A key made after the scan is caught by its path; a
  hard link to it is caught after the next scan (a change of a floor folder's time starts one).
- Commands: `security find-*-password` and `security dump-keychain`.

**(b) Destructive actions (ask).** Short on purpose:

1. A force push: `git push --force`, `-f`, `--force-with-lease`, or a `+` refspec.
2. On the main checkout (not a lane worktree): `git reset --hard`, `git clean` with `-f`, `git checkout -- .`,
   `git restore .`, `git stash drop` and `git stash clear`.
3. A recursive delete (`rm -r`, `rm -rf`, `find -delete`, a tool delete of a folder) whose target is `/`, the home,
   the repository root, a `.git` folder, or a folder above one of them.
4. Raw disk tools: `dd` with `of=/dev/...`, `mkfs*`, `diskutil erase*`.

**(c) ymir state (deny write).** The session and project databases and the settings files other than (d).

**(d) Access config (deny write, never lifted).** The rule list, the secret grants and the per-repository process
confirmations (section 1.9). The host owns them: it keeps the applied values in memory and in one row of the host
state database, and mirrors them to one user-scope file, `<state>/access.json`, that the user can read and edit.
Runners never open the file. `rules`, `secret_grants`, `policy_grants` leave `settings.json` in slice 2; `sandbox`
leaves it in slice 4. The full-access switch is not in (d): it is session memory (1.4). Section 1.8 says how a
change takes effect.

**(e) Credential egress (list check, no card).** Decision (main, with `docs/design/vault-lean.md` section 6.3): a
request with `vault_secret` is sent only when the URL host and port are on the list of that name; any other case (an
unknown name, a host that is not listed, plain HTTP) is a deny, not a question. There is no card: the host list the
user types at `ymir-server vault set NAME --hosts ...` is the user approval. Full access does not lift it. The egress
entry of the access module is the list check and one `access_event` row per `vault_secret` request, sent or refused,
with the decision as a closed enum (`sent`, `unknown_name`, `host_not_listed`, `encoding_refused`) and no free text,
so no redactor. `http{}` is its only caller; about 40 lines.

### 1.3 Configurable: one rule list

One ordered list in (d), user scope only, shown in `<state>/access.json`:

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

One switch per session: `/ymir-sandbox off` today, renamed `/ymir-access full|default` (the old command stays as an
alias for one release). It lives only in the host's memory for that session; no file holds it, and it ends with the
session or a host restart. The host sends it to the session's runner at start and on each change. Only the user
flips it; an agent call that turns it on is refused, as `server/src/runner/runner.zig:5958` refuses an agent's
`off` now. The header shows `full access`. A lane gets it only when its parent has it and the start grants it
explicitly.

Full access lifts (b), (c) and the user's `ask` lines. It keeps (a), (d), (e) and the user's `deny` lines.

Should full access also lift the secret floor? **Recommendation: no.** The floor is the only part that guards
against an exfiltration that the user cannot undo, and no normal coding task needs a key file. A user who needs one
path grants it once: the user names the path, the agent never does. Lifting the floor with a session switch makes
one click expose every key on the machine.

### 1.5 run{}

The access module checks `run{}` too: a scan of the command words and redirects
(`server/src/shell/tokens.zig`, a copy of `server/src/policy/shell_tokens.zig`; section 2.1) finds path words for (a), (c) and (d) and the commands of (b). This is best
effort, stated in the UI and the docs:

- a path built at run time, a script file, or a program that opens keys by itself is not seen;
- a word that names an ancestor of a floor folder (`grep -r x ~`, `tar czf a.tgz ~`, `rsync -a ~/ host:`,
  `find / -name id_rsa`) cannot be pruned inside the program. The scan refuses a recursive reader or archiver
  (`grep -r`, `rg`, `find`, `tar`, `zip`, `rsync`, `cp -r`) whose path word is `/`, the home or an ancestor of a floor
  folder, with the line "a walk over ~ reads its secrets; name a folder below it". Any other program on such a word
  passes.

### 1.6 Walks

One rule: **no walker returns a path that the access module denies.** One place: `access.check_path(path, .read)`,
the same call every tool makes. It matches the path forms and the identity (device and inode from a stat) of
1.2 (a), so a walker needs no open handle to catch a hard link. The floor has folders, single files, name patterns (`.env*` anywhere, `.netrc`,
`.npmrc`), mode-detected entries and grants, so a folder list alone is not enough. Each walker applies the rule so:

| Walker | How |
|---|---|
| builtin walk (`server/src/codemode/unified_grep.zig`, `server/src/scout/file_query.zig:718` walk_directory, `server/src/scout/repo_query.zig`, `server/src/scout/tree.zig`, `server/src/runner/symbols.zig`, `server/src/harness/read_defs.zig`) | asks `check_path` per entry before it opens it; a denied folder is not entered, a denied file is not read |
| rg | a prefilter from `access.rg_globs(root)`: one `--glob '!<name>'` per name pattern (with the samples allowed again) and one `--glob '!<path>/**'` per floor folder under the root; then each hit path asks `check_path` before its lines return |
| fff (`try_fff_discover`, `server/src/codemode/unified_grep.zig:628`) | each hit path asks `check_path` before its lines return |
| query `files` and other listings | each row path asks `check_path` |

Cost of the identity check: one `stat` per walk entry, and one per distinct hit file per search, kept in a
per-search cache keyed by path; never one per hit line. A grep with 2 000 hit lines in 40 files costs 40 stats.

rg and fff open files themselves: the prefilter keeps rg from most floor files, and the per-hit check (path and
identity) keeps any floor bytes from reaching the model, also through a hard link inside the tree. Today `server/src/policy/gate.zig:504-515` (search_excludes) returns null when
it cannot build a list, and `server/src/harness/files.zig:4187-4207` then skips rg and fff (lesson 73 item 3). With
the per-hit check rg and fff are always safe to use, so that fallback goes. This replaces the refusal of a search
from a folder that holds the home (`server/src/policy/check.zig:2118`).

Test (slice 3): a fixture home with `.ssh/id_test`, `.env`, `.netrc`, `.env.example`, `src/a.txt` and
`src/key_link` (a hard link to `.ssh/id_test`), each holding the word `needle`. grep (builtin, fff, rg), query
`files`, scout and the symbol walk from the fixture home return `src/a.txt` and `.env.example`, and never
`.ssh/id_test`, `.env`, `.netrc` or `src/key_link`.

### 1.7 Asks

An ask in the main session opens the user's card (the existing `request/approval` wire method). A lane has no
approval chain: its ask is a deny with the reason and the line "ask your parent; the user can allow it". The parent
repeats the action or asks the user. The subagent approval table goes.

### 1.8 Self-escalation

With no OS sandbox, `run{}` writes any file the user can write. Today the switch, the grants and the rules live in
settings files that the server reads again on a change (`server/src/sandbox/admission.zig:19-23`, `:56-79`;
`server/src/runner/runner.zig:5965`, `:3338-3379`). An agent could write those files and give itself full access
or a grant.

The process model: one host, one runner per active session on one end of a socket pair
(`server/src/host/runners.zig:1-4`). So the host, not a runner, owns (d):

1. **Never lifted.** (d) covers `<state>/access.json` and its database row for every tool and the run{} scan, also
   under full access.
2. **One owner.** The host reads the applied values from its database row at start. Runners never open
   `access.json`: they get the values over the socket pair at start and get each change as an event. A user wire
   call (`/ymir-access`, a grant card's Allow, a rule edit from a drive client with a user author) goes to the host,
   which updates its memory, the row and the file together and sends the event to every runner. No runner sees a
   disk change as its own.
3. **Disk changes.** When the host finds `access.json` different from the applied row (a watch while it runs, a
   compare at start), it keeps the applied values and shows one card to the drive clients: "access settings changed
   outside ymir: apply?". The first answer wins (as for any card of the host). Lanes have no drive client and never
   see it. Allow applies the file; Deny writes the applied values back to the file. A file that does not parse keeps
   the applied values.
4. **Lanes.** A lane's full access comes from its parent at start; a lane cannot write (d) or call the user wire
   methods.

**The limit.** A local client of the server socket counts as the session's user
(`server/src/host/host.zig:2001`: a local drive client may call the admin methods). Code that runs in `run{}` with
the user's rights can connect to that socket, write the database row or the file with a path the word scan does not
see, and answer the card by the same route. No check inside the server is a boundary against such code: only an OS
sandbox, a separate OS user or a container is. This design stops the model's tools and the visible run{} words; it
does not stop a program written to escape. The docs state this.

### 1.9 Project keys that start a process

Today an untrusted tree drops every project key that is not one of eight security keys
(`server/src/settings/layers.zig:1531-1549`), and other routes check the trust on their own. Without the trust
gate, a cloned repository could start a process on open through these routes:

| Route | Where |
|---|---|
| `languages` (formatters; language servers until the lsp cut) | `server/src/settings/table.zig:568` |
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
("this repository's settings start programs: allow?"), stored per canonical repository root in (d), so a
repository cannot confirm itself. Every other project key applies with no confirmation. This replaces the trust
store, `/ymir-trust` and `--trust-save` with one list and one card. The MCP per-server trust bit stays, as it is per
server, not per tree.

### 1.10 External agent CLIs

| Lever | Where | After |
|---|---|---|
| Model proxy profile: hides the project, the state and the floor folders from the proxy process | `server/src/backend/child.zig:425-454` (model_proxy_profile) | gone with the sandbox (slice 4) |
| A model proxy refuses to start without a working sandbox | `server/src/backend/child.zig:803` | removed (slice 4) |
| Claude hide list from the floor | `server/src/runner/claude_catalog.zig:198-219` | gone with the sandbox (slice 4) |
| agy argv `--dangerously-skip-permissions` | `server/src/backend/products.zig:179` | dropped (slice 3) |
| agy guards of decision 12-04: allow `codemode`, deny every other tool; stop the child on the first native tool | `server/src/backend/session.zig:1465-1472`, `server/src/backend/products.zig:224-226` | kept as they are |
| Claude permission JSON (deny and ask lists, `disableBypassPermissionsMode`) | `server/src/runner/claude_settings.zig:40-84` | built from the access module: (a) and (d) as deny entries, (b) and the user's asks as ask entries (slice 2) |
| Claude permission prompt (`can_use_tool` over `--permission-prompt-tool stdio`) | `server/src/runner/claude.zig:1326` | answered by the access module for the tool input's paths and command words (slice 2) |
| Claude untrusted sources (`--setting-sources user`, `--strict-mcp-config`) | `server/src/runner/claude.zig:182-185` | kept, keyed by the confirmation of 1.9 (slice 5) |

**agy.** Decision 12-04 (`server/src/backend/products.zig:224-226`,
[antigravity-permissions-review.md](antigravity-permissions-review.md)) makes agy a model proxy: ymir runs every
tool through codemode. Its guards stay: `on_permission` allows only `codemode` and denies every other tool
(`server/src/backend/session.zig:1465-1472`), and the session stops the child on the first native tool. The flag
goes: the trace in [antigravity-permissions-review.md](antigravity-permissions-review.md) (lines 152-157, agy
1.5.24, runs under `.ymir/local/runs/yw_6ec0dd9bd009df7c/agy-trace-*`) shows that without it agy asks before the
codemode call and before a native `read_file` outside its workspace, so those asks reach the deny. It does not ask
before a native `read_file` inside its workspace (the session folder); there the stop on the first native tool is
the guard, as today.

What is lost, plainly: the OS no longer hides the floor folders from the external CLIs and the model proxy. For
agy, a native read inside its workspace can run before the stop; the workspace is the session folder, not a floor
folder. Claude's file tools meet the access module through its permission JSON and `can_use_tool`; its shell tool
meets only the word scan, as ymir's own run{} does. Decision 12-05
([agy is a proxy](../lessons/decisions/agy-is-a-proxy-its-sandbox-equals-ymir-s-own.md)) asks that agy get no more
access than ymir's own runs. This holds: ymir's run{} also loses the OS sandbox, and both meet the same table. It no
longer holds in the stronger sense that the OS enforced it. The user confirms this change to decision 12-05 before
slice 4.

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

### 1.12 Access log

One small log, `server/src/access/log.zig`, one table `access_event` in the session database, for critical-set
events only:

| Event | When |
|---|---|
| `ask` | the module asks the user ((b) or a user `ask` line), with its answer when it comes |
| `egress` | each `vault_secret` request (1.2 (e)), with its closed-enum decision |
| `full_access_on`, `full_access_off` | the user flips the switch (1.4) |

The event kind is an enum; the answer is an enum (once, session, deny, none). A refusal of (a), (c) or (d) is not
logged: it is in the tool result. A user shell line (1.13) is not logged: it is a user action. The
`session/policy_log` wire method reads this log. The `policy_event` rows for every refusal and the `user_bypass`
rows go with no replacement. Everything else in `server/src/policy/audit.zig` goes with the folder.

### 1.13 User shell lines (`!` and `!!`)

Decision (main): a line that the user types (`!cmd` and `!!cmd`, `command/exec`) is a user action, not an agent
action. It runs with no access check, as in the user's own terminal: no secret floor, no (b) ask, no state lock, no
rule list. Its output still passes `secret_mask` before it enters the model context (`keep_command_context`,
`server/src/runner/runner.zig:8594`); slice 2 checks that path and adds the mask there if it is missing. It writes
no `access_event` row.

Decision (main): user lines (`!` and `!!`) are for the local session owner only. Today the two forbids at
`server/src/runner/runner.zig:8398-8403` (no author; a client that is not local) apply only when `x-ymir/bypass` is
true, and a shared client's `!` line runs under `runner.gate.check` (`:8442`) and the sandbox. Slice 2 makes the two
forbids unconditional in the same commit that removes the gate check at `:8442`, so no commit lets a shared client
run a line with no check. The loss: a shared client can no longer send `!` lines (it could before, under the policy
and the sandbox). The tests `server/src/runner/runner_test.zig:6874` and `:6901` (`!!` from a shared client, `!!`
with no author) stay and gain the `!` case.

So `!` and `!!` do the same thing, and the `x-ymir/bypass` flag has no reader left once the sandbox goes (until slice
4 it selects the plain child, `server/src/runner/runner.zig:8550`). Slice 4 removes it. Its readers:

- Server: `server/src/runner/runner.zig:788`, `:8395`, `:8398-8403` (made unconditional in slice 2), `:8418`,
  `:8428`, `:8429`, `:8431-8437` (the early start; every line takes it once the gate check goes), `:8480`, `:8492`,
  `:8529`, `:8550`, `:8572-8586`, `:8616-8634`; `server/src/wire/protocol.zig:383-384`, `:1818-1819`; the
  `user_bypass` table of `shared/schema.zig:528-533` (re-exported by `server/src/store/schema.zig:7`; old session
  files keep the table, and nothing reads it).
- Clients: `ui/app/pages/chat/composer/composer.zig:53-54`, `:1247`, `:1258`, `:1853`, `:1858` (the composer reads `!!` as `!` for one
  release, and the danger label goes); `ui/app/services/link.zig:2331`; `ui/client/timeline.zig:186`, `:877`;
  `ui/client/wire.zig:646-651`, `:2126`, and `:547` (the `user_bypass` value of the `session/policy_log` decision,
  which follows 1.12); `ui/app/pages/chat/timeline/turn_fold.zig:247`, `:389`. The fold keeps the present `!!` behavior for every user
  line: a user line is not a work item and is not counted as `bash` in a fold summary, because it is the user's
  action, not the agent's work; the two checks become `.command => false` and no `bash` entry for `.command`.
- Docs: `docs/security.md:176-179`, `docs/wire.md:595`.
- Tests: `server/src/runner/runner_test.zig:6178`, `:6305`, `:6436`, `:6552`, `:6768-6818`, `:6874`, `:6901` (the
  last two keep their forbid case with no flag); `ui/app/services/link_test.zig:204`; `ui/app/layouts/overlays/popup_test.zig:2687`;
  `ui/client/timeline.zig:1777`, `:1796`. The real-host test `ui/app/tests/host_test.zig` "app: shell context at a real host
  in cells" (`shell_context`, `:950`, `:954`, `:956-965`) changes in slice 2, not here (section 5, slice 2).

## 2. Inventory

DELETE: goes away. COPY: a slice copies the named part into the access module, `server/src/shell/` or a caller;
the original stays, because `server/src/policy` stays compiled with its 205 tests (and
`server/src/sandbox/profile.zig:993` calls `bash.real_path`) until slice 4, and goes with the folder in slice 4.
No part of policy moves out of the folder. CHANGE: stays, rewired. KEEP: stays. Lines and tests at base 683dbe269; tests are `test "..."` blocks.

### 2.1 server/src/policy (21 071 lines, 202 tests) and the portability files (460 lines, 3 tests)

| File | Lines | Tests | Guards | Mark |
|---|---|---|---|---|
| `action.zig` | 182 | 1 | action kinds | COPY, slice 1 (trimmed: read, write, exec, git) |
| `rules.zig` | 482 | 7 | glob and word matcher, `star_match`, `glob_match`, `env_file` | COPY, slice 1 (it imports `action.zig`, copied with it) |
| `shell_tokens.zig` | 560 | 0 | command words, redirects, here-docs | COPY, slice 1, to `server/src/shell/tokens.zig` (run{} scan; also used by `server/src/agent/guide_phase.zig:16`) |
| `peer.zig` | 446 | 1 | cross-session admission (`cross_read`) | COPY, slice 1, the whole file: `server/src/host/peer.zig` and `server/src/runner/db_read.zig` use most of it, and it imports nothing from policy (KEEP the behavior: decision 12-05) |
| `audit.zig` | 615 | 6 | `policy_event` and `user_bypass` rows; `write_credential_egress` | Not copied as is. Slice 1 writes the access log of 1.12 (about 150 lines) and copies into it the row writer, `Decision`, `Answer` (`:19`), `answer_text` (`:22`), `READ_LIMIT_MAX` (`:15`) and the `redact` helper; `read_log` (`:259-295`) becomes `log.read` on the one table. Not copied: `CredentialEgressAudit`, `CredentialAuditError`, `write_credential_egress` (the egress row is the small entry of 1.2 (e)). `write_bypass`, `end_bypass` and the rest go in slice 4 |
| `approval.zig` | 2 043 | 14 | the subagent approval chain; the credential egress card | DELETE, nothing copied: no card for (e) (1.2 (e)); `wire_placement`, `CredentialEgressRequest`, `CredentialApprovalOutcome`, `CredentialApprovalError`, `CREDENTIAL_APPROVAL_DECISIONS`, `credential_wire_request` and `settle_credential_egress` go in slice 4 |
| `root.zig` | 47 | 0 | exports | DELETE |
| `check.zig` | 2 289 | 0 | the one check, path locks, secret table, PowerShell scan | DELETE |
| `check_test.zig` | 2 653 | 40 | tests of check.zig | DELETE |
| `layers.zig` | 1 242 | 0 | floor, layers, modes, roles, `floor_paths`, read-only lists | COPY, slice 2: the two word lists `READ_ONLY_PROGRAMS` (`:74-79`) and `READ_ONLY_GIT` (`:82-86`), 13 lines, into `server/src/agent/guide_phase.zig` (callers `:479` and `:472`); `read_only_denial` and `ReadOnlyDenial` are not carried; the rest goes in slice 4 |
| `gate.zig` | 1 700 | 0 | the gate, `search_excludes` | DELETE (a gate of about 200 lines in the access module) |
| `gate_test.zig` | 1 959 | 43 | tests of gate.zig | DELETE |
| `policy_test.zig` | 1 337 | 37 | layers, floor, rules | DELETE |
| `prerun.zig` | 1 635 | 19 | the script pre-run check | DELETE |
| `bash.zig` | 1 814 | 10 | the bash intent parse; real path | COPY, slice 2, to `server/src/shell/words.zig` (about 60 lines): `basename` (`:780-784`), `is_assignment` (`:786-793`), `real_path` (`:1487-1520`) with what it uses, `link_target` (`:1523-1526`), `LINK_HOPS_MAX` (`:1483`), `PATH_STEPS_MAX` (`:1485`) and `Error` (`:48`). `Program` is not carried: after the split no caller outside policy needs it. `parse` (`:141-185`, it needs the whole intent parser) is replaced per caller (below); the rest goes in slice 4 |
| `inline_code.zig` | 1 154 | 12 | inline interpreter code refusal | DELETE |
| `section.zig` | 457 | 12 | `<security_policy>` text | DELETE |
| `shell_flow.zig`, `shell_header.zig` | 456 | 0 | shell input flow | DELETE |
| `server/src/policy_portability_test.zig`, `policy_portability_observe.zig` | 460 | 3 | portability | DELETE |

All 21 531 lines and 205 tests go in slice 4. Copied before that: about 1 110 lines into the access module (action
182, rules 482, peer 446), about 620 into `server/src/shell/`
(560 tokens, 60 words) and 13 into `guide_phase.zig`.

The callers of `bash.zig` and `layers.zig` that are not about access, and their replacement (slice 2):

| Caller | Uses | Replacement |
|---|---|---|
| `server/src/agent/guide_phase.zig:623-633` `shell_may_mutate_cwd` | an early pass: `bash.parse`, then "all actions read only" through `action_is_read_only` (`:528-549`) | delete the early pass and `action_is_read_only`. The token pass that follows (`:635-684`, already on `shell_tokens.lex`) decides alone: per command it uses `is_read_only_program` (`:478`) and `is_read_only_git_sub` (`:471`), and it treats a write redirect to a path inside the folder (`:646-655`) and any substitution (`:645`) as not read only. No new code |
| `server/src/agent/guide_phase.zig:472`, `:479` | `layers.READ_ONLY_GIT`, `layers.READ_ONLY_PROGRAMS` | the two copied lists in the same file (the comment at `:460` follows) |
| `server/src/agent/guide_phase.zig:596`, `:600`, `:664`, `:754`, `:760` | `bash.is_assignment`, `bash.basename` | `server/src/shell/words.zig` |
| `server/src/agent/guide_phase.zig:16` | `shell_tokens` | `server/src/shell/tokens.zig` |
| `server/src/agent/agent.zig:4053` `adds_worktree` | `bash.parse`, then a `git worktree.add` action | split with `server/src/shell/tokens.zig`; true when a command's program (`words.basename`) is `git` and its subcommand words are `worktree add`; about 15 lines |
| `server/src/runner/runner.zig:6267-6268` export destination | `bash.real_path` | `server/src/shell/words.zig:real_path` |

`server/src/agent/guide_phase.zig` is a candidate in the bloat cut (its heuristic layers). If that cut lands first,
the copy shrinks to what `agent.zig` and `runner.zig` still use: `basename`, `real_path` with its helpers, and the
token split.

### 2.2 Per-tool fences and walks outside policy

| Place | Guards | Mark |
|---|---|---|
| `server/src/codemode/file_helpers.zig:604` outside | absolute, `..` or drive paths | DELETE |
| `server/src/codemode/unified_edit.zig:995`, `:1094` | edit outside the project | DELETE |
| `server/src/codemode/unified_read.zig:379`-`:407` | read{} relative to the root only | DELETE the fence |
| `server/src/codemode/unified_grep.zig:361`-`:380` | grep{} root only | DELETE the fence; per-entry and per-hit checks (1.6) |
| `server/src/harness/files.zig:4187-4207` | rg and fff only with an exclude list | CHANGE: always, with per-hit checks |
| `server/src/codemode/capability.zig:54` check, `:112` hidden, `:136` write | codemode io effects | CHANGE: call the module |
| `server/src/codemode/capability.zig:148` env_secret | `os.getenv` of credential names | KEEP |
| `server/src/subagent/start_scout.zig:778` outside_refusal, `:824` inside, `:834` outside | scout paths outside its roots | DELETE |
| `server/src/runner/query_session.zig:387`, `:430` | `.unconfined` refusal | DELETE the refusal; keep the clean form |
| `server/src/runner/coordination.zig:2912`, `:2986`, `:3096`; `server/src/runner/query_sql.zig:2637`, `:2662` | callers of the above | DELETE the refusal branches |
| `server/src/runner/symbols.zig:423` | symbols do not follow a link out | CHANGE: per-entry check |
| `server/src/harness/read_defs.zig:1711` | defs folder outside the project | CHANGE: per-entry check |
| `server/src/scout/file_query.zig:718`, `server/src/scout/repo_query.zig`, `server/src/scout/tree.zig` | root-relative walks | CHANGE: per-entry check |
| `server/src/harness/files.zig:2580`, `:5549`; `server/src/agent/fold_file.zig:38` | file loads ask the gate | CHANGE: call the module |
| `server/src/search/confine.zig` | safe open: no FIFO, link checks | KEEP the safe open; drop its use as a root fence |
| `server/src/runner/runner.zig:5941` sandbox_command | the switch | CHANGE: `/ymir-access`, sent to the host |
| `server/src/runner/runner.zig:5981` sandbox_level_command | levels | DELETE |
| `server/src/runner/runner.zig:3341` store_secret_grant | grants into settings files | CHANGE: a host call |
| `server/src/lsp/client.zig:2999`, `:2590` | workspace symbols outside the project; root choice | DELETE with the lsp cut (lesson 367) |
| `server/src/agent/focus.zig:693`, `server/src/runner/runner.zig:8063`, `server/src/workflow/project_workflows.zig:179` | focus signal, lane worktree place, workflow source | KEEP (not fences) |

### 2.3 External agents

See the table in 1.10.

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
and `server/src/vault/egress.zig` (its one use, `sandbox_net.is_internal`, goes with the lean vault form). `server/src/sandbox/profile.zig:14`
imports `server/src/policy/bash.zig`, and policy imports sandbox (`server/src/policy/layers.zig:16`, `:165`, `:881`;
`server/src/policy/check.zig:11`, `:354`; `server/src/policy/gate.zig:20`, `:1680`; policy tests use
`server/src/sandbox/profile.zig` and `guard.zig`). So both folders go in one slice (slice 4).

## 3. Line counts

| Area | Now | Removed | Added | After |
|---|---|---|---|---|
| server/src/policy and portability | 21 531 | 21 531 | 0 | 0 |
| server/src/access (new: table, rules, run{} scan, walks, gate, host config, peer admission, egress card, tests) | 0 | 0 | ~2 600 (~1 110 copied, ~890 new code with the access log and the egress entry, ~600 new tests) | ~2 600 |
| server/src/shell (new: tokens and words, copied from policy) | 0 | 0 | ~620 | ~620 |
| `guide_phase.zig` and `agent.zig` (two copied lists, one token split; `action_is_read_only` and the early pass removed, about 33 lines) | n/a | ~33 | ~28 | n/a |
| server/src/sandbox (recommended: delete) | 7 702 | 7 702 | 0 | 0 |
| settings/trust and its branches | ~1 870 | ~1 870 | ~120 | ~120 |
| per-tool fences, external agents and caller wiring (49 policy and 41 sandbox importers) | n/a | ~3 000 to 5 000 (estimate) | ~500 | n/a |

Old access code: about 31.1k lines; after: about 3.5k plus caller wiring, about 89 % less. Each slice reports its real
`git diff --stat`.

## 4. Sandbox for run{}: keep as opt-in, or delete

| | Keep as opt-in (default off) | Delete |
|---|---|---|
| Lines | ~7 300 kept (levels go: about 400) | 0 (`net.zig` is deleted whole; vault-lean section 6.4) |
| Tests | ~75 kept; `macos_test.zig` runs only on macOS, bwrap tests need user namespaces | 0 |
| Upkeep | two OS backends (macOS `sandbox-exec` is a deprecated interface; Linux distributions restrict user namespaces), a relay subcommand, a network proxy with tokens, hide lists synced with the secret table, 41 importers | none |
| What it gives | run{} writes held to the workspace; a host allowlist for run{}; the model proxy and Claude run with the floor hidden; a real boundary against code in run{} (section 1.8 limit) | none of these; section 1.10 states the loss for external agents |

**Recommendation: delete `server/src/sandbox` entirely.** With the default off, few users turn it on, but every
change to run{}, the backend child or MCP must keep both paths green on two OSes. A user who needs a real boundary
runs ymir in a container, a VM or as a separate OS user, which covers every tool and costs ymir no code. The cost is
the loss in sections 1.8 and 1.10; the user confirms it before slice 4.

## 5. Slices

Order: 1, 2, 3, 4, 5, 6. Each slice is green alone: red tests first, then `zig build check`, the named
`-Dfilter` tests, `zig build diff_lint -Dbase=<base>` and `zig fmt` on the changed files. A test of removed
behavior goes in the slice that removes the behavior; no test guards a removed name. The lsp cut (lesson 367) is
its own lane; it should land before slice 2. If it has not, slice 2 points `server/src/lsp/config.zig:12` at the
access copy of `star_match` (one line) and the lsp rows of 2.2 go with the lsp cut.

Each of the 49 files that import `server/src/policy` at base is named in one slice:

| Slice | Importers it points at the access module or frees of policy |
|---|---|
| 2 | `server/src/agent/agent.zig`, `agent_test.zig`, `fold_file.zig`, `fold_outline.zig`, `fold_regions.zig`, `guide_phase.zig`; `server/src/checks/config.zig:8` and `server/src/codemode/checks_config.zig:145` (`star_match`); `server/src/harness/library_roots.zig:8` (`glob_match`); `server/src/lsp/config.zig:12` (if still there); `server/src/codemode/capability.zig`, `codemode.zig`, `codemode_test.zig`, `helpers_test.zig`, `stream.zig` and `server/src/settings/table.zig:6` (`Mode` goes); `server/src/harness/files.zig`, `files_test.zig`; `server/src/host/peer.zig:11` and `server/src/runner/db_read.zig:5` (`cross_read`, kept, from the access copy); `server/src/mcp/http.zig:19`, `:520` (no new target: vault slice 2 deletes `post_once_credentialed`; if it has not landed by access slice 4, slice 4 points the call at the egress entry); `server/src/runner/agent.zig`, `claude.zig`, `claude_settings.zig`, `claude_settings_test.zig`, `claude_test.zig`, `codemode_text_golden_test.zig`, `coordination.zig`, `data_calls_test.zig`, `finds.zig`, `handoff_composition_test.zig`, `process.zig`, `query_sql.zig`, `runner.zig`, `runner_test.zig`, `session_catalog.zig`, `session_catalog_test.zig`; `server/src/scout/inventory_server.zig`; `server/src/subagent/link.zig:12`, `query.zig`, `requests.zig:17`, `run.zig`, `tools.zig`, `tools_test.zig` |
| 4 | `server/src/sandbox/profile.zig:14` (deleted), `server/src/backend/child.zig:32`, `:425` and `server/src/runner/claude_catalog.zig:13`, `:198` (`floor_paths`, deleted with the hide lists), `server/src/root.zig:92`, `server/src/policy_portability_observe.zig` (deleted with the folder) |

1. **Access module, no callers.** New `server/src/access/`: the secret table with paths, name patterns and
   identities, (b), (c), (d) with the host config row and file, the rule list, the run{} scan, `check_path` and
   `rg_globs`, the full-access value, the peer admission and the small egress entry of 1.2 (e). It copies `rules.zig`, `action.zig` and
   the parts of `peer.zig`, `audit.zig` and `approval.zig` named in 2.1, and copies `shell_tokens.zig` to
   `server/src/shell/tokens.zig`. It moves no file, so every importer still builds.
   Tests (about 45): link, `..`, case, symlinked home, new file in a linked folder, link loop, hard link outside the
   home (identity by stat, with no open), `.env`, `.netrc` and `.env.example` in any folder; each (b) item and its near miss
   (`git push`, `rm -rf ./build`); rule order and any deny; full access lifts (b), (c) and asks, not (a), (d) or
   (e) (the (e) case: under full access a secret is not sent to a host that is not listed); a grant opens one path only; (d) refuses a write to `access.json` under full access; a file that differs
   from the applied row is not applied until confirmed, and Deny writes the row back; the scan finds redirects,
   here-docs and `grep -r ~`; `rg_globs` of a fixture home; the access log writes and reads each event kind of 1.12.
   Removed: 0. Check: `zig build test -Dfilter="access:"`.
2. **The gate switch.** Every slice 2 importer in the table above calls the access module or
   `server/src/shell/`, not `server/src/policy`. The parts of `bash.zig` and `layers.zig` marked "COPY, slice 2"
   in 2.1 are copied (the originals stay until slice 4), and their callers get the replacements of 2.1 (tests:
   `shell_may_mutate_cwd` and `adds_worktree` keep their current cases; the export destination resolves a link).
   The host owns (d) and the full-access value and sends them to runners (1.8); asks: the main card; a lane's ask is a deny. `/ymir-access`, grants and rules go to the host. The `rules`, `secret_grants` and
   `policy_grants` keys leave the settings table; the `sandbox` key stays until slice 4, because
   `server/src/sandbox/admission.zig:76` reads it: until then `/ymir-access full` also writes `sandbox` off, as
   `/ymir-sandbox off` does now.
   The `server/src/runner/runner.zig` audit callers move to the access log (1.12): `audit.write_answer` (`:3161`,
   the answer to a card) to `log.answer`; `audit.Answer` and `audit.answer_text` (`:3817`, `:5663-5667`) to the
   log's answer enum; `audit.READ_LIMIT_MAX` and `audit.read_log` (`:5539-5540`, `session/policy_log`) to
   `log.READ_LIMIT_MAX` and `log.read`; `audit.end_bypass` (`:8584`) and `audit.write_bypass` (`:8627`), the `!!`
   lines, are removed with no replacement (1.13), and `/ymir-access` writes `full_access_on` and `full_access_off`.
   `!` and `!!` lines skip the access check (1.13); in the same commit the two forbids at
   `server/src/runner/runner.zig:8398-8403` become unconditional, so only the local session owner sends a line.
   A user line no longer waits for a card, so slice 2 deletes the two paths that serve that wait and have no caller
   after it: `server/src/runner/runner.zig:3180-3186` (in `resolve_approval`, the card answer starts or denies the
   line) and `:8467-8471` (in `command_interrupt`, the interrupt of a line whose card waits).
   The runner tests that send a `!` line with no author, `server/src/runner/runner_test.zig:6009` (`exec`, used by
   many tests), `:6656` and `:6829`, get the local author in slice 2, because the forbids now apply to every line.
   The real-host test `ui/app/tests/host_test.zig` "app: shell context at a real host in cells" changes in slice 2: a `!`
   line has no request item (`:950`), and the `session/policy_log` check of a `!!` line (`:956-965`, `.user_bypass`
   at `:962`) goes; `:954` (`x-ymir/bypass` in the item data) stays until slice 4. Note: the GUI leaves the
   repository (lesson 369, design lane yw_a0fd8415c61bed42); if that cut lands first, `ui/app/tests/host_test.zig` is gone
   and this edit drops. The test callers `server/src/codemode/codemode_test.zig:2547`, `:2656`,
   `server/src/runner/runner_test.zig:6584-6598`, `server/src/mcp/http.zig:1266` and the `policy_event` reader
   `policy_audit_rows` (`server/src/runner/process.zig:11862`) move to the log or go with the behavior.
   Tests added: lane ask is a deny with the parent line; a lane without the grant has no full access; a lane with a
   parent grant has it; a grant card's Allow opens one path; a user Allow in one session reaches a second session's
   runner with no card there; run{} of `cat ~/.ssh/id` is refused; run{} writing `access.json` is refused under full
   access; a project `rules` key is ignored with a notice; Claude's settings JSON lists the floor; cross-session
   reads keep `cross_read`; a user `!!cat ~/.ssh/id_test` line from a local client runs and its output is masked,
   while an agent run{} with the same command is denied, and neither writes an `access_event` row; a `!` line
   from a shared client, and one with no author, is forbidden and nothing runs;
   `session/policy_log` returns an ask with its answer and a
   full access on and off pair. Tests deleted: the caller tests of the old gate's behavior
   (prerun, approval chain, modes, roles, `<security_policy>`, inline code) in the slice 2 test files of the table;
   each is listed by name in the commit. Removed: about 1 500 lines. Check: `access:`, codemode, runner, agent,
   subagent, host and settings filters, and `zig build ui_test -Dfilter="app: shell context at a real host"` (while
   `ui/app` exists).
3. **Fences and walks.** Delete the section 2.2 fences; every walker applies 1.6; agy drops
   `--dangerously-skip-permissions`. Tests added: read{}, grep{}, query{}, edit{}, write{}, git and scout on an
   absolute path outside the project succeed; each refuses `~/.ssh/config` with the same line; the walk fixture of
   1.6 for builtin, fff, rg, query, scout and symbols; agy's argv has no skip flag. Tests deleted:
   `server/src/codemode/unified_read.zig` "confinement rejection", the outside cases of
   `server/src/codemode/file_helpers_test.zig`, the link test of `server/src/runner/symbols.zig`, the out-of-project
   case of `server/src/subagent/tools_test.zig`. Removed: about 600 lines. Check: codemode, scout, runner and backend
   filters.
4. **Delete sandbox and policy.** One slice, because each folder imports the other (2.5). After the user confirms
   1.8, 1.10 and the change to decision 12-05. A search proves that no file outside the two folders imports them but
   the slice 4 rows. `server/src/sandbox/net.zig` is deleted whole; the model proxy and Claude hide lists go; the start
   refusal at `server/src/backend/child.zig:803` goes; the `sandbox` key leaves the settings table; both folders and
   the portability files are deleted; the `x-ymir/bypass` flag, the `user_bypass` schema entry and their readers (1.13) go. Tests added: run{} runs unwrapped; the model proxy starts with no OS profile.
   Tests deleted: the 82 in `server/src/sandbox`, the 205 in `server/src/policy` and the portability files, and the
   sandbox tests of `server/src/backend/child.zig`, `server/src/harness/procs_test.zig`,
   `server/src/runner/runner_test.zig`. Removed: 7 702 + 21 531 lines plus about 1 500 lines of wiring. Check:
   `zig build check`, `zig build verify_table -Dbase=<base>`, runner and backend filters.
5. **Trust to one confirmation.** The `starts_process` field and the card of 1.9; delete the trust store,
   `/ymir-trust` and `--trust-save`. Tests added: a project `checks` entry runs nothing before the confirmation and
   runs after it; a project hook in Claude's project settings does not load before it; the confirmation is stored
   in (d) and a repository's own file cannot add it. Tests deleted: the 21 in `server/src/settings/trust.zig` and
   the trust cases of `server/src/settings/files.zig`. Removed: about 1 800 lines. Check: settings and runner
   filters.
6. **Docs.** [how-ymir-works.md](../how-ymir-works.md#6-policy) section 6 rewritten as "Access"; the security doc;
   the settings table. Check: `zig build doc_check`.

Slice 5 is independent after slice 2. Shared files (`server/src/runner/runner.zig`,
`server/src/runner/session_catalog.zig`, `server/src/settings/table.zig`) need care in parallel lanes.

## 6. The full-access lane yw_4cdc496f04713cc1

Head dd9c44048, 2 commits, in review. It adds an access value (`confined`, `full`) to the codemode capability
profile, set from the sandbox switch in `server/src/runner/session_catalog.zig` (session_access). With `full`, read,
grep and edit reach outside the root, and each outside path meets the hidden-path check.

In the new model reads and writes are free in every session, so `confined` has no meaning left. Keep:

- the idea of one access value per session, set only by the user: slice 2 owns it as the full-access switch;
- its tests of outside reads and edits: they move into slice 3.

**Recommendation:** do not merge the lane. Its plumbing into `unified_read`, `unified_grep` and `unified_edit` is
deleted again in slice 3. Close it with a pointer to this design.

## 7. Risks

- **Secret reach.** A file that the table, the mode detection and the identity set miss is readable, and the model
  can send it out through run{}, `http{}` or an MCP tool.
- **Code in run{}.** No OS sandbox: a program in run{} can read keys, write (d) or drive the server socket (section
  1.8). The word scan is best effort.
- **External agents.** No OS hiding for the model proxy and Claude (section 1.10).
- **One place, one bug.** A fault in the access module opens every tool. Slice 1 covers each path form; slice 3
  runs each tool and walker against the same table.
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
3. The slice 1 tests cover link, `..`, case, symlinked home, new file in a linked folder, link loop, hard link, name
   patterns and full access.
4. Full access lifts (b), (c) and user asks only; nothing lifts (d); only a user grant of one path lifts (a).
5. Only the host reads or writes (d); runners get it over the socket pair; a disk change applies only after the
   host's card; the full-access switch is in session memory only.
6. No walker returns a path that `check_path` denies, by path or by identity; the walk fixture (with the hard
   link) passes for each backend.
7. Every project key that starts a process has `starts_process`; the confirmation is stored only in (d).
8. Each slice is green alone; sandbox and policy go in one slice; each policy importer is named in one slice; no test names a removed symbol; deleted
   tests are listed per commit.
9. The refusal texts follow the model text reference; the goldens change in the same commit.

## 9. Reviews: blockers and answers

Review yw_95f7715394ef677c:

| Blocker | Answer |
|---|---|
| 1. Self-escalation through settings files read again on change | (d) access config, never lifted; owned by the host; the socket limit stated (1.2, 1.8) |
| 2. External agent levers missing; agy skips permissions; decision 12-05 | the table in 1.10; the loss and the 12-05 change stated |
| 3. Hard-link claim false; wide walks | mode detection scoped to home dot entries; an identity set for hard links; one walk rule with a test; run{} ancestor words best effort (1.2, 1.5, 1.6) |
| 4. Untrusted tree drops all non-security keys; process keys not listed | every route listed; one `starts_process` rule and one confirmation per repository (1.9) |
| 5. Slice order | slice 1 copies and moves nothing; per-tool tests with the fences; caller tests with the slice that removes the behavior; new tests for lane ask, lane full access, grant, state lock, config lock and the run{} scan (5) |

Re-review yw_01a0cf39c2469581:

| Blocker | Answer |
|---|---|
| 1. (d) does not fit one runner per session; read once at start is a silent load; switch per session vs user file | the host owns (d) in memory, a database row and the mirror file; runners get it over the socket pair and never read the file; a disk change shows one host card, first answer wins, lanes never see it; the switch lives in session memory only (1.2, 1.4, 1.8, 8.5) |
| 2. agy: permission requests to the module and the full-access fallback are wrong | both dropped; the 12-04 guards stay (allow codemode, deny others, stop on the first native tool); the flag goes with the trace cited; slice 4 removes the start refusal at `server/src/backend/child.zig:803` (1.10) |
| 3. Walk excludes are folders only | one rule, no walker returns a denied path: per-entry checks for the builtin walk, rg globs for names and folders as a prefilter, a per-hit check for rg and fff; the fixture has `.env`, `.netrc` and `.env.example` (1.6) |
| 4. Slice 4 not green alone | order sandbox before policy; each of the 49 importers named in one slice; the `sandbox` key leaves in slice 4; cross-session admission kept (decision 12-05) from an access copy; the credential egress card stays in the critical set, its form deferred to `docs/design/vault-lean.md`; the lsp cut goes before slice 2 or slice 2 repoints its one import (5) |

Third review yw_4ec3b6d0f1325424:

| Blocker | Answer |
|---|---|
| 1. `bash.zig` and `layers.zig` marked DELETE while callers outside access use parts of them | `Program`, `basename`, `is_assignment` and `real_path` move to `server/src/shell/words.zig`; `read_only_denial` moves to `guide_phase.zig`; `parse` is replaced per caller by a token split; counts corrected in 2.1 and 3; the move shrinks if the bloat cut of `guide_phase.zig` lands first (2.1, slice 2) |
| 2. The per-hit check is by path only, so a hard link inside the tree passes rg and fff | `check_path` stats every path, walk entry and hit and matches device and inode; the fixture has a hard link to a floor file (1.2 (a), 1.6) |

The fourth review replaces the answer to blocker 1 above: nothing moves; parts are copied, and `Program` and
`read_only_denial` are not carried.

Fourth review yw_f1d9c57ef3bf4fd6:

| Blocker | Answer |
|---|---|
| 1. The read-only word lists are not named | `READ_ONLY_PROGRAMS` (`layers.zig:74-79`) and `READ_ONLY_GIT` (`:82-86`) are copied into `guide_phase.zig`; callers `:472`, `:479` in the caller table (2.1) |
| 2. MOVE in slice 2 breaks policy, which stays compiled until slice 5 | every MOVE is now a COPY; the originals go with the folder in slice 5; `server/src/sandbox/profile.zig:993` keeps `bash.real_path` until slice 4 (2.1, slice 2) |
| 3. `guide_phase.zig` has no `Action` after the split; `Program` has no ls, grep or rg | `read_only_denial`, `ReadOnlyDenial` and `Program` are not carried; `action_is_read_only` (`:528-549`) and the early pass (`:623-633`) go; the existing token pass uses `is_read_only_program` (`:478`) and `is_read_only_git_sub` (`:471`) and treats a write redirect and a substitution as not read only (2.1) |
| 4. Cost of the identity check | one stat per walk entry and one per distinct hit file per search, cached per search, never per hit line (1.6) |

Closure check (run on this tree for this version). For each COPY row, each symbol it names and each symbol those
bodies use was searched in `server/src`; uses outside the copied set:

| COPY row | Uses left outside the copied set |
|---|---|
| `action.zig` | none (imports only std) |
| `rules.zig` | none: its one import, `action.zig`, is copied with it; callers `server/src/checks/config.zig:8`, `server/src/codemode/checks_config.zig:145`, `server/src/harness/library_roots.zig:8`, `server/src/lsp/config.zig:12` point at the copy in slice 2 |
| `shell_tokens.zig` | none (imports only std); caller `server/src/agent/guide_phase.zig:16` points at the copy |
| `peer.zig` | none in policy (imports `settings/table.zig`, `settings/layers.zig`, `settings/files.zig`, `agent/secret_mask.zig`, `wire/protocol.zig`, `codemode/catalog.zig`); callers `server/src/host/peer.zig:11`, `server/src/runner/db_read.zig:5` |
| `audit.zig` (access log) | copied (sixth version): the row writer, `Decision`, `Answer`, `answer_text`, `READ_LIMIT_MAX`, `redact`; not copied: the egress symbols; rewritten: `read_log` as `log.read`, `write_answer` as `log.answer`. Uses outside policy, each with its target in slice 2: `server/src/runner/runner.zig:50` (import), `:3161` `write_answer`, `:3817` `Answer`, `:5539` `READ_LIMIT_MAX`, `:5540` `read_log`, `:5663-5667` `answer_text`, `:8584` `end_bypass` (removed), `:8627` `write_bypass` (removed); `server/src/mcp/http.zig:19`, `:520`, `:1266`; `server/src/codemode/codemode_test.zig:2547`, `:2656`; `server/src/runner/runner_test.zig:6584`, `:6587`, `:6598`. The `policy_event` reader `server/src/runner/process.zig:11862` reads the table directly and moves with the log. No other use |
| `approval.zig` egress part | not copied (sixth version); its one caller is `server/src/policy/gate.zig:697-705`, deleted in slice 4; no use outside policy |
| `bash.zig` words | `basename`: `server/src/agent/guide_phase.zig:600`, `:664`, `:754`, `:760` (and `:534`, deleted with `action_is_read_only`); `is_assignment`: `:596`; `real_path`: `server/src/runner/runner.zig:6268`, and `server/src/sandbox/profile.zig:993` (keeps the original until slice 4); `link_target`, `LINK_HOPS_MAX`, `PATH_STEPS_MAX`: none outside `bash.zig`; `Program.of`: `guide_phase.zig:535` only, deleted with `action_is_read_only` |
| `layers.zig` lists | `READ_ONLY_PROGRAMS`: `guide_phase.zig:479`; `READ_ONLY_GIT`: `guide_phase.zig:472` (and the comment at `:460`); inside policy `layers.zig:614-615`, which stays until slice 4 |

Fifth review yw_abe40eb7a325a038 (the slice numbers in the earlier review tables above follow the old seven-slice
list; section 5 is current):

| Blocker | Answer |
|---|---|
| 1. Slice 4 is not green alone: policy imports sandbox | the sandbox and policy deletes merge into one slice 4; trust is slice 5, docs slice 6; test lists and section 8 updated (2.5, 5, 8) |
| 2. The `audit.zig` closure row is false | one small access log for critical-set events only (ask and answer, credential egress, full access on and off, which replace the `user_bypass` rows); `session/policy_log` reads it; each `server/src/runner/runner.zig` caller and its target named in slice 2; the copied symbols and every outside use in the closure list (1.12, 2.1, 5, 9) |

Sixth review yw_c0673aa29d667827 (answer 1 of the fifth review holds):

| Blocker | Answer |
|---|---|
| 1. The doc does not decide what `!!` does; full access on and off do not replace the `user_bypass` rows | decision (main): a line the user types (`!` and `!!`) is a user action; it runs with no access check, its output still passes `secret_mask` before the model context, and it writes no `access_event` row; the `x-ymir/bypass` flag and its named readers go in slice 4; test: a user `!!` line that reads a floor path runs, and an agent run{} with the same command is denied (1.12, 1.13, 5) |
| Vault edits of `docs/design/vault-lean.md` section 6.4 | decision (main): no card for (e), the host list typed at `ymir-server vault set` is the approval; the (e) row and paragraph, the slice 1 copies from `audit.zig` and `approval.zig`, the slice 1 (e) test, the slice 2 `server/src/mcp/http.zig` importer and test, and the slice 4 `net.zig` sentence are changed (1.2, 1.12, 2.1, 2.5, 3, 4, 5) |

Seventh review yw_f83ed83cb29187ab:

| Blocker | Answer |
|---|---|
| 1. `x-ymir/bypass` has a second reader: the forbids at `server/src/runner/runner.zig:8398-8403` apply only to `!!`, so after slice 2 a shared client's `!` line would run with no check | decision (main): user lines are for the local session owner only; slice 2 makes both forbids unconditional in the commit that removes the gate check at `:8442`; slice 2 test: a `!` line from a shared client, and one with no author, is forbidden and nothing runs; 1.13 names the loss and the full reader list, with the fold behavior of a user row and the `user_bypass` schema entry (1.13, 5) |

Eighth review yw_ffaea13a5074a0db (the access decision and the reader list hold):

| Blocker or note | Answer |
|---|---|
| 1. `ui/app/tests/host_test.zig:954`, `:962` sit in slice 4, but slice 2 removes what the test asserts and its filters do not run it | the edit of "app: shell context at a real host in cells" moves to slice 2 (`:950`, `:956-965`; `:954` stays until slice 4), with its `ui_test` filter; note on the GUI cut (lesson 369, lane yw_a0fd8415c61bed42) (1.13, 5) |
| Note: `server/src/runner/runner_test.zig:6009`, `:6656`, `:6829` send `!` lines with no author | slice 2 gives them the local author (5) |
| Note: `server/src/runner/runner.zig:3180-3186` and `:8467-8471` have no caller after slice 2 | slice 2 deletes them (5) |
