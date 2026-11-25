# Native plugin packages need API Admin

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

Open question: who installs native plugins.

## Cause

Pinned wire table says Drive; the user tightens it.

## Fix

Install, replace, remove of a native package and global execution grant require Ymir API Admin (not OS root). Install validates without loading the library and leaves it disabled. Local Drive counts as Admin under the level rules (08-plugins.md:130-163; 01-server-api.md:249-250).
