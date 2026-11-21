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

## C libraries

- SQLite: on macOS the system library (`linkSystemLibrary("sqlite3")`); on Linux and Windows the official
  amalgamation of the same release (`build.zig.zon` dependency `sqlite`, compiled by `link_sqlite` in `build.zig`).
  Bound by hand in `server/src/store/sqlite.zig` (no header, no translate-c). Add a C function there with its exact
  C signature.
- Cross-compile checks: `zig build check -Dtarget=x86_64-linux-gnu` and `-Dtarget=x86_64-windows-gnu`; `check`
  does not link, so `zig build -Dtarget=... --prefix DIR` proves the link.
- Connections open in full mutex mode: the system SQLite is built with `SQLITE_THREADSAFE=2`.
