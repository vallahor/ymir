//! What the sidebar holds beside the session list: the sessions moved to the Trash, the subagents
//! of each session, the worktrees of the project and the sessions the host keeps open. The
//! requests go out through `Client::call`; their replies and `subagent.updated` come back as
//! `Extra`s that `Roster::apply` reads, with no I/O.

use std::collections::{HashMap, HashSet};

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::client::{Client, Extra};
use crate::sessions::Sessions;
use crate::transport::{Transport, TransportError};
use crate::types::{EventType, Method, Session};

/// Which sessions the sidebar lists.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Filter {
    #[default]
    Sessions,
    Trash,
}

impl Filter {
    pub const ALL: [Filter; 2] = [Filter::Sessions, Filter::Trash];

    pub fn id(self) -> &'static str {
        match self {
            Filter::Sessions => "sessions",
            Filter::Trash => "trash",
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            Filter::Sessions => "Sessions",
            Filter::Trash => "Trash",
        }
    }

    pub fn parse(id: &str) -> Option<Filter> {
        Filter::ALL.into_iter().find(|filter| filter.id() == id)
    }
}

/// The actions of the menu of a session row.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SessionAction {
    Rename,
    Fork,
    Close,
    Trash,
    Untrash,
}

impl SessionAction {
    /// The actions of a listed session, in menu order.
    pub const LISTED: [SessionAction; 4] = [
        SessionAction::Rename,
        SessionAction::Fork,
        SessionAction::Close,
        SessionAction::Trash,
    ];

    pub fn id(self) -> &'static str {
        match self {
            SessionAction::Rename => "rename",
            SessionAction::Fork => "fork",
            SessionAction::Close => "close",
            SessionAction::Trash => "trash",
            SessionAction::Untrash => "untrash",
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            SessionAction::Rename => "Rename",
            SessionAction::Fork => "Fork",
            SessionAction::Close => "Close",
            SessionAction::Trash => "Move to Trash",
            SessionAction::Untrash => "Restore",
        }
    }
}

/// The actions on a subagent run.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SubagentAction {
    Pause,
    Resume,
    Cancel,
    Discard,
}

impl SubagentAction {
    pub const ALL: [SubagentAction; 4] = [
        SubagentAction::Pause,
        SubagentAction::Resume,
        SubagentAction::Cancel,
        SubagentAction::Discard,
    ];

    pub fn method(self) -> Method {
        match self {
            SubagentAction::Pause => Method::SubagentsPause,
            SubagentAction::Resume => Method::SubagentsResume,
            SubagentAction::Cancel => Method::SubagentsCancel,
            SubagentAction::Discard => Method::SubagentsDiscard,
        }
    }

    pub fn id(self) -> &'static str {
        match self {
            SubagentAction::Pause => "pause",
            SubagentAction::Resume => "resume",
            SubagentAction::Cancel => "cancel",
            SubagentAction::Discard => "discard",
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            SubagentAction::Pause => "Pause",
            SubagentAction::Resume => "Resume",
            SubagentAction::Cancel => "Cancel",
            SubagentAction::Discard => "Discard",
        }
    }

    /// Whether the action applies to `run`: a paused run resumes, a running one pauses, and only
    /// an ended run is discarded.
    pub fn offered(self, run: &SubagentInfo) -> bool {
        let ended = run.ended();
        match self {
            SubagentAction::Pause => !ended && !run.paused,
            SubagentAction::Resume => !ended && run.paused,
            SubagentAction::Cancel => !ended,
            SubagentAction::Discard => ended,
        }
    }
}

/// A destructive action that waits for the user to confirm it, keyed by the wire id it acts on
/// (the session, the worktree path or the subagent run). The wording follows the Zig GUI
/// (`ui/app/EndSession.zig`, `ui/app/git_panel.zig`, `ui/app/CleanupDialog.zig`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Confirm {
    /// Close the session, then move it to the Trash.
    Trash(String),
    /// End the session.
    Close(String),
    /// Remove the worktree at the path.
    RemoveWorktree(String),
    /// Merge the branch of the worktree at `path` into the main branch.
    MergeWorktree {
        path: String,
        branch: String,
    },
    CancelSubagent(String),
    DiscardSubagent(String),
}

