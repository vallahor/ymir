//! The queue above the composer: one dashed bubble per entry, keyed `queue-<key>`, with its
//! actions `queue-<key>-send`, `-back`, `-edit`, `-remove`; a held call shows as `queue-hold`.

use rune::{El, col, row, text};
use rune_kit::{Badge, BadgeVariant, Button, ButtonVariant, Kit};
use ymir_wire::Transport;
use ymir_wire::queue::{Action, ActionKind, Editor, Entry, Hold, HoldKind, Source};
use ymir_wire::types::TurnMode;

use crate::State;

const DASH: f32 = 4.0;
const DASH_GAP: f32 = 3.0;

/// The queue column; `None` when nothing waits.
pub fn queue_view<T: Transport + 'static>(s: &State<T>, k: &Kit) -> Option<El> {
    let queue = s.client.queue();
    if queue.is_empty() {
        return None;
    }
    let mut list = col()
        .key("queue")
        .role("list")
        .label("Queued messages")
        .w_full()
        .gap(6.0);
    if let Some(hold) = queue.hold() {
        list = list.child(hold_bubble::<T>(hold, k));
    }
    for entry in queue.remote() {
        list = list.child(bubble::<T>(Source::Remote, entry, queue.editor(), k));
    }
    for entry in queue.local() {
        list = list.child(bubble::<T>(Source::Local, entry, queue.editor(), k));
    }
    Some(list)
}

/// The actions of an entry: Send now for a local one, Back to queue for a host steer.
fn kinds(source: Source, mode: TurnMode) -> &'static [(ActionKind, &'static str)] {
    match (source, mode) {
        (Source::Local, _) => &[
            (ActionKind::Send, "Send now"),
            (ActionKind::Edit, "Edit"),
            (ActionKind::Remove, "Remove"),
        ],
        (Source::Remote, TurnMode::Steer) => &[
            (ActionKind::Back, "Back to queue"),
            (ActionKind::Edit, "Edit"),
            (ActionKind::Remove, "Remove"),
        ],
        (Source::Remote, TurnMode::Queue) => &[(ActionKind::Remove, "Remove")],
    }
}

fn bubble<T: Transport + 'static>(source: Source, entry: &Entry, editor: Editor, k: &Kit) -> El {
    let key = entry.key;
    let editing = matches!(editor, Editor::Queue(e) | Editor::Steer(e) if e == key);
    let kinds: &[(ActionKind, &str)] = if editing {
        &[(ActionKind::CancelEdit, "Cancel edit")]
    } else {
        kinds(source, entry.mode)
    };
    let mut actions = row().key("actions").gap(4.0);
    for &(kind, label) in kinds {
        let action = Action { source, key, kind };
        actions = actions.child(
            Button::new(label)
                .variant(ButtonVariant::Ghost)
                .on_press(move |s: &mut State<T>| s.act(action))
                .build(k)
                .key(format!("queue-{key}-{}", kind.as_str())),
        );
    }
    let tag = match (source, entry.mode) {
        (Source::Local, _) => "Next",
        (Source::Remote, TurnMode::Steer) => "Steer",
        (Source::Remote, TurnMode::Queue) => "Queued",
    };
    let mut head = row().key("head").w_full().gap(6.0).center_y().child(
        Badge::new(tag)
            .variant(BadgeVariant::Subtle)
            .build(k)
            .key("tag"),
    );
    if entry.image_count > 0 {
        head = head.child(
            text(format!("{} image(s)", entry.image_count))
                .key("images")
                .font(k.ty.small)
                .color(k.c.text_faint),
        );
    }
    dashed(format!("queue-{key}"), entry.text.as_str(), k)
        .child(head)
        .child(body(&entry.text, k))
        .child(actions)
}

/// A call whose reply was lost, or host entries a lost link hid: the text is never sent again;
/// the user checks the session.
fn hold_bubble<T: Transport + 'static>(hold: &Hold, k: &Kit) -> El {
    let held = hold.text.as_str();
    let tag = match hold.kind {
        HoldKind::Gap => "Queue history incomplete. Review last known text before sending",
        HoldKind::Send | HoldKind::DraftSend | HoldKind::Cancel | HoldKind::Clear => {
            "May have been delivered: check the session"
        }
    };
    let release = Button::new("Checked")
        .variant(ButtonVariant::Ghost)
        .on_press(|s: &mut State<T>| s.release_hold())
        .build(k)
        .key("queue-hold-release");
    dashed("queue-hold".to_owned(), held, k)
        .child(
            Badge::new(tag)
                .variant(BadgeVariant::Warning)
                .build(k)
                .key("tag"),
        )
        .child(body(held, k))
        .child(row().key("actions").child(release))
}

fn dashed(key: String, label: &str, k: &Kit) -> El {
    col()
        .key(key)
        .role("listitem")
        .label(label)
        .w_full()
        .px(12.0)
        .py(8.0)
        .gap(4.0)
        .radius(k.radius.lg)
        .border(1.0, k.c.border_strong)
        .border_dash(DASH, DASH_GAP)
}

fn body(t: &str, k: &Kit) -> El {
    text(t)
        .key("text")
        .font(k.ty.ui)
        .color(k.c.text_base)
        .wrap()
}
