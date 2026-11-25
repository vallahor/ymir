# macOS exit criteria met at 16b9b694

- Created: 2026-11-25
- Updated: 2026-11-25
- Verified: not yet

## Symptom

The release line of coverage decision C waited for a green gate and the official speed bench on one merged SHA.

## Cause

Integration-11 is main 16b9b694. Gate: 4148 passed, 0 failed, parity 0 different. Bench vs a0301b53d: codemode_20_read -7.6% [-13.0,-5.6], opens faster, idle RSS 4704 KiB. Files: ~/.cache/ymir-gate/bench-16b9b694/.

## Fix

Record: critérios de saída do macOS atendidos no SHA 16b9b694; auditoria de cobertura em andamento. Not covered: the same-task agent bench (Zig 229 s, first scout call 27 s), Linux, Windows, integration-12 lanes.
