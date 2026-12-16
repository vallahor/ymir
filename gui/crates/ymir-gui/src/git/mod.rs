//! The Git and jj panel: the changes of the working folder, the diff of a file, hunk staging,
//! the commit (Git) or describe and new change (jj). The wire has no method for these, so
//! `git` and `jj` run as child processes on a worker thread; it sends what it read back over a
//! channel and wakes the window. The view and `poll` never run a command.

pub mod scenes;
mod view;

use std::path::PathBuf;
use std::sync::Arc;
use std::sync::mpsc::{self, Receiver, Sender};

use rune::{Chord, Key, KeyEvent, TextEdit, Tx, Waker};
use rune_kit::diff::DiffState;
use ymir_wire::vcs::{
    self, ApplyTo, Branch, Change, Command, FilePatch, GitCommit, GitStatus, JjLogEntry, JjStatus,
    ProcessRunner, Remote, Runner, StashEntry, StashOp, Vcs,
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

/// A tab of the Git panel; jj shows the changes only.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Tab {
    #[default]
    Changes,
    Log,
    Branches,
    Stash,
}

impl Tab {
    pub const ALL: [Tab; 4] = [Tab::Changes, Tab::Log, Tab::Branches, Tab::Stash];

    /// The key of its segment in the tab control.
    pub fn id(self) -> &'static str {
        match self {
            Tab::Changes => "git-tab-changes",
            Tab::Log => "git-tab-log",
            Tab::Branches => "git-tab-branches",
            Tab::Stash => "git-tab-stash",
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            Tab::Changes => "Changes",
            Tab::Log => "Log",
            Tab::Branches => "Branches",
            Tab::Stash => "Stash",
        }
    }

    /// The tab of key `1`-`4`.
    fn from_digit(typed: &str) -> Option<Tab> {
        let index: usize = typed.parse().ok()?;
        Tab::ALL.get(index.checked_sub(1)?).copied()
    }
}

/// What a refresh read.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Snapshot {
    Git {
        status: GitStatus,
        staged: Vec<FilePatch>,
        unstaged: Vec<FilePatch>,
        /// Read on the Log tab only, as the two lists below on their tabs.
        log: Vec<GitCommit>,
        branches: Vec<Branch>,
        stashes: Vec<StashEntry>,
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
    /// Puts the file back: the work tree (unstaged), index and work tree (staged), or removes it
    /// (untracked). `old_path`: the old path of a staged rename, which comes back.
    Discard {
        area: Area,
        path: String,
        old_path: Option<String>,
    },
    /// `git apply --reverse` of the patch of one unstaged hunk.
    DiscardHunk(String),
    Remote(Vcs, Remote),
    StashPush(String),
    /// Pops or drops `stash@{index}` when it is still the commit `hash`.
    Stash {
        op: StashOp,
        index: usize,
        hash: String,
    },
    Checkout(String),
    Revert(String),
    Switch(String),
    CreateBranch(String),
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
            Action::StageHunk(patch) => Command::git_apply(patch, ApplyTo::Index, false),
            Action::UnstageHunk(patch) => Command::git_apply(patch, ApplyTo::Index, true),
            Action::Commit(message) => Command::git_commit(message),
            Action::Describe(message) => Command::jj_describe(message),
            Action::NewChange => Command::jj_new(),
            Action::Discard {
                area,
                path,
                old_path,
            } => {
                let mut paths = vec![path.as_str()];
                paths.extend(old_path.as_deref());
                match area {
                    Area::Unstaged => Command::git_discard(&paths, false),
                    Area::Staged => Command::git_discard(&paths, true),
                    Area::Untracked => Command::git_clean(path),
                    Area::WorkingCopy => return None,
                }
            }
            Action::DiscardHunk(patch) => Command::git_apply(patch, ApplyTo::WorkTree, true),
            Action::Remote(vcs, remote) => return Command::remote(*vcs, *remote),
            Action::StashPush(message) => Command::git_stash_push(message),
            Action::Stash { op, index, .. } => Command::git_stash(*op, *index),
            Action::Checkout(hash) => Command::git_checkout(hash),
            Action::Revert(hash) => Command::git_revert(hash),
            Action::Switch(branch) => Command::git_switch(branch),
            Action::CreateBranch(name) => Command::git_create_branch(name),
        })
    }
    /// Refuses an action whose target changed since the dialog asked: a stash that is no longer
    /// at its place in the list (an agent or the CLI pushed or dropped one).
    fn check_target(&self, runner: &dyn Runner, root: &std::path::Path) -> Result<(), String> {
        let Action::Stash { index, hash, .. } = self else {
            return Ok(());
        };
        let now = run(runner, root, &Command::git_stash_hash(*index)).unwrap_or_default();
        if now.trim() == hash {
            return Ok(());
        }
        Err(format!(
            "{} changed while the dialog was open: nothing was done",
            vcs::stash_name(*index)
        ))
    }
}

