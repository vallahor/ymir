# Configuration

ymir reads its settings from files. Each file is one ZON struct or one JSON object: a key is a
setting name, its value is the setting's value. The files have no version field. ymir keeps keys
it does not know when it writes a file.

The SQLite databases hold only the data that ymir queries at run time: sessions, runs, workflows,
backlog, lessons and usage. A setting is never in a database.

ymir reads the files as JSON5: comments, trailing commas, unquoted keys and single-quoted
strings are allowed. `Infinity` and `NaN` are refused. ymir writes plain JSON.

### `settings.zon`

The global layer is also read from `~/.ymir/settings.zon`, in Zig's own data format:

```zig
.{
    // Comments are allowed. `.auto` and "auto" are the same value.
    .mode = .auto,
    .effort = "high",
    .@"x_with-a-dash" = .{ 1, 2, 3 },
}
```

- When `settings.zon` is there, it is the layer, and `settings.json` next to it is not read. A
  `settings.zon` that is not valid does not fall back to `settings.json`: the layer is empty and
  its policy denies everything until the file is fixed.
- A write keeps the format of the file that is there. With no file, ymir makes `settings.zon`. A
  write drops the comments, as it does in a JSON file.
- `.{}` is the empty object and the empty array. ymir takes the one that is valid for the
  setting. ymir does not write a value that would not read back, such as an empty array in a key
  that it does not know: a new file is then `settings.json`, and an existing `settings.zon` stays
  as it is with an error that names the key.
- Only a `settings.zon` in a folder named `.ymir` is read. A state folder of another name
  (`--state DIR`) has `settings.json` only.
- The other layers are `settings.json` only, because the policy guards protect those files by
  name. ymir refuses `<root>/.ymir/settings.zon` with an error, and does not read a
  `settings.zon` in `.ymir/local/` or in a session's folder.

## Layers

A setting comes from the most specific layer that sets it, in this order (the last wins):

1. **default**: the value in the table below.
2. **global**: `~/.ymir/settings.zon`, else `~/.ymir/settings.json`. On Windows: `%USERPROFILE%\.ymir\settings.json`. With
   `--state DIR` or `YMIR_STATE_DIR`: `DIR/settings.json`. A session writes this file only
   when its environment has `YMIR_STATE_DB` (`{"db":"<state>/ymir.db"}`), which the host gives
   each runner and worker; else `settings/write` refuses the global scope with "no global
   settings here: the runner knows no ymir.db (YMIR_STATE_DB)".
3. **project shared**: `<root>/.ymir/settings.json`, committed with the repository. It may not
   set `env`, `secrets`, `secret_grants`, `policy_grants` or `roots_file`.
4. **project local**: `<root>/.ymir/local/settings.json`, ignored by git.
5. **session**: `settings.json` in the session's folder.

The project root is the first folder at or above the working folder that has a `.git` entry (a
folder, or a file in a worktree). Without one, the working folder is the root.

A value that is not valid for its setting, or that sits in a layer the setting does not allow,
is refused: ymir names the file and the key, and the layer below gives the value. A file that is
not valid JSON or ZON is an empty layer; ymir names the file and the line, and that layer's policy
denies everything until the file is fixed.

Two settings add up instead of replacing: every layer keeps its `policy` rules (lowest layer
first), and the `secret_grants` and `policy_grants` lists of the project and session layers join.

The setting `subagents_budget` was removed: ymir does not read it and refuses to write it.

Keys that start with `x-ymir/` belong to the server: `settings/write` refuses them.

## Reload

A session reads every layer's file when it starts. ymir reads the files again when a file's
modification time or size changes: it checks them when a turn starts and on `settings/read`, so
an edit by hand takes effect there with no reload. A reload (`/reload_settings`, the wire method
`x-ymir/settings/reload`) reads them at once. When an edit by hand is not valid, the old set
stays and a `status.updated` warning names each bad file and its error.

A reload is atomic. ymir first reads and checks every layer. When a file is not valid, or a
value is refused, the reload fails: the error names each file and its error, and all the old
settings stay in force. When every file is good, all the layers change at once. A turn that
runs during the reload sees the old set or the new set, never a mix.