impl Confirm {
    pub fn title(&self) -> String {
        match self {
            Confirm::Trash(_) => "Move this session to the Trash?".into(),
            Confirm::Close(_) => "End this session?".into(),
            Confirm::RemoveWorktree(path) => format!("Remove the worktree at {path}?"),
            Confirm::MergeWorktree { branch, .. } => {
                format!("Merge branch {branch} into the main branch?")
            }
            Confirm::CancelSubagent(_) => "Cancel this subagent?".into(),
            Confirm::DiscardSubagent(_) => "Discard its changes?".into(),
        }
    }

    /// The label of the button that runs the action.
    pub fn yes_label(&self) -> &'static str {
        match self {
            Confirm::Trash(_) => "Move to Trash",
            Confirm::Close(_) => "End session",
            Confirm::RemoveWorktree(_) => "Remove",
            Confirm::MergeWorktree { .. } => "Merge",
            Confirm::CancelSubagent(_) => "Cancel subagent",
            Confirm::DiscardSubagent(_) => "Discard",
        }
    }

    /// The session the action ends, if any.
    pub fn ends_session(&self) -> Option<&str> {
        match self {
            Confirm::Trash(session) | Confirm::Close(session) => Some(session),
            _ => None,
        }
    }
}

/// One subagent of `subagents/list` or `subagent.updated`: the fields the sidebar shows of the
/// wire's `SubagentInfo`.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct SubagentInfo {
    /// The run id, the session of the subagent.
    pub session: String,
    pub state: String,
    pub name: String,
    pub task: String,
    pub agent: String,
    pub model: String,
    pub phase: String,
    pub activity: String,
    pub needs_you: bool,
    pub paused: bool,
    pub parent_id: String,
    pub worktree: String,
    pub result: String,
    pub error: String,
    pub diff_add: i64,
    pub diff_del: i64,
    pub diff_files: i64,
}

/// The states of a run that has ended (`ui/app/subagent_tabs.zig`).
const ENDED: [&str; 5] = ["done", "failed", "cancelled", "discarded", "error"];

impl SubagentInfo {
    pub fn ended(&self) -> bool {
        ENDED.contains(&self.state.as_str())
    }

    /// The row's title: its name, else its task, else its id.
    pub fn title(&self) -> &str {
        [&self.name, &self.task, &self.session]
            .into_iter()
            .find(|text| !text.is_empty())
            .map_or("", String::as_str)
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(default)]
struct SubagentsListResult {
    subagents: Vec<SubagentInfo>,
}

/// One worktree of `x-ymir/worktree/list`.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct WorktreeEntry {
    pub path: String,
    pub branch: String,
    pub head: String,
    pub is_main: bool,
    pub dirty: bool,
    pub ahead: i64,
    pub behind: i64,
    pub detached: bool,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(default)]
struct WorktreeListResult {
    worktrees: Vec<WorktreeEntry>,
}

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(default)]
struct OpenEntry {
    session: String,
}

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(default)]
struct OpenSessionsResult {
    sessions: Vec<OpenEntry>,
}

#[derive(Serialize)]
struct SessionParams<'a> {
    session: &'a str,
}

/// `session/close` with `force`: the host ends a busy session too.
#[derive(Serialize)]
struct CloseParams<'a> {
    session: &'a str,
    force: bool,
}

/// `x-ymir/session/trash` with `force`, after the session is closed.
#[derive(Serialize)]
struct TrashParams<'a> {
    session: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    root: Option<&'a str>,
    force: bool,
}

#[derive(Serialize)]
struct RootedParams<'a> {
    session: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    root: Option<&'a str>,
}

#[derive(Serialize)]
struct UpdateParams<'a> {
    session: &'a str,
    title: &'a str,
}

#[derive(Serialize)]
struct ForkParams<'a> {
    session: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    root: Option<&'a str>,
    through_turn: &'a str,
}

#[derive(Serialize)]
struct CreateParams<'a> {
    #[serde(skip_serializing_if = "Option::is_none")]
    root: Option<&'a str>,
}

