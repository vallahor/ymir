//! The records the scenes and the tests show: one list of sessions and two turns of `s1`.

use rune::Pixels;
use ymir_wire::client::Catalog;
use ymir_wire::fixtures::{item, session};
use ymir_wire::queue::Queue;
use ymir_wire::types::{CommandInfo, ModelInfo, QueueEntry, SkillInfo, TurnMode};
use ymir_wire::{ItemKind, ItemStatus, Session, SessionStatus, Snapshot, Turn, TurnStatus};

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
    let session_status = match turn_status {
        TurnStatus::Running => SessionStatus::Running,
        _ => SessionStatus::Idle,
    };
    let done = ItemStatus::Completed;
    Snapshot {
        snapshot_seq: 10,
        session: session(SESSION, "Port the GUI to Rune", session_status),
        turn: Some(turn(turn_status)),
        items: vec![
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
