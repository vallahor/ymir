//! The pages beside the timeline (files, diff, settings, usage), the tab strip between them,
//! and the command palette and quick switcher over them. Each page reads what the client
//! loaded from the wire (`Client::panels`); opening a page sends its requests.

use std::borrow::Cow;

use rune::{El, Key, KeyEvent, LocalTime, Tx, col, hairline, row, text};
use rune_kit::code_editor::CodeView;
use rune_kit::diff::{DiffState, DiffView, parse};
use rune_kit::shell::{TabItem, TabOrientation, TabStrip};
use rune_kit::{
    BarChart, Button, Cell, Dialog, FileNode, FileTree, Kit, Select, SelectOption, SelectState,
    ShortcutRecorder, ShortcutRecorderState, Switch, Table, TableColumn, TableState, Tree,
    TreeModel,
};
use serde_json::Value;
use ymir_wire::Transport;
use ymir_wire::palette::{self, Command, Target, commands, targets};
use ymir_wire::settings::{self as setting, Action, Section, Tone};
use ymir_wire::types::{
    OnOff, PluginAction, PluginScope, SandboxLevel, SandboxNet, SettingKey, ThemeId,
    UsageBreakdownRow, UsageResolution, WriteScope,
};
use ymir_wire::usage::{self, Metric, Query};

use crate::{Appearance, State};

/// The pages the tab strip offers.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Page {
    #[default]
    Timeline,
    Files,
    Diff,
    Settings,
    Usage,
}

impl Page {
    pub const ALL: [Page; 5] = [
        Page::Timeline,
        Page::Files,
        Page::Diff,
        Page::Settings,
        Page::Usage,
    ];

    pub fn id(self) -> &'static str {
        match self {
            Page::Timeline => "timeline",
            Page::Files => "files",
            Page::Diff => "diff",
            Page::Settings => "settings",
            Page::Usage => "usage",
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            Page::Timeline => "Timeline",
            Page::Files => "Files",
            Page::Diff => "Diff",
            Page::Settings => "Settings",
            Page::Usage => "Usage",
        }
    }

    fn parse(id: &str) -> Option<Page> {
        Page::ALL.into_iter().find(|page| page.id() == id)
    }
}

/// The palette or the quick switcher.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FinderKind {
    Palette,
    Switcher,
}

/// The open palette or switcher: its filter and the row the cursor is on.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Finder {
    pub kind: FinderKind,
    pub query: String,
    pub cursor: usize,
}

/// What a finder row does.
#[derive(Clone, Debug, PartialEq, Eq)]
enum Pick {
    Command(Command),
    Target(Target),
}

struct FinderRow {
    id: String,
    label: String,
    pick: Pick,
}

/// What the pages keep between frames.
pub struct Pages {
    pub page: Page,
    pub finder: Option<Finder>,
    pub files: TreeModel<FileNode<()>>,
    /// The paths `files` was built from.
    tree_paths: Vec<String>,
    pub diff: DiffState,
    /// The patch `diff` was parsed from.
    diff_text: Option<String>,
    pub usage_table: TableState,
    pub usage: Query,
    pub metric: Metric,
    pub section: Section,
    /// The shortcut of each `Action`, in `Action::ALL` order.
    pub shortcuts: Vec<ShortcutRecorderState>,
    /// The theme setting the appearance last followed.
    theme_seen: Option<String>,
    /// The open state of each select of `PICKED`, in its order.
    setting_pickers: [SelectState; PICKED.len()],
    /// The indexes of the usage rows the table shows, for the rows and metric of `usage_seen`.
    usage_order: Vec<usize>,
    usage_seen: Option<(Metric, Vec<UsageBreakdownRow>)>,
    /// The wall clock of the last poll, in Unix milliseconds: the local offset a usage summary
    /// asks for is the one in force at this time.
    pub unix_ms: i64,
}

