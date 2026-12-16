# Plugins

A plugin adds a provider, a tool, a context hook, a command or a limit to `ymir-server` without a rebuild. This page is
for a plugin author, human or model. With this page and the header `sdk/plugin/ymir_plugin.h` you can write a plugin
that loads and passes the plugin check.

A plugin is one of two kinds:

- A **Lua plugin** runs on the server's own Lua evaluator, the one that runs codemode. Its only effects are harness
  calls, and each call goes through the policy check.
- A **native plugin** is a shared library over the C ABI of `sdk/plugin/ymir_plugin.h`. It is trusted in-process
  code: it is **not** sandboxed.

Both kinds get the same operations with the same JSON text, so one server code path calls both
(`server/src/plugin/invoke.zig:Plugin`).

## What a plugin can add

`register` returns a JSON array of descriptors. Each descriptor has a `kind` and an `id`:

| Kind | What it adds | Operation the server calls |
|---|---|---|
| `provider` | a model provider and its models | `provider.<id>.request`, `provider.<id>.stream` |
| `tool` | a tool in the model catalog and the codemode catalog | `tool.<id>` |
| `context` | text before a request, or a note at a fold | `context.<id>` |
| `command` | a server command that a client runs | `command.<id>` |
| `limit` | a decision on usage events: continue, hold, stop or refuse | `limit.<id>` |

An id has 1 to 57 bytes of `A-Z`, `a-z`, `0-9`, `_`, `-` and `.`. It holds no `__` and does not start or end with
`_`. The parser and its rules are in
`server/src/plugin/descriptor.zig:parse_batch`.

## The C ABI

The header `sdk/plugin/ymir_plugin.h` is the contract. The server reads its translation, so the server and the
header cannot differ.

- **Entry.** The library exports `const ymir_plugin_api *ymir_plugin_entry(uint32_t abi_major, uint32_t max_minor)`.
  It only negotiates: no effects. It returns NULL when it does not support `abi_major`.
- **Version and size.** The table starts with `struct_size`, `abi_major`, `abi_minor` and `contract_major`. The
  server refuses the library before any other call when `struct_size` is smaller than its own `sizeof(ymir_plugin_api)`,
  when `abi_major` is not `YMIR_PLUGIN_ABI_MAJOR`, when `abi_minor` is later than the minor it reads, when
  `contract_major` is not `YMIR_PLUGIN_CONTRACT_MAJOR`, or when a function is NULL
  (`server/src/plugin/native_plugin.zig:check_api`). A later minor only appends fields.
- **Functions.** `create(config, &plugin_ctx)` makes your private context from the configuration (a JSON object).
  `invoke(plugin_ctx, operation, input, config, emit, emit_ctx)` runs one operation. `destroy(plugin_ctx)` frees the
  context. Return 0 on success.
- **Strings.** A `ymir_plugin_string` is a UTF-8 byte span (`data`, `len`), with no NUL needed. It is borrowed: it is
  valid only until the call that gets it returns. Copy what you keep.
- **Emit.** `invoke` calls `emit` exactly once before it returns, also on an error (`is_error` 1). Zero or two emits
  fail the call. The server copies the bytes at once; your storage stays yours. The output is at most 1 MiB; the
  output of `provider.<id>.request` and `provider.<id>.response` on a built wire is at most 65 MiB (see Provider).
- **Errors.** A failure is an emit with `is_error` 1, or a nonzero return. No exception, panic or unwind may cross
  the boundary.
- **Threads.** The server calls one instance at a time: never two calls at once, never from inside `emit`. No thread
  or callback may use a server pointer after the call returns.
- **Unload.** The server keeps a library loaded until it ends, so a reload never unloads code in use.

## Lua plugins

The entry chunk returns its dispatch function `function(operation, input, config)`. `input` and `config` are JSON
text; the function returns JSON text. The plugin keeps one evaluator for its life: the libraries and the code of the
entry are set up once, and each call starts from a copy of that state (`server/src/lua/kept.zig`), so no state lives
between calls.

The chunk gets the pure libraries of the evaluator (`string`, `table`, `math`, `utf8`, `json`, `re`) and the
`ymir` table:

| Call | Result |
|---|---|
| `ymir.json` | `encode`, `decode`, `array` and `null`, as `json` |
| `ymir.provider(descriptor, request, stream)` | the dispatch function of a direct provider |
| `ymir.call(tool, args)` | one harness tool call through the policy check: `{ok, text, details?, refused?}` |

