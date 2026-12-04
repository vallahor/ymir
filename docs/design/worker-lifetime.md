# Worker lifetime

User decision 2026-12-04 (lesson 194, "Workers are ephemeral"): a worker exists to do its task, then it
goes. Like a net, it is not kept in project.db after its end.

## Measured before the change (2026-12-04, main checkout, read-only SELECTs)

| Table | Rows of ended runs | Bytes (text columns) |
|---|---|---|
| `run` | 1619 of 1625 | 20.6 MB |
| `event` | 15209 | 8.7 MB |
| `mail` (sender, recipient or `run`) | 7743 | 6.7 MB |
| `request`, `summary`, `search_doc`, `session` | not readable from a worker | not measured |
| `.ymir/local/runs/` | 1804 folders, 480 with `session.db` | 5.1 GB, 1.6 GB of it `session.db` |

Of the ended rows, 1335 have no `told` member (written before the mark), 284 are told; 286 wait for a
cleanup (`waiting`).

## When a run goes

A run goes when all of these hold (`server/src/workers/lifetime.zig:ELIGIBLE`):

1. It ended (`done`, `failed`, `cancelled`, `died`) and waits for no automatic retry.
2. Its end notice went out (`told`), and the notice reached the parent: the mail row is delivered (the
   parent took it into its transcript), or it went as read history (a consultant's or reviewer's
   answer), at least `GRACE_MS` ago. A notice that waits or failed keeps the run.
3. Its cleanup does not wait: cleanup is `done` or `deleted`, or it is empty and the run has no worktree
   path (`waiting`, `asked` and `approved` keep the run).
4. No run under it is live, waits for a retry, or has an end notice not sent yet.

The host checks every `CHECK_MS`. The check finds the runs from the delivered notice rows (`mail.run`), so
it reads the mail table once and not once per run.

What goes, in one transaction per batch (`?1`: the JSON array of the batch's run ids, `IDS` =
`(SELECT value FROM json_each(?1))`):

```sql
DELETE FROM event WHERE run IN IDS
DELETE FROM request WHERE sender IN IDS
DELETE FROM search_fts WHERE rowid IN (SELECT id FROM search_doc WHERE source = 3 AND unit IN IDS)
DELETE FROM search_doc WHERE source = 3 AND unit IN IDS
DELETE FROM search_unit WHERE source = 3 AND unit IN IDS
DELETE FROM mail WHERE recipient IN IDS OR (read = 1 AND (sender IN IDS OR run IN IDS))
DELETE FROM summary WHERE session IN IDS
DELETE FROM run_summary WHERE run IN IDS
DELETE FROM session WHERE kind = 'run' AND id IN IDS
DELETE FROM link WHERE a IN IDS OR b IN IDS
DELETE FROM run WHERE id IN IDS
```

Source 3 is the `reports` search source. Mail the run sent that is still unread stays for its
recipient. A request that names the run but comes from another sender stays: the host answers it.
After the commit the actor forgets its entry. Its run folder `.ymir/local/runs/<run>/` keeps only
`report.md`: the end notice text, else the final answer. The setting `worker_run_folder` = `all` keeps
the whole folder.

## Unresolved work

A run with an unmerged branch or a worktree with files keeps what the cleanup and a resume need: the run
row, its mail and its run folder (`session.db`). Its events, requests and search unit go once its notice
was delivered: the first five statements above. When the cleanup ends (`done`, `deleted`), rule 3 holds
and the rest goes.

## A parent that ends first

The end notice of a child goes to the nearest live ancestor (`Actor.report_to`): past a parent that
ended in any state with no retry pending, else the session at the top. So no notice waits at an ended
parent. Rule 4 keeps a parent while a child under it can still end and report.

## Maintenance for old rows

`x-ymir/workers/purge` (wire) and `worker{action="purge"}` (codemode, main session only) take
`dry` (default true). A dry run counts the rows and bytes per table of the eligible runs and changes
nothing. A real run deletes in batches of `BATCH_MAX` runs, one transaction per batch. The maintenance
also takes old rows: a row written before the `told` mark existed counts as told, and a run whose
notice mail has no `run` column counts as settled when no notice of it waits or failed and it ended
`GRACE_MS` ago. The automatic check never takes these rows: they go only through the maintenance, after
its dry run.

Nets keep their own rules (`docs/nets.md`).
