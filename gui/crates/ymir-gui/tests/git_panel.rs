//! Headless tests of the Git panel extras (tabs, discard, Fetch / Pull / Push, stash, log and
//! branches) through the app as the binary builds it, with a `FakeRunner` in place of `git`.

#![forbid(unsafe_code)]

use std::sync::Arc;

use rune::memo::MemoVerifyMode;
use rune::{Env, Key, KeyEvent, Runtime};
use serde_json::Value;
use ymir_gui::{SIZE, State, app_with, git, scene_sessions};
use ymir_wire::vcs::{self, ApplyTo, Command, FakeRunner, Output, Remote, StashOp, Vcs, fixtures};
use ymir_wire::{Client, FakeHost};

const DT: f64 = 1.0 / 60.0;

type Gui = Runtime<State<FakeHost>>;
type Runner = Arc<FakeRunner>;
type Scene = fn(&mut State<FakeHost>);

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

fn asks(tree: &Value, title: &str) -> bool {
    find_node(tree, &|n| {
        n.get("role").and_then(Value::as_str) == Some("alert-dialog")
            && n.get("name").and_then(Value::as_str) == Some(title)
    })
    .is_some()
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

fn offline() -> State<FakeHost> {
    State::new(Client::new(FakeHost::new(Vec::new()), None))
}

fn runtime(scene: Scene) -> Gui {
    let mut rt = app_with(offline).headless_runtime(SIZE, Env::new(true, 1.0));
    rt.verify_memos(MemoVerifyMode::STRICT);
    rt.update(|s, _| scene(s));
    rt.frame(0.0);
    rt
}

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
    let mut rt = runtime(scene_sessions);
    let runner = runner.clone();
    rt.update(move |s, _| s.git = git::GitPanel::new(runner, "/project"));
    rt.click("git-toggle");
    settle(&mut rt);
    rt
}

fn press(rt: &mut Gui, key: Key) {
    rt.key(KeyEvent::from(key));
    rt.frame(DT);
}

fn click(rt: &mut Gui, key: &str) {
    rt.click(key);
    rt.frame(DT);
}

fn ran(runner: &Runner, command: &Command) -> bool {
    runner.commands().contains(command)
}

/// Opens `tab` from the tab strip and waits for its list.
fn open_tab(rt: &mut Gui, tab: git::Tab) {
    click(rt, tab.id());
    settle(rt);
    assert_eq!(rt.state.git.tab(), tab);
}

/// Asserts the dialog asks `title` and nothing ran yet, then presses its yes button.
fn confirm(rt: &mut Gui, runner: &Runner, title: &str) {
    let before = runner.commands().len();
    assert!(asks(&rt.accessibility_json(), title), "asks {title:?}");
    assert_eq!(runner.commands().len(), before, "nothing runs before yes");
    click(rt, "git-confirm-yes");
    settle(rt);
    assert!(by_key(&rt.accessibility_json(), "git-confirm-yes").is_none());
}

#[test]
fn discard_asks_first_then_sends_the_restore() {
    let runner: Runner = Arc::new(fixtures::git_runner());
    let mut rt = git_runtime(&runner);
    let discard = Command::git_discard(&["src/lib.rs"], false);
    click(&mut rt, "git-discard-unstaged-src/lib.rs");
    assert!(!ran(&runner, &discard));
    // Cancel closes the dialog and runs nothing.
    click(&mut rt, "git-confirm-no");
    assert!(by_key(&rt.accessibility_json(), "git-confirm-yes").is_none());
    assert!(!ran(&runner, &discard));
    // `d` asks for the selected file, as the button does.
    press(&mut rt, Key::Text("d".into()));
    confirm(&mut rt, &runner, "Discard the changes to src/lib.rs?");
    assert!(ran(&runner, &discard));
    assert_eq!(
        discard.args,
        [
            "--literal-pathspecs",
            "restore",
            "--worktree",
            "--",
            "src/lib.rs"
        ]
    );
    // A hunk asks too, then reverses its patch in the work tree.
    let lib = &vcs::parse_patch(fixtures::GIT_UNSTAGED)[0];
    click(&mut rt, "git-discard-hunk-1");
    confirm(&mut rt, &runner, "Discard this hunk of src/lib.rs?");
    let hunk = Command::git_apply(&lib.hunk_patch(1).unwrap(), ApplyTo::WorkTree, true);
    assert!(ran(&runner, &hunk));
    assert_eq!(hunk.args, ["apply", "--reverse", "-"]);
    // An untracked file is deleted with `git clean`, after its own question.
    click(&mut rt, "git-discard-untracked-notes.txt");
    confirm(&mut rt, &runner, "Delete the untracked file notes.txt?");
    assert!(ran(&runner, &Command::git_clean("notes.txt")));
    assert!(rt.state.git.error().is_none());
    assert_clean(&rt);
}

