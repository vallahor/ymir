---
name: zig
description: Zig version, std APIs and build commands of this repository. Load it before you write Zig here.
---

# Zig in ymir

- Zig 0.17.1, pinned in `build.zig.zon` (`.minimum_zig_version`). Much of the Zig in training data (0.11 to 0.14)
  no longer compiles. When an API is unsure, read the std source (`zig env`, `lib_dir`), not memory.
- One `build.zig` at the root. Steps: `check` (type check, no binary), default (install `zig-out/bin/ymir-server`),
  `run`, `test`. Options: `-Dfilter=NAME` (tests, repeatable), `-Dbuild_id=ID`, `-Doptimize=ReleaseFast` (bench and
  profiling only).
- The self-hosted backend (`-fno-llvm`) hangs on aarch64-macos with 0.17.1: do not use it.
- The library root is `server/src/root.zig` (module `ymir_server`); `server/src/main.zig` is the CLI entry.
  Each file that has tests is referenced from the `test` block of `root.zig`.

## std APIs in use

- `pub fn main(init: std.process.Init) !u8`: `init.io`, `init.gpa`, `init.arena`, `init.minimal.args.toSlice(arena)`.
- Output: `std.Io.File.stdout().writer(io, &buffer)`, then `&writer.interface`; flush before exit.
- Containers are unmanaged: `var list: std.ArrayList(T) = .empty;`, the allocator goes to every call.
- Renamed: `std.mem.find` (not `indexOf`), `std.fmt.bufPrintSentinel(buf, fmt, args, 0)` (not `bufPrintZ`).
- A `const` that mixes with runtime values in an expression needs a type (`const FLAG: c_int = 1;`).

## Comptime

- Rule: use comptime where it removes run-time work or repeated code that must stay in step; no cleverness that
  hides control flow. Details and compiled examples: the `zig-lang` skill, `references/comptime.md`.
- A closed set of strings is an enum (AGENTS.md). Decode at the edge with `std.meta.stringToEnum` (tags are the
  names, `@"session/read"` is a valid tag) or a `std.StaticStringMap(E).initComptime` (aliases, other names);
  unknown text is an error. Encode with `@tagName` or a `std.EnumArray(E, []const u8)`.
- Good examples here: `server/src/wire/methods.zig` (comptime `StaticStringMap`), `server/src/wire/codec.zig`
  (codec driven by `@typeInfo`, enums decoded with `stringToEnum`).
- To fix: `std.mem.eql(u8, x, "literal")` on a closed set past the edge (word lists in `policy/bash.zig`, JSON keys
  in `providers/anthropic.zig`, `agent/transcript.zig`, `settings/layers.zig`, tool names). Key to struct field:
  `stringToEnum(std.meta.FieldEnum(T), key)` and `switch` with `inline else`, not an `inline for` of compares.
- Dispatch on a method or tool enum with `switch`; `inline else` + `@field(Handlers, @tagName(tag))` when every
  arm is the same call shape.

## Errors

- A function that can fail returns an error union `E!T`. A public function names its error set
  (`const ReadError = error{ NotFound, TooLarge };`, merged with `||`, such as `ReadError || Allocator.Error`); the
  caller writes `const value = try f();` or `f() catch |err| switch (err) { ... }` with one arm per error.
- `?T` only when absence is a normal answer (lookup miss); `E!?T` when the caller must tell missing from broken.
- Detail for a person goes in a `?*Diagnostics` the caller passes; the text is made only at the edge: wire encode
  (the JSON-RPC code and message), the model-facing text, the log. Good example: `settings/json5.zig`
  (`parse(arena, text, options, diagnostics)` + `describe(err)`).
- Model-facing texts that the docs pin are rendered from the error at the edge, not carried as strings
  through the call chain.

## C libraries

- SQLite: on macOS the system library (`linkSystemLibrary("sqlite3")`); on Linux and Windows the official
  amalgamation of the same release (`build.zig.zon` dependency `sqlite`, compiled by `link_sqlite` in `build.zig`).
  Bound by hand in `server/src/store/sqlite.zig` (no header, no translate-c). Add a C function there with its exact
  C signature.
- Cross-compile checks: `zig build check -Dtarget=x86_64-linux-gnu` and `-Dtarget=x86_64-windows-gnu`; `check`
  does not link, so `zig build -Dtarget=... --prefix DIR` proves the link.
- Connections open in full mutex mode: the system SQLite is built with `SQLITE_THREADSAFE=2`.
