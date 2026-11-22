# Privacy

ymir has no account and no server of its own. It sends no telemetry and no usage data to its authors. It keeps its
data in files on your machine. This page lists the files, what leaves the machine, and how to delete the data.

## What is stored where

`STATE` is the state root: `~/.ymir-zig` on macOS and Linux, `%LOCALAPPDATA%\ymir-zig` on Windows, or the folder of
`--state DIR` or `YMIR_STATE_DIR`. `ROOT` is the project: the first folder at or above the working folder that has a
`.git` entry.

| What | Where | Contents |
|---|---|---|
| Sessions | `ROOT/.ymir/local-zig/sessions/ID/session.db` | the whole conversation: prompts, answers, thinking, each tool call and its output, the policy events |
| Worker runs | `ROOT/.ymir/local-zig/runs/ID/session.db` | one worker's conversation |
| Project | `ROOT/.ymir/local-zig/project.db` | the session list, settings, plans, runs, mail, the search index |
| Worktrees | `ROOT/.ymir/local-zig/worktrees/` | the git checkouts of workers |
| Settings | `STATE/settings.json`, `ROOT/.ymir/settings.json`, `ROOT/.ymir/local-zig/settings.json`, the session's `settings.json` | modes, models, rules, sandbox switches |
| Keys | the environment of the host | the provider keys (`ANTHROPIC_API_KEY` and the others) |
| Env file | `STATE/env` | `NAME=value` secrets that ymir masks in tool results |
| Planner | `STATE/planner.db` | plans, steps, criteria and entries |
| Consent | `STATE/trust.db`, `STATE/mcp.db`, `STATE/plugins.db` | the trusted working trees, MCP servers and plugins |
| Host | `STATE/host.db`, `STATE/run/host/` | the host's socket and the log of `ymir-tui` |
| Bench files | the files that `YMIR_RUN_STATS`, `YMIR_CALL_BODY` and `YMIR_HTTP_LOG` name | run statistics, the last request body, HTTP timings; only when you set these variables |

ymir deletes no session history. A file stays until you delete it.

## What leaves your machine

- **To the model provider** of the session, at each request: the system prompt (ymir's instructions, the project's
  `AGENTS.md`, the skills), the conversation so far and the tool descriptions. A tool result holds what the agent
  read or ran: file contents, command output, search hits. ymir masks known key shapes in tool results first
  ([docs/security.md](security.md#secret-masking)). Other secrets in files that the agent reads go to the provider.
  The provider's terms decide how long it keeps them.
- **Claude Code sessions:** the `claude` program sends its own requests to Anthropic under its own terms.
- **Update check:** only when you run `ymir-server update --check`. It sends one request to `api.github.com` for the
  latest release of the repository that the build names. The request holds the user agent `ymir-server/VERSION` and
  nothing about your projects.
- **Update install:** only when you run `ymir-server update --install`. It sends the same request; when the release is
  newer, it downloads two files of that release from `github.com`: `SHA256SUMS` and the archive for your system. GitHub
  can redirect them to its file hosts (`objects.githubusercontent.com`, `release-assets.githubusercontent.com`). The
  requests hold the same user agent and nothing about your projects.
- **MCP servers and plugins** that you install and trust can send data where they are built to send it.
- **Commands that the agent runs** can use the network as the `sandbox_net` setting allows.

The server makes no other request of its own.

## How to delete it

- A session: close it, then delete `ROOT/.ymir/local-zig/sessions/ID/`.
- All the data of one project: stop the host, then delete `ROOT/.ymir/local-zig/`.
- Keys: remove them from the environment and from `STATE/env`.
- Everything: stop the host, then delete `STATE` and the `.ymir/local-zig/` folder of each project.
- Data that a provider already has: ask that provider. ymir cannot delete it.
