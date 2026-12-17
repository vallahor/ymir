//! The client side of the wire over any `Transport`: the `initialize` handshake, request ids, the
//! replies it waits for, and the session list and timeline the events keep current. It never
//! blocks: a send queues a line, and `pump` takes what the transport has.

use std::collections::HashMap;

use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::Value;

use crate::jsonrpc::{
    INITIALIZED_LINE, Incoming, PROTOCOL_VERSION, RpcError, decode_line, encode_request,
};
use crate::mention::QUERY_BYTES_MAX;
use crate::queue::{
    Call, Outcome, Queue, QueueError, Reply as QueueReply, StopDecision, StopGuard,
};
use crate::sessions::Sessions;
use crate::timeline::{Change, Reply, Timeline};
use crate::transport::{ConnectionState, Inbound, Transport, TransportError, Wake};
use crate::types::{
    ClientCapabilities, ClientInfo, CommandInfo, CommandsListResult, ErrorKind, EventType,
    FilesFindParams, FilesFindResult, Image, InitializeParams, Input, Method, ModelInfo,
    ModelListParams, ModelListResult, MutateParams, ProjectSessionsParams, ProjectSessionsResult,
    QueueCancelParams, QueueClearResult, QueueEntry, QueueResult, Request, RequestCapability,
    RespondParams, SessionParams, SettingKey, SettingsWriteParams, SkillInfo, SnapshotMode,
    SubscribeParams, SubscribeResult, TurnMode, TurnStartParams, WriteScope,
};
use crate::types::{
    FsReadParams, FsReadResult, HostParams, LineRange, PluginAction, PluginInfo, PluginScope,
    PluginSetParams, PluginsResult, ProvidersResult, SettingValue, SettingsReadParams,
    SettingsReadResult, UsageScope, UsageSummaryParams, UsageSummaryResult, UsageWindow,
    VcsDiffParams, VcsDiffResult,
};
use crate::usage::Query as UsageQuery;

mod admin_calls;

pub const CLIENT_NAME: &str = "ymir-gui-rs";
pub const CLIENT_VERSION: &str = env!("CARGO_PKG_VERSION");

/// The paths one `x-ymir/files/find` asks for.
pub const FILES_MAX: i64 = 32;

/// What a reply answers.
#[derive(Clone, Debug, PartialEq, Eq)]
enum Pending {
    Initialize,
    Sessions,
    Subscribe {
        session: String,
    },
    /// The call the queue of `session` has in flight, by its `client_request_id`.
    Queue {
        method: Method,
        session: String,
        request: String,
    },
    QueueList {
        session: String,
    },
    Commands,
    Models,
    Files {
        query: String,
    },
    FileText {
        path: String,
    },
    Diff,
    Settings,
    Providers,
    Plugins,
    Usage,
    /// A `settings/write` of `key`: the host's acknowledgement puts `value` in force.
    SettingWrite {
        scope: WriteScope,
        key: SettingKey,
        value: Value,
    },
    /// A reply with no state to read (`turn/interrupt`, `session/unsubscribe`).
    Ack(Method),
    /// A call `Client::call` made for the state beside the client (`roster`), about `target`.
    Extra {
        method: Method,
        target: String,
    },
    /// A call of the admin pages (`crate::admin`).
    Admin(crate::admin::Call),
}

/// A reply or an event the client leaves to the state beside it (`roster::Roster`).
#[derive(Clone, Debug, PartialEq)]
pub enum Extra {
    Reply {
        method: Method,
        target: String,
        result: Result<Value, String>,
    },
    Event(crate::types::Event),
}

/// The lines one `fs/read` asks for.
pub const FILE_LINES_MAX: i64 = 4000;
/// The bytes of a line one `fs/read` keeps.
pub const LINE_BYTES_MAX: i64 = 2000;
/// The local time's offset the host clamps to, in minutes.
const TZ_OFFSET_MAX: i32 = 840;

/// What the pages read from the host: the open file, the diff, the settings, the providers,
/// the plugins and the usage summary. `None`: not loaded yet.
#[derive(Clone, Debug, Default)]
pub struct Panels {
    /// The open file and its `fs/read`.
    pub file: Option<(String, FsReadResult)>,
    pub diff: Option<VcsDiffResult>,
    pub settings: Option<Vec<SettingValue>>,
    pub providers: Option<ProvidersResult>,
    pub plugins: Option<Vec<PluginInfo>>,
    pub usage: Option<UsageSummaryResult>,
}

impl Panels {
    /// The value in force of the setting `key`.
    pub fn setting(&self, key: SettingKey) -> Option<&Value> {
        self.settings
            .as_ref()?
            .iter()
            .find(|s| s.key == key.as_str())
            .map(|s| &s.value)
    }

    /// Puts `value` in force for `key`, as an acknowledged write left it.
    fn set_setting(&mut self, key: SettingKey, value: Value) {
        let settings = self.settings.get_or_insert_with(Vec::new);
        match settings.iter_mut().find(|s| s.key == key.as_str()) {
            Some(setting) => setting.value = value,
            None => settings.push(SettingValue {
                scope: None,
                key: key.as_str().to_owned(),
                value,
                chain: Vec::new(),
            }),
        }
    }
}

/// What the composer does after a reply.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ComposerNote {
    /// The host took this text of the composer: take it out, and keep what was typed since.
    Sent(String),
    /// Put this text in the composer.
    Replace(String),
    /// Put this text back in the composer, before its draft.
    Restore(String),
}

/// The completion data of the selected session: `commands/list`, `model/list` and the last
/// `x-ymir/files/find`.
#[derive(Clone, Debug, Default)]
pub struct Catalog {
    pub commands: Vec<CommandInfo>,
    pub skills: Vec<SkillInfo>,
    pub models: Vec<ModelInfo>,
    /// The query of `files`; the last one asked is `files_asked`.
    pub files_query: Option<String>,
    pub files: Vec<String>,
    files_asked: Option<String>,
}

impl Catalog {
    /// The paths of `x-ymir/files/find` for `query`, as a scene or a test gives them.
    pub fn set_files(&mut self, query: &str, paths: Vec<String>) {
        self.files_query = Some(query.to_owned());
        self.files_asked = Some(query.to_owned());
        self.files = paths;
    }
}

pub struct Client<T: Transport> {
    transport: T,
    /// The project folder `project/sessions` names.
    root: Option<String>,
    state: ConnectionState,
    /// The handshake finished: requests other than `initialize` may go.
    ready: bool,
    next_id: i64,
    pending: HashMap<i64, Pending>,
    sessions: Sessions,
    timeline: Option<Timeline>,
    /// The server requests of the sessions not shown, by session: a selection opens them.
    held: HashMap<String, Vec<Request>>,
    /// The last error a reply or a send gave, for the status line.
    error: Option<String>,
    /// The link generation `initialize` was last sent on: one handshake per link.
    initialized: Option<u64>,
    /// What the composer does after the last reply that concerns it.
    note: Option<ComposerNote>,
    /// The queue of the selected session.
    queue: Queue,
    /// The queues of the other sessions that still hold entries, a hold or a call in flight.
    parked: HashMap<String, Queue>,
    /// The notes of replies for sessions not shown, kept until the composer shows each one.
    parked_notes: HashMap<String, Vec<ComposerNote>>,
    catalog: Catalog,
    panels: Panels,
    stop: StopGuard,
    extras: Vec<Extra>,
    admin: crate::admin::Admin,
}

