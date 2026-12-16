//! The scenes of the panel: fixture outputs of `git` and `jj`, no repository and no process.

use std::sync::Arc;

use ymir_wire::Transport;
use ymir_wire::vcs::{FakeRunner, fixtures};

use super::{Area, GitPanel, Tab};
use crate::State;

fn open<T: Transport>(s: &mut State<T>, runner: FakeRunner) {
    open_tab(s, runner, Tab::Changes);
}

fn open_tab<T: Transport>(s: &mut State<T>, runner: FakeRunner, tab: Tab) {
    crate::scene_sessions(s);
    s.git = GitPanel::new(Arc::new(runner), "/project");
    s.git.open = true;
    s.git.tab = tab;
    s.git.load_now();
}

/// The Log tab: two commits with Checkout, Copy hash and Revert.
pub fn git_log<T: Transport>(s: &mut State<T>) {
    open_tab(s, fixtures::git_runner(), Tab::Log);
}

/// The Stash tab: the message field and two stashes with Pop and Drop.
pub fn git_stash<T: Transport>(s: &mut State<T>) {
    open_tab(s, fixtures::git_runner(), Tab::Stash);
}

/// The Branches tab: the new branch field, the current `main` and a second branch.
pub fn git_branches<T: Transport>(s: &mut State<T>) {
    open_tab(s, fixtures::git_runner(), Tab::Branches);
}

/// Staged, unstaged and untracked files; the unstaged `src/lib.rs` is selected.
pub fn git<T: Transport>(s: &mut State<T>) {
    open(s, fixtures::git_runner());
}

/// The staged `README.md`, with its hunk and the Unstage hunk button.
pub fn git_hunks<T: Transport>(s: &mut State<T>) {
    open(s, fixtures::git_runner());
    s.git.select(Area::Staged, "README.md");
}

/// A jj working copy change, the log and the bookmarks.
pub fn jj<T: Transport>(s: &mut State<T>) {
    open(s, fixtures::jj_runner());
}
