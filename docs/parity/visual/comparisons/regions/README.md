# Six-region comparison index

Each pair places **reference left, matched candidate right**. Open at 100% to inspect the native pixels. Each plot uses the same coordinate window as its pair. Click the region name for the reference crop. Each pin directory also contains `crop.png` (matched), `replay.png` (unmodified executable, typed-input replay) and `static.png` (separate snapshot diagnostic). Do not read either diagnostic as the matched frame.

| Region | Window x, y, w, h (pt) | Main `92cb75c` | Timeline `817ede2` | Diff `975bd5f` | Foundation `07cebf8` |
|---|---|---|---|---|---|
| [Main tabs](tabs/reference.png) | `258, 30, 600, 36` | [Pair](tabs/92cb75c/pair.png) · [plot](tabs/92cb75c/geometry.png) | [Pair](tabs/817ede2/pair.png) · [plot](tabs/817ede2/geometry.png) | [Pair](tabs/975bd5f/pair.png) · [plot](tabs/975bd5f/geometry.png) | [Pair](tabs/07cebf8/pair.png) · [plot](tabs/07cebf8/geometry.png) |
| [User bubble and introduction](bubble/reference.png) | `258, 30, 600, 150` | [Pair](bubble/92cb75c/pair.png) · [plot](bubble/92cb75c/geometry.png) | [Pair](bubble/817ede2/pair.png) · [plot](bubble/817ede2/geometry.png) | [Pair](bubble/975bd5f/pair.png) · [plot](bubble/975bd5f/geometry.png) | [Pair](bubble/07cebf8/pair.png) · [plot](bubble/07cebf8/geometry.png) |
| [Expanded work](work/reference.png) | `258, 86, 600, 186` | [Pair](work/92cb75c/pair.png) · [plot](work/92cb75c/geometry.png) | [Pair](work/817ede2/pair.png) · [plot](work/817ede2/geometry.png) | [Pair](work/975bd5f/pair.png) · [plot](work/975bd5f/geometry.png) | [Pair](work/07cebf8/pair.png) · [plot](work/07cebf8/geometry.png) |
| [Rich reply](reply/reference.png) | `258, 145, 600, 500` | [Pair](reply/92cb75c/pair.png) · [plot](reply/92cb75c/geometry.png) | [Pair](reply/817ede2/pair.png) · [plot](reply/817ede2/geometry.png) | [Pair](reply/975bd5f/pair.png) · [plot](reply/975bd5f/geometry.png) | [Pair](reply/07cebf8/pair.png) · [plot](reply/07cebf8/geometry.png) |
| [Sidebar](sidebar/reference.png) | `0, 30, 260, 870` | [Pair](sidebar/92cb75c/pair.png) · [plot](sidebar/92cb75c/geometry.png) | [Pair](sidebar/817ede2/pair.png) · [plot](sidebar/817ede2/geometry.png) | [Pair](sidebar/975bd5f/pair.png) · [plot](sidebar/975bd5f/geometry.png) | [Pair](sidebar/07cebf8/pair.png) · [plot](sidebar/07cebf8/geometry.png) |
| [Expanded Diff](diff/reference.png) | `856, 30, 544, 450` | [Pair](diff/92cb75c/pair.png) · [plot](diff/92cb75c/geometry.png) | [Pair](diff/817ede2/pair.png) · [plot](diff/817ede2/geometry.png) | [Pair](diff/975bd5f/pair.png) · [plot](diff/975bd5f/geometry.png) | [Pair](diff/07cebf8/pair.png) · [plot](diff/07cebf8/geometry.png) |

All full frames are 1400 × 900 pt at density 2. Each half-open window is fixed across all four pins and the reference. The helper copies each RGB sample from its original position, without interpolation or recentering. The windows intentionally overlap where the same content moved between revisions. For example the user turn starts at y = 32 on main, the same y as the target tab strip. The sidebar crop includes the bottom gear.

## Reading the plots

Solid cyan bounds come directly from individual label/icon entries in the reference `draw.txt`. Dashed orange bounds come from the corresponding region of that pin's matched `trace.txt`. The numbers under the plot are **one-based source line numbers**, not scores. The TSVs retain the verbatim entries, including coordinates, role, text/icon and color. The axes use absolute logical points; strokes round each edge to the nearest physical pixel. The reference text dump itself rounds to integer points.

