//! An in-memory host for tests and scenes: it answers requests from a fixed list of sessions and
//! sends the events a test queues. No socket, no thread, no clock.

use std::collections::VecDeque;

use serde_json::{Value, json};

use crate::jsonrpc::{
    CODE_METHOD_NOT_FOUND, CODE_PARSE_ERROR, ErrorData, PROTOCOL_VERSION, RpcError, decode_request,
    encode_error, encode_notification, encode_result,
};
use crate::transport::{Transport, TransportError};
use crate::types::{ErrorKind, Event, Method, ServerMethod, Session};

#[derive(Debug, Default)]
pub struct FakeHost {
    sessions: Vec<Session>,
    /// Lines for the client, with their LF.
    outbox: VecDeque<String>,
    /// Every request line the client sent, in order.
    received: Vec<String>,
    closed: bool,
}

impl FakeHost {
    pub fn new(sessions: Vec<Session>) -> FakeHost {
        FakeHost {
            sessions,
            ..FakeHost::default()
        }
    }

    /// The request lines received so far, without their LF.
    pub fn received(&self) -> &[String] {
        &self.received
    }

    /// Queues an `event` notification for the client.
    pub fn push_event(&mut self, event: &Event) -> Result<(), TransportError> {
        let params =
            serde_json::to_value(event).map_err(|error| TransportError::Encode(error.into()))?;
        self.outbox
            .push_back(encode_notification(ServerMethod::Event, &params)?);
        Ok(())
    }

    /// Ends the connection: the next send or poll after the queued lines is `Closed`.
    pub fn close(&mut self) {
        self.closed = true;
    }

    fn reply(&mut self, line: &str) -> Result<String, TransportError> {
        let request = match decode_request(line) {
            Ok(request) => request,
            Err(error) => {
                let id = serde_json::from_str::<Value>(line)
                    .ok()
                    .and_then(|v| v.get("id").cloned())
                    .unwrap_or(Value::Null);
                let error = rpc_error(CODE_PARSE_ERROR, error.to_string(), ErrorKind::Parse);
                return Ok(encode_error(&id, &error)?);
            }
        };
        let id = json!(request.id);
        let line = match request.method {
            Method::Initialize => {
                encode_result(&id, &json!({ "protocol_version": PROTOCOL_VERSION }))?
            }
            Method::ProjectSessions => encode_result(&id, &json!({ "sessions": self.sessions }))?,
            other => {
                let message = format!("the fake host does not serve {}", other.as_str());
                encode_error(
                    &id,
                    &rpc_error(CODE_METHOD_NOT_FOUND, message, ErrorKind::MethodNotFound),
                )?
            }
        };
        Ok(line)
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
        let reply = self.reply(line)?;
        self.outbox.push_back(reply);
        Ok(())
    }

    fn poll_line(&mut self) -> Result<Option<String>, TransportError> {
        match self.outbox.pop_front() {
            Some(mut line) => {
                line.pop();
                Ok(Some(line))
            }
            None if self.closed => Err(TransportError::Closed),
            None => Ok(None),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::jsonrpc::{Incoming, decode_line, encode_request};
    use crate::types::{EventType, SessionStatus};

    fn session(id: &str, title: &str) -> Session {
        Session {
            id: id.into(),
            project: "p".into(),
            title: title.into(),
            created_at: String::new(),
            status: SessionStatus::Idle,
            settings_rev: 0,
            last_seq: 0,
            held: false,
            held_outside: false,
        }
    }

    fn next(host: &mut FakeHost) -> Incoming {
        let line = host.poll_line().unwrap().expect("a line");
        decode_line(&line).unwrap()
    }

    #[test]
    fn the_fake_host_lists_its_sessions() {
        let mut host = FakeHost::new(vec![session("s1", "One"), session("s2", "Two")]);
        assert_eq!(host.poll_line().unwrap(), None);
        host.send_line(&encode_request(1, Method::Initialize, &json!({})).unwrap())
            .unwrap();
        host.send_line(
            &encode_request(2, Method::ProjectSessions, &json!({ "project": "p" })).unwrap(),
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
        assert_eq!(host.received().len(), 2);
    }

    #[test]
    fn the_fake_host_refuses_a_method_it_does_not_serve() {
        let mut host = FakeHost::new(Vec::new());
        host.send_line(&encode_request(7, Method::TurnStart, &json!({})).unwrap())
            .unwrap();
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
        let event = Event {
            seq: Some(1),
            session: "s1".into(),
            turn: None,
            item: None,
            kind: EventType::SessionUpdated,
            author: None,
            at: "t".into(),
            data: json!({}),
        };
        host.push_event(&event).unwrap();
        host.close();
        assert_eq!(next(&mut host), Incoming::Event(event));
        assert!(matches!(host.poll_line(), Err(TransportError::Closed)));
        assert!(matches!(
            host.send_line("{}\n"),
            Err(TransportError::Closed)
        ));
    }
}
