# Style spec: make the Rust/Rune GUI look like the Zig GUI

This spec tells the lane workers how to change the look of `gui/crates/ymir-gui` so that it
matches the Zig GUI (`ui/app/`, `ui/ymui/`). Port the behaviour first and the pixels second
(`gui/docs/reference-map.md`). This spec is about the pixels only.

Sources:

- Zig look: `ui/ymui/themes.zig`, `ui/ymui/metrics.zig`, `ui/app/theme_presets.zig`,
  `ui/app/frame_layout.zig`, `ui/app/sidebar.zig`, `ui/app/timeline_view.zig`,
  `ui/app/composer.zig`, `ui/app/palette.zig`, `ui/app/quick_switcher.zig`,
  `ui/app/settings_window.zig`, `ui/gui/font.zig`, `ui/app/FontSettings.zig`.
- Rune at `f993510d` (read-only clone, here called `rune-ref/`).
- Rust GUI: `src/theme.rs`, `src/lib.rs`, `src/sidebar.rs`, `src/pages.rs`, `src/cards/`,
  `src/composer/`, `src/git/view.rs`, `src/admin/`, `src/timeline_find.rs`.

Limit of this spec: the agent that wrote it could not show PNG pixels. The differences in
section 2 come from the Zig and Rust sources, and the PNG names come from the reference map.
Before you change a screen, open the PNG pair in section 4 and confirm the difference.

All sizes are logical points at UI scale 1 (Zig line height 20).

## 1. The Ymir theme as Kit tokens

### 1.1 Which presets

- Dark: **Targino**. The Zig GUI uses Targino as the window default (`themes.zig:81-85`,
  `default_of(.window) => .targino`). User decision 2026-11-23
  (`docs/lessons/decisions/gui-default-theme-is-catppuccin-mocha.md`). The Rust wire default is
  also Targino (`crates/ymir-wire/src/settings.rs:64`). Do not use the "Classic" preset of
  `theme_presets.zig` as the dark default.
- Light: **GitHub Light** (`themes.zig:1585-1609`, rule `fn github` at `themes.zig:1624`).

Targino rules from user decisions. Obey them:

- The window background outside the panes (title bar, tab strip, gutters between panes) is the
  title bar colour `#191319`. Panes are `#121112`. There is no pane outline and no tab outline
  (`targino-uses-the-title-bar-colour-as-the-background-outside-p.md`).
- The active tab has the content colour `#121112`. It has a round top and a square bottom, and
  it joins the pane under it. Inactive tabs have no box
  (`the-active-tab-is-a-notebook-tab-in-the-content-colour.md`).
- The body of a failed tool output is `danger_text`, not full `danger`
  (`a-failed-tool-s-output-body-is-danger-text-not-danger.md`).

### 1.2 Colours

`mix(a, b, p)` is `a + (b - a) * p / 100` for each channel, rounded to the nearest. Values marked
"computed" come from this rule in `semantic_colors` (`themes.zig:398-433`). Check them once
against a Zig capture.

