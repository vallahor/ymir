# OPEN for the user: the zig-port design spec rules where Zig differs; near 1:1 applies to the rest

- Created: 2026-11-26
- Updated: 2026-11-26
- Verified: not yet

## Symptom

Main queued lanes to build the internal tools test_run and code_outline and to restore golden rows 31 and 58 to the reference bytes, after the user's 'near 1:1' order.

## Cause

The design spec at the pin (docs/design/zig-port/03-codemode-harness.md 2.12, rules B1-B10; 00-phases.md:527 'There is no test_run tool') and the decision file b4-cases-57-59 say the Zig helpers call the public tools. The user's first order was to follow that spec.

## Fix

Until the user says otherwise: where the spec names a Zig contract (B1-B10 and the like), the spec wins and the row is an approved difference that cites the rule. Where the spec is silent, follow the reference near 1:1. Main cancelled the test_run lane and dropped the code_outline lane. Asked the user: should near 1:1 overrule 2.12?