#[test]
fn discarding_a_staged_rename_or_new_file_says_what_it_does() {
    let runner: Runner = Arc::new(fixtures::git_runner());
    let mut rt = git_runtime(&runner);
    click(&mut rt, "git-discard-staged-src/new name.rs");
    confirm(
        &mut rt,
        &runner,
        "Discard the rename of src/old.rs to src/new name.rs?",
    );
    assert!(ran(
        &runner,
        &Command::git_discard(&["src/new name.rs", "src/old.rs"], true)
    ));
    assert_clean(&rt);
    // A staged new file is deleted from the disk: the dialog says so.
    let added: Runner = Arc::new(FakeRunner::new(Vcs::Git).answer(
        Vcs::Git,
        &["status"],
        Output::ok("# branch.oid abc\n# branch.head main\n1 A. N... 000000 100644 100644 0000000 aaaaaaa new.rs\n"),
    ));
    let mut rt = git_runtime(&added);
    click(&mut rt, "git-discard-staged-new.rs");
    confirm(&mut rt, &added, "Delete the new file new.rs?");
    assert!(ran(&added, &Command::git_discard(&["new.rs"], true)));
    assert_clean(&rt);
}

#[test]
fn push_shows_the_result_banner() {
    let runner: Runner = Arc::new(fixtures::git_runner().answer(
        Vcs::Git,
        &["fetch"],
        Output::failed("fatal: no remote"),
    ));
    let mut rt = git_runtime(&runner);
    click(&mut rt, "git-push");
    settle(&mut rt);
    assert!(ran(
        &runner,
        &Command::remote(Vcs::Git, Remote::Push).unwrap()
    ));
    let tree = rt.accessibility_json();
    assert_eq!(name(&tree, "git-banner").as_deref(), Some("Push finished"));
    // A failure shows in the banner, not as the panel error.
    click(&mut rt, "git-fetch");
    settle(&mut rt);
    let tree = rt.accessibility_json();
    assert_eq!(
        name(&tree, "git-banner").as_deref(),
        Some("Fetch failed: fatal: no remote")
    );
    assert!(by_key(&tree, "git-error").is_none());
    // Esc closes the banner.
    press(&mut rt, Key::Escape);
    assert!(by_key(&rt.accessibility_json(), "git-banner").is_none());
    assert_clean(&rt);
}

#[test]
fn stash_pop_asks_with_the_message_and_checks_the_stash_commit() {
    let stashes = vcs::parse_stash_list(fixtures::GIT_STASHES);
    let runner: Runner = Arc::new(fixtures::git_runner().answer(
        Vcs::Git,
        &Command::git_stash_hash(1).args,
        Output::ok(&format!("{}\n", stashes[1].hash)),
    ));
    let mut rt = git_runtime(&runner);
    open_tab(&mut rt, git::Tab::Stash);
    assert!(ran(&runner, &Command::git_stash_list()));
    let tree = rt.accessibility_json();
    assert_eq!(
        name(&tree, "git-stash-1").as_deref(),
        Some("stash@{1} On main: try a fix")
    );
    click(&mut rt, "git-stash-pop-1");
    confirm(&mut rt, &runner, "Pop stash@{1}: On main: try a fix?");
    assert!(ran(&runner, &Command::git_stash_hash(1)));
    assert!(ran(&runner, &Command::git_stash(StashOp::Pop, 1)));
    assert!(rt.state.git.error().is_none());
    // Drop asks too, from `d` on the selected row. stash@{0} no longer names the commit the
    // dialog showed: nothing is dropped.
    press(&mut rt, Key::Text("d".into()));
    confirm(
        &mut rt,
        &runner,
        "Drop stash@{0}: WIP on main: 1a2b3c4 Fix the parser?",
    );
    assert!(!ran(&runner, &Command::git_stash(StashOp::Drop, 0)));
    assert_eq!(
        rt.state.git.error(),
        Some("stash@{0} changed while the dialog was open: nothing was done")
    );
    assert!(by_key(&rt.accessibility_json(), "git-error").is_some());
    // A push runs at once, with the typed message.
    click(&mut rt, "git-stash-push-input");
    for ch in "wip".chars() {
        press(&mut rt, Key::Text(ch.to_string()));
    }
    click(&mut rt, "git-stash-push");
    settle(&mut rt);
    assert!(ran(&runner, &Command::git_stash_push("wip")));
    assert_eq!(rt.state.git.stash_message.text, "");
    assert_clean(&rt);
}

