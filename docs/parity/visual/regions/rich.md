# Rich reply — frozen expanded-work scene

Expected geometry is independent of the candidate. Input: `d064efb:docs/parity/visual/inputs/snapshot.json`, item `a2`. Reference: same commit, `docs/parity/visual/reference/{scene.png,draw.txt,scene.txt,README.md}`, Odin `a0301b53d`. The last file pins the fonts, grammar and replay. Run on `92cb75c`, `817ede2`, `975bd5f`, `07cebf8`. Rects are logical points at 1400 × 900 and density 2. `draw.txt` reports rounded run slots, not glyph ink or a widget tree. Compare the four dump fields to resolved text commands within 0.5 pt (one physical pixel). Compare roles and action outcomes exactly. Use actual rendered captions in the timeline so Diff tokens cannot satisfy reply checks. Trim only surrounding spaces to identify a run; compare its untrimmed layout box.

| Assertions (`rich.` prefix) | Independent expectation / evidence |
|---|---|
| `heading`, `paragraph`, `one` run/face; `heading-after` | draw lines 97,106,109: H2 Summary at (284,274), height 28; UI paragraph starts at (284,312), 10 pt after heading slot, `one` in Bold. |
| `file-label`, `file-chip` | lines 107,111–112: UI basename starts x=362, file glyph at x=342 with width 16. Require a rounded surface around the inline label with space for the leading glyph, not just plain code containing a path. This check does not prove the icon silhouette. |
| `bullet-1/2`, `bullet-code`, `bullet-tail`, `bullet-body` run/face | lines 113–117: bullet x=288, y=344 then 369; second body x=308. Inline Mono `main` x=313 (5 pt inside chip), then UI continuation x=350. Short fixture fixes indent and pitch, not wrap of a long bullet. |
| `fence-surface`, `language`, `keyword`, `call-1/2`, `literal-1/2`, `end` | lines 118–137: Small language, Mono lines, distinct function/keyword/string spans. Fence crosses x=284..832 at y=414 and y=400.5..518.5 at x=700 in the density-2 raster. `src/gui/app_markdown.odin:31–33,495–510,563–568,624ff`: radius 8, 14 pt horizontal inset, 28 pt header, bottom 12. Check a rounded fill enclosing the label and its resolved extent; compare sampled code runs including both strings and final brace. Do not require Classic RGB in Mocha. Syntax-role mapping is semantic, not an assertion that a grammar was loaded merely because code is colored. |
| `table-key/value`, `table-main/proc`, `table-border`, `row-rule`, `column-rule` | lines 138–141: x=296/360 for both rows, y=534/568, Bold then UI. `app_markdown.odin:685–703,748–775`: 12 horizontal and 6 vertical inset per cell, content widths, 6 radius, 1 pt rules. Reference raster at y=545: x=284..404 with internal rule at 348.5. Table y≈528.5..596. Require outline around all cells and resolved horizontal/vertical separators, not pipes in a plain text line. |
| `copy-body`, `wrap-changes-state` | `app_markdown.odin:1037–1066,1088–1097`, `src/md/md.odin:72–91`. Move pointer over real code block; click its Copy, compare isolated driver clipboard (both tabs, no fences or final newline). Click Wrap, move off the button but stay on the block and check its selected fill changes. These short lines fit both states; no height change expected. Long-code wrapping needs a separate scene. |
| `link-opens-changed-file` | `app_markdown.odin:1001–1014,1128–1138`: changed file opens in Diff. Both files begin open, so first click `src/main.odin`'s diff header to close it. Then click the path on the actual paragraph line, not the work row or diff header. Require a closed → open transition for that file. If either hit is unavailable there is no interaction credit. No external URL launch. |

The reporter keeps layout and interaction assertions separate. A missing heading does not suppress fence, table or link checks. Missing grouped spans or physical separators are reported even if the same characters exist inside raw markdown. No candidate binary, interaction result, resolved-font proof, pixel comparison, independent no-grammar replay or long/localized fixture was produced here. Those require the integration run; these checks are not visual acceptance by themselves.

## Paint audit

Use page paint commands around the actual timeline runs. A missing required fill or outline reports missing; an alpha-zero command does not paint. A square fill reports radius 0, not “missing”. Radius and outline-width expectations below are source constants in logical points, tolerance **0**; the 0.5 pt dump tolerance applies only to measured positions. For outlined targets require coincident fill/outline bounds and 1 pt on **all four** sides. For borderless targets require a real fill before crediting the absence of an outline. This is command evidence, not a silhouette or color comparison.

| Target / assertion prefix | Fill radius | Outline | Placement and source at `a0301b53d` |
|---|---:|---|---|
| `rich.file-chip` | 4 | 4 radius | `src/gui/app_markdown.odin:809–810,871–886,914–916,987`: basename in paragraph, code surface, border; 6+16+4 leading space and 6 trailing. Draw 106–112. |
| `rich.inline-code` | 4 | absent | Same source lines 818,871–876,987: `main` beside “prints two lines” in bullet 1, text tint at alpha 26, inset vertically 2. Not the identically named table cell or fence token. Draw 113–115. |
| `rich.fence` | 8 | absent | Lines 495–510,563–568,987: one code surface behind header **and** last `}`; do not substitute a language badge or one filled line. Draw 118–137. |
| `rich.table` | 6 | 6 radius | Lines 692–703,748–775,987: panel fill and border around both rows, not two header cell fills. Match opposite cells; check internal rules separately. Draw 138–141. |

`app_markdown_test.odin:131–158,178–188` checks drawn table content under its clip; lines 261–268 test chip margins against punctuation. Neither test measures these radii. Worker chips share the 4 pt base radius but acquire a border (lines 877–880); no worker chip exists in this reply. The worker state and hover/pressed tints are **unexercised**, not failures or radius passes.

## Step 2 results (before the paint audit)

| Production pin / receipt | Pass | Fail | Blocked interaction | Outside this scene |
|---|---:|---:|---:|---:|
| [`92cb75c`](../observations/regions/92cb75c.txt) | 19 | 34 | 0 | 1 |
| [`817ede2`](../observations/regions/817ede2.txt) | 24 | 29 | 0 | 1 |
| [`975bd5f`](../observations/regions/975bd5f.txt) | 19 | 34 | 0 | 1 |
| [`07cebf8`](../observations/regions/07cebf8.txt) | 19 | 34 | 0 | 1 |
| [`9ccb58b`](../observations/regions/9ccb58b.txt) | 24 | 29 | 0 | 1 |

At `9ccb58b` the keyword, both function calls and both string roles passed. The heading-to-paragraph gap was 16 pt rather than 10 pt. The table rules, Copy, Wrap and changed-file link checks failed. Server spans alone do not establish rich reply parity.