impl<T: Transport> Client<T> {
    pub fn new(transport: T, root: Option<String>) -> Client<T> {
        Client {
            transport,
            root,
            state: ConnectionState::Connecting,
            ready: false,
            next_id: 1,
            pending: HashMap::new(),
            sessions: Sessions::default(),
            timeline: None,
            held: HashMap::new(),
            error: None,
            initialized: None,
            note: None,
            queue: Queue::new(),
            parked: HashMap::new(),
            parked_notes: HashMap::new(),
            catalog: Catalog::default(),
            panels: Panels::default(),
            stop: StopGuard::default(),
            extras: Vec::new(),
            admin: crate::admin::Admin::default(),
        }
    }

    /// Starts the transport's I/O; `wake` is called when `pump` has something new.
    pub fn start(&mut self, wake: Wake) {
        self.transport.start(wake);
    }

    pub fn transport(&self) -> &T {
        &self.transport
    }

    pub fn transport_mut(&mut self) -> &mut T {
        &mut self.transport
    }

    pub fn state(&self) -> &ConnectionState {
        &self.state
    }

    pub fn ready(&self) -> bool {
        self.ready
    }

    pub fn sessions(&self) -> &Sessions {
        &self.sessions
    }

    /// The session list, for a scene or a test that fills it without a host.
    pub fn sessions_mut(&mut self) -> &mut Sessions {
        &mut self.sessions
    }

    /// The timeline of the selected session, for a scene or a test that fills it without a host.
    pub fn timeline_mut(&mut self) -> Option<&mut Timeline> {
        self.timeline.as_mut()
    }

    /// The timeline of the selected session.
    pub fn timeline(&self) -> Option<&Timeline> {
        self.timeline.as_ref()
    }

    pub fn error(&self) -> Option<&str> {
        self.error.as_deref()
    }

    /// The selected session.
    pub fn selected(&self) -> Option<&str> {
        self.timeline.as_ref().map(Timeline::session)
    }
    /// The project folder of the session list.
    pub fn root(&self) -> Option<&str> {
        self.root.as_deref()
    }

    /// Takes everything the transport has; returns whether anything the view shows changed. A
    /// local queue entry goes once its turn has ended.
    pub fn pump(&mut self) -> bool {
        let mut changed = false;
        while let Some(inbound) = self.transport.poll() {
            changed |= match inbound {
                Inbound::State(state) => self.set_state(state),
                Inbound::Line(line) => self.read_line(&line),
            };
        }
        if let Some(call) = self.queue.next_due(self.running()) {
            self.dispatch(call, Vec::new());
            changed = true;
        }
        changed
    }

    /// Sends `method` for the state beside the client; its reply comes back from `take_extras`
    /// with `target`, and is not kept in `error`.
    pub fn call(
        &mut self,
        method: Method,
        target: &str,
        params: &impl Serialize,
    ) -> Result<(), TransportError> {
        if !self.ready {
            return Err(TransportError::NotConnected);
        }
        let pending = Pending::Extra {
            method,
            target: target.to_owned(),
        };
        self.send(method, params, pending)
    }

    /// The replies of `call` and the `subagent.updated` events since the last take, in order.
    pub fn take_extras(&mut self) -> Vec<Extra> {
        std::mem::take(&mut self.extras)
    }

    /// Loads the session list of the project folder again.
    pub fn reload_sessions(&mut self) {
        let params = ProjectSessionsParams {
            root: self.root.clone(),
        };
        self.request_or_note(Method::ProjectSessions, &params);
    }

    /// Makes `root` the project folder of the session list.
    pub fn set_root(&mut self, root: &str) {
        self.root = Some(root.to_owned());
    }

    /// A turn of the selected session runs.
    pub fn running(&self) -> bool {
        self.timeline.as_ref().is_some_and(Timeline::running)
    }

    pub fn queue(&self) -> &Queue {
        &self.queue
    }

    /// The queue, for a scene or a test that fills it without a host.
    pub fn queue_mut(&mut self) -> &mut Queue {
        &mut self.queue
    }

    pub fn catalog(&self) -> &Catalog {
        &self.catalog
    }

    /// The catalog, for a scene or a test that fills it without a host.
    pub fn catalog_mut(&mut self) -> &mut Catalog {
        &mut self.catalog
    }

    pub fn panels(&self) -> &Panels {
        &self.panels
    }

    /// The panels, for a scene or a test that fills them without a host.
    pub fn panels_mut(&mut self) -> &mut Panels {
        &mut self.panels
    }

    /// The notes that came for `session` while another one was shown, in order; the composer
    /// applies them to that session's draft.
    pub fn take_parked_notes(&mut self, session: &str) -> Vec<ComposerNote> {
        self.parked_notes.remove(session).unwrap_or_default()
    }

    /// What the composer does after the last reply that concerns it, once.
    pub fn take_note(&mut self) -> Option<ComposerNote> {
        self.note.take()
    }

    /// The composer's text (and `images`, which go only with a text sent at once): queued while
    /// a turn runs in `Queue` mode, else sent as `turn/start` (`Steer` goes into the running turn).
    pub fn submit(
        &mut self,
        text: &str,
        mode: TurnMode,
        images: Vec<Image>,
    ) -> Result<Outcome, QueueError> {
        let outcome = self.queue.submit(text, mode, self.running())?;
        self.follow(&outcome, images);
        Ok(outcome)
    }

    /// An action on a queue bubble.
    pub fn act(&mut self, action: crate::queue::Action) -> Result<Outcome, QueueError> {
        let outcome = self.queue.act(action, self.running())?;
        self.follow(&outcome, Vec::new());
        Ok(outcome)
    }

    fn follow(&mut self, outcome: &Outcome, images: Vec<Image>) {
        if let Outcome::Call(call) = outcome {
            self.dispatch(call.clone(), images);
        }
    }

    /// Stop: the first press withdraws the host's queue (`queue/clear`), puts the local entries
    /// back in the composer and interrupts, so nothing goes when the turn ends; another press
    /// within `STOP_WAIT_MS` waits for the turn to end. While a hold or another queue call waits,
    /// the host's entries could run after the interrupt: Stop sends nothing and returns the
    /// error.
    pub fn stop(&mut self, now_ms: u64) -> Result<StopDecision, QueueError> {
        let decision = self.stop.request_stop(self.running(), now_ms);
        if decision == StopDecision::ClearAndAbort {
            let stopped = match self.queue.stop() {
                Ok(stopped) => stopped,
                Err(error) => {
                    self.stop.clear();
                    return Err(error);
                }
            };
            if !stopped.restore.is_empty() {
                self.set_note(ComposerNote::Restore(stopped.restore));
            }
            self.dispatch(stopped.call, Vec::new());
        }
        if decision != StopDecision::Ignored {
            // A failed send is kept in `error`.
            let _sent = self.interrupt();
        }
        Ok(decision)
    }