impl Default for Pages {
    fn default() -> Pages {
        Pages {
            page: Page::Timeline,
            finder: None,
            files: TreeModel::new(),
            tree_paths: Vec::new(),
            diff: DiffState::new(Vec::new()),
            diff_text: None,
            usage_table: TableState::new(),
            usage: Query::default(),
            metric: Metric::Cost,
            section: Section::Providers,
            shortcuts: Action::ALL
                .iter()
                .map(|action| ShortcutRecorderState::new(action.default_chord().parse().ok()))
                .collect(),
            theme_seen: None,
            setting_pickers: [SelectState::default(); PICKED.len()],
            usage_order: Vec::new(),
            usage_seen: None,
            unix_ms: 0,
        }
    }
}

impl<T: Transport> State<T> {
    /// Shows `page` and asks the host for its data.
    pub fn open_page(&mut self, page: Page) {
        self.pages.page = page;
        if self.offline {
            return;
        }
        match page {
            Page::Timeline => {}
            Page::Files => self.client.find_files(""),
            Page::Diff => self.client.load_diff(),
            Page::Settings => {
                self.client.load_settings();
                self.client.load_providers();
                self.client.load_plugins();
            }
            Page::Usage => {
                let offset = LocalTime::at(self.pages.unix_ms).offset;
                self.client
                    .load_usage(self.pages.usage, usage::tz_offset_min(offset));
            }
        }
    }

    /// Rebuilds what the pages derive from the client's data when that data changed.
    pub fn sync_pages(&mut self) {
        let files = &self.client.catalog().files;
        if *files != self.pages.tree_paths {
            self.pages.files =
                FileTree::new().build_paths(files.iter().map(|path| (path.as_str(), false)));
            self.pages.tree_paths.clone_from(files);
        }
        let diff = self.client.panels().diff.as_ref().map(|d| d.diff.as_str());
        if diff != self.pages.diff_text.as_deref() {
            self.pages.diff = DiffState::new(diff.map(parse).unwrap_or_default());
            self.pages.diff_text = diff.map(str::to_owned);
        }
        let theme = self
            .client
            .panels()
            .setting(SettingKey::Theme)
            .and_then(Value::as_str);
        if theme != self.pages.theme_seen.as_deref() {
            if let Some(id) = theme.and_then(ThemeId::parse) {
                self.appearance = appearance_of(setting::tone(id));
            }
            self.pages.theme_seen = theme.map(str::to_owned);
        }
        let metric = self.pages.metric;
        let rows = self.client.panels().usage.as_ref().map(|u| &u.rows);
        let seen = self.pages.usage_seen.as_ref().map(|(m, r)| (*m, r));
        if rows.map(|rows| (metric, rows)) != seen {
            let summary = self.client.panels().usage.as_ref();
            self.pages.usage_order = summary.map_or_else(Vec::new, |u| usage::breakdown(u, metric));
            self.pages.usage_seen = summary.map(|u| (metric, u.rows.clone()));
        }
    }

    pub fn open_file(&mut self, path: &str) {
        if !self.offline {
            self.client.read_file(path);
        }
    }

    /// The dark or light kit. The theme setting stays as the user chose it.
    pub fn set_tone(&mut self, tone: Tone) {
        self.appearance = appearance_of(tone);
    }

    pub fn open_finder(&mut self, kind: FinderKind) {
        self.pages.finder = Some(Finder {
            kind,
            query: String::new(),
            cursor: 0,
        });
        if kind == FinderKind::Switcher && !self.offline {
            self.client.find_files("");
        }
    }

    pub fn run_command(&mut self, command: Command) {
        self.pages.finder = None;
        match command {
            Command::Settings => self.open_page(Page::Settings),
            Command::Usage => self.open_page(Page::Usage),
            Command::ToggleDiff => {
                let page = if self.pages.page == Page::Diff {
                    Page::Timeline
                } else {
                    Page::Diff
                };
                self.open_page(page);
            }
            Command::OpenFiles => self.open_page(Page::Files),
            Command::PreviousSession => self.step_session(false),
            Command::NextSession => self.step_session(true),
            Command::Model => {
                self.pages.section = Section::Models;
                self.open_page(Page::Settings);
            }
            Command::Theme => {
                self.pages.section = Section::Appearance;
                self.open_page(Page::Settings);
            }
        }
    }

