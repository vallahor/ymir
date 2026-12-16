//! The sidebar: New session and Open folder, the Sessions and Trash filters, the session rows
//! with their menu (rename, fork, close, Trash), the subagents under their session with a detail
//! card, and the worktrees of the project. Cmd/Ctrl+B hides it (`keys`).

use rune::{El, ScrollSpec, TextEdit, Tx, col, row, text};
use rune_kit::shell::RowStatus;
use rune_kit::{
    Button, ButtonVariant, Dialog, Kit, Menu, MenuItem, Sidebar, SidebarRow, TextInput, Toast,
    ToastRegion,
};
use ymir_wire::roster::{
    Confirm, Filter, Roster, SessionAction, SubagentAction, SubagentInfo, WorktreeEntry,
};
use ymir_wire::{Session, Transport};

use crate::State;

pub const WIDTH: f32 = 260.0;

#[derive(Default)]
pub struct SidebarPane {
    pub hidden: bool,
    pub roster: Roster,
    /// The session whose menu is open.
    pub menu: Option<String>,
    /// The session whose title is being edited, in `title`.
    pub renaming: Option<String>,
    pub title: TextEdit,
    pub folder: TextEdit,
    pub branch: TextEdit,
    /// The subagent run the detail card shows.
    pub subagent: Option<String>,
    /// The destructive action the confirm dialog asks about.
    pub confirm: Option<Confirm>,
}

impl SidebarPane {
    pub fn toggle_menu(&mut self, session: &str) {
        self.menu = match self.menu.as_deref() {
            Some(open) if open == session => None,
            _ => Some(session.to_owned()),
        };
    }

    pub fn start_rename(&mut self, session: &Session) {
        self.menu = None;
        self.renaming = Some(session.id.clone());
        self.title = TextEdit::new(session.title.as_str());
        self.title.focused = true;
    }
}

impl<T: Transport> State<T> {
    /// Runs `action` from the menu of `session`; Close and Move to Trash ask first.
    pub fn session_action(&mut self, action: SessionAction, session: &str) {
        self.sidebar.menu = None;
        match action {
            SessionAction::Rename => {
                if let Some(found) = self.client.sessions().get(session).cloned() {
                    self.sidebar.start_rename(&found);
                }
            }
            SessionAction::Close => self.ask(Confirm::Close(session.to_owned())),
            SessionAction::Trash => self.ask(Confirm::Trash(session.to_owned())),
            SessionAction::Fork | SessionAction::Untrash => {
                self.sidebar
                    .roster
                    .session_action(&mut self.client, action, session, "");
            }
        }
    }

    /// Opens the confirm dialog for `confirm`.
    pub fn ask(&mut self, confirm: Confirm) {
        self.sidebar.menu = None;
        self.sidebar.roster.begin();
        self.sidebar.confirm = Some(confirm);
    }

    /// Runs the action the confirm dialog asks about. The selected session that it ends is
    /// unsubscribed and no longer selected.
    pub fn confirm_yes(&mut self) {
        let Some(confirm) = self.sidebar.confirm.take() else {
            return;
        };
        if confirm.ends_session().is_some() && confirm.ends_session() == self.client.selected() {
            self.client.deselect();
            self.composer = TextEdit::new("");
        }
        self.sidebar.roster.confirmed(&mut self.client, &confirm);
    }

    /// Sends the title being edited as the new title of its session.
    pub fn commit_rename(&mut self) {
        let Some(session) = self.sidebar.renaming.take() else {
            return;
        };
        let title = self.sidebar.title.text.trim().to_owned();
        if title.is_empty() {
            return;
        }
        self.sidebar.roster.session_action(
            &mut self.client,
            SessionAction::Rename,
            &session,
            &title,
        );
    }

    pub fn open_folder(&mut self) {
        let path = self.sidebar.folder.text.clone();
        self.sidebar.roster.open_folder(&mut self.client, &path);
    }

