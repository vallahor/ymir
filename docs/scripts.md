# Scripts

The server binary runs a Lua script with the `script` entry:

```
ymir-server script server/tests/script/spawn.lua zig-out/bin/ymir-server
```

The same file runs on macOS, Linux and Windows. No shell is needed. This page describes the `script` entry, the
library a script gets, the exit codes and the scripts of the repository. The project checks (conformance, the doc
check, the reference test gate, the parity ledger, the state check and the smoke run) are Zig programs in
`tools/gate/` that `zig build` builds and runs.

## The script entry

```
ymir-server script FILE [ARG...]
```

- The server reads FILE and runs it on its native Lua 5.4 evaluator, the one that runs codemode. It starts no session
  and no model, and needs no running server.
- A script runs with your rights, like any program you start. When the agent runs a script, that run is an `exec`
  action under the policy and the sandbox.
- `print`, `io.write` and the values the chunk returns go to stdout. Error messages and `io.stderr` go to stderr.
- The global `arg` holds the script's path at index 0 and the arguments from index 1.
- Error positions name the file: `tools/x.lua:12: attempt to call a nil value`.
- The entry is in `server/src/script.zig`; the library is in `server/src/lua/script_lib.zig`.

A plugin never gets this library. It gets only the harness API, and each call goes through the policy check.

## The script library

A script has the base libraries of the evaluator (`string`, `table`, `math`, `utf8`, `coroutine`, `json`, `re`), and:

