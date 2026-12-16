//! The scenes of the panel: fixture outputs of `git` and `jj`, no repository and no process.

use std::sync::Arc;

use ymir_wire::Transport;
use ymir_wire::vcs::{FakeRunner, fixtures};

use super::{Area, GitPanel};
use crate::State;

fn open<T: Transport>(s: &mut State<T>, runner: FakeRunner) {
    crate::scene_sessions(s);
    s.git = GitPanel::new(Arc::new(runner), "/project");
    s.git.open = true;
    s.git.load_now();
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
