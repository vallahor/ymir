//! Headless tests of the GUI through the app as `main` builds it, read from the accessibility tree.

#![forbid(unsafe_code)]

use rune::memo::MemoVerifyMode;
use rune::{Env, Runtime};
use serde_json::Value;
use ymir_gui::{Appearance, SIZE, State, app, scene_light, scene_sessions};

const DT: f64 = 1.0 / 60.0;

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

fn has_state(node: &Value, state: &str) -> bool {
    node.get("states")
        .and_then(Value::as_array)
        .is_some_and(|states| states.iter().any(|s| s.as_str() == Some(state)))
}

fn runtime(scene: fn(&mut State)) -> Runtime<State> {
    let mut rt = app().headless_runtime(SIZE, Env::new(true, 1.0));
    rt.verify_memos(MemoVerifyMode::STRICT);
    rt.update(|s, _| scene(s));
    rt.frame(0.0);
    rt
}

fn assert_clean(rt: &Runtime<State>) {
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
fn the_empty_window_says_there_are_no_sessions() {
    let rt = runtime(|_| {});
    let tree = rt.accessibility_json();
    let empty = by_key(&tree, "empty").expect("the empty hint");
    assert_eq!(
        empty.get("name").and_then(Value::as_str),
        Some("No sessions")
    );
    assert!(by_key(&tree, "session-s1").is_none());
    assert_clean(&rt);
}

#[test]
fn a_click_on_a_session_selects_it() {
    let mut rt = runtime(scene_sessions);
    let tree = rt.accessibility_json();
    assert!(by_key(&tree, "session-s1").is_some());
    assert!(has_state(
        by_key(&tree, "session-s2").expect("row s2"),
        "selected"
    ));
    assert!(!has_state(
        by_key(&tree, "session-s1").expect("row s1"),
        "selected"
    ));

    rt.click("session-s1");
    rt.frame(DT);
    assert_eq!(rt.state.selected, Some(0));
    let tree = rt.accessibility_json();
    assert!(has_state(
        by_key(&tree, "session-s1").expect("row s1"),
        "selected"
    ));
    let title = by_key(&tree, "session-title").expect("the title of the selected session");
    assert_eq!(
        title.get("name").and_then(Value::as_str),
        Some("Port the GUI to Rune")
    );
    assert_clean(&rt);
}

#[test]
fn the_light_scene_draws_with_the_light_kit() {
    let rt = runtime(scene_light);
    assert_eq!(rt.state.appearance, Appearance::Light);
    assert!(!rt.state.appearance.dark(true));
    assert!(by_key(&rt.accessibility_json(), "session-s3").is_some());
    assert_clean(&rt);
}
