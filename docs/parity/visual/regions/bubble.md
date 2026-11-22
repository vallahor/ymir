# User bubble — frozen scene, 1400 × 900 pt at density 2

Oracle: `d064efb:docs/parity/visual/reference/{draw.txt,scene.png,scene.txt,README.md}`; Odin `a0301b53d`. Use unchanged snapshot/events on `92cb75c`, `817ede2`, `975bd5f`, `07cebf8`. Expectations do not come from any candidate trace. All box coordinates below are logical. Check the settled production frame, not the source row or markdown parser. Restrict captions to the timeline: the sidebar and title repeat the user's words.

| Checks (`bubble.` prefix) | Evidence / derivation |
|---|---|
| `user-run`, `reply-run`, `*-face`, `*-ink` | draw.txt lines 36 and 51: UI strong `(690,88,128,22)`, then UI normal `(284,150,93,22)`. Preserve hierarchy, not RGB. Integer dump coordinates are rounded; 0.5 pt per printed field. Face here means command role, not proof of the resolved font. |
| `surface`, `radius`, `outline` | Independent scan across scene.png y=98: pane until x=678.5, outline then fill, pane resumes x=832. At x=700 outline starts y=80; pane resumes y=117.5. Surface tolerance 0.5 pt (one physical pixel). `src/gui/app_layout.odin:594–602,1090–1112`: radius 10, border 1, fit text plus padding plus 2 **physical** pixels, cap at 80% of column. `(678.5,80,153.5,37.5)` hugs the short line and ends at column right; not a full-width row with right-aligned text. Require an actual fill and outline at its bounds. |
| `text-left/right/top/bottom` | Same source: 12 + text + 12 + 1 width allowance; 8 above and below the line slot. Exact top/left; 0.5 pt on differences involving independently measured text width/height. |
| `hover-time`, `hover-copy`, `hover-keeps-next`, `copy-result` | `src/gui/app_layout.odin:649–658`, `src/gui/app_msg_actions.odin:44–96,114–118`. Leave slash menu with Esc, move pointer onto actual user text, find small HH:MM and Copy between it and next reply, click revealed control, read private driver clipboard. The next reply must keep its pre-hover rect exactly. A stable next row without a revealed control cannot establish hover parity. |

Frozen input has no long user message. Long wrap/80% cap under load, focus-within/Tab reveal, resolved face and raster comparison are separate obligations; no pass for them here. A missing `user_bubble` bounds export prevents the box-dependent checks, not the independent text/hover checks. No candidate results asserted by this document.

## Paint audit

`bubble.radius` and `bubble.outline-radius` each expect **10 pt**, tolerance 0. `bubble.outline` checks the top width (1 pt); `bubble.outline-all-sides` requires the other widths to match. Use the page rectangle and border with the `user_bubble` owner's ID and bounds; count neither a transparent command nor a zero-width outline. The tag is not itself evidence of paint. See `a0301b53d:src/gui/app_layout.odin:594–602,1090–1102`. The existing dump/raster tolerances do not loosen radius checks.

`bubble.plain-prompt-chip-paints` expects **zero** nested fills/outlines behind the plain user text, once the card fill and caption exist. This is an absence check, not a successful check of a token's radius. A token-bearing prompt would paint a separate **5 pt** rounded fill and 1 pt outline inside the text line (`src/gui/app_tokens.odin:331–354`); standalone image attachments can also have an **8 pt** chip (`app_layout.odin:583–586,1135–1148`). Neither is exercised by `explain the main file`. `src/gui/app_worker_bubble_test.odin:6–25` and `app_mention_chips_test.odin:8–28` check token construction and offsets, not this frame's paint. `testdata/headless/select_bubble.txt:20–32` tests selection in a padded card; it is not a corner measurement.

## Step 2 results (before the paint audit)

| Production pin / receipt | Pass | Fail | Blocked interaction | Outside this scene |
|---|---:|---:|---:|---:|
| [`92cb75c`](../observations/regions/92cb75c.txt) | 5 | 12 | 0 | 1 |
| [`817ede2`](../observations/regions/817ede2.txt) | 5 | 12 | 0 | 1 |
| [`975bd5f`](../observations/regions/975bd5f.txt) | 5 | 12 | 0 | 1 |
| [`07cebf8`](../observations/regions/07cebf8.txt) | 5 | 12 | 0 | 1 |
| [`9ccb58b`](../observations/regions/9ccb58b.txt) | 6 | 11 | 0 | 1 |

At `9ccb58b` the bubble is 37.5 pt high, but its radius is 6 pt rather than 10 pt. Its outline is missing. Hover did not reveal a copy control or a time. Keeping the next row in place does not establish hover parity.
