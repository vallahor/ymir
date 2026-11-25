# Prompt bar: no Balanced chip; access chip shows 'sandbox' only when on

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

Reference prompt bar shows 'Balanced ▾' and 'Full access · no sandbox ▾'.

## Cause

User decision 2026-11-22.

## Fix

Prompt bar (user decision 2026-11-22, differs from the reference GUI on purpose): remove the 'Balanced ▾' chip. The access chip shows only the mode ('Full access'); remove the 'no sandbox' part. When the sandbox is on, show 'Full access · sandbox' (mode + 'sandbox'); when it is off, nothing after the mode. Same rule for the other modes.
