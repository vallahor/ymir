# Update channels stay separate

- Created: 2026-12-02
- Updated: 2026-12-02
- Verified: not yet

## Symptom

Lane VER let a nightly build take a stable release and a stable build only stable.

## Cause

User 2026-12-02: 'sim, melhor manter separado'.

## Fix

update --check and --install compare only releases of the build's own channel: stable takes stable, nightly takes nightly. A dev build has no version to compare.
