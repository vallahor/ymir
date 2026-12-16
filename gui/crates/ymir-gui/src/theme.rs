//! The Ymir theme as Kit values: Targino when the window is dark, GitHub Light when it is light.
//! The colours are those the Zig GUI draws (`ui/ymui/themes.zig`, `TARGINO` and `fn github` over
//! `GITHUB_LIGHT`, with the mixes of `semantic_colors` and `theme`); the type, the spacing, the
//! radii and the layout sizes are those of `ui/gui/font.zig`, `ui/ymui/metrics.zig`,
//! `ui/app/frame_layout.zig` and `ui/ymui/kit/Tab.zig` (see `gui/docs/style-spec.md`, section 1).
//! Views read colours and sizes only from here: the Kit fields, [`Ymir`] and the consts.

use std::sync::OnceLock;

use rune::{Color, Family, TextStyle};
use rune_kit::{Kit, PaletteSeed, Radius, Type};

/// The Kit colours of one preset, as `0xRRGGBB` (the scrim as `0xRRGGBBAA`).
struct Preset {
    /// The window floor outside the panes (title bar).
    page: u32,
    background: u32,
    surface: u32,
    raised: u32,
    border: u32,
    border_focus: u32,
    focus: u32,
    text: u32,
    strong: u32,
    muted: u32,
    faint: u32,
    accent: u32,
    hover: u32,
    selection: u32,
    danger: u32,
    success: u32,
    warning: u32,
    scrim: u32,
}

const TARGINO: Preset = Preset {
    page: 0x191319,
    background: 0x121112,
    surface: 0x121112,
    raised: 0x191319,
    border: 0x382536,
    border_focus: 0x715569,
    focus: 0xa98d92,
    text: 0xa98d92,
    strong: 0xc2adb0,
    muted: 0x7e706c,
    faint: 0x5d595d,
    accent: 0x995464,
    hover: 0x20151f,
    selection: 0x291c28,
    danger: 0xd98592,
    success: 0x82af5f,
    warning: 0xaf7c55,
    scrim: 0x121112a0,
};

const GITHUB_LIGHT: Preset = Preset {
    // mix(surface, text, 4): the `code` colour, the title fill of the GitHub rule.
    page: 0xedeff2,
    background: 0xffffff,
    surface: 0xf6f8fa,
    raised: 0xf6f8fa,
    border: 0xd0d7de,
    // mix(border, text, 15).
    border_focus: 0xb5bcc3,
    focus: 0x0969da,
    text: 0x1f2328,
    strong: 0x1f2328,
    muted: 0x57606a,
    faint: 0x8c959f,
    accent: 0x0969da,
    // mix(#ffffff, #0a3069, 10).
    hover: 0xe7eaf0,
    // mix(canvas, accent, 15).
    selection: 0xdae9f9,
    danger: 0xd1242f,
    success: 0x1a7f37,
    warning: 0x9a6700,
    scrim: 0x1f232880,
};

/// The Ymir colours of Targino that the Kit palette has no field for, as `0xRRGGBB`.
pub mod dark {
    /// The user message fill (the title fill).
    pub const BUBBLE: u32 = 0x191319;
    /// The composer card fill.
    pub const INPUT: u32 = 0x121112;
    pub const CODE_BG: u32 = 0x121112;
    pub const TAB_ACTIVE: u32 = 0x121112;
    pub const TAB_HOVER: u32 = 0x171516;
    /// Tool names.
    pub const TOOL: u32 = 0xc58d5d;
    pub const SESSION_CURRENT: u32 = 0xd16d8a;
    /// The selected row.
    pub const SELECTED: u32 = 0x291c28;
    pub const TEXT_SELECTION: u32 = 0x2d1524;
    /// The body of a failed tool output: 40 % danger over muted.
    pub const DANGER_TEXT: u32 = 0xa2787b;
    pub const DIFF_ADD_BG: u32 = 0x14221d;
    pub const DIFF_REMOVE_BG: u32 = 0x2e151b;
    pub const DIFF_ADD_GUTTER: u32 = 0x213f1c;
    pub const DIFF_REMOVE_GUTTER: u32 = 0x502533;
    pub const DIFF_ADD_INK: u32 = 0x1a563f;
    pub const DIFF_REMOVE_INK: u32 = 0x9d2640;
    pub const LINE_NUMBER: u32 = 0x493441;
    pub const LINE_NUMBER_ACTIVE: u32 = 0xa1495c;
    pub const LINE_ACTIVE_BG: u32 = 0x291c28;
    pub const SPLITTER: u32 = 0x3c3436;
}

