//! The client side of the wire over any `Transport`: the `initialize` handshake, request ids, the
//! replies it waits for, and the session list and timeline the events keep current. It never
//! blocks: a send queues a line, and `pump` takes what the transport has.

use std::collections::HashMap;

use serde::Serialize;
use serde_json::Value;

use crate::jsonrpc::{
    INITIALIZED_LINE, Incoming, PROTOCOL_VERSION, RpcError, decode_line, encode_request,
};
use crate::sessions::Sessions;
use crate::timeline::{Change, Reply, Timeline};
use crate::transport::{ConnectionState, Inbound, Transport, TransportError, Wake};
use crate::types::{
    ClientCapabilities, ClientInfo, InitializeParams, Input, Method, ProjectSessionsParams,
    ProjectSessionsResult, Request, RequestCapability, RespondParams, SessionParams, SnapshotMode,
    SubscribeParams, SubscribeResult, TurnStartParams,
};

pub const CLIENT_NAME: &str = "ymir-gui-rs";
pub const CLIENT_VERSION: &str = env!("CARGO_PKG_VERSION");

/// What a reply answers.
#[derive(Clone, Debug, PartialEq, Eq)]
enum Pending {
    Initialize,
    Sessions,
    Subscribe {
        session: String,
    },
    /// A reply with no state to read (`turn/start`, `turn/interrupt`, `session/unsubscribe`).
    Ack(Method),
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
    /// The host acknowledged a `turn/start` since `take_turn_accepted` was last called.
    turn_accepted: bool,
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
            turn_accepted: false,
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

    /// Takes everything the transport has; returns whether anything the view shows changed.
    pub fn pump(&mut self) -> bool {
        let mut changed = false;
        while let Some(inbound) = self.transport.poll() {
            changed |= match inbound {
                Inbound::State(state) => self.set_state(state),
                Inbound::Line(line) => self.read_line(&line),
            };
        }
        changed
    }

    /// A `turn/start` waits for its reply.
    pub fn turn_starting(&self) -> bool {
        self.pending
            .values()
            .any(|pending| *pending == Pending::Ack(Method::TurnStart))
    }

    /// Whether the host acknowledged a `turn/start` since the last call: the composer's text went
    /// out and may be cleared.
    pub fn take_turn_accepted(&mut self) -> bool {
        std::mem::take(&mut self.turn_accepted)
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
        self.subscribe();
    }

    /// Sends `turn/start` with `text` to the selected session. A failed send is also kept in
    /// `error`; so is the host's refusal when its reply comes.
    pub fn start_turn(&mut self, text: &str) -> Result<(), TransportError> {
        self.error = None;
        let result = match self.selected() {
            Some(session) => {
                let params = TurnStartParams {
                    session: session.to_owned(),
                    input: Input { text: text.into() },
                };
                self.request(Method::TurnStart, &params)
            }
            None => Err(TransportError::NotConnected),
        };
        self.note(&result);
        result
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
            Pending::Sessions => match serde_json::from_value::<ProjectSessionsResult>(value) {
                Ok(result) => {
                    self.sessions.set(result);
                    true
                }
                Err(error) => {
                    self.error = Some(format!("project/sessions: {error}"));
                    true
                }
            },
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
                        true
                    }
                    Ok(SubscribeResult { snapshot: None, .. }) => false,
                    Err(error) => {
                        self.error = Some(format!("session/subscribe: {error}"));
                        true
                    }
                }
            }
            Pending::Ack(Method::TurnStart) => {
                self.turn_accepted = true;
                true
            }
            Pending::Ack(_) => false,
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
        Pending::Ack(method) => method.as_str(),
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

        client.start_turn("hello there").unwrap();
        let start = client.transport().requests(Method::TurnStart);
        assert_eq!(
            start[0].params,
            json!({ "session": "s1", "input": { "text": "hello there" } })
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
        assert!(matches!(
            client.start_turn("x"),
            Err(TransportError::NotConnected)
        ));
    }

    #[test]
    fn an_error_reply_is_kept_for_the_status_line() {
        let mut client = connected();
        client.select("missing");
        while client.pump() {}
        assert_eq!(client.error(), Some("session/subscribe: no such session"));
    }
}
