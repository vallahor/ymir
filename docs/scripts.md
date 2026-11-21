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
| `path.join(a, b, ...)` | the parts joined by `/`; an absolute part starts the path again |
| `path.dir(p)` | the part before the last separator, or `.` |
| `path.base(p)` | the last part |
| `path.ext(p)` | the last part's extension with its dot (`.lua`), or `""` |
| `path.sep` | `\` on Windows, else `/` |
| `proc.run(argv [, options])` | runs a program and returns how it ended (below) |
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

## Exit codes

| Code | Meaning |
|---|---|
| 0 | the script ran to its end |
| 1 | the script failed: a syntax error, an uncaught error or a limit |
| N | `os.exit(N)` with N from 0 to 255; another N gives 1 |
| 2 | a usage error, or FILE cannot be read |

The engine tests in `server/src/lua/engine.zig` "a run prints, returns and fails" cover the run results; the corpus
of `tools/conformance.lua` covers the exit codes (`server/tests/script/exit_code.lua`).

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
| `tools/doc_check.lua` | checks the public docs: headings, links, code pointers, Lua blocks, forbidden words, cited tests, and that docs/wire.md lists every method, event and error kind of the wire schema | `zig build doc_check` |

Both take the binary under test as their first argument. `zig build conformance -- NAME` runs only the corpus files
whose name contains NAME.
