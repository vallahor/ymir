//! Headless tests of the admin pages (providers, first run, plugins, grammars, settings search,
//! usage prices and limits, sandbox) through the app, with `FakeHost` as the host.

#![forbid(unsafe_code)]

use rune::memo::MemoVerifyMode;
use rune::{Env, Key, KeyEvent, Runtime, TextEdit};
use serde_json::{Value, json};
use ymir_gui::{SIZE, State, app_with, fixture};
use ymir_wire::fixtures::event;
use ymir_wire::types::KeySource;
use ymir_wire::{Client, EventType, FakeHost, Method};

const DT: f64 = 1.0 / 60.0;

type Gui = Runtime<State<FakeHost>>;

fn find_node<'a>(node: &'a Value, pred: &impl Fn(&Value) -> bool) -> Option<&'a Value> {
    if pred(node) {
        return Some(node);
    }
    node.get("children")?
        .as_array()?
        .iter()
        .find_map(|child| find_node(child, pred))
}

fn by_key<'a>(tree: &'a Value, key: &str) -> Option<&'a Value> {
    find_node(tree, &|n| n.get("key").and_then(Value::as_str) == Some(key))
}

fn host() -> FakeHost {
    let mut host = FakeHost::new(fixture::sessions());
    host.set_items(fixture::SESSION, fixture::finished_turn().items);
    host.set_settings(fixture::settings());
    host.set_providers(fixture::providers());
    host.set_plugins(fixture::plugins());
    host.set_usage(fixture::usage());
    host
}

fn pages_host() -> State<FakeHost> {
    State::new(Client::new(host(), Some("/project".into())))
}

fn runtime(init: fn() -> State<FakeHost>) -> Gui {
    let mut rt = app_with(init).headless_runtime(SIZE, Env::new(true, 1.0));
    rt.verify_memos(MemoVerifyMode::STRICT);
    rt.frame(0.0);
    rt
}

fn pump(rt: &mut Gui) {
    rt.update(|s, _| {
        s.pump();
    });
    rt.frame(DT);
}

fn click(rt: &mut Gui, key: &str) {
    rt.click(key);
    rt.frame(DT);
    pump(rt);
}

fn select_s1(rt: &mut Gui) {
    for _ in 0..3 {
        pump(rt);
    }
    click(rt, "session-s1");
}

fn open_section(rt: &mut Gui, section: &str) {
    select_s1(rt);
    click(rt, "t-settings");
    click(rt, &format!("section-{section}"));
}

fn type_text(rt: &mut Gui, text: &str) {
    for ch in text.chars() {
        rt.key(KeyEvent::from(Key::Text(ch.to_string())));
        rt.frame(DT);
    }
}

fn requests(rt: &Gui, method: Method) -> Vec<Value> {
    rt.state
        .client
        .transport()
        .requests(method)
        .into_iter()
        .map(|request| request.params)
        .collect()
}

fn assert_clean(rt: &Gui) {
    assert!(
        rt.duplicate_keys().is_empty(),
        "duplicate keys: {:?}",
        rt.duplicate_keys()
    );
    assert!(
        rt.stale_memo_reuses().is_empty(),
        "stale memos: {:?}",
        rt.stale_memo_reuses()
    );
}

#[test]
fn setting_a_key_sends_it_and_never_shows_it() {
    const KEY: &str = "sk-test-0123456789";
    let mut rt = runtime(pages_host);
    open_section(&mut rt, "providers");
    click(&mut rt, "provider-key-openai");
    let tree = rt.accessibility_json();
    assert!(
        by_key(&tree, "provider-key-input").is_some(),
        "the key form opens"
    );
    click(&mut rt, "provider-key-input");
    type_text(&mut rt, KEY);
    let tree = rt.accessibility_json();
    assert!(
        !tree.to_string().contains(KEY),
        "the typed key shows nowhere"
    );
    click(&mut rt, "provider-key-save");
    let sent = requests(&rt, Method::ProvidersKey);
    assert_eq!(sent.len(), 1);
    assert_eq!(sent[0]["provider"], json!("openai"));
    assert_eq!(sent[0]["key"], json!(KEY));
    assert_eq!(sent[0]["session"], json!("s1"));
    pump(&mut rt);
    let tree = rt.accessibility_json();
    assert!(
        !tree.to_string().contains(KEY),
        "the sent key shows nowhere"
    );
    assert!(
        by_key(&tree, "provider-key-input").is_none(),
        "the form closes"
    );
    assert!(
        by_key(&tree, "provider-unset-openai").is_some(),
        "the key is in the env file"
    );
    assert_clean(&rt);
}

#[test]
fn the_first_run_offers_to_set_up_a_provider() {
    fn none() -> State<FakeHost> {
        let mut host = host();
        let mut providers = fixture::providers();
        for provider in &mut providers.providers {
            provider.key = KeySource::None;
        }
        host.set_providers(providers);
        State::new(Client::new(host, Some("/project".into())))
    }
    let mut rt = runtime(none);
    for _ in 0..4 {
        pump(&mut rt);
    }
    assert_eq!(requests(&rt, Method::ProvidersList).len(), 1);
    let tree = rt.accessibility_json();
    assert!(by_key(&tree, "first-run").is_some(), "the first run shows");
    click(&mut rt, "first-run-setup");
    let tree = rt.accessibility_json();
    assert!(by_key(&tree, "providers-heading").is_some());
    assert!(tree.to_string().contains("Add a provider"));
    assert_clean(&rt);
}

