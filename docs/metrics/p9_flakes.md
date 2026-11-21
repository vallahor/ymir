# P9 flakes: headless scripts that pass on a rerun

The Odin app's headless set (`sh tools/headless_check.sh` in the Odin repo, HEAD a7edecc00) ran with
`YMIR_HEADLESS_APP` set to an app folder whose `ymir-server` is this repo's build. A script that failed in the full
run and passed when it ran again alone is listed here. A script that fails again is not a flake: the P9 report names
it with its cause.

- Machine: Apple M4, macOS (Darwin 25.6.0, arm64). Date: 2026-11-21.
- Full run: 298 of 300 scripts passed. Rerun of the 2 failed scripts: 1 of 2 passed.

| Script | Failure in the full run | Rerun |
|---|---|---|
| `testdata/headless/spacing.txt` | script line 9: wait: timed out waiting for "=Spacing" | passed |

`testdata/headless/settings_keys.txt` failed in both runs, and it fails on the Odin arm too (script line 15: wait:
timed out waiting for "<Rotate_Ccw>"). It does not use `ymir-server`: it is a finding for the Odin app, not a flake.