/// The Ymir colours of GitHub Light that the Kit palette has no field for, as `0xRRGGBB`.
pub mod light {
    /// The user message fill (the title fill, mix(surface, text, 4)).
    pub const BUBBLE: u32 = 0xedeff2;
    pub const INPUT: u32 = 0xf6f8fa;
    pub const CODE_BG: u32 = 0xedeff2;
    pub const TAB_ACTIVE: u32 = 0xf6f8fa;
    /// mix(surface, text, 3).
    pub const TAB_HOVER: u32 = 0xf0f2f4;
    pub const TOOL: u32 = 0x0550ae;
    /// GitHub Light has no own ink for the current session: the accent.
    pub const SESSION_CURRENT: u32 = 0x0969da;
    pub const SELECTED: u32 = 0xdae9f9;
    /// mix(canvas, accent, 50).
    pub const TEXT_SELECTION: u32 = 0x84b4ed;
    /// mix(muted, danger, 40).
    pub const DANGER_TEXT: u32 = 0x884852;
    /// The mixed diff fills of `theme`: 10 % success or danger over the surface.
    pub const DIFF_ADD_BG: u32 = 0xe0ece7;
    pub const DIFF_REMOVE_BG: u32 = 0xf2e3e6;
    /// The preset has no gutter colour: the gutter takes the line fill.
    pub const DIFF_ADD_GUTTER: u32 = DIFF_ADD_BG;
    pub const DIFF_REMOVE_GUTTER: u32 = DIFF_REMOVE_BG;
    /// The preset has no diff ink: success and danger.
    pub const DIFF_ADD_INK: u32 = 0x1a7f37;
    pub const DIFF_REMOVE_INK: u32 = 0xd1242f;
    pub const LINE_NUMBER: u32 = 0x57606a;
    pub const LINE_NUMBER_ACTIVE: u32 = 0x0969da;
    pub const LINE_ACTIVE_BG: u32 = 0xdae9f9;
    /// mix(surface, text, 28).
    pub const SPLITTER: u32 = 0xbabcbf;
}

/// Ymir colours that the Kit palette has no field for.
#[derive(Clone, Copy, Debug)]
pub struct Ymir {
    pub bubble: Color,
    pub input: Color,
    pub code_bg: Color,
    pub tab_active: Color,
    pub tab_hover: Color,
    pub tool: Color,
    pub session_current: Color,
    pub selected: Color,
    pub text_selection: Color,
    pub danger_text: Color,
    pub diff_add_bg: Color,
    pub diff_remove_bg: Color,
    pub diff_add_gutter: Color,
    pub diff_remove_gutter: Color,
    pub diff_add_ink: Color,
    pub diff_remove_ink: Color,
    pub line_number: Color,
    pub line_number_active: Color,
    pub line_active_bg: Color,
    pub splitter: Color,
}

macro_rules! ymir_from {
    ($m:ident) => {
        Ymir {
            bubble: Color::srgb($m::BUBBLE),
            input: Color::srgb($m::INPUT),
            code_bg: Color::srgb($m::CODE_BG),
            tab_active: Color::srgb($m::TAB_ACTIVE),
            tab_hover: Color::srgb($m::TAB_HOVER),
            tool: Color::srgb($m::TOOL),
            session_current: Color::srgb($m::SESSION_CURRENT),
            selected: Color::srgb($m::SELECTED),
            text_selection: Color::srgb($m::TEXT_SELECTION),
            danger_text: Color::srgb($m::DANGER_TEXT),
            diff_add_bg: Color::srgb($m::DIFF_ADD_BG),
            diff_remove_bg: Color::srgb($m::DIFF_REMOVE_BG),
            diff_add_gutter: Color::srgb($m::DIFF_ADD_GUTTER),
            diff_remove_gutter: Color::srgb($m::DIFF_REMOVE_GUTTER),
            diff_add_ink: Color::srgb($m::DIFF_ADD_INK),
            diff_remove_ink: Color::srgb($m::DIFF_REMOVE_INK),
            line_number: Color::srgb($m::LINE_NUMBER),
            line_number_active: Color::srgb($m::LINE_NUMBER_ACTIVE),
            line_active_bg: Color::srgb($m::LINE_ACTIVE_BG),
            splitter: Color::srgb($m::SPLITTER),
        }
    };
}

/// The Ymir colours for one appearance, built once.
pub fn ymir(dark: bool) -> &'static Ymir {
    static DARK: OnceLock<Ymir> = OnceLock::new();
    static LIGHT: OnceLock<Ymir> = OnceLock::new();
    if dark {
        DARK.get_or_init(|| ymir_from!(dark))
    } else {
        LIGHT.get_or_init(|| ymir_from!(light))
    }
}

// Type (`ui/gui/font.zig:46-55`, `ui/ymui/metrics.zig:87-94`, 182). The Kit roles are in
// `ymir_type`; these have no Kit field.

