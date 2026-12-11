# Commitments

Status: design, 2026-12-11. Slice 1 (store, closing on answer and on merge) is in main
(`a484db735` and earlier). This file records the model, why a fixed item can stay queued, and
the next slices.

## Store

Closed sets are stored as a tag column plus the columns of that tag's data, never as free text.
A tag not in the enum decodes as `error.Mismatch` (`commitments.zig:decode_state`,
`decode_source`); the tables also `CHECK` the tags.

- `project.db` `commitment` (`shared/schema.zig`): `id` (AUTOINCREMENT, never reused), `text`,
  `kind`, `source_tag`, `source_text`, `source_id`, `state_tag`, `run`, `branch`, `"commit"`,
  `gate`, `test`, `reason`, `by_user`, `created`, `updated`. Index `commitment_state`
  (`state_tag`, `id`).
- `project.db` `commitment_part`: (`commitment`, `kind`) primary key, `kind` in
  `code, wiring, bench`, with the same state columns. A commitment with an open part stays open.
- `planner.db` `backlog` (`subagent/backlog.zig`): the user request ledger. Kinds `request,
  said, constraint, question, task`; states `open, approved, rejected, done, blocked, queued,
  in_lane, dropped`; `run` is the lane that owns the row, `done_ref` the commit or answer.

## Types (`server/src/subagent/commitments.zig`)

```zig
pub const Kind = enum { feature, fix, bench, tuning, text, cleanup };
pub const Source = union(SourceTag) {
    decision: []const u8, // path of the decision file
    user_message: i64, // id of the request row in planner.db
    mandate: []const u8, // mail id
    review: []const u8, // reviewer run
    blocked_lane: []const u8, // run
};
pub const State = union(StateTag) {
    open,
    owned: []const u8, // run
    in_lane: struct { run, branch },
    merged: struct { commit, gate },
    verified: struct { commit, test },
    dropped: struct { reason, by_user: bool },
};
```

`review` and `blocked_lane` are added to the user's three sources: review notes and blocked
lanes become items automatically (queue item 1).

## Moves between states

| Event | Commitment | Request row | Where |
|---|---|---|---|
| answer | none | an `open`, untriaged row with no `run` and no open commitment becomes `done` (the answer's message id) | `runner.zig:close_answered_turn_said` -> `close_answered_request` |
| lane start | no host step; the model sets `owned` or `in_lane` | no host step; the model sets `in_lane` with `run` | `commitment{id, state}`, `request{id, state, run}` |
| merge | the lane's parts become `merged`; a commitment that the lane owns and that has no open part becomes `merged{commit}`; one with an open part goes back to `open`; the merge result text names remaining open unowned items (count + first 3) and stays unchanged when none exist | the linked row and each open row with `run` = lane become `done{commit}`, unless an open commitment links to them | `subagent/cleanup.zig:finish`, `workflow/cleanup.zig:run_cleanup` -> `on_lane_merge` |
| verify | each `merged{commit C}` (and merged part) whose `C` is an ancestor of or equal to a `green/S` tag becomes `verified{commit C, test="green/S"}` when no unverified part remains; the model can also set `verified{commit, test}` | the linked row becomes `done` | `coordination.zig:commitment_check_call`, `coordination.zig:dispatch_query` -> `commitments.zig:sync_green_gates` (`on_green_gate`) -> `close_request`; `commitment{id, state}` -> `close_request` |
| drop | `dropped{reason, by_user}`; the model needs a reason that quotes a verified user message id | the linked row becomes `dropped` | `commitment{id, state}`, `request{id, state, decision}` |

## Why item #86 stays queued

Row 86 is `kind=request, state=queued, run=''`, and no commitment has `source user_message=86`.
Each host close needs a link: the answer close takes only `open` rows, and the merge close takes
rows with `run` = the merged lane or a linked commitment. No step wrote the link when the lane
that fixed it started, so its merge closed nothing. The model can close the row today with
`backlog{id=86, done=COMMIT}`, but nothing tells it to.

## Smallest model surface

- Close: `backlog{id=N, done=REF}` exists (any kind, REF is the commit). No new verb is needed.
- Drop: `request{id=N, state="dropped", decision=REASON}` exists; the reason must quote a user
  message id.
- Link (missing): a `request=N` field on the `subagent.<verb>{task, ...}` start verbs. The host
  then sets row N to `in_lane{run}` (and a commitment of source `user_message=N` from `owned` or
  `open` to `in_lane{run, branch}`) when the lane starts, and `on_lane_merge` closes it.

## Slices

1. Store, `commitment{}` verb, close on answer and on merge. Done in main.
2. Link at lane start (next; it closes the class of #86): the `request=N` field and a host step
   `on_lane_start(planner_db, project, run, branch, requests)`. Red test: a `queued` row with no
   `run`, a lane started with `request=N`, the lane merges, the row is `done{commit}`. This adds
   model-visible text (a field in the subagent usage line), so it is not a host-only slice.
3. Verify on gate (host only): a green gate on commit S moves each `merged{commit C}` with C an
   ancestor of or equal to S to `verified{commit C, test="green/S"}` and closes its linked request
   row via `close_request`. Done (`commitments.zig:on_green_gate`, `sync_green_gates`, invoked on
   first sight in `coordination.zig:commitment_check_call` and `dispatch_query`).
4. The queue file moves to the db: each queue item becomes a commitment through
   `commitment{file=PATH}` (typed `Kind` and `Source` enums; idempotent by canonical path and item
   text), and each main merge lists the open items with no owner in the merge result text (same
   list as `commitment{check=true}`, omitted when empty). Done (`commitments.zig:parse_queue_markdown`,
   `import_entries`, `format_unowned_open_summary`, `coordination.zig:commitment_file_path_call`,
   `subagent/cleanup.zig:finish`, `workflow/cleanup.zig:run_cleanup`).
