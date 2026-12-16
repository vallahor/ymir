//! The Ymir desktop GUI on Rune: the session list, the timeline of the selected session and the
//! composer, over a `Client` of the wire. The state is generic over the transport: the binary
//! talks to the host's socket, the scenes fill the client with fixtures, the tests use `FakeHost`.

#![forbid(unsafe_code)]

pub mod cards;
pub mod fixture;
pub mod theme;

use std::marker::PhantomData;

use rune::{App, AppSpec, Cx, El, ScrollSpec, TextEdit, Tx, Waker, col, el, hairline, row, text};
use rune_kit::shell::RowStatus;
use rune_kit::{Button, ButtonVariant, Kit, Markdown, Sidebar, SidebarRow, TextArea, Toolbar};
use ymir_wire::fixtures::{event, item};
use ymir_wire::socket::STATE_ENV;
use ymir_wire::{
    Client, ConnectionState, EventType, ItemKind, ItemStatus, Row, Session, SocketTransport,
    Transport, default_socket_path,
};

pub const TITLE: &str = "Ymir";
pub const SIZE: (f32, f32) = (1100.0, 720.0);
const SIDEBAR_WIDTH: f32 = 260.0;
const COMPOSER_ROWS_MAX: usize = 8;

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

pub struct State<T: Transport> {
    pub appearance: Appearance,
    /// The client holds the selected session's id (`Client::selected`).
    pub client: Client<T>,
    pub composer: TextEdit,
    /// A scene: no host, the client holds fixtures, and a sent message shows at once.
    pub offline: bool,
    pub cards: cards::CardState,
}

impl<T: Transport> State<T> {
    pub fn new(client: Client<T>) -> State<T> {
        State {
            appearance: Appearance::default(),
            client,
            composer: TextEdit::new(""),
            offline: false,
            cards: cards::CardState::default(),
        }
    }

    /// The kit the view draws with when the system is dark or not.
    pub fn kit(&self, system_dark: bool) -> &'static Kit {
        theme::kit(self.appearance.dark(system_dark))
    }

    pub fn selected_session(&self) -> Option<&Session> {
        self.client
            .selected()
            .and_then(|id| self.client.sessions().get(id))
    }

    pub fn running(&self) -> bool {
        self.client.timeline().is_some_and(|t| t.running())
    }

    /// The error the toolbar shows: the last send or reply that failed.
    pub fn notice(&self) -> Option<&str> {
        if self.offline {
            return None;
        }
        self.client.error()
    }

    /// Takes what the transport has; never blocks. The composer is emptied once the host accepts
    /// its turn.
    pub fn pump(&mut self) -> bool {
        let mut changed = self.client.pump();
        if self.client.take_turn_accepted() {
            self.composer.clear();
            changed = true;
        }
        changed
    }

    /// Sends the composer's text as `turn/start`. The composer keeps the text until the host
    /// accepts the turn (`pump`); a failure shows in the notice.
    pub fn submit(&mut self) {
        let prompt = self.composer.text.trim().to_owned();
        if prompt.is_empty() || self.running() || self.client.turn_starting() {
            return;
        }
        if self.offline {
            self.echo(&prompt);
            self.composer.clear();
            return;
        }
        // A failed send is kept in `Client::error`.
        let _sent = self.client.start_turn(&prompt);
    }

    /// Sends `turn/interrupt` for the running turn.
    pub fn stop(&mut self) {
        if self.offline {
            return;
        }
        // A failed send is kept in `Client::error`.
        let _sent = self.client.interrupt();
    }

    /// A scene has no host to echo the prompt: the timeline adds it as the host would.
    fn echo(&mut self, prompt: &str) {
        let Some(timeline) = self.client.timeline_mut() else {
            return;
        };
        let id = format!("local-{}", timeline.rows().len());
        let message = item(
            &id,
            "local",
            ItemKind::UserMessage,
            ItemStatus::Completed,
            prompt,
        );
        let session = timeline.session().to_owned();
        let data = serde_json::to_value(message).unwrap_or_default();
        timeline.apply(&event(None, &session, EventType::ItemStarted, data));
    }

    fn status(&self) -> String {
        if self.offline {
            return "Scene".into();
        }
        match self.client.state() {
            ConnectionState::Connecting => "Connecting…".into(),
            ConnectionState::Connected { .. } => "Connected".into(),
            ConnectionState::Disconnected { reason } => format!("Disconnected: {reason}"),
        }
    }
}

