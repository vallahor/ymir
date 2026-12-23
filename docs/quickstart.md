# Quick start

This page tells you how to build ymir, start `ymir-tui`, choose a model and stop the host. It is for the first run
on macOS or Linux. On Windows the server uses a [named pipe](wire.md#transport), without a TUI.

## Build

You need Zig 0.17.1. Run the build from the repository root:

```
zig build -Doptimize=ReleaseFast
```

The binaries `ymir-server`, `ymir` (terminal UI and print mode), and `ymir-gui` (desktop GUI) are in
`zig-out/bin`. Use `-Dui=tui` or `-Dui=gui` to select one frontend, or run `zig build tui`, `zig build gui`,
or `zig build clients` to build client binaries without rebuilding `ymir-server`. Keep the client binary next to
`ymir-server`: it starts the `ymir-server` beside it. To put them on PATH, read
[install.md](install.md#put-it-on-path).

## Start ymir-tui

1. Go to the folder of your project.
2. Set the key or the model of a route (the next section).
3. Start the client:

   ```
   ymir-tui
   ```

The screen shows the sessions of the project on the left. Press `n` to make a new session. Type a prompt and press
Enter.

When no host runs, `ymir-tui` starts one. The host gets the environment of `ymir-tui`: the provider keys and
`YMIR_MODEL`. The host continues to run after `ymir-tui` stops. Thus, when you change a key or `YMIR_MODEL`, stop
the host (see [Stop the host](#stop-the-host)) and start `ymir-tui` again.

## Choose a provider and a model

A model has the form `provider/id`, for example `anthropic/MODEL` or `openai/MODEL`. Replace `MODEL` with a model
id of the provider. ymir does not make this choice for you.

You can set the model in three places. The first that has a value wins:

1. The palette, for one session: click the model chip under the prompt, or press ⌘K (Ctrl+K), type model and press
   Enter. The models show by provider; a provider with no key has the mark "no key: connect it in Settings →
   Providers". Type `provider/id` for a model the list does not hold: it shows as a row with "use this model".
2. The `model` key in `~/.ymir/settings.json`, for all sessions: `{"model": "anthropic/MODEL"}`. With
   `YMIR_STATE_DIR` or `--state DIR`, the file is `settings.json` in that folder.
3. The `YMIR_MODEL` environment variable of the host.

### A provider key

Set the key of one provider before the host starts, then choose a model of that provider:

```
export ANTHROPIC_API_KEY=...
export YMIR_MODEL=anthropic/MODEL
ymir-tui
```

For OpenAI, use `OPENAI_API_KEY` and `openai/MODEL`. The table of all providers and their keys is in
[README.md](../README.md#providers).

### The Claude subscription

A model `claude-code/sonnet`, `claude-code/opus` or `claude-code/haiku` runs the session in Claude Code, on your
Claude subscription. ymir starts the `claude` program for each session.

1. Install Claude Code. The `claude` program must be on the PATH of the host.
2. Log in: `claude auth login`.
3. Set the model before you make the session:

   ```
   export YMIR_MODEL=claude-code/sonnet
   ymir-tui
   ```

   Or set `{"model": "claude-code/sonnet"}` in `~/.ymir/settings.json`.
4. Press `n` for a new session. A new session with a `claude-code` model opens in Claude Code.

A session keeps the agent of its start. A `claude-code` model that you choose in a session of ymir's own agent does
not move that session to Claude Code: make a new session.

### No model

When no model is set, a prompt gets no reply. It fails with the next step:

```
No model is set.
To choose one: click the model chip under the prompt,
or press ⌘K (Ctrl+K), type model, press Enter.
Or set the model setting or YMIR_MODEL to provider/id.
```

The last line names the provider keys that the host has, or tells you to set one. Other failures:

| What you see | What to do |
|---|---|
| `The model anthropic/MODEL needs ANTHROPIC_API_KEY.` | Set the key in Settings → Providers (no restart). Or choose a model of a provider that has a key. |
| `The model X has no known provider.` | Write the model as `provider/id`. Use a provider of the table in [README.md](../README.md#providers). |
| `claude-code/sonnet runs in a Claude Code session` | Set the model in `~/.ymir/settings.json` or in `YMIR_MODEL`, then make a new session. |
| `Claude Code (claude) is not on PATH.` | Install Claude Code, log in, then send the prompt again. |
| `HTTP 404: ...` or another provider error | The provider refused the request. Make sure that the model id is correct. |

## The keys

| Key | Where | What it does |
|---|---|---|
| `n` | the sessions list | makes a new session |
| Ctrl+B | everywhere | shows or hides the sessions list |
| Tab | everywhere | moves the focus: the sessions list, the timeline, the prompt |
| Enter | the prompt | sends the prompt; while a turn runs, puts it in the queue for after the turn |
| Enter | the sessions list | opens the session |
| Enter | the timeline | opens or closes a tool row |
| Alt+Enter | the prompt | starts a new line (Shift+Enter also, in a terminal that sends it); while a turn runs, sends the prompt to that turn as a steer |
| Esc | while a turn runs | stops the turn or the shell line |
| Esc | the palette, a question | goes back one level, or closes |
| `/` | an empty prompt | opens the palette: the commands and each setting with its value. Type to filter: the better match comes first. Enter turns a setting on or off, or opens its choices or a typed value. A choice closes the palette and counts at once |
| `@` | the prompt | shows the files that match the word after `@`; Tab puts the path in the prompt |
| `!` | the start of the prompt | `!cmd` runs a shell line with the policy check and the sandbox |
| Ctrl+C | everywhere | stops `ymir-tui`; the host continues to run |

## The state and the log

The state folder `<state>` is `~/.ymir`, or the folder of `YMIR_STATE_DIR` or `--state DIR`. It holds:

- `<state>/settings.json`: the settings of all projects.
- `<state>/run/host/server.sock`: the socket of the host.
- `<state>/run/host/server.lock`: the host holds it while it runs. A second host for the same state folder stops at
  its start and names the pid of the first one.
- `<state>/run/host/ymir-tui.log`: the log of `ymir-tui`. Read it when the screen stops or shows an error.

The sessions are in the project, in `.ymir/local/sessions`. The full list of files is in
[privacy.md](privacy.md#what-is-stored-where).

## Stop the host

The host stops cleanly (exit 0) on SIGTERM or SIGINT. Its runners stop too. To stop it:

```
pkill -TERM -f 'ymir-server --host'
```

The next `ymir-tui` starts a new host with the environment that `ymir-tui` has then.