`io`, `os`, `require` and `package` are not there. A chunk that names one of them is refused at load, before any of
its code runs, with the call and its line: `plugin.lua:3: io.open is not available to a plugin: files go through
ymir.call with the read, write and edit tools` (`server/src/plugin/lua_plugin.zig:removed_call`). A call has a memory
limit of 64 MiB and at most 256 harness calls. A provider hook call on a built wire adds 130 MiB to the memory limit,
and its `ymir.json` texts and the strings in them are at most 65 MiB, not 1 MiB.

## Life cycle

1. **Package.** A package is a folder with `plugin.json` at its root:
   `{"id","version","contract":1,"experimental":true,"runtime":"lua"|"native","entry","modules","roles"}`.
   `modules` is for Lua only. A manifest with an unknown field is refused. Every path stays inside the package; a
   symbolic link in a path is refused (`server/src/plugin/package.zig:open_inside`). On Windows, a junction or
   another reparse point is refused too, and so are reserved device names (`CON`, `NUL`, `COM1`...), names that
   end with a dot or a space, 8.3 short names and two paths that differ only in letter case. A native library
   loads from a verified, content-addressed read-only copy under `<state>/plugin-cache/<sha256>/<basename>`
   (folders `0700`, binary `0500` on POSIX): the server reads the entry once, checks its fingerprint again,
   verifies the cached file's bytes before opening it, and reuses the stable path across restarts instead of
   writing random temporary copies. A library that changed after the trust check is refused; tampering with
   the cached file is detected and repaired before load. On Windows, the loader searches only the folder of
   the cached copy and System32. Legacy `<state>/plugin-load-*` folders and stale `.stage-*` files are swept
   on startup.
2. **Install, trust and enable.** A package runs only after the user trusts and enables it for the working tree.
   Opening a repository never runs its plugin files (`server/src/plugin/host.zig`).
   - `ymir-server plugin install DIR` copies the manifest, entry and modules. New native packages
     go to `<state>/plugins/native/<id>/`. Lua installs and legacy packages use
     `<state>/plugins/<id>/`. Install runs no plugin code and enables nothing. The host refuses
     an ID with packages in both locations.
   - `ymir-server plugin trust ID`, then `ymir-server plugin enable ID`, for the working tree of `--root DIR` (default:
     the current folder). Trust names the installed content: a change of the manifest, the entry or a module drops
     it, and enable needs the trust of the current content.
   - `ymir-server plugin disable ID` stops the plugin's calls at once; `ymir-server plugin config ID JSON` sets the
     configuration object each call gets; `ymir-server plugin inspect` lists the packages and their consent.
   - The consent lives in the user's `<state>/plugins.db`, one row per working-tree root and plugin id, and one
     global row per plugin id. A linked worktree with no row of its own uses the global row; without a global row
     it needs its own consent. Files in a repository cannot grant it.
   - `--global` on `trust`, `enable` and `disable` changes the global row: it holds for every working tree
     (`server/src/plugin/consent.zig:effective`). The rules:
     - A row of the working tree wins over the global row; with no row of its own, a working tree uses the global
       row. A row of the working tree that does not decode grants nothing and still wins.
     - The first row of a working tree starts from the global row (trust, enable, configuration). So
       `plugin disable ID` in one project disables a global plugin there only, and a later `plugin enable ID`
       there needs no new trust. `plugin config ID JSON` also makes that row: later global changes do not reach
       that project.
     - Trust names the content in both scopes: a changed package is trusted in neither, and an enabled row whose
       trust is not the current content loads nothing. A global enable needs a global trust; a project trust does
       not count.
     - A global disable stops the calls of an active plugin in each working tree that has no enabled row of its
       own.
   - Settings > Plugins in `ymir-gui` has the same choice: "All projects" (`global`) or "This project" (the
     default) applies to the next Trust and switch click; Install has no scope.
   - `inspect` (and `x-ymir/plugin/inspect`) gives each plugin's `scope`: `project`, `global`, or null for no row.
     Tests: `server/src/plugin/host.zig` "plugin host: a project disable beats a global enable and keeps the
     trust" and "plugin host: a changed package is trusted in neither scope".
3. **Load.** The server reads the manifest, checks the paths, then parses the Lua entry or opens the library and
   negotiates the version (`server/src/plugin/package.zig:Package`).
4. **Registration.** The server calls `register` with the input `{}`. Registration only describes: it does no I/O,
   and `ymir.call` throws in it. The descriptors are checked one by one.
