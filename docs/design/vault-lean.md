 Lean Credential Vault

Status: design, 2026-12-10. No code changes with this document. Base: 683dbe269.

This document decides the small form of the credential vault. It replaces the scope of
[credential-vault.md](credential-vault.md) (lesson 299) and keeps its core idea: the model names a secret, the
server puts it in the request, and the model never sees the value.

It follows these decisions:

- [vault-backed http{}](../lessons/decisions/add-fuzzy-help-capability-search-inline-recipes-and-vault-ba.md)
  (user, 2026-12-09): the vault stays as a function. This document does not propose to delete it.
- Lesson 363: access is free by default, no sandbox, no per-tool confinement, one critical set.
- Lesson 364: ymir is an enhanced terminal agent; cut bloat with no gain.
- Lesson 367: the MCP client stays.
- The access design (access-simple.md, branch ymir/yw_cf21cbdd591c8017, commit 62b0e5b70, under review). It is not
  on this branch, so this document cites it as text and does not link it.

## 1. The main finding: the vault is not connected

The vault is 11 800 lines (the folder `server/src/vault/` with 10 230, and `server/src/codemode/http_egress.zig`
with 1 570). A search over `server/src` shows that no production code connects it to a run:

| Question | Evidence | Result |
|---|---|---|
| Who gives `http{}` a store? | `http_egress =` is set in 1 place: `server/src/codemode/codemode_test.zig` | tests only |
| Who mints a handle? | `HandleTable.init` and `.mint(` appear only in the vault files, `http_egress.zig`, `server/src/mcp/http.zig` and the codemode test | tests only |
| Who gives the harness a vault redactor? | each `.redactor =` is in a test, or passes an option on (`server/src/harness/harness.zig`, `server/src/harness/procs.zig`, `server/src/harness/spill.zig`); no caller sets the option | always null |
| Who asks for the approval card? | `server/src/policy/approval.zig:settle_credential_egress` is called by its own test and by a pass-through in `server/src/policy/gate.zig` that has no caller | no caller |
| Does a client draw the card? | `credential_egress` has 0 matches in `ui/` | no |
| Who calls `server/src/mcp/http.zig:set_vault_egress`? | the definition and the V2B tests in the same file | tests only |
| Who evaluates a grant chain? | `evaluate_live`, `insert_root_grant`, `delegate_grant`, `open_grants`: 75 matches in `server/src/vault/grants.zig`, 3 in `server/src/vault/cli.zig` | the CLI writes, nothing reads |
| Does the Lua tool read `vault_secret`? | the prompt (`server/src/codemode/description.zig`) offers `vault_secret?`; `server/src/codemode/codemode.zig:lua_http` reads `credential_bindings`, `credentials` or `auth` tables with `handle`, `placement`, `target`, and never reads `vault_secret` | the prompt names a field the tool does not read |

The result for the user today:

- `ymir-server vault set` stores a secret, encrypted.
- No run can use it. A script that passes a credential gets "vault egress is not configured".
- A script that follows the prompt and passes `vault_secret` gets no credential on the request: the tool does not
  read the field. Whether a field check in front of the tool refuses the call first is not checked.

So the present vault stops no threat in a real run, and it has no working function. The lean form is therefore two
things at once: a cut of about 8 700 lines, and the first connection of the kept part to a real run.

Use is low: 12 of 2 105 recent codemode scripts (0.57 %) call `http{}`.

## 2. The lean form in one page

1. The user stores a secret under a name, with the hosts that may receive it:
   `ymir-server vault set github --hosts api.github.com` (the secret enters on stdin, as now).
2. A script names it: `http{url="https://api.github.com/user", vault_secret="github"}`.
3. The server finds the name, compares the URL host and port number with the stored list (exact match, HTTPS
   only), and adds one header: `Authorization: Bearer <secret>`. The header name and the prefix are stored with the
   secret (`--header`, `--prefix`); the script cannot choose them.
4. The server does not follow a redirect on such a request.
5. The server masks the secret (raw and base64) in the response headers and body before the script sees them.
   The value shows as `[secret: github]`.
6. The same mask covers every tool result of the session, because the vault secrets become one more source of the
   existing mask (`server/src/agent/secret_mask.zig`).

There is no handle, no grant, no approval card, no placement choice, no scope and no second redactor.

