# Hard locks use the OS account home, not HOME

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

locks_test reference case 135 needs a nonempty OS account home independent of HOME; Zig paths.zig:181 refuses startup with NoHome when HOME is absent.

## Cause

Zig took the home only from HOME.

## Fix

Main decision 2026-11-22 (same software as the reference): the hard-lock targets resolve the OS account home (POSIX: getpwuid_r of the real uid; Windows: the profile folder of the account), independent of HOME, so a changed or missing HOME does not move or remove the locked paths. Startup keeps its own HOME contract unless the reference differs. One test per rule: HOME unset, HOME pointing elsewhere.
