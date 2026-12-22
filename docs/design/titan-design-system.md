# Titan Design-System Framework — Architecture and API Design (WP4)

Date: 2026-12-18 · Scope: WP4 design specification for `ui/ymui/titan/` (L3 design-system machinery, tokens, recipes, parts/slots, headless behaviors, keyed retained state, scoped overrides, tooling) and its boundary with L1 Core (`ui/ymui/`), L2 Levi (`ui/ymui/levi/`), L4 App Components (`ui/app/components/`), and L5 Screens (`ui/app/`).

## Sources and Design References Inspected

### Internal Repository & Design Sources
- **Project prompt & decisions:** `.ymir/local/prompts/titan-prompt.md` (§1, §2, §2b, §2c, §4.1–4.4, §7.1) and `docs/design/levi.md` (§1.2–1.4, §2.2, §3.1–3.4, §5.3–5.4).
- **Legacy `ui/ymui/` core:** `ui/ymui/style.zig:1-165`, `ui/ymui/themes.zig:1-280`, `ui/ymui/themes/aurora.zig:1-45` (`licenses/aurora-LICENSE`), `ui/ymui/metrics.zig:1-130,250-410`, `ui/ymui/command.zig:25-65,148-195`, `ui/ymui/context.zig:74-78,430-436,513,886,1013-1017,1472-1479,1700-1704,1923`, `ui/ymui/state.zig:1-192`, `ui/ymui/id.zig:1-57`, `ui/ymui/elements.zig:825-860,1590,2611-2655`, `ui/ymui/animation.zig:108-190`.
- **Legacy `ui/ymui/kit/` widgets:** `ui/ymui/kit/button.zig:1-130,180-281`, `ui/ymui/kit/side_row.zig:1-89`, `ui/ymui/kit/settings_row.zig:1-110,150`, `ui/ymui/kit/fold_entry.zig:1-17`, `ui/ymui/kit/text_field.zig:1-65,925,1015,1181`, `ui/ymui/kit/select.zig:1-70,459`, `ui/ymui/kit/dialog.zig:40-75,229,317,459,611`, `ui/ymui/kit/clipboard.zig:1-25,156`.
- **Screen coupling in `ui/app/`:** `ui/app/app.zig:13-55`, `ui/app/layouts/sidebar/sidebar.zig:14-44,196-220,2077,2367-2379,2537-2558,2701,2799-2823,2905-3097`, `ui/app/pages/chat/composer/composer.zig:10-25`, `ui/app/pages/settings/SettingsPages.zig:13-14,1138`, `ui/app/pages/usage/UsagePage.zig` (52 direct `ymui.`/`metrics.` references; 146 files in `ui/app/` import `"ymui"` directly).

### Primary External Architectural References (Behavior Only)
- **Rune** (`f993510d`):
  - Data-driven theme files and sRGB/linear blend solving: `crates/rune-core/src/theme.rs:1-49`.
  - Semantic token schema (`Palette`, `StateColors`, hashable tokens for memoization): `crates/rune-kit-core/src/tokens/kit.rs:1-54`.
  - Typed extension tokens without forking core (`KitExt`, `KitExtensions`): `crates/rune-kit-core/src/tokens/ext.rs:1-80`.
  - Scoped subtree themes and environment-keyed snapshot cache (`KitEnv`, `KitTheme`, `BUILT = 4`, `KitCx::with_kit`): `crates/rune-kit-core/src/tokens/theme.rs:14-60,240-307`.
  - Layered motion-token architecture (architecture only; Ymir defines its own native timing table grounded in `ui/ymui/animation.zig` and `ui/ymui/kit/collapsible.zig:22`): `crates/rune-motion/src/tokens.rs:1-65`.
  - Zero-look headless behaviors, WAI-ARIA role/state wiring, disabled-safe activation, list navigation, type-ahead pause, outside-press/Escape dismissal, and floating collision math: `crates/rune-headless/src/lib.rs:1-60`, `controls.rs:1-80`, `list_nav.rs:1-65`, `dismiss.rs:1-45`, `floating.rs:1-45`, `select.rs:1-55`.
  - External theme pack declaration, font/icon bundling, and bounded streaming JSON validation: `themes/opencode/src/lib.rs:1-70`, `themes/opencode/src/pack.rs:1-80`, `themes/opencode/assets/theme.json:1-65`.
- **GPUI** (`272c7ad7bb4a`):
  - Fluent element styling helpers over explicit styles (no CSS selectors/cascade): `crates/gpui/src/styled.rs:15-70`.
  - Element composition traits (`IntoElement`, `Render` retained views vs. `RenderOnce` data components, `ParentElement`): `crates/gpui/src/element.rs:155-205`.
  - Hierarchical keyed retained state (`use_keyed_state`, `use_state`, `with_element_state`) keyed by `(GlobalElementId, TypeId)` with runtime type verification and reentrancy guards: `crates/gpui/src/window.rs:4864-4982`.
  - Touching retained state keys on cached subtree replay (`accessed_element_states`): `crates/gpui/src/window.rs:4519-4560` (paired with `docs/design/levi.md:922`).

### Secondary External Reference (`gpui-component`, `3cd7ee629fb3`) — Explicit Scope Justification
Per `titan-prompt.md` §1 & §4.2, Rune covers the primary component catalog. The items below are drawn from `gpui-component` **solely where Rune has no direct equivalent**:

| Item | `gpui-component` Reference | Why Included (Gap in Rune) | Where It Lives in Titan / L4 |
|---|---|---|---|
| `selected` vs. `open` trigger state separation & `Disableable`/`FocusableExt`/`Collapsible` | `crates/base/src/component_traits.rs:1-56` | Rune embeds trigger states per-widget and does not separate view selection (`selected`) from attached overlay openness (`open`) on shared triggers (e.g., sidebar row with context menu). | `titan/base/selection.zig`, `InteractionState` (§4, §6) |
| Toolbar-context sizing override (`prepare_for_toolbar`) & trigger/dropdown column alignment (`input_px + border - list_pad`) | `crates/component/src/sizing.rs:170-222` | Rune has no uniform toolbar-density adaptation protocol or trigger-to-popup text-column inset equation. | Scoped overrides (§8) + `Select`/`Menu` recipes (§4) |
| Chat `MessageScroller` bottom-follow anchoring & jump-to-bottom | `crates/component/src/message_scroller.rs:14-35` | Rune's `virtual_list` is generic and lacks streaming chat bottom-follow anchor semantics. | `titan/layout/MeasuredList.zig` + L4 timeline (§9) |
| Structured `Settings` page/group/item/fields schema | `crates/component/src/setting/{page,group,item}.rs` | Rune has no dedicated settings-page/section/dirty-reset layout abstraction. | `titan/shell/` + L4 `settings_row.zig` (§9) |
| Cross-platform `native_menu` with explicit Windows + fallback bridge | `crates/component/src/native_menu/{mod,macos,windows,fallback}.rs` | Supplements Rune's native menu behavior with explicit Windows and non-native fallback parity. | `titan/overlays/native_menu.zig` + L0 bridge |
| Declarative `LiveRegion` accessibility element | `crates/component/src/live_region.rs:7-31` | Rune announces via imperative `Tx` calls rather than a declarative polite/assertive live-region element. | `titan/content/live_region.zig` |
| Animated `Shimmer` text highlight (`Relative`/`Absolute` spread, minimum lightness gap) | `crates/component/src/shimmer.rs:11-35` | Rune has no animated text-shimmer highlight primitive for streaming/thinking states. | `titan/content/shimmer.zig` |
| Chat `Bubble` variants & reaction attachment edge | `crates/component/src/bubble.rs:11-35` | Rune has no chat-bubble component. | `titan/content/bubble.zig` / L4 timeline (§9) |
| Chat `Attachment` chip lifecycle (`Pending`/uploading/ready/failed) | `crates/component/src/attachment.rs:30-35` | Rune has no chat attachment chip component. | `titan/content/attachment.zig` / L4 composer (§9) |
| Aurora Light palette data (already in Ymir) | `ui/ymui/themes/aurora.zig:1-45`, `licenses/aurora-LICENSE` | Existing Apache-2.0 palette data; remains attributed in `licenses/aurora-LICENSE` and `THIRD_PARTY.md` (§7.1). | Runtime theme pack `aurora_light.zon` (§2) |

---

## 1. Verified Root Causes of Legacy `ui/ymui/kit/` Failure (§4.1)

An audit of `ui/ymui/`, `ui/ymui/kit/`, and `ui/app/` confirms all six hypotheses from `titan-prompt.md` §4.1 and uncovers five additional structural defects that prevented building a clean, reusable design system on top of legacy `ymui`.

### 1.1 Confirmed Hypotheses (1–6)

1. **The set of visual looks is closed in L1 Core (`StyleId`).**
   - `ui/ymui/style.zig:93-132` defines a single global `StyleId` enum (`filled`, `tinted`, `transparent`, `subtle`, `icon`, `list`, `toggle`, `segment`, `menu_item`, `card`, `danger`, `link`, ...).
   - `ui/ymui/command.zig:169` stores `styles: std.EnumArray(style.StyleId, style.Style)` directly inside `command.Theme`.
   - **Consequence:** Adding a new component look or brand variant requires editing L1 Core (`style.zig`), recompiling every theme table, and coupling core primitives to downstream visual variants.

2. **A `Look` encodes only colors and opacity — never geometry, typography, elevation, or motion.**
   - `ui/ymui/style.zig:31-48` defines `Look` with only five fields: `fill`, `text`, `border`, `fill_opacity`, `text_opacity`.
   - `ui/ymui/style.zig:50-56` (`Style`) adds only a single `hover_fade: bool`, one `border: BorderKind`, and one `radius: Radius` shared across all sizes and states.
   - **Consequence:** Heights, horizontal/vertical padding, icon-to-label gaps, border widths per state, font roles, shadows, and transition timings cannot be expressed in a theme or style. Components hardcode them directly (`ui/ymui/kit/button.zig:195-225` switches on `size` and `inset` to pick `.sm`, `.toolbar_pad`, `.md`, `.lg`, `.row_gap`; `ui/ymui/kit/settings_row.zig:27-30` hardcodes `PAGE_WIDTH_MAX = 720`, `ROW_HEIGHT_MIN = 36`, `TEXT_WIDTH_MIN = 160`) or delegate to hardcoded tables in `ui/ymui/metrics.zig:277-314,342-353`.

3. **Component variants are closed enums mapped lossily to core `StyleId`s.**
   - `ui/ymui/kit/button.zig:31-68` hardcodes `Button.Variant` (`primary`, `secondary`, `subtle`, `danger`, `icon`, `link`) with a rigid `Variant.style() -> StyleId` table (`primary -> .tinted`, `secondary -> .filled`) and lossy reverse `Variant.of(StyleId)` (`else => .secondary`).
   - Special-case visual rules leak into control flow instead of data: `kit/button.zig:190` special-cases `options.loading and variant != .danger`, and `kit/button.zig:242` special-cases `if (variant == .link and hit.hovered) mods.underline = true`.

4. **No named parts or replaceable slots — widgets lower through opaque builders.**
   - `ui/ymui/kit/button.zig:108-115` creates an opaque `elements.widget(.{ .lower = lower, .data = 0 })` (`ui/ymui/elements.zig:828-831,1590`), and `draw()` (`kit/button.zig:203-260`) emits fixed leading icon, text label, and trailing icon elements inline.
   - **Consequence:** A caller cannot override the style of an inner part (e.g., muted trailing icon, semibold label, pill container radius) or substitute a custom slot (e.g., an unread counter badge or keyboard hint) without forking the widget file.

5. **Retained state relies on hand-picked numeric `slot: u32` arguments, causing namespace collisions, 64-byte caps, and O(`slots_max`) sweeps.**
   - `Context.state(T, id, slot, initial)` (`ui/ymui/context.zig:1472-1475`) delegates to `state.Store.get(T, .{ .id = id, .slot = slot }, initial)` (`ui/ymui/state.zig:18-22,87-114`), keying on `(Id, u32)` rather than `(Id, TypeId)`.
   - Across `ui/ymui/` (59 `.state(` call sites, 25 inside `kit/`), widgets invent ad-hoc numeric namespaces to avoid colliding on the same element ID:
     - `ui/ymui/kit/dialog.zig:459` uses `ctx.state(ModalOrder, .none, 2, .{})` and `dialog.zig:611` uses `ctx.state(OpenModal, .none, OPEN_SLOT_BASE + order.open_len, .{})` under global `.none`.
     - `ui/ymui/elements.zig:2623,2643` and `ui/ymui/components.zig:81` reserve global constants `STATE_HOVER` and `STATE_SCROLL`.
     - `ui/ymui/kit/clipboard.zig:156` reserves `FEEDBACK_SLOT`; `ui/ymui/kit/settings_row.zig:150` uses `@intCast(slot)`.
     - `ui/ymui/animation.zig:118,178` hashes a prefix tag into `u32` via `slot_of(animation_slot, key)` and `slot_of(timer_slot, key)`.
   - Beyond slot collisions, `ui/ymui/state.zig:15-16` imposes a rigid `value_bytes_max = 64` cap with no `deinit` hook on eviction, `state.zig:127-137` scans all `slots_max` slots linearly every frame regardless of live count, and `Store` exposes no inspector enumeration API.