## 3. What stays and what goes

Line counts are at the base commit. "Code" is the part before the first test of the file.

### 3.1 Per part

| Part | Now (code / tests) | Production caller | Threat it stops | Decision | What is lost |
|---|---|---|---|---|---|
| Encrypted store (`crypto.zig`, `store.zig`) | 1 184 / 418, 9 tests | the CLI | the plain text is never on disk; `cat` or `grep` of the file, or a backup of it, shows no secret | **Keep**, trimmed | nothing |
| Name instead of token (`vault_secret`) | not built | none | the secret never enters the script, the context or the log | **Build** (section 2) | nothing |
| Host allow list (part of `egress.zig`) | about 200 of 1 194 | none | a script sends the secret to a host the user did not name | **Keep** | nothing |
| No redirect follow | 1 setting | none | an allowed host forwards the secret to another host with a 3xx | **Keep** | nothing |
| Opaque handles (`handles.zig`) | 322 / 186, 4 tests | none | a run uses a handle that another run got | **Drop** | no binding of a secret to one run; see 3.2 |
| Delegated grant chains (`grants.zig`, `grants.db`) | 1 004 / 1 140, 9 tests | the CLI writes rows; nothing reads them | a subagent gets more than its parent holds; use after a revoke or an expiry | **Drop** | no narrowing per subagent, no expiry; see 3.2 |
| 4 placements (`InjectionSpec`, JSON pointer, query, Basic) | about 450 of `egress.zig`, about 300 of `http_egress.zig` | none | none; this is function, and each placement adds a leak path of its own (a query secret lands in server logs and in a redirect URL) | **Header only** | an API that takes the key only in the query or the body cannot use the vault. Basic works: store the encoded pair with `--prefix "Basic "` |
| Human approval card (wire kind `credential_egress`, `CredentialPlacement`, `CredentialEgressCard`, `settle_credential_egress`, `write_credential_egress`) | about 280 code, 3 tests, about 48 wire lines | none; no client draws it | first use of a host with no user present | **Drop** | no question at first use. The `--hosts` list that the user types is the approval |
| Internal address and DNS pin (`server/src/vault/egress.zig:is_internal_ip`, `resolved_ips`) | about 150 | none | an allowed name that resolves to an internal address | **Drop** | HTTPS with certificate check already stops a false DNS answer. A user can then list an internal HTTPS host on purpose |
| Plain HTTP per host (`allow_http`) | small | none | none | **Drop**: HTTPS only | a local HTTP service cannot get a vault secret |
| Vault redactor (`redact.zig`) | 1 423 / 553, 7 tests, plus 7 V3B tests in the harness | none (the harness option is always null) | the secret comes back in a response or an output | **Drop the file**; the function moves to `secret_mask` (section 7) | the forms of 3.3 |
| Weak secret guard (`SecretStrength`, `classify_strength`) | 0 matches outside the vault | none | a short secret masks common words | **Drop**; `vault set` refuses a secret shorter than `KNOWN_MIN` (8 bytes) | a weak but long secret (one word, 8 or more bytes) masks that word everywhere |
| MCP vault path (`VaultEgress`, `post_once_credentialed`, V2B tests) | about 380 code, about 740 tests, 5 tests | none; MCP HTTP secrets come from environment variable names in the config (`docs/mcp.md`) | the same as `http{}`, for an MCP server | **Drop** | nothing that works now. The MCP client stays as it is. Section 9 has an optional later step |
| Scopes (`OwnerKind`: user, project, session, run) | spread over `types.zig`, `store.zig`, `cli.zig` | the CLI | a run in project A uses the secret of project B | **Drop**: one user scope | every run of the user can use every stored name, toward its own hosts only |
| Purposes (`VaultPurpose`: 4 values) | `types.zig` | `run_set` uses `egress_secret` only | none | **Drop**: one purpose | nothing |
| CLI `grant`, `revoke`, `status` and the flags `--scope`, `--project`, `--session`, `--ttl`, `--all` | most of 1 140 / 525 | the user | none without the chains | **Drop**; keep `set`, `list`, `delete` | `status` output; a host change needs `set` again with the secret |
| Refusal of a secret on the command line (`--value`, `--secret`, `--token`) | small | the user | the secret lands in the shell history and the process list | **Keep** | nothing |
| `SecretBuf` (zero the buffer on free) | part of `types.zig` | the store | the plain text stays in freed memory | **Keep** | nothing |

