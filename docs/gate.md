# Gate and preview builds

Two `zig build` steps run the integration gate and make a preview build. They need Zig 0.17.1 and git, and no
script: they work the same on macOS, Linux and Windows. Run them from a checkout.

## The gate

`zig build gate -- REV` runs the gate of the revision REV. The program is `tools/gate/gate.zig`.

1. It makes a shared clone of the repository at REV in a new folder `ymir-gate/yg.XXXXXX` in the user cache folder
   (`XDG_CACHE_HOME` or `~/.cache`, `%LOCALAPPDATA%` on Windows), outside any git repository.
2. The steps run in the clone with their own home and temporary folder inside it: `HOME` and `TMPDIR`, or
   `USERPROFILE`, `TEMP` and `TMP` on Windows. `YMIR_FFF_LIB` is set, `PATH` is passed through, and
   `ZIG_GLOBAL_CACHE_DIR` keeps the zig cache of the old home. Each step uses the zig that runs `zig build gate`.
3. It runs the steps in this order, each with its log file: `fetch` (`zig build --fetch`), `fmt`
   (`zig fmt --check --exclude zig-pkg .`), `test` (`zig build test -Dgui --summary all`),
   `conformance`, `doc_check` and `headless`
   (`zig build headless -Dgui -Doptimize=ReleaseSafe -Dheadless_jobs=N`). Each build gets `-j2`.
   Run `zig build headless -Dgui -Doptimize=ReleaseSafe` for a full local headless run.
   When `conformance` runs too, the `test` step also builds `conformance_server`: its ReleaseSafe
   compile uses the build slot that the long server test run leaves free.
   The port parity checks ended (user decision 2026-12-03,
   `docs/lessons/decisions/port-parity-checks-end.md`): the gate has no reference or parity step.
4. The headless step runs N scripts at a time (`-Dgate_case_jobs`, default twice `-Dgate_jobs`). Each
   script has its own root, home and fake provider; its lines wait in a buffer and print in script
   order, so the log is the same as one script at a time. The scripts in `SERIAL`
   (`tools/gate/headless_check.zig`, each with its reason) run alone. The check prints each script's
   time, the sum/wall/parallel ratio and the 10 slowest scripts, writes every script's time to
   `headless-times.txt` in the gate run folder (`-Dheadless_times=FILE`), fails any script over its
   per-mode budget (30 s in ReleaseSafe/Fast/Small, 240 s in Debug, with both numbers) or whose GUI
   stderr reports a `SafeAllocator` leak, and lists any
   `ui/gui/testdata/headless/SKIP` line older than 14 days (each line has `NAME: YYYY-MM-DD CLASS: reason`).
5. With `-Dgate_tag`, a gate where every default step ran and passed makes the local tag `green/SHA`
   (the full SHA of REV) in the source repository. It does not push. A failed step, or a
   `-Dgate_steps` list without a default step, gives no tag and prints why.
6. It removes the clone folder at the end.

The output folder `OUT/gate-SHA` (SHA: the first 8 hex digits of REV) holds:

| File | Content |
|---|---|
| `summary.txt` | one line per step, `STEP exit CODE` (128 plus the number for a signal) and `DONE` at the end. A failed clone gives `clone exit CODE` and `DONE`. |
| `STEP.log` | the stdout and stderr of the step |
| `headless-times.txt` | per-script headless times (`script`, `ms`, `status`), sorted slowest-first, with sum, wall time and parallel ratio |
| `env.txt` | the zig and its version, the revision, the clone folder and the fff library (`(missing)` when it is not there) |
| `root` | the clone folder |

The step exits with 0 when every step exits with 0, else with 1. A step has no timeout: the test step takes hours.

| Option | Effect |
|---|---|
| `-Dgate_steps=fmt,doc_check` | runs only these steps (names from the list above; default: all) |
| `-Dgate_fff=LIB` | the fff library. Default: `YMIR_FFF_LIB`, else `ymir-gate/current/libfff_c.*` in the user cache folder (the preview build below makes it) |
| `-Dgate_out=DIR` | the folder of `gate-SHA` (default `.ymir/local/runs` in the checkout) |
| `-Dgate_path=DIRS` | folders put first on `PATH`. Default on macOS: `/opt/homebrew/bin` when it exists, for `rg` |
| `-Dgate_jobs=N` | `-jN` of each build (default 2) |
| `-Dgate_case_jobs=N` | the headless scripts at a time (default: twice `-Dgate_jobs`) |
| `-Dgate_tag` | tags REV `green/SHA` when every default step passes (local, no push) |
| `-Dgate_keep` | keeps the clone folder and prints its path |

## The preview build

`zig build preview [-Dpreview_out=DIR] [-Dpreview_restart] [-- REV]` builds REV (default `HEAD`) with ReleaseFast
and the GUI, for a test of the app before a release. The program is `tools/gate/preview.zig`.

1. It makes a shared clone of REV in a new folder in DIR, runs `zig build --fetch` there, then
   `zig build install gui -Doptimize=ReleaseFast -Dgui -p DIR/release-SHA -j2`.
2. Each file of `DIR/release-SHA/bin` (`ymir`, `ymir-server`, the other binaries and the fff library of the release
   package) gets a hard link in `DIR/release-SHA`, or a copy when the file system has no hard links.
3. `DIR/current` names `DIR/release-SHA`: a symbolic link that one rename replaces, or on Windows a folder with
   copies of the files.
4. On POSIX, it atomically writes an executable `DIR/restart.command` pointing at `DIR/current`, so restarts use
   one permanent launcher without manual edits. With `-Dpreview_restart` on macOS, it opens `DIR/restart.command`
   in Terminal after updating `DIR/current`.
5. It removes the clone.

Default DIR: `ymir-gate` in the user cache folder, where the gate takes its fff library. `-Dpreview_jobs=N` sets
`-jN` (default 2).