6. **Ymir-specific application widgets are mixed into the generic `ui/ymui/kit/` folder.**
   - `ui/ymui/kit/side_row.zig:1-89` (project/session/subagent sidebar rows with `right_press`), `ui/ymui/kit/settings_row.zig:1-377` (`RESET_ICON`, `RESET_TIP`, `PAGE_WIDTH_MAX = 720`), `ui/ymui/kit/settings_page.zig`, `ui/ymui/kit/fold_entry.zig:1-17` (Git branch/commit/stash and jj bookmark rows), and `ui/ymui/kit/diff_stat.zig` sit directly beside generic `button.zig`, `select.zig`, `text_field.zig`, and `dialog.zig`.

### 1.2 Additional Root Causes Found in `ui/ymui/` and `ui/app/` (7–11)

7. **App-specific tokens and widget state leaked downward into L1 Core.**
   - `ui/ymui/command.zig:26-65` mixes foundational colors (`background`, `surface`, `text`) with Ymir IDE/chat tokens (`bubble`, `diff_add`, `diff_remove`, `tab_hover`, `splitter`, `pane_border`, `title_bar`) inside the render-command `ColorToken` enum.
   - `ui/ymui/command.zig:148-170` hardcodes Ymir-specific optional fields (`diff_add_gutter`, `diff_remove_gutter`, `diff_line_number`, `diff_add_ink`, `diff_remove_ink`, `session_current_ink`, `diff_selection_bg`, `notice_success_border`) onto `command.Theme`.
   - `ui/ymui/metrics.zig:12-40,60-71` hardcodes component/screen measurements (`tab_gap`, `toolbar_pad`, `picker_lead`, `picker_tail`, `file_icon_gap`, `menu_row_gap`, `menu_hover_inset`, `bubble`, `chip`, `checkbox`, `field`) directly in core `Space` and `Radius` enums.
   - `ui/ymui/context.zig:430-436,513,1013-1017,1700-1704,2054` embeds `SETTINGS_ROWS_MAX = 16`, `settings_row_depth`, `settings_row_child_mask`, and `settings_row_titles` directly in L1 `Context` because `Context` has no generic scoped override/provider stack.

8. **Themes are closed comptime presets decoupled from `Metrics`, with no runtime schema.**
   - `ui/ymui/themes.zig:22-68` encodes all 45 presets in a closed `ThemeId` enum. There is no JSON/ZON runtime theme file format, no validation/fallback pipeline, no paired light/dark theme binding, and no system accent integration.
   - Because `Metrics.pixels()` (`ui/ymui/metrics.zig:277-314`) and `Metrics.cells()` (`metrics.zig:250-274`) live completely outside `Theme`, switching themes can only repaint colors — it can never change corner language, border weight, spacing density, typography scale, or motion feel.

9. **Dual-unit (GUI pixel vs. TUI cell) branching leaks into widgets and screens.**
   - Because legacy styles do not resolve unit-aware geometry, both widgets (`kit/button.zig:194,208-213`, `kit/side_row.zig:56`) and screens (`ui/app/layouts/sidebar/sidebar.zig:196-201,2077,2367-2370,2537-2558,2701,2799-2806,2905-2908`) repeatedly branch on `ctx.metrics.unit == .pixel` / `.cell` and perform manual `ctx.metrics.line / 20` arithmetic.

10. **Dual imperative/declarative widget APIs and hidden thread-local context access.**
    - Legacy `kit/` duplicates entry points: imperative `draw(ctx, ...)` (`kit/button.zig:180-263`) alongside builder-tree `Button.new(name)` (`kit/button.zig:108-115`).
    - Builder methods that do not take `*Context` reach for hidden thread-local state (`elements.active_window().context().metrics.unit == .pixel` at `ui/ymui/kit/side_row.zig:56`), breaking pure construction and complicating subtree caching and testing.

11. **Unenforced layer boundary: 146 files in `ui/app/` import L1 `ymui` directly.**
    - Screens (`ui/app/app.zig:14-17,23`, `ui/app/layouts/sidebar/sidebar.zig:14,37-44`, `ui/app/pages/chat/composer/composer.zig:10-22`, `ui/app/pages/settings/SettingsPages.zig:13-14`, `ui/app/pages/usage/UsagePage.zig` with 52 `ymui.`/`metrics.` calls) bypass any design-system boundary and directly couple to `ymui.elements`, `ymui.element.interact`, `ymui.metrics`, `ymui.command.ColorToken`, `ymui.view`, and `ymui.Context`.

---

## 2. Three-Level Token System & Runtime Theme Files (§4.3 #1)

Titan replaces the flat `ColorToken` + hardcoded `Metrics` split with a strict **three-level token hierarchy** compiled once per theme/environment change into an immutable, zero-allocation POD snapshot (`CompiledTheme(DS)`).

```
Level 1: PrimitiveTokens  (raw palettes, numeric spacing/radius/type/shadow/motion scales)
            │
            ▼  mapped per Appearance (light/dark) + Unit (.pixel/.cell) + System Accent
Level 2: SemanticTokens   (surfaces, ink, accent, status, borders, space/radius/type/elevation/motion roles)
            │
            ▼  consumed by component recipes & overridable per theme
Level 3: ComponentTokens  (button height/pad/gap/radius per size, input/row/overlay dimensions)
```

### 2.1 Level 1 — Primitive Tokens (`ui/ymui/titan/tokens/primitive.zig`)

Primitives carry no UI role meaning. They define named color scales (12-step neutral/brand/status ramps + alpha ramps) and unit-neutral base scales:

```zig
pub const ScaleStep = enum(u4) { s1, s2, s3, s4, s5, s6, s7, s8, s9, s10, s11, s12 };

pub const ColorRamp = std.EnumArray(ScaleStep, Rgba);

pub const Easing = enum(u8) { linear, out_cubic, in_out_cubic }; // ui/ymui/animation.zig:45
pub const Pacing = enum(u8) { display, decorative };            // ui/ymui/animation.zig:47

pub const MotionCurve = union(enum) {
    instant,
    tween: struct {
        duration_ms: u32,
        easing: Easing = .out_cubic,
        pacing: Pacing = .display,
    },
    spring: struct {
        duration_ms: u32,
        damping_ratio: f32 = 1.0, // 1.0 = critically damped, < 1.0 = underdamped
        pacing: Pacing = .display,
    },
};

/// Ymir-native motion primitives grounded in `ui/ymui/animation.zig` (33 ms decorative clock,
/// `out_cubic` / `in_out_cubic` easing, zero-duration `reduce_motion`) and
/// `ui/ymui/kit/collapsible.zig:22` (`MOTION_MS = 120`).
pub const MotionPrimitives = struct {
    none: MotionCurve = .instant,
    micro: MotionCurve = .{ .tween = .{ .duration_ms = 80, .easing = .out_cubic } },
    disclosure: MotionCurve = .{ .tween = .{ .duration_ms = 120, .easing = .out_cubic } },
    overlay_in: MotionCurve = .{ .tween = .{ .duration_ms = 150, .easing = .out_cubic } },
    overlay_out: MotionCurve = .{ .tween = .{ .duration_ms = 110, .easing = .out_cubic } },
    panel: MotionCurve = .{ .tween = .{ .duration_ms = 180, .easing = .in_out_cubic } },
    decorative_step_ms: u32 = 33, // ui/ymui/animation.zig:15
};

pub const PrimitiveTokens = struct {
    neutral: ColorRamp,
    neutral_alpha: ColorRamp,
    accent: ColorRamp,
    danger: ColorRamp,
    warning: ColorRamp,
    success: ColorRamp,
    info: ColorRamp,

    /// Base pixel scales at UI scale 1.0 (derived cell table lives in SemanticTokens).
    space_px: [12]f32 = .{ 0, 2, 4, 6, 8, 10, 12, 16, 20, 24, 32, 48 },
    radius_px: [7]f32 = .{ 0, 3, 4, 6, 8, 12, 9999 },
    border_px: [4]f32 = .{ 0, 1, 1.5, 2 },
    motion: MotionPrimitives = .{},
};
```

### 2.2 Level 2 — Semantic Tokens (`ui/ymui/titan/tokens/semantic.zig`)

Semantic tokens encode intent, never widget-specific brand hacks. Both GUI (`.pixel`) and TUI (`.cell`) resolve through the same enum keys (`SpaceToken`, `RadiusToken`, `BorderToken`, `TypeRole`, `ElevationToken`, `MotionRole`), eliminating `ctx.metrics.unit == .pixel` branches from components and screens.

```zig
pub const ColorRole = enum(u8) {
    transparent,
    // Surfaces
    canvas,
    surface,
    surface_raised,
    surface_sunken,
    surface_overlay,
    surface_inverse,
    scrim,
    // Ink
    ink_primary,
    ink_secondary,
    ink_muted,
    ink_faint,
    ink_inverse,
    ink_on_accent,
    // Accent & interactive fills
    accent_bg,
    accent_bg_hover,
    accent_bg_active,
    accent_fg,
    accent_border,
    focus_ring,
    hover_fill,
    active_fill,
    selection_fill,
    text_selection_fill,
    // Borders
    border_subtle,
    border_default,
    border_strong,
    border_focus,
    // Status (4 × 4 roles)
    danger_bg,
    danger_fg,
    danger_border,
    danger_icon,
    warning_bg,
    warning_fg,
    warning_border,
    warning_icon,
    success_bg,
    success_fg,
    success_border,
    success_icon,
    info_bg,
    info_fg,
    info_border,
    info_icon,
};

pub const SpaceToken = enum(u8) { none, xxs, xs, sm, md, lg, xl, xxl, xxxl };
pub const RadiusToken = enum(u8) { none, xs, sm, md, lg, xl, full };
pub const BorderToken = enum(u8) { none, hairline, thin, focus };
pub const TypeRole = enum(u8) { body, label, label_strong, caption, stat, heading_sm, heading_md, heading_lg, mono, editor };
pub const ElevationToken = enum(u8) { flat, raised, floating, modal };
pub const MotionRole = enum(u8) { none, hover, press, disclosure, panel, overlay_enter, overlay_exit };

pub const Shadow = struct {
    offset_y: f32 = 0,
    blur_radius: f32 = 0,
    spread: f32 = 0,
    color: Rgba = .transparent,
    pub const none: Shadow = .{};
};

pub const TypeRoleSpec = struct {
    family: FontFamily = .ui,
    em_px: f32 = 14,
    line_height_px: f32 = 20,
    weight: FontWeight = .regular,
    letter_spacing: f32 = 0,
    tui_bold: bool = false,
    tui_dim: bool = false,
};

pub const SemanticTokens = struct {
    colors: std.EnumArray(ColorRole, Rgba),
    code: std.EnumArray(CodeRole, Rgba),
    space: std.EnumArray(SpaceToken, f32),     // resolved for active Unit, ui_scale, and Density
    radius: std.EnumArray(RadiusToken, f32),   // 0 or 1 in TUI cell mode; scaled logical px in GUI
    border: std.EnumArray(BorderToken, f32),   // 0 or 1 cell in TUI; scaled px in GUI
    typography: std.EnumArray(TypeRole, TypeRoleSpec),
    elevation: std.EnumArray(ElevationToken, Shadow),
    motion: std.EnumArray(MotionRole, MotionCurve),
    /// Base 1.0 rem size passed into `levi.LayoutEnv.rem_px` (`docs/design/levi.md` §1.4).
    rem_px: f32 = 16.0,
};
```

**sRGB vs. Linear Blend Equivalence:** Following the blend semantics studied in `rune-core/src/theme.rs:14-19`, a theme declares `"blend": { "mode": "srgb" | "linear", "over": "canvas" }`. When compiled for a linear-light window, translucent semantic colors are pre-solved once during theme compilation over the declared base surface so composited pixels match sRGB authoring intent with zero per-frame math.

### 2.3 Level 3 — Component Tokens (`ui/ymui/titan/tokens/component.zig`)

Component tokens express per-control dimensions and structural defaults derived from Level 2 and overridable per theme. `titan.tokens.ControlSize` (`xs`, `sm`, `md`, `lg`) is shared across core `ComponentTokens` and built-in Titan controls so `CoreTokens` remains non-generic; design systems customize metrics for each size via theme files or defaults, and custom DS-owned components may declare their own closed `Size` enum in `DS.CustomRecipes` (§3.1, §4.3):

```zig
pub const ControlSize = enum(u8) { xs, sm, md, lg };

pub const ButtonSizeMetrics = struct {
    height: f32,       // e.g. 18, 22, 28, 32 px in GUI; 1 cell in TUI
    pad_x: f32,
    pad_y: f32,
    gap: f32,
    icon_size: f32,
    radius: RadiusToken,
    type_role: TypeRole,
};

pub const ComponentTokens = struct {
    button: std.EnumArray(ControlSize, ButtonSizeMetrics),
    input: std.EnumArray(ControlSize, InputSizeMetrics),
    row: std.EnumArray(ControlSize, RowSizeMetrics),
    overlay: OverlayTokens, // popup_padding, popup_radius, menu_row_gap, backdrop_scrim
};
```

