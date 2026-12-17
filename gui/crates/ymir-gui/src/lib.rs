//! The Ymir desktop GUI on Rune: the session list, the timeline of the selected session and the
//! composer, over a `Client` of the wire. The state is generic over the transport: the binary
//! talks to the host's socket, the scenes fill the client with fixtures, the tests use `FakeHost`.

#![forbid(unsafe_code)]

pub mod admin;
pub mod cards;
pub mod composer;
mod confirm;
pub mod fixture;
pub mod git;
pub mod keys;
pub mod pages;
pub mod sidebar;
pub mod theme;
pub mod timeline_find;

pub mod scenes;

use std::marker::PhantomData;
use std::path::Path;

use rune::{App, AppSpec, Cx, El, ScrollSpec, TextEdit, Tx, Waker, col, el, hairline, row, text};
use rune_kit::{Kit, Markdown, Toolbar};
use ymir_wire::{
    Client, ConnectionState, ItemKind, ItemStatus, Row, Session, SocketTransport, Transport,
    host_transport,
};

pub const TITLE: &str = "Ymir";
pub const SIZE: (f32, f32) = (1100.0, 720.0);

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
    pub dock: composer::Dock,
    /// A scene: no host, the client holds fixtures, and a sent message shows at once.
    pub offline: bool,
    pub cards: cards::CardState,
    pub pages: pages::Pages,
    /// The Git and jj panel; open, it takes the place of the timeline.
    pub git: git::GitPanel,
    pub sidebar: sidebar::SidebarPane,
    pub find: timeline_find::TimelineFind,
}

impl<T: Transport> State<T> {
    pub fn new(client: Client<T>) -> State<T> {
        let root = client.root().unwrap_or(".").to_owned();
        State {
            appearance: Appearance::default(),
            client,
            composer: TextEdit::new(""),
            dock: composer::Dock::default(),
            offline: false,
            cards: cards::CardState::default(),
            pages: pages::Pages::default(),
            git: git::GitPanel::process(root),
            sidebar: sidebar::SidebarPane::default(),
            find: timeline_find::TimelineFind::default(),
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

    /// The error the toolbar shows: the last queue refusal, or the last send or reply that failed.
    pub fn notice(&self) -> Option<&str> {
        if self.offline {
            return None;
        }
        self.dock
            .notice
            .as_deref()
            .or(self.client.error())
            .or(self.sidebar.roster.notice())
    }

    /// Takes what the transport has; never blocks. The composer follows the host's replies: it
    /// empties once a sent text is accepted, and takes back a text to edit or restore.
    pub fn pump(&mut self) -> bool {
        let changed = self.client.pump();
        let side = self.pump_sidebar();
        self.sync_pages();
        self.take_note() || changed || side
    }

    fn status(&self) -> String {
        if self.offline {
            return "Scene".into();
        }
        // The server a private host runs from; a start-up error names it in its reason.
        let server = self
            .client
            .transport()
            .server()
            .map(|path| format!(" · {}", path.display()))
            .unwrap_or_default();
        match self.client.state() {
            ConnectionState::Connecting => format!("Connecting…{server}"),
            ConnectionState::Connected { .. } => format!("Connected{server}"),
            ConnectionState::Disconnected { reason } => format!("Disconnected: {reason}"),
        }
    }
}

pub fn view<T: Transport + 'static>(s: &State<T>, cx: &mut Cx<State<T>>) -> El {
    let dark = s.appearance.dark(cx.system_dark());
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
    let toolbar = toolbar
        .trailing(git::toggle(s, k))
        .trailing(connection)
        .build(k)
        .key("toolbar");
    let mut overlays = Vec::new();
    let main = if s.git.open {
        git::panel(s, k, &mut overlays)
    } else {
        match s.pages.page {
            pages::Page::Timeline => admin::providers::first_run(s, k)
                .unwrap_or_else(|| main_pane(s, k, cx.window_size(), &mut overlays)),
            page => pages::page(s, k, page, dark, &mut overlays),
        }
    };
    pages::finder(s, k, &mut overlays);
    sidebar::overlays(s, k, &mut overlays);
    let mut body = row().key("body").w_full().grow(1.0).min_h(0.0);
    if !s.sidebar.hidden {
        body = body
            .child(sidebar::pane(s, k, &mut overlays))
            .child(el().key("sidebar-rule").w(1.0).h_full().fill(c.border_base));
    }
    let body = body.child(main);
    let frame = col()
        .key("root")
        .w_full()
        .h_full()
        .fill(c.bg_base)
        .child(toolbar)
        .child(hairline(c.border_base).key("toolbar-rule").w_full())
        .child(
            row()
                .key("nav")
                .w_full()
                .px(8.0)
                .py(4.0)
                .child(pages::nav(s, k)),
        )
        .child(body);
    rune_kit::root(frame, overlays)
}

fn main_pane<T: Transport + 'static>(
    s: &State<T>,
    k: &Kit,
    window: (f32, f32),
    overlays: &mut Vec<El>,
) -> El {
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
        .key(timeline_find::TIMELINE)
        .role("log")
        .label("Timeline")
        .w_full()
        .grow(1.0)
        .min_h(0.0)
        .px(24.0)
        .py(12.0)
        .gap(12.0)
        .scroll(ScrollSpec { stick_bottom: true })
        .on_at_bottom(|s: &mut State<T>, at| s.find.scrolled_up = !at);
    let hits = s.find_hits();
    for item in timeline.rows() {
        let shown = timeline_row(s, item, k);
        rows = rows.child(timeline_find::mark(s, &hits, &item.id, shown, k));
    }
    let mut pane = pane
        .child(header)
        .child(hairline(c.border_base).key("header-rule").w_full());
    if let Some(bar) = timeline_find::bar(s, &hits, k) {
        pane = pane.child(bar);
    }
    pane = pane.child(rows);
    if let Some(jump) = timeline_find::jump(s, k) {
        pane = pane.child(jump);
    }
    pane.child(composer::dock(s, k, window, overlays))
}

