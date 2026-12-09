# agy is a proxy: its sandbox equals ymir's own

- Created: 2026-12-05
- Updated: 2026-12-05
- Verified: not yet

## Symptom

The agy OS profile allowed reads of user folders outside the project (and all of HOME for a session started in HOME).

## Cause

User 2026-12-05: 'ele tem que ser igual nos somos. ele eh apenas um proxy, nada mais que isso.'

## Fix

A model proxy CLI (agy, antigravity) gets no more file, socket or folder access than ymir's own runs under the same session policy; only the folders the CLI needs to run open in addition. Applies in lane AGG rework (yw_6ec0dd9bd009df7c).
