# Titan architecture

Titan is the UI stack of ymir: one tree of Zig code that draws both the terminal client (`ymir`)
and the desktop client (`ymir-gui`). This page gives the layers, the folder rules and the
places where new code goes. Design detail and the reasons behind each choice are in
`docs/design/levi.md` and `docs/design/titan-design-system.md`.

## Layers

Each layer imports only the layers below it. `zig build layer_check` (`tools/layer_lint.zig`)
scans `ui/` and fails on an import in the wrong direction; `zig build check` runs it quietly.

| Layer | Name | Folder | Owns |
|---|---|---|---|
| L0 | Platform | `ui/gui/`, `ui/tui/` | windows, terminal, input devices, GPU or cell output |
| L1 | Core | `ui/ymui/` (context, element tree, ids, events, primitives) | frames, hit tests, focus, the draw list (no generic widgets) |
| L2 | Levi | `ui/ymui/levi/` | layout only: style, solver, caches, snapping |
| L3 | Titan | `ui/ymui/titan/` (`controls/`, `overlays/`, `containers/`, `shell/`, `content/`, `layout/`, `route/`, `gallery/`) | tokens, recipes, behaviors, reusable controls, design systems, the router (`docs/titan/routes.md`) |
| L4 | App components | `ui/app/components/` and the app folders | ymir widgets built from Titan |
| L5 | Pages and layouts | `ui/app/` pages, layouts and state | screens, routes and app state |

Rules that keep the layers honest:

- Levi imports `std` and `builtin` only (`ui/ymui/levi/root.zig`). It has no events, no draw
  calls and no platform types. A layout question that needs text size goes through the
  measure callback, never through a font import.
- Titan imports Levi and the core. It never imports a platform folder or an app folder.
- `ui/ymui/kit/` is deleted: all generic reusable components live in `ui/ymui/titan/`
  (`controls/`, `overlays/`, `containers/`, `shell/`, `content/`, `layout/`, `gallery/`),
  while `ui/ymui/` keeps only L1 core primitives and never imports `titan`.
- App code (L4 and L5) imports `titan` and reaches the core only through what Titan
  re-exports. `tools/layer_lint_allow.zon` is empty and `ymir_app` does not import `ymui`,
  so direct core imports from `ui/app/` fail at compile time and in `zig build layer_check`.
- Every closed set (variant, part, state, size, role) is a Zig enum. Text is decoded once at
  the edge (theme file, settings) and is never compared inside a frame.

## TUI and GUI from one tree

A page is written once. The same element tree, styles and recipes run in both clients; only
the units and the output differ:

- The layout env (`levi.LayoutEnv`) carries the scale factor and the size of one rem. In the
  GUI a rem is logical pixels times user UI scale (`env.ui_scale`), with display DPI snapped later; in the TUI it is one cell, so every
  length resolves to whole cells.
- Tokens resolve per client: the same semantic role (for example a control height or an inset)
  has a pixel value and a cell value in the compiled theme.
- Snapping (`ui/ymui/levi/snap.zig`) rounds the edges to device pixels in the GUI and to cells
  in the TUI, so the two clients never disagree on which box owns an edge.
- Interaction comes in as the same core events. The input driver of the tests
  (`ui/ymui/sim.zig`) feeds both clients the same way.

## Folders for app code

New app UI goes in these folders under `ui/app/`. Create a folder when the first file needs it.

| Folder | What goes there | Imports |
|---|---|---|
| `components/` | an app widget used in two or more places (message card, tool row) | `titan` |
| `layouts/` | a page frame: sidebar and body, split panes, dialogs shells | `titan`, `components/` |
| `pages/` | one screen: settings page, chat page, run view | `titan`, `components/`, `layouts/`, `state/` |
| `state/` | app state for pages (selection, filters, view models), no drawing | core data only |
| `services/` | host link, images, background jobs; no drawing | core data, `state/` |
| `tests/` | tests of the whole app; the test of one file stays beside that file | all |

The folders read like the routes of a web framework:

| Folder | Holds |
|---|---|
| `pages/chat/` | the chat: `timeline/`, `composer/`, `ask/`, `subagents/` |
| `pages/diff/`, `files/`, `terminal/`, `source_control/`, `plan/`, `profiler/`, `requests/` | one panel or tab each |
| `pages/settings/`, `usage/`, `start/` | one screen each |
| `layouts/shell/` | panes, dock, tabs, title strip, toasts: they stay mounted while a page changes |
| `layouts/sidebar/`, `status/`, `overlays/` | the sidebar, the status row, and the palette, menus and dialogs |

`app.zig` is the root layout: it holds the state that lives longer than a page. A page keeps
its own files in its folder; a second page that needs one moves it to `components/`.

A page reads state and draws components; a component takes plain values and returns a
tagged-union response; state never imports a drawing module. A widget that every app needs
(a button, a menu, a tab bar) belongs in Titan, not in `components/`.

## Where to go next

- `docs/titan/levi.md`: the layout engine.
- `docs/titan/design-system.md`: tokens, recipes, parts, slots and keyed state.
- `docs/titan/components.md` and the generated `docs/titan/component-registry.md`: controls.
- `docs/titan/routes.md`: routes, layouts and pages (`titan.route`), and who owns which state.
- `docs/titan/testing.md`: windowless tests, the virtual clock and oracles.
- `docs/titan/performance.md`: the frame budget and how to measure it.
- `docs/titan/api-index.md`: one line per public Levi and Titan symbol.
- The agent skill `.agents/skills/titan/SKILL.md` sums up the rules for writing UI code.