/// Stat figures: 11 / 17.
pub const STAT: TextStyle = TextStyle::new(11.0, 400.0).lh(17.0);
/// Bold UI text: 14 / 20, semibold (`font.zig:51-54` loads `NSFontWeightSemibold`).
pub const BOLD: TextStyle = TextStyle::new(14.0, 600.0).lh(20.0);
/// Markdown headings, semibold as `BOLD`.
pub const H1: TextStyle = TextStyle::new(20.0, 600.0).lh(31.0);
pub const H2: TextStyle = TextStyle::new(18.0, 600.0).lh(27.5);
pub const H3: TextStyle = TextStyle::new(16.0, 600.0).lh(24.0);
/// Code blocks: the mono face on a 19.5 pitch (`metrics.zig:147`).
pub const CODE_BLOCK: TextStyle = TextStyle::new(13.0, 400.0)
    .family(Family::SystemMono)
    .lh(19.5);

fn ymir_type() -> Type {
    let ui = TextStyle::new(14.0, 400.0).lh(20.0);
    Type {
        ui,
        ui_medium: TextStyle {
            weight: 500.0,
            ..ui
        },
        ui_compact: ui.lh(18.0),
        small: TextStyle::new(12.0, 400.0).lh(16.0),
        small_medium: TextStyle::new(12.0, 500.0).lh(16.0),
        body: TextStyle::new(14.0, 400.0).lh(22.0),
        body_medium: TextStyle::new(14.0, 500.0).lh(22.0),
        text_small: TextStyle::new(13.0, 400.0).lh(19.5),
        text_small_medium: TextStyle::new(13.0, 500.0).lh(19.5),
        text_xsmall: TextStyle::new(12.0, 400.0).lh(18.0),
        text_xsmall_medium: TextStyle::new(12.0, 500.0).lh(18.0),
        mono: TextStyle::new(13.0, 400.0)
            .family(Family::SystemMono)
            .lh(20.0),
    }
}

/// Spacing in points at UI scale 1 (`metrics.zig:12-40`, 279-281).
pub mod space {
    pub const XS: f32 = 2.0;
    pub const SM: f32 = 4.0;
    pub const MD: f32 = 8.0;
    pub const LG: f32 = 12.0;
    pub const XL: f32 = 16.0;
    /// Page and dialog padding.
    pub const XXL: f32 = 24.0;
    pub const XXXL: f32 = 32.0;
    pub const TAB_GAP: f32 = 3.0;
    pub const TOOLBAR_PAD: f32 = 6.0;
    pub const ROW_GAP: f32 = 10.0;
    pub const PICKER_LEAD: f32 = 7.0;
    pub const PICKER_TAIL: f32 = 5.0;
    pub const LABEL_OVERHANG: f32 = 1.0;
    pub const FILE_ICON_GAP: f32 = 6.0;
    pub const TEXT_PAD: f32 = 6.0;
    pub const LABEL_GAP: f32 = 9.0;
    pub const COMPACT_HEIGHT: f32 = 18.0;
    pub const SECTION_PAD: f32 = 24.0;
    pub const FIELD_SIDE_PAD: f32 = 6.0;
    pub const MENU_ROW_GAP: f32 = 2.0;
    pub const MENU_HOVER_INSET: f32 = 4.0;
}

/// Control heights (`metrics.zig:342-353`) and the icon button side (`icon_button.zig:34`).
pub mod control {
    pub const COMPACT: f32 = 18.0;
    pub const DEFAULT: f32 = 22.0;
    pub const MEDIUM: f32 = 28.0;
    pub const LARGE: f32 = 32.0;
    pub const ICON_BUTTON: f32 = 20.0;
}

/// Chat spacing (`metrics.zig:164-182`).
pub mod chat {
    pub const MESSAGE: f32 = 8.0;
    pub const FOOTER: f32 = 14.0;
    pub const REPLY: f32 = 4.0;
    pub const RUN: f32 = 8.0;
    pub const TOOL_ROW: f32 = 2.0;
    pub const QUEUE: f32 = 12.0;
    pub const SUBAGENT_ROW: f32 = 24.0;
    pub const BUBBLE_INNER: f32 = 8.0;
    pub const OWN_NEIGHBOR: f32 = 4.0;
    pub const BLOCK: f32 = 10.0;
    pub const HEADING_LEAD: f32 = 6.0;
    pub const ITEM: f32 = 4.0;
    /// The chat body line (`ChatSpacing.body_line`).
    pub const BODY_LINE: f32 = 21.5;
}

/// Border widths (`metrics.zig:291-296`); the hairline is one device pixel (`rune::hairline`).
pub const BORDER_THIN: f32 = 1.0;
pub const BORDER_FOCUS: f32 = 2.0;

