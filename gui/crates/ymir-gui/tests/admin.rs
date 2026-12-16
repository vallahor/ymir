//! Headless tests of the admin pages (providers, first run, plugins, grammars, settings search,
//! usage prices and limits, sandbox) through the app, with `FakeHost` as the host.

#![forbid(unsafe_code)]

use rune::memo::MemoVerifyMode;
use rune::{Env, Key, KeyEvent, Runtime, TextEdit};
use serde_json::{Value, json};
use ymir_gui::{SIZE, State, app_with, fixture};
use ymir_wire::fixtures::event;
use ymir_wire::types::{ErrorKind, KeySource};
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
    click(&mut rt, "session-policy_enabled-on");
    pump(&mut rt);
    click(&mut rt, "project-sandbox-on");
    pump(&mut rt);
    let sent = requests(&rt, Method::SettingsWrite);
    assert_eq!(sent.len(), 2);
    assert_eq!(sent[0]["scope"], json!("session"));
    assert_eq!(sent[0]["key"], json!("policy_enabled"));
    assert_eq!(sent[0]["value"], json!("on"));
    assert_eq!(sent[1]["scope"], json!("project"));
    assert_eq!(sent[1]["key"], json!("sandbox"));
    assert_eq!(sent[1]["value"], json!("on"));
    assert!(notice(&rt).contains("sandbox: on for the project"));
    click(&mut rt, "revoke-secret_grants-GITHUB_TOKEN");
    let sent = requests(&rt, Method::SettingsWrite);
    assert_eq!(sent[2]["scope"], json!("project"));
    assert_eq!(sent[2]["key"], json!("secret_grants"));
    assert_eq!(sent[2]["value"], json!(["NPM_TOKEN"]));
    pump(&mut rt);
    assert_eq!(notice(&rt), "secret_grants: revoked");
    assert_clean(&rt);
}

/// The text of the sandbox notice, empty when none shows.
fn notice(rt: &Gui) -> String {
    by_key(&rt.accessibility_json(), "sandbox-notice").map_or_else(String::new, |n| {
        n.get("label")
            .or_else(|| n.get("name"))
            .or_else(|| n.get("text"))
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_owned()
    })
}

/// A regression: an explicit off of a layer differs from inherit, and a session sandbox off
/// tells that bash runs without the OS boundary once the host acknowledges it.
#[test]
fn a_layer_off_differs_from_inherit_and_a_session_off_is_told() {
    let mut rt = runtime(sandbox_host);
    open_section(&mut rt, "sandbox");
    let tree = rt.accessibility_json();
    let off = by_key(&tree, "session-sandbox-off").expect("the session off segment");
    let inherit = by_key(&tree, "session-sandbox-inherit").expect("the inherit segment");
    assert_ne!(off, inherit);
    assert!(checked(off), "the session sets off: {off}");
    assert!(!checked(inherit), "the session does not inherit: {inherit}");
    assert!(checked(by_key(&tree, "global-sandbox-inherit").unwrap()));
    // Off again sends nothing: the layer is off already.
    click(&mut rt, "session-sandbox-off");
    assert!(requests(&rt, Method::SettingsWrite).is_empty());

    let mut rt = runtime(pages_host);
    open_section(&mut rt, "sandbox");
    click(&mut rt, "session-sandbox-off");
    pump(&mut rt);
    let sent = requests(&rt, Method::SettingsWrite);
    assert_eq!(sent.len(), 1);
    assert_eq!(sent[0]["scope"], json!("session"));
    assert_eq!(sent[0]["value"], json!("off"));
    assert_eq!(notice(&rt), ymir_wire::admin::SANDBOX_CMD_OFF);
    assert_clean(&rt);
}

fn checked(node: &Value) -> bool {
    let text = node.to_string();
    text.contains("\"checked\"") || text.contains("\"selected\"")
}

/// A regression: a revoke the host refuses says nothing of a revoke, and the sandbox notice
/// shows only on its own page.
#[test]
fn a_refused_revoke_is_not_told_and_the_notice_stays_on_its_page() {
    fn refusing() -> State<FakeHost> {
        let mut state = sandbox_host();
        state.client.transport_mut().refuse_as(
            Method::SettingsWrite,
            "read only",
            ErrorKind::Forbidden,
        );
        state
    }
    let mut rt = runtime(refusing);
    open_section(&mut rt, "sandbox");
    click(&mut rt, "revoke-secret_grants-GITHUB_TOKEN");
    pump(&mut rt);
    assert_eq!(requests(&rt, Method::SettingsWrite).len(), 1);
    assert!(!rt.accessibility_json().to_string().contains("revoked"));

    let mut rt = runtime(sandbox_host);
    open_section(&mut rt, "sandbox");
    click(&mut rt, "revoke-secret_grants-GITHUB_TOKEN");
    pump(&mut rt);
    assert_eq!(notice(&rt), "secret_grants: revoked");
    click(&mut rt, "section-providers");
    let tree = rt.accessibility_json();
    assert!(
        !tree.to_string().contains("revoked"),
        "not on the providers page"
    );
    assert!(by_key(&tree, "admin-notice").is_some_and(|n| !n.to_string().contains("alert")));
    assert_clean(&rt);
}

