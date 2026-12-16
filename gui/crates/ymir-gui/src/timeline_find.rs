//! Find in the timeline (Cmd/Ctrl+F): a query field, the match count, next and previous, the rows
//! with a match marked; and the Jump to bottom button while the timeline is scrolled up.

use rune::{El, TextEdit, Tx, col, row, text};
use rune_kit::{Button, ButtonVariant, Kit, TextInput};
use ymir_wire::find::{self, Hit};
use ymir_wire::{Row, Transport, palette};

use crate::State;

/// The key of the timeline's scroll viewport.
pub const TIMELINE: &str = "timeline";

#[derive(Default)]
pub struct TimelineFind {
    pub open: bool,
    pub query: TextEdit,
    /// The current match, an index into the hits.
    pub cursor: usize,
    /// The timeline does not show its bottom.
    pub scrolled_up: bool,
}

/// The key of the timeline row `id`.
pub fn row_key(id: &str) -> String {
    format!("item-{id}")
}

impl<T: Transport> State<T> {
    /// The matches of the query in the shown timeline, in row order.
    pub fn find_hits(&self) -> Vec<Hit> {
        let Some(timeline) = self.client.timeline() else {
            return Vec::new();
        };
        if !self.find.open {
            return Vec::new();
        }
        find::hits(
            timeline
                .rows()
                .iter()
                .map(|row: &Row| (row.id.as_str(), row.text.as_str())),
            &self.find.query.text,
        )
    }

    pub fn open_find(&mut self) {
        self.find.open = true;
        self.find.query.focused = true;
    }

    pub fn close_find(&mut self) {
        self.find = TimelineFind {
            scrolled_up: self.find.scrolled_up,
            ..TimelineFind::default()
        };
    }

    /// Moves to the next or previous match and scrolls its row into view.
    pub fn step_find(&mut self, forward: bool, tx: &mut Tx) {
        let hits = self.find_hits();
        if hits.is_empty() {
            return;
        }
        self.find.cursor = palette::step(self.find.cursor.min(hits.len() - 1), hits.len(), forward);
        tx.scroll_into_view(row_key(&hits[self.find.cursor].row));
    }

    fn find_changed(&mut self, tx: &mut Tx) {
        self.find.cursor = 0;
        if let Some(hit) = self.find_hits().first() {
            tx.scroll_into_view(row_key(&hit.row));
        }
    }
}

/// The text of the match count.
pub fn count_label(hits: usize, cursor: usize, query: &str) -> String {
    match hits {
        _ if query.is_empty() => String::new(),
        0 => "No matches".into(),
        n => format!("{} of {n}", cursor.min(n - 1) + 1),
    }
}

/// The find bar over the timeline, when open; `hits` are `State::find_hits` of this frame.
pub fn bar<T: Transport + 'static>(s: &State<T>, hits: &[Hit], k: &Kit) -> Option<El> {
    if !s.find.open {
        return None;
    }
    let count = count_label(hits.len(), s.find.cursor, &s.find.query.text);
    let query = TextInput::new(&s.find.query)
        .label("Find in timeline")
        .placeholder("Find")
        .width(None)
        .on_edit(|s: &mut State<T>| &mut s.find.query)
        .on_change(|s: &mut State<T>, tx: &mut Tx| s.find_changed(tx))
        .on_submit(|s: &mut State<T>, tx: &mut Tx| s.step_find(true, tx))
        .on_key_preview(|s: &mut State<T>, ev: &rune::KeyEvent, tx: &mut Tx| {
            match ev.key {
                rune::Key::Escape => s.close_find(),
                rune::Key::Enter if ev.mods.shift => s.step_find(false, tx),
                _ => return false,
            }
            true
        })
        .build(k)
        .key("find-query")
        .grow(1.0);
    let nav = |label: &str, key: &str, forward: bool| {
        Button::new(label)
            .variant(ButtonVariant::Outline)
            .disabled(hits.is_empty())
            .on_press(move |s: &mut State<T>, tx: &mut Tx| s.step_find(forward, tx))
            .build(k)
            .key(key.to_owned())
    };
    Some(
        row()
            .key("find-bar")
            .role("search")
            .label("Find in timeline")
            .w_full()
            .px(24.0)
            .py(6.0)
            .gap(6.0)
            .center_y()
            .child(query)
            .child(
                text(count.as_str())
                    .key("find-count")
                    .role("status")
                    .label(count.as_str())
                    .font(k.ty.ui)
                    .color(k.c.text_muted),
            )
            .child(nav("Previous", "find-prev", false))
            .child(nav("Next", "find-next", true))
            .child(
                Button::new("Close")
                    .variant(ButtonVariant::Ghost)
                    .on_press(|s: &mut State<T>| s.close_find())
                    .build(k)
                    .key("find-close"),
            ),
    )
}

/// `row` marked when it holds a match: the current match stronger than the others.
pub fn mark<T: Transport>(s: &State<T>, hits: &[Hit], id: &str, row: El, k: &Kit) -> El {
    if !hits.iter().any(|hit| hit.row == id) {
        return row;
    }
    let current = hits.get(s.find.cursor).is_some_and(|hit| hit.row == id);
    let colors = k.find_highlight_colors();
    let fill = if current {
        colors.current_bg
    } else {
        colors.bg
    };
    col()
        .key(format!("find-hit-{id}"))
        .w_full()
        .radius(k.radius.lg)
        .fill(fill)
        .child(row)
}

/// The Jump to bottom button, while the timeline is scrolled up.
pub fn jump<T: Transport + 'static>(s: &State<T>, k: &Kit) -> Option<El> {
    s.find.scrolled_up.then(|| {
        row()
            .key("jump-bottom-row")
            .w_full()
            .center()
            .py(4.0)
            .child(
                Button::new("Jump to bottom")
                    .variant(ButtonVariant::Outline)
                    .on_press(|_: &mut State<T>, tx: &mut Tx| tx.scroll_to_bottom(TIMELINE))
                    .build(k)
                    .key("jump-bottom"),
            )
    })
}

#[cfg(test)]
mod tests {
    use super::count_label;

    #[test]
    fn the_count_says_which_match_of_how_many() {
        assert_eq!(count_label(0, 0, ""), "");
        assert_eq!(count_label(0, 0, "x"), "No matches");
        assert_eq!(count_label(3, 1, "x"), "2 of 3");
        assert_eq!(count_label(2, 9, "x"), "2 of 2");
    }
}
