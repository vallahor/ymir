# Testing Titan

Titan UI is tested without a window, a GPU or a wall clock. A test drives the same code that
the clients run and reads the result as data. The design notes are in
`docs/design/titan-testing.md`; the API is `titan.testing` (`ui/ymui/titan/testing/root.zig`).

## Levels

| Level | What it proves | Tool |
|---|---|---|
| Pure layout | boxes for a style tree | `levi.LayoutStore` and `levi.solve` |
| Frame | nodes, roles, names, rects, focus | `TestHarness` and `Query` |
| Time | timers, debounce, animation curves, idle | `VirtualClock`, `TestScheduler`, `animation` |
| Equivalence | two paths give the same frame | `oracle` |
| Matrix | every variant and state of a control | `story` |

## Pure layout

Build a store from a config, add slots with styles, call `levi.solve` and compare the output
rects. No context, no clock. The conformance cases in `ui/ymui/levi/conformance_test.zig`
show the pattern; add a case there when you change a layout rule.

## Windowless harness

`TestHarness(App)` (`ui/ymui/titan/testing/harness.zig`) owns a `SimRenderer`, an input
driver and a scheduler. The app type has a draw function; the harness draws frames and keeps
a snapshot of the last one:

```zig
var h: TestHarness(CheckboxApp) = try .init(std.testing.allocator, .{});
defer h.deinit();
var app: CheckboxApp = .{};
_ = try h.settle(&app);
const check: Query = .{ .path_suffix = "check", .role = .checkbox };
try h.expect(check, .{ .name = "Label", .on = false }, null);
_ = try h.click(&app, check);
try h.expect(check, .{ .on = true }, null);
```

- Find nodes by role and name, by tag or by id path (`Query`), never by a pixel position.
- `h.expect` with a `Diagnostics` gives a message that names the node path and both values.
- Input: `click`, `key`, `type_text`, `scroll`, `resize`, `set_scale`, `set_occluded`, or a
  list of `InputOp` with `frame_with`.
- A test with a bad query gets `error.NodeNotFound`, not a crash.

## Time

- `VirtualClock` and `TestScheduler` (`ui/ymui/titan/testing/clock.zig`) replace the wall
  clock. Time moves only when the test calls `advance`, `advance_to_next_timer` or
  `run_until_idle`.
- `h.advance(&app, ms)` fires due tasks in time order and draws a frame at each fire time, so
  a timer that is due before an animation step is seen before it.
- Tasks with the same due time run by priority, then in a fixed order. A seed can shuffle the
  ties to find order bugs.
- `animation` reads a sampled trace: end value, duration, overshoot and the reduced-motion
  result. `expect_idle` proves that a settled window has no wakeups and no pending refresh.

## Input driver

`InputDriver` (`ui/ymui/sim.zig`) turns test steps into core events. It keeps the keys it
pressed itself and releases only those, so a test that ends with a held key or starts with
one from another driver stays independent.

## Oracles

`oracle` (`ui/ymui/titan/testing/oracle.zig`) compares two captures of a frame on chosen
aspects: draw commands, hit zones, tab stops and the accessibility tree. Use it to prove that
a cache, a partial redraw or a second backend gives the same frame as the plain path.
`ConformanceTable` runs a table of cases and reports the first failure.

## Stories

`story.matrix` builds every variant times every interaction state of a control;
`ButtonStory(Ds)` draws one button per case. A new control adds a story so a DS change shows
in one frame.

## Run the tests

- While you work: `zig build check` only.
- When the change is done: the narrow filter, for example
  `zig build test_ymui -Dfilter=TestHarness` or `zig build test_ymui -Dfilter="levi conformance"`.
- Never wait on real time in a test; use the scheduler.