| Zig token (`ColorToken`) | Targino (dark) | GitHub Light | Kit field (`rune-ref/crates/rune-kit-core/src/tokens/kit.rs:25-111`) |
|---|---|---|---|
| title_bar, tab_bar (window floor) | `#191319` | title_bar `#edeff2` (computed, = code), tab_bar `#ffffff` | `c.page` |
| background (panes) | `#121112` | `#ffffff` | `c.bg_base` |
| surface | `#121112` | `#f6f8fa` | `c.surface_base`, `c.layer_01` |
| raised | `#191319` | `#f6f8fa` | `c.surface_raised`, `c.layer_02` |
| bubble (user message fill = title_fill) | `#191319` | `#edeff2` (computed) | `c.surface_raised` (Targino), Ymir const `BUBBLE` |
| input (composer card fill) | `#121112` | `#f6f8fa` | Ymir const `INPUT` (field fill) |
| code (code block fill) | `#121112` | `#edeff2` (computed) | Ymir const `CODE_BG` |
| tab_active | `#121112` | `#f6f8fa` | Ymir const `TAB_ACTIVE` |
| border, border_variant | `#382536` | `#d0d7de` | `c.border_base`, `c.border_muted` |
| border_focus (focused panel edge) | `#715569` | `#b5bcc3` (computed) | `c.border_strong` |
| focus (focus ring) | `#a98d92` | `#0969da` | `c.border_focus` |
| text | `#a98d92` | `#1f2328` | `c.text_base` |
| strong | `#c2adb0` | `#1f2328` | `c.text_strong` |
| muted | `#7e706c` | `#57606a` | `c.text_muted`, `c.icon_muted` |
| faint | `#5d595d` | `#8c959f` | `c.text_faint`, `c.icon_faint` |
| accent | `#995464` | `#0969da` | `c.text_accent`, `c.icon_accent`, `c.bg_accent` |
| tool (tool names) | `#c58d5d` | `#0550ae` | Ymir const `TOOL` |
| session_current_ink | `#d16d8a` | (none, use accent) | Ymir const `SESSION_CURRENT` |
| hover | `#20151f` | `#e7eaf0` (computed) | `c.hover`, `c.surface_hover` |
| selection (selected row) | `#291c28` | `#dae9f9` (computed, 15 %) | `c.pressed`, Ymir const `SELECTED` |
| text_selection | `#2d1524` | `#84b4ed` (computed, 50 %) | Ymir const `TEXT_SELECTION` |
| danger | `#d98592` | `#d1242f` | `c.danger.fg`, `c.danger.icon` |
| danger_text (failed output body) | `#a2787b` (computed: 40 % danger into muted, `themes.zig:199`) | computed the same way | Ymir const `DANGER_TEXT` |
| success | `#82af5f` | `#1a7f37` | `c.success.fg`, `c.success.icon` |
| warning | `#af7c55` | `#9a6700` | `c.warning.fg`, `c.warning.icon` |
| diff_add (line fill) | `#14221d` | `#b8d0bf` (computed, 30 %) | Ymir const `DIFF_ADD_BG` |
| diff_remove (line fill) | `#2e151b` | `#e4b7be` (computed, 30 %) | Ymir const `DIFF_REMOVE_BG` |
| diff add/remove gutter | `#213f1c` / `#502533` | (mixed, see `themes.zig:194`) | Ymir consts |
| diff add/remove ink | `#1a563f` / `#9d2640` | `#116329` / `#a40e26` | `roles` added/removed |
| line_number / active / active bg | `#493441` / `#a1495c` / `#291c28` | `#57606a` / `#0969da` / `#dae9f9` | Ymir consts for the code gutter |
| splitter | `#3c3436` (computed) | `#babcbf` (computed) | Ymir const `SPLITTER` |
| tab_hover | `#171516` (computed) | (computed, 3 %) | Ymir const `TAB_HOVER` |
| scrim | `#121112` at alpha `0xa0` | `#1f2328` at 50 % | `c.scrim` |

Syntax colours: Targino `themes.zig:635-677`, GitHub Light `themes.zig:1603-1608` and
`1652-1672`. Map them in the syntax lane only if the kit's lexer theme accepts them.

### 1.3 Type

The Zig GUI uses the system fonts: SF Pro for the UI and SF Mono for code
(`FontSettings.zig:24-25`, `ui/gui/system_font.m:152`). Role sizes are in `ui/gui/font.zig:46-55`;
the compact styles are in `metrics.zig:87-94`.

| Zig role / style | Size / line, weight | Kit `Type` field (`kit.rs:175-196`) |
|---|---|---|
| ui | 14 / 20, 400 | `ty.ui` |
| medium | 14 / 20, 500 | `ty.ui_medium` |
| ui in menus and rows | 14 / 18, 400 | `ty.ui_compact` |
| small | 12 / 16, 400 | `ty.small` (and `small_medium` at 500) |
| body (chat body) | 14 / 22, 400 (`ChatSpacing.body_line` 21.5) | `ty.body`, `ty.body_medium` |
| caption | 12 / 18 | `ty.text_xsmall` |
| stat | 11 / 17 | Ymir const `STAT` |
| mono | 13 / 20, SF Mono (code blocks: pitch 19.5, `metrics.zig:147`) | `ty.mono` |
| bold | 14 / 20, 600 (semibold, `font.zig:51-54`) | Ymir const `BOLD` |
| h1 / h2 / h3 | 20 / 31, 18 / 27.5, 16 / 24, 600 (`metrics.zig:182`) | Ymir consts (Markdown headings) |

Rune APIs:

- `TextStyle::new(size, weight)`, `.lh(line)`, `.mono()`, `.family(f)`, `.tracking(t)`:
  `rune-ref/crates/rune-core/src/tok.rs:122-138`.
- `Family::SystemMono` loads SF Mono from the system on first use (`tok.rs:40-44`). Use it for
  `ty.mono`: `TextStyle::new(13.0, 400.0).family(Family::SystemMono).lh(20.0)`.
- `Family::Named(..)` takes an installed family or a CSS list and falls back to the sans slot
  (`tok.rs:36-39`). `AppSpec.families` sets the sans and mono slots (`rune-ref/crates/rune/src/tooling.rs:36-41`,
  index `docs/api-index.md:1884`). Set `families: ("System Font, Inter", "ui-monospace")` in
  `spec()` (`src/lib.rs:479`). Rune maps "System Font" to the macOS UI font
  (`rune-text/src/system_fonts/apple_names.rs:35-45`); "SF Pro" is not a system name there. Do
  not bundle SF Pro (licence).
