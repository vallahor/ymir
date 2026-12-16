//! The Git and jj panel: the changes of the working folder, the diff of a file, hunk staging,
//! the commit (Git) or describe and new change (jj). The wire has no method for these, so
//! `git` and `jj` run as child processes on a worker thread; it sends what it read back over a
//! channel and wakes the window. The view and `poll` never run a command.

pub mod scenes;
mod view;

use std::path::PathBuf;
use std::sync::Arc;
use std::sync::mpsc::{self, Receiver, Sender};

use rune::{TextEdit, Waker};
use rune_kit::diff::DiffState;
use ymir_wire::vcs::{
    self, Command, FilePatch, GitStatus, JjLogEntry, JjStatus, ProcessRunner, Runner, Vcs,
};

pub use view::{panel, toggle};

/// A list of the panel.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Area {
    Staged,
    Unstaged,
    Untracked,
    /// The files of the jj working copy change.
    WorkingCopy,
}

impl Area {
    pub fn key(self) -> &'static str {
        match self {
            Area::Staged => "staged",
            Area::Unstaged => "unstaged",
            Area::Untracked => "untracked",
            Area::WorkingCopy => "working-copy",
        }
    }

    pub fn title(self) -> &'static str {
        match self {
            Area::Staged => "Staged",
            Area::Unstaged => "Unstaged",
            Area::Untracked => "Untracked",
            Area::WorkingCopy => "Working copy",
        }
    }
}

/// What a refresh read.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Snapshot {
    Git {
        status: GitStatus,
        staged: Vec<FilePatch>,
        unstaged: Vec<FilePatch>,
    },
    Jj {
        status: JjStatus,
        log: Vec<JjLogEntry>,
        diff: Vec<FilePatch>,
    },
}

impl Snapshot {
    pub fn vcs(&self) -> Vcs {
        match self {
            Snapshot::Git { .. } => Vcs::Git,
            Snapshot::Jj { .. } => Vcs::Jj,
        }
    }

    /// The patch of `path` in `area`; `None` for an untracked file or a file without hunks.
    pub fn patch(&self, area: Area, path: &str) -> Option<&FilePatch> {
        let patches = match (self, area) {
            (Snapshot::Git { staged, .. }, Area::Staged) => staged,
            (Snapshot::Git { unstaged, .. }, Area::Unstaged) => unstaged,
            (Snapshot::Jj { diff, .. }, Area::WorkingCopy) => diff,
            _ => return None,
        };
        patches.iter().find(|p| p.path == path)
    }

    /// The first file of the first list that has one.
    fn first_file(&self) -> Option<(Area, String)> {
        match self {
            Snapshot::Git { status, .. } => status
                .unstaged()
                .map(|(e, _)| (Area::Unstaged, e.path.clone()))
                .chain(status.staged().map(|(e, _)| (Area::Staged, e.path.clone())))
                .next(),
            Snapshot::Jj { status, .. } => status
                .files
                .first()
                .map(|f| (Area::WorkingCopy, f.path.clone())),
        }
    }

    fn has(&self, area: Area, path: &str) -> bool {
        match (self, area) {
            (Snapshot::Git { status, .. }, Area::Staged) => {
                status.staged().any(|(e, _)| e.path == path)
            }
            (Snapshot::Git { status, .. }, Area::Unstaged) => {
                status.unstaged().any(|(e, _)| e.path == path)
            }
            (Snapshot::Git { status, .. }, Area::Untracked) => {
                status.untracked.iter().any(|p| p == path)
            }
            (Snapshot::Jj { status, .. }, Area::WorkingCopy) => {
                status.files.iter().any(|f| f.path == path)
            }
            _ => false,
        }
    }
}

/// What the panel asks the worker to do; every action reads the folder again after it runs.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Action {
    Refresh,
    StageFile(String),
    /// The paths of one file: a rename gives the new and the old path. `unborn`: the branch has
    /// no commit yet.
    UnstageFile {
        paths: Vec<String>,
        unborn: bool,
    },
    /// `git apply --cached` of the patch of one hunk.
    StageHunk(String),
    /// `git apply --cached --reverse` of the patch of one staged hunk.
    UnstageHunk(String),
    Commit(String),
    Describe(String),
    NewChange,
}

