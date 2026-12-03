# Gate and preview builds

Two `zig build` steps run the integration gate and make a preview build. They need Zig 0.17.1 and git, and no
script: they work the same on macOS, Linux and Windows. Run them from a checkout.

## The gate

`zig build gate -- REV BASE` runs the gate of the revision REV. BASE is the base of `reference_tests`. The program
is `tools/gate/gate.zig`.

1. It makes a shared clone of the repository at REV in a new folder `ymir-gate/yg.XXXXXX` in the user cache folder
   (`XDG_CACHE_HOME` or `~/.cache`, `%LOCALAPPDATA%` on Windows), outside any git repository.
2. The steps run in the clone with their own home and temporary folder inside it: `HOME` and `TMPDIR`, or
   `USERPROFILE`, `TEMP` and `TMP` on Windows. `YMIR_FFF_LIB` is set, `PATH` is passed through, and
   `ZIG_GLOBAL_CACHE_DIR` keeps the zig cache of the old home. Each step uses the zig that runs `zig build gate`.
3. It checks the SHA-256 of the reference `ymir-server` and of the `fake_provider` beside it against the pins of
   the parity recipe.
4. It runs the steps in this order, each with its log file: `fetch` (`zig build --fetch`), `fmt`
   (`zig fmt --check --exclude zig-pkg .`), `test` (`zig build test -Dgui --summary all`), `conformance`,
   `doc_check`, `reference_tests` (with BASE), `parity` (`zig build codemode_parity`) and `headless`
   (`zig build headless -Dgui`). Each build gets `-j2`. Parity runs only when both pins match.
5. It removes the clone folder at the end.

The output folder `OUT/gate-SHA` (SHA: the first 8 hex digits of REV) holds:

| File | Content |
|---|---|
| `summary.txt` | one line per step, `STEP exit CODE` (128 plus the number for a signal), `parity not run: reference missing` when a reference binary cannot be read, `parity not run: pin mismatch` when a pin differs, and `DONE` at the end. A failed clone gives `clone exit CODE` and `DONE`. |
| `STEP.log` | the stdout and stderr of the step |
| `env.txt` | the zig and its version, the revision, the clone folder, the fff library (`(missing)` when it is not there) and one `PATH: OK`, `PATH: FAILED` or `PATH: FAILED open or read` line per pin |
| `root` | the clone folder |

The step exits with 0 when every step exits with 0, else with 1. A step has no timeout: the test step takes hours.

| Option | Effect |
|---|---|
| `-Dgate_steps=fmt,doc_check` | runs only these steps (names from the list above; default: all) |
| `-Dgate_reference=BIN` | the reference `ymir-server`; `fake_provider` is beside it. Default: `.ymir/local/runs/yw_3d057929e447a8cb/ref-a0301b53d/ymir-server` in the main checkout. A relative path is under the main checkout: the parent of `git rev-parse --git-common-dir` for a lane worktree, or the checkout that `objects/info/alternates` names for a shared clone |
| `-Dgate_fff=LIB` | the fff library. Default: `YMIR_FFF_LIB`, else `ymir-gate/current/libfff_c.*` in the user cache folder (the preview build below makes it) |
| `-Dgate_out=DIR` | the folder of `gate-SHA` (default `.ymir/local/runs` in the checkout) |
| `-Dgate_path=DIRS` | folders put first on `PATH`. Default on macOS: `/opt/homebrew/bin` when it exists, for `rg` |
| `-Dgate_jobs=N` | `-jN` of each build (default 2) |
| `-Dgate_keep` | keeps the clone folder and prints its path |

## The preview build

`zig build preview -Dpreview_out=DIR` builds HEAD with ReleaseFast and the GUI, for a test of the app before a
release. The program is `tools/gate/preview.zig`.

1. It makes a shared clone of HEAD in a new folder in DIR, runs `zig build --fetch` there, then
   `zig build install gui -Doptimize=ReleaseFast -Dgui -p DIR/release-SHA -j2`.
2. Each file of `DIR/release-SHA/bin` (`ymir`, `ymir-server`, the other binaries and the fff library of the release
   package) gets a hard link in `DIR/release-SHA`, or a copy when the file system has no hard links.
3. `DIR/current` names `DIR/release-SHA`: a symbolic link that one rename replaces, or on Windows a folder with
   copies of the files.
4. It removes the clone.

Default DIR: `ymir-gate` in the user cache folder, where the gate takes its fff library. `-Dpreview_jobs=N` sets
`-jN` (default 2).