- The opencode theme shows a full `Type` declaration (`rune-ref/themes/opencode/src/lib.rs:281-294`)
  and font files with `AppSpec::fonts` (`lib.rs:55-59`).

### 1.4 Spacing, sizes, borders, radii

Spacing (`metrics.zig:12-40`, values at scale 1 from `metrics.zig:279-281`):

| Token | pt | Token | pt |
|---|---|---|---|
| xs | 2 | label_overhang | 1 |
| sm | 4 | file_icon_gap | 6 |
| md | 8 | text_pad | 6 |
| lg | 12 | label_gap | 9 |
| xl | 16 | compact_height | 18 |
| tab_gap | 3 | section_pad | 24 |
| toolbar_pad | 6 | xxl (page and dialog padding) | 24 |
| row_gap | 10 | xxxl | 32 |
| picker_lead | 7 | field_side_pad | 6 |
| picker_tail | 5 | menu_row_gap | 2 |
| | | menu_hover_inset | 4 |

Control heights (`metrics.zig:342-353`): compact 18, default 22, medium 28, large 32.
Icon button side 20 (`ui/ymui/kit/icon_button.zig:34`).

Chat spacing (`metrics.zig:164-182`): message 8, footer 14, reply 4, run 8, tool_row 2,
queue 12, subagent_row 24, bubble_inner 8, own_neighbor 4, block 10, heading_lead 6, item 4.

Borders (`metrics.zig:291-296`): thin 1, focus 2, hairline 1 device pixel.

Radii (`metrics.zig:297-308`) and the Kit `Radius` stops (`kit.rs:209-215`):

| Zig radius | pt | Kit |
|---|---|---|
| checkbox | 3 | `radius.xs` |
| chip, field | 4 | `radius.sm` |
| round (menus, row hover, bubble cell) | 6 | `radius.md` |
| card (panes, cards) | 8 | `radius.lg` |
| bubble (user message) | 10 | `radius.xl` |
| inner (settings modal, small boxes) | 5 | Ymir const `RADIUS_INNER` |
| group | 7 | Ymir const `RADIUS_GROUP` |
| pill (composer card, toggle pill) | 16 | Ymir const `RADIUS_PILL` |

Layout sizes (`frame_layout.zig:66-84`): title strip 30, gap between panes 2 (`.xs`),
sidebar 256 (min 208), center min 640, right pane 540 (min 360), title pad left 8 / right 3,
breadcrumb chip 24, crumb max 320, crumb separator 12. Tab (`ui/ymui/kit/Tab.zig:50-57`):
height 30, pad 10, gap 7, close 14, hover pill top 2 and height 25.

### 1.5 How to declare it in `theme.rs`

Keep the current shape of `src/theme.rs` (one `OnceLock<Kit>` for each appearance). Build the
derived kit with `Kit::from_palette` (`rune-ref/crates/rune-kit-core/src/tokens/palette.rs:97`),
then write the Zig values over the derived fields. `from_palette` derives the layers, the muted
and faint inks and the border from the seed (`palette.rs:111-135`); these derived values are not
the Zig values, so set each field of the table in 1.2.

```rust
use rune::{Color, Family, TextStyle};
use rune_kit::{Kit, PaletteSeed, Radius};

/// Ymir colours that the Kit palette has no field for.
pub struct Ymir {
    pub bubble: Color,
    pub input: Color,
    pub code_bg: Color,
    pub tab_active: Color,
    pub tool: Color,
    pub session_current: Color,
    pub selected: Color,
    pub text_selection: Color,
    pub danger_text: Color,
    pub diff_add_bg: Color,
    pub diff_remove_bg: Color,
    pub line_number: Color,
    pub line_number_active: Color,
    pub line_active_bg: Color,
    pub splitter: Color,
}

fn targino_kit() -> Kit {
    let mut k = Kit::from_palette(PaletteSeed {
        bg: Color::srgb(0x121112),
        fg: Color::srgb(0xa98d92),
        accent: Color::srgb(0x995464),
    });
    let c = &mut k.c;
    c.page = Color::srgb(0x191319);
    c.bg_base = Color::srgb(0x121112);
    c.surface_base = Color::srgb(0x121112);
    c.surface_raised = Color::srgb(0x191319);
    c.border_base = Color::srgb(0x382536);
    c.border_muted = Color::srgb(0x382536);
    c.border_strong = Color::srgb(0x715569);
    c.border_focus = Color::srgb(0xa98d92);
    c.text_base = Color::srgb(0xa98d92);
    c.text_strong = Color::srgb(0xc2adb0);
    c.text_muted = Color::srgb(0x7e706c);
    c.text_faint = Color::srgb(0x5d595d);
    c.text_accent = Color::srgb(0x995464);
    c.hover = Color::srgb(0x20151f);
    c.pressed = Color::srgb(0x291c28);
    c.danger.fg = Color::srgb(0xd98592);
    c.success.fg = Color::srgb(0x82af5f);
    c.warning.fg = Color::srgb(0xaf7c55);
    // ... the rest of table 1.2
    k.ty = ymir_type();
    k.radius = Radius { xs: 3.0, sm: 4.0, md: 6.0, lg: 8.0, xl: 10.0 };
    k
}

fn ymir_type() -> rune_kit::kit::Type {
    let ui = TextStyle::new(14.0, 400.0).lh(20.0);
    rune_kit::kit::Type {
        ui,
        ui_medium: TextStyle { weight: 500.0, ..ui },
        ui_compact: ui.lh(18.0),
        small: TextStyle::new(12.0, 400.0).lh(16.0),
        small_medium: TextStyle::new(12.0, 500.0).lh(16.0),
        body: TextStyle::new(14.0, 400.0).lh(22.0),
        body_medium: TextStyle::new(14.0, 500.0).lh(22.0),
        text_small: TextStyle::new(13.0, 400.0).lh(19.5),
        text_small_medium: TextStyle::new(13.0, 500.0).lh(19.5),
        text_xsmall: TextStyle::new(12.0, 400.0).lh(18.0),
        text_xsmall_medium: TextStyle::new(12.0, 500.0).lh(18.0),
        mono: TextStyle::new(13.0, 400.0).family(Family::SystemMono).lh(20.0),
    }
}
```

