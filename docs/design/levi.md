# Levi Layout Engine — Architecture and Implementation Design (WP3)

Date: 2026-12-18 · Branch: `ymir/yw_e1dbc701e0627318` (base `283347368`) · Scope: WP3 design specification for `ui/ymui/levi/` and its cache/integration boundary with L1 Core (`ui/ymui/`) and L3 Titan (`ui/ymui/titan/`).

## Sources and Design References Inspected

All citations below were read directly in source. No external code, lookup tables, or test suites are copied; Levi is specified and implemented in pure Zig from the CSS Box, Flexbox Level 1, Grid Level 1, Box Alignment Level 3, and Sizing Level 3 specifications and observed reference behavior.

- **Prompt & audit:** `.ymir/local/prompts/titan-prompt.md` (§1, §2, §2c, §3.1–3.5, §7.1), `.ymir/local/runs/yw_30e570222645b54a/out/ymui-gap-audit.md` (part A3).
- **Existing Zig layout & caches:** `ui/ymui/clay.zig`, `ui/ymui/clay.c`, `ui/ymui/element.zig`, `ui/ymui/context.zig` (`:155-200`, `:479-527`, `:1075-1095`, `:1460-1500`, `:1648-1678`, `:1780-2010`), `ui/ymui/metrics.zig`, `ui/ymui/id.zig`, `ui/ymui/renderer.zig`, `ui/ymui/layer.zig`, `ui/ymui/view.zig`, `ui/ymui/grid_layout.zig`, `ui/ymui/kit/{List,MeasuredList,ScrollArea}.zig`, `ui/gui/measure_cache.zig` (`:140-343`), `ui/gui/cache_oracle.zig` (`:1-110`).
- **Build & licensing files:** `build.zig` (`:1374-1392`, `:1793`, `:1914`, `:2028`, `:2038`, `:2274-2285`), `build.zig.zon` (`:161-165`), `tools/release/plan.zig` (`:314`, `:534`), `THIRD_PARTY.md`, `README.md`.
- **Read-only external design references:**
  - **Rune `crates/rune-layout`** (`https://github.com/anomalyco/rune`, rev `f993510d`): `src/lib.rs:1-82`, `src/store/mod.rs:1-130`, `src/store/slot.rs:1-95`, `src/store/commit.rs:1-55`, `src/style/mod.rs:1-120`, `src/style/cold.rs:1-95`, `src/cache/mod.rs:1-105`, `src/length/grid.rs:1-80`, `src/solver/mod.rs:1-130`, `src/scratch/mod.rs:1-100`.
  - **GPUI** (`https://github.com/zed-industries/gpui`, rev `272c7ad7bb4a`): `crates/gpui/src/taffy.rs:142-385`, `style.rs:136-166`, `util.rs:130-161`, `view.rs:36-55,245-270`, `window.rs:4519-4560,4594-4630,5865-5916`, `window/replay.rs:9-85`, `elements/container_query.rs:1-35`.

---

## 1. Context & Layer Boundary

### 1.1 Strategic Decisions

Per `titan-prompt.md` (§1, §2, §2c, §3):

1. **100% native Zig:** Levi lives under `ui/ymui/levi/` with zero C dependencies, zero Rust crates, and zero external solver libraries.
2. **Levi replaces Clay:** Clay 0.14 (`ui/ymui/clay.zig`, `ui/ymui/clay.c`) rebuilds and resolves the entire tree every frame (`ui/ymui/context.zig:1799-1919`) and lacks weighted grow/shrink, `flex_wrap`, `space-*` distribution, `align_self`, baseline alignment, margins, CSS Grid, intrinsic sizing, and cross-frame caching (`ymui-gap-audit.md:70-104`). Levi retains every layout capability Clay provides today, closes all 13 identified gaps, adds multi-layer caching, and retires Clay atomically in WP5b.
3. **Bounded CSS scope (§2c):** Levi implements the CSS box, block, flexbox, grid, absolute-positioning, overflow, min/max, aspect-ratio, margin, and intrinsic-size model required by desktop and terminal applications. Elements receive explicit `levi.Style` values; text styles inherit down the UI tree in Titan; there are no CSS selectors, no cascade, no CSS floats, and no HTML table layout.

### 1.2 Layer Model and Import Invariants

Layers are strictly acyclic; a layer may import only the layers allowed below it (`titan-prompt.md` §2). The WP2 Zig build check enforces these rules during `zig build check`.

| Layer | Path | Responsibilities | Allowed Importers |
|---|---|---|---|
| **L0 Platform** | `ui/gui/`, `ui/tui/` | SDL3 window/input/GPU/software renderer, fonts, a11y bridge, terminal I/O, headless runner | Entry points only |
| **L1 Core** | `ui/ymui/` (core files) | `Context`, `Id`, events, focus, render command contract (`command.zig`), text wrap/edit, scroll state, state slots, zones | L3 Titan only |
| **L2 Levi** | `ui/ymui/levi/` | Pure layout engine: `Style`, hot/cold SoA `LayoutStore`, iterative Flex/Block/Grid/OOF solver, intrinsic sizing, device-pixel snapping, Layer 1 & 2 caches | **L1 Core and L3 Titan only** |
| **L3 Titan** | `ui/ymui/titan/` | Headless behaviors, design-system machinery, generic components, floating/z-index/clip/scroll/border layering, Layer 3 subtree cache, Layer 4 virtual lists (`titan/layout/`) | L4 App components and L5 Screens |
| **L4 App Components** | `ui/app/components/` | Ymir design system (tokens, recipes, composed domain widgets) | L5 Screens |
| **L5 Screens** | `ui/app/` | Ymir layouts and pages (imports only `titan` and `ui/app/components/`) | Entry points only |

### 1.3 Purity Contract for `ui/ymui/levi/`

`ui/ymui/levi/` obeys five hard invariants:

- **Zero rendering imports:** no `command.zig`, colors, corners, borders-to-paint, shadows, or GPU/SDL/TUI types.
- **Zero event/input/focus/a11y imports:** no pointer routing, keyboard state, or accessibility trees.
- **Zero platform or OS imports:** only `std` (math, memory, hash, debug assertions) and an optional thin scalar `Id` (`u64`) handle.
- **Zero heap allocations per frame in steady state:** all node pools, cold pools, child arenas, scratch stacks, and caches are pre-allocated or grown once to a bounded high-water mark before steady-state frames.
- **Standalone testability:** `ui/ymui/levi/` compiles and passes its entire unit, conformance, and zero-allocation test suite with `-Dui=none` and no renderer linked.

### 1.4 Dual-Unit Support (GUI Pixels and TUI Cells)

Both GUI and TUI frontends share one layout engine through `ui/ymui/metrics.zig` (`Unit = enum(u8) { cell, pixel }` at `metrics.zig:9`) and `ui/ymui/renderer.zig:1-100`:

| Aspect | GUI (`Metrics.unit == .pixel`) | TUI (`Metrics.unit == .cell`) |
|---|---|---|
| Layout coordinate unit | Logical pixels (`f32`) | Terminal character cells (`f32`, integer-valued) |
| `scale_factor` (`density`) | Physical pixels per logical point (`metrics.density`, e.g., `1.0`, `1.25`, `1.5`, `2.0`; `metrics.zig:199`) | `1.0` (snaps every resolved edge to exact integer cells) |
| `rem_px` (scale unit base) | Derived from `metrics.line` (`16.0 * (metrics.line / 20.0)` so `1.0 rem == 16 px` at default scale `1.0`, scaling linearly with UI scale; `metrics.zig:309`) | `1.0` (`1.0 rem == 1` cell, matching `metrics.line == 1` at `metrics.zig:269`) |
| Border width in layout | `0` when `overlay_border` or `!reserve_border`; `metrics.border(kind)` otherwise (`element.zig:187-195`) | Always reserved (`1` cell) when `border != .none` so box-drawing borders never overwrite cell text (`element.zig:176-180`) |
| Leaf text measure | Shaped font advances + line height + first baseline ascent (`measure_cache.zig:292`) | `wcwidth` cell columns × wrapped lines; `first_baseline = 0` (top of first cell row) |

---

## 2. Feature Matrix & Gap Closure (3.1)

### 2.1 Clay 0.14 Capability Preservation Matrix

Every capability verified in `ui/ymui/clay.zig:40-163`, `ui/ymui/element.zig:27-195`, and `ui/ymui/context.zig:1788-1919` maps cleanly to Levi (L2) or Titan/Core (L1/L3):

| Clay 0.14 Capability | Current Source | Owner After Migration | Exact Mapping |
|---|---|---|---|
| Sizing `fit` / `grow` / `percent` / `fixed` + `min` / `max` | `clay.zig:50-60`, `element.zig:30-40,151-174` | **L2 Levi** | Exact Clay-compat lowering (`element.zig:151-174`): `fixed(v)` → `Dimension.px(v)` **plus** `min = Dimension.px(v)`, `max = Dimension.px(v)`, and `flex_shrink = 0` on the main axis (so fixed boxes never shrink on overflow, matching `element.zig:156`); `fit` (+ `min`, `max`) → `Dimension.auto`, `flex_grow = 0`, `flex_shrink = 1`, `flex_basis = .auto`, explicit `min = .px(min)` (default `.px(0)`, overriding CSS `min: auto` = `min_content`), `max = if (max > 0) .px(max) else .auto`; `grow` (+ `min`, `max`) → `min = .px(min)` (default `.px(0)`), `max = if (max > 0) .px(max) else .auto`, and: (a) on a root node (no parent flex container) `Dimension.percent(1.0)` (fills viewport up to `max`); (b) on a child's main axis `Dimension.auto`, `flex_grow = 1`, `flex_shrink = 1`, `flex_basis = .px(0)`; (c) on a child's cross axis `Dimension.percent(1.0)` with `align_self = .auto` when `max > 0` inside a parent with non-start cross alignment (`center`/`end`, preserving parent alignment of the max-clamped box instead of CSS `stretch` pinning it to `flex_start`), otherwise `Dimension.auto` with `align_self = .stretch`; `percent(p)` → `Dimension.percent(p)`, `flex_grow = 0`, `flex_shrink = 0`, `min = .px(0)`. |
| Direction `left_to_right`, `top_to_bottom` | `clay.zig:47`, `element.zig:27` | **L2 Levi** | `FlexDirection.row`, `FlexDirection.column` (plus `row_reverse`, `column_reverse`). |
| `child_gap` & per-edge `padding` | `clay.zig:62-70`, `element.zig:82-98` | **L2 Levi** | `gap_x`, `gap_y` (`Length`); `padding: Edges(Length)` (`left, right, top, bottom`). |
| Child alignment (`left`/`center`/`right` × `top`/`center`/`bottom`) | `clay.zig:48-52`, `element.zig:28,116-117` | **L2 Levi** | Mapped by axis to `justify_content` (main axis) and `align_items` (cross axis): `start` → `.flex_start`, `center` → `.center`, `end` → `.flex_end`. Clay's default cross alignment is `top`/`left` (`.flex_start`, not CSS `.stretch`), so the Clay-compat adapter sets `align_items = .flex_start` and promotes cross-axis `grow` children via `align_self = .stretch`. |
| `aspect_ratio` | `clay.zig:86,155` | **L2 Levi** | `aspect_ratio: ?f32` (`width / height`, stored in `BoxCold`), applied during definite/intrinsic size resolution before min/max clamping. |
| Floating elements (attach points, `offset`, `expand`, `attach_to`, `clip_to`, `z_index`) | `clay.zig:89-115`, `layer.zig:22-44` | **L3 Titan + L1 Core** (sizing via **L2 Levi**) | See §2.2.1. |
| Clip & scroll (`clip.horizontal`, `clip.vertical`, `child_offset`) | `clay.zig:119-123`, `context.zig:479-527,1943-1995` | **L2 Levi** (overflow & content size) + **L3 Titan/L1** (scroll offset & scissor) | See §2.2.2. |
| Borders (`BorderWidth`, `between_children`, `BorderElementConfig`) | `clay.zig:125-133`, `element.zig:90-115,178-195` | **L2 Levi** (box-model border inset) + **L3 Titan/L1** (stroke painting) | See §2.2.3. |
| Corner radii (`CornerRadius`) | `clay.zig:40-45`, `element.zig:109-110` | **L3 Titan / L1 Core** | Pure paint attribute attached to element metadata; never enters Levi. |
| Render command stream (`Clay_RenderCommandArray`) | `clay.zig:165-260`, `context.zig:1941-2010` | **L1 Core / L3 Titan** | Emitted directly from post-layout tree traversal using Levi `BoxLayout` rects. See §2.2.4. |

### 2.2 How Titan and L1 Layer Non-Layout Concerns on Top of Levi

Keeping Levi strictly geometry-only eliminates Clay's C-struct coupling (`ui/ymui/clay.c:9-121`) while preserving every visual and interaction contract:

#### 2.2.1 Floating Layers, Attach Points, and `z_index`

Clay couples floating popovers, menus, modals, and tooltips into the C layout pass (`clay.zig:89-115`, `layer.zig:1-44`). Under Levi + Titan:

1. **Independent layout root:** Each deferred layer (`toast`, `menu`, `modal`, `tooltip`, `drag_preview` from `layer.zig:22-43`) is registered in L1/L3 with its `Layer`, `z_index`, `AttachTo` (`parent`, `element_with_id`, `root`), `FloatingAttachPoints` (9-point grid `left_top`..`right_bottom`), `offset`, `expand`, `clip_to`, and `pointer_capture_mode`. Levi solves the floating subtree as a separate root under viewport constraints (or anchor-derived constraints when `expand` / match-width is requested).
2. **Anchor placement in Titan:** After Levi solves the page root and floating roots, Titan computes the floating root's screen origin from the target anchor's resolved `BoxRect` (`attach_points.parent` minus `attach_points.element` plus `offset`, optionally clamped to viewport or `clip_to = .attached_parent` bounds), then translates the floating root's command/hit subtree by that origin.
3. **Z-order & occlusion:** Titan sorts floating roots stably by `(z_index, declaration_order)`, emits their render command slices after the page tree, and populates `ctx.occluders` (`context.zig:1930-1938`) for hit-test blocking and modal Tab traps.

