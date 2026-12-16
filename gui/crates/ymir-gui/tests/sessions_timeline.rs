//! Headless tests of the sidebar (session menu, Trash, subagents, Cmd+B) and of find in the
//! timeline, through the app as the binary builds it with `FakeHost` as the host.

#![forbid(unsafe_code)]

use rune::memo::MemoVerifyMode;
use rune::{Env, Key, KeyEvent, Mods, Runtime};
use serde_json::{Value, json};
use ymir_gui::{SIZE, State, app_with, fixture, scenes};
use ymir_wire::{Client, FakeHost, Method};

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

fn name(tree: &Value, key: &str) -> Option<String> {
    by_key(tree, key)?
        .get("name")
        .and_then(Value::as_str)
        .map(str::to_owned)
}

fn host() -> FakeHost {
    let mut host = FakeHost::new(fixture::sessions());
    host.set_items(fixture::SESSION, fixture::finished_turn().items);
    host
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

/// Connects and selects `s1`; the roster's replies land on the pumps after.
fn select_s1(rt: &mut Gui) {
    for _ in 0..3 {
        pump(rt);
    }
    rt.click("session-s1");
    rt.frame(DT);
    for _ in 0..3 {
        pump(rt);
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

fn chord(text: &str) -> KeyEvent {
    KeyEvent {
        key: Key::Text(text.into()),
        mods: Mods {
            cmd: true,
            ..Mods::default()
        },
    }
}

fn type_text(rt: &mut Gui, typed: &str) {
    for ch in typed.chars() {
        rt.key(KeyEvent::from(Key::Text(ch.to_string())));
        rt.frame(DT);
    }
}

fn open_menu_and_pick(rt: &mut Gui, session: &str, action: &str) {
    rt.click(&format!("session-menu-{session}-trigger"));
    rt.frame(DT);
    rt.click(&format!("session-{action}"));
    rt.frame(DT);
}

#[test]
fn rename_sends_session_update_with_the_new_title() {
    let mut rt = runtime(|| {
        let mut host = host();
        host.answer(
            Method::SessionUpdate,
            json!({ "session": { "id": "s1", "title": "Renamed" }, "seq": 1 }),
        );
        State::new(Client::new(host, Some("/project".into())))
    });
    select_s1(&mut rt);
    open_menu_and_pick(&mut rt, "s1", "rename");
    let tree = rt.accessibility_json();
    assert!(by_key(&tree, "rename-title").is_some());
    rt.click("rename-title");
    rt.frame(DT);
    rt.key(chord("a"));
    rt.frame(DT);
    type_text(&mut rt, "Renamed");
    rt.click("rename-save");
    rt.frame(DT);
    pump(&mut rt);
    let asked = requests(&rt, Method::SessionUpdate);
    assert_eq!(asked, vec![json!({ "session": "s1", "title": "Renamed" })]);
    let tree = rt.accessibility_json();
    assert!(by_key(&tree, "rename-title").is_none());
    assert!(name(&tree, "session-s1").is_some_and(|n| n.starts_with("Renamed")));
    assert_clean(&rt);
}

#[test]
fn trash_moves_the_row_to_the_trash_filter() {
    let mut rt = runtime(|| {
        let mut host = host();
        host.answer(
            Method::SessionTrash,
            json!({ "trashed": true, "trash_path": "/trash/s2", "ended": true, "lock": "" }),
        );
        State::new(Client::new(host, Some("/project".into())))
    });
    select_s1(&mut rt);
    open_menu_and_pick(&mut rt, "s2", "trash");
    pump(&mut rt);
    let asked = requests(&rt, Method::SessionTrash);
    assert_eq!(asked, vec![json!({ "session": "s2", "root": "/project" })]);
    let tree = rt.accessibility_json();
    assert!(by_key(&tree, "session-s2").is_none());
    assert!(by_key(&tree, "session-s1").is_some());
    rt.click("filter-trash");
    rt.frame(DT);
    let tree = rt.accessibility_json();
    assert!(by_key(&tree, "trash-s2").is_some());
    assert!(by_key(&tree, "session-s1").is_none());
    assert_clean(&rt);
}

#[test]
fn subagent_cancel_sends_subagents_cancel() {
    let mut rt = runtime(|| {
        let mut host = host();
        host.answer(
            Method::SubagentsList,
            json!({ "subagents": scenes::runs() }),
        );
        host.answer(Method::SubagentsCancel, json!({}));
        State::new(Client::new(host, Some("/project".into())))
    });
    select_s1(&mut rt);
    assert_eq!(
        requests(&rt, Method::SubagentsList),
        vec![json!({ "session": "s1" })]
    );
    let tree = rt.accessibility_json();
    assert!(by_key(&tree, "subagent-w_review").is_some());
    rt.click("subagent-w_scout");
    rt.frame(DT);
    let tree = rt.accessibility_json();
    assert!(by_key(&tree, "subagent-card").is_some());
    assert!(by_key(&tree, "subagent-pause").is_some());
    assert!(
        by_key(&tree, "subagent-discard").is_none(),
        "a running subagent is not discarded"
    );
    rt.click("subagent-cancel");
    rt.frame(DT);
    pump(&mut rt);
    assert_eq!(
        requests(&rt, Method::SubagentsCancel),
        vec![json!({ "session": "w_scout" })]
    );
    assert_clean(&rt);
}

#[test]
fn find_counts_the_matches_and_steps_through_them() {
    let mut rt = runtime(|| State::new(Client::new(host(), Some("/project".into()))));
    select_s1(&mut rt);
    rt.key(chord("f"));
    rt.frame(DT);
    let tree = rt.accessibility_json();
    assert!(by_key(&tree, "find-bar").is_some());
    type_text(&mut rt, "the");
    let rows: Vec<(String, String)> = rt
        .state
        .client
        .timeline()
        .map(|t| {
            t.rows()
                .iter()
                .map(|r| (r.id.clone(), r.text.clone()))
                .collect()
        })
        .unwrap_or_default();
    let expected = ymir_wire::find::hits(
        rows.iter().map(|(id, text)| (id.as_str(), text.as_str())),
        "the",
    )
    .len();
    assert!(expected >= 2, "the fixture turn says `the` more than once");
    let tree = rt.accessibility_json();
    assert_eq!(name(&tree, "find-count"), Some(format!("1 of {expected}")));
    rt.click("find-next");
    rt.frame(DT);
    let tree = rt.accessibility_json();
    assert_eq!(name(&tree, "find-count"), Some(format!("2 of {expected}")));
    rt.click("find-close");
    rt.frame(DT);
    assert!(by_key(&rt.accessibility_json(), "find-bar").is_none());
    assert_clean(&rt);
}

#[test]
fn cmd_b_hides_and_shows_the_sidebar() {
    let mut rt = runtime(|| State::new(Client::new(host(), Some("/project".into()))));
    select_s1(&mut rt);
    assert!(by_key(&rt.accessibility_json(), "sidebar-pane").is_some());
    rt.key(chord("b"));
    rt.frame(DT);
    assert!(by_key(&rt.accessibility_json(), "sidebar-pane").is_none());
    rt.key(chord("b"));
    rt.frame(DT);
    assert!(by_key(&rt.accessibility_json(), "sidebar-pane").is_some());
    assert_clean(&rt);
}