    /// Selects the session after (or before) the selected one, wrapping around.
    fn step_session(&mut self, forward: bool) {
        let list = self.client.sessions().list();
        if list.is_empty() {
            return;
        }
        let at = self
            .client
            .selected()
            .and_then(|id| list.iter().position(|s| s.id == id));
        let next = match (at, forward) {
            (None, _) => 0,
            (Some(at), true) => (at + 1) % list.len(),
            (Some(at), false) => (at + list.len() - 1) % list.len(),
        };
        let id = list[next].id.clone();
        self.select_session(&id);
        self.pages.page = Page::Timeline;
    }

    pub fn choose_target(&mut self, target: Target) {
        self.pages.finder = None;
        match target {
            Target::Session(id) => {
                self.select_session(&id);
                self.pages.page = Page::Timeline;
            }
            Target::File(path) => {
                self.open_page(Page::Files);
                self.open_file(&path);
            }
        }
    }

    fn finder_rows(&self, finder: &Finder) -> Vec<FinderRow> {
        match finder.kind {
            FinderKind::Palette => commands(&finder.query)
                .into_iter()
                .map(|c| FinderRow {
                    id: c.id().to_owned(),
                    label: c.label().to_owned(),
                    pick: Pick::Command(c),
                })
                .collect(),
            FinderKind::Switcher => targets(
                self.client.sessions().list(),
                &self.client.catalog().files,
                &finder.query,
            )
            .into_iter()
            .map(|(target, label)| FinderRow {
                id: target.id(),
                label,
                pick: Pick::Target(target),
            })
            .collect(),
        }
    }

    fn pick(&mut self, pick: Pick) {
        match pick {
            Pick::Command(command) => self.run_command(command),
            Pick::Target(target) => self.choose_target(target),
        }
    }

    /// The row under the cursor of the open finder.
    fn finder_choice(&self) -> Option<Pick> {
        let finder = self.pages.finder.as_ref()?;
        let rows = self.finder_rows(finder);
        let at = finder.cursor.min(rows.len().checked_sub(1)?);
        rows.into_iter().nth(at).map(|row| row.pick)
    }
}

fn appearance_of(tone: Tone) -> Appearance {
    match tone {
        Tone::Dark => Appearance::Dark,
        Tone::Light => Appearance::Light,
    }
}

/// The app's keys before any element sees them: an open finder takes its filter and moves its
/// cursor; otherwise the action shortcuts open the palette or the switcher.
pub fn key_capture<T: Transport>(s: &mut State<T>, ev: &KeyEvent, tx: &mut Tx) -> bool {
    let count = s
        .pages
        .finder
        .as_ref()
        .map(|finder| s.finder_rows(finder).len());
    if let (Some(finder), Some(count)) = (s.pages.finder.as_mut(), count) {
        match &ev.key {
            Key::Escape => s.pages.finder = None,
            Key::Enter => {
                if let Some(pick) = s.finder_choice() {
                    s.pick(pick);
                }
            }
            Key::Up => finder.cursor = palette::step(finder.cursor, count, false),
            Key::Down => finder.cursor = palette::step(finder.cursor, count, true),
            Key::Backspace => {
                finder.query.pop();
                finder.cursor = 0;
            }
            Key::Text(typed) if !ev.mods.cmd && !ev.mods.ctrl => {
                if let Some(query) = palette::typed_filter(&finder.query, typed) {
                    finder.query = query;
                    finder.cursor = 0;
                }
            }
            _ => return false,
        }
        return true;
    }
    if s.pages
        .shortcuts
        .iter()
        .any(ShortcutRecorderState::is_recording)
    {
        return false;
    }
    let hit = Action::ALL
        .iter()
        .zip(&s.pages.shortcuts)
        .find_map(|(action, state)| {
            state
                .shortcut()
                .is_some_and(|shortcut| shortcut.to_chord().matches_tx(ev, tx))
                .then_some(*action)
        });
    match hit {
        Some(Action::Palette) => s.open_finder(FinderKind::Palette),
        Some(Action::Switcher) => s.open_finder(FinderKind::Switcher),
        None => return false,
    }
    true
}

