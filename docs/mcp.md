# MCP servers

A session can use the tools of MCP servers. Each ready server's tools join the agent's tool set as
`mcp__<server>__<tool>`. A call of such a tool goes through the policy check as every tool call does, then to its
server with the checked arguments. The server's text is the call's result, never instructions
(`server/src/mcp/`).

## Configuration

Servers are rows of the table `mcp_config` in `STATE/mcp.db`, one row per project root and server id:

| Column | Holds |
|---|---|
| `root` | the project root |
| `id` | the server id: the `<server>` part of the tool names |
| `config` | the stored config, one JSON object (below) |
| `trusted` | 1: the user trusts the server |
| `enabled` | 1: the server starts |

A server starts only when its row is trusted and enabled; at most 16 servers start for one root. No model tool writes
these rows. The stored config names environment variables, never secrets: the server reads the values from its own
environment when the session starts. A missing or empty value, or a value with a control byte, stops the start, and
the error text does not hold the value.

`ymir-server mcp install|configure ID JSON`, `mcp trust|enable|disable ID` and `mcp inspect|reload` write and
read these rows for the working tree of `--project ROOT` (default: the current folder); `mcp --help` prints the forms.

```json
{"transport": "stdio", "command": "/usr/local/bin/files-mcp", "args": ["--root", "."], "env": {"API_KEY": "FILES_TOKEN"}}
{"transport": "http", "url": "https://mcp.example/x", "headers": {"Authorization": "EXAMPLE_TOKEN"}}
```

## Stdio servers

`command` is the program and `args` its arguments. `env` maps a variable name in the child to a variable name in the
server's environment. The child gets exactly these variables and no other: no PATH, no HOME and no provider key.

Because a stdio server gets no PATH, a bare command (a name without a slash) resolves only in `/usr/bin:/bin`. Give
the full path of the command in the config. A command that is not found stops the start with the text "the MCP
server did not start: its command was not found", and for a bare command the text names the missing PATH.

## HTTP servers

`url` is the endpoint, `http` or `https`. `headers` maps a header name to a variable name in the server's environment.
Only the `Authorization` and `X-API-Key` headers are allowed.

## Start and failures

All servers start at once, under one startup deadline of 30 s for the handshake and the tool list. Each request also
stops at the server's own time limit. The first server that fails stops the start of all: every child is killed, no
MCP tool is offered, and the session goes on without them. The server log names the server and the reason.
