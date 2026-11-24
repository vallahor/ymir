# Provider account usage, version 1

`x-ymir/usage` is an experimental view request. Send it only if
`initialize.result.capabilities.methods` lists it. A host opts in when its
session starter supplies an account reader. The standard host installs one for
OpenRouter credits, DeepSeek balances, Moonshot balance, and enabled native
providers that declare the usage API. Clients that do not see the method hide
the account usage display.

Send `{"session":"s_123"}` in `params`. The open `params.value` is not used in
version 1. A caller cannot select the provider, credential or plugin. The
runner resolves the selected model's provider in the current project and
session. Account data is local only. The request does not accept
`client_request_id`, change a turn, write to the journal or publish an event.
The existing model-call event with the same name still reports tokens and
cost to the limit system. It is not an account snapshot.

The reply uses the existing `X_Result` envelope. For example:

```json
{
  "value": {
    "version": 1,
    "state": "fresh",
    "provider": "example",
    "updated_at_ms": 1795435200000,
    "windows": [
      {"kind":"quota","label":"wk","used_fraction":0.9,
       "resets_at_ms":1795483920000,"period_ms":604800000},
      {"kind":"balance","label":"credits","amount":0,"unit":"USD"}
    ]
  }
}
```

- `fresh` means the last successful read is within its cache lifetime. `stale`
  means the read expired and the runner still has a last good snapshot.
  `unavailable` has no snapshot. If no authorized source is selected, the
  reply also omits `provider`.
- Snapshot times are UTC Unix milliseconds. If the source omits
  `updated_at_ms`, the runner uses the successful read time. Age is zero if
  the clock is earlier than that time. At or after reset, the remaining time
  is zero and the pace tick is absent.
- Quota has a finite `used_fraction` from 0 through 1. The stable label `wk`
  means “Weekly limit.” Reset and period are optional; pace needs both. The
  tick shows the fraction of the window that has elapsed, clamped at zero
  before the window starts. Use more than 5 percentage points above the tick
  for “Ahead,” more than 5 below for “Under,” and “On pace” otherwise.
- Balance has a finite nonnegative `amount` and a `unit`. It has no percent,
  reset or pace. A missing row is not zero. An empty `windows` array means the
  read succeeded but reported no rows.

Each read accepts at most 8 KiB and eight uniquely labeled rows. Labels and
units are limited to 48 and 16 bytes. Periods must be positive and no longer
than 366 days. Invalid snapshots do not replace the last good one. The runner
returns normalized fields only, never raw errors, response bodies or keys.

Pull on open, on model or source change, and while the display is open. The
session cache keeps one selected provider, credential generation and plugin
generation, with one refresh in flight. Reads have a two-second deadline and
a successful read is fresh for 30 seconds. Failures delay retries by at least
one second, with exponential backoff and a five-minute cap that also applies
to a Retry-After delay in seconds. A canceled read does not publish a result or set backoff. A
source change or disable drops old data and invalidates an in-flight result.