**NO BOUND** means no corresponding *separate draw command* for that landmark on that side. It does not by itself prove that nothing was painted. A reference label does not supply the surrounding tab, bubble, chip, fence, or table box. The bubble and tab surfaces shown on the candidate side are explicit `rectangle` commands. The approved center `+` has no reference bound; the right pane's `+` is not its proxy. On pins that print a complete code line or a pipe-delimited table line, the plot does not split that line into invented tokens or cells. `READ LABEL` and `LIST LABEL` compare the child verb positions; a flat lowercase tool name does not count as an expanded group. Position of ink, hit testing, focus and visual acceptance are not established by a draw run.

**What distinguishes the pins here:** `817ede2` has a tagged bubble, a `Hide Work` caption and distinct `Name` and `Kind` runs. Its work caption starts at (312, 140) pt versus (312, 196) in the reference. `92cb75c` has no center `Main` run. `975bd5f` and `07cebf8` have byte-identical matched full frames and traces for this input. The Diff file sections are open but there are no rendered hunk rows on any of these four pins. The reference shows context, a removed line and added lines. See the capture notes for why the standalone patch parser in `975bd5f` does not feed the pane.

## Source records and hashes

Audit base: `d064efb03c001f1865912d5cca845ff6958faf3d`. Frozen scene: `30416e4:docs/parity/visual/inputs/`. Reference app: `a0301b53dc70712b2606e2fe7b269b9bcc62a378`; reference capture: `85cf67b:docs/parity/visual/reference/{scene.png,draw.txt}` ([frame](../../reference/scene.png), [draw entries](../../reference/draw.txt), [recipe](../../reference/README.md)).

| Pin | Exact production revision | Matched capture | Executable capture | Verbatim plot sources |
|---|---|---|---|---|
| Main | `92cb75c745d0314c46bce360676a2b0635ef3e50` | `d064efb` | `d064efb` | [92cb75c.tsv](92cb75c.tsv) |
| Timeline | `817ede208180961cadba5a44cfd9dd51ffa5e33a` | `7b11c8d` | `e7d2f91` | [817ede2.tsv](817ede2.tsv) |
| Diff | `975bd5fa261e37188ea1874c744cc95e3c1634ec` | `7b11c8d` | `e7d2f91` | [975bd5f.tsv](975bd5f.tsv) |
| Foundation | `07cebf8c2f47b2635cb24670e8715a0d4ca4f2b8` | `d064efb` | `d064efb` | [07cebf8.tsv](07cebf8.tsv) |

Paths at each capture commit, from `docs/parity/visual/`: `matched/<pin>/{frame.png,trace.txt}`, `candidates/<pin>/{frame.png,snapshot.png}`. See the [matched](../../matched/README.md) and [executable](../../candidates/README.md) recipes. [anchors.json](anchors.json) pins all 18 source files by SHA-256: `frame_hash` and `trace_hash` refer to matched inputs, `replay_hash` and `static_hash` to executable inputs. Each region maps reference lines to actual trace lines in table pin order; zero means no bound. [SHA256SUMS](SHA256SUMS) covers the 126 derived PNGs and the four TSVs, with paths relative to this index.

## Regenerate

From the repository root containing the capture commits, use only the artifact helper:

```sh
S="${YMIR_SCRATCH:?}/region-helper"
mkdir -p "$S/home" "$S/tmp" "$S/state"
export HOME="$S/home" TMPDIR="$S/tmp" YMIR_STATE_DIR="$S/state" XDG_STATE_HOME="$S/state"
export ZIG_LOCAL_CACHE_DIR="$S/local" ZIG_GLOBAL_CACHE_DIR="$S/global"
/Users/vallahor/.asdf/installs/zig/0.17.1/bin/zig run -j1 -fllvm -OReleaseSafe \
    --dep png -Mroot=docs/parity/visual/comparisons/regions.zig -Mpng=ui/gui/png.zig
```

To inspect inputs across worktrees, append `-- MATCHED_ROOT CANDIDATES_ROOT` for the two new pins only. The helper checks each source hash before use. It does not build a GUI, change the fixtures, or alter the [composer and slash comparisons](../README.md).
