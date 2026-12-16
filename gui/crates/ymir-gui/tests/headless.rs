//! Headless tests of the GUI through the app as the binary builds it, with `FakeHost` as the
//! host, read from the accessibility tree.

#![forbid(unsafe_code)]

use rune::memo::MemoVerifyMode;
use rune::{Env, Key, KeyEvent, Runtime};
use serde_json::{Value, json};
use ymir_gui::{Appearance, SIZE, State, app_with, fixture, scene_light, scene_sessions, theme};
use ymir_wire::fixtures::{event, item};
use ymir_wire::queue::{Action, ActionKind, Source};
use ymir_wire::{Client, EventType, FakeHost, ItemKind, ItemStatus, Method};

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

fn has_state(node: &Value, state: &str) -> bool {
    node.get("states")
        .and_then(Value::as_array)
        .is_some_and(|states| states.iter().any(|s| s.as_str() == Some(state)))
}

fn connected() -> State<FakeHost> {
    let mut host = FakeHost::new(fixture::sessions());
    host.set_items(fixture::SESSION, fixture::finished_turn().items);
    State::new(Client::new(host, Some("/project".into())))
}

fn offline() -> State<FakeHost> {
    State::new(Client::new(FakeHost::new(Vec::new()), None))
}

fn runtime(init: fn() -> State<FakeHost>, scene: fn(&mut State<FakeHost>)) -> Gui {
    let mut rt = app_with(init).headless_runtime(SIZE, Env::new(true, 1.0));
    rt.verify_memos(MemoVerifyMode::STRICT);
    rt.update(|s, _| scene(s));
    rt.frame(0.0);
    rt
}

/// Lets the client take what the fake host queued, then draws a frame.
fn pump(rt: &mut Gui) {
    rt.update(|s, _| {
        s.pump();
    });
    rt.frame(DT);
}

/// Connects, selects `s1`, types `prompt` into the composer and presses Enter.
fn connect_and_send(rt: &mut Gui, prompt: &str) {
    for _ in 0..3 {
        pump(rt);
    }
    rt.click("session-s1");
    rt.frame(DT);
    pump(rt);
    rt.click("composer");
    rt.frame(DT);
    for ch in prompt.chars() {
        rt.key(KeyEvent::from(Key::Text(ch.to_string())));
        rt.frame(DT);
    }
    rt.key(KeyEvent::from(Key::Enter));
    rt.frame(DT);
    pump(rt);
}

