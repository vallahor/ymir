//! The completion popup of the composer: project files for `@path`, commands for a leading
//! `/word`, skills for `$name`. Rows come from `commands/list` and `x-ymir/files/find`.

use rune::{El, Key, KeyEvent, Tx};
use rune_kit::{Kit, PopupItem, PopupList};
use ymir_wire::Transport;
use ymir_wire::mention::{
    Completion, Edit, TRIGGERS_DEFAULT, completion_at, file_edit, fuzzy_match, token_edit,
};

use crate::State;

pub const KEY: &str = "mention-popup";
const WIDTH: f32 = 360.0;
const ROWS_MAX: usize = 32;
const SKILL_PREFIX: &str = "skill:";

/// Popup state the view does not derive from the text.
#[derive(Clone, Copy, Debug, Default)]
pub struct Popup {
    pub active: usize,
    /// Escape closed it until the next change of the text.
    pub closed: bool,
}

struct Choice {
    id: String,
    detail: String,
}

fn completion<T: Transport>(s: &State<T>) -> Option<Completion<'_>> {
    let edit = &s.composer;
    completion_at(&edit.text, edit.focus, &TRIGGERS_DEFAULT)
}

/// The rows for the caret, best first.
fn choices<T: Transport>(s: &State<T>, completion: &Completion<'_>) -> Vec<Choice> {
    let catalog = s.client.catalog();
    let rows: Vec<Choice> = match completion {
        Completion::Files(active) => {
            let query = active.query(&s.composer.text);
            if catalog.files_query.as_deref() == Some(query) {
                catalog
                    .files
                    .iter()
                    .map(|path| Choice {
                        id: path.clone(),
                        detail: String::new(),
                    })
                    .collect()
            } else {
                Vec::new()
            }
        }
        Completion::Commands { query } => catalog
            .commands
            .iter()
            .filter(|c| fuzzy_match(&c.name, query))
            .map(|c| Choice {
                id: c.name.clone(),
                detail: c.description.clone(),
            })
            .collect(),
        Completion::Skills(token) => {
            let query = token.query.trim_start_matches(SKILL_PREFIX);
            catalog
                .skills
                .iter()
                .filter(|skill| fuzzy_match(&skill.name, query))
                .map(|skill| Choice {
                    id: skill.name.clone(),
                    detail: skill.description.clone(),
                })
                .collect()
        }
    };
    rows.into_iter().take(ROWS_MAX).collect()
}

fn open<T: Transport>(s: &State<T>) -> bool {
    !s.dock.popup.closed && completion(s).is_some()
}

/// The text change that accepts row `id`.
fn accept(text: &str, caret: usize, completion: &Completion<'_>, id: &str) -> Option<Edit> {
    match completion {
        Completion::Files(active) => file_edit(text, active, id),
        Completion::Commands { .. } => {
            let symbol = text.chars().next()?;
            Some(token_edit(text, 0, caret, &format!("{symbol}{id} ")))
        }
        Completion::Skills(token) => {
            let symbol = text[token.start..].chars().next()?;
            let prefix = if token.query.starts_with(SKILL_PREFIX) {
                SKILL_PREFIX
            } else {
                ""
            };
            Some(token_edit(
                text,
                token.start,
                caret,
                &format!("{symbol}{prefix}{id} "),
            ))
        }
    }
}

/// Puts row `id` into the composer.
pub fn choose<T: Transport>(s: &mut State<T>, id: &str) {
    let edit = {
        let Some(completion) = completion(s) else {
            return;
        };
        accept(&s.composer.text, s.composer.focus, &completion, id)
    };
    if let Some(edit) = edit {
        s.composer.text = edit.apply(&s.composer.text);
        s.composer.set_caret(edit.caret);
    }
    s.dock.popup = Popup::default();
}

/// The text changed: the popup opens again on its first row, and a file query goes out.
pub fn changed<T: Transport>(s: &mut State<T>) {
    s.dock.popup = Popup::default();
    let query = match completion(s) {
        Some(Completion::Files(active)) => active.query(&s.composer.text).to_owned(),
        _ => return,
    };
    if !s.offline {
        s.client.find_files(&query);
    }
}

/// Up, Down, Enter, Tab and Escape while the popup shows; any other key goes to the text.
pub fn key<T: Transport>(s: &mut State<T>, ev: &KeyEvent, _: &mut Tx) -> bool {
    if !open(s) {
        return false;
    }
    let ids: Vec<String> = match completion(s) {
        Some(completion) => choices(s, &completion).into_iter().map(|c| c.id).collect(),
        None => return false,
    };
    let count = ids.len();
    match ev.key {
        Key::Escape => s.dock.popup.closed = true,
        Key::Up if count > 0 => {
            s.dock.popup.active = (s.dock.popup.active + count - 1) % count;
        }
        Key::Down if count > 0 => s.dock.popup.active = (s.dock.popup.active + 1) % count,
        Key::Enter | Key::Tab if count > 0 => {
            let id = ids[s.dock.popup.active.min(count - 1)].clone();
            choose(s, &id);
        }
        _ => return false,
    }
    true
}

/// Mounts the popup above the composer (`anchor`) into `overlays` while a completion shows.
pub fn popup<T: Transport + 'static>(s: &State<T>, k: &Kit, anchor: &str, overlays: &mut Vec<El>) {
    let Some(completion) = completion(s).filter(|_| !s.dock.popup.closed) else {
        return;
    };
    let rows = choices(s, &completion);
    let count = rows.len();
    let (label, empty) = match completion {
        Completion::Files(_) => ("Files", "No matching files"),
        Completion::Commands { .. } => ("Commands", "No matching commands"),
        Completion::Skills(_) => ("Skills", "No matching skills"),
    };
    let items = rows.into_iter().map(|row| {
        let item = PopupItem::new(row.id.clone(), row.id);
        if row.detail.is_empty() {
            item
        } else {
            item.description(row.detail)
        }
    });
    PopupList::new(KEY, anchor)
        .open(true)
        .label(label)
        .empty_message(empty)
        .width(WIDTH)
        .items(items)
        .active((count > 0).then_some(s.dock.popup.active.min(count.saturating_sub(1))))
        .on_active(|s: &mut State<T>, i| s.dock.popup.active = i)
        .on_choose(|s: &mut State<T>, id, _| choose(s, id))
        .on_close(|s: &mut State<T>| s.dock.popup.closed = true)
        .build(k, overlays);
}