    /// Runs `action` on the subagent `run`; Cancel and Discard ask first.
    pub fn subagent_action(&mut self, action: SubagentAction, run: &str) {
        match action {
            SubagentAction::Cancel => self.ask(Confirm::CancelSubagent(run.to_owned())),
            SubagentAction::Discard => self.ask(Confirm::DiscardSubagent(run.to_owned())),
            SubagentAction::Pause | SubagentAction::Resume => {
                self.sidebar
                    .roster
                    .subagent_action(&mut self.client, action, run);
            }
        }
    }

    pub fn create_worktree(&mut self) {
        let branch = self.sidebar.branch.text.clone();
        self.sidebar
            .roster
            .create_worktree(&mut self.client, &branch);
        self.sidebar.branch = TextEdit::new("");
    }

    /// Takes the roster's replies and events; returns whether the sidebar changed.
    pub fn pump_sidebar(&mut self) -> bool {
        let (changed, opened) = self.sidebar.roster.pump(&mut self.client);
        self.sidebar.roster.load_worktrees(&mut self.client);
        if let Some(session) = opened {
            self.select_session(&session);
        }
        changed
    }
}

/// A part of a key made from a wire id that may hold `/` (a key path separator): `%` and `/` are
/// escaped, so two ids never give the same part.
fn key_part(id: &str) -> String {
    id.replace('%', "%25").replace('/', "%2F")
}

/// The confirm dialog of a destructive action and the Undo toast of a trash.
pub fn overlays<T: Transport + 'static>(s: &State<T>, k: &Kit, overlays: &mut Vec<El>) {
    if let Some(confirm) = &s.sidebar.confirm {
        let actions = row()
            .key("confirm-actions")
            .gap(8.0)
            .child(
                Button::new("Cancel")
                    .variant(ButtonVariant::Outline)
                    .on_press(|s: &mut State<T>| s.sidebar.confirm = None)
                    .build(k)
                    .key("confirm-no"),
            )
            .child(
                Button::new(confirm.yes_label())
                    .variant(ButtonVariant::Danger)
                    .on_press(|s: &mut State<T>| s.confirm_yes())
                    .build(k)
                    .key("confirm-yes"),
            );
        Dialog::alert("confirm", confirm.title())
            .open(true)
            .width(420.0)
            .fit()
            .on_close(|s: &mut State<T>| s.sidebar.confirm = None)
            .footer(actions)
            .build(k, overlays);
    }
    if let Some(session) = s.sidebar.roster.undo() {
        let session = session.to_owned();
        let undo = Button::new("Undo")
            .variant(ButtonVariant::Outline)
            .on_press(move |s: &mut State<T>| {
                s.sidebar
                    .roster
                    .session_action(&mut s.client, SessionAction::Untrash, &session, "")
            })
            .build(k)
            .key("undo-trash");
        let toast = Toast::new("trash-toast", "Moved to Trash")
            .on_close(|s: &mut State<T>| s.sidebar.roster.dismiss_undo())
            .child(undo)
            .build(k);
        overlays.push(ToastRegion::new().toast(toast).build(k));
    }
}

pub fn pane<T: Transport + 'static>(s: &State<T>, k: &Kit, overlays: &mut Vec<El>) -> El {
    let mut pane = col()
        .key("sidebar-pane")
        .role("navigation")
        .label("Sessions")
        .w(WIDTH)
        .h_full()
        .gap(8.0)
        .py(8.0)
        .fill(k.c.bg_deep)
        .child(actions(s, k))
        .child(filters(s, k));
    let list = match s.sidebar.roster.filter {
        Filter::Sessions => session_list(s, k, overlays),
        Filter::Trash => trash_list(s, k),
    };
    pane = pane.child(
        col()
            .key("session-scroll")
            .w_full()
            .grow(1.0)
            .min_h(0.0)
            .scroll(ScrollSpec {
                stick_bottom: false,
            })
            .child(list),
    );
    if let Some(card) = subagent_card(s, k) {
        pane = pane.child(card);
    }
    pane.child(worktrees(s, k))
}

