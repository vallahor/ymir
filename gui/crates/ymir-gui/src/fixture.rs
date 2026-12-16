//! The records the scenes and the tests show: one list of sessions, two turns of `s1`, the tool
//! calls, requests and plan of the card scenes.

use rune::Pixels;
use serde_json::{Value, json};
use ymir_wire::client::Catalog;
use ymir_wire::fixtures::{item, request, session, tool_call};
use ymir_wire::queue::Queue;
use ymir_wire::types::{CommandInfo, ModelInfo, QueueEntry, Request, SkillInfo, TurnMode};
use ymir_wire::{
    Item, ItemKind, ItemStatus, RequestKind, Session, SessionStatus, Snapshot, Turn, TurnStatus,
};

/// The session whose turns the scenes show.
pub const SESSION: &str = "s1";

pub fn sessions() -> Vec<Session> {
    vec![
        session(SESSION, "Port the GUI to Rune", SessionStatus::Idle),
        session("s2", "Fix the wire framing", SessionStatus::Running),
        session("s3", "Review the theme", SessionStatus::Interrupted),
    ]
}

pub const PROMPT: &str = "Show how the timeline keeps an item";

pub const ANSWER: &str = "The timeline keys each item by its **id**. A delta appends at its \
byte offset:\n\n```rust\nfield.truncate(offset);\nfield.push_str(&delta.text);\n```\n\nA delta \
past the end is skipped; `item.completed` brings the whole text.";

/// The part of `ANSWER` a streaming turn has so far.
pub const PARTIAL: &str = "The timeline keys each item by its **id**. A delta appends";

fn turn(status: TurnStatus) -> Turn {
    Turn {
        id: "t1".into(),
        started_seq: 1,
        status,
        input_item: "u1".into(),
    }
}

/// A turn of `s1` that has ended: the prompt, reasoning, a tool call and the answer.
pub fn finished_turn() -> Snapshot {
    snapshot(TurnStatus::Completed, ItemStatus::Completed, ANSWER)
}

/// A turn of `s1` that runs: the answer is `PARTIAL` so far.
pub fn running_turn() -> Snapshot {
    snapshot(TurnStatus::Running, ItemStatus::Running, PARTIAL)
}

fn snapshot(turn_status: TurnStatus, answer_status: ItemStatus, answer: &str) -> Snapshot {
    let done = ItemStatus::Completed;
    turn_snapshot(
        turn_status,
        vec![
            item("u1", "t1", ItemKind::UserMessage, done, PROMPT),
            item(
                "r1",
                "t1",
                ItemKind::Reasoning,
                done,
                "Read timeline.zig first.",
            ),
            item("c1", "t1", ItemKind::ToolCall, done, "read"),
            item("a1", "t1", ItemKind::AgentMessage, answer_status, answer),
        ],
    )
}

fn turn_snapshot(turn_status: TurnStatus, items: Vec<Item>) -> Snapshot {
    let session_status = match turn_status {
        TurnStatus::Running => SessionStatus::Running,
        _ => SessionStatus::Idle,
    };
    Snapshot {
        snapshot_seq: 10,
        session: session(SESSION, "Port the GUI to Rune", session_status),
        turn: Some(turn(turn_status)),
        items,
        requests: Vec::new(),
    }
}

/// The commands, skills, models and file matches the composer's scenes complete from.
pub fn catalog(catalog: &mut Catalog) {
    catalog.commands = ["compact", "review", "status"]
        .into_iter()
        .map(|name| CommandInfo {
            name: name.into(),
            description: format!("Run /{name}"),
            source: "builtin".into(),
        })
        .collect();
    catalog.skills = vec![SkillInfo {
        name: "zig-lang".into(),
        description: "Zig 0.17 core".into(),
        path: String::new(),
        on: false,
    }];
    catalog.models = vec![ModelInfo {
        provider: "anthropic".into(),
        id: "claude-sonnet".into(),
        name: "Claude Sonnet".into(),
        context_window: 200_000,
    }];
    catalog.set_files("sr", files());
}

/// The project paths `x-ymir/files/find` gives for `sr`.
pub fn files() -> Vec<String> {
    vec!["src/lib.rs".into(), "src/composer/mod.rs".into()]
}