fn timeline_row<T: Transport + 'static>(s: &State<T>, item: &Row, k: &Kit) -> El {
    if let Some(card) = cards::card(s, item, k) {
        return card;
    }
    let c = &k.c;
    let key = timeline_find::row_key(&item.id);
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

fn setup<T: Transport>(s: &mut State<T>, waker: Waker) {
    s.dock.attachments.set_waker(waker.clone());
    s.git.set_waker(waker.clone());
    if !s.offline {
        s.client.start(waker);
    }
}

/// Takes what the I/O thread queued; never blocks. A scene has no host to take from.
fn poll<T: Transport>(s: &mut State<T>, now: f64, tx: &mut Tx) -> bool {
    // Whole milliseconds; a negative or huge clock saturates.
    s.dock.clock_ms = (now * 1000.0) as u64;
    s.pages.unix_ms = tx.unix_ms();
    let attached = s.poll_attachments();
    let git = s.git.poll();
    (!s.offline && s.pump()) || attached || git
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

/// `s1` with an ended turn, a draft with a file mention and an image, and the pickers' data.
pub fn scene_composer<T: Transport>(s: &mut State<T>) {
    scene_timeline(s);
    fixture::catalog(s.client.catalog_mut());
    s.composer = TextEdit::new("Review @src/lib.rs before the release");
    s.dock
        .attachments
        .add_pixels("screenshot.png", fixture::picture());
    s.dock.model = Some("anthropic/claude-sonnet".into());
}

/// `s1` mid-turn with a host steer, two local entries and a held message.
pub fn scene_queue<T: Transport>(s: &mut State<T>) {
    scene_streaming(s);
    fixture::queue(s.client.queue_mut());
}

/// `s1` with `@sr` typed: the popup lists the files that match.
pub fn scene_mentions<T: Transport>(s: &mut State<T>) {
    scene_timeline(s);
    fixture::catalog(s.client.catalog_mut());
    s.composer = TextEdit::new("Look at @sr");
    s.composer.set_caret(s.composer.text.len());
}
/// The timeline with the command palette open.
pub fn scene_palette<T: Transport>(s: &mut State<T>) {
    scene_timeline(s);
    s.open_finder(pages::FinderKind::Palette);
}

/// The quick switcher over the sessions and the files, filtered by `r`.
pub fn scene_switcher<T: Transport>(s: &mut State<T>) {
    scene_timeline(s);
    fixture::catalog(s.client.catalog_mut());
    s.open_finder(pages::FinderKind::Switcher);
    if let Some(finder) = s.pages.finder.as_mut() {
        finder.query.push('r');
    }
}

/// A page with every panel's data loaded.
fn scene_page<T: Transport>(s: &mut State<T>, page: pages::Page) {
    scene_timeline(s);
    fixture::catalog(s.client.catalog_mut());
    fixture::panels(s.client.panels_mut());
    s.sync_pages();
    s.open_page(page);
}

/// The file tree with `src/lib.rs` open.
pub fn scene_files<T: Transport>(s: &mut State<T>) {
    scene_page(s, pages::Page::Files);
}

pub fn scene_diff<T: Transport>(s: &mut State<T>) {
    scene_page(s, pages::Page::Diff);
}

pub fn scene_settings<T: Transport>(s: &mut State<T>) {
    scene_page(s, pages::Page::Settings);
}

pub fn scene_usage<T: Transport>(s: &mut State<T>) {
    scene_page(s, pages::Page::Usage);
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
        ("composer", scene_composer::<T>),
        ("queue", scene_queue::<T>),
        ("mentions", scene_mentions::<T>),
        ("tools", cards::scenes::tools::<T>),
        ("approval", cards::scenes::approval::<T>),
        ("ask", cards::scenes::ask::<T>),
        ("plan", cards::scenes::plan::<T>),
        ("palette", scene_palette::<T>),
        ("switcher", scene_switcher::<T>),
        ("files", scene_files::<T>),
        ("diff", scene_diff::<T>),
        ("settings", scene_settings::<T>),
        ("usage", scene_usage::<T>),
        ("providers", admin::scenes::providers::<T>),
        ("first_run", admin::scenes::first_run::<T>),
        ("plugins", admin::scenes::plugins::<T>),
        ("grammars", admin::scenes::grammars::<T>),
        ("sandbox", admin::scenes::sandbox::<T>),
        ("git", git::scenes::git::<T>),
        ("git_hunks", git::scenes::git_hunks::<T>),
        ("jj", git::scenes::jj::<T>),
        ("git_log", git::scenes::git_log::<T>),
        ("git_stash", git::scenes::git_stash::<T>),
        ("git_branches", git::scenes::git_branches::<T>),
        ("session_menu", scenes::session_menu::<T>),
        ("subagents", scenes::subagents::<T>),
        ("worktrees", scenes::worktrees::<T>),
        ("timeline_find", scenes::timeline_find::<T>),
    ];
}

