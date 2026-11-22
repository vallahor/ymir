# Composer and slash menu comparisons

Start with the [reference crop](reference.png) or the [full reference frame](../reference/scene.png). In each side-by-side PNG the reference is on the **left** and the matched candidate is on the **right**. Open at native resolution to inspect edges and glyphs. The plots compare layout; they are not pixel subtractions or parity verdicts.

| GUI revision | Side by side | Bounds | Candidate crop | Unmodified executable crops |
|---|---|---|---|---|
| `48da5c6` | [Reference / matched](48da5c6/side-by-side.png) | [Geometry](48da5c6/geometry.png) · [boxes](../matched/48da5c6/boxes.json) | [Matched](48da5c6/matched.png) | [Replay](48da5c6/executable.png) · [static](48da5c6/static.png) |
| `6d74454` | [Reference / matched](6d74454/side-by-side.png) | [Geometry](6d74454/geometry.png) · [boxes](../matched/6d74454/boxes.json) | [Matched](6d74454/matched.png) | [Replay](6d74454/executable.png) · [static](6d74454/static.png) |
| `07cebf8` | [Reference / matched](07cebf8/side-by-side.png) | [Geometry](07cebf8/geometry.png) · [boxes](../matched/07cebf8/boxes.json) | [Matched](07cebf8/matched.png) | [Replay](07cebf8/executable.png) · [static](07cebf8/static.png) |
| `92cb75c` | [Reference / matched](92cb75c/side-by-side.png) | [Geometry](92cb75c/geometry.png) · [boxes](../matched/92cb75c/boxes.json) | [Matched](92cb75c/matched.png) | [Replay](92cb75c/executable.png) · [static](92cb75c/static.png) |
| `7ad3d3e` | [Reference / matched](7ad3d3e/side-by-side.png) | [Geometry](7ad3d3e/geometry.png) · [boxes](../matched/7ad3d3e/boxes.json) | [Matched](7ad3d3e/matched.png) | [Replay](7ad3d3e/executable.png) · [static](7ad3d3e/static.png) |
| `1921157` | [Reference / matched](1921157/side-by-side.png) | [Geometry](1921157/geometry.png) · [boxes](../matched/1921157/boxes.json) | [Matched](1921157/matched.png) | [Replay](1921157/executable.png) · [static](1921157/static.png) |

The **matched** driver loads the shared scene and sends input to production app widgets. The **replay** and **static** columns show separate runs of the original executable. Static is a snapshot diagnostic, not the typed-slash state. No image combines those runs. See [matched capture notes](../matched/README.md), [executable limitations and identities](../candidates/README.md), and the [reference recipe and hashes](../reference/README.md).

The matched inputs are pinned at `9d070f3`; the original executable inputs are pinned at `03d1450`. Only `7ad3d3e` resolves a `prompt_card`: its top is at 772 pt, 18 pt above the oracle, and its footer is at 836 pt, 14 pt above the oracle. For `6d74454` and `07cebf8`, both the matched crops and the original replay crops have identical hashes across revisions. This applies to this crop and state only.

## Window and geometry

Every source is a 1400 × 900 pt frame at density 2. Every crop copies the same half-open rectangle: **x = [230, 900), y = [600, 900) pt**. This is x = [460, 1800), y = [1200, 1800) in the 2800 × 1800 readback. Each crop is 1340 × 600 px. The tool copies RGB samples at their original coordinates and joins the crops without scaling, interpolation, masks, or alignment to a candidate edge.

The charts share those axes with y increasing downward. Solid cyan = expected bounds; dashed orange = resolved bounds from **that revision's** density-2 `matched/<sha>/boxes.json`. `ABSENT` means the tag has no resolved bound in the dump. In particular a plain `prompt` can be present without a `prompt_card`; a status line is not a footer. A rectangle marks a layout or hit boundary, not a glyph silhouette. The table gives logical x, y, width, height; the strokes round each edge separately to the closest physical pixel. No tolerance is applied to shift the plotted bounds.

Expected rects use the [source oracle](../oracle.md), pinned at `758e43d`. The original reference capture is `85cf67b:docs/parity/visual/reference/scene.png`, from the reference app at `a0301b53d`, not a previous diagnostic. The first label in [draw.txt](../reference/draw.txt) is at x = 293 pt, 12 pt inside the popup: x ≈ 281 pt. The slash's 4 pt advance at x = 277 corroborates this. Use drawn label positions instead of treating rounded ink widths as advances. The model starts at 309; the following chip's label starts at 452, so the model ends at 452 − 8 = 444. The access label starts at 670 and the chip ends at 772; its left edge is 670 − 8 = 662. These give M ≈ 135 and K ≈ 110. Values from the rounded draw dump have ±0.5 pt precision. The original Balanced chip is visible in the reference crop, but the approved target excludes it. No candidate measurements set expected values.

## Reproduce

With the three capture folders present, run from the repository root, after the candidate builders finish. This compiles only the image helper and the repository PNG module. It does not build or start either GUI. The helper rejects any reference other than the pinned PNG and writes only to this comparison directory.

```sh
S="${YMIR_SCRATCH:?}/compare"
mkdir -p "$S/home" "$S/state" "$S/temp"
export HOME="$S/home" YMIR_STATE_DIR="$S/state" TMPDIR="$S/temp"
export ZIG_GLOBAL_CACHE_DIR="$S/global" ZIG_LOCAL_CACHE_DIR="$S/local"
V=docs/parity/visual
/Users/vallahor/.asdf/installs/zig/0.17.1/bin/zig run -j1 -fllvm -OReleaseSafe \
    --dep png -Mroot="$V/comparisons/generate.zig" -Mpng=ui/gui/png.zig \
    -- "$V/reference/scene.png" "$V/matched" "$V/candidates"
```

[SHA256SUMS](SHA256SUMS) covers the six revision sets above. Paths are relative to this folder.

For a new matched capture, replace `"$V/candidates"` in the command with `--matched-only "$SHA"`.
The helper reads `"$V/matched/$SHA/frame.png"` and creates `$SHA/side-by-side.png` and its checksum.
It refuses to replace an existing revision directory. It does not write a reference image.