/// The Kit radius stops (`metrics.zig:297-308`): checkbox, chip and field, round, card, bubble.
pub const RADIUS: Radius = Radius {
    xs: 3.0,
    sm: 4.0,
    md: 6.0,
    lg: 8.0,
    xl: 10.0,
};
/// The settings modal and small boxes.
pub const RADIUS_INNER: f32 = 5.0;
pub const RADIUS_GROUP: f32 = 7.0;
/// The composer card and toggle pills.
pub const RADIUS_PILL: f32 = 16.0;

// Layout sizes (`frame_layout.zig:66-84`, `timeline_view.zig` `column_width`).

/// The title strip.
pub const TITLE_H: f32 = 30.0;
/// The gap between panes (`space::XS`).
pub const PANE_GAP: f32 = 2.0;
pub const SIDEBAR_W: f32 = 256.0;
pub const SIDEBAR_MIN_W: f32 = 208.0;
pub const CENTER_MIN_W: f32 = 640.0;
pub const RIGHT_W: f32 = 540.0;
pub const RIGHT_MIN_W: f32 = 360.0;
pub const TITLE_PAD_LEFT: f32 = 8.0;
pub const TITLE_PAD_RIGHT: f32 = 3.0;
/// The breadcrumb chip.
pub const CHIP_H: f32 = 24.0;
pub const CRUMB_MAX_W: f32 = 320.0;
pub const CRUMB_SEPARATOR: f32 = 12.0;
/// The timeline reading column.
pub const COLUMN_W: f32 = 736.0;

/// A tab of the strip (`ui/ymui/kit/Tab.zig:50-57`).
pub mod tab {
    pub const HEIGHT: f32 = 30.0;
    pub const PAD: f32 = 10.0;
    pub const GAP: f32 = 7.0;
    pub const CLOSE: f32 = 14.0;
    pub const HOVER_TOP: f32 = 2.0;
    pub const HOVER_HEIGHT: f32 = 25.0;
}

/// The derived kit of the preset's seed, with the Zig values written over the derived fields.
fn build(p: &Preset) -> Kit {
    let rgb = Color::srgb;
    let mut k = Kit::from_palette(PaletteSeed {
        bg: rgb(p.background),
        fg: rgb(p.text),
        accent: rgb(p.accent),
    });
    let c = &mut k.c;
    c.page = rgb(p.page);
    c.bg_base = rgb(p.background);
    c.surface_base = rgb(p.surface);
    c.layer_01 = rgb(p.surface);
    c.surface_raised = rgb(p.raised);
    c.layer_02 = rgb(p.raised);
    c.border_base = rgb(p.border);
    c.border_muted = rgb(p.border);
    c.border_strong = rgb(p.border_focus);
    c.border_focus = rgb(p.focus);
    c.text_base = rgb(p.text);
    c.text_strong = rgb(p.strong);
    c.text_muted = rgb(p.muted);
    c.icon_muted = rgb(p.muted);
    c.text_faint = rgb(p.faint);
    c.icon_faint = rgb(p.faint);
    c.text_accent = rgb(p.accent);
    c.icon_accent = rgb(p.accent);
    c.bg_accent = rgb(p.accent);
    c.hover = rgb(p.hover);
    c.surface_hover = rgb(p.hover);
    c.pressed = rgb(p.selection);
    c.scrim = Color::srgba(p.scrim);
    c.danger.fg = rgb(p.danger);
    c.danger.icon = rgb(p.danger);
    c.success.fg = rgb(p.success);
    c.success.icon = rgb(p.success);
    c.warning.fg = rgb(p.warning);
    c.warning.icon = rgb(p.warning);
    k.ty = ymir_type();
    k.radius = RADIUS;
    k
}

/// The kit for one appearance, built once.
pub fn kit(dark: bool) -> &'static Kit {
    static DARK: OnceLock<Kit> = OnceLock::new();
    static LIGHT: OnceLock<Kit> = OnceLock::new();
    if dark {
        DARK.get_or_init(|| build(&TARGINO))
    } else {
        LIGHT.get_or_init(|| build(&GITHUB_LIGHT))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn each_appearance_takes_its_preset() {
        let (d, l) = (kit(true), kit(false));
        assert_eq!(d.c.text_muted, Color::srgb(0x7e706c));
        assert_eq!(l.c.text_muted, Color::srgb(0x57606a));
        assert_eq!(d.c.border_base, Color::srgb(0x382536));
        assert_eq!(d.c.page, Color::srgb(0x191319));
        assert_eq!(d.c.bg_base, Color::srgb(0x121112));
        assert_eq!(l.c.page, Color::srgb(0xedeff2));
        assert_eq!(l.c.border_focus, Color::srgb(0x0969da));
        assert_eq!(d.ty.ui.size, 14.0);
        assert_eq!(d.ty.mono.family, Family::SystemMono);
        assert_eq!(l.radius, RADIUS);
        assert_eq!(ymir(true).bubble, Color::srgb(0x191319));
        assert_eq!(ymir(false).danger_text, Color::srgb(0x884852));
    }
}
