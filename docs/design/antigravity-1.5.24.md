# Antigravity 1.5.24

Keep `agy acp` in charge of each turn. Expose ymir tools through MCP. Read quota and model
metadata on demand through `agy usage --output-format json` and `agy models`, not Google APIs.
Use the model IDs the CLI actually lists; not every family has every effort. Use native fork
only when advertised. Treat ACP resource-not-found as a lost conversation, not a stalled turn.

Audit (2026-12-04): no code reads agy or Google tokens, and no code calls a Google model or
quota endpoint with agy credentials. The Gemini API key provider uses the user's own key.
The old `/usage` probe sent an ACP prompt to a clean agy session; `agy usage` replaces it.
The credential pool test names an `antigravity` slot, but no import spec fills one.

Native fork is not used yet. Each ymir session gives agy its own `--gemini-dir`, and the
adapter has no `session/load`, so a forked runner cannot see the parent conversation. The
fork keeps the history replay until a lane shares or copies the conversation folder.

Launch: `agy acp --gemini-dir <session> --agent ymir --disable-telemetry
--dangerously-skip-permissions`, always under ymir's OS sandbox with the `model_proxy` profile,
also when the process sandbox setting is off. The profile writes only the session folder and
the agy trees, reads only the system trees, the session folder, the agy trees and its binaries,
hides the project, ymir's state and the floor's secrets (also from a socket connect), and leaves
the network open but for the MCP sockets of other sessions. agy starts in its session folder, and ACP `session/new` gets that folder as `cwd`. Where
no OS sandbox works, agy does not start. The `ymir` agent has `tools: []`, ACP `fs` and
`terminal` client calls get -32601, and the first built-in tool (or a `tool_call` with no name)
stops the child. See `antigravity-permissions-review.md`.

Check the existing launch policy against 1.5.24; do not silently change permissions. Omit
conversation deletion until ownership can be proved. Interactive themes, dictation, remote
control and swarm UI do not affect this ACP client.

## 1.6.4 update (2026-12-24)

- Per-session `antigravity-cli/settings.json` is now rendered inside `--gemini-dir` with
  `agentMode: ""`, `toolPermission: "request-review"`, `artifactReviewPolicy: "always-proceed"`,
  `allowNonWorkspaceAccess: false`, `showTips: false`, `showFeedbackSurvey: false`,
  `permissions.allow: ["mcp(ymir/codemode)"]`, and `permissions.deny` covering `read_file(*)`,
  `write_file(*)`, `command(*)`, `read_url(*)`, and `execute_url(*)`.
- `config/mcp_config.json` uses the canonical `url` key instead of the legacy `serverUrl` key.
- `ANTIGRAVITY.levels` and `AntigravityEffort` include `none` and `max` alongside `low`, `medium`,
  `high`, and `xhigh`.
- `agy` 1.6.4 fixes macOS Keychain refresh contention (`errSecDuplicateItem`) across concurrent
  `agy acp` sessions, fixes `session/load` and `session/resume` `cwd` handling, and supports
  `session/fork` (still deferred until conversation-folder sharing is wired).
