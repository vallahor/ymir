---
name: engineering-checks
description: Load before integrating, gating, writing tests, or extracting branches.
---

# Engineering checks

## Author

- **Test the production path.** Start at the public constructor or entry point. Fake only
  external effects. Run one normal case and one refused capability case; check that a reported
  capability can do the work, not just that its executable exists.
- **Detect file changes by identity and content.** Read the identity and content from the
  same open file. Test a replacement and an in-place edit that preserve size and mtime;
  check that both trigger a reload.
- **Change tests with behavior.** Update affected assertions and fixtures in the same commit
  as the change, including output consumers. Run the affected tests by name. After a fix,
  rerun the failed cases to reach the assertions after the first failure.
- **Name only callable functions in model-visible text.** Trigger the changed hint or notice
  in each affected tool mode. Resolve its call names and arguments against the active registry;
  exercise the calls in a fixture without live effects.
- **Classify by structured data, not message substrings.** Use an error code, status or typed
  cause. Test that changing the wording or inserting a status-like number in a message leaves
  the retry and failure cause unchanged for the same structured input.

## Integrator

- **List dropped work on every extraction.** Compare the source and extracted ranges by commit
  and diff hunk. Record each omission with its reason and disposition, including tests and
  evidence, or say none. Check that each source change is retained or listed before merging.

## Gate

- **Isolate mutable paths per lane.** Check that caches, outputs and temporary roots resolve
  to disjoint paths even on a shared source archive. Prune only the lane's own inactive cache
  as a whole; check for live jobs or open files first.
- **Pin the reference by SHA.** Record the full source commit and SHA-256 of each reference
  executable and helper. Compare the actual files the driver will use to the recorded hashes
  before each run; stop if any are missing or differ.
- **Check disk at build start.** Measure free space on the build volumes and the lane cache
  size against the configured limits after you get the build slot. Do not start below the
  floor or at the cache cap. Record both readings, and recheck after any cleanup.
