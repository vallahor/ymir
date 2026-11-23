# Control and discovery assertions

Reference `65c4b63f8`, `src/native_eval/native_eval_test.odin:652–717,880–893,910–926`;
`testdata/native_eval/vm_golden.jsonl:35,42,52,56`. Decisions: `8bf72455a`, 03 §2.12,
lines 215–227, 242–275 and 321–326. These replace old call forms, not their other assertions.

For VM 35, numbers on the left are the original probes in order. Numbers on the right are
probes in the new row. **Runner** means the separately mapped tests in `ledger_vm.tsv`.

<table>
<tr><th scope="col">Original</th><th scope="col">Equivalent assertion or removal</th></tr>
<tr>
<th scope="row">1–4</th>
<td>1, 29, 2, 30: timed mail, call ID, both timeout results, default mail.</td>
</tr>
<tr>
<th scope="row">5–10</th>
<td>
3, 31, 4, 50, 32, 33: IDs, explicit/default wait, bad scalar, typo and unknown field. Named IDs and
numeric seconds replace a positional list and string timeout.
</td>
</tr>
<tr>
<th scope="row">11–13</th>
<td>
5, 42, 7: create, refuse creation without steps, show. Old <code>plan_create()</code> error removed:
public <code>plan{}</code> shows the plan.
</td>
</tr>
<tr>
<th scope="row">14–18</th>
<td>
34–37 and runner: named start, rejected budget, named task replaces positional task, corrected
<code>tsk</code>, rejected scalar.
</td>
</tr>
<tr>
<th scope="row">19–22</th>
<td>
Runner: create and update the decision, read the saved result; refuse missing result and missing
creation fields. Reading decisions does not substitute for creating one.
</td>
</tr>
<tr>
<th scope="row">23–25</th>
<td>10, 11 and runner: close by step, close with plan and checks, reject missing step.</td>
</tr>
<tr>
<th scope="row">26–29</th>
<td>16–19: four relationship calls. Runner checks an absent parent is nil.</td>
</tr>
<tr>
<th scope="row">30–35</th>
<td>
45–48: scoped and default activity, time filter, bad field through <code>query</code>. Runner
checks brief text and ID, and rejects missing ID. No legacy aggregate aliases.
</td>
</tr>
<tr>
<th scope="row">36–40</th>
<td>
24, 49, runner, 41, runner: report with checks, text/done form, missing status, bad field, bad
scalar.
</td>
</tr>
<tr>
<th scope="row">41–48</th>
<td>
20, 20, 38, 39, 43, 44, 40, 22: named SQL replaces two positional forms; <code>name/sql/args</code>
replace <code>db/query/params</code>; <code>sql/limit</code> replaces <code>q/limit</code>. Missing
SQL with/without table, schema-only and failed SQL remain separate.
</td>
</tr>
<tr>
<th scope="row">49–51</th>
<td>
23 and the transcript page test: named transcript, <code>last=1</code>, exact page,
<code>more=true</code>, unknown field and no extra host call.
</td>
</tr>
</table>

VM 42 retains the script, catalog, calls and all eight miss lines. Known names use their
current forms. VM 56 checks the listed `read`; the separate catalog test checks the exact
absent-`nope` diagnostic. VM 52 checks all six wait calls, public helper identity, the
absence of `tools.read_mail`, and the ordered trace. No legacy alias is installed.
