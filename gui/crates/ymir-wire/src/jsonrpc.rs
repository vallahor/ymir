//! JSON-RPC 2.0 framing: a request, a reply and a notification as one line each, and the decode
//! of a line from either side.

use std::fmt;

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::types::{ErrorKind, Event, EventType, Method, ServerMethod};

pub const JSONRPC_VERSION: &str = "2.0";
/// The wire protocol version this client speaks (`ui/client/wire.zig`).
pub const PROTOCOL_VERSION: i64 = 1;
/// The longest message line the server sends or takes, without its LF.
pub const MESSAGE_BYTES_MAX: usize = 4 * 1024 * 1024;

/// The standard JSON-RPC codes the fake host replies with.
pub const CODE_PARSE_ERROR: i64 = -32700;
pub const CODE_METHOD_NOT_FOUND: i64 = -32601;

/// The `initialized` notification a client sends after the `initialize` reply.
pub const INITIALIZED_LINE: &str =
    "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}\n";
/// The `error` member of a reply.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct RpcError {
    pub code: i64,
    #[serde(default)]
    pub message: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub data: Option<ErrorData>,
}

/// The `error.data` of a reply.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct ErrorData {
    pub kind: ErrorKind,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub capability: String,
}

/// A request from a client, as the host decodes it.
#[derive(Clone, Debug, PartialEq)]
pub struct Request {
    pub id: i64,
    pub method: Method,
    pub params: Value,
}

/// A line from the server, decoded.
#[derive(Clone, Debug, PartialEq)]
pub enum Incoming {
    /// The reply to the request with this id.
    Reply {
        id: i64,
        result: Result<Value, RpcError>,
    },
    Event(Event),
    /// `request/approval` or `request/dialog`: the client answers with the same id.
    ServerRequest {
        id: Value,
        method: ServerMethod,
        params: Value,
    },
    HostClosing(Value),
    /// A method or an event type this client does not know: it ignores the line.
    Unknown(String),
}

#[derive(Debug)]
pub enum EncodeError {
    Json(serde_json::Error),
    TooLong { bytes: usize },
}

impl fmt::Display for EncodeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            EncodeError::Json(error) => write!(f, "encode: {error}"),
            EncodeError::TooLong { bytes } => {
                write!(
                    f,
                    "encode: a message of {bytes} bytes is over the limit of {MESSAGE_BYTES_MAX}"
                )
            }
        }
    }
}

impl std::error::Error for EncodeError {}

impl From<serde_json::Error> for EncodeError {
    fn from(error: serde_json::Error) -> EncodeError {
        EncodeError::Json(error)
    }
}

#[derive(Debug)]
pub enum DecodeError {
    Json(serde_json::Error),
    TooLong {
        bytes: usize,
    },
    /// Valid JSON that is not a message of this protocol; the text says which member is wrong.
    BadMessage(&'static str),
    UnknownMethod(String),
}

impl fmt::Display for DecodeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            DecodeError::Json(error) => write!(f, "decode: {error}"),
            DecodeError::TooLong { bytes } => {
                write!(
                    f,
                    "decode: a line of {bytes} bytes is over the limit of {MESSAGE_BYTES_MAX}"
                )
            }
            DecodeError::BadMessage(what) => write!(f, "decode: bad message: {what}"),
            DecodeError::UnknownMethod(method) => write!(f, "decode: unknown method {method:?}"),
        }
    }
}

impl std::error::Error for DecodeError {}

/// `{"jsonrpc":"2.0","id":..,"method":..,"params":..}` and its LF.
pub fn encode_request(id: i64, method: Method, params: &Value) -> Result<String, EncodeError> {
    finish(
        &json!({ "jsonrpc": JSONRPC_VERSION, "id": id, "method": method.as_str(), "params": params }),
    )
}

/// The success reply to the request `id`, and its LF.
pub fn encode_result(id: &Value, result: &Value) -> Result<String, EncodeError> {
    finish(&json!({ "jsonrpc": JSONRPC_VERSION, "id": id, "result": result }))
}

