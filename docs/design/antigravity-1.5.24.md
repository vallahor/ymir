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

Launch: `agy acp --agent ymir --dangerously-skip-permissions`. The `ymir` agent has
`tools: []`, ACP `fs` and `terminal` client calls get -32601, and ymir's OS sandbox wraps
the child when the process sandbox is on. A built-in tool that agy still starts is seen only
after it starts: the first one warns, the second stops the child. A policy lane reviews this.

Check the existing launch policy against 1.5.24; do not silently change permissions. Omit
conversation deletion until ownership can be proved. Interactive themes, dictation, remote
control and swarm UI do not affect this ACP client.
