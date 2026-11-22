# Sidebar comparison

[Reference left, candidate right](pair.png) · [All 48 checks, before and after](rows.tsv)

The left half is the [frozen sidebar crop](../regions/sidebar/reference.png) from `a0301b53d`. The right half is the same window of the real app after the matched-input replay at `0ce44d4`. The window is `(0, 30, 260, 870)` logical points at density 2. Each half is 520 × 1740 physical pixels. The image does not resize or recenter either half.

| Sidebar measurement | Pass | Fail |
|---|---:|---:|
| Initial `9ccb58b`, original oracle `f994e21` | 31 | 15 |
| Before, `4d09f6a`, corrected oracle `bb6344e` | 34 | 14 |
| After, `0ce44d4`, same corrected oracle | 48 | 0 |

Use the last two rows for a like-for-like comparison. The original oracle expected the only session to disappear on fold. The corrected oracle requires the selected session to stay visible. See the [before receipt](../../observations/rounding/4d09f6a.txt) and the [assertion definitions](../../regions/sidebar.md).

The four text runs (Search, project, branch and age), the session title run and weight, and all eight icon boxes now pass. The project folds, keeps the selected session and unfolds. The eye enables the filter, changes icon and restores the list. The gear opens Settings.

**Pixel result, sidebar only:** strict RGB comparison finds 904,800 changed pixels out of 904,800. With channel tolerance 16, 52,209 pixels still differ; the largest channel difference is 225. The oracle checks color roles, not exact RGB or glyph contours. For example, the plain sidebar interior differs in color. Passing the rows does not mean the two PNGs are identical.

The frozen scene does not cover hiding a non-selected session, pinned rows, workers, a long title, folder-picker completion or Settings layout. The host does not yet supply the other projects, branches, pins or unread marks exercised by richer app fixtures.

| Artifact | SHA-256 |
|---|---|
| Reference crop | `38e2388c29746c5ece5482808630d9b752f1dc78125b3e130858be0a96b2dc5c` |
| Matched frame | `030242307a52711656d91c4706e1f12d82239bc383c904c6ba99d146e7c2b33a` |
| Matched crop | `06d2af19cc207dcfe58a6980c633eb2bc3cd038d42b70b929f93b31290999380` |
| Pair | `f418ddbd77c91292c5765e174def54535b1aee34ff4299a5ecd9ed7070710fae` |