/// A destructive action that waits for a yes in the confirm dialog.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Confirm {
    /// `new_file`: a staged new file, which the discard deletes from the disk.
    Discard {
        area: Area,
        path: String,
        old_path: Option<String>,
        new_file: bool,
    },
    DiscardHunk {
        path: String,
        patch: String,
    },
    Stash {
        op: StashOp,
        stash: StashEntry,
    },
    Revert {
        commit: GitCommit,
    },
}

impl Confirm {
    pub fn title(&self) -> String {
        match self {
            Confirm::Discard {
                area: Area::Untracked,
                path,
                ..
            } => format!("Delete the untracked file {path}?"),
            Confirm::Discard {
                path,
                new_file: true,
                ..
            } => format!("Delete the new file {path}?"),
            Confirm::Discard {
                path,
                old_path: Some(old),
                ..
            } => format!("Discard the rename of {old} to {path}?"),
            Confirm::Discard { path, .. } => format!("Discard the changes to {path}?"),
            Confirm::DiscardHunk { path, .. } => format!("Discard this hunk of {path}?"),
            Confirm::Stash { op, stash } => format!(
                "{} {}: {}?",
                op.label(),
                vcs::stash_name(stash.index),
                stash.message
            ),
            Confirm::Revert { commit } => format!("Revert {} {}?", commit.short, commit.subject),
        }
    }

    pub fn yes_label(&self) -> &'static str {
        match self {
            Confirm::Discard {
                area: Area::Untracked,
                ..
            }
            | Confirm::Discard { new_file: true, .. } => "Delete",
            Confirm::Discard { .. } | Confirm::DiscardHunk { .. } => "Discard",
            Confirm::Stash { op, .. } => op.label(),
            Confirm::Revert { .. } => "Revert",
        }
    }

    fn action(self) -> Action {
        match self {
            Confirm::Discard {
                area,
                path,
                old_path,
                ..
            } => Action::Discard {
                area,
                path,
                old_path,
            },
            Confirm::DiscardHunk { patch, .. } => Action::DiscardHunk(patch),
            Confirm::Stash { op, stash } => Action::Stash {
                op,
                index: stash.index,
                hash: stash.hash,
            },
            Confirm::Revert { commit } => Action::Revert(commit.hash),
        }
    }
}

/// The result of a fetch, pull or push, until the user closes it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Banner {
    pub remote: Remote,
    pub error: Option<String>,
}

