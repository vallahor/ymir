//! The window's own shortcuts before the pages' keys: Cmd/Ctrl+B hides or shows the sidebar and
//! Cmd/Ctrl+F opens find in the timeline.

use rune::{Chord, KeyEvent, Tx};
use rune_kit::ShortcutRecorderState;
use ymir_wire::Transport;

use crate::{State, pages};

/// The shortcuts of this module.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Shortcut {
    Sidebar,
    Find,
}

impl Shortcut {
    const ALL: [Shortcut; 2] = [Shortcut::Sidebar, Shortcut::Find];

    fn chord(self) -> &'static str {
        match self {
            Shortcut::Sidebar => "mod+b",
            Shortcut::Find => "mod+f",
        }
    }
}

pub fn key_capture<T: Transport>(s: &mut State<T>, ev: &KeyEvent, tx: &mut Tx) -> bool {
    if pages::key_capture(s, ev, tx) {
        return true;
    }
    if s.pages.finder.is_some()
        || s.pages
            .shortcuts
            .iter()
            .any(ShortcutRecorderState::is_recording)
    {
        return false;
    }
    if s.git.open && s.git.key(ev, tx) {
        return true;
    }
    let hit = Shortcut::ALL.into_iter().find(|shortcut| {
        Chord::parse(shortcut.chord()).is_ok_and(|chord| chord.matches_tx(ev, tx))
    });
    match hit {
        Some(Shortcut::Sidebar) => s.sidebar.hidden = !s.sidebar.hidden,
        Some(Shortcut::Find) => {
            if s.client.timeline().is_none() {
                return false;
            }
            s.open_find();
        }
        None => return false,
    }
    true
}