impl Action {
    /// The command it runs before the refresh.
    pub fn command(&self) -> Option<Command> {
        Some(match self {
            Action::Refresh => return None,
            Action::StageFile(path) => Command::git_stage(path),
            Action::UnstageFile { paths, unborn } => {
                let paths: Vec<&str> = paths.iter().map(String::as_str).collect();
                Command::git_unstage(&paths, *unborn)
            }
            Action::StageHunk(patch) => Command::git_apply(patch, false),
            Action::UnstageHunk(patch) => Command::git_apply(patch, true),
            Action::Commit(message) => Command::git_commit(message),
            Action::Describe(message) => Command::jj_describe(message),
            Action::NewChange => Command::jj_new(),
        })
    }

    /// Whether a success empties the message box.
    fn takes_message(&self) -> bool {
        matches!(self, Action::Commit(_) | Action::Describe(_))
    }
}

/// What the worker sends back.
struct Finished {
    action: Action,
    /// The error of the action's command.
    failed: Option<String>,
    snapshot: Result<Snapshot, String>,
}

/// Runs `command`; its output, or the error text.
fn run(runner: &dyn Runner, root: &std::path::Path, command: &Command) -> Result<String, String> {
    runner.run(root, command).into_result(command)
}

/// Runs a diff command; its files, or the error text.
fn run_patch(
    runner: &dyn Runner,
    root: &std::path::Path,
    command: &Command,
) -> Result<Vec<FilePatch>, String> {
    let output = runner.run(root, command).check(command)?;
    Ok(vcs::parse_patch_output(&output))
}

/// Reads the folder: the status and diffs (Git), or the status, log and diff (jj). Blocks: call
/// it on the worker, or in a scene with a `FakeRunner`.
pub fn load(runner: &dyn Runner, root: &std::path::Path) -> Result<Snapshot, String> {
    match runner.vcs(root) {
        Vcs::Git => {
            let status = vcs::parse_git_status(&run(runner, root, &Command::git_status())?);
            let unstaged = run_patch(runner, root, &Command::git_diff(false))?;
            let staged = run_patch(runner, root, &Command::git_diff(true))?;
            Ok(Snapshot::Git {
                status,
                staged,
                unstaged,
            })
        }
        Vcs::Jj => {
            let status = vcs::parse_jj_status(&run(runner, root, &Command::jj_status())?);
            let log = vcs::parse_jj_log(&run(runner, root, &Command::jj_log())?);
            let diff = run_patch(runner, root, &Command::jj_diff())?;
            Ok(Snapshot::Jj { status, log, diff })
        }
    }
}

fn work(runner: &dyn Runner, root: &std::path::Path, action: Action) -> Finished {
    let failed = action
        .command()
        .and_then(|command| run(runner, root, &command).err());
    Finished {
        action,
        failed,
        snapshot: load(runner, root),
    }
}

pub struct GitPanel {
    pub open: bool,
    runner: Arc<dyn Runner>,
    root: PathBuf,
    snapshot: Option<Snapshot>,
    selected: Option<(Area, String)>,
    /// The diff of the selected file.
    pub diff: DiffState,
    /// The commit message (Git) or the description (jj).
    pub message: TextEdit,
    error: Option<String>,
    /// Actions sent to the worker and not back yet.
    pending: usize,
    waker: Option<Waker>,
    channel: Option<(Sender<Finished>, Receiver<Finished>)>,
}

impl GitPanel {
    pub fn new(runner: Arc<dyn Runner>, root: impl Into<PathBuf>) -> GitPanel {
        GitPanel {
            open: false,
            runner,
            root: root.into(),
            snapshot: None,
            selected: None,
            diff: DiffState::default(),
            message: TextEdit::new(""),
            error: None,
            pending: 0,
            waker: None,
            channel: None,
        }
    }