    /// Asks for the project's paths that match `query`, once per query; the host takes a query
    /// of at most `QUERY_BYTES_MAX` bytes.
    pub fn find_files(&mut self, query: &str) {
        if query.len() > QUERY_BYTES_MAX || self.catalog.files_asked.as_deref() == Some(query) {
            return;
        }
        let Some(session) = self.selected().map(str::to_owned) else {
            return;
        };
        let params = FilesFindParams {
            session,
            query: Some(query.to_owned()),
            limit: Some(FILES_MAX),
        };
        let pending = Pending::Files {
            query: query.to_owned(),
        };
        if self.ready && self.send(Method::FilesFind, &params, pending).is_ok() {
            self.catalog.files_asked = Some(query.to_owned());
        }
    }

    /// `settings/write` of a session key.
    pub fn write_setting(&mut self, key: SettingKey, value: &str) {
        self.write_setting_in(WriteScope::Session, key, Value::String(value.to_owned()));
    }

    /// `settings/write` of `key` in `scope`. The shown value changes only when the host
    /// acknowledges the write; a `settings/read` follows to load the host's chain. With no
    /// session (no project for a project or global write) nothing is sent and the error is kept.
    pub fn write_setting_in(&mut self, scope: WriteScope, key: SettingKey, value: Value) {
        let target = self
            .settings_target()
            .filter(|t| scope != WriteScope::Session || !t.session.is_empty());
        let Some(HostParams { session, root }) = target else {
            self.error = Some(format!(
                "{}: no session or project to write {} to",
                Method::SettingsWrite.as_str(),
                key.as_str()
            ));
            return;
        };
        let params = SettingsWriteParams {
            session,
            root,
            scope,
            key,
            value: value.clone(),
        };
        self.load(
            Method::SettingsWrite,
            &params,
            Pending::SettingWrite { scope, key, value },
        );
    }

    /// `fs/read` of a project path of the selected session, with its code spans.
    pub fn read_file(&mut self, path: &str) {
        let Some(session) = self.selected().map(str::to_owned) else {
            return;
        };
        let params = FsReadParams {
            session,
            path: path.to_owned(),
            line_range: Some(LineRange {
                start: 1,
                end: FILE_LINES_MAX,
                max_line_bytes: LINE_BYTES_MAX,
            }),
        };
        self.load(
            Method::FsRead,
            &params,
            Pending::FileText {
                path: path.to_owned(),
            },
        );
    }

    /// `vcs/diff` of the selected session's uncommitted changes.
    pub fn load_diff(&mut self) {
        let Some(session) = self.selected().map(str::to_owned) else {
            return;
        };
        let params = VcsDiffParams {
            session,
            path: None,
            against: Some("HEAD".into()),
        };
        self.load(Method::VcsDiff, &params, Pending::Diff);
    }

    /// `settings/read` of every key of the selected session, else of the project.
    pub fn load_settings(&mut self) {
        let Some(HostParams { session, root }) = self.settings_target() else {
            return;
        };
        let params = SettingsReadParams {
            session,
            root,
            keys: Vec::new(),
        };
        self.load(Method::SettingsRead, &params, Pending::Settings);
    }

    fn host_params(&self) -> HostParams {
        HostParams {
            session: self.selected().unwrap_or_default().to_owned(),
            root: self.root.clone(),
        }
    }

    /// The session and the project a settings call names, or `None` when neither is known.
    fn settings_target(&self) -> Option<HostParams> {
        let params = self.host_params();
        (!params.session.is_empty() || params.root.is_some()).then_some(params)
    }

    pub fn load_providers(&mut self) {
        let params = self.host_params();
        self.load(Method::ProvidersList, &params, Pending::Providers);
    }

    pub fn load_plugins(&mut self) {
        let params = self.host_params();
        self.load(Method::PluginInspect, &params, Pending::Plugins);
    }

    /// `x-ymir/plugin/set`; the reply gives the plugins again.
    pub fn set_plugin(&mut self, action: PluginAction, plugin: &str, scope: PluginScope) {
        let HostParams { session, root } = self.host_params();
        let params = PluginSetParams {
            session,
            action,
            plugin: plugin.to_owned(),
            root,
            scope,
        };
        self.load(Method::PluginSet, &params, Pending::Plugins);
    }

    /// `x-ymir/usage.summary` of `query`, at the local offset `tz_offset_min`; a session's
    /// summary covers all its time.
    pub fn load_usage(&mut self, query: UsageQuery, tz_offset_min: i32) {
        let session = self.selected().unwrap_or_default().to_owned();
        let session_scope = query.scope == UsageScope::Session;
        let params = UsageSummaryParams {
            session_id: session_scope.then(|| session.clone()),
            session,
            scope: query.scope,
            include_subagents: true,
            window: if session_scope {
                UsageWindow::All
            } else {
                query.window
            },
            group_by: query.group_by,
            tz_offset_min: tz_offset_min.clamp(-TZ_OFFSET_MAX, TZ_OFFSET_MAX),
        };
        self.load(Method::UsageSummary, &params, Pending::Usage);
    }

    /// Sends a request whose reply loads a panel; a failed send is kept in `error`.
    fn load(&mut self, method: Method, params: &impl Serialize, pending: Pending) {
        let result = if self.ready {
            self.send(method, params, pending)
        } else {
            Err(TransportError::NotConnected)
        };
        self.note(&result);
    }

    /// Sends the queue's call; one that may have reached the host becomes its hold.
    fn dispatch(&mut self, call: Call, images: Vec<Image>) {
        let Some(session) = self.selected().map(str::to_owned) else {
            self.queue.refused();
            return;
        };
        let request = call.request().to_owned();
        let target = (session.clone(), request);
        let result = match call {
            Call::Start {
                text,
                mode,
                request,
                ..
            } => {
                let params = TurnStartParams {
                    session,
                    input: Input {
                        text,
                        images: (!images.is_empty()).then_some(images),
                    },
                    mode: Some(mode),
                    client_request_id: Some(request),
                };
                self.queued_request(Method::TurnStart, &params, target)
            }
            Call::Cancel { id, request, .. } => {
                let params = QueueCancelParams {
                    session,
                    id,
                    client_request_id: Some(request),
                };
                self.queued_request(Method::QueueCancel, &params, target)
            }
            Call::Clear { request } => {
                let params = MutateParams {
                    session,
                    client_request_id: Some(request),
                };
                self.queued_request(Method::QueueClear, &params, target)
            }
        };
        if let Err(error) = result {
            // No byte of an unencoded line or a line for no link went out: the host never saw
            // the call. A line the link took may have reached it.
            match error {
                TransportError::NotConnected
                | TransportError::Encode(_)
                | TransportError::Frame(_) => {
                    self.queue.refused();
                }
                TransportError::Closed => self.queue.lost(),
            }
            self.error = Some(error.to_string());
        }
    }

    fn queued_request(
        &mut self,
        method: Method,
        params: &impl Serialize,
        (session, request): (String, String),
    ) -> Result<(), TransportError> {
        if !self.ready {
            return Err(TransportError::NotConnected);
        }
        let pending = Pending::Queue {
            method,
            session,
            request,
        };
        self.send(method, params, pending)
    }