### 3.2 Why handles and chains go

Both parts answer the question "which run may use this secret". Lesson 363 answers it for the whole product: every
run of the user has the user's access, with one critical set. A handle that binds a secret to one run, and a chain
that narrows it per subagent, confine per run. That is the model the user removed.

What bounds a secret in the lean form is the host list. A subagent that uses the secret can reach only the hosts
that the user typed for that name.

A good side effect of the cut: with no `grant` command, no command widens the host list of a stored secret. The
only way to change the list is `set`, and `set` needs the secret itself on stdin. A model does not have it.

### 3.3 Why the extra redaction forms go

`RedactForm` has 7 values: `raw`, `url_percent_upper`, `url_percent_lower`, `form_plus`, `json_escaped`,
`base64_std`, `base64_url`. The redactor also decodes gzip, zlib and raw deflate bodies, decodes `Basic` tokens and
folds old-style header lines.

- Raw and base64 (both alphabets, at the 3 byte offsets) stay. `secret_mask` already does them.
- Percent, form and JSON forms differ from raw only when the secret has characters outside
  `A-Z a-z 0-9 - . _ ~`. Most tokens do not. `vault set` prints one notice line when the secret has such a
  character: "this secret is not masked when a server returns it percent-encoded".
- Compressed bodies: a credentialed request sends `Accept-Encoding: identity`. A response that still has a
  `Content-Encoding` other than identity is refused with an error and no body. This is one comparison in place of
  a decoder and its size limits.
- The `Basic` decode goes with the Basic placement. A stored Basic pair is masked as the raw stored value.

Lost: a server that returns the secret percent-encoded, JSON-escaped (`\/`), in hex or in any other changed form
gives it to the script. Section 8 lists this.

### 3.4 Options that were considered and refused

- **No store; take the value from the ymir env file by name.** About 2 000 lines fewer. Refused: an environment
  value is given to every child process and can go to any host with one `curl`. The point of the vault is a secret
  that is not in the environment and leaves only toward its hosts.
- **A plain file with owner-only mode in place of encryption.** About 500 lines fewer. Refused: with free access a
  `cat` or a recursive `grep` prints it. The floor scan of `run{}` is best effort (access-simple.md 1.5). With the
  sealed file, a leak needs two reads and a decrypt on purpose; an accident shows only cipher text.
- **Delete the vault.** About 14 000 lines fewer. Not proposed: the decision of 2026-12-09 keeps vault-backed
  `http{}`. If the user takes that decision back, this is the cheapest path, because nothing uses the vault now.

## 4. Line estimate

Measured now, estimated after. The estimates are from reading the outlines, not from a prototype.

| File | Now code | Now tests | Lean code | Lean tests |
|---|---|---|---|---|
| `server/src/vault/root.zig` | 76 | 0 | 25 | 0 |
| `server/src/vault/types.zig` | 261 | 98 | 90 | 30 |
| `server/src/vault/crypto.zig` | 394 | 196 | 380 | 196 |
| `server/src/vault/store.zig` | 790 | 222 | 450 | 180 |
| `server/src/vault/handles.zig` | 322 | 186 | 0 | 0 |
| `server/src/vault/grants.zig` | 1 004 | 1 140 | 0 | 0 |
| `server/src/vault/egress.zig` | 1 194 | 706 | 220 | 200 |
| `server/src/vault/redact.zig` | 1 423 | 553 | 0 | 0 |
| `server/src/vault/cli.zig` | 1 140 | 525 | 380 | 220 |
| `server/src/codemode/http_egress.zig` | 1 153 | 417 | 500 | 250 |
| **Sum** | **7 757** | **4 043** | **2 045** | **1 076** |

- The two units go from 11 800 to about 3 100 lines: about 8 700 fewer (74 %).
- `http_egress.zig` keeps about 500 lines because it also parses and bounds every plain `http{}` request.
- Outside the two units, about 2 400 lines go (ranges measured where a range is known, the rest estimated):
  the MCP vault path and its tests in `server/src/mcp/http.zig` (about 1 120), the V3B tests and the `redactor`
  fields in `server/src/harness/bash.zig`, `server/src/harness/procs.zig` and `server/src/harness/spill.zig` (about
  650), the card in `server/src/policy/approval.zig`, `server/src/policy/audit.zig` and `server/src/policy/gate.zig`
  (about 480), the wire types in `server/src/wire/protocol.zig` (about 48), and the handle bindings in
  `server/src/codemode/codemode.zig` (about 100).
