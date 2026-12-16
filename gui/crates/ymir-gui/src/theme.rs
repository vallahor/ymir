//! The two kits the GUI draws with: Targino when the window is dark, GitHub Light when it is
//! light. The colours are those of the Zig GUI's presets (`ui/ymui/themes.zig`, `TARGINO` and
//! `GITHUB_LIGHT`); Rune derives the rest of the kit from the three seed colours.

use std::sync::OnceLock;

use rune::Color;
use rune_kit::{Kit, PaletteSeed};

/// The seed and the secondary inks of one preset.
struct Preset {
    seed: PaletteSeed,
    text_muted: Color,
    text_faint: Color,
    border: Color,
}

fn targino() -> Preset {
    Preset {
        seed: PaletteSeed {
            bg: Color::srgb(0x121112),
            fg: Color::srgb(0xa98d92),
            accent: Color::srgb(0x995464),
        },
        text_muted: Color::srgb(0x7e706c),
        text_faint: Color::srgb(0x5d595d),
        border: Color::srgb(0x382536),
    }
}

fn github_light() -> Preset {
    Preset {
        seed: PaletteSeed {
            bg: Color::srgb(0xffffff),
            fg: Color::srgb(0x1f2328),
            accent: Color::srgb(0x0969da),
        },
        text_muted: Color::srgb(0x57606a),
        text_faint: Color::srgb(0x8c959f),
        border: Color::srgb(0xd0d7de),
    }
}

fn build(preset: Preset) -> Kit {
    let mut kit = Kit::from_palette(preset.seed);
    kit.c.text_muted = preset.text_muted;
    kit.c.text_faint = preset.text_faint;
    kit.c.border_base = preset.border;
    kit
}

/// The kit for one appearance, built once.
pub fn kit(dark: bool) -> &'static Kit {
    static DARK: OnceLock<Kit> = OnceLock::new();
    static LIGHT: OnceLock<Kit> = OnceLock::new();
    if dark {
        DARK.get_or_init(|| build(targino()))
    } else {
        LIGHT.get_or_init(|| build(github_light()))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn each_appearance_takes_its_preset() {
        assert_eq!(kit(true).c.text_muted, Color::srgb(0x7e706c));
        assert_eq!(kit(false).c.text_muted, Color::srgb(0x57606a));
        assert_eq!(kit(true).c.border_base, Color::srgb(0x382536));
    }
}