fn button<T: Transport + 'static>(
    label: &str,
    key: String,
    k: &Kit,
    press: impl Fn(&mut State<T>) + 'static,
) -> El {
    Button::new(label)
        .variant(ButtonVariant::Outline)
        .on_press(press)
        .build(k)
        .key(key)
}

fn actions<T: Transport + 'static>(s: &State<T>, k: &Kit) -> El {
    let folder = TextInput::new(&s.sidebar.folder)
        .label("Folder path")
        .placeholder("Folder path")
        .width(None)
        .on_edit(|s: &mut State<T>| &mut s.sidebar.folder)
        .on_submit(|s: &mut State<T>, _: &mut Tx| s.open_folder())
        .build(k)
        .key("folder-path")
        .grow(1.0);
    col()
        .key("sidebar-actions")
        .w_full()
        .px(8.0)
        .gap(6.0)
        .child(button(
            "New session",
            "new-session".into(),
            k,
            |s: &mut State<T>| s.sidebar.roster.create(&mut s.client),
        ))
        .child(
            row()
                .key("open-folder-row")
                .w_full()
                .gap(6.0)
                .child(folder)
                .child(button(
                    "Open",
                    "open-folder".into(),
                    k,
                    |s: &mut State<T>| s.open_folder(),
                )),
        )
}

fn filters<T: Transport + 'static>(s: &State<T>, k: &Kit) -> El {
    let mut bar = row()
        .key("session-filters")
        .role("tablist")
        .label("Session filter")
        .px(8.0)
        .gap(6.0);
    for filter in Filter::ALL {
        let label = match filter {
            Filter::Sessions => filter.label().to_owned(),
            Filter::Trash => format!("{} ({})", filter.label(), s.sidebar.roster.trash().len()),
        };
        bar = bar.child(
            Button::new(label)
                .variant(ButtonVariant::Ghost)
                .pressed(s.sidebar.roster.filter == filter)
                .on_press(move |s: &mut State<T>| s.sidebar.roster.filter = filter)
                .build(k)
                .key(format!("filter-{}", filter.id())),
        );
    }
    bar
}

fn title(session: &Session) -> &str {
    if session.title.is_empty() {
        session.id.as_str()
    } else {
        session.title.as_str()
    }
}

fn session_list<T: Transport + 'static>(s: &State<T>, k: &Kit, overlays: &mut Vec<El>) -> El {
    let selected = s.client.selected();
    let mut list = Sidebar::new().label("Sessions");
    for session in s.client.sessions().list() {
        let busy = s.client.sessions().busy(&session.id);
        let row = if s.sidebar.renaming.as_deref() == Some(session.id.as_str()) {
            rename_row(s, session, k)
        } else {
            session_row(
                s,
                session,
                selected == Some(session.id.as_str()),
                busy,
                k,
                overlays,
            )
        };
        list = list.child(row);
        for run in s.sidebar.roster.subagents(&session.id) {
            list = list.child(subagent_row(s, run, k));
        }
    }
    list.build(k)
}

fn session_row<T: Transport + 'static>(
    s: &State<T>,
    session: &Session,
    selected: bool,
    busy: bool,
    k: &Kit,
    overlays: &mut Vec<El>,
) -> El {
    let id = session.id.clone();
    let mut r = SidebarRow::new(title(session))
        .detail(session.status.as_str())
        .selected(selected)
        .on_select(move |s: &mut State<T>, _: &mut Tx| s.select_session(&id));
    if busy {
        r = r.status(RowStatus::Busy);
    }
    let menu = session_menu(s, session, k, overlays);
    row()
        .key(format!("session-line-{}", session.id))
        .w_full()
        .child(r.build(k).key(format!("session-{}", session.id)).grow(1.0))
        .child(menu)
}