impl Banner {
    pub fn text(&self) -> String {
        match &self.error {
            None => format!("{} finished", self.remote.label()),
            Some(error) => format!("{} failed: {error}", self.remote.label()),
        }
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

/// Reads the folder: the status and diffs, and the list of `tab` (Git), or the status, log and
/// diff (jj). Blocks: call it on the worker, or in a scene with a `FakeRunner`.
pub fn load(runner: &dyn Runner, root: &std::path::Path, tab: Tab) -> Result<Snapshot, String> {
    match runner.vcs(root) {
        Vcs::Git => {
            let status = vcs::parse_git_status(&run(runner, root, &Command::git_status())?);
            let unstaged = run_patch(runner, root, &Command::git_diff(false))?;
            let staged = run_patch(runner, root, &Command::git_diff(true))?;
            let log = match tab {
                // A branch without a commit has no log: `git log` fails, the list is empty.
                Tab::Log => {
                    vcs::parse_git_log(&run(runner, root, &Command::git_log()).unwrap_or_default())
                }
                _ => Vec::new(),
            };
            let branches = match tab {
                Tab::Branches => vcs::parse_branches(&run(runner, root, &Command::git_branches())?),
                _ => Vec::new(),
            };
            let stashes = match tab {
                Tab::Stash => {
                    vcs::parse_stash_list(&run(runner, root, &Command::git_stash_list())?)
                }
                _ => Vec::new(),
            };
            Ok(Snapshot::Git {
                status,
                staged,
                unstaged,
                log,
                branches,
                stashes,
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

fn work(runner: &dyn Runner, root: &std::path::Path, action: Action, tab: Tab) -> Finished {
    let failed = action.check_target(runner, root).err().or_else(|| {
        action
            .command()
            .and_then(|command| run(runner, root, &command).err())
    });
    Finished {
        action,
        failed,
        snapshot: load(runner, root, tab),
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
    /// The message of the next stash.
    pub stash_message: TextEdit,
    /// The name of the next branch.
    pub branch_name: TextEdit,
    tab: Tab,
    /// The selected row of the list of the tab (Log, Branches, Stash).
    row: usize,
    confirm: Option<Confirm>,
    banner: Option<Banner>,
    error: Option<String>,
    /// Actions sent to the worker and not back yet.
    pending: usize,
    /// The action on the worker.
    running: Option<Action>,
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
            stash_message: TextEdit::new(""),
            branch_name: TextEdit::new(""),
            tab: Tab::Changes,
            row: 0,
            confirm: None,
            banner: None,
            error: None,
            pending: 0,
            running: None,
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

    /// The status text of the running action: the remote operation, or a generic one.
    pub fn progress(&self) -> Option<&'static str> {
        match &self.running {
            Some(Action::Remote(_, remote)) => Some(remote.progress()),
            _ if self.busy() => Some("Working…"),
            _ => None,
        }
    }

    pub fn tab(&self) -> Tab {
        self.tab
    }

    pub fn row(&self) -> usize {
        self.row
    }

    pub fn confirm(&self) -> Option<&Confirm> {
        self.confirm.as_ref()
    }

    pub fn banner(&self) -> Option<&Banner> {
        self.banner.as_ref()
    }

    pub fn dismiss_banner(&mut self) {
        self.banner = None;
    }

    /// The tabs of the tool: Git has all, jj only the changes.
    pub fn tabs(&self) -> &'static [Tab] {
        match self.snapshot.as_ref().map(Snapshot::vcs) {
            Some(Vcs::Git) => &Tab::ALL,
            _ => &[],
        }
    }

    /// Shows `tab` and reads its list.
    pub fn set_tab(&mut self, tab: Tab) {
        if self.tab == tab || !self.tabs().contains(&tab) {
            return;
        }
        self.tab = tab;
        self.row = 0;
        self.perform(Action::Refresh);
    }

    pub fn select_row(&mut self, row: usize) {
        self.row = row.min(self.row_count().saturating_sub(1));
    }

    fn row_count(&self) -> usize {
        match self.tab {
            Tab::Log => self.log().len(),
            Tab::Branches => self.branches().len(),
            Tab::Stash => self.stashes().len(),
            Tab::Changes => 0,
        }
    }

    /// The lists of the Log, Branches and Stash tabs; empty before a Git read.
    fn log(&self) -> &[GitCommit] {
        match &self.snapshot {
            Some(Snapshot::Git { log, .. }) => log,
            _ => &[],
        }
    }

    fn branches(&self) -> &[Branch] {
        match &self.snapshot {
            Some(Snapshot::Git { branches, .. }) => branches,
            _ => &[],
        }
    }

    fn stashes(&self) -> &[StashEntry] {
        match &self.snapshot {
            Some(Snapshot::Git { stashes, .. }) => stashes,
            _ => &[],
        }
    }

    fn commit_at(&self, row: usize) -> Option<&GitCommit> {
        self.log().get(row)
    }

    fn branch_at(&self, row: usize) -> Option<&Branch> {
        self.branches().get(row)
    }

    fn stash_at(&self, row: usize) -> Option<&StashEntry> {
        self.stashes().get(row)
    }

    /// Opens the confirm dialog of `confirm`; nothing runs before its yes.
    pub fn ask(&mut self, confirm: Confirm) {
        if !self.busy() {
            self.confirm = Some(confirm);
        }
    }

    pub fn cancel_confirm(&mut self) {
        self.confirm = None;
    }

    /// Runs the action the confirm dialog asked about.
    pub fn confirm_yes(&mut self) {
        if let Some(confirm) = self.confirm.take() {
            self.perform(confirm.action());
        }
    }

    /// Asks to discard `path` of `area`; jj has no discard of a file here. The dialog tells a
    /// staged rename (its old path comes back) and a staged new file (it is deleted).
    pub fn ask_discard(&mut self, area: Area, path: &str) {
        if area == Area::WorkingCopy {
            return;
        }
        let staged = match (&self.snapshot, area) {
            (Some(Snapshot::Git { status, .. }), Area::Staged) => status
                .staged()
                .find(|(e, _)| e.path == path)
                .map(|(e, change)| (e.orig_path.clone(), change)),
            _ => None,
        };
        let (old_path, new_file) = match staged {
            Some((orig, Change::Renamed)) => (orig, false),
            Some((_, Change::Added)) => (None, true),
            _ => (None, false),
        };
        self.ask(Confirm::Discard {
            area,
            path: path.to_owned(),
            old_path,
            new_file,
        });
    }

    /// Asks to discard hunk `index` of the selected unstaged file.
    pub fn ask_discard_hunk(&mut self, index: usize) {
        let Some((Area::Unstaged, path)) = self.selected() else {
            return;
        };
        let path = path.to_owned();
        if let Some(patch) = self.selected_patch().and_then(|p| p.hunk_patch(index)) {
            self.ask(Confirm::DiscardHunk { path, patch });
        }
    }

    /// Asks to pop or drop the stash with commit `hash`.
    pub fn ask_stash(&mut self, op: StashOp, hash: &str) {
        if let Some(stash) = self.stashes().iter().find(|s| s.hash == hash).cloned() {
            self.ask(Confirm::Stash { op, stash });
        }
    }

    /// Asks to revert the log commit `hash`.
    pub fn ask_revert(&mut self, hash: &str) {
        if let Some(commit) = self.log().iter().find(|c| c.hash == hash).cloned() {
            self.ask(Confirm::Revert { commit });
        }
    }

    /// Fetch, pull or push; the banner tells the result.
    pub fn remote(&mut self, remote: Remote) {
        let Some(vcs) = self.snapshot.as_ref().map(Snapshot::vcs) else {
            return;
        };
        if Command::remote(vcs, remote).is_some() && !self.busy() {
            self.banner = None;
            self.perform(Action::Remote(vcs, remote));
        }
    }

    /// Stashes the changes with the stash message.
    pub fn stash_push(&mut self) {
        if matches!(self.snapshot, Some(Snapshot::Git { .. })) {
            let message = self.stash_message.text.trim().to_owned();
            self.perform(Action::StashPush(message));
        }
    }

    /// Checks out the log commit `hash`.
    pub fn checkout(&mut self, hash: &str) {
        if self.log().iter().any(|c| c.hash == hash) {
            self.perform(Action::Checkout(hash.to_owned()));
        }
    }

    /// Switches to the local branch `name`. A name that starts with `-` is refused: git could
    /// read it as an option.
    pub fn switch_branch(&mut self, name: &str) {
        if name.starts_with('-') {
            self.error = Some(format!(
                "Cannot switch to {name}: a branch name that starts with '-' reads as an option"
            ));
            return;
        }
        if self.branches().iter().any(|b| b.name == name && !b.current) {
            self.perform(Action::Switch(name.to_owned()));
        }
    }

    pub fn create_branch(&mut self) {
        let name = self.branch_name.text.trim().to_owned();
        if !name.is_empty() {
            self.perform(Action::CreateBranch(name));
        }
    }

    /// What `y` and the copy buttons copy for row `row` of the tab: the hash, the branch name or
    /// the stash name.
    pub fn copy_text(&self, row: usize) -> Option<String> {
        match self.tab {
            Tab::Changes => None,
            Tab::Log => self.commit_at(row).map(|c| c.hash.clone()),
            Tab::Branches => self.branch_at(row).map(|b| b.name.clone()),
            Tab::Stash => self.stash_at(row).map(|s| vcs::stash_name(s.index)),
        }
    }

    /// The panel's keys while it is open: `1`-`4` tabs, `j`/`k`/Up/Down move, Enter opens the
    /// row, `d` discards or drops, `s` stashes, `c` and Cmd+Enter commit, `y` copies, Esc closes
    /// the dialog or the banner. Typing in a text field keeps its letters.
    pub fn key(&mut self, ev: &KeyEvent, tx: &mut Tx) -> bool {
        if matches!(ev.key, Key::Escape) {
            return self.confirm.take().is_some() || self.banner.take().is_some();
        }
        if self.confirm.is_some() {
            return false;
        }
        if Chord::parse("mod+enter").is_ok_and(|chord| chord.matches_tx(ev, tx)) {
            self.submit_message();
            return true;
        }
        if ev.mods.cmd || ev.mods.ctrl || ev.mods.alt || tx.text_focused() {
            return false;
        }
        let row = self.row;
        match (&ev.key, self.tab) {
            (Key::Up, Tab::Log | Tab::Branches | Tab::Stash) => {
                self.select_row(row.saturating_sub(1));
            }
            (Key::Down, Tab::Log | Tab::Branches | Tab::Stash) => self.select_row(row + 1),
            (Key::Enter, Tab::Log) => {
                if let Some(hash) = self.commit_at(row).map(|c| c.hash.clone()) {
                    self.checkout(&hash);
                }
            }
            (Key::Enter, Tab::Branches) => {
                if let Some(name) = self.branch_at(row).map(|b| b.name.clone()) {
                    self.switch_branch(&name);
                }
            }
            (Key::Enter, Tab::Stash) => self.ask_stash_at(StashOp::Pop, row),
            (Key::Text(typed), tab) => match (typed.as_str(), tab) {
                ("j", Tab::Log | Tab::Branches | Tab::Stash) => self.select_row(row + 1),
                ("k", Tab::Log | Tab::Branches | Tab::Stash) => {
                    self.select_row(row.saturating_sub(1));
                }
                ("d", Tab::Changes) => match self.selected.clone() {
                    Some((area, path)) => self.ask_discard(area, &path),
                    None => return false,
                },
                ("d", Tab::Stash) => self.ask_stash_at(StashOp::Drop, row),
                ("s", _) => self.stash_push(),
                ("c", Tab::Changes) => self.submit_message(),
                ("y", _) => match self.copy_text(row) {
                    Some(text) => tx.copy(text),
                    None => return false,
                },
                (digit, _) => match Tab::from_digit(digit) {
                    Some(tab) if self.tabs().contains(&tab) => self.set_tab(tab),
                    _ => return false,
                },
            },
            _ => return false,
        }
        true
    }

    fn ask_stash_at(&mut self, op: StashOp, row: usize) {
        if let Some(hash) = self.stash_at(row).map(|s| s.hash.clone()) {
            self.ask_stash(op, &hash);
        }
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
        let (runner, root, waker, tab) = (
            Arc::clone(&self.runner),
            self.root.clone(),
            self.waker.clone(),
            self.tab,
        );
        let action_copy = action.clone();
        let spawned = std::thread::Builder::new()
            .name("ymir-gui-vcs".into())
            .spawn(move || {
                if sender
                    .send(work(runner.as_ref(), &root, action, tab))
                    .is_ok()
                    && let Some(waker) = waker
                {
                    waker();
                }
            });
        match spawned {
            Ok(_) => {
                self.pending += 1;
                self.running = Some(action_copy);
            }
            Err(error) => self.error = Some(format!("cannot start git: {error}")),
        }
    }

    /// Reads the folder now, on this thread: for scenes, with a `FakeRunner`.
    pub fn load_now(&mut self) {
        let action = Action::Refresh;
        let finished = work(self.runner.as_ref(), &self.root, action, self.tab);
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
        if self.pending == 0 {
            self.running = None;
        }
        changed
    }

    fn finish(&mut self, f: Finished) {
        if f.failed.is_none() {
            match f.action {
                Action::Commit(_) | Action::Describe(_) => self.message = TextEdit::new(""),
                Action::StashPush(_) => self.stash_message = TextEdit::new(""),
                Action::CreateBranch(_) => self.branch_name = TextEdit::new(""),
                _ => {}
            }
        }
        // A remote operation tells its result in the banner, not as an error.
        let failed = match f.action {
            Action::Remote(_, remote) => {
                self.banner = Some(Banner {
                    remote,
                    error: f.failed,
                });
                None
            }
            _ => f.failed,
        };
        match f.snapshot {
            Ok(snapshot) => {
                self.error = failed;
                self.snapshot = Some(snapshot);
            }
            Err(error) => self.error = Some(failed.unwrap_or(error)),
        }
        self.row = self.row.min(self.row_count().saturating_sub(1));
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