#[derive(Serialize)]
struct OpenSessionsParams {
    op: &'static str,
}

#[derive(Serialize)]
struct WorktreeRootParams<'a> {
    #[serde(skip_serializing_if = "Option::is_none")]
    root: Option<&'a str>,
}

#[derive(Serialize)]
struct WorktreeCreateParams<'a> {
    branch: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    root: Option<&'a str>,
}

#[derive(Serialize)]
struct WorktreeRemoveParams<'a> {
    path: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    root: Option<&'a str>,
}

#[derive(Serialize)]
struct WorktreeMergeParams<'a> {
    branch: &'a str,
    path: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    root: Option<&'a str>,
}

/// What the client does after a reply the roster read.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Effect {
    None,
    Changed,
    /// Load the session list again.
    Reload,
    /// Load the session list again and select the new session.
    Open(String),
    /// Load the worktree list again.
    Worktrees,
    /// The session is closed: move it to the Trash.
    Trash(String),
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct Roster {
    pub filter: Filter,
    /// The sessions moved to the Trash while this GUI runs: the wire lists no trashed sessions
    /// (`project/sessions` takes only `project`, `root`, `limit` and `before`).
    trash: Vec<Session>,
    /// The sessions whose close goes on with a trash once the host replies.
    trash_after: HashSet<String>,
    /// The session the Undo toast puts back from the Trash.
    undo: Option<String>,
    /// The runs of each session, by the session's id.
    subagents: HashMap<String, Vec<SubagentInfo>>,
    /// The sessions whose `subagents/list` went out on this link.
    asked: HashSet<String>,
    worktrees: Vec<WorktreeEntry>,
    worktrees_asked: bool,
    open: HashSet<String>,
    notice: Option<String>,
}

impl Roster {
    pub fn trash(&self) -> &[Session] {
        &self.trash
    }

    pub fn subagents(&self, session: &str) -> &[SubagentInfo] {
        self.subagents.get(session).map_or(&[], Vec::as_slice)
    }

    /// The run `id` under any session.
    pub fn subagent(&self, id: &str) -> Option<&SubagentInfo> {
        self.subagents
            .values()
            .flatten()
            .find(|run| run.session == id)
    }

    pub fn worktrees(&self) -> &[WorktreeEntry] {
        &self.worktrees
    }

    /// The host keeps `session` open (`x-ymir/sessions/open`).
    pub fn is_open(&self, session: &str) -> bool {
        self.open.contains(session)
    }

    /// The last action that failed.
    pub fn notice(&self) -> Option<&str> {
        self.notice.as_deref()
    }

    /// The session the Undo toast restores, after a trash.
    pub fn undo(&self) -> Option<&str> {
        self.undo.as_deref()
    }

    pub fn dismiss_undo(&mut self) {
        self.undo = None;
    }

    /// A new action starts: the notice and the Undo toast of the last one go.
    pub fn begin(&mut self) {
        self.notice = None;
        self.undo = None;
    }

    /// The runs of a scene or a test, without a host.
    pub fn set_subagents(&mut self, session: &str, runs: Vec<SubagentInfo>) {
        self.subagents.insert(session.to_owned(), runs);
    }

    /// The worktrees of a scene or a test, without a host.
    pub fn set_worktrees(&mut self, worktrees: Vec<WorktreeEntry>) {
        self.worktrees = worktrees;
    }

    /// Moves `session` to the Trash list, as a trash reply does.
    pub fn put_in_trash(&mut self, sessions: &mut Sessions, session: &str) -> bool {
        match sessions.take(session) {
            Some(taken) => {
                self.trash.retain(|kept| kept.id != taken.id);
                self.trash.insert(0, taken);
                true
            }
            None => false,
        }
    }

