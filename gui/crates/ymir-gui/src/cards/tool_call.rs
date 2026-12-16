//! A tool call: collapsed to its tool and status badge, open to its input, diff and output.

use rune::{El, text};
use rune_kit::{Badge, BadgeVariant, Collapsible, Kit};
use ymir_wire::{Row, ToolDetail, ToolStatus, Transport};

use super::{fenced, section};
use crate::State;

pub(super) fn card<T: Transport + 'static>(
    row: &Row,
    detail: &ToolDetail,
    open: bool,
    k: &Kit,
) -> El {
    let (status, variant) = match row.tool_status() {
        ToolStatus::Running => ("running", BadgeVariant::Accent),
        ToolStatus::Ok => ("ok", BadgeVariant::Success),
        ToolStatus::Error => ("error", BadgeVariant::Danger),
    };
    let badge = Badge::new(status)
        .variant(variant)
        .a11y_label(status)
        .build(k)
        .key("status");
    let tool = if row.tool.is_empty() {
        "tool"
    } else {
        row.tool.as_str()
    };
    let id = row.id.clone();
    let mut card = Collapsible::new(tool, open)
        .key(format!("tool-{}", row.id))
        .a11y_label(format!("{tool}: {status}"))
        .arrow_always()
        .trailing(badge)
        .on_toggle(move |s: &mut State<T>| s.cards.toggle(&id));
    if open {
        if !detail.input.is_empty() {
            card = card.child(section("input", "Input", fenced("json", &detail.input), k));
        }
        if !detail.patch.is_empty() {
            card = card.child(section("diff", "Diff", fenced("diff", &detail.patch), k));
        }
        if !row.output.is_empty() {
            card = card.child(section("output", "Output", fenced("", &row.output), k));
        }
        if let Some(error) = &detail.error {
            card = card.child(
                text(error.as_str())
                    .key("error")
                    .role("alert")
                    .label(error.as_str())
                    .font(k.ty.ui)
                    .color(k.c.danger.fg),
            );
        }
    }
    card.build(k)
}
