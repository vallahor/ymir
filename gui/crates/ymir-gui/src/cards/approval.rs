//! An approval of a tool, a command or a file change: Approve and Deny while it is open, its
//! answer after.

use rune::{El, row};
use rune_kit::{ButtonVariant, Card, Kit};
use ymir_wire::{ApprovalDecision, Reply, RequestDetail, Row, Transport};

use super::{answered, reply_button};

pub(super) fn card<T: Transport + 'static>(row_: &Row, detail: &RequestDetail, k: &Kit) -> El {
    let title = if row_.title.is_empty() {
        "Approve this action?"
    } else {
        row_.title.as_str()
    };
    let mut card = Card::new().title(title, None);
    if !detail.message.is_empty() {
        card = card.description(detail.message.as_str());
    }
    let body = match answered(detail, k) {
        Some(answer) => answer,
        None => {
            card = card.accent(k.c.warning.icon);
            let approve = detail.approve_decision().map(|decision| {
                reply_button::<T>(
                    &row_.id,
                    format!("approve-{}", row_.id),
                    "Approve",
                    ButtonVariant::Contrast,
                    Reply::Approval(decision),
                    k,
                )
            });
            let deny = detail.offers(ApprovalDecision::Deny).then(|| {
                reply_button::<T>(
                    &row_.id,
                    format!("deny-{}", row_.id),
                    "Deny",
                    ButtonVariant::Danger,
                    Reply::Approval(ApprovalDecision::Deny),
                    k,
                )
            });
            row()
                .key("actions")
                .role("group")
                .label("Answer")
                .gap(8.0)
                .children(approve)
                .children(deny)
        }
    };
    card.child(body).build(k)
}
