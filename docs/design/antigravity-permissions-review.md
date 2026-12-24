# Antigravity permissions review

Scope: the launch `agy acp --gemini-dir … --agent ymir --disable-telemetry
--dangerously-skip-permissions` (`server/src/backend/products.zig:168-177`). Review date:
2026-12-04, base `4124768be`. The real `agy` was not run.

## Verdict

No policy failure was observed, and none can be shown from ymir code alone. The route has a
latent policy failure: its only pre-effect guard is that agy honours `tools: []`. ymir cannot
check that guard. This commit closes two defects in ymir code. Two gaps stay open for one lane
(see "Lane").

## 1. Can a denied read, write or run take effect?

The guards, in order:

- The agent file has `tools: []` (`products.zig:333-350`). agy reads it. ymir cannot check it.
- `initialize` sends `fs` and `terminal` client capabilities as false
  (`wire_acp.zig:205-216`). Each client method other than `session/request_permission` gets
  -32601 (`wire_acp.zig:431-443`). This closes only the client-delegated route. A native agy
  tool reads, writes and runs in the agy process, not through ACP.
- `--dangerously-skip-permissions` tells agy not to ask before its tools. So
  `on_permission` (`session.zig:1283-1300`) denies a native tool only if agy still asks.
- `on_tool_start` sees a native tool only from its `session/update` `tool_call`
  (`wire_acp.zig:546-567`, `session.zig:1315-1336`). agy sends that update when the tool
  starts. The tool runs in agy at the same time, so the check comes after the effect.
- The OS sandbox wraps agy only when the process sandbox is on (`child.zig:645-655`, set from
  `procs_switch()` at `runner/process.zig:1368` and `:1391`).

Path, when agy does not honour `tools: []` (a bug, a new built-in, or a version change):

- **Process sandbox off.** The native tool runs with the user's rights. It can read any file,
  write any file and run any program. ymir sees it after it starts. Not closed.
- **Process sandbox on.** `agent_backend_profile` (`child.zig:297-351`) confines writes to the
  session folder, the agy trees, temp, `/tmp` and the cache trees. The network is open. The
  profile has no `hide`: the paths that the codemode floor hides (`@ymir_state`, `@secrets`,
  `sandbox/level.zig:42-43`) stay readable to agy. A native read of ymir state or of a secret
  can take effect, and the open network can carry it out. A run takes effect inside the write
  confinement. Writes outside it are closed.

Two ymir defects made the after-the-fact check weaker. This commit fixes both:

- **The first native tool did not stop agy.** It got a warning. Its `tool_call_update` then
  reached `on_tool_end` (`session.zig:1373-1418`). That function names an unknown id
  `codemode`, so the native output showed as a codemode result and went into the record. Only
  the second native tool stopped the child. Now the first one stops it
  (`session.zig:1315-1336`). `on_line` drops all later lines (`session.zig:870-871`).
- **The title could make a native tool pass as codemode.** `map_tool_name` matched the title
  suffix before the name. The title comes from the model's arguments. A `run_command` titled
  `Run echo mcp_ymir_codemode` was mapped to `codemode`. `on_permission` then sent the allow
  option, and `on_tool_start` let it run. Now a name that is present decides
  (`wire_acp.zig:899-917`). The title is a fallback only when the name is absent.

## 2. Is the after-the-fact detection enough?

No. It reports an effect. It does not prevent one. A stop on the first native tool limits the
damage to one effect, removes the result from ymir's display and record, and usually kills
agy before the model sees the output. A fast read still finishes before the kill. So the stop
on the first tool is needed (done here), but it is not enough.

A guard before the effect needs one of these:

- **Let agy ask.** Remove `--dangerously-skip-permissions`. Then agy sends
  `session/request_permission` before each tool, and `on_permission` already denies all
  tools except codemode. The 1.5.20 golden trace shows that agy asks before the MCP codemode
  call (`testdata/antigravity/session.jsonl:12`). It does not show whether that recording
  used the flag, or whether native tools ask. A real-agy trace must show both before the
  change.
- **Force the sandbox for agy.** Start agy only under the OS sandbox, and refuse to start it
  where the sandbox is off or not available. Add the floor hides (`@ymir_state`, `@secrets`)
  to `agent_backend_profile`, without the agy trees. This bounds a native tool even when agy
  ignores `tools: []`.

Use both. The first stops the effect. The second limits it when agy does not ask.