    /// Reads one reply or event; never sends.
    pub fn apply(&mut self, extra: Extra, sessions: &mut Sessions) -> Effect {
        let (method, target, value) = match extra {
            Extra::Event(event) => {
                if event.kind != EventType::SubagentUpdated {
                    return Effect::None;
                }
                let Ok(run) = serde_json::from_value::<SubagentInfo>(event.data) else {
                    return Effect::None;
                };
                self.update_run(&event.session, run);
                return Effect::Changed;
            }
            Extra::Reply {
                method,
                target,
                result: Ok(value),
            } => (method, target, value),
            Extra::Reply {
                method,
                target,
                result: Err(message),
            } => {
                // A list that fails leaves the sidebar as it was; an action says why it failed.
                if matches!(method, Method::SubagentsList | Method::WorktreeList) {
                    return Effect::None;
                }
                if method == Method::SessionClose {
                    self.trash_after.remove(&target);
                }
                self.notice = Some(format!("{}: {message}", method.as_str()));
                return Effect::Changed;
            }
        };
        self.notice = None;
        match method {
            Method::SessionUpdate => {
                let title = value
                    .pointer("/session/title")
                    .and_then(Value::as_str)
                    .unwrap_or_default();
                sessions.set_title(&target, title);
                Effect::Changed
            }
            Method::SessionTrash => {
                if value.get("trashed").and_then(Value::as_bool) == Some(true) {
                    self.put_in_trash(sessions, &target);
                    self.undo = Some(target);
                } else {
                    self.notice = Some("Could not move the session to the Trash".into());
                }
                Effect::Changed
            }
            Method::SessionUntrash => {
                if value.get("restored").and_then(Value::as_bool) != Some(true) {
                    self.notice = Some("Could not restore session from Trash".into());
                    return Effect::Changed;
                }
                if let Some(at) = self.trash.iter().position(|kept| kept.id == target) {
                    sessions.put(self.trash.remove(at));
                }
                Effect::Reload
            }
            Method::SessionClose if self.trash_after.remove(&target) => Effect::Trash(target),
            Method::SessionClose => Effect::Reload,
            Method::SessionCreate | Method::SessionFork => match session_ref(&value) {
                Some(id) => Effect::Open(id),
                None => Effect::Reload,
            },
            Method::SessionsOpen => {
                if let Ok(result) = serde_json::from_value::<OpenSessionsResult>(value) {
                    self.open = result.sessions.into_iter().map(|e| e.session).collect();
                }
                Effect::Changed
            }
            Method::SubagentsList => {
                if let Ok(result) = serde_json::from_value::<SubagentsListResult>(value) {
                    self.subagents.insert(target, result.subagents);
                }
                Effect::Changed
            }
            Method::WorktreeList => {
                if let Ok(result) = serde_json::from_value::<WorktreeListResult>(value) {
                    self.worktrees = result.worktrees;
                }
                Effect::Changed
            }
            Method::WorktreeCreate | Method::WorktreeRemove | Method::WorktreeMerge => {
                Effect::Worktrees
            }
            _ => Effect::None,
        }
    }

    /// Puts `run` in place, or under `session` (the event's) when no list holds it yet.
    fn update_run(&mut self, session: &str, run: SubagentInfo) {
        if let Some(kept) = self
            .subagents
            .values_mut()
            .flatten()
            .find(|kept| kept.session == run.session)
        {
            *kept = run;
            return;
        }
        let parent = if run.parent_id.is_empty() {
            session.to_owned()
        } else {
            run.parent_id.clone()
        };
        self.subagents.entry(parent).or_default().push(run);
    }

    /// Takes the client's extras; returns whether the sidebar changed and, for a new session,
    /// its id to select. Asks for the subagents of the selected session once per link.
    pub fn pump<T: Transport>(&mut self, client: &mut Client<T>) -> (bool, Option<String>) {
        let mut changed = false;
        let mut opened = None;
        for extra in client.take_extras() {
            match self.apply(extra, client.sessions_mut()) {
                Effect::None => {}
                Effect::Changed => changed = true,
                Effect::Reload => {
                    client.reload_sessions();
                    changed = true;
                }
                Effect::Open(id) => {
                    client.reload_sessions();
                    opened = Some(id);
                    changed = true;
                }
                Effect::Worktrees => {
                    self.worktrees_asked = false;
                    self.load_worktrees(client);
                    changed = true;
                }
                Effect::Trash(session) => {
                    let root = client.root().map(str::to_owned);
                    let params = TrashParams {
                        session: &session,
                        root: root.as_deref(),
                        force: true,
                    };
                    self.send(client, Method::SessionTrash, &session, &params);
                    changed = true;
                }
            }
        }
        if !client.ready() {
            self.asked.clear();
            self.worktrees_asked = false;
            return (changed, opened);
        }
        if let Some(session) = client.selected().map(str::to_owned)
            && self.asked.insert(session.clone())
        {
            let params = SessionParams { session: &session };
            self.send(client, Method::SubagentsList, &session, &params);
        }
        (changed, opened)
    }

