//! The settings window's model: its sections, the keys each one writes and the values it
//! offers (`ui/app/settings_window.zig`, `ui/app/schema.zig`).

use serde_json::Value;

use crate::types::{OnOff, SandboxLevel, SandboxNet, ThemeId};

/// The sections of the settings page.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Section {
    #[default]
    Providers,
    Models,
    Appearance,
    Keyboard,
    Plugins,
    Grammars,
    Sandbox,
}

impl Section {
    pub const ALL: [Section; 7] = [
        Section::Providers,
        Section::Models,
        Section::Appearance,
        Section::Keyboard,
        Section::Plugins,
        Section::Grammars,
        Section::Sandbox,
    ];

    pub fn label(self) -> &'static str {
        match self {
            Section::Providers => "Providers",
            Section::Models => "Models",
            Section::Appearance => "Appearance",
            Section::Keyboard => "Keyboard",
            Section::Plugins => "Plugins",
            Section::Grammars => "Grammars",
            Section::Sandbox => "Sandbox",
        }
    }

    pub fn id(self) -> &'static str {
        match self {
            Section::Providers => "providers",
            Section::Models => "models",
            Section::Appearance => "appearance",
            Section::Keyboard => "keyboard",
            Section::Plugins => "plugins",
            Section::Grammars => "grammars",
            Section::Sandbox => "sandbox",
        }
    }
}

/// The `sandbox` value when the settings name none (`server/src/settings/table.zig`).
pub const SANDBOX_DEFAULT: OnOff = OnOff::Off;
/// The `sandbox_level` word when the settings name none.
pub const SANDBOX_LEVEL_DEFAULT: SandboxLevel = SandboxLevel::Standard;
/// The `sandbox_net` value when the settings name none.
pub const SANDBOX_NET_DEFAULT: SandboxNet = SandboxNet::Allowlist;
/// The theme a window shows when the settings name none (`themes.zig`, `default_of(.window)`).
pub const THEME_DEFAULT: ThemeId = ThemeId::Targino;

/// Light or dark, as a theme draws.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Tone {
    Dark,
    Light,
}

/// The tone of a preset, as its entry in `ui/ymui/themes.zig` (`PRESETS`, `.tone`) gives it.
pub const fn tone(theme: ThemeId) -> Tone {
    match theme {
        ThemeId::CatppuccinLatte
        | ThemeId::RosePineDawn
        | ThemeId::SolarizedLight
        | ThemeId::GithubLight
        | ThemeId::TokyoNightDay
        | ThemeId::GruvboxLight
        | ThemeId::AuroraLight
        | ThemeId::AyuLight
        | ThemeId::EverforestLight
        | ThemeId::FlexokiLight
        | ThemeId::HybridLight
        | ThemeId::MacosClassicLight
        | ThemeId::MellifluousLight
        | ThemeId::MolokaiLight => Tone::Light,
        _ => Tone::Dark,
    }
}

/// A window lists every preset but `terminal`, which uses a terminal's own colours
/// (`themes.zig`, `listed`).
pub fn window_themes() -> impl Iterator<Item = ThemeId> {
    ThemeId::ALL
        .iter()
        .copied()
        .filter(|&theme| theme != ThemeId::Terminal)
}

/// The value in force of a closed setting: `default` when the settings name none, or a word
/// this client does not know.
pub fn choice<E>(value: Option<&Value>, parse: fn(&str) -> Option<E>, default: E) -> E {
    value
        .and_then(Value::as_str)
        .and_then(parse)
        .unwrap_or(default)
}

/// The app's actions a shortcut runs, with their default chords (`ui/app/app.zig`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Action {
    Palette,
    Switcher,
}

impl Action {
    pub const ALL: [Action; 2] = [Action::Palette, Action::Switcher];

    pub fn label(self) -> &'static str {
        match self {
            Action::Palette => "Command palette",
            Action::Switcher => "Quick switcher",
        }
    }

    pub fn id(self) -> &'static str {
        match self {
            Action::Palette => "palette",
            Action::Switcher => "switcher",
        }
    }

    /// The default shortcut, `mod` being Cmd on macOS and Ctrl elsewhere.
    pub fn default_chord(self) -> &'static str {
        match self {
            Action::Palette => "mod+k",
            Action::Switcher => "mod+p",
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn the_tone_comes_from_the_preset_not_the_name() {
        assert_eq!(tone(ThemeId::CatppuccinLatte), Tone::Light);
        assert_eq!(tone(ThemeId::RosePineDawn), Tone::Light);
        assert_eq!(tone(ThemeId::GithubLight), Tone::Light);
        assert_eq!(tone(ThemeId::CatppuccinMocha), Tone::Dark);
        assert_eq!(tone(THEME_DEFAULT), Tone::Dark);
        assert!(window_themes().all(|theme| theme != ThemeId::Terminal));
        assert_eq!(window_themes().count(), ThemeId::ALL.len() - 1);
    }

    #[test]
    fn an_unset_sandbox_setting_reads_as_its_default() {
        assert_eq!(SandboxLevel::ALL.len(), 8);
        assert_eq!(SandboxNet::ALL.len(), 4);
        assert_eq!(
            choice(None, SandboxLevel::parse, SANDBOX_LEVEL_DEFAULT),
            SandboxLevel::Standard
        );
        assert_eq!(
            choice(None, SandboxNet::parse, SANDBOX_NET_DEFAULT),
            SandboxNet::Allowlist
        );
        let level = json!("floor_secrets");
        assert_eq!(
            choice(Some(&level), SandboxLevel::parse, SANDBOX_LEVEL_DEFAULT),
            SandboxLevel::FloorSecrets
        );
        let unknown = json!("turbo");
        assert_eq!(
            choice(Some(&unknown), SandboxLevel::parse, SANDBOX_LEVEL_DEFAULT),
            SandboxLevel::Standard
        );
        assert_eq!(Section::ALL.map(Section::id).len(), 7);
    }

    #[test]
    fn the_palette_opens_with_mod_k() {
        assert_eq!(Action::Palette.default_chord(), "mod+k");
        assert_eq!(Action::Switcher.default_chord(), "mod+p");
    }
}