    /// The queue of `session` whose call in flight went with `request`; `None` for a late reply.
    fn queue_of(&mut self, session: &str, request: &str) -> Option<&mut Queue> {
        let queue = if self.selected() == Some(session) {
            Some(&mut self.queue)
        } else {
            self.parked.get_mut(session)
        };
        queue.filter(|q| q.flight().is_some_and(|call| call.request() == request))
    }

    /// Shows `session` and subscribes to it; the previous one is unsubscribed while the link is
    /// ready (a new link has no subscriptions to end).
    pub fn select(&mut self, session: &str) {
        if self.selected() == Some(session) {
            return;
        }
        // Each session keeps its own entries, hold and call in flight.
        let queue = self.parked.remove(session).unwrap_or_default();
        let previous = std::mem::replace(&mut self.queue, queue);
        if let Some(name) = self.selected().map(str::to_owned)
            && !previous.idle()
        {
            self.parked.insert(name, previous);
        }
        // A note the composer has not taken stays with the session it concerns.
        if let (Some(name), Some(note)) = (self.selected().map(str::to_owned), self.note.take()) {
            self.parked_notes.entry(name).or_default().push(note);
        }
        if let Some(previous) = self.timeline.take()
            && self.ready
        {
            let params = SessionParams {
                session: previous.session().to_owned(),
            };
            self.request_or_note(Method::SessionUnsubscribe, &params);
        }
        let mut timeline = Timeline::new(session);
        for request in self.held.remove(session).unwrap_or_default() {
            timeline.open_request(request);
        }
        self.timeline = Some(timeline);
        self.catalog = Catalog::default();
        self.stop.clear();
        self.subscribe();
    }

    /// Shows no session: ends the subscription of the selected one, as after its close or trash.
    /// Its queue and composer note go with it.
    pub fn deselect(&mut self) {
        let Some(previous) = self.timeline.take() else {
            return;
        };
        if self.ready {
            let params = SessionParams {
                session: previous.session().to_owned(),
            };
            self.request_or_note(Method::SessionUnsubscribe, &params);
        }
        self.queue = Queue::new();
        self.note = None;
        self.catalog = Catalog::default();
        self.stop.clear();
    }

    /// Sends `turn/interrupt` to the selected session; a failed send is also kept in `error`.
    pub fn interrupt(&mut self) -> Result<(), TransportError> {
        let result = match self.selected() {
            Some(session) => {
                let params = SessionParams {
                    session: session.to_owned(),
                };
                self.request(Method::TurnInterrupt, &params)
            }
            None => Err(TransportError::NotConnected),
        };
        self.note(&result);
        result
    }

    /// Answers the request `request` of the selected session with `reply` (`request/respond`)
    /// and marks it answered; a failed send is also kept in `error`.
    pub fn respond(&mut self, request: &str, reply: &Reply) -> Result<(), TransportError> {
        self.error = None;
        let result = match self.selected() {
            Some(session) => {
                let params = RespondParams {
                    session: session.to_owned(),
                    request: request.to_owned(),
                    decision: reply.decision(),
                };
                self.request(Method::RequestRespond, &params)
            }
            None => Err(TransportError::NotConnected),
        };
        self.note(&result);
        if result.is_ok()
            && let Some(timeline) = self.timeline.as_mut()
        {
            timeline.answer(request, reply);
        }
        result
    }
    /// Keeps the error of `result` for the status line.
    fn note(&mut self, result: &Result<(), TransportError>) {
        if let Err(error) = result {
            self.error = Some(error.to_string());
        }
    }

    fn set_state(&mut self, state: ConnectionState) -> bool {
        if state == self.state {
            return false;
        }
        self.ready = false;
        self.pending.clear();
        // A call in flight may have reached the host before the link changed.
        self.queue.link_lost();
        for queue in self.parked.values_mut() {
            queue.link_lost();
        }
        self.state = state;
        if let ConnectionState::Connected { generation } = self.state
            && self.initialized != Some(generation)
        {
            self.initialized = Some(generation);
            let params = InitializeParams {
                protocol_version: PROTOCOL_VERSION,
                client_info: ClientInfo {
                    name: CLIENT_NAME.into(),
                    version: CLIENT_VERSION.into(),
                },
                capabilities: ClientCapabilities {
                    requests: RequestCapability::ALL.to_vec(),
                },
            };
            let result = self.send(Method::Initialize, &params, Pending::Initialize);
            self.note(&result);
        }
        true
    }

    fn read_line(&mut self, line: &str) -> bool {
        match decode_line(line) {
            Ok(Incoming::Reply { id, result }) => match self.pending.remove(&id) {
                Some(pending) => self.reply(pending, result),
                None => false,
            },
            Ok(Incoming::Event(event)) => {
                let mut changed = self.sessions.apply(&event);
                if event.kind == EventType::SubagentUpdated {
                    self.extras.push(Extra::Event(event.clone()));
                    changed = true;
                }
                changed |= self.admin_event(event.kind, &event.data);
                if self.selected() == Some(event.session.as_str()) {
                    changed |= self.queue_event(event.kind, event.seq, &event.data);
                } else if event.kind == EventType::TurnCompleted
                    && let Some(queue) = self.parked.get_mut(&event.session)
                {
                    queue.turn_ended();
                }
                if let Some(timeline) = self.timeline.as_mut() {
                    match timeline.apply(&event) {
                        Change::Applied => changed = true,
                        Change::Resync => self.subscribe(),
                        Change::Ignored => {}
                    }
                }
                changed
            }
            // A request is answered with `request/respond`, by its request id; the timeline of
            // its session shows it.
            Ok(Incoming::ServerRequest { params, .. }) => {
                match serde_json::from_value::<Request>(params) {
                    Ok(request) => self.open_request(request),
                    Err(error) => {
                        self.error = Some(format!("server request: {error}"));
                        true
                    }
                }
            }
            // The host's closing is followed by the end of the link.
            Ok(Incoming::HostClosing(_) | Incoming::Unknown(_)) => false,
            Err(error) => {
                self.error = Some(error.to_string());
                true
            }
        }
    }

    /// `queue.updated` loads the host's queue; a turn's end lets the local queue go on.
    fn queue_event(&mut self, kind: EventType, seq: Option<i64>, data: &Value) -> bool {
        match kind {
            EventType::QueueUpdated => {
                match serde_json::from_value::<Vec<QueueEntry>>(data.clone()) {
                    Ok(rows) => match self.queue.updated(seq, rows) {
                        Ok(changed) => changed,
                        Err(error) => {
                            self.error = Some(format!("queue.updated: {error}"));
                            true
                        }
                    },
                    Err(error) => {
                        self.error = Some(format!("queue.updated: {error}"));
                        true
                    }
                }
            }
            EventType::TurnCompleted => {
                self.queue.turn_ended();
                self.stop.clear();
                false
            }
            _ => false,
        }
    }

    /// Opens `request` in the timeline of its session, or keeps it until its session is selected.
    fn open_request(&mut self, request: Request) -> bool {
        match self
            .timeline
            .as_mut()
            .filter(|timeline| timeline.session() == request.session)
        {
            Some(timeline) => timeline.open_request(request) == Change::Applied,
            None => {
                let held = self.held.entry(request.session.clone()).or_default();
                held.retain(|kept| kept.request != request.request);
                held.push(request);
                false
            }
        }
    }