    /// Asks for the worktrees once per link.
    pub fn load_worktrees<T: Transport>(&mut self, client: &mut Client<T>) {
        if self.worktrees_asked || !client.ready() {
            return;
        }
        self.worktrees_asked = true;
        let root = client.root().map(str::to_owned);
        let params = WorktreeRootParams {
            root: root.as_deref(),
        };
        self.send(client, Method::WorktreeList, "", &params);
    }

    /// Sends the request of `action` on `session`; `title` is the new title of a rename. Close
    /// and Trash force the close of a busy session; Trash sends `x-ymir/session/trash` once the
    /// close is done (`ui/app/link.zig`).
    pub fn session_action<T: Transport>(
        &mut self,
        client: &mut Client<T>,
        action: SessionAction,
        session: &str,
        title: &str,
    ) {
        self.begin();
        let root = client.root().map(str::to_owned);
        let root = root.as_deref();
        match action {
            SessionAction::Rename => {
                let params = UpdateParams { session, title };
                self.send(client, Method::SessionUpdate, session, &params);
            }
            SessionAction::Fork => {
                let Some(turn) = fork_turn(client, session) else {
                    self.notice = Some("Fork: select the session after its first turn".into());
                    return;
                };
                let params = ForkParams {
                    session,
                    root,
                    through_turn: &turn,
                };
                self.send(client, Method::SessionFork, session, &params);
            }
            SessionAction::Close => {
                let params = CloseParams {
                    session,
                    force: true,
                };
                self.send(client, Method::SessionClose, session, &params);
            }
            SessionAction::Trash => {
                self.trash_after.insert(session.to_owned());
                let params = CloseParams {
                    session,
                    force: true,
                };
                self.send(client, Method::SessionClose, session, &params);
                if !client.ready() {
                    self.trash_after.remove(session);
                }
            }
            SessionAction::Untrash => {
                let params = RootedParams { session, root };
                self.send(client, Method::SessionUntrash, session, &params);
            }
        }
    }

    /// Runs a confirmed destructive action.
    pub fn confirmed<T: Transport>(&mut self, client: &mut Client<T>, confirm: &Confirm) {
        match confirm {
            Confirm::Trash(session) => {
                self.session_action(client, SessionAction::Trash, session, "")
            }
            Confirm::Close(session) => {
                self.session_action(client, SessionAction::Close, session, "")
            }
            Confirm::RemoveWorktree(path) => self.remove_worktree(client, path),
            Confirm::MergeWorktree { path, branch } => self.merge_worktree(client, path, branch),
            Confirm::CancelSubagent(run) => {
                self.subagent_action(client, SubagentAction::Cancel, run)
            }
            Confirm::DiscardSubagent(run) => {
                self.subagent_action(client, SubagentAction::Discard, run)
            }
        }
    }

    /// `session/create` in the project of the client.
    pub fn create<T: Transport>(&mut self, client: &mut Client<T>) {
        self.begin();
        let root = client.root().map(str::to_owned);
        let params = CreateParams {
            root: root.as_deref(),
        };
        self.send(client, Method::SessionCreate, "", &params);
    }

    /// Lists the sessions of the folder `path` and asks which sessions the host keeps open.
    pub fn open_folder<T: Transport>(&mut self, client: &mut Client<T>, path: &str) {
        self.begin();
        let path = path.trim();
        if path.is_empty() {
            self.notice = Some("Open folder: type a folder path".into());
            return;
        }
        client.set_root(path);
        client.reload_sessions();
        self.subagents.clear();
        self.worktrees.clear();
        self.worktrees_asked = false;
        let params = OpenSessionsParams { op: "get" };
        self.send(client, Method::SessionsOpen, "", &params);
    }