Notes:

- The Kit fields are in `kit.rs:516-560`. `Radius` is at `kit.rs:209`. The neutral `Type`
  pattern (`TextStyle { weight: 500.0, ..ui }`) is at `tokens/neutral.rs:111-129`.
- `rune` exports `Color` and `TextStyle` (`rune-ref/themes/opencode/src/lib.rs:28`). Confirm the
  `Family` and `Type` paths with the compiler; `rune_kit` re-exports `rune_kit_core::*`
  (`rune-ref/crates/rune-kit/src/lib.rs:12`) and `tokens::kit` (`rune-kit-core/src/lib.rs`).
- Expose the Ymir colours with `pub fn ymir(dark: bool) -> &'static Ymir` (a second pair of
  `OnceLock`s), or attach them to the kit with `Kit::with_ext` (`tokens/ext.rs:181`). Use one of
  the two, not both. `with_ext` is better when a kit component must read them.
- Component metrics (button, field, text area, segmented control, disclosure header 32 to 24)
  go in `k.metrics` (`tokens/metrics.rs:181-240`). Set only the ones a screen needs.
- Put the layout sizes of 1.4 as `pub const` in `theme.rs` (for example `pub const SIDEBAR_W:
  f32 = 256.0;`, `TITLE_H = 30.0`, `PANE_GAP = 2.0`, `COLUMN_W = 736.0`) so that all lanes read
  one source.
- Keep the unit test in `theme.rs`. Update its expected values.

## 2. Differences for each screen

Each item tells the Rust state, the Zig state and the change. "Rust" lines cite the current code.

### 2.1 Window frame and toolbar / titlebar

PNG: `zig/start-empty.png`, `zig/sidebar_layout_followup-s01.png`, `zig/gui_turn-end.png`.
Rust scenes: `empty`, `sessions`.

- Rust: `Toolbar::new().title(TITLE)` (48 pt, `rune-kit-core/src/shell/toolbar.rs:9`), then a
  hairline, then a separate "nav" row of page buttons (`src/lib.rs:146-196`). Root fill is
  `c.bg_base`.
- Zig: one 30 pt title strip in the title bar colour. It holds the breadcrumb (project / session,
  chips 24 pt high, max 320 pt) at the left and a pill of 20 pt icon toggles at the right
  (sidebar, git, right pane). Pages are notebook tabs (`Tab.zig`), not buttons.
- Change:
  - Replace `Toolbar` with `WindowTitlebar::from_insets(cx.chrome_insets())`
    (`shell/titlebar.rs:40`), `.height(30.0)` (`:64`), `.leading_padding(8.0)` (`:74`),
    `.fill(c.page)` (`:89`). Put the breadcrumb in `.leading(..)` and the toggles in
    `.trailing(..)` as `IconButton` (20 pt side).
  - Remove the "nav" row and its hairlines. Show the pages as a `TabStrip`
    (`shell/tab_strip.rs:480`) with `.row_height(30.0)` (`:522`) and `.tab_radius(6.0)` (`:525`).
    The active tab fill is `TAB_ACTIVE`; inactive tabs have no box.
  - Set the root fill to `c.page` (`#191319`). Draw each pane (sidebar, center, right) as a box
    with fill `c.bg_base`, radius `radius.lg` (8), no border, with a 2 pt gap around and between
    the panes. Remove `sidebar-rule` (`src/lib.rs:179`).
  - Move the connection status and the notice out of the title strip into the sidebar foot
    (Zig sidebar foot, 44 pt).

### 2.2 Sidebar

