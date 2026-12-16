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
use crate::queue::{
    Call, Outcome, Queue, QueueError, Reply as QueueReply, StopDecision, StopGuard,
};
use crate::sessions::Sessions;
use crate::timeline::{Change, Reply, Timeline};
use crate::transport::{ConnectionState, Inbound, Transport, TransportError, Wake};
use crate::types::{
    ClientCapabilities, ClientInfo, CommandInfo, CommandsListResult, EventType, FilesFindParams,
    FilesFindResult, Image, InitializeParams, Input, Method, ModelInfo, ModelListParams,
    ModelListResult, MutateParams, ProjectSessionsParams, ProjectSessionsResult, QueueCancelParams,
    QueueClearResult, QueueEntry, QueueResult, Request, RequestCapability, RespondParams,
    SessionParams, SettingsWriteParams, SkillInfo, SnapshotMode, SubscribeParams, SubscribeResult,
    TurnMode, TurnStartParams, WriteScope,
};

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
    /// The call the queue has in flight.
    Queue(Method),
    QueueList {
        session: String,
    },
    Commands,
    Models,
    Files {
        query: String,
    },
    /// A reply with no state to read (`turn/interrupt`, `session/unsubscribe`, `settings/write`).
    Ack(Method),
}

/// What the composer does after a reply.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ComposerNote {
    /// The host took the composer's own text: empty it.
    Sent,
    /// Put this text in the composer.
    Replace(String),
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
    queue: Queue,
    catalog: Catalog,
    stop: StopGuard,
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
            queue: Queue::new(CLIENT_NAME),
            catalog: Catalog::default(),
            stop: StopGuard::default(),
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

    /// Stop: the first press withdraws the host's queue and interrupts; another one within
    /// `STOP_WAIT_MS` waits for the turn to end.
    pub fn stop(&mut self, now_ms: u64) -> StopDecision {
        let decision = self.stop.request_stop(self.running(), now_ms);
        if decision == StopDecision::ClearAndAbort
            && !self.queue.remote().is_empty()
            && let Ok(Outcome::Call(call)) = self.queue.clear()
        {
            self.dispatch(call, Vec::new());
        }
        if decision != StopDecision::Ignored {
            // A failed send is kept in `error`.
            let _sent = self.interrupt();
        }
        decision
    }

    /// Asks for the project's paths that match `query`, once per query.
    pub fn find_files(&mut self, query: &str) {
        if self.catalog.files_asked.as_deref() == Some(query) {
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

    /// `settings/write` of a session key (`model`, `mode`, `thinking`).
    pub fn write_setting(&mut self, key: &str, value: &str) {
        let Some(session) = self.selected().map(str::to_owned) else {
            return;
        };
        let params = SettingsWriteParams {
            session,
            scope: WriteScope::Session,
            key: key.to_owned(),
            value: Value::String(value.to_owned()),
        };
        self.request_or_note(Method::SettingsWrite, &params);
    }

    /// Sends the queue's call; one that may have reached the host becomes its hold.
    fn dispatch(&mut self, call: Call, images: Vec<Image>) {
        let Some(session) = self.selected().map(str::to_owned) else {
            self.queue.refused();
            return;
        };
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
                self.queued_request(Method::TurnStart, &params)
            }
            Call::Cancel { id, request, .. } => {
                let params = QueueCancelParams {
                    session,
                    id,
                    client_request_id: Some(request),
                };
                self.queued_request(Method::QueueCancel, &params)
            }
            Call::Clear { request } => {
                let params = MutateParams {
                    session,
                    client_request_id: Some(request),
                };
                self.queued_request(Method::QueueClear, &params)
            }
        };
        match result {
            Ok(()) => {}
            Err(error @ TransportError::NotConnected) => {
                self.queue.refused();
                self.error = Some(error.to_string());
            }
            Err(error) => {
                self.queue.lost();
                self.error = Some(error.to_string());
            }
        }
    }

    fn queued_request(
        &mut self,
        method: Method,
        params: &impl Serialize,
    ) -> Result<(), TransportError> {
        if !self.ready {
            return Err(TransportError::NotConnected);
        }
        self.send(method, params, Pending::Queue(method))
    }

    /// Shows `session` and subscribes to it; the previous one is unsubscribed while the link is
    /// ready (a new link has no subscriptions to end).
    pub fn select(&mut self, session: &str) {
        if self.selected() == Some(session) {
            return;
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
        self.queue.reset();
        self.catalog = Catalog::default();
        self.stop.clear();
        self.subscribe();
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
        self.queue.lost();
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
                if self.selected() == Some(event.session.as_str()) {
                    changed |= self.queue_event(event.kind, event.seq, &event.data);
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
        let value = match result {
            Ok(value) => value,
            Err(error) => {
                if matches!(pending, Pending::Queue(_)) {
                    self.queue.refused();
                }
                self.error = Some(format!("{}: {}", pending_name(&pending), error.message));
                return true;
            }
        };
        match pending {
            Pending::Initialize => {
                self.ready = true;
                self.error = None;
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
            Pending::Queue(_) => self.queue_reply(&value),
            Pending::QueueList { ref session } => {
                if self.selected() != Some(session.as_str()) {
                    return false;
                }
                if let Some(result) = self.decode::<QueueResult>(&pending, value)
                    && let Err(error) = self.queue.load(result.queue)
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
            Pending::Ack(_) => false,
        }
    }

    /// The host took the queue's call in flight: the composer may get text back.
    fn queue_reply(&mut self, value: &Value) -> bool {
        let draft = matches!(self.queue.flight(), Some(Call::Start { key: None, .. }));
        let seq = value.get("seq").and_then(Value::as_i64).unwrap_or(0);
        let withdrawn = serde_json::from_value::<QueueClearResult>(value.clone())
            .map(|result| result.withdrawn)
            .unwrap_or_default();
        self.note = match self.queue.accepted(seq, &withdrawn) {
            QueueReply::Done if draft => Some(ComposerNote::Sent),
            QueueReply::Done => self.note.take(),
            QueueReply::Edit(text) | QueueReply::Restore(text) => Some(ComposerNote::Replace(text)),
        };
        true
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
        match serde_json::from_value(value) {
            Ok(result) => Some(result),
            Err(error) => {
                self.error = Some(format!("{}: {error}", pending_name(pending)));
                None
            }
        }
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

fn pending_name(pending: &Pending) -> &'static str {
    match pending {
        Pending::Initialize => Method::Initialize.as_str(),
        Pending::Sessions => Method::ProjectSessions.as_str(),
        Pending::Subscribe { .. } => Method::SessionSubscribe.as_str(),
        Pending::QueueList { .. } => Method::QueueList.as_str(),
        Pending::Commands => Method::CommandsList.as_str(),
        Pending::Models => Method::ModelList.as_str(),
        Pending::Files { .. } => Method::FilesFind.as_str(),
        Pending::Queue(method) | Pending::Ack(method) => method.as_str(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::fake::FakeHost;
    use crate::fixtures::{event, item, session};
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
        let start = client.transport().requests(Method::TurnStart);
        assert_eq!(
            start[0].params,
            json!({
                "session": "s1",
                "input": { "text": "hello there" },
                "mode": "steer",
                "client_request_id": "ymir-gui-rs-1"
            })
        );
        while client.pump() {}
        assert_eq!(client.take_note(), Some(ComposerNote::Sent));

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
}