/// The tab strip of the pages.
pub fn nav<T: Transport + 'static>(s: &State<T>, k: &Kit) -> El {
    let tabs = Page::ALL
        .into_iter()
        .map(|page| TabItem::<State<T>>::new(page.id(), page.label()).closable(false));
    TabStrip::new("pages", TabOrientation::Horizontal)
        .tabs(tabs)
        .active(Some(s.pages.page.id()))
        .label("Pages")
        .on_select(|s: &mut State<T>, id: &str, _: &mut Tx| {
            if let Some(page) = Page::parse(id) {
                s.open_page(page);
            }
        })
        .build(k)
}

/// The open palette or switcher, as a dialog of the overlay layer.
pub fn finder<T: Transport + 'static>(s: &State<T>, k: &Kit, overlays: &mut Vec<El>) {
    let Some(finder) = s.pages.finder.as_ref() else {
        return;
    };
    let c = &k.c;
    let (key, title) = match finder.kind {
        FinderKind::Palette => ("palette", "Command palette"),
        FinderKind::Switcher => ("switcher", "Quick switcher"),
    };
    let shown = if finder.query.is_empty() {
        "Type to filter…"
    } else {
        finder.query.as_str()
    };
    let mut list = col()
        .key("results")
        .role("listbox")
        .label(title)
        .w_full()
        .gap(2.0);
    let rows = s.finder_rows(finder);
    let cursor = finder.cursor.min(rows.len().saturating_sub(1));
    for (i, entry) in rows.into_iter().enumerate() {
        let label = if i == cursor {
            format!("▸ {}", entry.label)
        } else {
            entry.label.clone()
        };
        let pick = entry.pick;
        list = list.child(
            Button::new(label)
                .on_press(move |s: &mut State<T>| s.pick(pick.clone()))
                .build(k)
                .key(format!("{key}-{}", entry.id)),
        );
    }
    Dialog::new(key, title)
        .open(true)
        .width(560.0)
        .fit()
        .body_scrollable(true)
        .on_close(|s: &mut State<T>| s.pages.finder = None)
        .child(
            text(shown)
                .key("query")
                .role("searchbox")
                .label(title)
                .font(k.ty.ui)
                .color(c.text_base),
        )
        .child(hairline(c.border_base).key("query-rule").w_full())
        .child(list)
        .build(k, overlays);
}

/// The page of the tab strip other than the timeline.
pub fn page<T: Transport + 'static>(
    s: &State<T>,
    k: &Kit,
    page: Page,
    dark: bool,
    overlays: &mut Vec<El>,
) -> El {
    let body = match page {
        Page::Timeline | Page::Files => files_page(s, k),
        Page::Diff => diff_page(s, k),
        Page::Settings => settings_page(s, k, overlays, dark),
        Page::Usage => usage_page(s, k),
    };
    col()
        .key(format!("page-{}", page.id()))
        .role("region")
        .label(page.label())
        .grow(1.0)
        .h_full()
        .min_h(0.0)
        .padding(16.0)
        .gap(12.0)
        .child(body)
}

fn muted(k: &Kit, key: &str, words: &str) -> El {
    text(words)
        .key(key.to_owned())
        .font(k.ty.ui)
        .color(k.c.text_muted)
}

fn heading(k: &Kit, key: &str, words: &str) -> El {
    text(words)
        .key(key.to_owned())
        .role("heading")
        .font(k.ty.ui_medium)
        .color(k.c.text_base)
}

/// The language the kit's lexers know a file by, from its extension.
fn language(path: &str) -> Option<&'static str> {
    let ext = path.rsplit_once('.')?.1;
    Some(match ext {
        "rs" => "rust",
        "zig" => "zig",
        "md" => "markdown",
        "json" => "json",
        "toml" => "toml",
        "py" => "python",
        "js" => "javascript",
        "ts" => "typescript",
        "lua" => "lua",
        "go" => "go",
        "c" | "h" => "c",
        "sh" => "bash",
        _ => return None,
    })
}

