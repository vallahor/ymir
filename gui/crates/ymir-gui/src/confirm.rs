//! The confirm dialog of a destructive action: a question, Cancel and the action's button.

use rune::{El, row};
use rune_kit::{Button, ButtonVariant, Dialog, Kit};

/// Pushes the dialog `key` that asks `title` onto `overlays`; its buttons are `{key}-no` (and
/// Esc or the close button) running `no`, and `{key}-yes` labelled `yes_label` running `yes`.
pub fn dialog<S: 'static>(
    key: &str,
    title: &str,
    yes_label: &str,
    no: fn(&mut S),
    yes: fn(&mut S),
    k: &Kit,
    overlays: &mut Vec<El>,
) {
    let actions = row()
        .key(format!("{key}-actions"))
        .gap(8.0)
        .child(
            Button::new("Cancel")
                .variant(ButtonVariant::Outline)
                .on_press(no)
                .build(k)
                .key(format!("{key}-no")),
        )
        .child(
            Button::new(yes_label)
                .variant(ButtonVariant::Danger)
                .on_press(yes)
                .build(k)
                .key(format!("{key}-yes")),
        );
    Dialog::alert(key, title)
        .open(true)
        .width(420.0)
        .fit()
        .on_close(no)
        .footer(actions)
        .build(k, overlays);
}