    fn reply(&mut self, pending: Pending, result: Result<Value, RpcError>) -> bool {
        if let Pending::Extra { method, target } = pending {
            let result = result.map_err(|error| error.message);
            self.extras.push(Extra::Reply {
                method,
                target,
                result,
            });
            return true;
        }
        let value = match result {
            Ok(value) => value,
            Err(error) => {
                if let Pending::Queue {
                    session, request, ..
                } = &pending
                {
                    let refused = refusal(&error);
                    if let Some(queue) = self.queue_of(session, request) {
                        if refused {
                            queue.refused();
                        } else {
                            queue.lost();
                        }
                    }
                }
                if let Pending::Admin(call) = &pending
                    && self.admin.failed(call, &error)
                {
                    return true;
                }
                self.error = Some(format!("{}: {}", pending_name(&pending), error.message));
                return true;
            }
        };
        match pending {
            Pending::Initialize => {
                self.ready = true;
                self.error = None;
                self.transport.attached();
                if let Err(error) = self.transport.send_line(INITIALIZED_LINE) {
                    self.error = Some(error.to_string());
                    return true;
                }
                let params = ProjectSessionsParams {
                    root: self.root.clone(),
                };
                self.request_or_note(Method::ProjectSessions, &params);
                self.subscribe();
                true
            }
            Pending::Sessions => {
                if let Some(result) = self.decode::<ProjectSessionsResult>(&pending, value) {
                    self.sessions.set(result);
                }
                true
            }
            Pending::Subscribe { session } => {
                let Some(timeline) = self.timeline.as_mut().filter(|t| t.session() == session)
                else {
                    return false;
                };
                match serde_json::from_value::<SubscribeResult>(value) {
                    Ok(SubscribeResult {
                        snapshot: Some(snapshot),
                        ..
                    }) => {
                        timeline.load(snapshot);
                        self.load_session_lists(&session);
                        true
                    }
                    Ok(SubscribeResult { snapshot: None, .. }) => false,
                    Err(error) => {
                        self.error = Some(format!("session/subscribe: {error}"));
                        true
                    }
                }
            }
            Pending::Queue {
                ref session,
                ref request,
                ..
            } => self.queue_reply(session, request, &value),
            Pending::QueueList { ref session } => {
                if self.selected() != Some(session.as_str()) {
                    return false;
                }
                let timeline = self.timeline.as_ref();
                let delivered = |id: &str| timeline.is_some_and(|t| t.row(id).is_some());
                if let Some(result) =
                    decode_or_note::<QueueResult>(&mut self.error, &pending, value)
                    && let Err(error) = self.queue.snapshot(result.queue, delivered)
                {
                    self.error = Some(format!("queue/list: {error}"));
                }
                true
            }
            Pending::Commands => {
                if let Some(result) = self.decode::<CommandsListResult>(&pending, value) {
                    self.catalog.commands = result.commands;
                    self.catalog.skills = result.skills;
                }
                true
            }
            Pending::Models => {
                if let Some(result) = self.decode::<ModelListResult>(&pending, value) {
                    self.catalog.models = result.models;
                }
                true
            }
            Pending::Files { ref query } => {
                if self.catalog.files_asked.as_deref() != Some(query.as_str()) {
                    return false;
                }
                let query = query.clone();
                if let Some(result) = self.decode::<FilesFindResult>(&pending, value) {
                    self.catalog.files_query = Some(query);
                    self.catalog.files = result.paths;
                }
                true
            }
            Pending::FileText { ref path } => {
                let path = path.clone();
                if let Some(result) = self.decode::<FsReadResult>(&pending, value) {
                    self.panels.file = Some((path, result));
                }
                true
            }
            Pending::Diff => {
                if let Some(result) = self.decode::<VcsDiffResult>(&pending, value) {
                    self.panels.diff = Some(result);
                }
                true
            }
            Pending::Settings => {
                if let Some(result) = self.decode::<SettingsReadResult>(&pending, value) {
                    self.panels.settings = Some(result.settings);
                }
                true
            }
            Pending::Providers => {
                if let Some(result) = self.decode::<ProvidersResult>(&pending, value) {
                    self.panels.providers = Some(result);
                }
                true
            }
            Pending::Plugins => {
                if let Some(result) = self.decode::<PluginsResult>(&pending, value) {
                    self.panels.plugins = Some(result.value.plugins);
                }
                true
            }
            Pending::Usage => {
                if let Some(result) = self.decode::<UsageSummaryResult>(&pending, value) {
                    self.panels.usage = Some(result);
                }
                true
            }
            Pending::SettingWrite { scope, key, value } => {
                // Only the session layer is sure to be in force; a lower layer waits for the
                // `settings/read` that follows.
                if scope == WriteScope::Session && !value.is_null() {
                    self.panels.set_setting(key, value.clone());
                }
                self.admin
                    .acked
                    .push(crate::admin::Written { scope, key, value });
                self.load_settings();
                true
            }
            Pending::Ack(_) | Pending::Extra { .. } => false,
            Pending::Admin(call) => self.admin_reply(call, value),
        }
    }

    /// The host took the call in flight of `session`'s queue: the composer may get text back.
    /// A `turn/start` the host queued (`queued: true`) makes an older `queue.updated` stale.
    fn queue_reply(&mut self, session: &str, request: &str, value: &Value) -> bool {
        let shown = self.selected() == Some(session);
        let Some(queue) = self.queue_of(session, request) else {
            return false;
        };
        let sent = match queue.flight() {
            Some(Call::Start {
                key: None, text, ..
            }) => Some(text.clone()),
            _ => None,
        };
        let seq = value.get("seq").and_then(Value::as_i64).unwrap_or(0);
        if value.get("queued").and_then(Value::as_bool) == Some(true) {
            queue.floor(seq);
        }
        let withdrawn = serde_json::from_value::<QueueClearResult>(value.clone())
            .map(|result| result.withdrawn)
            .unwrap_or_default();
        let note = match queue.accepted(seq, &withdrawn) {
            QueueReply::Done => sent.map(ComposerNote::Sent),
            QueueReply::Edit(text) => Some(ComposerNote::Replace(text)),
            QueueReply::Restore(text) if text.is_empty() => None,
            QueueReply::Restore(text) => Some(ComposerNote::Restore(text)),
        };
        match note {
            Some(note) if shown => self.set_note(note),
            // The composer shows another session: the note waits for that session's draft.
            Some(note) => self
                .parked_notes
                .entry(session.to_owned())
                .or_default()
                .push(note),
            None => {}
        }
        true
    }

    /// Keeps `note` for the composer; a text to restore joins one not yet taken, before it.
    fn set_note(&mut self, note: ComposerNote) {
        self.note = match (self.note.take(), note) {
            (Some(ComposerNote::Restore(kept)), ComposerNote::Restore(text)) => {
                Some(ComposerNote::Restore(format!("{text}\n\n{kept}")))
            }
            (_, note) => Some(note),
        };
    }

