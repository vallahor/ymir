//! Records for tests and scenes: one place builds a session, an item and an event.

use serde_json::{Value, json};

use crate::types::{
    ApprovalDecision, Event, EventType, Item, ItemKind, ItemStatus, Request, RequestKind, Session,
    SessionStatus,
};

pub fn session(id: &str, title: &str, status: SessionStatus) -> Session {
    Session {
        id: id.into(),
        project: "ymir".into(),
        title: title.into(),
        created_at: String::new(),
        status,
        settings_rev: 0,
        last_seq: 0,
        held: false,
        held_outside: false,
    }
}

/// An item of `turn` with `text` (a message or reasoning) or `tool` (a tool call).
pub fn item(id: &str, turn: &str, kind: ItemKind, status: ItemStatus, body: &str) -> Item {
    let data = match kind {
        ItemKind::ToolCall => json!({ "tool": body }),
        _ => json!({ "text": body }),
    };
    Item {
        id: id.into(),
        turn: Some(turn.into()),
        kind,
        status,
        data,
    }
}

/// A tool call of `turn` with its arguments, its output and the `result` of a tool that edits.
pub fn tool_call(
    id: &str,
    turn: &str,
    status: ItemStatus,
    tool: &str,
    args: Value,
    output: &str,
    result: Value,
) -> Item {
    Item {
        id: id.into(),
        turn: Some(turn.into()),
        kind: ItemKind::ToolCall,
        status,
        data: json!({ "tool": tool, "args": args, "output": output, "result": result }),
    }
}

/// An open request of `session`: an approval offers once and deny, a select `options`.
pub fn request(
    id: &str,
    session: &str,
    kind: RequestKind,
    title: &str,
    options: &[&str],
) -> Request {
    let available_decisions = if kind.is_approval() {
        vec![ApprovalDecision::Once, ApprovalDecision::Deny]
    } else {
        Vec::new()
    };
    Request {
        request: id.into(),
        session: session.into(),
        item: None,
        kind,
        reason: title.into(),
        title: String::new(),
        message: String::new(),
        options: options.iter().map(|&o| o.to_owned()).collect(),
        default: Value::Null,
        available_decisions,
        timeout_ms: None,
    }
}

pub fn event(seq: Option<i64>, session: &str, kind: EventType, data: Value) -> Event {
    Event {
        seq,
        session: session.into(),
        turn: None,
        item: None,
        kind,
        author: None,
        at: String::new(),
        data,
    }
}
