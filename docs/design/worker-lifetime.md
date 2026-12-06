# Worker lifetime

User decision 2026-12-04 (lesson 194, "Workers are ephemeral"): a worker exists to do its task, then it
goes. Like a net-run worker, it is not kept in project.db after its end.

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

A run goes when all of these hold (`server/src/workers/lifetime.zig`, `select_sql` and
`held_by_none`):

1. It ended (`done`, `failed`, `cancelled`, `died`) and waits for no automatic retry.
2. Its end notice went out (`told`), and the notice reached the parent: the mail row is delivered (the
   parent took it into its transcript), or it went as read history (a consultant's or reviewer's
   answer), at least `GRACE_MS` ago. A notice that waits or failed keeps the run.
3. Its cleanup does not wait and no worktree of it stays: cleanup is `deleted`, or it is `done` or empty
   and the run has no worktree path. `waiting`, `asked` and `approved` keep the run. `done` with a
   worktree path is a worktree that a person keeps (`keep`): the run stays, see "Unresolved work".
4. No run has it as parent: no run row, and no run that the actor holds with no row yet. A child goes
   only by these rules, so a tree goes from its leaves: one level for each purge, and a run that stays
   never loses an ancestor. The rule needs no walk of the tree.
5. No end notice of another run waits unread at it (a typed `child_end` notice, or a notice from the
   host from before the typed mail).
6. Its parent ended (`PARENT_ENDED`, and `parent_live` for a parent the actor holds): an orchestrator
   that is still live keeps its ended children queryable. A parent that is a session has no run row, so
   this rule does not hold a session's direct children.
7. It ended at least `retention_days` ago (`RETENTION_EXPIRED`; setting `retention_days`, default 30):
   the evidence of every ended run stays for that time. A run that is not resolved (rule 3) still loses
   its events, requests and report units in the partial tier before that.

The host runs `purge` (`Scope.live`) every `CHECK_MS` from its slice (`purge_ended` in
`server/src/host/workers.zig`), except while a delete job holds the rows it selected. The check finds
the runs from the delivered notice rows (`mail.run`), so it reads the mail table once and not once per
run. One purge collects the runs that may go before its first delete: a real purge takes the runs that
its dry run counted.

What goes, in one transaction per batch (`?1`: the JSON array of the batch's run ids, `IDS` =
`(SELECT value FROM json_each(?1))`). `search_fts` goes first, while its `search_doc` rows still name its
row ids, and only when the table exists; the run row goes last:

```sql
DELETE FROM search_fts WHERE rowid IN (SELECT id FROM search_doc WHERE source = 3 AND unit IN IDS)
DELETE FROM event WHERE run IN IDS
DELETE FROM request WHERE sender IN IDS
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
recipient. The mail at the run goes with it: rule 5 holds the run while an end notice is unread there.
A request that names the run but comes from another sender stays: the host answers it.
After the commit the actor forgets its entry.

The run folder `.ymir/local/runs/<run>/` is the store of a worker's durable results (red and green logs,
reports, captures, specs), so the purge removes only the files the server itself writes there
(`SERVER_FILES`): `session.db`, `session.db-wal`, `session.db-shm`, `session.db.writer-lock` and
`settings.json`, by name and only when each is a plain file. The folder goes only when nothing else is in
it (a non-recursive delete). Every other file stays, and so does its folder.

- The server files go before the rows of their batch: a crash between them leaves rows that the next
  purge takes again, never a session that no row names. A folder that fails keeps its run out of the
  batch, and the next purge tries again.
- The folder is opened with no follow: a run folder that is a link stays, and so does what it names; its
  rows go. A link named like a server file is not a server file and stays.
- The id must be a run id (`yw_` and letters, digits, `_`, `-`), so the purge acts only in
  `<root>/.ymir/local/runs/<run>`.
- A dry run counts the server files, their bytes and the folders that would go. The setting
  `worker_run_folder` is not read.

## Unresolved work

A run with an unmerged branch or a worktree with files keeps what the cleanup and a resume need: the run
row, its mail and its run folder (`session.db`). Its events, requests and search unit go once its notice
was delivered: the statements above on `search_fts`, `event`, `request`, `search_doc` and
`search_unit`. When the cleanup ends and the worktree is gone (`deleted`, or `done` with no worktree
path), rule 3 holds and the rest goes. A worktree that a person keeps (`keep`: `done`, the path stays)
keeps the run row until a later cleanup removes the worktree.

## A parent that ends first

The end notice of a child goes to its nearest ancestor that did not fail or die (`Actor.report_to`),
else to the session at the top. A parent that ended `done` or `cancelled` still gets the notice. Rule 4
keeps a parent while a run under it stays, and rule 5 keeps it while such a notice is unread: the
result in the notice is not deleted with the parent.

## Maintenance for old rows

`worker{action="purge"}` (codemode, main session only; a worker is refused) takes `dry` (default
true). The answer counts the runs, the rows per table, and the run folders and server files. The request goes to the host's scheduler (`requests.purge`), which runs
`lifetime.run_maintenance`. No wire method exists yet. A dry run counts the rows and bytes per table of the eligible
runs and changes nothing. A real run deletes in batches of `BATCH_MAX` runs, one transaction per batch.
The maintenance (`Scope.legacy`) also takes old rows: a row written before the `told` mark existed
counts as told, and it counts as settled when no notice of it waits or failed and it ended `GRACE_MS`
ago. An unread notice from before the typed mail that names the run in its text keeps the run. A row
with the `told` mark needs its delivered notice row, as in the automatic check. The automatic check
never takes the old rows: they go only through the maintenance, after its dry run.

Net-run workers keep their own durability rules ([docs/workers.md](../workers.md#durability-and-recovery)).