    /// The panel of the app: `git` and `jj` processes in `root`.
    pub fn process(root: impl Into<PathBuf>) -> GitPanel {
        GitPanel::new(Arc::new(ProcessRunner), root)
    }

    pub fn set_waker(&mut self, waker: Waker) {
        self.waker = Some(waker);
    }

    pub fn snapshot(&self) -> Option<&Snapshot> {
        self.snapshot.as_ref()
    }

    pub fn selected(&self) -> Option<(Area, &str)> {
        self.selected.as_ref().map(|(a, p)| (*a, p.as_str()))
    }

    pub fn error(&self) -> Option<&str> {
        self.error.as_deref()
    }

    pub fn busy(&self) -> bool {
        self.pending > 0
    }

    /// Opens or closes the panel; the first open reads the folder.
    pub fn toggle(&mut self) {
        self.open = !self.open;
        if self.open && self.snapshot.is_none() && !self.busy() {
            self.perform(Action::Refresh);
        }
    }

    /// Sends `action` to a worker thread; one at a time, so two commands never share the index.
    pub fn perform(&mut self, action: Action) {
        if self.busy() {
            return;
        }
        let (sender, _) = self.channel.get_or_insert_with(mpsc::channel);
        let sender = sender.clone();
        let (runner, root, waker) = (
            Arc::clone(&self.runner),
            self.root.clone(),
            self.waker.clone(),
        );
        let spawned = std::thread::Builder::new()
            .name("ymir-gui-vcs".into())
            .spawn(move || {
                if sender.send(work(runner.as_ref(), &root, action)).is_ok()
                    && let Some(waker) = waker
                {
                    waker();
                }
            });
        match spawned {
            Ok(_) => self.pending += 1,
            Err(error) => self.error = Some(format!("cannot start git: {error}")),
        }
    }

    /// Reads the folder now, on this thread: for scenes, with a `FakeRunner`.
    pub fn load_now(&mut self) {
        let action = Action::Refresh;
        let finished = work(self.runner.as_ref(), &self.root, action);
        self.finish(finished);
    }

    /// Takes what the worker sent; never blocks. Whether anything changed.
    pub fn poll(&mut self) -> bool {
        let Some((_, receiver)) = &self.channel else {
            return false;
        };
        let finished: Vec<Finished> = receiver.try_iter().collect();
        let changed = !finished.is_empty();
        for f in finished {
            self.pending = self.pending.saturating_sub(1);
            self.finish(f);
        }
        changed
    }

    fn finish(&mut self, f: Finished) {
        if f.failed.is_none() && f.action.takes_message() {
            self.message = TextEdit::new("");
        }
        match f.snapshot {
            Ok(snapshot) => {
                self.error = f.failed;
                self.snapshot = Some(snapshot);
            }
            Err(error) => self.error = Some(f.failed.unwrap_or(error)),
        }
        let kept = self.selected.take().filter(|(area, path)| {
            self.snapshot
                .as_ref()
                .is_some_and(|snapshot| snapshot.has(*area, path))
        });
        self.selected = kept.or_else(|| self.snapshot.as_ref().and_then(Snapshot::first_file));
        self.show_diff();
    }

    pub fn select(&mut self, area: Area, path: &str) {
        self.selected = Some((area, path.to_owned()));
        self.show_diff();
    }

    /// The patch of the selected file.
    pub fn selected_patch(&self) -> Option<&FilePatch> {
        let (area, path) = self.selected.as_ref()?;
        self.snapshot.as_ref()?.patch(*area, path)
    }

    fn show_diff(&mut self) {
        let files = self
            .selected_patch()
            .map(|patch| rune_kit::diff::parse(&patch.text()))
            .unwrap_or_default();
        self.diff.set_files(files);
    }

