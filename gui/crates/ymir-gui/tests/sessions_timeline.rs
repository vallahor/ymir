//! Headless tests of the sidebar (session menu, Trash, subagents, Cmd+B) and of find in the
//! timeline, through the app as the binary builds it with `FakeHost` as the host.

#![forbid(unsafe_code)]

use rune::memo::MemoVerifyMode;
use rune::{Env, Key, KeyEvent, Mods, Runtime};
use serde_json::{Value, json};
use ymir_gui::{SIZE, State, app_with, fixture, scenes};
use ymir_wire::fixtures::event;
use ymir_wire::types::EventType;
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

fn by_role_name<'a>(tree: &'a Value, role: &str, title: &str) -> Option<&'a Value> {
    find_node(tree, &|n| {
        n.get("role").and_then(Value::as_str) == Some(role)
            && n.get("name").and_then(Value::as_str) == Some(title)
    })
}

/// Asserts the confirm dialog asks `title`, then presses its destructive button.
fn confirm(rt: &mut Gui, title: &str) {
    let tree = rt.accessibility_json();
    assert!(
        by_role_name(&tree, "alert-dialog", title).is_some(),
        "the confirm dialog asks {title:?}"
    );
    rt.click("confirm-yes");
    rt.frame(DT);
    for _ in 0..3 {
        pump(rt);
    }
    assert!(by_key(&rt.accessibility_json(), "confirm-yes").is_none());
}

fn new_state(host: FakeHost) -> State<FakeHost> {
    State::new(Client::new(host, Some("/project".into())))
}

/// The worktrees of the project: the main one, a branch and a detached one.
fn worktrees() -> Value {
    json!({ "worktrees": [
        { "path": "/project", "branch": "main", "is_main": true },
        { "path": "/project/.worktrees/fix-framing", "branch": "fix-framing", "dirty": true },
        { "path": "/project/.worktrees/probe", "head": "abc123", "detached": true },
    ] })
}

