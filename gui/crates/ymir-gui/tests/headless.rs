//! Headless tests of the GUI through the app as the binary builds it, with `FakeHost` as the
//! host, read from the accessibility tree.

#![forbid(unsafe_code)]

use rune::memo::MemoVerifyMode;
use rune::{Env, Key, KeyEvent, Runtime};
use serde_json::{Value, json};
use ymir_gui::{
    Appearance, SIZE, State, app_with, cards, fixture, scene_light, scene_sessions, theme,
};
use ymir_wire::fixtures::{event, item, tool_call};
use ymir_wire::{
    ApprovalDecision, Client, EventType, FakeHost, ItemKind, ItemStatus, Method, RequestKind,
};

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
        vec![json!({ "session": "s1", "input": { "text": "Add a test" } })]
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

/// Connects and selects `s1`, whose snapshot is the finished turn.
fn connect_and_select(rt: &mut Gui) {
    for _ in 0..3 {
        pump(rt);
    }
    rt.click("session-s1");
    rt.frame(DT);
    pump(rt);
}

/// Queues `request` as a `request/approval` or `request/dialog` and lets the client take it.
fn push_request(rt: &mut Gui, request: ymir_wire::types::Request) {
    rt.update(move |s, _| s.client.transport_mut().push_request(&request));
    pump(rt);
}

#[test]
fn a_tool_call_streams_running_then_ok_and_expands_on_click() {
    let mut rt = runtime(connected, |_| {});
    connect_and_select(&mut rt);
    let args = json!({ "command": "cargo test" });
    let running = tool_call(
        "c9",
        "t1",
        ItemStatus::Running,
        "bash",
        args.clone(),
        "",
        Value::Null,
    );
    push(&mut rt, 11, EventType::ItemStarted, json!(running));
    let tree = rt.accessibility_json();
    assert_eq!(
        name(&tree, "tool-c9-trigger").as_deref(),
        Some("bash: running")
    );
    assert!(by_key(&tree, "tool-c9-content").is_none());
    let delta = json!({ "item": "c9", "field": "output", "offset": 0, "text": "12 passed" });
    push(&mut rt, 12, EventType::ItemDelta, delta);
    let ok = tool_call(
        "c9",
        "t1",
        ItemStatus::Completed,
        "bash",
        args,
        "12 passed",
        Value::Null,
    );
    push(&mut rt, 13, EventType::ItemCompleted, json!(ok));
    assert_eq!(
        name(&rt.accessibility_json(), "tool-c9-trigger").as_deref(),
        Some("bash: ok")
    );

    rt.click("tool-c9-trigger");
    rt.frame(DT);
    assert!(rt.state.cards.expanded("c9"));
    let tree = rt.accessibility_json();
    let trigger = by_key(&tree, "tool-c9-trigger").expect("the trigger");
    assert!(has_state(trigger, "expanded"), "trigger: {trigger}");
    let content = by_key(&tree, "tool-c9-content").expect("the open card");
    assert!(
        content.to_string().contains("12 passed"),
        "content: {content}"
    );
    assert!(
        content.to_string().contains("cargo test"),
        "content: {content}"
    );
    assert_clean(&rt);
}

#[test]
fn a_click_on_approve_or_deny_sends_the_reply() {
    let mut rt = runtime(connected, |_| {});
    connect_and_select(&mut rt);
    push_request(&mut rt, fixture::approval());
    let mut second = fixture::approval();
    second.request = "q9".into();
    push_request(&mut rt, second);
    let tree = rt.accessibility_json();
    assert!(by_key(&tree, "approve-q1").is_some());
    assert!(by_key(&tree, "deny-q9").is_some());

    rt.click("approve-q1");
    rt.frame(DT);
    rt.click("deny-q9");
    rt.frame(DT);
    pump(&mut rt);
    assert_eq!(
        requests(&rt, Method::RequestRespond),
        vec![
            json!({ "session": "s1", "request": "q1", "decision": "once" }),
            json!({ "session": "s1", "request": "q9", "decision": "deny" }),
        ]
    );
    let tree = rt.accessibility_json();
    assert!(by_key(&tree, "approve-q1").is_none());
    let answered = by_key(&tree, "item-q9").expect("the answered card");
    assert!(
        answered.to_string().contains("Answered: deny"),
        "card: {answered}"
    );
    assert!(by_key(&tree, "notice").is_none());
    assert_clean(&rt);
}

