# Providers

The provider library turns one normalized request into the body of a provider's HTTP API, and
the provider's stream back into normalized events. It lives in `server/src/providers/root.zig`.
The agent loop uses it from P4 on; this page describes the library, its tests and how to add a
provider.

## The provider library

Three parts, each with one job:

- **Adapters are pure.** An adapter writes a body from a `Request` and parses stream frames to
  `Event`s. It does no I/O and keeps no state between calls, apart from the parse state of one
  stream (`server/src/providers/stream.zig:State`).
- **Descriptors are data.** A descriptor names the endpoint, the authentication, the wire family
  and the quirks of one provider (`server/src/providers/descriptor.zig:Descriptor`). The 17
  built-in providers are a table (`server/src/providers/descriptor.zig:BUILT_IN`).
- **The host owns the transport.** HTTP, framing, cancellation, retries and credentials live in
  `server/src/providers/transport.zig:call`, with `std.http.Client`.

## Normalized types

`server/src/providers/types.zig` holds the shapes that every wire shares:

- `Request`: the model, the system text in two parts (a stable `head` and a per-session `tail`),
  the messages, the tools, the output limit, the thinking mode, the effort, the cache marks and
  the session key.
- `Message` and `Block`: text, thinking with its signature, redacted thinking, tool calls, tool
  results (text and images) and images.
- `Event`: text and thinking deltas, signatures, tool start, argument deltas and end, usage,
  stop and error. `Event.format` gives one line of text per event; the golden files use it.
- `Usage`: `input` is always the uncached input tokens, on every wire. `cache_read` and
  `cache_write` are apart, so spend and the cache ratio use one formula.

Thinking is adaptive or off; there is no level to pick. Side calls (a fold summary, a plugin's
model call) send off. The effort is set only by the effort escalation.

## Wire adapters

| Wire | File | Used by |
|---|---|---|
| Anthropic Messages | `server/src/providers/anthropic.zig` | Anthropic |
| OpenAI Responses | `server/src/providers/responses.zig` | the ChatGPT login and the reasoning models |
| Chat Completions | `server/src/providers/chat.zig` | OpenAI, OpenRouter, DeepSeek, Groq, Z.ai (GLM) and the rest |

`server/src/providers/adapter.zig:build_body` picks the adapter by the descriptor's wire, and
`server/src/providers/adapter.zig:Parser` reads a byte stream (SSE, any chunking, LF or CRLF) into
events. A stream that ends without a stop or an error gives a fatal error.

The bodies are byte-stable: the same request gives the same bytes, members in a fixed order.
Provider caches match a prefix, so a body for turn N+1 starts with the bytes of turn N up to its
last cache mark. The breakpoint members (`cache_control`) are not part of the cached prefix and
are left out of that comparison: with a fixed number of breakpoints, the older ones move to
newer messages. On Anthropic the adapter places the breakpoints: after the stable system head,
on the marked messages (`Request.cache_marks`, at most two) and on the last part; `cache_long`
makes them live one hour. Strict tools go on at most four tools on Anthropic: they cut the time
to the first byte. Responses and chat send the session key so that one session reaches one cache.

## Descriptors

A descriptor has these members. Every member of `quirks` and `flags` has a default, so a JSON
form names only what differs.