## 3. Does the terms decision constrain the fix?

`docs/lessons/decisions/antigravity-terms-acp-only.md` forbids changing or bypassing the
official runtime, using credentials outside it, and running a ymir inference loop on agy
completions. It permits third-party UIs over ACP, headless use and supported customization,
including MCP.

- Stopping the child, mapping names, and answering `session/request_permission` are ACP
  client behavior. The terms permit them.
- Removing `--dangerously-skip-permissions` uses agy's supported permission flow. It does
  not change agy.
- An OS sandbox around the unmodified binary does not change agy. It must keep the agy trees
  writable (`products.zig:211-216`) so that agy keeps its own credentials. It must not read or
  copy them.
- Not allowed: patching agy, a proxy that rewrites agy's model traffic, or running agy's tools
  in ymir instead of agy.

## 4. Fix and test

Done in this commit (backend ACP route, one area):

- `on_tool_start` stops the child on the first native tool. The error text
  `Antigravity offered tools other than codemode (<tool>); the backend does not run` is the
  same as before. Only the first native tool no longer produces the warning
  `Antigravity asked for <tool>; only codemode runs here`.
- `map_tool_name` lets a present name decide.
- Test `backend_session rule 4: an agy native tool stops the child before its result shows`
  is a fake agy: the real `AcpAdapter` gets agy-shaped JSON-RPC lines. A native `read_file`
  and a native `run_command` with a codemode-like title each stop the child. The later
  `tool_call_update` with `s3cret` makes no tool row. A permission ask for that
  `run_command` gets the deny option. Red before the fix (`expected .dead, found .in_turn`,
  log `.ymir/local/runs/yw_74c5c051f22e8930/red-rule4.log`), green after.
- Test `backend_session rule 4: conformance stops on extra tools_seen and ACP` now expects a
  stop on the first disallowed tool. The old expectation was a warning.

## Status (lane AGG, `agy-pre-effect-guard`, 2026-12-04)

User decision 2026-12-04: agy is only a model proxy, and ymir runs every tool through
codemode. Done:

- **OS sandbox before the effect.** The descriptor field `confinement = .model_proxy`
  (`descriptor.zig`, set in `products.zig` for `antigravity`) makes `child.start` wrap agy in
  `model_proxy_profile` (`child.zig`) whatever `sandbox_enabled` says. Writes: the session
  folder (`--gemini-dir`) and the agy trees only. Reads (user decision #9770, 2026-12-05: agy
  is only a proxy and gets no more than ymir's own runs): only `Profile.SYSTEM_READS` (system
  programs, libraries, configuration, devices), the session folder, the agy trees, the two
  binaries it runs and, on macOS, the login keychain file (`Profile.read_roots`, reveals). agy
  opens `~/Library/Keychains/login.keychain-db` in its own process for its Google sign-in;
  without it, `session/new` answers "Authentication required". securityd still decides which
  item it gets. Hidden (no read, no write, no socket connect): the
  project folder, its git top and main checkout, also when they hold HOME, ymir's state folder,
  and the floor's `@ymir_state` and `@secrets` paths of HOME (`policy/layers.zig`
  `floor_paths`). The ssh agent socket is denied, and `SSH_AUTH_SOCK` is dropped from agy's
  environment. The session folder, the agy trees, the agy binary and the `ymir-server` bridge
  binary are revealed again after the hides (`Profile.reveal`, written by `seatbelt.zig` and
  `bwrap.zig`). The network is open, but agy connects to no `ymir-mcp-*` socket other than its
  own session's (`socket_prefixes_deny`, `sockets_allow`). A profile path more than 64 folders
  deep refuses the start (`Profile.check_depth`, why: `a path of its sandbox profile is more
  than 64 folders deep`). agy starts in its session folder, and ACP `session/new` gets that
  folder as `cwd`
  (`backend_driver.zig` `session_folder`). A missing capability is never accepted for agy.
- **No OS sandbox: no start.** Where the guard is not available (or passthrough), `child.start`
  returns `error.SandboxMissing` before any folder or process, with the model-visible text
  `Antigravity runs only inside ymir's OS sandbox, and the sandbox does not work here: <why>`
  (`format_sandbox_refusal`). A model proxy without its built profile is refused the same way
  (`spawn_profile`, why: `no sandbox profile was built`), never spawned bare.