pub fn view<T: Transport + 'static>(s: &State<T>, cx: &mut Cx<State<T>>) -> El {
    let k = s.kit(cx.system_dark());
    let c = &k.c;
    let status = s.status();
    let connection = text(status.as_str())
        .key("connection")
        .role("status")
        .label(status.as_str())
        .font(k.ty.ui)
        .color(c.text_muted)
        .truncate();
    let mut toolbar = Toolbar::new().title(TITLE);
    if let Some(notice) = s.notice() {
        toolbar = toolbar.trailing(
            text(notice)
                .key("notice")
                .role("alert")
                .label(notice)
                .font(k.ty.ui)
                .color(c.danger.fg)
                .truncate(),
        );
    }
    let toolbar = toolbar.trailing(connection).build(k).key("toolbar");
    let body = row()
        .key("body")
        .w_full()
        .grow(1.0)
        .min_h(0.0)
        .child(
            col()
                .key("sidebar-pane")
                .role("navigation")
                .label("Sessions")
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
        .child(toolbar)
        .child(hairline(c.border_base).key("toolbar-rule").w_full())
        .child(body)
}

fn session_list<T: Transport + 'static>(s: &State<T>, k: &Kit) -> El {
    let selected = s.client.selected();
    let mut list = Sidebar::new().label("Sessions");
    for session in s.client.sessions().list() {
        let busy = s.client.sessions().busy(&session.id);
        list = list.child(session_row::<T>(
            session,
            selected == Some(session.id.as_str()),
            busy,
            k,
        ));
    }
    list.build(k)
}

fn session_row<T: Transport + 'static>(
    session: &Session,
    selected: bool,
    busy: bool,
    k: &Kit,
) -> El {
    let title = if session.title.is_empty() {
        session.id.as_str()
    } else {
        session.title.as_str()
    };
    let id = session.id.clone();
    let mut r = SidebarRow::new(title)
        .detail(session.status.as_str())
        .selected(selected)
        .on_select(move |s: &mut State<T>, _: &mut Tx| s.client.select(&id));
    if busy {
        r = r.status(RowStatus::Busy);
    }
    r.build(k).key(format!("session-{}", session.id))
}

fn main_pane<T: Transport + 'static>(s: &State<T>, k: &Kit) -> El {
    let c = &k.c;
    let pane = col().key("main").grow(1.0).h_full().min_h(0.0);
    let Some(timeline) = s.client.timeline() else {
        let hint = if s.client.sessions().list().is_empty() {
            "No sessions"
        } else {
            "Select a session"
        };
        return pane
            .center()
            .child(text(hint).key("empty").font(k.ty.ui).color(c.text_muted));
    };
    let title = s
        .selected_session()
        .map_or(timeline.session(), |session| session.title.as_str());
    let header = row()
        .key("session-header")
        .w_full()
        .px(24.0)
        .py(12.0)
        .child(
            text(title)
                .key("session-title")
                .font(k.ty.ui_medium)
                .color(c.text_base)
                .truncate(),
        );
    let mut rows = col()
        .key("timeline")
        .role("log")
        .label("Timeline")
        .w_full()
        .grow(1.0)
        .min_h(0.0)
        .px(24.0)
        .py(12.0)
        .gap(12.0)
        .scroll(ScrollSpec { stick_bottom: true });
    for item in timeline.rows() {
        rows = rows.child(timeline_row(s, item, k));
    }
    pane.child(header)
        .child(hairline(c.border_base).key("header-rule").w_full())
        .child(rows)
        .children(cards::side_note(s, k))
        .child(composer(s, k))
}

fn timeline_row<T: Transport + 'static>(s: &State<T>, item: &Row, k: &Kit) -> El {
    if let Some(card) = cards::card(s, item, k) {
        return card;
    }
    let c = &k.c;
    let key = format!("item-{}", item.id);
    match item.kind {
        ItemKind::UserMessage => row().key(key).role("article").label("You").w_full().child(
            col()
                .key("bubble")
                .px(12.0)
                .py(8.0)
                .radius(k.radius.lg)
                .fill(c.bg_deep)
                .child(
                    text(item.text.as_str())
                        .key("text")
                        .font(k.ty.ui)
                        .color(c.text_base),
                ),
        ),
        ItemKind::AgentMessage => col()
            .key(key)
            .role("article")
            .label("Agent")
            .w_full()
            .child(
                Markdown::new(item.text.as_str())
                    .streaming(item.status == ItemStatus::Running)
                    .build(k)
                    .key("markdown"),
            ),
        kind => {
            let summary = match kind {
                ItemKind::ToolCall if !item.tool.is_empty() => format!("▸ {}", item.tool),
                ItemKind::Reasoning => "▸ Thinking".to_owned(),
                other => format!("▸ {}", other.as_str()),
            };
            row()
                .key(key)
                .role("group")
                .label(summary.trim_start_matches("▸ "))
                .child(
                    text(summary)
                        .key("summary")
                        .font(k.ty.mono)
                        .color(c.text_muted),
                )
        }
    }
}