PNG: `zig/sidebar_layout_followup-s01..s06.png`, `zig/sidebar-one-session.png`,
`zig/sidebar_menus-end.png`, `zig/fixture_sessions-end.png`. Rust scenes: `sessions`,
`session_menu`, `subagents`, `worktrees`.

- Rust: width 260 (`src/sidebar.rs:18`), fill `c.bg_deep`, `gap(8)`, `py(8)`
  (`sidebar.rs:199-208`); `Sidebar` rows at the kit height 28 (`shell/sidebar.rs:16`); action
  buttons and filter buttons on top; subagent card with `radius.lg`.
- Zig (`ui/app/sidebar.zig:133`): search field 32, folder row 32, session row 30, "more" row 30,
  subagent row 48, folder gap 8, folded gap 2, card padding 4, foot 44, row left pad 10, row right
  pad 8, age column 24, card indent 8, subagent indent 14, reason line 16, divider 12. The current
  session title uses `SESSION_CURRENT`. Menus: padding 4 (`menu_hover_inset`), row gap 2, fill
  `surface`, radius 6.
- Change:
  - Width 256, min 208. Fill `c.bg_base` inside the pane box of 2.1 (not `bg_deep`).
  - `Sidebar::new().row_height(30.0)` (`shell/sidebar.rs:89`); folder rows
    `SidebarRow::height(32.0)` (`:446`). Row insets 10 left, 8 right. Age text in `ty.small`,
    `c.text_faint`, right aligned in a 24 pt column.
  - Put the search field (32 pt) at the top. Put "New session" and "Open folder" as icon buttons
    in the folder header, not as a row of text buttons.
  - Subagent rows 48 pt, indent 14. Subagent card padding 4, radius `radius.lg`, fill
    `c.surface_raised`.
  - Foot 44 pt: connection status (`ty.small`, `c.text_muted`) and the settings toggle.
  - Row menu: `Menu` (`overlays/menu/mod.rs:82`) with padding 4, row gap 2, radius 6.

### 2.3 Timeline rows and cards

PNG: `zig/gui_turn-*.png`, `zig/vis3_turn-*.png`, `zig/working-*.png`,
`zig/tool_running-*.png`, `zig/codemode_calls-end.png`, `zig/script_card_bash-end.png`,
`zig/ask-end.png`, `zig/dialogs-end.png`, `zig/plan_tool_summary-end.png`,
`zig/human_agent_cards-s01.png`, `zig/timeline_find-*.png`. Rust scenes: `timeline`,
`streaming`, `tools`, `ask`, `approval`, `plan`, `timeline_find`, `demo`.

- Rust: rows fill the pane width with `px(24)`, `py(12)`, `gap(12)` (`src/lib.rs:234-245`). A
  session header row (`ty.ui_medium`, `px 24 py 12`) and a hairline sit above. The user bubble is
  left aligned, full width, `px 12 py 8`, `radius.lg`, `c.bg_deep` (`lib.rs:271-284`). Tool and
  reasoning rows are "▸ name" in `ty.mono`, `c.text_muted` (`lib.rs:296-312`). Cards are plain
  columns (`src/cards/mod.rs:75-82`).
- Zig:
  - A centred column of 736 pt (`timeline_view.zig:5147`); the pane edge pad is 8.
  - User bubble: right aligned, width at most 80 % of the column (`BUBBLE_FRACTION`,
    `timeline_view.zig:8686`), side padding 12 (`.lg`), 1 pt border `border`, fill `BUBBLE`,
    radius 10 (`timeline_view.zig:8816-8818`). Text in `ty.body` with `c.text_strong`. A long
    message folds at 176 pt with a 28 pt fade and "Show more" links (`timeline_layout.zig`).
  - Agent text: `ty.body` (14 / 22), `c.text_base`, no box. Gaps: message 8, block 10, reply 4.
  - Tool rows: 24 pt rows (`turn_card.zig` `ROW`), tool name in `TOOL`, args in `c.text_muted`,
    status icon at the left; open output shows up to 6 rows. Rows in a run are 2 pt apart.
  - Failed output body in `DANGER_TEXT`.
  - Cards (ask, approval, plan): fill `c.surface_raised`, 1 pt border, radius 8, padding 12.
  - No session header row: the session title is in the breadcrumb (2.1).
