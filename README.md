# ymir

ymir is an agent server for coding. Any client talks to it over one wire.

## What it is

`ymir-server` runs the agent: the host (one per user) and one runner per open session. Clients such as the
terminal UI `ymir` and the desktop GUI `ymir-gui` connect to the host over a local socket and speak the wire: JSON lines
with methods and events ([docs/wire.md](docs/wire.md)). Sessions, plans and settings stay on your machine.

- **Codemode.** The model writes Lua. One script runs many tools in one round trip.
- **Policy and an OS sandbox, on by default.** Rules decide each tool call. The shells run in Seatbelt on macOS and
  in bwrap on Linux.
- **Declarative workflows and plans.** A session can run durable `.zon`/Lua workflows (`workflow.start`) with
  isolated git worktrees, independent reviews, and live plans.
- **Prompt cache.** The request layout keeps the provider's cached prefix, so a long session costs less.
- **Plugins and MCP.** Native plugins use a C ABI; Lua plugins run on the same evaluator as codemode. MCP servers
  add tools.
- **One-shot use.** `ymir -p PROMPT` runs one prompt with no screen, for scripts and CI.

## Install

ymir has no package in a package manager yet. Get a release folder, or build from source. The full steps, the
checksum check and the uninstall are in [docs/install.md](docs/install.md).

macOS and Linux, from a release folder:

```
cd ymir-VERSION-OS-ARCH
shasum -a 256 -c SHA256SUMS      # Linux: sha256sum -c SHA256SUMS
cp ymir-server ymir libfff_c.* ~/.local/bin/
```

Windows: the host does not run on Windows yet, and the release has no `ymir` TUI binary for Windows. `ymir-server script`
and the other command line tools work.

From source, with Zig 0.18 (`minimum_zig_version` in `build.zig.zon`):

```
zig build -Doptimize=ReleaseFast
```

Select frontends with `-Dui=none|tui|gui|both` (default `tui`). The binaries are installed in `zig-out/bin` (see
[docs/gate.md](docs/gate.md)).

## Quick start

Set the key of one provider, then run one prompt:

```
export ANTHROPIC_API_KEY=...
ymir -p "List the files of this project" --model anthropic/MODEL
```

Without `-p`, `ymir` opens the terminal UI with the sessions of the current folder's project. The client starts the
host (`ymir-server` beside the client's binary) when no host runs.

The first run, step by step (the build, each route to a model, the keys, the log and how to stop the host):
[docs/quickstart.md](docs/quickstart.md).

## Providers

Each built-in provider reads its key from one environment variable (`server/src/providers/descriptor.zig:BUILT_IN`).
The model is `provider/id`: the `model` setting, `--model`, or `YMIR_MODEL`.

| Provider | Key |
|---|---|
| `anthropic` | `ANTHROPIC_API_KEY` |
| `openai` | `OPENAI_API_KEY` |
| `openai-chatgpt` | `CHATGPT_ACCESS_TOKEN` (a ChatGPT subscription) |
| `openrouter` | `OPENROUTER_API_KEY` |
| `google` | `GEMINI_API_KEY` |
| `deepseek`, `mistral`, `groq`, `cerebras`, `fireworks`, `together`, `xai`, `nvidia`, `moonshotai` | `DEEPSEEK_API_KEY`, `MISTRAL_API_KEY`, `GROQ_API_KEY`, `CEREBRAS_API_KEY`, `FIREWORKS_API_KEY`, `TOGETHER_API_KEY`, `XAI_API_KEY`, `NVIDIA_API_KEY`, `MOONSHOT_API_KEY` |
| `vercel-ai-gateway` | `AI_GATEWAY_API_KEY` |
| `zai`, `zai-api` | `ZAI_API_KEY`, `ZAI_GENERAL_API_KEY` |

A local model server that speaks the OpenAI chat API is one more descriptor. See
[docs/providers.md](docs/providers.md#add-an-openai-compatible-provider).

## Clients

- `ymir`: the terminal client (TUI and `-p` one-shot mode).
- `ymir-gui`: the desktop GUI (`zig build -Dui=gui` or `zig build run_gui`).
- Any program that speaks the wire is a client. [docs/wire.md](docs/wire.md) has the methods, the events and a
  minimal client in Lua.

## Configuration

The settings are JSON files in layers; the last one that sets a key wins:

1. global: `~/.ymir/settings.json`;
2. project shared: `<root>/.ymir/settings.json`, committed (it can only make security stricter);
3. project local: `<root>/.ymir/local/settings.json`;
4. session: `settings.json` in the session's folder.

Every key is in [docs/configuration.md](docs/configuration.md).

## Security

The default mode is `auto`: a tool call that no rule matches runs. The OS sandbox is on in every mode. It confines
the agent's processes: their writes, their reads of hidden paths, the network and the process limits. It does not
confine the code of a native plugin or the request to the provider. On Windows it only limits the process tree. A
rule can ask, and the question goes to the client of the session for an answer.

How to report a problem: [SECURITY.md](SECURITY.md). Modes, rules, the sandbox and trust:
[docs/security.md](docs/security.md).

## Extending

- **Native plugins** use the C ABI of `sdk/plugin/ymir_plugin.h`. A plugin can add a provider, a tool, a context
  hook or a command. `ymir-server plugin-check DIR` checks a package.
- **Lua plugins** run on the server's Lua evaluator. They act only through the harness API.
- **MCP servers** (stdio or HTTP) add their tools under `mcp__`. See [docs/mcp.md](docs/mcp.md).

The plugin API and a complete example: [docs/plugins.md](docs/plugins.md).

## Scripts and CI

`ymir -p PROMPT [--output-format text|json|stream-json] [--mode MODE] [--model PROVIDER/ID] [--max-cost USD] [dir]`

| Exit code | Meaning |
|---|---|
| 0 | the run is done |
| 1 | the run failed, or no host started |
| 2 | a usage error |
| 3 | `--max-cost` stopped the run |

In one-shot use, nobody answers a question: each approval gets no.

## Privacy

ymir sends no telemetry. It keeps sessions, settings and state in files on your machine. Each request sends the
conversation and the tool results to the provider you chose. The server makes no other request of its own; the
update check and the update install run only when you run `ymir-server update --check` or `--install`. The full
list: [docs/privacy.md](docs/privacy.md).

## How it works

The host keeps the projects and starts a runner process per open session. The runner runs the turn loop: it sends a
request, streams the answer, runs the tool calls through the policy check and sends the results. Each session
stores its events in its own SQLite file. The chapters: [docs/how-ymir-works.md](docs/how-ymir-works.md).

## Contributing

Read [CONTRIBUTING.md](CONTRIBUTING.md) and [AGENTS.md](AGENTS.md). Build, check, gate, and release steps are native
Zig programs in `build.zig` and `tools/` ([docs/development.md](docs/development.md), [docs/gate.md](docs/gate.md)).

## Licence

MIT: [LICENSE](LICENSE). The licences of the packages that ymir uses: [THIRD_PARTY.md](THIRD_PARTY.md).
The Levi layout engine and the Titan UI layers take design ideas, and no code, from GPUI, gpui-component, Rune and
Taffy: see "Design references" in [THIRD_PARTY.md](THIRD_PARTY.md).