5. **Publication.** The server checks the batch of every plugin before it publishes anything
   (`server/src/plugin/registry.zig:publish`). A plugin id is used by one package only. A built-in provider is
   replaced only by a descriptor with `"override": true`. Two plugins cannot win the same provider id, and one plugin
   cannot register the same id twice. No plugin tool may claim the MCP name space. Context hooks run in plugin id
   order.
6. **Calls.** The server calls the operations of the published descriptors.
7. **Reload.** `x-ymir/plugin/reload` loads and registers every plugin again at an idle point, never inside a turn. A
   failed reload keeps the old set: nothing is half replaced. Side effects of native code are not rolled back.
8. **Unload.** `destroy` runs for each instance; libraries stay loaded until the server ends. Then the server
   removes their private copies.

## Policy

- Every effect goes through the server. A Lua plugin has only `ymir.call`; that call takes the same policy check, ask,
  deny, audit, masking and sandbox as a tool call of the model.
- A plugin tool is the action `mcp <plugin>/<tool>`, under the same rules as an MCP tool. Its name in the catalog is
  `plugin__<plugin>__<tool>` (`server/src/plugin/registry.zig:tool_name`). The check sees the final arguments.
- A refused call runs nothing. The policy check writes the audit row. A refused call is neither a verification nor a
  mutation for the guide.
- Registration grants no permission, and a tool is not read-only by default.
- Native code in a plugin is not confined by the policy or the sandbox: it can read process memory, do I/O, crash or
  block the runner. Trust in a native plugin is the user's choice.

The tests in `server/src/policy/gate_test.zig` cover the plugin tool cases, for example
`server/src/policy/gate_test.zig` "policy gate: a plugin tool denied by its rule gets the rule's reason".

## Operations

Each operation is one `invoke` with the operation name, the input JSON text and the configuration. The result is one
emit of JSON text.

### Provider

A provider descriptor has `kind: "provider"`, `id`, `wire` and `base`. Optional fields are
`key_env`, `credential_strategy`, `models` (rows with `id`, `name` and `window`), `hook`,
`provider_api`, `framing`, `description`, `override`, `models_api`, `usage_api` and `usage_origin`.
`wire` is `anthropic`, `responses`, `openai` or `custom`. With `custom`, the plugin builds the request and reads the
frames, and the descriptor has `"provider_api":1`; the server owns HTTP, framing (`ndjson` or `sse`) and
cancellation.

The input of `provider.<id>.request` depends on the wire (`server/src/plugin/custom_wire.zig`, `input_kind`). On
`openai`, `responses` or `anthropic` it is the request the server built:
`{"url","headers":[{"name","value"}],"body","model","credential"}`. On `custom` it is the normalized request of step 1
below. Both return `{"url","headers":[{"name","value"}],"body"}`. The url starts with `http://` or `https://`; a header
name is not empty and has no CR, LF or `:`; a header value has no CR or LF. On `custom` the input and output are
each at most 1 MiB. On a built wire the body the server built and the body you return are each at most 32 MiB (the
request size limit of the Anthropic Messages API), and the input and output are each at most 65 MiB: the body escaped
as a JSON string, with the other fields. A body over 32 MiB fails the request with "the request body is over 32 MiB".
The input and output of `provider.<id>.response` are each at most 65 MiB too. Each failure fails the request.

The call sequence of one request on the custom wire (`server/src/plugin/custom_wire.zig`):

1. `provider.<id>.request` gets the normalized request:
   `{"version":1,"base","model","credential","system","messages","tools","max_tokens","thinking"}`. It returns
   `{"url","headers":[{"name","value"}],"body"}`.
2. The server sends the request and splits the response into frames.
3. `provider.<id>.stream` gets `{"version":1,"state","frames":[TEXT...],"final"}`. `state` is `null` at the first
   call, then the state the last call returned. `final` is true at the end of the response. It returns
   `{"state","events":[...]}`; the state is at most 64 KiB.
4. Event types: `text`, `thinking`, `signature` and `error` with a `delta` text; `usage` with
   `usage: {input, output}`; `tool_start` with `index`, `id` and `name`; `tool_args` with `index` and a `delta` text;
   `stop` with `delta` `stop`, `toolUse` or `length`.

The server fails the request, with no fallback and no retry, when a callback fails or returns invalid JSON, when a
tool starts that the request did not offer, when an event comes after `stop` or `error`, or when the response ends
without one of them. Counts are nonnegative integers. `examples/plugins/custom_wire_lua/plugin.lua` and
`examples/plugins/custom_wire_native/plugin.zig` are the same provider in Lua and in Zig; the tests in
`server/src/plugin/custom_wire_test.zig` stream both through the server's runner.