- Change:
  - `src/lib.rs` `main_pane`: remove the session header and its hairline. Wrap the rows in a
    column `max_w(736.0)` centred in the pane; pad 8 at the sides. Row gap 8 (`message`).
  - `timeline_row` user message: `row().justify_end()`, bubble `max_w(0.8 * 736)`, `px(12)`,
    `py(8)`, `radius(k.radius.xl)`, fill `ymir.bubble`, border 1 `c.border_base`, text `ty.body`.
  - Agent message: `Markdown` with `ty.body`; headings with the h1-h3 consts.
  - Tool rows: replace the "▸" text with a 24 pt row: status icon, name in `ymir.tool`
    (`ty.mono`), summary in `c.text_muted`. Use `Collapsible` (`containers/collapsible.rs:65`)
    with `k.metrics.disclosure_header_height = Some(24.0)` for the open output.
  - Cards in `src/cards/`: wrap the body in `Card` (`containers/card.rs:8`) or a column with
    fill `c.surface_raised`, border 1 `c.border_base`, `radius.lg`, `padding(12)`. Reply buttons:
    `ButtonVariant::Contrast` for the primary answer, `Outline` for the others, 28 pt high.
  - Find bar (`src/timeline_find.rs:124-176`): keep it, but use radius 6 and `px(8)` so it sits
    in the 736 column.

### 2.4 Composer and dock

PNG: `zig/gui_compose-end.png`, `zig/queue_timeline-end.png`, `zig/queue_scroll-end.png`,
`zig/mention_chips-end.png`, `zig/slash_menu-end.png`, `zig/model_picker_parity-01-filter_models.png`.
Rust scenes: `composer`, `queue`, `mentions`.

- Rust: the dock is a column `px(24)`, `pb(16)`, `gap(8)`; a bare `TextArea` and a separate
  "Send"/"Stop" text button in a row; the pickers in a row under it
  (`src/composer/composer.rs:301-399`).
- Zig (`composer.zig:2150-2172`, `1865-1878`): one card, width `min(pane - 2*8, 736)`, centred
  with the timeline column. Card fill `INPUT`, border 1 `border`, 2 pt `focus` ring while the
  field has focus, radius 16 (`pill`). Field padding 6 left/right, 4 top. The footer row inside
  the card holds the model and mode pickers (left) and a round send/stop icon button (right). The
  queue shows above the card and takes at most 35 % of the pane (`queue.zig`).
- Change:
  - Make the dock a column `max_w(736.0)`, centred, `pb(8)`.
  - Put the `TextArea` (`controls/text_input/area.rs:40`) and the footer in one box: fill
    `ymir.input`, `radius(RADIUS_PILL)`, 1 pt `c.border_base`; 2 pt `c.border_focus` while
    focused. Set the text area without its own box (`k.metrics.text_area`, `metrics.rs:200`),
    padding 6 / 4.
  - Move `pickers(..)` into the footer row of the card. Replace "Send" and "Stop" with an
    `IconButton` (`controls/actions/icon_button.rs:55`), 28 pt, contrast variant; "Steer" stays a
    small outline button in the footer while a turn runs.
  - Mention popup and slash menu: `PopupList` (`overlays/popup_list.rs:361`) above the card,
    rows 28 pt, padding 4, row gap 2, radius 6.

### 2.5 Command palette

PNG: `zig/palette-open.png`, `zig/a11y_keys_palette-*.png`, `zig/settings_pages-01-actions.png`.
Rust scene: `palette`.

- Rust: `Dialog` 560 wide with a static text line for the query, a hairline and a list of
  `Button`s; the cursor row has a "▸ " prefix (`src/pages.rs:425-477`).
- Zig (`palette.zig`): 560 wide (`COMMAND_WIDTH`), 10 rows shown (`ROWS_SHOWN`), rows 28 pt
  (`control_height(.medium)`), list padding 4, row gap 2, selected row fill `selection` with
  radius 6, shortcut keys at the right in `ty.small` `c.text_muted`, a search field at the top.
- Change:
  - Keep `Dialog` with `.width(560.0)`. Replace the query text with a `TextField`
    (`controls/text_input`) that has focus.
  - Replace the `Button` rows with `ListRow` (`containers/list_row.rs:130`) or `PopupList` rows:
    `.selected(i == cursor)` (`list_row.rs:244`), 28 pt, no "▸" prefix. Selected fill
    `ymir.selected`, radius 6. Put the shortcut in `.trailing(..)` as `Keybind`.
  - Limit the visible list to 10 rows (280 pt plus gaps) and scroll the rest.

### 2.6 Quick switcher

PNG: `zig/quick_switcher-open.png`, `zig/quick_switcher-filtered.png`. Rust scene: `switcher`.

- Rust: the same finder as the palette (`src/pages.rs:425`).
- Zig (`quick_switcher.zig`): width 600 (min 280, margin 24), header padding 22, rows 28 pt;
  each row shows the session title and its project and age in `c.text_muted`.
- Change: in `finder`, take the width from the kind: 600 for `FinderKind::Switcher`, 560 for the
  palette. Use the row style of 2.5 with a second muted label (project, age) at the right.

### 2.7 Files view

PNG: `zig/files_view-01-files.png`, `zig/files_view-02-readme_md.png`,
`zig/files_tree-end.png`, `zig/files_inset-end.png`. Rust scene: `files`.

