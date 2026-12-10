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
- The access design (access-simple.md, branch ymir/yw_cf21cbdd591c8017, commit 46f82f04d, under review). It is not
  on this branch, so this document cites it as text and does not link it. Its part (e), credential egress, leaves
  the form of the egress check to this document; section 6 decides it.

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
7. Each such request, sent or refused, writes one small audit row: the time, the run, the name, the host and the
   decision.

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
| Human approval card (wire kind `credential_egress`, `CredentialPlacement`, `CredentialEgressCard`, `settle_credential_egress`, `write_credential_egress`) | about 280 code, 3 tests, about 48 wire lines | none; no client draws it | first use of a host with no user present | **Drop the card; keep one small audit row** (section 6.3) | no question at first use. The `--hosts` list that the user types is the approval. The row no longer says who approved |
| Internal address and DNS pin (`server/src/vault/egress.zig:is_internal_ip`, `resolved_ips`) | about 150 | none | an allowed name that resolves to an internal address | **Drop** | HTTPS with certificate check already stops a false DNS answer. A user can then list an internal HTTPS host on purpose |
| Plain HTTP per host (`allow_http`) | small | none | none | **Drop**: HTTPS only | a local HTTP service cannot get a vault secret |
| Vault redactor (`redact.zig`) | 1 423 / 553, 7 tests, plus 7 V3B tests in the harness | none (the harness option is always null) | the secret comes back in a response or an output | **Drop the file**; the function moves to `secret_mask` (section 7) | the forms of 3.3 |
| Weak secret guard (`SecretStrength`, `classify_strength`) | 0 matches outside the vault | none | a short secret masks common words | **Drop**; `vault set` refuses a secret shorter than `KNOWN_MIN` (8 bytes) | a weak but long secret (one word, 8 or more bytes) masks that word everywhere |
| MCP vault path (`VaultEgress`, `post_once_credentialed`, V2B tests) | about 380 code, about 740 tests, 5 tests | none; MCP HTTP secrets come from environment variable names in the config (`docs/mcp.md`) | the same as `http{}`, for an MCP server | **Drop** | nothing that works now. The MCP client stays as it is. Section 3.5 says how a server gets its token |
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

### 3.5 MCP servers after the cut

An MCP server that needs a token gets it as it does now, and the model does not see it. The stored MCP config names
an environment variable, never a value (`docs/mcp.md`). For a stdio server, `env` maps a variable of the child to a
variable of the environment of ymir-server, and the child gets exactly these variables. For an HTTP server,
`headers` maps `Authorization` or `X-API-Key` to such a variable name. The value is in no config row and in no tool
argument, no model tool writes the rows, and `secret_mask` masks the value in every result when the variable name
holds TOKEN, SECRET, KEY or PASSWORD. The MCP vault path that goes was never a second way: nothing called it. The
weak point of the present way is the environment, not the model's view: the value must be in the environment of
ymir-server, where other children can get it (whether a `run{}` child does is not checked). The optional step of
question 4 closes that. The user writes `vault:NAME` in place of a variable name in the config, with the user
command `ymir-server mcp configure`. At the start of the MCP server, ymir opens the name and puts the value in the
environment of that one child (stdio), or in the header after the host check against `url` (HTTP). The value is
then in no environment but that child's. A stdio child has no host rule: the user who configures the program
trusts it with the token.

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
- About 400 lines are new: the `vault_secret` field, the response headers of the live request, the egress check
  with its audit row, the store as a source of the mask, the production wiring, and their tests.
- Net: about 10 700 lines fewer. Tests: 67 now (46 in the folder, 5 in `http_egress.zig`, 5 MCP, 7 harness, 3
  policy, 1 codemode); about 25 after.

## 5. The user-visible change