fn files_page<T: Transport + 'static>(s: &State<T>, k: &Kit) -> El {
    let tree = Tree::new(
        |s: &State<T>| &s.pages.files,
        |s: &mut State<T>| &mut s.pages.files,
        FileNode::<()>::label,
    )
    .open_on_click(true)
    .on_open(|s: &mut State<T>, id: &str, _: &mut Tx| s.open_file(id))
    .build(s, k)
    .grow(1.0)
    .min_h(0.0);
    let code = match &s.client.panels().file {
        Some((path, file)) => {
            let mut view = CodeView::new(file.text.as_deref().unwrap_or(""));
            if let Some(lang) = language(path) {
                view = view.language(lang);
            }
            col()
                .key("file-view")
                .role("region")
                .label(path.as_str())
                .grow(1.0)
                .h_full()
                .min_w(0.0)
                .gap(8.0)
                .child(heading(k, "file-path", path))
                .child(view.build(k))
        }
        None => muted(k, "file-hint", "Open a file from the tree"),
    };
    row()
        .key("files")
        .w_full()
        .grow(1.0)
        .min_h(0.0)
        .gap(12.0)
        .child(
            col()
                .key("file-tree")
                .role("navigation")
                .label("Files")
                .w(260.0)
                .h_full()
                .child(tree),
        )
        .child(code)
}

fn diff_page<T: Transport + 'static>(s: &State<T>, k: &Kit) -> El {
    let Some(diff) = s
        .client
        .panels()
        .diff
        .as_ref()
        .filter(|d| !d.diff.is_empty())
    else {
        return muted(k, "diff-empty", "No uncommitted changes");
    };
    let mut files = row().key("diff-files").gap(12.0);
    for file in &diff.files {
        let words = format!(
            "{} {} +{} −{}",
            file.status.as_str(),
            file.path,
            file.added,
            file.deleted
        );
        files = files.child(muted(k, &format!("diff-file-{}", file.path), &words));
    }
    let view = DiffView::new(
        |s: &State<T>| &s.pages.diff,
        |s: &mut State<T>| &mut s.pages.diff,
    )
    .key("diff-view")
    .build(s, k);
    col()
        .key("diff")
        .w_full()
        .grow(1.0)
        .min_h(0.0)
        .gap(8.0)
        .child(files)
        .child(view)
}

fn settings_page<T: Transport + 'static>(
    s: &State<T>,
    k: &Kit,
    overlays: &mut Vec<El>,
    dark: bool,
) -> El {
    let mut sections = col()
        .key("sections")
        .role("tablist")
        .label("Sections")
        .w(180.0)
        .gap(4.0);
    for section in Section::ALL {
        let label = if section == s.pages.section {
            format!("▸ {}", section.label())
        } else {
            section.label().to_owned()
        };
        sections = sections.child(
            Button::new(label)
                .on_press(move |s: &mut State<T>| s.pages.section = section)
                .build(k)
                .key(format!("section-{}", section.id())),
        );
    }
    let body = match s.pages.section {
        Section::Providers => providers_section(s, k),
        Section::Models => models_section(s, k),
        Section::Appearance => appearance_section(s, k, overlays, dark),
        Section::Keyboard => keyboard_section(s, k),
        Section::Plugins => plugins_section(s, k),
        Section::Sandbox => sandbox_section(s, k, overlays),
    };
    let section = s.pages.section;
    row()
        .key("settings")
        .w_full()
        .grow(1.0)
        .min_h(0.0)
        .gap(16.0)
        .child(sections)
        .child(
            col()
                .key(format!("section-body-{}", section.id()))
                .role("group")
                .label(section.label())
                .grow(1.0)
                .gap(8.0)
                .child(heading(k, "section-title", section.label()))
                .child(body),
        )
}

fn providers_section<T: Transport + 'static>(s: &State<T>, k: &Kit) -> El {
    let Some(result) = &s.client.panels().providers else {
        return muted(k, "providers-loading", "Loading providers…");
    };
    let mut list = col()
        .key("providers")
        .role("list")
        .label("Providers")
        .gap(4.0);
    for provider in &result.providers {
        let words = format!(
            "{} · key: {} ({})",
            provider.name,
            provider.key.as_str(),
            provider.key_env
        );
        list = list.child(
            text(words)
                .key(format!("provider-{}", provider.id))
                .role("listitem")
                .label(provider.name.as_str())
                .font(k.ty.ui)
                .color(k.c.text_base),
        );
    }
    if !result.message.is_empty() {
        list = list.child(muted(k, "providers-message", &result.message));
    }
    list
}

