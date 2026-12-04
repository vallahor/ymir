# Dynamic model catalogs

User decision 2026-12-04, lesson 193 (`model-catalogs-come-from-each-backend-at-run-time`): each
model route lists its models at run time from its own source. ymir caches the list, refreshes it
on an interval or on demand, and keeps the last good list with its age when a refresh fails. A
fixed table is only a seed for the first run without a cache. It never gates use.

Related decisions: `zig-route-plugins-are-three.md` (claude-subscription, openai-chatgpt,
openai-codex; the claude child stays built in), `subscription-providers-are-native-provider-plugins-in-ymir-p.md`,
`subscription-providers-live-in-a-separate-zig-repo.md`, and on lane AG2's branch
`antigravity-terms-acp-only.md` with `docs/design/antigravity-1.5.24.md` ("read model metadata
on demand through `agy models`").

Probed on 2026-12-04 (read-only, no prompt sent): codex-cli 0.174.0, Claude Code 2.1.336,
agy 1.5.24.

## 1. Sources per route

### 1.1 Claude Code (`claude-code/<id>`)

- Source: the SDK control protocol. The `initialize` control request on a stream-json child
  answers with `models`, the list that `/model` shows for the logged-in account. No user message
  goes out, so no model tokens are spent.
- Command (the same argv and env filter as a turn: `products.CLAUDE_CODE`, its `env_drop` and
  `CLAUDE_CODE_OAUTH_TOKEN` when ymir has one):

  ```
  claude -p --input-format stream-json --output-format stream-json --verbose
  stdin:  {"type":"control_request","request_id":"init1","request":{"subtype":"initialize"}}
  then close stdin; read lines until the control_response with request_id "init1".
  ```
- Output (one line; other members cut). The response also holds `account` (email and
  organization). The parser reads `models` only, and never stores or logs `account`.

  ```json
  {"type":"control_response","response":{"subtype":"success","request_id":"init1","response":{
    "claude_code_version":"2.1.336","account":"<not read>","models":[
    {"value":"default","resolvedModel":"claude-opus-5-5","displayName":"Default (recommended)",
     "description":"Opus 5.5 · Best for everyday, complex tasks","supportsEffort":true,
     "supportedEffortLevels":["low","medium","high","xhigh","max"],"supportsThinkingOff":false},
    {"value":"fable","resolvedModel":"claude-fable-5-2","displayName":"Fable 5.2", ...},
    {"value":"claude-haiku-4-5-20251001","displayName":"Haiku 4.5","overflow":true,
     "supportsThinkingOff":true}, ...]}}}
  ```
  14 rows on this account: `default opus fable sonnet haiku claude-fable-5-1
  claude-haiku-4-5-20251001 claude-sonnet-5 claude-opus-5 claude-fable-5 claude-opus-4-8
  claude-opus-4-7 claude-opus-4-6 claude-sonnet-4-6`. Row members: `value description
  displayName overflow resolvedModel supportedEffortLevels supportsAdaptiveThinking
  supportsAutoMode supportsEffort supportsFastMode supportsThinkingOff`.
- Mapping: `id` = `value` (what `--model` takes), `name` = `displayName`, `resolved` =
  `resolvedModel`, `hidden` = `overflow` (the picker puts it under "more"). No context window in
  the row: the window comes from the seed table by `resolvedModel` prefix (section 3.4), else
  `WINDOW_DEFAULT`.
- Effort: `supportedEffortLevels` gives the set; `supportsEffort: false` (or the member absent)
  gives none, and no `--effort` goes on the argv. `supportsThinkingOff` adds `off`. The launch
  keeps `--effort {effort}` (`products.zig:116`, `levels`, `level_config`).
- Cost: one child start, about 1 s (`real 0.95` measured), no model tokens. Claude may make its
  own account calls.
- Other sources checked: `claude --help` names only aliases in prose (no list). The account's
  model list is reachable only through the CLI's own login, so the control protocol is the source.

### 1.2 Codex (`openai-codex/<id>`)

ymir has no codex child backend. The `openai-codex` route runs turns on the Responses wire with
the Codex login (`api_catalog.Login.codex`, `YMIR_CODEX_ACCESS_TOKEN`).

- Source A (primary, user brief): `codex app-server`, JSON-RPC over stdio, method `model/list`.
  It uses Codex's own login (`~/.codex`), so ymir handles no token for the list.

  ```
  codex app-server
  stdin:  {"id":0,"method":"initialize","params":{"clientInfo":{"name":"ymir","version":"<v>"}}}
          {"method":"initialized"}
          {"id":1,"method":"model/list","params":{"includeHidden":false}}
  read until the reply with id 1; page with "cursor" while "nextCursor" is not null; close stdin.
  ```
  `ModelListParams` (from `codex app-server generate-json-schema`): `cursor`, `includeHidden`,
  `limit` (u32), `modelProvider`. Notifications (`account/updated`,
  `remoteControl/status/changed`) arrive between replies and are skipped.
- Output (one row; 8 rows on this account):

  ```json
  {"id":1,"result":{"nextCursor":null,"data":[
    {"id":"gpt-6.2-sol","model":"gpt-6.2-sol","displayName":"GPT-6.2-Sol",
     "description":"Fast, go-to model for coding and everyday work.","hidden":false,
     "isDefault":true,"defaultReasoningEffort":"low",
     "supportedReasoningEfforts":[{"reasoningEffort":"low","description":"..."},
       {"reasoningEffort":"medium"},{"reasoningEffort":"high"},{"reasoningEffort":"xhigh"},
       {"reasoningEffort":"max"},{"reasoningEffort":"ultra"}],
     "inputModalities":["text","image"],"serviceTiers":[{"id":"priority","name":"Fast"}], ...}]}}
  ```
  Ids: `gpt-6.2-sol gpt-6.2-astra gpt-6.1-terra gpt-6.1-sol gpt-6-astra gpt-6-sol gpt-6-luna
  gpt-5.6-luna`. `gpt-6-luna` and `gpt-5.6-luna` have no `ultra`.
- Source B (fallback, exists today): `GET https://chatgpt.com/backend-api/codex/models?client_version=1.0.0`
  with the Codex token and `api_catalog.Login.codex.headers` (`api_catalog.zig:58-85`). Rows:
  `slug`, `display_name`, `context_window`, `visibility`. Source B uses the same token as the
  turns. When ymir's token and Codex's login are different accounts, B is the right list; the
  lane picks B when `YMIR_CODEX_ACCESS_TOKEN` is set and A otherwise, and states it in the
  catalog's `source`.
- Mapping: `id` = `id`, `name` = `displayName`, `hidden` = `hidden`, `is_default` =
  `isDefault`. No window in source A: the window comes from source B's `context_window` when B
  answered before, else the seed.
- Effort: the set of `supportedReasoningEfforts[].reasoningEffort`; `default_effort` =
  `defaultReasoningEffort`. The request sends Responses `reasoning.effort` (`responses.zig:74`).
  `ultra` ("automatic task delegation") is not a plain depth: it is listed, and ymir sends it only
  when the user picks it by name.
- Cost: one child start and one HTTP call that Codex makes, under 3 s; no model tokens.

### 1.3 Antigravity (`antigravity/<id>`)

Lane AG2 (`ymir/yw_00239ecf3757ca74`) owns the agy wiring. Its branch has the usage work and the
design note only; it has no `agy models` code yet. This doc gives the shared type that AG2's
parser fills. The Antigravity lane in section 6 starts after AG2 merges and does not write a
second parser.

- Source: `agy models` (no flags; `--output-format` is refused with exit 1).
- Output: a first line `Fetching available models...` (on a TTY a spinner of `\r` frames), then
  one model per line, `id<TAB>name`:

  ```
  Fetching available models...
  gemini-4-neon-high	Gemini 4 Neon (High)
  gemini-4-neon-xhigh	Gemini 4 Neon (XHigh)
  gemini-4-carbon-low	Gemini 4 Carbon (Low)
  gemini-pro-orchestrator-neon	Orchestrator (Neon)
  claude-opus-5-5-low	Claude Opus 5.5 (Low)
  ...
  ```
  The parser keeps only lines with one tab, drops the status line and any `\r` spinner text,
  and refuses a line over 512 bytes.
- Mapping: ids with a final `-low`, `-medium`, `-high` or `-xhigh` group into one entry with the
  base id (`gemini-4-neon`) and that effort set. `gemini-4-carbon` has no `xhigh`. An id without
  a suffix (`gemini-pro-orchestrator-neon`) is one entry with no effort. `name` = the name less
  its ` (Effort)` part. No window: the descriptor's `window_default`.
- Effort: the launch sends the full id `<base>-<effort>` when the base has efforts. The ACP
  `thought_level` config (`wire_acp.zig:65`) stays as AG2 leaves it; the catalog says which
  levels exist, so ymir never sends a level that the model lacks.
- Cost: about 2 s (`real 1.97`), one call that agy makes; no tokens.
- ACP `session/new` also returns `models` (`currentModelId`, and in newer ACP `availableModels`).
  Not probed: it creates a saved conversation. Not used as the catalog source.

### 1.4 Direct APIs (built-in providers, `providers/descriptor.zig:120`)

All use the key from ymir's env file and the bounded HTTP transport of `api_catalog.fetch`
(`CATALOG_TIMEOUT_MS`). The `provider_check.VERIFY` table (`provider_check.zig:31`) already has
the list URL of each provider; the catalog reuses it.

| Provider | Request | Rows | Window | Efforts |
|---|---|---|---|---|
| anthropic | `GET https://api.anthropic.com/v1/models?limit=1000`, `x-api-key`, `anthropic-version`; page with `after_id` while `has_more` | `data[]{id, display_name}` | not listed: seed by prefix | not listed: seed by family |
| openai | `GET https://api.openai.com/v1/models`, Bearer | `data[]{id}`; keep chat ids (`api_catalog.openai_chat`) | not listed: seed | not listed: seed (`gpt-5*`, `o*` reason) |
| google | `GET https://generativelanguage.googleapis.com/v1beta/models`, `x-goog-api-key`; page with `pageToken` | `models[]{name: "models/<id>", displayName, inputTokenLimit, supportedGenerationMethods}`; keep `generateContent` | `inputTokenLimit` | `thinking: true` gives low..high (lane verifies the member on a fixture) |
| zai, zai-api, the `chat(...)` providers | `GET <base>/models`, Bearer | `data[]{id}` | `context_length` when present | none |

Cost: one HTTP GET, no tokens. The answer is a lower bound of entitlement: the first request
still decides (`descriptor.zig:241` comment stays true).

### 1.5 Subscription plugins (`/Users/vallahor/projects/ymir_third_party_providers`, read-only)

- `claude-subscription`: `models.request` gives `GET /v1/models?limit=1000` on
  `https://api.anthropic.com` (`src/claude-subscription/models.zig:5`); the host sends it with
  the Claude login and the Claude Code headers (`plugin/provider_catalog.zig:40-58`).
  `models.response` keeps `claude-*` ids and sets the window by prefix (`models.zig:60-71`).
- `openai-chatgpt`: `GET /v1/models` on `https://api.openai.com`
  (`src/openai-chatgpt/models.zig:10-13`); parses `models[]{slug, display_name, context_window,
  visibility}` or `data[]{id}`; keeps text models.
- `openai-codex`: no plugin in the repo yet; section 1.2 covers it.
- Today: `provider_catalog.Cache` (`provider_catalog.zig:117`) keeps the rows in memory for
  60 s (retry 10 s), keyed by plugin owner, key generation and a SHA-256 of the credential.
  `Models.live_catalog` (`process.zig:4099`) asks it on each `model/list`. A runner restart loses
  the list, and the plugin's `models` in its descriptor are the only rows until the first answer.
- Change: the plugin protocol `models.response` version 2 adds an optional `efforts` array and
  `default_effort` per row (version 1 stays valid). The host keeps its HTTP and limits. The plugin
  repo change is a separate lane in that repo (its owner), not in ymir.

## 2. Fixed tables today and what replaces them

| Place | Table | Use today | After |
|---|---|---|---|
| `server/src/runner/claude.zig:72` | `MODELS` (sonnet, opus, haiku) | `forward_models` (`:436`), `forward_usable` (`:474`, `:487`: a model not in the 3 aliases is refused; this hid Fable 5.2) | removed; the claude-code catalog; `usable` checks the route and the id syntax only |
| `server/src/runner/backend_driver.zig:67` | `ANTIGRAVITY_MODELS` | `models_for` (`:179`), `discovered_models` (`:188`) | removed; the antigravity catalog (after AG2) |
| `server/src/providers/descriptor.zig:243` | `CATALOG` (anthropic, openai, zai) | `listed_models` (`process.zig:2783`): rows of each provider with a key | seed only: shown when the route has no cache file |
| `server/src/runner/api_catalog.zig:22` | `MANAGED`, `fallback` (GLM) | "Refresh models" on 5 providers, result not kept by the server | the HTTP source of every direct route; result goes to the cache |
| `server/src/backend/descriptor.zig:223` | `levels` per product | the effort values a product takes | the product-wide upper bound; the per-model set comes from the catalog |
| `server/src/backend/products.zig:138,202` | `CLAUDE_CODE.levels`, `ANTIGRAVITY.levels` | as above | as above |
| plugin descriptors (`plugin/descriptor.zig:56`, `models`) | rows in `register` | shown before the first live read | seed only |
| `claude.zig:70` | `WINDOW` 200 000 for all Claude models | context bar of claude-code | the seed window by `resolved` id |

## 3. Shared catalog

New file `server/src/catalog/model_catalog.zig` (no runner or plugin import: the parsers are pure
functions over bytes, so each source is testable with a fixture).

### 3.1 Types

```zig
/// Where a list came from. Closed set: one value per parser.
pub const Source = enum {
    claude_initialize, // claude stream-json initialize
    codex_app_server,  // codex app-server model/list
    codex_http,        // chatgpt.com/backend-api/codex/models
    agy_models,        // agy models
    openai_models,     // <base>/models, data[]
    anthropic_models,  // /v1/models with paging
    google_models,     // /v1beta/models with paging
    plugin_hook,       // models.request / models.response
};

/// How fresh the shown list is.
pub const Origin = enum { live, cached, seed };

/// Why the last refresh gave no list. The list stays the last good one.
pub const Failure = enum { missing_cli, too_old, not_logged_in, timeout, http_status, bad_output, refused };

/// Every effort a route names. A source string outside this set is dropped and counted.
pub const Effort = enum { off, minimal, low, medium, high, xhigh, max, ultra };

pub const Entry = struct {
    id: []const u8,            // what the route takes: --model value, agy base id, slug
    name: []const u8,
    window: u32 = 0,           // 0: unknown, model/list shows WINDOW_DEFAULT
    efforts: std.EnumSet(Effort) = .initEmpty(),
    default_effort: ?Effort = null,
    resolved: []const u8 = "", // claude alias -> full id ("fable" -> "claude-fable-5-2")
    hidden: bool = false,      // codex hidden, claude overflow: under "more" in the picker
    is_default: bool = false,
};

pub const List = struct {
    route: []const u8,         // the provider id (open set: plugins and custom providers)
    source: Source,
    origin: Origin,
    fetched_ms: i64,           // wall time of the last good list; 0 for a seed
    version: []const u8 = "",  // CLI version of the list (claude 2.1.336); "" for HTTP
    key_tag: [16]u8,           // hex of the first 8 bytes of SHA-256(credential or login id)
    failure: ?Failure = null,
    failed_ms: i64 = 0,
    entries: []const Entry,
};
```

`agent.Model` and `protocol.ModelInfo` gain `efforts`, `default_effort`, `hidden` and `origin`;
the rest of the runner keeps passing `agent.Model`.

### 3.2 Edge parsing

One function per source: `parse_claude_initialize`, `parse_codex_model_list`,
`parse_codex_http`, `parse_agy_models`, `parse_openai`, `parse_anthropic`, `parse_google`, each
`(arena, bytes) error{OutOfMemory, BadOutput}![]const Entry`. Each function converts strings to
enums once (`std.meta.stringToEnum(Effort, ...)`), checks the id (1 to 256 bytes, no space,
control or `[]`, as `claude-subscription/models.zig:33-34`), keeps each id once and at most
`LISTED_MAX` (256) rows. The body limit is 1 MiB (`service.BODY_BYTES_MAX`). An unknown member is
ignored; a missing required member drops the row, not the list.

### 3.3 Cache storage

- One file per route: `~/.ymir/catalogs/<route>.json` (the folder of `~/.ymir/env`;
  `YMIR_CATALOGS_DIR` for tests). Folder 0700, files 0600. A write goes to a temp file and a
  rename. The file holds a `List`; it never holds a token, a cookie, an Authorization value or
  the Claude `account` object. `key_tag` is a one-way hash prefix.
- The runner keeps the parsed file in memory and reads the file again when its mtime changes.
  Every runner of the user sees one list.
- One refresh at a time per route: an exclusive create of `<route>.lock`; a lock older than 60 s
  is stale and is taken over. A runner that does not get the lock uses the file as it is.
- A list with another `key_tag` (key changed, other login) or another CLI major version is shown
  as `cached` and is refreshed at once.

### 3.4 Seed

`model_catalog.SEED`: today's rows of `claude.MODELS`, `ANTIGRAVITY_MODELS` and
`descriptor.CATALOG`, and the window prefix table (Claude 1 000 000 for `claude-opus-4-6..`,
`claude-*-5*`; else 200 000). Shown with `origin = seed` only when a route has no file. A seed row
adds nothing to `usable`.

### 3.5 Refresh triggers and interval

| Trigger | Routes |
|---|---|
| no file, or file older than the interval (default 6 h, setting `models.refresh_hours`, 0 = only on demand) at the first `model/list` of a runner | all |
| "Refresh models" (`x-ymir/providers/models` with the route id) | all; it waits for the answer |
| key or login change (`keys.generation`, `key_tag`) | the route of that key |
| CLI version change (`DiscoveryCache` probe gives another version) | claude-code, antigravity, openai-codex (A) |
| a start or request that the route refuses as an unknown model | that route, once per 10 min |
| failed refresh | retry after 10 min (not per frame, not per `model/list`) |

A refresh runs in the background. `model/list` never waits for a CLI or HTTP call: it answers
from memory, so the picker opens at once. The next `model/list` shows the new list.

## 4. Wire to the model picker

- `model/list` (`runner.zig:8346`): each `ModelInfo` adds, with `omit_empty`, `efforts`
  (enum tag names), `default_effort`, `hidden`, `origin`. `ModelListResult` adds
  `catalogs: []CatalogInfo{provider, origin, age_s, failure}`, so the picker shows
  "list from 3 h ago: claude did not answer" under a route heading. Old clients ignore the new
  members.
- `x-ymir/providers/models` (`methods.zig:157`): `provider` takes every route id with a `Source`
  (claude-code, antigravity, openai-codex, the built-in and plugin providers), not only `MANAGED`.
  It refreshes now, writes the cache and returns the list with `message` on failure (today's
  `UNAVAILABLE` text stays for the Z.ai fallback). The `XProviderModelsParams.provider` comment
  changes with it.
- GUI and TUI (`ui/client/client.zig:533`, `ui/tui/app.zig:436`): the picker lists rows by route,
  puts `hidden` rows under "more", shows the age when `origin` is not `live`, and offers only the
  model's `efforts` in the effort control. A Refresh entry calls `x-ymir/providers/models`.

## 5. Policy: an id absent from the latest list

The list does not gate use (lesson 193). `usable(model)` is true when:

1. the route is available: the CLI is found and new enough (`DiscoveryCache`), or the key or login
   is present; and
2. the id passes the syntax check of section 3.2.

An id that is not in the latest list is still sent. The runner shows one warning per session and
id: `<id> is not in <route>'s model list (<age> old); <route> decides`. When the route refuses
the model, its error reaches the user as today, and that route gets a refresh (3.5). Hidden rows
are usable. Effort: a level that the model's set lacks goes to the nearest lower level of the set,
else the nearest higher; an empty set sends no effort. The sandbox, permission and spend policies
do not read the list.

Model-visible change: the warning text is new. The `claude-code` refusal of an unlisted id
(`claude.zig:474`, `:487`) goes away; `claude_test.zig` and `backend_integration_test.zig:204`
(the count `MODELS.len + ANTIGRAVITY_MODELS.len`) change in the same lanes.

Open decision for the user: ymir's `thinking.Level` (`agent/thinking.zig:19`: adaptive, off,
low, medium, high, xhigh) has no `max` or `ultra`, which Claude Code and Codex list. Until a
decision, the catalog shows them and the effort control can send them by name for the routes
that list them; `thinking.Level` does not change in these lanes.

