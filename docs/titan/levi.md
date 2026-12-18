# Levi layout engine

Levi (L2) turns a tree of styles into boxes. It does nothing else: no drawing, no input, no
fonts. The entry is `ui/ymui/levi/root.zig`; the full design is `docs/design/levi.md`; the
public symbols are listed in `docs/titan/api-index.md` under `levi`.

## Style model

`levi.Style` (`ui/ymui/levi/style.zig`) is a plain value made with a builder. Each builder
call returns a new `Style`, so a style reads as one expression:

```zig
const row = levi.Style.flex_row().w_px(320).h_px(40).gap(.{ .px = 8 });
```

- Display modes: flex (row and column, wrap, grow, shrink, basis), block (normal flow with
  vertical margin collapsing), grid (tracks, repeat, line placement, auto flow) and none.
- Position: in flow, or absolute against the nearest containing block.
- A `Length` is a tagged value: pixels, percent or rem (resolved through `LayoutEnv.rem`);
  a size may also be auto.
  A rem is one cell in the TUI, so a style written in rem fits both clients.
- Box sizing, padding, border, margin, min and max sizes, aspect ratio and overflow follow the
  usual box model.
- The style is split on storage: hot fields (`HotStyle`) sit next to the tree, rare blocks
  (`BoxCold`, `GridCold`, overflow sizes) live in pools and are referenced by typed index.

## Store and solver

- `levi.LayoutStore` (`ui/ymui/levi/store.zig`) holds the tree in struct-of-arrays form: an
  8-byte topology record per slot (child range and dirty flags), styles, inputs and outputs in
  parallel arrays, and `SlotId` typed indices instead of pointers.
- The store takes all memory at init from `StoreConfig`. A frame that needs more than the
  configured capacity gets `error.CapacityExceeded`; the frame never grows the store.
- `levi.solve` runs the layout with an explicit work stack (start capacity
  `INITIAL_WORK_STACK_CAP`, hard cap `MAX_WORK_STACK_CAP`), not recursion. Each display mode is
  a pair of `begin_*` and `step_*` functions (`flex.zig`, `block.zig`, `grid.zig`,
  `absolute.zig`) that the solver drives one child at a time.
- Text and other leaf content are sized by a measure callback (`MeasureFn`) with a cache key
  (`MeasureKey`), so Levi never sees a font.

## Caches

Levi keeps work from the last frame when the inputs did not change:

1. Measure cache: a leaf measured with the same key and available space is not measured again.
2. Node cache: a subtree whose style, children and available space are unchanged keeps its
   last result; the dirty flag of a slot moves up to its ancestors on a change.
3. Scope table: the slots of an element scope keep their order across frames, so a stable
   tree maps to the same slots and the caches above stay valid.
4. Frame reuse: an unchanged frame makes no new layout pass at all, and an idle window draws
   no frame.

A cache is an optimization, never a source of truth: a test must get the same boxes with the
caches cold and warm.

## Device-pixel snapping

Levi solves in unrounded logical units, then `levi.round_tree` snaps the edges
(`ui/ymui/levi/snap.zig`):

- Edges are rounded from the accumulated absolute position, not from each width, so two
  siblings that touch in logical units also touch on screen at 1.0x, 1.25x, 1.5x and 2.0x.
- Ties go toward zero (`round_half_toward_zero`), so a box never grows by half a pixel on one
  display and not on another.
- At scale 1 in the TUI the same pass gives whole cells.

Never round a size by hand in a component; give the logical value and let the pass snap it.

## The zero-allocation invariant

The steady-state frame takes no allocator: every per-frame method of the store and the
solver works in memory taken at init. When a buffer can run out, the code checks the whole
need first and fails before it changes anything. Example: the scope table counts every live
spill entry before it compacts spills into the other buffer, so a `CapacityExceeded` leaves
all scopes pointing at valid data. Keep that order (check, then mutate) in new code.

## Tests

- `ui/ymui/levi/conformance_test.zig` pins layout results for flex, block, grid and absolute
  cases.
- A pure layout test builds a store, solves it and reads the boxes; it needs no window and no
  clock (`docs/titan/testing.md`).