#[test]
fn log_checkout_issues_the_right_command() {
    let runner: Runner = Arc::new(fixtures::git_runner());
    let mut rt = git_runtime(&runner);
    // `2` opens the Log tab.
    press(&mut rt, Key::Text("2".into()));
    settle(&mut rt);
    assert_eq!(rt.state.git.tab(), git::Tab::Log);
    assert!(ran(&runner, &Command::git_log()));
    let log = vcs::parse_git_log(fixtures::GIT_LOG);
    click(&mut rt, "git-checkout-1a2b3c4");
    settle(&mut rt);
    let checkout = Command::git_checkout(&log[0].hash);
    assert!(ran(&runner, &checkout));
    assert_eq!(
        checkout.args,
        [
            "switch",
            "--detach",
            "--end-of-options",
            log[0].hash.as_str()
        ]
    );
    // Down then Enter checks out the second commit; `y` copies its hash.
    press(&mut rt, Key::Down);
    assert_eq!(rt.state.git.row(), 1);
    assert_eq!(
        rt.state.git.copy_text(1).as_deref(),
        Some(log[1].hash.as_str())
    );
    press(&mut rt, Key::Enter);
    settle(&mut rt);
    assert!(ran(&runner, &Command::git_checkout(&log[1].hash)));
    // Revert asks first.
    click(&mut rt, "git-revert-9f8e7d6");
    confirm(&mut rt, &runner, "Revert 9f8e7d6 Add the parser?");
    assert!(ran(&runner, &Command::git_revert(&log[1].hash)));
    assert_clean(&rt);
}

#[test]
fn branches_switch_and_create() {
    let runner: Runner = Arc::new(fixtures::git_runner());
    let mut rt = git_runtime(&runner);
    open_tab(&mut rt, git::Tab::Branches);
    let tree = rt.accessibility_json();
    assert_eq!(
        name(&tree, "git-branch-main").as_deref(),
        Some("● main → origin/main")
    );
    click(&mut rt, "git-switch-feature/lexer");
    settle(&mut rt);
    assert!(ran(&runner, &Command::git_switch("feature/lexer")));
    click(&mut rt, "git-branch-create-input");
    for ch in "fix".chars() {
        press(&mut rt, Key::Text(ch.to_string()));
    }
    click(&mut rt, "git-branch-create");
    settle(&mut rt);
    assert!(ran(&runner, &Command::git_create_branch("fix")));
    assert_eq!(rt.state.git.branch_name.text, "");
    assert_clean(&rt);
}

#[test]
fn a_branch_name_that_starts_with_a_dash_is_refused() {
    let runner: Runner = Arc::new(FakeRunner::new(Vcs::Git).answer(
        Vcs::Git,
        &["branch"],
        Output::ok("*\tmain\t\n \t--orphan=x\t\n"),
    ));
    let mut rt = git_runtime(&runner);
    open_tab(&mut rt, git::Tab::Branches);
    click(&mut rt, "git-switch---orphan=x");
    settle(&mut rt);
    assert!(
        !runner.commands().iter().any(|c| c.args[0] == "switch"),
        "no switch runs"
    );
    assert!(
        rt.state
            .git
            .error()
            .is_some_and(|e| e.contains("starts with '-'"))
    );
    assert!(by_key(&rt.accessibility_json(), "git-error").is_some());
    assert_clean(&rt);
}

#[test]
fn the_tab_scenes_draw_with_strict_memos() {
    let scenes: [(Scene, &str); 3] = [
        (git::scenes::git_log, "git-commit-1a2b3c4"),
        (git::scenes::git_stash, "git-stash-0"),
        (git::scenes::git_branches, "git-branch-feature/lexer"),
    ];
    for (scene, key) in scenes {
        let mut rt = runtime(scene);
        rt.frame(DT);
        assert!(by_key(&rt.accessibility_json(), key).is_some(), "{key}");
        assert!(rt.state.git.error().is_none());
        assert_clean(&rt);
    }
}
