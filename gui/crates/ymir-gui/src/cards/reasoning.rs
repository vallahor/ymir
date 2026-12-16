//! Reasoning: collapsed to "Thinking", open to its text as it streams.

use rune::El;
use rune_kit::{Collapsible, Kit, Markdown};
use ymir_wire::{ItemStatus, Row, Transport};

use crate::State;

pub(super) fn card<T: Transport + 'static>(row: &Row, open: bool, k: &Kit) -> El {
    let id = row.id.clone();
    let mut card = Collapsible::new("Thinking", open)
        .key(format!("reasoning-{}", row.id))
        .on_toggle(move |s: &mut State<T>| s.cards.toggle(&id));
    if open {
        card = card.child(
            Markdown::new(row.text.as_str())
                .streaming(row.status == ItemStatus::Running)
                .build(k)
                .key("markdown"),
        );
    }
    card.build(k)
}