The policy check follows the set in force: each new set builds its policy in the same step.
The policy block of the system prompt stays as it is, so the cached prompt stays: the next
request carries one `[ymir policy]` notice with the new rules. The notice is a message in the
user role; the session stores it as an item, so a resume does not send it again. The new block goes into the
system prompt when a fresh prompt goes out anyway: after a fold, a rewind, a model change or
a cold cache.
Each turn runs the `model` in force; when no layer sets `model`, the environment variable
`YMIR_MODEL` gives it.

For a native session, `YMIR_MODEL_FALLBACK=provider/id` names the model to use once after
transient or login recovery ends. A quota or permanent error does not use this route.
`YMIR_PREWALK=provider/id` keeps the session on its initial model for planning. The request
after the first batch with `edit` or `write` uses the specified Worker model.
`YMIR_FALLBACK_THINKING` and `YMIR_PREWALK_THINKING` can set the thinking level for their routes.
Each route uses the named provider's own credential. The session keeps its history and policy.

`settings/write` changes one layer the same way: the new set replaces the old one whole. It
reads the file again only when the file's modification time or size changed since the last
read.

The language table (the `languages` setting over the built-in list) comes from the layers on
every load: at session start, on a reload and after a write. A language that a settings file
adds stays after a restart and after a reload; a reload with no file change gives the same
table.

## Settings

At startup the server host reads `keep_awake` from the global settings file. With
`"when_working"` (the default), the host prevents system sleep during work, even with the GUI
closed. It releases the assertion after about a minute without work. On a Mac connected to AC
power this also prevents clamshell sleep. The screen can still sleep, and lock settings do not
change. Set `"keep_awake": "never"` and restart the host to leave system sleep to the OS.

