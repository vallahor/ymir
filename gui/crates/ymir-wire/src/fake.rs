//! An in-memory host for tests and scenes: it answers requests from a fixed list of sessions and
//! sends the events a test queues. No socket, no thread, no clock.

use std::collections::{HashMap, VecDeque};

use serde_json::{Value, json};

use crate::jsonrpc::{
    CODE_METHOD_NOT_FOUND, CODE_PARSE_ERROR, ErrorData, PROTOCOL_VERSION, Request, RpcError,
    decode_request, encode_error, encode_notification, encode_result,
};
use crate::transport::{ConnectionState, Inbound, Transport, TransportError};
use crate::types::{
    ErrorKind, Event, Item, Method, Request as WireRequest, ServerMethod, Session, Snapshot,
    SubscribeParams, SubscribeResult,
};

#[derive(Debug, Default)]
pub struct FakeHost {
    sessions: Vec<Session>,
    /// The items of each session's snapshot.
    items: HashMap<String, Vec<Item>>,
    /// The open requests of each session's snapshot, until a `request/respond` answers them.
    requests: HashMap<String, Vec<WireRequest>>,
    /// What the client gets next: the `Connected` state first, then lines.
    outbox: VecDeque<Inbound>,
    /// Every line the client sent, in order, without its LF.
    received: Vec<String>,
    connected: bool,
    closed: bool,
    /// The methods the host answers with an error, and its message.
    refusals: HashMap<Method, String>,
}

impl FakeHost {
    pub fn new(sessions: Vec<Session>) -> FakeHost {
        FakeHost {
            sessions,
            ..FakeHost::default()
        }
    }

    /// The items the snapshot of `session` gives.
    pub fn set_items(&mut self, session: &str, items: Vec<Item>) {
        self.items.insert(session.to_owned(), items);
    }

    /// Opens `request` in the snapshot of its session, without sending it.
    pub fn open_request(&mut self, request: &WireRequest) {
        let open = self.requests.entry(request.session.clone()).or_default();
        open.retain(|kept| kept.request != request.request);
        open.push(request.clone());
    }

    /// Answers every later request of `method` with an `invalid_request` error of `message`.
    pub fn refuse(&mut self, method: Method, message: &str) {
        self.refusals.insert(method, message.to_owned());
    }

    /// The lines received so far, without their LF.
    pub fn received(&self) -> &[String] {
        &self.received
    }

    /// The requests of `method` received so far, decoded.
    pub fn requests(&self, method: Method) -> Vec<Request> {
        self.received
            .iter()
            .filter_map(|line| decode_request(line).ok())
            .filter(|request| request.method == method)
            .collect()
    }

    /// Queues an `event` notification for the client.
    pub fn push_event(&mut self, event: &Event) -> Result<(), TransportError> {
        let params =
            serde_json::to_value(event).map_err(|error| TransportError::Encode(error.into()))?;
        let line = encode_notification(ServerMethod::Event, &params)?;
        self.queue_line(line);
        Ok(())
    }

    /// Opens `request` (`open_request`) and queues it as a `request/approval` (an approval kind)
    /// or a `request/dialog` for the client, with the id `h_<request>`.
    pub fn push_request(&mut self, request: &WireRequest) {
        self.open_request(request);
        let method = if request.kind.is_approval() {
            ServerMethod::RequestApproval
        } else {
            ServerMethod::RequestDialog
        };
        let line = json!({
            "jsonrpc": "2.0",
            "id": format!("h_{}", request.request),
            "method": method.as_str(),
            "params": request,
        });
        self.outbox.push_back(Inbound::Line(line.to_string()));
    }

    /// Ends the connection: after the queued lines the client reads `Disconnected`, then a send
    /// is `Closed`.
    pub fn close(&mut self) {
        self.closed = true;
        self.outbox
            .push_back(Inbound::State(ConnectionState::Disconnected {
                reason: "the fake host closed".into(),
            }));
    }

    fn queue_line(&mut self, mut line: String) {
        line.pop();
        self.outbox.push_back(Inbound::Line(line));
    }

    fn reply(&mut self, line: &str) -> Result<Option<String>, TransportError> {
        let request = match decode_request(line) {
            Ok(request) => request,
            Err(error) => {
                let message = serde_json::from_str::<Value>(line).ok();
                if message
                    .as_ref()
                    .is_some_and(|m| m.get("id").is_none() && m.get("method").is_some())
                {
                    // A notification (`initialized`): no reply.
                    return Ok(None);
                }
                let id = message
                    .and_then(|v| v.get("id").cloned())
                    .unwrap_or(Value::Null);
                let error = rpc_error(CODE_PARSE_ERROR, error.to_string(), ErrorKind::Parse);
                return Ok(Some(encode_error(&id, &error)?));
            }
        };
        let id = json!(request.id);
        if let Some(message) = self.refusals.get(&request.method) {
            let error = rpc_error(-32600, message.clone(), ErrorKind::InvalidRequest);
            return Ok(Some(encode_error(&id, &error)?));
        }
        let line = match request.method {
            Method::Initialize => {
                encode_result(&id, &json!({ "protocol_version": PROTOCOL_VERSION }))?
            }
            Method::ProjectSessions => encode_result(&id, &json!({ "sessions": self.sessions }))?,
            Method::SessionSubscribe => match self.subscribe(&request.params) {
                Some(result) => encode_result(&id, &json!(result))?,
                None => encode_error(
                    &id,
                    &rpc_error(-32602, "no such session".into(), ErrorKind::NotFound),
                )?,
            },
            Method::TurnStart => {
                let item = format!("u{}", request.id);
                encode_result(&id, &json!({ "item": item, "queued": false, "seq": 0 }))?
            }
            Method::TurnInterrupt | Method::SessionUnsubscribe => encode_result(&id, &json!({}))?,
            Method::RequestRespond => {
                let answered = request.params.get("request").and_then(Value::as_str);
                for open in self.requests.values_mut() {
                    open.retain(|kept| Some(kept.request.as_str()) != answered);
                }
                encode_result(&id, &json!({ "seq": 0 }))?
            }
            other => {
                let message = format!("the fake host does not serve {}", other.as_str());
                encode_error(
                    &id,
                    &rpc_error(CODE_METHOD_NOT_FOUND, message, ErrorKind::MethodNotFound),
                )?
            }
        };
        Ok(Some(line))
    }

