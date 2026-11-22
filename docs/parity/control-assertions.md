# Control and discovery assertions

Reference `65c4b63f8`, `src/native_eval/native_eval_test.odin:652–717,880–893,910–926`;
`testdata/native_eval/vm_golden.jsonl:35,42,52,56`. Decisions: `8bf72455a`, 03 §2.12,
lines 215–227, 242–275 and 321–326. These replace old call forms, not their other assertions.

For VM 35, numbers on the left are the original probes in order. Numbers on the right are
probes in the new row. **Runner** means the separately mapped tests in `ledger_vm.tsv`.

| Original | Equivalent assertion or removal |
|---|---|
| 1–4 | 1, 29, 2, 30: timed mail, call ID, both timeout results, default mail. |
| 5–10 | 3, 31, 4, 50, 32, 33: IDs, explicit/default wait, bad scalar, typo and unknown field. Named IDs and numeric seconds replace a positional list and string timeout. |
| 11–13 | 5, 42, 7: create, refuse creation without steps, show. Old `plan_create()` error removed: public `plan{}` shows the plan. |
| 14–18 | 34–37 and runner: named start, rejected budget, named task replaces positional task, corrected `tsk`, rejected scalar. |
| 19–22 | Runner: create and update the decision, read the saved result; refuse missing result and missing creation fields. Reading decisions does not substitute for creating one. |
| 23–25 | 10, 11 and runner: close by step, close with plan and checks, reject missing step. |
| 26–29 | 16–19: four relationship calls. Runner checks an absent parent is nil. |
| 30–35 | 45–48: scoped and default activity, time filter, bad field through `query`. Runner checks brief text and ID, and rejects missing ID. No legacy aggregate aliases. |
| 36–40 | 24, 49, runner, 41, runner: report with checks, text/done form, missing status, bad field, bad scalar. |
| 41–48 | 20, 20, 38, 39, 43, 44, 40, 22: named SQL replaces two positional forms; `name/sql/args` replace `db/query/params`; `sql/limit` replaces `q/limit`. Missing SQL with/without table, schema-only and failed SQL remain separate. |
| 49–51 | 23 and the transcript page test: named transcript, `last=1`, exact page, `more=true`, unknown field and no extra host call. |

VM 42 retains the script, catalog, calls and all eight miss lines. Known names use their
current forms. VM 56 checks the listed `read`; the separate catalog test checks the exact
absent-`nope` diagnostic. VM 52 checks all six wait calls, public helper identity, the
absence of `tools.read_mail`, and the ordered trace. No legacy alias is installed.