    /// Stages (unstaged list) or unstages (staged list) hunk `index` of the selected file.
    pub fn toggle_hunk(&mut self, index: usize) {
        let Some((area, _)) = self.selected() else {
            return;
        };
        let Some(patch) = self.selected_patch().and_then(|p| p.hunk_patch(index)) else {
            return;
        };
        match area {
            Area::Unstaged => self.perform(Action::StageHunk(patch)),
            Area::Staged => self.perform(Action::UnstageHunk(patch)),
            Area::Untracked | Area::WorkingCopy => {}
        }
    }

    /// Whether the message can go: a message, no command running, and for Git a staged change.
    pub fn can_submit(&self) -> bool {
        if self.message.text.trim().is_empty() || self.busy() {
            return false;
        }
        match &self.snapshot {
            Some(Snapshot::Git { status, .. }) => status.staged().next().is_some(),
            Some(Snapshot::Jj { .. }) => true,
            None => false,
        }
    }

    /// Commits (Git) or describes the working copy change (jj) with the message.
    pub fn submit_message(&mut self) {
        if !self.can_submit() {
            return;
        }
        let message = self.message.text.trim().to_owned();
        match self.snapshot.as_ref().map(Snapshot::vcs) {
            Some(Vcs::Git) => self.perform(Action::Commit(message)),
            Some(Vcs::Jj) => self.perform(Action::Describe(message)),
            None => {}
        }
    }

    /// Takes the staged file `path` out of the index; a renamed file gets its old path back.
    pub fn unstage_file(&mut self, path: &str) {
        let Some(action) = self.unstage_action(path) else {
            return;
        };
        self.perform(action);
    }

    fn unstage_action(&self, path: &str) -> Option<Action> {
        let Some(Snapshot::Git { status, .. }) = &self.snapshot else {
            return None;
        };
        let entry = status.entries.iter().find(|e| e.path == path)?;
        let unborn = status.oid.is_none();
        let mut paths = vec![entry.path.clone()];
        if !unborn && let Some(orig) = &entry.orig_path {
            paths.push(orig.clone());
        }
        Some(Action::UnstageFile { paths, unborn })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ymir_wire::vcs::fixtures;

    #[test]
    fn unstaging_a_rename_restores_the_old_path() {
        let mut p = GitPanel::new(Arc::new(fixtures::git_runner()), "/project");
        p.load_now();
        assert_eq!(
            p.unstage_action("src/new name.rs"),
            Some(Action::UnstageFile {
                paths: vec!["src/new name.rs".into(), "src/old.rs".into()],
                unborn: false
            })
        );
    }

    #[test]
    fn a_message_does_not_go_with_nothing_staged() {
        let runner = vcs::FakeRunner::new(Vcs::Git).answer(
            Vcs::Git,
            &["status"],
            vcs::Output::ok("# branch.oid abc\n# branch.head main\n? a.txt\n"),
        );
        let mut p = GitPanel::new(Arc::new(runner), "/project");
        p.load_now();
        p.message = TextEdit::new("Commit");
        assert!(!p.can_submit());
        p.submit_message();
        assert!(!p.busy());
    }

    #[test]
    fn a_load_selects_the_first_change_and_shows_its_diff() {
        let mut p = GitPanel::new(Arc::new(fixtures::git_runner()), "/project");
        p.load_now();
        assert_eq!(p.selected(), Some((Area::Unstaged, "src/lib.rs")));
        assert_eq!(p.diff.files().len(), 1);
        assert_eq!(p.diff.files()[0].hunks.len(), 2);
        p.select(Area::Untracked, "notes.txt");
        assert!(p.diff.files().is_empty());
    }

    #[test]
    fn a_failed_status_shows_its_error() {
        let runner = vcs::FakeRunner::new(Vcs::Git).answer(
            Vcs::Git,
            &["status"],
            vcs::Output::failed("fatal: not a git repository"),
        );
        let mut p = GitPanel::new(Arc::new(runner), "/tmp");
        p.load_now();
        assert_eq!(p.error(), Some("fatal: not a git repository"));
        assert!(p.snapshot().is_none());
    }
}