- Rust: a page with `padding(16)`, `gap(12)` (`src/pages.rs:481-504`); `files_page` at
  `pages.rs:541`.
- Zig (`files_view.zig`): tree rows 26 pt (`TREE_ROW_HEIGHT`), file icon gap 6, indent 8 for
  each level; the file body uses the code fill, line numbers in `line_number` and the active line
  in `line_active_bg`; a 30 pt header with the path breadcrumb.
- Change: tree rows 26 pt, indent 8, icon gap 6. Page padding 8, not 16. Code view gutter in
  `ymir.line_number` / `line_number_active`, current line fill `ymir.line_active_bg`, body fill
  `ymir.code_bg`, text `ty.mono`.

### 2.8 Diff view

PNG: `zig/diff_fold-end.png`, `zig/diff_hbar-end.png`, `zig/diff_toolbar_resize-end.png`,
`zig/themes_diff-02-targino.png`. Rust scene: `diff`.

- Rust: `diff_page` (`src/pages.rs:589`) in the generic page frame.
- Zig (`diff_view.zig`, `diff_body.zig`): file tree indent 8; selection bar 28 pt; comment box
  128 pt; line fills `diff_add` / `diff_remove`; gutter fills and inks as in table 1.2; sign gap
  8; a 2 pt bar at the left of a changed hunk (`DIFF_BAR_WIDTH`).
- Change: set the `DiffView` (`diff/view.rs:273`) colours from the Ymir diff consts; gutter line
  numbers in `ymir.line_number`; page padding 8; toolbar 30 pt with icon buttons (20 pt).

### 2.9 Settings

PNG: `zig/settings_pages-end.png`, `zig/settings_models-end.png`,
`zig/search_settings-end.png`, `zig/settings_keys-01-search_with.png`,
`zig/themes_diff-01-interface_theme.png`, `zig/first_run-01-add_a_provider.png`.
Rust scenes: `settings`, `providers`, `first_run`, `plugins`, `grammars`, `sandbox`.

- Rust: a page in the main pane (`settings_page`, `src/pages.rs:626`; `appearance_section` at
  `:712`), headings in `ty.ui_medium`, padding 16.
- Zig (`settings_window.zig`, `SettingsPages.zig:62-63`): a modal window 960 x 720 (min 480 x 360),
  radius 5 (`inner`), a left rail of page rows and a body with a maximum width; fields 240 wide
  (`FIELD_WIDTH`, `MODEL_WIDTH`); segmented controls for at most 4 choices; page padding 24
  (`xxl`).
- Change:
  - Show Settings as a `Dialog` (`overlays/dialog.rs:171`) `.width(960.0)` and height 720,
    radius `RADIUS_INNER`, over the scrim. Keep the page enum; only the frame changes.
  - Left rail: `Sidebar` rows (`row_height(28.0)`), selected fill `ymir.selected`.
  - Body: padding 24, section headings in `ty.ui_medium` `c.text_strong`, help text in
    `ty.small` `c.text_muted`, fields 240 wide, `SegmentedControl` for 2-4 choices.

### 2.10 Usage page

PNG: `zig/usage-end.png`, `zig/usage_providers-end.png`, `zig/audit_usage_pace-*.png`.
Rust scene: `usage`.

- Rust: `usage_page` in the main pane (`src/pages.rs:930`, `src/admin/usage.rs`).
- Zig (`UsagePage.zig`): a modal of at most 980 x 720; numbers in the `stat` style (11 / 17);
  tables with 12 / 6 cell padding (`metrics.zig:149-150`).
- Change: show it as a `Dialog` `.width(980.0)`, max height 720, the same frame as 2.9. Use
  `Table` (`containers/table/view.rs:675`) with cell padding 12 x 6; numbers in `STAT`, right
  aligned; chart bars in `c.text_accent`.

### 2.11 Git and jj panel

PNG: no Zig capture. Use `odin/git_panel-*.png`, `odin/git_panel_files-*.png`,
`odin/git_panel_tabs-*.png`, `odin/jj_panel_tabs-*.png` (reference map section 9).
Rust scenes: `git`, `git_hunks`, `jj`.

- Rust: `git::panel` replaces the whole main pane (`src/lib.rs:164-165`, `src/git/view.rs`).
- Zig/Odin: the panel is the right pane (540, min 360) beside the timeline, with tabs (Changes,
  Branches, Commits, Stash) as notebook tabs 30 pt high, file rows 26 pt, hunk headers in
  `c.text_muted` mono, line fills from the diff consts, stage buttons as 20 pt icon buttons.
- Change: open the panel as the right pane box (2.1) and keep the timeline. Tabs as in 2.1.
  Rows and diff colours as in 2.7 and 2.8.

## 3. Work split

Merge lane A step A1 first. It is small. Then lanes A, B and C run in parallel. No two lanes
edit the same file.

### Lane A: theme, frame, sidebar, plain rows

