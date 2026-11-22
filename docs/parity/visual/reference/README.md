# Reference: expanded work and slash menu

`scene.png` is a full readback of the reference app, not a resized chat image. `draw.txt` is its `dump-color`: x, y, width and height in logical points, font role, text and RGB. The draw list can include runs behind an overlay. It is not a box tree or proof that all its text was unobscured.

## Replay

Reference: `a0301b53dc70712b2606e2fe7b269b9bcc62a378`. Canonical inputs: `30416e4e00374055db91a81e6137f99183b2b4fd:docs/parity/visual/inputs`. The message content derives from `6d74454:ui/gui/testdata/06-slash-menu.json` with the corrected two `println` calls. `scene.txt` translates the events into the reference headless command language; the reference tool name for a directory listing is `ls`, not `list`. The original 06 capture used `--serve` / `--ctl`; `--headless` runs those same input and readback commands in order. No network agent or live session is required.

Start from a private scratch directory `S`. Set `REF` to the read-only reference source, `A` to this artifact directory and `I` to the canonical inputs. Use a fresh HOME, repo and state **on each replay**. Keep paths short enough for local sockets. On this host the build needed the prepared native inputs beside the pinned source. One offline build, with no worktree registered in `REF`:

```
set -eu
umask 077
mkdir -p "$S/ref" "$S/home" "$S/tmp" "$S/s" "$S/shots" "$S/repo"
export HOME="$S/home" TMPDIR="$S/tmp" LC_ALL=C TZ=UTC
git -C "$S/ref" init -q
git -C "$S/ref" fetch --depth=1 "$REF" a0301b53dc70712b2606e2fe7b269b9bcc62a378
git -C "$S/ref" checkout -q --detach FETCH_HEAD
cd "$S/ref"
for f in src/plugin_host/libplugin_lua.a src/vendor/grammars/libgrammars.a \
    src/vendor/lua/liblua5.4.a src/vendor/lua/libymir-lua.a src/vendor/lua/libymir-lua.a.inputs \
    src/vendor/tree_sitter/libtree-sitter.a src/vendor/wasmtime/lib/libwasmtime.a build/libfff_c.dylib; do
    mkdir -p "$(dirname "$f")"; cp "$REF/$f" "$f"
done
env -i PATH="$PATH" HOME="$HOME" TMPDIR="$TMPDIR" LC_ALL=C TZ=UTC \
    YMIR_TL_RING_PATH="$S/ring" ./build.sh --opt=none -- -thread-count:1
```

Use a real two-commit Git repo, not a list of diff filenames. The Changes source defaults to the branch diff and both files default to expanded.

```
cd "$S/repo"
cp -R "$I/base/." .
export GIT_AUTHOR_DATE=2025-10-29T00:00:00Z GIT_COMMITTER_DATE=2025-10-29T00:00:00Z
git init -b main -q
git add .; git -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm base
git switch -qc feat
git apply "$I/changes.patch"
git add .; git -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm change
cd "$S/ref"
env -i PATH="$PATH" HOME="$HOME" TMPDIR="$TMPDIR" LC_ALL=C TZ=UTC \
    YMIR_STATE_DIR="$S/s" YMIR_HEADLESS_SHOT_ROOT="$S/shots" \
    ./build/ymir --headless "$A/scene.txt" --new "$S/repo" > "$S/stdout"
# The prompt acknowledgement is not part of the draw list.
grep -E '^ *[0-9]+ +[0-9]+ ' "$S/stdout" > "$S/draw.txt"
sips -g pixelWidth -g pixelHeight "$S/shots/scene.png"
```

## What this frame fixes

- macOS 26.6.2 (25G83), arm64. Odin `dev-2026-11:bb22f7e42`, dev/debug, `-o:none`, one compiler thread. The build embeds a random app/server link identity; rebuilding need not reproduce the executable hash.
- 1400 × 900 points, density 2, no crop or resampling. Default headless offscreen SDL renderer (prefers GPU/MSL, permits software fallback; actual driver not printed). Reference defaults: Classic UI and code themes, 100% scale/contrast, UI 14 pt, code 13 pt. Do not prescribe the reference palette or Balanced chip to the candidate.
- Default faces from `src/paint/painter.odin`: SF Pro (`SFNS.ttf`, 400/500/590), SF Mono (`SFNSMono.ttf`, 400), Menlo symbol fallback, packaged Lucide/Octicons and file icon fonts. The dump identifies roles, not a trace of individual fallback glyphs. Grammar: tree-sitter-odin `d2ca8efb4487e156a60d5bd6db2598b872629403` per `src/vendor/grammars/grammars.txt`. The dump records colored code runs in the fence and diff.
- One completed session. Timeline, sidebar and diff fit without scrolling; no wheel input. The app scrolls the turn into view. `settle` after expanding work and after typing `/`. Default headless reduce-motion is false; the script does not submit `/`. Row-fill checks distinguish the first suggestion from the other two. No history rail or Git panel opened.
- Fixed Git dates, message timestamps, locale, timezone and fake model. The headless adapter creates a fresh session at run time; its sidebar age is `now`. Wall clock, caret phase and generated session IDs were **not** injected. The sidebar samples wall time (`src/gui/app_sidebar.odin:1137–1138`); `advance` moves the app tick clock, not this time. Headless mode disables the disk probe before reading free bytes (`src/gui/app_disk.odin:171–179`), so the reference neither sampled nor injected 64 GiB. No low-disk toast or setup prompt appears in the captured draw list. Do not use those environmental values, or a whole-image hash across machines, as parity assertions. This is a reference capture, not a candidate comparison.

## SHA-256 at capture

```
26a8eac3ccafa3d8442b3c3979ccbea673e20a7c5fc19b31c6ee9aef57d689a7  scene.png
8868217841c236462fb06f9ae1090d414720c06a1b7935e8aa8c81df9e63751d  draw.txt
66faa00522ce668cc823aaa8b5e3597c2e835e68814cb99f8a34f34f1c7b8ec9  scene.txt
53b289454e7741509ce98e36e947119e539acf4da73b8776ebaa5538af0ed308  build/ymir
c839d528d5a55ac027d08c8fd80dd9fed427baba37c0cc3ce6543b83732384e6  build/ymir-server
becb187804618c120d19fd455f06faa7ba4a84de0d4be915b9ff8f8b70e6b351  assets/icons/files.ttf
77fbca808629a9046b3531b08e648db4e1e27ad9922ba11ca1e6542e6ac77605  assets/icons/lucide.ttf
2bfd40dc72e6759e248f82a52a40d551338979fffc9b5c070e685b4b7ad19e66  /System/Library/Fonts/SFNS.ttf
55caaed55254a28ac793847e8976be16c5ba7cbad1ec2ee2d5d86d4e6b3fa0c1  /System/Library/Fonts/SFNSMono.ttf
dc256e0b39c2a6fec947129d421fef41b8b429f58f9b6e5d1b148c87f775c1f6  /System/Library/Fonts/Menlo.ttc
bd792ce5c2ad10cd0f850252783f4617e861f9757d51ce0622f9e0460afa106e  src/vendor/grammars/libgrammars.a
921f32b2ce3dedd8c7e9dd4e4f7df819b6b814728d79bf96c36c8e1a85822b52  src/vendor/tree_sitter/libtree-sitter.a
```
