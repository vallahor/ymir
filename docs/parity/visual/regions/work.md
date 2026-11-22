# Work rows

Oracle: `85cf67b:docs/parity/visual/reference/draw.txt` and `scene.png`, from `a0301b53d`. Run the same assertions on `92cb75c`, `817ede2`, `975bd5f`, and `07cebf8`. These are reference-derived expectations, not measurements of those four candidates.

| Assertion prefix | Evidence and rule |
|---|---|
| work-header, leading/trailing disclosure | Draw 64–66: exact completed tool counts, UI face, two icon identities and their drawn bounds. |
| work-read, path, read-eye, file-icon | Draw 68–69, 79–81 and corresponding PNG: verb, subject, UI faces and eye/file artwork. The file icon precedes the plain path label; neither constitutes a painted chip. |
| work-list, directory, list-search | Draw 88–90: `Listed`, `.`, search artwork and aligned positions. |
| collapse-target, collapsed-caption, removed, reclaims-space, restored | 15a §2 Work rows, reference `scene.txt:21–24`, draw 64–69, 88–90, 97. Click the actual drawn caption after dismissing slash. Both previously drawn child labels must disappear, Summary must move up, then another click must restore both children and Summary at their exact former bounds. |

Units: logical points. Dump rounds to integral points; allow 0.5 pt (one physical pixel) on each printed field. Within-candidate restoration is exact. Text and role checks are exact, independent of geometry. The extractor uses timeline-contained page text commands, not store fields or widget existence. Draw commands identify icon intent and surfaces, not rasterized contours; use the corresponding reference/candidate crop for the silhouette. If a caption or child never draws, its initial assertions fail and dependent interaction observations have no result; they are not passes. `work-{read,listed}-subject-{fills,outlines}` check **absence**, not radius zero. `a0301b53d:src/gui/app_layout.odin:680–697` places a tool header in the full clickable row. `src/gui/app_tools.odin:453–466,539–559,598` paints the verb, optional file icon, then `label_tip`; `app_layout.odin:1052–1055` only draws text and an optional tooltip. Neither `Read src/main.odin` nor `Listed .` paints a subject background or outline. The earlier `work-rounded-file-chip` expectation inferred a shape from the word “chip” in 15a; that is not the production draw path. Count visible page fills and positive-width outlines local to the subject (including square ones); exclude the pane and file icon. Require the verb and subject on the same row before reporting zero; a missing row is not evidence of no paint. No radius applies here. `testdata/headless/ymir_tool_rows.txt` exercises tool verbs, titles and icons, not these surfaces. No golden is updated.

## Step 2 results (before the paint audit)

| Production pin / receipt | Pass | Fail | Blocked interaction | Outside this scene |
|---|---:|---:|---:|---:|
| [`92cb75c`](../observations/regions/92cb75c.txt) | 1 | 21 | 8 | 0 |
| [`817ede2`](../observations/regions/817ede2.txt) | 20 | 10 | 0 | 0 |
| [`975bd5f`](../observations/regions/975bd5f.txt) | 1 | 21 | 8 | 0 |
| [`07cebf8`](../observations/regions/07cebf8.txt) | 1 | 21 | 8 | 0 |
| [`9ccb58b`](../observations/regions/9ccb58b.txt) | 23 | 7 | 0 | 0 |

The two timeline pins drew the expanded work rows and restored their pre-collapse geometry on the second click. At `9ccb58b` the Work caption starts at the reference y=196, but the run is 20 pt high rather than 22 pt. The read path starts at x=364.867 rather than x=375. The other three pins lacked the expanded caption needed for these interactions.
