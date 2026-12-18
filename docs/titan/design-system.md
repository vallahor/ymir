# Titan design systems

A design system (DS) is a Zig type that decides how Titan controls look. Titan ships a
default one; an app or a test can make its own without editing Titan. The design detail is in
`docs/design/titan-design-system.md`; this page is the working guide.

## Tokens

Tokens have three levels (`ui/ymui/titan/tokens/tokens.zig`):

1. Primitives: the raw scale (palette colors, the space steps, radii, type sizes).
2. Semantic tokens: roles such as surface, text, accent, border and focus ring. A role names
   a job, never a color.
3. Component tokens: control heights, insets and text roles per control size.

`tokens.CompiledTheme` is built once from a theme and the `ThemeEnv` (mode, density, contrast,
UI scale, rem size). A frame reads the compiled values and never parses a theme. Theme files
are decoded at the edge by the loader in `ui/ymui/titan/tokens/`; an unknown key is an error
there, not a silent default.

## Make a design system

A DS is a plain struct. Titan reads optional declarations from it and uses its defaults for
the rest (`ui/ymui/titan/ds.zig`):

```zig
const Acme = struct {
    pub const ExtraColorRole = enum(u8) { glow };
    pub fn derive_extra_colors(core: *const tokens.CompiledTheme) std.EnumArray(ExtraColorRole, tokens.Rgba) {
        return .init(.{ .glow = core.color(.accent_bg) });
    }
    pub const ButtonVariant = enum(u8) { primary, ghost };
    pub const default_button_variant: ButtonVariant = .primary;
    pub fn button_recipe() titan.recipes.ButtonRecipe(ExtraColorRole, ButtonVariant) {
        var r = titan.recipes.default_button_for(ExtraColorRole, ButtonVariant);
        r.variants.getPtr(.ghost).set(.root, .{ .fill = .{ .extra = .glow } });
        return r;
    }
};
const Ui = titan.With(Acme);
```

- `titan.With(DS)` checks the spec at comptime and gives the DS types: `Context`, `Theme`,
  `Button`, `Toggle`, `Badge`, `PartOverrides`, `PartSlots` and the scope types.
- `titan.ui` is `titan.With(titan.DefaultDesignSystem)`.
- Extra color roles, extra variants and custom recipes are comptime enums and tables: a wrong
  name fails the build, not the frame.
- `ui/ymui/titan/external_ds_test.zig` is a complete DS defined outside Titan, with a custom
  component; copy its shape when you start a new one.

## Recipes

A recipe (`ui/ymui/titan/recipe.zig`) maps variant, size, interaction state and part to a
style patch:

- `Recipe(Extra, Variant, Size, Part)` holds a base patch per part, a patch per variant and
  part, size rules and state rules. Patches merge in a fixed order: base, variant, size,
  state, then the caller overrides.
- `InteractionState` is a packed set of flags (hovered, active, focused, focus visible,
  selected, checked, indeterminate, open, invalid, loading, disabled). A recipe reacts to
  them; the control only reports them.
- Recipes are baked into tables at comptime or theme load. A frame looks the style up; it
  does not merge patches again for a state it saw before.

## Parts and slots

Each control names its parts with a closed enum in `ui/ymui/titan/controls/catalog.zig`
(for example a button has root, label, leading and trailing):

- `PartOverrides`: a struct with one optional style patch per part. Pass it as
  `.overrides = .{ .label = .{ ... } }` to change one part for one call.
- `PartSlots`: a struct with one optional slot per part. A slot draws its own content in the
  place of the default part content, with the resolved part style.
- Fields default to `null` (see the Zig note in `.agents/skills/titan/SKILL.md`), so an
  empty `.{}` changes nothing.

## Headless behaviors

The behaviors in `ui/ymui/titan/base/` are pure state machines with no style: press, toggle,
selection, list and grid navigation, focus trap, dismiss, drag and the overlay positioner.
A control combines one or more behaviors with a recipe. A new control reuses a behavior; it
never reads raw events itself.

## Keyed state

Controls keep state across frames in a keyed store (`ui/ymui/titan/state.zig`):

- `cx.use_state(T, initial)` returns a pointer to the state of the current element.
- `cx.use_keyed_state(T, tag, initial)` keeps more than one value of one type per element.
- The store keys a value by element id, a tag and the type id. Entries go in small and medium
  slabs sized at init; an entry not seen for a few frames is evicted.
- The element id comes from `@src()` and an optional `key`. In a loop, pass a key
  (`.key = .{ .number = index }`), or all rows share one state.

## Scoped overrides

`cx.push_overrides(.{ ... })` returns a guard; `cx.pop_overrides(guard)` ends the scope
(`ui/ymui/titan/scope.zig`). Inside, every control sees the override: theme or theme slot,
density, control size, disabled, default button variant and text style. Scopes nest up to a
fixed depth and pop in order; a wrong guard is a programmer error.

## A custom component

A component built on a DS follows the same shape as the shipped controls:

1. `Options` struct: required fields first, then defaults; a `key` for loops.
2. `Response`: a tagged union (or enum) of what happened this frame, never a bool pair.
3. Resolve the style with `cx.resolve` or `cx.resolve_custom`, open the root box with its
   semantic role and accessible label, and close it with `defer`.
4. Keep cross-frame data in `use_state`; keep nothing in globals.
5. Record the resolved parts with `cx.record` so the inspector and the tests see them.
