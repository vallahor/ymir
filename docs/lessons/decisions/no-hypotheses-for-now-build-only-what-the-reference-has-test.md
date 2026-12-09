# No hypotheses for now: build only what the reference has, tested and validated, and Zig lacks

- Created: 2026-11-26
- Updated: 2026-11-26
- Verified: not yet

## Symptom

Main queued analysis of new ideas (F1-F5 as NEW, git C1-C4, profile classes B and C) while reference features are still not in Zig.

## Cause

User 2026-11-26: 'nao perca tempo fazendo hipoteses, veja o que ja foi testado e validado no odin. por enquanto faca apenas o que tiver la e nao tiver portado.'

## Fix

For now a lane builds only a behavior that exists in the reference (pin a0301b53d) and that Zig lacks or does differently, proven with both outputs. An idea with no reference code is one line in a list, with no analysis and no build. A feature validated in the reference only after the pin is listed for the user with its record. Probes that find the reference does the same as Zig stop and report.
