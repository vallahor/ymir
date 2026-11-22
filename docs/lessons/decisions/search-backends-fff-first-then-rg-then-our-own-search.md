# Search backends: fff first, then rg, then our own search

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

Search code or a brief treats fff as optional or later, or picks git ls-files / rg / the built-in walk first.

## Cause

User decision 2026-11-22: fff is the fastest and uses the least memory, rg is next, ours last (quality + speed order).

## Fix

- Default order for every search (agent grep/find, @ file finder): fff > rg > ymir's own search; fff is used whenever it is present.
- Ship ymir with fff in the release; the user can turn it off and fall back to rg or to our search.
- Our search stays and gets faster over time; it is the fallback, not the default.