fn session_menu<T: Transport + 'static>(
    s: &State<T>,
    session: &Session,
    k: &Kit,
    overlays: &mut Vec<El>,
) -> El {
    let id = session.id.clone();
    let trigger = Button::new("⋯")
        .variant(ButtonVariant::Ghost)
        .help("Session actions")
        .build(k);
    let mut menu = Menu::new(format!("session-menu-{}", session.id))
        .label("Session actions")
        .trigger(trigger)
        .open(s.sidebar.menu.as_deref() == Some(session.id.as_str()))
        .on_toggle(move |s: &mut State<T>| s.sidebar.toggle_menu(&id))
        .on_close(|s: &mut State<T>| s.sidebar.menu = None);
    for action in SessionAction::LISTED {
        let id = session.id.clone();
        menu = menu.item(
            MenuItem::new(action.label())
                .key(format!("session-{}", action.id()))
                .danger(action == SessionAction::Trash)
                .on_select(move |s: &mut State<T>| s.session_action(action, &id)),
        );
    }
    menu.build(k, overlays)
}

fn rename_row<T: Transport + 'static>(s: &State<T>, session: &Session, k: &Kit) -> El {
    let input = TextInput::new(&s.sidebar.title)
        .label("Session title")
        .placeholder("Session title")
        .width(None)
        .on_edit(|s: &mut State<T>| &mut s.sidebar.title)
        .on_submit(|s: &mut State<T>, _: &mut Tx| s.commit_rename())
        .build(k)
        .key("rename-title")
        .grow(1.0);
    row()
        .key(format!("session-line-{}", session.id))
        .w_full()
        .px(8.0)
        .gap(6.0)
        .child(input)
        .child(button(
            "Save",
            "rename-save".into(),
            k,
            |s: &mut State<T>| s.commit_rename(),
        ))
        .child(button(
            "Cancel",
            "rename-cancel".into(),
            k,
            |s: &mut State<T>| s.sidebar.renaming = None,
        ))
}

fn subagent_row<T: Transport + 'static>(s: &State<T>, run: &SubagentInfo, k: &Kit) -> El {
    let id = run.session.clone();
    let state = if run.paused {
        "paused"
    } else {
        run.state.as_str()
    };
    let mut r = SidebarRow::new(run.title())
        .depth(1)
        .detail(state)
        .selected(s.sidebar.subagent.as_deref() == Some(run.session.as_str()))
        .on_select(move |s: &mut State<T>, _: &mut Tx| s.sidebar.subagent = Some(id.clone()));
    if !run.ended() && !run.paused {
        r = r.status(RowStatus::Busy);
    }
    r.build(k).key(format!("subagent-{}", run.session))
}

fn subagent_card<T: Transport + 'static>(s: &State<T>, k: &Kit) -> Option<El> {
    let run = s.sidebar.roster.subagent(s.sidebar.subagent.as_deref()?)?;
    let c = &k.c;
    let line = |key: &str, label: &str, value: &str| {
        text(format!("{label}: {value}"))
            .key(key.to_owned())
            .font(k.ty.ui)
            .color(c.text_muted)
            .truncate()
    };
    let mut card = col()
        .key("subagent-card")
        .role("group")
        .label(format!("Subagent {}", run.title()))
        .mx(8.0)
        .px(8.0)
        .py(8.0)
        .gap(4.0)
        .radius(k.radius.lg)
        .fill(c.bg_base)
        .child(
            text(run.title())
                .key("subagent-card-title")
                .font(k.ty.ui_medium)
                .color(c.text_base)
                .truncate(),
        )
        .child(line(
            "subagent-card-state",
            "State",
            if run.paused { "paused" } else { &run.state },
        ));
    let details = [
        ("subagent-card-task", "Task", &run.task),
        ("subagent-card-agent", "Agent", &run.agent),
        ("subagent-card-model", "Model", &run.model),
        ("subagent-card-activity", "Activity", &run.activity),
        ("subagent-card-worktree", "Worktree", &run.worktree),
        ("subagent-card-error", "Error", &run.error),
    ];
    for (key, label, value) in details {
        if !value.is_empty() {
            card = card.child(line(key, label, value));
        }
    }
    let mut buttons = row().key("subagent-actions").gap(6.0);
    for action in SubagentAction::ALL.into_iter().filter(|a| a.offered(run)) {
        let id = run.session.clone();
        buttons = buttons.child(button(
            action.label(),
            format!("subagent-{}", action.id()),
            k,
            move |s: &mut State<T>| s.subagent_action(action, &id),
        ));
    }
    buttons = buttons.child(button(
        "Close",
        "subagent-card-close".into(),
        k,
        |s: &mut State<T>| s.sidebar.subagent = None,
    ));
    Some(card.child(buttons))
}