### 2.4 Runtime Theme File Schema (JSON & ZON), Validation, Fallback & System Appearance

Themes are plain data files loadable at runtime (`.json` for user/third-party themes and live editor export; `.zon` for native Zig theme bundles and comptime defaults).

```json
{
  "schema_version": 1,
  "name": "Targino",
  "author": "Ymir",
  "extends": "titan:default",
  "blend": { "mode": "srgb", "over": "canvas" },
  "primitives": {
    "colors": {
      "ink_0": "#f4f4f6",
      "bg_0": "#121317",
      "bg_1": "#181a20",
      "accent_9": "#5b8def"
    },
    "numbers": {
      "radius_control": 6,
      "radius_card": 8
    }
  },
  "modes": {
    "dark": {
      "colors": {
        "canvas": "$primitives.colors.bg_0",
        "surface": "$primitives.colors.bg_1",
        "ink_primary": "$primitives.colors.ink_0",
        "accent_bg": "$primitives.colors.accent_9",
        "hover_fill": "alpha($primitives.colors.ink_0, 0.06)",
        "danger_bg": "mix($primitives.colors.bg_1, #e5484d, 16)"
      },
      "radius": { "md": "$primitives.numbers.radius_control", "lg": "$primitives.numbers.radius_card" }
    },
    "light": {
      "colors": {
        "canvas": "#ffffff",
        "surface": "#f4f5f7",
        "ink_primary": "#111318",
        "accent_bg": "#2b63d9"
      }
    }
  },
  "components": {
    "button": {
      "md": { "height": 28, "pad_x": 10, "radius": "md" }
    }
  },
  "recipes": {
    "button": {
      "variants": {
        "primary": { "root": { "border": "none", "shadow": "raised" } }
      }
    }
  },
  "extensions": {
    "ymir": {
      "dark": {
        "diff_add_gutter": "#2a5a3c",
        "session_current_ink": "$modes.dark.colors.accent_fg"
      },
      "recipes": {
        "side_row": {
          "variants": {
            "active": { "root": { "fill": "$modes.dark.colors.selection_fill" } }
          }
        }
      }
    }
  }
}
```

#### Validation, Limits & Deterministic Fallback
- **Resource & safety limits** (informed by `themes/opencode/src/pack.rs:9-62`):
  - `MAX_THEME_BYTES = 512 * 1024` (512 KiB).
  - `MAX_ALIAS_DEPTH = 16` with cycle detection (`error.CyclicTokenReference`).
  - `MAX_PARSE_DEPTH = 32`; all numeric values validated as finite and within sane bounds (e.g., `0 <= radius <= 1024`, `4 <= em_px <= 128`).
  - String-to-enum conversion (`std.meta.stringToEnum`) runs **strictly at parse time**. Unknown keys inside core blocks emit structured `ThemeWarning`s (or fail in strict validation mode for CI/gallery); unknown `extensions.<namespace>` blocks are ignored cleanly by design systems that do not own `<namespace>`.
- **Deterministic fallback chain:**
  `Loaded Theme File -> extends Base Preset -> DesignSystem Comptime Default -> Titan Core Default`.
  A partial theme file specifying only 6 colors is valid and automatically derives every remaining semantic, component, and recipe token.
- **Fault isolation:** Invalid theme files return `ThemeLoadError { path, line, col, field, kind }`, never panic or leave a partially mutated theme, and preserve the previous valid `CompiledTheme(DS)`.
- **Light/Dark Modes & System Appearance + Accent:**
  ```zig
  pub const AppearancePreference = enum(u8) { system, light, dark };
  pub const Density = enum(u8) { compact, comfortable, spacious };

  pub const ThemeEnv = struct {
      dark: bool = true,
      follow_system_accent: bool = false,
      system_accent: ?Rgba = null,
      increased_contrast: bool = false,
      reduce_motion: bool = false,
      srgb_blend: bool = true,
      ui_scale: f32 = 1.0,
      density: Density = .comfortable,
      unit: Unit = .pixel,
  };
  ```
  - When `AppearancePreference == .system`, L0 feeds OS dark/light state and OS accent color into `ThemeEnv`.
  - When `follow_system_accent == true` and `system_accent` is non-null, theme compilation replaces `accent_bg`, derives `accent_bg_hover` / `accent_bg_active` / `focus_ring`, and selects high-contrast `ink_on_accent` (enforcing >= 4.5:1 contrast ratio).
  - When `increased_contrast == true`, border tokens step up (`border_subtle -> border_default`, hairline -> 1.5 px) and muted inks tighten contrast against their surface.
  - When `reduce_motion == true`, all motion curves compile to `.instant` (0 ms duration), preserving `ui/ymui/animation.zig:3,109,157`'s rule that animations complete in the starting frame.
  - Every recompilation bumps `theme_version: u64`, automatically invalidating Layer 3 `titan.cached` entries (`docs/design/levi.md:907`).

---

## 3. Comptime Design-System Types & Zero-Edit Extensibility (§4.3 #2)

A design system is a **comptime Zig type (`DS`)** declared outside `ui/ymui/titan/`. Titan components are generic over `DS` via `titan.With(DS)` while keeping all heavy runtime subsystems (Levi layout store, event routing, focus manager, keyed state store, override stack, render command stream, Layer 3 subtree cache) **non-generic** inside `*titan.CoreContext` so monomorphization generates zero binary bloat and zero heap allocations.

### 3.1 The `DesignSystem` Comptime Contract

`titan.validate_design_system(comptime DS: type)` verifies the contract at compile time with clear `@compileError` messages. All built-in component `Part` enums (`titan.controls.ButtonPart`, `BadgePart`, `TogglePart`, ...) are hoisted to top-level non-generic types so external design systems and generic Titan controls reference the exact same enum types. Every recipe declaration (both built-in overrides and custom DS recipes) is a `comptime`-callable function returning `titan.Recipe(...)`:

```zig
/// Normalized comptime specification derived from a user-defined DesignSystem type `DS`.
/// Any omitted optional declaration falls back to `titan.DefaultDesignSystem`.
/// Dependency DAG (strictly acyclic):
///   DS -> DesignSystemSpec(DS) -> CompiledTheme(Spec) -> Overrides(Spec) -> titan.Context(Spec) -> Controls(Spec) -> With(DS)
pub fn DesignSystemSpec(comptime DS: type) type {
    return struct {
        // --- Closed Token & Variant Enums (all checked via exhaustive `switch`) ---
        /// Optional extra semantic color tokens beyond `titan.tokens.ColorRole`.
        /// Default: `enum(u8) {}` (zero-size EnumArray).
        pub const ExtraColorRole = if (@hasDecl(DS, "ExtraColorRole")) DS.ExtraColorRole else enum(u8) {};

        /// Optional typed extension struct derived from `CoreTokens` (e.g., diff/chat/brand tokens).
        /// Must provide `pub fn derive(core: *const CoreTokens) ExtraTokens` and
        /// `pub fn derive_colors(core: *const CoreTokens) std.EnumArray(ExtraColorRole, Rgba)` when `ExtraColorRole` is non-empty.
        pub const ExtraTokens = if (@hasDecl(DS, "ExtraTokens")) DS.ExtraTokens else EmptyExtraTokens;

        /// Closed enum of button variants. May add arbitrary variants without editing Titan.
        pub const ButtonVariant = if (@hasDecl(DS, "ButtonVariant")) DS.ButtonVariant else DefaultButtonVariant;

        /// Closed enum of badge variants, card variants, etc.
        pub const BadgeVariant = if (@hasDecl(DS, "BadgeVariant")) DS.BadgeVariant else DefaultBadgeVariant;

        /// Shared 4-step size enum for built-in Titan controls (`xs`, `sm`, `md`, `lg`).
        /// Custom DS-owned components may declare any closed `Size` enum in `CustomRecipes`.
        pub const ControlSize = titan.tokens.ControlSize;

        /// Default variant & size used when caller leaves `opts.variant == null` / `opts.size == null`.
        pub const default_button_variant: ButtonVariant = DS.default_button_variant;
        pub const default_control_size: ControlSize = DS.default_control_size;

        // --- Theme File Namespace ---
        /// Extension namespace key in JSON/ZON theme files (e.g., `"ymir"` or `"acme"`).
        pub const theme_extension_namespace: []const u8 = if (@hasDecl(DS, "theme_extension_namespace"))
            DS.theme_extension_namespace
        else
            "";

        // --- Built-in Component Recipes (all uniform `fn() Recipe(...)` signatures) ---
        pub fn button_recipe() titan.Recipe(ExtraColorRole, ButtonVariant, ControlSize, titan.controls.ButtonPart) {
            if (@hasDecl(DS, "button_recipe")) return DS.button_recipe();
            return titan.recipes.default_button_for(ExtraColorRole, ButtonVariant);
        }
        // Same function-delegation pattern for badge_recipe, toggle_recipe, input_recipe, select_recipe, dialog_recipe...

        // --- Custom DS-Owned Component Recipe Registry (§4.3) ---
        /// Optional namespace struct of `pub fn <component>() titan.Recipe(ExtraColorRole, Variant, Size, Part)`.
        /// Every decl is baked into `CompiledTheme(Spec)`, overridable in theme JSON/ZON under
        /// `"extensions.<theme_extension_namespace>.recipes.<component>"`, and exposed via `theme.resolve(.<component>, ...)`.
        pub const CustomRecipes = if (@hasDecl(DS, "CustomRecipes")) DS.CustomRecipes else struct {};
    };
}
```

### 3.2 Canonical `titan.Context(Spec)` and `titan.With(DS)`

`titan.Context(Spec)` has **one canonical owner** at top level in `titan` (so `titan.controls.Button(Spec)` and `titan.With(DS).Context` are the exact same Zig type):

```zig
/// Thin stack-passed wrapper pairing non-generic `*titan.CoreContext` with the active
/// typed `*const CompiledTheme(Spec)`. Size = 2 pointers; zero virtual dispatch; zero heap allocs.
pub fn Context(comptime Spec: type) type {
    const Theme = CompiledTheme(Spec);
    const ScopeOverrides = Overrides(Spec);
    return struct {
        const Self = @This();

        core: *titan.CoreContext,
        theme: *const Theme,

        pub inline fn push_overrides(cx: *Self, overrides: ScopeOverrides) ScopeGuard {
            return cx.core.push_ds_overrides(Spec, &cx.theme, overrides);
        }
        pub inline fn pop_overrides(cx: *Self, guard: ScopeGuard) void {
            cx.core.pop_ds_overrides(Spec, &cx.theme, guard);
        }
        pub inline fn default_button_variant(cx: *const Self) Spec.ButtonVariant {
            return cx.core.default_button_variant_for(Spec) orelse Spec.default_button_variant;
        }
        pub inline fn default_control_size(cx: *const Self) titan.tokens.ControlSize {
            return cx.core.default_control_size() orelse Spec.default_control_size;
        }
        pub inline fn scope_disabled(cx: *const Self) bool {
            return cx.core.scope_disabled();
        }
        pub inline fn inherited_text_style(cx: *const Self) TextStyleOverride {
            return cx.core.inherited_text_style();
        }
        pub inline fn use_state(cx: *Self, comptime T: type, initial: T) Error!*T {
            return cx.core.use_state(T, initial);
        }
        pub inline fn use_keyed_state(cx: *Self, comptime T: type, key: Key, initial: T) Error!*T {
            return cx.core.use_keyed_state(T, key, initial);
        }
        pub inline fn extra_color(cx: *const Self, role: Spec.ExtraColorRole) Rgba {
            return cx.theme.extra_colors.get(role);
        }
        pub inline fn extra(cx: *const Self) *const Spec.ExtraTokens {
            return &cx.theme.extra;
        }
    };
}

/// Returns a zero-overhead, comptime-bound component and theming namespace for `DS`.
pub fn With(comptime DS: type) type {
    comptime validate_design_system(DS);
    const Spec = DesignSystemSpec(DS);
    return struct {
        pub const DesignSystem = DS;
        pub const DesignSpec = Spec;
        pub const Theme = CompiledTheme(Spec);
        pub const ThemeSource = ThemeBundle(Spec);
        pub const ScopeOverrides = Overrides(Spec);
        pub const Context = titan.Context(Spec);
        pub const StylePatch = titan.StylePatch(Spec.ExtraColorRole);

        pub fn PartOverrides(comptime Part: type) type {
            return titan.PartOverrides(Spec.ExtraColorRole, Part);
        }
        pub fn PartSlots(comptime Part: type) type {
            return titan.PartSlots(Context, Part);
        }

        // Generic Titan components instantiated cleanly for `Spec`
        pub const Button = titan.controls.Button(Spec);
        pub const IconButton = titan.controls.IconButton(Spec);
        pub const Toggle = titan.controls.Toggle(Spec);
        pub const Checkbox = titan.controls.Checkbox(Spec);
        pub const Badge = titan.content.Badge(Spec);
        pub const TextField = titan.controls.TextField(Spec);
        pub const Select = titan.controls.Select(Spec);
        pub const Popover = titan.overlays.Popover(Spec);
        pub const Dialog = titan.overlays.Dialog(Spec);
        pub const Tabs = titan.shell.Tabs(Spec);
        pub const Card = titan.containers.Card(Spec);
        // ... full L3 component catalog
    };
}
```

