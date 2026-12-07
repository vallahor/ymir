# Zero-Leak Credential Vault, Egress Injection, and Streaming Redaction

Design for Ymir-native credential storage, human-approved host and placement egress injection, chained subagent grants, and 2-layer chunk-safe redaction (Lesson #299).

---

## 1. Problem & Threat Model

Today Ymir protects host secret files on disk via owner-only mode detection (`server/src/platform/secrets.zig`), the built-in policy floor (`server/src/policy/check.zig`), and the OS sandbox (`server/src/sandbox/profile.zig`). However, when a session or subagent legitimately needs an external API token, passing the raw secret through environment variables, command arguments, or MCP headers exposes it to five leak paths:

1. **Prompt & transcript exposure**: a command or script echoes `env`, an error trace, or a curl debug line containing the raw secret into model context or session history.
2. **Egress exfiltration / host confusion**: a compromised or prompt-injected subagent sends a granted secret to an unapproved host, an internal RFC1918/loopback address (SSRF / DNS rebinding), or a cross-host HTTP `302` redirect target.
3. **Placement downgrade**: a bearer token intended only for an `Authorization` header is placed into a URL query string or JSON body where upstream proxies and access logs record it.
4. **Split-chunk response echo**: an upstream HTTP service echoes request headers or tokens back across chunked response boundaries (or compressed/encoded forms) so naive per-chunk string matching misses the secret.
5. **Privilege creep across subagent trees**: a child worker inherits a wider credential set than its parent, or continues using a grant after a parent or user revokes or expires it.

### Security Goals & Trust Boundaries

- **Untrusted**: model outputs, subagent prompts, codemode scripts, bash commands, external HTTP servers, and untrusted repository settings (`.ymir/settings.json`).
- **Trusted**: the host/runner Zig process (`server/src/host/`, `server/src/runner/`), policy engine (`server/src/policy/`), OS filesystem permissions, and authenticated user answers on the wire approval card (`request/approval`).
- **Core invariant**: raw secret bytes exist only inside trusted host/runner memory during bounded cryptographic unsealing and outbound HTTP serialization, are zeroized immediately after use, and never cross into model context, shell environments, tool arguments, spill files, audit logs, or subagent IPC rows.

---

## 2. Primitive & Ownership Root

Planned entry for `docs/architecture/primitives.zon` under `.group = .server_exec` (alongside `policy_sandbox`) once V1 lands:

```zon
.{
    .id = "credential_vault",
    .group = .server_exec,
    .name = "Encrypted credential vault, egress injection, and redaction",
    .summary = "AES-256-GCM vault, opaque handles, host/placement injection, chained grants, and 2-layer redaction.",
    .review = .policy,
    .skill = .zig_lang,
    .test_filter = "vault",
    .code = .{"server/src/vault/"},
    .docs = .{ "docs/security.md", "docs/design/credential-vault.md" },
},
```

Planned architecture invariant for `docs/architecture/primitives.zon` `.invariants`:

```zon
.{
    .id = "zero_leak_credentials",
    .summary = "Subagents hold opaque handles only; raw secrets unseal only at approved egress and redact on every sink.",
    .code = .{ "server/src/vault/", "server/src/policy/", "server/src/harness/" },
    .docs = .{"docs/design/credential-vault.md"},
},
```

### Ownership & Module Boundaries

| Planned module | Responsibility | Integrates with |
|---|---|---|
| `server/src/vault/crypto.zig` | AES-256-GCM seal/open, canonical AAD framing, key loading, `secureZero` helpers | `std.crypto`, `server/src/platform/secrets.zig`, `server/src/platform/harden.zig`, `server/src/platform/write_target.zig`, `server/src/platform/file_lock.zig` |
| `server/src/vault/store.zig` | Encrypted vault storage (`<state>/vault/vault.db` or sealed envelope store), rotation, CRUD | `server/src/platform/paths.zig`, `server/src/store/sqlite.zig` |
| `server/src/vault/handles.zig` | Opaque handle minting, run-scoped handle binding, handle lookup | `server/src/subagent/run.zig` |
| `server/src/vault/grants.zig` | Chained subagent grant storage and live parent-chain intersection | `server/src/subagent/db.zig`, `server/src/policy/layers.zig` |
| `server/src/vault/egress.zig` | Host/placement policy check, human approval bridge, HTTP request injection | `server/src/policy/gate.zig`, `server/src/policy/approval.zig`, `server/src/sandbox/net.zig`, `server/src/providers/transport.zig`, `server/src/mcp/http.zig` |
| `server/src/vault/redact.zig` | Layer 1 chunk-safe streaming redactor + Layer 2 multi-encoding sink redactor | `server/src/harness/bash.zig`, `server/src/harness/spill.zig`, `server/src/policy/audit.zig`, `server/src/subagent/result.zig` |

No C libraries are used. All cryptography uses Zig `std.crypto`.

---

## 3. Data Model & Zig Enums

All closed sets are Zig enums inside the server and compared with `switch`, never `std.mem.eql`. String conversion happens only at wire, CLI, and SQLite edges via `std.StaticStringMap` / `std.meta.stringToEnum`, rejecting unknown values as errors.

### Bounded Limits

```zig
pub const CREDENTIAL_ID_BYTES_MAX: u32 = 64;
pub const SECRET_BYTES_MAX: u32 = 8192;
pub const HANDLE_TOKEN_BYTES: u32 = 32; // 16 random bytes as lowercase hex
pub const ALLOWED_HOSTS_MAX: u32 = 32;
pub const HOST_BYTES_MAX: u32 = 255;
pub const GRANTS_PER_RUN_MAX: u32 = 64;
pub const CHAIN_MAX: u32 = 8; // matches server/src/subagent/db.zig HOPS_MAX
pub const NEEDLE_BYTES_MAX: u32 = SECRET_BYTES_MAX * 6; // worst-case \u00XX JSON expansion
pub const NEEDLES_PER_SECRET_MAX: u32 = 16;
pub const ACTIVE_SECRETS_MAX: u32 = 64;
pub const STREAM_CHUNK_BYTES: u32 = 16 * 1024;
```

### Closed-Set Enums

```zig
/// Cryptographic domain separation bound into AES-GCM AAD.
pub const VaultPurpose = enum(u8) {
    egress_secret,
    mcp_secret,
    provider_secret,
    key_wrap,
};

/// Ownership scope bound into AES-GCM AAD so ciphertexts cannot be transplanted.
pub const OwnerKind = enum(u8) {
    global_user,
    project,
    session,
    run,
};

/// Where an injected credential may appear on an outbound HTTP request.
/// Default is always `.headers_only`.
pub const FillPlacement = enum(u8) {
    headers_only,
    query,
    body_json,
    basic_auth,
};

/// Bitmask of approved placements for intersection across parent chains.
pub const PlacementSet = std.enums.EnumSet(FillPlacement);

/// Secret strength class used by Layer 2 weak-secret standalone guards.
pub const SecretStrength = enum(u8) {
    strong,
    weak,
};

/// Egress injection verdict recorded in audit and returned to callers.
pub const EgressDecision = enum(u8) {
    allow,
    ask_user,
    deny_no_grant,
    deny_revoked,
    deny_expired,
    deny_host_not_allowed,
    deny_placement_not_allowed,
    deny_insecure_scheme,
    deny_internal_address,
    deny_chain_depth,
};

/// Encoding class generated for 2-layer redaction needles.
pub const RedactForm = enum(u8) {
    raw,
    url_percent_upper,
    url_percent_lower,
    form_plus,
    json_escaped,
    base64_std,
    base64_url,
};
```

### Encrypted Storage Layout & AAD Binding

- **Location & permissions**: stored under `<state_root>/vault/` (`server/src/platform/paths.zig`), inside `@ymir_state` so the built-in policy floor (`server/src/policy/check.zig`) denies every agent read/write even in `mode: full`. Directory mode is `0o700`, vault files and local master key (`master.key`) are `0o600` (matching `server/src/platform/secrets.zig:private`). Writes use atomic temp-file + `fsync` + rename (`server/src/platform/write_target.zig`) guarded by `server/src/platform/file_lock.zig`.
- **Master key**: 256-bit key stored in the OS keychain when enabled, or in `<state_root>/vault/master.key` (`0o600`, hardened via `server/src/platform/harden.zig`). Key rotation increments `key_version: u32` and re-seals records atomically.
- **Cipher**: `std.crypto.aead.aes_gcm.Aes256Gcm` with a fresh 96-bit nonce (`[12]u8`) drawn from `std.Io.randomSecure` on every write and a 128-bit authentication tag (`[16]u8`). Nonce generation failure fails closed (no fallback PRNG).
- **Strict canonical AAD**: fixed binary length-prefixed encoding to prevent field-boundary collisions:

```text
aad = "ymir.vault.v1"
   || u8(purpose)
   || u8(owner_kind)
   || u32_be(owner_id.len)      || owner_id
   || u32_be(credential_id.len) || credential_id
   || u32_be(version)
```

Because `(purpose, owner_kind, owner_id, credential_id, version)` are authenticated in AAD:
- Swapping a ciphertext blob between two credential rows, two projects, or two purposes fails GCM tag verification (`error.AuthenticationFailed`).
- Rolling back a rotated credential to an older version fails AAD verification against the catalog's current `version`.
- **Zeroization**: every plaintext secret buffer, unwrapped key, Base64/JSON/URL expansion scratch buffer, and outbound header/body scratch slice is wrapped in a `SecretBuf` struct whose `deinit()` calls `std.crypto.secureZero(u8, slice)` before freeing or returning from stack scope.

### Opaque Handle & Record Model

```zig
pub const VaultRecord = struct {
    credential_id: []const u8,
    version: u32,
    key_version: u32,
    purpose: VaultPurpose,
    owner_kind: OwnerKind,
    owner_id: []const u8,
    strength: SecretStrength,
    nonce: [12]u8,
    tag: [16]u8,
    ciphertext: []const u8,
    /// Human-approved exact host allowlist. Empty by default -> fail closed.
    allowed_hosts: []const HostRule = &.{},
    /// Human-approved placements. Defaults to headers_only only.
    allowed_placements: PlacementSet = PlacementSet.initOne(.headers_only),
    created_ms: i64,
    rotated_ms: i64,
};

pub const HostRule = struct {
    /// Lowercase ASCII host without scheme or path (no `*` wildcard).
    host: []const u8,
    /// Explicit port (default 443 for HTTPS).
    port: u16 = 443,
    /// Plain HTTP is refused unless explicitly approved for a specific host.
    allow_http: bool = false,
};

/// Opaque reference exposed to agents, scripts, and tool calls.
/// Format on wire/text: "ymir_cred_<32 lowercase hex chars>".
/// Bound in host memory to (run_id, credential_id, lease_epoch); never reusable
/// outside its run or after grant revocation.
pub const OpaqueHandle = struct {
    token: [HANDLE_TOKEN_BYTES]u8,
    run_id: []const u8,
    credential_id: []const u8,
    created_ms: i64,
};
```

---

## 4. Egress Injection & Approval Flow

### No Raw Secrets in Agent Execution

- Subagents, codemode scripts, bash shells, and MCP tool definitions receive only `ymir_cred_<token>` opaque handles (for example via a handle catalog query or explicit tool argument).
- Raw secret bytes are never placed in child process `env`, CLI `argv`, prompt text, transcript messages, or SQLite `run.data` / `mail` rows.
- Tool calls that pass a handle into an unapproved sink (e.g., `bash` echo or `file.write`) only ever see the inert opaque token string.

### Where Egress Injection Happens

Injection executes exclusively inside trusted host/runner network code:

1. **Host HTTP egress tool / runner egress client** (over `std.http.Client` and `server/src/providers/transport.zig` DNS/connect infrastructure): codemode scripts, tools, and sandboxed workflows perform authenticated HTTP requests through a structured host egress call specifying `(url, method, headers, query, body, credential_bindings)`.
2. **MCP HTTP transport** (`server/src/mcp/http.zig`): resolves configured credential handles at request construction time and injects headers on the outbound `std.http.Client` request.
3. **Sandbox proxy boundary** (`server/src/sandbox/proxy.zig`): the proxy enforces `server/src/sandbox/net.zig` allowlists and DNS-rebinding checks on `CONNECT` and plain `http://`. Because Ymir does **not** perform TLS MITM inside `proxy.zig`, HTTPS credential injection is never performed by rewriting encrypted `CONNECT` tunnels; sandboxed processes that need authenticated HTTPS must invoke the host egress seam (or a local host-terminated egress gateway) so TLS terminates at the trusted host `std.http.Client`.

### Injection Rules & Fail-Closed Guards

Before unsealing a secret for an outbound request, `egress.prepare()` checks every condition in order:

1. **Handle & run binding**: resolve `OpaqueHandle` for the calling `run_id`; unknown or foreign handle -> `deny_no_grant`.
2. **Live chained grant evaluation** (Section 6): compute effective `(allowed_hosts, allowed_placements, expires_at_ms)` across the live parent chain -> fail closed on missing grant, revocation, expiry, or depth overflow.
3. **Scheme & redirect safety**: require `https://` unless the matching `HostRule` explicitly has `allow_http = true`. Disable automatic redirects (`redirect_behavior = .unhandled`) on every credentialed request so an upstream `301`/`302`/`307` cannot forward injected credentials to a different host.
4. **Host & DNS-rebinding validation**: parse and normalize target `(host, port)`. Require an exact match in the effective `allowed_hosts` (default empty -> `deny_host_not_allowed`). Resolve DNS via `server/src/sandbox/net.zig` rules and refuse private, loopback, link-local, and metadata IPs (`deny_internal_address`) unless explicitly permitted by a literal-address rule, then connect to the validated IP directly so DNS cannot rebind between check and connect.
5. **Placement check**: verify the requested `FillPlacement` is present in effective `allowed_placements` (default `.headers_only`):
   - `.headers_only`: inject only into a named HTTP header (e.g., `Authorization: Bearer <secret>` or `X-Api-Key: <secret>`), rejecting CR/LF bytes in secret or header name to prevent header injection.
   - `.basic_auth`: base64-encode `username:secret` into `Authorization: Basic <b64>` inside a `SecretBuf`.
   - `.query`: percent-encode secret into a named query parameter only when `.query` was explicitly human-approved for that host.
   - `.body_json`: serialize secret as a JSON string value at an explicit JSON pointer path only when `.body_json` was explicitly human-approved for that host.
6. **Compression hygiene**: on credentialed requests, either omit `Accept-Encoding` or restrict it to encodings the host decodes before Layer 1 redaction (`identity`, `gzip`, `deflate`) so compressed echoes cannot bypass streaming byte redaction.
7. **Unseal, transmit, zeroize**: unseal the secret with AAD verification into a stack/arena `SecretBuf`, serialize the outbound request, immediately zeroize the plaintext secret and request buffer once written to the socket, and keep only the compiled Layer 1 redactor state alive until the response stream finishes.

### Human Approval Flow

Host and placement approvals reuse Ymir's existing approval pipeline with one stricter rule: **credential egress approval requires a human answer**.

```text
Subagent/Tool request (handle, host:port, fill_placement)
  │
  ▼
egress.evaluate() ──► grant covers (host, placement)? ──yes──► unseal & inject
  │ no
  ▼
policy/gate.zig -> policy/approval.zig (project.db `approval` row + nonce)
  │  escalates directly to top session `sup:<session>`
  │  (NEVER auto-answered by `parent_model` or bypassed by `mode: full`)
  ▼
wire `request/approval` card shown on drive clients:
  - Credential ID & label (never raw secret)
  - Target host:port & scheme
  - Requested FillPlacement (highlighting non-default query/body_json)
  - Caller chain (`main -> orchestrator -> workflow -> worker`)
  - Choices: `once`, `session`, `project` (persists to vault allowed_hosts/placements), `deny`
  ▼
`answered_by == "user"` required -> audit row in `policy_event` (`server/src/policy/audit.zig`)
  │  timeout / unattended / cancel / non-user -> fail-closed deny
  ▼
Proceed to unseal & inject (or return redacted refusal)
```

---

## 5. 2-Layer Streaming Redaction Algorithm

Redaction runs in two independent layers so no single bypass leaks a secret.

### Layer 1: Chunk-Safe Streaming Response / Echo Redaction

Every HTTP response body (headers, status text, and streamed body bytes) returned from a credentialed egress call passes through `StreamRedactor` before any byte is delivered to the caller, tool output, or spill file.

#### Needle Compilation

For each secret active on the request (and optionally active in the run's lease table, bounded by `ACTIVE_SECRETS_MAX`), build the normalized needle set $N$ covering raw and encoded forms (see Layer 2 encoding table). Let:

$$L_{\max} = \max_{n \in N} |n| \qquad (1 \le L_{\max} \le \text{NEEDLE\_BYTES\_MAX})$$

For typical run sizes ($|N| \le 64 \times 16 = 1024$), needles compile into a bounded byte-transition Aho-Corasick automaton (or length-bucketed prefilter + exact check when $|N| \le 16$) allocated once per request/run with a hard state budget.

#### Overlap Tail Buffer & Chunk-Boundary Math

To prevent a secret split across adjacent network chunks $B_0, B_1, \dots, B_k$ from bypassing redaction:

- Allocate a fixed tail buffer `tail` of capacity $R = L_{\max}$ bytes (1 byte beyond $L_{\max} - 1$ so weak-secret right-delimiter lookahead at $W[e]$ is always in-window), a 1-byte `prev_byte: ?u8` (left-delimiter lookahead across window slides), and a contiguous scan buffer of size $R + C$, where $C = \text{STREAM\_CHUNK\_BYTES} = 16\text{ KiB}$.
- Initially `tail_len = 0`, `prev_byte = null`.
- On each incoming chunk $B_i$ of length $m$ (after transport chunked-transfer decoding and optional decompression):
  1. Construct scan window $W = \text{tail}[0..\text{tail\_len}] \mathbin{\|} B_i$ of length $w = \text{tail\_len} + m$.
  2. Scan $W$ left-to-right for leftmost-longest matches of any $n \in N$.
  3. **Safe emission boundary**:
     - Any match starting at index $p < w - R$ has end index $e = p + |n| \le (w - L_{\max} - 1) + L_{\max} = w - 1 < w$. Therefore, **every match beginning before $w - R$ is completely contained within $W$ together with its trailing lookahead byte $W[e]$** (and its leading lookahead byte is `if (p == 0) prev_byte else W[p - 1]`).
     - Conversely, any match that could straddle the end of $W$ into $B_{i+1}$ (or whose trailing delimiter lies in $B_{i+1}$) must start at some index $p \ge w - R$.
  4. Walk matches in $W$ up to `safe_end = if (w > R) w - R else 0`:
     - Emit unmatched bytes before each match start $p$ (clamped to `safe_end`).
     - If a complete match starts at $p < \text{safe\_end}$ (its end $e < w$ is already known and boundary guard passes): emit `[REDACTED]` (fixed replacement token) and advance cursor `pos = e`.
     - Stop once `pos >= safe_end` (or when a match starts at $p \ge \text{safe\_end}$, leaving it for the next chunk where its longest extension and right boundary are visible).
  5. Update `prev_byte = if (pos > 0) W[pos - 1] else prev_byte`, copy the unconsumed suffix $W[\text{pos}..w]$ (length $\le R$) into `tail[0..w - pos]`, set `tail_len = w - pos`, and zeroize the consumed prefix of the scan buffer.
- On stream EOF (`finish()`):
  1. Run the same leftmost-longest match loop over `tail[0..tail_len]` with `safe_end = tail_len`.
  2. Emit all remaining unmatched bytes and `[REDACTED]` replacements.
  3. Zeroize `tail`, scan buffer, and compiled needle state on `deinit()`.

**Correctness guarantee**:
- **Zero split-chunk bypass**: for any secret occurrence of length $\ell \le L_{\max}$ starting at global byte offset $g$, when the chunk containing $g + \ell - 1$ arrives, byte $g$ is still in $W$ (since it was never $\ge R$ bytes behind the window end while incomplete), so the complete needle appears contiguously inside $W$ and is matched and replaced.
- **Zero false fragmentation**: a byte is emitted only once no needle of length $\le L_{\max}$ starting at or before it can still complete in a future chunk.
- **Bounded memory**: working memory is strictly $O(R + C)$ independent of total response stream size.
- **HTTP headers & trailers**: response headers and trailers are scanned with the same matcher before being returned to callers (with header folding normalized).

### Layer 2: Multi-Encoding Sink Redaction & Weak-Secret Guard

Layer 2 runs synchronously at every output and persistence sink in the server:
- Tool stdout/stderr previews (`server/src/harness/bash.zig`) and spill files (`server/src/harness/spill.zig`, written through a streaming `Layer2Writer` so large spilled outputs are never written unredacted to disk).
- Tool errors, runner diagnostics, and provider/MCP error excerpts.
- Policy audit rows (`server/src/policy/audit.zig`, extending existing prefix/Bearer redaction).
- Subagent handoff results, answers, and inter-agent mail bodies (`server/src/subagent/result.zig`, `server/src/subagent/db.zig`).

#### Encoded Needle Expansion

For each active plaintext secret $s$:

| Form | Construction | Notes |
|---|---|---|
| Raw | `s` | Exact byte sequence. |
| URL-encoded (`%XX`) | Percent-encode non-unreserved bytes (`[^A-Za-z0-9._~-]`) in both uppercase (`%2F`) and lowercase (`%2f`). | Also include fully percent-encoded variant for punctuation-heavy tokens when distinct. |
| Form-encoded (`+`) | `application/x-www-form-urlencoded` where `0x20` encodes as `+` and other non-unreserved bytes as `%XX` (upper & lower). | Deduplicated against URL-encoded when `s` contains no spaces. |
| JSON-escaped | Standard JSON string body (`\"`, `\\`, `\/`, `\b`, `\f`, `\n`, `\r`, `\t`, control bytes as `\u00xx`/`\u00XX`), plus HTML-safe escapes (`\u003c`, `\u003e`, `\u0026`) when `<`, `>`, `&` appear. | Catches secrets serialized inside JSON error responses or logs. |
| Base64 (standard `+/`, URL-safe `-_`) | Both exact encoded form (padded and unpadded) AND **3-phase shifted interior slices** (offsets $\equiv 0, 1, 2 \pmod 3$). | Catches secrets embedded inside larger Base64 blobs (e.g., `Basic user:secret` or JWT/JSON payloads). |

#### Base64 3-Phase Alignment Math

Base64 maps every 3-byte group to 4 ASCII characters. When secret $s$ of length $n$ appears inside a larger payload at byte offset $o$, its alignment is $r = o \bmod 3 \in \{0, 1, 2\}$:

- **Phase $r = 0$**: encode $s$ directly. The first $4 \lfloor n / 3 \rfloor$ output characters depend **only** on $s$ (the trailing partial group for $n \bmod 3 \in \{1, 2\}$ mixes with the next byte and is trimmed for the shifted needle; the full padded/unpadded encoding is kept as an exact needle).
- **Phase $r = 1$**: encode `[0x00] || s` (length $n + 1$). Drop the first **2** Base64 characters (which depend on the preceding unknown byte). Drop the trailing **2** characters if $(n + 1) \bmod 3 == 1$, or trailing **1** character if $(n + 1) \bmod 3 == 2$.
- **Phase $r = 2$**: encode `[0x00, 0x00] || s` (length $n + 2$). Drop the first **3** Base64 characters. Drop the trailing **2** characters if $(n + 2) \bmod 3 == 1$, or trailing **1** character if $(n + 2) \bmod 3 == 2$.

Each phase is emitted in both standard (`+/`) and URL-safe (`-_`) alphabets, deduplicated, and discarded if the invariant interior slice is shorter than `BASE64_SHIFTED_MIN_CHARS` (12 chars, requiring $n \ge 10$ bytes for shifted matching).

#### Weak-Secret Standalone Guard

Short or low-entropy secrets (e.g., `dev`, `secret`, `123456`, `admin`) can appear inside ordinary code, file paths, or prose. Blind substring replacement would corrupt tool output and diffs.

1. **Classification at vault write/load**:
   - Secrets shorter than `SECRET_MIN_BYTES = 4` are rejected at vault ingest.
   - `strong`: `s.len >= 12` and at least 2 character classes (or `s.len >= 16`, or Shannon entropy $\ge 3.2$ bits/byte with `s.len >= 10`).
   - `weak`: all other accepted secrets (`4 <= s.len < 12`, single-class numeric/lowercase words, or low entropy). Vault CLI/UI warns the user when storing a weak secret.
2. **Matching rule**:
   - `strong` secrets: unconditional substring redaction across all raw and encoded forms (including shifted Base64 slices with length $\ge 12$).
   - `weak` secrets: **standalone boundary check required**. A candidate match at $[p, e)$ is redacted only if:
     - the byte immediately before $p$ (if $p > 0$) is a delimiter (not `[A-Za-z0-9_-]`), AND
     - the byte immediately after $e$ (if $e < \text{len}$) is a delimiter (not `[A-Za-z0-9_-]`), OR
     - the match occurs inside a recognized secret-bearing header/field value (`Authorization:`, `X-Api-Key:`, `token=`, `password=`, `Basic <b64>` decoded payload).
   - Weak secrets do **not** emit shifted Base64 interior needles (only exact padded/unpadded Base64 with boundary check) to prevent false positives on arbitrary Base64 payloads.

---

## 6. Chained Grant Evaluation

Ymir runs hierarchical trees (`main -> orchestrator -> workflow -> worker`, up to `HOPS_MAX = 8` in `server/src/subagent/db.zig`), matching the narrow-only worker-chain rule in `server/src/policy/layers.zig`.

### Grant Record Model (SQLite `project.db`)

```zig
pub const CredentialGrant = struct {
    grant_id: i64,
    /// Scope owner: "sup:<session>" for main, or worker run_id.
    principal_id: []const u8,
    credential_id: []const u8,
    /// Explicit host allowlist for this hop; empty -> fail closed.
    allowed_hosts: []const HostRule,
    /// Allowed placements for this hop; defaults to headers_only.
    allowed_placements: PlacementSet,
    /// Wall-clock expiry in ms (0 = session-scoped until session ends).
    expires_at_ms: i64,
    /// Non-zero when revoked; immediately invalidates this hop and all descendants.
    revoked_at_ms: i64,
    /// "user" for root human approvals, or parent principal_id for delegated narrowing.
    granted_by: []const u8,
};
```

### Live Chain Intersection Algorithm

Grants are **never** snapshotted once at worker spawn and trusted thereafter. On every egress request from run $r$, `grants.evaluate_live(db, run_id, credential_id, now_ms)`:

1. **Resolve lineage**: walk `run.parent` in `project.db` (`server/src/subagent/db.zig`) from leaf $r$ up to root `sup:<session>`, collecting `[u_0 = root, u_1, ..., u_k = r]`.
   - If depth $> \text{CHAIN\_MAX}$ or any cycle/missing parent is detected -> return `deny_chain_depth` (fail closed).
   - Verify every intermediate principal is neither revoked nor missing its root session.
2. **Start from vault baseline**: load the vault record's human-approved `(V.allowed_hosts, V.allowed_placements)` for `credential_id`. If `V.allowed_hosts.len == 0` -> `deny_host_not_allowed`.
3. **Intersect every hop $u_i$ in `[u_0 .. u_k]`**:
   - Load `CredentialGrant` row for `(u_i, credential_id)`. Missing row -> `deny_no_grant`.
   - Check revocation: if `grant.revoked_at_ms != 0` -> `deny_revoked`.
   - Check expiry: if `grant.expires_at_ms != 0 and now_ms >= grant.expires_at_ms` -> `deny_expired`.
   - Intersect hosts: `eff_hosts = intersect_hosts(eff_hosts, grant.allowed_hosts)` (two rules intersect only on identical `(host, port)`, and `allow_http = a.allow_http and b.allow_http`). If `eff_hosts.len == 0` -> `deny_host_not_allowed`.
   - Intersect placements: `eff_placements = eff_placements.intersectWith(grant.allowed_placements)`. If `eff_placements.count() == 0` -> `deny_placement_not_allowed`.
   - Narrow expiry: `eff_expires_ms = min_nonzero(eff_expires_ms, grant.expires_at_ms)`.
4. **Return effective grant** or exact `EgressDecision` denial reason (written to `policy_event` via `server/src/policy/audit.zig`).

### Properties

- **Monotonic narrowing**: a parent can delegate a subset of its hosts, placements, and remaining TTL to a child, never a superset.
- **Immediate cascading revocation**: setting `revoked_at_ms = now_ms` on an orchestrator or workflow row (or revoking the root session grant) causes the very next egress attempt from any descendant worker to fail closed with `deny_revoked` without needing to message or kill live workers first.
- **Crash/DB-error fail-closed**: any SQLite read error, malformed JSON host list, or unknown enum tag returns denial rather than falling back to cached state.

---

## 7. Incremental Implementation Slices (V1..V4)

Each slice is independently shippable, follows red-first testing (`docs/testing.md`), and carries `.review = .policy` because every slice touches security-sensitive boundaries (cryptography, policy gates, network egress, or redaction).

### V1: Encrypted Vault Storage & Zeroized Buffers

- **Scope**: `server/src/vault/crypto.zig`, `server/src/vault/store.zig`, CLI/wire vault management commands (add/rotate/revoke/list metadata only), `docs/architecture/primitives.zon` primitive registration.
- **Policy review markers**: `[review:policy]` AES-256-GCM nonce/AAD construction, `0o700`/`0o600` file permission enforcement (`server/src/platform/secrets.zig` alignment), `std.crypto.secureZero` coverage on all error/defer paths, atomic locked writes.
- **Red-first test cases**:
  1. Round-trip seal/open succeeds only with identical `(purpose, owner_kind, owner_id, credential_id, version)` AAD; mutating any single AAD field or ciphertext/tag byte fails with `error.AuthenticationFailed`.
  2. Nonce uniqueness across repeated seals of the same credential and version increment on rotation; replaying an older version ciphertext against current metadata fails AAD check.
  3. Vault directory/file creation enforces `0o700`/`0o600` on POSIX and fails closed if an existing key file has group/other permissions (`mode & 0o077 != 0`).
  4. `SecretBuf.deinit()` zeroes backing memory on both normal return and `errdefer` unwind.
  5. Unknown enum strings at storage/CLI boundary return parse errors (no silent fallback).

### V2: Opaque Handles, Egress Injection & Human Approval Flow

- **Scope**: `server/src/vault/handles.zig`, `server/src/vault/egress.zig`, wire `request/approval` card payload for host/placement approval, `server/src/policy/gate.zig` & `server/src/policy/approval.zig` integration, MCP HTTP (`server/src/mcp/http.zig`) and host HTTP egress seam.
- **Policy review markers**: `[review:policy]` default-empty `allowed_hosts` fail-closed gate, `.headers_only` default `FillPlacement`, human-only approval enforcement (`answered_by == "user"`, never `parent_model` or `mode: full` bypass), DNS-rebinding/internal-IP rejection (`server/src/sandbox/net.zig`), redirect suppression on credentialed requests, CR/LF header injection rejection.
- **Red-first test cases**:
  1. New credential has empty `allowed_hosts` and `.headers_only` placement; any egress attempt without approval fails closed with `deny_host_not_allowed`.
  2. Attempting `.query` or `.body_json` placement when only `.headers_only` is approved fails closed with `deny_placement_not_allowed`.
  3. Opaque handle minted for `run_A` is rejected when presented by `run_B` (`deny_no_grant`); child process env/argv never contains plaintext secret bytes.
  4. Credentialed request refuses `http://` unless `allow_http = true`, refuses private/loopback DNS resolution (`deny_internal_address`), and does not follow a `302` redirect to another host.
  5. Approval card rejects non-user / unattended / timed-out answers and writes one redacted `policy_event` audit row (`server/src/policy/audit.zig`).

### V3: 2-Layer Streaming & Sink Redaction

- **Scope**: `server/src/vault/redact.zig`, Layer 1 integration into host HTTP egress and `server/src/mcp/http.zig` response streams, Layer 2 integration into `server/src/harness/bash.zig`, `server/src/harness/spill.zig`, `server/src/policy/audit.zig`, and `server/src/subagent/result.zig`.
- **Policy review markers**: `[review:policy]` chunk-boundary overlap math ($R = L_{\max}$ with 1-byte boundary lookahead), bounded memory/state caps, decompression-before-redaction ordering, weak-secret boundary guard vs strong-secret coverage, spill-file streaming redaction (zero unredacted bytes on disk).
- **Red-first test cases**:
  1. **Split-chunk adversarial test**: feed an echoed secret byte-by-byte (`chunk_size = 1`), 2-byte chunks, and split at every index $1 \dots |n|-1$ across `STREAM_CHUNK_BYTES` boundaries -> 100% redacted, zero raw fragments leaked.
  2. **Multi-encoding matrix**: verify redaction of raw, `%XX` uppercase/lowercase URL-encoded, form `+`-encoded, JSON-escaped (`\"`, `\\`, `\u0026`), and Base64 standard + URL-safe across all 3 alignment phases ($o \bmod 3 \in \{0, 1, 2\}$) embedded inside larger payloads (`Basic user:secret`, JSON blobs).
  3. **Gzip/deflate echo test**: compressed HTTP response echoing a secret is decoded before Layer 1 redaction and never leaks plaintext.
  4. **Weak-secret standalone guard**: weak secret `dev` redacts in `token=dev` and `"dev"` without corrupting `developer` or `/dev/null`; strong 24-byte secret redacts everywhere even inside concatenated strings.
  5. **Spill & audit sink test**: oversized bash/tool output written to `server/src/harness/spill.zig` and `policy_event` rows contain zero raw or encoded secret bytes on disk.

### V4: Chained Subagent Profile Grants & Live Revocation

- **Scope**: `server/src/vault/grants.zig`, SQLite schema migration for `credential_grant` in `project.db`, subagent/workflow spawn delegation hooks (`server/src/subagent/run.zig`, `server/src/subagent/db.zig`, `server/src/workflow/runtime.zig`).
- **Policy review markers**: `[review:policy]` live parent-chain intersection (no stale spawn-time cache), monotonic narrowing invariant (hosts, placements, TTL), cascading revocation latency (immediate on next egress), `CHAIN_MAX` depth and cycle fail-closed handling.
- **Red-first test cases**:
  1. **4-hop intersection (`main -> orchestrator -> workflow -> worker`)**: worker effective hosts and placements equal the exact intersection of all 4 hops; child requesting a host or placement absent from any ancestor fails closed.
  2. **Live revocation**: revoking the orchestrator's grant while a leaf worker is running causes the worker's very next egress call to return `deny_revoked` immediately.
  3. **Live expiry**: advancing injected `Clock` past any ancestor's `expires_at_ms` returns `deny_expired` even if the leaf's own TTL has not expired.
  4. **Chain integrity**: missing parent row, parent cycle, or chain depth `> CHAIN_MAX` fails closed (`deny_chain_depth` / `deny_no_grant`).
  5. **Escalation rejection**: a worker attempting to widen its own or a child's grant to add a host or upgrade `.headers_only` to `.query` is rejected.