On a known wire, `"hook":"response"` enables the request hook and the response hook. The server
keeps the mapped request for a login resend and changes only its authorization header. The response
hook gets `{"message":{"role":"assistant","content":[...]},"tools":[...]}` after the answer is
assembled. Tools have `name`, `description` and `parameters` (a JSON Schema object). The hook
returns the assistant message. It can restore tool names to names offered in `tools`; the server
keeps the original call ids, arguments, text and thinking. No tool runs before this check.

### Provider model catalog

A native provider on a known wire can declare `"models_api":1`. Its `base` must use HTTPS.
Only the enabled owner of the published provider gets the catalog calls.

1. `provider.<id>.models.request` gets `{"version":1}`. It emits `{"method":"GET","path":TEXT}`.
   The path starts with one `/` and has at most 2048 bytes. The host chooses the origin from
   `base` and supplies credentials and headers. It does not follow redirects.
2. On HTTP 200, `provider.<id>.models.response` gets `{"version":1,"status":200,"body":TEXT}`.
   The body is UTF-8, at most 128 KiB before encoding. The hook emits
   `{"version":1,"models":[{"id":TEXT,"name":TEXT,"window":UINT32}]}`. A window of zero is
   unknown. At most 256 distinct rows are accepted.

The callbacks do no I/O and receive no credential. `model/list` uses validated live rows in
place of the descriptor rows. On a failed refresh it keeps the last good rows for the same
credential and publication, or uses the descriptor rows if no read has succeeded.

### Provider account usage

A native provider can declare `"usage_api":1` and `"usage_origin":"https://api.example.com"`.
The origin has no user, path, query or fragment. Only the enabled package that owns the
session's published provider gets the account calls. The server does not use a built-in account
reader in place of a published override that cannot read usage.

1. `provider.<id>.usage.request` gets `{"version":1}`. It emits one object with `"method":"GET"`
   and a `path` that starts with one `/` and has at most 2048 bytes. It cannot set a body, headers
   or an origin. The server checks the path and sends a single request without redirects.
2. The host reads the provider's configured `key_env` through the host key store and adds the
   Bearer header. It does not send the credential to either operation. Named login strategies
   are not used for account reads in this version. A refusal does not start a sign-in or renewal.
3. Only on HTTP 200, `provider.<id>.usage.response` gets `{"version":1,"status":200,"body":TEXT}`.
   `body` is the UTF-8 response as a JSON string, at most 8 KiB before encoding. The callback
   emits one normalized snapshot with `version`, optional `updated_at_ms`, and `windows`.
   See [Provider account usage](api/provider-usage.md) for the snapshot rules.

Both callbacks must return promptly and do no I/O. Native plugins are trusted in-process code;
this is not a sandbox. The host checks consent and publication again after HTTP and checks the
whole snapshot before publishing it. A refusal, redirect, bad result or timeout does not expose
HTTP details to the client. HTTP 429 keeps the last good snapshot and can delay the next read.

### Tool

The descriptor: `{"kind":"tool","id","description","input_schema"}`. `input_schema` is the text of a JSON Schema
object, inside a JSON string.

1. The model calls `plugin__<plugin>__<id>` directly, or a codemode script calls `plugin__<plugin>__<id>{...}`
   (`server/src/runner/session_catalog.zig`: `AgentTools`, `PluginCatalog`). Both lists put the harness tools first,
   then the plugin tools, then the MCP tools; the model's list ends with `codemode`. All plugins together register at
   most 256 descriptors.
2. The policy check decides on the action `mcp <plugin>/<id>` with the final arguments: allow, ask or deny.
3. On allow, `tool.<id>` gets the final arguments as its input.
4. Its JSON text is the tool result. A failure is an error. An `is_error` member in the result is plain data.

A service tool adds `"service_version":1`, `"base"` and `"key_env"` to the descriptor (`server/src/plugin/service.zig`).
`base` is one HTTP(S) origin: a scheme, a host and an optional port number, with no user, path, query or fragment. `key_env` is the
name of the environment variable that holds a bearer credential; the plugin never sees the credential.

1. After the policy check, `tool.<id>` gets the final arguments and returns a request envelope:
   `{"kind":"http","requests":[{"method","path","body?","headers?":[{"name","value"}]}],"timeout_ms"}`.
