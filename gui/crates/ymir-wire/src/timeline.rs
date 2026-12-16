//! The timeline of one session: the snapshot of `session/subscribe`, then its events. As in
//! `ui/client/timeline.zig`: an event at or before the last seq is ignored, items are keyed by
//! id, and a delta keeps its field's bytes before `offset` and appends its text. Pure: no I/O.

use std::collections::HashMap;

use serde::de::DeserializeOwned;
use serde_json::Value;

use crate::types::{
    ApprovalDecision, DeltaField, Event, EventType, Item, ItemDeltaData, ItemKind, ItemStatus,
    PlanStepState, Presentation, Request, RequestData, RequestKind, RequestResolvedData,
    SessionStatus, SessionUpdatedData, Snapshot, ToolCallData, Turn, TurnCompletedData, TurnStatus,
};

/// What one event did to the timeline.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Change {
    Ignored,
    Applied,
    /// The host lost events for this client: subscribe again.
    Resync,
}

/// The status badge of a tool call.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ToolStatus {
    Running,
    Ok,
    Error,
}

/// What a plan tool call does (`args.action`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PlanAction {
    Create,
    Step,
    Other,
}

#[derive(Clone, Debug, PartialEq)]
pub struct PlanStep {
    pub title: String,
    pub state: PlanStepState,
}

/// A call of the planner tool (`plan` or `ymir_plan`), read from its arguments.
#[derive(Clone, Debug, PartialEq)]
pub struct PlanCall {
    pub action: PlanAction,
    pub title: String,
    pub steps: Vec<PlanStep>,
    /// The 1-based step a `step` action sets, and its new state.
    pub step: Option<usize>,
    pub state: Option<PlanStepState>,
}

impl PlanCall {
    /// The plan call of a tool call, or `None` for another tool.
    pub fn of(tool: &str, args: &Value) -> Option<PlanCall> {
        if tool != "plan" && tool != "ymir_plan" {
            return None;
        }
        let text = |name: &str| args.get(name).and_then(Value::as_str);
        let action = match text("action") {
            Some("create") => PlanAction::Create,
            Some("step") => PlanAction::Step,
            _ => PlanAction::Other,
        };
        let steps = args
            .get("steps")
            .and_then(Value::as_array)
            .map(|steps| steps.iter().filter_map(PlanStep::of).collect())
            .unwrap_or_default();
        Some(PlanCall {
            action,
            title: text("title").unwrap_or_default().to_owned(),
            steps,
            step: args
                .get("step")
                .and_then(Value::as_u64)
                .and_then(|n| usize::try_from(n).ok()),
            state: text("state").and_then(PlanStepState::parse),
        })
    }
}

impl PlanStep {
    /// A step of `args.steps`: an object with its `title` and `state`, or a title alone.
    fn of(value: &Value) -> Option<PlanStep> {
        let (title, state) = match value {
            Value::String(title) => (title.as_str(), None),
            Value::Object(object) => (
                object.get("title").and_then(Value::as_str)?,
                object.get("state").and_then(Value::as_str),
            ),
            _ => return None,
        };
        Some(PlanStep {
            title: title.to_owned(),
            state: state
                .and_then(PlanStepState::parse)
                .unwrap_or(PlanStepState::Todo),
        })
    }
}

/// The latest plan of the session: the steps of its last `create`, with the `step` updates after
/// it.
#[derive(Clone, Debug, PartialEq)]
pub struct Checklist {
    /// The tool call that created it.
    pub item: String,
    pub title: String,
    pub steps: Vec<PlanStep>,
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct ToolDetail {
    /// The arguments as indented JSON; "" when the call has none.
    pub input: String,
    pub error: Option<String>,
    /// The unified patch of a write or an edit; "" when none.
    pub patch: String,
    pub plan: Option<PlanCall>,
}

/// The answer of a request: open, or what was answered.
#[derive(Clone, Debug, PartialEq)]
pub enum Answer {
    Open,
    Approval(ApprovalDecision),
    Value(String),
    Cancelled,
}

#[derive(Clone, Debug, PartialEq)]
pub struct RequestDetail {
    pub kind: RequestKind,
    pub message: String,
    pub options: Vec<String>,
    /// The `default` of an input, as text.
    pub default_text: String,
    /// The decisions the host offers for an approval.
    pub decisions: Vec<ApprovalDecision>,
    /// The host answers the request itself after this many milliseconds; 0: never.
    pub timeout_ms: i64,
    pub answer: Answer,
}

impl RequestDetail {
    /// Whether the host offers `decision`.
    pub fn offers(&self, decision: ApprovalDecision) -> bool {
        self.decisions.contains(&decision)
    }

