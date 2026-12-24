---
name: titan
description: Load before writing UI code in ui/ymui/levi, ui/ymui/titan or ui/app: layers L0-L5, design systems, components, Levi styles, frame budget and windowless tests.
---

# Write UI code on Titan

Titan is the UI stack: Levi (L2) lays out boxes, Titan (L3) gives tokens, recipes, behaviors
and controls, and app code (L4, L5) builds ymir screens from them. One tree draws both the TUI
and the GUI. Detail: `docs/titan/` (start at `architecture.md`). Find a symbol in
`docs/titan/api-index.md` and a control in `docs/titan/component-registry.md` before you open
a source file.

## 1. Pick the layer

| You need | Write it in | Imports allowed |
|---|---|---|
| A layout rule (flex, grid, sizing, snapping) | `ui/ymui/levi/` (L2) | `std`, `builtin` |
| A token, recipe, behavior or reusable control | `ui/ymui/titan/` (L3) | Levi, core |
| A ymir widget used in two or more places | `ui/app/components/` (L4) | `titan` |
| A page frame (panes, shells) | `ui/app/layouts/` (L5) | `titan`, components |
| One screen | `ui/app/pages/` (L5) | `titan`, components, layouts, state |
| Page state (selection, filters, view model) | `ui/app/state/` (L5) | core data only |

- Imports go down only. `zig build layer_check` fails on a wrong import; `zig build check`
  runs it too. `tools/layer_lint_allow.zon` is empty; `ui/app/` must import `titan`, never `ymui`.
- Use Titan when the piece has a look, a state or input. Use Levi directly only for pure box
  geometry (a custom layout container inside Titan, or a layout test).
- A widget every app needs (button, menu, tabs) is a Titan control, not an app component.
- `ui/ymui/kit/` is deleted: all generic reusable components live in `ui/ymui/titan/`
  (`controls/`, `overlays/`, `containers/`, `shell/`, `content/`, `layout/`, `gallery/`),
  and `ui/ymui/` keeps only L1 core primitives.

## 2. Build with a design system

- `titan.ui` is the default DS; `titan.With(MyDs)` makes yours. A DS is a struct with optional
  declarations: `ExtraColorRole` and `derive_extra_colors`, extra variant enums with their
  defaults, and recipe functions (`button_recipe`, `toggle_recipe`, `badge_recipe`). Start
  from `ui/ymui/titan/external_ds_test.zig`.
- Tokens have three levels: primitive scale, semantic role, component token. Screen code
  names a role or a component token, never a raw number or a hex color.
- A control call: `try Ui.Button.show(cx, @src(), .{ .label = "Save" })`. In a loop add
  `.key`. Switch on the tagged-union `Response`; no bool pairs, no stored callbacks.
- Change one part: `.overrides = .{ .label = .{ ... } }`. Replace part content: `.slots`.
  Scope a change over a subtree: `const g = try cx.push_overrides(.{ ... }); defer
  cx.pop_overrides(g);`.

## 3. Write a component

1. `Options` struct: required fields first, defaults after, `key` for loops, `variant` and
   `size` as `?Enum = null` so the DS default and the scope apply.
2. `State` across frames: `cx.use_state(T, initial)` (or `use_keyed_state` with a tag). Never
   a global, never a field that holds a pointer into the tree.
3. `Parts`: a closed enum in `controls/catalog.zig`. `Slots` and `Overrides` derive from it.
4. Behavior from `ui/ymui/titan/base/` (press, toggle, selection, navigation, dismiss); the
   control never reads raw events.
5. Style from a recipe: base, variant, size, state, then overrides. Report state through
   `InteractionState`; the recipe decides the look.
6. `Response`: `union(enum)` or a closed enum of what happened this frame.
7. Export it, add a story, add a harness test, then run `zig build titan_index`.
8. L4 composed components (see `ui/app/components/status_card.zig` + `ymir_ds.zig`): call
   `cx.theme.resolve_custom(...)`, record provenance with `cx.core.runtime.inspector.record(...)`,
   open parts with `cx.core.open_part(...)`, and pass `const` pointers to `titan.parts.make_slot`.

### Add a screen to a route tree