| Call | Result |
|---|---|
| `fs.read(path)` | the file's bytes, or nil and a message |
| `fs.write(path, text)` | stores text as the whole file; true, or nil and a message |
| `fs.exists(path)` | true when a file, folder or other entry is there |
| `fs.is_dir(path)` | true for a folder |
| `fs.list(dir)` | the names in dir, sorted by bytes, without `.` and `..`; or nil and a message |
| `fs.mkdir(path)` | makes the folder and its missing parents; true, or nil and a message |
| `fs.remove_tree(path)` | removes a file, or a folder with all it holds; true also when nothing is there. It refuses `""`, `.` and `/` |
| `fs.cwd()` | the current folder as an absolute path |
| `fs.copy(from, to)` | copies a file with its permissions (an executable stays one) and replaces `to`; true, or nil and a message |
| `fs.sha256(path)` | the sha256 of the file's bytes as 64 lower-case hex digits, or nil and a message |
| `fs.zip(folder, archive)` | packs the folder into a zip file; each entry is named `FOLDER/PATH` (the folder's last part), in byte order, with a fixed date: the same files give the same bytes. A link is an error. True, or nil and a message |
| `path.join(a, b, ...)` | the parts joined by `/`; an absolute part starts the path again |
| `path.dir(p)` | the part before the last separator, or `.` |
| `path.base(p)` | the last part |
| `path.ext(p)` | the last part's extension with its dot (`.lua`), or `""` |
| `path.sep` | `\` on Windows, else `/` |
| `proc.run(argv [, options])` | runs a program and returns how it ended (below) |
| `proc.spawn(argv [, options])` | starts a program beside the script and returns a handle to read its lines (below) |
| `pty.spawn(argv [, options])` | starts a program in a new pseudo terminal and returns a handle to read its screen and send it keys (below); macOS and Linux only |
| `sqlite.read(file, sql)` | the rows and the column names of the first statement of sql, on the file opened read-only; or nil and a message |
| `env.get(name)` | the variable's value, or nil |
| `time.now()` | the wall clock in seconds since 1970, with a fraction |
| `time.clock()` | a monotonic clock in seconds, for durations |
| `time.sleep(seconds)` | waits (0 to 86400 seconds) |
| `sock.connect(path)` | a line connection to a local socket: a Unix socket file on macOS and Linux, a pipe name (`\\.\pipe\...`) on Windows; or nil and a message. `c:send(line)` sends the line and a newline: true, or nil and a message. `c:recv(timeout_ms)` returns the next line without its newline, or nil and `"timeout"` or `"closed"`. `c:close()` closes it. A line has no newline and at most 4 MiB; a timeout is 0 to 3600000 ms; at most 64 connections are open at once |
| `json.encode(v)`, `json.decode(text)` | JSON text of a value, and the value of a JSON text |
| `re.find`, `re.match`, `re.gmatch`, `re.gsub` | regular expressions, with the arguments of the `string` functions |
| `io`, `os` | Lua's libraries on the real file system; `io.popen` and `os.execute` are absent |

On Windows, the `fs` and `path` calls take `\` and `/` as separators.

### proc.run

`proc.run(argv [, options])` runs `argv[1]` with the other items as its arguments. It never goes through a shell, so
no text is split or expanded. The program gets the script's environment and its own process group (POSIX) or job object
(Windows). Options:

- `cwd`: the folder the program starts in.
- `timeout`: seconds; after it the program and its group or job are killed.
- `stdin`: text the program reads, then the end of the stream; at most 16 KiB. Without it, stdin is the null device.
- `env`: a table of `NAME = value` added to the environment; a name that is there already gets the new value.

The result is a table:

| Field | Value |
|---|---|
| `started` | false when the program could not start |
| `ok` | true when the program exited with 0 |
| `exit` | the exit code, when the program exited |
| `signal` | the POSIX signal that ended the program |
| `crash` | the Windows exception code that ended the program |
| `timed_out` | true when the timeout killed the program |
| `stdout`, `stderr` | the output, up to 16 MiB each |
| `truncated` | true when an output was longer and was cut |
| `error` | why the program did not start or did not exit with 0 |

A program that did not start has no `exit`, so a script cannot take a failed start for a pass.

```lua run
local dir = path.join(".zig-cache", "scripts_md")
assert(fs.mkdir(dir))
assert(fs.write(path.join(dir, "a.txt"), "one"))
assert(fs.read(path.join(dir, "a.txt")) == "one")
assert(fs.list(dir)[1] == "a.txt")
assert(path.ext("tools/x.lua") == ".lua" and path.base("tools/x.lua") == "x.lua")
assert(json.decode(json.encode({ a = 1 })).a == 1)
assert(re.match("ab12", [[\d+]]) == "12")
assert(time.clock() >= 0 and time.now() > 0)
assert(fs.remove_tree(dir) and not fs.exists(dir))
local missing = proc.run({ "ymir-no-such-program" })
assert(missing.started == false and missing.exit == nil and type(missing.error) == "string")
```

### proc.spawn

`proc.spawn(argv [, options])` starts `argv[1]` with the other items as its arguments and returns at once with a
handle, or nil and a message when the program cannot start. Like `proc.run`, it never goes through a shell, and the
program gets its own process group (POSIX) or job object (Windows). The options are `cwd`, `stdin` and `env`, as for
`proc.run`; there is no `timeout`: each call of the handle has its own.

| Handle | Result |
|---|---|
| `h.pid` | the process id |
| `h:read_line(timeout_ms)` | the next stdout line without its newline (and without a `\r` before it); nil and `"timeout"` when no line came in time; nil and `"closed"` at the end of stdout |
| `h:wait(timeout_ms)` | the exit code once the program ended; nil and `"timeout"` while it runs; nil and the reason when it ended without an exit code (`"killed"`, `"ended by signal 9"`) |
| `h:kill()` | kills the program with its process group or job; true |
| `h:stderr()` | the stderr text read so far |

Limits:

- A timeout is 0 to 3600000 ms.
- A line has at most 1 MiB; a longer line comes in parts of 1 MiB. stdout is read only while the handle has room, so
  a program that prints faster than the script reads waits on its writes; no line is lost.
- `h:stderr()` keeps the first 64 KiB.
- At most 8 handles are live at once; a ninth `proc.spawn` fails. A handle is released by `h:kill()`, or once its
  program ended and its stdout was read to `"closed"`. A released handle keeps its `wait` result and its stderr.
- When the script ends, every live handle is killed with its process group or job, so no program outlives the
  script.

The program reads stdout lines only when the script calls the handle: while the script does something else, the
program waits on its writes. A script that runs `ymir-server script` as the program gets each line when the child
prints it.

The block below starts a host with a private state root, reads its `ready unix:PATH` line, connects with
`sock.connect` and checks the reply to `initialize`. The socket folder is short and in `/tmp`, because a Unix socket
path has about 100 bytes at most.

```lua run
local bin = assert(arg[1], "the binary under test")
if path.sep == "\\" then return end -- the host does not run on Windows yet
local root = ("/tmp/ymir-spawn-%d"):format(math.floor(time.now() * 1000) % 1000000000)
assert(fs.mkdir(path.join(root, "home")))
local host = assert(proc.spawn({ bin, "--host", "--listen", "unix:" .. path.join(root, "s"),
  "--state", path.join(root, "state") }, { env = { HOME = path.join(root, "home") } }))
local ready = host:read_line(10000)
local socket = ready and ready:match("^ready unix:(%S+)$")
assert(socket, tostring(ready) .. " " .. host:stderr())
local c = assert(sock.connect(socket))
assert(c:send(json.encode({ jsonrpc = "2.0", id = 1, method = "initialize",
  params = { protocol_version = 1, client_info = { name = "scripts-md", version = "0" } } })))
local reply
for _ = 1, 16 do
  local line = assert(c:recv(10000))
  local message = json.decode(line)
  if message.id == 1 then reply = message break end
end
assert(reply and reply.result, "no initialize reply")
assert(reply.result.protocol_version == 1 and reply.result.server_info.name == "ymir-server")
c:close()
assert(host:kill())
assert(host:wait(0) == nil)
assert(fs.remove_tree(root))
```

### pty.spawn

`pty.spawn(argv [, options])` starts `argv[1]` in a new pseudo terminal, as the leader of a new session with the
terminal as its controlling terminal, and returns a handle, or nil and a message. `argv[1]` is a path with a `/`:
there is no `PATH` search. The script reads the screen as text through the terminal model of libghostty-vt, so a
full-screen program (an alternate screen, cursor moves) reads as a person sees it. On Windows the call returns nil
and `"not supported"`. Options:

- `cols`, `rows`: the terminal size, 1 to 1000; 80 and 24 when absent.
- `cwd`: the folder the program starts in.
- `env`: a table of `NAME = value`: the program's whole environment. Without it the environment is empty, so a
  script names each variable the program needs (`HOME`, `PATH`, `TERM`).

| Handle | Result |
|---|---|
| `h.pid` | the process id |
| `h:send(keys)` | writes the bytes as typed keys (`"\r"` Enter, `"\x03"` Ctrl+C); true, or nil and a message |
| `h:screen()` | the screen's text now, one line per row |
| `h:wait_for(text, timeout_ms)` | true once text is on the screen; nil and `"timeout"`, or nil and `"ended"` when the program ended first |
| `h:wait_gone(text, timeout_ms)` | true once text is off the screen; nil and `"timeout"` or `"ended"` |
| `h:wait(timeout_ms)` | the exit code once the program ended; nil and `"timeout"` while it runs; nil and `"ended by signal N"` |
| `h:restored()` | true when the program left the terminal as it found it (the terminal modes, the main screen, a visible cursor, no mouse, paste or focus reports); false and the reason; false and `"the program still runs"` before its end |
| `h:kill()` | kills the program with its session; true. A call on a killed handle gives nil and `"closed"` |

Limits: a timeout is 0 to 3600000 ms; `h:send` takes at most 64 KiB; at most 4 handles are live at once. When the
script ends, every live handle is killed with its session, so no program outlives the script.

```lua run
if path.sep == "\\" then return end -- no pseudo terminal on Windows
local h = assert(pty.spawn({ "/bin/sh", "-c", "printf 'name? '; read n; printf 'hi %s\\n' \"$n\"" },
  { cols = 40, rows = 5 }))
assert(h:wait_for("name?", 10000))
assert(h:send("ada\r"))
assert(h:wait_for("hi ada", 10000))
assert(h:wait(10000) == 0)
assert(h:restored())
```

## Exit codes

| Code | Meaning |
|---|---|
| 0 | the script ran to its end |
| 1 | the script failed: a syntax error, an uncaught error or a limit |
| N | `os.exit(N)` with N from 0 to 255; another N gives 1 |
| 2 | a usage error, or FILE cannot be read |

The engine tests in `server/src/lua/engine.zig` "a run prints, returns and fails" cover the run results; the corpus
of `zig build conformance` covers the exit codes (`server/tests/script/exit_code.lua`) and proc.spawn
(`server/tests/script/spawn.lua`).

## Windows

Run a script with the Windows binary from PowerShell or cmd:

```
ymir-server.exe script server\tests\script\spawn.lua zig-out\bin\ymir-server.exe
```

No sh, bash or WSL is needed. Scripts build paths with `path.join` and run programs with `proc.run`, so the same
file works on every OS. `zig build conformance` and `zig build doc_check` build their checks with Zig and need no
shell either.

## Project scripts

| File | What it does | Build step |
|---|---|---|
| `tools/gate/conformance.zig` | runs each Lua file of `server/tests/parity` and `server/tests/script` and compares its stdout, stderr and exit code with the file's `.expected` | `zig build conformance` |
| `tools/gate/doc_check.zig` | checks the public docs: headings, links, code pointers, Lua blocks, forbidden words, cited tests, and that docs/wire.md lists every method, event and error kind of the wire schema; it builds the C plugin example of docs/plugins.md and runs the plugin check on it | `zig build doc_check` |
| `tools/gate/smoke.zig` | checks the one-shot, TUI and GUI clients with a local fake provider in a private Git project and a private non-Git project. From a non-checkout export, supply a new empty directory made with `/usr/bin/mktemp -d /tmp/yh.XXXXXXXX` as `YMIR_SMOKE_ROOT`. The program removes only its own child. | `YMIR_SMOKE_ROOT=$(/usr/bin/mktemp -d /tmp/yh.XXXXXXXX) zig build smoke` |
| `tools/release/main.zig` | makes the release archives of ymir for macOS, Linux and Windows on aarch64 and x86_64, each with and without the fff library, and one `SHA256SUMS` (docs/release.md) | `zig build release`, `zig build release_dry`, `zig build release_all` |
| `tools/gate/gate.zig` | runs the gate of a revision in a shared clone with its own home and temporary folder, checks the pins of the reference binaries, and writes one log per step and a summary (docs/gate.md) | `zig build gate -- REV BASE` |
| `tools/gate/preview.zig` | builds HEAD with ReleaseFast and the GUI into DIR/release-SHA, with the fff library beside the binaries, and points DIR/current at it (docs/gate.md) | `zig build preview -Dpreview_out=DIR` |
| `tools/gate/reference_tests.zig` | checks that each test changed since BASE names its reference line, or says why it has none, and prints the ledger counts | `zig build reference_tests -- BASE` |
| `tools/gate/parity_ledger.zig` | checks the parity ledgers of `docs/parity` and prints the counts of each area; `--scope AREA,...` and `--test-log FILE` check the selected rows against a test run | `zig build parity_ledger` |
| `tools/plugin_check.zig` | checks a plugin package: load, ABI refusal, registration, publication and one call (docs/plugins.md); the doc check runs it on the C example | `zig build plugin_check -- DIR` |
| `tools/gui_pacing_probe.zig` | runs the native frame pacing probe in a private root under `YMIR_SCRATCH` and prints its receipt (docs/metrics/gui-window) | `zig build gui_pacing_probe -Dgui` |
| `tools/gui_scroll_probe.zig` | runs the native window scroll probe in a private root under `YMIR_SCRATCH`, captures its window before and after a wheel scroll and counts the changed timeline pixels (macOS; docs/metrics/gui-window) | `zig build gui_scroll_probe -Dgui` |
| `tools/p0_driver.zig` | the P1 process driver: request plus reply, an 8-client fan-out and a 960 KiB settings write and read through a host's socket, in a checked private root (docs/metrics/p0.md) | `zig build p0_driver -Doptimize=ReleaseFast` |
| `tools/gui_idle.zig` | the idle check of the app window in a checked private root: no build and no present for 5 or 60 s, then one input frame after a 1 px resize (macOS; docs/metrics/gui-window) | `zig build gui_idle -Dgui [-- 5\|60 [STDERR_FILE]]` |
| `tools/bench_arm.zig` | makes the Zig server arm dir of the bench runner: a shared clone of the app checkout, its build and this server built ReleaseFast with the app's build id; `--clean DIR` removes such a dir | `zig build bench_arm -- APP_TREE DIR` |
| `tools/net_measure.zig` | reads the agent_message table of stored session dbs read-only and counts the assistant turns that only wait, read a status, reread a log, merge after a green result or repeat an earlier statement: what a durable net could run without the model | `zig build net_measure -- SESSION_DB [MORE_DB...]` |
| `tools/codemode_bench.zig` | runs the chunks of `tools/codemode_bench_chunks.lua` on this build's server (`script`) and on BASE_BIN (`lua`), paired and timed per process, and prints the medians, the speedup and the 95 % bootstrap upper limit of the slowdown; above 5 % is a regression | `zig build codemode_bench -Doptimize=ReleaseFast -- BASE_BIN [REPS]` |
| `tools/gate/state_conformance.zig` | checks state conformance between a writer binary and a reader binary in a checked private root | `zig build state_conformance -- --writer BIN --reader BIN` |
| `tools/gate/headless_check.zig` | runs the GUI headless fixture scripts in a checked private root | `zig build headless_check -Dgui` |
| `tools/gate/codemode_cases.zig` | writes the registry cases of `codemode_parity` from a checkout and revision | `zig build codemode_cases -- REPO REV [OUT]` |
| `tools/gate/codemode_parity.zig` | compares codemode tool result text between a reference binary and this build across the golden, VM, bench (`tools/codemode_bench_chunks.lua`), case and registry sets | `zig build codemode_parity -Dparity_reference=BIN [-- FILTER...]` |
| `tools/hostlink_probe.zig` | drives a binary's session host through real turns with a fake provider in a private root | `zig build hostlink_probe -- BIN [CASE...]` |
| `tools/net_ab_bench.zig` | runs the same tasks with and without the net helper on a binary and reports token, turn and guard deltas | `zig build net_ab_bench -- BIN FAKE_PROVIDER OUT_DIR [SCENARIO...]` |
| `tools/bench.zig` | runs the paired speed bench of two servers and writes one JSON record per run (macOS) | `zig build bench -- BIN_A BIN_B FAKE FIXTURE_GEN [pairs [UI...]]` |
| `tools/backend_conformance.zig` | opt-in live probe of the installed Claude Code and agy backends | `zig build backend_conformance -- [--claude-only\|--agy-only] [--keep-tmp]` |
| `tools/payload_parity.zig` | compares provider request bytes of two servers across the cases in `tools/payload_cases` | `zig build payload_parity -- REF_BIN ZIG_BIN FAKE_PROVIDER [OUT [CASE...]]` |
| `tools/replay_trace.zig` | replays a recorded session on two servers through `tools/payload_anthropic_fake.zig` and compares each call | `zig build replay_trace -- REF_BIN ZIG_BIN FAKE_PROVIDER MESSAGES_JSONL BASE_REPO OUT` |

`zig build conformance -- NAME` runs only the corpus files whose name contains NAME.

## Lua tools that move to Zig

Every old Lua tool in `tools/` has moved to a Zig program that `zig build` builds and runs, or has been deleted.
No Lua tool remains in `tools/` or in any `build.zig` step; only `tools/codemode_bench_chunks.lua` stays in
`tools/`, as bench and parity data. "Runs it" names what called the script; "last change" is
`git log -1 --format=%cs`.

| Tool | Runs it | Last change | Verdict |
|---|---|---|---|
| backend_conformance | nothing; an opt-in live probe of the Claude Code and agy backends, run by hand | 2026-12-01 | moved: `tools/backend_conformance.zig` (`zig build backend_conformance`) |
| bench | the bench decision (docs/lessons/decisions); by hand, with the reference binaries | 2026-11-23 | moved: `tools/bench.zig` (`zig build bench`) |
| bench_arm | nothing in this repository; the external bench runner, by hand | 2026-11-23 | moved: `tools/bench_arm.zig` |
| capture_slash_menu | nothing; a checkpoint capture of one fixture, which `ymir --fixture --capture` makes directly | 2026-11-23 | deleted as dead |
| codemode_bench | by hand; `tools/gate/codemode_parity.zig` reads its chunks as data | 2026-11-21 | moved: `tools/codemode_bench.zig`; the chunks stay as data in `tools/codemode_bench_chunks.lua` |
| gui_idle | docs/metrics/gui-window/README.md | 2026-11-23 | moved: `tools/gui_idle.zig` |
| gui_pacing_probe | docs/metrics/gui-window/README.md; ui/gui/window_pacing_probe.zig | 2026-11-22 | moved: `tools/gui_pacing_probe.zig` |
| gui_scroll_probe | docs/metrics/gui-window (README.md, fixture-gates.md); ui/gui/window_scroll_probe.zig | 2026-11-22 | moved: `tools/gui_scroll_probe.zig` |
| hostlink_probe | docs/metrics/p9.md; docs/parity/ledger_harness.tsv | 2026-11-28 | moved: `tools/hostlink_probe.zig`, with `tools/host_link.zig` |
| net_ab_bench, net_ab_bench_test | by hand | 2026-12-01 | moved: `tools/net_ab_bench.zig` (`zig build net_ab_bench`); the test rows are Zig tests in it |
| net_measure, net_measure_test | by hand; net_ab_bench reads its rules | 2026-11-30 | moved: `tools/net_measure.zig`, with a Zig test |
| p0_driver | docs/metrics/p0.md | 2026-11-23 | moved: `tools/p0_driver.zig` |
| p9_probe | nothing: since 517d9061 it exits 2 at its first line; it drove a probe of the other repository | 2026-11-23 | deleted as dead |
| payload_anthropic_fake | payload_parity and replay_trace start it | 2026-11-27 | moved: `tools/payload_anthropic_fake.zig`, run as `payload_parity --anthropic-fake` or `replay_trace --anthropic-fake` |
| payload_parity | by hand (parity work) | 2026-11-30 | moved: `tools/payload_parity.zig` (`zig build payload_parity`); the self-test rows are Zig tests in it |
| plugin_check | docs/plugins.md; the doc check (tools/gate/doc_check.zig) runs it on the C example | 2026-11-21 | moved: `tools/plugin_check.zig` |
| replay_trace | by hand (parity work) | 2026-11-30 | moved: `tools/replay_trace.zig` (`zig build replay_trace`) |
