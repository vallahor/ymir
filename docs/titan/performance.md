# Titan performance

The UI must stay smooth on a long session and draw nothing when nothing changes. This page
gives the rules, the targets and how to measure.

## Rules

- No allocation in the steady-state frame. Stores, caches, keyed state and work stacks take
  their memory at init from a config with named limits. A frame that needs more returns
  `error.CapacityExceeded` (or the store error of that module); it never grows a buffer.
- Per-frame scratch lives in an arena that is reset each frame with
  `.retain_capacity`, sized by the first frames and bounded by a limit.
- Check the whole need of an operation before it changes state. A compaction, an eviction or a
  bulk insert counts first and fails before the first write.
- No idle frames. A window with no input, no running animation and no due timer sleeps until
  the next event; `expect_idle` in `titan.testing` proves it.
- Caches are bounded and reported: the measure cache, the layout node cache, the keyed state
  slabs and the recipe tables each have a fixed capacity and a hit or eviction count.
- Snap once. Solve in logical units and let `levi.round_tree` snap to device pixels; a
  component never rounds a value itself, so the frame is stable across scales.
- Hot data is struct-of-arrays with typed indices. A per-node pointer or a per-node
  allocation is a design fault, not a tuning item.

## Targets

The baseline of work package 1 is the reference: it was measured before the Titan changes and
is stored in the run output of that package. Measured in a release build on the
1000-turn timeline:

| Case | Target |
|---|---|
| Unchanged frame | layout time at most 10% of a full recompute |
| Streaming 2000 tokens | only the streaming turn solved again; at most 1.2x the idle frame |
| Scrolling the timeline | layout time per frame at least 30% lower than the baseline |
| Every case | 0 allocations per frame; bounded cache memory |

Each report gives layout nodes per frame, draw commands per frame and the cache hit rates.

## Measure

- Use a release build (`-Doptimize=ReleaseFast`); a Debug number is not a result.
- Add `-Dprofile` to keep frame pointers and symbols for a sampling profiler.
- In a test, count allocations with a counting allocator around `h.frame` after the first
  settled frame; the count must be zero.
- Compare with the stored baseline and fail on a regression over the agreed threshold.