/// The error reply to the request `id`, and its LF.
pub fn encode_error(id: &Value, error: &RpcError) -> Result<String, EncodeError> {
    finish(&json!({ "jsonrpc": JSONRPC_VERSION, "id": id, "error": error }))
}

/// A notification from the server, and its LF.
pub fn encode_notification(method: ServerMethod, params: &Value) -> Result<String, EncodeError> {
    finish(&json!({ "jsonrpc": JSONRPC_VERSION, "method": method.as_str(), "params": params }))
}

fn finish(message: &Value) -> Result<String, EncodeError> {
    let mut line = serde_json::to_string(message).map_err(EncodeError::Json)?;
    if line.len() > MESSAGE_BYTES_MAX {
        return Err(EncodeError::TooLong { bytes: line.len() });
    }
    line.push('\n');
    Ok(line)
}

/// The members that tell the kind of a line; the rest is read per kind.
#[derive(Deserialize)]
struct Head {
    #[serde(default)]
    id: Option<Value>,
    #[serde(default)]
    method: Option<String>,
    #[serde(default)]
    params: Value,
    #[serde(default)]
    result: Option<Value>,
    #[serde(default)]
    error: Option<RpcError>,
}

fn head(line: &str) -> Result<Head, DecodeError> {
    let line = line.strip_suffix('\n').unwrap_or(line);
    if line.len() > MESSAGE_BYTES_MAX {
        return Err(DecodeError::TooLong { bytes: line.len() });
    }
    serde_json::from_str(line).map_err(DecodeError::Json)
}

/// Decodes a line the server sent.
pub fn decode_line(line: &str) -> Result<Incoming, DecodeError> {
    let head = head(line)?;
    let Some(method) = head.method else {
        let id = head
            .id
            .as_ref()
            .and_then(Value::as_i64)
            .ok_or(DecodeError::BadMessage("reply id"))?;
        let result = match head.error {
            Some(error) => Err(error),
            // A `"result": null` reads as `None`: it is still a success.
            None => Ok(head.result.unwrap_or(Value::Null)),
        };
        return Ok(Incoming::Reply { id, result });
    };
    let Some(server_method) = ServerMethod::parse(&method) else {
        return Ok(Incoming::Unknown(method));
    };
    match server_method {
        ServerMethod::Event => {
            let kind = head
                .params
                .get("type")
                .and_then(Value::as_str)
                .ok_or(DecodeError::BadMessage("event type"))?;
            if EventType::parse(kind).is_none() {
                return Ok(Incoming::Unknown(kind.to_owned()));
            }
            let event = serde_json::from_value(head.params).map_err(DecodeError::Json)?;
            Ok(Incoming::Event(event))
        }
        ServerMethod::RequestApproval | ServerMethod::RequestDialog => {
            let id = head
                .id
                .ok_or(DecodeError::BadMessage("server request id"))?;
            Ok(Incoming::ServerRequest {
                id,
                method: server_method,
                params: head.params,
            })
        }
        ServerMethod::HostClosing => Ok(Incoming::HostClosing(head.params)),
    }
}