pub fn spec<T: Transport + 'static>(init: fn() -> State<T>) -> AppSpec<State<T>> {
    AppSpec {
        scenes: Scenes::<T>::LIST,
        setup: Some(setup::<T>),
        poll: Some(poll::<T>),
        // The macOS system UI font (what the Zig GUI draws with), else the bundled Inter; SF Pro
        // is never bundled (licence). The mono slot is the system's SF Mono.
        families: ("System Font, Inter", "ui-monospace"),
        ..AppSpec::new(TITLE, SIZE, init, view::<T>)
    }
}

pub fn app_with<T: Transport + 'static>(init: fn() -> State<T>) -> App<State<T>> {
    App::new(spec(init))
        .strict_keys(true)
        .on_key_capture(keys::key_capture::<T>)
}

/// The state of the binary: a client of the host that `YMIR_HOST_MODE` picks (a private host by
/// default), for the project of the working folder.
fn connect() -> State<SocketTransport> {
    let project = std::env::current_dir().ok();
    let exe_dir = std::env::current_exe()
        .ok()
        .and_then(|exe| exe.parent().map(Path::to_path_buf));
    let transport = host_transport(
        rune::env::var,
        exe_dir.as_deref(),
        project.as_deref().unwrap_or(Path::new(".")),
    );
    let root = project.map(|folder| folder.display().to_string());
    State::new(Client::new(transport, root))
}

pub fn app() -> App<State<SocketTransport>> {
    app_with(connect)
}
