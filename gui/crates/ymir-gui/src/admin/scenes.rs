//! The scenes of the admin pages: the client holds fixtures and no host is started.

use serde_json::json;
use ymir_wire::Transport;
use ymir_wire::admin::{
    GrammarProgressData, GrammarProgressState, GrammarsStatusResult, PolicyLogRow,
};
use ymir_wire::settings::Section;
use ymir_wire::types::KeySource;
use ymir_wire::types::SettingValue;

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

/// The values of the sandbox scene: the policy on in the project, the OS sandbox off in the
/// session, and two secret grants of the project.
pub fn sandbox_settings() -> Vec<SettingValue> {
    let value = |v: serde_json::Value| serde_json::from_value::<SettingValue>(v).ok();
    [
        json!({"key": "policy_enabled", "value": "on", "scope": "project", "chain": [
            {"scope": "global", "value": "off"}, {"scope": "project", "value": "on"}]}),
        json!({"key": "sandbox", "value": "off", "scope": "session", "chain": [
            {"scope": "default", "value": "on"}, {"scope": "session", "value": "off"}]}),
        json!({"key": "secret_grants", "value": ["GITHUB_TOKEN", "NPM_TOKEN"],
            "scope": "project", "chain": [
            {"scope": "project", "value": ["GITHUB_TOKEN", "NPM_TOKEN"]}]}),
    ]
    .into_iter()
    .filter_map(value)
    .collect()
}

/// The policy log rows of the sandbox scene.
pub fn policy_rows() -> Vec<PolicyLogRow> {
    serde_json::from_value(json!([
        {"id": 1, "call_id": "c1", "tool": "bash", "action": "rm -rf build",
            "decision": "ask", "rule": "deny_cmds", "layer": "project", "answer": "allow"},
        {"id": 2, "call_id": "c2", "tool": "fetch", "action": "evil.example.com",
            "decision": "sandbox_deny", "layer": "session"},
    ]))
    .unwrap_or_default()
}

/// The sandbox section with layers, grants and a policy log.
pub fn sandbox<T: Transport>(s: &mut State<T>) {
    settings_on(s, Section::Sandbox);
    if let Some(settings) = &mut s.client.panels_mut().settings {
        settings.retain(|v| v.key != "sandbox");
        settings.extend(sandbox_settings());
    }
    s.client.admin_mut().policy_log = Some(policy_rows());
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