<!-- settings table: rendered from server/src/settings/table.zig -->
| Name | Value | Default | Layers | Effect |
|---|---|---|---|---|
| `mode` | one of "read-only", "ask", "auto", "full" | `"auto"` | global, project shared, project local, session | The security mode: what asks. read-only denies writes, ask asks for every action that is not a read inside the workspace, auto and full allow all. |
| `model` | a string "provider/id" | none | global, project shared, project local, session | The model a session runs. |
| `fallback` | a string "provider/id" | none | global, project shared, project local, session | The model to use when model is not usable here. |
| `thinking` | one of "adaptive", "off", "low", "medium", "high", "xhigh", "minimal", "max" | `"adaptive"` | global, project shared, project local, session | The thinking level of requests. |
| `context` | a JSON object | none | global, project shared, project local, session | Context window limits; each layer's object merges field by field into the fold policy. at: the context size in tokens past which the agent summarizes its older steps, at most 85% of the model's window. The environment variable CTX_AT (the bench's) overrides at in a main session. |
| `tools_mode` | one of "all", "codemode" | `"codemode"` | global, project shared, project local, session | The tools the provider gets: all sends every tool and codemode, codemode sends codemode alone. The environment variable YMIR_TOOLS overrides it. |
| `tools_mode_models` | an object of "provider/id" to "all" or "codemode" | none | global, project shared, project local, session | A model's own tools mode, over tools_mode. A layer replaces the object of the layers below whole. |
| `sandbox` | one of "on", "off" | `"off"` | global, project shared, project local, session | The OS sandbox around the agent's shells, in every mode (off by default). |
| `sandbox_level` | one of "off", "floor_state", "floor_secrets", "floor_startup", "open", "standard", "guarded", "locked" | `"standard"` | global, project shared, project local, session | How strict the sandbox is, from the least strict: off (no lock, the floor too), floor_state, floor_secrets and floor_startup (the floor locks one by one), open (the whole floor; writes and network open), standard, guarded (writes in the project only, no tool caches, the network at most the allowlist, a short environment), locked (writes in the scratch folder only, no network). sandbox off turns off the OS sandbox only. |
| `sandbox_net` | one of "off", "localhost", "allowlist", "on" | `"allowlist"` | global, project shared, project local, session | The network of sandboxed shells: off, localhost only, the hosts of net_allow, or open. |
| `net_allow` | an array of "host" or "host:port" strings | none | global, project shared, project local | The hosts sandboxed shells may reach when sandbox_net is allowlist. A leading *. matches every subdomain; no port means ports 80 and 443; :* means every port. |
| `sandbox_bash` | one of "ask", "read", "all" | `"all"` | global, project shared, project local, session | In ask mode, which sandboxed bash calls run without a card: none, read-only commands, or all. |
| `policy_enabled` | one of "off", "on" | `"off"` | global, project shared, project local, session | Whether the security policy gate evaluates tool calls (off by default). |
| `policy_default` | one of "ask", "deny" | `"ask"` | global, project shared, project local, session | Default policy decision when policy_enabled is on and no rule matches (ask or deny). |
| `policy` | an object whose "rules" is an array of objects | none | global, project shared, project local, session | The security policy rules. Every layer keeps its own rules. A bad value fails closed. |
| `secret_grants` | an array of paths, each absolute or starting with "~/" | none | project local, session | Hidden paths the user allowed. The project local and session lists add up. |
| `policy_grants` | an array of non-empty strings | none | project local, session | Asked actions the user allowed ("<kind> <target>"). The project local and session lists add up. |
| `env` | a JSON object | none | global, project local | Environment variables for the agent's processes. |
| `secrets` | any JSON value | none | global, project local | Secret values the server masks in tool results and spill files; tools do not get them. |
| `roots_file` | a string: an absolute path or one that starts with "~/" | none | global, project local | The user's library roots file, in place of ~/.ymir/roots.json. A change in a running session takes only a file that the shell sandbox protected at session start: the roots file that the session started with, or a file in `<project>/.ymir/roots.d/` (make that folder before the session starts). Another file is refused; a hand edit keeps the default roots files and gives a `roots_file` warning. |
| `codemode_stream` | one of "on", "reads", "off" | `"on"` | global, project shared, project local, session | What a codemode call runs while the model still writes it: on runs each complete statement at once, effects too, while no policy layer is set (under a layer, as reads); reads starts its literal reads early and the rest at the end; off runs it all at the end. The environment variable YMIR_CODEMODE_STREAM overrides it. |
| `codemode_preferred` | true or false | `true` | global, project shared, project local, session | The codemode description starts with the line that prefers codemode for chains of calls, and bash's description ends with one. It is prompt text only: it allows or refuses no tool. |
| `effort_escalate` | one of "off", "on", "force" | `"off"` | global, project shared, project local, session | After a structured failure, send the next request one effort level up: on where the prompt cache keeps, force always, off never. |
| `fast_mode` | true or false | `false` | global, project shared, project local, session | Request faster output inference on providers and models that support it (higher token pricing when enabled). |
| `thinking_display` | one of "omitted", "summarized", "updates" | `"omitted"` | global, project shared, project local, session | How thinking blocks are displayed on providers that support it: omitted (fastest, signatures only), summarized, or updates (short progress notes). |
| `session_start` | one of "launch_folder", "git_root" | `"launch_folder"` | global, project shared, project local | Where a new session starts: the folder where ymir was started (or the path given), or the project root (the first folder at or above it with a .git entry). |
| `start_subagent_context` | any JSON value | none | project local | Receiver-local files and role-specific signatures in a subagent's first notice. |
| `claim_policy` | any JSON value | none | global, project shared, project local | How subagents claim files. |
| `checks` | any JSON value | none | global, project shared, project local | The project's checks. |
| `gate` | any JSON value | none | global, project shared, project local | The gate a subagent's result passes before a merge. |
| `share_policy` | any JSON value | none | global, project shared, project local | What a shared session may show. |
| `cross_read` | one of "open", "locked" | `"open"` | global, project shared, project local, session | Whether another session may read this session's or project's conversations, runs, mail and plans (open or locked). |
| `summarize_model` | a string "provider/id" | `"anthropic/claude-haiku-5-5"` | global, project shared, project local, session | The cheap model used by subagent.summarize{} and agent.summarize{} when model= is not given. |
| `verb_models` | an object of start verb or "default" to {model, effort, allowed} | none | global, project shared, project local, session | The model per start verb: model is the verb's default model, effort its effort (low, medium, high, xhigh), allowed the only models a model= override may name. A field the verb does not set comes from default. A layer replaces the object of the layers below whole. |
| `idle_alarm_min` | an integer from 0 to 4294967295 | `20` | global, project local | Minutes before a subagent sends its parent an idle notice; 0 turns it off. |
| `keep_awake` | one of "when_working", "never" | `"when_working"` | global | Block system sleep. |
| `languages` | an array of language entries, each an object with a non-empty "id" | none | global, project shared, project local, session | What the server knows per language, merged over the built-in list: an entry with a known id replaces the fields it gives, "remove": true removes the id, a new id goes first. |
| `test_parsers` | an object of format name to Lua source, a .lua file or null | none | global, project shared, project local, session | Test-output parsers in Lua by format name, over the bundled ones; null removes a name. Only the global layer may name a .lua file. |
| `test_reuse` | one of "on", "off" | `"on"` | global, project shared, project local, session | Reuse passing test results when no project file changed; off always runs. |
| `auto_download` | one of "off", "on" | `"off"` | global, project local | Install a pinned tree-sitter grammar the first time a file needs it: the server downloads its files and compiles them. Off, nothing downloads or compiles by itself; the grammar stays not installed and its files get the line finder. |
| `grammar_offer` | one of "ask", "never" | `"ask"` | global, project local | Whether a client offers the missing tree-sitter grammars of the project's languages when it opens the project. never: no offer card; the grammars command still shows it. |
| `search` | one of "fff", "rg", "builtin" | `"fff"` | global, project shared, project local, session | Where grep and find look for files first: fff, then rg, then the server's own walk. YMIR_SEARCH overrides this setting with fff, rg or builtin. rg starts at rg, builtin uses the walk alone. A backend that is missing or cannot take a search gives way to the next one. Every backend skips the files that .rgignore, .ignore, .gitignore (in each folder from the project root down) or .git/info/exclude ignores; read and edit still take them by path. |
| `theme` | one of "terminal", "targino", "catppuccin_mocha", "catppuccin_macchiato", "catppuccin_frappe", "catppuccin_latte", "rose_pine", "rose_pine_moon", "rose_pine_dawn", "nord", "dracula", "kanagawa_wave", "everforest_dark", "one_dark", "solarized_dark", "solarized_light", "github_dark", "github_light", "tokyo_night", "tokyo_night_storm", "tokyo_night_day", "gruvbox_dark", "gruvbox_light", "alduin", "asciinema", "aurora_light", "ayu_dark", "ayu_light", "everforest_light", "fahrenheit", "flexoki_dark", "flexoki_light", "harper", "hybrid_dark", "hybrid_light", "jellybeans", "macos_classic_dark", "macos_classic_light", "mellifluous_dark", "mellifluous_light", "molokai_dark", "molokai_light", "spaceduck", "tokyo_moon", "twilight" | none | global, project shared, project local, session | The color theme of the clients. Unset, the terminal client uses terminal (the terminal's own colors) and the window client targino; the window client does not list terminal and shows its default for it. |
| `claude_attribution` | one of "inherit", "off", "on" | `"inherit"` | global, project local | The attribution of the Claude Code backend's commits and pull requests. inherit adds nothing to the settings file ymir gives Claude, so Claude's own settings decide; off sets the commit and pr texts to empty and includeCoAuthoredBy to false; on adds nothing either and leaves Claude's default attribution. |
| `backends` | an object of backend id ("claude-code", "antigravity") to {path, max_children} | none | global, project local | Agent backend overrides by backend id (claude-code, antigravity): path overrides the discovered executable (absolute path or starting with ~/), and max_children sets the concurrent child limit (positive integer). No setting adds argv. |
| `retention_days` | an integer of 1 or more | `30` | global, project local | Days to keep stored bundles of rejected or superseded branches before automatic pruning. |
| `handoff_on_resume` | true or false | `true` | global, project shared, project local, session | Append the deterministic handoff packet after the resume note when resuming a subagent run. |
| `strategies` | an object of task kind (code, fix, review, investigate, design, docs, integrate, eval, summarize) to a strategy reference | none | project local, session | Strategy reference per task kind, overriding the baked default. A layer replaces the object of the layers below whole. |
| `strategy_skill` | a non-empty skill name string | none | project local, session | Skill name consulted when a task kind has no entry in strategies. |
| `strategy_trial` | an object of task kind (code, fix, review, investigate, design, docs, integrate, eval, summarize) to {"candidate": <strategy ref>, "every": <integer >= 1>} | none | project local | Candidate strategy and cadence ({candidate, every}) per task kind; every Nth start without explicit strategy= runs the candidate from trial. |
| `subagent_routes` | an object of route role (exec, think, urgent) to a non-empty array of "provider/model@effort" strings (no Sonnet models) | none | global, project local, session | Ordered "provider/model@effort" routes per subagent role (exec, think, urgent); Sonnet model ids are refused. |
<!-- end of settings table -->