#### 2.2.2 Clip and Scroll Containers

In Clay, changing `scroll_offset` mutated `Clay_ClipElementConfig.child_offset` (`clay.zig:122`) and forced a full layout recompute every scroll tick (`context.zig:1798-1799`). In Levi + Titan:

- **Levi's role:** Levi reads `overflow_x` and `overflow_y` (`visible | clip | hidden | scroll`). Any axis with `overflow != .visible` makes the node a scroll/clip container with automatic minimum size `0` (CSS Flexbox §4.5, preventing overflowing children from pushing out the viewport). Levi writes both the outer border box (`BoxRect`) and the unclipped child extent (`BoxExtra.content_width`, `BoxExtra.content_height`).
- **Titan/L1's role:** Scroll offsets live in `scroll.zig` / `titan/layout/ScrollArea.zig`, outside Levi. During post-layout command and hit-zone emission, Titan clamps `scroll_offset` to `[0, max(0, content_size - inner_viewport)]`, emits `scissor_start` / `scissor_end` around the clipped inner box, exports `command.ScrollHints` (`context.zig:1943-1995`), and shifts descendant paint/hit origins by `(-scroll_x, -scroll_y)`. **Result:** scrolling a container translates commands without dirtying Levi layout nodes.

#### 2.2.3 Borders and Corner Radii

- `element.zig:176-195` distinguishes layout-reserving borders (cell borders, default framed controls) from decorative overlay pixel borders (`overlay_border = true` or `reserve_border = false`).
- L1/L3 resolves `BorderKind` + `Sides` + `reserve_border` into `levi.Style.border: Edges(Length)` (`0` for non-reserving edges). Levi includes `border + padding` in `BoxRect.inset = [left, top, right, bottom]` so content boxes never collide with cell or framed borders.
- Painting of `border` (including `between_children` dividers, dashed strokes via `border_dash`, and per-corner `corner_radius`) happens purely during L1/L3 command emission from `BoxRect`.

#### 2.2.4 Render Command Emission

Instead of calling `Clay_EndLayout` and translating `Clay_RenderCommandArray` (`context.zig:1919-2010`), `Context.end_observed` runs:

1. `levi.solve(root_slot, viewport_size, scale_factor, rem_px, measure_ctx)` (timed under `.levi` observer zone).
2. `levi.solve(...)` for each active deferred floating layer root.
3. Single iterative pre-order/post-order walk over the frame's visual element list (`[]ElementRecord`) reading `levi.box(slot)` to emit `ctx.commands` (`rectangle`, `border`, `text`, `image`, `scissor_start`/`scissor_end`, `custom` popup shadow & shimmer), populate hit-test targets and `ScrollHints`, and splice any cached Layer 3 subtrees (§5.3).

### 2.3 Closing All 13 Missing Layout Features

Each gap from `ymui-gap-audit.md:87-104` and `titan-prompt.md` §3.1 is closed natively inside `ui/ymui/levi/` (plus thin Titan wrappers for container queries):

| # | Feature | Prio | Levi Design & CSS Spec Behavior |
|---|---|---|---|
| **1** | **Weighted `flex_grow` / `flex_shrink` + `flex_basis`** | P1 | Replaces Clay's unweighted `grow` (`clay.zig:55-58`, `element.zig:154`). Implements CSS Flexbox §9.2 & §9.7: compute flex base size from `flex_basis` (`auto \| content \| px \| percent \| rem`) → hypothetical main size clamped by min/max → iterative freeze-and-redistribute loop distributing positive free space by `flex_grow` weights and negative free space by scaled shrink factor `flex_shrink * inner_flex_basis`, freezing violated items each pass until convergence (guaranteed `<= N` iterations). |
| **2** | **`flex_wrap` + `align_content`** | P1 | `FlexWrap = { no_wrap, wrap, wrap_reverse }` collects items into contiguous `FlexLineRange` slices in `SolverScratch` (CSS Flexbox §9.3) whenever `line_main + gap + item_outer_main > container_avail_main` (always placing at least one item per line). Multi-line containers distribute cross-axis free space across lines using `AlignContent = { flex_start, flex_end, center, stretch, space_between, space_around, space_evenly }` (CSS Flexbox §9.6). |
| **3** | **Justify `space_between`, `space_around`, `space_evenly`** | P1 | `JustifyContent = { flex_start, flex_end, center, stretch, space_between, space_around, space_evenly }`. Free main-axis space remaining after `auto` margins and explicit `gap` is distributed according to CSS Box Alignment §5.2: `space_between` splits between `k - 1` gaps (falls back to `flex_start` when `k <= 1` or space `< 0`); `space_around` gives `s / 2k` at outer edges and `s / k` between items; `space_evenly` gives `s / (k + 1)` everywhere. |
| **4** | **`align_self` + `stretch`** | P1 | Each child carries `AlignSelf = { auto, flex_start, flex_end, center, baseline, stretch }`; `.auto` inherits parent `align_items`. Under `.stretch`, an item with `auto` cross-size and no `auto` cross-margins expands to `clamp(line_cross - cross_margins, min_cross, max_cross)` before final layout (CSS Flexbox §9.4). |
| **5** | **Baseline alignment** | P1 | Leaf text measurement returns `first_baseline: f32` (distance from border-box top to first typographic baseline; `NaN` if absent). Containers propagate a synthesized `first_baseline` upward (from baseline-aligned children in row flex, first in-flow child in col flex/block/grid, or border-box bottom fallback per CSS Flexbox §9.4 / Box Alignment §9). Items with `align_self == .baseline` and no `auto` cross-margins align their baselines to `max_ascent` on the flex line (matching `rune-layout/src/scratch/mod.rs:73-77`). |
| **6** | **Margins including `auto`** | P2 | `margin: Edges(LengthAuto)` stored in `BoxCold` (0 bytes for nodes with zero margins). In Flex: `auto` main margins absorb positive free space before `justify_content`; `auto` cross margins center (both `auto`) or push to opposite edge (one `auto`) overriding `align_self` (CSS Flexbox §8.1). In Block: `auto` horizontal margins center definite-width children; adjacent vertical margins between in-flow block siblings collapse (`max(pos) + min(neg)` when both positive/negative) respecting padding/border/overflow barriers. In Grid: `auto` margins align within the item's grid area. |
| **7** | **Absolute position with insets** | P2 | `Position = { static, relative, absolute }` (default `.static`) with `inset: Edges(LengthAuto)` (`top, right, bottom, left`) in `BoxCold`. An `.absolute` node is excluded from in-flow flex/block/grid sizing and resolved against the padding box of its **nearest positioned ancestor** (`position != .static`, or the layout root if none). Intermediate `.static` wrappers do not form containing blocks; the iterative solver routes OOF descendants up to their nearest positioned ancestor's `oof_resolve` phase (§4.2). Supports 0-, 1-, or 2-edge constraints per axis (both edges definite → stretched size unless explicit width/height; one edge definite → anchored; both `auto` → hypothetical static position). Distinct from Titan floating layers (§2.2.1), which break out of clips and re-order by global `z_index`. |
| **8** | **`display: none` (state preserved) + `display: block`** | P2 | `Display = { flex, block, grid, none }`. `.none` keeps the element's `Id`, retained `state.zig` slots, and Levi `SlotId` alive (no state eviction when toggling visibility), sets `BoxRect = ZERO`, skips solving children, and excludes the node from parent flex/grid item counts and gaps. `.block` runs iterative CSS Block flow (`solver/block.zig`): vertical stacking, `auto` width fills available container width minus horizontal margins, `%` heights resolve against definite parent heights, vertical margin collapsing. |
| **9** | **CSS Grid (WP6)** | P1 (named areas P2) | Full CSS Grid Level 1 iterative solver (superseding fixed-track `ui/ymui/grid_layout.zig:1-80`): track functions `px`, `%`, `fr`, `auto`, `min_content`, `max_content`, `minmax(min, max)`, `fit_content(px\|%)`, `repeat(N, tracks)`, `repeat(auto_fill, tracks)`, `repeat(auto_fit, tracks)` (collapsing empty auto-fit tracks); independent `row_gap` and `col_gap`; explicit line (positive/negative 1-based) and `span N` placement (`grid_row`, `grid_column`); `grid_auto_flow` (`row`, `column`, `row_dense`, `column_dense`) cursor placement; implicit `grid_auto_rows` / `grid_auto_columns`; `justify_items` / `justify_self` + `align_items` / `align_self`; CSS Grid §11 track sizing (initialize → resolve intrinsic → maximize → expand `fr` → stretch `auto`). **Named areas (P2):** comptime-validated `GridAreas` helper translates area enum tags into exact `(row_start..row_end, col_start..col_end)` integer `GridPlacement`s before entering `levi.Style` — zero strings in the solver. |
| **10** | **`min_content` & `max_content` intrinsic sizes** | P1 | `AvailableSpace = union(enum) { definite: f32, min_content, max_content }` and `Dimension` variants `.min_content`, `.max_content`, `.fit_content_px`, `.fit_content_percent`. Probed bottom-up in `RunMode.compute_size` (using cached entries in `NodeCache` and Layer 1 measure cache) without mutating final `BoxRect`s. |
| **11** | **`rem`-like scale units mapped to `ui/ymui/metrics.zig`** | P2 | `Length.rem(f32)` (and `Dimension.rem(f32)` / `LengthAuto.rem(f32)`) resolves at layout entry by multiplying by `levi.LayoutEnv.rem_px`. `levi.LayoutEnv` (`{ scale_factor: f32 = 1.0, rem_px: f32 = 16.0 }`) is a pure POD struct inside `ui/ymui/levi/` with zero external imports; L1/L3 constructs it via `Metrics.to_layout_env(m: *const Metrics) levi.LayoutEnv` in `ui/ymui/metrics.zig` (setting `rem_px = if (m.unit == .cell) 1.0 else 16.0 * (m.line / 20.0)`, `metrics.zig:269,309`). In addition, the Titan style builder exposes `.space(metrics.Space)` and `.control_h(metrics.ControlSize)` helpers that lower directly to resolved `px` / cell values from `metrics.zig:324-350`. |
| **12** | **Device-pixel snapping in layout (`scale_factor`)** | P1 | Replaces paint-only snapping (`ymui-gap-audit.md:101`). Levi solves in unrounded `f32` logical coordinates (preventing drift inside flex/grid fractions) and executes a dedicated top-down cumulative edge-rounding pass (`round_tree`, cf. `gpui/src/util.rs:140-161`, `gpui/src/taffy.rs:157-162`): for each node with unrounded absolute origin `(abs_x, abs_y)` and size `(w, h)`, snap `x0 = round_dp(abs_x, s)`, `x1 = round_dp(abs_x + w, s)`, `snapped_x = x0 / s`, `snapped_w = (x1 - x0) / s` (same for `y, h`), where `round_dp(v, s) = round_half_toward_zero(v * s)`. Adjacent siblings share `x1 == next.x0`, guaranteeing zero 1-device-pixel seams at `1.25x` / `1.5x` / `2.0x` HiDPI and exact integer cells at `s = 1.0` in TUI. Border strokes use `max(1.0, round_dp(w, s)) / s` when `w > 0`. |
| **13** | **Container queries (P2)** | P2 | Two-phase size-contained element `titan.container_query(id, style, body)` modeled on `gpui/src/elements/container_query.rs:1-35`: Levi marks the container node `contain_size = true` so its size depends strictly on its own style + parent constraints (children do not influence it). Once the outer pass resolves `BoxRect`, Titan invokes `body(resolved_inner_size)` to build the responsive child subtree and runs a bounded local Levi solve inside that definite box. |

---

## 3. Style Model (`levi.Style`) & Builder (3.2)

### 3.1 Closed Enums and Value Types

Every closed set in `ui/ymui/levi/style.zig` is a compact Zig enum (zero strings, rejected at compile time if invalid):

```zig
pub const Display = enum(u2) { flex, block, grid, none };
pub const FlexDirection = enum(u2) { row, column, row_reverse, column_reverse };
pub const FlexWrap = enum(u2) { no_wrap, wrap, wrap_reverse };
pub const Position = enum(u2) { static, relative, absolute };
pub const BoxSizing = enum(u1) { border_box, content_box };
pub const Overflow = enum(u2) { visible, clip, hidden, scroll };

pub const JustifyContent = enum(u3) {
    flex_start,
    flex_end,
    center,
    stretch,
    space_between,
    space_around,
    space_evenly,
};

pub const AlignItems = enum(u3) {
    stretch,
    flex_start,
    flex_end,
    center,
    baseline,
};

pub const AlignSelf = enum(u3) {
    auto,
    stretch,
    flex_start,
    flex_end,
    center,
    baseline,
};

pub const AlignContent = enum(u3) {
    stretch,
    flex_start,
    flex_end,
    center,
    space_between,
    space_around,
    space_evenly,
};

pub const GridAutoFlow = enum(u2) { row, column, row_dense, column_dense };

pub const Length = union(enum(u2)) {
    px: f32,
    percent: f32, // 0.0..1.0 (matches element.zig:36)
    rem: f32,

    pub const zero: Length = .{ .px = 0 };
};

pub const LengthAuto = union(enum(u2)) {
    auto,
    px: f32,
    percent: f32,
    rem: f32,
};

pub const Dimension = union(enum(u3)) {
    auto,
    px: f32,
    percent: f32,
    rem: f32,
    min_content,
    max_content,
    fit_content_px: f32,
    fit_content_percent: f32,
};

pub fn Edges(comptime T: type) type {
    return struct {
        left: T,
        right: T,
        top: T,
        bottom: T,

        pub fn all(v: T) @This() {
            return .{ .left = v, .right = v, .top = v, .bottom = v };
        }
        pub fn xy(x: T, y: T) @This() {
            return .{ .left = x, .right = x, .top = y, .bottom = y };
        }
    };
}
```

