# Candidate capture record

`frame.png` is the result of replaying user input. `dump.txt` is stdout from `dump-color` immediately before `shot` in that run. `snapshot.png` is a **separate diagnostic**, not another view of the replayed state. `static.txt` is the snapshot command's stdout. Never splice the two images: neither path supplies the full reference scene. The first line in `identity.txt` is the exact source revision. The second line identifies the actual executable by SHA-256. `build.txt` records the successful compilation for that revision.

## Step 2: four pinned executables

Audit base: `d064efb`. Use `92cb75c` (main), `817ede2` (timeline), `975bd5f` (Diff), and `07cebf8` (foundation). The main and foundation captures are unchanged from step 1. To reproduce the two new builds, run the build loop below with `817ede2 975bd5f` and use the same frozen inputs and capture commands. `817ede2/slash.txt` opens Show Work, clicks the prompt at (450, 848) logical points to restore focus, then types `/`. The recorded frame shows Hide Work, Read and Listed. `975bd5f` has separate read/list rows, no Work disclosure, and uses the unmodified input `slash.txt` with initial composer focus. Both replay dumps show the prompt slash and `settings` as the first suggestion. Neither snapshot is a replay.

## Build

macOS 26.6.2 (25G83), Darwin 25.6.0, arm64. Native Zig 0.17.1. Use an empty scratch directory `R`, not a running app's directory. From a repository containing the commits:

```sh
mkdir -p "$R/h" "$R/bin"
export HOME="$R/h" ZIG_GLOBAL_CACHE_DIR="$R/g"
ZIG=/Users/vallahor/.asdf/installs/zig/0.17.1/bin/zig
git clone --local --no-checkout . "$R/src"
cd "$R/src"
cp -cR /Users/vallahor/projects/ymir/zig-pkg .
for s in 48da5c6 92cb75c 6d74454 1921157 7ad3d3e 07cebf8; do
  git checkout --detach "$s" || exit 1
  "$ZIG" build gui -Dgui -j1 --summary new >"$R/$s.build" 2>&1 || exit 1
  cp zig-out/bin/ymir "$R/bin/$s" || exit 1
  shasum -a 256 "$R/bin/$s"
done
```

The package copy seeds source dependencies, not a binary cache. If the package source directory is absent, let Zig fetch the dependencies in the scratch checkout. All six GUI executables were built in Debug, with one builder, one checkout and its own caches. No optimization override, tests or gate. The original build definitions set fast mode for some C libraries (e.g. Clay and stb_truetype); see the first build receipt. No build definitions changed. Hashes identify these builds, not a promise that builds with different debug paths or SDKs have identical bytes.

## Inputs and invocation

Read `docs/parity/visual/inputs` at `30416e4e00374055db91a81e6137f99183b2b4fd` into `I` in scratch; retain the files unchanged. Copy `I/base/.` to a new `R/repo/`. In that folder run `git init -b main`, add the files and commit `Base` as `Fixture <fixture@example.invalid>`, with both Git dates `2026-01-01T00:00:00Z` (base `17e1bd37d7d2cf040e1f26345050c3f21e7bc022`). Run `git switch -c feat` and `git apply "$I/changes.patch"`. The resulting fixture has modified `src/main.odin` and untracked `notes.txt`. No live worktree, host or provider participates.

For each short SHA `s`, in order, create `R/run/$s/{h,s,tmp}` and change directory to `R/run/$s`. Use `I/slash.txt` for `A`, except use the recorded `1921157/slash.txt` for that candidate. Run:

```sh
run() {
  env -i PATH=/usr/bin:/bin LC_ALL=C TZ=UTC HOME="$PWD/h" \
    YMIR_STATE_DIR="$PWD/s" TMPDIR="$PWD/tmp" "$R/bin/$s" "$@"
}
run --headless "$A" --fixture "$I/events.jsonl" --session scene \
  --reduce-motion "$R/repo" >dump.txt
run --fixture "$I/snapshot.json" --capture snapshot.png \
  --size 1400x900 --scale 2 --reduce-motion >static.txt
```

Both PNGs are full, unscaled 2800 × 1800 frames at 1400 × 900 logical points and density 2. `--scale 2` on the static CLI is device density; `shot … scale` in the replay language would resample pixels, so it is not used. No user configuration, extra grammar, theme, font scale, scroll or caret overrides. Default Catppuccin Mocha; bundled Source Sans 3 (regular/semibold) and Source Code Pro (regular), with a different CoreText system-font path and dedicated icon faces in `6d74454` and `07cebf8`. The text dump reports roles, not the resolved font of each glyph. The runner's clock uses elapsed real time plus scripted advances; fixed event timestamps do not freeze it. No pixel masks or post-processing.

## What the capture paths expose

- The scripted link decodes session-specific JSONL with the production wire decoder and replays it when `--session scene` opens. The app receives ymui input and renders with the normal SDL backend on a hidden dummy window and RGBA software surface. `YMIR_HEADLESS_REAL` is absent. No socket is needed. See `ui/gui/headless_fixture.zig`, `ui/gui/headless_run.zig:1598–1723` and `ui/gui/window.zig:107–152` at `48da5c6`.
- The replay has no project inventory, diff response, grammar install, or host command list. The scratch Git changes do not populate the scripted Diff. A drawn `Changes` title does not prove either file open. The dump orders text and icons by position and reports rounded `x y width height role label #RRGGBB` in logical points. It is not a surface/clip/hitbox tree. `shot` reads the actual last RGBA frame, not those text records. See `ui/gui/headless_run.zig:226–236,1120–1203`.
- The static path instead loads project, sidebar, snapshot and diff directly. It ignores unknown fixture fields, runs frames to settle and reads the rendered surface; there is neither keyboard replay nor a text dump on this CLI. `6d74454`, `07cebf8` and `7ad3d3e` also read draft, commands and settings in this loader. The other three revisions do not. File disclosure, command availability and focus must not be inferred from the input JSON alone. See `ui/gui/main.zig:286–332,391–404` at `48da5c6` and the same functions at the other SHAs.
- For comparison, the pinned Odin implementation at `a0301b53d:src/gui/app_headless.odin` (`dump`, `shot`, `headless_shot_path`) divides physical text bounds by density, reads the SDL render target and writes a PNG. Its optional `YMIR_HEADLESS_SHOT_ROOT` confines relative shot paths to a private physical directory. The Zig runner instead writes relative to process cwd. Odin's `tools/headless_check.sh` gives each case its own HOME and shot root. These are source observations, not reference captures from this pass.