- About 300 lines are new: the `vault_secret` field, the store as a source of the mask, the production wiring,
  and their tests.
- Net: about 10 800 lines fewer. Tests: 67 now (46 in the folder, 5 in `http_egress.zig`, 5 MCP, 7 harness, 3
  policy, 1 codemode); about 25 after.

## 5. The user-visible change

| | Now | Lean |
|---|---|---|
| Store | `ymir-server vault set NAME --hosts H --scope S --project P` | `ymir-server vault set NAME --hosts H[,H] [--header NAME] [--prefix TEXT]` |
| Other commands | `list`, `delete`, `grant`, `revoke`, `status` | `list`, `delete` |
| Change the hosts | `grant` with `--hosts` (no secret needed) | `set` again (the secret is needed) |
| Use in a script | `http{credentials={{handle="ymir_cred_...", placement="header", target="Authorization"}}}`, which always fails | `http{url=..., vault_secret="NAME"}`, which works |
| First use of a host | an approval card that no client draws | no question; the host list is the approval |
| A host not on the list | not reachable | one error line, and the next step names the `vault set` command for the user |
| A secret in output | `[REDACTED]` (vault) or `[secret: KIND]` (mask), by path | always `[secret: NAME]` |
| Files in `<state>/vault` | `vault.json`, `vault.lock`, `master.key`, `grants.db` | `vault.json`, `vault.lock`, `master.key` |
| Prompt text | `http{method?, url, headers?, body?, vault_secret?}` | the same text; it becomes true |

Notes:

- The prompt text does not change, so the 8 request snapshots under `server/src/runner/testdata/model_request`
  stay as they are.
- The two error lines (unknown name, host not on the list) are text that a model reads. They keep the present
  two-line shape ("Error: ..." and "Next step: ...") and follow `docs/architecture/model-text.md`.
- A stored file of the present format is not migrated. No run could use a stored secret until now, so `vault list`
  prints one line per old name: "stored in the old format: run vault set again". This is an assumption to confirm
  with the user (section 9).
- No GUI or TUI page. The vault is a terminal command.

## 6. How it fits the access design

The access design has a critical set of 4 parts. Two of them touch the vault.

**(a) The secret floor** (deny read and write; full access does not lift it). Its table already names "the vault
files and the auth store in the state folder". The lean vault needs nothing more from it:

- A file tool cannot read or write `vault.json` or `master.key`.
- The `run{}` scan refuses a command with those path words. The scan is best effort; the encryption is what holds
  when the scan misses.
- The floor has a command list (`security find-*-password`, `security dump-keychain`). The vault adds one line to
  it: `ymir-server vault set` and `ymir-server vault delete` from a run are refused. A model must not store a name
  of its own with its own host list, nor delete the user's secrets.

**(d) The config lock** (deny write, never lifted; one user file, `access.json`). The host list of a secret is
access configuration in the same sense: it decides where a secret may go. It gets the same property by other
means, and stays out of `access.json`:

- The host list, the header name and the prefix are stored beside the sealed secret and are part of the
  authenticated data of the seal. An edit of `vault.json` that adds a host makes the open fail. The run then gets
  an error and no request leaves. (Lesson 299 says the authenticated data holds the purpose and the owner now. If
  it does not hold the host list yet, slice 1 adds it. Not checked in the code.)
- No command changes the list without the secret (section 3.2).
- A project, local or session settings file cannot add a host or a name. There is one user scope, as for the rule
  list.

**Full access** changes nothing for the vault: no host list is lifted, and no secret becomes readable.

**The rule list** needs no vault words. A user who wants to stop `http{}` as a whole writes a `deny` line for it.

**One change to the access design.** Its slice 6 says "the allowlist parse moves to the vault", about 200 lines of
`server/src/sandbox/net.zig`. The only use of that file in the vault folder is `sandbox_net.is_internal` in
`server/src/vault/egress.zig`, and the lean form drops that check. So nothing moves, and slice 6 deletes the file
whole.