    /// The selected session's queue, commands and models.
    fn load_session_lists(&mut self, session: &str) {
        let params = SessionParams {
            session: session.to_owned(),
        };
        let lists = [
            (
                Method::QueueList,
                Pending::QueueList {
                    session: session.to_owned(),
                },
            ),
            (Method::CommandsList, Pending::Commands),
        ];
        for (method, pending) in lists {
            if let Err(error) = self.send(method, &params, pending) {
                self.error = Some(error.to_string());
            }
        }
        let params = ModelListParams {
            session: session.to_owned(),
        };
        if let Err(error) = self.send(Method::ModelList, &params, Pending::Models) {
            self.error = Some(error.to_string());
        }
    }

    /// The result of `pending`, or `None` with the error kept.
    fn decode<R: DeserializeOwned>(&mut self, pending: &Pending, value: Value) -> Option<R> {
        decode_or_note(&mut self.error, pending, value)
    }

    /// Subscribes to the selected session once the handshake is done.
    fn subscribe(&mut self) {
        let Some(session) = self.selected().map(str::to_owned) else {
            return;
        };
        if !self.ready {
            return;
        }
        let params = SubscribeParams {
            session: session.clone(),
            snapshot: SnapshotMode::Full,
        };
        if let Err(error) = self.send(
            Method::SessionSubscribe,
            &params,
            Pending::Subscribe { session },
        ) {
            self.error = Some(error.to_string());
        }
    }

    fn request_or_note(&mut self, method: Method, params: &impl Serialize) {
        let result = self.request(method, params);
        self.note(&result);
    }

    fn request(&mut self, method: Method, params: &impl Serialize) -> Result<(), TransportError> {
        if !self.ready {
            return Err(TransportError::NotConnected);
        }
        let pending = match method {
            Method::ProjectSessions => Pending::Sessions,
            other => Pending::Ack(other),
        };
        self.send(method, params, pending)
    }

    fn send(
        &mut self,
        method: Method,
        params: &impl Serialize,
        pending: Pending,
    ) -> Result<(), TransportError> {
        let params =
            serde_json::to_value(params).map_err(|error| TransportError::Encode(error.into()))?;
        let id = self.next_id;
        self.next_id += 1;
        let line = encode_request(id, method, &params)?;
        self.transport.send_line(&line)?;
        self.pending.insert(id, pending);
        Ok(())
    }
}

/// The result of `pending`, or `None` with the error kept in `error`.
fn decode_or_note<R: DeserializeOwned>(
    error: &mut Option<String>,
    pending: &Pending,
    value: Value,
) -> Option<R> {
    match serde_json::from_value(value) {
        Ok(result) => Some(result),
        Err(decode) => {
            *error = Some(format!("{}: {decode}", pending_name(pending)));
            None
        }
    }
}

/// The error proves the host applied nothing (`ui/app/queue_link.zig`): a known precondition or
/// admission failure. An internal error may follow a committed call, and an error without a
/// kind proves nothing.
fn refusal(error: &RpcError) -> bool {
    let Some(data) = &error.data else {
        return false;
    };
    match data.kind {
        ErrorKind::Parse
        | ErrorKind::InvalidRequest
        | ErrorKind::MethodNotFound
        | ErrorKind::InvalidParams
        | ErrorKind::Overloaded
        | ErrorKind::NotInitialized
        | ErrorKind::Forbidden
        | ErrorKind::Unsupported
        | ErrorKind::NotFound
        | ErrorKind::Unauthorized => true,
        ErrorKind::Internal
        | ErrorKind::CursorGone
        | ErrorKind::Conflict
        | ErrorKind::SettingScope => false,
    }
}

