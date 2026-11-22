# First-screen acceptance: composer and slash menu

This is a **before-change measurement**, not approval of a GUI or a golden. Read [the assertion ledger](../visual_ledger.tsv) with [the independent geometry oracle](oracle.md). The reference contract is `a0301b53d:docs/design/zig-port/15a-visual-parity.md` in the reference repository. Only integration can accept a region after measuring its merged binary.

## Reproduce the inputs

Use `inputs/` unchanged. The selected session in `repo` on `feat` has one completed turn. It includes the user prompt `explain the main file`, two tool calls, rich text and two files with actual patches. `inputs/events.jsonl` uses the production event format; `inputs/snapshot.json` also supplies the sidebar, command inventory, model, disk, stats and Diff. Start with an empty editor and type `/`, without submitting. Do not add three rows directly to a mock menu. Extra built-in commands are a measured failure, not part of the input. Keep the original image intact; do not paint a missing region or mask it.

| Evidence | Where | What it establishes |
|---|---|---|
| Reference app | [reference/](reference/README.md): `scene.png`, `scene.txt`, `draw.txt` | Production input, visible text and pixels, including expanded work and both diff files. Full capture and binary hashes are in its recipe. |
| Original Zig executable per pin | [candidates/](candidates/README.md): `SHA/frame.png`, `SHA/dump.txt`, `SHA/identity.txt` | Real input in the unchanged executable. `SHA/snapshot.png` is a **different run**, not evidence of a click or keyboard action. Neither CLI path accepts the complete common input. |
| Matched replay per pin | [matched/](matched/README.md): `SHA/frame.png`, `SHA/trace.txt`, `SHA/boxes.json`, `SHA/driver.sha256` | Same inputs through that pin's production App, Clay and GUI renderer in a separately linked executable. The loader does not seed the editor or synthesize missing work or hunks. |
| Aligned crops | [comparisons/](comparisons/README.md): `reference.png`, `SHA/side-by-side.png`, `SHA/geometry.png` | Fixed window in logical coordinates. Side by side: reference on left, matched replay on right. The geometry chart marks missing control boxes. |
| Assertion run | `composer_test.zig`; [ledger](../visual_ledger.tsv) | Actual independent test against each pin. `actual` is measured, not read from a golden. The test emits every result before it fails. |

Coordinates are window-relative **logical points**. Primary frames have 1400 × 900 points at density 2 (2800 × 1800 physical pixels). Keep exact integral geometry. Allow at most 0.5 pt on edges derived from rounded text. Candidate theme: Catppuccin Mocha. The reference profile chip is intentionally absent in the candidate; `sandbox` is on here. The reference and candidate README files pin platform, font paths, grammar availability, locale, clocks and capture limits. Wall time and disk capacity could not be injected into the reference; the observable state was `now` with no toast. Matched Zig frames have a fixed clock and private inputs. Neither absence of a toast nor a blank Diff proves a successful service request.

## Thinking setting

The reference sets only the model (`reference/scene.txt:3`). Its host returns `thinkingLevel=adaptive` with `thinkingSource=default` (`a0301b53d:src/gui/app_headless_host.odin:293–309`, `api_events.odin:777–778`). `app_thinking_levels.odin:69` hides that default. The original Zig fixture instead specified `medium` without a scope. The corrected wire record is `{"key":"thinking","value":"adaptive","scope":"default"}` (`server/src/wire/protocol.zig:467–473`). The snapshot SHA-256 is now `4dfce8a25deca38bf21313fca11534ea1fb1466174bfffd1dab1cb4fede2c964`. No message, fence, patch or expected oracle value changed. The original captures and Step 1 ledger still describe the old input (`30416e4`, SHA-256 `ada96e28d0cb16ccd53b4af51dc3d9136ca078fe916fdbc2551fd7a54d48aa8b`); do not attribute them to the corrected fixture. An older client that ignores `scope` is still measured as shipped.

## Reproduce the assertion matrix

Use one disposable local clone under `$YMIR_SCRATCH`, not a live worker tree. Use a private HOME, state directory, TMPDIR and Zig caches. From the audit tree, save `git diff 460645b^ 460645b -- build.zig` as `test-build.patch` in scratch. For each pin in `candidates/`, check out the full SHA from its `identity.txt` in the disposable clone. Apply just that patch with `git apply`. To reproduce the historical Step 1 counts, copy `composer_test.zig`, `scene.zig` and `inputs/snapshot.json` from `d064efb` into the same paths under `docs/parity/visual/` in the clone. Keep all production modules at the selected SHA, including font backends. Use the dependencies from its `build.zig.zon`.

