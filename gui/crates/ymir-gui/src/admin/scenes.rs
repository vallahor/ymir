//! The scenes of the admin pages: the client holds fixtures and no host is started.

use serde_json::json;
use ymir_wire::Transport;
use ymir_wire::admin::{GrammarProgressData, GrammarProgressState, GrammarsStatusResult};
use ymir_wire::settings::Section;
use ymir_wire::types::KeySource;

use crate::{State, fixture, scene_sessions, scene_settings};

fn settings_on<T: Transport>(s: &mut State<T>, section: Section) {
    scene_settings(s);
    s.pages.section = section;
}

/// The providers section with the key form of OpenAI open.
pub fn providers<T: Transport>(s: &mut State<T>) {
    settings_on(s, Section::Providers);
    s.pages.forms.key_for = Some("openai".into());
}

/// The plugins section.
pub fn plugins<T: Transport>(s: &mut State<T>) {
    settings_on(s, Section::Plugins);
}

/// The grammars: built in, installed, missing, and one install running.
pub fn grammars<T: Transport>(s: &mut State<T>) {
    settings_on(s, Section::Grammars);
    let admin = s.client.admin_mut();
    admin.grammars = serde_json::from_value::<GrammarsStatusResult>(json!({
        "languages": [
            {"name": "zig", "status": "builtin", "files": 120},
            {"name": "rust", "status": "installed", "files": 40, "version": "0.23.2"},
            {"name": "python", "status": "missing", "files": 3},
            {"name": "toml", "status": "missing", "files": 2},
            {"name": "markdown", "status": "unknown", "files": 9},
        ],
        "files": 174,
    }))
    .ok();
    admin.progress.push(GrammarProgressData {
        id: "python".into(),
        state: GrammarProgressState::Running,
        note: None,
    });
}

/// No provider has a key: the start view offers to set one up.
pub fn first_run<T: Transport>(s: &mut State<T>) {
    scene_sessions(s);
    let mut providers = fixture::providers();
    for provider in &mut providers.providers {
        provider.key = KeySource::None;
    }
    s.client.panels_mut().providers = Some(providers);
}
