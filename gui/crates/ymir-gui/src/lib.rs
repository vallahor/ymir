//! The Ymir desktop GUI on Rune. Phase 0: the window, the theme and the session list as a
//! view of plain state; the scenes fill the state for snapshots and tests.

#![forbid(unsafe_code)]

pub mod theme;

use rune::{App, AppSpec, Cx, El, Tx, col, el, hairline, row, text};
use rune_kit::shell::RowStatus;
use rune_kit::{Kit, Sidebar, SidebarRow, Toolbar};
use ymir_wire::{Session, SessionStatus};

pub const TITLE: &str = "Ymir";
pub const SIZE: (f32, f32) = (1100.0, 720.0);
const SIDEBAR_WIDTH: f32 = 260.0;

/// Which kit the window draws with.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Appearance {
    /// Follow the system's light or dark setting.
    #[default]
    System,
    Light,
    Dark,
}

impl Appearance {
    pub fn dark(self, system_dark: bool) -> bool {
        match self {
            Appearance::System => system_dark,
            Appearance::Light => false,
            Appearance::Dark => true,
        }
    }
}

#[derive(Debug, Default)]
pub struct State {
    pub appearance: Appearance,
    pub sessions: Vec<Session>,
    /// An index into `sessions`.
    pub selected: Option<usize>,
}

impl State {
    pub fn selected_session(&self) -> Option<&Session> {
        self.selected.and_then(|index| self.sessions.get(index))
    }
}

pub fn view(s: &State, cx: &mut Cx<State>) -> El {
    let k = theme::kit(s.appearance.dark(cx.system_dark()));
    let c = &k.c;
    let body = row()
        .key("body")
        .w_full()
        .grow(1.0)
        .min_h(0.0)
        .child(
            col()
                .key("sidebar-pane")
                .w(SIDEBAR_WIDTH)
                .h_full()
                .fill(c.bg_deep)
                .child(session_list(s, k)),
        )
        .child(el().key("sidebar-rule").w(1.0).h_full().fill(c.border_base))
        .child(main_pane(s, k));
    col()
        .key("root")
        .w_full()
        .h_full()
        .fill(c.bg_base)
        .child(Toolbar::new().title(TITLE).build(k).key("toolbar"))
        .child(hairline(c.border_base).key("toolbar-rule").w_full())
        .child(body)
}

fn session_list(s: &State, k: &Kit) -> El {
    let rows = s
        .sessions
        .iter()
        .enumerate()
        .map(|(index, session)| session_row(session, index, s.selected == Some(index), k));
    let mut list = Sidebar::new().label("Sessions");
    for r in rows {
        list = list.child(r);
    }
    list.build(k)
}

fn session_row(session: &Session, index: usize, selected: bool, k: &Kit) -> El {
    let title = if session.title.is_empty() {
        session.id.as_str()
    } else {
        session.title.as_str()
    };
    let mut r = SidebarRow::new(title)
        .detail(session.status.as_str())
        .selected(selected)
        .on_select(move |s: &mut State, _: &mut Tx| s.selected = Some(index));
    if session.status == SessionStatus::Running {
        r = r.status(RowStatus::Busy);
    }
    r.build(k).key(format!("session-{}", session.id))
}

fn main_pane(s: &State, k: &Kit) -> El {
    let c = &k.c;
    let pane = col()
        .key("main")
        .grow(1.0)
        .h_full()
        .min_h(0.0)
        .px(24.0)
        .py(24.0)
        .gap(8.0);
    match s.selected_session() {
        Some(session) => pane
            .child(
                text(session.title.as_str())
                    .key("session-title")
                    .font(k.ty.ui_medium)
                    .color(c.text_base)
                    .truncate(),
            )
            .child(
                text(session.id.as_str())
                    .key("session-id")
                    .font(k.ty.mono)
                    .color(c.text_muted),
            ),
        None => {
            let hint = if s.sessions.is_empty() {
                "No sessions"
            } else {
                "Select a session"
            };
            pane.center()
                .child(text(hint).key("empty").font(k.ty.ui).color(c.text_muted))
        }
    }
}

fn sample_session(id: &str, title: &str, status: SessionStatus) -> Session {
    Session {
        id: id.into(),
        project: "ymir".into(),
        title: title.into(),
        created_at: String::new(),
        status,
        settings_rev: 0,
        last_seq: 0,
        held: false,
        held_outside: false,
    }
}

/// The scene `sessions`: three sessions, the second selected.
pub fn scene_sessions(s: &mut State) {
    s.sessions = vec![
        sample_session("s1", "Port the GUI to Rune", SessionStatus::Running),
        sample_session("s2", "Fix the wire framing", SessionStatus::Idle),
        sample_session("s3", "Review the theme", SessionStatus::Interrupted),
    ];
    s.selected = Some(1);
}

/// The scene `light`: the sessions in the light kit.
pub fn scene_light(s: &mut State) {
    scene_sessions(s);
    s.appearance = Appearance::Light;
}

fn scene_empty(_: &mut State) {}

pub fn spec() -> AppSpec<State> {
    AppSpec {
        scenes: &[
            ("empty", scene_empty),
            ("sessions", scene_sessions),
            ("light", scene_light),
        ],
        ..AppSpec::new(TITLE, SIZE, State::default, view)
    }
}

pub fn app() -> App<State> {
    App::new(spec()).strict_keys(true)
}
