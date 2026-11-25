# Shell exclude is a composer control; codemode 42/43 per assertion; GUI from reference code

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

Three open choices: how a client sets exclude after !! became bypass; merge codemode-audit with vm 42/43 differing; how GUI regions are verified.

## Cause

07-security 7.1 left exclude open; 42/43 differ byte-wise; multi-pin matrices were costly.

## Fix

User 2026-11-22: (1) exclude = a GUI+TUI composer control, off by default, current line only, no approval/audit skip; no third prefix (07 7.1, c9aa4e633); test the next model request. (2) Hold codemode-audit until 42/43 pass per assertion (B3 exact unknown-name errors; B6 public call+args per approved contract); then gate. (3) GUI: read the reference component, its placement and tests; one reference commit, same scene; accept on merged Zig with capture+geometry; no pin matrices.