## 6. Lane plan

Each lane: one topic, from the merged main, `zig build check`, its `-Dfilter` tests, `zig fmt` on
its files. Each new behavior has a test that is red before the change.

| Lane | Topic | Files | Red-then-green test |
|---|---|---|---|
| MC1 | Catalog core: types, edge helpers, cache file, lock, seed, interval | `server/src/catalog/model_catalog.zig` (new), `agent.zig` `Model` | `model_catalog: a failed refresh keeps the last list and its age`; `...: a seed shows only without a file`; `...: another key_tag marks the file cached`; `...: the file holds no credential` |
| MC2 | Claude Code source (after MC1) | `claude.zig`, `backend_driver.zig`, `products.zig` env reuse | fake `claude` exe (`descriptor.zig:912` `write_fake_exe`) that answers `initialize` with a fixture holding `fable`: `claude catalog: model/list shows claude-code/fable from the CLI` (red: only 3 aliases) and `claude catalog: an id not in the list is usable with a warning` (red: refused); the fixture's `account` never reaches the cache file |
| MC3 | Codex source A and B (after MC1) | new `runner/codex_catalog.zig`, `api_catalog.zig` | fake `codex` exe that answers `initialize` and two `model/list` pages: `codex catalog: two pages give 8 rows with efforts; notifications between replies are skipped`; with `YMIR_CODEX_ACCESS_TOKEN` and `FakeListing`: `codex catalog: a set token picks the HTTP list` |
| MC4 | Antigravity source (after AG2 merges and MC1) | AG2's agy code, `backend_driver.zig` | fake `agy` exe printing the status line, a `\r` spinner and the TSV: `agy catalog: suffixes group into one entry per base; carbon has no xhigh; orchestrator has no effort` (red: fixed 5 rows) |
| MC5 | Direct API sources (after MC1) | `api_catalog.zig`, `process.zig` `listed_models`, `provider_check.zig` URLs | `FakeListing` (`api_catalog.zig:309`): `api catalog: anthropic pages with after_id`, `...: google keeps generateContent rows and inputTokenLimit`, `...: model/list shows the cached list, not CATALOG` (red: CATALOG rows) |
| MC6 | Plugin catalogs on the shared cache (after MC1) | `plugin/provider_catalog.zig`, `process.zig:4099` | `provider catalog: a runner restart shows the last plugin list as cached` (red: descriptor rows); `models.response` version 2 `efforts` parsed, version 1 still valid. Plugin repo change: separate lane in that repo |
| MC7 | Wire and picker (after MC1; UI part loads `ymir-ui`) | `wire/protocol.zig`, `runner.zig` `model_list`, `provider_models_get`, `ui/client`, GUI and TUI picker | `runner: model/list carries efforts, origin and catalogs`; `x-ymir/providers/models refreshes claude-code` (red: "this provider has no model list"); TUI cell capture of the age line |

MC2 to MC6 run in parallel after MC1. MC7's wire part can go with MC1; its UI part goes last.
