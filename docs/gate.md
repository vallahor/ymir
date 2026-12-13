# Gate and local builds

The `zig build` steps below run the integration gate and build/run the local binaries in
`zig-out/bin/`. They need Zig 0.17.1 and git, and no shell script: they work the same on macOS,
Linux and Windows. Run them from any checkout or worktree.
## The gate

`zig build gate -- REV` runs the gate of the revision REV. The program is `tools/gate/gate.zig`.

1. It makes a shared clone of the repository at REV in a new folder `ymir-gate/yg.XXXXXX` in the user cache folder
   (`XDG_CACHE_HOME` or `~/.cache`, `%LOCALAPPDATA%` on Windows), outside any git repository.
2. The steps run in the clone with their own home and temporary folder inside it: `HOME` and `TMPDIR`, or
   `USERPROFILE`, `TEMP` and `TMP` on Windows. `YMIR_FFF_LIB` is set, `PATH` is passed through, and
   `ZIG_GLOBAL_CACHE_DIR` keeps the zig cache of the old home. Each step uses the zig that runs `zig build gate`.
3. It runs the steps in this order, each with its log file: `disk` (free space floor of 13 GiB
   and local `.zig-cache` cap below 976562 KiB, checked before cloning or compiling; `zig build disk`
   runs it by hand), `fetch` (`zig build --fetch`), `fmt` (`zig fmt --check --exclude zig-pkg .`),
   `test` (`zig build test --summary all`), `conformance`, and `doc_check`. Each build gets `-j2`.
   When `conformance` runs too, the `test` step also builds `conformance_server`: its ReleaseSafe
   compile uses the build slot that the long server test run leaves free.
   The port parity checks ended (user decision 2026-12-03,
   `docs/lessons/decisions/port-parity-checks-end.md`): the gate has no reference or parity step.
   Desktop GUI unit tests (`zig build gui_test`) and headless scripts (`zig build headless`) live in this
   repository.
4. With `-Dgate_tag`, a gate where every default step ran and passed makes the local tag `green/SHA`
   (the full SHA of REV) in the source repository. It does not push. A failed step, or a
   `-Dgate_steps` list without a default step, gives no tag and prints why.
5. It removes the clone folder at the end.

The output folder `OUT/gate-SHA` (SHA: the first 8 hex digits of REV) holds:

| File | Content |
|---|---|
| `summary.txt` | one line per step, `STEP exit CODE` (128 plus the number for a signal) and `DONE` at the end. The `disk` line also shows both readings (`free ... GiB`, `cache ... KiB`), and a failed `disk` step stops before cloning or compiling. A failed clone gives `clone exit CODE` and `DONE`. |
| `STEP.log` | the stdout and stderr of the step |
| `env.txt` | the zig and its version, the revision, the clone folder and the fff library (`(missing)` when it is not there) |
| `root` | the clone folder |

The step exits with 0 when every step exits with 0, else with 1. A step has no timeout: the test step takes hours.

| Option | Effect |
|---|---|
| `-Dgate_steps=fmt,doc_check` | runs only these steps (names from the list above; default: all) |
| `-Dgate_fff=LIB` | the fff library. Default: `YMIR_FFF_LIB`, else `zig-out/bin/libfff_c.*`, else `ymir-gate/current/libfff_c.*` in the user cache folder |
| `-Dgate_out=DIR` | the folder of `gate-SHA` (default `.ymir/local/runs` in the checkout) |
| `-Dgate_path=DIRS` | folders put first on `PATH`. Default on macOS: `/opt/homebrew/bin` when it exists, for `rg` |
| `-Dgate_jobs=N` | `-jN` of each build (default 2) |
| `-Dgate_tag` | tags REV `green/SHA` when every default step passes (local, no push) |
| `-Dgate_keep` | keeps the clone folder and prints its path |

## Local build and run (`zig-out/bin/`)

`zig build` installs `ymir-server`, `ymir` (POSIX TUI), `ymir-gui`, and `libfff_c.*` side by side
in `zig-out/bin/` (selected by `-Dui=none|tui|gui|both`, default `both`). This matches the shipped
layout so each binary finds its sibling `ymir-server` and `libfff_c.*` without wrapper scripts or
symlink pointers.

| Command | Effect |
|---|---|
| `zig build` | Compile and install selected targets (`-Dui=...`) into `zig-out/bin/` |
| `zig build run -- gui [ARGS]` | Install into `zig-out/bin/` and run `zig-out/bin/ymir-gui [ARGS]` |
| `zig build run -- gui server [ARGS]` | Install into `zig-out/bin/`, stop any running host, and run `zig-out/bin/ymir-gui [ARGS]` with the new `ymir-server` |
| `zig build run -- tui [ARGS]` | Install into `zig-out/bin/` and run `zig-out/bin/ymir [ARGS]` |
| `zig build run -- tui server [ARGS]` | Install into `zig-out/bin/`, stop any running host, and run `zig-out/bin/ymir [ARGS]` with the new `ymir-server` |
| `zig build run -- server [ARGS]` | Install into `zig-out/bin/` and run `zig-out/bin/ymir-server [ARGS]` |
| `zig build run_gui -- [ARGS]` | Install only `ymir-gui`, `ymir-server`, and `libfff_c.*` (skips TUI) and run `zig-out/bin/ymir-gui` |
| `zig build run_tui -- [ARGS]` | Install only `ymir`, `ymir-server`, and `libfff_c.*` (skips GUI/SDL) and run `zig-out/bin/ymir` |
Once built, run `./zig-out/bin/ymir-gui`, `./zig-out/bin/ymir`, or `./zig-out/bin/ymir-server`
directly. Unchanged targets are reused from `.zig-cache`.
