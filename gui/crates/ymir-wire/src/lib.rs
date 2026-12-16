//! The Ymir wire as the GUI reads it: JSON-RPC 2.0, one JSON object per line. The vocabularies
//! are enums whose text is the wire name; text is decoded once, where a line comes in.
//!
//! `ui/client/wire.zig` is the reference for the names and shapes mirrored here.

#![forbid(unsafe_code)]

pub mod fake;
pub mod jsonrpc;
pub mod transport;
pub mod types;

pub use fake::FakeHost;
pub use jsonrpc::{
    DecodeError, EncodeError, ErrorData, Incoming, MESSAGE_BYTES_MAX, PROTOCOL_VERSION, Request,
    RpcError, decode_line, decode_request, encode_error, encode_notification, encode_request,
    encode_result,
};
pub use transport::{FrameError, LineReader, Transport, TransportError};
pub use types::{
    Author, ErrorKind, Event, EventType, ItemDeltaData, ItemKind, ItemStatus, Method, ServerMethod,
    Session, SessionStatus, TurnStatus,
};