fn trash_list<T: Transport + 'static>(s: &State<T>, k: &Kit) -> El {
    let mut list = Sidebar::new().label("Trash");
    let trash = s.sidebar.roster.trash();
    if trash.is_empty() {
        list = list.child(
            text("The Trash is empty")
                .key("trash-empty")
                .font(k.ty.ui)
                .color(k.c.text_muted)
                .px(8.0),
        );
    }
    for session in trash {
        let id = session.id.clone();
        list = list.child(
            row()
                .key(format!("trash-line-{}", session.id))
                .w_full()
                .child(
                    SidebarRow::new(title(session))
                        .build(k)
                        .key(format!("trash-{}", session.id))
                        .grow(1.0),
                )
                .child(button(
                    "Restore",
                    format!("untrash-{}", session.id),
                    k,
                    move |s: &mut State<T>| {
                        s.sidebar.roster.session_action(
                            &mut s.client,
                            SessionAction::Untrash,
                            &id,
                            "",
                        )
                    },
                )),
        );
    }
    list.build(k)
}

fn worktrees<T: Transport + 'static>(s: &State<T>, k: &Kit) -> El {
    let c = &k.c;
    let branch = TextInput::new(&s.sidebar.branch)
        .label("New worktree branch")
        .placeholder("Branch")
        .width(None)
        .on_edit(|s: &mut State<T>| &mut s.sidebar.branch)
        .on_submit(|s: &mut State<T>, _: &mut Tx| s.create_worktree())
        .build(k)
        .key("worktree-branch")
        .grow(1.0);
    let mut section = col()
        .key("worktrees")
        .role("group")
        .label("Worktrees")
        .w_full()
        .px(8.0)
        .gap(4.0)
        .child(
            text("Worktrees")
                .key("worktrees-title")
                .font(k.ty.ui_medium)
                .color(c.text_base),
        );
    for entry in s.sidebar.roster.worktrees() {
        section = section.child(worktree_row::<T>(entry, k));
    }
    section.child(
        row()
            .key("worktree-new")
            .w_full()
            .gap(6.0)
            .child(branch)
            .child(button(
                "Create",
                "worktree-create".into(),
                k,
                |s: &mut State<T>| s.create_worktree(),
            )),
    )
}

fn worktree_row<T: Transport + 'static>(entry: &WorktreeEntry, k: &Kit) -> El {
    let part = key_part(&entry.path);
    let mut label = if entry.branch.is_empty() {
        entry.path.clone()
    } else {
        entry.branch.clone()
    };
    if entry.dirty {
        label.push_str(" •");
    }
    let mut line = row()
        .key(format!("worktree-{part}"))
        .role("group")
        .label(label.as_str())
        .w_full()
        .gap(6.0)
        .child(
            text(label.as_str())
                .key("label")
                .font(k.ty.ui)
                .color(k.c.text_base)
                .truncate()
                .grow(1.0),
        );
    if !entry.is_main {
        // A detached worktree has no branch to merge.
        if !entry.detached && !entry.branch.is_empty() {
            let merged = Confirm::MergeWorktree {
                path: entry.path.clone(),
                branch: entry.branch.clone(),
            };
            line = line.child(button(
                "Merge",
                format!("worktree-merge-{part}"),
                k,
                move |s: &mut State<T>| s.ask(merged.clone()),
            ));
        }
        let removed = Confirm::RemoveWorktree(entry.path.clone());
        line = line.child(button(
            "Remove",
            format!("worktree-remove-{part}"),
            k,
            move |s: &mut State<T>| s.ask(removed.clone()),
        ));
    }
    line
}