    pub fn subagent_action<T: Transport>(
        &mut self,
        client: &mut Client<T>,
        action: SubagentAction,
        run: &str,
    ) {
        self.begin();
        let root = client.root().map(str::to_owned);
        match action {
            SubagentAction::Discard => {
                let params = RootedParams {
                    session: run,
                    root: root.as_deref(),
                };
                self.send(client, action.method(), run, &params);
            }
            _ => {
                let params = SessionParams { session: run };
                self.send(client, action.method(), run, &params);
            }
        }
    }

    pub fn create_worktree<T: Transport>(&mut self, client: &mut Client<T>, branch: &str) {
        self.begin();
        let branch = branch.trim();
        if branch.is_empty() {
            self.notice = Some("New worktree: type a branch name".into());
            return;
        }
        let root = client.root().map(str::to_owned);
        let params = WorktreeCreateParams {
            branch,
            root: root.as_deref(),
        };
        self.send(client, Method::WorktreeCreate, branch, &params);
    }

    fn remove_worktree<T: Transport>(&mut self, client: &mut Client<T>, path: &str) {
        self.begin();
        let root = client.root().map(str::to_owned);
        let params = WorktreeRemoveParams {
            path,
            root: root.as_deref(),
        };
        self.send(client, Method::WorktreeRemove, path, &params);
    }

    fn merge_worktree<T: Transport>(&mut self, client: &mut Client<T>, path: &str, branch: &str) {
        self.begin();
        let root = client.root().map(str::to_owned);
        let params = WorktreeMergeParams {
            branch,
            path,
            root: root.as_deref(),
        };
        self.send(client, Method::WorktreeMerge, path, &params);
    }

    fn send<T: Transport>(
        &mut self,
        client: &mut Client<T>,
        method: Method,
        target: &str,
        params: &impl Serialize,
    ) {
        if let Err(error) = client.call(method, target, params) {
            self.notice = Some(send_notice(method, &error));
        }
    }
}

fn send_notice(method: Method, error: &TransportError) -> String {
    format!("{}: {error}", method.as_str())
}

/// The turn a fork goes through: the last turn of `session` when it is the one shown.
fn fork_turn<T: Transport>(client: &Client<T>, session: &str) -> Option<String> {
    client
        .timeline()
        .filter(|timeline| timeline.session() == session)
        .and_then(|timeline| timeline.turn())
        .map(str::to_owned)
}

