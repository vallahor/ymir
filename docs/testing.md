# Writing and maintaining tests

Open this when a change might need a test or when auditing existing tests.
Build targets and gate steps live in [docs/gate.md](gate.md).

## Decide whether the change needs a test

"No new tests needed" is the default answer when:

- existing tests already run the changed path;
- the change is instructional copy, prompt wording, layout, docs, config, or a
  behavior-preserving refactor; or
- a break shows up right away in a check the gate already runs (`zig build check`,
  `zig build doc_check`, `zig build primitives_classify`).

Add a long-lived test when it protects behavior that can break silently:

- **Critical denials and invariants:** policy, OS sandbox, workspace trust,
  secret redaction, data integrity (SQLite migrations, WAL locking, durable
  workflow recovery), wire framing, and plugin fail-closed boundaries.
- **Bug fixes:** one regression test that fails before the fix and passes after.
- **New observable behavior** that no existing test exercises.

## Run tests sparingly

- **Never run tests on every codemode call or between intermediate edits.** Iterate
  with `check{}` or `zig build check` (type check only).
- **Run affected tests at most once after the final edit**, using the narrowest
  `-Dfilter` from `zig build verify_table -Dbase=<base>`.
- **Skip test runs for docs, comments, and copy-only edits** (`zig build doc_check`
  suffices for docs; `zig build check` suffices when no runtime behavior changed).
- **Do not request new tests by default in subagent briefs:** ask for a test only
  when introducing a silent-break invariant or fixing a real uncovered bug.
## Put it where the capability is already tested

1. Search by primitive ([docs/architecture/primitives.zon](architecture/primitives.zon)),
   module, verb, or wire method and add a case to the existing capability test.
   Do not create a new `test "S5 ..."` or `test "W1.x ..."` block with a
   duplicated setup rig for every slice or ticket.
2. Put growing test suites in sibling `*_test.zig` files instead of appending
   hundreds or thousands of lines to production `.zig` files. Small, self-contained
   unit tests inline in leaf modules are fine; keep large integration rigs out
   of production files.
3. Run at the lightest offline layer that can falsify the behavior:
   - **Pure Zig unit test** (in-memory, milliseconds) for parsers, reducers,
     state transitions, policy evaluation, and layout math.
   - **Local boundary integration test** (`*_test.zig` with temp dir, real
     SQLite, fake provider, or host socket) when behavior depends on storage,
     processes, or wire framing.
   - **CLI conformance corpus** (`server/tests/parity/`) for end-to-end
     server/CLI transcript contracts, and **GUI headless journeys**
     (`zig build headless`, scripts under `ui/gui/testdata/headless/`).

## Test the workflow

One test is one workflow: inline setup, actions, and assertions on what a caller
or user observes.

- **Assert observable outcomes:** return values, error/refusal kinds, wire
  events, stored SQLite rows, audit records, redacted output, or rendered pixels
  when visual geometry is the subject.
- **Use an independent oracle:** write expected values the test computes itself.
  Never reconstruct the expected string by concatenating the same production
  constants (`PROMPT_HEAD ++ PROMPT_WORKER`) or calling the production helper
  under test.
- **Inline setup and clean isolation:** avoid shared mutable global state across
  tests. Use table-driven loops inside one capability test instead of dozens of
  4-line copy-pasted test blocks.
- **Skip checks the Zig compiler already makes:** enum exhaustiveness, field
  types, and trivial constant-equals-constant pins add noise without signal.

## Contracts, copy pins, and absence assertions

- **Keep active behavioral contracts:** wire/JSON schemas, refusal codes and
  refusal contracts on active security or coordination boundaries, and provider
  stream normalization.
- **Avoid brittle copy pins:** do not pin full system prompts, help prose, or
  tool descriptions byte-for-byte in `testdata/*.txt` files, and do not add
  separate substring pins for wording already covered elsewhere. Assert
  structural capability facts instead (for example, which tools or notices a
  role receives).
- **Avoid tautological absence tests:** an absence assertion (`std.mem.find(...) == null`)
  belongs only on a live path that can still emit the forbidden value (for
  example: role A sees delegation tools while role B does not; a secret does not
  appear in a spill file; a denied path does not appear in search hits). Do not
  keep permanent tombstones asserting that vanished copy or long-removed verb
  names do not appear.
- **One home for surface drift tests:** a test that compares what a model reads of
  codemode (descriptions, help, signatures, hints, prompt cards) with the runtime
  that checks the call goes in `server/src/codemode/contract_parity_test.zig`. Do
  not start a second parity file; a table that renders its own text needs no test
  there (the `git.<verb>` signatures of `server/src/git/ops.zig`).

## No invasive test-only code in production

Apply the deletion test: **would production keep this code if every test
disappeared?** If not, it does not belong in production source.

**Do not add to production code:**

- `if (builtin.is_test)` branches that alter production logic or collect
  test-only counters/metrics (`reset_*_stats`, `*_scan_stats`);
- `pub fn *_for_test(...)` or `_test_only` methods, fields, or parameters;
- test-only environment variables, routes, or timing hooks;
- mock or fake implementations compiled into production code paths.

**Prefer instead:**

- exercising real behavior through public interfaces;
- passing explicit dependencies at construction (for example, an optional
  transport, clock, or disk-space provider) so production and tests use the same
  boundary;
- keeping fixtures and helper wrappers inside `*_test.zig` files.

## Handoff reporting

In a lane's `done{}` report, include a **Tests** line: either `"No new tests
needed"` (naming the existing test or check that already covers the changed
path), or for each new long-lived test, the behavior it protects and why
existing tests did not cover it.
