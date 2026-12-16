//! The view of the Git and jj panel: the header (tool, branch or change, Refresh), the lists of
//! changed files, the hunks and diff of the selected file, and the message box.

use rune::{El, Tx, col, el, hairline, row, text};
use rune_kit::diff::DiffView;
use rune_kit::{Button, ButtonVariant, Kit, TextArea};
use ymir_wire::Transport;
use ymir_wire::vcs::{Change, GitStatus, JjStatus, Vcs};

use super::{Action, Area, Snapshot};
use crate::State;

const LIST_WIDTH: f32 = 320.0;
const MESSAGE_ROWS_MAX: usize = 4;

/// The toolbar button that opens and closes the panel.
pub fn toggle<T: Transport + 'static>(s: &State<T>, k: &Kit) -> El {
    Button::new("Git")
        .variant(ButtonVariant::Ghost)
        .pressed(s.git.open)
        .on_press(|s: &mut State<T>| s.git.toggle())
        .build(k)
        .key("git-toggle")
}

pub fn panel<T: Transport + 'static>(s: &State<T>, k: &Kit) -> El {
    let c = &k.c;
    let p = &s.git;
    let title = p
        .snapshot()
        .map_or("Git", |snapshot| snapshot.vcs().title());
    let mut pane = col()
        .key("git-panel")
        .role("region")
        .label(title)
        .grow(1.0)
        .h_full()
        .min_h(0.0);
    pane = pane
        .child(header(s, title, k))
        .child(hairline(c.border_base).key("git-header-rule").w_full());
    if let Some(error) = p.error() {
        pane = pane.child(
            text(error)
                .key("git-error")
                .role("alert")
                .label(error)
                .font(k.ty.ui)
                .color(c.danger.fg)
                .px(16.0)
                .py(6.0),
        );
    }
    let Some(snapshot) = p.snapshot() else {
        let hint = if p.busy() {
            "Reading…"
        } else {
            "No repository"
        };
        return pane.child(
            col()
                .key("git-empty")
                .grow(1.0)
                .w_full()
                .center()
                .child(text(hint).key("git-hint").font(k.ty.ui).color(c.text_muted)),
        );
    };
    let lists = match snapshot {
        Snapshot::Git { status, .. } => git_lists(s, status, k),
        Snapshot::Jj { status, log, .. } => {
            let mut lists = jj_lists(s, status, k);
            let mut entries = col().key("jj-log").role("list").label("Log").gap(2.0);
            for entry in log {
                let mut line = format!(
                    "{} {}",
                    if entry.working_copy { "@" } else { "○" },
                    entry.change_id
                );
                for bookmark in &entry.bookmarks {
                    line.push_str(&format!(" [{bookmark}]"));
                }
                let description = if entry.description.is_empty() {
                    if entry.empty {
                        "(empty)"
                    } else {
                        "(no description set)"
                    }
                } else {
                    entry.description.as_str()
                };
                line.push_str(&format!(" {description}"));
                entries = entries.child(
                    text(line.as_str())
                        .key(format!("jj-change-{}", entry.change_id))
                        .role("listitem")
                        .label(line.as_str())
                        .font(k.ty.mono)
                        .color(c.text_base)
                        .truncate(),
                );
            }
            lists.push(section_title("jj-log-title", "Log", k));
            lists.push(entries);
            lists
        }
    };
    let mut left = col()
        .key("git-changes")
        .role("navigation")
        .label("Changes")
        .w(LIST_WIDTH)
        .h_full()
        .px(12.0)
        .py(12.0)
        .gap(6.0)
        .fill(c.bg_deep)
        .scroll(rune::ScrollSpec::default());
    for list in lists {
        left = left.child(list);
    }
    let body = row()
        .key("git-body")
        .w_full()
        .grow(1.0)
        .min_h(0.0)
        .child(left)
        .child(el().key("git-rule").w(1.0).h_full().fill(c.border_base))
        .child(detail(s, k));
    pane.child(body)
        .child(hairline(c.border_base).key("git-footer-rule").w_full())
        .child(message_form(s, snapshot.vcs(), k))
}

fn header<T: Transport + 'static>(s: &State<T>, title: &str, k: &Kit) -> El {
    let c = &k.c;
    let head = s.git.snapshot().map(head_label).unwrap_or_default();
    let mut bar = row()
        .key("git-header")
        .w_full()
        .px(16.0)
        .py(8.0)
        .gap(12.0)
        .center_y()
        .child(
            text(title)
                .key("git-vcs")
                .font(k.ty.ui_medium)
                .color(c.text_base),
        )
        .child(
            text(head.as_str())
                .key("git-head")
                .role("status")
                .label(head.as_str())
                .font(k.ty.mono)
                .color(c.text_muted)
                .truncate()
                .grow(1.0),
        );
    if s.git.busy() {
        bar = bar.child(
            text("Working…")
                .key("git-busy")
                .role("status")
                .font(k.ty.ui)
                .color(c.text_muted),
        );
    }
    bar.child(
        Button::new("Refresh")
            .variant(ButtonVariant::Outline)
            .disabled(s.git.busy())
            .on_press(|s: &mut State<T>| s.git.perform(Action::Refresh))
            .build(k)
            .key("git-refresh"),
    )
}