```
/Users/vallahor/.asdf/installs/zig/0.17.1/bin/zig build visual_test -Dgui -Dfilter='visual acceptance' -j1
```

Use Debug, `TZ=UTC` and `LC_ALL=C`. One line per assertion starts with `VIS` and has five tab-separated fields after it: name, expected, tolerance, actual, result. A nonzero exit **with all rows and the final failed-count assertion** is expected on a red candidate. A compile error, crash or missing final row is not a run of the oracle. Restore `build.zig` before checking out the next SHA. No target updates stored images or production code.

The four editor insets refer to its *slot*, not the entire composer card. `opening-keeps-card` uses the card in the same run immediately before typing, not the reference position. The timeline check requires a visible user message at the same box and an unchanged selection after the arrow. On these GUI pins the IME area comes from `frame.extras.caret.box` (`ui/gui/window.zig`, `text_input_at`). A `*-hit` comparison measures the resolved control box only; it does not certify an enabled action. The click sequence checks the final draft, menu and intent, then types `x`. A no-submit pass does not credit the failed insertion or prove successful focus restoration. Read `click-returns-focus` as the compound user-visible result after acceptance plus typing.

## Results at density 2

Each pin ran all 39 mapped app assertions: 13 for composer geometry, 13 for the open popup and 13 for input or displacement. Counts are assertions within this scene, not feature counts. `Pass / fail` includes the input checks. All six `visual_test` invocations exited 1 on the final failed-count check, not on a compile error, crash or fixture failure. `observations/<sha>.txt` contains the build output followed by the SHA-256 of the acceptance test executable. This is a third binary identity, distinct from the original GUI and matched scene driver. [SHA256SUMS](SHA256SUMS) covers the 56 Step 1 PNGs, including the fixed crops. The Step 2 region comparisons have separate manifests.

| Candidate | Pin | Pass / fail | Input checks passed | Card and footer |
|---|---|---:|---:|---|
| Main | `48da5c6` | 16 / 23 | 9 of 13 | Single field at y=848; no separate card or footer |
| Composer integration | `92cb75c` | 16 / 23 | 9 of 13 | Single field at y=848; no separate card or footer |
| Foundation, initial | `6d74454` | 16 / 23 | 9 of 13 | Single field at y=840; no separate card or footer |
| Foundation, updated | `07cebf8` | 16 / 23 | 9 of 13 | Single field at y=840; no separate card or footer |
| Timeline | `1921157` | 16 / 23 | 9 of 13 | Single field; only this pin expanded the work header |
| Composer bar | `7ad3d3e` | 17 / 22 | 9 of 13 | Separate card and footer. Card top 772 vs 790; footer top 836 vs 850. Editor is above footer. |

All pins show **six** rows, not three. The first three labels, descriptions and initial selection match. Down selects `/btw`; Up returns to `/compact`. Up at the first row wraps to `/grammars`, not `/plan`. The user-message box and timeline cursor do not move on the arrows, and opening the menu does not move the card. Esc keeps `/` and accepts further typing. Clicking `/btw` does not insert it or close the menu; after typing `x` the draft is `/x`, not `/btw x`. No submit was observed. **Zero visually accepted regions**: only integration can sign off a merged binary.

Gap routing for main: `ymir/yw_396fbf4489b7b561` owns the composer card, four editor insets, footer and control geometry. The attachment and mic surfaces on `7ad3d3e` are display-only; a tag is not a working button. `ymir/yw_ed1ba6d0ab6be7a9-composer` owns popup position, anchor, row sizing, extra commands, wrap and row click/accept. The ledger repeats the owner on every failed assertion, regardless of which historical pin was measured. These are repair routes, not ownership of later commits or a request to change the pins. No production fixes are included.

## Review scope

Use the candidate paths above to see which inputs were observable. `work_press=null` is not expanded work. An opened diff header is not a rendered patch. Geometry at density 1 in `matched/SHA/1x/` is a separate observation, not a scaled screenshot or a pass of the density-2 assertions. Narrow and accessibility-scale predictions in the oracle have not been accepted. The composer and slash results do not cover other regions. For the next pass, see the [six region oracles and pinned replay matrix](regions/README.md) and the [aligned region comparisons](comparisons/regions/README.md).
