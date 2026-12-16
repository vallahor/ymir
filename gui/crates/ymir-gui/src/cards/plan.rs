//! The plan as a checklist: a done step is checked, the active one is marked.

use rune::{El, col};
use rune_kit::{Card, Checkbox, Kit};
use ymir_wire::{Checklist, PlanStepState};

pub(super) fn card(checklist: &Checklist, k: &Kit) -> El {
    let title = if checklist.title.is_empty() {
        "Plan"
    } else {
        checklist.title.as_str()
    };
    let done = checklist
        .steps
        .iter()
        .filter(|step| step.state == PlanStepState::Done)
        .count();
    let mut steps = col().key("steps").role("list").label("Steps").gap(4.0);
    // A plan step has no id on the wire: the planner names it by its 1-based number.
    for (n, step) in (1..).zip(&checklist.steps) {
        steps = steps.child(
            Checkbox::new(step.state == PlanStepState::Done)
                .indeterminate(step.state == PlanStepState::Active)
                .label(step.title.as_str())
                .description(step.state.as_str())
                .hide_description()
                .aria_disabled(true)
                .build(k)
                .key(format!("step-{n}")),
        );
    }
    Card::new()
        .title(title, None)
        .description(format!("{done} of {} done", checklist.steps.len()))
        .child(steps)
        .build(k)
}