2. The server checks the whole envelope before it sends anything: 1 to 16 requests; `GET`, `POST`, `PUT`, `PATCH` or
   `DELETE`; a `path` that starts with one `/`, with no encoded slash, backslash or dot before the query and no encoded
   NUL, CR or LF; at most 32 headers, none that the server owns (`Authorization`, `Cookie`, `Host`, `Connection`,
   `Content-Length`, `Proxy-*` and the like); `timeout_ms` 1 to 60000 (default 10000).
3. The server adds `Authorization: Bearer <credential>` and sends the requests to the origin in order. It follows no
   redirect and uses no proxy. A transport failure, a timeout or a body over 1 MiB stops the operation; requests sent
   before it are not undone and are never sent again.
4. `tool.<id>.response` gets `{"responses":[{"status","body"}]}` in request order and returns the tool result, at most
   1 MiB. A non-2xx status is a response: the later requests still run.

A `key_env` that is not set or is empty fails the call with "plugin service credential is not configured" before any
request.

Only a tool call sends requests: a command call or the plugin check never does. `"kind":"websocket"` is refused.

### Context

The descriptor: `{"kind":"context","id","hook"}`, with `hook` `before_request` or `fold`.

- `before_request`: `context.<id>` gets `{hook, model, system, messages, message_count, fold_count}` and may return
  `{"append_system": TEXT}`. The text goes after the cached prefix.
- `fold`: `context.<id>` gets `{hook, model, message_count, fold_count, note, conversation}` and may return
  `{"note": TEXT}`.

All contributions together are at most 64 KiB. A failed or invalid hook fails the send.

### Command

The descriptor: `{"kind":"command","id","description"}`. A client sends `x-ymir/plugin/command` with `session`,
`plugin`, `command` and `args` (default `{}`); `command.<id>` gets `args` and its JSON text comes back as `{value}`.
`x-ymir/plugin/inspect` never runs plugin code.

### Limit

The descriptor: `{"kind":"limit","id","description"}`. `limit.<id>` gets a usage event, or a `run_start` or
`worker_start` request, and returns `{"decision":"continue"|"hold"|"stop"|"refuse","reason":TEXT}`. The strictest
decision of all limit plugins wins. A failed limit call is `continue` with an error line.

## A minimal example

A complete tool plugin in C. It registers the tool `greet`, which answers `{"text":"hello, NAME"}`. The same files are
in `examples/plugins/hello_c/plugin.c` and `examples/plugins/hello_c/plugin.json`.

`plugin.json`:

```json plugin
{"id":"hello-c","version":"0.1.0","contract":1,"experimental":true,"runtime":"native","entry":"plugin.so","roles":"server"}
```

`plugin.c`:

```c plugin
/* A complete native tool plugin, written from docs/plugins.md and sdk/plugin/ymir_plugin.h only.
 * It registers one tool, `greet`, which answers {"text":"hello, NAME"}. */
#include <string.h>

#include "ymir_plugin.h"

static const char REGISTRATION[] =
    "[{\"kind\":\"tool\",\"id\":\"greet\",\"description\":\"Greets a name.\","
    "\"input_schema\":\"{\\\"type\\\":\\\"object\\\",\\\"properties\\\":{\\\"name\\\":{\\\"type\\\":\\\"string\\\"}}}\"}]";

static int same(ymir_plugin_string s, const char *text) {
  size_t n = strlen(text);
  return s.len == n && memcmp(s.data, text, n) == 0;
}

static void emit_text(ymir_plugin_emit emit, void *emit_ctx, int32_t is_error, const char *text, size_t len) {
  ymir_plugin_string value = {(const uint8_t *)text, (uint64_t)len};
  emit(emit_ctx, is_error, value);
}

static int32_t hello_create(ymir_plugin_string config, void **plugin_ctx) {
  (void)config;
  *plugin_ctx = NULL;
  return 0;
}

/* tool.greet gets the final arguments, e.g. {"name":"Ada"}. A real plugin parses JSON; this
 * one copies the first string value it finds, at most 64 bytes, without escapes. */
static int32_t greet(ymir_plugin_string input, ymir_plugin_emit emit, void *emit_ctx) {
  char out[128];
  const char *name = "world";
  size_t name_len = 5;
  const char *key = "\"name\":\"";
  size_t key_len = strlen(key);
  for (uint64_t i = 0; i + key_len <= input.len; i++) {
    if (memcmp(input.data + i, key, key_len) != 0) continue;
    const char *start = (const char *)input.data + i + key_len;
    size_t len = 0;
    while (i + key_len + len < input.len && start[len] != '"' && start[len] != '\\' && len < 64) len++;
    name = start;
    name_len = len;
    break;
  }
  size_t used = 0;
  memcpy(out, "{\"text\":\"hello, ", 16);
  used = 16;
  memcpy(out + used, name, name_len);
  used += name_len;
  memcpy(out + used, "\"}", 2);
  used += 2;
  emit_text(emit, emit_ctx, 0, out, used);
  return 0;
}

static int32_t hello_invoke(void *plugin_ctx, ymir_plugin_string operation, ymir_plugin_string input,
                            ymir_plugin_string config, ymir_plugin_emit emit, void *emit_ctx) {
  (void)plugin_ctx;
  (void)config;
  if (same(operation, "register")) {
    emit_text(emit, emit_ctx, 0, REGISTRATION, sizeof(REGISTRATION) - 1);
    return 0;
  }
  if (same(operation, "tool.greet")) return greet(input, emit, emit_ctx);
  const char *why = "hello: unsupported operation";
  emit_text(emit, emit_ctx, 1, why, strlen(why));
  return 1;
}

static void hello_destroy(void *plugin_ctx) { (void)plugin_ctx; }

static const ymir_plugin_api API = {
    sizeof(ymir_plugin_api), YMIR_PLUGIN_ABI_MAJOR, YMIR_PLUGIN_ABI_MINOR, YMIR_PLUGIN_CONTRACT_MAJOR,
    hello_create,            hello_invoke,          hello_destroy,
};

YMIR_PLUGIN_EXPORT const ymir_plugin_api *ymir_plugin_entry(uint32_t abi_major, uint32_t max_minor) {
  (void)max_minor;
  return abi_major == YMIR_PLUGIN_ABI_MAJOR ? &API : NULL;
}
```