/// A small gradient for an attached image.
pub fn picture() -> Pixels {
    const SIDE: u32 = 64;
    let rgba = (0..SIDE * SIDE)
        .flat_map(|i| {
            let (x, y) = (i % SIDE, i / SIDE);
            [(x * 4) as u8, (y * 4) as u8, 200, 255]
        })
        .collect();
    Pixels::from_rgba(SIDE, SIDE, rgba)
}

/// A queue mid-turn: two local entries, a host steer and a held message.
pub fn queue(queue: &mut Queue) {
    for text in ["Then run the tests", "And update the README"] {
        let _queued = queue.submit(text, TurnMode::Queue, true);
    }
    let steer = QueueEntry {
        id: "q7".into(),
        author: None,
        text: "Use the fixture sessions".into(),
        mode: TurnMode::Steer,
        at: String::new(),
        image_count: 1,
    };
    let _loaded = queue.load(vec![steer]);
    // A steer whose reply was lost is held, never resent.
    let _started = queue.submit("Skip the slow tests", TurnMode::Steer, true);
    queue.lost();
}
/// The patch of the edit in `tools_turn`.
pub const PATCH: &str = "--- a/src/timeline.rs\n+++ b/src/timeline.rs\n@@ -1,3 +1,3 @@\n \
use std::collections::HashMap;\n-pub struct Timeline;\n+pub struct Timeline { rows: Vec<Row> }\n \
pub struct Row;\n";

/// A running turn of `s1` with a read, an edit with its patch, a failed command and a command
/// that runs.
pub fn tools_turn() -> Snapshot {
    let done = ItemStatus::Completed;
    let mut failed = tool_call(
        "c3",
        "t1",
        ItemStatus::Failed,
        "bash",
        json!({ "command": "cargo tset" }),
        "error: no such command: `tset`",
        Value::Null,
    );
    failed.data["error"] = json!("exit 101");
    turn_snapshot(
        TurnStatus::Running,
        vec![
            item(
                "u1",
                "t1",
                ItemKind::UserMessage,
                done,
                "Keep the rows in a Vec",
            ),
            item(
                "r1",
                "t1",
                ItemKind::Reasoning,
                done,
                "The rows need an **order**.",
            ),
            tool_call(
                "c1",
                "t1",
                done,
                "read",
                json!({ "path": "src/timeline.rs" }),
                "pub struct Timeline;",
                Value::Null,
            ),
            tool_call(
                "c2",
                "t1",
                done,
                "edit",
                json!({ "path": "src/timeline.rs" }),
                "edited src/timeline.rs",
                json!({ "patch": PATCH }),
            ),
            failed,
            tool_call(
                "c4",
                "t1",
                ItemStatus::Running,
                "bash",
                json!({ "command": "cargo test" }),
                "running 12 tests",
                Value::Null,
            ),
        ],
    )
}

/// The approval the agent waits for in the approval scene.
pub fn approval() -> Request {
    request(
        "q1",
        SESSION,
        RequestKind::Command,
        "Run `rm -rf target`?",
        &[],
    )
}

/// A select and an input the agent asks in the ask scene.
pub fn asks() -> Vec<Request> {
    let mut input = request("q3", SESSION, RequestKind::Input, "Name the branch", &[]);
    input.default = json!("ymir/cards");
    vec![
        request(
            "q2",
            SESSION,
            RequestKind::Select,
            "Which store keeps the rows?",
            &["Vec", "HashMap", "BTreeMap"],
        ),
        input,
    ]
}

/// A turn of `s1` that made a plan of four steps and checked two.
pub fn plan_turn() -> Snapshot {
    let plan = |id: &str, args: Value| {
        tool_call(
            id,
            "t1",
            ItemStatus::Completed,
            "ymir_plan",
            args,
            "",
            Value::Null,
        )
    };
    let step = |id: &str, n: u32, state: &str| {
        plan(id, json!({ "action": "step", "step": n, "state": state }))
    };
    turn_snapshot(
        TurnStatus::Running,
        vec![
            item(
                "u1",
                "t1",
                ItemKind::UserMessage,
                ItemStatus::Completed,
                "Add the cards",
            ),
            plan(
                "p1",
                json!({ "action": "create", "title": "Timeline cards", "steps": [
                    { "title": "Extend the reducer" },
                    { "title": "Draw the cards" },
                    { "title": "Add the scenes" },
                    { "title": "Test through FakeHost" },
                ] }),
            ),
            step("p2", 1, "done"),
            step("p3", 2, "done"),
            step("p4", 3, "active"),
        ],
    )
}
