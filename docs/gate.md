# Gate and restart builds

The `zig build` steps below run the integration gate, build and restart the app on `main`, and stop the running
host. They need Zig 0.17.1 and git, and no shell script: they work the same on macOS, Linux and Windows. Run them
from any checkout or worktree.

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
   Desktop GUI checks and headless scripts live in `../ymir-gui`.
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
| `-Dgate_fff=LIB` | the fff library. Default: `YMIR_FFF_LIB`, else `ymir-gate/current/libfff_c.*` in the user cache folder (`zig build restart` below makes it) |
| `-Dgate_out=DIR` | the folder of `gate-SHA` (default `.ymir/local/runs` in the checkout) |
| `-Dgate_path=DIRS` | folders put first on `PATH`. Default on macOS: `/opt/homebrew/bin` when it exists, for `rg` |
| `-Dgate_jobs=N` | `-jN` of each build (default 2) |
| `-Dgate_tag` | tags REV `green/SHA` when every default step passes (local, no push) |
| `-Dgate_keep` | keeps the clone folder and prints its path |

## Restart and build

`zig build restart [-Dbuild_only] [-Drebuild] [-Drestart_out=DIR] [-Drestart_jobs=N] [-Dstate=DIR] [-- REV]`
builds REV (default `main`, falling back to `HEAD` when no `main` ref exists) with ReleaseFast (server and TUI,
no GUI build), updates `DIR/current`, and restarts the host. `zig build stop [-Dstate=DIR]` stops the running
host and connected clients cleanly. The program is `tools/gate/restart.zig`.

1. If `DIR/release-SHA` already contains `ymir-server` (plus `ymir-tui` and `ymir` on POSIX, and `-Drebuild` is
   not set), it reuses that folder without cloning or compiling.
2. Otherwise it makes a shared clone of REV in a new folder in DIR, runs `zig build --fetch` there, then builds
   `zig build install -Doptimize=ReleaseFast -p DIR/release-SHA.building -j2`, hard-links (or copies) each file
   of `bin/` beside the release folder, atomically renames `DIR/release-SHA.building` to `DIR/release-SHA`, and
   removes the clone.
3. With `-Dbuild_only`, it points `DIR/current` at `DIR/release-SHA` (an atomic symlink rename on POSIX, or folder
   copies on Windows) and exits without touching any running host.
4. Without `-Dbuild_only`, it hands off the restart to a detached child of the same binary so stopping the old host
   survives even when invoked from inside ymir:
   - stops the running host and connected clients for the state folder via `x-ymir/host/shutdown`
     (`close_clients: true`), falling back to the kernel-verified peer PID for older hosts;
   - updates `DIR/current` to `DIR/release-SHA`;
   - starts `DIR/current/ymir-server --host` detached and waits for its `ready` line;
   - relaunches an installed `ymir-gui` detached if one exists in `DIR/current/ymir-gui` or
     `DIR/gui-current/ymir-gui` (no GUI build). To rebuild and relaunch the desktop GUI against the running
     server, run `zig build restart` in `../ymir-gui`.

Default DIR: `ymir-gate` in the user cache folder, where the gate takes its fff library. `-Drestart_jobs=N` sets
`-jN` (default 2). `-Dstate=DIR` overrides `YMIR_STATE_DIR` (default `~/.ymir` on POSIX, `%LOCALAPPDATA%\ymir` on
Windows).