/// The branch and its distance to the upstream (Git), or the working copy change and the
/// bookmarks of its parent (jj).
fn head_label(snapshot: &Snapshot) -> String {
    match snapshot {
        Snapshot::Git { status, .. } => git_head(status),
        Snapshot::Jj { status, .. } => {
            let mut label = status
                .working_copy
                .as_ref()
                .map_or_else(String::new, |wc| format!("@ {}", wc.change_id));
            if let Some(parent) = status.parents.first() {
                label.push_str(&format!(" · @- {} {}", parent.change_id, parent.summary));
            }
            if status.conflicts {
                label.push_str(" · conflicts");
            }
            label
        }
    }
}

fn git_head(status: &GitStatus) -> String {
    let mut label = match (&status.branch, &status.oid) {
        (Some(branch), _) => branch.clone(),
        (None, Some(oid)) => format!("detached at {}", oid.get(..7).unwrap_or(oid)),
        (None, None) => "no commits".into(),
    };
    if let Some(upstream) = &status.upstream {
        label.push_str(&format!(
            " → {upstream} ↑{} ↓{}",
            status.ahead, status.behind
        ));
    }
    label
}

fn section_title(key: &str, title: &str, k: &Kit) -> El {
    text(title)
        .key(key.to_owned())
        .font(k.ty.ui_medium)
        .color(k.c.text_muted)
}

fn git_lists<T: Transport + 'static>(s: &State<T>, status: &GitStatus, k: &Kit) -> Vec<El> {
    let staged: Vec<_> = status
        .staged()
        .map(|(e, c)| (e.path.as_str(), Some(c)))
        .collect();
    let unstaged: Vec<_> = status
        .unstaged()
        .map(|(e, c)| (e.path.as_str(), Some(c)))
        .collect();
    let untracked: Vec<_> = status
        .untracked
        .iter()
        .map(|p| (p.as_str(), None))
        .collect();
    [
        (Area::Staged, staged),
        (Area::Unstaged, unstaged),
        (Area::Untracked, untracked),
    ]
    .into_iter()
    .filter(|(_, files)| !files.is_empty())
    .map(|(area, files)| file_list(s, area, &files, k))
    .collect()
}

fn jj_lists<T: Transport + 'static>(s: &State<T>, status: &JjStatus, k: &Kit) -> Vec<El> {
    let files: Vec<_> = status
        .files
        .iter()
        .map(|f| (f.path.as_str(), Some(f.change)))
        .collect();
    if files.is_empty() {
        return vec![
            text("The working copy has no changes.")
                .key("jj-clean")
                .font(k.ty.ui)
                .color(k.c.text_muted),
        ];
    }
    vec![file_list(s, Area::WorkingCopy, &files, k)]
}

fn file_list<T: Transport + 'static>(
    s: &State<T>,
    area: Area,
    files: &[(&str, Option<Change>)],
    k: &Kit,
) -> El {
    let label = format!("{} ({})", area.title(), files.len());
    let mut list = col()
        .key(format!("git-{}", area.key()))
        .role("list")
        .label(label.as_str())
        .w_full()
        .gap(2.0)
        .child(section_title("title", &label, k));
    let selected = s.git.selected();
    for (path, change) in files {
        let letter = change.map_or('?', Change::letter);
        let owned = (*path).to_owned();
        let open = Button::new(format!("{letter} {path}"))
            .variant(ButtonVariant::Ghost)
            .pressed(selected == Some((area, path)))
            .on_press(move |s: &mut State<T>| s.git.select(area, &owned))
            .build(k)
            .key(format!("git-open-{}-{path}", area.key()))
            .grow(1.0);
        let mut line = row()
            .key(format!("git-file-{}-{path}", area.key()))
            .role("listitem")
            .label(*path)
            .w_full()
            .gap(4.0)
            .center_y()
            .child(open);
        let action = match area {
            Area::Staged => Some(("Unstage", "unstage", None)),
            Area::Unstaged | Area::Untracked => {
                Some(("Stage", "stage", Some(Action::StageFile((*path).into()))))
            }
            Area::WorkingCopy => None,
        };
        if let Some((name, verb, action)) = action {
            let target = (*path).to_owned();
            line = line.child(
                Button::new(name)
                    .variant(ButtonVariant::Outline)
                    .disabled(s.git.busy())
                    .on_press(move |s: &mut State<T>| match &action {
                        Some(action) => s.git.perform(action.clone()),
                        None => s.git.unstage_file(&target),
                    })
                    .build(k)
                    .key(format!("git-{verb}-{}-{path}", area.key())),
            );
        }
        list = list.child(line);
    }
    list
}

