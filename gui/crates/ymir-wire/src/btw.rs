//! A `/btw` side note. The wire has no btw item: `/btw` forks the session into a side session
//! (`session/fork` with side "btw") and asks its question there. The note is read from that
//! side session's own timeline: its last question and the answer that follows it.

use crate::timeline::{Row, Timeline};
use crate::types::{ItemKind, ItemStatus};

#[derive(Clone, Debug, PartialEq)]
pub struct BtwNote {
    /// The side session.
    pub session: String,
    pub question: String,
    /// The answer so far; "" before the agent answers.
    pub answer: String,
    pub streaming: bool,
}

impl BtwNote {
    /// The note of a side session's timeline, or `None` before its first question.
    pub fn of(side: &Timeline) -> Option<BtwNote> {
        let rows = side.rows();
        let asked = rows
            .iter()
            .rposition(|row| row.kind == ItemKind::UserMessage)?;
        let answer = rows[asked..]
            .iter()
            .rev()
            .find(|row| row.kind == ItemKind::AgentMessage);
        Some(BtwNote {
            session: side.session().to_owned(),
            question: rows[asked].text.clone(),
            answer: answer.map(|row| row.text.clone()).unwrap_or_default(),
            streaming: answer.map_or(side.running(), |row: &Row| {
                row.status == ItemStatus::Running
            }),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::fixtures::{event, item};
    use crate::types::EventType;
    use serde_json::json;

    #[test]
    fn a_note_is_the_last_question_and_its_answer() {
        let mut side = Timeline::new("b1");
        assert_eq!(BtwNote::of(&side), None);
        for (seq, (id, kind, text)) in (1..).zip([
            ("u1", ItemKind::UserMessage, "first?"),
            ("a1", ItemKind::AgentMessage, "one"),
            ("u2", ItemKind::UserMessage, "why?"),
            ("a2", ItemKind::AgentMessage, "because"),
        ]) {
            let data = json!(item(id, "t1", kind, ItemStatus::Completed, text));
            side.apply(&event(Some(seq), "b1", EventType::ItemStarted, data));
        }
        let note = BtwNote::of(&side).unwrap();
        assert_eq!(note.session, "b1");
        assert_eq!(note.question, "why?");
        assert_eq!(note.answer, "because");
        assert!(!note.streaming);
    }
}