| | Now | Lean |
|---|---|---|
| Store | `ymir-server vault set NAME --hosts H --scope S --project P` | `ymir-server vault set NAME --hosts H[,H] [--header NAME] [--prefix TEXT]` |
| Other commands | `list`, `delete`, `grant`, `revoke`, `status` | `list`, `delete` |
| Change the hosts | `grant` with `--hosts` (no secret needed) | `set` again (the secret is needed) |
| Use in a script | `http{credentials={{handle="ymir_cred_...", placement="header", target="Authorization"}}}`, which always fails | `http{url=..., vault_secret="NAME"}`, which works |
| First use of a host | an approval card that no client draws | no question; the host list is the approval |
| Record of a use | an audit row with the card fields, never written in a real run | one audit row per request: time, run, name, host, decision |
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

This section is based on the access design at commit 46f82f04d. Its critical set has 5 parts. Three of them touch
the vault: (a), (d) and (e).

### 6.1 Part (a), the secret floor

Deny read and write; full access does not lift it. Its table already names "the vault files and the auth store in
the state folder". The lean vault needs nothing more from it:

- A file tool cannot read or write `vault.json` or `master.key`.
- The `run{}` scan refuses a command with those path words. The scan is best effort; the encryption is what holds
  when the scan misses.
- The floor has a command list (`security find-*-password`, `security dump-keychain`). The vault adds one line to
  it: `ymir-server vault set` and `ymir-server vault delete` from a run are refused. A model must not store a name
  of its own with its own host list, nor delete the user's secrets.

### 6.2 Part (d), the access config

Deny write, never lifted. The host list of a secret is access configuration in the same sense: it decides where a
secret may go. It gets the same property by other means, and stays out of the (d) store:

- The host list, the header name and the prefix are stored beside the sealed secret and are part of the
  authenticated data of the seal. An edit of `vault.json` that adds a host makes the open fail. The run then gets
  an error and no request leaves. (Lesson 299 says the authenticated data holds the purpose and the owner now. If
  it does not hold the host list yet, slice 1 adds it. Not checked in the code.)
- No command changes the list without the secret (section 3.2).
- A project, local or session settings file cannot add a host or a name. There is one user scope, as for the rule
  list.

### 6.3 Part (e), credential egress

The access design says: decision "card, as today"; not lifted by full access; "form decided in the vault design".
Until that decision, its slices 1 and 2 copy the present card and audit code (about 320 lines) into the access
module and point `server/src/mcp/http.zig` at it.

**Decision here: no card. Part (e) becomes a list check and one audit row.**

- **The check.** A request with `vault_secret` is sent only when the URL host and port number are on the list of
  that name. Any other case is a deny, not a question: an unknown name, a host that is not listed, plain HTTP.
- **The user approval.** The user gives it at `ymir-server vault set NAME --hosts ...`, at the terminal, with the
  secret on stdin. It is given one time per name and host, before the first use. Only the user can give it: a run
  cannot call `vault set` (6.1), and no command adds a host without the secret (section 3.2). The card would ask
  again for a decision that the user already typed.