fn models_section<T: Transport + 'static>(s: &State<T>, k: &Kit) -> El {
    let current = s
        .client
        .panels()
        .setting(SettingKey::Model)
        .and_then(Value::as_str)
        .unwrap_or("");
    let mut list = col()
        .key("models")
        .role("list")
        .label("Models")
        .gap(4.0)
        .child(muted(k, "model-current", &format!("In force: {current}")));
    for model in &s.client.catalog().models {
        let id = format!("{}/{}", model.provider, model.id);
        let label = if id == current {
            format!("▸ {id}")
        } else {
            id.clone()
        };
        let value = id.clone();
        list = list.child(
            Button::new(label)
                .on_press(move |s: &mut State<T>| s.choose_model(&value))
                .build(k)
                .key(format!("model-{id}")),
        );
    }
    list
}

fn appearance_section<T: Transport + 'static>(
    s: &State<T>,
    k: &Kit,
    overlays: &mut Vec<El>,
    dark: bool,
) -> El {
    let next = if dark { Tone::Light } else { Tone::Dark };
    let theme = setting::choice(
        s.client.panels().setting(SettingKey::Theme),
        ThemeId::parse,
        setting::THEME_DEFAULT,
    );
    let themes = setting_select(
        s,
        k,
        overlays,
        (WriteScope::Global, SettingKey::Theme, "Theme"),
        setting::window_themes().map(ThemeId::as_str),
        theme.as_str(),
    );
    col()
        .key("appearance")
        .gap(8.0)
        .child(
            Switch::new(dark)
                .label("Dark theme")
                .on_toggle(move |s: &mut State<T>| s.set_tone(next))
                .build(k)
                .key("theme-dark"),
        )
        .child(themes)
}

fn keyboard_section<T: Transport + 'static>(s: &State<T>, k: &Kit) -> El {
    let mut list = col().key("shortcuts").gap(8.0);
    for (i, action) in Action::ALL.into_iter().enumerate() {
        let Some(state) = s.pages.shortcuts.get(i) else {
            continue;
        };
        let recorder = ShortcutRecorder::new(
            format!("shortcut-{}", action.id()),
            state,
            move |s: &mut State<T>| &mut s.pages.shortcuts[i],
        )
        .label(action.label())
        .on_change(|_: &mut State<T>, _, _: &mut Tx| Ok(()))
        .build(k);
        list = list.child(
            row()
                .key(format!("shortcut-row-{}", action.id()))
                .gap(12.0)
                .items_center()
                .child(
                    text(action.label())
                        .font(k.ty.ui)
                        .color(k.c.text_base)
                        .w(180.0),
                )
                .child(recorder),
        );
    }
    list.child(muted(
        k,
        "shortcuts-note",
        "Shortcuts hold for this window: the wire has no setting for them.",
    ))
}

fn plugins_section<T: Transport + 'static>(s: &State<T>, k: &Kit) -> El {
    let Some(plugins) = &s.client.panels().plugins else {
        return muted(k, "plugins-loading", "Loading plugins…");
    };
    if plugins.is_empty() {
        return muted(k, "plugins-empty", "No plugins installed");
    }
    let mut list = col().key("plugins").role("list").label("Plugins").gap(8.0);
    for plugin in plugins {
        let id = plugin.id.clone();
        let action = if plugin.enabled {
            PluginAction::Disable
        } else {
            PluginAction::Enable
        };
        let mut line = row()
            .key(format!("plugin-{}", plugin.id))
            .gap(12.0)
            .items_center()
            .child(
                text(format!("{} {}", plugin.id, plugin.version))
                    .font(k.ty.ui)
                    .color(k.c.text_base)
                    .w(200.0),
            )
            .child(
                Switch::new(plugin.enabled)
                    .label(format!("Enable {}", plugin.id))
                    .on_toggle(move |s: &mut State<T>| {
                        s.client.set_plugin(action, &id, PluginScope::Project)
                    })
                    .build(k)
                    .key("enabled"),
            );
        if !plugin.trusted {
            let id = plugin.id.clone();
            line = line.child(
                Button::new("Trust")
                    .on_press(move |s: &mut State<T>| {
                        s.client
                            .set_plugin(PluginAction::Trust, &id, PluginScope::Project)
                    })
                    .build(k)
                    .key("trust"),
            );
        }
        if !plugin.error.is_empty() {
            line = line.child(
                text(plugin.error.as_str())
                    .key("error")
                    .role("alert")
                    .font(k.ty.ui)
                    .color(k.c.danger.fg),
            );
        }
        list = list.child(line);
    }
    list
}