fn pending_name(pending: &Pending) -> &'static str {
    match pending {
        Pending::Initialize => Method::Initialize.as_str(),
        Pending::Sessions => Method::ProjectSessions.as_str(),
        Pending::Subscribe { .. } => Method::SessionSubscribe.as_str(),
        Pending::QueueList { .. } => Method::QueueList.as_str(),
        Pending::Commands => Method::CommandsList.as_str(),
        Pending::Models => Method::ModelList.as_str(),
        Pending::Files { .. } => Method::FilesFind.as_str(),
        Pending::FileText { .. } => Method::FsRead.as_str(),
        Pending::Diff => Method::VcsDiff.as_str(),
        Pending::Settings => Method::SettingsRead.as_str(),
        Pending::Providers => Method::ProvidersList.as_str(),
        Pending::Plugins => Method::PluginInspect.as_str(),
        Pending::Usage => Method::UsageSummary.as_str(),
        Pending::SettingWrite { .. } => Method::SettingsWrite.as_str(),
        Pending::Queue { method, .. } | Pending::Ack(method) | Pending::Extra { method, .. } => {
            method.as_str()
        }
        Pending::Admin(call) => call.method().as_str(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::fake::FakeHost;
    use crate::fixtures::{event, item, session};
    use crate::queue::HoldKind;
    use crate::types::{EventType, ItemKind, ItemStatus, SessionStatus};
    use serde_json::json;

    fn connected() -> Client<FakeHost> {
        let host = FakeHost::new(vec![
            session("s1", "One", SessionStatus::Idle),
            session("s2", "Two", SessionStatus::Idle),
        ]);
        let mut client = Client::new(host, Some("/p".into()));
        while client.pump() {}
        client
    }

    #[test]
    fn the_handshake_lists_the_sessions_of_the_root() {
        let client = connected();
        assert_eq!(
            client.state(),
            &ConnectionState::Connected { generation: 1 }
        );
        assert!(client.ready());
        assert_eq!(client.sessions().list().len(), 2);
        let received = client.transport().received();
        assert!(received[0].contains("\"method\":\"initialize\""));
        assert_eq!(format!("{}\n", received[1]), INITIALIZED_LINE);
        let sessions = client.transport().requests(Method::ProjectSessions);
        assert_eq!(sessions[0].params, json!({ "root": "/p" }));
    }
    #[test]
    fn initialize_offers_approvals_and_dialogs_and_an_approval_is_answered() {
        let mut client = connected();
        let init = client.transport().requests(Method::Initialize);
        assert_eq!(
            init[0].params["capabilities"],
            json!({ "requests": ["approval", "dialog"] })
        );
        client.select("s1");
        while client.pump() {}
        let approval =
            crate::fixtures::request("q1", "s1", crate::types::RequestKind::Command, "rm", &[]);
        client.transport_mut().push_request(&approval);
        assert!(client.pump());
        assert!(client.timeline().unwrap().row("q1").is_some());
        let deny = Reply::Approval(crate::types::ApprovalDecision::Deny);
        client.respond("q1", &deny).unwrap();
        while client.pump() {}
        let respond = client.transport().requests(Method::RequestRespond);
        assert_eq!(
            respond[0].params,
            json!({ "session": "s1", "request": "q1", "decision": "deny" })
        );
        assert_eq!(client.error(), None);
    }

    #[test]
    fn a_request_of_a_session_not_shown_opens_when_it_is_selected() {
        let mut client = connected();
        let approval =
            crate::fixtures::request("q1", "s2", crate::types::RequestKind::Command, "rm", &[]);
        client.transport_mut().push_request(&approval);
        assert!(!client.pump());
        client.select("s1");
        client.transport_mut().push_request(&approval);
        while client.pump() {}
        assert!(client.timeline().unwrap().row("q1").is_none());
        client.select("s2");
        assert!(client.timeline().unwrap().row("q1").is_some());
        while client.pump() {}
        // The snapshot of `s2` has the request too.
        assert!(client.timeline().unwrap().row("q1").is_some());
    }

    #[test]
    fn a_respond_clears_the_previous_error() {
        let mut client = connected();
        client.select("missing");
        while client.pump() {}
        assert!(client.error().is_some());
        client.select("s1");
        while client.pump() {}
        let deny = Reply::Approval(crate::types::ApprovalDecision::Deny);
        client.respond("q1", &deny).unwrap();
        assert_eq!(client.error(), None);
    }
    #[test]
    fn a_scripted_turn_streams_and_the_composer_requests_go_out() {
        let mut client = connected();
        client.transport_mut().set_items(
            "s1",
            vec![item(
                "u0",
                "t0",
                ItemKind::UserMessage,
                ItemStatus::Completed,
                "earlier",
            )],
        );
        client.select("s1");
        while client.pump() {}
        let subscribe = client.transport().requests(Method::SessionSubscribe);
        assert_eq!(
            subscribe[0].params,
            json!({ "session": "s1", "snapshot": "full" })
        );
        assert_eq!(client.timeline().map(|t| t.rows().len()), Some(1));

        client
            .submit("hello there", TurnMode::Steer, Vec::new())
            .unwrap();
        let mut start = client
            .transport()
            .requests(Method::TurnStart)
            .remove(0)
            .params;
        let request = start["client_request_id"].take();
        assert_eq!(request.as_str().map(str::len), Some(32));
        assert_eq!(
            start,
            json!({
                "session": "s1",
                "input": { "text": "hello there" },
                "mode": "steer",
                "client_request_id": null
            })
        );
        while client.pump() {}
        assert_eq!(
            client.take_note(),
            Some(ComposerNote::Sent("hello there".into()))
        );

        let host = client.transport_mut();
        let turn = json!({ "id": "t1", "status": "running", "input_item": "u1" });
        host.push_event(&event(Some(1), "s1", EventType::TurnStarted, turn))
            .unwrap();
        let agent = item("a1", "t1", ItemKind::AgentMessage, ItemStatus::Running, "");
        host.push_event(&event(Some(2), "s1", EventType::ItemStarted, json!(agent)))
            .unwrap();
        let mut offset = 0;
        for (seq, chunk) in (3..).zip(["Hel", "lo ", "world"]) {
            let data = json!({ "item": "a1", "field": "text", "offset": offset, "text": chunk });
            host.push_event(&event(Some(seq), "s1", EventType::ItemDelta, data))
                .unwrap();
            offset += chunk.len();
        }
        assert!(client.pump());
        let timeline = client.timeline().unwrap();
        assert!(timeline.running());
        assert_eq!(timeline.rows()[1].text, "Hello world");

        client.interrupt().unwrap();
        let interrupt = client.transport().requests(Method::TurnInterrupt);
        assert_eq!(interrupt[0].params, json!({ "session": "s1" }));

        let done = json!({ "status": "interrupted" });
        client
            .transport_mut()
            .push_event(&event(Some(6), "s1", EventType::TurnCompleted, done))
            .unwrap();
        client.pump();
        assert!(!client.timeline().unwrap().running());
        assert_eq!(client.error(), None);
    }

    fn selected() -> Client<FakeHost> {
        let mut client = connected();
        client.select("s1");
        while client.pump() {}
        client
    }

    fn entry(id: &str, text: &str) -> QueueEntry {
        QueueEntry {
            id: id.into(),
            author: None,
            text: text.into(),
            mode: TurnMode::Queue,
            at: String::new(),
            image_count: 0,
        }
    }

    fn turn_event(client: &mut Client<FakeHost>, seq: i64, kind: EventType, data: Value) {
        let event = event(Some(seq), "s1", kind, data);
        client.transport_mut().push_event(&event).unwrap();
        while client.pump() {}
    }

    #[test]
    fn an_uncertain_error_holds_the_text_and_a_refusal_does_not() {
        let mut client = selected();
        let host = client.transport_mut();
        host.refuse_as(Method::TurnStart, "runner died", ErrorKind::Internal);
        client.submit("hi", TurnMode::Steer, Vec::new()).unwrap();
        while client.pump() {}
        let hold = client.queue().hold().unwrap();
        assert_eq!((hold.kind, hold.text.as_str()), (HoldKind::DraftSend, "hi"));
        client.queue_mut().release_hold();
        for kind in [
            ErrorKind::CursorGone,
            ErrorKind::Conflict,
            ErrorKind::SettingScope,
        ] {
            client
                .transport_mut()
                .refuse_as(Method::TurnStart, "?", kind);
            client.submit("hi", TurnMode::Steer, Vec::new()).unwrap();
            while client.pump() {}
            assert!(client.queue_mut().release_hold().is_some(), "{kind:?}");
        }
        client
            .transport_mut()
            .refuse(Method::TurnStart, "bad input");
        client.submit("again", TurnMode::Steer, Vec::new()).unwrap();
        while client.pump() {}
        assert!(client.queue().hold().is_none() && client.queue().flight().is_none());
    }

    #[test]
    fn a_line_over_the_limit_is_a_refusal_not_a_hold() {
        let mut client = selected();
        let text = "x".repeat(crate::jsonrpc::MESSAGE_BYTES_MAX);
        client.submit(&text, TurnMode::Steer, Vec::new()).unwrap();
        assert!(client.queue().hold().is_none() && client.queue().flight().is_none());
        assert!(client.error().unwrap().contains("over the limit"));
        assert!(client.transport().requests(Method::TurnStart).is_empty());
    }

    #[test]
    fn stop_clears_the_host_queue_and_no_local_entry_goes_after_the_turn() {
        let mut client = connected();
        client
            .transport_mut()
            .set_queue("s1", vec![entry("h1", "R")]);
        client.select("s1");
        while client.pump() {}
        let turn = json!({ "id": "t1", "status": "running", "input_item": "u1" });
        turn_event(&mut client, 1, EventType::TurnStarted, turn);
        client.submit("A", TurnMode::Queue, Vec::new()).unwrap();
        assert_eq!(client.stop(1), Ok(StopDecision::ClearAndAbort));
        assert_eq!(client.take_note(), Some(ComposerNote::Restore("A".into())));
        assert_eq!(client.transport().requests(Method::QueueClear).len(), 1);
        while client.pump() {}
        assert_eq!(client.take_note(), Some(ComposerNote::Restore("R".into())));
        let done = json!({ "status": "interrupted" });
        turn_event(&mut client, 9, EventType::TurnCompleted, done);
        assert!(client.transport().requests(Method::TurnStart).is_empty());
        // With an empty host queue, Stop still withdraws it.
        turn_event(
            &mut client,
            10,
            EventType::TurnStarted,
            json!({ "id": "t2", "status": "running" }),
        );
        client.stop(100_000).unwrap();
        assert_eq!(client.transport().requests(Method::QueueClear).len(), 2);
    }

    #[test]
    fn stop_with_a_hold_sends_neither_clear_nor_interrupt() {
        let mut client = selected();
        let turn = json!({ "id": "t1", "status": "running", "input_item": "u1" });
        turn_event(&mut client, 1, EventType::TurnStarted, turn);
        client.submit("now", TurnMode::Steer, Vec::new()).unwrap();
        client.queue_mut().lost();
        assert_eq!(client.stop(1), Err(QueueError::CheckDelivery));
        assert!(client.transport().requests(Method::QueueClear).is_empty());
        assert!(
            client
                .transport()
                .requests(Method::TurnInterrupt)
                .is_empty()
        );
        // The refused press does not count: once the hold is released, Stop goes at once.
        client.queue_mut().release_hold();
        assert_eq!(client.stop(2), Ok(StopDecision::ClearAndAbort));
        assert_eq!(client.transport().requests(Method::TurnInterrupt).len(), 1);
    }

    #[test]
    fn the_sent_reply_of_a_session_not_shown_waits_for_its_draft() {
        let mut client = selected();
        client.submit("one", TurnMode::Steer, Vec::new()).unwrap();
        client.select("s2");
        while client.pump() {}
        assert_eq!(client.take_note(), None);
        assert!(client.take_parked_notes("s2").is_empty());
        assert_eq!(
            client.take_parked_notes("s1"),
            vec![ComposerNote::Sent("one".into())]
        );
    }

    #[test]
    fn a_turn_that_ends_while_its_session_is_parked_lets_its_queue_go() {
        let mut client = selected();
        let turn = json!({ "id": "t1", "status": "running", "input_item": "u1" });
        turn_event(&mut client, 1, EventType::TurnStarted, turn);
        client.submit("later", TurnMode::Queue, Vec::new()).unwrap();
        client.select("s2");
        while client.pump() {}
        let done = json!({ "status": "completed" });
        turn_event(&mut client, 2, EventType::TurnCompleted, done);
        assert!(client.transport().requests(Method::TurnStart).is_empty());
        client.select("s1");
        while client.pump() {}
        let starts = client.transport().requests(Method::TurnStart);
        assert_eq!(starts.len(), 1);
        assert_eq!(starts[0].params["input"]["text"], "later");
    }

    #[test]
    fn each_session_keeps_its_hold_and_a_late_reply_stays_with_its_session() {
        let mut client = selected();
        client.submit("lost", TurnMode::Steer, Vec::new()).unwrap();
        client.queue_mut().lost();
        client.select("s2");
        assert!(client.queue().is_empty());
        client.select("s1");
        assert_eq!(client.queue().hold().map(|h| h.text.as_str()), Some("lost"));
        client.queue_mut().release_hold();
        while client.pump() {}
        // The reply of s1's call comes after s2 has sent its own.
        client.submit("one", TurnMode::Steer, Vec::new()).unwrap();
        client.select("s2");
        client.submit("two", TurnMode::Steer, Vec::new()).unwrap();
        while client.pump() {}
        assert_eq!(client.take_note(), Some(ComposerNote::Sent("two".into())));
        assert!(client.queue().flight().is_none());
        client.select("s1");
        assert!(client.queue().flight().is_none() && client.queue().hold().is_none());
    }

    #[test]
    fn a_query_over_the_limit_asks_for_no_files() {
        let mut client = selected();
        client.find_files(&"a".repeat(QUERY_BYTES_MAX + 1));
        client.find_files("src");
        let asked = client.transport().requests(Method::FilesFind);
        assert_eq!(asked.len(), 1);
        assert_eq!(asked[0].params["query"], json!("src"));
    }

    #[test]
    fn a_new_selection_unsubscribes_the_previous_session() {
        let mut client = connected();
        client.select("s1");
        client.select("s2");
        while client.pump() {}
        let unsubscribe = client.transport().requests(Method::SessionUnsubscribe);
        assert_eq!(unsubscribe[0].params, json!({ "session": "s1" }));
        assert_eq!(client.selected(), Some("s2"));
    }

    #[test]
    fn a_selection_before_the_handshake_sends_no_unsubscribe() {
        let mut client = Client::new(FakeHost::new(Vec::new()), None);
        client.select("s1");
        client.select("s2");
        assert_eq!(client.error(), None);
        assert!(client.transport().received().is_empty());
        assert_eq!(client.selected(), Some("s2"));
    }

    #[test]
    fn a_closed_link_stops_requests_until_the_next_handshake() {
        let mut client = connected();
        client.select("s1");
        client.transport_mut().close();
        client.pump();
        assert!(matches!(
            client.state(),
            ConnectionState::Disconnected { .. }
        ));
        assert!(!client.ready());
        client.submit("x", TurnMode::Steer, Vec::new()).unwrap();
        assert_eq!(client.error(), Some("not connected to the host"));
        assert!(client.queue().flight().is_none() && client.queue().hold().is_none());
    }

    #[test]
    fn an_error_reply_is_kept_for_the_status_line() {
        let mut client = connected();
        client.select("missing");
        while client.pump() {}
        assert_eq!(client.error(), Some("session/subscribe: no such session"));
    }

    #[test]
    fn a_setting_write_with_no_session_or_project_is_refused() {
        let mut client = Client::new(FakeHost::new(Vec::new()), None);
        while client.pump() {}
        client.write_setting_in(
            WriteScope::Project,
            SettingKey::SandboxNet,
            json!("localhost"),
        );
        assert!(
            client
                .transport()
                .requests(Method::SettingsWrite)
                .is_empty()
        );
        assert_eq!(
            client.error(),
            Some("settings/write: no session or project to write sandbox_net to")
        );
        // A session write needs a session even when the project is known.
        let mut client = connected();
        client.write_setting(SettingKey::Model, "m");
        assert!(
            client
                .transport()
                .requests(Method::SettingsWrite)
                .is_empty()
        );
        client.write_setting_in(WriteScope::Project, SettingKey::Theme, json!("nord"));
        let written = client.transport().requests(Method::SettingsWrite);
        assert_eq!(
            written[0].params,
            json!({ "session": "", "root": "/p", "scope": "project", "key": "theme", "value": "nord" })
        );
    }

    #[test]
    fn a_setting_shows_its_new_value_only_after_the_write_succeeds() {
        let mut client = connected();
        client.select("s1");
        while client.pump() {}
        client
            .transport_mut()
            .refuse(Method::SettingsWrite, "denied");
        client.write_setting_in(WriteScope::Project, SettingKey::SandboxLevel, json!("off"));
        assert_eq!(client.panels().setting(SettingKey::SandboxLevel), None);
        while client.pump() {}
        assert_eq!(client.panels().setting(SettingKey::SandboxLevel), None);
        assert_eq!(client.error(), Some("settings/write: denied"));
        let mut client = connected();
        client.select("s1");
        while client.pump() {}
        client.write_setting_in(
            WriteScope::Project,
            SettingKey::SandboxLevel,
            json!("locked"),
        );
        assert_eq!(client.panels().setting(SettingKey::SandboxLevel), None);
        while client.pump() {}
        assert_eq!(
            client.panels().setting(SettingKey::SandboxLevel),
            Some(&json!("locked"))
        );
        let read = client.transport().requests(Method::SettingsRead);
        assert_eq!(read.last().unwrap().params["root"], json!("/p"));
    }
}
