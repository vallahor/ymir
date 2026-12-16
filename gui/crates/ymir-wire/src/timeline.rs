//! The timeline of one session: the snapshot of `session/subscribe`, then its events. As in
//! `ui/client/timeline.zig`: an event at or before the last seq is ignored, items are keyed by
//! id, and a delta keeps its field's bytes before `offset` and appends its text. Pure: no I/O.

use std::collections::HashMap;

use serde::de::DeserializeOwned;
use serde_json::Value;

use crate::types::{
    DeltaField, Event, EventType, Item, ItemDeltaData, ItemKind, ItemStatus, SessionStatus,
    SessionUpdatedData, Snapshot, Turn, TurnCompletedData, TurnStatus,
};

/// What one event did to the timeline.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Change {
    Ignored,
    Applied,
    /// The host lost events for this client: subscribe again.
    Resync,
}

/// One item as the timeline shows it.
#[derive(Clone, Debug, PartialEq)]
pub struct Row {
    pub id: String,
    pub kind: ItemKind,
    pub status: ItemStatus,
    /// The `text` of a message or reasoning.
    pub text: String,
    /// The `output` of a tool call.
    pub output: String,
    /// The `tool` of a tool call.
    pub tool: String,
}

impl Row {
    fn of(item: Item) -> Row {
        let field = |name: &str| {
            item.data
                .get(name)
                .and_then(Value::as_str)
                .unwrap_or_default()
                .to_owned()
        };
        Row {
            text: field("text"),
            output: field("output"),
            tool: field("tool"),
            id: item.id,
            kind: item.kind,
            status: item.status,
        }
    }