Grid track and placement value types (compact, allocation-free, zero strings; cf. `rune-layout/src/length/grid.rs:10-80`):

```zig
pub const TrackTag = enum(u8) {
    fixed,
    percent,
    fr,
    auto,
    min_content,
    max_content,
    fit_content_px,
    fit_content_percent,
};

/// 12-byte CSS Grid track sizing function: minmax(min, max).
pub const GridTrack = extern struct {
    min_val: f32 = 0,
    max_val: f32 = 0,
    min_tag: TrackTag = .auto,
    max_tag: TrackTag = .auto,
    _pad: u16 = 0,

    pub const auto: GridTrack = .{};
    pub fn px(v: f32) GridTrack {
        return .{ .min_val = v, .max_val = v, .min_tag = .fixed, .max_tag = .fixed };
    }
    pub fn percent(p: f32) GridTrack {
        return .{ .min_val = p, .max_val = p, .min_tag = .percent, .max_tag = .percent };
    }
    pub fn fr(share: f32) GridTrack {
        return .{ .min_val = 0, .max_val = share, .min_tag = .auto, .max_tag = .fr };
    }
    pub fn minmax(min_tag: TrackTag, min_v: f32, max_tag: TrackTag, max_v: f32) GridTrack {
        return .{ .min_val = min_v, .max_val = max_v, .min_tag = min_tag, .max_tag = max_tag };
    }
};
comptime {
    std.debug.assert(@sizeOf(GridTrack) == 12);
}

pub const RepeatKind = enum(u8) { count, auto_fill, auto_fit };

pub const TrackComponent = union(enum) {
    single: GridTrack,
    repeat: struct {
        kind: RepeatKind,
        count: u16 = 1, // ignored for auto_fill/auto_fit
        tracks: []const GridTrack,
    },
};

/// Compact 4-byte line placement (auto, 1-based +/- line index, or span N).
pub const GridPlacement = bitpack struct(u32) {
    kind: enum(u2) { auto, line, span } = .auto,
    value: i30 = 0, // 1-based line (negative counts from end) or positive span count
};
comptime {
    std.debug.assert(@sizeOf(GridPlacement) == 4);
}

pub const GridLine = struct {
    start: GridPlacement = .{},
    end: GridPlacement = .{},
};
```

### 3.2 Authoring Struct (`levi.Style`)

Titan components and app screens construct plain stack-allocated `levi.Style` structs with zero-cost defaults (`const s: levi.Style = .{};`):

```zig
pub const Style = struct {
    display: Display = .flex,
    direction: FlexDirection = .row,
    wrap: FlexWrap = .no_wrap,
    position: Position = .static,
    box_sizing: BoxSizing = .border_box,
    overflow_x: Overflow = .visible,
    overflow_y: Overflow = .visible,
    contain_size: bool = false,

    justify_content: JustifyContent = .flex_start,
    align_items: AlignItems = .stretch,
    align_self: AlignSelf = .auto,
    align_content: AlignContent = .stretch,
    justify_items: AlignItems = .stretch,
    justify_self: AlignSelf = .auto,

    width: Dimension = .auto,
    height: Dimension = .auto,
    min_width: Dimension = .auto,
    min_height: Dimension = .auto,
    max_width: Dimension = .auto,
    max_height: Dimension = .auto,

    padding: Edges(Length) = .all(.zero),
    border: Edges(Length) = .all(.zero),
    margin: Edges(LengthAuto) = .all(.{ .px = 0 }),
    inset: Edges(LengthAuto) = .all(.auto),

    gap_x: Length = .zero,
    gap_y: Length = .zero,

    flex_grow: f32 = 0,
    flex_shrink: f32 = 1,
    flex_basis: Dimension = .auto,
    aspect_ratio: ?f32 = null,
    order: i16 = 0,

    // Grid container & item properties (empty slices = 0 cold allocation)
    grid_template_cols: []const TrackComponent = &.{},
    grid_template_rows: []const TrackComponent = &.{},
    grid_auto_cols: []const GridTrack = &.{},
    grid_auto_rows: []const GridTrack = &.{},
    grid_auto_flow: GridAutoFlow = .row,
    grid_col: GridLine = .{},
    grid_row: GridLine = .{},
};
```

### 3.3 Hot / Cold SoA Representation Inside `LayoutStore`

Storing the full authoring `levi.Style` per node would bloat per-node cache footprint (~240+ bytes). Following the two-tier architecture studied in `rune-layout/src/style/mod.rs:46-66` and `style/cold.rs:1-95` — adapted to pure Zig arena indices with **zero reference counting and zero heap allocation per frame** — `LayoutStore.sync_node` packs `levi.Style` into a **48-byte `HotStyle`** plus two optional flat cold pools (`BoxColdPool` and `GridColdPool`).

#### `HotStyle` (48 Bytes Exact, 4-Byte Aligned)

```zig
pub const ColdIndex = enum(u32) { none = std.math.maxInt(u32), _ };
pub const GridIndex = enum(u32) { none = std.math.maxInt(u32), _ };

/// 2-bit inline tag for width, height, min_w, min_h, max_w, max_h, gap_x, gap_y.
/// `.cold` spills `.rem`, `.min_content`, `.max_content`, `.fit_content_*`, or values
/// outside exact `f16` range into `BoxCold.overflow_sizes`.
pub const InlineDimTag = enum(u2) { auto, px, percent, cold };

pub const LenTags = bitpack struct(u16) {
    width: InlineDimTag = .auto,
    height: InlineDimTag = .auto,
    min_w: InlineDimTag = .auto,
    min_h: InlineDimTag = .auto,
    max_w: InlineDimTag = .auto,
    max_h: InlineDimTag = .auto,
    gap_x: InlineDimTag = .px,
    gap_y: InlineDimTag = .px,
};

pub const BoxFlags = bitpack struct(u8) {
    display: Display = .flex,
    direction: FlexDirection = .row,
    wrap: FlexWrap = .no_wrap,
    position: Position = .static,
};

pub const FlowFlags = bitpack struct(u8) {
    overflow_x: Overflow = .visible,
    overflow_y: Overflow = .visible,
    /// Bit i = 1 means padding[i] is `.percent`; 0 means `.px`.
    /// `.rem` or non-f16 padding sets `cold_flags.has_overflow_sizes`.
    pad_pct_mask: u4 = 0,
};

pub const AlignFlags = bitpack struct(u16) {
    justify_content: JustifyContent = .flex_start,
    align_items: AlignItems = .stretch,
    align_self: AlignSelf = .auto,
    align_content: AlignContent = .stretch,
    box_sizing: BoxSizing = .border_box,
    basis_is_zero: bool = false,
    contain_size: bool = false,
    _reserved: u1 = 0,
};

pub const ColdFlags = bitpack struct(u16) {
    has_margin: bool = false,
    has_inset: bool = false,
    has_border: bool = false,
    has_aspect: bool = false,
    has_exact_flex: bool = false,
    has_flex_basis: bool = false,
    has_grid_placement: bool = false,
    has_grid_align: bool = false,
    has_overflow_sizes: bool = false,
    has_order: bool = false,
    has_rem: bool = false,
    _reserved: u5 = 0,
};

pub const HotStyle = extern struct {
    width_val: f32 = 0,            // bytes 0..4
    height_val: f32 = 0,           // bytes 4..8
    min_w_f16: f16 = 0,            // bytes 8..10
    min_h_f16: f16 = 0,            // bytes 10..12
    max_w_f16: f16 = 0,            // bytes 12..14
    max_h_f16: f16 = 0,            // bytes 14..16
    pad_f16: [4]f16 = .{ 0, 0, 0, 0 }, // bytes 16..24 (left, right, top, bottom)
    gap_x_f16: f16 = 0,            // bytes 24..26
    gap_y_f16: f16 = 0,            // bytes 26..28
    flex_grow_f16: f16 = 0,        // bytes 28..30
    flex_shrink_f16: f16 = 1,      // bytes 30..32
    len_tags: LenTags = .{},       // bytes 32..34
    box_flags: BoxFlags = .{},     // bytes 34..35
    flow_flags: FlowFlags = .{},   // bytes 35..36
    align_flags: AlignFlags = .{}, // bytes 36..38
    cold_flags: ColdFlags = .{},   // bytes 38..40
    cold_index: ColdIndex = .none, // bytes 40..44
    grid_index: GridIndex = .none, // bytes 44..48
};
comptime {
    std.debug.assert(@sizeOf(HotStyle) == 48);
}
```

#### Two-Tier Cold Pools (0 Bytes on Standard Flex Nodes)

- **`BoxCold` (96 B/record in `box_cold_pool`, allocated only when `cold_flags != 0`):** stores `margin: [4]f32` + `margin_tags: u8`, `inset: [4]f32` + `inset_tags: u8`, `border: [4]f32` + `border_tags: u8`, exact-`f32` `flex_grow` / `flex_shrink` / `flex_basis`, `aspect_ratio: f32`, `grid_col: GridLine`, `grid_row: GridLine`, `justify_items: AlignItems`, `justify_self: AlignSelf`, `order: i16`, and `overflow_index: u32` (`NONE` unless non-`f16` min/max/pad/gap or `.rem` / `.min_content` / `.max_content` / `.fit_content_*` was used, indexing a tiny `OverflowSizes` pool).
- **`GridCold` (48 B/record in `grid_cold_pool`, allocated only when `display == .grid`):** stores slice spans `(start: u32, len: u16)` into flat `track_pool: []GridTrack` and `repeat_pool: []RepeatSpan` for `template_cols`, `template_rows`, `auto_cols`, `auto_rows`, plus `grid_auto_flow: GridAutoFlow`. Zero per-node heap allocations.
- **Exact `f16` check:** `pack_f16_exact(v: f32) ?f16` succeeds iff `@as(f32, @floatCast(@as(f16, @floatCast(v)))) == v`. IEEE-754 binary16 preserves exact integers in `[0..2048]`, exact half-pixels (`0.5` steps) in `[0..1024]`, exact quarter-pixels (`0.25` steps) in `[0..512]`, and common flex weights (`0.0`/`0.5`/`1.0`/`2.0`) 100% inline in `HotStyle`; any value outside exact `f16` round-trip (e.g., half-pixels `> 1024`, integers `> 2048`, or arbitrary fractional percentages) spills cleanly into `f32` in `BoxCold` with zero precision loss.
- **Fast structural diffing:** On frame `N`, `sync_node` packs the caller's `levi.Style` into a stack `HotStyle` (+ optional stack `BoxCold`/`GridCold`). Comparing the previous `HotStyle` (excluding `cold_index`/`grid_index`, 40 bytes) plus cold record equality (only if `cold_flags != 0` or `display == .grid`) takes a single fixed comparison and **never touches cold pools or marks the node dirty** when unchanged.

### 3.4 Fluent Style Builder Helpers

To match the ergonomics of GPUI's `Styled` helpers (`titan-prompt.md` §2c, `gpui/src/styled.rs:28`) with zero runtime overhead, `levi.Style` provides pure `inline fn` value-returning chain methods:

