//! Records for tests and scenes: one place builds a session, an item and an event.

use serde_json::{Value, json};

use crate::types::{Event, EventType, Item, ItemKind, ItemStatus, Session, SessionStatus};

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