**Order with the access slices.** Access slice 4 deletes `server/src/policy`. The card code of the vault lives
there. If that slice lands first, slice 3 below has less to delete. If the vault slices land first, access slice 4
finds no vault import in the folder. No slice of one design blocks a slice of the other.

## 7. One redactor: yes, and it is `secret_mask`

| | `server/src/agent/secret_mask.zig` | `server/src/vault/redact.zig` |
|---|---|---|
| Lines | 910 code, 27 tests | 1 423 code, 7 tests, plus 7 V3B harness tests |
| Production use | `server/src/runner/process.zig:SecretSources`, `server/src/scout/tool.zig`, `server/src/subagent/query.zig` | none; every redactor is made in a test |
| Sources | the env file, the `secrets` setting, granted secret files, known key shapes | secrets handed over at one request |
| Forms | raw; base64 standard and URL-safe at the 3 offsets | those, and percent (2), form, JSON, compressed bodies, Basic decode |
| Stream mode | `stream`, with a bounded hold | `StreamRedactor` |
| Marker | `[secret: KIND]` | `[REDACTED]` |

Both search known values in a stream and hold back a tail so that a split value is found. That is one function
built two times. The harness even has a test that proves the two "compose cleanly"
(`server/src/harness/spill.zig` "V3B spill composition: secret_mask and vault Layer 2 compose cleanly"), which is a
sign of the duplicate.

Decision:

1. `secret_mask` is the one redactor. `redact.zig`, the harness `redactor` fields and `REDACTED_MARKER` go.
2. The vault store is a fourth source of `SecretSources`: one `Known.add` per stored name, with the name as the
   kind. No change to the matcher. The base64 case is already covered by
   `server/src/agent/secret_mask.zig` "secret mask: a known value's base64 forms are masked inside a longer encoded text".
3. `http{}` also masks the response headers and body with the same `Known` set before they become Lua values. The
   mask of the tool result alone is too late: a script could change the text first (reverse it, encode it) and
   return the changed form.
4. `vault set` refuses a secret shorter than `KNOWN_MIN`, so that every stored secret can be masked.

The cost of point 2: the plain text of every stored secret is in the runner's memory for the whole session, not
only for the time of one request. This is accepted. A mask must know the value, and the env file values are held
the same way now.

Not checked: whether codemode can reach the runner's `Known` set at the `http{}` call without new plumbing, and
whether every tool result already passes the mask. Slice 2 starts with that read.

## 8. Threats the cut leaves open

1. **The key is beside the file.** A model with a shell and the user's account can read `master.key` and
   `vault.json` and decrypt. The floor scan may stop the direct command; it does not stop a script that builds the
   path at run time. No local wall exists without a sandbox, and lesson 363 removed the sandbox. The store stops
   accidents and casual reads, not a model that attacks on purpose.
2. **An allowed host is trusted fully.** The vault bounds where a secret goes, not what the request does. A script
   can delete a repository with the user's token on the allowed API host. No card asks first.
3. **A reflecting endpoint.** If an allowed host returns the secret in a changed form (percent with `+ / =`, hex,
   reversed, split over fields), the script sees it. Raw and base64 are masked; a compressed body is refused.
4. **No run or subagent limit.** Any run, lane or subagent of the user can use any stored name toward its hosts.
   No expiry, no revoke for one session. `delete` is the only revoke.
5. **No project limit.** A prompt injection in one repository can use a name that the user stored for another.
6. **Unattended runs.** A run with no user present uses a secret with no question.
7. **Query and body keys.** An API that needs them pushes the user back to an environment variable, which is
   weaker than the vault (every child process gets it).
8. **Weak long secrets.** A secret that is a common word of 8 or more bytes masks that word in all output. The
   guard that kept such words readable is gone.
9. **A false root certificate.** With the internal address check gone, the host check rests on the certificate
   check alone. A machine with a hostile root certificate can redirect an allowed name.
10. **Memory.** Stored secrets are in the runner for the session (section 7), and in the buffers of the HTTP
    client during a request.

Threats 1, 2 and 6 exist in the present design as well for any real run, because nothing of it is connected.

## 9. Open questions for the user