```zig
// Layout presets & direction
pub inline fn row() Style { return .{ .display = .flex, .direction = .row }; }
pub inline fn col() Style { return .{ .display = .flex, .direction = .column }; }
pub inline fn block() Style { return .{ .display = .block }; }
pub inline fn grid() Style { return .{ .display = .grid }; }
pub inline fn hidden() Style { return .{ .display = .none }; }

// Sizing (accepts Dimension, px, percent, rem, or intrinsic shorthands)
pub inline fn w(s: Style, d: Dimension) Style { var r = s; r.width = d; return r; }
pub inline fn h(s: Style, d: Dimension) Style { var r = s; r.height = d; return r; }
pub inline fn w_px(s: Style, v: f32) Style { return s.w(.{ .px = v }); }
pub inline fn h_px(s: Style, v: f32) Style { return s.h(.{ .px = v }); }
pub inline fn w_full(s: Style) Style { return s.w(.{ .percent = 1.0 }); }
pub inline fn h_full(s: Style) Style { return s.h(.{ .percent = 1.0 }); }
pub inline fn w_rem(s: Style, v: f32) Style { return s.w(.{ .rem = v }); }
pub inline fn min_w(s: Style, d: Dimension) Style { var r = s; r.min_width = d; return r; }
pub inline fn max_w(s: Style, d: Dimension) Style { var r = s; r.max_width = d; return r; }
pub inline fn min_h(s: Style, d: Dimension) Style { var r = s; r.min_height = d; return r; }
pub inline fn max_h(s: Style, d: Dimension) Style { var r = s; r.max_height = d; return r; }

// Flex weights & wrapping
pub inline fn grow(s: Style, weight: f32) Style { var r = s; r.flex_grow = weight; return r; }
pub inline fn shrink(s: Style, weight: f32) Style { var r = s; r.flex_shrink = weight; return r; }
pub inline fn basis(s: Style, d: Dimension) Style { var r = s; r.flex_basis = d; return r; }
pub inline fn flex_1(s: Style) Style { return s.grow(1).shrink(1).basis(.{ .px = 0 }); }
pub inline fn wrap_items(s: Style, mode: FlexWrap) Style { var r = s; r.wrap = mode; return r; }

// Alignment & spacing
pub inline fn justify(s: Style, j: JustifyContent) Style { var r = s; r.justify_content = j; return r; }
pub inline fn items(s: Style, a: AlignItems) Style { var r = s; r.align_items = a; return r; }
pub inline fn self(s: Style, a: AlignSelf) Style { var r = s; r.align_self = a; return r; }
pub inline fn content(s: Style, a: AlignContent) Style { var r = s; r.align_content = a; return r; }
pub inline fn gap(s: Style, l: Length) Style { var r = s; r.gap_x = l; r.gap_y = l; return r; }
pub inline fn gap_xy(s: Style, x: Length, y: Length) Style { var r = s; r.gap_x = x; r.gap_y = y; return r; }
pub inline fn pad(s: Style, e: Edges(Length)) Style { var r = s; r.padding = e; return r; }
pub inline fn pad_all(s: Style, l: Length) Style { return s.pad(.all(l)); }
pub inline fn pad_xy(s: Style, x: Length, y: Length) Style { return s.pad(.xy(x, y)); }
pub inline fn margin_all(s: Style, l: LengthAuto) Style { var r = s; r.margin = .all(l); return r; }
pub inline fn margin_x_auto(s: Style) Style { var r = s; r.margin.left = .auto; r.margin.right = .auto; return r; }

// Positioning, overflow, aspect, grid
pub inline fn relative(s: Style) Style { var r = s; r.position = .relative; return r; }
pub inline fn absolute(s: Style) Style { var r = s; r.position = .absolute; return r; }
pub inline fn insets(s: Style, e: Edges(LengthAuto)) Style { var r = s; r.inset = e; return r; }
pub inline fn overflow(s: Style, x: Overflow, y: Overflow) Style { var r = s; r.overflow_x = x; r.overflow_y = y; return r; }
pub inline fn aspect(s: Style, ratio: f32) Style { var r = s; r.aspect_ratio = ratio; return r; }
pub inline fn grid_cols(s: Style, cols: []const TrackComponent) Style { var r = s; r.grid_template_cols = cols; return r; }
pub inline fn grid_rows(s: Style, rows: []const TrackComponent) Style { var r = s; r.grid_template_rows = rows; return r; }
pub inline fn col_span(s: Style, n: u16) Style { var r = s; r.grid_col.end = .{ .kind = .span, .value = n }; return r; }
```

In L3 Titan, `titan.style` adds thin `Metrics`-aware wrappers (`.pad_space(m, .md)`, `.gap_space(m, .sm)`, `.h_control(m, .medium)`) so screens still use design tokens rather than raw pixel literals, while `levi` itself stays independent of `metrics.zig`.

---

## 4. SoA Storage & Iterative Solver (3.3)

### 4.1 `LayoutStore` Phase-Aligned SoA Architecture

Modeled on the phase-aligned SoA principles of `rune-layout/src/store/{mod,slot,commit}.rs` and the cross-frame scope reuse of `gpui/src/taffy.rs:142-380`, `LayoutStore` stores per-node state in parallel arrays indexed by `SlotId`:

```zig
pub const SlotId = enum(u32) {
    none = std.math.maxInt(u32),
    _,
};

/// 8-byte hot topology and dirty flags (8 nodes per 64-byte cache line).
pub const SlotMeta = extern struct {
    child_start: u32 = 0,
    /// Bits 0..26: child_len (max 134M); Bit 27: HAS_ESCAPING_OOF; Bit 28: HAS_MEASURE;
    /// Bit 29: DIRTY; Bit 30: MUTATED_THIS_FRAME; Bit 31: DISPLAY_NONE.
    len_and_flags: u32 = 0,
};
comptime {
    std.debug.assert(@sizeOf(SlotMeta) == 8);
}

/// 32-byte hot resolved geometry (2 nodes per 64-byte cache line).
/// Paint and hit-test walks touch ONLY `boxes` without loading styles or caches.
pub const BoxRect = extern struct {
    x: f32 = 0,
    y: f32 = 0,
    width: f32 = 0,
    height: f32 = 0,
    /// [left, top, right, bottom] = padding + border (in layout units).
    inset: [4]f32 = .{ 0, 0, 0, 0 },
};
comptime {
    std.debug.assert(@sizeOf(BoxRect) == 32);
}

/// 16-byte auxiliary output (read only for scroll containers, baseline, and snapping).
pub const BoxExtra = extern struct {
    content_width: f32 = 0,
    content_height: f32 = 0,
    first_baseline: f32 = std.math.nan(f32),
    /// Unrounded origin/flags bitfield (snapped, scroll_x, scroll_y, oof).
    flags: u32 = 0,
};
comptime {
    std.debug.assert(@sizeOf(BoxExtra) == 16);
}
```

`LayoutStore` fields:

```zig
pub const LayoutStore = struct {
    // --- Hot parallel SoA arrays indexed by SlotId ---
    meta: []SlotMeta,              //  8 B / slot
    styles: []HotStyle,            // 48 B / slot
    caches: []NodeCache,           // 56 B / slot (Layer 2 inline final + m0 + overflow idx)
    boxes: []BoxRect,              // 32 B / slot (final snapped rects + insets)
    box_extras: []BoxExtra,        // 16 B / slot (content size + first_baseline + flags)
    unrounded_pos: [][2]f32,       //  8 B / slot (parent-relative unrounded x,y for rounding pass)
    slot_ids: []u64,               //  8 B / slot (owning element Id path hash)
    last_frame: []u32,             //  4 B / slot (frame index last acquired; drives GC)
    measure_keys: []MeasureKey,    // 24 B / slot (Layer 1 leaf key + content version)
    subtree_hashes: []u64,         //  8 B / slot (combined container + children structural hash)

    slot_count: u32 = 0,
    slot_capacity: u32 = 0,

    // --- Double-buffered flat child arenas (swap each frame, zero alloc) ---
    prev_children: []SlotId,
    curr_children: []SlotId,
    curr_children_len: u32 = 0,

    // --- Slot lifecycle & id-path reuse (GPUI LayoutCache pattern) ---
    scopes: ScopeTable,            // open-addressed Id-path -> ScopeEntry { requested, slots[4] | spill }
    free_slots: []SlotId,          // LIFO freelist; reused before advancing slot_count
    free_len: u32 = 0,
    reclaim_queue: []SlotId,       // unrequested slots evicted at end_frame

    // --- Cold style & cache overflow pools (0 active slots on simple Flex trees) ---
    box_cold_pool: FixedPool(BoxCold),
    grid_cold_pool: FixedPool(GridCold),
    overflow_sizes_pool: FixedPool(OverflowSizes),
    track_pool: []GridTrack,
    repeat_pool: []RepeatSpan,
    cache_overflow_pool: FixedPool(CacheOverflowSlab), // 8 extra measure buckets per slab

    // --- Layer 1 measure cache & solver scratch ---
    measure_cache: MeasureCache,
    scratch: SolverScratch,

    // --- Environment invalidation tracking ---
    frame_gen: u32 = 0,
    last_scale_factor: f32 = 0,
    last_rem_px: f32 = 0,
    last_measure_gen: u32 = 0,
};
```

**Why double-buffered child arenas?** On frame `N`, `begin_frame()` swaps `prev_children` and `curr_children` and resets `curr_children_len = 0` (`rune-layout/src/store/commit.rs:48-49`). When a container closes (`end_node`), its children sit contiguously in `curr_children[start..end]`. Comparing `curr_children[start..end]` with `prev_children[old_start..old_end]` is a single `std.mem.eql(SlotId, ...)` — if equal and no child has `MUTATED_THIS_FRAME` set, the parent remains clean and its `NodeCache` stays valid!

### 4.2 Iterative Explicit-Stack Solver

Deep UI trees (nested markdown quotes, diff hunks, JSON/tree views, deeply composed Titan widgets) must never overflow the OS call stack. Levi uses a single concrete, non-generic iterative state machine driven by `SolverScratch.work_stack` (modeled on `rune-layout/src/solver/mod.rs:86-115` and `scratch/mod.rs:27-105`):

```zig
/// Initial pre-allocated depth of `SolverScratch.work_stack`.
/// Never clamps layout on deeper trees: if a frame exceeds current capacity, Levi returns
/// `error.CapacityExceeded` and `Context.recover_layout_error` grows the work stack between
/// frames (up to `MAX_WORK_STACK_CAP = 4096`), preserving 0 allocs/frame in steady state.
pub const INITIAL_WORK_STACK_CAP: usize = 256;
pub const MAX_WORK_STACK_CAP: usize = 4096;

pub const RunMode = enum(u1) { compute_size, perform_layout };

pub const AvailableSpace = union(enum(u2)) {
    definite: f32,
    min_content,
    max_content,
};

pub const LayoutInput = struct {
    known_width: ?f32 = null,
    known_height: ?f32 = null,
    parent_width: ?f32 = null,
    parent_height: ?f32 = null,
    avail_width: AvailableSpace = .max_content,
    avail_height: AvailableSpace = .max_content,
    run_mode: RunMode = .perform_layout,
};

pub const LayoutOutput = struct {
    width: f32 = 0,
    height: f32 = 0,
    content_width: f32 = 0,
    content_height: f32 = 0,
    first_baseline: f32 = std.math.nan(f32),
};

pub const StepOutcome = union(enum) {
    done: LayoutOutput,
    push_child: struct {
        slot: SlotId,
        input: LayoutInput,
    },
};

pub const FramePhase = union(enum) {
    flex_fast_row: FastFlexState,
    flex_fast_col: FastFlexState,
    flex_full: FlexResumeState,
    block: BlockResumeState,
    grid: GridResumeState,
    oof_resolve: OofResumeState,
};

/// Pending out-of-flow (`position == .absolute`) descendant queued for its nearest
/// positioned ancestor's `oof_resolve` phase inside `SolverScratch.oof_queue`.
pub const OofPending = struct {
    slot: SlotId,
    /// Accumulated offset of `slot`'s immediate parent relative to the containing block
    /// (propagated as intermediate `.static` frames pop; used both for CSS static position
    /// when insets are `auto` and to convert final OOF `unrounded_pos` to parent-relative).
    parent_offset_in_cb: [2]f32 = .{ 0, 0 },
    /// Hypothetical static position of `slot` inside its immediate parent.
    static_local_pos: [2]f32 = .{ 0, 0 },
};

pub const SolveFrame = struct {
    slot: SlotId,
    input: LayoutInput,
    /// Base offsets into SolverScratch arenas so nested containers share one flat buffer.
    items_base: u32,
    lines_base: u32,
    tracks_base: u32,
    /// Base offset into `SolverScratch.oof_queue` for OOF descendants collected beneath this frame.
    oof_base: u32,
    /// True iff `slot == root_slot` or `styles[slot].box_flags.position != .static`.
    is_containing_block: bool,
    phase: FramePhase,
};
```

#### Execution Pipeline per Frame

1. **Begin & Reconcile (`begin_frame` / `acquire_node`):**
   - If `scale_factor != last_scale_factor`, `rem_px != last_rem_px`, or `measure_gen != last_measure_gen`, bulk-invalidate Layer 1 `measure_cache` (`O(1)` reset) and bulk-clear all Layer 2 `NodeCache` entries (`@memset(caches, .{})`, cf. `gpui/src/taffy.rs:231-240`). Because `measure_gen` changes only on global font/atlas/DPI reloads, clearing `caches` guarantees every ancestor and text leaf re-solves cleanly without requiring parent pointers in `SlotMeta` and without leaving stale ancestor cache entries.
   - As Titan/Core walks the immediate-mode UI tree bottom-up, each open/close calls `acquire_node(id_path, style, children_slice)` or `acquire_leaf(id_path, style, measure_key)`. Single-leaf content edits (`new_measure_key != measure_keys[slot]`) set `DIRTY | MUTATED_THIS_FRAME` and clear `caches[slot]`; each enclosing `acquire_node` observes any child with `MUTATED_THIS_FRAME`, sets its own `DIRTY | MUTATED_THIS_FRAME`, and clears its own `caches[slot]` (`O(depth)` invalidation along the dirty spine only). Unchanged nodes reuse their `SlotId` and keep `DIRTY == 0`.
   - **Escaping-OOF propagation (`HAS_ESCAPING_OOF`):** During `acquire_node`, if a `.static` container has any direct `.absolute` child or any non-positioned child with `HAS_ESCAPING_OOF`, it sets `HAS_ESCAPING_OOF` on itself (clearing the bit once a positioned containing block `position != .static` is reached). Intermediate `.static` wrappers with `HAS_ESCAPING_OOF` bypass Layer 2 `NodeCache` skip during `perform_layout` so their positioned ancestor always collects and resolves all escaping OOF descendants, while the containing block itself and all other subtrees retain full Layer 2 caching.