/// The id of a `SessionRef`: the id itself, or an object with an `id`.
fn session_ref(value: &Value) -> Option<String> {
    let session = value.get("session")?;
    session
        .as_str()
        .or_else(|| session.get("id").and_then(Value::as_str))
        .map(str::to_owned)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::fixtures::{event, session};
    use crate::types::{ProjectSessionsResult, SessionStatus};
    use serde_json::json;

    fn sessions() -> Sessions {
        let mut sessions = Sessions::default();
        sessions.set(ProjectSessionsResult {
            sessions: vec![
                session("s1", "One", SessionStatus::Idle),
                session("s2", "Two", SessionStatus::Idle),
            ],
        });
        sessions
    }

    fn reply(method: Method, target: &str, value: Value) -> Extra {
        Extra::Reply {
            method,
            target: target.into(),
            result: Ok(value),
        }
    }

    #[test]
    fn a_trash_reply_moves_the_row_and_untrash_brings_it_back() {
        let mut roster = Roster::default();
        let mut list = sessions();
        let trashed = reply(Method::SessionTrash, "s2", json!({ "trashed": true }));
        assert_eq!(roster.apply(trashed, &mut list), Effect::Changed);
        assert!(list.get("s2").is_none());
        assert_eq!(roster.trash()[0].id, "s2");
        let restored = reply(Method::SessionUntrash, "s2", json!({ "restored": true }));
        assert_eq!(roster.apply(restored, &mut list), Effect::Reload);
        assert!(roster.trash().is_empty());
        assert!(list.get("s2").is_some());
    }

    #[test]
    fn a_refused_trash_keeps_the_row_and_says_why() {
        let mut roster = Roster::default();
        let mut list = sessions();
        let kept = reply(Method::SessionTrash, "s2", json!({ "trashed": false }));
        roster.apply(kept, &mut list);
        assert!(list.get("s2").is_some());
        assert_eq!(
            roster.notice(),
            Some("Could not move the session to the Trash")
        );
        let failed = Extra::Reply {
            method: Method::SessionUntrash,
            target: "s2".into(),
            result: Err("gone".into()),
        };
        roster.apply(failed, &mut list);
        assert_eq!(roster.notice(), Some("x-ymir/session/untrash: gone"));
    }

    #[test]
    fn a_rename_reply_sets_the_title_and_a_create_opens_its_session() {
        let mut roster = Roster::default();
        let mut list = sessions();
        let renamed = json!({ "session": { "id": "s1", "title": "New" }, "seq": 3 });
        roster.apply(reply(Method::SessionUpdate, "s1", renamed), &mut list);
        assert_eq!(list.get("s1").map(|s| s.title.as_str()), Some("New"));
        let created = reply(Method::SessionCreate, "", json!({ "session": "s9" }));
        assert_eq!(roster.apply(created, &mut list), Effect::Open("s9".into()));
        let forked = reply(
            Method::SessionFork,
            "s1",
            json!({ "session": { "id": "s8" } }),
        );
        assert_eq!(roster.apply(forked, &mut list), Effect::Open("s8".into()));
    }

    #[test]
    fn subagents_list_then_update_in_place_or_under_the_event_session() {
        let mut roster = Roster::default();
        let mut list = sessions();
        let listed =
            json!({ "subagents": [{ "session": "r1", "state": "running", "name": "scout" }] });
        roster.apply(reply(Method::SubagentsList, "s1", listed), &mut list);
        assert_eq!(roster.subagents("s1")[0].title(), "scout");
        let paused = json!({ "session": "r1", "state": "running", "paused": true });
        let update = event(None, "s1", EventType::SubagentUpdated, paused);
        assert_eq!(
            roster.apply(Extra::Event(update), &mut list),
            Effect::Changed
        );
        assert!(roster.subagent("r1").is_some_and(|run| run.paused));
        let fresh = json!({ "session": "r2", "state": "done", "task": "fix" });
        let update = event(None, "s2", EventType::SubagentUpdated, fresh);
        roster.apply(Extra::Event(update), &mut list);
        assert_eq!(roster.subagents("s2")[0].title(), "fix");
    }

    #[test]
    fn the_actions_offered_follow_the_run_state() {
        let running = SubagentInfo {
            state: "running".into(),
            ..SubagentInfo::default()
        };
        let offered: Vec<_> = SubagentAction::ALL
            .into_iter()
            .filter(|a| a.offered(&running))
            .collect();
        assert_eq!(offered, vec![SubagentAction::Pause, SubagentAction::Cancel]);
        let done = SubagentInfo {
            state: "done".into(),
            ..SubagentInfo::default()
        };
        assert!(SubagentAction::Discard.offered(&done));
        assert!(!SubagentAction::Cancel.offered(&done));
    }

    #[test]
    fn a_failed_list_is_quiet_and_a_worktree_change_reloads_the_list() {
        let mut roster = Roster::default();
        let mut list = sessions();
        let failed = Extra::Reply {
            method: Method::WorktreeList,
            target: String::new(),
            result: Err("no".into()),
        };
        assert_eq!(roster.apply(failed, &mut list), Effect::None);
        assert_eq!(roster.notice(), None);
        let listed = json!({ "worktrees": [{ "path": "/w", "branch": "b", "dirty": true }] });
        roster.apply(reply(Method::WorktreeList, "", listed), &mut list);
        assert!(roster.worktrees()[0].dirty);
        let merged = reply(
            Method::WorktreeMerge,
            "/w",
            json!({ "merged": true, "branch": "b", "target": "main" }),
        );
        assert_eq!(roster.apply(merged, &mut list), Effect::Worktrees);
    }

    #[test]
    fn the_filter_parses_its_id() {
        for filter in Filter::ALL {
            assert_eq!(Filter::parse(filter.id()), Some(filter));
        }
        assert_eq!(Filter::parse("x"), None);
    }
}
