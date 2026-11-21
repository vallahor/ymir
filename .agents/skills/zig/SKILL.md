---
name: zig
description: Zig version, std APIs and build commands of this repository. Load it before you write Zig here.
---

# Zig 0.17.1

- Zig 0.17.1, pinned in `build.zig.zon` (`.minimum_zig_version`). Much of the Zig in training data (0.11 to 0.14)
  no longer compiles. When an API is unsure, read the std source (`zig env`, `lib_dir`), not memory.
- Build steps: `check` (type check, no binary), the default step (install), `run`, `test`. `-Dfilter=NAME` selects
  tests (repeatable); `-Doptimize=ReleaseFast` is for benchmarks and profiling only.
- The self-hosted backend (`-fno-llvm`) hangs on aarch64-macos with 0.17.1: use the LLVM backend.
- Each file that has tests is referenced from the `test` block of the library root.
- Long lines: a trailing comma after the last item (struct literal, arguments, array) makes `zig fmt` put one
  item per line.

## std APIs

- `pub fn main(init: std.process.Init) !u8`: `init.io`, `init.gpa`, `init.arena`, `init.minimal.args.toSlice(arena)`.
- Output: `std.Io.File.stdout().writer(io, &buffer)`, then `&writer.interface`; flush before exit.
- Containers are unmanaged: `var list: std.ArrayList(T) = .empty;`, the allocator goes to every call.
- Names in 0.17.1: `std.mem.find`, `std.mem.print(&buf, fmt, args)`, `std.mem.printSentinel(&buf, fmt, args, 0)`,
  `gpa.print(fmt, args)`.
- An untyped `const FLAG = 1;` is a `comptime_int` and takes its type from the result type (`bits |= FLAG`). Give
  it a type (`const FLAG: c_int = 1;`) where the expression has no result type: `const y = if (c) FLAG else 4;`,
  `var v = FLAG;`, `FLAG << shift`.
- Locks and waits: `std.Io.Mutex`, `Io.Condition`, `Io.Event` (`waitTimeout` with one `Io.Timeout`); a waiter
  blocks on them and the other side wakes it. Short tasks of one request: `io.async` or `std.Io.Group` with one
  result slot each. `std.Thread.spawn` + `join` is for a long-lived thread that runs its own loop.
- Processes: a one-shot command uses `std.process.run` with `.timeout` and `stdout_limit`/`stderr_limit`. Write an
  own child type only for needs std lacks (process groups, resource limits, Windows job objects, truncated capture,
  events on your own loop).
- Paths: `std.fs.path` (`resolveAllocPosix`/`resolveAllocWindows`, `isAbsoluteWindows`, `dirnamePosix`) runs on any
  host, so one test covers both OS forms; add only your own limits around it.
- Event loop: 0.17.1 has no evented `std.Io` backend that works on macOS and Windows. A program that waits on
  sockets, pipes, child exits and timers in one thread keeps its own kqueue/epoll/IOCP loop and registers those
  handles there.
- Build: test fixtures (fake servers, helper binaries) go in an options set that only the test module imports, so
  `zig build` and `check` do not build them (`zig build --summary new` shows it). When the exe and the tests compile
  the same sources, give the exe and `check` module a second options set with the same names and empty paths.

## Comptime

- Use comptime where it removes run-time work or repeated code that must stay in step; keep control flow visible.
  Details and compiled examples: the `zig-lang` skill, `references/comptime.md`.
- A closed set of strings is an enum. Decode at the edge with `std.meta.stringToEnum` (tags are the names,
  `@"item/read"` is a valid tag) or a `std.StaticStringMap(E).initComptime` (aliases, other names); unknown text
  is an error. Encode with `@tagName` or a `std.EnumArray(E, []const u8)`.
- Key to struct field: `stringToEnum(std.meta.FieldEnum(T), key)` and `switch` with `inline else`.
- Dispatch on a method or tool enum with `switch`; `inline else` + `@field(Handlers, @tagName(tag))` when every arm
  is the same call shape.

## Tagged unions

- Data that comes in variants is a `union(enum)`: each variant carries only its own fields, and `switch` with
  `|payload|` capture is exhaustive, so a new variant fails the build at every place that must handle it.
- A value takes the largest payload plus the tag, not the sum of all fields. Keep the common variants small and put a
  large, rare payload out of line (an index into a side array). Lock the size: `comptime assert(@sizeOf(U) == 16);`.
- Many values: `std.MultiArrayList(U)` keeps the tags and the payloads in two arrays (`items(.tags)`,
  `items(.data)`): no padding per item, and a scan by kind reads one byte per item.
- A stored result that can fail is `union(enum) { ready: T, failed: E }`; a state with data per state is a union
  over the states. `inline else => |payload, tag| ...` handles variants that share a shape in one arm.
- Methods live on the union: `|*payload|` changes the value in place, `u == .tag` tests the variant, and
  `std.meta.Tag(U)` is the tag enum.

## Errors

- A function that can fail returns an error union `E!T`. A public function names its error set
  (`const ReadError = error{ NotFound, TooLarge };`, merged with `||`, such as `ReadError || Allocator.Error`); the
  caller writes `const value = try f();` or `f() catch |err| switch (err) { ... }` with one arm per error.
- `?T` when absence is a normal answer (a lookup miss), so every value of `T` stays valid; `E!?T` when the caller
  must tell missing from broken. Function-pointer interfaces name their error set.
- Detail for a person goes in a `?*Diagnostics` the caller passes; the text is made at the edge (wire encode, tool
  result, log) from the error value: `parse(arena, text, options, diagnostics)` + `describe(err)`.
- JSON arguments with a closed set of words are enum fields: `std.json` decodes the tag name (it also accepts the
  number of a tag), and an unknown word is a parse error at the edge. A field whose refusal text must stay exact
  keeps a string and converts with `std.meta.stringToEnum` at the edge.
- A send whose loss leaves work stuck (an end-of-work notice) reserves its capacity first, so it has no error path;
  when it also writes rows, change the in-memory state first, then run every later part even after one fails, and
  log each failure. Other sends handle the error. A secret uses `try io.randomSecure(&bytes)`.

## C libraries

- SQLite: on macOS the system library (`linkSystemLibrary("sqlite3")`); on Linux and Windows the official
  amalgamation of the same release as a `build.zig.zon` dependency. Bind the C functions by hand with their exact C
  signatures.
- Cross-compile checks: `zig build check -Dtarget=x86_64-linux-gnu` and `-Dtarget=x86_64-windows-gnu`; `check`
  does not link, so `zig build -Dtarget=... --prefix DIR` proves the link.
- Open SQLite connections in full mutex mode: the system SQLite is built with `SQLITE_THREADSAFE=2`.