2. **Iterative Solve Loop (`solve(root_slot, viewport, env, measure_ctx)`):**
   - Push root `SolveFrame` (`is_containing_block = true`) onto `scratch.work_stack`.
   - Loop while `work_stack.len > 0`:
     - On entry to a slot:
       - If `DISPLAY_NONE`: immediately return `LayoutOutput{}` and zero `BoxRect`.
       - Probe `NodeCache` (Layer 2, §5.2): if clean (`DIRTY == 0`), `!(run_mode == .perform_layout and HAS_ESCAPING_OOF)`, and a matching `(run_mode, known, avail, parent_mask)` exists, pop and return cached `LayoutOutput` in `O(1)` without visiting any children!
       - If leaf (`child_len == 0`): run leaf sizing (`compute_leaf`) calling Layer 1 `MeasureCache` → `measure_ctx` on miss, store in `NodeCache`, return `LayoutOutput`.
       - Otherwise select container phase:
         - **Fast Flex Row / Fast Flex Column (`flex_fast_row` / `flex_fast_col`):** selected when `display == .flex`, `wrap == .no_wrap`, `cold_flags` has no order/baseline/auto-margins/absolute children, `HAS_ESCAPING_OOF == 0`, and `align_items != .baseline`. Solves in two tight linear scans over `FlexItem` scratch with zero wrap/baseline/OOF overhead — matching or beating Clay's linear pass speed on simple containers (`titan-prompt.md` WP5 AC).
         - **Full Flex (`flex_full`):** CSS Flexbox Level 1 (multi-line wrap, `align_content`, `flex_basis`, weighted grow/shrink freeze loop, `auto` margins, `align_self`, baseline synthesis, `order`, `aspect_ratio`, OOF queueing).
         - **Block (`block`):** CSS Block flow (vertical stacking, auto-width expansion, margin collapsing, OOF queueing).
         - **Grid (`grid`, WP6):** CSS Grid Level 1 (explicit/auto placement, intrinsic track sizing, `fr` expansion, `auto_fill`/`auto_fit` collapse, alignment, baseline, OOF queueing).
     - **Out-of-Flow (Absolute) Nearest-Positioned-Ancestor Routing:**
       - During any container's `perform_layout` phase, direct children with `position == .absolute` are excluded from in-flow sizing; the container computes each child's hypothetical static position `(static_x, static_y)` in local coordinates and appends `OofPending { slot, parent_offset_in_cb = .{ 0, 0 }, static_local_pos = .{ static_x, static_y } }` to `scratch.oof_queue`.
       - When a **non-positioned (`.static`)** child frame `P` finishes and returns to its parent `GP` at resolved local position `(px, py)`, `GP` leaves `P`'s queued entries `scratch.oof_queue[p.oof_base..]` on the queue and adds `(px, py)` to every entry's `parent_offset_in_cb`. Thus OOF descendants bubble up automatically across arbitrary `.static` nesting in strict LIFO order with zero fragmentation and `O(0)` work for subtrees with no OOF descendants.
       - When a **positioned containing block** (`is_containing_block == true`) finishes its in-flow layout and `scratch.oof_queue.len > frame.oof_base`, it transitions to `FramePhase.oof_resolve` before popping:
         1. Its padding box `(pad_l, pad_t, w - pad_l - pad_r, h - pad_t - pad_b)` is now known.
         2. For each `oof` in `scratch.oof_queue[frame.oof_base..]`: resolve `inset` (`top`/`right`/`bottom`/`left`), `auto` margins, and `width`/`height` against the containing block's padding box (using `oof.parent_offset_in_cb + oof.static_local_pos` on any axis where both insets are `auto`), then push `oof.slot` onto `work_stack` as its own containing block (`is_containing_block = true`).
         3. Once `oof.slot` finishes, convert its resolved position `(cb_x, cb_y)` in the containing block into immediate-parent-relative coordinates `unrounded_pos[oof.slot] = .{ cb_x - oof.parent_offset_in_cb[0], cb_y - oof.parent_offset_in_cb[1] }`.
         4. Truncate `scratch.oof_queue` back to `frame.oof_base` and pop the containing block frame.
     - When a phase needs a child measured or laid out, it saves its step cursor in `SolveFrame.phase` and returns `.push_child`; if `work_stack.len == work_stack.capacity`, the driver returns `error.CapacityExceeded` (never clamping layout; `Context.recover_layout_error` grows the work stack between frames up to `MAX_WORK_STACK_CAP`).
     - When a phase returns `.done(output)`, the driver truncates `scratch` arenas back to `(items_base, lines_base, tracks_base)` (and `oof_base` if `is_containing_block`), stores `output` in `NodeCache`, pops the frame, and feeds `output` into the parent's `step(...)`.