/// The hunks of the selected file, with stage or unstage buttons, over its diff.
fn detail<T: Transport + 'static>(s: &State<T>, k: &Kit) -> El {
    let c = &k.c;
    let mut pane = col()
        .key("git-detail")
        .role("region")
        .label("Diff")
        .grow(1.0)
        .h_full()
        .min_h(0.0);
    let Some((area, path)) = s.git.selected() else {
        return pane.center().child(
            text("No changes")
                .key("git-no-selection")
                .font(k.ty.ui)
                .color(c.text_muted),
        );
    };
    let Some(patch) = s.git.selected_patch() else {
        let note = match area {
            Area::Untracked => format!("{path} is untracked: stage it to see its diff."),
            _ => format!("{path} has no text changes."),
        };
        return pane.center().child(
            text(note.as_str())
                .key("git-no-diff")
                .label(note.as_str())
                .font(k.ty.ui)
                .color(c.text_muted),
        );
    };
    let verb = match area {
        Area::Unstaged => Some(("Stage hunk", "stage")),
        Area::Staged => Some(("Unstage hunk", "unstage")),
        Area::Untracked | Area::WorkingCopy => None,
    };
    if let Some((name, verb)) = verb {
        let mut hunks = col()
            .key("git-hunks")
            .role("list")
            .label("Hunks")
            .w_full()
            .px(12.0)
            .py(8.0)
            .gap(4.0);
        for index in 0..patch.hunks.len() {
            let title = patch.hunk_title(index).unwrap_or("@@");
            hunks = hunks.child(
                row()
                    .key(format!("git-hunk-{index}"))
                    .role("listitem")
                    .label(title)
                    .w_full()
                    .gap(8.0)
                    .center_y()
                    .child(
                        text(title)
                            .key("title")
                            .font(k.ty.mono)
                            .color(c.text_muted)
                            .truncate()
                            .grow(1.0),
                    )
                    .child(
                        Button::new(name)
                            .variant(ButtonVariant::Outline)
                            .disabled(s.git.busy() || !patch.exact)
                            .help("A hunk of a file whose diff is not UTF-8 cannot be staged")
                            .on_press(move |s: &mut State<T>| s.git.toggle_hunk(index))
                            .build(k)
                            .key(format!("git-{verb}-hunk-{index}")),
                    ),
            );
        }
        pane = pane.child(hunks);
    }
    pane.child(
        col()
            .key("git-diff-pane")
            .w_full()
            .grow(1.0)
            .min_h(0.0)
            .child(
                DiffView::new(
                    |s: &State<T>| &s.git.diff,
                    |s: &mut State<T>| &mut s.git.diff,
                )
                .key("git-diff")
                .build(s, k),
            ),
    )
}

/// The commit message (Git), or the description and a new change (jj).
fn message_form<T: Transport + 'static>(s: &State<T>, vcs: Vcs, k: &Kit) -> El {
    let (placeholder, submit, key) = match vcs {
        Vcs::Git => ("Commit message", "Commit", "git-commit"),
        Vcs::Jj => (
            "Description of the working copy change",
            "Describe",
            "jj-describe",
        ),
    };
    let area = TextArea::new(&s.git.message)
        .label("Message")
        .placeholder(placeholder)
        .width(None)
        .auto_grow(1, MESSAGE_ROWS_MAX)
        .on_edit(|s: &mut State<T>| &mut s.git.message)
        .on_submit(|s: &mut State<T>, _: &mut Tx| s.git.submit_message())
        .build(k)
        .key("git-message")
        .grow(1.0);
    let mut form = row()
        .key("git-message-form")
        .role("form")
        .label(submit)
        .w_full()
        .px(16.0)
        .py(10.0)
        .gap(8.0)
        .center_y()
        .child(area)
        .child(
            Button::new(submit)
                .variant(ButtonVariant::Contrast)
                .disabled(!s.git.can_submit())
                .on_press(|s: &mut State<T>| s.git.submit_message())
                .build(k)
                .key(key),
        );
    if vcs == Vcs::Jj {
        form = form.child(
            Button::new("New change")
                .variant(ButtonVariant::Outline)
                .disabled(s.git.busy())
                .on_press(|s: &mut State<T>| s.git.perform(Action::NewChange))
                .build(k)
                .key("jj-new"),
        );
    }
    form
}
