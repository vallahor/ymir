# F1-F5 may be built now, after a prior-art check against the reference and its reports

- Created: 2026-11-26
- Updated: 2026-11-26
- Verified: not yet

## Symptom

Decision 75 put fine tuning F1-F5 after the bench tie. The candidates look like items already in the reference's reports.

## Cause

User 2026-11-26: 'f1 a f5 ja pode fazer, se eles fizerem sentido ou ja existir algo assim no odin ... tem muita coisa parecida com o que ja existia nos relatorios, verifique se nao foi uma hipotese descartada'.

## Fix

Before building any of F1-F5: check the reference code (pin a0301b53d and later) and its bench reports and lessons. Exists in the reference: build it the same way (parity). Recorded as tried and discarded: do not build; cite the report. Neither: build only if it makes sense, with a three-column measurement. This replaces the 'after the tie' wait of decision 75 for F1-F5 only.
