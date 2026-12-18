# Titan components

Titan controls are generic over a design system: each one is a type function of the DS spec
(`Button(Spec)`), reached through `titan.With(DS)` or the default `titan.ui`. The generated
`docs/titan/component-registry.md` lists every control with its options, variants, parts,
states, response and accessible role; read it before you open a control file.

## Catalog

| Control | File | Behavior | Role |
|---|---|---|---|
| Button | `ui/ymui/titan/controls/button.zig` | press | button |
| Toggle (switch) | `ui/ymui/titan/controls/toggle.zig` | press and toggle | toggle |
| Badge | `ui/ymui/titan/controls/badge.zig` | none | status |

`ui/ymui/titan/controls/catalog.zig` holds the closed sets that every DS shares: the part
enum of each control and the default variant enums. The folders `containers`, `content`,
`layout`, `overlays` and `shell` under `ui/ymui/titan/` are reserved for the next controls
(lists, menus, dialogs, tabs, the app shell); each starts as an empty root file.

## Use a control

```zig
const Ui = titan.ui; // or titan.With(MyDs)

fn draw(cx: *Ui.Context) !void {
    switch (try Ui.Button.show(cx, @src(), .{ .label = "Save", .variant = .primary })) {
        .pressed => save(),
        .hovered, .none => {},
    }
    _ = try Ui.Badge.show(cx, @src(), .{ .label = "beta", .variant = .accent });
}
```

- Every call takes `@src()`; in a loop it also takes `.key`, so each row has its own id and
  its own keyed state.
- The result is a tagged union (or a closed enum). Switch on it; there is no bool pair to
  read and no callback to store.
- Leave `variant` and `size` null to take the DS default and the scoped override.
- Change one part with `.overrides = .{ .label = .{ ... } }`; replace the content of a part
  with `.slots`.

## Add a control

1. Put the part enum (and the default variant enum, if any) in `catalog.zig`.
2. Write the control as `pub fn Name(comptime Spec: type) type` returning a struct with
   `Part`, `Variant`, `a11y_role`, `component_name`, `Response`, `Options` and `show`.
   `ui/ymui/titan/controls/button.zig` is the reference shape.
3. Build behavior from `ui/ymui/titan/base/`, style from a recipe, and keep state with
   `use_state`.
4. Export it from `ui/ymui/titan/controls/root.zig` and from `titan.With`.
5. Add a story case (`ui/ymui/titan/testing/story.zig`) and a harness test.
6. Run `zig build titan_index`: the registry and the API index pick the control up; the
   `doc_check` step fails until you do.