fn push(rt: &mut Gui, seq: i64, kind: EventType, data: Value) {
    rt.update(move |s, _| {
        let pushed =
            s.client
                .transport_mut()
                .push_event(&event(Some(seq), fixture::SESSION, kind, data));
        assert!(pushed.is_ok());
    });
    pump(rt);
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
fn the_empty_window_says_there_are_no_sessions() {
    let rt = runtime(offline, |_| {});
    let tree = rt.accessibility_json();
    assert_eq!(name(&tree, "empty").as_deref(), Some("No sessions"));
    assert!(by_key(&tree, "session-s1").is_none());
    assert_clean(&rt);
}

#[test]
fn the_light_scene_draws_with_the_light_kit() {
    let rt = runtime(offline, scene_light);
    assert_eq!(rt.state.appearance, Appearance::Light);
    // The system is dark (`Env::new(true, ..)`); the view still takes the light kit.
    assert!(std::ptr::eq(rt.state.kit(true), theme::kit(false)));
    assert!(!std::ptr::eq(rt.state.kit(true), theme::kit(true)));
    assert!(by_key(&rt.accessibility_json(), "session-s3").is_some());
    assert_clean(&rt);
}

#[test]
fn a_click_on_a_session_selects_it_by_id() {
    let mut rt = runtime(offline, scene_sessions);
    rt.click("session-s3");
    rt.frame(DT);
    assert_eq!(rt.state.client.selected(), Some("s3"));
    let tree = rt.accessibility_json();
    assert!(has_state(
        by_key(&tree, "session-s3").expect("row s3"),
        "selected"
    ));
    assert!(!has_state(
        by_key(&tree, "session-s1").expect("row s1"),
        "selected"
    ));
    assert_eq!(
        name(&tree, "session-title").as_deref(),
        Some("Review the theme")
    );
    assert_clean(&rt);
}

#[test]
fn a_session_streams_a_turn_and_the_composer_starts_and_stops_it() {
    let mut rt = runtime(connected, |_| {});
    connect_and_send(&mut rt, "Add a test");
    let tree = rt.accessibility_json();
    assert_eq!(name(&tree, "connection").as_deref(), Some("Connected"));
    assert!(by_key(&tree, "session-s2").is_some());
    assert!(by_key(&tree, "notice").is_none());
    assert_eq!(
        requests(&rt, Method::ProjectSessions),
        vec![json!({ "root": "/project" })]
    );
    assert_eq!(rt.state.client.selected(), Some(fixture::SESSION));
    assert_eq!(
        requests(&rt, Method::SessionSubscribe),
        vec![json!({ "session": "s1", "snapshot": "full" })]
    );
    assert!(by_key(&tree, "item-u1").is_some());
    assert!(by_key(&tree, "item-a1").is_some());
    assert!(by_key(&tree, "send").is_some());
    assert_eq!(
        requests(&rt, Method::TurnStart),
        vec![json!({
            "session": "s1",
            "input": { "text": "Add a test" },
            "mode": "steer",
            "client_request_id": "ymir-gui-rs-1"
        })]
    );
    assert!(rt.state.composer.text.is_empty());

    let turn = json!({ "id": "t2", "status": "running", "input_item": "u2" });
    push(&mut rt, 11, EventType::TurnStarted, turn);
    let prompt = item(
        "u2",
        "t2",
        ItemKind::UserMessage,
        ItemStatus::Completed,
        "Add a test",
    );
    push(&mut rt, 12, EventType::ItemStarted, json!(prompt));
    let answer = item("a2", "t2", ItemKind::AgentMessage, ItemStatus::Running, "");
    push(&mut rt, 13, EventType::ItemStarted, json!(answer));
    let mut offset = 0;
    for (seq, chunk) in (14..).zip(["Streaming", " answer", " arrives"]) {
        let delta = json!({ "item": "a2", "field": "text", "offset": offset, "text": chunk });
        push(&mut rt, seq, EventType::ItemDelta, delta);
        offset += chunk.len();
    }
    let rows = rt.state.client.timeline().expect("a timeline").rows();
    assert_eq!(
        rows.last().map(|row| row.text.as_str()),
        Some("Streaming answer arrives")
    );
    let tree = rt.accessibility_json();
    let answer = by_key(&tree, "item-a2").expect("the streaming answer");
    assert!(
        answer.to_string().contains("arrives"),
        "answer node: {answer}"
    );
    assert!(by_key(&tree, "send").is_none());
    assert!(by_key(&tree, "stop").is_some());

    rt.click("stop");
    rt.frame(DT);
    assert_eq!(
        requests(&rt, Method::TurnInterrupt),
        vec![json!({ "session": "s1" })]
    );
    push(
        &mut rt,
        17,
        EventType::TurnCompleted,
        json!({ "status": "interrupted" }),
    );
    assert!(by_key(&rt.accessibility_json(), "send").is_some());
    assert_clean(&rt);
}

#[test]
fn a_refused_turn_shows_the_notice_and_keeps_the_composer_text() {
    let mut rt = runtime(connected, |_| {});
    rt.update(|s, _| {
        s.client
            .transport_mut()
            .refuse(Method::TurnStart, "the session is held");
    });
    connect_and_send(&mut rt, "Add a test");
    assert_eq!(requests(&rt, Method::TurnStart).len(), 1);
    let tree = rt.accessibility_json();
    let notice = by_key(&tree, "notice").expect("the notice");
    assert_eq!(notice.get("role").and_then(Value::as_str), Some("alert"));
    assert_eq!(
        name(&tree, "notice").as_deref(),
        Some("turn/start: the session is held")
    );
    assert_eq!(rt.state.composer.text, "Add a test");
    assert_clean(&rt);
}

/// Connects, selects `s1`, and starts a turn the host reports as running.
fn running(rt: &mut Gui) {
    connect_and_send(rt, "Add a test");
    let turn = json!({ "id": "t2", "status": "running", "input_item": "u2" });
    push(rt, 11, EventType::TurnStarted, turn);
    assert!(rt.state.running());
}

/// Types `text` into the focused composer.
fn type_text(rt: &mut Gui, text: &str) {
    for ch in text.chars() {
        rt.key(KeyEvent::from(Key::Text(ch.to_string())));
        rt.frame(DT);
    }
}

fn enter(rt: &mut Gui) {
    rt.key(KeyEvent::from(Key::Enter));
    rt.frame(DT);
    pump(rt);
}

/// The key of the local entry of `text`.
fn local_key(rt: &Gui, text: &str) -> String {
    let queue = rt.state.client.queue();
    let entry = queue.local().iter().find(|e| e.text == text);
    format!("queue-{}", entry.expect("a local entry").key)
}

#[test]
fn typing_while_a_turn_runs_queues_and_send_now_steers() {
    let mut rt = runtime(connected, |_| {});
    running(&mut rt);
    rt.click("composer");
    rt.frame(DT);
    type_text(&mut rt, "Then run the tests");
    enter(&mut rt);
    // Queued locally: nothing goes out while the turn runs.
    assert_eq!(requests(&rt, Method::TurnStart).len(), 1);
    assert!(rt.state.composer.text.is_empty());
    let bubble = local_key(&rt, "Then run the tests");
    let tree = rt.accessibility_json();
    assert_eq!(name(&tree, &bubble).as_deref(), Some("Then run the tests"));
    assert!(by_key(&tree, &format!("{bubble}-send")).is_some());

    rt.click(&format!("{bubble}-send"));
    rt.frame(DT);
    pump(&mut rt);
    let starts = requests(&rt, Method::TurnStart);
    assert_eq!(starts.len(), 2);
    assert_eq!(starts[1]["input"]["text"], "Then run the tests");
    assert_eq!(starts[1]["mode"], "steer");
    assert!(rt.state.client.queue().local().is_empty());
    assert!(by_key(&rt.accessibility_json(), &bubble).is_none());

    // The Steer button sends into the running turn at once.
    rt.click("composer");
    rt.frame(DT);
    type_text(&mut rt, "Use fixtures");
    rt.click("steer");
    rt.frame(DT);
    pump(&mut rt);
    let starts = requests(&rt, Method::TurnStart);
    assert_eq!(starts.len(), 3);
    assert_eq!(starts[2]["mode"], "steer");
    assert!(rt.state.composer.text.is_empty());
    assert_clean(&rt);
}

#[test]
fn remove_and_edit_act_on_the_entry_of_their_key() {
    let mut rt = runtime(connected, |_| {});
    running(&mut rt);
    rt.click("composer");
    rt.frame(DT);
    for text in ["first", "second"] {
        type_text(&mut rt, text);
        enter(&mut rt);
    }
    let first = local_key(&rt, "first");
    let second = local_key(&rt, "second");
    rt.click(&format!("{first}-remove"));
    rt.frame(DT);
    assert!(by_key(&rt.accessibility_json(), &first).is_none());
    assert!(by_key(&rt.accessibility_json(), &second).is_some());

    rt.click(&format!("{second}-edit"));
    rt.frame(DT);
    assert_eq!(rt.state.composer.text, "second");
    assert!(by_key(&rt.accessibility_json(), &format!("{second}-cancel-edit")).is_some());
    rt.click("composer");
    rt.frame(DT);
    rt.update(|s, _| {
        let end = s.composer.text.len();
        s.composer.set_caret(end);
    });
    type_text(&mut rt, " edited");
    enter(&mut rt);
    let queue = rt.state.client.queue();
    assert_eq!(queue.local().len(), 1);
    assert_eq!(queue.local()[0].text, "second edited");
    assert_eq!(local_key(&rt, "second edited"), second);
    assert_eq!(requests(&rt, Method::TurnStart).len(), 1);
    assert_clean(&rt);
}

#[test]
fn a_held_entry_is_not_resent_when_the_turn_ends() {
    let mut rt = runtime(connected, |_| {});
    running(&mut rt);
    rt.click("composer");
    rt.frame(DT);
    for text in ["held", "waiting"] {
        type_text(&mut rt, text);
        enter(&mut rt);
    }
    let held = local_key(&rt, "held");
    let key = rt.state.client.queue().local()[0].key;
    // Send now goes out, and the link loses its reply: the call may have reached the host.
    rt.update(move |s, _| {
        s.act(Action {
            source: Source::Local,
            key,
            kind: ActionKind::Send,
        });
        s.client.queue_mut().lost();
    });
    pump(&mut rt);
    assert_eq!(requests(&rt, Method::TurnStart).len(), 2);
    let tree = rt.accessibility_json();
    assert!(by_key(&tree, "queue-hold").is_some());
    assert!(by_key(&tree, &held).is_none());

    push(
        &mut rt,
        20,
        EventType::TurnCompleted,
        json!({ "status": "completed" }),
    );
    pump(&mut rt);
    // Neither the held text nor the next entry goes while the hold waits.
    assert_eq!(requests(&rt, Method::TurnStart).len(), 2);

    rt.click("queue-hold-release");
    rt.frame(DT);
    assert!(rt.state.client.queue().hold().is_none());
    assert_eq!(rt.state.composer.text, "held");
    assert_clean(&rt);
}

#[test]
fn an_at_sign_opens_the_file_popup_and_a_choice_inserts_the_mention() {
    let mut rt = runtime(
        || {
            let mut state = connected();
            state.client.transport_mut().set_files(fixture::files());
            state
        },
        |_| {},
    );
    for _ in 0..3 {
        pump(&mut rt);
    }
    rt.click("session-s1");
    rt.frame(DT);
    pump(&mut rt);
    rt.click("composer");
    rt.frame(DT);
    type_text(&mut rt, "see @li");
    pump(&mut rt);
    let finds = requests(&rt, Method::FilesFind);
    assert_eq!(finds.last().map(|p| p["query"].clone()), Some(json!("li")));
    let option = format!("{}-option-src/lib.rs", ymir_gui::composer::MENTION_POPUP);
    let tree = rt.accessibility_json();
    assert!(
        by_key(&tree, &option).is_some(),
        "the popup lists src/lib.rs"
    );

    rt.click(&option);
    rt.frame(DT);
    assert_eq!(rt.state.composer.text, "see @src/lib.rs ");
    assert!(by_key(&rt.accessibility_json(), &option).is_none());
    assert_clean(&rt);
}