#[test]
fn a_set_provider_shows_no_first_run() {
    let mut rt = runtime(pages_host);
    for _ in 0..4 {
        pump(&mut rt);
    }
    let tree = rt.accessibility_json();
    assert!(by_key(&tree, "first-run").is_none());
    assert_clean(&rt);
}

#[test]
fn a_plugin_toggle_sends_plugin_set() {
    let mut rt = runtime(pages_host);
    open_section(&mut rt, "plugins");
    let tree = rt.accessibility_json();
    assert!(by_key(&tree, "plugin-lint").is_some(), "the lint row");
    rt.click_by_role_in("plugin-lint", "switch", "Enable lint");
    rt.frame(DT);
    pump(&mut rt);
    let sent = requests(&rt, Method::PluginSet);
    assert_eq!(sent.len(), 1);
    assert_eq!(sent[0]["plugin"], json!("lint"));
    assert_eq!(sent[0]["action"], json!("enable"));
    assert_eq!(sent[0]["scope"], json!("project"));
    assert_clean(&rt);
}

#[test]
fn grammars_install_and_follow_the_progress_events() {
    fn grammars() -> State<FakeHost> {
        let mut host = host();
        host.set_reply(
            Method::GrammarsStatus,
            json!({"languages": [
                {"name": "zig", "status": "builtin", "files": 4},
                {"name": "python", "status": "missing", "files": 2},
            ]}),
        );
        host.set_reply(Method::GrammarsInstall, json!({"started": true}));
        State::new(Client::new(host, Some("/project".into())))
    }
    let mut rt = runtime(grammars);
    open_section(&mut rt, "grammars");
    let tree = rt.accessibility_json();
    assert!(by_key(&tree, "grammar-python").is_some());
    click(&mut rt, "grammars-install");
    let sent = requests(&rt, Method::GrammarsInstall);
    assert_eq!(sent.len(), 1);
    assert_eq!(sent[0]["ids"], json!(["python"]));
    let running = json!({"id": "python", "state": "running"});
    rt.update(|s, _| {
        let host = s.client.transport_mut();
        host.push_event(&event(None, "s1", EventType::GrammarProgress, running))
            .unwrap();
    });
    pump(&mut rt);
    assert!(
        by_key(&rt.accessibility_json(), "grammar-python")
            .is_some_and(|n| n.to_string().contains("install running"))
    );
    let done = json!({"installed": ["python"], "failed": []});
    rt.update(|s, _| {
        let host = s.client.transport_mut();
        host.push_event(&event(None, "s1", EventType::GrammarsInstalled, done))
            .unwrap();
    });
    pump(&mut rt);
    let tree = rt.accessibility_json();
    assert!(by_key(&tree, "grammar-python").is_some_and(|n| n.to_string().contains("installed")));
    assert!(by_key(&tree, "grammars-installed").is_some());
    assert_clean(&rt);
}

fn schema() -> Value {
    json!({"settings": [
        {"key": "sandbox_level", "type": "string", "scopes": ["global", "project", "session"]},
        {"key": "sandbox_net", "type": "string", "scopes": ["global", "project"]},
        {"key": "theme", "type": "string", "scopes": ["global"]},
        {"key": "policy_enabled", "type": "boolean", "scopes": ["global", "project", "session"]},
    ]})
}

fn schema_host() -> State<FakeHost> {
    let mut host = host();
    host.set_reply(Method::SettingsSchema, schema());
    State::new(Client::new(host, Some("/project".into())))
}

#[test]
fn settings_search_filters_rows_and_writes_one_layer() {
    let mut rt = runtime(schema_host);
    open_section(&mut rt, "providers");
    assert_eq!(requests(&rt, Method::SettingsSchema).len(), 1);
    click(&mut rt, "settings-search");
    type_text(&mut rt, "sandbox");
    let tree = rt.accessibility_json();
    assert!(by_key(&tree, "setting-sandbox_level").is_some());
    assert!(by_key(&tree, "setting-sandbox_net").is_some());
    assert!(
        by_key(&tree, "setting-theme").is_none(),
        "theme does not match"
    );
    assert!(
        by_key(&tree, "providers").is_none(),
        "the section is hidden"
    );
    type_text(&mut rt, " net");
    let tree = rt.accessibility_json();
    assert!(by_key(&tree, "setting-sandbox_level").is_none());
    assert!(by_key(&tree, "setting-sandbox_net").is_some());
    rt.update(|s, _| s.pages.forms.search = TextEdit::new("policy"));
    rt.frame(DT);
    rt.click_by_role_in("setting-policy_enabled", "switch", "Project Policy enabled");
    rt.frame(DT);
    pump(&mut rt);
    let sent = requests(&rt, Method::SettingsWrite);
    assert_eq!(sent.len(), 1);
    assert_eq!(sent[0]["scope"], json!("project"));
    assert_eq!(sent[0]["key"], json!("policy_enabled"));
    assert_eq!(sent[0]["value"], json!(true));
    assert_clean(&rt);
}

