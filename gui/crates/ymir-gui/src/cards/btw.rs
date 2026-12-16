//! The btw note: a side question asked in a fork of the session and its answer, shown beside the
//! timeline. See `ymir_wire::btw` for where it comes from.

use rune::El;
use rune_kit::{Card, Kit, Markdown};
use ymir_wire::btw::BtwNote;

pub(super) fn card(note: &BtwNote, k: &Kit) -> El {
    Card::new()
        .accent(k.c.text_muted)
        .title("btw", None)
        .description(note.question.as_str())
        .child(
            Markdown::new(note.answer.as_str())
                .streaming(note.streaming)
                .build(k)
                .key("markdown"),
        )
        .build(k)
        .key(format!("btw-{}", note.session))
        .role("note")
        .label(format!("btw: {}", note.question))
}