### 3.3 Why This Achieves Zero-Edit Extensibility + Zero Runtime Overhead
- **Closed sets stay Zig enums:** `Spec.ButtonVariant`, `Spec.ExtraColorRole`, `ComponentId(Spec)`, and every `Part` enum are real Zig enums. Passing an unknown variant, unknown extra color, unknown custom recipe name, or omitting a required variant fails **at compile time**, never silently falling back to `.secondary` as `kit/button.zig:65` did.
- **Zero string lookups on the hot path:** Theme JSON/ZON files are parsed into `std.EnumArray` tables once during theme compilation. Every per-frame lookup indexes a fixed array by `@backingInt(enum_val)`.
- **Zero binary bloat for shared logic:** Layout submission to Levi, hit-testing, focus traversal, scroll physics, text shaping, and render command emission all operate on non-generic `*titan.CoreContext` and `ResolvedStyle`. Only the tiny inline recipe lookup wrapper is parameterized on `Spec`.
- **Fast prototyping preserved:** Titan exports `pub const ui = With(DefaultDesignSystem);` so screens or tests that do not need a custom design system can use `titan.ui.Button` immediately.
---

## 4. Data-Driven Recipes (§4.3 #3)

A **recipe** is a pure-data mapping `(variant × size × state × part) -> ResolvedStyle` that owns the **entire** visual and layout presentation of a component — bridging `levi.Style` (`docs/design/levi.md` §3.2) and visual paint tokens in one unified struct.

### 4.1 `ResolvedStyle` (Combining `levi.Style` + Visual Tokens)

```zig
pub const CornerRadii = struct {
    top_left: f32 = 0,
    top_right: f32 = 0,
    bottom_right: f32 = 0,
    bottom_left: f32 = 0,

    pub const zero: CornerRadii = .{};
    pub inline fn all(r: f32) CornerRadii {
        return .{ .top_left = r, .top_right = r, .bottom_right = r, .bottom_left = r };
    }
};

pub const TextDecor = bitpack struct(u8) {
    underline: bool = false,
    strike: bool = false,
    italic: bool = false,
    _pad: u5 = 0,
};

pub const ResolvedTypography = struct {
    family: FontFamily = .ui,
    em_px: f32 = 14,
    line_height_px: f32 = 20,
    weight: FontWeight = .regular,
    letter_spacing: f32 = 0,
    decor: TextDecor = .{},
    tui_bold: bool = false,
    tui_dim: bool = false,
};

pub const ResolvedStyle = struct {
    /// Complete Levi layout style (width/height, min/max, padding, margin, gap,
    /// border layout reservation, flex/grid alignment, overflow).
    layout: levi.Style = .{},

    // Paint & surface properties layered by Titan over Levi rects (`docs/design/levi.md` §2.2)
    fill: Rgba = .transparent,
    text_color: Rgba = .transparent,
    icon_color: Rgba = .transparent,
    border_color: Rgba = .transparent,
    border_width: f32 = 0,
    /// In GUI pixels, resting/focus borders overlay the edge so focus rings never shift layout.
    /// In TUI cells, borders reserve 1 cell when `border_width > 0` (`docs/design/levi.md` §1.4).
    overlay_border: bool = true,
    radius: CornerRadii = .zero,
    opacity: f32 = 1.0,
    typography: ResolvedTypography = .{},
    shadow: Shadow = .none,
    motion: MotionCurve = .instant,
    cursor: CursorKind = .default,

    /// Zero-sized (`void`) in release builds without inspector; records recipe/part/token provenance in debug/inspector.
    provenance: Provenance = .{},
};
```

### 4.2 Interaction States & Precedence

```zig
pub const StateAxis = enum(u8) {
    selected,
    open,
    checked,
    indeterminate,
    hovered,
    active,
    focused,
    focus_visible,
    invalid,
    loading,
    disabled,
};

/// Active state flags for one frame. `selected` (application selection, e.g., active sidebar item)
/// is kept distinct from `open` (attached popover/menu open) per `component_traits.rs:3-10`.
pub const InteractionState = bitpack struct(u16) {
    selected: bool = false,
    open: bool = false,
    checked: bool = false,
    indeterminate: bool = false,
    hovered: bool = false,
    active: bool = false,
    focused: bool = false,
    focus_visible: bool = false,
    invalid: bool = false,
    loading: bool = false,
    disabled: bool = false,
    _pad: u5 = 0,
};
```

**Deterministic state resolution order (low -> high):**
`base -> variant -> size -> compound(variant, size) -> selected -> checked/indeterminate -> open -> hovered* -> active* -> focused -> focus_visible -> invalid -> loading -> disabled -> compound(with states) -> caller PartStyles override`.
(*When `disabled` or `loading` is true, `hovered` and `active` patches are suppressed automatically.*)

### 4.3 Recipe Data Representation, Theme Overrides & Extension

A recipe is declared as pure data using optional token references (`StylePatch(ExtraColorRole)`), never imperative draw code. Parameterizing `ColorRef` and `StylePatch` on `ExtraColorRole` preserves compile-time closed-enum checking for design-system-specific colors (e.g., `.{ .extra = .brand_glow }`). Optional layout adjustments use `LayoutPatch` (optional fields over `levi.Style`) so applying a patch never confuses "unset" with a `levi.Style` default:

```zig
pub fn ColorRef(comptime ExtraColorRole: type) type {
    return union(enum) {
        core: ColorRole,
        extra: ExtraColorRole,
        literal: Rgba,
    };
}

/// Sparse layout patch with optional fields so merging onto a recipe's `levi.Style`
/// overrides only explicitly specified properties.
pub const LayoutPatch = struct {
    direction: ?levi.FlexDirection = null,
    wrap: ?levi.FlexWrap = null,
    justify_content: ?levi.JustifyContent = null,
    align_items: ?levi.AlignItems = null,
    align_self: ?levi.AlignSelf = null,
    width: ?levi.Dimension = null,
    height: ?levi.Dimension = null,
    min_width: ?levi.Dimension = null,
    max_width: ?levi.Dimension = null,
    min_height: ?levi.Dimension = null,
    max_height: ?levi.Dimension = null,
    flex_grow: ?f32 = null,
    flex_shrink: ?f32 = null,
    padding: ?levi.Edges(levi.Length) = null,
    margin: ?levi.Edges(levi.LengthAuto) = null,
    gap_x: ?levi.Length = null,
    gap_y: ?levi.Length = null,

    pub inline fn w_full(self: LayoutPatch) LayoutPatch {
        var r = self;
        r.width = .{ .percent = 1.0 };
        return r;
    }

    pub inline fn apply(self: LayoutPatch, base: levi.Style) levi.Style {
        var out = base;
        if (self.direction) |v| out.direction = v;
        if (self.wrap) |v| out.wrap = v;
        if (self.justify_content) |v| out.justify_content = v;
        if (self.align_items) |v| out.align_items = v;
        if (self.align_self) |v| out.align_self = v;
        if (self.width) |v| out.width = v;
        if (self.height) |v| out.height = v;
        if (self.min_width) |v| out.min_width = v;
        if (self.max_width) |v| out.max_width = v;
        if (self.min_height) |v| out.min_height = v;
        if (self.max_height) |v| out.max_height = v;
        if (self.flex_grow) |v| out.flex_grow = v;
        if (self.flex_shrink) |v| out.flex_shrink = v;
        if (self.padding) |v| out.padding = v;
        if (self.margin) |v| out.margin = v;
        if (self.gap_x) |v| out.gap_x = v;
        if (self.gap_y) |v| out.gap_y = v;
        return out;
    }
};

/// Sparse visual + layout patch referencing Level 2 semantic tokens (and DS `ExtraColorRole`).
/// `null` means "inherit from the lower precedence layer".
pub fn StylePatch(comptime ExtraColorRole: type) type {
    return struct {
        fill: ?ColorRef(ExtraColorRole) = null,
        text_color: ?ColorRef(ExtraColorRole) = null,
        icon_color: ?ColorRef(ExtraColorRole) = null,
        border_color: ?ColorRef(ExtraColorRole) = null,
        border: ?BorderToken = null,
        radius: ?RadiusToken = null,
        pad_x: ?SpaceRef = null,
        pad_y: ?SpaceRef = null,
        gap: ?SpaceRef = null,
        height: ?HeightRef = null,
        type_role: ?TypeRole = null,
        decor: ?TextDecor = null,
        opacity: ?f32 = null,
        shadow: ?ElevationToken = null,
        motion: ?MotionRole = null,
        cursor: ?CursorKind = null,
        layout: LayoutPatch = .{},
    };
}

pub fn PartPatches(comptime ExtraColorRole: type, comptime Part: type) type {
    return std.EnumArray(Part, StylePatch(ExtraColorRole));
}

pub fn CompoundRule(
    comptime ExtraColorRole: type,
    comptime Variant: type,
    comptime Size: type,
    comptime Part: type,
) type {
    return struct {
        variant: ?Variant = null,
        size: ?Size = null,
        require_states: InteractionState = .{},
        forbid_states: InteractionState = .{},
        patch: PartPatches(ExtraColorRole, Part),
    };
}

pub fn Recipe(
    comptime ExtraColorRole: type,
    comptime Variant: type,
    comptime Size: type,
    comptime Part: type,
) type {
    const Patches = PartPatches(ExtraColorRole, Part);
    return struct {
        pub const ExtraColor = ExtraColorRole;
        pub const VariantEnum = Variant;
        pub const SizeEnum = Size;
        pub const PartEnum = Part;
        pub const Compound = CompoundRule(ExtraColorRole, Variant, Size, Part);

        base: Patches,
        variants: std.EnumArray(Variant, Patches),
        sizes: std.EnumArray(Size, Patches),
        states: std.EnumArray(StateAxis, Patches),
        compound: []const Compound = &.{},
    };
}
```

#### Generic Recipe Registry & Unified `CompiledTheme.resolve`
Both built-in Titan components (`.button`, `.badge`, `.toggle`, ...) and design-system-owned custom components registered in `DS.CustomRecipes` (`.action_card`, `.side_row`, `.timeline_turn`, `.composer`, `.settings_row`, ...) compile into `CompiledTheme(Spec)` via comptime reflection over `@typeInfo(Spec.CustomRecipes).@"struct".decls` and share one closed `ComponentId(Spec)` enum and one generic `resolve` call:

```zig
/// Closed comptime-generated enum containing all built-in Titan component IDs plus one variant
/// for every `pub fn <name>() Recipe(...)` declared in `Spec.CustomRecipes`.
pub fn ComponentId(comptime Spec: type) type { ... }

/// Returns the `Recipe(...)` type owned by `component` in `Spec`.
pub fn RecipeOf(comptime Spec: type, comptime component: ComponentId(Spec)) type { ... }

// Inside `CompiledTheme(Spec)`:
pub fn resolve(
    self: *const CompiledTheme(Spec),
    comptime component: ComponentId(Spec),
    variant: RecipeOf(Spec, component).VariantEnum,
    size: RecipeOf(Spec, component).SizeEnum,
    state: InteractionState,
    part: RecipeOf(Spec, component).PartEnum,
    caller_patch: ?StylePatch(Spec.ExtraColorRole),
) ResolvedStyle { ... }
```

- **How themes override recipes as data:**
  - Built-in Titan recipes live under `"recipes.<component>.{base,variants,sizes,states,compound}"`.
  - Custom DS-owned recipes live under `"extensions.<theme_extension_namespace>.recipes.<component>.{base,variants,sizes,states,compound}"` (e.g., `"extensions.ymir.recipes.side_row"` or `"extensions.acme.recipes.action_card"`).
  - During theme compilation, Titan reflects over both built-in and `Spec.CustomRecipes` decls, validates keys via `std.meta.stringToEnum` on each recipe's `VariantEnum`, `SizeEnum`, `StateAxis`, and `PartEnum` (strictly at theme compile time), merges sparse overrides field-by-field, and bakes every recipe table once.