/// The settings the page picks from a closed set, with a select each (`Pages::setting_pickers`).
const PICKED: [SettingKey; 3] = [
    SettingKey::Theme,
    SettingKey::SandboxLevel,
    SettingKey::SandboxNet,
];

/// A select over the values of the closed setting `key` in `scope`. It shows `current`, the
/// value in force, until the host acknowledges a write of the picked value (`settings/write`).
fn setting_select<T: Transport + 'static>(
    s: &State<T>,
    k: &Kit,
    overlays: &mut Vec<El>,
    (scope, key, label): (WriteScope, SettingKey, &str),
    values: impl Iterator<Item = &'static str>,
    current: &'static str,
) -> El {
    let at = PICKED.iter().position(|&picked| picked == key).unwrap_or(0);
    let options: Vec<SelectOption> = values.map(|v| SelectOption::new(v, v)).collect();
    Select::options(format!("setting-{}", key.as_str()), &options)
        .label(label)
        .current(Some(current))
        .open_state(&s.pages.setting_pickers[at], move |s: &mut State<T>| {
            &mut s.pages.setting_pickers[at]
        })
        .on_choose(move |s: &mut State<T>, id, _| {
            s.client
                .write_setting_in(scope, key, Value::String(id.to_owned()));
        })
        .build(k, overlays)
}

fn sandbox_section<T: Transport + 'static>(s: &State<T>, k: &Kit, overlays: &mut Vec<El>) -> El {
    let panels = s.client.panels();
    let on = setting::choice(
        panels.setting(SettingKey::Sandbox),
        OnOff::parse,
        setting::SANDBOX_DEFAULT,
    ) == OnOff::On;
    let level = setting::choice(
        panels.setting(SettingKey::SandboxLevel),
        SandboxLevel::parse,
        setting::SANDBOX_LEVEL_DEFAULT,
    );
    let net = setting::choice(
        panels.setting(SettingKey::SandboxNet),
        SandboxNet::parse,
        setting::SANDBOX_NET_DEFAULT,
    );
    let next = if on { OnOff::Off } else { OnOff::On };
    let sandbox = Switch::new(on)
        .label("Sandbox")
        .on_toggle(move |s: &mut State<T>| {
            let value = Value::String(next.as_str().to_owned());
            s.client
                .write_setting_in(WriteScope::Project, SettingKey::Sandbox, value);
        })
        .build(k)
        .key("setting-sandbox");
    let level = setting_select(
        s,
        k,
        overlays,
        (WriteScope::Project, SettingKey::SandboxLevel, "Level"),
        SandboxLevel::ALL.iter().map(|v| v.as_str()),
        level.as_str(),
    );
    let net = setting_select(
        s,
        k,
        overlays,
        (WriteScope::Project, SettingKey::SandboxNet, "Network"),
        SandboxNet::ALL.iter().map(|v| v.as_str()),
        net.as_str(),
    );
    col()
        .key("sandbox")
        .gap(8.0)
        .child(sandbox)
        .child(level)
        .child(net)
}

/// The `i`th breakdown row the usage table shows (`Pages::usage_order`).
fn usage_row<T: Transport>(s: &State<T>, i: usize) -> Option<&UsageBreakdownRow> {
    let at = *s.pages.usage_order.get(i)?;
    s.client.panels().usage.as_ref()?.rows.get(at)
}