3. **Cumulative Device-Pixel Rounding Pass (`round_tree`):**
   - Iterative explicit-stack pre-order pass from `root_slot` using **unsnapped** `unrounded_pos` and **unsnapped** `unrounded_size` (Layer 2 `NodeCache` always stores unsnapped `f32` sizes and positions; because OOF positions are normalized to parent-relative coordinates once the child's final flex/grid/block position is resolved in `oof_resolve`, `round_tree` handles in-flow and out-of-flow nodes uniformly in one walk).
   - Maintains running unsnapped absolute `(parent_abs_x, parent_abs_y)` on the stack.
   - Snaps every node's outer edges using `round_half_toward_zero(edge * scale_factor) / scale_factor` (`gpui/src/util.rs:140-161`) and snaps `inset` (`padding + border`). Skips a subtree only when `DIRTY == 0` AND its unsnapped `(abs_x, abs_y)` matches `prev_abs_origin` bit-for-bit, preserving 0.0-tolerance equivalence with a cold full solve.
4. **End Frame GC (`end_frame`):**
   - Walks live scopes from the prior frame; any slot with `last_frame != frame_gen` is detached from its scope, its cold/grid/overflow indices are returned to their respective `FixedPool` freelists, and its `SlotId` is pushed onto `free_slots` (`evict_unrequested`, cf. `gpui/src/taffy.rs:248-253`).

### 4.3 Leaf and Text Measure Callback Contract

Clay's C callback (`ui/ymui/context.zig:1648-1678`) forced word-by-word callbacks with a global `Clay_Context` and ad-hoc end-of-string pixel rounding hacks (`context.zig:1666-1676`). Levi replaces it with a pure, non-allocating, context-passing Zig contract:

```zig
pub const MeasureKey = struct {
    id: u64 = 0,
    content_version: u64 = 0,
    font_key: u32 = 0, // packs TextRole + TypeStyle + Modifiers + Wrap + Icon
    _pad: u32 = 0,
};

pub const MeasureRequest = struct {
    key: MeasureKey,
    known_width: ?f32,
    known_height: ?f32,
    avail_width: AvailableSpace,
    avail_height: AvailableSpace,
    run_mode: RunMode,
};

pub const MeasureResult = struct {
    width: f32,
    height: f32,
    min_content_width: f32,
    max_content_width: f32,
    /// Distance from content-box top to first text baseline; NaN when non-textual.
    first_baseline: f32 = std.math.nan(f32),
};

pub const MeasureCtx = struct {
    ptr: *anyopaque,
    measure_fn: *const fn (ptr: *anyopaque, req: MeasureRequest) MeasureResult,

    pub inline fn call(self: MeasureCtx, req: MeasureRequest) MeasureResult {
        return self.measure_fn(self.ptr, req);
    }
};
```

- **GUI implementation (`ui/gui/`):** looks up shaped paragraph advances in `ParaCache` (`ui/gui/measure_cache.zig:140-343`) to compute `min_content_width` (widest unbreakable word/cluster), `max_content_width` (unwrapped line width), wrapped `(width, height)` at `avail_width`, and `first_baseline` from font ascent + leading — returning all four in one call without per-word Clay round trips.
- **TUI implementation (`ui/tui/`):** computes cell column widths via `wcwidth` and wrapped line count, setting `first_baseline = 0`.
- **Subtree cache leaf (Layer 3):** a cached `titan.cached(...)` hit supplies its recorded `(width, height, min_content, max_content, first_baseline)` directly without invoking the text shaper at all.

### 4.4 Memory Budget and Zero-Allocations-Per-Frame Proof

#### Per-Slot and Total Memory Budget

| Component | Bytes / Unit | 4,096 Nodes (typical screen) | 16,384 Nodes (heavy workbench) | 65,536 Nodes (hard ceiling) |
|---|---|---|---|---|
| Hot SoA (`meta` 8 + `styles` 48 + `caches` 56 + `boxes` 32 + `box_extras` 16 + `unrounded_pos` 8 + `slot_ids` 8 + `last_frame` 4 + `measure_keys` 24 + `subtree_hashes` 8) | **212 B / slot** | 848 KiB | 3.31 MiB | 13.25 MiB |
| Double-buffered children (`prev` + `curr`, `2 × 4 B`) | 8 B / slot | 32 KiB | 128 KiB | 512 KiB |
| Scope table + freelists (`~24 B / slot` at 50% load) | ~24 B / slot | 96 KiB | 384 KiB | 1.50 MiB |
| Cold pools (`BoxCold` 96 B @ 25% cap, `GridCold` 48 B @ 5% cap, `CacheOverflow` 160 B @ 10% cap) | ~42 B avg | 168 KiB | 672 KiB | 2.62 MiB |
| `SolverScratch` (`work_stack` initial 256 growing between frames up to 4096, `flex_items` 4096, `flex_lines` 512, `grid_tracks` 512, `grid_items` 1024, `oof_queue` 256) | Fixed (steady state) | ~480 KiB | ~480 KiB | ~480 KiB |
| Layer 1 `MeasureCache` (4,096 entries × (40 B key + 20 B val, parallel SoA arrays) + 8,192 × 2 B index) | Fixed | 256 KiB | 256 KiB | 256 KiB |
| Layer 3 Titan Subtree Replay Arena (configurable cap) | Fixed | 2.00 MiB | 4.00 MiB | 4.00 MiB |
| **Total bounded steady-state footprint** | — | **~3.8 MiB** | **~9.2 MiB** | **~22.6 MiB** |

All budgets are reported by `LayoutStore.stats()` (`live_nodes`, `slot_capacity`, `cold_bytes`, `scratch_bytes`, `measure_cache_bytes`, `replay_arena_bytes`).

#### Zero-Allocations-Per-Frame Invariant and Verification

1. **Construction:** `LayoutStore.init(gpa, config)` allocates all SoA slices, double-buffered child arenas, cold `FixedPool` slabs, `SolverScratch`, and `MeasureCache` once up front.
2. **Steady-state operations:** `begin_frame`, `acquire_node`, `acquire_leaf`, `solve`, `round_tree`, and `end_frame` take **no `std.mem.Allocator` parameter at all**. Capacity limits are enforced statically by signature: if a frame genuinely exceeds initial capacity, Levi returns `error.CapacityExceeded` and `Context.recover_layout_error` (analogous to `ui/ymui/context.zig:1497-1500`) grows the pool between frames up to the hard ceiling, never mid-frame.
3. **Automated proof in tests:** Following `ui/ymui/elements_test.zig:234` and `ui/ymui/components_test.zig:746`, Levi and Titan tests wrap the allocator in `std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 })` after the warm-up frame and run 100+ frames of idle, scroll, streaming, resize, and grid reflow — asserting `allocations == 0` across every steady-state frame.

---

## 5. Four-Layer Cache Architecture & Invalidation (3.4)

Today Clay rebuilds and solves the entire UI tree on every frame (`ui/ymui/context.zig:1799-1919`). Levi + Titan replace full recompute with four cooperating, bounded, zero-allocation cache layers while preserving L0's existing damage grid, scroll blit, and upload skip (`ui/gui/cache_oracle.zig:69-110`):

```
Frame Input (events, state versions, viewport, scale, theme, reduce_motion)
   │
   ▼
┌─────────────────────────────────────────────────────────────────────────┐
│ Layer 4 (Titan `titan/layout/`): Virtualization                         │
│   `List`, `MeasuredList`, `ScrollArea` -> only visible window enters UI │
├─────────────────────────────────────────────────────────────────────────┤
│ Layer 3 (Titan): Subtree Cache `titan.cached(id, ver, constraints, fn)` │
│   Hit  -> skip `body`, emit 1 Levi leaf, replay cmds/hits/focus/a11y    │
│   Miss -> run `body`, record into bounded replay arena                  │
├─────────────────────────────────────────────────────────────────────────┤
│ Layer 2 (Levi): Per-Node Layout Cache (`NodeCache` + `ScopeTable`)      │
│   Hit  -> unchanged style/children/constraints skips subtree solve      │
│   Miss -> iterative Flex / Block / Grid / OOF solve                     │
├─────────────────────────────────────────────────────────────────────────┤
│ Layer 1 (Levi): Keyed Measure Cache (`MeasureCache` -> `ParaCache`)     │
│   Hit  -> returns (min_w, max_w, size_at_w, first_baseline) in O(1)     │
│   Miss -> calls `MeasureCtx` (GUI text shaper / TUI wcwidth)            │
└─────────────────────────────────────────────────────────────────────────┘
   │
   ▼
L0 Renderer: Tile Damage Grid + Scroll Blit + Texture Upload Skip (kept)
```

### 5.1 Layer 1 (Levi): Keyed Measure Cache

Generalizes `ui/gui/measure_cache.zig:140-343` (`ParaCache`: 512 slots, 256 KiB ring, linear-probing open table with backward-shift delete) and replaces Clay's internal word-cache callback (`ui/ymui/context.zig:1648,1788-1793`). Modeled on GPUI's `request_keyed_measure` (`gpui/src/taffy.rs:270-314`, `window.rs:5865-5916`).

- **Key (`MeasureCacheKey`, 40 B `extern struct`):**
  - `id: u64` (stable element id path from `ui/ymui/id.zig:8-45`)
  - `content_version: u64` (caller-owned monotonic version or Wyhash of text content)
  - `known_width_bits: u32` (canonicalized `f32` bits when `known_width != null`, else `0`; presence bit in `avail_kind_flags`)
  - `known_height_bits: u32` (canonicalized `f32` bits when `known_height != null`, else `0`; presence bit in `avail_kind_flags`)
  - `avail_width_bits: u32` (exact canonicalized `f32` bits via `@bitCast` with `-0.0` normalized to `+0.0` when `avail_width` is `.definite`, or `0` for `.min_content`/`.max_content`; never quantized inside the cache key, eliminating line-break boundary aliasing and guaranteeing bit-exact L1-on vs L1-off equivalence in `cache_oracle` §5.5)
  - `font_key: u32` (`TextRole`, `TypeStyle`, `Modifiers`, `Wrap`, `Icon`)
  - `scale_bits: u32` (`@bitCast(scale_factor)`)
  - `avail_kind_flags: u32` (packs `known_width`/`known_height` presence bits, `avail_width` tag `min_content | max_content | definite`, `avail_height` tag, `run_mode`, and occupied bit)
- **Value (`MeasureResult`, 20 B `extern struct`):** `{ min_content_w: f32, max_content_w: f32, width: f32, height: f32, first_baseline: f32 }`.
- **Storage & Eviction (60 B/entry, zero tail padding):** Parallel SoA ring buffers `keys: [4096]MeasureCacheKey` (160 KiB) + `vals: [4096]MeasureResult` (80 KiB) + `index: [8192]u16` open-addressed table (16 KiB) = **256 KiB** total, using the exact backward-shift deletion strategy proven in `ui/gui/measure_cache.zig:324-342`. Zero heap allocations per frame.
- **Invalidation:**
  - Single leaf changes `content_version` or `font_key` → automatic key miss; old entry ages out of ring.
  - `measure_gen` bump (font reload, DPI change) or `scale_factor` change → O(1) `clear()` resets ring head/tail/count and table slots.
  - Note: GUI's lower-level `ParaCache` (`ui/gui/measure_cache.zig:140-343`) remains active underneath for glyph advance shaping when a paragraph is measured at multiple widths during resize.

### 5.2 Layer 2 (Levi): Per-Node Layout Cache

Modeled on GPUI's `LayoutCache` / `acquire_node` (`gpui/src/taffy.rs:142-380`) combined with Rune's 56-byte 9-bucket `CompactCache` (`rune-layout/src/cache/mod.rs:1-105`).

- **Node Identity & Slot Reuse:**
  - `ScopeTable` maps each element `id_path: u64` (`ui/ymui/id.zig:27-45`) to a `ScopeEntry { requested: u16, inline_slots: [4]SlotId, spill_start: u32, spill_len: u16 }`.
  - Anonymous children under a keyed parent are disambiguated by their per-frame request ordinal `scope.requested` (`gpui/src/taffy.rs:164-174,330-338`).
  - On `acquire_node`:
    1. If `ordinal < scope.len`, reuse `slot = scope.slot(ordinal)`, set `last_frame[slot] = frame_gen`.
    2. Diff packed `HotStyle` + optional `BoxCold`/`GridCold` + child `SlotId` slice (`curr_children` vs `prev_children`) + `measure_key` (for leaves).
    3. If anything changed — or if any child has `MUTATED_THIS_FRAME` set — mark `DIRTY | MUTATED_THIS_FRAME` and clear `caches[slot]`. Otherwise leave `caches[slot]` intact!
    4. Propagate `HAS_ESCAPING_OOF` upward through `.static` containers (cleared at any positioned ancestor) so intermediate `.static` wrappers containing an `.absolute` descendant never silently skip OOF collection on a cache hit.
    5. On miss (`ordinal >= scope.len`), pop from `free_slots` (or bump `slot_count`), write style/children, mark `DIRTY | MUTATED_THIS_FRAME`.
- **Per-Node 9-Bucket `NodeCache` (56 B inline + overflow pool):**
  - Holds 1 `final_entry` (`RunMode.perform_layout`) and 1 inline `m0` measure entry (`RunMode.compute_size`) directly in `caches[slot]` (`56 B`, using compact packed keys storing unsnapped size + first baseline inline and keeping overflow content size in `BoxExtra`, matching Rune's `CompactFinalEntry`), plus an optional `overflow_idx` into `cache_overflow_pool` for up to 8 additional measure constraint buckets (covering all combinations of `(known_w?, known_h?) × (avail_w, avail_h)` probed by Flex and Grid intrinsic sizing, cf. `rune-layout/src/cache/mod.rs:17-58`).
  - Key per bucket: `(known_w_bits, known_h_bits, avail_w, avail_h, parent_size_mask)` where `parent_size_mask` ignores `parent_size` on axes that have no `%` dependence.
  - On hit during `solve`: returns unsnapped `LayoutOutput` immediately without touching children; `round_tree` still applies cumulative device-pixel snapping from the current unsnapped `(abs_x, abs_y)`.
- **Dead-Node GC & Global Environment Invalidation:**
  - At `end_frame()`, every `ScopeEntry` trims `slots[requested..old_len]` (`last_frame != frame_gen`), releases their `BoxCold`/`GridCold`/`CacheOverflow` handles, clears their `NodeCache`, and pushes their `SlotId`s to `free_slots` (removing empty scopes from `ScopeTable`).
  - Any `scale_factor`, `rem_px`, or `measure_gen` change clears all `NodeCache` entries in one linear pass (`@memset(caches, .{})`) while keeping the `SlotId` topology alive.
### 5.3 Layer 3 (Titan): Subtree Cache `titan.cached`

Replaces and supersedes the Clay-coupled 32-row snapshot cache in `ui/ymui/view.zig:1-95` (which required `ymui_clay_intrinsic` in `ui/ymui/clay.c:9-30` and had fixed per-slot arrays of 512 elements / 1024 commands). Modeled on GPUI's `AnyView::cached` (`gpui/src/view.rs:42,249`), `reuse_prepaint` / `reuse_paint` (`window.rs:4519-4560,4594-4630`), and `ViewCacheKey` (`window/replay.rs:9-85`).

#### API Shape

```zig
pub const CachedKey = struct {
    id: Id,
    version: u64,
    /// Definite sizing constraints that determine this subtree's outer box
    /// (e.g., `avail_width = .{ .definite = timeline_w }`, `avail_height = .max_content`).
    constraints: levi.Constraints,
};

/// On a valid hit, skips `body`, inserts one pinned Levi proxy leaf with the cached
/// outer size/baseline, and replays recorded commands, hit zones, focus stops, and a11y
/// nodes translated to the new origin. Interactive hover/focus/active invalidation is
/// synthesized automatically by Titan from the entry's recorded hit/focus IDs (callers
/// cannot omit it). On a miss or bypass, executes `body` and records into the bounded arena.
pub fn cached(
    ctx: *TitanContext,
    key: CachedKey,
    comptime body: anytype,
    args: anytype,
) Error!void;
```

#### Hit vs. Miss Execution

- **Hit path:**
  1. Look up `SubtreeEntry` by `id` in `SubtreeCache` (open-addressed table, bounded slots e.g. `SUBTREE_SLOTS_MAX = 1024`).
  2. **Synthesize `InteractiveStamp` automatically inside Titan:** Using the entry's recorded `hit_ids` and `focus_ids` (fast-rejected by a 64-bit `interactive_bloom` mask before exact ID slice lookup, zero false negatives):
     - If `ctx.capture_id` (active pointer drag/capture) belongs to the entry → **immediate Bypass** (run `body` uncached).
     - Otherwise compute `effective_stamp = .{ .hovered_inside = match(ctx.hovered_id), .focused_inside = match(ctx.focused_id), .active_inside = match(ctx.active_id), .focus_ring = (focused_inside != .none and ctx.focus_ring) }`.
     - If `effective_stamp != entry.recorded_stamp`, **Miss**! Hovering/focusing/activating any element inside the subtree (or leaving it) is therefore always detected automatically without caller cooperation, while pointer motion outside the subtree leaves `effective_stamp == .none == entry.recorded_stamp` and stays a **Hit**.
  3. Verify full cache key match (`version`, `constraints`, `effective_stamp`, `inherited_text_style_hash`, `scope_hash`, `scale_factor`, `rem_px`, `metrics_gen`, `theme_id`/`theme_version`, `reduce_motion`) and verify every slot in `entry.accessed_state_keys` still exists with its recorded `mutation_gen` (any external state mutation or eviction forces a Miss).
  4. **Skip `body` completely and emit one pinned Levi proxy leaf (`acquire_leaf`):**
     - Pin the proxy leaf's style to `entry.recorded_size = (w, h)`: `width = .px(w)`, `height = .px(h)`, `min_width = .px(w)`, `max_width = .px(w)`, `min_height = .px(h)`, `max_height = .px(h)`, `flex_grow = 0`, `flex_shrink = 0`, `flex_basis = .px(w or h)`, `align_self = .flex_start`, `justify_self = .flex_start` (preserving only the subtree root's outer `margin` and `grid_col`/`grid_row` placement). This prevents default parent `align_items = .stretch`, `flex_grow`, or `flex_shrink` from distorting the proxy leaf away from `entry.recorded_size`.
     - Supply the entry's cached `(w, h, min_content_w, max_content_w, first_baseline)` as the leaf's `MeasureResult`.
  5. Record a lightweight `ReplayMarker { entry_index, slot_id }` in the frame's element stream.
  6. **Post-solve geometry & sub-pixel phase verification (before command emission in `Context.end`):**
     - Compare Levi's **unsnapped** `unrounded_size` against `entry.recorded_unrounded_size` (exact match) AND compare the sub-pixel origin phase `fract(new_abs_origin * scale_factor)` against `entry.recorded_origin_phase` (bit-exact match). Requiring equal sub-pixel phase guarantees `(new_abs_origin - entry.recorded_origin) * scale_factor` is an exact integer number of device pixels, so translating recorded snapped commands by `delta` yields **0.0 bit-identical** device-pixel coordinates vs. a cold full pass in `cache_oracle`.
     - **If size or sub-pixel phase mismatches** (e.g., an enclosing Grid track forced a different definite size, a sibling shifted the subtree by a fractional device pixel, or a caller passed stale `constraints`): **never replay mismatched commands**.
       - In debug builds and `cache_oracle`: size mismatch fails immediately with `error.CachedSizeMismatch`; a pure sub-pixel phase shift falls back cleanly to a cache miss/rebuild (or records per-phase variants) so snapping stays 0.0-exact.
       - In release builds: evict the `SubtreeEntry`, mark `id` as `bypass_next_frame = true`, and return `.needs_rebuild` from `Context.end` so the host frame loop performs one clean immediate re-build of the frame before paint (`body` runs with live stack arguments, mirroring `Context.recover_layout_error` in `ui/ymui/context.zig:1497-1500`; `body` is never invoked mid-paint after its caller's stack frame has unwound).
     - **If matched:** compute integer-device-pixel `delta = (new_box.x - entry.recorded_origin.x, new_box.y - entry.recorded_origin.y)` and replay:
       - Copy recorded `[]command.Command`, adding `delta` to every `cmd.box.{x, y}` and intersecting any internal `scissor_start` with the enclosing clip rect.
       - Copy recorded hit targets (`[]HitTarget`) and probe boxes shifted by `delta`, registering them in `ctx.ids` / `ctx.probes` so hover/click routing is identical to an uncached frame.
       - Copy recorded focus tab stops (`[]focus.TabStop`) preserving group/trap paths and tab order.
       - Copy recorded a11y nodes (`[]a11y.Node`) with bounds shifted by `delta`, preserving parent/child indices, roles, labels, values, and semantic states.
       - Touch all retained `state.zig` keys recorded as accessed during `body` (`accessed_state_keys`, cf. GPUI `accessed_element_states` at `window.rs:4538-4543`) so `ctx.store.sweep()` never evicts state owned by a cached subtree!
- **Miss path:**
  1. Snapshot current write cursors of `commands`, `hits`, `stops`, `a11y_nodes`, `text_bytes`, and `accessed_states`.
  2. Execute `body(ctx, args)`.
  3. Check bypass flags set during `body` (animation scheduled, caret placed, drag/capture active, state mutated, floating layer opened).
  4. If cacheable, copy the newly appended ranges into the **bounded Subtree Replay Arena** (fixed ring/slab allocator, e.g. 4 MiB default cap, evicting oldest entries FIFO/LRU when full — zero heap allocations per frame), build `interactive_bloom` + `recorded_stamp` from the newly recorded `hits` / `stops`, and save `recorded_origin` and `recorded_size` after Levi solves the frame.

#### Complete Invalidation and Bypass Matrix

| Condition / Signal | Behavior | Rule & Rationale |
|---|---|---|
| `caller_version` changed | **Invalidate (Miss)** | Caller bumps monotonic `u64` whenever domain data changes (new token, edited text, toggled setting, updated badge). |
| `constraints` changed (`avail_w`, `avail_h`, `known_w`, `known_h`) | **Invalidate (Miss)** | Width/height constraint change alters wrapping and flex/grid resolution. |
| `scale_factor` or `rem_px` or `metrics_gen` changed | **Invalidate (Miss)** | Pixel snapping, font metrics, and spacing tokens change; bulk-clears replay arena. |
| `theme_id` or `theme_version` changed | **Invalidate (Miss)** | Baked `Rgba` fills/inks/borders inside recorded commands depend on theme; bulk-clears replay arena. |
| `reduce_motion` flag changed | **Invalidate (Miss)** | Motion-dependent layouts/indicators differ; bulk-clears replay arena. |
| Inherited `TextStyle` hash or `scope_hash` changed | **Invalidate (Miss)** | Ancestor text color/font/role, density, default size/variant, disabled, or subtree theme overrides affect descendants (cf. `ViewCacheKey.text_style` at `gpui/src/window/replay.rs:31` and `docs/design/titan-design-system.md` §8.1). |
| Accessed keyed state `mutation_gen` changed or slot evicted | **Invalidate (Miss)** | External controller mutation or eviction of any slot in `entry.accessed_state_keys` invalidates the cached subtree (`docs/design/titan-design-system.md` §7.3). |
| **Running animation** inside subtree (`frame.refresh != null` or active motion clock) | **Bypass (not cached this frame)** | Animated properties advance every frame; bypass until animation settles (`view.zig:56` wake generalization). |
| **Text caret or IME composition** inside subtree | **Bypass (not cached this frame)** | Caret blink timer, selection geometry, and IME candidate anchor rect update dynamically. |
| **Hover, Focus, or Active** inside subtree | **Titan-synthesized Key or Bypass (automatic)** | Titan automatically constructs `effective_stamp` from `ctx.{hovered_id, focused_id, active_id, focus_ring}` intersected with the entry's recorded `hit_ids` / `focus_ids` (`interactive_bloom` + exact check). Any hover/focus/active transition into, within, or out of the subtree misses automatically with zero caller opt-in; steady hover/focus hits on subsequent idle frames. Active pointer capture (`ctx.capture_id` inside entry) or state mutation (`ctx.state` written during `body`) forces **Bypass** for that frame. |
| **Post-solve proxy size mismatch** (`resolved_size != recorded_size`) | **Error (debug/oracle) / Evict + Rebuild (release)** | Guarantees mismatched geometry is never replayed even if an ancestor grid track or caller constraint violates the pinned proxy leaf contract. |
| **Floating layer / popup / scroll claim** opened inside subtree | **Bypass (assert in debug)** | Deferred layers and nested scroll claims interact with global z-order and wheel chaining; keep them outside `titan.cached` (matching `ui/ymui/view.zig:4-5`). |
| Replay arena capacity exceeded | **Graceful Bypass** | Evicts oldest non-active entries; if a single subtree exceeds max record budget, renders uncached without failing the frame. |
#### First Adoption Targets (WP7)

1. **Each finished timeline turn** (keyed by `turn_id` + `turn.content_version` + `timeline_width` + interactive stamp). While streaming, only the active turn misses; all 999 prior turns hit Layer 3 as single Levi leaves!
2. **Each settings section** (keyed by section id + settings revision).
3. **Sidebar rows** (keyed by session id + title/status/unread version + selected/hovered stamp).
4. **Diff hunks** (keyed by hunk hash + width + expand/collapse state).
5. **Markdown blocks** (finished paragraphs, code fences, tables keyed by block hash + width).

### 5.4 Layer 4 (Titan): Virtualization (`ui/ymui/titan/layout/`)

Move `List` (`ui/ymui/kit/List.zig:1-35`), `MeasuredList` (`ui/ymui/kit/MeasuredList.zig:1-35`), and `ScrollArea` (`ui/ymui/kit/ScrollArea.zig:1-35`) into `ui/ymui/titan/layout/` (`titan-prompt.md` §2, §3.4; references: GPUI `gpui/src/elements/{uniform_list.rs,list.rs}`, Rune `runtime/virtual_list/`):
- **`List` (uniform row height):** Computes visible slice `[first..end]` (+ configurable overscan, e.g., 2 rows) directly from `scroll_offset / row_height` and `viewport_height`. Only visible items enter Levi; top and bottom spacer nodes supply total scroll height. Supports 100k+ rows in `O(visible_rows)` layout nodes.
- **`MeasuredList` (variable row height):** Retains a bounded per-list height cache (`LayoutCache(CACHE_CAPACITY)`, `ui/ymui/kit/MeasuredList.zig:31-35`), keyed by row key + available width, and stores scroll position as `(anchor_row_index, pixel_offset_within_row)`. Resizing width or mutating rows above the viewport preserves visual anchor stability without jumping. Only `[first..end]` rows enter Levi; finished rows inside `[first..end]` additionally wrap in Layer 3 `titan.cached`.
- **`ScrollArea`:** Two-axis scroll viewport backed by Levi `overflow = .scroll` + `BoxExtra.{content_width, content_height}`, exporting `ScrollHints` for L0 scroll-blit acceleration and translating child render/hit origins without re-solving Levi on wheel/trackpad scroll.

### 5.5 Correctness Oracle (Extending `ui/gui/cache_oracle.zig`)

Before any cache layer (L1–L4) is turned on by default in WP7, extend `ui/gui/cache_oracle.zig` (`:1-110`, which currently validates L0 tile damage caching via RGBA pixel captures) with a **deterministic frame-level cache equivalence oracle**:

- **Execution modes per scripted frame:**
  - **Reference pass (Cold):** L1 Measure Cache disabled, L2 NodeCache bypassed (`force_dirty_all`), L3 Subtree Cache bypassed (`body` always runs), L4 virtualization checked at matching viewport.
  - **Candidate pass (Cached):** Runs with layers enabled incrementally (`L1`, `L1+L2`, `L1+L2+L3`, `L1+L2+L3+L4`) across multi-frame interaction sequences (idle, hover sweep, keyboard Tab focus, click, scroll, resize, scale change, theme switch, streaming append, animation start/settle).
- **Four mandatory equality assertions on every frame:**
  1. **Render command stream (`[]command.Command`):** exact count, command kind, `z`, exact `BoxRect` coordinates (0.0 tolerance after layout device-pixel snapping), colors, clip rects, text bytes, and custom payload equality.
  2. **Hit zones & routing (`[]HitTarget`, `[]Occluder`, `hover_rects_buf`, `track_rects_buf`):** exact ID, clipped box, and z-order equality for every probeable element.
  3. **Focus order (`[]focus.TabStop`, active focus id, focus ring flag, trap groups):** exact sequence and state equality.
  4. **Accessibility tree (`ui/ymui/a11y.zig`):** exact node count, tree topology (parent/child order), roles, accessible labels/values, semantic state flags, and bounding rects.
- **Coverage:** Runs automatically across all headless scripts in `ui/gui/testdata/headless/` and the full Titan component gallery, failing immediately with the first diverging command/hit/focus/a11y index and element `Id`.

---

## 6. Migration, Clay Oracle, Conformance Suite & Clay Removal Plan (3.3, 3.5, 7.1)

### 6.1 Phased Delivery and Test-Only Clay-vs-Levi Oracle (WP5)

Levi replaces Clay in four controlled work packages (`titan-prompt.md` §6):

1. **WP5 (Style model + Flex/Block/Absolute/Intrinsic/Snap + Clay Oracle):** Implement `ui/ymui/levi/` (features 1–8, 10–12 of §2.3) behind Titan. Keep Clay linked in tests only for the **Clay-vs-Levi differential oracle** (explicitly verifying and documenting any Clay quirk such as Clay's percent sizing subtracting container padding and child gaps vs. CSS content-box percentages).
2. **WP5b (Atomic Clay removal):** Once the Clay oracle passes all 5 scenes and Levi meets or beats the WP1 Clay performance baseline (`p50`/`p95` µs/frame, 0 allocations, memory), delete Clay in one atomic commit (§6.4).
3. **WP6 (CSS Grid):** Implement `ui/ymui/levi/grid/` (feature 9 of §2.3), conformance cases, gallery stories, and goldens.
4. **WP7 (4-Layer Caches + Extended `cache_oracle`):** Land the extended `cache_oracle` first, then turn on L1 Measure Cache → L2 Layout Cache → L4 Virtualization move to `titan/layout/` → L3 `titan.cached` on timeline turns, settings, sidebar, diff hunks, and markdown blocks.

#### Clay-vs-Levi Test-Only Oracle (5 Target Scenes)

During WP5, a test-only harness translates a declarative scene tree into both Clay (`clay.zig`) and Levi (`levi.Style`) using the exact Clay-compat lowering in §2.1 (`fixed(v)` → `px(v)` + `min = max = px(v)` + `flex_shrink = 0`; `fit` → `auto` + `min = px(min)` (default `px(0)`) + `flex_shrink = 1`; `grow` → `min = px(min)` + `max`, with `percent(1.0)` on a root node, `auto` + `flex_grow = 1` + `flex_shrink = 1` + `flex_basis = px(0)` on a child's main axis, and `percent(1.0)` with `align_self = .auto` on a child's cross axis when `max > 0` under non-start parent cross alignment else `auto` + `align_self = .stretch`; `percent(p)` → `percent(p)` + `flex_shrink = 0` + `min = px(0)`; container default `align_items = .flex_start`) and asserts `|clay_box - levi_box| <= 0.5px` (unrounded) and exact match post-snap across all five target scenes:

**Documented Clay vs. CSS Flexbox §9.7 distribution differences (never emulated as bugs in Levi):**
- **Grow distribution with unequal floors:** Clay equalizes `grow` siblings by water-filling the smallest elements upward from their content/min sizes, whereas CSS Flexbox §9.7 starts from `flex_basis` and distributes remaining free space proportionally to `flex_grow` with iterative freeze-on-clamp. When `grow` siblings share `flex_basis = .px(0)` and `min = .px(0)` (the common case across the 5 scenes), both produce identical `free / k` widths; on any container where unequal `min` bounds or intrinsic content floors trigger Clay's water-filling divergence, the oracle records an explicit allowlisted assertion against CSS §9.7 expected geometry rather than introducing non-standard Clay water-filling into Levi.
- **Overflow shrink distribution:** Clay compresses overflowing siblings largest-first (reverse water-filling), whereas CSS Flexbox §9.7 shrinks proportionally to `flex_shrink * inner_flex_basis`. Any intentionally overflowing multi-item test container is likewise verified against CSS §9.7 expected geometry.

| # | Scene | What the Oracle & Perf Gate Validate |
|---|---|---|
| 1 | **1000-turn timeline** (idle, scroll, streaming 2000 tokens) | Deep vertical column + wrapped text leaves + mixed fixed/grow rows + virtualization + Layer 3 turn caching |
| 2 | **Settings page** | Multi-section form layout, aligned label/control rows, scroll container, modal max-size bounds |
| 3 | **Component gallery** | Broad coverage of buttons, inputs, badges, cards, tabs, menus, toolbars, borders, and alignment modes |
| 4 | **100k-row virtualized table** | Uniform row virtualization + multi-column weighted/fixed headers + horizontal alignment parity |
| 5 | **Nested grid form** | Nested column/row containers (WP5 baseline) extending to CSS Grid tracks, spans, and auto-placement (WP6) |

### 6.2 Hand-Authored CSS Conformance Suite

All conformance test cases are **hand-authored directly from the CSS specifications** (never copying Taffy's test files; `titan-prompt.md` §3.5, §7.1). They live as a declarative Zig table (`ui/ymui/levi/conformance_test.zig`: input tree + viewport + `scale_factor` + `rem_px` → exact expected `[]BoxRect` and `first_baseline`).

| Case ID | Spec Area | Input Summary (Container → Children) | Hand-Derived Expected Geometry |
|---|---|---|---|
| `flex_basic_row` | Flexbox §9 | Row `300×100`, `pad=10`, `gap=8`; 2 children `w=50,h=20,shrink=0` | C0 `(10,10,50,20)`, C1 `(68,10,50,20)` |
| `flex_weighted_grow` | Flexbox §9.7 | Row `300×40`, `gap=10`; C0 `grow=1 basis=0`, C1 `grow=2 basis=0`, C2 `w=50px shrink=0` | Free `300 - 50 - 20 = 230`: C0 `(0,0,77,40)`, C1 `(87,0,153,40)`, C2 `(250,0,50,40)` (snapped at `1.0×`) |
| `flex_weighted_shrink_freeze` | Flexbox §9.7 | Row `200×40`; C0 `basis=150 shrink=1 min_w=120`, C1 `basis=150 shrink=1` | Overflow `100`; C0 freezes at `min_w=120`; remaining `80` goes to C1 `(120,0,80,40)` |
| `flex_basis_percent` | Flexbox §9.2 | Row `400×40`; C0 `basis=25%`, C1 `basis=50%` | C0 `(0,0,100,40)`, C1 `(100,0,200,40)` |
| `flex_wrap_align_content` | Flexbox §9.3, §9.6 | Row `100×100`, `wrap`, `align_content=space_between`, `gap_x=10`; 3 × `45×20` | Line 0: C0 `(0,0,45,20)`, C1 `(55,0,45,20)`; Line 1: C2 `(0,80,45,20)` |
| `flex_justify_space_between` | Box Align §5.2 | Row `200×30`, `justify=space_between`; 3 × `40×30` | C0 `x=0`, C1 `x=80`, C2 `x=160` |
| `flex_justify_space_around` | Box Align §5.2 | Row `200×30`, `justify=space_around`; 2 × `40×30` | Free `120`; half-unit `30`: C0 `x=30`, C1 `x=130` |
| `flex_justify_space_evenly` | Box Align §5.2 | Row `200×30`, `justify=space_evenly`; 2 × `40×30` | Free `120`; 3 gaps of `40`: C0 `x=40`, C1 `x=120` |
| `flex_align_self_stretch` | Flexbox §9.4 | Row `200×80`, `align_items=flex_start`; C0 `50×auto align_self=stretch`, C1 `50×20 align_self=flex_end` | C0 `(0,0,50,80)`, C1 `(50,60,50,20)` |
| `flex_baseline_mixed` | Flexbox §9.4 | Row `200×60`, `align_items=baseline`; C0 `h=20 baseline=16`, C1 `h=36 baseline=28`, C2 `h=20 baseline=16 margin_top=auto` | Max ascent `28`: C0 `y=12`, C1 `y=0`; C2 skips baseline (`margin_top=auto`) → `y=40` |
| `flex_margin_auto_center` | Flexbox §8.1 | Row `200×100`; C0 `60×40 margin=auto` | C0 `(70,30,60,40)` |
| `flex_auto_min_overflow` | Flexbox §4.5 | Row `100×40`; C0 `grow=1 shrink=1 basis=0 overflow_x=scroll` with `300px` child, C1 `w=40px shrink=0` | C0 auto min-size floor is `0` (`overflow_x != .visible`) → free `100 - 40 = 60` → C0 `(0,0,60,40)` with `content_width=300`, C1 `(60,0,40,40)` |
| `abs_insets_two_edge` | CSS Pos §3 | Relative `200×100` (`pad=10`); abs child `inset=Edges{ .left=20, .right=20, .top=10, .bottom=10 }` | Padding box is `(0,0,200,100)` → child `(20,10,160,80)` |
| `abs_nearest_positioned` | CSS Pos §3 | Root `400×300` → `position=.relative` card at `(50,50,200,100)` → `position=.static` block wrapper at `(10,20,180,60)` inside card → `position=.absolute` badge `top=4,right=4,w=16,h=16` | Badge skips `.static` wrapper and anchors to `.relative` card padding box: `(180,4,16,16)` relative to card (`(230,54,16,16)` absolute) |
| `display_none_excluded` | CSS Display §2 | Row `200×40`, `gap=10`; C0 `50×20`, C1 `display=none 50×20`, C2 `50×20` | C0 `(0,0,50,20)`, C1 `(0,0,0,0)`, C2 `(60,0,50,20)` (no double gap) |
| `block_flow_margin_collapse` | CSS 2.2 §8.3.1 | Block `200×auto`; C0 `h=30 margin_bottom=20`, C1 `h=30 margin_top=12` | Collapsed gap `max(20,12)=20`: C0 `(0,0,200,30)`, C1 `(0,50,200,30)`, parent `h=80` |
| `grid_tracks_px_pct_fr` | Grid §11 | Grid `400×100`, `cols=[80px, 25%, 1fr, 2fr]`, `col_gap=10` | `80`, `100`, free `400-80-100-30=190` → `63.33` & `126.67` (`63` & `127` snapped) |
| `grid_minmax_repeat` | Grid §7.2 | Grid `300×100`, `cols=[repeat(3, minmax(80px, 1fr))]`, `col_gap=15` | 3 cols × `90px`: `x = 0, 105, 210` |
| `grid_auto_fill_vs_auto_fit` | Grid §7.2.3.2 | Grid `300×50`, `cols=[repeat(auto_fit, minmax(80px, 1fr))]`, 2 items | 3 tracks fit initially; empty 3rd track collapses → 2 items expand to `150px` each |
| `grid_span_dense_auto` | Grid §8.5 | Grid `300×100`, `cols=[100px,100px,100px]`, `flow=row_dense`; I0 `col=span 2`, I1 `col=span 2`, I2 `auto` | I0 `(r0,c0..2)`, I1 wraps to `(r1,c0..2)`, I2 backfills `(r0,c2)` |
| `intrinsic_min_max_content` | Sizing §4 | Row `w=min_content` & `w=max_content` with text `"hello world"` (`hello`=40, `world`=42, space=6) | `min_content=42`, `max_content=88` |
| `aspect_ratio_clamped` | Sizing §4 | Box `w=200, h=auto, aspect_ratio=2.0, max_h=80` | Unclamped `h=100` → clamped `h=80`, resolved `(0,0,200,80)` |
| `rem_scaling_gui_and_tui` | §2.3 #11 | Box `w=2.0rem, pad=0.5rem` at GUI `rem_px=16` vs `rem_px=24` vs TUI `rem_px=1` (`scale=1`) | GUI 1x: `w=32, pad=8`; GUI 1.5x: `w=48, pad=12`; TUI: `w=2, pad=0` (`0.5` snaps to `0` under `round_half_toward_zero`; `1.0rem` snaps to `1`) |
| `dpi_cumulative_edge_snap` | §2.3 #12 | Row `100×20`, 3 equal `grow=1` children at `scale_factor=1.0`, `1.5`, `2.0` | `x0=0`, `x1=33.33..`, `x2=66.67..`, `x3=100`: at `1.0` widths `(33,34,33)`; at `1.5` `(33.33,33.33,33.33)` in exact device pixels `(50,50,50)` — zero gap/overlap |

### 6.3 Benchmarks and Acceptance Targets (3.5)

A native Zig benchmark binary in `tools/` (`zig build levi_bench -Doptimize=ReleaseFast`, comparing directly against WP1's `.ymir/local/runs/<run>/out/perf-baseline.md`) enforces every numeric target of `titan-prompt.md` §3.5:

| Metric | Acceptance Target | Measurement Method |
|---|---|---|
| **Unchanged frame** (1000-turn timeline on screen, no input) | Layout time `<= 10%` of full recompute | ReleaseFast p50/p95 µs/frame, caches on vs caches off |
| **Streaming 2000 tokens** (1000-turn timeline) | Only streaming turn re-solved; layout µs/frame `<= 1.2×` idle frame | Per-token append loop; verify `solved_nodes` and p50/p95 µs/frame |
| **Scrolling 1000-turn timeline** | Layout µs/frame `>= 30%` lower than WP1 Clay baseline | Smooth wheel scroll script over 1000 turns |
| **Simple flex container parity (WP5)** | No slower than Clay baseline on containers using no new features | Clay vs Levi p50/p95 µs/frame on gallery & timeline without Layer 3 cache |
| **Per-frame heap allocations** | **0 allocations/frame** in all scenarios | `std.testing.FailingAllocator` / counting allocator after warm-up frame |
| **Cache memory** | Strictly bounded and reported | Print `LayoutStore.stats()` bytes/capacity per layer (L1/L2/L3/L4) |
| **Telemetry output** | Always printed by bench runner | Layout nodes/frame, solved nodes/frame, render commands/frame, L1/L2/L3 hit rates |

Every feature in §2.3 also ships with a Titan API, a gallery story entry, and a golden test before its work package closes.

### 6.4 WP5b Atomic Clay Removal Checklist

When the WP5 Clay-vs-Levi oracle passes all 5 scenes and Levi meets or beats the WP1 Clay baseline, remove Clay in **one single atomic commit**:

1. **Delete Clay bindings & C translation unit:**
   - Remove `ui/ymui/clay.zig`.
   - Remove `ui/ymui/clay.c`.
2. **Remove all residual Clay imports, calls, tests, and workarounds in `ui/ymui/` and `ui/ymui/kit/`:**
   - Core: `ui/ymui/context.zig` (remove `clay_context`, `clay_error_count`, `clay_elements_max`, `clay_measure_words_max`, `CLAY_ELEMENTS_DEFAULT`, `CLAY_MEASURE_WORDS_*`, `Clay_Initialize`, `Clay_BeginLayout`, `Clay_EndLayout`, `Clay_SetMeasureTextFunction`, `Clay_ResetMeasureTextCache`, `Clay_UpdateScrollContainers`, `Clay_SetPointerState`, `convert`), `ui/ymui/element.zig`, `ui/ymui/elements.zig`, `ui/ymui/layer.zig`, `ui/ymui/view.zig`, `ui/ymui/capture.zig`, `ui/ymui/canvas.zig`, `ui/ymui/id.zig` (remove `Id.clay_id()`), `ui/ymui/root.zig` (remove `pub const clay`).
   - Supporting modules & tests: `ui/ymui/frame_test.zig` (`:67,73,257,648-748`, replacing Clay capacity-overflow tests with Levi `CapacityExceeded` recovery tests), `ui/ymui/command.zig` (`:1-2,541,645`), `ui/ymui/metrics.zig` (`:1,361`), `ui/ymui/cells.zig` (`:18`), `ui/ymui/view_test.zig` (`:65`).
   - Kit workarounds: `ui/ymui/kit/{MeasuredList,Tab,collapsible,page_column,settings_row}.zig`.
3. **Update GUI and App callers, telemetry, settings, About notice, and tests:**
   - `ui/gui/headless_run.zig:1781` (replace `ymui.clay.Color` with core color type).
   - `ui/gui/frame_stats.zig:12` (rename `Zone.clay` → `Zone.levi` / `Zone.layout`).
   - `ui/gui/settings.zig:76` (replace `clay_elements_max` with Levi slot capacity option).
   - `ui/gui/tab_paint_test.zig:2044-2135` (migrate `CLAY_MEASURE_WORDS_*`, `clay_measure_words_max`, `clay_error_count` assertions to Levi `MeasureCache` / layout error stats).
   - `ui/gui/paint.zig:28,40,1736` and `ui/gui/image_store_test.zig:89` (update Clay comments/test title).
   - `ui/app/qa_fuzz_test.zig:145,479,495,498,819,820,948` and `ui/app/layouts/sidebar/sidebar_child_test.zig:309` (replace `clay_error_count` and `clay_elements_max` with Levi counters/options).
   - `ui/app/pages/settings/settings_about.zig:110` (**mandatory per §7.1:** remove `"Clay (Zlib)"` from the in-app About licence summary in the same atomic commit).
   - `ui/app/{diff_body,diff_view,screens_test,settings_window,settings_window_test,timeline_view}.zig` (remove stale Clay comments and workarounds).
4. **Remove dependency pin, build steps, release checks, and server test fixtures:**
   - `build.zig.zon:161-165`: delete the `.clay = .{ ... }` entry.
   - `build.zig`: delete `clay_source`, `clay_lib`, `clay_license` (`:1374-1376`), `ymui.linkLibrary(clay_lib)` and `ymui_test.linkLibrary(clay_lib)` (`:1391-1392`), the `clay_license` parameter and `share/licenses/clay/LICENSE.md` install step (`:1793,1914,2028,2038`), and `build_clay_library` (`:2274-2285`).
   - `tools/release/plan.zig:314,534`: remove `"clay"` from `NOT_LINKED` and its unit test assertion.
   - `server/src/update_install.zig:780`: replace synthetic test fixture `"licenses/clay-LICENSE.md"` with an active shipped dependency licence path (and rename the unrelated synthetic package string `"clay"` in `server/src/harness/missing.zig:378-404` to `"demo_pkg"` so the repo-wide grep stays zero-hit).
5. **Update third-party notices, registry, and instructions:**
   - `THIRD_PARTY.md:54-55`: remove Clay and `share/licenses/clay/`.
   - Verify `licenses/clay-LICENSE` is absent (Levi derives zero code or tables from Clay, so no Clay licence ships; per §7.1, if any Clay algorithm or table were ever derived line by line, `licenses/clay-LICENSE` would be retained with zlib clause 2 notice instead).
   - `docs/architecture/primitives.zon:241-242`, `AGENTS.md:5`, `docs/gui.md`, `docs/gui-gaps.md`, and `docs/ymui-elements.md`: update `ui/ymui` layout references from Clay to Levi (historical `docs/lessons/decisions/tui-and-gui-present-the-same-server-data-the-tui-uses-clay-a.md` is already marked superseded by `levi-replaces-clay-as-the-sole-native-zig-layout-engine.md`).
6. **WP5b verification gate:**
   - Case-insensitive word/prefix grep `(?i)\bclay\b|clay_` across `ui/`, `tools/`, `server/`, `build.zig`, `build.zig.zon`, `THIRD_PARTY.md`, `AGENTS.md`, and `docs/architecture/primitives.zon` (excluding only historical `docs/design/`, `docs/lessons/`, and `docs/metrics/`) confirms **zero** remaining matches.
   - `zig build check`, `zig build gui -Dui=gui`, `zig build gui_test -Dui=gui`, `zig build release_dry`, `zig build doc_check`, and `zig build diff_lint -Dbase=main` all pass cleanly.
### 6.5 Design-Reference Credits (`THIRD_PARTY.md` & `README.md`, §7.1)

Per `titan-prompt.md` §7.1, GPUI, gpui-component, Rune, and Taffy are **read-only design references** (no upstream source code, tables, shaders, assets, or test data are shipped, so no licence files are installed into `licenses/`). Credit them in one place when Levi/Titan code lands:

1. **New section in `THIRD_PARTY.md`:**

```markdown
## Design references (no code shipped)

The Zig GUI framework (Titan) and layout engine (Levi) were written from scratch in Zig from
public specifications and by studying the architecture and behavior of these open-source projects
(no upstream code, tables, shaders, assets, or test data are shipped):

| Project | URL | Licence | Pinned revision read | Model & behavior studied |
|---|---|---|---|---|
| GPUI (Zed Industries) | https://github.com/zed-industries/gpui | Apache-2.0 | `272c7ad7bb4a` | Per-id-path layout cache and slot reuse, keyed leaf measurement, device-pixel rounding, cached view prepaint/paint replay, container queries, fluent style helpers |
| gpui-component (Longbridge) | https://github.com/longbridge/gpui-component | Apache-2.0 | `3cd7ee629fb3` | Secondary component behaviors where Rune had no equivalent (chat scroll anchoring, settings layout, live regions) |
| Rune (Anomaly; `rune-layout`) | https://github.com/anomalyco/rune | MIT | `f993510d` | Phase-aligned SoA `LayoutStore`, compact 48-byte hot style with two-tier cold pools, 9-bucket inline node cache, explicit-stack iterative solver |
| Taffy (DioxusLabs) | https://github.com/DioxusLabs/taffy | MIT | Via GPUI `272c7ad7bb4a` | CSS Block, Flexbox, and Grid behavioral specification model, intrinsic sizing, baseline alignment |
```

2. **One-line credit in `README.md` (under `## Licence`, line 150):**

```markdown
The desktop UI framework and layout engine draw architectural inspiration from GPUI, Rune, Taffy, and gpui-component; see [THIRD_PARTY.md](THIRD_PARTY.md).
```

3. **Clean-room derived-code safeguard (§7.1):**
   - Code comments and commit messages describe Levi and Titan strictly in their own terms.
   - If any future work package ever derives an algorithm, table, shader, or test fixture line by line from an external reference, work must stop immediately to record it as shipped third-party code in `THIRD_PARTY.md` with its full licence notice in `licenses/` (Apache-2.0 change notice or MIT copyright/permission notice).