fn composer<T: Transport + 'static>(s: &State<T>, k: &Kit) -> El {
    let action = if s.running() {
        Button::new("Stop")
            .variant(ButtonVariant::Danger)
            .on_press(|s: &mut State<T>| s.stop())
            .build(k)
            .key("stop")
    } else {
        Button::new("Send")
            .variant(ButtonVariant::Contrast)
            .disabled(s.composer.text.trim().is_empty() || s.client.turn_starting())
            .on_press(|s: &mut State<T>| s.submit())
            .build(k)
            .key("send")
    };
    col()
        .key("composer-dock")
        .role("form")
        .label("Composer")
        .w_full()
        .px(24.0)
        .pb(16.0)
        .child(
            row()
                .key("composer-row")
                .w_full()
                .gap(8.0)
                .center_y()
                .child(
                    TextArea::new(&s.composer)
                        .label("Message")
                        .placeholder("Ask anything…")
                        .width(None)
                        .auto_grow(1, COMPOSER_ROWS_MAX)
                        .on_edit(|s: &mut State<T>| &mut s.composer)
                        .on_submit(|s: &mut State<T>, _: &mut Tx| s.submit())
                        .build(k)
                        .key("composer")
                        .grow(1.0),
                )
                .child(action),
        )
}

fn setup<T: Transport>(s: &mut State<T>, waker: Waker) {
    if !s.offline {
        s.client.start(waker);
    }
}

/// Takes what the I/O thread queued; never blocks. A scene has no host to take from.
fn poll<T: Transport>(s: &mut State<T>, _: f64, _: &mut Tx) -> bool {
    !s.offline && s.pump()
}

/// The scenes: the client holds fixtures and no host is started.
pub fn scene_sessions<T: Transport>(s: &mut State<T>) {
    s.offline = true;
    s.client
        .sessions_mut()
        .set(ymir_wire::types::ProjectSessionsResult {
            sessions: fixture::sessions(),
        });
}

/// The sessions in the light kit.
pub fn scene_light<T: Transport>(s: &mut State<T>) {
    scene_sessions(s);
    s.appearance = Appearance::Light;
}

/// `s1` selected, with a turn that has ended.
pub fn scene_timeline<T: Transport>(s: &mut State<T>) {
    scene_sessions(s);
    s.client.select(fixture::SESSION);
    if let Some(timeline) = s.client.timeline_mut() {
        timeline.load(fixture::finished_turn());
    }
}

/// `s1` selected, with a turn mid-answer: the composer offers Stop.
pub fn scene_streaming<T: Transport>(s: &mut State<T>) {
    scene_sessions(s);
    s.client.select(fixture::SESSION);
    if let Some(timeline) = s.client.timeline_mut() {
        timeline.load(fixture::running_turn());
    }
}

fn scene_empty<T: Transport>(s: &mut State<T>) {
    s.offline = true;
}

/// A scene of the state of one transport.
type Scene<T> = (&'static str, fn(&mut State<T>));

/// The scene list of one transport.
struct Scenes<T>(PhantomData<T>);

impl<T: Transport + 'static> Scenes<T> {
    const LIST: &'static [Scene<T>] = &[
        ("empty", scene_empty::<T>),
        ("sessions", scene_sessions::<T>),
        ("light", scene_light::<T>),
        ("timeline", scene_timeline::<T>),
        ("streaming", scene_streaming::<T>),
        ("tools", cards::scenes::tools::<T>),
        ("approval", cards::scenes::approval::<T>),
        ("ask", cards::scenes::ask::<T>),
        ("plan", cards::scenes::plan::<T>),
    ];
}

pub fn spec<T: Transport + 'static>(init: fn() -> State<T>) -> AppSpec<State<T>> {
    AppSpec {
        scenes: Scenes::<T>::LIST,
        setup: Some(setup::<T>),
        poll: Some(poll::<T>),
        ..AppSpec::new(TITLE, SIZE, init, view::<T>)
    }
}

pub fn app_with<T: Transport + 'static>(init: fn() -> State<T>) -> App<State<T>> {
    App::new(spec(init)).strict_keys(true)
}

/// The state of the binary: a client of the host socket of the state folder, for the project of
/// the working folder.
fn connect() -> State<SocketTransport> {
    let transport = match default_socket_path(rune::env::var) {
        Some(path) => SocketTransport::new(path),
        None => {
            let home = if cfg!(windows) {
                "LOCALAPPDATA"
            } else {
                "HOME"
            };
            SocketTransport::unavailable(format!(
                "no state folder for the host socket: set {STATE_ENV} or {home}"
            ))
        }
    };
    let root = std::env::current_dir()
        .ok()
        .map(|folder| folder.display().to_string());
    State::new(Client::new(transport, root))
}

pub fn app() -> App<State<SocketTransport>> {
    app_with(connect)
}
