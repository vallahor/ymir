//! The scenes of the admin pages: the client holds fixtures and no host is started.

use ymir_wire::Transport;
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

/// No provider has a key: the start view offers to set one up.
pub fn first_run<T: Transport>(s: &mut State<T>) {
    scene_sessions(s);
    let mut providers = fixture::providers();
    for provider in &mut providers.providers {
        provider.key = KeySource::None;
    }
    s.client.panels_mut().providers = Some(providers);
}