Build it next to `plugin.json`, with the header's folder on the include path. Any C compiler works; `zig cc` is
shown:

| OS | Command | `entry` |
|---|---|---|
| macOS | `zig cc -shared -fPIC -std=c11 -I sdk/plugin -o plugin.so plugin.c` | `plugin.so` |
| Linux | `zig cc -shared -fPIC -std=c11 -I sdk/plugin -o plugin.so plugin.c` | `plugin.so` |
| Windows | `zig cc -shared -std=c11 -I sdk/plugin -o plugin.dll plugin.c` | `plugin.dll` |

A Lua tool plugin is one file, `plugin.lua`, with `"runtime":"lua"` and `"entry":"plugin.lua"`:

```lua
return function(operation, input)
  if operation == "register" then
    return ymir.json.encode(ymir.json.array({
      {kind = "tool", id = "greet", description = "Greets a name.", input_schema = "{}"}
    }))
  end
  if operation == "tool.greet" then
    return ymir.json.encode({text = "hello, " .. ymir.json.decode(input).name})
  end
  error("unsupported operation " .. operation)
end
```

## How to test

Install and trust the package, then run the plugin check on the package folder:

```
zig build plugin_check -- DIR [--config JSON] [--call OPERATION [--input JSON] [--repeat N]] [--root DIR] [--state DIR]
zig build plugin_check -- "$PWD/hello" --call tool.greet --input '{"name":"Ada"}'
```

The check runs the same admission as install and reload (manifest, id rules, path confinement and content trust in
the user's consent store) before loading or evaluating any plugin code. Then it loads the package as the server does,
checks that a native entry returns NULL for another ABI major,
registers the plugin, publishes its descriptors beside the built-in providers, and makes the one call you ask for.
The result of a call must be JSON text. `--repeat N` calls the operation N more times and prints the mean time of
one call. Exit 0 when the plugin passes, 1 when it fails, 2 on a usage error. The
steps are in `server/src/plugin/check.zig:check`; the tests are in `server/src/plugin/check.zig`, for example
`server/src/plugin/check.zig` "plugin check: the C example loads, registers and answers its tool". The doc check
builds the example above and runs the plugin check on it.

## Checklist before publishing

- `plugin.json` has every field, `"contract":1`, and no other field.
- Every id has at most 57 bytes and holds no `__`.
- `register` does no I/O and returns the same descriptors every time.
- The entry returns NULL for an ABI major it was not built for.
- `invoke` emits exactly once on every path, also on an error, and returns 0 only on success.
- No pointer of the server is kept after a call; no thread outlives `destroy`.
- A provider id of a built-in provider has `"override": true`, and only when you mean it.
- A tool does not depend on being read-only: the user's policy decides each call.
- The plugin check passes, with a `--call` for each tool.
