# Work rows

Oracle: `85cf67b:docs/parity/visual/reference/draw.txt` and `scene.png`, from `a0301b53d`. Run the same assertions on `92cb75c`, `817ede2`, `975bd5f`, and `07cebf8`. These are reference-derived expectations, not measurements of those four candidates.

| Assertion prefix | Evidence and rule |
|---|---|
| work-header, leading/trailing disclosure | Draw 64–66: exact completed tool counts, UI face, two icon identities and their drawn bounds. |
| work-read, path, read-eye, file-icon, rounded-file-chip | Draw 68–69, 79–81 and corresponding PNG: verb, subject, UI faces and eye/file artwork. Require a rounded label-sized surface behind the path, not just bare path text. |
| work-list, directory, list-search | Draw 88–90: `Listed`, `.`, search artwork and aligned positions. |
| collapse-target, collapsed-caption, removed, reclaims-space, restored | 15a §2 Work rows, reference `scene.txt:21–24`, draw 64–69, 88–90, 97. Click the actual drawn caption after dismissing slash. Both previously drawn child labels must disappear, Summary must move up, then another click must restore both children and Summary at their exact former bounds. |

Units: logical points. Dump rounds to integral points; allow 0.5 pt (one physical pixel) on each printed field. Within-candidate restoration is exact. Text and role checks are exact, independent of geometry. The extractor uses timeline-contained page text commands, not store fields or widget existence. Draw commands identify icon intent and surfaces, not rasterized contours; use the corresponding reference/candidate crop for the silhouette. If a caption or child never draws, its initial assertions fail and dependent interaction observations have no result; they are not passes. `chip` uses containment, corner radius and a size bound to reject the surrounding pane as a chip. No golden is updated.

## Step 2 results

| Production pin / receipt | Pass | Fail | Blocked interaction | Outside this scene |
|---|---:|---:|---:|---:|
| [`92cb75c`](../observations/regions/92cb75c.txt) | 1 | 21 | 8 | 0 |
| [`817ede2`](../observations/regions/817ede2.txt) | 20 | 10 | 0 | 0 |
| [`975bd5f`](../observations/regions/975bd5f.txt) | 1 | 21 | 8 | 0 |
| [`07cebf8`](../observations/regions/07cebf8.txt) | 1 | 21 | 8 | 0 |
| [`9ccb58b`](../observations/regions/9ccb58b.txt) | 23 | 7 | 0 | 0 |

The two timeline pins drew the expanded work rows and restored their pre-collapse geometry on the second click. At `9ccb58b` the Work caption starts at the reference y=196, but the run is 20 pt high rather than 22 pt. The read path starts at x=364.867 rather than x=375. The other three pins lacked the expanded caption needed for these interactions.