`titan.route` keeps one instance of state for each page (`docs/titan/routes.md`; example:
`ui/ymui/titan/route/notes/`). The tree of ymir is `ui/app/routes.zig`. The old screens draw through
`ui/app/legacy.zig` until they become pages: to change one of them, use the folders of section 1.

1. Add one line to the tree, in the layout that contains the screen.
2. Make the file: `const Cx = app.Cx(@This());` and `draw`. Run `zig build check`. The compiler
   says what is missing and gives the line to write.
3. `Params` is the identity. If two values must have two states, the value is a parameter.
   If a change must keep the state (a filter, a tab), it is a field.
4. State is a field with a default. `saved` names what returns after a restart. Hover and
   animation stay in the control (`use_state`).
5. Host data comes from `load`. Its other inputs are in `Depends`. State keeps ids, not indices
   into `Data`, because `Data` can load again.
   An event changes that data in `receive`; the router keeps it while a load runs.
6. Open it with `cx.nav.go`, `cx.nav.open` or, in a layout, `cx.panel`. Never with a bool.
   At `error.NoPlace` from `cx.panel`, the layout says why.
7. What the page owns in a service, its `deinit` closes with `d.services` and `d.params`.

## 4. Levi styles

- `levi.Style` is a value built by chained calls:
  `levi.Style.flex_row().w_px(320).gap(.{ .px = 8 })`. Display: flex, block, grid, none;
  position: in flow or absolute. Lengths: px, percent, rem (a rem is one cell in the TUI).
- The store is struct-of-arrays with `SlotId` indices; the solver uses an explicit work stack,
  not recursion; text is sized by a measure callback with a cache key.

## 5. Frame budget

- 0 allocations per steady-state frame. Memory comes from configs at init; at the limit return
  `error.CapacityExceeded`. Count the whole need before the first write (the Levi spill
  compaction checks every live entry before it moves one).
- Caches (measure, node, scope, keyed state, recipe tables) are bounded and give the same
  result cold or warm.
- No idle frames: no input, no animation and no due timer means no frame.
- Never round a size in a component; `levi.round_tree` snaps edges from absolute positions to
  device pixels (cells in the TUI).

## 6. Test without a window

- Pure layout: build a `levi.LayoutStore`, `levi.solve`, read rects
  (`ui/ymui/levi/conformance_test.zig`).
- Frames: `titan.testing.TestHarness(App)`; query by role and accessible name (`Query`, not raw
  text nodes), act with `click` (returns `u32` frames), `key`, `type_text`, `scroll`, `resize`,
  `set_scale`; check with `h.expect` and a `Diagnostics`. Pass `.unit = .cell` / `metrics = .cells`
  for TUI harness runs.
- Time: `VirtualClock` and `TestScheduler` move only when the test calls `advance`;
  `h.advance` fires due tasks in time order and draws at each. `animation` checks curves and
  `expect_idle` proves a settled window sleeps.
- Equivalence: `oracle.expect_equivalent` (commands, hit zones, tab stops, a11y) for a cache or
  a second path (settle the cold frame first before comparing!). Matrix: `story.matrix` over
  variants and states.
- Iterate with `zig build check`; run the narrow filter (`test_ymui`/`test_app`) once when done.

## 7. Zig 0.18 traps seen in this code

- A struct made from an enum with `std.enums.EnumFieldStruct` needs an explicit default
  `@as(?T, null)` for optional fields; with no default, `.{}` does not compile, and `null`
  alone has the wrong type.
- Equal comptime types can give one id; a type id made from `@typeName` or a shared marker can
  collide or intern. `titan/state.zig` `type_id` puts a `var` in a struct that names `T` and
  asserts it, so each `T` gets its own address.
- Closed sets are enums and `switch`; text becomes an enum once at the edge
  (`std.meta.stringToEnum`) and an unknown word is an error there.
- A test that holds a key with one input driver releases it with that driver; a driver releases
  only the keys it pressed.

## 8. Before handoff

`zig build check -Dui=both`, `zig build layer_check`, `zig build titan_index -- --check`,
`zig build doc_check`, the narrow test filter, and `ymir-ui` (with captures) when pixels or
cells change.