    fn subscribe(&self, params: &Value) -> Option<SubscribeResult> {
        let params: SubscribeParams = serde_json::from_value(params.clone()).ok()?;
        let session = self.sessions.iter().find(|s| s.id == params.session)?;
        Some(SubscribeResult {
            last_seq: session.last_seq,
            snapshot: Some(Snapshot {
                snapshot_seq: session.last_seq,
                session: session.clone(),
                turn: None,
                items: self.items.get(&session.id).cloned().unwrap_or_default(),
                requests: self.requests.get(&session.id).cloned().unwrap_or_default(),
            }),
        })
    }
}

fn rpc_error(code: i64, message: String, kind: ErrorKind) -> RpcError {
    RpcError {
        code,
        message,
        data: Some(ErrorData {
            kind,
            capability: String::new(),
        }),
    }
}

impl Transport for FakeHost {
    fn send_line(&mut self, line: &str) -> Result<(), TransportError> {
        if self.closed {
            return Err(TransportError::Closed);
        }
        let line = line.strip_suffix('\n').unwrap_or(line);
        self.received.push(line.to_owned());
        if let Some(reply) = self.reply(line)? {
            self.queue_line(reply);
        }
        Ok(())
    }

    fn poll(&mut self) -> Option<Inbound> {
        if !self.connected && !self.closed {
            self.connected = true;
            return Some(Inbound::State(ConnectionState::Connected { generation: 1 }));
        }
        self.outbox.pop_front()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::fixtures;
    use crate::jsonrpc::{Incoming, decode_line, encode_request};
    use crate::types::{EventType, SessionStatus};

    fn session(id: &str, title: &str) -> Session {
        fixtures::session(id, title, SessionStatus::Idle)
    }

    fn next(host: &mut FakeHost) -> Incoming {
        match host.poll() {
            Some(Inbound::Line(line)) => decode_line(&line).unwrap(),
            other => panic!("a line, not {other:?}"),
        }
    }

    #[test]
    fn the_fake_host_connects_then_lists_its_sessions() {
        let mut host = FakeHost::new(vec![session("s1", "One"), session("s2", "Two")]);
        assert_eq!(
            host.poll(),
            Some(Inbound::State(ConnectionState::Connected { generation: 1 }))
        );
        assert_eq!(host.poll(), None);
        host.send_line(&encode_request(1, Method::Initialize, &json!({})).unwrap())
            .unwrap();
        host.send_line(crate::jsonrpc::INITIALIZED_LINE).unwrap();
        host.send_line(
            &encode_request(2, Method::ProjectSessions, &json!({ "root": "/p" })).unwrap(),
        )
        .unwrap();
        assert_eq!(
            next(&mut host),
            Incoming::Reply {
                id: 1,
                result: Ok(json!({ "protocol_version": 1 }))
            }
        );
        let Incoming::Reply {
            id: 2,
            result: Ok(result),
        } = next(&mut host)
        else {
            panic!("the sessions reply")
        };
        let sessions: Vec<Session> = serde_json::from_value(result["sessions"].clone()).unwrap();
        assert_eq!(sessions, vec![session("s1", "One"), session("s2", "Two")]);
        assert_eq!(host.received().len(), 3);
        assert_eq!(host.requests(Method::ProjectSessions).len(), 1);
    }

    #[test]
    fn the_fake_host_refuses_a_method_it_does_not_serve() {
        let mut host = FakeHost::new(Vec::new());
        host.send_line(&encode_request(7, Method::SessionCreate, &json!({})).unwrap())
            .unwrap();
        host.poll();
        let Incoming::Reply {
            id: 7,
            result: Err(error),
        } = next(&mut host)
        else {
            panic!("an error reply")
        };
        assert_eq!(error.code, CODE_METHOD_NOT_FOUND);
        assert_eq!(
            error.data.map(|data| data.kind),
            Some(ErrorKind::MethodNotFound)
        );
    }

    #[test]
    fn the_fake_host_sends_queued_events_then_closes() {
        let mut host = FakeHost::new(Vec::new());
        host.poll();
        let event = fixtures::event(Some(1), "s1", EventType::SessionUpdated, json!({}));
        host.push_event(&event).unwrap();
        host.close();
        assert_eq!(next(&mut host), Incoming::Event(event));
        assert!(matches!(
            host.poll(),
            Some(Inbound::State(ConnectionState::Disconnected { .. }))
        ));
        assert_eq!(host.poll(), None);
        assert!(matches!(
            host.send_line("{}\n"),
            Err(TransportError::Closed)
        ));
    }
}