| Member | Values | Meaning |
|---|---|---|
| `id` | letters, digits, `-`, `_`, `.` | the `provider` part of `provider/model` |
| `base_url` | `https://...` or `http://...`, no trailing `/` | the adapter appends its path (`/chat/completions`) |
| `auth` | `api_key_header`, `bearer`, `subscription`, `none` | how the key goes on the request |
| `wire` | `anthropic`, `responses`, `chat` | the adapter (`custom` needs a plugin) |
| `key_env` | an environment variable name | where the user's key comes from |
| `quirks` | see [Quirks](#quirks) | named switches of the adapters |
| `flags` | `effort_levels`, `thinking_in_history`, `cache_marks`, `effort_cache_safe`, `keepwarm` | what the provider supports |

`server/src/providers/descriptor.zig:parse_json` reads the JSON form and refuses an invalid one.

## Quirks

| Quirk | Effect |
|---|---|
| `glm` | GLM on the chat wire: `thinking` with `clear_thinking:false`, `tool_stream:true`, `reasoning_content` back in history, no effort levels, a 65,536 token output default while thinking |
| `completion_tokens_field` | the output limit goes as `max_completion_tokens`, not `max_tokens` |
| `router_headers` | OpenRouter's attribution headers |
| `session_header` | Responses: the session key also goes as the `session_id` header |
| `no_max_output` | Responses: no `max_output_tokens` |
| `no_cache_key` | Responses: no `prompt_cache_key` |
| `codex_headers` | Responses over a ChatGPT login: `OpenAI-Beta`, `originator` and the account id of the token |
| `images` | `all`, `none` or `glm_vision`: which models take images; others get a short text in place of each image |

The `keepwarm` flag allows the ping mode (`server/src/providers/transport.zig:request_for`): the
same prefix, one output token, no thinking. Only Anthropic sets it.

## Host transport

`server/src/providers/transport.zig:call` builds the body once and sends it. On every attempt the
URL, the body and the headers other than the credential stay the same.

- **Cancellation.** The turn's abort flag is read after every chunk and every event. When it is
  set, the call sends one `stop cancelled` and no event after it.
- **Retryable** errors (a transport failure before the first frame, 408, 409, 425, 429, 5xx,
  overload and rate limit events) are sent again with backoff, up to four retries.
- **Auth renew.** The agent's request loop renews a host-managed login, not the transport.
  Before the send, the login gives the credential and renews a token that ends soon. A complete
  401 before any frame ends the call at once; the agent renews the login once and sends the same
  body again with the new credential. After that renewal (or one before the send), the transport
  retries a refusal with backoff.
- **Fatal** errors (an invalid request, a refusal, a missing terminal event) end the call.
- **DNS.** A free pooled connection needs no lookup. Else a host name is looked up once per host at a
  time: a call for a host whose lookup is pending waits for that lookup and starts no thread, so a
  stalled resolver never adds threads. A cancel ends the wait at once. There is no DNS cache:
  `server/src/providers/transport.zig` "transport: calls to a host whose lookup stalls share one lookup and start no task".
- **Connect limit.** The TCP connect and the TLS handshake end after 10 s. A cancel during the connect
  ends the call at once and leaves the connect to end alone.

A login without a renewal strategy gets no retry.

## Golden tests

The six groups run with no network: `zig build test -Dfilter=providers`. They are in
`server/src/providers/golden.zig`:

1. Request bodies: `server/src/providers/golden.zig` "providers golden 1: request bodies are byte-equal for every provider and fixture".
   Each built-in provider and six fixture conversations (plain turn, tool loop, thinking with
   signature, image in a tool result, long session with one hour marks, after a fold) against
   `server/src/providers/testdata/bodies/`.
2. Prefix stability: `server/src/providers/golden.zig` "providers golden 2: body N+1 starts with body N up to its last cache mark".
3. Stream replays: `server/src/providers/golden.zig` "providers golden 3: recorded streams give the stored events", and
   `server/src/providers/golden.zig` "providers golden 3: a split at each boundary offset and CRLF lines give the same events".
4. Usage mapping: one test per dialect (Anthropic, OpenAI, DeepSeek, Moonshot, Responses).
5. Error mapping: HTTP status, error events and a missing terminal event on every wire.
6. Quirks: one test per quirk and per flag.

A golden that differs writes the actual bytes to `.zig-cache/golden/` and fails. Review the
difference, then copy the file over the golden.

## The fake provider

`server/src/providers/fake.zig:Server` is an HTTP endpoint on 127.0.0.1 that sends a scripted
chat stream or replays recorded streams. The tests use it in process; the command line runs it
until the process ends:

```
ymir-server fake-provider --port 8080 --tool "ls" --text "done"
ymir-server fake-provider --replay server/src/providers/testdata/chat_tool.sse
```

The test `server/src/providers/golden.zig` "providers fake: recorded streams over HTTP give the events of a direct replay"
proves that a stream served by the fake provider gives the same events as the recorded stream.

## Add an OpenAI-compatible provider

A provider that speaks the Chat Completions wire needs only a descriptor. Write its JSON form;
this one is the example that the conformance suite checks:

<!-- descriptor example -->
```json
{
  "id": "example-compat",
  "base_url": "https://api.example.com/v1",
  "auth": "bearer",
  "wire": "chat",
  "key_env": "EXAMPLE_API_KEY",
  "quirks": { "completion_tokens_field": true },
  "flags": { "effort_levels": false }
}
```

1. Set `base_url` to the endpoint without `/chat/completions`.
2. Set `auth` to `bearer` for `Authorization: Bearer KEY`, or `api_key_header` for `x-api-key`.
3. Add a quirk only when the provider differs from the OpenAI shape: the output limit field,
   images, headers.
4. Check it against the fake provider:

```
ymir-server provider-check example-compat.json --model some-model
```

`provider-check` loads the descriptor, runs a tool turn and a text turn against the fake
provider, prints the events and the bodies, and exits 0 when both turns end as expected. The
conformance case `server/tests/script/provider_descriptor.lua` runs the JSON block of this
section through it, so the doc and the code cannot drift apart.

To make it a built-in provider, add the same values to
`server/src/providers/descriptor.zig:BUILT_IN`, then add its golden bodies: run
`zig build test -Dfilter=providers` once, review the file `bodies_<id>.txt` in
`.zig-cache/golden` and copy it as `<id>.txt` to `server/src/providers/testdata/bodies`.