1. No migration of an old `vault.json` (section 5). Agree?
2. One user scope, no project scope (threat 5). Agree?
3. No question at first use of a host (threats 2 and 6). Agree?
4. Later and optional, not in the slices: let an MCP HTTP server entry name a vault secret for its
   `Authorization` header in place of an environment variable name. About 40 lines on the kept store. It takes MCP
   tokens out of the environment. Wanted?

## 10. Slices

Each slice starts with tests that fail at the base, then the change, then the deletion. Each leaves the tree
green. Checks per slice: `zig build check`, `zig build verify_table -Dbase=<base>` with the named filter,
`zig build diff_lint -Dbase=<base>`.

**Slice 1: the name path works (adds about 250 lines).** Filter: `vault`, `codemode`.

Red first, in `server/src/codemode/codemode_test.zig` with the fake transport of the present stage2a test:

- `http{url, vault_secret="k"}` with a store that holds `k` for host H: the transport receives
  `Authorization: Bearer <secret>`. Red now: the tool does not read the field, so no header is sent.
- The same call toward a host that is not on the list: an error, and the transport is not called. Red now: the
  request leaves.
- An unknown name: an error that lists no stored name.
- A 302 answer is returned as it is and no second request leaves.
- A response with `Content-Encoding: gzip`: an error and no body.
- `vault.json` with one host added by hand: the open fails and no request leaves.

Then: the lookup by name, the exact host match, the header build, the host list in the authenticated data, the
`--header` and `--prefix` flags, and the production wiring (the runner opens the store when the file exists and
passes it to codemode). The old handle path still compiles in this slice.

**Slice 2: one redactor (removes about 2 700 lines).** Filter: `secret mask`, `runner process`, `harness`.

Red first:

- In `server/src/runner/process.zig`, beside the present sources test: a stored vault secret and its base64 form
  are masked in a tool result as `[secret: NAME]`. Red now: the store is not a source.
- In the codemode test: a response that echoes the secret reaches the script as `[secret: k]`, also when the echo
  is split over two transport chunks. Red now for the marker (`[REDACTED]`).
- `vault set` with a 7 byte secret is refused.

Then: the fourth source, the mask call in `http{}`, and the deletion of `redact.zig`, the harness `redactor`
fields, the 7 V3B harness tests and `redact_response`.

**Slice 3: delete handles, chains, placements, card and the MCP path (removes about 8 100 lines).** Filter:
`vault`, `mcp http`, `wire`.

Red first:

- `vault cli`: `grant`, `revoke`, `status`, `--scope`, `--session`, `--ttl` are usage errors.
- Codemode: `http{credential_bindings=...}`, `http{credentials=...}` and `http{auth=...}` give "unknown field;
  use vault_secret".
- `vault cli`: an old format file gives the "run vault set again" line and exit 0.

Then delete: `handles.zig`, `grants.zig`, the `grants.db` open, the 3 placements, the address check, the scopes
and purposes, the wire kind and its 2 types, `settle_credential_egress`, `write_credential_egress`,
`post_once_credentialed`, `VaultEgress` and the V2B tests. A `grants.db` file that is found is removed.

The wire loses a request kind. No client reads it (section 1), and `docs/wire.md` does not name it, so no client
change and no wire doc change is needed.

**Slice 4: documents (no code).** Check: `zig build doc_check`.

- `docs/security.md` gets a vault section; it has none now. It states threats 1 to 6 of section 8 in plain words.
- `docs/scripts.md` or the `http{}` help text gets the `vault_secret` example.
- [credential-vault.md](credential-vault.md) gets a first line that points here.
- The floor command line of section 6 goes into the access design, and its slice 6 loses the "moves to the
  vault" sentence.
- The vault entry of `docs/architecture/primitives.zon`, if one exists, gets the new summary. Not checked.

Slices 2 and 3 are independent after slice 1.

## 11. Not checked

- The contents of the authenticated data of the seal, and whether `crypto.zig` has key rotation code to trim.
- Whether every tool result passes `secret_mask`, and how codemode reaches the `Known` set.
- Whether a field check in front of `http{}` refuses an unknown field such as `vault_secret` today.
- What environment the harness gives a child process (a second guard for `vault set` inside a run could use it).
- The exact line ranges of the harness `redactor` fields and of the card code in the policy folder; section 4
  marks them as estimates.
- Whether `docs/architecture/primitives.zon` has a vault entry.