/// Decodes a line a client sent: a request with an integer id and a known method.
pub fn decode_request(line: &str) -> Result<Request, DecodeError> {
    let head = head(line)?;
    let id = head
        .id
        .as_ref()
        .and_then(Value::as_i64)
        .ok_or(DecodeError::BadMessage("request id"))?;
    let name = head
        .method
        .ok_or(DecodeError::BadMessage("request method"))?;
    let method = Method::parse(&name).ok_or(DecodeError::UnknownMethod(name))?;
    Ok(Request {
        id,
        method,
        params: head.params,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::types::EventType;

    #[test]
    fn a_request_is_one_line_with_its_lf() {
        let line = encode_request(3, Method::ProjectSessions, &json!({ "project": "p" })).unwrap();
        assert_eq!(
            line,
            "{\"id\":3,\"jsonrpc\":\"2.0\",\"method\":\"project/sessions\",\"params\":{\"project\":\"p\"}}\n"
        );
        let request = decode_request(&line).unwrap();
        assert_eq!(
            request,
            Request {
                id: 3,
                method: Method::ProjectSessions,
                params: json!({ "project": "p" })
            }
        );
    }

    #[test]
    fn a_reply_decodes_to_its_result_or_its_error() {
        let ok = decode_line(r#"{"jsonrpc":"2.0","id":1,"result":{"a":1}}"#).unwrap();
        assert_eq!(
            ok,
            Incoming::Reply {
                id: 1,
                result: Ok(json!({ "a": 1 }))
            }
        );
        let null = decode_line(r#"{"jsonrpc":"2.0","id":2,"result":null}"#).unwrap();
        assert_eq!(
            null,
            Incoming::Reply {
                id: 2,
                result: Ok(Value::Null)
            }
        );
        let error = decode_line(
            r#"{"jsonrpc":"2.0","id":4,"error":{"code":-32601,"message":"no","data":{"kind":"method_not_found"}}}"#,
        )
        .unwrap();
        let expected = RpcError {
            code: -32601,
            message: "no".into(),
            data: Some(ErrorData {
                kind: ErrorKind::MethodNotFound,
                capability: String::new(),
            }),
        };
        assert_eq!(
            error,
            Incoming::Reply {
                id: 4,
                result: Err(expected)
            }
        );
    }

    #[test]
    fn a_reply_without_an_integer_id_is_a_bad_message() {
        let error = decode_line(r#"{"jsonrpc":"2.0","id":"x","result":1}"#).unwrap_err();
        assert!(matches!(error, DecodeError::BadMessage("reply id")));
    }

    #[test]
    fn an_event_decodes_and_an_unknown_event_type_or_method_is_ignored() {
        let line = encode_notification(
            ServerMethod::Event,
            &json!({ "seq": 1, "session": "s1", "type": "turn.started", "at": "t" }),
        )
        .unwrap();
        let Incoming::Event(event) = decode_line(&line).unwrap() else {
            panic!("an event")
        };
        assert_eq!(event.kind, EventType::TurnStarted);
        assert_eq!(event.session, "s1");
        let unknown_type = decode_line(
            r#"{"jsonrpc":"2.0","method":"event","params":{"session":"s","type":"x.new"}}"#,
        );
        assert_eq!(unknown_type.unwrap(), Incoming::Unknown("x.new".into()));
        let unknown_method =
            decode_line(r#"{"jsonrpc":"2.0","method":"x-ymir/later","params":{}}"#);
        assert_eq!(
            unknown_method.unwrap(),
            Incoming::Unknown("x-ymir/later".into())
        );
    }

    #[test]
    fn a_server_request_keeps_its_id() {
        let line =
            r#"{"jsonrpc":"2.0","id":"r1","method":"request/approval","params":{"kind":"tool"}}"#;
        let expected = Incoming::ServerRequest {
            id: json!("r1"),
            method: ServerMethod::RequestApproval,
            params: json!({ "kind": "tool" }),
        };
        assert_eq!(decode_line(line).unwrap(), expected);
    }

    #[test]
    fn a_message_over_the_limit_is_refused_both_ways() {
        let big = "x".repeat(MESSAGE_BYTES_MAX);
        let error = encode_request(1, Method::TurnStart, &json!({ "text": big })).unwrap_err();
        assert!(matches!(error, EncodeError::TooLong { .. }));
        let line = format!("{{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\"{big}\"}}");
        assert!(matches!(
            decode_line(&line).unwrap_err(),
            DecodeError::TooLong { .. }
        ));
    }

    #[test]
    fn a_request_with_an_unknown_method_is_an_error() {
        let error = decode_request(r#"{"jsonrpc":"2.0","id":1,"method":"nope"}"#).unwrap_err();
        assert!(matches!(error, DecodeError::UnknownMethod(name) if name == "nope"));
    }
}
