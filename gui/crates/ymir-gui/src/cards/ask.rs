//! A dialog the agent opens: a select offers its options, a confirm Yes and No, an input or an
//! editor a text answer; each can be cancelled.

use rune::{El, TextEdit, Tx, row};
use rune_kit::{Button, ButtonVariant, Card, Kit, TextArea};
use ymir_wire::{Reply, RequestDetail, RequestKind, Row, Transport};

use super::{answer, answered, reply_button};
use crate::State;

const ANSWER_ROWS_MAX: usize = 6;

pub(super) fn card<T: Transport + 'static>(
    s: &State<T>,
    row_: &Row,
    detail: &RequestDetail,
    k: &Kit,
) -> El {
    let title = if row_.title.is_empty() {
        "The agent asks"
    } else {
        row_.title.as_str()
    };
    let mut card = Card::new().title(title, None);
    if !detail.message.is_empty() {
        card = card.description(detail.message.as_str());
    }
    if let Some(answer) = answered(detail, k) {
        return card.child(answer).build(k);
    }
    let id = row_.id.as_str();
    let mut actions = row()
        .key("actions")
        .role("group")
        .label("Answer")
        .gap(8.0)
        .flex_wrap();
    match detail.kind {
        RequestKind::Select => {
            for (at, option) in detail.options.iter().enumerate() {
                let key = format!("option-{id}-{at}");
                let reply = Reply::Option(option.clone());
                actions = actions.child(reply_button::<T>(
                    id,
                    key,
                    option,
                    ButtonVariant::Outline,
                    reply,
                    k,
                ));
            }
        }
        RequestKind::Confirm => {
            let yes = Reply::Confirm(true);
            let no = Reply::Confirm(false);
            actions = actions
                .child(reply_button::<T>(
                    id,
                    format!("yes-{id}"),
                    "Yes",
                    ButtonVariant::Contrast,
                    yes,
                    k,
                ))
                .child(reply_button::<T>(
                    id,
                    format!("no-{id}"),
                    "No",
                    ButtonVariant::Outline,
                    no,
                    k,
                ));
        }
        _ => {
            card = card.child(text_answer(s, id, detail, k));
            let request = id.to_owned();
            actions = actions.child(
                Button::new("Send")
                    .variant(ButtonVariant::Contrast)
                    .on_press(move |s: &mut State<T>| send_text(s, &request))
                    .build(k)
                    .key(format!("send-{id}")),
            );
        }
    }
    actions = actions.child(reply_button::<T>(
        id,
        format!("cancel-{id}"),
        "Cancel",
        ButtonVariant::Ghost,
        Reply::Cancel,
        k,
    ));
    card.child(actions).build(k)
}

fn text_answer<T: Transport + 'static>(
    s: &State<T>,
    id: &str,
    detail: &RequestDetail,
    k: &Kit,
) -> El {
    let fresh;
    let edit = match s.cards.answers.get(id) {
        Some(edit) => edit,
        None => {
            fresh = TextEdit::new(detail.default_text.as_str());
            &fresh
        }
    };
    let (request, default) = (id.to_owned(), detail.default_text.clone());
    let submitted = id.to_owned();
    TextArea::new(edit)
        .label("Answer")
        .placeholder("Type the answer…")
        .width(None)
        .auto_grow(1, ANSWER_ROWS_MAX)
        .on_edit(move |s: &mut State<T>| s.cards.answer_mut(&request, &default))
        .on_submit(move |s: &mut State<T>, _: &mut Tx| send_text(s, &submitted))
        .build(k)
        .key(format!("answer-{id}"))
}

/// Sends the typed answer of request `id`; an untouched answer sends the request's default.
fn send_text<T: Transport>(s: &mut State<T>, id: &str) {
    let typed = s.cards.answer_text(id).map(str::to_owned);
    let default = s
        .client
        .timeline()
        .and_then(|t| t.row(id))
        .and_then(|row| match &row.detail {
            ymir_wire::Detail::Request(detail) => Some(detail.default_text.clone()),
            _ => None,
        });
    let text = typed.or(default).unwrap_or_default();
    answer(s, id, &Reply::Text(text));
}
