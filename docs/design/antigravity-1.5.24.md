# Antigravity 1.5.24

Keep `agy acp` in charge of each turn. Expose ymir tools through MCP. Read quota and model
metadata on demand through `agy usage --output-format json` and `agy models`, not Google APIs.
Use the model IDs the CLI actually lists; not every family has every effort. Use native fork
only when advertised. Treat ACP resource-not-found as a lost conversation, not a stalled turn.

Check the existing launch policy against 1.5.24; do not silently change permissions. Omit
conversation deletion until ownership can be proved. Interactive themes, dictation, remote
control and swarm UI do not affect this ACP client.