- **Sockets in hidden trees (AGG review B1).** Seatbelt checks a Unix socket `connect` as
  `network-outbound`, not as a file read or write, so a hide alone left the host socket in the
  state folder open. `seatbelt.zig` now writes a `network-outbound` deny for every hidden tree
  and read denial, for ymir's own commands too. bwrap needs none: a hidden folder is an empty
  tmpfs, and with read roots a path outside them is not in the sandbox at all.
- **Nameless `tool_call`.** `decode_update` opens a tool for every `tool_call`, also with no
  name and no title (it maps to `tool`, so the session stops the child). With no name, only an
  exact codemode title passes: the tool name or `Run <tool name>` (`map_tool_name`). The old
  suffix matches (`... codemode`, `__codemode`, a trailing `?`) are gone.
- **Trace.** The real agy 1.5.24 ran four times under the new profile, without
  `--dangerously-skip-permissions` (`.ymir/local/runs/yw_6ec0dd9bd009df7c/agy-trace-*`). agy
  asks before the MCP codemode call, and before a native `read_file` outside its workspace. It
  does not ask before a native `read_file` inside its workspace (the session folder). So agy
  does not ask before every native tool: the flag stays, and the sandbox and the stop on the
  first native tool are the guards.

The profile that the code writes for agy (HOME, the worktree as project, a stand-in state
folder) is in `.ymir/local/runs/yw_6ec0dd9bd009df7c/agy-profile-code.sb`. agy 1.5.24 answers
ACP `initialize` and `session/new` under it.

Tests (`child.zig`): `a model proxy runs in its profile with the process sandbox off` (a sibling
folder of the project and a HOME file are refused, also for a session started in HOME; the agy
tree opens), `a model proxy connects to its own MCP socket only` (sockets in the hidden state and
project and another session's MCP socket are refused; the own socket connects), and `a model
proxy profile path past the ancestor limit is refused`. Their red runs are in
`.ymir/local/runs/yw_6ec0dd9bd009df7c/red-*.log` of the lane worktree. agy 1.5.24 answers
`initialize`, `session/new` and a prompt under the profile that the code writes
(`agy-profile-d1.sb`, `agy-smoke-d1.jsonl` in the same folder).

Open:

- The bwrap read roots, reveal binds and own socket bind have no Linux run here. On Linux,
  `/bin` and `/lib` may be links into `/usr`; bwrap binds the folder they name.
- Unix sockets outside the hides and the `ymir-mcp-*` folders (for example a Docker socket)
  stay reachable, as for ymir's own commands.

## Lane (the plan before the status above)

One lane, `agy-pre-effect-guard`. It needs a user decision and a real-agy trace:

1. Record an agy trace without `--dangerously-skip-permissions`, with a prompt that asks for a
   native tool. Show that agy asks before native tools and before the MCP codemode call.
   Then remove the flag from `products.zig:176`. Test: the golden trace with a native tool ask
   gets the deny option, and no `tool_call` with `in_progress` follows it.
2. User decision: always run agy under the OS sandbox. Refuse to start it with a clear notice
   when the process sandbox is off or not available. Add the floor hides to
   `agent_backend_profile`. Test: with the process sandbox off, `launch_child` for
   `antigravity` refuses to start or uses a profile. A fake-backend child cannot read a hidden
   fixture file.
3. Notes for the same lane: `decode_update` ignores a `tool_call` that has no name and no
   title (`wire_acp.zig:552`). Such a native tool is not seen at all: treat it as a disallowed
   tool. The title-only fallback still accepts a title that ends in `codemode`. When the name is
   absent, accept only an exact title.

## 1.6.4 update (2026-12-24)

`products.zig` now renders `antigravity-cli/settings.json` inside the session's `--gemini-dir`
with `agentMode: ""`, `toolPermission: "request-review"`, `allowNonWorkspaceAccess: false`,
`permissions.allow: ["mcp(ymir/codemode)"]`, and `permissions.deny` blocking `read_file(*)`,
`write_file(*)`, `command(*)`, `read_url(*)`, and `execute_url(*)`. `agy acp` evaluates these
rules with strict `Deny > Ask > Allow` precedence as defense-in-depth alongside `tools: []`, the
OS sandbox, and child termination on any native tool call. Removing
`--dangerously-skip-permissions` remains gated on a live 1.6.4 trace verifying that
`mcp(ymir/codemode)` auto-approves cleanly under `settings.json` without stalling turns.