#[test]
fn an_ask_answer_sends_the_reply() {
    let mut rt = runtime(connected, |_| {});
    connect_and_select(&mut rt);
    for request in fixture::asks() {
        push_request(&mut rt, request);
    }
    rt.click("option-q2-1");
    rt.frame(DT);
    rt.click("answer-q3");
    rt.frame(DT);
    for ch in "-x".chars() {
        rt.key(KeyEvent::from(Key::Text(ch.to_string())));
        rt.frame(DT);
    }
    rt.click("send-q3");
    rt.frame(DT);
    pump(&mut rt);
    assert_eq!(
        requests(&rt, Method::RequestRespond),
        vec![
            json!({ "session": "s1", "request": "q2", "decision": { "value": "HashMap" } }),
            json!({ "session": "s1", "request": "q3", "decision": { "value": "ymir/cards-x" } }),
        ]
    );
    let tree = rt.accessibility_json();
    assert!(by_key(&tree, "option-q2-0").is_none());
    assert!(by_key(&tree, "send-q3").is_none());
    assert_clean(&rt);
}

#[test]
fn equal_options_have_their_own_keys() {
    let mut rt = runtime(connected, |_| {});
    connect_and_select(&mut rt);
    let same = ymir_wire::fixtures::request(
        "q4",
        fixture::SESSION,
        RequestKind::Select,
        "Pick",
        &["Same", "Same"],
    );
    push_request(&mut rt, same);
    let tree = rt.accessibility_json();
    assert!(by_key(&tree, "option-q4-0").is_some());
    assert!(by_key(&tree, "option-q4-1").is_some());
    assert_clean(&rt);
}

#[test]
fn an_approval_offers_only_the_decisions_of_the_host() {
    let mut rt = runtime(connected, |_| {});
    connect_and_select(&mut rt);
    let mut deny_only = fixture::approval();
    deny_only.available_decisions = vec![ApprovalDecision::Deny];
    push_request(&mut rt, deny_only);
    let tree = rt.accessibility_json();
    assert!(by_key(&tree, "approve-q1").is_none());
    assert!(by_key(&tree, "deny-q1").is_some());
    assert_clean(&rt);
}

#[test]
fn an_open_approval_of_the_snapshot_shows_after_subscribe_and_resync() {
    let mut rt = runtime(connected, |s| {
        s.client.transport_mut().open_request(&fixture::approval());
    });
    connect_and_select(&mut rt);
    assert!(by_key(&rt.accessibility_json(), "approve-q1").is_some());
    push(&mut rt, 11, EventType::Resync, json!({ "last_seq": 11 }));
    pump(&mut rt);
    assert_eq!(requests(&rt, Method::SessionSubscribe).len(), 2);
    let tree = rt.accessibility_json();
    assert!(by_key(&tree, "approve-q1").is_some());
    assert!(by_key(&tree, "deny-q1").is_some());
    assert_clean(&rt);
}

#[test]
fn the_plan_renders_its_checked_steps() {
    let rt = runtime(offline, cards::scenes::plan);
    let tree = rt.accessibility_json();
    let plan = by_key(&tree, "item-p1").expect("the plan card");
    assert!(plan.to_string().contains("2 of 4 done"), "plan: {plan}");
    for (key, checked) in [
        ("step-1", true),
        ("step-2", true),
        ("step-3", false),
        ("step-4", false),
    ] {
        let step = by_key(plan, key).expect("a step");
        assert_eq!(has_state(step, "checked"), checked, "{key}: {step}");
    }
    assert_eq!(
        name(plan, "step-4").as_deref(),
        Some("Test through FakeHost")
    );
    assert_clean(&rt);
}

#[test]
fn every_card_scene_draws_with_unique_keys() {
    for scene in [
        cards::scenes::tools::<FakeHost>,
        cards::scenes::approval::<FakeHost>,
        cards::scenes::ask::<FakeHost>,
    ] {
        let rt = runtime(offline, scene);
        assert!(by_key(&rt.accessibility_json(), "timeline").is_some());
        assert_clean(&rt);
    }
}