fn usage_page<T: Transport + 'static>(s: &State<T>, k: &Kit) -> El {
    let mut windows = row().key("usage-windows").gap(6.0);
    for (window, label) in usage::WINDOWS {
        let label = if window == s.pages.usage.window {
            format!("▸ {label}")
        } else {
            label.to_owned()
        };
        windows = windows.child(
            Button::new(label)
                .on_press(move |s: &mut State<T>| {
                    s.pages.usage.set_window(window);
                    s.open_page(Page::Usage);
                })
                .build(k)
                .key(format!("window-{}", window.as_str())),
        );
    }
    for (metric, label) in [(Metric::Cost, "Cost"), (Metric::Tokens, "Tokens")] {
        let label = if metric == s.pages.metric {
            format!("▸ {label}")
        } else {
            label.to_owned()
        };
        windows = windows.child(
            Button::new(label)
                .on_press(move |s: &mut State<T>| s.pages.metric = metric)
                .build(k)
                .key(format!(
                    "metric-{}",
                    if metric == Metric::Cost {
                        "cost"
                    } else {
                        "tokens"
                    }
                )),
        );
    }
    let Some(summary) = s.client.panels().usage.as_ref() else {
        return col().key("usage").gap(12.0).child(windows).child(muted(
            k,
            "usage-loading",
            "Loading usage…",
        ));
    };
    let metric = s.pages.metric;
    let total = match metric {
        Metric::Cost => usage::cost_text(summary.cost.total),
        Metric::Tokens => format!("{} tokens", summary.totals.total_tokens),
    };
    let format = move |v: f32| match metric {
        Metric::Cost => usage::cost_text(f64::from(v)),
        Metric::Tokens => format!("{v:.0}"),
    };
    let hourly = summary.resolution == UsageResolution::Hour;
    #[allow(clippy::cast_possible_truncation)]
    let daily = BarChart::new("usage-daily")
        .label(if hourly { "Hourly" } else { "Daily" })
        .bars(
            usage::chart_totals(summary, metric)
                .into_iter()
                .map(|(day, v)| (day, v as f32)),
        )
        .height(140.0)
        .format(format)
        .build(k);
    #[allow(clippy::cast_possible_truncation)]
    let providers = BarChart::new("usage-providers")
        .label("Providers")
        .bars(
            usage::provider_rollups(summary, metric)
                .into_iter()
                .map(|r| (r.name.clone(), r.value(metric) as f32)),
        )
        .horizontal()
        .height(100.0)
        .format(format)
        .build(k);
    let group = usage::group_heading(s.pages.usage.group_by);
    let table = Table::new(
        |s: &State<T>| &s.pages.usage_table,
        |s: &mut State<T>| &mut s.pages.usage_table,
        |s: &State<T>| s.pages.usage_order.len(),
        |s: &State<T>, i| {
            usage_row(s, i).map_or(Cow::Borrowed(""), |row| Cow::Owned(row.key.clone()))
        },
    )
    .name("Usage breakdown")
    .column(TableColumn::new("group", group).flex(2.0))
    .column(TableColumn::new("provider", "Provider").flex(1.0))
    .column(TableColumn::new("tokens", "Tokens").width(100.0))
    .column(TableColumn::new("cost", "Cost").width(90.0))
    .column(TableColumn::new("sessions", "Sessions").width(80.0))
    .cell(|s: &State<T>, i, column| {
        let Some(row) = usage_row(s, i) else {
            return Cell::text("");
        };
        match column {
            "group" => Cell::text(row.label.as_str()),
            "provider" => Cell::text(row.provider.as_str()),
            "tokens" => Cell::text(row.totals.total_tokens.to_string()),
            "cost" => Cell::text(usage::cost_text(row.cost.total)),
            _ => Cell::text(row.sessions_count.to_string()),
        }
    })
    .build(s, k)
    .key("usage-table")
    .grow(1.0)
    .min_h(120.0);
    col()
        .key("usage")
        .w_full()
        .grow(1.0)
        .min_h(0.0)
        .gap(12.0)
        .child(windows)
        .child(heading(k, "usage-total", &total))
        .child(daily)
        .child(providers)
        .child(table)
}