- **Why the card goes.** No client draws it and no production code asks for it (section 1). To make it real needs
  the wire kind, card code in the GUI and the TUI, and the settle code. A lane cannot answer a card (in the access
  design a lane's ask is a deny), so with a card a lane can use no secret, or it needs the parent chain that
  section 3.2 removes.
- **The audit row stays, smaller.** One `policy_event` row per request with `vault_secret`, sent or refused. It
  holds: the time, the run, the call id, the tool `vault_egress`, the secret name, the host and port number, and
  the decision as a closed enum (sent, unknown name, host not listed, response encoding refused). It uses the
  present row writer of `server/src/policy/audit.zig` (the access design copies that writer and `read_log` into
  the access module), so the log reader shows the row with no change. The row has no free text: the user typed the
  name, the host is parsed from the URL and bounded, and the URL path and query are not stored. So the row needs no
  redactor. `write_credential_egress` scrubs 3 text fields with the vault redactor now; those fields go, and the
  need goes with them. About 40 lines for the check and the row.
- **What is lost.** The row no longer says who approved, with which choice (once, session, project), with which
  placement, or through which caller chain. The approval is no event; it is the state of `vault.json`, and
  `vault list` shows the hosts of each name. No row says when the user added a host.
- **Full access does not lift it.** Under full access no host is added, the check is not skipped and the row is
  still written. An `allow` line of the rule list cannot add a host. The only way to change the list is
  `vault set` by the user.
- **Lanes and unattended runs.** The same check applies. With no card, a lane and an unattended run can use a
  listed host. Threats 2 and 6 of section 8 name this cost.

This decision changes a part that the access design marks "card, as today". So it is the user's to confirm:
question 3 of section 9 gates slice 1.

### 6.4 Edits that the access design needs

If the user confirms 6.3:

1. Section 1.2, the row of (e): the decision is "deny unless the host is on the list of the secret"; lifted by full
   access: no; lifted by a user rule or grant: no, only `vault set` by the user changes the list.
2. Section 1.2, the paragraph of (e): no card. The egress entry of the access module is the list check and the
   row; `http{}` is its only caller. The sentence "slice 2 points `server/src/mcp/http.zig` at one egress entry"
   goes.
3. Section 2.1, the rows of `audit.zig` and `approval.zig`: slice 1 does not copy `CredentialEgressAudit`,
   `CredentialAuditError`, `write_credential_egress`, `wire_placement`, `CredentialEgressRequest`,
   `CredentialApprovalOutcome`, `CredentialApprovalError`, `CREDENTIAL_APPROVAL_DECISIONS`,
   `credential_wire_request` or `settle_credential_egress`. The copy of the row writer, `Decision`, `Answer`,
   `answer_text`, `read_log` and the `redact` helper stays. The copied lines go down by about 320 and the new
   entry adds about 40.
4. Slice 1: the egress entry it lists is the small one. Its test "full access lifts (b), (c) and asks, not (a),
   (d) or (e)" stays; the (e) case reads "under full access a secret is not sent to a host that is not listed".
5. Slice 2: the importer `server/src/mcp/http.zig` (its policy import and the audit call in
   `post_once_credentialed`) needs no new target, because vault slice 2 deletes that path. The test "the egress
   card still shows" goes.
6. Slice 4 (delete sandbox): the sentence "The allowlist parse moves to the vault" goes, and the cost table no
   longer keeps about 200 lines of `server/src/sandbox/net.zig`. The only use of that file in the vault folder is
   `sandbox_net.is_internal` in `server/src/vault/egress.zig`, and the lean form drops that check. The file is
   deleted whole.

### 6.5 Order of the two designs

- Answer question 3 before access slice 1 starts. Otherwise that slice copies about 320 lines that vault slice 2
  deletes.
- Best order: access slice 1 (with the small entry), then vault slice 1, which calls the entry.
- If vault slice 1 lands first, it puts the check in `server/src/vault/egress.zig` and writes the row with the
  present writer in the policy folder. Access slice 2 then has one more importer to point at the access module.
- Access slice 5 deletes `server/src/policy`. If vault slice 2 lands before it, access slice 5 finds no card code
  there. If access slice 5 lands first, vault slice 2 has less to delete. Neither order breaks a build.

**The rule list** needs no vault words. A user who wants to stop `http{}` as a whole writes a `deny` line for it.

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
whether every tool result already passes the mask. Slice 3 starts with that read; slice 1 does not need it, because it masks with a set that holds the one secret.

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
3. **Gates slice 1.** No card at first use of a host. The host list that the user types at `vault set` is the
   approval, and each request writes one small audit row (section 6.3). This changes part (e) of the access design,
   which says "card, as today". Agree? If the answer is "keep a card", slice 1 changes: the wire kind and the card
   type stay (without the placement field), the GUI and the TUI must draw the card (new work; none draws it now),
   the first use of each name and host asks, a lane's ask is a deny, and the about 320 lines of card and settle
   code stay in the access module.
4. Later and optional, not in the slices: let an MCP server entry name a vault secret in place of an environment
   variable name (section 3.5). About 40 to 60 lines on the kept store. It takes MCP tokens out of the environment
   of ymir-server. Wanted?

## 10. Slices

Order: 1, 2, 3, 4. No two slices run in parallel. Each slice starts with tests that fail at the base, then the
change, then the deletion, and each leaves the tree green. A test that passes at the base is marked "guard".
Checks per slice: `zig build check`, `zig build verify_table -Dbase=<base>` with the named filters,
`zig build diff_lint -Dbase=<base>`.

Slice 3 is last among the code slices for one reason: `server/src/vault/redact.zig` has users in 8 other files
(`server/src/codemode/http_egress.zig`, `server/src/harness/bash.zig`, `server/src/harness/procs.zig`,
`server/src/harness/spill.zig`, `server/src/mcp/http.zig`, `server/src/policy/approval.zig`,
`server/src/policy/audit.zig`, `server/src/vault/egress.zig`) and exports in `server/src/vault/root.zig`. Slice 2
removes the users in the MCP and policy files. Slice 3 removes the rest and the file in one commit.

### Slice 1: the name path works (adds about 350 lines)

Gate: the user's answer to question 3. Filters: `vault`, `codemode`, `policy`.

**The two transports.** `lua_http` has a test transport (the `transport` option, set only by tests) and the live
path (`execute_live_http`). They meet where the raw response is filled; the mask and the refusals run after that
point, in shared code. The live path fills less than the test transport does:

- it returns the status and the body only; the response headers are an empty list and the content encoding is
  null;
- it sets no `Accept-Encoding`;
- it calls `fetch` of the std client with redirects not allowed.

So a test with the test transport alone proves nothing about response headers or the encoding rule in a real
run. The live path work of this slice:

1. `execute_live_http` returns the response headers and the `Content-Encoding` value. `fetch` gives the status
   only, so this needs the request form of the std client. Not checked against the std of Zig 0.17.1.
2. A request with `vault_secret` sends `Accept-Encoding: identity`.
3. A request with `vault_secret` keeps redirects not allowed.

Tests through the live path, in `server/src/codemode/codemode.zig` beside `execute_live_http`. They call that
function against a listener that the test opens on the loopback address. The HTTPS rule is in the egress check
above this function, so the test needs no hook:

- Red: the request that the listener receives has `Accept-Encoding: identity` and the stored header.
- Red: the result holds the response headers and the `Content-Encoding` value that the listener sent.
- Guard: the listener answers 302; it receives exactly one request.

A test of the whole tool through the live path is not possible without a TLS listener, because the egress check
refuses plain HTTP. The two halves cover the path: the live tests prove that the fields are filled, and the tool
tests below prove what the shared code does with them.

Tool tests, in `server/src/codemode/codemode_test.zig` with the test transport of the present stage2a test:

- Red: `http{url, vault_secret="k"}` with a store that holds `k` for host H: the transport receives
  `Authorization: Bearer <secret>`. Red now: the tool does not read the field, so no header is sent.
- Red: the same call toward a host that is not on the list: an error, and the transport is not called. Red now:
  the request leaves.
- Red: an unknown name: an error that lists no stored name.
- Red: a response header and a body that echo the secret reach the script as `[secret: k]`, also when the echo
  is split over two body chunks. Red now: the field is not read, so nothing is masked.
- Red: a response with `Content-Encoding: gzip`: an error and no body. Red now: no such refusal exists.
- Red: each of the 4 decisions writes one `policy_event` row with the name, the host and the decision, and with
  no URL path. Red now: no row.
- Guard: a 302 answer is returned as it is and the transport is called one time. This passes at the base.
- Red or guard: `vault.json` with one host added by hand: the open fails and no request leaves. It is red if the
  host list is not in the authenticated data now, and a guard if it is (section 11).

Vault tests, in `server/src/vault/cli.zig`:

- Red: `vault set` with a 7 byte secret is refused.
- Red: `vault set` with `--header` and `--prefix` stores them, and `vault list` shows them.

Then: the lookup by name, the exact host match, the header build, the host list in the authenticated data, the
two flags, the egress check with its row (section 6.3), the mask of the response headers and body with
`secret_mask` and a known set that holds the one secret, the live path work, and the production wiring (the runner
opens the store when the file exists and passes it to codemode). The old handle path still compiles in this
slice.

### Slice 2: delete handles, chains, placements, card and the MCP path (removes about 8 100 lines)

Filters: `vault`, `codemode`, `mcp http`, `wire`, `policy`.

Red first:

- `server/src/vault/cli.zig`: `grant`, `revoke`, `status`, `--scope`, `--session`, `--ttl` are usage errors.
- `server/src/codemode/codemode_test.zig`: `http{credential_bindings=...}`, `http{credentials=...}` and
  `http{auth=...}` give "unknown field; use vault_secret".
- `server/src/vault/cli.zig`: an old format file gives the "run vault set again" line and exit 0.

Then delete: `handles.zig`, `grants.zig`, the `grants.db` open, the 3 placements, the address check, the scopes
and purposes, the wire kind and its 2 types, `settle_credential_egress`, `credential_wire_request`,
`write_credential_egress`, `post_once_credentialed`, `VaultEgress` and the V2B tests in the MCP and policy files (5
and 3). A `grants.db` file that is found is removed. If the access design has copied the card code by then, the
copies go in this slice too.

After this slice, the users of `redact.zig` are the response code of `http_egress.zig` (for requests with no
secret it only shapes the response), the 3 harness files, the redactor hand-off of
`server/src/vault/egress.zig:prepare`, and the exports of `root.zig`.

The wire loses a request kind. No client reads it (section 1), and `docs/wire.md` does not name it, so no client
change and no wire doc change is needed.

### Slice 3: one redactor (removes about 2 700 lines)

Filters: `secret mask`, `runner process`, `harness`, `codemode`, `vault`.

Red first:

- In `server/src/runner/process.zig`, beside the present sources test: a stored vault secret and its base64 form
  are masked in a tool result as `[secret: NAME]`. Red now: the store is not a source.
- In the harness tests: a command whose output prints a stored vault secret gives `[secret: NAME]` in the preview
  and in the spill file, also when the secret is split over two pipe reads. Red now: the store is not a source,
  and the harness redactor is null in a real run.
- Guard, in `server/src/codemode/codemode_test.zig`: the echo test of slice 1 still gives `[secret: k]` when the
  known set comes from the session sources and not from the request.

Then: the store as the fourth source of `SecretSources`, the same known set in `http{}`, and the deletion in one
commit of `redact.zig`, its exports in `root.zig`, the hand-off in `prepare`, the redact calls in
`http_egress.zig`, the harness `redactor` fields and the 7 V3B harness tests. The `vault` filter proves that the
folder builds and passes with no `redact.zig`.

### Slice 4: documents (no code)

Check: `zig build doc_check`.

- `docs/security.md` gets a vault section; it has none now. It states threats 1 to 6 of section 8 in plain words.
- `docs/scripts.md` or the `http{}` help text gets the `vault_secret` example.
- [credential-vault.md](credential-vault.md) gets a first line that points here.
- The access design gets the 6 edits of section 6.4 and the floor command line of section 6.1.
- The vault entry of `docs/architecture/primitives.zon`, if one exists, gets the new summary. Not checked.

## 11. Not checked

- The contents of the authenticated data of the seal, and whether `crypto.zig` has key rotation code to trim.
- Whether every tool result passes `secret_mask`, and how codemode reaches the `Known` set.
- Whether a field check in front of `http{}` refuses an unknown field such as `vault_secret` today.
- What environment the harness gives a child process: whether a `run{}` child gets the variables of ymir-server
  (section 3.5), and whether a second guard for `vault set` inside a run could use it.
- The request form of the std HTTP client in Zig 0.17.1 that gives the response headers, and whether `fetch`
  decodes a compressed body by itself (slice 1).
- Whether the loopback listener of the MCP HTTP tests can serve the live path tests of slice 1.
- Whether the spill file and the output preview pass `secret_mask` with the session's known set (slice 3).
- The exact line ranges of the harness `redactor` fields and of the card code in the policy folder; section 4
  marks them as estimates.
- Whether `docs/architecture/primitives.zon` has a vault entry.