#[test]
fn rename_sends_session_update_with_the_new_title() {
    let mut rt = runtime(|| {
        let mut host = host();
        host.set_reply(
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
fn trash_asks_first_then_closes_trashes_and_offers_undo() {
    let mut rt = runtime(|| {
        let mut host = host();
        host.set_reply(Method::SessionClose, json!({}));
        host.set_reply(
            Method::SessionTrash,
            json!({ "trashed": true, "trash_path": "/trash/s1", "ended": true, "lock": "" }),
        );
        host.set_reply(Method::SessionUntrash, json!({ "restored": true }));
        new_state(host)
    });
    select_s1(&mut rt);
    open_menu_and_pick(&mut rt, "s1", "trash");
    assert!(
        requests(&rt, Method::SessionClose).is_empty(),
        "nothing goes before the confirm"
    );
    confirm(&mut rt, "Move this session to the Trash?");
    assert_eq!(
        requests(&rt, Method::SessionClose),
        vec![json!({ "session": "s1", "force": true })]
    );
    assert_eq!(
        requests(&rt, Method::SessionTrash),
        vec![json!({ "session": "s1", "root": "/project", "force": true })]
    );
    assert_eq!(rt.state.client.selected(), None);
    assert!(requests(&rt, Method::SessionUnsubscribe).contains(&json!({ "session": "s1" })));
    let tree = rt.accessibility_json();
    assert!(by_key(&tree, "session-s1").is_none());
    assert!(by_key(&tree, "session-s2").is_some());
    assert!(by_key(&tree, "undo-trash").is_some());
    rt.click("filter-trash");
    rt.frame(DT);
    assert!(by_key(&rt.accessibility_json(), "trash-s1").is_some());
    rt.click("filter-sessions");
    rt.frame(DT);
    rt.click("undo-trash");
    rt.frame(DT);
    for _ in 0..3 {
        pump(&mut rt);
    }
    assert_eq!(
        requests(&rt, Method::SessionUntrash),
        vec![json!({ "session": "s1", "root": "/project" })]
    );
    let tree = rt.accessibility_json();
    assert!(by_key(&tree, "session-s1").is_some());
    assert!(by_key(&tree, "undo-trash").is_none());
    assert_clean(&rt);
}

#[test]
fn close_asks_first_forces_the_close_and_clears_the_selection() {
    let mut rt = runtime(|| {
        let mut host = host();
        host.set_reply(Method::SessionClose, json!({}));
        new_state(host)
    });
    select_s1(&mut rt);
    open_menu_and_pick(&mut rt, "s1", "close");
    assert!(
        by_role_name(
            &rt.accessibility_json(),
            "alert-dialog",
            "End this session?"
        )
        .is_some()
    );
    rt.click("confirm-no");
    rt.frame(DT);
    pump(&mut rt);
    assert!(by_key(&rt.accessibility_json(), "confirm-yes").is_none());
    assert!(requests(&rt, Method::SessionClose).is_empty());
    assert_eq!(rt.state.client.selected(), Some("s1"));
    open_menu_and_pick(&mut rt, "s1", "close");
    confirm(&mut rt, "End this session?");
    assert_eq!(
        requests(&rt, Method::SessionClose),
        vec![json!({ "session": "s1", "force": true })]
    );
    assert_eq!(rt.state.client.selected(), None);
    assert!(requests(&rt, Method::SessionUnsubscribe).contains(&json!({ "session": "s1" })));
    assert!(requests(&rt, Method::SessionTrash).is_empty());
    assert_clean(&rt);
}

#[test]
fn closing_the_selected_session_keeps_the_drafts_of_the_others() {
    let mut rt = runtime(|| {
        let mut host = host();
        host.set_reply(Method::SessionClose, json!({}));
        new_state(host)
    });
    select_s1(&mut rt);
    rt.update(|s, _| {
        s.select_session("s2");
        s.composer = rune::TextEdit::new("draft for two");
        s.dock.attachments.add_pixels("two.png", fixture::picture());
        s.select_session("s1");
        s.dock.attachments.add_pixels("one.png", fixture::picture());
        s.dock.model = Some("anthropic/claude-sonnet".into());
    });
    pump(&mut rt);
    open_menu_and_pick(&mut rt, "s1", "close");
    confirm(&mut rt, "End this session?");
    assert_eq!(rt.state.client.selected(), None);
    assert!(rt.state.composer.text.is_empty());
    assert!(rt.state.dock.attachments.items().is_empty());
    assert_eq!(rt.state.dock.model, None);
    rt.click("session-s2");
    rt.frame(DT);
    pump(&mut rt);
    assert_eq!(rt.state.client.selected(), Some("s2"));
    assert_eq!(rt.state.composer.text, "draft for two");
    let names: Vec<&str> = rt
        .state
        .dock
        .attachments
        .items()
        .iter()
        .map(|a| a.name.as_str())
        .collect();
    assert_eq!(names, ["two.png"]);
    assert_clean(&rt);
}

#[test]
fn subagent_cancel_and_discard_ask_first() {
    let mut rt = runtime(|| {
        let mut host = host();
        host.set_reply(
            Method::SubagentsList,
            json!({ "subagents": scenes::runs() }),
        );
        host.set_reply(Method::SubagentsCancel, json!({}));
        host.set_reply(Method::SubagentsDiscard, json!({}));
        new_state(host)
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
    assert!(requests(&rt, Method::SubagentsCancel).is_empty());
    confirm(&mut rt, "Cancel this subagent?");
    assert_eq!(
        requests(&rt, Method::SubagentsCancel),
        vec![json!({ "session": "w_scout" })]
    );
    rt.click("subagent-w_review");
    rt.frame(DT);
    rt.click("subagent-discard");
    rt.frame(DT);
    assert!(requests(&rt, Method::SubagentsDiscard).is_empty());
    confirm(&mut rt, "Discard its changes?");
    assert_eq!(
        requests(&rt, Method::SubagentsDiscard),
        vec![json!({ "session": "w_review", "root": "/project" })]
    );
    assert_clean(&rt);
}

#[test]
fn worktrees_create_and_merge_or_remove_after_a_confirm() {
    let mut rt = runtime(|| {
        let mut host = host();
        host.set_reply(Method::WorktreeList, worktrees());
        host.set_reply(Method::WorktreeCreate, json!({}));
        host.set_reply(Method::WorktreeRemove, json!({}));
        host.set_reply(Method::WorktreeMerge, json!({ "merged": true }));
        new_state(host)
    });
    select_s1(&mut rt);
    let fix = "%2Fproject%2F.worktrees%2Ffix-framing";
    let probe = "%2Fproject%2F.worktrees%2Fprobe";
    let tree = rt.accessibility_json();
    assert!(by_key(&tree, &format!("worktree-merge-{fix}")).is_some());
    assert!(by_key(&tree, &format!("worktree-remove-{probe}")).is_some());
    assert!(
        by_key(&tree, &format!("worktree-merge-{probe}")).is_none(),
        "a detached worktree has no branch to merge"
    );
    rt.click("worktree-create");
    rt.frame(DT);
    assert_eq!(
        name(&rt.accessibility_json(), "notice").as_deref(),
        Some("New worktree: type a branch name")
    );
    rt.click("worktree-branch");
    rt.frame(DT);
    type_text(&mut rt, "probe2");
    rt.click("worktree-create");
    rt.frame(DT);
    pump(&mut rt);
    assert!(
        by_key(&rt.accessibility_json(), "notice").is_none(),
        "the next action clears the notice"
    );
    assert_eq!(
        requests(&rt, Method::WorktreeCreate),
        vec![json!({ "branch": "probe2", "root": "/project" })]
    );
    rt.click(&format!("worktree-merge-{fix}"));
    rt.frame(DT);
    assert!(requests(&rt, Method::WorktreeMerge).is_empty());
    confirm(&mut rt, "Merge branch fix-framing into the main branch?");
    assert_eq!(
        requests(&rt, Method::WorktreeMerge),
        vec![json!({
            "branch": "fix-framing",
            "path": "/project/.worktrees/fix-framing",
            "root": "/project",
        })]
    );
    rt.click(&format!("worktree-remove-{fix}"));
    rt.frame(DT);
    assert!(requests(&rt, Method::WorktreeRemove).is_empty());
    confirm(
        &mut rt,
        "Remove the worktree at /project/.worktrees/fix-framing?",
    );
    assert_eq!(
        requests(&rt, Method::WorktreeRemove),
        vec![json!({ "path": "/project/.worktrees/fix-framing", "root": "/project" })]
    );
    assert_clean(&rt);
}

#[test]
fn fork_goes_through_the_last_turn_and_selects_the_fork() {
    let mut rt = runtime(|| {
        let mut host = host();
        host.set_reply(Method::SessionFork, json!({ "session": { "id": "s2" } }));
        new_state(host)
    });
    select_s1(&mut rt);
    open_menu_and_pick(&mut rt, "s1", "fork");
    assert!(requests(&rt, Method::SessionFork).is_empty());
    assert_eq!(
        name(&rt.accessibility_json(), "notice").as_deref(),
        Some("Fork: select the session after its first turn")
    );
    rt.update(|s, _| {
        let turn = json!({ "id": "t9", "status": "completed" });
        let started = event(Some(1000), "s1", EventType::TurnStarted, turn);
        assert!(s.client.transport_mut().push_event(&started).is_ok());
    });
    pump(&mut rt);
    open_menu_and_pick(&mut rt, "s1", "fork");
    for _ in 0..3 {
        pump(&mut rt);
    }
    assert_eq!(
        requests(&rt, Method::SessionFork),
        vec![json!({ "session": "s1", "root": "/project", "through_turn": "t9" })]
    );
    assert_eq!(rt.state.client.selected(), Some("s2"));
    assert_clean(&rt);
}

#[test]
fn new_session_creates_in_the_project_and_selects_it() {
    let mut rt = runtime(|| {
        let mut host = host();
        host.set_reply(Method::SessionCreate, json!({ "session": "s2" }));
        new_state(host)
    });
    select_s1(&mut rt);
    rt.click("new-session");
    rt.frame(DT);
    for _ in 0..3 {
        pump(&mut rt);
    }
    assert_eq!(
        requests(&rt, Method::SessionCreate),
        vec![json!({ "root": "/project" })]
    );
    assert_eq!(rt.state.client.selected(), Some("s2"));
    assert_clean(&rt);
}

#[test]
fn open_folder_lists_the_sessions_of_the_typed_path() {
    let mut rt = runtime(|| {
        let mut host = host();
        host.set_reply(Method::SessionsOpen, json!({ "sessions": [] }));
        new_state(host)
    });
    select_s1(&mut rt);
    rt.click("folder-path");
    rt.frame(DT);
    type_text(&mut rt, "/other");
    rt.click("open-folder");
    rt.frame(DT);
    pump(&mut rt);
    let listed = requests(&rt, Method::ProjectSessions);
    assert_eq!(
        listed.last().and_then(|p| p.get("root")),
        Some(&json!("/other"))
    );
    assert_eq!(
        requests(&rt, Method::SessionsOpen),
        vec![json!({ "op": "get" })]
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