Files: `src/theme.rs`, `src/lib.rs`, `src/sidebar.rs`, `src/keys.rs` (only if a toggle key
moves), `src/scenes.rs`.

1. A1: `theme.rs` - the Targino and GitHub Light kits of section 1, the `Ymir` colours, the
   type, the radii and the layout consts. Font families in `spec()` (`lib.rs:479`). Merge this
   step before B and C start.
2. A2: the frame of 2.1 (titlebar, tabs, pane boxes, root fill).
3. A3: the sidebar of 2.2.
4. A4: `main_pane` and `timeline_row` of 2.3 (column, user bubble, agent text, tool rows).

### Lane B: cards, composer, find bar

Files: `src/cards/*.rs`, `src/composer/*.rs`, `src/timeline_find.rs`.

1. B1: the composer card of 2.4 (`composer.rs`, `queue_view.rs`, `attachments.rs`).
2. B2: the mention popup and slash menu of 2.4 (`mention_popup.rs`).
3. B3: the cards of 2.3 (`cards/*.rs`) and the find bar.

### Lane C: pages, overlays, admin, git

Files: `src/pages.rs`, `src/admin/*.rs`, `src/git/view.rs`.

1. C1: palette and switcher of 2.5 and 2.6 (`pages.rs` `finder`).
2. C2: files and diff of 2.7 and 2.8.
3. C3: settings and usage modals of 2.9 and 2.10 (`pages.rs`, `admin/*`).
4. C4: the git panel of 2.11 (`git/view.rs`). The placement as the right pane needs a call in
   `lib.rs`: lane C asks lane A for that one line through mail, or does it after lane A merges.

Rules for all lanes:

- Read colours and sizes only from `theme.rs` (Kit fields, `Ymir`, consts). Do not write hex
  values or point sizes in a view file.
- Do not change `ui/`, `server/` or the wire crates for the look.
- Run `zig build gui_rs_check` (rustfmt and clippy) while you work, and `zig build gui_rs_test`
  once at the end.

## 4. How to verify

1. Build: `zig build gui_rs`. The binary takes `--scene NAME --snap FILE.png` (`build.zig:1128`).
   Write the snaps to `.ymir/local/runs/<run-id>/out/`, not to `gui/captures/`.
2. Snap each scene of your lane. Open the snap and the Zig reference PNG side by side and
   compare the sizes, paddings, colours and fonts of this spec.
3. Pairs (Rust scene -> Zig reference in `gui/captures/ref/zig/` unless noted):

| Scene | Reference PNG |
|---|---|
| `empty` | `start-empty.png` |
| `sessions` | `sidebar_layout_followup-s01.png`, `sidebar-one-session.png`, `fixture_sessions-end.png` |
| `session_menu` | `sidebar_menus-end.png` |
| `subagents` | `sidebar_layout_followup-s03.png` .. `s06.png` |
| `light` | no Zig light capture; check the GitHub Light values of table 1.2 by colour pick |
| `timeline`, `demo` | `gui_turn-end.png`, `vis3_turn-*.png` |
| `streaming` | `working-*.png`, `jump_bottom-end.png` |
| `tools` | `tool_running-*.png`, `codemode_calls-end.png`, `script_card_bash-end.png` |
| `ask` | `ask-end.png`, `ask_rich-end.png` |
| `approval` | `dialogs-end.png`, `human_agent_cards-s01.png` |
| `plan` | `plan_tool_summary-end.png` |
| `timeline_find` | `timeline_find-*.png` |
| `composer` | `gui_compose-end.png` |
| `queue` | `queue_timeline-end.png`, `queue_scroll-end.png` |
| `mentions` | `mention_chips-end.png`, `slash_menu-end.png` |
| `palette` | `palette-open.png` |
| `switcher` | `quick_switcher-open.png`, `quick_switcher-filtered.png` |
| `files` | `files_view-01-files.png`, `files_view-02-readme_md.png`, `files_tree-end.png` |
| `diff` | `diff_fold-end.png`, `diff_hbar-end.png`, `themes_diff-02-targino.png` |
| `settings`, `grammars`, `plugins` | `settings_pages-end.png`, `settings_models-end.png`, `search_settings-end.png` |
| `providers`, `first_run` | `first_run-01-add_a_provider.png` |
| `sandbox` | `sandbox_switch-01-os_sandbox_off_for_this_sess.png` |
| `usage` | `usage-end.png`, `usage_providers-end.png` |
| `git`, `git_hunks`, `jj` | `../odin/git_panel-*.png`, `../odin/git_panel_files-*.png`, `../odin/jj_panel_tabs-*.png` |

4. Check the window size. The Zig references come from the headless runner at its default
   size; snap the Rust scene at the same size, or compare sizes in points, not in pixels.
5. Report for each scene: the pair you compared, the differences that stay, and the reason.