/// A regression: a host with no usage reader answers `x-ymir/usage` as unsupported; the page
/// says the limits are not available, shows no error and does not ask again.
#[test]
fn unsupported_limits_show_not_available() {
    fn no_reader() -> State<FakeHost> {
        let mut state = pages_host();
        state.client.transport_mut().refuse_as(
            Method::Usage,
            "no account usage reader",
            ErrorKind::Unsupported,
        );
        state
    }
    let mut rt = runtime(no_reader);
    select_s1(&mut rt);
    click(&mut rt, "t-usage");
    pump(&mut rt);
    let tree = rt.accessibility_json();
    assert!(by_key(&tree, "usage-limits-unavailable").is_some());
    assert!(by_key(&tree, "usage-limits-loading").is_none());
    assert_eq!(rt.state.client.error(), None);
    click(&mut rt, "window-7d");
    pump(&mut rt);
    assert_eq!(requests(&rt, Method::Usage).len(), 1, "asked once");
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

/// A regression: a custom provider form that fails its check sends nothing and keeps the
/// typed key in its masked field only; a checked form sends the key and resets on the ack.
#[test]
fn a_custom_provider_reads_its_key_only_when_the_form_is_sent() {
    const KEY: &str = "sk-custom-0123456789";
    fn custom_host() -> State<FakeHost> {
        let mut state = pages_host();
        state.client.transport_mut().set_reply(
            Method::ProvidersCustom,
            json!({"providers": [], "custom": [], "signin": {}, "claude": {}, "message": ""}),
        );
        state
    }
    let mut rt = runtime(custom_host);
    open_section(&mut rt, "providers");
    click(&mut rt, "custom-open");
    click(&mut rt, "custom-name");
    type_text(&mut rt, "local");
    click(&mut rt, "custom-url");
    type_text(&mut rt, "ftp://bad");
    click(&mut rt, "custom-key");
    type_text(&mut rt, KEY);
    click(&mut rt, "custom-save");
    pump(&mut rt);
    assert!(requests(&rt, Method::ProvidersCustom).is_empty());
    let tree = rt.accessibility_json();
    assert!(
        !tree.to_string().contains(KEY),
        "the typed key shows nowhere"
    );
    assert!(
        rt.state
            .pages
            .forms
            .custom_key
            .expose_secret(|key| key == KEY),
        "the key stays in its field"
    );
    click(&mut rt, "custom-url");
    rt.state.pages.forms.custom_url = rune::TextEdit::new("http://localhost:8080/v1");
    click(&mut rt, "custom-save");
    let sent = requests(&rt, Method::ProvidersCustom);
    assert_eq!(sent.len(), 1);
    assert_eq!(sent[0]["key"], json!(KEY));
    pump(&mut rt);
    let tree = rt.accessibility_json();
    assert!(
        by_key(&tree, "custom-open").is_some(),
        "the form resets on the ack"
    );
    assert!(!tree.to_string().contains(KEY));
    assert_clean(&rt);
}

/// A regression: a key write the host does not serve shows its error on the providers page
/// and keeps the form open; a refused price write shows on the usage page.
#[test]
fn a_refused_write_keeps_its_form_and_tells_why() {
    fn refusing() -> State<FakeHost> {
        let mut state = pages_host();
        let host = state.client.transport_mut();
        host.refuse_as(Method::ProvidersKey, "no env file", ErrorKind::Unsupported);
        host.refuse_as(
            Method::UsagePriceOverride,
            "no price table",
            ErrorKind::MethodNotFound,
        );
        state
    }
    let mut rt = runtime(refusing);
    open_section(&mut rt, "providers");
    click(&mut rt, "provider-key-openai");
    click(&mut rt, "provider-key-input");
    type_text(&mut rt, "sk-test-0123456789");
    click(&mut rt, "provider-key-save");
    pump(&mut rt);
    assert_eq!(requests(&rt, Method::ProvidersKey).len(), 1);
    let tree = rt.accessibility_json();
    assert!(
        by_key(&tree, "provider-key-input").is_some(),
        "the form stays open"
    );
    assert!(tree.to_string().contains("no env file"));
    assert!(!tree.to_string().contains("sk-test-0123456789"));

    let mut rt = runtime(refusing);
    select_s1(&mut rt);
    click(&mut rt, "t-usage");
    pump(&mut rt);
    for (key, text) in [
        ("price-provider", "openai"),
        ("price-model", "gpt-5"),
        ("price-input", "1"),
        ("price-output", "2"),
    ] {
        click(&mut rt, key);
        type_text(&mut rt, text);
    }
    click(&mut rt, "price-set");
    pump(&mut rt);
    assert!(
        by_key(&rt.accessibility_json(), "price-notice")
            .is_some_and(|n| n.to_string().contains("no price table"))
    );
    assert_clean(&rt);
}