- **How design systems extend recipes:** `DS.button_recipe()` delegates to `titan.recipes.default_button_for(ExtraColorRole, ButtonVariant)` and adds custom variant entries (using `.initDefault(.{}, .{ ... })`) plus `compound` rules (such as `variant == .link and hovered => label.decor.underline = true`, eliminating `kit/button.zig:242`'s hardcoded `if`). Custom L4/DS components declare their own `Recipe(ExtraColorRole, Variant, Size, Part)` in `DS.CustomRecipes` and call `cx.theme.resolve(.<component>, ...)` — automatically gaining theme-file override support and `(component, variant, size, part, token)` inspector provenance.
- **Dual-unit resolution inside recipes:** `HeightRef`, `SpaceRef`, and `BorderToken` resolve against `SemanticTokens` and `ComponentTokens` which are already compiled for `ThemeEnv.unit` (`.pixel` vs. `.cell`). In `.cell` mode, `overlay_border` automatically resolves to `false` and `layout.border` reserves 1 cell whenever `border_width > 0` (`docs/design/levi.md` §1.4).

### 4.4 Bounded Resolution Cost, Pre-Baking & Per-Frame Telemetry

To guarantee **0 allocations/frame** and predictable sub-microsecond styling on 10,000-node scenes:

1. **Compile-time / Theme-compile Pre-Baking:** When `CompiledTheme(Spec)` is built, Titan pre-folds `base + variants[v] + sizes[s] + static_compound(v, s)` into a flat `BakedRecipeTable` for every built-in and `CustomRecipes` entry:
   - Indexed in O(1) by `baked[variant_idx][size_idx][part_idx]`.
   - Typical size for `Button` (8 variants × 4 sizes × 5 parts): `160` entries × ~160 B = `25.6 KiB` once per theme (shared across all frames).
   - State patches (`states[axis]`) are also pre-resolved from semantic tokens into compact concrete `ConcretePatch` entries at theme compile time (no token indirection during frame render!).
2. **Per-Frame Resolution Cost:**
   - **Resting component (`state == .{}` and no caller part patch):** 1 flat array copy per part (`O(1)`, ~8–15 ns, 0 branches on state mask).
   - **Interactive component (`@backingInt(state) != 0`):** iterate only set bits via `@ctz` loop (typically 1–2 bits: `hovered` or `focus_visible`), applying pre-resolved `ConcretePatch`es + matching bounded `compound` rules (`MAX_COMPOUND_RULES = 16`).
   - **0 heap allocations** in all paths; resolved styles live strictly on the stack for the duration of the component call.
3. **Measurement & Reporting (§4.3 #10):**
   - `CoreContext.perf.recipe` tracks:
     - `resolutions: u32` (total built-in + custom component recipe resolves this frame)
     - `part_patches_applied: u32`
     - `resolve_ns: u64` (measured in bench/profiler builds; zero-cost no-op when disabled)
     - `baked_table_bytes: usize` (static memory footprint of the active `CompiledTheme`)
     - `theme_compiles: u32` (increments whenever a `CompiledTheme` is compiled into a `ThemeRegistry` slot)
   - Exposed in `--metrics`, the perf HUD, the live inspector, and the WP7/WP8 Zig benchmark harness (`tools/`).
---

## 5. Named Parts and Replaceable Slots (§4.3 #4)

Every styled Titan component exposes a **closed `Part` enum**, a **sparse `PartStyles` override struct**, and **zero-allocation replaceable `Slots`** so callers can restyle or replace any internal sub-element without forking the component.

### 5.1 Standard Component Part Catalog

| Component | Closed `Part` Enum |
|---|---|
| `Button` | `root`, `leading`, `label`, `spinner`, `trailing` |
| `IconButton` | `root`, `icon`, `spinner` |
| `Toggle` / `Switch` | `root`, `track`, `thumb`, `label`, `description` |
| `Checkbox` | `root`, `box`, `indicator`, `label`, `description` |
| `TextField` | `root`, `frame`, `prefix`, `input`, `placeholder`, `suffix`, `clear_button`, `helper`, `error_text` |
| `Select` | `root`, `trigger`, `value`, `chevron`, `popup`, `option`, `option_label`, `option_check`, `empty` |
| `Dialog` | `backdrop`, `surface`, `header`, `title`, `description`, `body`, `footer`, `close_button` |
| `Tabs` | `root`, `list`, `tab`, `tab_icon`, `tab_label`, `indicator`, `panel` |
| `Card` | `root`, `header`, `title`, `body`, `footer` |
| `Badge` | `root`, `dot`, `icon`, `label` |

### 5.2 Ergonomic Zig 0.18 `PartOverrides` and `Slot` API

Rather than requiring verbose `EnumArray` construction at call sites, `titan.PartOverrides(ExtraColorRole, Part)` (re-exported conveniently as `ui.PartOverrides(Part)` on `titan.With(DS)`) generates a struct with one optional `?StylePatch(ExtraColorRole)` field per `Part` variant (defaulting to `null`), enabling clean designated initializers:

```zig
/// Generates a struct with one `?StylePatch(ExtraColorRole)` field per variant of `Part` (all default `null`),
/// e.g. `.parts = .{ .root = .{ .radius = .full }, .label = .{ .text_color = .{ .core = .accent_fg } } }`.
pub fn PartOverrides(comptime ExtraColorRole: type, comptime Part: type) type {
    return std.enums.EnumFieldStruct(
        Part,
        ?StylePatch(ExtraColorRole),
        @as(?StylePatch(ExtraColorRole), null),
    );
}

/// Companion helper generating one `?Slot(Cx, Part)` field per variant of `Part` (all default `null`).
pub fn PartSlots(comptime Cx: type, comptime Part: type) type {
    return std.enums.EnumFieldStruct(
        Part,
        ?Slot(Cx, Part),
        @as(?Slot(Cx, Part), null),
    );
}

/// Metadata passed into a caller-supplied slot renderer so custom content matches
/// the surrounding component's resolved style and interactive state.
pub fn SlotContext(comptime Part: type) type {
    return struct {
        part: Part,
        style: *const ResolvedStyle,
        state: InteractionState,
    };
}

/// Zero-allocation read-only slot callback (16 bytes on stack; no heap closure).
pub fn Slot(comptime Cx: type, comptime Part: type) type {
    return struct {
        ctx_ptr: *const anyopaque,
        render_fn: *const fn (ctx_ptr: *const anyopaque, cx: *Cx, slot_cx: SlotContext(Part)) Error!void,

        pub inline fn invoke(self: @This(), cx: *Cx, slot_cx: SlotContext(Part)) Error!void {
            return self.render_fn(self.ctx_ptr, cx, slot_cx);
        }
    };
}

/// Type-safe helper binding a `*const T` stack pointer and a typed callback `render_fn` into a `Slot`.
/// Enforces `*const T` at comptime so `@ptrCast` never discards `const`; interactive mutations inside
/// a slot use `cx.use_state` or `make_slot_mut` (which uses a separate `*anyopaque` `SlotMut` type).
pub fn make_slot(
    comptime Cx: type,
    comptime Part: type,
    data: anytype,
    comptime render_fn: fn (data: @TypeOf(data), cx: *Cx, slot_cx: SlotContext(Part)) Error!void,
) Slot(Cx, Part) {
    const Ptr = @TypeOf(data);
    comptime {
        const info = @typeInfo(Ptr);
        if (info != .pointer or info.pointer.size != .one or !info.pointer.is_const) {
            @compileError("make_slot requires a `*const T` single-item pointer");
        }
    }
    const Thunk = struct {
        fn call(raw: *const anyopaque, cx: *Cx, slot_cx: SlotContext(Part)) Error!void {
            const typed: Ptr = @ptrCast(@alignCast(raw));
            return render_fn(typed, cx, slot_cx);
        }
    };
    return .{ .ctx_ptr = @ptrCast(data), .render_fn = Thunk.call };
}
```

**Slot replacement semantics:**
- If `opts.slots.trailing == null`, `Button` renders its standard trailing icon (when `opts.trailing_icon != .none`).
- If `opts.slots.trailing` is provided, `Button` still resolves `Part.trailing`'s `ResolvedStyle` (applying recipe + `opts.parts.trailing`), preserves button press/hover/a11y ownership on `Part.root`, and invokes `slot.invoke(cx, .{ .part = .trailing, .style = &trailing_style, .state = state })`.
- Callers can also pass `.style: titan.LayoutPatch = .{}` (optional layout fields applied onto the resolved `levi.Style` via `opts.style.apply(root_style.layout)`) as a shorthand layout refinement on `Part.root` (e.g., `.style = .{ .flex_grow = 1 }`).
---

## 6. Headless Behaviors in `titan/base/` (§4.3 #5)

All interaction mechanics, keyboard navigation, WAI-ARIA role/state contracts, floating collision math, and dismissal state machines live in `ui/ymui/titan/base/`. Modules in `titan/base/` depend **only** on L1 Core (`Context`, `Id`, `Event`, `Focus`, `A11y`) and L2 Levi (`Rect`, `Size`, `Point`) — **zero tokens, zero recipes, zero colors, zero paint calls**.

### 6.1 Headless Behavior Inventory

| Module (`titan/base/`) | Responsibility | State Ownership | Reference Behavior |
|---|---|---|---|
| `press.zig` | Pointer hit/capture, hover, Enter/Space activation, `disabled` & `aria_disabled` suppression (swallowing Space/Enter when `aria_disabled`), focus-visible tracking, secondary/double press | Stateless per-frame + L1 focus/pointer state | `rune-headless/src/controls.rs:9-80` |
| `toggle.zig` | Boolean and tri-state (`checked`, `unchecked`, `indeterminate`) toggle transitions + WAI-ARIA `switch`/`checkbox`/`aria-pressed` | Controlled (`*bool`) or keyed retained state | `rune-headless/src/controls.rs:62-80` |
| `selection.zig` | Single, multi (`Cmd/Ctrl`, `Shift` range, `Cmd+A`), and roving-tabindex selection; separates `selected` from overlay `open` | Controlled or keyed retained `SelectionState` | `rune-headless/src/roving.rs`, `gpui-component` `component_traits.rs:1-35` |
| `list_nav.zig` | Vertical/horizontal list navigation (`Up`/`Down`/`PageUp`/`PageDown`/`Home`/`End`, wrap, skip disabled, Shift extend, `Activate`, `Escape`) | Pure step reducer + optional keyed cursor | `rune-headless/src/list_nav.rs:11-65` |
| `grid_nav.zig` | 2D grid/matrix keyboard navigation (`Arrow` 4-way, row/grid `Home`/`End`, `PageUp`/`PageDown`) for calendars, tables, swatches | Pure step reducer + optional keyed `(row, col)` | WAI-ARIA Grid Pattern |
| `typeahead.zig` | Timed prefix buffer (1.0 s pause reset, repeated-char cycling, case-insensitive match) for selects, menus, trees, lists | Keyed retained `TypeaheadState` (fixed 32-byte UTF-8 buffer) | `rune-headless/src/list_nav.rs:6-7` |
| `positioner.zig` | Floating rect computation relative to anchor + viewport/boundary (`flip`, `flip_align`, `shift`, `fit`, device-pixel rounding); reports resolved `(side, align, flipped)` | Pure geometry solver (integrates with Levi floating layers, `docs/design/levi.md` §2.2.1) | `rune-headless/src/floating.rs:8-45` |
| `focus_trap.zig` | Modal Tab/Shift+Tab boundary loop, initial focus assignment, and automatic focus restoration on close | Keyed retained `FocusTrapState` | `rune-headless/src/dialog.rs` |
| `dismiss.zig` | Outside-pointer scrim + `Escape` dismissal + LIFO modal/popover stack order (replaces `kit/dialog.zig:459,611` global `.none` slots!) | Keyed stack on `Context.overlay_stack` | `rune-headless/src/dismiss.rs:1-45` |
| `drag.zig` | Pointer capture, drag hysteresis threshold, axis constraint, delta tracking, Escape cancel (for splitters, sliders, reorder, resize) | Keyed retained `DragState` | `rune-headless/src/split_drag.rs` |

### 6.2 Exact Equation: `StyledComponent = Behavior + Recipe + Parts`

Below is the exact contract showing how `titan/controls/button.zig` composes `titan/base/press.zig` with a `DS` recipe and `Parts` — and how any external design system can reuse `titan.base.press` directly to build a radically different control with zero duplicated keyboard/ARIA/disabled logic:

```zig
// --- In ui/ymui/titan/base/press.zig (zero look, zero tokens) ---
pub const PressOptions = struct {
    disabled: bool = false,
    aria_disabled: bool = false,
    loading: bool = false,
    focusable: bool = true,
    tab_index: u16 = 0,
    activate_on_enter: bool = true,
    activate_on_space: bool = true,
    a11y_role: A11yRole = .button,
    a11y_label: []const u8 = "",
    selected: bool = false,
    open: bool = false,
};

pub const PressOutcome = struct {
    id: Id,
    state: InteractionState,
    pressed: bool,
    secondary_pressed: bool,
};

/// Evaluates pointer/keyboard input, registers focus stop & WAI-ARIA role/state,
/// enforces disabled/loading/aria_disabled semantics, and returns normalized state + events.
pub fn run(ctx: *titan.CoreContext, id: Id, opts: PressOptions) Error!PressOutcome { ... }
```

```zig
// --- In ui/ymui/titan/controls/button.zig (Part hoisted out of the generic) ---
pub const ButtonPart = enum(u8) { root, leading, label, spinner, trailing };

pub fn Button(comptime Spec: type) type {
    const Cx = titan.Context(Spec);
    return struct {
        pub const Part = ButtonPart;
        pub const Parts = titan.PartOverrides(Spec.ExtraColorRole, Part);
        pub const Slots = titan.PartSlots(Cx, Part);
        pub const Response = union(enum) {
            none,
            hovered: Id,
            pressed: Id,
            secondary_pressed: Id,

            pub fn is_pressed(self: @This()) bool {
                return self == .pressed;
            }
        };
        pub const Options = struct {
            key: Key = .none,
            label: []const u8,
            variant: ?Spec.ButtonVariant = null,
            size: ?titan.tokens.ControlSize = null,
            leading_icon: Icon = .none,
            trailing_icon: Icon = .none,
            selected: bool = false,
            open: bool = false,
            loading: bool = false,
            disabled: bool = false,
            aria_disabled: bool = false,
            full_width: bool = false,
            style: titan.LayoutPatch = .{},
            parts: Parts = .{},
            slots: Slots = .{},
        };

        pub fn render(
            cx: *Cx,
            src: std.lang.SourceLocation,
            opts: Options,
        ) Error!Response {
            const id = try cx.core.push_element_scope(src, opts.key);
            defer cx.core.pop_element_scope();

            // 1. Headless Behavior (zero look)
            const outcome = try titan.base.press.run(cx.core, id, .{
                .disabled = opts.disabled or cx.scope_disabled(),
                .aria_disabled = opts.aria_disabled,
                .loading = opts.loading,
                .selected = opts.selected,
                .open = opts.open,
                .a11y_role = .button,
                .a11y_label = opts.label,
            });

            // 2. Scoped defaults + Recipe Resolution (0 allocs/frame)
            const variant = opts.variant orelse cx.default_button_variant();
            const size = opts.size orelse cx.default_control_size();
            var root_style = cx.theme.resolve(.button, variant, size, outcome.state, .root, opts.parts.root);
            root_style.layout = opts.style.apply(root_style.layout);
            if (opts.full_width) root_style.layout = root_style.layout.w_full();

            // 3. Emit Named Parts & Optional Slots
            try cx.core.open_box(id, root_style, .{ .semantic = .button, .label = opts.label });
            defer cx.core.close_box();

            if (opts.loading) {
                const spin_style = cx.theme.resolve(.button, variant, size, outcome.state, .spinner, opts.parts.spinner);
                if (opts.slots.spinner) |slot| {
                    try slot.invoke(cx, .{ .part = .spinner, .style = &spin_style, .state = outcome.state });
                } else {
                    try titan.primitives.spinner(cx.core, @src(), spin_style);
                }
            } else if (opts.slots.leading != null or opts.leading_icon != .none) {
                const lead_style = cx.theme.resolve(.button, variant, size, outcome.state, .leading, opts.parts.leading);
                if (opts.slots.leading) |slot| {
                    try slot.invoke(cx, .{ .part = .leading, .style = &lead_style, .state = outcome.state });
                } else {
                    try titan.primitives.icon(cx.core, @src(), opts.leading_icon, lead_style);
                }
            }

            const label_style = cx.theme.resolve(.button, variant, size, outcome.state, .label, opts.parts.label);
            if (opts.slots.label) |slot| {
                try slot.invoke(cx, .{ .part = .label, .style = &label_style, .state = outcome.state });
            } else {
                try titan.primitives.text(cx.core, @src(), opts.label, label_style);
            }

            if (opts.slots.trailing != null or opts.trailing_icon != .none) {
                const trail_style = cx.theme.resolve(.button, variant, size, outcome.state, .trailing, opts.parts.trailing);
                if (opts.slots.trailing) |slot| {
                    try slot.invoke(cx, .{ .part = .trailing, .style = &trail_style, .state = outcome.state });
                } else {
                    try titan.primitives.icon(cx.core, @src(), opts.trailing_icon, trail_style);
                }
            }

            if (outcome.pressed) return .{ .pressed = id };
            if (outcome.secondary_pressed) return .{ .secondary_pressed = id };
            if (outcome.state.hovered) return .{ .hovered = id };
            return .none;
        }
    };
}
```

---

## 7. Composition with Keyed Retained State (§4.3 #6)

### 7.1 Composed Component Declaration Pattern

Composing higher-level components out of Titan components follows one uniform, immediate-mode Zig pattern (mirroring GPUI's `RenderOnce` data-component ergonomics from `gpui/src/element.rs:189-194` combined with automatic hierarchical ID scoping):

1. Declare `pub const Options = struct { ... }` (including `key: Key = .none`, optional `state: ?*State = null` for caller-owned persistence, optional `parts: Parts = .{}`, `slots: Slots = .{}`).
2. Declare `pub const State = struct { ... }` (retained UI state; optionally defines `pub fn deinit(*State) void` for cleanup on eviction).
3. Declare `pub const Part = enum(u8) { ... }` (hoisted at module scope if used in `DS.CustomRecipes`), `pub const Parts = ui.PartOverrides(Part)`, and `pub const Slots = ui.PartSlots(Part)`.
4. Declare `pub const Response = ...` (closed enum or tagged union).
5. Implement `pub fn render(cx: *ui.Context, src: std.lang.SourceLocation, opts: Options) Error!Response`.

Inside `render`:
- Calling `const id = try cx.core.push_element_scope(src, opts.key); defer cx.core.pop_element_scope();` establishes a unique hierarchical scope for this component instance.
- Every child component called inside `render` automatically inherits `id` as its parent in `id.make(parent_id, child_src, child_key)` (`ui/ymui/id.zig:27-45`).
- The component acquires its retained state via `const state = opts.state orelse try cx.use_state(State, .{});` — **zero numeric slot arguments, zero collision risk with children or siblings**.

### 7.2 Keyed Retained State Store (`titan/state_store.zig`)

Replacing `ui/ymui/state.zig`'s `(Id, slot: u32)` table, `KeyedStateStore` models GPUI's `(GlobalElementId, TypeId)` keyed state (`gpui/src/window.rs:4864-4982`) inside a **bounded, pre-allocated, zero-alloc-per-frame Zig slab store**.

```zig
/// Collision-free per-type runtime identity: address of a mutable static byte instantiated
/// uniquely per Zig type `T`. Using `var` (not `const`) prevents linker ICF from merging
/// distinct types, and works even for anonymous/generated types whose `@typeName` coincides.
pub const TypeId = usize;

pub fn type_id(comptime T: type) TypeId {
    const Marker = struct {
        // Capturing T prevents Zig >= 0.12 from interning Marker across distinct types.
        pub const Target = T;
        var tag: u8 = 0;
    };
    comptime _ = Marker.Target;
    return @intFromPtr(&Marker.tag);
}
// Required WP8 unit test: assert type_id(A) != type_id(B) for distinct same-size structs and anonymous types.

/// Unique key for one piece of retained UI state.
/// Two different types on the same element (e.g., `ScrollState` and `HoverAnim`)
/// have distinct `TypeId` addresses — eliminating manual numeric `slot` args.
pub const StateKey = struct {
    id: Id,        // full hierarchical element id path (parent_id mixed with @src() + key)
    type_id: TypeId,
    tag: u32 = 0,  // optional disambiguator only when one element holds two values of the same T
};

pub const SlabTier = enum(u8) { small, medium };

pub const StoreConfig = struct {
    small_slots_max: u32 = 2048,   // 64 B inline each  (128 KiB payload, align(16))
    medium_slots_max: u32 = 256,   // 256 B inline each (64 KiB payload, align(16))
    keep_frames: u32 = 2,          // new default (supersedes legacy context.zig:75 default 0) before automatic eviction
};
```

#### Core Operations & Guarantees
- **Comptime size and alignment verification:**
  - `comptime if (@alignOf(T) > 16) @compileError("Retained state alignment > 16 bytes exceeds slab align(16)");`
  - `@sizeOf(T) <= 64` -> routed at comptime to the `small` slab (`[64]u8 align(16)`).
  - `64 < @sizeOf(T) <= 256` -> routed at comptime to the `medium` slab (`[256]u8 align(16)`).
  - `@sizeOf(T) > 256` -> `@compileError("Retained state > 256 bytes belongs in caller-owned State or Page state")`.
- **Runtime Type Safety & Reentrancy (All Build Modes):**
  - Because `type_id(T)` is a unique per-type static address inside `StateKey`, querying the same `Id` with two distinct types addresses disjoint keys rather than colliding on a numeric slot.
  - Defense-in-depth in **all build modes (debug and release)**: every slot stores `type_id: TypeId`, `size_bytes: u16`, and `align_bytes: u8`, and `get` / `peek` verify `slot.type_id == tid and slot.size_bytes == @sizeOf(T) and slot.align_bytes == @alignOf(T)` before casting `&slot.bytes`, returning `error.TypeMismatch` on any violation (preserving `ui/ymui/state.zig:90-93`'s safety invariant so slab bytes can never be reinterpreted as UB).
  - Debug builds additionally record `type_name: []const u8`, `owner_src: std.lang.SourceLocation`, and a `borrowed: bool` reentrancy guard (cf. `gpui/src/window.rs:4948-4950`).
- **Optional Destructor Hook:**
  - If `@hasDecl(T, "deinit")`, the slot stores a comptime-generated `deinit_fn: ?*const fn (*anyopaque) void` called automatically when `sweep()` evicts the entry or on `Store.deinit()`.
- **Bounded Capacity, `error.StateFull` & O(`live_count`) Sweep:**
  - Both slabs are allocated once at `CoreContext.create`; steady-state frames perform **0 heap allocations**.
  - When a slab tier (`small` or `medium`) has no free slot, `use_state` / `use_keyed_state` return `error.StateFull` (matching `ui/ymui/state.zig:97`) without allocating or mutating existing slots.
  - Live slot indices are tracked in a compact dense `live_list: []SlotHandle` (swap-remove on eviction). `sweep()` visits only `live_list.len` entries rather than scanning all `slots_max` slots (`ui/ymui/state.zig:127-137`).
  - Any entry with `store.frame - entry.last_frame > store.keep_frames` is evicted, its `deinit_fn` (if any) runs, and its slot returns to the slab free list.
- **Coexistence with Caller-Owned State:**
  - Application-persisted state (composer drafts, undo stacks, page filters, wire-synced models) lives in caller structs or retained `Page` structs (§9.2). Components accept `state: ?*State = null`:
    - `opts.state != null` -> use caller-owned `*State` directly (never touches `KeyedStateStore`).
    - `opts.state == null` -> `try cx.use_state(State, .{})` uses automatic ephemeral keyed state.
### 7.3 Integration with Layer 3 `titan.cached` (`docs/design/levi.md` §5.3)

As specified in `docs/design/levi.md:922` (cf. GPUI `accessed_element_states` at `window.rs:4538-4543`), a cached subtree does not execute its `body` on a cache hit. Without coordination, `KeyedStateStore.sweep()` would falsely evict retained state belonging to children inside that cached subtree after `keep_frames` frames!

Titan closes this loop deterministically with zero allocations:

1. **On Cache Miss (Recording):**
   - `titan.cached` sets `ctx.recording_cache_entry = entry_idx`.
   - Every `ctx.use_state` / `ctx.use_keyed_state` call appends its `StateKey` to a bounded scratch list `ctx.recorded_state_keys` (deduplicated within the entry).
   - When `body` finishes, `titan.cached` copies the slice into the Layer 3 replay arena as `entry.accessed_state_keys: SliceRef(StateKey)` and records `entry.state_generation_hash` (XOR/Wyhash of each touched slot's `mutation_gen`).
2. **On Cache Hit (Replay):**
   - Before skipping `body`, `titan.cached` walks `entry.accessed_state_keys`:
     - Verifies each slot still exists with matching `mutation_gen` (if an external controller mutated a slot, treats it as a cache miss).
     - Calls `ctx.state_store.touch(key)` (`slot.last_frame = store.frame`).
   - Result: Retained state inside cached timeline turns, sidebar rows, or settings sections stays alive for as long as the cached subtree is rendered, and is evicted automatically `keep_frames` after the cached subtree itself leaves the viewport or virtualized window.
3. **Cache Bypass Rule for Active Keyed Animations:**
   - If a keyed animation or caret timer inside `body` calls `ctx.refresh()` / `ctx.wake_at()`, `titan.cached` flags the entry non-cacheable for that frame (bypass), matching `docs/design/levi.md` §5.3.

### 7.4 Inspector Enumeration of All Live Keyed State

`KeyedStateStore` exposes a read-only zero-alloc iterator for the inspector and test harness:

```zig
pub const StateInspectEntry = struct {
    key: StateKey,
    tier: SlabTier,
    type_name: []const u8,
    size_bytes: u16,
    last_frame: u64,
    age_frames: u32,
    owner_src: std.lang.SourceLocation,
    kept_alive_by_cache: ?Id, // non-null when touched via Layer 3 `titan.cached` replay
};

pub fn iter_live(store: *const KeyedStateStore) LiveStateIterator;
```

Headless tests can assert exact state retention and eviction (e.g., `expect_live_state_count(0)` after closing a dialog + advancing `keep_frames + 1` frames), and the inspector displays live state entries grouped by element ID path.

---

## 8. Scoped Overrides / Providers (§4.3 #7)

Titan provides a **zero-allocation, fixed-depth scoped override stack** (`MAX_OVERRIDE_DEPTH = 32`) directly on `*titan.CoreContext`. Any subtree can override theme, appearance, density, default control size, default variant, inherited text style, disabled state, or typed L4 domain context — working **identically on GUI and TUI**.

This replaces both Rune's `KitCx::with_kit` (`rune-kit-core/src/tokens/theme.rs:286-307`), GPUI's inherited `TextStyle` (`titan-prompt.md` §2c), `gpui-component`'s `prepare_for_toolbar` (`sizing.rs:197-203`), and Ymir's legacy L1 Core hack `Context.settings_row_depth` / `settings_row_titles` (`ui/ymui/context.zig:434-436`).

### 8.1 Scoped Override Frame & Stack Semantics

```zig
pub const TextStyleOverride = struct {
    color: ?Rgba = null,
    role: ?TypeRole = null,
    weight: ?FontWeight = null,
    decor: ?TextDecor = null,
    opacity: ?f32 = null,
};

pub fn Overrides(comptime Spec: type) type {
    return struct {
        /// Switch active compiled theme for this subtree (e.g., light preview inside dark app).
        theme: ?*const CompiledTheme(Spec) = null,
        /// Override density (`.compact`, `.comfortable`, `.spacious`) without rebuilding the full theme.
        density: ?Density = null,
        /// Default size inherited by child controls whose `opts.size == null`.
        default_size: ?titan.tokens.ControlSize = null,
        /// Default button variant inherited by child buttons whose `opts.variant == null`
        /// (e.g., a toolbar scopes `.default_variant = .subtle, .default_size = .sm`).
        default_variant: ?Spec.ButtonVariant = null,
        /// Inherited text styling down the subtree (no CSS selectors or cascade).
        text_style: TextStyleOverride = .{},
        /// Disables all interactive descendants when `true`.
        disabled: ?bool = null,
    };
}
```

#### Runtime Representation, Multi-DS Safety & Performance
- **Pre-merged top-of-stack frame with DS tagging:** Each frame on `core.override_stack[depth]` stores DS-neutral fields (`density`, `default_size`, `disabled`, `text_style`, `scope_hash: u64`) alongside a small fixed-size table of DS-tagged slots (`ds_entries: [4]DsOverrideSlot`, each carrying `ds_id: TypeId`, `theme_ptr: *const anyopaque`, and `default_button_variant_raw: ?u16`). Pushing an override copies the previous top frame (`~144 bytes`), updates DS-neutral fields, writes DS-typed fields under `ds_id = titan.type_id(Spec)`, and updates `scope_hash`. If two design systems share one `*titan.CoreContext` (e.g., `titan.ui` next to `YmirDS`), each `titan.Context(Spec)` matches strictly on `ds_id == titan.type_id(Spec)` so a stored variant or theme pointer is **never** misread across design systems.
- **O(1) reads on every descendant:** Reading `cx.default_control_size()`, `cx.default_button_variant()`, `cx.inherited_text_style()`, or `cx.scope_disabled()` reads directly from `override_stack[depth - 1]` — never a full-depth stack walk.
- **Theme-variant micro-cache & frame-pinned compilation:** `ThemeRegistry(Spec)` pre-allocates `BUILT = 8` fixed-size `CompiledTheme(Spec)` slots at initialization / theme load (0 heap allocations on compile), each storing `pinned_frame: u64` and `active_refs: u16`. The primary `(theme_id, ThemeEnv)` and registered preview environments (e.g., opposite appearance or toolbar density) are pre-warmed outside the frame loop on `set_theme` / `set_env`. While an override scope holds a `theme_ptr` to slot `i`, `pinned_frame == frame_gen` (and `active_refs > 0`) pins slot `i` for the remainder of the frame so `get_or_compile` **never** evicts a slot still referenced by `cx.theme`, `override_stack`, or any active frame element. If a new `(theme_id, ThemeEnv)` misses mid-frame, `get_or_compile` compiles into an unpinned LRU slot (`pinned_frame != frame_gen`) in-place with 0 heap allocations (bumping `CoreContext.perf.recipe.theme_compiles`). If every slot is already pinned in the same frame, debug builds return `error.ThemeCacheFull` while release builds fall back deterministically to the enclosing pinned theme and record `theme_cache_overflow += 1`.
- **Typed Domain Providers (eliminating L1 `SETTINGS_ROWS_MAX`):** `ctx.push_provider(T, ptr)` / `ctx.get_provider(T) -> ?*const T` stores up to `MAX_PROVIDERS = 16` `(type_id: TypeId, ptr: *const anyopaque)` entries in a stack frame on `CoreContext` using the same collision-free `TypeId` (§7.2). L4 `SettingsSection` pushes `*const SettingsSectionScope`, completely removing Ymir's `settings_row_depth` and `settings_row_titles` from L1 `ui/ymui/context.zig`.
- **Layer 3 `titan.cached` Coherence:** `scope_hash` is folded into the Layer 3 cache key alongside `theme_version` and `inherited_text_style_hash` (`docs/design/levi.md` §5.3). Rendering the exact same component inside a `.compact` toolbar and a `.comfortable` dialog hits separate, valid cache entries automatically.
- **GUI & TUI Parity:** Because `CompiledTheme` holds unit-resolved tokens for the active `ThemeEnv.unit` (`.pixel` or `.cell`), scoped overrides behave identically on `ymir-gui` and `ymir` TUI with no frontend-specific branching.
---

## 9. L4 App Components & Page/Layout Organization (§2b, §4.3 #8)

### 9.1 Layer Model & Import Invariants

Aligned with `titan-prompt.md` §2 and `docs/design/levi.md` §1.2 (enforced by the WP2 Zig build check during `zig build check`):

| Layer | Path | Owns | Allowed Importers |
|---|---|---|---|
| **L0 Platform** | `ui/gui/`, `ui/tui/` | SDL3 window, GPU/cell renderer, font shaper, IME, OS a11y bridge, headless runner | Entry points only |
| **L1 Core** | `ui/ymui/` (core files only) | `Context`, `Id`, events, focus, render command contract, text wrap/edit, scroll, zones (no Clay, no `StyleId`, no `SETTINGS_ROWS_MAX`) | **L3 Titan only** |
| **L2 Levi** | `ui/ymui/levi/` | Pure layout engine (`levi.Style`, SoA `LayoutStore`, iterative Flex/Block/Grid/OOF solver, L1/L2 caches) | L1 Core & L3 Titan only |
| **L3 Titan** | `ui/ymui/titan/{base,tokens,controls,overlays,containers,shell,content,layout,testing}/` | Headless behaviors, tokens, recipes, parts/slots, keyed state, scoped overrides, generic components, Layer 3 `titan.cached`, Layer 4 `List`/`MeasuredList`/`ScrollArea` (`titan/layout/`), test harness | L4 App Components & L5 Screens |
| **L4 App Components** | `ui/app/components/` | Ymir's design system (`YmirDS`, Targino theme, `side_row`, `timeline_turn`, `composer`, `cards`, `settings_row`, `fold_entry`) built strictly from Titan | L5 Screens (`ui/app/`) |
| **L5 Screens** | `ui/app/{layouts,pages,state}/` | Retained layouts, typed pages, navigation stack, pure app state & wire adapters | Entry points only |

- **Single Titan Module Re-Export (`ui/ymui/titan/root.zig`):** Exposes `Context`, `Id`, `Key`, `Event`, `Rect`, `Size`, `Point`, `Unit`, `levi.Style`, `cached`, `With`, `base`, `tokens`, `layout`, and all generic L3 components. After migration, `ui/app/` imports **only** `titan` and `ui/app/components/` — **zero direct `ymui` imports**.
- **Rule of Two:** L4 (`ui/app/components/`) is recommended, not mandatory for one-off experiments. A page-private widget may live in `ui/app/pages/<page>/`; as soon as a second page uses it, move it to `ui/app/components/`.

### 9.2 Ymir's L4 Design System (`ui/app/components/`)

```
ui/app/components/
  ymir_ds.zig          YmirDS comptime DesignSystem + `pub const ui = titan.With(YmirDS);`
  themes/
    targino.zon        Default Ymir window theme (exact parity with today's Zig GUI goldens)
    aurora_light.zon   Apache-2.0 Aurora Light theme file (licenses/aurora-LICENSE)
    ...                Migrated preset theme packs
  side_row.zig         Session/project/subagent sidebar row (replaces ui/ymui/kit/side_row.zig)
  timeline_turn.zig    Finished/streaming turn card + Layer 3 `titan.cached` wrapper
  composer.zig         Prompt editor + `/` & `@` popovers + attachment chips
  cards.zig            Request, grammar, plan, and raised surface cards
  settings_row.zig     Responsive settings row + dirty/reset indicator (uses scoped SettingsProvider)
  fold_entry.zig       Expandable Git/jj entry + diff stat badges
```

- `YmirDS` adds Ymir-specific tokens (`diff_add_gutter`, `diff_remove_gutter`, `diff_line_number`, `session_current_ink`, `bubble_user`, `bubble_assistant`, `title_bar_fill`, `pane_border`) via `ExtraColorRole` / `ExtraTokens` — moving all Ymir app fields **out** of L1 `command.Theme` and `command.ColorToken` — and registers L4 component recipes (`side_row`, `timeline_turn`, `composer`, `cards`, `settings_row`, `fold_entry`) inside `YmirDS.CustomRecipes` so runtime theme files can style every app component under `"extensions.ymir.recipes.<component>"` with full pixel-inspector provenance.
- `YmirDS` binds `pub const ui = titan.With(YmirDS);` once; every L4 component and L5 page imports `ui` from `ui/app/components/ymir_ds.zig`.

### 9.3 App Organization: Layouts, Pages, Routes & State (§2b)

```
ui/app/
  layouts/
    main.zig           Retained outer shell: persistent sidebar + active page slot + modal host
  pages/
    hub.zig            Start page (projects, recent sessions, quick actions)
    session.zig        Chat/workbench page (virtualized timeline, composer, dockable panes)
    settings.zig       Settings page (renders identically in `.full` or `.modal` presentation)
  components/          Ymir L4 design system (Titan-only)
  state/               App state, wire client adapters, intents (zero drawing / zero Titan imports)
```

#### Retained Page Lifecycle & Typed Closed-Set Routing

```zig
pub const Presentation = enum(u8) { full, modal };

pub const Route = union(enum) {
    hub: HubPage.Params,
    session: SessionPage.Params,
    settings: SettingsPage.Params,

    pub fn cache_key(route: Route) u64 { ... }
};

pub const RouteEntry = struct {
    route: Route,
    presentation: Presentation = .full,
};

/// Contract implemented by every page (`HubPage`, `SessionPage`, `SettingsPage`):
/// - `init(gpa, params)` allocates retained page state once on navigation.
/// - `load(self, app_state)` dispatches non-blocking wire RPCs (never blocks a frame; sets `.loading`).
/// - `render(self, app_state, cx)` draws in immediate mode using `ui.*` + `titan.cached` + `titan.layout`.
/// - `deinit(self, gpa)` releases retained buffers when evicted from `PageCache`.
pub const NavStack = struct {
    entries: [32]RouteEntry = undefined,
    len: u8 = 0,
    /// Bounded LRU cache of live page instances (e.g., last 8 visited sessions),
    /// preserving scroll offsets, composer drafts, and open split panes across navigation.
    cache: PageCache(8),
};
```

- **Persistent Layout (`layouts/main.zig`):** Stays alive across route transitions so the sidebar retains its scroll offset, keyboard cursor, expanded project groups, and active search query when switching between `hub`, `session`, and `settings`.
- **Dual Presentation for Settings:** Navigating to `.{ .route = .{ .settings = .{ .section = .themes } }, .presentation = .modal }` mounts `SettingsPage` inside a Titan `Dialog` modal overlay; `.presentation = .full` mounts the exact same retained `SettingsPage` inside the main layout slot.
- **Incremental Migration:** Migrate `ui/app/` page by page (`settings` -> `hub` -> `session` -> dialogs/popups) with golden parity tests at each step so behavior never regresses.

---

## 10. Tooling, Gallery Matrix, Inspector & Acceptance Proof (§4.3 #9–10, §4.4)

### 10.1 Component Gallery Matrix (`variant × size × state`)

Every Titan component defines a `Story` declaration in `ui/ymui/titan/testing/story.zig`:
- Uses comptime enum reflection (`std.enums.values(Spec.ButtonVariant)`, `std.enums.values(titan.tokens.ControlSize)`) to render the full `variant × size × state` matrix (`normal`, `hovered`, `active`, `focus_visible`, `selected`, `open`, `disabled`, `loading`, `invalid`).
- Renders in both **interactive mode** (`ymir-gui --gallery`) and **headless golden/oracle mode** across both GUI (`.pixel`) and TUI (`.cell`) units and multiple theme files (`targino`, `aurora_light`, high-contrast, dark/light).
- Every component must ship with: (1) a WAI-ARIA role, (2) a gallery matrix story, (3) a headless unit/interaction test, and (4) a `cache_oracle` verification pass.

### 10.2 Live Theme & Token Editor + Token Dump Tool

- **Live Theme & Token Editor:** Built-in developer panel in the gallery and debug builds allowing live edits to Level 1 primitives, Level 2 semantic mappings, Level 3 component metrics, and recipe patches. Edits recompile `CompiledTheme(DS)` in < 0.2 ms, repaint immediately, validate WCAG contrast live, and export clean `.json` or `.zon` theme files.
- **Token Dump Tool (`tools/token_dump.zig`, invoked via `zig build token_dump`):**
  - Native Zig CLI tool (no Lua/sh) that compiles any theme file + `ThemeEnv` (`--mode dark|light --unit pixel|cell --density compact|comfortable --contrast normal|high`) and emits the complete resolved Level 1/2/3 token tables, contrast audit warnings, and baked recipe table as JSON, ZON, or Markdown for CI diffing and design reviews.

### 10.3 Pixel-Provenance & Keyed-State Inspector

When inspector mode is enabled (zero-cost `void` in standard release builds, `@sizeOf(Provenance) == 0`), each render command carries a compact `Provenance` handle:

```zig
pub const Provenance = if (build_options.inspector) struct {
    element_id: Id = .none,
    component: []const u8 = "",
    variant: []const u8 = "",
    size: []const u8 = "",
    part: []const u8 = "",
    state: InteractionState = .{},
    fill_token: []const u8 = "",
    text_token: []const u8 = "",
    border_token: []const u8 = "",
    radius_token: []const u8 = "",
    source: std.lang.SourceLocation = undefined,
    cached_by_subtree: ?Id = null,
} else struct {};
```

Hovering or clicking any pixel in Inspector mode inspects the top hit-tested render command and reports:
1. **Visual Provenance:** `(Component, Recipe, Variant, Size, InteractionState, Part)` and the full resolution chain `Component Token -> Semantic Token -> Primitive Token -> Resolved RGBA / px`.
2. **Active Scope Stack:** Active theme name/version, density, default size/variant, inherited text style, and disabled state.
3. **Live Keyed State:** Every `StateInspectEntry` (§7.4) belonging to the inspected element and its subtree (`type_name`, `size_bytes`, `age_frames`, `owner_src`, `kept_alive_by_cache`).
4. **Frame Performance Counters:** `recipe.resolutions`, `recipe.resolve_ns`, `recipe.baked_table_bytes`, `state_store.small_used/cap`, `state_store.medium_used/cap`, and Layer 1–4 layout/subtree cache hit rates (`docs/design/levi.md` §5.3).

### 10.4 Concrete Acceptance Proof — External Design System with Zero Titan Edits (AC §4.4 #1)

The self-contained Zig 0.18 example below demonstrates an external test design system (`AcmeDS`, living in a separate test root **`ui/tests/external_ds_test.zig`** outside `ui/ymui/titan/` and importing **only** the public `titan` Zig module from `build.zig`) that **without editing any file under `ui/ymui/titan/`**:
1. Adds a new semantic color token (`brand_glow`) and typed extension struct (`ExtraTokens`),
2. Adds a new button variant (`.elevated_glow`) with a complete data-driven recipe, and
3. Declares a new composed component (`ActionCard`) with its own registered data-driven recipe (`AcmeDS.CustomRecipes.action_card`, overridable under `"extensions.acme.recipes.action_card"`), built from **three Titan components inside** (`ui.Badge`, `ui.Toggle`, `ui.Button`) with **keyed retained state** (zero numeric slot args), named part overrides, replaceable slots, and caller-owned state coexistence.

```zig
// File: ui/tests/external_ds_test.zig (separate test root outside ui/ymui/titan/; imports only `titan` module)
const std = @import("std");
const titan = @import("titan");
const levi = titan.levi;

const ControlSize = titan.tokens.ControlSize;

// Hoisted closed enums for the external composed component (shared by recipe + component).
pub const ActionCardVariant = enum(u8) { standard, prominent };
pub const ActionCardPart = enum(u8) { root, header, footer };

// ============================================================================
// 1. External Design System (zero edits to any file under ui/ymui/titan/)
// ============================================================================
pub const AcmeDS = struct {
    /// New semantic color token added outside Titan (checked at comptime).
    pub const ExtraColorRole = enum(u8) {
        brand_glow,
        card_surface_alt,
    };

    /// Typed extension tokens derived automatically from CoreTokens (and overridable in theme JSON/ZON).
    pub const ExtraTokens = struct {
        card_min_width: f32,
        glow_border_width: f32,

        pub fn derive(core: *const titan.tokens.CoreTokens) ExtraTokens {
            return .{
                .card_min_width = if (core.env.unit == .pixel) 240 * core.env.ui_scale else 30,
                .glow_border_width = core.semantic.border.get(.thin),
            };
        }

        pub fn derive_colors(core: *const titan.tokens.CoreTokens) std.EnumArray(ExtraColorRole, titan.Rgba) {
            return .init(.{
                .brand_glow = titan.Rgba.mix(core.semantic.colors.get(.accent_bg), core.semantic.colors.get(.info_icon), 35),
                .card_surface_alt = core.semantic.colors.get(.surface_raised),
            });
        }
    };

    /// Closed button variant enum extending standard variants with `.elevated_glow`.
    pub const ButtonVariant = enum(u8) {
        primary,
        secondary,
        subtle,
        danger,
        elevated_glow,
    };

    pub const default_button_variant: ButtonVariant = .secondary;
    pub const default_control_size: ControlSize = .md;
    pub const theme_extension_namespace = "acme";

    /// Pure-data recipe extending Titan's button defaults with `.elevated_glow`.
    pub fn button_recipe() titan.Recipe(
        ExtraColorRole,
        ButtonVariant,
        ControlSize,
        titan.controls.ButtonPart,
    ) {
        var r = titan.recipes.default_button_for(ExtraColorRole, ButtonVariant);
        r.variants.set(.elevated_glow, .initDefault(.{}, .{
            .root = .{
                .fill = .{ .extra = .brand_glow },
                .text_color = .{ .core = .ink_on_accent },
                .border_color = .{ .core = .accent_border },
                .border = .thin,
                .radius = .full,
                .shadow = .raised,
                .motion = .press,
            },
            .label = .{
                .type_role = .label_strong,
            },
        }));
        return r;
    }

    /// Custom DS-owned component recipes — baked into `CompiledTheme`, overridable in theme files
    /// under `"extensions.acme.recipes.action_card"`, and reported by the pixel inspector.
    pub const CustomRecipes = struct {
        pub fn action_card() titan.Recipe(
            ExtraColorRole,
            ActionCardVariant,
            ControlSize,
            ActionCardPart,
        ) {
            return .{
                .base = .initDefault(.{}, .{
                    .root = .{
                        .fill = .{ .extra = .card_surface_alt },
                        .border_color = .{ .core = .border_default },
                        .border = .thin,
                        .radius = .lg,
                        .pad_x = .{ .token = .md },
                        .pad_y = .{ .token = .md },
                        .gap = .{ .token = .sm },
                        .layout = .{ .direction = .column },
                    },
                    .header = .{
                        .type_role = .heading_sm,
                        .gap = .{ .token = .sm },
                        .layout = .{
                            .direction = .row,
                            .justify_content = .space_between,
                            .align_items = .center,
                        },
                    },
                    .footer = .{
                        .gap = .{ .token = .sm },
                        .layout = .{
                            .direction = .row,
                            .justify_content = .flex_end,
                            .align_items = .center,
                        },
                    },
                }),
                .variants = .initDefault(.initFill(.{}), .{
                    .prominent = .initDefault(.{}, .{
                        .root = .{
                            .border_color = .{ .extra = .brand_glow },
                            .shadow = .raised,
                        },
                    }),
                }),
                .sizes = .initFill(.initFill(.{})),
                .states = .initDefault(.initFill(.{}), .{
                    .selected = .initDefault(.{}, .{
                        .root = .{ .border_color = .{ .core = .accent_border } },
                    }),
                }),
            };
        }
    };
};

/// Bind Titan to `AcmeDS` at comptime (0 runtime overhead, 0 per-frame allocs).
pub const ui = titan.With(AcmeDS);

// ============================================================================
// 2. Composed Component with 3 Titan Children + DS Recipe + Keyed Retained State
// ============================================================================
pub const ActionCard = struct {
    pub const Variant = ActionCardVariant;
    pub const Part = ActionCardPart;
    pub const Parts = ui.PartOverrides(Part);
    pub const Slots = ui.PartSlots(Part);

    pub const State = struct {
        armed: bool = false,
        confirm_count: u32 = 0,
    };

    pub const Options = struct {
        key: titan.Key = .none,
        title: []const u8,
        badge_text: []const u8,
        action_label: []const u8,
        variant: Variant = .standard,
        size: ?ControlSize = null,
        /// Null => automatic keyed retained state scoped under this component's ID path.
        /// Non-null => caller-owned persisted state.
        state: ?*State = null,
        style: titan.LayoutPatch = .{},
        parts: Parts = .{},
        slots: Slots = .{},
    };

    pub const Response = union(enum) {
        idle: struct { id: titan.Id, armed: bool, confirm_count: u32 },
        confirmed: struct { id: titan.Id, confirm_count: u32 },
    };

    pub fn render(
        cx: *ui.Context,
        src: std.lang.SourceLocation,
        opts: Options,
    ) titan.Error!Response {
        // Establishes hierarchical ID scope: children & state keys are automatically scoped here.
        const id = try cx.core.push_element_scope(src, opts.key);
        defer cx.core.pop_element_scope();

        // Zero numeric slot args: keyed by (element_id_path, type_id(State)).
        const state = opts.state orelse try cx.use_state(State, .{});

        // Resolve ActionCard's own data-driven recipe from `AcmeDS.CustomRecipes.action_card`.
        const size = opts.size orelse cx.default_control_size();
        const card_state: titan.InteractionState = .{ .selected = state.armed };
        var root_style = cx.theme.resolve(.action_card, opts.variant, size, card_state, .root, opts.parts.root);
        root_style.layout = root_style.layout.min_w(.{ .px = cx.extra().card_min_width });
        root_style.layout = opts.style.apply(root_style.layout);

        try cx.core.open_box(id, root_style, .{ .semantic = .region, .label = opts.title });
        defer cx.core.close_box();

        // Header row: recipe-styled part, caller-replaceable slot, and Titan Child #1 (`ui.Badge`).
        const header_style = cx.theme.resolve(.action_card, opts.variant, size, card_state, .header, opts.parts.header);
        try cx.core.open_part(@src(), header_style);
        {
            defer cx.core.close_box();
            if (opts.slots.header) |slot| {
                try slot.invoke(cx, .{ .part = .header, .style = &header_style, .state = card_state });
            } else {
                try titan.primitives.text(cx.core, @src(), opts.title, header_style);
            }
            _ = try ui.Badge.render(cx, @src(), .{
                .label = opts.badge_text,
                .variant = if (state.armed) .accent else .neutral,
            });
        }

        // Titan Child #2 (`ui.Toggle`).
        _ = try ui.Toggle.render(cx, @src(), .{
            .label = "Arm action",
            .checked = &state.armed,
        });

        // Footer row: recipe-styled part, caller-replaceable slot, and Titan Child #3 (`ui.Button` with `.elevated_glow`).
        var confirmed = false;
        const footer_style = cx.theme.resolve(.action_card, opts.variant, size, card_state, .footer, opts.parts.footer);
        try cx.core.open_part(@src(), footer_style);
        {
            defer cx.core.close_box();
            if (opts.slots.footer) |slot| {
                try slot.invoke(cx, .{ .part = .footer, .style = &footer_style, .state = card_state });
            } else {
                const btn_res = try ui.Button.render(cx, @src(), .{
                    .label = opts.action_label,
                    .variant = .elevated_glow,
                    .disabled = !state.armed,
                    .parts = .{
                        .root = .{ .pad_x = .{ .token = .lg } },
                    },
                });
                if (btn_res.is_pressed()) {
                    confirmed = true;
                    state.confirm_count += 1;
                    state.armed = false;
                }
            }
        }

        if (confirmed) {
            return .{ .confirmed = .{ .id = id, .confirm_count = state.confirm_count } };
        }
        return .{ .idle = .{
            .id = id,
            .armed = state.armed,
            .confirm_count = state.confirm_count,
        } };
    }
};
```

### 10.5 Acceptance Criteria Traceability (§4.4)

| Acceptance Criterion (`titan-prompt.md` §4.4) | Satisfied By Design Section | Verification Gate |
|---|---|---|
| External test design system adds new token, new variant, and composed component (3 Titan children + retained state) with zero edits to Titan; goldens and oracle pass | §3 (`titan.With(DS)`), §4 (`Recipe` + `CustomRecipes`), §5 (`Parts`/`Slots`), §7 (`KeyedStateStore`), §10.4 (`AcmeDS` + `ActionCard`) | WP8 unit + headless golden + `cache_oracle` test (`ui/tests/external_ds_test.zig`), 0 allocs/frame |
| App components reproduce today's Zig GUI look within current golden tolerance | §2.4 (Targino theme), §9.2 (Ymir L4 `ui/app/components/`), §4.3 (dual-unit recipes) | WP9 headless GUI & TUI golden comparison against current baseline |
| A theme file changes the whole app look with no code change (a golden per theme) | §2.4 (JSON/ZON schema, built-in + `extensions.<ns>.recipes` overrides, validation, fallback, `CompiledTheme`) | WP8/WP9 multi-theme golden suite (`targino.zon`, `aurora_light.zon`, custom JSON test theme) |
| Zero allocations per frame; recipe resolution cost measured and reported | §4.4 (`BakedRecipeTable`, `RecipeMetrics`), §7.2 (fixed-capacity slab `KeyedStateStore`), §8.1 (fixed-depth override stack) | WP8 bench + `std.testing.failing_allocator` frame-loop check + `--metrics` output |
