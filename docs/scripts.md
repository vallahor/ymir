# Scripts

Every project script of ymir (checks, smoke runs, conformance, the doc check) is a Lua file in `tools/`, run by the
server binary:

```
ymir-server script tools/conformance.lua zig-out/bin/ymir-server
```

The same file runs on macOS, Linux and Windows. No shell is needed. This page describes the `script` entry, the
library a script gets, the exit codes and the scripts of the repository.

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
assert(reply.result.protocol_version == 1 and reply.result.server_info.name == "ymir-server-zig")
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
of `tools/conformance.lua` covers the exit codes (`server/tests/script/exit_code.lua`) and proc.spawn
(`server/tests/script/spawn.lua`).

## Windows

Run a script with the Windows binary from PowerShell or cmd:

```
ymir-server.exe script tools\conformance.lua zig-out\bin\ymir-server.exe
```

No sh, bash or WSL is needed. Scripts build paths with `path.join` and run programs with `proc.run`, so the same
file works on every OS. `zig build conformance` and `zig build doc_check` run the same commands on Windows.

## Project scripts

| Script | What it does | Build step |
|---|---|---|
| `tools/conformance.lua` | runs each Lua file of `server/tests/parity` and `server/tests/script` and compares its stdout, stderr and exit code with the file's `.expected` | `zig build conformance` |
| `tools/doc_check.lua` | checks the public docs: headings, links, code pointers, Lua blocks, forbidden words, cited tests, and that docs/wire.md lists every method, event and error kind of the wire schema; it builds the C plugin example of docs/plugins.md and runs the plugin check on it | `zig build doc_check` |
| `tools/smoke.lua` | runs the one-shot client `ymir-tui -p` with the fake provider in a throwaway project that is not ymir's own (not git, no `.ymir/`, no `AGENTS.md`, Python files) under a private HOME and state folder in `/tmp`: one turn that reads a file, edits a file and runs a bash command, the exit codes 0, 1 and 2 and the result object. Then it starts `ymir-tui` in a pseudo terminal of 120 by 40 on the same host and drives it with keys: a new session, a prompt, the reply and the edit's diff under the tool row, the file changed on disk, Ctrl+B hides the sidebar, Ctrl+C exits 0 with the terminal restored. On Windows it skips the whole run (no host and no ymir-tui there yet) | `zig build smoke` |
| `tools/release.lua` | builds ymir-server and ymir-tui with ReleaseFast for this machine and makes the release folder: the binaries, the fff library and its licence, `LICENSE`, `THIRD_PARTY.md`, the licence of each package built in, and `SHA256SUMS`. `--dry` prints the plan and checks the licence files and packages; it builds nothing. `--debug` builds Debug, to check the script | `zig build release_dry` (the plan only) |
| `tools/plugin_check.lua` | checks a plugin package: load, ABI refusal, registration, publication and one call (docs/plugins.md) | none: run it on your package |

Each, except `tools/release.lua`, takes the binary under test as its first argument. `zig build conformance -- NAME`
runs only the corpus files whose name contains NAME.
