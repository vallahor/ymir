//! The settings window's model: its sections, the keys each one writes and the values it
//! offers (`ui/app/settings_window.zig`, `ui/app/schema.zig`).

use serde_json::Value;

/// The sections of the settings page.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Section {
    #[default]
    Providers,
    Models,
    Appearance,
    Keyboard,
    Plugins,
    Sandbox,
}

impl Section {
    pub const ALL: [Section; 6] = [
        Section::Providers,
        Section::Models,
        Section::Appearance,
        Section::Keyboard,
        Section::Plugins,
        Section::Sandbox,
    ];

    pub fn label(self) -> &'static str {
        match self {
            Section::Providers => "Providers",
            Section::Models => "Models",
            Section::Appearance => "Appearance",
            Section::Keyboard => "Keyboard",
            Section::Plugins => "Plugins",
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
            Section::Sandbox => "sandbox",
        }
    }
}

/// The setting keys the page writes.
pub const MODEL: &str = "model";
pub const THEME: &str = "theme";
pub const SANDBOX: &str = "sandbox";
pub const SANDBOX_LEVEL: &str = "sandbox_level";
pub const SANDBOX_NET: &str = "sandbox_net";

/// The theme the dark and the light switch positions write.
pub const DARK_THEME: &str = "catppuccin_mocha";
pub const LIGHT_THEME: &str = "github_light";

/// Light or dark, as a theme draws.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Tone {
    Dark,
    Light,
}

/// The tone of the theme `name`: the light themes say so in their name.
pub fn tone(name: &str) -> Tone {
    if name.contains("light") {
        Tone::Light
    } else {
        Tone::Dark
    }
}

pub fn theme_for(tone: Tone) -> &'static str {
    match tone {
        Tone::Dark => DARK_THEME,
        Tone::Light => LIGHT_THEME,
    }
}

/// How tight the sandbox holds.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SandboxLevel {
    Guarded,
    Locked,
}

impl SandboxLevel {
    pub fn as_str(self) -> &'static str {
        match self {
            SandboxLevel::Guarded => "guarded",
            SandboxLevel::Locked => "locked",
        }
    }

    pub fn parse(value: Option<&Value>) -> SandboxLevel {
        match value.and_then(Value::as_str) {
            Some("locked") => SandboxLevel::Locked,
            _ => SandboxLevel::Guarded,
        }
    }
}

/// An on/off setting (`"on"`/`"off"`, or a boolean) is on.
pub fn is_on(value: Option<&Value>) -> bool {
    match value {
        Some(Value::String(s)) => s == "on",
        Some(Value::Bool(b)) => *b,
        _ => false,
    }
}

pub fn on_off(on: bool) -> Value {
    Value::String(if on { "on" } else { "off" }.to_owned())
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
            Action::Palette => "mod+shift+p",
            Action::Switcher => "mod+p",
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn the_theme_switch_maps_tones_to_themes() {
        assert_eq!(tone("github_light"), Tone::Light);
        assert_eq!(tone("catppuccin_mocha"), Tone::Dark);
        assert_eq!(tone(theme_for(Tone::Light)), Tone::Light);
        assert_eq!(tone(theme_for(Tone::Dark)), Tone::Dark);
    }

    #[test]
    fn sandbox_values_read_and_write() {
        assert!(is_on(Some(&json!("on"))));
        assert!(is_on(Some(&json!(true))));
        assert!(!is_on(Some(&json!("off"))));
        assert!(!is_on(None));
        assert_eq!(on_off(true), json!("on"));
        assert_eq!(
            SandboxLevel::parse(Some(&json!("locked"))),
            SandboxLevel::Locked
        );
        assert_eq!(SandboxLevel::parse(None).as_str(), "guarded");
        assert_eq!(Section::ALL.map(Section::id).len(), 6);
        assert_eq!(Action::Palette.default_chord(), "mod+shift+p");
    }
}
