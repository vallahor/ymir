//! Headless tests of the GUI through the app as the binary builds it, with `FakeHost` as the
//! host, read from the accessibility tree.

#![forbid(unsafe_code)]

use rune::memo::MemoVerifyMode;
use rune::{Env, Key, KeyEvent, Mods, Runtime};
use serde_json::{Value, json};
use ymir_gui::{
    Appearance, SIZE, State, app_with, cards, fixture, git, scene_light, scene_sessions, theme,
};
use ymir_wire::fixtures::{event, item, tool_call};
use ymir_wire::queue::{Action, ActionKind, Source};
use ymir_wire::types::{SettingKey, UsageHourlyPoint, UsageResolution, UsageSummaryResult};
use ymir_wire::vcs;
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
    let mut starts = requests(&rt, Method::TurnStart);
    let request = starts[0]["client_request_id"].take();
    assert_eq!(request.as_str().map(str::len), Some(32));
    assert_eq!(
        starts,
        vec![json!({
            "session": "s1",
            "input": { "text": "Add a test" },
            "mode": "steer",
            "client_request_id": null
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

/// Connects and selects `s1`, whose snapshot is the finished turn.
fn connect_and_select(rt: &mut Gui) {
    for _ in 0..3 {
        pump(rt);
    }
    rt.click("session-s1");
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
fn stop_puts_the_queue_back_in_the_composer_and_nothing_goes_after_the_turn() {
    let mut rt = runtime(connected, |_| {});
    running(&mut rt);
    rt.click("composer");
    rt.frame(DT);
    type_text(&mut rt, "later");
    enter(&mut rt);
    type_text(&mut rt, "draft");
    rt.click("stop");
    rt.frame(DT);
    pump(&mut rt);
    assert_eq!(requests(&rt, Method::QueueClear).len(), 1);
    assert_eq!(rt.state.composer.text, "later\n\ndraft");
    assert!(rt.state.client.queue().local().is_empty());
    push(
        &mut rt,
        20,
        EventType::TurnCompleted,
        json!({ "status": "interrupted" }),
    );
    pump(&mut rt);
    assert_eq!(requests(&rt, Method::TurnStart).len(), 1);
    assert_clean(&rt);
}

#[test]
fn stop_with_a_held_text_interrupts_nothing_and_says_why() {
    let mut rt = runtime(connected, |_| {});
    running(&mut rt);
    rt.update(|s, _| {
        s.composer = rune::TextEdit::new("now");
        s.dock.turn_mode = ymir_wire::types::TurnMode::Steer;
        s.submit();
        s.client.queue_mut().lost();
    });
    rt.click("stop");
    rt.frame(DT);
    pump(&mut rt);
    assert!(requests(&rt, Method::QueueClear).is_empty());
    assert!(requests(&rt, Method::TurnInterrupt).is_empty());
    assert_eq!(
        name(&rt.accessibility_json(), "notice").as_deref(),
        Some("check the session: a message may have been delivered")
    );
}

#[test]
fn each_session_keeps_its_own_draft_and_a_send_never_changes_session() {
    let mut rt = runtime(connected, |_| {});
    connect_and_select(&mut rt);
    rt.update(|s, _| {
        s.composer = rune::TextEdit::new("for one");
        s.submit();
        s.composer.text.push_str(" and more");
        s.select_session("s2");
    });
    assert!(rt.state.composer.text.is_empty());
    pump(&mut rt);
    rt.update(|s, _| {
        s.composer = rune::TextEdit::new("for two");
        s.submit();
    });
    pump(&mut rt);
    let starts = requests(&rt, Method::TurnStart);
    let sent: Vec<_> = starts
        .iter()
        .map(|p| (p["session"].clone(), p["input"]["text"].clone()))
        .collect();
    assert_eq!(
        sent,
        vec![
            (json!("s1"), json!("for one")),
            (json!("s2"), json!("for two"))
        ]
    );
    assert!(rt.state.composer.text.is_empty());
    rt.update(|s, _| s.select_session("s1"));
    assert_eq!(rt.state.composer.text, "and more");
}

#[test]
fn text_typed_while_a_send_waits_stays_in_the_composer() {
    let mut rt = runtime(connected, |_| {});
    connect_and_select(&mut rt);
    rt.update(|s, _| {
        s.composer = rune::TextEdit::new("first");
        s.submit();
        s.composer.text.push_str(" then more");
    });
    pump(&mut rt);
    assert_eq!(requests(&rt, Method::TurnStart).len(), 1);
    assert_eq!(rt.state.composer.text, "then more");
}

#[test]
fn a_new_session_drops_the_picks_of_the_previous_one() {
    let mut rt = runtime(connected, |_| {});
    connect_and_select(&mut rt);
    rt.update(|s, _| {
        s.dock.access = Some(ymir_wire::types::Access::Full);
        s.dock.model = Some("p/m".into());
    });
    rt.click("session-s2");
    rt.frame(DT);
    assert_eq!(rt.state.dock.access, None);
    assert_eq!(rt.state.dock.model, None);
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

/// A host with every page's data, `s1` selected and its snapshot loaded.
fn pages_host() -> State<FakeHost> {
    let mut host = FakeHost::new(fixture::sessions());
    host.set_items(fixture::SESSION, fixture::finished_turn().items);
    host.set_files(vec!["README.md".into(), "src/lib.rs".into()]);
    host.set_text("README.md", "# Ymir\n");
    host.set_diff(fixture::PATCH);
    host.set_settings(fixture::settings());
    host.set_providers(fixture::providers());
    host.set_plugins(fixture::plugins());
    host.set_usage(fixture::usage());
    State::new(Client::new(host, Some("/project".into())))
}

fn select_s1(rt: &mut Gui) {
    for _ in 0..3 {
        pump(rt);
    }
    rt.click("session-s1");
    rt.frame(DT);
    pump(rt);
}

fn chord(text: &str, shift: bool) -> KeyEvent {
    KeyEvent {
        key: Key::Text(text.into()),
        mods: Mods {
            cmd: true,
            shift,
            ..Mods::default()
        },
    }
}

fn by_role_name<'a>(tree: &'a Value, role: &str, label: &str) -> Option<&'a Value> {
    find_node(tree, &|n| {
        n.get("role").and_then(Value::as_str) == Some(role)
            && n.get("name").and_then(Value::as_str) == Some(label)
    })
}

fn named<'a>(tree: &'a Value, label: &str) -> Option<&'a Value> {
    find_node(tree, &|n| {
        n.get("name").and_then(Value::as_str) == Some(label)
    })
}

#[test]
fn the_palette_opens_and_runs_a_command() {
    let mut rt = runtime(pages_host, |_| {});
    select_s1(&mut rt);
    rt.key(chord("k", false));
    rt.frame(DT);
    let tree = rt.accessibility_json();
    assert!(by_role_name(&tree, "dialog", "Command palette").is_some());
    assert!(by_key(&tree, "palette-usage").is_some());
    type_text(&mut rt, "usage");
    let tree = rt.accessibility_json();
    assert!(
        by_key(&tree, "palette-settings").is_none(),
        "the filter keeps Usage alone"
    );
    rt.key(KeyEvent::from(Key::Enter));
    rt.frame(DT);
    pump(&mut rt);
    let tree = rt.accessibility_json();
    assert!(by_key(&tree, "palette").is_none());
    assert!(by_key(&tree, "page-usage").is_some());
    let asked = requests(&rt, Method::UsageSummary);
    assert_eq!(asked.len(), 1);
    assert_eq!(asked[0]["window"], json!("30d"));
    assert_eq!(asked[0]["group_by"], json!("model"));
    assert_eq!(asked[0]["include_subagents"], json!(true));
    assert_clean(&rt);
}

#[test]
fn the_switcher_selects_a_session() {
    let mut rt = runtime(pages_host, |_| {});
    select_s1(&mut rt);
    rt.key(chord("p", false));
    rt.frame(DT);
    pump(&mut rt);
    let tree = rt.accessibility_json();
    assert!(by_role_name(&tree, "dialog", "Quick switcher").is_some());
    type_text(&mut rt, "wire");
    assert!(by_key(&rt.accessibility_json(), "switcher-session:s2").is_some());
    rt.key(KeyEvent::from(Key::Enter));
    rt.frame(DT);
    pump(&mut rt);
    assert_eq!(rt.state.client.selected(), Some("s2"));
    let tree = rt.accessibility_json();
    assert!(by_key(&tree, "switcher").is_none());
    assert_eq!(
        name(&tree, "session-title").as_deref(),
        Some("Fix the wire framing")
    );
    assert_clean(&rt);
}

#[test]
fn the_file_tree_opens_a_file() {
    let mut rt = runtime(pages_host, |_| {});
    select_s1(&mut rt);
    rt.click("t-files");
    rt.frame(DT);
    pump(&mut rt);
    let tree = rt.accessibility_json();
    let item = by_role_name(&tree, "tree-item", "README.md").expect("README.md in the tree");
    let key = item["key"].as_str().expect("a keyed tree item").to_owned();
    rt.click(&key);
    rt.frame(DT);
    pump(&mut rt);
    let asked = requests(&rt, Method::FsRead);
    assert_eq!(asked.len(), 1);
    assert_eq!(asked[0]["path"], json!("README.md"));
    let tree = rt.accessibility_json();
    assert_eq!(name(&tree, "file-view").as_deref(), Some("README.md"));
    assert_clean(&rt);
}

#[test]
fn a_settings_change_is_written_through_the_wire() {
    let mut rt = runtime(pages_host, |_| {});
    select_s1(&mut rt);
    rt.click("t-settings");
    rt.frame(DT);
    pump(&mut rt);
    let tree = rt.accessibility_json();
    assert!(by_key(&tree, "provider-anthropic").is_some());
    rt.click("section-sandbox");
    rt.frame(DT);
    let tree = rt.accessibility_json();
    assert!(has_state(
        by_key(&tree, "setting-sandbox").expect("the sandbox switch"),
        "checked"
    ));
    rt.click("setting-sandbox");
    rt.frame(DT);
    pump(&mut rt);
    let written = requests(&rt, Method::SettingsWrite);
    assert_eq!(written.len(), 1);
    assert_eq!(written[0]["key"], json!("sandbox"));
    assert_eq!(written[0]["value"], json!("off"));
    assert_eq!(written[0]["scope"], json!("project"));
    let host = rt.state.client.transport();
    let sandbox = host
        .settings()
        .iter()
        .find(|s| s.key == "sandbox")
        .map(|s| s.value.clone());
    assert_eq!(sandbox, Some(json!("off")));
    let tree = rt.accessibility_json();
    assert!(!has_state(
        by_key(&tree, "setting-sandbox").expect("the sandbox switch"),
        "checked"
    ));
    assert_clean(&rt);
}

#[test]
fn the_usage_page_renders_its_rows() {
    let mut rt = runtime(pages_host, |_| {});
    select_s1(&mut rt);
    rt.click("t-usage");
    rt.frame(DT);
    pump(&mut rt);
    let tree = rt.accessibility_json();
    assert_eq!(name(&tree, "usage-total").as_deref(), Some("$4.50"));
    assert!(named(&tree, "claude-sonnet").is_some());
    assert!(named(&tree, "gpt-5").is_some());
    assert_clean(&rt);
}

/// Opens the settings page of `s1` on `section`.
fn open_section(rt: &mut Gui, section: &str) {
    select_s1(rt);
    rt.click("t-settings");
    rt.frame(DT);
    pump(rt);
    rt.click(&format!("section-{section}"));
    rt.frame(DT);
}

fn shows(tree: &Value, key: &str, word: &str) -> bool {
    by_key(tree, key).is_some_and(|node| node.to_string().contains(word))
}

#[test]
fn the_palette_opens_with_mod_k_and_its_cursor_wraps() {
    let mut rt = runtime(pages_host, |_| {});
    select_s1(&mut rt);
    rt.key(chord("k", false));
    rt.frame(DT);
    let tree = rt.accessibility_json();
    assert!(by_role_name(&tree, "dialog", "Command palette").is_some());
    rt.key(KeyEvent::from(Key::Up));
    rt.frame(DT);
    let tree = rt.accessibility_json();
    assert_eq!(name(&tree, "palette-theme").as_deref(), Some("▸ theme"));
    rt.key(KeyEvent::from(Key::Down));
    rt.frame(DT);
    let tree = rt.accessibility_json();
    assert_eq!(
        name(&tree, "palette-settings").as_deref(),
        Some("▸ Settings")
    );
    for _ in 0..20 {
        rt.key(KeyEvent::from(Key::Down));
    }
    rt.frame(DT);
    let cursor = rt.state.pages.finder.as_ref().map(|f| f.cursor);
    assert_eq!(cursor, Some(20 % 8), "the cursor stays on a row");
    assert_clean(&rt);
}

#[test]
fn the_sandbox_selects_write_one_value_and_keep_the_others() {
    let mut rt = runtime(pages_host, |_| {});
    open_section(&mut rt, "sandbox");
    let tree = rt.accessibility_json();
    assert!(shows(&tree, "setting-sandbox_level-trigger", "guarded"));
    assert!(shows(&tree, "setting-sandbox_net-trigger", "off"));
    rt.click("setting-sandbox_net-trigger");
    rt.frame(DT);
    rt.click("setting-sandbox_net-option-localhost");
    rt.frame(DT);
    pump(&mut rt);
    let written = requests(&rt, Method::SettingsWrite);
    assert_eq!(written.len(), 1);
    assert_eq!(written[0]["key"], json!("sandbox_net"));
    assert_eq!(written[0]["value"], json!("localhost"));
    assert_eq!(written[0]["scope"], json!("project"));
    let panels = rt.state.client.panels();
    assert_eq!(
        panels.setting(SettingKey::SandboxNet),
        Some(&json!("localhost"))
    );
    assert_eq!(
        panels.setting(SettingKey::SandboxLevel),
        Some(&json!("guarded"))
    );
    let tree = rt.accessibility_json();
    assert!(shows(&tree, "setting-sandbox_net-trigger", "localhost"));
    assert_clean(&rt);
}

#[test]
fn an_unset_sandbox_shows_the_server_defaults() {
    let mut rt = runtime(pages_host, |_| {});
    rt.update(|s, _| s.client.transport_mut().set_settings(Vec::new()));
    open_section(&mut rt, "sandbox");
    let tree = rt.accessibility_json();
    assert!(shows(&tree, "setting-sandbox_level-trigger", "standard"));
    assert!(shows(&tree, "setting-sandbox_net-trigger", "allowlist"));
    assert!(requests(&rt, Method::SettingsWrite).is_empty());
    assert_clean(&rt);
}

#[test]
fn the_tone_follows_the_preset_and_the_dark_switch_keeps_the_theme() {
    let mut rt = runtime(pages_host, |_| {});
    rt.update(|s, _| {
        let mut settings = fixture::settings();
        settings[1].value = json!("catppuccin_latte");
        s.client.transport_mut().set_settings(settings);
    });
    open_section(&mut rt, "appearance");
    assert_eq!(rt.state.appearance, Appearance::Light);
    rt.click("theme-dark");
    rt.frame(DT);
    pump(&mut rt);
    assert_eq!(rt.state.appearance, Appearance::Dark);
    assert!(requests(&rt, Method::SettingsWrite).is_empty());
    let tree = rt.accessibility_json();
    assert!(shows(&tree, "setting-theme-trigger", "catppuccin_latte"));
    assert_clean(&rt);
}

#[test]
fn the_usage_request_sends_the_local_offset_and_24h_charts_hours() {
    let mut rt = runtime(pages_host, |_| {});
    rt.update(|s, _| {
        s.client.transport_mut().set_usage(UsageSummaryResult {
            resolution: UsageResolution::Hour,
            hourly: vec![UsageHourlyPoint {
                hour_iso: "2026-12-16T09:00".into(),
                provider: "anthropic".into(),
                total_tokens: 10,
                cost_usd: 0.25,
            }],
            ..fixture::usage()
        });
    });
    select_s1(&mut rt);
    rt.click("t-usage");
    rt.frame(DT);
    pump(&mut rt);
    let unix_ms = rt.state.pages.unix_ms;
    assert!(unix_ms > 0, "the poll keeps the wall clock");
    let offset = (rune::LocalTime::at(unix_ms).offset / 60).clamp(-840, 840);
    let asked = requests(&rt, Method::UsageSummary);
    assert_eq!(asked[0]["tz_offset_min"], json!(offset));
    let tree = rt.accessibility_json();
    assert!(shows(&tree, "usage-daily", "Hourly"));
    assert!(by_key(&tree, "window-all").is_some());
    assert_clean(&rt);
}
type Runner = std::sync::Arc<ymir_wire::vcs::FakeRunner>;
type Scene = fn(&mut State<FakeHost>);

/// Takes what the git worker sent until it is idle.
fn settle(rt: &mut Gui) {
    for _ in 0..5000 {
        rt.update(|s, _| {
            s.git.poll();
        });
        rt.frame(DT);
        if !rt.state.git.busy() {
            return;
        }
        std::thread::sleep(std::time::Duration::from_millis(1));
    }
    panic!("the git worker did not answer");
}

/// The sessions scene with the panel on `runner`, opened from the toolbar.
fn git_runtime(runner: &Runner) -> Gui {
    let mut rt = runtime(offline, scene_sessions);
    let runner = runner.clone();
    rt.update(move |s, _| s.git = git::GitPanel::new(runner, "/project"));
    rt.click("git-toggle");
    settle(&mut rt);
    rt
}

fn type_into(rt: &mut Gui, key: &str, typed: &str) {
    rt.click(key);
    rt.frame(DT);
    for ch in typed.chars() {
        rt.key(KeyEvent::from(Key::Text(ch.to_string())));
        rt.frame(DT);
    }
}

#[test]
fn the_git_panel_stages_and_unstages_a_hunk() {
    let runner: Runner = std::sync::Arc::new(vcs::fixtures::git_runner());
    let mut rt = git_runtime(&runner);
    let tree = rt.accessibility_json();
    assert!(by_key(&tree, "git-file-unstaged-src/lib.rs").is_some());
    assert!(by_key(&tree, "git-file-staged-README.md").is_some());
    assert!(by_key(&tree, "git-file-untracked-notes.txt").is_some());
    assert_eq!(
        name(&tree, "git-head").as_deref(),
        Some("main → origin/main ↑2 ↓1")
    );
    assert_eq!(
        runner.commands()[..3],
        [
            vcs::Command::git_status(),
            vcs::Command::git_diff(false),
            vcs::Command::git_diff(true)
        ]
    );
    rt.click("git-stage-hunk-1");
    settle(&mut rt);
    let lib = &vcs::parse_patch(vcs::fixtures::GIT_UNSTAGED)[0];
    assert_eq!(
        runner.commands()[3],
        vcs::Command::git_apply(&lib.hunk_patch(1).unwrap(), vcs::ApplyTo::Index, false)
    );
    rt.click("git-open-staged-README.md");
    rt.frame(DT);
    rt.click("git-unstage-hunk-0");
    settle(&mut rt);
    let readme = &vcs::parse_patch(vcs::fixtures::GIT_STAGED)[0];
    let apply = runner.commands()[7].clone();
    assert_eq!(
        apply,
        vcs::Command::git_apply(&readme.hunk_patch(0).unwrap(), vcs::ApplyTo::Index, true)
    );
    assert_eq!(apply.args, ["apply", "--cached", "--reverse", "-"]);
    assert!(rt.state.git.error().is_none());
    assert_clean(&rt);
}

#[test]
fn the_diff_page_loads_the_patch() {
    let mut rt = runtime(pages_host, |_| {});
    select_s1(&mut rt);
    rt.click("t-diff");
    rt.frame(DT);
    pump(&mut rt);
    assert_eq!(requests(&rt, Method::VcsDiff).len(), 1);
    let tree = rt.accessibility_json();
    assert!(shows(&tree, "page-diff", "timeline.rs"));
    assert_clean(&rt);
}

#[test]
fn the_git_panel_commits_the_typed_message() {
    let runner: Runner = std::sync::Arc::new(vcs::fixtures::git_runner());
    let mut rt = git_runtime(&runner);
    type_into(&mut rt, "git-message", "Fix the parser");
    rt.click("git-commit");
    settle(&mut rt);
    assert_eq!(
        runner.commands()[3],
        vcs::Command::git_commit("Fix the parser")
    );
    assert_eq!(rt.state.git.message.text, "");
    assert_clean(&rt);
}

#[test]
fn the_git_scenes_draw_with_strict_memos() {
    let scenes: [(Scene, &str); 3] = [
        (git::scenes::git, "git-file-unstaged-src/lib.rs"),
        (git::scenes::git_hunks, "git-unstage-hunk-0"),
        (git::scenes::jj, "jj-change-kxqyzpwn"),
    ];
    for (scene, key) in scenes {
        let mut rt = runtime(offline, scene);
        rt.frame(DT);
        assert!(by_key(&rt.accessibility_json(), key).is_some(), "{key}");
        assert!(rt.state.git.error().is_none());
        assert_clean(&rt);
    }
}
#[test]
fn the_jj_panel_renders_the_status_and_describes_the_change() {
    let runner: Runner = std::sync::Arc::new(vcs::fixtures::jj_runner());
    let mut rt = git_runtime(&runner);
    let tree = rt.accessibility_json();
    assert_eq!(name(&tree, "git-panel").as_deref(), Some("jj"));
    assert!(by_key(&tree, "git-file-working-copy-src/lib.rs").is_some());
    assert!(by_key(&tree, "git-file-working-copy-src/new.rs").is_some());
    assert_eq!(
        name(&tree, "jj-change-qpvuntsm").as_deref(),
        Some("○ qpvuntsm [main] Add the parser")
    );
    assert_eq!(
        name(&tree, "git-head").as_deref(),
        Some("@ kxqyzpwn · @- qpvuntsm main | Add the parser")
    );
    // jj has no index: the hunks of the working copy have no stage button.
    assert!(by_key(&tree, "git-stage-hunk-0").is_none());
    type_into(&mut rt, "git-message", "Add new");
    rt.click("jj-describe");
    settle(&mut rt);
    assert_eq!(runner.commands()[3], vcs::Command::jj_describe("Add new"));
    rt.click("jj-new");
    settle(&mut rt);
    assert_eq!(runner.commands()[7], vcs::Command::jj_new());
    assert_clean(&rt);
}