fn usage_host() -> State<FakeHost> {
    let mut host = host();
    host.set_reply(
        Method::Usage,
        json!({"value": {
            "provider": "anthropic",
            "state": "ok",
            "windows": [{"kind": "five_hour", "label": "5h", "used_fraction": 0.4}],
        }}),
    );
    State::new(Client::new(host, Some("/project".into())))
}

#[test]
fn a_price_override_sends_its_params_and_lists_the_price() {
    let mut rt = runtime(usage_host);
    select_s1(&mut rt);
    click(&mut rt, "t-usage");
    pump(&mut rt);
    assert_eq!(requests(&rt, Method::Usage).len(), 1);
    let listed = requests(&rt, Method::UsagePriceOverride);
    assert_eq!(listed.len(), 1);
    assert_eq!(listed[0]["action"], json!("list"));
    let tree = rt.accessibility_json();
    assert!(by_key(&tree, "limit-five_hour").is_some_and(|n| n.to_string().contains("40% used")));
    for (key, text) in [
        ("price-provider", "openai"),
        ("price-model", "gpt-5"),
        ("price-input", "1.25"),
        ("price-output", "10"),
    ] {
        click(&mut rt, key);
        type_text(&mut rt, text);
    }
    click(&mut rt, "price-set");
    pump(&mut rt);
    let sent = requests(&rt, Method::UsagePriceOverride);
    assert_eq!(sent.len(), 3, "list, set, then list again");
    assert_eq!(
        sent[1],
        json!({
            "session": "s1",
            "action": "set",
            "provider": "openai",
            "model": "gpt-5",
            "input": 1.25,
            "output": 10.0,
        })
    );
    assert_eq!(sent[2]["action"], json!("list"));
    assert!(by_key(&rt.accessibility_json(), "price-openai/gpt-5").is_some());
    assert_clean(&rt);
}

fn sandbox_host() -> State<FakeHost> {
    let mut host = host();
    let mut settings = fixture::settings();
    settings.retain(|v| v.key != "sandbox");
    settings.extend(ymir_gui::admin::scenes::sandbox_settings());
    host.set_settings(settings);
    let rows = serde_json::to_value(ymir_gui::admin::scenes::policy_rows()).unwrap();
    host.set_reply(Method::SessionPolicyLog, json!({"events": rows}));
    State::new(Client::new(host, Some("/project".into())))
}

#[test]
fn the_sandbox_policy_toggle_writes_its_own_scope() {
    let mut rt = runtime(sandbox_host);
    open_section(&mut rt, "sandbox");
    let tree = rt.accessibility_json();
    assert!(by_key(&tree, "layer-global").is_some());
    rt.click_by_role_in("layer-session", "switch", "Session Policy");
    rt.frame(DT);
    pump(&mut rt);
    rt.click_by_role_in("layer-project", "switch", "Project OS sandbox");
    rt.frame(DT);
    pump(&mut rt);
    let sent = requests(&rt, Method::SettingsWrite);
    assert_eq!(sent.len(), 2);
    assert_eq!(sent[0]["scope"], json!("session"));
    assert_eq!(sent[0]["key"], json!("policy_enabled"));
    assert_eq!(sent[0]["value"], json!("on"));
    assert_eq!(sent[1]["scope"], json!("project"));
    assert_eq!(sent[1]["key"], json!("sandbox"));
    assert_eq!(sent[1]["value"], json!("on"));
    click(&mut rt, "revoke-secret_grants-GITHUB_TOKEN");
    let sent = requests(&rt, Method::SettingsWrite);
    assert_eq!(sent[2]["scope"], json!("project"));
    assert_eq!(sent[2]["key"], json!("secret_grants"));
    assert_eq!(sent[2]["value"], json!(["NPM_TOKEN"]));
    assert_clean(&rt);
}

#[test]
fn the_policy_log_renders_its_rows() {
    let mut rt = runtime(sandbox_host);
    open_section(&mut rt, "sandbox");
    pump(&mut rt);
    let sent = requests(&rt, Method::SessionPolicyLog);
    assert_eq!(sent.len(), 1);
    assert_eq!(sent[0]["session"], json!("s1"));
    let tree = rt.accessibility_json();
    let first = by_key(&tree, "policy-1").expect("row 1");
    assert!(first.to_string().contains("ask · bash · rm -rf build"));
    assert!(by_key(&tree, "policy-2").is_some_and(|n| n.to_string().contains("sandbox_deny")));
    assert_clean(&rt);
}

#[test]
fn a_host_without_the_policy_log_says_so() {
    let mut rt = runtime(pages_host);
    open_section(&mut rt, "sandbox");
    pump(&mut rt);
    let tree = rt.accessibility_json();
    assert!(by_key(&tree, "policy-log-unsupported").is_some());
    assert_clean(&rt);
}