    fn field_mut(&mut self, field: DeltaField) -> &mut String {
        match field {
            DeltaField::Text => &mut self.text,
            DeltaField::Output => &mut self.output,
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct Timeline {
    session: String,
    rows: Vec<Row>,
    index: HashMap<String, usize>,
    turn: Option<String>,
    turn_status: Option<TurnStatus>,
    session_status: SessionStatus,
    last_seq: i64,
}

impl Timeline {
    pub fn new(session: &str) -> Timeline {
        Timeline {
            session: session.to_owned(),
            rows: Vec::new(),
            index: HashMap::new(),
            turn: None,
            turn_status: None,
            session_status: SessionStatus::Idle,
            last_seq: 0,
        }
    }

    pub fn session(&self) -> &str {
        &self.session
    }

    pub fn rows(&self) -> &[Row] {
        &self.rows
    }

    pub fn turn(&self) -> Option<&str> {
        self.turn.as_deref()
    }

    pub fn turn_status(&self) -> Option<TurnStatus> {
        self.turn_status
    }

    pub fn session_status(&self) -> SessionStatus {
        self.session_status
    }

    pub fn last_seq(&self) -> i64 {
        self.last_seq
    }

    /// A turn runs: the composer offers Stop.
    pub fn running(&self) -> bool {
        self.turn_status == Some(TurnStatus::Running)
    }

    /// Replaces the timeline with a `session/subscribe` snapshot.
    pub fn load(&mut self, snapshot: Snapshot) {
        let mut timeline = Timeline::new(&self.session);
        timeline.session_status = snapshot.session.status;
        timeline.last_seq = snapshot.snapshot_seq;
        if let Some(turn) = snapshot.turn {
            timeline.set_turn(turn);
        }
        for item in snapshot.items {
            timeline.put_item(item);
        }
        *self = timeline;
    }

    /// Applies one event of this session. An event with data that does not decode is ignored.
    pub fn apply(&mut self, event: &Event) -> Change {
        if event.session != self.session {
            return Change::Ignored;
        }
        if event.seq.is_some_and(|seq| seq <= self.last_seq) {
            return Change::Ignored;
        }
        let change = match event.kind {
            EventType::TurnStarted => match decode::<Turn>(&event.data) {
                Some(turn) => {
                    self.set_turn(turn);
                    self.session_status = SessionStatus::Running;
                    Change::Applied
                }
                None => Change::Ignored,
            },
            EventType::TurnCompleted => match decode::<TurnCompletedData>(&event.data) {
                Some(data) => {
                    self.turn_status = Some(data.status);
                    self.session_status = match data.status {
                        TurnStatus::Interrupted => SessionStatus::Interrupted,
                        _ => SessionStatus::Idle,
                    };
                    Change::Applied
                }
                None => Change::Ignored,
            },
            EventType::ItemStarted | EventType::ItemCompleted => {
                match decode::<Item>(&event.data) {
                    Some(item) => {
                        self.put_item(item);
                        Change::Applied
                    }
                    None => Change::Ignored,
                }
            }
            EventType::ItemDelta => match decode::<ItemDeltaData>(&event.data) {
                Some(delta) => self.put_delta(delta),
                None => Change::Ignored,
            },
            // The fields an update carries (progress, highlights) are not shown yet.
            EventType::ItemUpdated => Change::Ignored,
            // The title is the session list's; the timeline keeps the status.
            EventType::SessionUpdated => match decode::<SessionUpdatedData>(&event.data) {
                Some(SessionUpdatedData {
                    status: Some(status),
                    ..
                }) if status != self.session_status => {
                    self.session_status = status;
                    Change::Applied
                }
                _ => Change::Ignored,
            },
            EventType::Resync => Change::Resync,
            _ => Change::Ignored,
        };
        if let Some(seq) = event.seq {
            self.last_seq = seq;
        }
        change
    }

    fn set_turn(&mut self, turn: Turn) {
        self.turn_status = Some(turn.status);
        self.turn = Some(turn.id);
    }

    /// Adds an item, or replaces the one with its id in place.
    fn put_item(&mut self, item: Item) {
        let row = Row::of(item);
        match self.index.get(&row.id) {
            Some(&at) => self.rows[at] = row,
            None => {
                self.index.insert(row.id.clone(), self.rows.len());
                self.rows.push(row);
            }
        }
    }

    /// A delta past the end of its field means deltas were lost: it is skipped, and the item's
    /// `item.completed` brings the whole text.
    fn put_delta(&mut self, delta: ItemDeltaData) -> Change {
        let Some(&at) = self.index.get(&delta.item) else {
            return Change::Ignored;
        };
        let field = self.rows[at].field_mut(delta.field);
        let Ok(offset) = usize::try_from(delta.offset) else {
            return Change::Ignored;
        };
        if offset > field.len() || !field.is_char_boundary(offset) {
            return Change::Ignored;
        }
        field.truncate(offset);
        field.push_str(&delta.text);
        Change::Applied
    }
}

fn decode<T: DeserializeOwned>(data: &Value) -> Option<T> {
    serde_json::from_value(data.clone()).ok()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::fixtures::{event, item, session};
    use serde_json::json;

    fn started(seq: i64, id: &str, kind: ItemKind) -> Event {
        let item = item(id, "t1", kind, ItemStatus::Running, "");
        event(Some(seq), "s1", EventType::ItemStarted, json!(item))
    }

    fn delta(seq: i64, id: &str, offset: usize, text: &str) -> Event {
        let data = json!({ "item": id, "field": "text", "offset": offset, "text": text });
        event(Some(seq), "s1", EventType::ItemDelta, data)
    }

    fn turn_started(seq: i64) -> Event {
        let data = json!({ "id": "t1", "status": "running", "input_item": "u1" });
        event(Some(seq), "s1", EventType::TurnStarted, data)
    }

    #[test]
    fn a_snapshot_fills_the_rows_and_the_turn() {
        let mut timeline = Timeline::new("s1");
        timeline.load(Snapshot {
            snapshot_seq: 7,
            session: session("s1", "One", SessionStatus::Running),
            turn: Some(Turn {
                id: "t1".into(),
                started_seq: 1,
                status: TurnStatus::Running,
                input_item: "u1".into(),
            }),
            items: vec![
                item(
                    "u1",
                    "t1",
                    ItemKind::UserMessage,
                    ItemStatus::Completed,
                    "hi",
                ),
                item(
                    "a1",
                    "t1",
                    ItemKind::AgentMessage,
                    ItemStatus::Running,
                    "he",
                ),
            ],
        });
        assert_eq!(timeline.rows().len(), 2);
        assert_eq!(timeline.rows()[1].text, "he");
        assert!(timeline.running());
        assert_eq!(timeline.session_status(), SessionStatus::Running);
        assert_eq!(timeline.last_seq(), 7);
        assert_eq!(timeline.apply(&delta(7, "a1", 2, "llo")), Change::Ignored);
        assert_eq!(timeline.apply(&delta(8, "a1", 2, "llo")), Change::Applied);
        assert_eq!(timeline.rows()[1].text, "hello");
    }

    #[test]
    fn a_turn_streams_deltas_by_offset_and_completes() {
        let mut timeline = Timeline::new("s1");
        assert_eq!(timeline.apply(&turn_started(1)), Change::Applied);
        assert!(timeline.running());
        assert_eq!(timeline.turn(), Some("t1"));
        timeline.apply(&started(2, "a1", ItemKind::AgentMessage));
        timeline.apply(&delta(3, "a1", 0, "Hel"));
        timeline.apply(&delta(4, "a1", 3, "lo"));
        assert_eq!(timeline.rows()[0].text, "Hello");
        // A delta at an offset inside the text replaces what follows it.
        timeline.apply(&delta(5, "a1", 4, "!"));
        assert_eq!(timeline.rows()[0].text, "Hell!");
        // A delta past the end means lost deltas: it is skipped.
        assert_eq!(timeline.apply(&delta(6, "a1", 99, "x")), Change::Ignored);
        assert_eq!(timeline.rows()[0].text, "Hell!");
        let done = item(
            "a1",
            "t1",
            ItemKind::AgentMessage,
            ItemStatus::Completed,
            "Hello.",
        );
        timeline.apply(&event(Some(7), "s1", EventType::ItemCompleted, json!(done)));
        assert_eq!(timeline.rows().len(), 1);
        assert_eq!(timeline.rows()[0].text, "Hello.");
        assert_eq!(timeline.rows()[0].status, ItemStatus::Completed);
        let completed = event(
            Some(8),
            "s1",
            EventType::TurnCompleted,
            json!({ "status": "completed" }),
        );
        assert_eq!(timeline.apply(&completed), Change::Applied);
        assert!(!timeline.running());
        assert_eq!(timeline.session_status(), SessionStatus::Idle);
    }

    #[test]
    fn an_interrupted_turn_leaves_the_session_interrupted() {
        let mut timeline = Timeline::new("s1");
        timeline.apply(&turn_started(1));
        let completed = event(
            Some(2),
            "s1",
            EventType::TurnCompleted,
            json!({ "status": "interrupted" }),
        );
        timeline.apply(&completed);
        assert_eq!(timeline.turn_status(), Some(TurnStatus::Interrupted));
        assert_eq!(timeline.session_status(), SessionStatus::Interrupted);
    }

    #[test]
    fn old_foreign_and_bad_events_change_nothing() {
        let mut timeline = Timeline::new("s1");
        timeline.apply(&turn_started(5));
        let before = timeline.clone();
        assert_eq!(timeline.apply(&turn_started(5)), Change::Ignored);
        let other = event(Some(9), "s2", EventType::TurnStarted, json!({}));
        assert_eq!(timeline.apply(&other), Change::Ignored);
        assert_eq!(timeline.apply(&delta(6, "nope", 0, "x")), Change::Ignored);
        let bad = event(Some(7), "s1", EventType::ItemStarted, json!({ "id": 1 }));
        assert_eq!(timeline.apply(&bad), Change::Ignored);
        let unknown_field = event(
            Some(8),
            "s1",
            EventType::ItemDelta,
            json!({ "item": "a1", "field": "title", "offset": 0, "text": "x" }),
        );
        assert_eq!(timeline.apply(&unknown_field), Change::Ignored);
        assert_eq!(timeline.rows(), before.rows());
        assert_eq!(timeline.last_seq(), 8);
    }

    #[test]
    fn a_delta_that_splits_a_character_is_skipped() {
        let mut timeline = Timeline::new("s1");
        timeline.apply(&started(1, "a1", ItemKind::AgentMessage));
        timeline.apply(&delta(2, "a1", 0, "é"));
        assert_eq!(timeline.apply(&delta(3, "a1", 1, "x")), Change::Ignored);
        assert_eq!(timeline.rows()[0].text, "é");
    }

    #[test]
    fn tool_output_streams_into_its_own_field() {
        let mut timeline = Timeline::new("s1");
        timeline.apply(&started(1, "c1", ItemKind::ToolCall));
        let data = json!({ "item": "c1", "field": "output", "offset": 0, "text": "ok" });
        timeline.apply(&event(Some(2), "s1", EventType::ItemDelta, data));
        assert_eq!(timeline.rows()[0].output, "ok");
        assert_eq!(timeline.rows()[0].text, "");
    }

    #[test]
    fn session_updated_sets_the_session_status() {
        let mut timeline = Timeline::new("s1");
        let updated = event(
            Some(1),
            "s1",
            EventType::SessionUpdated,
            json!({ "title": "x", "status": "running" }),
        );
        assert_eq!(timeline.apply(&updated), Change::Applied);
        assert_eq!(timeline.session_status(), SessionStatus::Running);
        let title_only = event(
            Some(2),
            "s1",
            EventType::SessionUpdated,
            json!({ "title": "y" }),
        );
        assert_eq!(timeline.apply(&title_only), Change::Ignored);
    }

    #[test]
    fn resync_asks_for_a_new_subscribe() {
        let mut timeline = Timeline::new("s1");
        let resync = event(Some(1), "s1", EventType::Resync, json!({ "last_seq": 1 }));
        assert_eq!(timeline.apply(&resync), Change::Resync);
    }
}
