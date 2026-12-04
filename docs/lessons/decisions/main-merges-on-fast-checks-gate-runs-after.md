# Main merges on fast checks; the gate runs after

- Created: 2026-12-03
- Updated: 2026-12-03
- Verified: not yet

## Symptom

The batch gate took about 2 h (147f99b2: test 24 min, conformance 10 min, parity 66 min, headless
17 min, serial). Every lane waited for it before main, and the user said it slows development.

## Cause

The gate held the merge into main, and each gate ran every step in a cold clone, one after another.

## Fix

User decision 2026-12-03 ("ok, de um jeito de melhorar o gate e fazer ele ficar mais rapido. nao
podemos ficar esperando tanto tempo"):

- A lane goes into main after the fast checks in the warm integration clone: `zig build check -Dgui`,
  `zig fmt --check`, and the `-Dfilter` tests of the merged areas.
- The gate runs after the merge, on the main tip, in the background. A tip that passes gets the tag
  `green/<sha>`. Preview builds and restarts use the last green tip only.
- A gate failure gets a fix lane at once; other lanes go on.
- The gate gets faster (lane GS): a cache of the fixed reference arm in parity, parallel parity and
  headless cases, and steps scoped to the changed paths.
