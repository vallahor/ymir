//! The Ymir wire as the GUI reads it: JSON-RPC 2.0, one JSON object per line. The vocabularies
//! are enums whose text is the wire name; text is decoded once, where a line comes in.
//!
//! `ui/client/wire.zig` is the reference for the names and shapes mirrored here.

#![forbid(unsafe_code)]

pub mod admin;
pub mod client;
pub mod fake;
pub mod find;
pub mod fixtures;
pub mod host;
pub mod jsonrpc;
pub mod mention;
pub mod palette;
pub mod queue;
pub mod rank;
pub mod roster;
pub mod sessions;
pub mod settings;
pub mod socket;
pub mod timeline;
pub mod transport;
pub mod types;
pub mod usage;
pub mod vcs;

pub use client::Client;
pub use fake::FakeHost;
pub use host::{Host, HostMode, HostSpec, host_transport};
pub use jsonrpc::{
    DecodeError, EncodeError, ErrorData, Incoming, MESSAGE_BYTES_MAX, PROTOCOL_VERSION, Request,
    RpcError, decode_line, decode_request, encode_error, encode_notification, encode_request,
    encode_result,
};
pub use sessions::Sessions;
pub use socket::{SocketTransport, default_socket_path};
pub use timeline::{
    Answer, Change, Checklist, Detail, PlanStep, Reply, RequestDetail, Row, Timeline, ToolDetail,
    ToolStatus,
};
pub use transport::{
    ConnectionState, FrameError, Inbound, LineReader, Transport, TransportError, Wake,
};
pub use types::{
    ApprovalDecision, Author, DeltaField, ErrorKind, Event, EventType, Item, ItemDeltaData,
    ItemKind, ItemStatus, Method, PlanStepState, RequestKind, ServerMethod, Session, SessionStatus,
    Snapshot, Turn, TurnStatus,
};
