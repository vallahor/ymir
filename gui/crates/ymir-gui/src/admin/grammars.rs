//! The grammars section: each language's grammar state (`x-ymir/grammars/status`), an install
//! of the missing ones (`x-ymir/grammars/install`), and its progress events.

use rune::{El, col, row};
use rune_kit::{Button, Kit};
use ymir_wire::Transport;
use ymir_wire::admin::{GrammarLanguage, missing_grammars};
use ymir_wire::types::Method;

use crate::State;
use crate::pages::muted;

pub fn section<T: Transport + 'static>(s: &State<T>, k: &Kit) -> El {
    let admin = s.client.admin();
    if !admin.serves(Method::GrammarsStatus) {
        return muted(
            k,
            "grammars-unsupported",
            "Server does not support x-ymir/grammars/status.",
        );
    }
    let Some(status) = &admin.grammars else {
        return muted(k, "grammars-loading", "Loading grammars…");
    };
    let missing = missing_grammars(status);
    let mut list = col()
        .key("grammars")
        .role("list")
        .label("Grammars")
        .gap(4.0);
    if !missing.is_empty() && admin.progress.is_empty() {
        list = list.child(
            Button::new(format!("Install missing ({})", missing.len()))
                .on_press(move |s: &mut State<T>| s.client.install_grammars(missing.clone()))
                .build(k)
                .key("grammars-install"),
        );
    }
    for language in &status.languages {
        list = list.child(language_row(s, k, language));
    }
    if status.truncated {
        list = list.child(muted(
            k,
            "grammars-truncated",
            "More files than were scanned",
        ));
    }
    if let Some(done) = &admin.installed {
        let mut words = format!("Installed: {}", done.installed.join(", "));
        for failure in &done.failed {
            words.push_str(&format!(" · {} failed: {}", failure.id, failure.note));
        }
        list = list.child(muted(k, "grammars-installed", &words));
    }
    list
}

fn language_row<T: Transport + 'static>(s: &State<T>, k: &Kit, language: &GrammarLanguage) -> El {
    let mut words = format!(
        "{} · {} · {} files",
        language.name,
        language.status.as_str(),
        language.files
    );
    if let Some(version) = &language.version {
        words.push_str(&format!(" · {version}"));
    }
    let progress = s
        .client
        .admin()
        .progress
        .iter()
        .find(|p| p.id == language.name);
    if let Some(progress) = progress {
        words.push_str(&format!(" · install {}", progress.state.as_str()));
        if let Some(note) = &progress.note {
            words.push_str(&format!(": {note}"));
        }
    }
    row()
        .key(format!("grammar-{}", language.name))
        .role("listitem")
        .label(language.name.as_str())
        .child(muted(k, "line", &words))
}
