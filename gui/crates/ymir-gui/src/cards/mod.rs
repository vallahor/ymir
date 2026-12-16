//! The cards of the timeline: tool calls, reasoning, approvals, asks, the plan and the btw note.
//! Each card is keyed by the wire id of its item or request; a reply goes out as
//! `request/respond` through the client.

mod approval;
mod ask;
mod btw;
mod plan;
mod reasoning;
pub mod scenes;
mod tool_call;

use std::collections::{HashMap, HashSet};

use rune::{El, TextEdit, col, text};
use rune_kit::{Button, ButtonVariant, Kit, Markdown};
use ymir_wire::btw::BtwNote;
use ymir_wire::{Answer, Detail, ItemKind, Reply, RequestDetail, Row, Transport};

use crate::State;

/// What the cards keep between frames: the open disclosures, the text answers being typed, and
/// the btw note shown beside the timeline.
#[derive(Default)]
pub struct CardState {
    expanded: HashSet<String>,
    answers: HashMap<String, TextEdit>,
    pub btw: Option<BtwNote>,
}

impl CardState {
    /// Whether the card of item `id` is open.
    pub fn expanded(&self, id: &str) -> bool {
        self.expanded.contains(id)
    }

    /// Opens or closes the card of item `id`.
    pub fn toggle(&mut self, id: &str) {
        if !self.expanded.remove(id) {
            self.expanded.insert(id.to_owned());
        }
    }

    /// The text answer of request `id` being typed, created with `default` on first use.
    fn answer_mut(&mut self, id: &str, default: &str) -> &mut TextEdit {
        self.answers
            .entry(id.to_owned())
            .or_insert_with(|| TextEdit::new(default))
    }

    fn answer_text(&self, id: &str) -> Option<&str> {
        self.answers.get(id).map(|edit| edit.text.as_str())
    }
}

/// The card of a timeline row, keyed `item-<id>`; `None` for a message, which the timeline draws
/// itself.
pub fn card<T: Transport + 'static>(s: &State<T>, row: &Row, k: &Kit) -> Option<El> {
    let open = s.cards.expanded(&row.id);
    let (label, body) = match (row.kind, &row.detail) {
        (ItemKind::ToolCall, Detail::Tool(detail)) => {
            let checklist = s
                .client
                .timeline()
                .and_then(|t| t.checklist())
                .filter(|checklist| checklist.item == row.id);
            match checklist {
                Some(checklist) => ("Plan", plan::card(checklist, k)),
                None => ("Tool call", tool_call::card::<T>(row, detail, open, k)),
            }
        }
        (ItemKind::Reasoning, _) => ("Reasoning", reasoning::card::<T>(row, open, k)),
        (ItemKind::Request, Detail::Request(detail)) if detail.kind.is_approval() => {
            ("Approval", approval::card::<T>(row, detail, k))
        }
        (ItemKind::Request, Detail::Request(detail)) => ("Question", ask::card(s, row, detail, k)),
        _ => return None,
    };
    Some(
        col()
            .key(format!("item-{}", row.id))
            .role("article")
            .label(label)
            .w_full()
            .child(body),
    )
}

/// The btw note beside the timeline, when there is one.
pub fn side_note<T: Transport>(s: &State<T>, k: &Kit) -> Option<El> {
    s.cards.btw.as_ref().map(|note| btw::card(note, k))
}

/// Answers request `id` with `reply`: `request/respond` to the host (a failed send shows in the
/// notice), or at once in a scene, which has no host.
fn answer<T: Transport>(s: &mut State<T>, id: &str, reply: &Reply) {
    if s.offline {
        if let Some(timeline) = s.client.timeline_mut() {
            timeline.answer(id, reply);
        }
        return;
    }
    // A failed send is kept in `Client::error`.
    let _sent = s.client.respond(id, reply);
}

/// A button that answers request `id` with `reply`.
fn reply_button<T: Transport + 'static>(
    id: &str,
    key: String,
    label: &str,
    variant: ButtonVariant,
    reply: Reply,
    k: &Kit,
) -> El {
    let request = id.to_owned();
    Button::new(label)
        .variant(variant)
        .on_press(move |s: &mut State<T>| answer(s, &request, &reply))
        .build(k)
        .key(key)
}

/// The answer of an answered request, or `None` while it is open.
fn answered(detail: &RequestDetail, k: &Kit) -> Option<El> {
    let answer = match &detail.answer {
        Answer::Open => return None,
        Answer::Approval(decision) => format!("Answered: {}", decision.as_str()),
        Answer::Value(value) => format!("Answered: {value}"),
        Answer::Cancelled => "Cancelled".to_owned(),
    };
    Some(
        text(answer.as_str())
            .key("answer")
            .role("status")
            .label(answer.as_str())
            .font(k.ty.ui)
            .color(k.c.text_muted),
    )
}

/// `body` as a fenced Markdown block of `lang`, with a fence longer than any backtick run in it.
fn fenced(lang: &str, body: &str) -> String {
    let run = body
        .split(|c| c != '`')
        .map(str::len)
        .max()
        .unwrap_or_default();
    let fence = "`".repeat(run.max(2) + 1);
    format!("{fence}{lang}\n{}\n{fence}", body.trim_end_matches('\n'))
}

/// A titled block of a card: `label` over Markdown `source`.
fn section(key: &str, label: &str, source: String, k: &Kit) -> El {
    col()
        .key(key.to_owned())
        .role("region")
        .label(label)
        .w_full()
        .gap(4.0)
        .child(text(label).key("label").font(k.ty.ui).color(k.c.text_muted))
        .child(Markdown::new(source).build(k).key("markdown"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_fence_is_longer_than_the_backticks_inside() {
        assert_eq!(fenced("diff", "+a\n"), "```diff\n+a\n```");
        assert_eq!(fenced("", "x ```` y"), "`````\nx ```` y\n`````");
    }

    #[test]
    fn a_card_toggles_open_and_closed() {
        let mut cards = CardState::default();
        cards.toggle("c1");
        assert!(cards.expanded("c1"));
        cards.toggle("c1");
        assert!(!cards.expanded("c1"));
        assert_eq!(cards.answer_text("q1"), None);
        cards.answer_mut("q1", "main").text.push('!');
        assert_eq!(cards.answer_text("q1"), Some("main!"));
    }
}