    /// The decision Approve sends: the first of once, session and project the host offers;
    /// `None` when it offers none of them.
    pub fn approve_decision(&self) -> Option<ApprovalDecision> {
        [
            ApprovalDecision::Once,
            ApprovalDecision::Session,
            ApprovalDecision::Project,
        ]
        .into_iter()
        .find(|&decision| self.offers(decision))
    }
}

/// What the user answers to a request.
#[derive(Clone, Debug, PartialEq)]
pub enum Reply {
    Approval(ApprovalDecision),
    /// One of a select's options.
    Option(String),
    Confirm(bool),
    Text(String),
    Cancel,
}

impl Reply {
    /// The `decision` of `request/respond`: an approval decision's name, or a dialog's `{value}`
    /// or `{cancelled: true}`.
    pub fn decision(&self) -> Value {
        let value = match self {
            Reply::Approval(decision) => return Value::from(decision.as_str()),
            Reply::Cancel => return serde_json::json!({ "cancelled": true }),
            Reply::Option(text) | Reply::Text(text) => Value::from(text.as_str()),
            Reply::Confirm(yes) => Value::from(*yes),
        };
        serde_json::json!({ "value": value })
    }
}

impl Answer {
    /// The answer of a `request.resolved` decision; `None` for one that does not decode.
    fn of(decision: &Value) -> Option<Answer> {
        match decision {
            Value::String(name) => ApprovalDecision::parse(name).map(Answer::Approval),
            Value::Object(object) => {
                if object.get("cancelled").and_then(Value::as_bool) == Some(true) {
                    return Some(Answer::Cancelled);
                }
                Some(Answer::Value(match object.get("value") {
                    Some(Value::String(text)) => text.clone(),
                    Some(other) => other.to_string(),
                    None => String::new(),
                }))
            }
            _ => None,
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub enum Detail {
    Text,
    Tool(ToolDetail),
    Request(RequestDetail),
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
    /// The title of a request: its reason, or its title.
    pub title: String,
    pub detail: Detail,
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
        let mut row = Row {
            text: field("text"),
            output: String::new(),
            tool: String::new(),
            title: String::new(),
            detail: Detail::Text,
            id: item.id,
            kind: item.kind,
            status: item.status,
        };
        if item.kind == ItemKind::ToolCall {
            let data = decode::<ToolCallData>(&item.data).unwrap_or_default();
            let input = match data.args {
                Value::Null => String::new(),
                ref args => serde_json::to_string_pretty(args).unwrap_or_default(),
            };
            let patch = tool_patch(&data);
            row.detail = Detail::Tool(ToolDetail {
                input,
                error: data.error,
                patch,
                plan: PlanCall::of(&data.tool, &data.args),
            });
            row.tool = data.tool;
            row.output = data.output;
        }
        row
    }

    fn field_mut(&mut self, field: DeltaField) -> &mut String {
        match field {
            DeltaField::Text => &mut self.text,
            DeltaField::Output => &mut self.output,
        }
    }

    /// The badge of a tool call: running, ok, or error when it failed or gave an error.
    pub fn tool_status(&self) -> ToolStatus {
        match (self.status, &self.detail) {
            (ItemStatus::Running, _) => ToolStatus::Running,
            (ItemStatus::Failed, _) => ToolStatus::Error,
            (ItemStatus::Completed, Detail::Tool(ToolDetail { error: Some(_), .. })) => {
                ToolStatus::Error
            }
            (ItemStatus::Completed, _) => ToolStatus::Ok,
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
    checklist: Option<Checklist>,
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
            checklist: None,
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

    /// The row of an item or a request by its id.
    pub fn row(&self, id: &str) -> Option<&Row> {
        self.index.get(id).map(|&at| &self.rows[at])
    }

    /// The latest plan of the session.
    pub fn checklist(&self) -> Option<&Checklist> {
        self.checklist.as_ref()
    }

    /// A `request/approval` or a `request/dialog` of this session: its row opens as
    /// `request.opened` opens it.
    pub fn open_request(&mut self, request: Request) -> Change {
        if request.session != self.session {
            return Change::Ignored;
        }
        self.put_request(request);
        Change::Applied
    }

    /// Marks an open request answered with `reply` once its `request/respond` went out, so its
    /// card does not offer the answer again; `request.resolved` gives the host's answer.
    pub fn answer(&mut self, request: &str, reply: &Reply) -> Change {
        self.resolve(RequestResolvedData {
            request: request.to_owned(),
            decision: reply.decision(),
        })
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
        for request in snapshot.requests {
            timeline.put_request(request);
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
            EventType::RequestOpened => match decode::<Request>(&event.data) {
                Some(request) => {
                    self.put_request(request);
                    Change::Applied
                }
                None => Change::Ignored,
            },
            EventType::RequestResolved => match decode::<RequestResolvedData>(&event.data) {
                Some(resolved) => self.resolve(resolved),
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

    /// Adds an item, or replaces the one with its id in place. A request item opens its request
    /// and gives its answer; a plan call updates the checklist.
    fn put_item(&mut self, item: Item) {
        if item.kind == ItemKind::Request {
            if let Some(data) = decode::<RequestData>(&item.data) {
                self.put_request(data.request);
                if let Some(answer) = data.answer {
                    self.resolve(answer);
                }
            }
            return;
        }
        let row = Row::of(item);
        if let Detail::Tool(ToolDetail {
            plan: Some(plan), ..
        }) = &row.detail
        {
            self.put_plan(&row.id, plan);
        }
        self.put_row(row);
    }

    fn put_row(&mut self, row: Row) {
        match self.index.get(&row.id) {
            Some(&at) => self.rows[at] = row,
            None => {
                self.index.insert(row.id.clone(), self.rows.len());
                self.rows.push(row);
            }
        }
    }

    /// A `create` gives the checklist; a `step` sets the state of one of its steps.
    fn put_plan(&mut self, item: &str, plan: &PlanCall) {
        match plan.action {
            PlanAction::Create => {
                self.checklist = Some(Checklist {
                    item: item.to_owned(),
                    title: plan.title.clone(),
                    steps: plan.steps.clone(),
                });
            }
            PlanAction::Step => {
                let (Some(checklist), Some(n), Some(state)) =
                    (self.checklist.as_mut(), plan.step, plan.state)
                else {
                    return;
                };
                if let Some(step) = n.checked_sub(1).and_then(|at| checklist.steps.get_mut(at)) {
                    step.state = state;
                }
            }
            PlanAction::Other => {}
        }
    }

    /// The row of a request has the request's id. A replayed request keeps its answer.
    fn put_request(&mut self, request: Request) {
        let answer = match self.row(&request.request).map(|row| &row.detail) {
            Some(Detail::Request(detail)) => detail.answer.clone(),
            _ => Answer::Open,
        };
        let status = if answer == Answer::Open {
            ItemStatus::Running
        } else {
            ItemStatus::Completed
        };
        let title = if request.reason.is_empty() {
            request.title
        } else {
            request.reason
        };
        let default_text = match request.default {
            Value::String(text) => text,
            _ => String::new(),
        };
        self.put_row(Row {
            id: request.request,
            kind: ItemKind::Request,
            status,
            text: String::new(),
            output: String::new(),
            tool: String::new(),
            title,
            detail: Detail::Request(RequestDetail {
                kind: request.kind,
                message: request.message,
                options: request.options,
                default_text,
                decisions: request.available_decisions,
                timeout_ms: request.timeout_ms.unwrap_or_default(),
                answer,
            }),
        });
    }

    fn resolve(&mut self, resolved: RequestResolvedData) -> Change {
        let Some(&at) = self.index.get(&resolved.request) else {
            return Change::Ignored;
        };
        let row = &mut self.rows[at];
        let (Detail::Request(detail), Some(answer)) =
            (&mut row.detail, Answer::of(&resolved.decision))
        else {
            return Change::Ignored;
        };
        detail.answer = answer;
        row.status = ItemStatus::Completed;
        Change::Applied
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

/// The unified patch of a tool call, as `ui/client/timeline.zig` reads it: the `result.patch` of
/// a call the host presents as a patch, or with no presentation, of a write or an edit; "" for
/// another call.
fn tool_patch(data: &ToolCallData) -> String {
    let shows_patch = match data.presentation {
        Some(presentation) => matches!(presentation, Presentation::Patch | Presentation::PatchCut),
        None => matches!(data.tool.as_str(), "edit" | "write"),
    };
    if !shows_patch {
        return String::new();
    }
    data.result
        .get("patch")
        .and_then(Value::as_str)
        .unwrap_or_default()
        .to_owned()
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
            requests: Vec::new(),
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
    fn tool(seq: i64, status: ItemStatus, args: Value, output: &str, result: Value) -> Event {
        let call = crate::fixtures::tool_call("c1", "t1", status, "edit", args, output, result);
        let kind = match status {
            ItemStatus::Running => EventType::ItemStarted,
            _ => EventType::ItemCompleted,
        };
        event(Some(seq), "s1", kind, json!(call))
    }

    #[test]
    fn a_tool_call_streams_running_then_ok_with_its_input_output_and_diff() {
        let mut timeline = Timeline::new("s1");
        let args = json!({ "path": "a.rs" });
        timeline.apply(&tool(1, ItemStatus::Running, args.clone(), "", Value::Null));
        assert_eq!(timeline.rows()[0].tool_status(), ToolStatus::Running);
        let data = json!({ "item": "c1", "field": "output", "offset": 0, "text": "edited" });
        timeline.apply(&event(Some(2), "s1", EventType::ItemDelta, data));
        assert_eq!(timeline.rows()[0].output, "edited");
        let patch = "@@ -1 +1 @@\n-a\n+b\n";
        let result = json!({ "patch": patch });
        timeline.apply(&tool(3, ItemStatus::Completed, args, "edited a.rs", result));
        let row = &timeline.rows()[0];
        assert_eq!(row.tool_status(), ToolStatus::Ok);
        assert_eq!(row.tool, "edit");
        assert_eq!(row.output, "edited a.rs");
        let Detail::Tool(detail) = &row.detail else {
            panic!("a tool row")
        };
        assert_eq!(detail.input, "{\n  \"path\": \"a.rs\"\n}");
        assert_eq!(detail.patch, patch);
        assert_eq!(detail.plan, None);
    }

    fn patch_of(timeline: &Timeline, id: &str) -> String {
        match &timeline.row(id).unwrap().detail {
            Detail::Tool(detail) => detail.patch.clone(),
            _ => panic!("a tool row"),
        }
    }

    #[test]
    fn only_an_edit_a_write_or_a_patch_presentation_gives_a_patch() {
        let mut timeline = Timeline::new("s1");
        let done = ItemStatus::Completed;
        let calls = [
            (
                "c1",
                "write",
                None,
                json!({ "patch": "@@ -0,0 +1 @@\n+x\n" }),
            ),
            ("c2", "edit", None, json!({ "path": "a" })),
            ("c3", "bash", None, json!({ "patch": "+x\n" })),
            ("c4", "lua", Some("patch"), json!({ "patch": "+y\n" })),
            ("c5", "edit", Some("stdout"), json!({ "patch": "+z\n" })),
        ];
        for (seq, (id, tool, presentation, result)) in (1..).zip(calls) {
            let mut call = crate::fixtures::tool_call(id, "t1", done, tool, json!({}), "", result);
            if let Some(presentation) = presentation {
                call.data["x-ymir/presentation"] = json!(presentation);
            }
            timeline.apply(&event(
                Some(seq),
                "s1",
                EventType::ItemCompleted,
                json!(call),
            ));
        }
        assert_eq!(patch_of(&timeline, "c1"), "@@ -0,0 +1 @@\n+x\n");
        assert_eq!(patch_of(&timeline, "c2"), "");
        assert_eq!(patch_of(&timeline, "c3"), "");
        assert_eq!(patch_of(&timeline, "c4"), "+y\n");
        assert_eq!(patch_of(&timeline, "c5"), "");
    }

    #[test]
    fn a_snapshot_opens_its_requests_after_a_subscribe_and_a_resync() {
        let mut approval =
            crate::fixtures::request("q1", "s1", RequestKind::Command, "rm -rf x", &[]);
        approval.timeout_ms = Some(15_000);
        let snapshot = Snapshot {
            snapshot_seq: 4,
            session: session("s1", "One", SessionStatus::Running),
            turn: None,
            items: Vec::new(),
            requests: vec![approval],
        };
        let mut timeline = Timeline::new("s1");
        for _ in 0..2 {
            timeline.load(snapshot.clone());
            assert_eq!(timeline.rows().len(), 1);
            let row = timeline.row("q1").unwrap();
            assert_eq!(row.status, ItemStatus::Running);
            let Detail::Request(detail) = &row.detail else {
                panic!("a request row")
            };
            assert_eq!(detail.answer, Answer::Open);
            assert_eq!(detail.timeout_ms, 15_000);
        }
    }

    #[test]
    fn approve_and_deny_are_only_the_offered_decisions() {
        let mut timeline = Timeline::new("s1");
        let mut request = crate::fixtures::request("q1", "s1", RequestKind::Tool, "Run", &[]);
        request.available_decisions = vec![ApprovalDecision::Session];
        timeline.open_request(request.clone());
        let Detail::Request(detail) = &timeline.row("q1").unwrap().detail else {
            panic!("a request row")
        };
        assert_eq!(detail.approve_decision(), Some(ApprovalDecision::Session));
        assert!(!detail.offers(ApprovalDecision::Deny));
        request.available_decisions = Vec::new();
        timeline.open_request(request);
        let Detail::Request(detail) = &timeline.row("q1").unwrap().detail else {
            panic!("a request row")
        };
        assert_eq!(detail.approve_decision(), None);
        assert_eq!(detail.timeout_ms, 0);
    }
    #[test]
    fn a_tool_call_with_an_error_or_a_failure_shows_error() {
        let mut timeline = Timeline::new("s1");
        let mut call = crate::fixtures::tool_call(
            "c1",
            "t1",
            ItemStatus::Completed,
            "read",
            Value::Null,
            "",
            Value::Null,
        );
        call.data["error"] = json!("no such file");
        timeline.apply(&event(Some(1), "s1", EventType::ItemCompleted, json!(call)));
        assert_eq!(timeline.rows()[0].tool_status(), ToolStatus::Error);
        call.data["error"] = Value::Null;
        call.status = ItemStatus::Failed;
        timeline.apply(&event(Some(2), "s1", EventType::ItemCompleted, json!(call)));
        assert_eq!(timeline.rows()[0].tool_status(), ToolStatus::Error);
    }

    #[test]
    fn reasoning_streams_its_text() {
        let mut timeline = Timeline::new("s1");
        timeline.apply(&started(1, "r1", ItemKind::Reasoning));
        timeline.apply(&delta(2, "r1", 0, "Think"));
        assert_eq!(timeline.rows()[0].text, "Think");
        assert_eq!(timeline.rows()[0].detail, Detail::Text);
    }

    #[test]
    fn an_approval_opens_and_resolves_and_a_replay_keeps_the_answer() {
        let mut timeline = Timeline::new("s1");
        let opened = crate::fixtures::request("q1", "s1", RequestKind::Command, "rm -rf x", &[]);
        let open = event(Some(1), "s1", EventType::RequestOpened, json!(opened));
        assert_eq!(timeline.apply(&open), Change::Applied);
        let row = timeline.row("q1").unwrap();
        assert_eq!(row.title, "rm -rf x");
        assert_eq!(row.status, ItemStatus::Running);
        let Detail::Request(detail) = &row.detail else {
            panic!("a request row")
        };
        assert_eq!(detail.answer, Answer::Open);
        assert_eq!(detail.approve_decision(), Some(ApprovalDecision::Once));
        assert!(detail.offers(ApprovalDecision::Deny));
        let resolved = json!({ "request": "q1", "decision": "deny" });
        let resolve = event(Some(2), "s1", EventType::RequestResolved, resolved);
        assert_eq!(timeline.apply(&resolve), Change::Applied);
        let answered = timeline.row("q1").unwrap();
        assert_eq!(answered.status, ItemStatus::Completed);
        let Detail::Request(detail) = &answered.detail else {
            panic!("a request row")
        };
        assert_eq!(detail.answer, Answer::Approval(ApprovalDecision::Deny));
        let replay = event(Some(3), "s1", EventType::RequestOpened, json!(opened));
        timeline.apply(&replay);
        assert_eq!(timeline.row("q1").unwrap().status, ItemStatus::Completed);
        assert_eq!(timeline.rows().len(), 1);
    }

    #[test]
    fn a_dialog_answer_and_a_request_item_with_its_answer() {
        let mut timeline = Timeline::new("s1");
        let select = crate::fixtures::request("q2", "s1", RequestKind::Select, "Pick", &["a", "b"]);
        assert_eq!(timeline.open_request(select.clone()), Change::Applied);
        let mut foreign = select.clone();
        foreign.session = "s2".into();
        assert_eq!(timeline.open_request(foreign), Change::Ignored);
        let reply = Reply::Option("b".into());
        assert_eq!(reply.decision(), json!({ "value": "b" }));
        assert_eq!(timeline.answer("q2", &reply), Change::Applied);
        let Detail::Request(detail) = &timeline.row("q2").unwrap().detail else {
            panic!("a request row")
        };
        assert_eq!(detail.options, ["a", "b"]);
        assert_eq!(detail.answer, Answer::Value("b".into()));

        let data = json!({ "request": select, "answer": { "request": "q2", "decision": { "cancelled": true } } });
        let request_item =
            json!({ "id": "q2", "kind": "request", "status": "completed", "data": data });
        let mut fresh = Timeline::new("s1");
        fresh.apply(&event(
            Some(1),
            "s1",
            EventType::ItemCompleted,
            request_item,
        ));
        let Detail::Request(detail) = &fresh.row("q2").unwrap().detail else {
            panic!("a request row")
        };
        assert_eq!(detail.answer, Answer::Cancelled);
        assert_eq!(Reply::Cancel.decision(), json!({ "cancelled": true }));
        assert_eq!(Reply::Confirm(true).decision(), json!({ "value": true }));
        let deny = Reply::Approval(ApprovalDecision::Deny);
        assert_eq!(deny.decision(), json!("deny"));
    }

    fn plan_call(seq: i64, id: &str, args: Value) -> Event {
        let call = crate::fixtures::tool_call(
            id,
            "t1",
            ItemStatus::Completed,
            "ymir_plan",
            args,
            "",
            Value::Null,
        );
        event(Some(seq), "s1", EventType::ItemCompleted, json!(call))
    }

    #[test]
    fn a_plan_create_gives_the_checklist_and_a_step_checks_it() {
        let mut timeline = Timeline::new("s1");
        let create = json!({ "action": "create", "title": "Cards", "steps": [
            { "title": "Types" }, { "title": "Reducer", "state": "active" }, "Views"
        ] });
        timeline.apply(&plan_call(1, "p1", create));
        let checklist = timeline.checklist().unwrap();
        assert_eq!(checklist.item, "p1");
        assert_eq!(checklist.title, "Cards");
        let states: Vec<_> = checklist.steps.iter().map(|s| s.state).collect();
        assert_eq!(
            states,
            [
                PlanStepState::Todo,
                PlanStepState::Active,
                PlanStepState::Todo
            ]
        );
        timeline.apply(&plan_call(
            2,
            "p2",
            json!({ "action": "step", "step": 1, "state": "done" }),
        ));
        timeline.apply(&plan_call(
            3,
            "p3",
            json!({ "action": "step", "step": 9, "state": "done" }),
        ));
        let checklist = timeline.checklist().unwrap();
        assert_eq!(checklist.steps[0].state, PlanStepState::Done);
        assert_eq!(checklist.steps[2].title, "Views");
        assert_eq!(PlanCall::of("read", &json!({})), None);
    }
}
