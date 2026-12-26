//! The app state and its frame: the session sidebar, the timeline of the open session, the
//! composer and the status row at the bottom, and one popup over them: the card of an open
//! request, the grammar card, the settings navigation, the `/` menu or the `@` file list; the
//! menu, the file list and the grammar notice float above the composer and leave it the keys.
//! The frame reads its keys
//! from the ymui context
//! and draws with ymui elements and the frame's Metrics only; it does no I/O. What needs the
//! server (open a session, make one, send a prompt or a shell line, interrupt, answer a
//! request, load the palette, write a setting, find files, the project's grammars) waits in
//! `intent` for
//! `link.perform`.

const std = @import("std");
const titan = @import("titan");
const elements = titan.elements;
const div = elements.div;
const kit = titan.components;
const ymir_client = @import("ymir_client");
const sidebar = @import("layouts/sidebar/sidebar.zig");
const session_jump = @import("layouts/shell/session_jump.zig");
const tabs = @import("layouts/shell/tabs.zig");
const timeline_view = @import("pages/chat/timeline/timeline_view.zig");
const markdown = titan.markdown;
const composer_file = @import("pages/chat/composer/composer.zig");
const card_file = @import("layouts/overlays/card.zig");
const palette_file = @import("layouts/overlays/palette.zig");
const client_plugins = @import("services/client_plugins.zig");
const settings_file = @import("pages/settings/settings_window.zig");
const SettingsWindow = settings_file.Window;
const page_tabs = @import("pages/settings/page_tabs.zig");
const mention_file = @import("pages/chat/composer/mention.zig");
const slash_menu_file = @import("pages/chat/composer/slash_menu.zig");
const skills_menu_file = @import("pages/chat/composer/skills_menu.zig");
const grammar_card_file = @import("layouts/overlays/grammar_card.zig");
const SessionSearch = @import("state/SessionSearch.zig");
const state_file = @import("state/state.zig");
const shortcuts = @import("state/shortcuts.zig");
const status_file = @import("layouts/status/status.zig");
const frame_layout = @import("layouts/shell/frame_layout.zig");
const dock_file = @import("layouts/shell/dock.zig");
const crumb_menu_file = @import("layouts/shell/crumb_menu.zig");
const title_strip = @import("layouts/shell/title_strip.zig");
const diff_view = @import("pages/diff/diff_view.zig");
const git_panel = @import("pages/source_control/git_panel.zig");
const timeline_layout = @import("pages/chat/timeline/timeline_layout.zig");
const plan_view_file = @import("pages/plan/plan_view.zig");
const requests_view_file = @import("pages/requests/requests_view.zig");
const plan_popup_file = @import("layouts/overlays/plan_popup.zig");
const profiler_view = @import("pages/profiler/profiler_view.zig");
const workflows_page = @import("pages/workflows/root.zig");
const toasts_file = @import("layouts/shell/toasts.zig");
const dialogs_file = @import("layouts/overlays/dialogs.zig");
const EndSession = @import("layouts/overlays/EndSession.zig");
const HeldMail = @import("layouts/overlays/HeldMail.zig");
const DraftsDialog = @import("layouts/overlays/DraftsDialog.zig");
const drafts_file = @import("state/drafts.zig");
const QuitDialog = @import("layouts/overlays/QuitDialog.zig");
const LayoutDialog = @import("layouts/shell/LayoutDialog.zig");
const ProviderUsage = @import("ymir_client").ProviderUsage;
const spend_watch = @import("state/spend_watch.zig");
const CleanupDialog = @import("layouts/overlays/CleanupDialog.zig");
const Continuation = @import("pages/chat/Continuation.zig");
const subagent_tabs = @import("pages/chat/subagents/subagent_tabs.zig");
const subagent_activity = @import("pages/chat/subagents/subagent_activity.zig");
const workflow_opening = @import("pages/chat/timeline/workflow_opening.zig");
pub const session_views = @import("state/session_views.zig");
const start_view = @import("pages/start/start_view.zig");
const quick_switcher_file = @import("layouts/overlays/quick_switcher.zig");
const ImagePipeline = @import("services/ImagePipeline.zig");
const SnapshotJob = @import("services/SnapshotJob.zig");
pub const warm_sessions_mod = @import("state/warm_sessions.zig");
const wire = ymir_client.wire;
const queue_file = @import("pages/chat/composer/queue.zig");
const Allocator = std.mem.Allocator;
const Context = titan.Context;
const Metrics = titan.Metrics;
const Timeline = ymir_client.timeline.Timeline;
const assert = std.debug.assert;

/// The sessions the sidebar keeps: one page of `project/sessions`.
/// The open views the app keeps; the oldest goes first.
pub const VIEWS_MAX: u32 = 1024;
pub const SESSION_ID_BYTES_MAX: u32 = ymir_client.client.SESSION_ID_BYTES_MAX;
/// A longer title shows its start.
pub const TITLE_BYTES_MAX: u32 = 256;
pub const WINDOW_TITLE_BYTES_MAX = "ymir — ".len + PROJECT_NAME_BYTES_MAX + " — ".len +
    TITLE_BYTES_MAX;
/// A longer item id of a shell line is not kept: Escape does not interrupt that line.
pub const ITEM_ID_BYTES_MAX: u32 = 128;
/// A longer theme name in a notice shows its start.
const THEME_NAME_BYTES_MAX = 64;
/// "Stopping…" waits this long for the run to end; then Stop sends the abort again.
const STOP_WAIT_MS: u64 = 5000;
/// A longer project name in the breadcrumb shows its start.
pub const PROJECT_NAME_BYTES_MAX: u32 = 128;

pub const Error = @import("pages/usage/usage_view.zig").Error || Allocator.Error;
pub const FrameError = Error || error{LayoutFailed};
pub const SessionsError = Allocator.Error || error{
    SessionIdTooLong,
    DuplicateSessionId,
};

pub const SessionKind = enum { existing, created };

/// The pane that takes the keys.
/// `chrome` is the title strip, the tabs and the status row: Tab walks their controls.
pub const Pane = enum(u8) { sidebar, timeline, composer, diff_view, chrome };

/// The chrome controls that one Tab walk can reach.
const CHROME_STOPS_MAX = 48;

/// Where a popup shows: `modal` floats it over the frame in a layer; `flow` puts it in the
/// frame's flow above the composer, and the timeline gives it the lines.
pub const PopupStyle = enum(u8) { modal, flow };

/// The popup of a frame; at most one shows.
pub const Popup = enum(u8) { none, card, grammars, palette, menu, mention, skills };

/// What the frame asks of the server.
pub const OlderTarget = enum { session, subagent };

pub const Intent = union(enum) {
    none,
    /// Open the session at this index of the list.
    open: u32,
    /// Fork the session at this index of the list into a writable copy.
    fork_session: u32,
    /// Re-subscribe and restart the current session when it is not in the sidebar list.
    restart_session,
    /// Fetch the next server page of the open project.
    /// Read the items before the first row of the open session or subagent tab (`session/items`).
    older_items: OlderTarget,
    /// Read the selected subagent's identity without switching the root subscription.
    subagent_read,
    /// Ask for the events of the subagent on screen after its last one (`SubagentLoad.polled`).
    subagent_poll,
    /// Make a session in the project, then open it.
    create,
    /// Leave the open session (if any) and sync Home Hub state without spawning a runner.
    open_hub,
    /// Start chat on the start view: make a session with the model and thinking level picked
    /// there, then open it (lesson 128).
    start_chat,
    /// Start worktree on the start view: create a git worktree via `x-ymir/worktree/create` and
    /// open a new chat session in it (lesson 128).
    start_worktree,
    /// Open an existing project worktree listed on the start view.
    open_worktree: u32,
    submit: wire.TurnMode,
    /// Send `direct_prompt` as a turn (`turn/start`) without touching the composer draft.
    send_prompt,
    /// Request a context summary without submitting a prompt.
    compact,
    /// Send `/compact` silently to fold the context on the next request.
    compress,
    /// Send `/ymir-continue` silently to start a turn with held mail.
    held_continue,
    /// Open the messages that wait for the user in the open session: `inbox/list`.
    held_open,
    /// Send `/continue_at <op>` silently without modifying the composer draft.
    continue_command: Continuation.Operation,
    /// Resend the user prompt at this row index for a failed turn without modifying the draft.
    retry_turn: u32,
    queue_action: queue_file.Action,
    /// Stop the wait for a late `turn/start` reply and give the prompt text back.
    leave_late_prompt,
    /// Interrupt the running shell line, else the running turn.
    interrupt,
    /// Interrupt a turn running in a specific session (current or background).
    stop_turn: u32,
    /// Answer the request of the card: `request/respond`.
    respond: card_file.Answer,
    /// The loaded skill at this palette entry leaves the session: `skills/set` off.
    remove_skill: u32,
    /// The available skill at this palette entry enters the session: `skills/set` on.
    inject_skill: u32,
    /// Load the palette's lists: `commands/list` and `model/list`.
    palette_load,
    /// The palette's choice: `settings/write` at the scope of its key.
    write_setting: palette_file.Chosen,
    /// The models level's choice for a subagent: `subagents/set_model`.
    set_subagent_model: palette_file.SubagentPick,
    /// The files for the composer's `@` word: `x-ymir/files/find`.
    find_files,
    load_diff,
    list_paths,
    read_path,
    /// The declarations for the selector of the `@` mention: `x-ymir/symbols/find`.
    find_symbols,
    /// Resolve a clicked or focused symbol chip's definition line: `x-ymir/symbols/find`.
    find_symbol_nav,
    /// The project's languages for the grammar card: `x-ymir/grammars/status`.
    grammars_status: grammar_card_file.Reason,
    /// The grammar card's queued grammars: `x-ymir/grammars/install`.
    grammars_install,
    /// The grammar card's `never`: `grammar_offer` at the project scope.
    grammars_never,
    /// The row menu's End session of the session at this index: `session/close`, which asks
    /// first when the host says why it is busy.
    end_request: u32,
    /// The End session dialog's choice (`end_taken`): `session/close` with force.
    end_session,
    /// Fetch project plans from the host: `plan/read`.
    read_plan,
    /// Cancel all pending open dialogs on a session or project change
    /// (src/gui/app_dialogs.odin:75).
    cancel_dialogs,
    /// Pause live subagent trees when quitting with Stop and save (src/gui/app_quit.odin:128).
    quit_pause_subagents,
    /// A paused subagent's menu → Resume: `subagents/resume` for `pending_resume`
    /// (src/gui/app_subagent_model.odin:177).
    subagent_resume,
    /// Fetch discard plan or resolve waiting subagent cleanups (src/gui/app_cleanup.odin:83).
    cleanup_request,
    /// Save an edited session title to the host: `session/update`.
    rename_session,
    /// Reload project session lists and subagent rosters.
    refresh_projects,
    /// ⌘N, ⌘⇧T: show the side session of the open session, forked when it has none.
    btw: @import("pages/chat/Btw.zig").Open,
    /// Return from the active `/btw` side tab to its parent Main session; the `/btw` tab stays.
    btw_leave,
    /// Close the `/btw` side tab (delete unused copy, keep used for ⌘⇧T).
    btw_close,
};

/// What a key does in the app.
pub const KeyCommand = enum(u8) {
    switch_pane,
    up,
    down,
    enter,
    new_session,
    /// The timeline follows its end again.
    follow,
    /// Copy the text of the timeline's cursor row (OSC 52 in a terminal, the system clipboard
    /// in a window).
    copy,
    /// Move the blocks of the timeline's cursor row sideways.
    left,
    right,
    /// The actions of the open script that has the timeline's cursor.
    wrap,
    show_all,
    copy_code,
};

pub const Span = struct {
    start: u32 = 0,
    len: u32 = 0,
};

pub const SessionEntry = struct {
    id: Span,
    title: Span,
    /// Fork parent session id when listed; empty when not a fork.
    parent: Span = .{},
    status: wire.SessionStatus,
    /// The last activity in seconds since 1970; 0: not known.
    active_s: i64 = 0,
    /// The session's project: an index of `App.side.projects`.
    project: u8 = 0,
    /// Writer lock status observed from local SQLite WAL (`local_store.probe_session_lock`).
    lock_status: ymir_client.local_store.LockStatus = .free,
    lock_holder_pid: ?u32 = null,
    /// Written since the user last opened it.
    unread: bool = false,
    /// The mail that waits for the user in it, from the host's list and `inbox.updated`.
    held_mail: u32 = 0,
    failed: bool = false,
    fail_bytes: [160]u8 = undefined,
    fail_len: u8 = 0,
    waiting_bytes: [160]u8 = undefined,
    waiting_len: u8 = 0,
    waiting_is_ask: bool = false,
    has_btw: bool = false,
    has_oracle: bool = false,
    oracle_status: sidebar.RowStatus = .idle,
    oracle_title_bytes: [160]u8 = undefined,
    oracle_title_len: u8 = 0,
    oracle_desc_bytes: [256]u8 = undefined,
    oracle_desc_len: u16 = 0,

    pub fn fail_msg(entry: *const SessionEntry) []const u8 {
        return entry.fail_bytes[0..entry.fail_len];
    }

    pub fn set_fail_msg(entry: *SessionEntry, msg: []const u8) void {
        const kept = markdown.clip_utf8(msg, entry.fail_bytes.len);
        @memcpy(entry.fail_bytes[0..kept.len], kept);
        entry.fail_len = @intCast(kept.len);
    }

    pub fn waiting_prompt(entry: *const SessionEntry) []const u8 {
        return entry.waiting_bytes[0..entry.waiting_len];
    }

    pub fn set_waiting_prompt(entry: *SessionEntry, msg: []const u8, is_ask: bool) void {
        const kept = markdown.clip_utf8(msg, entry.waiting_bytes.len);
        @memcpy(entry.waiting_bytes[0..kept.len], kept);
        entry.waiting_len = @intCast(kept.len);
        entry.waiting_is_ask = is_ask;
    }

    pub fn oracle_title(entry: *const SessionEntry) []const u8 {
        return entry.oracle_title_bytes[0..entry.oracle_title_len];
    }

    pub fn oracle_desc(entry: *const SessionEntry) []const u8 {
        return entry.oracle_desc_bytes[0..entry.oracle_desc_len];
    }

    pub fn set_oracle(entry: *SessionEntry, title: []const u8, desc: []const u8) void {
        const t = markdown.clip_utf8(title, entry.oracle_title_bytes.len);
        @memcpy(entry.oracle_title_bytes[0..t.len], t);
        entry.oracle_title_len = @intCast(t.len);
        const d = markdown.clip_utf8(desc, entry.oracle_desc_bytes.len);
        @memcpy(entry.oracle_desc_bytes[0..d.len], d);
        entry.oracle_desc_len = @intCast(d.len);
    }
};

pub const SubagentLoad = struct {
    id: ?subagent_tabs.RunId = null,
    state: subagent_tabs.Load = .loading,
    /// Read from its run folder: no runner on the host sends its events, so the tab asks for
    /// the events after its last one (`follow_subagent_run`).
    polled: bool = false,
    /// When the next ask is due, in frame ms; 0: not set yet.
    poll_ms: u64 = 0,
    /// The ask after the subagent's end went out: its last events are in.
    end_read: bool = false,
};

/// Staged state for an in-flight asynchronous palette refresh.
/// Tracks a monotonic generation and session identity so duplicate requests dedupe cleanly
/// and stale or out-of-order replies after a session or project switch are discarded.
pub const PaletteLoad = struct {
    pub const CorePending = bitpack struct(u8) {
        commands: bool = false,
        models: bool = false,
        schema: bool = false,
        _pad: u5 = 0,

        pub fn any(self: CorePending) bool {
            return self.commands or self.models or self.schema;
        }
    };

    pub const ExtraPending = bitpack struct(u8) {
        providers: bool = false,
        settings: bool = false,
        model_tools: bool = false,
        context: bool = false,
        auto_skill: bool = false,
        policy_log: bool = false,
        _pad: u2 = 0,

        pub fn any(self: ExtraPending) bool {
            return self.providers or self.settings or self.model_tools or
                self.context or self.auto_skill or self.policy_log;
        }
    };

    generation: u64 = 0,
    active_generation: u64 = 0,
    project_catalog_gen: u64 = 0,
    session: ?session_views.Id = null,
    core_pending: CorePending = .{},
    extra_pending: ExtraPending = .{},
    core_applied: bool = false,
    core_any_ok: bool = false,
    commands_failed: bool = false,
    stage_arena: ?std.heap.ArenaAllocator = null,
    commands: wire.CommandsListResult = .{},
    models: wire.ModelListResult = .{},
    settings: []const wire.SettingSchema = &.{},

    pub fn deinit(self: *PaletteLoad) void {
        self.clear_stage();
    }

    pub fn clear_stage(self: *PaletteLoad) void {
        if (self.stage_arena) |*arena| arena.deinit();
        self.stage_arena = null;
        self.commands = .{};
        self.models = .{};
        self.settings = &.{};
    }

    /// Invalidates any in-flight refresh and frees its staged replies.
    pub fn cancel(self: *PaletteLoad) void {
        self.generation +%= 1;
        if (self.generation == 0) self.generation = 1;
        self.active_generation = 0;
        self.session = null;
        self.core_pending = .{};
        self.extra_pending = .{};
        self.core_applied = false;
        self.core_any_ok = false;
        self.commands_failed = false;
        self.clear_stage();
    }

    pub fn in_flight(self: *const PaletteLoad) bool {
        return self.active_generation != 0 and
            (self.core_pending.any() or self.extra_pending.any());
    }

    pub fn in_flight_for(self: *const PaletteLoad, session_id: []const u8) bool {
        if (!self.in_flight()) return false;
        const owner = self.session orelse return false;
        return std.mem.eql(u8, owner.text(), session_id);
    }

    pub fn matches(self: *const PaletteLoad, session_id: []const u8, gen: u64) bool {
        if (self.active_generation == 0 or self.active_generation != gen) return false;
        const owner = self.session orelse return false;
        return std.mem.eql(u8, owner.text(), session_id);
    }

    pub fn begin(self: *PaletteLoad, gpa: Allocator, session_id: []const u8) u64 {
        self.cancel();
        self.active_generation = self.generation;
        self.session = session_views.Id.of(session_id);
        self.stage_arena = std.heap.ArenaAllocator.init(gpa);
        return self.active_generation;
    }

    pub fn finish_if_idle(self: *PaletteLoad) void {
        if (!self.core_pending.any() and !self.extra_pending.any()) {
            self.active_generation = 0;
            self.session = null;
            self.clear_stage();
        }
    }
};

/// How often a subagent tab asks for the new events of a run read from its run folder.
pub const SUBAGENT_POLL_MS: u64 = 1000;

pub const RowStatus = enum(u8) { idle, running, waiting, failed };
pub const CloseOutcome = enum(u8) { closed, switched, kept_empty, blocked, not_open };

pub const AUTO_SKILLS_MAX: u32 = 32;
pub const SKILL_NAME_BYTES_MAX: u32 = 64;
pub const KICKOFF_BYTES_MAX: u32 = 4096;
pub const SESSION_NAMES_MAX: u32 = 64;

pub const SessionName = struct {
    id: session_views.Id,
    name_bytes: [TITLE_BYTES_MAX]u8 = undefined,
    name_len: u16 = 0,

    pub fn name(entry: *const SessionName) []const u8 {
        return entry.name_bytes[0..entry.name_len];
    }
};

pub const AutoSkill = struct {
    bytes: [SKILL_NAME_BYTES_MAX]u8 = undefined,
    len: u8 = 0,

    pub fn text(skill: *const AutoSkill) []const u8 {
        return skill.bytes[0..skill.len];
    }
};

pub const PendingSymbolNav = struct {
    path_bytes: [mention_file.PATH_BYTES_MAX]u8 = undefined,
    path_len: u16 = 0,
    symbol_bytes: [mention_file.QUERY_BYTES_MAX]u8 = undefined,
    symbol_len: u16 = 0,

    pub fn path(nav: *const PendingSymbolNav) []const u8 {
        return nav.path_bytes[0..nav.path_len];
    }

    pub fn symbol(nav: *const PendingSymbolNav) []const u8 {
        return nav.symbol_bytes[0..nav.symbol_len];
    }
};

const SYMBOL_LINES_MAX = 128;

const SymbolLineEntry = struct {
    path_bytes: [mention_file.PATH_BYTES_MAX]u8 = undefined,
    path_len: u16 = 0,
    symbol_bytes: [mention_file.QUERY_BYTES_MAX]u8 = undefined,
    symbol_len: u16 = 0,
    line: u32 = 0,
};

const SymbolLineCache = struct {
    entries: [SYMBOL_LINES_MAX]SymbolLineEntry = undefined,
    count: u16 = 0,
    next_slot: u16 = 0,

    fn put(cache: *SymbolLineCache, path_name: []const u8, sym_name: []const u8, line: u32) void {
        if (line == 0 or path_name.len == 0 or sym_name.len == 0) return;
        if (path_name.len > mention_file.PATH_BYTES_MAX or
            sym_name.len > mention_file.QUERY_BYTES_MAX) return;
        for (cache.entries[0..cache.count]) |*entry| {
            if (entry.path_len == path_name.len and entry.symbol_len == sym_name.len and
                std.mem.eql(u8, entry.path_bytes[0..entry.path_len], path_name) and
                std.mem.eql(u8, entry.symbol_bytes[0..entry.symbol_len], sym_name))
            {
                entry.line = line;
                return;
            }
        }
        const slot = cache.next_slot;
        var entry: SymbolLineEntry = .{ .line = line };
        @memcpy(entry.path_bytes[0..path_name.len], path_name);
        entry.path_len = @intCast(path_name.len);
        @memcpy(entry.symbol_bytes[0..sym_name.len], sym_name);
        entry.symbol_len = @intCast(sym_name.len);
        cache.entries[slot] = entry;
        if (cache.count < SYMBOL_LINES_MAX) cache.count += 1;
        cache.next_slot = (slot + 1) % SYMBOL_LINES_MAX;
    }

    fn find(cache: *const SymbolLineCache, path_name: []const u8, sym_name: []const u8) ?u32 {
        for (cache.entries[0..cache.count]) |*entry| {
            if (entry.line == 0) continue;
            if (entry.symbol_len != sym_name.len or
                !std.mem.eql(u8, entry.symbol_bytes[0..entry.symbol_len], sym_name)) continue;
            if (path_name.len == 0 or (entry.path_len == path_name.len and
                std.mem.eql(u8, entry.path_bytes[0..entry.path_len], path_name)))
            {
                return entry.line;
            }
        }
        return null;
    }
};

/// In-flight non-blocking `turn/start` RPC tracked across frames so sending never stalls UI.
pub const PendingTurnStart = struct {
    request_id: i64 = 0,
    session: session_views.Id = undefined,
    mode: wire.TurnMode = .queue,
    from_composer: bool = true,
    local_key: queue_file.Key = .none,
    /// The reply is past its first deadline: the user can stop the wait.
    late: bool = false,
    wire_text: std.ArrayList(u8) = .empty,
    raw_text: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *PendingTurnStart, gpa: Allocator) void {
        self.wire_text.deinit(gpa);
        self.raw_text.deinit(gpa);
    }
};

pub const App = struct {
    gpa: Allocator,
    host_status: @import("layouts/shell/HostStatus.zig") = .{},
    sessions: std.ArrayList(SessionEntry) = .empty,
    /// The ids and the titles of `sessions`.
    store: std.ArrayList(u8) = .empty,
    /// The sidebar's cursor.
    selected: u32 = 0,
    // Most recently opened first. Unvisited entries hold restored subagent orders.
    views: std.ArrayList(@import("state/session_views.zig").View) = .empty,
    order_pending: bool = false,
    new_draft_key: []const u8 = "",
    current_bytes: [SESSION_ID_BYTES_MAX]u8 = undefined,
    current_len: u32 = 0,
    /// Bounded Back/Forward navigation stack across sessions and Home Hub (F-02.5).
    nav_history: NavHistory = .{},
    /// Owned prefix from the current subscription; the session list's title takes priority.
    crumb_title_bytes: [TITLE_BYTES_MAX]u8 = undefined,
    crumb_title_len: u32 = 0,
    crumb_menu: crumb_menu_file.Menu = .{},
    title_drag: title_strip.Drag = .{},
    subagents: subagent_tabs.Tabs,
    subagent_profiles: @import("pages/settings/SubagentProfiles.zig"),
    terminals: @import("pages/terminal/TerminalTabs.zig") = .{},
    storage_page: @import("pages/settings/StoragePage.zig") = .{},
    usage_page: @import("pages/usage/UsagePage.zig") = .{},
    /// The utility pages that the user popped out to tabs of the center, for this frame.
    page_tabs: page_tabs.Frame = .{},
    start_worktree: start_view.WorktreePrompt = .{},
    quick_switcher: quick_switcher_file.QuickSwitcher = .{},
    session_search: SessionSearch = .{},
    tz_offset_s: ?i64 = null,
    local_time: bool = false,
    masked_hash: u64 = 0,
    subagents_cleanup_s: i32 = @as(@import("state/state.zig").Settings, .{}).subagents_cleanup_s,
    /// At most this many subagents run at once: the note of a queued subagent names it.
    subagents_max: i32 = @as(@import("state/state.zig").Settings, .{}).subagents_max,
    subagents_max_session: i32 =
        @as(@import("state/state.zig").Settings, .{}).subagents_max_session,
    /// `subagents_max` and `subagents_max_session` as the link last sent them to the host
    /// (`x-ymir/subagents/limits`); `started`: sent once on this link.
    limits_sync: struct { global: i32 = 0, session: i32 = 0, started: bool = false } = .{},
    subagents_extra: i32 = @as(@import("state/state.zig").Settings, .{}).subagents_extra,
    subagent_quota_confirm: i32 =
        @as(@import("state/state.zig").Settings, .{}).subagent_quota_confirm,
    quit_subagents: @import("state/state.zig").QuitSubagents = .ask,
    prewalk: bool = false,
    /// The subagent whose own session fills `subagent_timeline`, and how far its read came.
    subagent_load: SubagentLoad = .{},
    /// The live recorded-edit counts of the subagents for their sidebar rows.
    subagent_diff: @import("pages/chat/subagents/SubagentDiff.zig") = .{},
    /// The timeline of the subagent on screen, read only.
    subagent_timeline: Timeline,
    subagent_view: timeline_view.View = .{},
    subagent_cache: subagent_tabs.SubagentViewCache = .{},
    panel_keep: subagent_tabs.PanelKeep = .{},
    main_expanded: subagent_tabs.ExpandedSet = .empty,
    subagent_expanded: subagent_tabs.ExpandedSet = .empty,
    subs_poll: subagent_tabs.PollCadence = .{},
    ui_state: state_file.State = state_file.defaults(.{}),
    pending_rename_id: ?subagent_tabs.RunId = null,
    /// The subagent that the sidebar menu's Resume wakes.
    pending_resume: ?subagent_tabs.RunId = null,
    pending_rename_title: [TITLE_BYTES_MAX]u8 = undefined,
    pending_rename_len: u16 = 0,
    /// Which side cards show (Cmd+B, Cmd+D and the title strip's toggles).
    panels: frame_layout.Panels = .{},
    /// The page tree, from the first frame on.
    pages: ?*@import("legacy.zig").Pages = null,
    /// Where each panel docks: the tree that the cards row draws.
    dock: dock_file.Tree = .default,
    /// The dock tree before the last Reset or Load layout: Undo in its notice takes it back.
    dock_undo: dock_file.Tree = .default,
    /// The areas of the tree's nodes in the last frame: the drop targets of a dragged tab.
    dock_placed: frame_layout.Placed = .{},
    /// A side had the room of the chat card in the last frame (a narrow window).
    chat_covered: bool = false,
    /// The split ratio at the start of a dock divider drag.
    dock_grab_ratio: f32 = 0.5,
    /// The handle that drags each panel (a tab, or the sidebar's top edge), by its id.
    dock_handles: std.EnumArray(dock_file.Item, titan.Id) = .initFill(.none),
    /// The sidebar card's top edge, which drags the sidebar panel.
    dock_edge: titan.Id = .none,
    /// The saved last tree was taken at the first frame.
    dock_restored: bool = false,
    /// The main window's top left corner on the desktop: a drop outside the window opens a
    /// floating window there. The GUI sets it before each frame; tests leave it at zero.
    window_origin: titan.event.Point = .{ .x = 0, .y = 0 },
    /// The main frame's size, for a drag from a floating window over the main window.
    dock_main_size: titan.metrics.Size = .{ .width = 0, .height = 0 },
    /// Where each floating window placed its nodes in its last frame.
    dock_float_placed: [dock_file.FLOATS_MAX]frame_layout.Placed = @splat(.{}),
    /// A tab dragged from a floating window over the main window: the main frame shows the
    /// drop hints and takes the drop.
    dock_foreign: ?DockForeign = null,
    /// A floating window's frame changed what the main window shows: it draws again.
    dock_redraw: bool = false,
    /// The project folder's name for the breadcrumb.
    project_bytes: [PROJECT_NAME_BYTES_MAX]u8 = undefined,
    project_root_bytes: [std.fs.max_path_bytes]u8 = undefined,
    project_root_len: u16 = 0,
    no_project_root_bytes: [std.fs.max_path_bytes]u8 = undefined,
    no_project_root_len: u16 = 0,
    hub_left_session_bytes: [SESSION_ID_BYTES_MAX]u8 = undefined,
    hub_left_session_len: u8 = 0,
    folder_picker_requested: bool = false,
    project_len: u8 = 0,
    focus: Pane = .sidebar,
    /// The local receiver sets a path only for a session with a file.
    session_path: [4096]u8 = undefined,
    session_path_len: u32 = 0,
    session_path_checked: bool = false,
    /// The open session's timeline.
    timeline: Timeline,
    view: timeline_view.View = .{},
    /// When Stop sent the abort; null: none. "Stopping…" shows until the run ends or
    /// `STOP_WAIT_MS` pass.
    stopping_ms: ?u64 = null,
    composer: composer_file.Composer = .{},
    images: ImagePipeline = .empty,
    image_viewport_id: titan.Id = .none,
    queues: queue_file.Sessions = .{},
    pending: queue_file.Queue = .{},
    side: sidebar.Side,
    popup_style: PopupStyle = .modal,
    card: card_file.Card = .{},
    ask_open: bool = false,
    ask_restore_composer: bool = false,
    palette: palette_file.Palette = .{},
    settings_window: SettingsWindow = .{},
    client_settings: @import("pages/settings/SettingsPages.zig").ClientSettings = .{},
    hidden_projects: state_file.StringList = .empty,
    hidden_status: state_file.StringList = .empty,
    auto_skills: state_file.StringList = .empty,
    auto_skills_project: std.array_hash_map.String(state_file.StringList) = .empty,
    install_skills: @import("layouts/overlays/InstallSkills.zig") = .{},
    sandbox_view: @import("pages/settings/SandboxView.zig") = .{},
    code_checks: @import("services/CodeChecks.zig") = .{},
    /// Rebuild & reload: the build in the source folder and the restart it asks.
    rebuild: @import("services/Rebuild.zig") = .{},
    /// The /btw side session of the last session that asked one.
    btw: @import("pages/chat/Btw.zig") = .{},
    /// Only a change in Settings is saved; a startup flag is temporary.
    chat_rich_blocks_changed: bool = false,
    shadows: bool = true,
    reduce_motion: ?bool = null,
    system_reduce_motion: ?bool = null,
    reduce_motion_changed: bool = false,
    status_format: settings_file.StatusFormat = .{},
    spacing: @import("layouts/shell/spacing.zig") = .{},
    fonts: @import("pages/settings/FontSettings.zig") = .{},
    ui_font: i32 = @import("layouts/shell/spacing.zig").UI_FONT_DEFAULT,
    code_font: i32 = @import("layouts/shell/spacing.zig").CODE_FONT_DEFAULT,
    menu: slash_menu_file.SlashMenu = .{},
    mention: mention_file.Menu = .{},
    skills: skills_menu_file.SkillsMenu = .{},
    /// The card of the skills popup that the status row's "Skills (N)" opens; none before it
    /// was drawn.
    skills_card: titan.Id = .none,
    grammars: grammar_card_file.GrammarCard = .{},
    status: status_file.Status = .{},
    continuation: Continuation = .{},
    /// True while a session switch is in flight.
    switching: bool = false,
    /// True once the current session has received its initial snapshot or first event.
    session_up: bool = false,
    /// True while waiting for a prompt/steer or queue-clear reply on the current session.
    prompt_wait: bool = false,
    clear_wait: bool = false,
    /// True when the active session's runner exited without a running turn.
    agent_exited: bool = false,
    /// Monotonic view clock (ms) for strict MRU timestamps in `views`.
    view_clock_ms: u64 = 0,
    /// The wall clock in Unix milliseconds, set before each frame; 0: unknown. A subagent's
    /// `ended_ms` is wall time, so its cleanup can count the time the app was closed.
    wall_ms: i64 = 0,
    /// Most recently closed session id (for Undo/reopen).
    last_closed: ?session_views.Id = null,
    /// Configured automatic skills for this project, injected once the session catalog loads.
    session_auto_skills: [AUTO_SKILLS_MAX]AutoSkill = undefined,
    auto_skills_len: u8 = 0,
    auto_skills_checked: bool = false,
    auto_skills_guard: u8 = 0,
    /// Deferred initial prompt for a newly started session.
    kickoff_bytes: [KICKOFF_BYTES_MAX]u8 = undefined,
    kickoff_len: u16 = 0,
    /// Deferred send given while starting, switching, or awaiting a reply.
    held_send: ?wire.TurnMode = null,
    held_send_session: ?session_views.Id = null,
    /// Local session renames (take priority over sidebar title in `header_title`).
    session_names: [SESSION_NAMES_MAX]SessionName = undefined,
    session_names_len: u8 = 0,
    /// Header ⋯ button id when its session action menu is open.
    header_session_menu_id: titan.Id = .none,
    /// The item of the last shell line this app sent, for Escape.
    shell_item_bytes: [ITEM_ID_BYTES_MAX]u8 = undefined,
    shell_item_len: u8 = 0,
    /// Keep a failed draft setting write ahead of the first prompt on retry.
    pin_draft_settings: bool = false,
    /// Launch access mode kept in memory when pre-session project scope refuses to widen policy.
    draft_mode: ?status_file.Mode = null,
    intent: Intent = .none,
    /// The box of each pane in the last frame (`.none`: not drawn): a left press on a pane
    /// gives it the keys.
    launcher_button: titan.Id = .none,
    launcher_menu: titan.Id = .none,
    pane_ids: std.EnumArray(Pane, titan.Id) = .initFill(.none),
    /// The chrome controls of the last frame, in the Tab order.
    chrome_stops: [CHROME_STOPS_MAX]titan.Id = @splat(.none),
    chrome_stop_count: u8 = 0,
    /// The pane that had the keys when the open overlay took them; null: no overlay is open.
    overlay_pane: ?Pane = null,
    /// The theme the context has; null: the app set none yet.
    contrast: i32 = 100,
    window_themes: @import("pages/settings/WindowThemes.zig") = .{},
    theme_preview_shown: bool = false,
    theme_shown: ?titan.themes.ThemeId = null,
    contrast_shown: i32 = 100,
    /// The last frame showed a modal popup (the card or the palette in a layer): its box is
    /// in the last layout and keeps the presses from the panes under it.
    modal_shown: bool = false,
    /// The right pane's Changes view, and the toasts at the frame's bottom right.
    diff: diff_view.DiffView,
    git: git_panel.Panel,
    /// Per-session preserved surface, DiffView keep, and Git panel keep.
    session_panel_keeps: std.ArrayList(SessionPanelKeep) = .empty,
    /// The kept diff choices of the view just put on screen, for its next diff load.
    diff_put: ?DiffPut = null,
    /// Pending VCS RPC action emitted by `git` for the host/client layer to execute.
    pending_git_action: ?git_panel.Action = null,
    open_details: ?session_views.Id = null,
    /// The session a sidebar open subscribed to; it shows when the subscribe reply comes.
    opening: ?session_views.Id = null,
    /// The `/btw` session whose close waits until another session shows (`link.btw_close`).
    btw_closing: ?session_views.Id = null,
    /// The decode of the subscribe reply of `opening`, off the UI thread.
    snapshot_job: ?SnapshotJob = null,
    /// Bounded LRU cache of recent session timelines and 150 ms cold-switch hold state.
    warm_sessions: warm_sessions_mod.Pool,
    open_palette_due: bool = false,
    /// Host advertises `queue/update`: server owns queue ordering, mode changes, and move.
    queue_update: bool = false,
    remote_edit: RemoteEdit = .{},
    /// The skills popover opened: its list is read again.
    skills_refresh_due: bool = false,
    palette_load: PaletteLoad = .{},
    subagents_refresh_due: bool = false,
    subagent_event_epoch: u64 = 0,
    diff_pending: bool = false,
    diff_focus_refresh_ms: u64 = 0,
    /// The last Git answer of each project, held against the first answer back there.
    /// The file of a turn card row to open when the turn's recorded edits arrive.
    turn_reveal_bytes: [markdown.SourceTarget.PATH_BYTES_MAX]u8 = undefined,
    turn_reveal_len: u16 = 0,
    files: @import("pages/files/files_view.zig") = .{},
    /// Cached 1-based definition lines from `x-ymir/symbols/find` for symbol-chip jumps.
    symbol_lines: SymbolLineCache = .{},
    /// Pending symbol-chip navigation waiting on `x-ymir/symbols/find`.
    pending_symbol_nav: ?PendingSymbolNav = null,
    /// Whether paths name files of the session's project (`x-ymir/fs/exists`).
    paths: @import("state/PathCache.zig") = .{},
    pulls: @import("pages/source_control/PullRequests.zig") = .{},
    plan: plan_view_file.PlanView = .{},
    requests: requests_view_file.RequestsView = .{},
    plan_popup: plan_popup_file.PopupState = .{},
    toasts: toasts_file.Toasts = .{},
    cache_watch: toasts_file.CacheWatch = .{},
    spend: spend_watch.SpendWatch = .{},
    end_session: EndSession = .{},
    drafts_dialog: DraftsDialog = .{},
    /// The session that the End session dialog chose, for the `end_session` intent.
    end_taken: ?EndSession.Taken = null,
    held_mail: HeldMail = .{},
    /// Pending session ID requested by "Export as Markdown" in the sidebar context menu.
    session_export_pending: ?session_views.Id = null,
    /// Optional `before_item` id carried by `Intent.fork_session` for per-message Fork here.
    fork_before_item_bytes: [96]u8 = undefined,
    fork_before_item_len: u8 = 0,
    quit_dialog: QuitDialog = .{},
    layout_dialog: LayoutDialog = .{},
    profiler: profiler_view.ProfilerView = .{},
    workflows: workflows_page.Studio = .{},
    debug_overlay: bool = false,
    debug_stats: frame_layout.DebugStats = .{},
    pending_dock_command: palette_file.CommandHook = .none,
    quit_subagents_changed: bool = false,
    /// True when attached to a remote server: quit forces Keep (src/gui/app_quit.odin:34).
    remote_host: bool = false,
    /// Subagent cleanup modal (src/gui/app_cleanup.odin).
    cleanup: CleanupDialog = .{},
    cleanup_pending: ?CleanupDialog.PendingRequest = null,
    /// Pending dialog cancellations queued on session/project switch (src/gui/app_dialogs.odin:75).
    pending_dialog_cancels: dialogs_file.PendingCancels = .{},
    /// Session attention watcher and throttled alert state (src/gui/app_dialogs.odin:522-609).
    notify_watch: dialogs_file.NotifyWatch = .{},
    alert_state: dialogs_file.AlertState = .{},
    notify_mode: state_file.NotifyMode = .flash,
    pending_alert: ?dialogs_file.AlertNotice = null,
    /// Count of settled turns observed on the open session for `notify_step`.
    notify_settled: u64 = 0,
    notify_was_busy: bool = false,
    /// Pending undo action that needs host/state persistence outside App.
    pending_undo: ?toasts_file.Action = null,
    /// Subagent bar planner popup toggle state (src/gui/app_dialogs.odin:253).
    subagent_plan_popup_open: bool = false,
    /// The right pane covers the frame (its expand button, Shift+Escape).
    panel_maxed: bool = false,
    subagent_bar_bottom: bool = false,
    /// The subagent bar's height in the last layout (pixels); null: not measured yet.
    subagent_bar_height: ?f32 = null,
    /// Pinned workflow opening block height and script expand state.
    workflow_opening: workflow_opening.State = .{},
    /// Interactive live workflow run monitor state (pixel mode).
    live_workflow_run: workflows_page.live_run_view.State = .{},
    /// Standalone prompt text queued by `Intent.send_prompt` (e.g., Diff comment Prompt).
    direct_prompt: std.ArrayList(u8) = .empty,

    pub const SESSION_PANEL_KEEPS_MAX = 64;
    /// The timeline capacity a session switch keeps for the next session; past it the switch
    /// frees the buffers, so a large session left for a small one does not stay resident (its
    /// text can reach `timeline.TEXT_BYTES_MAX`). A session of about a thousand rows fits; a
    /// larger one grows them again as it loads.
    pub const TIMELINE_ROWS_KEPT: u32 = 1024;
    pub const TIMELINE_STORE_BYTES_KEPT: u32 = 1024 * 1024;
    pub const TIMELINE_SPANS_KEPT: u32 = 16 * 1024;
    /// The panel choices of a session's own view, or of a subagent view by its id.
    const SessionPanelKeep = struct {
        session: session_views.Id,
        right_item: ?dock_file.Item = null,
        choices: timeline_view.Choices = .{},
        terminal: ?@import("pages/terminal/TerminalTabs.zig").Id = null,
        surface: diff_view.Surface = .diff,
        diff: diff_view.PanelKeep = .{},
        git: git_panel.Keep = .{},
        file: FileKeep = .{},
    };

    /// A view's opened file tab and whether it is on screen: each view has its own surface
    /// tabs (src/gui/app_surfaces.odin:13).
    const FileKeep = struct {
        len: u16 = 0,
        bytes: [markdown.SourceTarget.PATH_BYTES_MAX]u8 = undefined,
        shown: bool = false,
        first_row: u32 = 0,
        scroll_x: f32 = 0,
        active_line: ?u32 = null,
        find_shown: bool = false,
        find_query_len: u32 = 0,
        find_query: [@import("pages/diff/diff_find.zig").QUERY_BYTES_MAX]u8 = undefined,
    };

    const DiffPut = struct {
        view: session_views.Id,
        keep: diff_view.PanelKeep,
    };

    pub fn init(gpa: Allocator) App {
        return .{
            .gpa = gpa,
            .timeline = .init(gpa),
            .subagent_timeline = .init(gpa),
            .warm_sessions = .init(gpa),
            .diff = .{ .gpa = gpa },
            .git = .init(gpa),
            .subagents = .init(gpa),
            .subagent_profiles = .init(gpa),
            .side = .init(gpa),
        };
    }

    pub const RemoteEdit = struct {
        pub const OwnedImage = struct {
            mime_type: []u8,
            base64: []u8,
            name: []u8,

            pub fn deinit(img: OwnedImage, gpa: Allocator) void {
                gpa.free(img.mime_type);
                gpa.free(img.base64);
                gpa.free(img.name);
            }
        };

        active: bool = false,
        mode: wire.TurnMode = .queue,
        before_id: std.ArrayList(u8) = .empty,
        original: std.ArrayList(u8) = .empty,
        images: std.ArrayList(OwnedImage) = .empty,

        pub fn before_slice(edit: *const RemoteEdit) ?[]const u8 {
            return if (edit.before_id.items.len > 0) edit.before_id.items else null;
        }

        pub fn reserve(
            edit: *RemoteEdit,
            gpa: Allocator,
            before_len: usize,
            original_len: usize,
        ) Allocator.Error!void {
            try edit.before_id.ensureTotalCapacity(gpa, before_len);
            try edit.original.ensureTotalCapacity(gpa, original_len);
        }

        pub fn begin_reserved(
            edit: *RemoteEdit,
            mode: wire.TurnMode,
            before: []const u8,
            original: []const u8,
        ) void {
            edit.original.clearRetainingCapacity();
            edit.original.appendSliceAssumeCapacity(original);
            edit.before_id.clearRetainingCapacity();
            edit.before_id.appendSliceAssumeCapacity(before);
            edit.mode = mode;
            edit.active = true;
        }

        pub fn set_images(
            edit: *RemoteEdit,
            gpa: Allocator,
            imgs: []const wire.Image,
        ) Allocator.Error!void {
            edit.clear_images(gpa);
            if (imgs.len == 0) return;
            try edit.images.ensureTotalCapacity(gpa, imgs.len);
            for (imgs) |img| {
                const mime = try gpa.dupe(u8, img.mime_type);
                errdefer gpa.free(mime);
                const b64 = try gpa.dupe(u8, img.base64);
                errdefer gpa.free(b64);
                const name = try gpa.dupe(u8, img.name);
                errdefer gpa.free(name);
                edit.images.appendAssumeCapacity(.{
                    .mime_type = mime,
                    .base64 = b64,
                    .name = name,
                });
            }
        }

        pub fn merge_images(
            edit: *const RemoteEdit,
            arena: Allocator,
            existing: ?[]const wire.Image,
        ) Allocator.Error!?[]const wire.Image {
            if (edit.images.items.len == 0) return existing;
            const prev = existing orelse &.{};
            const out = try arena.alloc(wire.Image, edit.images.items.len + prev.len);
            for (edit.images.items, 0..) |img, idx| {
                out[idx] = .{
                    .mime_type = try arena.dupe(u8, img.mime_type),
                    .base64 = try arena.dupe(u8, img.base64),
                    .name = try arena.dupe(u8, img.name),
                };
            }
            @memcpy(out[edit.images.items.len..], prev);
            return out;
        }

        fn clear_images(edit: *RemoteEdit, gpa: Allocator) void {
            for (edit.images.items) |img| img.deinit(gpa);
            edit.images.clearRetainingCapacity();
        }

        pub fn clear(edit: *RemoteEdit, gpa: Allocator) void {
            edit.active = false;
            edit.before_id.clearRetainingCapacity();
            edit.original.clearRetainingCapacity();
            edit.clear_images(gpa);
        }

        pub fn deinit(edit: *RemoteEdit, gpa: Allocator) void {
            edit.before_id.deinit(gpa);
            edit.original.deinit(gpa);
            edit.clear_images(gpa);
            edit.images.deinit(gpa);
        }
    };

    /// Allocates and initializes an `App` on the heap so callers keep it off the call stack.
    pub noinline fn create(gpa: Allocator) Allocator.Error!*App {
        const app = try gpa.create(App);
        app.* = .{
            .gpa = gpa,
            .timeline = .init(gpa),
            .subagent_timeline = .init(gpa),
            .warm_sessions = .init(gpa),
            .diff = .{ .gpa = gpa },
            .git = .init(gpa),
            .subagents = .init(gpa),
            .subagent_profiles = .init(gpa),
            .side = .init(gpa),
        };
        return app;
    }

    /// Deinitializes and frees an `App` allocated with `create`.
    pub fn destroy(app: *App) void {
        const gpa = app.gpa;
        app.deinit();
        gpa.destroy(app);
    }

    pub fn deinit(app: *App) void {
        if (app.pages) |pages| pages.destroy(app.gpa);
        app.held_mail.deinit();
        if (app.snapshot_job) |*job| job.deinit();
        app.warm_sessions.deinit();
        for (app.views.items) |*view| view.deinit(app.gpa);
        app.views.deinit(app.gpa);
        for (app.session_panel_keeps.items) |*entry| entry.choices.deinit(app.gpa);
        app.session_panel_keeps.deinit(app.gpa);
        app.gpa.free(app.new_draft_key);
        app.diff.clear();
        app.git.deinit();
        app.sessions.deinit(app.gpa);
        app.store.deinit(app.gpa);
        app.timeline.deinit();
        app.subagent_timeline.deinit();
        app.subagent_view.deinit(app.gpa);
        app.subagent_cache.deinit(app.gpa);
        app.panel_keep.deinit(app.gpa);
        app.main_expanded.deinit(app.gpa);
        app.subagent_expanded.deinit(app.gpa);
        app.ui_state.deinit(app.gpa);
        app.card.deinit();
        app.view.deinit(app.gpa);
        app.queues.deinit(app.gpa);
        app.pending.deinit(app.gpa);
        app.remote_edit.deinit(app.gpa);
        app.direct_prompt.deinit(app.gpa);
        app.composer.deinit(app.gpa);
        app.images.deinit(app.gpa);
        app.paths.deinit(app.gpa);
        app.files.deinit(app.gpa);
        app.pulls.deinit();
        app.plan.deinit(app.gpa);
        app.requests.deinit(app.gpa);
        app.plan_popup.deinit(app.gpa);
        app.sandbox_view.deinit(app.gpa);
        app.settings_window.deinit(app.gpa);
        app.usage_page.deinit();
        app.profiler.deinit();
        app.workflows.deinit(app.gpa);
        app.install_skills.deinit(app.gpa);
        state_file.free_list(app.gpa, &app.hidden_projects);
        state_file.free_list(app.gpa, &app.hidden_status);
        state_file.free_list(app.gpa, &app.auto_skills);
        var auto_it = app.auto_skills_project.iterator();
        while (auto_it.next()) |entry| {
            app.gpa.free(entry.key_ptr.*);
            state_file.free_list(app.gpa, entry.value_ptr);
        }
        app.auto_skills_project.deinit(app.gpa);
        app.subagents.deinit();
        app.subagent_profiles.deinit();
        app.side.deinit(app.gpa);
        app.fonts.deinit(app.gpa);
        app.code_checks.deinit();
        app.terminals.deinit(app.gpa);
        app.window_themes.deinit(app.gpa);
        app.palette_load.deinit();
        app.palette.deinit(app.gpa);
        app.mention.deinit(app.gpa);
        app.* = undefined;
    }

    pub fn files_session(app: *const App) ?[]const u8 {
        if (app.active_subagent_tab()) |tab| return app.subagent_tab_id(tab);
        return app.current();
    }

    pub fn subagent_count(app: *const App) u32 {
        return app.subagents.count;
    }

    pub fn subagent_label(app: *const App, index: u32) []const u8 {
        std.debug.assert(index < app.subagent_count());
        const identity = &app.subagents.identities[index];
        if (identity.display_len > 0) return identity.display[0..identity.display_len];
        const id = app.subagents.session_id(index);
        const name = if (identity.name_len) |len| blk: {
            if (len > 0) break :blk identity.name[0..len];
            break :blk if (app.find_session(id)) |session| app.session_title(session) else "";
        } else if (app.find_session(id)) |session|
            app.session_title(session)
        else
            "";
        if (name.len > 0 and !std.mem.eql(u8, name, id)) return name;
        const plan_len = app.subagents.plan_lengths[index];
        if (plan_len > 0) return app.subagents.plan_labels[index][0..plan_len];
        return "Unnamed subagent";
    }

    fn subagent_raw_name(app: *const App, index: u32) []const u8 {
        const identity = &app.subagents.identities[index];
        const id = app.subagents.session_id(index);
        const name = if (identity.name_len) |len| blk: {
            if (len > 0) break :blk identity.name[0..len];
            break :blk if (app.find_session(id)) |session| app.session_title(session) else "";
        } else if (app.find_session(id)) |session|
            app.session_title(session)
        else
            "";
        return if (name.len > 0 and !std.mem.eql(u8, name, id)) name else "";
    }

    fn subagent_target_title(app: *const App, index: u32) []const u8 {
        const meta = &app.subagents.meta[index];
        const target_id = if (meta.of.len > 0)
            meta.of.get()
        else if (meta.parent_id.len > 0 and !std.mem.startsWith(u8, meta.parent_id.get(), "sup:"))
            meta.parent_id.get()
        else
            "";
        if (target_id.len == 0) return "";
        if (app.subagents.find(target_id)) |target| {
            const idx = @backingInt(target);
            const ident = &app.subagents.identities[idx];
            if (ident.display_len > 0) return ident.display[0..ident.display_len];
            return app.subagent_raw_name(idx);
        }
        if (app.find_session(target_id)) |session| return app.session_title(session);
        return "";
    }

    /// Standardized GUI display title for current-session subagent `index`.
    pub fn subagent_display_title(
        app: *const App,
        index: u32,
        buffer: *[subagent_activity.DISPLAY_TITLE_BUF_MAX]u8,
    ) []const u8 {
        std.debug.assert(index < app.subagent_count());
        const identity = &app.subagents.identities[index];
        const meta = &app.subagents.meta[index];
        const plan_len = app.subagents.plan_lengths[index];
        return subagent_activity.derived_display_title(.{
            .role = meta.role,
            .specialty = meta.specialty,
            .display_title = identity.display[0..identity.display_len],
            .name = app.subagent_raw_name(index),
            .plan_label = if (plan_len > 0) app.subagents.plan_labels[index][0..plan_len] else "",
            .target_title = app.subagent_target_title(index),
        }, buffer);
    }

    /// Standardized GUI display title for open subagent tab `index`.
    pub fn subagent_tab_display_title(
        app: *const App,
        index: u32,
        buffer: *[subagent_activity.DISPLAY_TITLE_BUF_MAX]u8,
    ) []const u8 {
        return app.subagent_display_title(app.subagents.index_at(index), buffer);
    }

    /// Standardized GUI display title for background-session subagent `index`.
    pub fn background_subagent_display_title(
        app: *const App,
        index: u32,
        buffer: *[subagent_activity.DISPLAY_TITLE_BUF_MAX]u8,
    ) []const u8 {
        std.debug.assert(index < app.side.background.count);
        const bg = &app.side.background;
        const meta = &bg.meta[index];
        const run_id = bg.ids[index].get();
        const bg_name = meta.name.get();
        const name = if (bg_name.len > 0)
            bg_name
        else if (app.find_session(run_id)) |session|
            app.session_title(session)
        else
            "";
        const target_id = if (meta.of.len > 0)
            meta.of.get()
        else if (meta.parent_id.len > 0 and !std.mem.startsWith(u8, meta.parent_id.get(), "sup:"))
            meta.parent_id.get()
        else
            "";
        var target_title: []const u8 = "";
        if (target_id.len > 0) {
            for (0..bg.count) |j| {
                if (std.mem.eql(u8, bg.ids[j].get(), target_id)) {
                    target_title = bg.meta[j].name.get();
                    break;
                }
            }
            if (target_title.len == 0) {
                if (app.find_session(target_id)) |session| {
                    target_title = app.session_title(session);
                }
            }
        }
        return subagent_activity.derived_display_title(.{
            .role = meta.role,
            .specialty = meta.specialty,
            .name = if (!std.mem.eql(u8, name, run_id)) name else "",
            .target_title = target_title,
        }, buffer);
    }

    /// Expanded tool/thinking blocks for the active view (src/gui/app_subagents.odin:449).
    pub fn expanded(app: *App) *subagent_tabs.ExpandedSet {
        return subagent_tabs.active_expanded(
            app.active_subagent_tab() != null,
            &app.main_expanded,
            &app.subagent_expanded,
        );
    }

    /// True when the active subagent tab is currently running
    /// (subagent_running, src/gui/app_subagents.odin:454).
    pub fn subagent_running(app: *const App) bool {
        return app.subagents.active_running();
    }

    fn save_active_subagent_cache(app: *App) void {
        const tab = app.active_subagent_tab() orelse return;
        const idx = app.subagents.index_at(tab);
        const id = app.subagents.session_id(idx);
        app.panel_keep.save(app.gpa, id, .{ .right_open = app.panels.shown(.right) });
        if (app.subagent_shown(tab) and app.subagent_load.state == .ready) {
            const weight = app.subagent_timeline.row_count() * 128 +
                app.subagent_expanded.count() * 64;
            app.subagent_cache.put(
                app.gpa,
                app.subagents.meta[idx].kind,
                id,
                .{
                    .row_count = app.subagent_timeline.row_count(),
                    .settled = app.subagents.states[idx] != .running,
                },
                weight,
                &app.subagent_timeline,
                &app.subagent_expanded,
            );
            app.subagent_load = .{};
            // The cache took the timeline: the view's lines name rows that are gone.
            app.subagent_view.reset_content();
        }
    }

    /// Puts the cached timeline of subagent `index` back in `subagent_timeline`, if the cache
    /// keeps it. The view's lines name the rows and the revisions of the timeline it held
    /// before: a revision of one timeline says nothing about the rows of another, so the
    /// view lays out every row again.
    fn restore_subagent(app: *App, index: u32) void {
        const id = app.subagents.session_id(index);
        const restored = app.subagent_cache.take(
            app.gpa,
            app.subagents.meta[index].kind,
            id,
            null,
            &app.subagent_timeline,
            &app.subagent_expanded,
        );
        if (restored == null) return;
        app.subagent_view.reset_content();
        app.set_subagent_load(id, .ready);
    }

    pub fn open_subagent(app: *App, index: u32) void {
        if (index >= app.subagent_count()) return;
        // A subagent whose cleanup waits for you opens the cleanup modal, not its tab
        // (src/gui/main.odin:841).
        if (app.subagents.meta[index].needs_you) {
            app.cleanup.open_subagent(.{
                .id = app.subagents.session_id(index),
                .label = app.subagent_label(index),
                .result = app.subagents.meta[index].result.get(),
                .needs_you = true,
            });
            return;
        }
        if (app.active_subagent_tab()) |cur_tab| {
            if (app.subagents.index_at(cur_tab) != index) app.save_active_subagent_cache();
        } else if (app.current()) |cur_id| {
            app.panel_keep.save(app.gpa, cur_id, .{ .right_open = app.panels.shown(.right) });
        }
        const target_id = app.subagents.session_id(index);
        if (app.current() != null) {
            app.views.items[0].dismissed.show(target_id);
        }
        app.subagents.cleanup_at[index] = null;
        app.subagents.cleanup_plan[index] = false;
        const left = app.diff_view_id();
        app.subagents.open(index);
        app.switch_diff_view(left);
        if (app.panel_keep.load(target_id)) |choice| {
            if (app.panels.shown(.right) != choice.right_open) app.panels.toggle(.right);
        }
        app.restore_subagent(index);
        app.intent = .subagent_read;
    }

    /// Dismiss a single resolved subagent run across all open sessions
    /// (dismiss_subagent_id, src/gui/app_subagents.odin:748).
    pub fn dismiss_subagent_id(app: *App, id: []const u8) void {
        if (app.subagents.find(id)) |subagent| {
            const idx = @backingInt(subagent);
            if (app.subagents.find_tab(subagent)) |tab| {
                if (app.subagents.active == tab) app.activate_subagent_tab(null);
                app.subagents.close(tab);
            }
            if (app.current() != null) {
                const list = &app.views.items[0].dismissed;
                list.reserve(app.gpa, 1) catch return;
                list.hide_at(id, app.subagents.states[idx], app.subagents.meta[idx].ended_ms);
            }
            app.side.forest_cache.invalidate();
        }
        for (app.views.items) |*view| {
            if (app.current()) |cur| if (std.mem.eql(u8, view.session.text(), cur)) continue;
            const range = app.side.background.range(view.session.text());
            for (range.start..range.start + range.count) |i| {
                if (!std.mem.eql(u8, app.side.background.ids[i].get(), id)) continue;
                view.dismissed.reserve(app.gpa, 1) catch break;
                view.dismissed.hide_at(
                    id,
                    app.side.background.states[i],
                    app.side.background.meta[i].ended_ms,
                );
                break;
            }
        }
    }

    /// Request a host session rename (`session/update`) while updating the local display title.
    pub fn request_rename(app: *App, id: []const u8, title: []const u8) void {
        const rid = subagent_tabs.RunId.from(id) catch return;
        const clipped = markdown.clip_utf8(title, app.pending_rename_title.len);
        @memcpy(app.pending_rename_title[0..clipped.len], clipped);
        app.pending_rename_len = @intCast(clipped.len);
        app.pending_rename_id = rid;
        app.intent = .rename_session;
    }

    /// A paused subagent's menu → Resume (src/gui/app_ctxmenu.odin:292).
    pub fn request_resume(app: *App, id: subagent_tabs.RunId) void {
        app.pending_resume = id;
        app.ask(.subagent_resume);
    }

    /// First user prompt line from the open session's timeline (for `sidebar.new_title`).
    pub fn first_user_prompt(app: *const App) []const u8 {
        for (0..app.timeline.row_count()) |i| {
            const row = app.timeline.row(@intCast(i));
            if (row.kind == .user_message) return row.body;
        }
        return "";
    }

    /// Reload project sessions and invalidate subagent poll state
    /// (refresh_projects, src/gui/app_subagents.odin:908).
    pub fn refresh_projects(app: *App) void {
        app.subs_poll.invalidate();
        app.reload_projects();
        if (app.active_subagent_tab()) |tab| {
            if (tab >= app.subagent_tab_count()) app.activate_subagent_tab(null);
        }
        app.intent = .refresh_projects;
    }

    /// Reset derived sidebar caches before installing a fresh project session list
    /// (reload_projects, src/gui/app_subagents.odin:927).
    pub fn reload_projects(app: *App) void {
        app.side.forest_cache.invalidate();
        app.side.clear_items();
    }

    pub fn subagent_rows(app: *const App, owner: u32) subagent_tabs.Range {
        if (app.is_current(owner)) return .{ .count = app.subagent_count() };
        return app.side.background.range(app.session_id(owner));
    }

    /// The subagents of `owner` with no row each: past the slots, or waiting on a person.
    pub fn subagent_counts(app: *const App, owner: u32) subagent_tabs.Counts {
        if (app.is_current(owner)) return app.subagents.counts;
        return app.side.background.counts_of(app.session_id(owner));
    }

    fn subagent_id(app: *const App, current_owner: bool, index: u32) []const u8 {
        if (current_owner) return app.subagents.session_id(index);
        return app.side.background.ids[index].get();
    }

    pub fn subagent_dependent_wait(
        app: *const App,
        owner: u32,
        index: u32,
    ) subagent_activity.DependentWait {
        const dismissed: ?*const subagent_tabs.Dismissals = if (app.view_index(
            app.session_id(owner),
        )) |view|
            &app.views.items[view].dismissed
        else
            null;
        if (app.is_current(owner)) {
            if (index >= app.subagent_count()) return .none;
            return app.subagents.dependent_wait_at(dismissed, index);
        }
        const range = app.side.background.range(app.session_id(owner));
        if (index < range.start or index >= range.start + range.count) return .none;
        return app.side.background.dependent_wait_at(range, dismissed, index - range.start);
    }

    pub fn subagent_listed(app: *const App, owner: u32, index: u32) bool {
        const view = app.view_index(app.session_id(owner)) orelse return true;
        const id = app.subagent_id(app.is_current(owner), index);
        if (!app.views.items[view].dismissed.hidden(id)) return true;
        return app.subagent_dependent_wait(owner, index) != .none;
    }

    pub fn listed_subagent_count(app: *const App, owner: u32) u32 {
        const range = app.subagent_rows(owner);
        var count: u32 = 0;
        for (range.start..range.start + range.count) |i| {
            if (app.subagent_listed(owner, @intCast(i))) count += 1;
        }
        return count;
    }

    pub fn dismiss_subagents(app: *App, owner: u32) subagent_tabs.Dismissals.ReserveError!void {
        const count = app.listed_subagent_count(owner);
        if (count == 0) return;
        const owner_id = app.session_id(owner);
        const index = try app.owner_view(owner_id);
        const range = app.subagent_rows(owner);
        const current_owner = app.is_current(owner);
        const view = &app.views.items[index];
        try view.dismissed.reserve(app.gpa, count);
        for (range.start..range.start + range.count) |i| {
            const subagent = app.subagent_id(current_owner, @intCast(i));
            if (view.dismissed.hidden(subagent)) continue;
            const state = if (current_owner)
                app.subagents.states[i]
            else
                app.side.background.states[i];
            const ended_ms = if (current_owner)
                app.subagents.meta[i].ended_ms
            else
                app.side.background.meta[i].ended_ms;
            view.dismissed.hide_at(subagent, state, ended_ms);
        }
        view.order.clearRetainingCapacity();
        app.side.set_subagent_shown(owner_id, 0);
        app.side.forest_cache.invalidate();
        if (current_owner) {
            // Main comes back when the shown subagent tab closes (app_subagents.odin:835-847).
            const left = app.diff_view_id();
            app.subagents.open_count = 0;
            app.subagents.active = null;
            app.switch_diff_view(left);
            app.order_pending = false;
            if (app.intent == .subagent_read) app.intent = .none;
        }
    }

    /// The view that keeps the dismissals of a session, made when it has none.
    fn owner_view(app: *App, id: []const u8) Allocator.Error!usize {
        if (app.view_index(id)) |index| return index;
        try app.views.ensureUnusedCapacity(app.gpa, 1);
        app.trim_views();
        app.views.appendAssumeCapacity(.{ .session = .of(id) });
        return app.views.items.len - 1;
    }

    fn current_subagent_dismissed(app: *App) *subagent_tabs.Dismissals {
        if (app.current()) |cur| {
            const owner = app.btw.parent_of(cur);
            if (app.view_index(owner)) |idx| return &app.views.items[idx].dismissed;
        }
        return &app.views.items[0].dismissed;
    }

    /// Keeps the workflow runs of `rows` for the Workflows Studio, also those of other sessions.
    pub fn note_workflows(app: *App, rows: []const wire.SubagentInfo) void {
        for (rows) |*row| {
            app.workflows.note_row(app.gpa, row, app.wall_ms) catch |err| switch (err) {
                error.OutOfMemory => {
                    app.composer.set_notice(.info, "Workflow run list is partial", .{});
                    return;
                },
            };
        }
    }

    pub fn load_subagents(app: *App, rows: []const wire.SubagentInfo) bool {
        app.note_workflows(rows);
        const dismissed = app.current_subagent_dismissed();
        const partial = app.subagents.load(rows, dismissed);
        app.side.forest_cache.invalidate();
        app.restore_subagent_order();
        dismissed.load(&app.subagents, rows, !partial);
        return partial;
    }

    pub fn update_subagent(app: *App, row: wire.SubagentUpdatedData) subagent_tabs.Error!void {
        app.subagent_event_epoch += 1;
        app.note_workflows(&.{row});
        const dismissed = app.current_subagent_dismissed();
        try app.subagents.update_with_dismissals(row, dismissed);
        app.side.forest_cache.invalidate();
        // A subagent past the slots only changes the counts.
        const subagent = app.subagents.find(row.session) orelse return;
        dismissed.update(&app.subagents, subagent);
    }

    /// Flushes the active session's `subagents` into `side.background` under `owner` before
    /// switching away so live rows stay visible in the sidebar.
    pub fn stash_subagents(app: *App, owner: []const u8) void {
        if (app.subagents.count == 0 and app.subagents.need_you_kept == 0 and
            app.subagents.counts.more == 0 and app.subagents.counts.need_you == 0 and
            app.subagents_refresh_due)
        {
            return;
        }
        const dismissed: *const subagent_tabs.Dismissals =
            if (app.view_index(owner)) |found| &app.views.items[found].dismissed else &.{};
        app.side.background.stash(owner, &app.subagents, dismissed) catch {
            app.composer.set_notice(.info, "Subagent list is partial", .{});
        };
        app.side.forest_cache.invalidate();
    }

    /// Seeds `subagents` from cached `side.background` rows for `owner` while async refresh runs.
    pub fn seed_subagents_from_background(app: *App, owner: []const u8) void {
        app.subagents.seed_from_background(&app.side.background, owner);
        app.side.forest_cache.invalidate();
        if (app.subagents.count > 0) app.restore_subagent_order();
    }

    /// Applies one `subagent.updated` payload to a background/parked owner's sidebar roster.
    pub fn update_background_subagent(
        app: *App,
        owner: []const u8,
        row: wire.SubagentUpdatedData,
    ) subagent_tabs.Error!void {
        app.subagent_event_epoch += 1;
        app.note_workflows(&.{row});
        const view = app.view_index(owner);
        if (view) |found| app.views.items[found].dismissed.update_row(row);
        const dismissed: *const subagent_tabs.Dismissals =
            if (view) |found| &app.views.items[found].dismissed else &.{};
        try app.side.background.upsert(owner, row, dismissed);
        app.side.forest_cache.invalidate();
    }

    /// Merges one row from a stale `subagents/list` reply into the open owner's roster without
    /// advancing `subagent_event_epoch` or re-showing dismissed rows. It replaces an existing
    /// row only when the open read that row from the roster cache: an event may be newer than
    /// the reply, the cache is not.
    pub fn merge_stale_subagent(app: *App, row: wire.SubagentInfo) subagent_tabs.Error!void {
        if (app.subagents.find(row.session)) |found| {
            if (!app.subagents.cached[@backingInt(found)]) return;
        } else if (app.subagents.find_need_you(row.session) != null) {
            return;
        }
        const dismissed = app.current_subagent_dismissed();
        if (dismissed.hidden(row.session)) return;
        try app.subagents.update_with_dismissals(row, dismissed);
        app.side.forest_cache.invalidate();
    }

    /// Merges one row from a stale `subagents/list` reply into a background owner's roster without
    /// advancing `subagent_event_epoch`, overwriting existing rows, or re-showing dismissed rows.
    pub fn merge_stale_background_subagent(
        app: *App,
        owner: []const u8,
        row: wire.SubagentInfo,
    ) subagent_tabs.Error!void {
        if (app.side.background.has_row(owner, row.session)) return;
        const view = app.view_index(owner);
        const dismissed: *const subagent_tabs.Dismissals =
            if (view) |found| &app.views.items[found].dismissed else &.{};
        if (dismissed.hidden(row.session)) return;
        try app.side.background.upsert(owner, row, dismissed);
        app.side.forest_cache.invalidate();
    }

    fn sweep_subagents(app: *App, ctx: *Context) Allocator.Error!void {
        if (app.subagents_cleanup_s >= 0) {
            const delay_ms = @as(i64, app.subagents_cleanup_s) * 1000;
            try app.sweep_background(ctx, delay_ms);
        }
        if (app.current() == null) return;
        const list = &app.views.items[0].dismissed;
        if (app.subagents_cleanup_s < 0) {
            for (0..app.subagent_count()) |w| {
                app.subagents.cleanup_at[w] = null;
                app.subagents.cleanup_plan[w] = false;
            }
            return;
        }
        const delay = @as(u64, @intCast(app.subagents_cleanup_s)) * 1000;
        const active_subagent: ?u32 = if (app.subagents.active) |t|
            app.subagents.index_at(t)
        else
            null;
        const sub_n = app.subagent_count();
        var waits_stack: [64]subagent_activity.DependentWait = undefined;
        const waits = if (sub_n <= waits_stack.len)
            waits_stack[0..sub_n]
        else
            try app.gpa.alloc(subagent_activity.DependentWait, sub_n);
        defer if (sub_n > waits_stack.len) app.gpa.free(waits);
        app.subagents.dependent_waits(list, waits);
        for (0..app.subagent_count()) |w_usize| {
            const subagent: u32 = @intCast(w_usize);
            const state = app.subagents.states[subagent];
            const cleaning = app.subagents.meta[subagent].cleanup != .none;
            const failed_ended = state == .failed and app.subagents.meta[subagent].ended_ms != 0;
            const ended = state.known_end() or failed_ended;
            const id = app.subagents.session_id(subagent);
            const on_screen = active_subagent == subagent;
            const waiting_dependent = waits[subagent] != .none;
            if (!ended or cleaning or list.hidden(id)) {
                app.subagents.cleanup_at[subagent] = null;
                app.subagents.cleanup_plan[subagent] = false;
                continue;
            }
            if (on_screen or waiting_dependent) {
                app.subagents.cleanup_at[subagent] = null;
                continue;
            }
            const tab = app.subagents.find_tab(@fromBackingInt(@as(u16, @intCast(subagent))));
            const ended_ms = app.subagents.meta[subagent].ended_ms;
            if (tab == null and ended_ms == 0) continue;
            // With no tab the delay counts from the recorded end, also across a restart.
            var wait_ms: u64 = delay;
            if (tab == null and app.wall_ms > 0) {
                const due_ms = ended_ms +| @as(i64, @intCast(delay));
                const left_ms = due_ms - app.wall_ms;
                wait_ms = @intCast(std.math.clamp(left_ms, 0, @as(i64, @intCast(delay))));
            }
            app.subagents.schedule_cleanup(subagent, ctx.now_ms +| wait_ms, false);
            const at = app.subagents.cleanup_at[subagent].?;
            if (ctx.now_ms < at) {
                ctx.wake_at(at, @src());
                continue;
            }
            list.reserve(app.gpa, 1) catch |err| switch (err) {
                error.TooManySubagents => continue,
                error.OutOfMemory => return error.OutOfMemory,
            };
            list.hide_at(id, state, app.subagents.meta[subagent].ended_ms);
            if (tab) |t| app.subagents.close(t);
            app.subagents.cleanup_at[subagent] = null;
            app.subagents.cleanup_plan[subagent] = false;
            app.side.forest_cache.invalidate();
        }
    }

    /// The ended subagents of the other session rows have no tab: each goes `delay_ms` after
    /// its recorded end in wall time, also when it ended while the app was closed.
    fn sweep_background(app: *App, ctx: *Context, delay_ms: i64) Allocator.Error!void {
        if (app.wall_ms <= 0) return;
        const background = &app.side.background;
        for (0..background.owner_count) |o| {
            const owner = background.owners[o].get();
            if (app.current()) |open| if (std.mem.eql(u8, open, owner)) continue;
            const range = background.ranges[o];
            const dismissed: ?*const subagent_tabs.Dismissals = if (app.view_index(owner)) |v|
                &app.views.items[v].dismissed
            else
                null;
            const waits = try app.gpa.alloc(subagent_activity.DependentWait, range.count);
            defer app.gpa.free(waits);
            background.dependent_waits(range, dismissed, waits);
            for (range.start..range.start + range.count) |i| {
                const state = background.states[i];
                const ended_ms = background.meta[i].ended_ms;
                if (ended_ms == 0 or state == .running) continue;
                if (!state.known_end() and state != .failed) continue;
                if (waits[i - range.start] != .none) continue;
                const left_ms = ended_ms +| delay_ms - app.wall_ms;
                if (left_ms > 0) {
                    ctx.wake_at(ctx.now_ms +| @as(u64, @intCast(left_ms)), @src());
                    continue;
                }
                const view = &app.views.items[try app.owner_view(owner)];
                const id = background.ids[i].get();
                if (view.dismissed.hidden(id)) continue;
                view.dismissed.reserve(app.gpa, 1) catch |err| switch (err) {
                    error.TooManySubagents => continue,
                    error.OutOfMemory => return error.OutOfMemory,
                };
                view.dismissed.hide_at(id, state, ended_ms);
                app.side.forest_cache.invalidate();
            }
        }
    }

    pub fn set_subagent_load(app: *App, id: []const u8, state: subagent_tabs.Load) void {
        // The id comes from the roster, which checked its length.
        app.subagent_load = .{
            .id = subagent_tabs.RunId.from(id) catch unreachable,
            .state = state,
        };
    }

    /// The subagent whose timeline `subagent_timeline` holds; null: none.
    pub fn subagent_loaded(app: *const App) ?[]const u8 {
        if (app.subagent_load.id) |*id| return id.get();
        return null;
    }

    /// The timeline of subagent tab `tab` is the one in `subagent_timeline`.
    fn subagent_shown(app: *const App, tab: u32) bool {
        const loaded = app.subagent_loaded() orelse return false;
        return std.mem.eql(u8, loaded, app.subagent_tab_id(tab));
    }

    /// The timeline whose recorded edits the diff lists: the subagent tab's own, else the open
    /// session's (src/gui/app_panel.odin:182-217).
    pub fn diff_timeline(app: *const App) *const Timeline {
        const tab = app.active_subagent_tab() orelse return &app.timeline;
        if (app.subagent_shown(tab)) return &app.subagent_timeline;
        return &app.timeline;
    }

    /// Why the subagent on screen shows no rows.
    pub fn subagent_empty_text(
        app: *const App,
        buffer: *[subagent_tabs.EMPTY_TEXT_BYTES_MAX]u8,
    ) []const u8 {
        const tab = app.active_subagent_tab() orelse
            return subagent_tabs.empty_text(buffer, null, .loading, app.subagents_max);
        const load = if (app.subagent_shown(tab)) app.subagent_load.state else .loading;
        const state = app.subagents.states[app.subagents.index_at(tab)];
        return subagent_tabs.empty_text(buffer, state, load, app.subagents_max);
    }

    pub fn subagent_tab_count(app: *const App) u32 {
        return app.subagents.open_count;
    }

    /// The wire carries the run id and state, but no separate display name.
    pub fn subagent_tab_id(app: *const App, index: u32) []const u8 {
        return app.subagents.session_id(app.subagents.index_at(index));
    }

    pub fn subagent_tab_label(app: *const App, index: u32) []const u8 {
        return app.subagent_label(app.subagents.index_at(index));
    }

    pub fn subagent_tab_pinned(app: *const App, index: u32) bool {
        return app.subagents.is_pinned(index);
    }

    pub fn toggle_subagent_tab_pin(app: *App, index: u32) void {
        app.subagents.toggle_pin(index);
    }

    pub fn active_subagent_tab(app: *const App) ?u32 {
        return app.subagents.active;
    }

    pub fn activate_subagent_tab(app: *App, index: ?u32) void {
        if (index) |tab| if (tab >= app.subagent_tab_count()) return;
        const left = app.diff_view_id();
        if (app.subagents.active != index) {
            app.save_active_subagent_cache();
        }
        app.subagents.active = app.subagents.leave(index);
        app.switch_diff_view(left);
        if (app.subagents.active) |tab| {
            const widx = app.subagents.index_at(tab);
            const id = app.subagents.session_id(widx);
            if (app.panel_keep.load(id)) |choice| {
                if (app.panels.shown(.right) != choice.right_open) app.panels.toggle(.right);
            }
            app.restore_subagent(widx);
        } else if (app.current()) |cur_id| {
            if (app.panel_keep.load(cur_id)) |choice| {
                if (app.panels.shown(.right) != choice.right_open) app.panels.toggle(.right);
            }
        }
        app.intent = if (app.subagents.active != null) .subagent_read else .none;
    }

    pub fn close_subagent_tab(app: *App, index: u32) void {
        if (index >= app.subagent_tab_count()) return;
        if (app.current() != null) {
            const list = &app.views.items[0].dismissed;
            list.reserve(app.gpa, 1) catch {
                app.composer.set_notice(.info, "Cannot close the subagent tab", .{});
                return;
            };
            list.close_tab(app.subagent_tab_id(index));
        }
        const left = app.diff_view_id();
        if (app.subagents.active == index) app.save_active_subagent_cache();
        app.subagents.close(index);
        app.switch_diff_view(left);
    }

    pub fn session_count(app: *const App) u32 {
        return @intCast(app.sessions.items.len);
    }

    fn text(app: *const App, span: Span) []const u8 {
        return app.store.items[span.start..][0..span.len];
    }

    pub fn session_id(app: *const App, index: u32) []const u8 {
        return app.text(app.sessions.items[index].id);
    }

    /// The first session id belonging to project group `project`, or null when that group is empty.
    pub fn project_session_id(app: *const App, project: u8) ?[]const u8 {
        for (app.sessions.items) |entry| {
            if (entry.project == project) return app.text(entry.id);
        }
        return null;
    }

    pub fn session_title(app: *const App, index: u32) []const u8 {
        return app.text(app.sessions.items[index].title);
    }

    pub fn session_status(app: *const App, index: u32) wire.SessionStatus {
        return app.sessions.items[index].status;
    }

    pub fn session_lock(app: *const App, index: u32) ymir_client.local_store.LockProbe {
        const entry = app.sessions.items[index];
        return .{ .status = entry.lock_status, .holder_pid = entry.lock_holder_pid };
    }

    pub fn set_session_lock(
        app: *App,
        id: []const u8,
        lock: ymir_client.local_store.LockProbe,
    ) void {
        const index = app.find_session(id) orelse return;
        app.sessions.items[index].lock_status = lock.status;
        app.sessions.items[index].lock_holder_pid = lock.holder_pid;
    }

    pub fn request_fork(app: *App, index: u32) void {
        if (index >= app.sessions.items.len) return;
        app.fork_before_item_len = 0;
        app.ask(.{ .fork_session = index });
    }

    /// Returns and clears the optional `before_item` id queued for `Intent.fork_session`.
    pub fn take_fork_before_item(app: *App) []const u8 {
        const len = app.fork_before_item_len;
        app.fork_before_item_len = 0;
        return app.fork_before_item_bytes[0..len];
    }
    /// The project folder's name in the breadcrumb; a longer one keeps its start.
    pub fn set_project(app: *App, name: []const u8) void {
        const len = @min(name.len, PROJECT_NAME_BYTES_MAX);
        @memcpy(app.project_bytes[0..len], name[0..len]);
        app.project_len = @intCast(len);
    }

    pub fn set_project_root(app: *App, path: []const u8) void {
        if (path.len > app.project_root_bytes.len) return;
        if (!std.mem.eql(u8, app.project_root(), path)) {
            app.palette_load.cancel();
            // The card lists the languages of the folder left.
            app.grammars.mode = .hidden;
        }
        @memcpy(app.project_root_bytes[0..path.len], path);
        app.project_root_len = @intCast(path.len);
        app.composer.set_project_root(path);
    }

    /// Replaces the composer's non-blocking ghost prompt suggestion.
    pub fn set_prompt_suggestion(app: *App, value: []const u8) void {
        app.composer.set_suggestion(value);
    }

    /// Appends a streaming prompt suggestion delta without interrupting typing.
    pub fn append_prompt_suggestion(app: *App, delta: []const u8) void {
        app.composer.append_suggestion(delta);
    }

    /// Marks the active prompt suggestion stream complete.
    pub fn finish_prompt_suggestion(app: *App) void {
        app.composer.finish_suggestion();
    }

    /// Clears the active prompt suggestion.
    pub fn clear_prompt_suggestion(app: *App) void {
        app.composer.clear_suggestion();
    }

    pub fn project_root(app: *const App) []const u8 {
        return app.project_root_bytes[0..app.project_root_len];
    }

    pub fn set_no_project_root(app: *App, path: []const u8) void {
        if (path.len > app.no_project_root_bytes.len) return;
        @memcpy(app.no_project_root_bytes[0..path.len], path);
        app.no_project_root_len = @intCast(path.len);
    }

    pub fn no_project_root(app: *const App) []const u8 {
        return app.no_project_root_bytes[0..app.no_project_root_len];
    }

    pub fn take_hub_left_session(app: *App, buffer: *[SESSION_ID_BYTES_MAX]u8) ?[]const u8 {
        if (app.hub_left_session_len == 0) return null;
        const len = app.hub_left_session_len;
        @memcpy(buffer[0..len], app.hub_left_session_bytes[0..len]);
        app.hub_left_session_len = 0;
        return buffer[0..len];
    }

    pub fn take_folder_picker(app: *App) bool {
        const requested = app.folder_picker_requested;
        app.folder_picker_requested = false;
        return requested;
    }
    pub fn project_name(app: *const App) []const u8 {
        return app.project_bytes[0..app.project_len];
    }

    pub fn set_session_name(app: *App, id: []const u8, rename: []const u8) void {
        if (id.len == 0 or id.len > SESSION_ID_BYTES_MAX) return;
        const clipped = markdown.clip_utf8(rename, TITLE_BYTES_MAX);
        for (app.session_names[0..app.session_names_len]) |*entry| {
            if (!std.mem.eql(u8, entry.id.text(), id)) continue;
            @memcpy(entry.name_bytes[0..clipped.len], clipped);
            entry.name_len = @intCast(clipped.len);
            return;
        }
        if (app.session_names_len >= SESSION_NAMES_MAX) return;
        var slot = &app.session_names[app.session_names_len];
        slot.* = .{ .id = .of(id), .name_len = @intCast(clipped.len) };
        @memcpy(slot.name_bytes[0..clipped.len], clipped);
        app.session_names_len += 1;
    }

    pub fn session_name(app: *const App, id: []const u8) ?[]const u8 {
        for (app.session_names[0..app.session_names_len]) |*entry| {
            if (std.mem.eql(u8, entry.id.text(), id)) {
                return if (entry.name_len > 0) entry.name() else null;
            }
        }
        return null;
    }

    pub fn session_parent(app: *const App, index: u32) []const u8 {
        return app.text(app.sessions.items[index].parent);
    }

    /// Resolves the open session's fork parent against the listed sessions (`app_header.odin:619`).
    pub fn lineage_parent(app: *const App) ?crumb_menu_file.ParentInfo {
        const cur = app.listed_session() orelse return null;
        const cur_idx = app.find_session(cur) orelse return null;
        const parent_id = app.session_parent(cur_idx);
        if (parent_id.len == 0) return null;
        const p_idx = app.find_session(parent_id) orelse return null;
        const p_title = app.session_name(parent_id) orelse blk: {
            const listed = app.session_title(p_idx);
            break :blk if (listed.len > 0) listed else parent_id;
        };
        return .{ .session_index = p_idx, .title = p_title };
    }

    /// Local rename, else sidebar title, else first-message crumb fallback, else "New session".
    pub fn header_title(app: *const App) []const u8 {
        const new_session = "New session";
        const id = app.listed_session() orelse return new_session;
        if (app.session_name(id)) |renamed| return renamed;
        if (app.find_session(id)) |index| {
            const title = app.session_title(index);
            if (title.len > 0 and !std.mem.eql(u8, title, "(empty)")) return title;
        }
        if (!app.btw_active() and app.crumb_title_len > 0) {
            return app.crumb_title_bytes[0..app.crumb_title_len];
        }
        return new_session;
    }

    /// Builds project dropdown entries: open sessions first, then up to `PROJECT_MENU_ROWS` recent.
    pub fn project_menu_entries(
        app: *const App,
        out: *[crumb_menu_file.PROJECT_ENTRIES_MAX]crumb_menu_file.ProjectEntry,
    ) []const crumb_menu_file.ProjectEntry {
        var count: usize = 0;
        const cur_id = app.listed_session();
        for (app.sessions.items, 0..) |_, i| {
            if (count >= out.len) break;
            const idx: u32 = @intCast(i);
            const id = app.session_id(idx);
            const is_cur = if (cur_id) |c| std.mem.eql(u8, c, id) else false;
            if (!is_cur and app.find_open(id) == null) continue;
            const st = app.session_status(idx);
            out[count] = .{
                .session_index = idx,
                .title = app.session_name(id) orelse app.session_title(idx),
                .note = @tagName(st),
                .open = true,
                .current = is_cur,
                .status = st,
            };
            count += 1;
        }
        var recent: u32 = 0;
        for (app.sessions.items, 0..) |_, i| {
            if (count >= out.len or recent >= crumb_menu_file.PROJECT_MENU_ROWS) break;
            const idx: u32 = @intCast(i);
            const id = app.session_id(idx);
            const is_cur = if (cur_id) |c| std.mem.eql(u8, c, id) else false;
            if (is_cur or app.find_open(id) != null) continue;
            const st = app.session_status(idx);
            out[count] = .{
                .session_index = idx,
                .title = app.session_name(id) orelse app.session_title(idx),
                .note = "",
                .open = false,
                .current = false,
                .status = st,
            };
            count += 1;
            recent += 1;
        }
        return out[0..count];
    }

    /// Closes the active header dropdown and restores composer focus when leaving model filter.
    pub fn header_close(app: *App, ctx: *Context) void {
        if (app.palette.shown and app.palette.from_footer and app.palette.level == .models) {
            app.palette.close();
            app.focus = .composer;
            ctx.focus = .none;
        }
        app.crumb_menu.close();
        ctx.refresh(@src());
    }

    /// The breadcrumb: the project, and the open session's title, else "New session".
    fn crumbs(
        app: *const App,
        project_entries: []const crumb_menu_file.ProjectEntry,
    ) title_strip.Crumbs {
        const listed = app.listed_session();
        const session_open = if (listed) |id| app.find_session(id) != null else false;
        const menu_open = app.diff.launcher == .session and app.header_session_menu_id != .none and
            app.launcher_button == app.header_session_menu_id;
        const app_root = app.project_root();
        const matched: ?u8 = blk: {
            if (app_root.len == 0) break :blk null;
            const idx = sidebar.current_project(app);
            if (idx < app.side.project_count and
                std.mem.eql(u8, app.side.projects[idx].cwd.get(), app_root))
            {
                break :blk idx;
            }
            break :blk null;
        };
        const place = if (matched) |idx| sidebar.project_place(app, idx) else "";
        const project_branch: []const u8 = if (matched) |idx| blk: {
            const p = &app.side.projects[idx];
            if (p.branch.len > 0) break :blk p.branch.get();
            if (p.depth > 0 and p.name.len > 0 and
                !std.mem.eql(u8, p.name.get(), app.project_name()))
            {
                break :blk p.name.get();
            }
            break :blk "";
        } else "";
        const branch: []const u8 = if (project_branch.len > 0)
            project_branch
        else if (app.git.has_repo and app.git.branch().len > 0)
            app.git.branch()
        else
            "";
        const root = app_root;
        const main_status: wire.SessionStatus = if (app.btw_active()) blk: {
            if (listed) |id| {
                if (app.find_session(id)) |idx| break :blk app.session_status(idx);
            }
            break :blk .idle;
        } else app.timeline.session_status;
        return .{
            .project = app.project_name(),
            .project_place = place,
            .project_root = root,
            .project_branch = branch,
            .session = app.header_title(),
            // A session that is not listed yet (it has not started) has no menu.
            .session_open = session_open,
            .session_menu_open = menu_open,
            .can_pick = app.current() != null and !app.modal_shown,
            .can_pick_project = app.project_len > 0 and !app.modal_shown,
            .main_note = @tagName(main_status),
            .btw_active = app.btw_active(),
            .parent = app.lineage_parent(),
            .project_entries = project_entries,
        };
    }

    /// "ymir — project", and " — title" when the open session has a title.
    /// reference: src/gui/app_queue.odin:937 (refresh_title)
    pub fn window_title(app: *const App, buffer: *[WINDOW_TITLE_BYTES_MAX]u8) []const u8 {
        const project = app.project_name();
        var clean_buf: [sidebar.TEXT_BYTES_MAX]u8 = undefined;
        var title: []const u8 = "";
        if (app.listed_session()) |id| {
            if (app.find_session(id)) |index| {
                const raw = app.session_title(index);
                if (raw.len > 0) {
                    const prose = sidebar.title_prose(raw, &clean_buf);
                    title = markdown.clip_utf8(prose, TITLE_BYTES_MAX);
                }
            }
        }
        return if (title.len == 0)
            std.mem.print(buffer, "ymir — {s}", .{project}) catch unreachable
        else
            std.mem.print(buffer, "ymir — {s} — {s}", .{ project, title }) catch unreachable;
    }

    pub fn find_session(app: *const App, id: []const u8) ?u32 {
        for (app.sessions.items, 0..) |entry, index| {
            if (std.mem.eql(u8, app.text(entry.id), id)) return @intCast(index);
        }
        return null;
    }

    /// The mail that waits in session `id`; false when the list does not have it.
    pub fn set_held_mail(app: *App, id: []const u8, count: i64) bool {
        const index = app.find_session(id) orelse return false;
        app.sessions.items[index].held_mail = std.math.lossyCast(u32, count);
        return true;
    }

    /// Replaces the list with one page of `project/sessions`; the cursor stays on the open
    /// session when the page has it.
    pub fn set_sessions(app: *App, summaries: []const wire.SessionSummary) SessionsError!void {
        try app.set_group_sessions(summaries, .replace, 0);
    }

    /// Replaces the sessions of project group `project`; the other groups of the sidebar keep
    /// theirs (src/gui/app_project_list.odin:17-31 lists every opened project).
    pub fn set_project_sessions(
        app: *App,
        summaries: []const wire.SessionSummary,
        project: u8,
    ) SessionsError!void {
        try app.set_group_sessions(summaries, .group, project);
    }

    /// Takes the newest page of project group `project` and keeps its loaded rows that are
    /// older than the page. A loaded row in the time span of the page that the page does not
    /// have was deleted. The cursor of the older pages stays while the page meets the loaded
    /// rows; else it starts again after this page, so that no row is lost in the gap.
    pub fn refresh_sessions(
        app: *App,
        summaries: []const wire.SessionSummary,
        project: u8,
        next: ?[]const u8,
    ) SessionsError!void {
        const meets = app.meets_loaded(summaries, project);
        const older = next != null and summaries.len > 0;
        try app.set_group_sessions(summaries, if (older) .refresh else .group, project);
        const paging = &app.side.projects[project].paging;
        if (next == null or !meets) paging.set_cursor(next);
        paging.listed = true;
    }

    /// Whether a row of the page is an unchanged row of the loaded pages. Activity only moves a
    /// row to the front, so every row older than that one is loaded or after the cursor.
    fn meets_loaded(app: *const App, summaries: []const wire.SessionSummary, project: u8) bool {
        const paging = &app.side.projects[project].paging;
        if (!paging.listed) return false;
        const floor_s = paging.cursor_seconds();
        for (summaries) |summary| {
            const index = app.find_session(summary.id) orelse continue;
            const entry = app.sessions.items[index];
            if (entry.project != project or entry.active_s <= floor_s) continue;
            const active_s = sidebar.epoch_seconds(summary.last_active) orelse 0;
            if (entry.active_s == active_s) return true;
        }
        return false;
    }

    fn set_group_sessions(
        app: *App,
        summaries: []const wire.SessionSummary,
        mode: SessionWrite,
        project: u8,
    ) SessionsError!void {
        // A newer page of a listed group moves rows, also of the other groups; the cursor stays
        // on its session.
        var selected: [ymir_client.client.SESSION_ID_BYTES_MAX]u8 = undefined;
        const has_selected = app.selected < app.session_count();
        const selected_id = if (has_selected) app.session_id(app.selected) else "";
        const keeps = has_selected and mode != .replace and selected_id.len <= selected.len and
            (app.sessions.items[app.selected].project != project or
                app.side.projects[project].paging.listed);
        const selected_len = if (keeps) selected_id.len else 0;
        @memcpy(selected[0..selected_len], selected_id[0..selected_len]);
        try app.store_sessions(summaries, mode, project);
        const open = if (app.current()) |id| app.find_session(id) else null;
        const kept = if (keeps) app.find_session(selected[0..selected_len]) else null;
        app.selected = kept orelse open orelse 0;
    }

    /// Adds summaries of project group `project` after the loaded rows; the selection and the
    /// open views stay. A row that is loaded already takes the new status and time.
    pub fn append_sessions(
        app: *App,
        summaries: []const wire.SessionSummary,
        project: u8,
    ) SessionsError!void {
        try app.store_sessions(summaries, .append, project);
    }

    /// `replace`: every row goes; `group`: only the rows of one project group go; `refresh`: as
    /// `group`, but its rows older than the page stay.
    const SessionWrite = enum { replace, group, refresh, append };

    fn store_sessions(
        app: *App,
        summaries: []const wire.SessionSummary,
        mode: SessionWrite,
        project: u8,
    ) SessionsError!void {
        var bytes: usize = 0;
        var count: u32 = 0;
        for (summaries, 0..) |summary, index| {
            if (summary.id.len > SESSION_ID_BYTES_MAX) return error.SessionIdTooLong;
            for (summaries[0..index]) |before| {
                if (std.mem.eql(u8, before.id, summary.id)) return error.DuplicateSessionId;
            }
            // A row may have moved between pages while the list was open.
            if (mode == .append and app.find_session(summary.id) != null) continue;
            count += 1;
            const parent_len = if (summary.parent) |p| p.session.len else 0;
            bytes += summary.id.len + TITLE_BYTES_MAX + parent_len;
        }
        // The rows that a group write keeps, and their bytes.
        const older_s: ?i64 = if (mode != .refresh)
            null
        else
            sidebar.epoch_seconds(summaries[summaries.len - 1].last_active) orelse 0;
        var kept: u32 = 0;
        var kept_bytes: usize = 0;
        if (mode == .group or mode == .refresh) for (app.sessions.items) |entry| {
            if (!app.keeps_row(entry, summaries, project, older_s)) continue;
            kept += 1;
            kept_bytes += entry.id.len + TITLE_BYTES_MAX + entry.parent.len;
        };
        const existing = switch (mode) {
            .replace => 0,
            .group, .refresh => kept,
            .append => app.session_count(),
        };
        const stored = if (mode == .append) app.store.items.len else 0;
        // Kept rows move to a new store, so the bytes of the dropped rows do not pile up.
        var store: std.ArrayList(u8) = .empty;
        defer store.deinit(app.gpa);
        if (kept > 0) try store.ensureTotalCapacity(app.gpa, kept_bytes + bytes);
        try app.sessions.ensureTotalCapacity(app.gpa, existing + count);
        if (kept == 0) try app.store.ensureTotalCapacity(app.gpa, stored + bytes);
        errdefer comptime unreachable;
        if (mode != .append) {
            if (kept > 0) {
                app.keep_rows(&store, summaries, project, older_s);
            } else {
                app.sessions.clearRetainingCapacity();
                app.store.clearRetainingCapacity();
            }
        }
        for (summaries) |summary| {
            const active_s = sidebar.epoch_seconds(summary.last_active) orelse 0;
            if (mode == .append) if (app.find_session(summary.id)) |index| {
                const entry = &app.sessions.items[index];
                entry.held_mail = summary.held_mail;
                if (active_s < entry.active_s) continue;
                entry.active_s = active_s;
                entry.status = summary.status;
                continue;
            };
            const id = app.put(summary.id);
            const title = app.put_title(summary.title);
            const parent = if (summary.parent) |p| app.put(p.session) else Span{};
            app.sessions.appendAssumeCapacity(.{
                .id = id,
                .title = title,
                .parent = parent,
                .status = summary.status,
                .active_s = active_s,
                .project = project,
                .held_mail = summary.held_mail,
            });
        }
        // The kept rows are older than the page, or of another group.
        if (mode == .refresh) std.mem.sort(SessionEntry, app.sessions.items, {}, entry_newer);
    }
    fn entry_newer(_: void, a: SessionEntry, b: SessionEntry) bool {
        return a.active_s > b.active_s;
    }

    /// Whether a group write keeps `entry`: a row of another group, or one that is not newer
    /// than `older_s`. A row of the page replaces its old one in every group.
    fn keeps_row(
        app: *const App,
        entry: SessionEntry,
        summaries: []const wire.SessionSummary,
        project: u8,
        older_s: ?i64,
    ) bool {
        if (entry.project == project) {
            const limit_s = older_s orelse return false;
            // A row with no time is older than every page.
            if (entry.active_s > limit_s) return false;
        }
        const id = app.text(entry.id);
        for (summaries) |summary| if (std.mem.eql(u8, summary.id, id)) return false;
        return true;
    }

    /// Keeps the rows that `keeps_row` names, with their bytes in `store`, which then takes the
    /// place of the app's store. `store` has room for them.
    fn keep_rows(
        app: *App,
        store: *std.ArrayList(u8),
        summaries: []const wire.SessionSummary,
        project: u8,
        older_s: ?i64,
    ) void {
        var kept: usize = 0;
        for (app.sessions.items) |entry| {
            if (!app.keeps_row(entry, summaries, project, older_s)) continue;
            var moved = entry;
            moved.id = move_span(store, app.store.items, entry.id, entry.id.len);
            moved.title = move_span(store, app.store.items, entry.title, TITLE_BYTES_MAX);
            moved.parent = move_span(store, app.store.items, entry.parent, entry.parent.len);
            app.sessions.items[kept] = moved;
            kept += 1;
        }
        app.sessions.shrinkRetainingCapacity(kept);
        std.mem.swap(std.ArrayList(u8), store, &app.store);
    }

    /// Copies the `room` bytes of `span` (a title keeps its whole slot) to the end of `store`.
    fn move_span(store: *std.ArrayList(u8), from: []const u8, span: Span, room: u32) Span {
        const start: u32 = @intCast(store.items.len);
        store.appendSliceAssumeCapacity(from[span.start..][0..room]);
        return .{ .start = start, .len = span.len };
    }

    /// Puts a new session with no title first in the list, for a host that does not list its
    /// sessions. A session already in the list stays where it is.
    pub fn add_session(app: *App, id: []const u8) SessionsError!void {
        if (app.find_session(id) != null) return;
        if (id.len > SESSION_ID_BYTES_MAX) return error.SessionIdTooLong;
        try app.sessions.ensureUnusedCapacity(app.gpa, 1);
        try app.store.ensureUnusedCapacity(app.gpa, id.len + TITLE_BYTES_MAX);
        errdefer comptime unreachable;
        const span = app.put(id);
        const title = app.put_title("");
        app.sessions.insertAssumeCapacity(0, .{
            .id = span,
            .title = title,
            .status = .idle,
            .project = sidebar.current_project(app),
        });
        if (app.current() != null) app.selected = app.find_session(app.current().?) orelse 0;
    }

    fn put(app: *App, bytes: []const u8) Span {
        const start: u32 = @intCast(app.store.items.len);
        app.store.appendSliceAssumeCapacity(bytes);
        return .{ .start = start, .len = @intCast(bytes.len) };
    }

    fn put_title(app: *App, title: []const u8) Span {
        const empty: [TITLE_BYTES_MAX]u8 = @splat(0);
        var span = app.put(&empty);
        app.write_title(&span, title);
        return span;
    }

    fn write_title(app: *App, span: *Span, title: []const u8) void {
        const clipped = markdown.clip_utf8(title, TITLE_BYTES_MAX);
        @memcpy(app.store.items[span.start..][0..clipped.len], clipped);
        span.len = @intCast(clipped.len);
    }

    pub fn set_session_title(app: *App, id: []const u8, title: []const u8) void {
        const index = app.find_session(id) orelse return;
        app.write_title(&app.sessions.items[index].title, title);
    }

    pub fn observe_turn_usage(app: *App, id: []const u8, usage: wire.Usage) void {
        const rewrites = app.cache_watch.observe(
            id,
            usage.cache_read,
            usage.cache_write,
        ) orelse return;
        const label = label: {
            if (app.session_name(id)) |name| if (name.len > 0) break :label name;
            if (app.find_session(id)) |index| break :label app.session_title(index);
            break :label "";
        };
        app.toasts.push_cache_loss(label, rewrites, app.toasts.live_ms orelse 0);
    }

    pub fn set_status(app: *App, id: []const u8, status: wire.SessionStatus) void {
        if (app.btw.set_status(id, status)) return;
        const index = app.find_session(id) orelse return;
        app.sessions.items[index].status = status;
        if (status != .running) {
            if (app.listed_session()) |listed| {
                if (std.mem.eql(u8, listed, id)) app.stopping_ms = null;
            }
        }
    }

    /// The open session's id, or null.
    pub fn current(app: *const App) ?[]const u8 {
        if (app.current_len == 0) return null;
        return app.current_bytes[0..app.current_len];
    }

    /// True when the session on screen is an active `/btw` side session.
    pub fn btw_active(app: *const App) bool {
        const id = app.current() orelse return false;
        return app.btw.is_side(id);
    }

    /// True when the center tab strip shows the `/btw` tab (src/gui/app_tabs.odin:414, btw_tab).
    pub fn btw_tab(app: *const App) bool {
        const id = app.current() orelse return false;
        return app.btw.is_side(id) or app.btw.side_of(id) != null;
    }

    /// The session id the sidebar marks current: a `/btw` marks its parent's
    /// (src/gui/app_btw.odin:26, listed_file).
    pub fn listed_session(app: *const App) ?[]const u8 {
        const id = app.current() orelse return null;
        return app.btw.parent_of(id);
    }

    pub fn is_current(app: *const App, index: u32) bool {
        const id = app.listed_session() orelse return false;
        return std.mem.eql(u8, app.session_id(index), id);
    }

    /// True when the listed session at `index` is the exact active session in `app.timeline`
    /// (false when viewing its `/btw` side session).
    pub fn is_active_session(app: *const App, index: u32) bool {
        const id = app.current() orelse return false;
        return std.mem.eql(u8, app.session_id(index), id);
    }

    pub fn view_index(app: *const App, id: []const u8) ?usize {
        for (app.views.items, 0..) |*view, i| {
            if (std.mem.eql(u8, id, view.session.text())) return i;
        }
        return null;
    }

    /// Finds an open (visited) session in `views`; unvisited restored tab orders do not match.
    pub fn find_open(app: *const App, id: []const u8) ?usize {
        if (id.len == 0) return null;
        const i = app.view_index(id) orelse return null;
        return if (app.views.items[i].visited) i else null;
    }

    fn next_view_ms(app: *App, now_ms: u64) u64 {
        app.view_clock_ms = @max(now_ms, app.view_clock_ms +| 1);
        return app.view_clock_ms;
    }

    /// True when the session on screen can be dropped instead of kept in the background.
    pub fn replaceable(app: *const App) bool {
        if (app.agent_exited) return true;
        const queued = if (app.current()) |cur|
            (if (app.queues.slot_for_const(cur)) |slot| slot.queue.count else 0)
        else
            0;
        return app.timeline.row_count() == 0 and app.composer.text().len == 0 and
            !app.turn_running() and app.card.request_len == 0 and queued == 0 and
            app.pending.count == 0 and !app.awaiting();
    }

    /// True when an inactive session may be dropped instead of kept resident.
    pub fn replaceable_session(app: *const App, id: []const u8) bool {
        if (app.current()) |cur| if (std.mem.eql(u8, cur, id)) return app.replaceable();
        if (app.queues.slot_for_const(id)) |slot| {
            if (slot.queue.count > 0 or slot.pending.count > 0 or slot.watching or
                slot.shell_len > 0 or slot.queue.awaiting_steer or slot.turn_start != null)
            {
                return false;
            }
        }
        if (app.find_session(id)) |idx| {
            if (app.session_status(idx) == .running) return false;
        }
        return true;
    }

    /// True while the current session has started but not received its first snapshot/event.
    pub fn ymir_starting(app: *const App) bool {
        return app.current() != null and !app.session_up and !app.agent_exited;
    }

    /// True when an async `turn/start` is currently in flight for `session`.
    pub fn has_pending_turn_start(app: *const App, session: []const u8) bool {
        const slot = app.queues.slot_for_const(session) orelse return false;
        return slot.turn_start != null;
    }

    /// True when no new `turn/start` of `session` can leave now: its own waits for a reply, or
    /// `TURN_STARTS_MAX` sessions wait.
    pub fn turn_start_blocked(app: *const App, session: []const u8) bool {
        return app.has_pending_turn_start(session) or
            app.queues.turn_starts() >= queue_file.Sessions.TURN_STARTS_MAX;
    }

    /// True when a reply belonging to the on-screen composer/queue is in flight.
    pub fn awaiting(app: *const App) bool {
        const steer_wait = if (app.current()) |cur|
            (if (app.queues.slot_for_const(cur)) |slot| slot.queue.awaiting_steer else false)
        else
            false;
        return app.prompt_wait or app.clear_wait or app.command_running() or steer_wait;
    }

    /// Reason a session switch must wait; null when switching is allowed.
    pub fn switch_blocked(app: *const App) ?[]const u8 {
        if (app.switching) return "Opening the session…";
        if (app.prompt_wait or app.clear_wait) return "Waiting for the agent to take the prompt";
        if (app.command_running()) return "Waiting for the command to finish";
        return null;
    }

    /// Reason Send must wait; null when Send is allowed.
    pub fn send_blocked(app: *const App) ?[]const u8 {
        if (app.ymir_starting()) return "Starting the agent…";
        return app.switch_blocked();
    }

    /// Live status for a sidebar row; null lets the session summary list decide.
    pub fn ymir_status(app: *const App, index: u32) ?RowStatus {
        if (index >= app.session_count()) return null;
        if (app.current()) |cur| {
            if (std.mem.eql(u8, app.session_id(index), cur)) {
                if (app.card.request_len > 0) return .waiting;
                if (app.turn_running() or app.prompt_wait) return .running;
                if (app.timeline.turn_status == .failed or app.agent_exited) return .failed;
                return null;
            }
        }
        return switch (app.session_status(index)) {
            .running => .running,
            .interrupted => .failed,
            .idle => null,
        };
    }

    /// True when an inactive view at `index` is quiescent and eligible for history release.
    pub fn releasable(app: *const App, view_idx: usize) bool {
        if (view_idx >= app.views.items.len) return false;
        const view = &app.views.items[view_idx];
        if (!view.visited or view.released) return false;
        const id = view.session.text();
        if (app.current()) |cur| if (std.mem.eql(u8, cur, id)) return false;
        if (app.queues.slot_for_const(id)) |slot| {
            if (slot.watching or slot.queue.count > 0 or slot.pending.count > 0 or
                slot.shell_len > 0 or slot.queue.awaiting_steer or slot.turn_start != null)
            {
                return false;
            }
        }
        if (app.find_session(id)) |idx| {
            if (app.session_status(idx) == .running) return false;
        }
        if (app.side.background.has_live(id)) return false;
        return true;
    }

    /// Marks quiescent inactive views beyond `RELEASE_KEEP` or idle >= `RELEASE_IDLE_MS`.
    pub fn release_tick(app: *App, now_ms: u64) u32 {
        var released: u32 = 0;
        for (app.views.items, 0..) |*view, i| {
            if (!app.releasable(i)) continue;
            var newer: u32 = 0;
            for (app.views.items, 0..) |*other, j| {
                if (j == i or !other.visited) continue;
                const other_cur = if (app.current()) |cur|
                    std.mem.eql(u8, cur, other.session.text())
                else
                    false;
                if (other_cur or other.viewed_ms > view.viewed_ms) newer += 1;
            }
            const idle = now_ms >= view.viewed_ms and
                now_ms - view.viewed_ms >= session_views.RELEASE_IDLE_MS;
            if (newer < session_views.RELEASE_KEEP and !idle) continue;
            view.released = true;
            released += 1;
        }
        return released;
    }

    /// Removes an inactive open session from `views`.
    pub fn close_open(app: *App, id: []const u8) bool {
        if (app.current()) |cur| if (std.mem.eql(u8, cur, id)) return false;
        const i = app.find_open(id) orelse return false;
        var removed = app.views.orderedRemove(i);
        removed.deinit(app.gpa);
        return true;
    }

    /// Closes an open session view, switching away when it is current, with optional Undo toast.
    pub fn close_session(
        app: *App,
        id: []const u8,
        toast: bool,
        now_ms: u64,
    ) CloseOutcome {
        const is_cur = if (app.current()) |cur| std.mem.eql(u8, cur, id) else false;
        if (!is_cur) {
            if (!app.close_open(id)) return .not_open;
            if (toast) app.push_closed_toast(id, now_ms);
            return .closed;
        }
        if (app.awaiting() or app.switching) return .blocked;
        var next_id_buf: [SESSION_ID_BYTES_MAX]u8 = undefined;
        var next_id_len: usize = 0;
        var best_ms: u64 = 0;
        for (app.views.items) |*view| {
            if (!view.visited or std.mem.eql(u8, view.session.text(), id)) continue;
            if (next_id_len == 0 or view.viewed_ms > best_ms) {
                best_ms = view.viewed_ms;
                next_id_len = view.session.len;
                @memcpy(next_id_buf[0..next_id_len], view.session.text());
            }
        }
        // The draft of a new session comes back in the box, and leaves it again for the next one.
        if (!app.may_leave(if (next_id_len > 0) null else app.new_draft_key)) return .blocked;
        if (next_id_len > 0) {
            const next_id = next_id_buf[0..next_id_len];
            if (app.find_session(next_id)) |next_idx| {
                app.ask(.{ .open = next_idx });
            }
            app.leave_session() catch return .blocked;
            app.remove_session_panel_keep(id);
            _ = app.close_open(id);
            if (toast) app.push_closed_toast(id, now_ms);
            return .switched;
        }
        if (app.replaceable()) return .kept_empty;
        app.leave_session() catch return .blocked;
        app.remove_session_panel_keep(id);
        _ = app.close_open(id);
        if (toast) app.push_closed_toast(id, now_ms);
        return .closed;
    }

    fn push_closed_toast(app: *App, id: []const u8, now_ms: u64) void {
        if (id.len > 0 and id.len <= SESSION_ID_BYTES_MAX) app.last_closed = .of(id);
        const label = if (app.find_session(id)) |idx| blk: {
            const title = app.session_title(idx);
            break :blk if (title.len > 0) title else id;
        } else id;
        var buf: [TITLE_BYTES_MAX + 32]u8 = undefined;
        const msg = std.mem.print(&buf, "Closed session {s}", .{label}) catch "Closed session";
        app.toasts.push(.info, msg, now_ms +| toasts_file.ERROR_MS);
    }

    /// Cmd+W: closes Usage or Settings first, else the active subagent tab; never closes Main.
    pub fn close_key(app: *App, ctx: *Context) bool {
        // A modal is above the page tabs.
        if (app.shown_page(.modal) orelse app.shown_page(.tab)) |page| {
            app.close_page(ctx, page);
            return true;
        }
        if (app.active_subagent_tab()) |tab| {
            app.close_subagent_tab(tab);
            ctx.refresh(@src());
            return true;
        }
        if (app.btw_active()) {
            app.ask(.btw_close);
            ctx.refresh(@src());
            return true;
        }
        return false;
    }

    const PageFrame = enum { modal, tab };

    fn page_popped(app: *App, page: page_tabs.Page) *bool {
        return switch (page) {
            .settings => &app.settings_window.popped,
            .usage => &app.usage_page.popped,
            .profiler => &app.profiler.popped,
            .workflows => &app.workflows.popped,
        };
    }

    fn page_shown(app: *App, page: page_tabs.Page) *bool {
        return switch (page) {
            .settings => &app.settings_window.shown,
            .usage => &app.usage_page.shown,
            .profiler => &app.profiler.open,
            .workflows => &app.workflows.open,
        };
    }

    fn shown_page(app: *App, place: PageFrame) ?page_tabs.Page {
        for ([_]page_tabs.Page{ .workflows, .profiler, .usage, .settings }) |page| {
            const popped = app.page_popped(page).*;
            if (app.page_shown(page).* and popped == (place == .tab)) return page;
        }
        return null;
    }

    fn close_page(app: *App, ctx: *Context, page: page_tabs.Page) void {
        app.page_popped(page).* = false;
        switch (page) {
            .profiler => app.profiler.close(ctx),
            .workflows => workflows_page.view.close(&app.workflows, ctx),
            .usage => app.usage_page.close(ctx),
            .settings => {
                app.settings_window.reset();
                app.palette.close();
                ctx.focus = .none;
                ctx.refresh(@src());
            },
        }
    }

    /// Shows the tab of `page`, or the chat for null. The pages that go keep their state.
    fn select_page_tab(app: *App, ctx: *Context, page: ?page_tabs.Page) void {
        for (std.enums.values(page_tabs.Page)) |each| {
            if (!app.page_popped(each).*) continue;
            if (each == .settings and page != .settings and app.settings_window.shown) {
                app.palette.close();
            }
            app.page_shown(each).* = each == page;
        }
        ctx.focus = .none;
        ctx.refresh(@src());
    }

    /// Reads the popped pages for this frame. One tab shows: the page that just came wins.
    fn settle_page_tabs(app: *App, ctx: *Context) void {
        const previous = app.page_tabs.active;
        app.page_tabs = .{};
        var shown: u32 = 0;
        for (std.enums.values(page_tabs.Page)) |page| {
            if (!app.page_popped(page).*) continue;
            app.page_tabs.popped.insert(page);
            if (!app.page_shown(page).*) continue;
            shown += 1;
            if (app.page_tabs.active == null or page != previous) app.page_tabs.active = page;
        }
        if (shown > 1) app.select_page_tab(ctx, app.page_tabs.active);
    }

    /// Draws a utility page in its modal or its tab. True: Cmd+W closed the page.
    fn draw_page(
        app: *App,
        ctx: *Context,
        page: page_tabs.Page,
        size: titan.metrics.Size,
    ) Error!bool {
        for (ctx.frame_events()) |*event| {
            if (event.handled or event.data != .key) continue;
            const key = event.data.key;
            if (key.action == .press and key.code == .codepoint and
                key.codepoint == 'w' and key.mods.is_command())
            {
                ctx.handle(event, @src());
                _ = app.close_key(ctx);
                return true;
            }
        }
        app.show_theme(ctx);
        switch (page) {
            // Settings reads Escape after its own fields and lists.
            .settings => {
                try app.draw_settings(ctx);
                return false;
            },
            .usage => {
                try app.usage_page.draw(ctx, size.width);
                if (app.usage_page.take_surface_action() == .open_profiler) {
                    const popped = app.usage_page.popped;
                    app.profiler.popped = popped;
                    app.profiler.open = true;
                    if (popped) {
                        app.select_page_tab(ctx, .profiler);
                    } else {
                        app.usage_page.close(ctx);
                        _ = app.usage_page.take_surface_action();
                    }
                    ctx.refresh(@src());
                }
            },
            .profiler => {
                try app.profiler.draw(
                    ctx,
                    &app.ui_state.settings.profiler_live,
                    app.wall_ms,
                    size,
                );
                if (app.profiler.take_surface_action() == .open_usage) {
                    const popped = app.profiler.popped;
                    app.usage_page.popped = popped;
                    app.usage_page.shown = true;
                    if (popped) {
                        app.select_page_tab(ctx, .usage);
                    } else {
                        app.profiler.close(ctx);
                        _ = app.profiler.take_surface_action();
                    }
                    ctx.refresh(@src());
                }
            },
            .workflows => try workflows_page.view.draw(
                &app.workflows,
                ctx,
                app.gpa,
                app.wall_ms,
                size,
            ),
        }
        if (!app.page_shown(page).*) return false;
        for (ctx.frame_events()) |*event| {
            if (event.handled or event.data != .key) continue;
            const key = event.data.key;
            if (key.action != .press or key.code != .escape) continue;
            ctx.handle(event, @src());
            if (app.page_popped(page).*)
                app.select_page_tab(ctx, null)
            else
                app.close_page(ctx, page);
            break;
        }
        return false;
    }

    /// The strip of the popped pages and the page that fills the center. True: a page fills it.
    fn draw_page_tabs(app: *App, ctx: *Context, center: Center) Error!bool {
        if (app.page_tabs.popped.count() == 0) return false;
        switch (try page_tabs.draw_strip(ctx, &app.page_tabs)) {
            .none => {},
            .chat => app.select_page_tab(ctx, null),
            .select => |page| app.select_page_tab(ctx, page),
            .close => |page| app.close_page(ctx, page),
        }
        const page = app.page_tabs.active orelse return false;
        const box = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .tag("page_tab_body").flex_col().w(.grow).h(.grow).overflow_hidden());
        defer box.end(ctx);
        // The strip or an earlier key of this frame closed it.
        if (!app.page_shown(page).*) return true;
        const strip = diff_view.Sizes.of(&ctx.metrics).strip;
        const size: titan.metrics.Size = .{
            .width = center.width,
            .height = @max(0, center.body_height + strip - app.page_tabs.height(ctx)),
        };
        if (page == .settings) app.settings_window.panel_size = size;
        _ = try app.draw_page(ctx, page, size);
        return true;
    }

    /// Lists remembered open sessions present in the sidebar, excluding `current_id`.
    pub fn reopen_candidates(
        app: *const App,
        current_id: ?[]const u8,
        out: [][]const u8,
    ) usize {
        var count: usize = 0;
        const cap = @min(out.len, session_views.REOPEN_MAX);
        for (app.views.items) |*view| {
            if (count >= cap) break;
            if (!view.visited) continue;
            const id = view.session.text();
            if (current_id) |cur| if (std.mem.eql(u8, cur, id)) continue;
            if (app.find_session(id) == null) continue;
            out[count] = id;
            count += 1;
        }
        return count;
    }

    pub fn set_auto_skills(app: *App, names: []const []const u8) void {
        app.auto_skills_len = 0;
        for (names) |name| {
            if (app.auto_skills_len >= AUTO_SKILLS_MAX) break;
            if (name.len == 0 or name.len > SKILL_NAME_BYTES_MAX) continue;
            var dup = false;
            for (app.session_auto_skills[0..app.auto_skills_len]) |*existing| {
                if (std.mem.eql(u8, existing.text(), name)) {
                    dup = true;
                    break;
                }
            }
            if (dup) continue;
            var slot = &app.session_auto_skills[app.auto_skills_len];
            @memcpy(slot.bytes[0..name.len], name);
            slot.len = @intCast(name.len);
            app.auto_skills_len += 1;
        }
    }

    /// Finds the next configured automatic skill not yet enabled in the loaded session catalog.
    pub fn auto_skills_tick(app: *App) ?u32 {
        if (app.current() == null or app.auto_skills_checked or app.switching or
            app.awaiting() or app.agent_exited or !app.palette.loaded)
        {
            return null;
        }
        if (app.auto_skills_len == 0) {
            app.auto_skills_checked = true;
            return null;
        }
        const prefix = palette_file.SKILL_PREFIX;
        for (app.palette.entries.items, 0..) |entry, i| {
            if (entry.kind != .skill or entry.on) continue;
            const full = app.palette.store.items[entry.name.start..][0..entry.name.len];
            const short = if (std.mem.startsWith(u8, full, prefix))
                full[prefix.len..]
            else
                full;
            for (app.session_auto_skills[0..app.auto_skills_len]) |*want| {
                if (std.mem.eql(u8, short, want.text())) return @intCast(i);
            }
        }
        app.auto_skills_checked = true;
        return null;
    }

    pub fn set_kickoff(app: *App, prompt: []const u8) void {
        const clipped = markdown.clip_utf8(prompt, KICKOFF_BYTES_MAX);
        @memcpy(app.kickoff_bytes[0..clipped.len], clipped);
        app.kickoff_len = @intCast(clipped.len);
    }

    /// Sends a pending kickoff prompt once ready, or restores it to the composer on agent exit.
    pub fn kickoff_tick(app: *App) bool {
        if (app.current() == null or app.kickoff_len == 0) return false;
        if (app.switching or app.awaiting()) return false;
        if (!app.agent_exited and app.send_blocked() != null) return false;
        var buf: [KICKOFF_BYTES_MAX]u8 = undefined;
        const len = app.kickoff_len;
        @memcpy(buf[0..len], app.kickoff_bytes[0..len]);
        app.kickoff_len = 0;
        const prompt = buf[0..len];
        if (app.agent_exited) {
            app.composer.set_text(prompt);
            return false;
        }
        app.composer.set_text(prompt);
        app.ask(.{ .submit = if (app.turn_running()) .steer else .queue });
        return true;
    }

    /// True when a send should be deferred rather than dropped (starting, switching, awaiting).
    pub fn send_holds(app: *const App) bool {
        return app.ymir_starting() or app.switch_blocked() != null;
    }

    pub fn hold_send(app: *App, mode: wire.TurnMode) void {
        const id = app.current() orelse return;
        app.held_send = mode;
        app.held_send_session = .of(id);
    }

    /// Replays a deferred send only for its owning session once ready; discards on session switch.
    pub fn held_tick(app: *App) ?wire.TurnMode {
        const cur = app.current() orelse return null;
        if (app.held_send == null) return null;
        const owner = app.held_send_session orelse {
            app.held_send = null;
            return null;
        };
        if (!std.mem.eql(u8, cur, owner.text())) {
            app.held_send = null;
            app.held_send_session = null;
            return null;
        }
        if (app.switching or app.awaiting() or app.send_blocked() != null) return null;
        const mode = app.held_send.?;
        app.held_send = null;
        app.held_send_session = null;
        if (std.mem.trim(u8, app.composer.text(), " \t\r\n").len == 0) return null;
        return mode;
    }

    /// Whether the strip of an exited agent shows: the open session's agent is gone and no host
    /// strip takes its place.
    /// reference: src/gui/app_center.odin:174-178 (a stale host draws its own strip)
    fn exited_strip_shown(app: *const App, ctx: *const Context) bool {
        return ctx.metrics.unit == .pixel and app.agent_exited and app.current() != null and
            app.host_status.height(ctx) == 0;
    }

    /// The height of the exited strip with its space below, as `HostStatus.height`.
    fn exited_strip_height(app: *const App, ctx: *const Context) f32 {
        if (!app.exited_strip_shown(ctx)) return 0;
        const metrics = &ctx.metrics;
        return metrics.control_height(.medium) + 2 * metrics.gap(.xs) + metrics.gap(.sm);
    }

    /// The late prompt that the open session's center offers to leave.
    fn late_prompt(app: *const App) ?*const PendingTurnStart {
        if (app.current() == null or app.active_subagent_tab() != null) return null;
        const slot = app.queues.late_slot(app.current()) orelse return null;
        return &slot.turn_start.?;
    }

    /// The row that leaves a late prompt has its own height: a small window keeps it.
    fn late_prompt_height(app: *const App, ctx: *const Context) f32 {
        return if (app.late_prompt() == null) 0 else ctx.metrics.line;
    }

    /// The strip right above the composer while the open session's agent is gone: a danger dot,
    /// "The agent exited" and Restart, which does what a click on the session in the sidebar
    /// does.
    /// reference: src/gui/app_center.odin:170-203 (draw_ymir_exited; texts i18n.odin:1708,
    /// 1734, 1740)
    fn draw_exited_strip(app: *App, ctx: *Context) Error!void {
        if (!app.exited_strip_shown(ctx)) return;
        const id = app.current() orelse return;
        var tree = elements.open(ctx);
        defer tree.close();
        var outer = try tree.begin(ctx, div().at(@src()).flex_col().w(.grow).pb(.sm));
        defer outer.end(ctx);
        var strip = try outer.begin(ctx, div().at(@src()).tag("ymir_exited").w(.grow).bg(.input)
            .border(.thin).overlay_border().rounded(.inner).p(.xs).gap(.sm).items_center());
        defer strip.end(ctx);
        const dot_box = try strip.begin(ctx, div().at(@src()).flex_col().pl(.sm));
        try kit.StatusDot.show(ctx, @src(), .danger, "Exited", .{});
        dot_box.end(ctx);
        const text_slot = try strip.lower_id(ctx, div().at(@src()).flex_col().w(.grow)
            .overflow_x_hidden()
            .child(kit.Label.new("The agent exited").whitespace_nowrap().text_color(.danger)));
        try titan.Tooltip.new(text_slot).text("The agent exited").side(.above).show(ctx);
        const clicked = try titan.Button.wide(ctx, @src(), "Restart", .{ .tag = "ymir_restart" });
        if (ctx.find_tag("ymir_restart")) |restart_id| {
            try titan.Tooltip.new(restart_id)
                .text("Start the agent again for this session")
                .side(.above)
                .show(ctx);
        }
        if (clicked) {
            if (app.find_session(id)) |index| {
                app.ask(.{ .open = index });
            } else {
                app.ask(.restart_session);
            }
            ctx.refresh(@src());
        }
    }

    /// Formats the agent exit notice from wire exit info and optional error detail.
    pub fn ymir_exit_text(
        buffer: []u8,
        code: ?i64,
        signal: ?i64,
        detail: []const u8,
    ) []const u8 {
        var base_buf: [128]u8 = undefined;
        const base = if (signal) |sig| blk: {
            if (sig != 0) {
                var sig_buf: [32]u8 = undefined;
                const name = signal_label(&sig_buf, sig);
                break :blk std.mem.print(&base_buf, "The agent was stopped by {s}", .{name}) catch
                    "The agent exited";
            }
            break :blk "The agent exited";
        } else if (code) |c| blk: {
            if (c != 0) {
                break :blk std.mem.print(&base_buf, "The agent exited with code {d}", .{c}) catch
                    "The agent exited";
            }
            break :blk "The agent exited";
        } else "The agent exited";
        const trimmed = std.mem.trim(u8, detail, " \t\r\n");
        if (trimmed.len == 0) {
            return std.mem.print(buffer, "{s}", .{base}) catch buffer[0..0];
        }
        return std.mem.print(buffer, "{s}: {s}", .{ base, trimmed }) catch buffer[0..0];
    }

    fn trim_views(app: *App) void {
        if (app.views.items.len < VIEWS_MAX) return;
        var oldest = app.views.pop().?;
        oldest.deinit(app.gpa);
    }

    /// Apply an order once, after the host (or the script) supplies the roster.
    pub fn restore_subagent_order(app: *App) void {
        if (!app.order_pending) return;
        app.order_pending = false;
        const view = &app.views.items[0];
        for (view.order.items) |*tab| {
            if (!view.dismissed.blocks_tab(tab.id.text())) {
                app.subagents.restore(tab.id.text(), tab.pinned);
            }
        }
    }

    /// An involuntary leave is not Cancel. Keep the edited row before restoring its draft.
    pub fn keep_queue_edit(app: *App) queue_file.Error!void {
        const key = switch (app.composer.editing) {
            .none => return,
            .queue, .steer => |value| value,
        };
        if (app.remote_edit.active) {
            const session = app.current() orelse {
                app.remote_edit.clear(app.gpa);
                app.composer.end_edit();
                return;
            };
            const q = try app.queues.get(app.gpa, session);
            const raw = app.composer.text();
            const body = if (raw.len != 0) raw else app.remote_edit.original.items;
            if (body.len != 0) {
                try q.reserve_prompt(app.gpa, body);
                _ = q.push(body);
                q.modes[q.count - 1] = app.remote_edit.mode;
            }
            app.remote_edit.clear(app.gpa);
            app.composer.end_edit();
            return;
        }
        const q = app.local_queue() orelse return error.InvalidQueue;
        const i = q.find(key) orelse return error.InvalidQueue;
        try q.replace(app.gpa, i, app.composer.text());
        app.composer.end_edit();
    }

    /// Admit the destination before subscribing. Otherwise a full parked store could leave
    /// the open session with pending steers but nowhere to recover their text on exit.
    pub fn reserve_session(
        app: *App,
        id: []const u8,
    ) (queue_file.Error || error{SessionIdTooLong})!void {
        if (id.len == 0 or id.len > SESSION_ID_BYTES_MAX) return error.SessionIdTooLong;
        const in_flight = if (app.current()) |cur| app.has_pending_turn_start(cur) else false;
        const protect = app.pending.count != 0 or app.shell_item_len != 0 or in_flight;
        _ = try app.queues.reserve(app.gpa, id, if (protect) app.current() else null);
    }

    /// Marks `id` as the open session and selects it; the timeline view starts again.
    pub fn set_current(
        app: *App,
        id: []const u8,
    ) (queue_file.Error || error{SessionIdTooLong})!void {
        return app.switch_session(id, .existing);
    }

    pub fn switch_session(
        app: *App,
        id: []const u8,
        kind: SessionKind,
    ) (queue_file.Error || error{SessionIdTooLong})!void {
        app.start_worktree.cancel_start();
        try app.reserve_session(id);
        // The composer keeps a draft per session.
        const same = if (app.current()) |old| std.mem.eql(u8, old, id) else false;
        if (same and app.active_subagent_tab() != null) app.activate_subagent_tab(null);
        if (!same) {
            try app.put_away();
            const at = app.view_index(id);
            if (at == null) try app.views.ensureUnusedCapacity(app.gpa, 1);
            if (app.session_panel_keeps.items.len < SESSION_PANEL_KEEPS_MAX) {
                try app.session_panel_keeps.ensureUnusedCapacity(app.gpa, 1);
            }
            const same_root = if (app.current()) |old|
                std.mem.eql(u8, app.btw.parent_of(old), app.btw.parent_of(id))
            else
                false;
            // Keep `app.subagents` in place across `/btw` tab switches of the same root.
            if (app.current()) |old| {
                if (!same_root) {
                    if (!app.order_pending) {
                        try app.views.items[0].keep(app.gpa, &app.subagents);
                    }
                    app.stash_subagents(app.btw.parent_of(old));
                }
                app.views.items[0].panel_seen = true;
                app.views.items[0].panel_hidden = app.panels.hidden.get(.right);
                app.views.items[0].viewed_ms = app.next_view_ms(app.toasts.live_ms orelse 0);
                app.views.items[0].mode_highlight = app.status.mode_highlight_state;
                app.view.mark_session_seen(app.gpa, &app.timeline, old);
                app.save_session_panel_keep();
            } else if (app.new_draft_key.len != 0 and kind == .existing) {
                try app.composer.leave(app.gpa, app.new_draft_key);
            }
            var view: session_views.View = if (at) |i|
                app.views.orderedRemove(i)
            else
                .{ .session = .of(id) };
            view.visited = true;
            view.released = false;
            view.viewed_ms = app.next_view_ms(app.toasts.live_ms orelse 0);
            if (view.panel_seen) app.panels.hidden.set(.right, view.panel_hidden);
            app.trim_views();
            app.views.insertAssumeCapacity(0, view);
            app.order_pending = view.order.items.len != 0;
            app.shell_item_len = 0;
            app.composer.clear_failure_notice();
            app.composer.arrive(app.gpa, id);
            if (app.queues.slot_for(id)) |slot| {
                slot.watching = false;
                app.set_shell_item(slot.shell[0..slot.shell_len]);
                std.mem.swap(queue_file.Queue, &slot.pending, &app.pending);
                app.composer.restore(app.gpa, &slot.queue.recovered, &slot.queue.continuation);
            }
            app.clear_session_view(same_root);
            app.load_session_panel_keep(id);
        }
        @memcpy(app.current_bytes[0..id.len], id);
        app.current_len = @intCast(id.len);
        if (!same) app.nav_history.record(id);
        if (app.find_session(id)) |index| app.selected = index;
        app.reset_panels();
        if (!same) app.restore_choices(id);
        if (app.views.items.len > 0) {
            app.status.mode_highlight_state = app.views.items[0].mode_highlight;
        }
    }

    fn find_session_panel_keep(app: *const App, id: []const u8) ?usize {
        for (app.session_panel_keeps.items, 0..) |*entry, i| {
            if (std.mem.eql(u8, entry.session.text(), id)) return i;
        }
        return null;
    }

    /// Promotes `id`'s keep entry to the MRU end (tail) of `session_panel_keeps`.
    fn touch_session_panel_keep(app: *App, id: []const u8) ?usize {
        const idx = app.find_session_panel_keep(id) orelse return null;
        const last = app.session_panel_keeps.items.len - 1;
        if (idx != last) {
            const entry = app.session_panel_keeps.orderedRemove(idx);
            app.session_panel_keeps.appendAssumeCapacity(entry);
        }
        return last;
    }

    fn is_active_root_keep(app: *const App, id: []const u8) bool {
        const cur = app.current() orelse return false;
        if (std.mem.eql(u8, id, cur)) return true;
        return std.mem.eql(u8, id, app.btw.parent_of(cur));
    }

    fn evict_session_panel_keep(app: *App) void {
        var victim: usize = 0;
        for (app.session_panel_keeps.items, 0..) |*entry, i| {
            if (!app.is_active_root_keep(entry.session.text())) {
                victim = i;
                break;
            }
        }
        var oldest = app.session_panel_keeps.orderedRemove(victim);
        oldest.choices.deinit(app.gpa);
    }

    /// The keep of view `id`, made when it has none. Reused entries promote to the MRU end;
    /// eviction drops the least recently used entry other than the active root session. Null:
    /// the id does not fit, or no memory for a new keep (the view's choices are then not kept).
    pub fn panel_keep_entry(app: *App, id: []const u8) ?*SessionPanelKeep {
        if (id.len == 0 or id.len > SESSION_ID_BYTES_MAX) return null;
        if (app.touch_session_panel_keep(id)) |idx| return &app.session_panel_keeps.items[idx];
        if (app.session_panel_keeps.items.len < SESSION_PANEL_KEEPS_MAX) {
            app.session_panel_keeps.ensureUnusedCapacity(app.gpa, 1) catch return null;
        } else {
            app.evict_session_panel_keep();
        }
        app.session_panel_keeps.appendAssumeCapacity(.{ .session = .of(id) });
        return &app.session_panel_keeps.items[app.session_panel_keeps.items.len - 1];
    }

    fn save_session_panel_keep(app: *App) void {
        const shown = app.diff_view_id() orelse return;
        const entry = app.panel_keep_entry(shown.text()) orelse return;
        entry.right_item = app.right_item();
        entry.choices.exchange(app.timeline_of(shown.text()));
        entry.surface = app.diff.surface;
        entry.terminal = app.terminals.selected;
        app.keep_diff(&entry.diff);
        app.git.save_keep(&entry.git);
        app.save_file_keep(&entry.file);
    }

    fn keep_diff(app: *const App, keep: *diff_view.PanelKeep) void {
        if (app.diff_put) |pending| {
            keep.* = pending.keep;
            keep.split = app.diff.split;
            keep.wrap = app.diff.wrap;
            keep.whitespace = app.diff.whitespace;
            keep.hide_tests = app.diff.hide_tests;
            keep.tree = app.diff.tree;
        } else app.diff.save_keep(keep, 0, 0);
        const find = &app.diff.find;
        keep.query_len = find.len;
        keep.finding = find.shown;
        @memcpy(keep.query[0..find.len], find.query[0..find.len]);
    }

    fn save_file_keep(app: *const App, keep: *FileKeep) void {
        const path = app.files.open_path() orelse "";
        @memcpy(keep.bytes[0..path.len], path);
        keep.len = @intCast(path.len);
        keep.shown = app.diff.file_shown;
        keep.first_row = app.files.body.first;
        keep.scroll_x = app.files.scroll_x;
        keep.active_line = app.files.active_line;
        keep.find_shown = app.files.find.shown;
        const qlen = @min(app.files.find.len, keep.find_query.len);
        keep.find_query_len = qlen;
        @memcpy(keep.find_query[0..qlen], app.files.find.query[0..qlen]);
    }

    /// The view's file tab comes back; its source loads again when the tab shows.
    fn load_file_keep(app: *App, keep: *const FileKeep) void {
        app.files.close();
        app.files.scroll_x = 0;
        app.files.active_line = null;
        app.diff.file_shown = false;
        if (keep.len == 0) {
            if (app.dock.find_opt(.file) != null) app.dock_close(.file);
            return;
        }
        if (app.files.open(.{ .path = keep.bytes[0..keep.len] })) {
            const docked_files = app.dock.find_opt(.files);
            if (docked_files) |place| {
                if (app.dock.find_opt(.file) == null) {
                    const shown = app.dock.leaf(place.leaf).?.shown();
                    app.dock_open(.file, place.leaf);
                    if (!keep.shown) app.dock.show(shown);
                }
            }
            app.diff.file_shown = keep.shown and
                app.dock.find_opt(.file) == null and docked_files == null;
            app.files.body.first = keep.first_row;
            app.files.scroll_x = keep.scroll_x;
            app.files.active_line = keep.active_line;
            app.files.find.shown = keep.find_shown;
            const qlen = @min(keep.find_query_len, app.files.find.query.len);
            app.files.find.len = qlen;
            @memcpy(app.files.find.query[0..qlen], keep.find_query[0..qlen]);
            app.files.find.synced = false;
        } else if (app.dock.find_opt(.file) != null) {
            app.dock_close(.file);
        }
    }

    /// The view the diff panel belongs to: the active subagent tab's, else the session's.
    pub fn diff_view_id(app: *const App) ?session_views.Id {
        if (app.active_subagent_tab()) |tab| return .of(app.subagent_tab_id(tab));
        const id = app.current() orelse return null;
        return .of(id);
    }

    /// The view on screen changed from `left` (a subagent tab or the session). Its diff choices
    /// are kept and the new view's come back, on every source: the recorded source is the
    /// view's own changes, and a subagent's Git source is its own worktree, so both load again
    /// (src/gui/app_panel_keep.odin:123-160, src/gui/app_subagent_git.odin:75-96,
    /// src/gui/app_subagents.odin:469-472, 835-847).
    fn switch_diff_view(app: *App, left: ?session_views.Id) void {
        const shown = app.diff_view_id() orelse {
            if (left != null) app.composer.clear_failure_notice();
            return;
        };
        if (left) |old| {
            if (std.mem.eql(u8, old.text(), shown.text())) return;
            if (app.panel_keep_entry(old.text())) |entry| {
                entry.right_item = app.right_item();
                entry.choices.exchange(app.timeline_of(old.text()));
                entry.surface = app.diff.surface;
                entry.terminal = app.terminals.selected;
                app.keep_diff(&entry.diff);
                app.save_file_keep(&entry.file);
            }
        }
        app.composer.clear_failure_notice();
        // Never show the previous subagent while the new request is pending or fails.
        app.diff.subagent.clear();
        app.take_diff(&.{});
        app.diff.truncated = false;
        app.restore_choices(shown.text());
        // Switching between Main and a subagent tab stays within the same session; do not trigger
        // a cross-session unseen divider reveal on return.
        app.timeline_of(shown.text()).loaded_seen_checked = true;
        app.restore_surface(shown.text());
        const no_file: FileKeep = .{};
        app.load_file_keep(if (app.find_session_panel_keep(shown.text())) |i|
            &app.session_panel_keeps.items[i].file
        else
            &no_file);
        app.diff_put = null;
        const keep: diff_view.PanelKeep = if (app.find_session_panel_keep(shown.text())) |i|
            app.session_panel_keeps.items[i].diff
        else
            .{};
        const pick = if (keep.seen) keep.pick else app.diff.pick;
        if (keep.seen) {
            app.diff.pick = pick;
            app.diff.turn = keep.turn;
            app.diff.split = keep.split;
            app.diff.wrap = keep.wrap;
            app.diff.whitespace = keep.whitespace;
            app.diff.hide_tests = keep.hide_tests;
            app.diff.tree = keep.tree;
            app.diff_put = .{ .view = shown, .keep = keep };
        } else if (pick.recorded()) {
            // diff_reset: a view never shown lists all its changes, with no choices.
            app.diff.pick = .all;
            app.diff.turn = 0;
        }
        app.ask_diff();
    }

    /// After a diff load: the kept choices of the view on screen go on its files. A subagent
    /// whose timeline is not read yet waits (the diff then lists the session's edits).
    pub fn put_diff_keep(app: *App) void {
        const kept = app.diff_put orelse return;
        const shown = app.diff_view_id() orelse return;
        if (!std.mem.eql(u8, kept.view.text(), shown.text())) {
            app.diff_put = null;
            return;
        }
        if (app.active_subagent_tab()) |tab| {
            if (app.diff.pick.recorded() and !app.subagent_shown(tab)) return;
        }
        app.diff.put_keep(&kept.keep);
        app.diff_put = null;
    }

    fn timeline_of(app: *App, id: []const u8) *timeline_view.View {
        if (app.current()) |root| if (std.mem.eql(u8, root, id)) return &app.view;
        return &app.subagent_view;
    }

    fn restore_choices(app: *App, id: []const u8) void {
        const view = app.timeline_of(id);
        view.reset();
        if (app.touch_session_panel_keep(id)) |i| {
            app.session_panel_keeps.items[i].choices.exchange(view);
        }
        view.restore_scroll_anchor();
    }

    pub fn right_item(app: *const App) ?dock_file.Item {
        const right = app.dock.sides().right;
        if (right == .none) return null;
        return app.dock.nodes[@backingInt(right)].leaf.shown();
    }

    fn restore_surface(app: *App, id: []const u8) void {
        app.diff.surface = .diff;
        app.diff.find = .{};
        app.terminals.selected = null;
        const i = app.find_session_panel_keep(id) orelse return;
        const keep = &app.session_panel_keeps.items[i];
        if (keep.right_item) |item| {
            const right = app.dock.sides().right;
            if (right != .none) {
                if (app.dock.find_opt(item)) |place| {
                    if (place.leaf == right) app.dock.show(item);
                } else if (item.optional()) app.dock_open(item, right);
            }
        }
        app.diff.surface = keep.surface;
        app.diff.find.len = keep.diff.query_len;
        app.diff.find.shown = keep.diff.finding;
        const query = keep.diff.query[0..keep.diff.query_len];
        @memcpy(app.diff.find.query[0..query.len], query);
        const terminal = keep.terminal orelse return;
        for (app.terminals.slots) |slot| if (slot) |tab| {
            if (tab.id == terminal) app.terminals.selected = terminal;
        };
    }

    fn load_session_panel_keep(app: *App, id: []const u8) void {
        app.restore_surface(id);
        if (app.touch_session_panel_keep(id)) |idx| {
            const entry = &app.session_panel_keeps.items[idx];
            app.diff.load_keep(&entry.diff);
            if (entry.diff.seen) app.diff_put = .{ .view = entry.session, .keep = entry.diff };
            app.git.load_keep(&entry.git);
            app.load_file_keep(&entry.file);
        } else {
            app.diff.surface = .diff;
            const empty_keep: git_panel.Keep = .{};
            app.git.load_keep(&empty_keep);
            const no_file: FileKeep = .{};
            app.load_file_keep(&no_file);
        }
    }

    fn remove_session_panel_keep(app: *App, id: []const u8) void {
        if (app.find_session_panel_keep(id)) |idx| {
            var removed = app.session_panel_keeps.orderedRemove(idx);
            removed.choices.deinit(app.gpa);
        }
    }

    /// Returns and clears the latest VCS action emitted by the Git panel.
    pub fn take_git_action(app: *App) ?git_panel.Action {
        const action = app.pending_git_action;
        app.pending_git_action = null;
        return action;
    }

    /// Leaves the open session for the project's start view (lesson 134): the session keeps
    /// its draft, its queue and its subagent order as a switch keeps them, and goes on at the
    /// host. No session is open after it.
    pub fn leave_session(app: *App) queue_file.Error!void {
        if (app.current() == null) return;
        try app.put_away();
        if (!app.order_pending) try app.views.items[0].keep(app.gpa, &app.subagents);
        if (app.session_panel_keeps.items.len < SESSION_PANEL_KEEPS_MAX) {
            try app.session_panel_keeps.ensureUnusedCapacity(app.gpa, 1);
        }
        errdefer comptime unreachable;
        if (app.current()) |old| {
            app.view.mark_session_seen(app.gpa, &app.timeline, old);
            app.stash_subagents(app.btw.parent_of(old));
        }
        app.save_session_panel_keep();
        app.order_pending = false;
        app.shell_item_len = 0;
        app.current_len = 0;
        app.nav_history.record("");
        app.composer.clear_failure_notice();
        if (app.new_draft_key.len != 0) app.composer.arrive(app.gpa, app.new_draft_key);
        app.release_timeline();
        app.clear_session_view(false);
        app.diff.surface = .diff;
        const empty_keep: git_panel.Keep = .{};
        app.git.load_keep(&empty_keep);
        app.reset_panels();
    }

    /// The open session goes to the background: its draft, its edited queue row, its
    /// pending steers and its shell line wait in its slot; the box empties.
    fn put_away(app: *App) queue_file.Error!void {
        app.pin_draft_settings = false;
        app.draft_mode = null;
        if (app.intent == .queue_action) app.intent = .none;
        try app.keep_queue_edit();
        if (app.remote_edit.active) app.remote_edit.clear(app.gpa);
        if (app.current()) |old| {
            const in_flight = app.has_pending_turn_start(old);
            if (app.pending.count != 0 or in_flight) _ = try app.queues.get(app.gpa, old);
            try app.composer.leave(app.gpa, old);
            if (app.queues.slot_for(old)) |slot| {
                slot.watching = slot.queue.count != 0 or app.pending.count != 0 or
                    slot.queue.awaiting_steer or in_flight;
                slot.last_seq = app.timeline.last_seq;
                slot.shell_len = @intCast(app.shell_item().len);
                @memcpy(slot.shell[0..slot.shell_len], app.shell_item());
                std.mem.swap(queue_file.Queue, &slot.pending, &app.pending);
            }
        }
        app.pending.reset();
    }

    /// The views of the left session go: its diff, files, title and subagents.
    fn clear_session_view(app: *App, keep_subagents: bool) void {
        app.images.close_all(app.gpa);
        app.diff.clear();
        app.diff_pending = false;
        app.diff_put = null;
        app.turn_reveal_len = 0;
        app.session_path_len = 0;
        app.session_path_checked = false;
        app.files.result = .loading;
        app.files.open_len = 0;
        if (app.dock.find_opt(.file) != null) app.dock_close(.file);
        app.crumb_title_len = 0;
        if (!keep_subagents) {
            app.subagents.clear();
            app.side.forest_cache.invalidate();
            app.stopping_ms = null;
        }
        app.subagents_refresh_due = false;
        app.crumb_menu = .{};
        app.continuation.clear();
        app.agent_exited = false;
        app.session_up = false;
        app.prompt_wait = false;
        app.clear_wait = false;
        app.auto_skills_checked = false;
        app.auto_skills_guard = 0;
        // The end of a run is an alert only when this session was seen to run.
        app.notify_watch = .{};
        app.notify_was_busy = false;
    }

    /// Empties the timeline and frees its buffers past what a switch keeps.
    fn release_timeline(app: *App) void {
        const timeline = &app.timeline;
        timeline.clear();
        if (timeline.rows.capacity > TIMELINE_ROWS_KEPT) timeline.rows.clearAndFree(timeline.gpa);
        if (timeline.store.capacity > TIMELINE_STORE_BYTES_KEPT) {
            timeline.store.clearAndFree(timeline.gpa);
        }
        if (timeline.code_spans.capacity > TIMELINE_SPANS_KEPT) {
            timeline.code_spans.clearAndFree(timeline.gpa);
        }
    }

    /// The panels of a session start again at every session change.
    fn reset_panels(app: *App) void {
        if (app.view.find.shown) app.focus = app.view.find.saved_pane;
        app.view.reset_content();
        app.view.release_lines(app.gpa);
        app.status.usage.select(.quota);
        app.status.clear();
        app.sandbox_view.clear_settings(app.gpa);
        app.settings_window.reset();
        app.usage_page.shown = false;
        app.profiler.close_other(app.current() orelse "");
        app.palette_load.cancel();
        app.palette.forget();
        app.skills.close();
    }

    /// Read the title from the same full snapshot as the timeline. A resync replaces both.
    pub fn load_current(
        app: *App,
        scratch: Allocator,
        id: []const u8,
        snapshot: *const wire.Snapshot,
        session_kind: SessionKind,
    ) (ymir_client.timeline.Error || queue_file.Error ||
        error{ SessionIdTooLong, WrongSession })!void {
        var built: Timeline = .init(app.gpa);
        defer built.deinit();
        try built.load(scratch, snapshot.*);
        try app.show_current(id, snapshot, &built, session_kind);
    }

    /// Shows `id` with `built`, the timeline of `snapshot`; `built` gets the timeline shown
    /// before (the caller frees it).
    pub fn show_current(
        app: *App,
        id: []const u8,
        snapshot: *const wire.Snapshot,
        built: *Timeline,
        session_kind: SessionKind,
    ) (queue_file.Error || error{ SessionIdTooLong, WrongSession })!void {
        if (!std.mem.eql(u8, id, snapshot.session.id)) return error.WrongSession;
        // An edited queue row is kept for the old session before the new timeline shows.
        const again = if (app.current()) |shown| std.mem.eql(u8, shown, id) else false;
        try app.switch_session(id, session_kind);
        app.btw.set_unread(id, false);
        app.agent_exited = false;
        app.session_up = true;
        std.mem.swap(Timeline, &app.timeline, built);
        // A resync replaces the rows under the view: it finds its place again by item.
        if (again) app.view.restore_scroll_anchor();
        app.crumb_title_len = 0;
        app.keep_crumb_title(snapshot.session.title);
        for (app.timeline.rows.items(.kind), 0..) |kind, index| {
            if (app.crumb_title_len != 0) break;
            if (kind == .user_message) app.keep_crumb_title(app.timeline.row(@intCast(index)).body);
        }
    }

    /// Restores a warm cached session immediately without waiting on a subscribe snapshot.
    /// `built` receives the previous timeline (which the caller may park or free).
    pub fn show_warm(
        app: *App,
        id: []const u8,
        built: *Timeline,
        title: []const u8,
        state: wire.SessionStatus,
    ) (queue_file.Error || error{SessionIdTooLong})!void {
        try app.switch_session(id, .existing);
        app.btw.set_unread(id, false);
        app.agent_exited = false;
        app.session_up = true;
        std.mem.swap(Timeline, &app.timeline, built);
        app.set_status(id, state);
        app.keep_crumb_title(title);
        for (app.timeline.rows.items(.kind), 0..) |kind, index| {
            if (app.crumb_title_len != 0) break;
            if (kind == .user_message) app.keep_crumb_title(app.timeline.row(@intCast(index)).body);
        }
    }

    /// True while a cold session switch is within its 150 ms previous-frame hold window.
    pub fn should_hold_previous(app: *const App, now_ms: u64) bool {
        return app.warm_sessions.should_hold_previous(now_ms);
    }

    /// Trims cached warm sessions in response to OS memory pressure; returns estimated bytes freed.
    pub fn trim_warm_sessions(app: *App, critical: bool) usize {
        return app.warm_sessions.trim_under_pressure(critical);
    }
    /// The first prompt can arrive after an empty snapshot. Use the changed rows, not the
    /// frame loop, to find it. One item event changes at most one user message.
    pub fn take_crumb_prompt(app: *App, since: u32) void {
        if (app.btw_active() or app.crumb_title_len != 0) return;
        var changes = app.timeline.changes_since(since) orelse return;
        while (changes.next()) |index| {
            const row = app.timeline.row(index);
            if (row.kind != .user_message) continue;
            app.keep_crumb_title(row.body);
            if (app.crumb_title_len > 0) return;
        }
    }

    fn keep_crumb_title(app: *App, value: []const u8) void {
        var clean_buf: [sidebar.TEXT_BYTES_MAX]u8 = undefined;
        const prose = sidebar.title_prose(value, &clean_buf);
        const prefix = markdown.clip_utf8(prose, TITLE_BYTES_MAX);
        const trimmed = std.mem.trim(u8, prefix, " \t\r\n");
        const end = std.mem.findAny(u8, trimmed, "\r\n") orelse trimmed.len;
        const line = std.mem.trimEnd(u8, trimmed[0..end], " \t");
        @memcpy(app.crumb_title_bytes[0..line.len], line);
        app.crumb_title_len = @intCast(line.len);
    }

    /// Keeps the item of a sent shell line; a longer id is not kept.
    pub fn set_shell_item(app: *App, id: []const u8) void {
        if (id.len > ITEM_ID_BYTES_MAX) {
            app.shell_item_len = 0;
            return;
        }
        @memcpy(app.shell_item_bytes[0..id.len], id);
        app.shell_item_len = @intCast(id.len);
    }

    pub fn shell_item(app: *const App) []const u8 {
        return app.shell_item_bytes[0..app.shell_item_len];
    }

    /// The shell line this app sent runs.
    pub fn command_running(app: *const App) bool {
        if (app.shell_item_len == 0) return false;
        const index = app.timeline.find(app.shell_item()) orelse return false;
        return app.timeline.row(index).state == .running;
    }

    /// A setting's value from the server. A theme that this front end does not list shows
    /// its default theme and a notice.
    pub fn take_setting(app: *App, setting: wire.SettingValue) void {
        const key = setting.key;
        const value = setting.value;
        app.status.set_setting(setting);
        if (app.current()) |cur| {
            if (app.status.current[status_file.MODE_SETTING]) |idx| {
                app.btw.set_mode(cur, @fromBackingInt(@intCast(idx)));
            }
        }
        app.palette.schema.take_layer(key, value, setting.scope);
        app.sandbox_view.take_setting(app.gpa, setting);
        const Setting = enum { policy_enabled, subagent_bar_bottom, theme };
        switch (std.meta.stringToEnum(Setting, key) orelse return) {
            .policy_enabled => {
                if (setting.chain.len == 0 and setting.scope != null) {
                    const eff = app.sandbox_view.combine_layers().policy_enabled;
                    app.status.policy_enabled = switch (eff) {
                        .off => .off,
                        .on => .on,
                    };
                }
                return;
            },
            .subagent_bar_bottom => {
                if (value == .bool) app.subagent_bar_bottom = value.bool;
                return;
            },
            .theme => {},
        }
        const name = switch (value) {
            .string => |name| name,
            else => return,
        };
        if (titan.themes.parse(name)) |id| {
            if (titan.themes.listed(id, app.status.host)) return;
        }
        const shown = titan.themes.preset(app.status.theme()).name;
        const kept = markdown.clip_utf8(name, THEME_NAME_BYTES_MAX);
        const note = "theme {s} is not a theme here: {s} shows";
        app.composer.set_notice(.info, note, .{ kept, shown });
    }

    /// The theme of the palette's preview, else the theme in force, into the context.
    fn show_theme(app: *App, ctx: *Context) void {
        const preview = app.palette.preview(&app.status);
        const wanted = preview orelse app.status.theme();
        const local = &app.window_themes;
        if (app.theme_shown) |shown| {
            if (shown == wanted and app.contrast_shown == app.contrast and !local.changed and
                app.theme_preview_shown == (preview != null)) return;
        }
        app.theme_shown = wanted;
        app.theme_preview_shown = preview != null;
        app.contrast_shown = app.contrast;
        local.changed = false;
        const use_local = preview == null and ctx.metrics.unit == .pixel;
        const chosen = if (use_local)
            local.apply(wanted, app.contrast)
        else
            titan.themes.theme_at_contrast(wanted, app.contrast);
        const theme = &ctx.options.theme;
        theme.colors = chosen.colors;
        theme.code = chosen.code;
        theme.source = chosen.source;
        theme.tone = chosen.tone;
        theme.styles.set(.filled, chosen.styles.get(.filled));
        theme.panel_fill = chosen.panel_fill;
        theme.title_fill = chosen.title_fill;
        theme.diff_add_gutter = chosen.diff_add_gutter;
        theme.diff_remove_gutter = chosen.diff_remove_gutter;
        theme.diff_selection_bg = chosen.diff_selection_bg;
        theme.diff_line_number = chosen.diff_line_number;
        theme.diff_add_ink = chosen.diff_add_ink;
        theme.diff_remove_ink = chosen.diff_remove_ink;
    }

    /// Asks the server for `intent` unless the frame asked for another one first.
    pub fn ask(app: *App, intent: Intent) void {
        if (app.intent == .none) app.intent = intent;
    }

    /// A diff read that the user or an open asks for: failed reads before it do not count.
    pub fn ask_diff(app: *App) void {
        app.diff.failed_asks = 0;
        app.diff_pending = true;
    }

    pub fn take_diff(app: *App, files: []const diff_view.FileInput) void {
        const id = app.current() orelse return;
        const index = app.find_session(id);
        const group = if (index) |i| app.sessions.items[i].project else 0;
        const branch = app.side.projects[group].branch.get();
        var base_copy: [diff_view.BRANCH_BYTES_MAX]u8 = undefined;
        const base_slice = app.diff.base();
        const blen = @min(base_slice.len, base_copy.len);
        @memcpy(base_copy[0..blen], base_slice[0..blen]);
        app.diff.load_ordered(files, branch, base_copy[0..blen]) catch |err| {
            app.diff.ask_failed(@errorName(err));
        };
        if (branch.len > 0 and !app.git.has_repo) {
            app.git.set_branch(branch, false, 0, 0, false);
        }
    }

    /// An open session asks for its project's languages: the grammar card shows when a grammar
    /// is missing, until the user answers for that project. It does not take the intent, so no
    /// key of the user's waits behind it.
    pub fn offer_grammars(app: *App) void {
        app.grammars.census_wanted = true;
    }

    /// The intent of the last frames, which the caller now performs.
    pub fn take_intent(app: *App) Intent {
        const intent = app.intent;
        app.intent = .none;
        // The server's Git diff is read-only and safe before trust (runner.zig vcs_diff), so
        // an untrusted tree loads its diff too: no spinner waits for a trust click.
        if (intent == .none and app.diff_pending and app.panels.shown(.right)) {
            app.diff_pending = false;
            return .load_diff;
        }
        if (app.active_subagent_tab() != null) switch (intent) {
            .none,
            .open,
            .create,
            .open_hub,
            .subagent_read,
            .subagent_poll,
            .palette_load,
            .write_setting,
            .set_subagent_model,
            .list_paths,
            .read_path,
            .read_plan,
            .cancel_dialogs,
            .quit_pause_subagents,
            .subagent_resume,
            .cleanup_request,
            .rename_session,
            .refresh_projects,
            .send_prompt,
            => {},
            .older_items => |target| if (target != .subagent) return .none,
            else => return .none,
        };
        if (app.draft_stays(intent)) {
            app.side.pending = null;
            app.fork_before_item_len = 0;
            return .none;
        }
        return intent;
    }

    /// The user goes on to another session, and a draft limit refuses the text in the box: the
    /// box keeps the session and the text, and the notice says why.
    fn draft_stays(app: *App, intent: Intent) bool {
        return switch (intent) {
            .open => |index| index < app.sessions.items.len and
                !app.may_leave(app.session_id(index)),
            .create => app.current() != null and !app.may_leave(null),
            .open_hub => app.current() != null and !app.may_leave(app.new_draft_key),
            .btw, .fork_session => !app.may_leave(null),
            .btw_leave, .btw_close => if (app.current()) |id|
                !app.may_leave(app.btw.parent_of(id))
            else
                false,
            else => false,
        };
    }

    /// Whether the text in the box can become a saved draft, so that the box goes on to the
    /// draft of `to` (null: not known). False: the notice says which limit refuses it.
    pub fn may_leave(app: *App, to: ?[]const u8) bool {
        const key = app.current() orelse app.new_draft_key;
        if (key.len == 0) return true;
        if (to) |next| if (std.mem.eql(u8, key, next)) return true;
        const limit = app.composer.draft_full(key, to) orelse return true;
        app.composer.refuse_draft(limit);
        return false;
    }

    /// The list of the drafts. When the text in the box has room again, the notice and the list go.
    fn draw_drafts_dialog(app: *App, ctx: *Context) titan.context.Error!void {
        if (app.composer.review_drafts) {
            app.composer.review_drafts = false;
            app.drafts_dialog.show();
            ctx.refresh(@src());
        }
        var names_buffer: [DraftsDialog.ROWS_MAX]DraftsDialog.Name = undefined;
        const drafts = app.composer.drafts.items;
        const names = names_buffer[0..if (app.drafts_dialog.open)
            @min(drafts.len, names_buffer.len)
        else
            0];
        for (names, drafts[0..names.len]) |*name, draft| {
            name.* = app.draft_name(app.composer.draft_key(draft));
        }
        if (!try app.drafts_dialog.draw(ctx, app.gpa, &app.composer, names)) return;
        const key = app.current() orelse app.new_draft_key;
        if (app.composer.draft_full(key, null)) |limit| {
            app.composer.refuse_draft(limit);
        } else if (app.composer.notice_action == .review_drafts) {
            app.composer.clear_notice();
            app.drafts_dialog.open = false;
        }
    }

    fn draft_name(app: *const App, key: []const u8) DraftsDialog.Name {
        if (drafts_file.is_new_key(key)) return .{
            .title = "New session",
            .detail = std.fs.path.basename(key[drafts_file.NEW_PREFIX.len..]),
        };
        const index = app.find_session(key) orelse return .{ .title = key };
        const title = app.session_title(index);
        return .{ .title = if (title.len > 0) title else key };
    }

    fn hub_refused(app: *App, ctx: *Context) bool {
        if (app.current() == null or app.may_leave(app.new_draft_key)) return false;
        ctx.refresh(@src());
        return true;
    }

    pub fn direct_prompt_text(app: *const App) []const u8 {
        return app.direct_prompt.items;
    }

    pub fn clear_direct_prompt(app: *App) void {
        app.direct_prompt.clearRetainingCapacity();
    }

    /// Apply a plan poll outcome: append `/plan` chat rows, clear composer if unchanged,
    /// or show a missing/no-open plan notice.
    pub fn apply_plan_outcome(
        app: *App,
        outcome: plan_view_file.PollOutcome,
    ) plan_view_file.ChatError!void {
        const now = app.toasts.live_ms orelse 0;
        if (outcome.chat_plan) |id| {
            if (app.plan.cached(id)) |plan| {
                const row = try plan_view_file.chat_append(
                    &app.plan,
                    app.gpa,
                    &app.timeline,
                    plan,
                );
                app.view.set_open(row, true);
                app.view.follow_requested = true;
                if (std.hash.Wyhash.hash(0, app.composer.text()) == outcome.chat_composer_hash) {
                    app.composer.sent();
                }
            }
        } else if (outcome.chat_missing) |missing| {
            var buf: [64]u8 = undefined;
            const msg = std.mem.print(&buf, "No plan P{d}", .{missing}) catch unreachable;
            app.toasts.push(.info, msg, now +| toasts_file.ERROR_MS);
        } else if (outcome.chat_no_open) {
            app.toasts.push(.info, plan_view_file.TEXT_NO_OPEN, now +| toasts_file.ERROR_MS);
        }
    }

    /// Perform a pending plan Markdown export and emit the result toast.
    pub fn perform_plan_export(
        app: *App,
        io: std.Io,
        home_dir: ?[]const u8,
        fallback_dir: []const u8,
        headless: bool,
    ) bool {
        const plan_id = app.plan.take_export() orelse return false;
        const plan = app.plan.cached(plan_id) orelse return false;
        const now = app.toasts.live_ms orelse 0;
        const saved = plan_view_file.export_markdown(
            app.gpa,
            io,
            plan,
            home_dir,
            fallback_dir,
            headless,
        ) catch null;
        if (saved) |path| {
            defer app.gpa.free(path);
            var buf: [toasts_file.PATH_BYTES_MAX]u8 = undefined;
            const msg = std.mem.print(&buf, "{s}{s}", .{
                plan_view_file.TEXT_EXPORTED_PREFIX, path,
            }) catch path;
            app.toasts.push(.success, msg, now +| toasts_file.ERROR_MS);
        } else {
            app.toasts.push(.failure, plan_view_file.TEXT_EXPORT_FAILED, now +|
                toasts_file.ERROR_MS);
        }
        return true;
    }

    pub fn request_session_export(app: *App, id: []const u8) void {
        if (id.len == 0) return;
        app.session_export_pending = .of(id);
    }

    pub fn take_session_export(app: *App) ?session_views.Id {
        const pending = app.session_export_pending orelse return null;
        app.session_export_pending = null;
        return pending;
    }

    /// Perform a pending session Markdown export and emit a result toast.
    pub fn perform_session_export(
        app: *App,
        io: std.Io,
        home_dir: ?[]const u8,
        fallback_dir: []const u8,
        headless: bool,
    ) bool {
        const sid = app.take_session_export() orelse return false;
        const id = sid.text();
        const now = app.toasts.live_ms orelse 0;
        const saved = app.export_session_markdown(
            io,
            id,
            home_dir,
            fallback_dir,
            headless,
        ) catch null;
        if (saved) |path| {
            defer app.gpa.free(path);
            var buf: [toasts_file.PATH_BYTES_MAX]u8 = undefined;
            const msg = std.mem.print(&buf, "Exported to {s}", .{path}) catch path;
            app.toasts.push(.success, msg, now +| toasts_file.ERROR_MS);
        } else {
            app.toasts.push(.failure, "Could not export session", now +| toasts_file.ERROR_MS);
        }
        return true;
    }

    fn export_session_markdown(
        app: *const App,
        io: std.Io,
        id: []const u8,
        home_dir: ?[]const u8,
        fallback_dir: []const u8,
        headless: bool,
    ) Allocator.Error!?[]u8 {
        var target_dir: []const u8 = fallback_dir;
        var downloads_buf: ?[]u8 = null;
        defer if (downloads_buf) |buf| app.gpa.free(buf);
        if (!headless) {
            if (home_dir) |home| {
                if (home.len > 0) {
                    const candidate = try app.gpa.print("{s}/Downloads", .{home});
                    downloads_buf = candidate;
                    if (std.Io.Dir.cwd().openDir(io, candidate, .{})) |opened| {
                        var dir = opened;
                        dir.close(io);
                        target_dir = candidate;
                    } else |_| {}
                }
            }
        }
        if (target_dir.len == 0) return null;

        var safe_buf: [256]u8 = undefined;
        const safe_len = @min(id.len, safe_buf.len);
        for (id[0..safe_len], 0..) |ch, i| {
            safe_buf[i] = if (ch == '/' or ch == '\\' or ch == 0) '_' else ch;
        }
        const safe_id = safe_buf[0..safe_len];
        const path = try app.gpa.print("{s}/ymir-session-{s}.md", .{ target_dir, safe_id });
        errdefer app.gpa.free(path);

        var out: std.Io.Writer.Allocating = .init(app.gpa);
        defer out.deinit();
        const title: []const u8 = if (app.find_session(id)) |idx|
            if (app.session_title(idx).len > 0) app.session_title(idx) else id
        else
            id;
        out.writer.print(
            "# {s}\n\nSession: `{s}`\n\n",
            .{ title, id },
        ) catch return error.OutOfMemory;
        const tl: ?*const Timeline = if (app.current()) |cur|
            if (std.mem.eql(u8, cur, id))
                &app.timeline
            else if (app.warm_sessions.peek(id)) |entry|
                &entry.timeline
            else
                null
        else if (app.warm_sessions.peek(id)) |entry|
            &entry.timeline
        else
            null;
        if (tl) |t| {
            timeline_view.write_turn_markdown(
                t,
                0,
                t.row_count(),
                &out.writer,
            ) catch return error.OutOfMemory;
            if (t.row_count() > 0) out.writer.writeByte('\n') catch return error.OutOfMemory;
        }

        var file = std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true }) catch {
            app.gpa.free(path);
            return null;
        };
        defer file.close(io);
        file.writeStreamingAll(io, out.written()) catch {
            app.gpa.free(path);
            return null;
        };
        return path;
    }

    /// Snapshot facts of the active subagent tab for the subagent plan popup.
    pub fn active_subagent_facts(
        app: *const App,
        assigned_buf: *[plan_popup_file.PLAN_IDS_MAX]i64,
    ) ?plan_popup_file.SubagentFacts {
        const tab = app.active_subagent_tab() orelse return null;
        const idx = app.subagents.index_at(tab);
        const id = app.subagents.session_id(idx);
        const ident = &app.subagents.identities[idx];
        const assigned = app.plan.assigned_plans_for(id, assigned_buf);
        return .{
            .id = id,
            .name = if (ident.name_len) |l| ident.name[0..l] else "",
            .display_title = ident.display[0..ident.display_len],
            .display_description = ident.description[0..ident.description_len],
            .task = app.subagents.meta[idx].task.get(),
            .result = app.subagents.meta[idx].result.get(),
            .status = app.subagents.status(idx),
            .own_plan = app.subagents.own_plans[idx],
            .plan = app.subagents.plans[idx],
            .plan_step = app.subagents.plan_steps[idx],
            .plan_pick = app.subagents.plan_picks[idx],
            .plan_popup = app.subagents.plan_popups[idx],
            .plans_ready = app.plan.plans_ready,
            .assigned_plans = assigned,
        };
    }

    fn plan_scale(frame_metrics: *const Metrics) f32 {
        return if (frame_metrics.unit == .pixel) @max(0.5, frame_metrics.line / 20.0) else 1.0;
    }

    fn ask_submit(app: *App, ctx: *Context, mode: wire.TurnMode) Error!void {
        app.card.typed_ms = 0;
        if (try plan_view_file.local_action(
            &app.plan,
            app.gpa,
            app.project_root(),
            app.current(),
            app.composer.editing != .none,
            app.composer.text(),
        )) {
            app.ask(.read_plan);
            ctx.refresh(@src());
            return;
        }
        app.ask(.{ .submit = mode });
    }

    /// Pending Stop timestamp for the active session (`/btw` or Main).
    pub fn active_stopping_ms(app: *const App) ?u64 {
        if (app.current()) |cur| {
            if (app.btw.is_side(cur)) return app.btw.stopping_ms_of(cur);
        }
        return app.stopping_ms;
    }

    /// Sets or clears the pending Stop timestamp of the active session (`/btw` or Main).
    pub fn set_active_stopping_ms(app: *App, ms: ?u64) void {
        if (app.current()) |cur| {
            if (app.btw.is_side(cur)) {
                app.btw.set_stopping_ms(cur, ms);
                return;
            }
        }
        app.stopping_ms = ms;
    }

    /// Clears the pending Stop timestamp of `id` (`/btw` or listed Main).
    pub fn clear_stopping_ms(app: *App, id: []const u8) void {
        if (app.btw.is_side(id)) {
            app.btw.set_stopping_ms(id, null);
            return;
        }
        if (app.listed_session()) |listed| {
            if (std.mem.eql(u8, listed, id)) app.stopping_ms = null;
        }
    }
    /// The open session runs a turn or compacts its context.
    /// Stop sent the abort and the run has not ended, for at most `STOP_WAIT_MS`.
    fn stop_pending(app: *App, ctx: *Context) bool {
        const since = app.active_stopping_ms() orelse return false;
        if (!app.turn_running()) {
            app.set_active_stopping_ms(null);
            return false;
        }
        if (ctx.now_ms >= since +| STOP_WAIT_MS) return false;
        ctx.wake_at(since +| STOP_WAIT_MS, @src());
        return true;
    }

    /// Cancels all open pending dialogs on the active session before switching sessions or
    /// projects (src/gui/app_dialogs.odin:75).
    pub fn cancel_all_dialogs(app: *App) u32 {
        const session = app.current() orelse return 0;
        const added = app.pending_dialog_cancels.collect_open(session, &app.timeline);
        if (added > 0) {
            app.card.answered = true;
            app.ask(.cancel_dialogs);
        }
        return added;
    }

    /// Collects live subagent snapshots of the open window for the quit guard
    /// (src/gui/app_quit.odin:39).
    pub fn collect_quit_subagents(
        app: *const App,
        out: *[QuitDialog.LIVE_MAX]QuitDialog.SubagentSnap,
    ) []const QuitDialog.SubagentSnap {
        var count: usize = 0;
        const n = app.subagent_count();
        for (0..n) |i| {
            const idx: u32 = @intCast(i);
            if (app.subagents.states[idx] != .running) continue;
            if (count >= QuitDialog.LIVE_MAX) break;
            const id = app.subagents.session_id(idx);
            const title = app.subagent_label(idx);
            out[count] = .{
                .id = id,
                .name = id,
                .display_title = title,
                .task = title,
                .model = app.status.model(),
                .session_file = app.current() orelse "",
                .running = true,
                .paused = false,
                .is_ymir = true,
            };
            count += 1;
        }
        return out[0..count];
    }

    /// Evaluates a window close / app quit request (src/gui/app_quit.odin:94).
    /// Returns true if the app may quit immediately; false if the quit dialog opened.
    pub fn request_quit(app: *App, now_ms: u64) bool {
        var live_buf: [QuitDialog.LIVE_MAX]QuitDialog.SubagentSnap = undefined;
        const live = app.collect_quit_subagents(&live_buf);
        const outcome = app.quit_dialog.request(&app.quit_subagents, app.remote_host, live.len);
        if (outcome.remember_setting != null) app.quit_subagents_changed = true;
        if (outcome.pause_subagents) {
            app.quit_dialog.begin_stop(if (live.len > 0) 1 else 0, now_ms);
            app.ask(.quit_pause_subagents);
        }
        return outcome.should_quit;
    }

    /// Returns and clears the latest attention notice produced by `notify_tick`.
    pub fn take_alert(app: *App) ?dialogs_file.AlertNotice {
        const notice = app.pending_alert;
        app.pending_alert = null;
        return notice;
    }

    /// Returns and clears any pending toast undo action that the host shell persists.
    pub fn take_undo(app: *App) ?toasts_file.Action {
        const action = app.pending_undo;
        app.pending_undo = null;
        return action;
    }

    /// Puts a hidden project back at its old place in the sidebar's list
    /// (src/gui/app_toasts.odin:125-130).
    pub fn undo_hide_project(app: *App, cwd: []const u8, index: u32) Allocator.Error!void {
        if (state_file.is_pinned(app.hidden_projects.items, cwd)) {
            _ = try state_file.toggle_pin(app.gpa, &app.hidden_projects, cwd);
        }
        if (state_file.is_pinned(app.ui_state.hidden_projects.items, cwd)) {
            _ = try state_file.toggle_pin(app.gpa, &app.ui_state.hidden_projects, cwd);
        }
        const projects = &app.ui_state.projects;
        if (state_file.is_pinned(projects.items, cwd)) return;
        const owned = try app.gpa.dupe(u8, cwd);
        errdefer app.gpa.free(owned);
        try projects.insert(app.gpa, @min(index, projects.items.len), owned);
    }

    /// Removes `cwd` from hidden projects and puts it back in the sidebar's project list.
    pub fn unhide_project(app: *App, cwd: []const u8) Allocator.Error!void {
        if (cwd.len == 0) return;
        if (state_file.is_pinned(app.hidden_projects.items, cwd)) {
            _ = try state_file.toggle_pin(app.gpa, &app.hidden_projects, cwd);
        }
        if (state_file.is_pinned(app.ui_state.hidden_projects.items, cwd)) {
            _ = try state_file.toggle_pin(app.gpa, &app.ui_state.hidden_projects, cwd);
        }
        app.ui_state.settings.projects_last = app.client_settings.projects_last;
        try state_file.add_project(app.gpa, &app.ui_state, cwd);
        _ = sidebar.add_project_group(app, cwd) catch {};
    }

    /// Applies a toast action (Open Storage, Reopen Session, or Undo reversal)
    /// (src/gui/app_toasts.odin:118).
    pub fn apply_toast_action(app: *App, ctx: *Context, action: toasts_file.Action) void {
        switch (action) {
            .none => return,
            .restore_layout => {
                app.dock_set(app.dock_undo);
                ctx.refresh(@src());
            },
            .open_storage => {
                app.settings_window.open_page(.storage);
                ctx.refresh(@src());
            },
            .reopen_session => |reopen| {
                if (app.find_session(reopen.path.slice())) |idx| {
                    app.ask(.{ .open = idx });
                } else {
                    app.pending_undo = action;
                }
                ctx.refresh(@src());
            },
            .unhide_project => |unhide| {
                app.undo_hide_project(unhide.cwd.slice(), unhide.index) catch |err|
                    app.toasts.push_error(@errorName(err), ctx.now_ms);
                ctx.refresh(@src());
            },
            .unhide_session, .untrash_session => {
                app.pending_undo = action;
                ctx.refresh(@src());
            },
        }
    }

    /// Handles ⌘Z outside an active text edit (or in an empty composer) to run the newest
    /// Undo toast (src/gui/app_toasts.odin:146).
    fn handle_undo_key(app: *App, ctx: *Context) bool {
        if (app.toasts.count == 0) return false;
        const prompt_id = ctx.find_tag("prompt") orelse .none;
        const allow_undo = ctx.focus == .none or
            (ctx.focus == prompt_id and app.composer.text().len == 0);
        if (!allow_undo) return false;
        for (ctx.frame_events()) |*ev| {
            if (ev.handled or ev.data != .key) continue;
            const key = ev.data.key;
            if (key.action != .press) continue;
            const cmd = key.mods.super or key.mods.ctrl;
            if (!cmd or key.mods.shift or key.mods.alt) continue;
            if (key.code != .codepoint or (key.codepoint != 'z' and key.codepoint != 'Z')) continue;
            const action = app.toasts.undo_key(true);
            if (action == .none) return false;
            ctx.handle(ev, @src());
            app.apply_toast_action(ctx, action);
            return true;
        }
        return false;
    }

    /// Says why a return to a session could not show the row that the user left.
    fn report_lost_place(app: *App, view: *timeline_view.View, now_ms: u64) void {
        const reason = view.lost_place orelse return;
        view.lost_place = null;
        app.toasts.push(switch (reason) {
            .read_failed => .failure,
            .too_far => .info,
        }, switch (reason) {
            .read_failed => "Your place in this chat did not load. The nearest messages show.",
            .too_far => "Your place is too far back to load. The oldest loaded messages show.",
        }, now_ms +| toasts_file.ERROR_MS);
    }

    /// Evaluates session attention transitions for the open session and schedules wake timers
    /// (src/gui/app_dialogs.odin:594).
    fn tick_notifications(app: *App, ctx: *Context) void {
        const attention_only = app.client_settings.notify_attention_only;
        if (app.current() != null) {
            const busy = app.turn_running() or app.command_running();
            if (app.notify_was_busy and !busy) {
                app.notify_settled += 1;
            }
            app.notify_was_busy = busy;
            const snap: dialogs_file.NotifySnap = .{
                .busy = busy,
                .dialogs = card_file.open_request_count(&app.timeline),
                .settled = app.notify_settled,
                .aborted = false,
                .failed = app.timeline.rows.len > 0 and
                    app.timeline.row(@intCast(app.timeline.rows.len - 1)).state == .failed,
                .exited = false,
                .attention_only = attention_only,
            };
            if (dialogs_file.notify_tick_session(
                &app.notify_watch,
                snap,
                ctx.now_ms,
                app.project_name(),
                card_file.newest_open_request_title(&app.timeline),
                false,
                ctx,
            )) |notice| {
                app.pending_alert = notice;
            }
        }
        if (app.current()) |cur| app.btw.clear_notice(cur);
        if (app.pending_alert == null) {
            if (app.btw.take_notice(app.current(), attention_only)) |btw_notice| {
                const kind: dialogs_file.NotifyKind = switch (btw_notice.kind) {
                    .none => .none,
                    .input => .input,
                    .failed => .failed,
                    .done => .done,
                };
                if (kind != .none) {
                    const dialog_title = if (btw_notice.asked().len > 0)
                        btw_notice.asked()
                    else
                        "Side chat";
                    app.pending_alert = dialogs_file.AlertNotice.make(
                        kind,
                        app.project_name(),
                        dialog_title,
                        true,
                    );
                }
            }
        }
    }

    fn respond_card(app: *App, answer: card_file.Answer) void {
        if (app.intent != .none) return;
        if (answer == .cancelled and app.card.ask.active()) {
            if (app.card.ask.collect_typed_text(app.gpa)) |typed| {
                defer app.gpa.free(typed);
                if (typed.len > 0) {
                    const existing = app.composer.text();
                    if (existing.len == 0) {
                        app.composer.set_text(typed);
                    } else if (app.gpa.alloc(u8, existing.len + 1 + typed.len)) |joined| {
                        defer app.gpa.free(joined);
                        @memcpy(joined[0..existing.len], existing);
                        joined[existing.len] = '\n';
                        @memcpy(joined[existing.len + 1 ..], typed);
                        app.composer.set_text(joined);
                    } else |_| {}
                }
            } else |_| {}
        }
        app.ask(.{ .respond = answer });
    }

    /// The row menu's End session (src/gui/app_end_session.odin:85): the session open in this
    /// window asks first, and says why; another goes to the host, which closes an idle runner.
    pub fn request_end(app: *App, index: u32) void {
        if (app.is_current(index)) {
            const active_self = app.is_active_session(index);
            const why = EndSession.why_open(.{
                .waiting = if (active_self)
                    app.card.request_len > 0
                else
                    app.sessions.items[index].waiting_len > 0,
                .running = app.turn_runs(index),
            });
            _ = app.end_session.ask(app.session_id(index), EndSession.why_text(why), false);
            return;
        }
        app.ask(.{ .end_request = index });
    }

    /// Settings > Chat width: the widest timeline and composer column, logical pixels.
    pub fn column_width(app: *const App) f32 {
        return state_file.column_width(app.client_settings.chat_width);
    }

    /// A session runs something: a restart in place waits (src/gui/app_rebuild.odin:73,
    /// dev_busy).
    pub fn reload_busy(app: *const App) bool {
        if (app.command_running()) return true;
        if (app.btw_active() and !app.agent_exited and app.turn_running()) return true;
        if (app.btw.any_running()) return true;
        for (0..app.session_count()) |index| {
            if (app.turn_runs(@intCast(index))) return true;
        }
        return false;
    }

    pub fn turn_running(app: *const App) bool {
        if (app.current() == null) return false;
        return app.timeline.busy();
    }

    /// True when the listed session at `index` is actively running a turn.
    pub fn turn_runs(app: *const App, index: u32) bool {
        if (index >= app.session_count()) return false;
        if (app.is_active_session(index)) return !app.agent_exited and app.turn_running();
        return app.session_status(index) == .running;
    }

    /// Interrupts a turn in the current or another open session.
    pub fn stop_turn(app: *App, index: u32, now_ms: u64) void {
        if (index >= app.session_count()) return;
        if (app.is_active_session(index)) {
            if (app.agent_exited) return;
            app.set_active_stopping_ms(@max(now_ms, 1));
            app.ask(.interrupt);
            return;
        }
        app.ask(.{ .stop_turn = index });
    }

    /// The sidebar shows in a frame of `frame_metrics`.
    pub fn sidebar_visible(app: *const App, frame_metrics: *const Metrics) bool {
        var panels = app.panels;
        panels.fit(.of(frame_metrics), frame_metrics.size.width);
        return panels.shown(.left);
    }

    /// The toggle of a side card; the sidebar takes the keys when it shows, and gives them to
    /// the composer when it hides.
    /// True while a modal, settings page or OS file/folder dialog blocks attachments.
    /// reference: src/gui/app_attach.odin:163 (`attach_blocked`)
    pub fn attach_blocked(app: *const App) bool {
        return app.composer.dialog_open or app.modal_shown or app.settings_window.shown or
            app.usage_page.shown;
    }

    pub fn show_image(app: *App) void {
        app.composer.image_preview.shown = true;
        app.images.panel_on = true;
        if (!app.panels.shown(.right)) app.toggle_side(.right);
    }

    /// Whether the right pane is expanded over the center (Settings takes the center).
    pub fn panel_maxed_effective(app: *const App) bool {
        return app.panel_maxed and app.panels.shown(.right) and !app.settings_window.shown and
            !app.usage_page.shown;
    }

    /// Shows the right pane, overriding narrow-window hiding as well.
    pub fn panel_show(app: *App) void {
        _ = app.panels.panel_show();
        if (app.current() != null) app.ask_diff();
    }

    /// Expands the right pane (showing it first when hidden or narrow) or restores the layout.
    pub fn panel_max_toggle(app: *App) void {
        if (!app.panel_maxed) app.panel_show();
        app.panel_maxed = !app.panel_maxed;
    }

    fn toggle_side(app: *App, side: frame_layout.Side) void {
        if (app.panel_maxed_effective()) {
            app.panel_maxed = false;
            return;
        }
        app.panel_maxed = false;
        app.panels.toggle(side);
        if (side == .right and app.current() != null) {
            app.diff_pending = false;
            if (app.panels.shown(.right)) app.ask_diff();
        }
        if (side == .left) app.focus = if (app.panels.shown(.left)) .sidebar else .composer;
    }

    /// The frame for `ymui.renderer.run_frame` (its `build`): keys first, then the screens.
    /// A popup takes the keys before the panes: the card and the navigation take them all; the
    /// `/` menu and the `@` list take theirs before the composer.
    pub fn run(app: *App, ctx: *Context) Error!void {
        const pages = app.pages orelse pages: {
            app.pages = try .create(app.gpa);
            break :pages app.pages.?;
        };
        return pages.run(app, ctx);
    }

    /// All of the window. The page tree calls it.
    pub fn draw_window(app: *App, ctx: *Context) Error!void {
        app.settle_overlay_focus(ctx);
        defer app.settle_overlay_focus(ctx);
        const frame_metrics = &ctx.metrics;
        if (frame_metrics.unit == .pixel) {
            if (app.window_themes.editor.save_pending) {
                try app.window_themes.save_custom(app.gpa, app.status.theme());
            }
            if (app.window_themes.reload_pending) try app.window_themes.reload(app.gpa);
            ctx.shadows = app.shadows;
            // A startup flag applies until the user makes a choice in Settings.
            if (ctx.options.reduce_motion and !app.reduce_motion_changed) {
                ctx.reduce_motion = true;
            } else if (app.reduce_motion orelse app.system_reduce_motion) |enabled| {
                ctx.reduce_motion = enabled;
            }
        }
        app.dock_restore();
        const dock_sides = app.dock.sides();
        const start_screen = frame_metrics.unit == .pixel and app.current() == null;
        app.panels.absent.set(.left, dock_sides.left == .none);
        app.panels.absent.set(.right, dock_sides.right == .none or start_screen);
        var sizes = app.panels.sizes_for(frame_metrics);
        app.panels.fit(sizes, frame_metrics.size.width);
        var title_buffer: [WINDOW_TITLE_BYTES_MAX]u8 = undefined;
        try ctx.set_title(app.window_title(&title_buffer));
        if (ctx.copy_failed) |failure| app.toasts.push_copy_failed(failure, ctx.now_ms);
        app.composer.images.full_resolution = app.client_settings.images_full_resolution;
        app.images.full_resolution = app.client_settings.images_full_resolution;
        try app.images.begin_frame(
            app.gpa,
            @intFromPtr(&app.view),
            app.view.link_epoch,
            &app.timeline,
            &app.paths,
        );
        if (app.images.next_wake_ms != 0) ctx.wake_at(app.images.next_wake_ms, @src());
        if (app.images.take_goto()) |row| {
            app.view.goto_row(row);
            ctx.refresh(@src());
        }
        app.track_focus(ctx);
        app.dismiss_view_menu(ctx);
        if (app.diff.terminal_requested) {
            app.diff.terminal_requested = false;
            app.show_terminal(ctx, .new);
        }
        app.take_launcher_request(ctx);
        try app.files.draw_menu(ctx);
        if (frame_metrics.unit == .pixel) try app.sweep_subagents(ctx);
        app.follow_subagent_run(ctx);
        const subagent_view = app.active_subagent_tab() != null;
        {
            var assigned_buf: [plan_popup_file.PLAN_IDS_MAX]i64 = undefined;
            const maybe_facts = app.active_subagent_facts(&assigned_buf);
            const facts_ptr: ?*const plan_popup_file.SubagentFacts = if (maybe_facts) |*f|
                f
            else
                null;
            const font_gen: u64 = @intCast(@max(0, app.ui_font));
            try plan_popup_file.plan_popup_prepare(
                app.gpa,
                &app.plan_popup,
                &app.plan,
                ctx,
                facts_ptr,
                app.settings_window.shown or app.usage_page.shown,
                app.panel_maxed,
                plan_scale(frame_metrics),
                font_gen,
                plan_popup_file.LineHeights.from_context(ctx),
            );
            if (!subagent_view and app.plan_popup.layout.valid) {
                plan_popup_file.plan_popup_layout_destroy(app.gpa, &app.plan_popup.layout);
                app.plan_popup.scrolled = .{};
                app.plan_popup.scroll_offset = 0;
            }
        }
        const had_card = app.card.request().len > 0 and !app.card.answered;
        const composer_typing_allowed = app.focus == .composer and !subagent_view and
            !app.dialog_open();
        if (composer_typing_allowed and !had_card) {
            app.card.note_typing(ctx, true);
        }
        const edit = &app.composer.undo;
        const typing = (edit.kind != .none and ctx.now_ms -| edit.kind_ms <=
            titan.text_edit.Undo.GROUP_MS) or
            app.card.since_typed(ctx.now_ms) < dialogs_file.DIALOG_TYPING_GUARD_MS;
        const card_row: ?u32 = if (!subagent_view and app.current() != null)
            try app.card.sync(app.gpa, ctx, &app.timeline, typing or app.modal_shown)
        else
            null;
        var confirm_guarded = false;
        if (card_row) |row| {
            const view = app.timeline.row(row);
            if (!app.card.ask.active() and view.detail.request.kind == .confirm) {
                if (composer_typing_allowed) {
                    var saw_typing = false;
                    for (ctx.frame_events()) |event| {
                        if (event.handled) continue;
                        switch (event.data) {
                            .paste, .compose => saw_typing = true,
                            .key => |key| {
                                if (!key.mods.super and !key.mods.ctrl and
                                    !key.mods.alt and
                                    (key.code == .codepoint or key.code == .backspace or
                                        key.code == .delete))
                                {
                                    saw_typing = true;
                                }
                            },
                            else => {},
                        }
                    }
                    if (saw_typing) {
                        app.card.typed_ms = ctx.now_ms;
                        app.card.armed = false;
                        ctx.refresh(@src());
                    }
                }
                const since = app.card.since_typed(ctx.now_ms);
                if (since < dialogs_file.DIALOG_TYPING_GUARD_MS) {
                    app.card.armed = false;
                    confirm_guarded = true;
                    ctx.wake_at(app.card.typed_ms + dialogs_file.DIALOG_TYPING_GUARD_MS, @src());
                } else if (!app.card.armed and app.card.typed_ms > 0) {
                    app.card.armed = true;
                    ctx.refresh(@src());
                }
            }
        }
        const now_ask = card_row != null and app.card.ask.active();
        if (!app.ask_open and now_ask) {
            app.ask_restore_composer = app.focus == .composer;
        } else if (app.ask_open and !now_ask) {
            if (app.ask_restore_composer) {
                app.focus = .composer;
                ctx.focus = .none;
            }
            app.ask_restore_composer = false;
        }
        app.ask_open = now_ask;
        const github_settings = app.settings_window.shown and
            app.settings_window.schema_page == .github;
        if (!github_settings) app.pulls.draft.clear();
        if (app.settings_window.shown and !github_settings and card_row != null) {
            if (app.settings_window.popped)
                app.settings_window.shown = false
            else
                app.settings_window.reset();
            app.palette.close();
            ctx.focus = .none;
        }
        app.settle_page_tabs(ctx);
        // A popped page draws in the center: its modal stays closed.
        var tab_modal = false;
        const margin = settings_file.modal_inset(frame_metrics);
        const before_size = settings_file.modal_size(frame_metrics, &app.client_settings);
        var modal_size = before_size;
        const settings_modal = titan.components.Dialog.new().inset(margin)
            .min_size(settings_file.min_modal_size(frame_metrics))
            .resizable(&modal_size).padding(.none)
            .tag("settings_window").close_on_escape(false);
        const settings = try settings_modal.begin(
            ctx,
            @src(),
            if (app.settings_window.popped) &tab_modal else &app.settings_window.shown,
        );
        if (settings.card != null) {
            defer settings_modal.end(ctx);
            app.settings_window.sync_modal_size(
                frame_metrics,
                &app.client_settings,
                before_size,
                modal_size,
                settings.size,
            );
            if (try app.draw_page(ctx, .settings, settings.size)) return;
            if (!app.settings_window.shown) ctx.focus = .none;
        } else if (settings.closed == .outside_press) {
            app.palette.close();
            ctx.focus = .none;
        }
        const usage_modal = titan.components.Dialog.new().inset(margin)
            .max_size(@TypeOf(app.usage_page).modal_max_size(frame_metrics))
            .padding(.none).tag("usage_screen").close_on_escape(false);
        const usage = try usage_modal.begin(
            ctx,
            @src(),
            if (app.usage_page.popped) &tab_modal else &app.usage_page.shown,
        );
        if (usage.card != null) {
            defer usage_modal.end(ctx);
            if (try app.draw_page(ctx, .usage, usage.size)) return;
        }
        const profiler_modal = titan.components.Dialog.new().inset(margin)
            .max_size(profiler_view.ProfilerView.modal_max_size(frame_metrics))
            .padding(.none).tag("profiler_modal").close_on_escape(false);
        const profiler = try profiler_modal.begin(
            ctx,
            @src(),
            if (app.profiler.popped) &tab_modal else &app.profiler.open,
        );
        if (profiler.card != null) {
            defer profiler_modal.end(ctx);
            if (try app.draw_page(ctx, .profiler, profiler.size)) return;
        }
        const workflows_modal = titan.components.Dialog.new().inset(margin)
            .max_size(workflows_page.view.modal_max_size(frame_metrics))
            .padding(.none).tag("workflows_modal").close_on_escape(false);
        const workflows = try workflows_modal.begin(
            ctx,
            @src(),
            if (app.workflows.popped) &tab_modal else &app.workflows.open,
        );
        if (workflows.card != null) {
            defer workflows_modal.end(ctx);
            if (try app.draw_page(ctx, .workflows, workflows.size)) return;
        }
        // The workspace still draws. Only the modal and end-of-frame focus/scroll see input.
        const events = ctx.events.items;
        if (settings.card != null or usage.card != null or profiler.card != null or
            workflows.card != null)
        {
            ctx.events.items.len = 0;
        }
        defer ctx.events.items = events;
        // The grammar card waits while a request's card shows. Its notice takes no key: the
        // prompt keeps them.
        const grammars_shown = card_row == null and app.grammars.visible() and
            !app.grammars.notice();
        var project_entries_buf: [crumb_menu_file.PROJECT_ENTRIES_MAX]crumb_menu_file.ProjectEntry =
            undefined;
        const project_entries = app.project_menu_entries(&project_entries_buf);
        const parent_info = app.lineage_parent();
        var owner_choice: ?crumb_menu_file.Choice = null;
        if (app.crumb_menu.anchor != .none) {
            const modal_waits = app.popup_style == .modal and
                ((!subagent_view and (card_row != null or grammars_shown)) or
                    (app.palette.shown and !app.palette.from_footer));
            if (modal_waits) {
                // This input was sent to the visible menu, not to the incoming modal.
                app.crumb_menu = .{};
                for (ctx.frame_events()) |*event| {
                    if (event.handled) continue;
                    switch (event.data) {
                        .key, .paste, .compose => ctx.handle(event, @src()),
                        else => {},
                    }
                }
            } else {
                owner_choice = app.crumb_menu.input(
                    ctx,
                    app.subagent_count(),
                    app.btw_active(),
                    parent_info,
                    project_entries,
                );
            }
        }
        const field_available = !subagent_view and !app.panel_maxed and card_row == null and
            !grammars_shown and !app.palette.shown and !app.skills.shown;
        const image_menu = app.composer.image_preview.take_input(ctx, field_available);
        if (app.composer.field_menu.take_input(ctx, field_available and !image_menu)) {
            app.focus = .composer;
        }
        // A modal popup that opens in this frame has no box in the last layout, so no occluder
        // keeps the frame's presses from the panes under it. The presses before the first key
        // go first (a press gives a pane the keys); the later ones wait for the keys, because a
        // key can open the palette.
        const events_count: u32 = @intCast(ctx.frame_events().len);
        const keys_at = first_key(ctx);
        const card_opens = (card_row != null or grammars_shown) and
            app.popup_style == .modal and !app.modal_shown;
        if (subagent_view or card_row != null or grammars_shown or app.palette.shown) {
            if (app.status.more.card != .none) app.skills.close();
            app.status.more = .{};
            if (app.palette.shown) app.model_picker_dismiss(ctx);
        } else if (app.status.more.card != .none) {
            app.more_input(ctx);
        } else if (app.skills.shown) {
            app.skills_dismiss(ctx, false);
        }
        if (app.status.usage.take_burn_alert()) |hours| {
            var burn_buffer: [96]u8 = undefined;
            const burn = std.mem.print(&burn_buffer, ProviderUsage.BURN_TEXT, .{hours}) catch
                unreachable;
            app.toasts.push(.info, burn, ctx.now_ms +| ProviderUsage.SPEND_TOAST_MS);
        }
        app.spend.scan(&app.subagents, &app.toasts, ctx.now_ms);
        if (ctx.now_ms > 0) {
            const root = app.project_root();
            if (root.len > 0) {
                if (app.status.poll_disk_free(ctx.now_ms, root)) |free| {
                    app.toasts.observe_disk(free);
                }
            }
        }
        app.status.usage_popover.keys(&app.status.usage, ctx);
        if (!card_opens) app.pointer_focus(ctx, 0, keys_at);
        if (card_row == null and !grammars_shown and !image_menu and !app.palette.shown and
            !app.quick_switcher.shown and !app.files.finder_shown and !app.skills.shown and
            app.diff.launcher == .closed)
        {
            app.terminal_shortcut(ctx);
            if (app.terminals.selected != null and app.panels.shown(.right) and
                !app.composer.image_preview.shown)
            {
                if (app.focus == .diff_view)
                    try app.terminals.input(ctx, app.gpa)
                else
                    app.terminals.take_wheel(ctx);
            }
        }
        app.status.customizer.keys(ctx);
        defer app.status.customizer.close_hidden();
        const blocking_modal = app.page_tabs.active != null or
            app.quit_dialog.open or app.cleanup.open or
            app.end_session.open or app.held_mail.open or app.layout_dialog.open or
            app.profiler.open or app.workflows.open or app.drafts_dialog.open;
        var splitter_buf: [frame_layout.SPLITTER_RECTS_MAX]titan.metrics.Rect = undefined;
        const splitter_skips = if (!app.panel_maxed)
            frame_layout.splitter_rects(
                &app.panels,
                &app.dock,
                &app.dock_placed,
                frame_metrics,
                sizes,
                &splitter_buf,
            )
        else
            splitter_buf[0..0];
        if (blocking_modal or settings.card != null) {
            // Modal dialogs own keyboard and paste events when open.
        } else if (subagent_view) {
            if (app.palette.shown and !app.palette.from_footer) {
                try app.palette_keys(ctx);
            } else {
                if (!app.subagent_view.ctx_menu.open)
                    try app.subagent_view.selection.input_with_skips(
                        ctx,
                        app.subagent_view.selection_sources(&app.subagent_timeline),
                        app.subagent_view.last_list,
                        &app.subagent_view.cursor,
                        &app.subagent_view.cursor_pointed,
                        !app.panel_maxed and !app.skills.shown and app.focus == .timeline,
                        splitter_skips,
                    );
                try app.take_keys(ctx);
                if (app.palette.shown and !app.palette.from_footer) try app.palette_keys(ctx);
            }
        } else if (card_row) |row| {
            if (confirm_guarded) {
                for (ctx.frame_events()) |*event| {
                    if (event.handled or event.data != .key) continue;
                    const key = event.data.key;
                    if (dialogs_file.dialog_pressed(key, .tab) and key.action == .press) {
                        ctx.handle(event, @src());
                        app.card.armed = true;
                        confirm_guarded = false;
                        ctx.refresh(@src());
                    }
                }
            } else {
                const view = app.timeline.row(row);
                if (app.card.take_keys(ctx, view)) |answer| app.respond_card(answer);
            }
        } else if (grammars_shown) {
            if (app.grammars.take_keys(ctx)) |answer| app.grammar_answer(answer);
        } else if (image_menu) {
            // The chip menu takes the frame input when it draws.
        } else if (app.quick_switcher.shown) {
            app.quick_switcher.handle_keys(app, ctx);
        } else if (app.files.finder_shown) {
            // The file finder takes its input when it draws.
        } else if (app.palette.shown) {
            try app.palette_keys(ctx);
        } else {
            // Cmd+F after a press in the Changes panel is its find (src/gui/app_state.odin:370).
            // A queue edit turns both finds off (app_state.odin:355, keys_blocked).
            const blocked = app.shortcuts_blocked();
            if (app.current() == null) {
                for (ctx.frame_events()) |*event| {
                    if (event.handled or event.data != .key) continue;
                    switch (app.start_worktree.handle_key(event.data.key)) {
                        .none => {},
                        .cancel_start => {
                            ctx.handle(event, @src());
                            if (app.intent == .start_chat or app.intent == .start_worktree) {
                                app.intent = .none;
                            }
                            ctx.refresh(@src());
                        },
                        .closed_form => {
                            ctx.handle(event, @src());
                            ctx.refresh(@src());
                        },
                    }
                }
            }
            if (!blocked and app.focus == .diff_view and app.panels.shown(.right) and
                app.terminals.selected == null)
            {
                if (app.files_active() and app.files.open_len > 0 and
                    app.files.preview == .ready)
                {
                    app.files.find.open_keys(ctx);
                    // The bar searches the source text: a rendered preview turns to it.
                    if (app.files.find.focus and !app.files.showing_source(ctx)) {
                        app.files.markdown.mode = .source;
                    }
                } else if (app.diff.surface == .diff) {
                    app.diff.find.open_keys(ctx);
                    if (!app.diff.find.shown and ctx.focus == .none) {
                        for (ctx.frame_events()) |*event| {
                            if (event.handled or event.data != .key) continue;
                            if (app.diff.handle_viewed_key(event.data.key)) {
                                ctx.handle(event, @src());
                                ctx.refresh(@src());
                            }
                        }
                    }
                }
            }
            const finding = app.current() != null and !app.panel_maxed and !app.skills.shown and
                !blocked and try timeline_view.Find.keys(&app.view, ctx, &app.focus);
            if (!app.view.ctx_menu.open) try app.view.selection.input_with_skips(
                ctx,
                app.view.selection_sources(&app.timeline),
                app.view.last_list,
                &app.view.cursor,
                &app.view.cursor_pointed,
                !finding and !app.panel_maxed and !app.skills.shown and app.focus == .timeline,
                splitter_skips,
            );
            if (app.skills.shown) {
                if (app.skills.take_keys(
                    ctx,
                    &app.palette,
                )) |choice| try app.skills_choice(ctx, choice);
                if (!app.skills.shown) app.status.more.close();
                // A press that waited for the list's keys: the More bar or the popup takes it now.
                if (app.status.more.card != .none and !app.palette.shown) app.more_input(ctx);
                if (app.skills.shown and app.status.more.card == .none) {
                    app.skills_dismiss(ctx, true);
                }
            } else if (!finding and app.focus == .composer) {
                if (app.composer.editing == .none) {
                    try app.menu_keys(ctx);
                    try app.mention_keys(ctx);
                }
                if (!app.menu.active and !app.mention.active) app.queue_keys(ctx);
            }
            if (!finding and !app.handle_undo_key(ctx)) try app.take_keys(ctx);
            // The menu opened the navigation: it takes the keys of this frame that came after.
            if (app.palette.shown) try app.palette_keys(ctx);
        }
        app.show_theme(ctx);
        // A key of this frame may have changed the card's mode.
        const notice = app.grammars.notice();
        const popup: Popup = if (settings.card != null or app.page_tabs.active != null)
            .none
        else if (subagent_view)
            if (app.palette.shown and !app.palette.from_footer) .palette else .none
        else if (card_row != null)
            .card
        else if (app.grammars.visible() and !notice)
            .grammars
        else if (app.palette.shown)
            .palette
        else if (app.skills_shown() and
            app.status.more.card == .none and !app.status.more.requested)
            .skills
        else if (app.composer.field_menu.edit.open)
            .none
        else if (app.menu_shown())
            .menu
        else if (app.mention.visible() and app.focus == .composer)
            .mention
        else if (notice)
            .grammars
        else
            .none;
        app.palette.host = app.host_status.state;
        // The popups that float above the composer leave it the keys.
        const footer_menu = popup == .palette and app.palette.from_footer;
        const above = footer_menu or popup == .menu or popup == .mention or popup == .skills or
            (popup == .grammars and notice);
        const modal = app.popup_style == .modal and
            (popup == .card or popup == .grammars or popup == .palette) and !above;
        if (modal and !app.modal_shown) {
            ctx.drop_presses(@src());
        } else {
            app.pointer_focus(ctx, keys_at, events_count);
        }
        app.modal_shown = modal;
        if (app.panel_maxed and !app.panels.shown(.right)) app.panel_maxed = false;
        try app.panels.splitters(ctx, &sizes, !app.panel_maxed and !modal);
        var placed = frame_layout.place(
            &app.dock,
            sizes,
            &app.panels,
            frame_metrics.size,
            app.panel_maxed,
        );
        if (try frame_layout.dock_splitters(
            &app.dock,
            &placed,
            ctx,
            sizes,
            &app.dock_grab_ratio,
            !app.panel_maxed and !modal,
        )) {
            app.ui_state.docks.last = app.dock;
            placed = frame_layout.place(
                &app.dock,
                sizes,
                &app.panels,
                frame_metrics.size,
                app.panel_maxed,
            );
            ctx.refresh(@src());
        }
        app.dock_placed = placed;
        app.settle_covered_chat(ctx);
        const chat = placed.item_rect(&app.dock, .chat, diff_view.Sizes.of(frame_metrics).strip);
        const cards_height = chat.height;
        const pixels = frame_metrics.unit == .pixel;
        const inline_header = pixels and placed.cards.center > 0;
        const show_center_tabs = app.current() != null and
            (app.subagent_tab_count() > 0 or app.btw_tab());
        const cell_tab = !pixels and cards_height > 1;
        const tab_height: f32 = if (pixels)
            (if (inline_header) sizes.title else 0) +
                (if (show_center_tabs) diff_view.Sizes.of(frame_metrics).strip else 0)
        else
            @floatFromInt(@intFromBool(cell_tab));
        const bottom: f32 = if (pixels) @floatFromInt(frame_metrics.space(.lg)) else 0;
        const pane_height = @max(0, cards_height - tab_height);
        // The host strip sits above the composer: the timeline gives up its height.
        const strips = app.host_status.height(ctx) + app.exited_strip_height(ctx) +
            app.late_prompt_height(ctx) + app.page_tabs.height(ctx);
        const available = @max(0, pane_height - bottom - strips);
        const lines_total = frame_metrics.lines_in(available);
        const status_lines: u16 = @min(1, lines_total);
        // In the window the notice is one line above the status row.
        const notice_row = pixels and status_lines > 0 and app.composer.notice_len > 0;
        const status_height = @as(f32, @floatFromInt(status_lines + @intFromBool(notice_row))) *
            frame_metrics.line;
        const column = app.column_width();
        const width = composer_file.Composer.card_width(frame_metrics, chat.width, column);
        const prompt = app.composer.extent(ctx, pane_height, width);
        const prompt_height = @min(prompt.height, available - status_height);
        const flow_lines: u16 = switch (app.popup_style) {
            .modal => 0,
            .flow => app.popup_lines(popup, card_row),
        };
        try frame_layout.frame_begin(ctx, @src());
        if (!inline_header) {
            try app.draw_title_strip(ctx, sizes, project_entries, &owner_choice);
        }
        const timeline_height = @max(0, available - prompt_height - status_height);
        var ink_adjust: f32 = 0;
        if (pixels and status_lines > 0 and chat.width > 0) {
            const flow_height = @as(f32, @floatFromInt(flow_lines)) * frame_metrics.line;
            const row_height = frame_metrics.line;
            // The chat card ends above the frame's bottom when a split puts a card below it.
            const chat_inset = placed.bottom - (chat.y + chat.height);
            const row_y = frame_metrics.size.height - sizes.gap - chat_inset - bottom -
                prompt_height - row_height - flow_height;
            // The row stays against the prompt (or the card below it). Only its upper gap
            // changes. Without fonts use the entire slot: the adjustment is zero.
            if (ctx.cap_ink(.small, .{
                .x = 0,
                .y = row_y,
                .width = width,
                .height = row_height,
            })) |ink| ink_adjust = ink.top - (row_height - ink.bottom);
        }
        try frame_layout.cards_begin(ctx, @src());
        try app.draw_dock(ctx, &placed, .{ .sizes = sizes, .center = .{
            .width = chat.width,
            .cell_tab = cell_tab,
            .timeline_lines = frame_metrics.lines_in(available - prompt_height - status_height),
            .timeline_height = @max(0, timeline_height + ink_adjust),
            .prompt_height = prompt_height,
            .visible_lines = prompt.visible_lines,
            .status_lines = status_lines,
            .notice = notice_row,
            .flow_lines = flow_lines,
            .popup = popup,
            .above = above,
            .card_row = card_row,
            .body_height = pane_height,
            .inline_header = inline_header,
            .header_sizes = sizes,
            .project_entries = project_entries,
            .owner_choice = &owner_choice,
        } });
        try app.dock_drop(ctx, .main);
        frame_layout.cards_end(ctx);
        app.take_launcher_request(ctx);
        if (app.pending_dock_command != .none) {
            const cmd = app.pending_dock_command;
            app.pending_dock_command = .none;
            app.dock_command(cmd);
            ctx.refresh(@src());
        }
        // Typing changed the composer's lines after its height was chosen: this frame has the
        // old height. reference: src/gui/app_center.odin:343-348
        if (app.composer.extent(ctx, pane_height, width).height != prompt.height) {
            ctx.redo_frame(@src());
        }
        try app.files.draw_finder(ctx);
        if (app.files.take_opened()) {
            app.show_file();
            ctx.refresh(@src());
        }
        try app.draw_quick_switcher(ctx);
        app.update_session_search(ctx);
        const toast_action = try toasts_file.draw(&app.toasts, ctx);
        app.apply_toast_action(ctx, toast_action);
        const end_id = app.end_session.session_bytes[0..app.end_session.session_len];
        const end_name = if (app.find_session(end_id)) |index| app.session_title(index) else end_id;
        try app.end_session.draw(ctx, end_name);
        if (app.end_session.take()) |taken| {
            app.end_taken = taken;
            app.ask(.end_session);
        }
        try app.draw_held_mail(ctx);
        try app.draw_drafts_dialog(ctx);
        try app.layout_dialog.draw(ctx, &app.ui_state.docks);
        if (app.layout_dialog.take_saved()) |name| {
            app.dock_save_named(name);
            app.toasts.push(.info, "Saved layout", ctx.now_ms +| toasts_file.ERROR_MS);
            ctx.refresh(@src());
        }
        var quit_live_buf: [QuitDialog.LIVE_MAX]QuitDialog.SubagentSnap = undefined;
        const quit_live_list = app.collect_quit_subagents(&quit_live_buf);
        try app.quit_dialog.draw(ctx, quit_live_list, &app.quit_subagents);
        if (app.quit_dialog.take_outcome()) |outcome| {
            if (outcome.remember_setting != null) app.quit_subagents_changed = true;
            if (outcome.pause_subagents) {
                app.quit_dialog.begin_stop(if (quit_live_list.len > 0) 1 else 0, ctx.now_ms);
                app.ask(.quit_pause_subagents);
            }
        }
        try app.cleanup.draw(ctx);
        if (app.cleanup.take_request()) |req| {
            app.cleanup_pending = req;
            app.ask(.cleanup_request);
        }
        const cleanup_done = app.cleanup.tick();
        if (cleanup_done.finished) {
            if (cleanup_done.failed) {
                app.toasts.push_error(cleanup_done.toast_text(), ctx.now_ms);
            } else {
                const until = ctx.now_ms +| toasts_file.ERROR_MS;
                app.toasts.push(.info, cleanup_done.toast_text(), until);
            }
            if (cleanup_done.ended_count > 0) {
                for (0..cleanup_done.ended_count) |i| {
                    const ended_id = cleanup_done.ended_at(@intCast(i));
                    app.subagents.remove_need_you(ended_id);
                    app.side.background.remove_need_you(ended_id);
                }
            }
            if (app.current() != null and cleanup_done.ended_count > 0) {
                const list = &app.views.items[0].dismissed;
                if (list.reserve(app.gpa, cleanup_done.ended_count)) {
                    for (0..cleanup_done.ended_count) |i| {
                        list.hide(cleanup_done.ended_at(@intCast(i)), .done);
                    }
                } else |err| {
                    std.log.warn("Could not reserve dismissed subagents: {t}", .{err});
                }
            }
            ctx.refresh(@src());
        }
        app.tick_notifications(ctx);
        if (app.rebuild.tick(&app.composer, ctx.now_ms)) |wake_ms| ctx.wake_at(wake_ms, @src());
        try sidebar.sidebar_post(app, ctx);
        if (app.debug_overlay) try frame_layout.draw_debug(ctx, &app.debug_stats);
        if (app.focus == .timeline and ctx.tabs.visible and !app.dialog_open()) {
            try frame_layout.draw_focus_ring(ctx, app.pane_ids.get(.timeline));
        }
        frame_layout.frame_end(ctx);
        // A sidebar that covers the chat goes when the user opens a session from it.
        if (app.intent == .open and chat.width <= 0) app.panels.forced.set(.left, false);
        for (std.enums.values(Pane)) |pane| {
            app.pane_ids.set(pane, ctx.find_tag(@tagName(pane)) orelse .none);
        }
        if (subagent_view and app.subagent_view.last_outer != .none) {
            app.pane_ids.set(.timeline, app.subagent_view.last_outer);
        } else if (app.view.last_outer != .none) {
            app.pane_ids.set(.timeline, app.view.last_outer);
        }
        app.collect_chrome_stops(ctx);

        if (chat.width <= 0 or status_lines == 0 or app.active_subagent_tab() != null) {
            app.status.usage_popover.dismiss(&app.status.usage);
            if (app.status.more.card != .none) app.skills.close();
            app.status.more = .{};
        }
        if (app.diff.launcher != .closed) {
            app.launcher_button = switch (app.diff.launcher) {
                .center => ctx.find_tag("center_plus") orelse .none,
                .right => if (app.diff.launcher_button_id != .none)
                    app.diff.launcher_button_id
                else
                    ctx.find_tag("surf_plus") orelse .none,
                .subagent => app.diff.subagent_menu_owner,
                .session => app.launcher_button,
                .closed => unreachable,
            };
            app.launcher_menu = ctx.find_tag("view_menu") orelse .none;
            if (app.launcher_menu == .none) app.diff.launcher = .closed;
        }
        if (owner_choice) |choice| {
            app.select_owner(choice);
            return;
        }
        if (subagent_view or app.active_subagent_tab() != null) return;
        if (app.page_tabs.active != null) return;
        switch (popup) {
            .card => app.card.swallow_keys(ctx),
            .grammars => if (notice) app.late_keys(ctx) else app.grammars.swallow_keys(ctx),
            .palette => {},
            .none, .menu, .mention, .skills => app.late_keys(ctx),
        }
    }

    /// The skills menu stays open when requested, including with zero skills installed.
    fn skills_shown(app: *App) bool {
        return app.skills.shown;
    }

    /// The "Skills (N)" button of a client that has no skill rows in its `/` menu, while the
    /// open session has a skill. It asks for the session's lists once, for N.
    fn skills_button(app: *App) ?status_file.SkillsButton {
        if (app.palette.skill_rows) return null;
        if (!app.palette.loaded) {
            if (app.current() != null) app.ask(.palette_load);
            return null;
        }
        const loaded = skills_menu_file.skill_count(&app.palette, true);
        if (loaded + skills_menu_file.skill_count(&app.palette, false) == 0) return null;
        const more = &app.status.more;
        return .{
            .loaded = loaded,
            .open = app.skills.shown and more.card == .none and !more.requested,
        };
    }

    /// The open More bar takes its keys and the presses outside it.
    fn more_input(app: *App, ctx: *Context) void {
        const has_skills = app.skills_button() != null;
        switch (app.status.more.take_input(ctx, has_skills, app.skills.shown)) {
            .skills => {
                ctx.focus = .none;
                app.toggle_skills(ctx);
            },
            .closed => {
                app.skills.close();
                // As the model and Auto menus: the closed menu gives the keys to the prompt.
                if (app.status.more.focused(ctx)) ctx.focus = .none;
            },
            .subscription => app.open_subscription_settings(ctx),
            .profiler => app.open_profiler(ctx),
            .none => {},
            .opened, .compact, .compress, .held_continue, .held_open => unreachable,
        }
    }

    fn open_subscription_settings(app: *App, ctx: *Context) void {
        app.status.more.close();
        app.skills.close();
        app.show_settings_window(ctx, .providers);
        if (app.settings_window.shown) app.palette.providers.open_native_subscription();
    }

    pub const NavEntry = struct {
        bytes: [SESSION_ID_BYTES_MAX]u8 = undefined,
        len: u32 = 0,

        pub fn slice(self: *const NavEntry) []const u8 {
            return self.bytes[0..self.len];
        }
    };

    pub const NavHistory = struct {
        pub const MAX = 16;
        entries: [MAX]NavEntry = @splat(.{}),
        len: u8 = 0,
        cursor: u8 = 0,
        navigating: bool = false,

        pub fn record(self: *NavHistory, id: []const u8) void {
            if (self.navigating or id.len > SESSION_ID_BYTES_MAX) return;
            if (self.len > 0 and std.mem.eql(u8, self.entries[self.cursor].slice(), id)) return;
            if (self.len == 0) {
                self.set_at(0, id);
                self.len = 1;
                self.cursor = 0;
                return;
            }
            const next = self.cursor + 1;
            if (next < MAX) {
                self.set_at(next, id);
                self.cursor = next;
                self.len = next + 1;
            } else {
                for (0..MAX - 1) |i| self.entries[i] = self.entries[i + 1];
                self.set_at(MAX - 1, id);
                self.cursor = MAX - 1;
                self.len = MAX;
            }
        }

        fn set_at(self: *NavHistory, idx: u8, id: []const u8) void {
            @memcpy(self.entries[idx].bytes[0..id.len], id);
            self.entries[idx].len = @intCast(id.len);
        }

        pub fn can_back(self: *const NavHistory) bool {
            return self.len > 1 and self.cursor > 0;
        }

        pub fn can_forward(self: *const NavHistory) bool {
            return self.len > 1 and self.cursor + 1 < self.len;
        }
    };

    pub fn nav_step(app: *App, ctx: *Context, dir: enum { back, forward }) void {
        const target: []const u8 = switch (dir) {
            .back => if (app.nav_history.can_back()) blk: {
                app.nav_history.cursor -= 1;
                break :blk app.nav_history.entries[app.nav_history.cursor].slice();
            } else return,
            .forward => if (app.nav_history.can_forward()) blk: {
                app.nav_history.cursor += 1;
                break :blk app.nav_history.entries[app.nav_history.cursor].slice();
            } else return,
        };
        app.nav_history.navigating = true;
        defer app.nav_history.navigating = false;
        if (target.len == 0) {
            app.leave_session() catch |err| {
                std.log.warn("nav_step: leave_session failed: {t}", .{err});
            };
        } else if (app.find_session(target)) |idx| {
            app.ask(.{ .open = idx });
        }
        ctx.refresh(@src());
    }
    pub fn open_profiler(app: *App, ctx: *Context) void {
        app.status.more.close();
        app.skills.close();
        app.profiler.open_modal(app.current() orelse "");
        if (app.profiler.popped) app.select_page_tab(ctx, .profiler);
        ctx.refresh(@src());
    }

    pub fn open_workflows(app: *App, ctx: *Context) void {
        app.status.more.close();
        app.skills.close();
        app.workflows.show();
        if (app.workflows.popped) app.select_page_tab(ctx, .workflows);
        ctx.focus = .none;
        ctx.refresh(@src());
    }

    /// A press outside the skills popup closes it, and nothing under it takes the press. A
    /// press on "Skills (N)" also closes it, so the button does not open it again. A press
    /// after a key waits until the list took its keys (`keys_taken`): a key can open a modal
    /// that takes the press.
    fn skills_dismiss(app: *App, ctx: *Context, keys_taken: bool) void {
        const id = if (ctx.metrics.unit == .pixel and app.popup_style == .modal)
            app.skills.card
        else
            app.skills_card;
        const card = ctx.box_of(id) orelse return;
        const sub = ctx.box_of(app.skills.sub_card);
        for (ctx.frame_events()) |event| {
            if (event.handled) continue;
            const mouse = switch (event.data) {
                .mouse => |mouse| mouse,
                .key => if (keys_taken) continue else return,
                else => continue,
            };
            if (mouse.action != .press or card.contains(mouse.position)) continue;
            if (sub) |box| if (box.contains(mouse.position)) continue;
            if (ctx.box_of(app.skills.detail_card)) |box| {
                if (box.contains(mouse.position)) continue;
            }
            ctx.drop_presses(@src());
            app.skills.close();
            ctx.refresh(@src());
            return;
        }
    }

    /// A press outside the model picker's card closes it, and nothing under it takes the
    /// press. A press on the model chip also closes it, so the chip does not open it again.
    fn model_picker_dismiss(app: *App, ctx: *Context) void {
        if (ctx.metrics.unit != .pixel or app.popup_style != .modal) return;
        if (!app.palette.shown or (app.palette.level != .models and app.palette.level != .access)) return;
        const card = ctx.box_of(app.palette.model_card) orelse return;
        for (ctx.frame_events()) |event| {
            if (event.handled) continue;
            const mouse = switch (event.data) {
                .mouse => |mouse| mouse,
                else => continue,
            };
            if (mouse.action != .press or card.contains(mouse.position)) continue;
            ctx.drop_presses(@src());
            app.palette.close();
            ctx.refresh(@src());
            return;
        }
    }

    /// A click on the "Skills (N)" button opens or closes its menu.
    fn toggle_skills(app: *App, ctx: *Context) void {
        ctx.refresh(@src());
        if (app.skills.shown) {
            app.skills.close();
        } else {
            app.skills.open();
            app.focus = .composer;
            // A skill that the agent loaded since the last read counts too.
            app.skills_refresh_due = app.current() != null;
        }
    }

    /// A skill row puts `/skill:NAME ` at the start of the prompt as one undo step; "Manage
    /// skills…" opens the settings navigation. "Remove" asks the server and keeps the popup.
    fn skills_choice(
        app: *App,
        ctx: *Context,
        choice: skills_menu_file.Choice,
    ) Allocator.Error!void {
        ctx.refresh(@src());
        if (choice == .remove) return app.ask(.{ .remove_skill = choice.remove });
        // Without `skills/set` Inject inserts the skill (src/gui/app_queue.odin:882).
        if (choice == .inject and app.skills.removable) {
            return app.ask(.{ .inject_skill = choice.inject });
        }
        app.skills.close();
        app.status.more.close();
        switch (choice) {
            .insert, .inject => |index| {
                const label = app.palette.text(app.palette.entries.items[index].name);
                var edit: mention_file.Edit = .{ .count = 1 };
                const replace = &edit.parts[0];
                replace.* = .{ .start = 0, .end = 0 };
                const parts = [_][]const u8{ "/", label, " " };
                for (parts) |part| {
                    @memcpy(replace.bytes[replace.len..][0..part.len], part);
                    replace.len += @intCast(part.len);
                }
                edit.caret = app.composer.caret + replace.len;
                try app.composer.apply(app.gpa, edit, ctx.now_ms);
                app.focus = .composer;
            },
            .manage => if (app.install_skills.available and ctx.metrics.unit == .pixel) {
                app.show_settings_window(ctx, .skills);
            } else app.palette.open_settings(),
            .remove => unreachable,
        }
    }

    const Center = struct {
        width: f32,
        cell_tab: bool,
        timeline_lines: u16,
        timeline_height: f32,
        prompt_height: f32,
        visible_lines: u16,
        status_lines: u16,
        /// The window draws the composer's notice line above the status row.
        notice: bool,
        flow_lines: u16,
        popup: Popup,
        above: bool,
        card_row: ?u32,
        /// The height under the tab strip: a subagent's view fills it, with no composer.
        body_height: f32,
        inline_header: bool = false,
        header_sizes: ?frame_layout.Sizes = null,
        project_entries: []const crumb_menu_file.ProjectEntry = &.{},
        owner_choice: ?*?crumb_menu_file.Choice = null,
    };

    fn draw_title_strip(
        app: *App,
        ctx: *Context,
        sizes: frame_layout.Sizes,
        project_entries: []const crumb_menu_file.ProjectEntry,
        owner_choice: *?crumb_menu_file.Choice,
    ) Error!void {
        switch (try title_strip.draw(
            ctx,
            sizes,
            app.crumbs(project_entries),
            &app.panels,
            app,
            &app.crumb_menu,
            &app.title_drag,
        )) {
            .none => {},
            .toggle => |side| {
                app.toggle_side(side);
                ctx.refresh(@src());
            },
            .select => |choice| owner_choice.* = choice,
            .session_menu => |btn_id| {
                if (app.diff.launcher == .session and app.launcher_button == btn_id) {
                    app.diff.launcher = .closed;
                    app.header_session_menu_id = .none;
                } else {
                    app.diff.launcher = .session;
                    app.launcher_button = btn_id;
                    app.header_session_menu_id = btn_id;
                }
                ctx.refresh(@src());
            },
            .nav_back => app.nav_step(ctx, .back),
            .nav_forward => app.nav_step(ctx, .forward),
            .open_find => {
                if (app.current() != null) {
                    try timeline_view.Find.toggle(&app.view, ctx, &app.focus);
                    ctx.refresh(@src());
                }
            },
            .open_workflows => app.open_workflows(ctx),
            .toggle_btw => {
                if (app.current()) |cur| {
                    if (app.btw.is_side(cur)) {
                        app.ask(.btw_leave);
                    } else {
                        app.ask(.{ .btw = .side });
                    }
                    app.focus = .composer;
                    ctx.refresh(@src());
                }
            },
            .open_launcher => |btn_id| {
                if (app.diff.launcher == .center and app.launcher_button == btn_id) {
                    app.diff.launcher = .closed;
                    app.launcher_button = .none;
                } else {
                    app.diff.launcher = .center;
                    app.launcher_button = btn_id;
                }
                ctx.refresh(@src());
            },
        }
        if (ctx.metrics.unit == .pixel and app.diff.launcher == .center and
            app.subagent_tab_count() == 0 and !app.btw_tab())
        {
            const anchor = ctx.find_tag("center_plus") orelse app.launcher_button;
            if (anchor != .none) {
                if (try diff_view.draw_launcher_menu(
                    &app.diff,
                    ctx,
                    .of(&ctx.metrics),
                    .center,
                    null,
                    anchor,
                    app,
                    &app.terminals,
                )) {
                    if (!app.panels.shown(.right)) app.toggle_side(.right);
                }
            }
        }
        if (app.diff.launcher == .session and app.header_session_menu_id != .none and
            app.launcher_button == app.header_session_menu_id)
        {
            if (app.listed_session()) |cur_id| {
                if (app.find_session(cur_id)) |cur_idx| {
                    const origin: ?titan.metrics.Point = if (ctx.box_of(
                        app.header_session_menu_id,
                    )) |b| .{ .x = b.x, .y = b.y + b.height + 2 } else null;
                    try sidebar.draw_session_menu_card(app, ctx, cur_idx, origin);
                }
            }
        }
    }

    /// A subagent's view: its bar and its own timeline, read only. A subagent not read yet, or one
    /// with no rows, names why (src/gui/app_layout.odin:960-963).
    fn draw_subagent(app: *App, ctx: *Context, tab: u32, center: Center) Error!void {
        // Back closes an unpinned tab: the rest of this frame must not read its index.
        const active = app.subagents.active;
        if (!app.subagent_bar_bottom) try app.draw_subagent_bar(ctx, tab, center.width);
        if (app.subagents.active != active) return;
        // In the window the status row takes the composer's place: the timeline fills the rest
        // (src/gui/app_center.odin:124-126).
        const pixels = ctx.metrics.unit == .pixel;
        const row_width = app.status_width(ctx, center.width);
        const band: subagent_activity.StatusBand = if (pixels)
            subagent_activity.subagent_status_band(ctx, row_width)
        else
            .{};
        const subagent_idx = app.subagents.index_at(tab);
        const show_opening = workflow_opening.is_workflow(&app.subagents.meta[subagent_idx]);
        if (!show_opening) {
            app.workflow_opening.height = null;
            app.workflow_opening.content_height = null;
        } else if (pixels) {
            const bar_height = app.subagent_bar_height orelse 0;
            const avail_h = @max(@as(f32, 0), center.body_height - bar_height - band.height());
            const shown = app.subagent_shown(tab);
            const has_transcript = shown and app.subagent_timeline.row_count() > 0;
            const short_viewport = center.body_height < 350;
            const reserve: f32 = if (has_transcript or short_viewport)
                @min(@as(f32, 120), avail_h * 0.45)
            else
                0;
            const live_h: f32 = if (has_transcript or short_viewport)
                @min(center.body_height * 0.55, @max(@as(f32, 0), avail_h - reserve))
            else
                avail_h;
            var wf_title_buf: [subagent_activity.DISPLAY_TITLE_BUF_MAX]u8 = undefined;
            const wf_title = app.subagent_tab_display_title(tab, &wf_title_buf);
            const live_action = try workflows_page.live_run_view.draw(ctx, .{
                .tabs = &app.subagents,
                .workflow_index = subagent_idx,
                .workflow_title = wf_title,
                .timeline = if (shown) &app.subagent_timeline else null,
                .wall_ms = app.wall_ms,
                .width = center.width,
                .height = live_h,
                .state = &app.live_workflow_run,
                .opening_state = &app.workflow_opening,
            });
            switch (live_action) {
                .none => {},
                .open_member => |member_idx| {
                    app.open_subagent(member_idx);
                    ctx.refresh(@src());
                    return;
                },
                .edit_in_builder => {
                    const wf_name = app.subagents.meta[subagent_idx].workflow_name.get();
                    app.open_workflows(ctx);
                    if (wf_name.len > 0) {
                        app.workflows.request_open_by_name(wf_name);
                    }
                    return;
                },
                .control => |ctrl_action| {
                    const run_id = app.subagents.session_id(subagent_idx);
                    app.workflows.selected_run = .of(run_id);
                    app.workflows.request_control(ctrl_action);
                    ctx.refresh(@src());
                },
            }
        } else {
            const cell_cap: u16 = if (center.timeline_lines == 0)
                0
            else if (center.timeline_lines <= 3)
                @max(@as(u16, 1), center.timeline_lines - 1)
            else
                @min(center.timeline_lines - 2, @max(@as(u16, 4), center.timeline_lines / 2));
            const max_opening_h: f32 = @floatFromInt(cell_cap);
            var wf_title_buf: [subagent_activity.DISPLAY_TITLE_BUF_MAX]u8 = undefined;
            const wf_title = app.subagent_tab_display_title(tab, &wf_title_buf);
            const shown = app.subagent_shown(tab);
            const opening_action = try workflow_opening.draw(ctx, .{
                .tabs = &app.subagents,
                .workflow_index = subagent_idx,
                .workflow_title = wf_title,
                .timeline = if (shown) &app.subagent_timeline else null,
                .wall_ms = app.wall_ms,
                .width = center.width,
                .max_height = max_opening_h,
                .state = &app.workflow_opening,
            });
            switch (opening_action) {
                .none => {},
                .open_member => |member_idx| {
                    app.open_subagent(member_idx);
                    ctx.refresh(@src());
                    return;
                },
            }
        }
        var timeline_lines = center.timeline_lines;
        var timeline_height = center.timeline_height;
        const opening_height: f32 = if (show_opening) (app.workflow_opening.height orelse 0) else 0;
        if (pixels) {
            const bar_height = app.subagent_bar_height orelse 0;
            timeline_height = @max(
                0,
                center.body_height - bar_height - opening_height - band.height(),
            );
            timeline_lines = ctx.metrics.lines_in(timeline_height);
        } else if (show_opening and opening_height > 0) {
            timeline_lines = timeline_lines -| ctx.metrics.lines_in(opening_height);
        }
        if (timeline_lines > 0) {
            var buffer: [subagent_tabs.EMPTY_TEXT_BYTES_MAX]u8 = undefined;
            const shown = app.subagent_shown(tab);
            const ready = shown and app.subagent_load.state == .ready;
            var none: Timeline = .init(app.gpa);
            defer none.deinit();
            try timeline_view.draw(
                &app.subagent_view,
                app.gpa,
                if (shown) &app.subagent_timeline else &none,
                ctx,
                .{
                    .lines = timeline_lines,
                    .height = if (pixels) timeline_height else null,
                    .focused = false,
                    .open = true,
                    .spacing = app.spacing,
                    .width = center.width,
                    .column_width = app.column_width(),
                    .root = app.project_root(),
                    .now_unix_ms = app.wall_ms,
                    .tz_offset_s = app.tz_offset_s,
                    .empty = if (ready or (pixels and show_opening)) "" else app.subagent_empty_text(&buffer),
                    .images = &app.images,
                    .images_folded = app.client_settings.images_folded,
                    .subagent_view = true,
                    .scroll_id = app.subagent_tab_id(tab),
                    .live = subagent_live(app.subagents.states[app.subagents.index_at(tab)]),
                },
            );
            if (ready and app.subagent_view.older_wanted) {
                if (app.intent == .none) {
                    app.subagent_view.older_wanted = false;
                    app.intent = .{ .older_items = .subagent };
                } else ctx.wake_at(ctx.now_ms +| 100, @src());
            }
            app.report_lost_place(&app.subagent_view, ctx.now_ms);
        }
        if (pixels or app.subagent_bar_bottom) {
            var tree = elements.open(ctx);
            defer tree.close();
            try tree.lower(ctx, div().at(@src()).h(.grow));
            if (pixels) try tree.lower(ctx, div().at(@src()).h(.{ .fixed = band.above }));
        }
        if (pixels) {
            const status_row = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
                .w(.grow).justify_center());
            const snapshot = app.subagents.snapshot(app.subagents.index_at(tab));
            try subagent_activity.draw_subagent_status_row(ctx, snapshot, row_width);
            status_row.end(ctx);
            var tree = elements.open(ctx);
            defer tree.close();
            try tree.lower(ctx, div().at(@src()).h(.{ .fixed = band.below }));
        }
        if (app.subagent_bar_bottom) try app.draw_subagent_bar(ctx, tab, center.width);
        if (app.subagents.active != active) return;
        try app.draw_subagent_plan_popup(ctx, tab);
    }

    /// A subagent run read from its run folder has no runner on the host, so no event of it comes
    /// on its own: while the tab shows it and it runs, the frame asks for the events after the
    /// last one every `SUBAGENT_POLL_MS`, and once more after its end for its last events.
    fn follow_subagent_run(app: *App, ctx: *Context) void {
        const tab = app.active_subagent_tab() orelse return;
        if (!app.subagent_shown(tab)) return;
        const load = &app.subagent_load;
        if (load.state != .ready or !load.polled or load.end_read) return;
        if (load.poll_ms == 0) load.poll_ms = ctx.now_ms +| SUBAGENT_POLL_MS;
        if (ctx.now_ms < load.poll_ms) return ctx.wake_at(load.poll_ms, @src());
        // Another request goes first; the ask comes on a later frame.
        if (app.intent != .none) return ctx.wake_at(ctx.now_ms +| 100, @src());
        app.intent = .subagent_poll;
        load.poll_ms = ctx.now_ms +| SUBAGENT_POLL_MS;
        load.end_read = !subagent_live(app.subagents.states[app.subagents.index_at(tab)]);
        if (!load.end_read) ctx.wake_at(load.poll_ms, @src());
    }

    /// The subagent has not ended: its run goes on. A failed row ends it as far as the tab
    /// knows (`State.known_end` cannot say whether the scheduler recorded its end).
    fn subagent_live(state: subagent_tabs.State) bool {
        return switch (state) {
            .queued, .running, .sleeping => true,
            .done, .failed, .cancelled, .died => false,
        };
    }

    fn draw_subagent_plan_popup(app: *App, ctx: *Context, tab: u32) Error!void {
        const idx = app.subagents.index_at(tab);
        var assigned_buf: [plan_popup_file.PLAN_IDS_MAX]i64 = undefined;
        const facts = app.active_subagent_facts(&assigned_buf) orelse return;
        const keep: titan.metrics.Rect = if (ctx.find_tag("subagent_planner")) |id|
            ctx.box_of(id) orelse .{}
        else
            .{};
        const tl: titan.metrics.Rect = if (ctx.find_tag("center_card")) |id|
            ctx.box_of(id) orelse .{
                .width = ctx.metrics.size.width,
                .height = ctx.metrics.size.height,
            }
        else
            .{ .width = ctx.metrics.size.width, .height = ctx.metrics.size.height };
        const font_gen: u64 = @intCast(@max(0, app.ui_font));
        if (plan_popup_file.plan_anchor_publish(
            &app.plan_popup,
            &facts,
            keep,
            tl,
            plan_scale(&ctx.metrics),
            font_gen,
        )) ctx.redo_frame(@src());
        const outcome = try plan_popup_file.subagent_plan_popup(
            app.gpa,
            &app.plan_popup,
            ctx,
            keep,
            &facts,
            true,
        );
        if (outcome.closed) {
            app.subagents.plan_popups[idx] = false;
            ctx.refresh(@src());
        }
        if (outcome.new_pick) |pick| {
            app.subagents.plan_picks[idx] = pick;
            ctx.refresh(@src());
        }
        if (outcome.invalidate_plans) {
            try app.plan.request_read(app.gpa, app.project_root(), true);
            app.ask(.read_plan);
        }
        if (outcome.redo_frame) ctx.redo_frame(@src());
    }

    fn draw_subagent_bar(app: *App, ctx: *Context, tab: u32, width: f32) Error!void {
        const bar_id = try ctx.make_id(@src(), .none);
        const outer_pad = ctx.metrics.gap(.toolbar_pad);
        const frame_pad = 2 * ctx.metrics.gap(.xs);
        const card_w = if (ctx.find_tag("center_card")) |cid|
            if (ctx.box_of(cid)) |c| c.width else 0
        else
            0;
        const bar_w = if (card_w > 0 and card_w <= width and width - card_w <= frame_pad + 1)
            card_w
        else
            width;
        var tree = elements.open(ctx);
        defer tree.close();
        var column = try tree.begin(ctx, div().with_id(bar_id).tag("subagent_bar").flex_col()
            .w(.grow).max_w(bar_w).p(.toolbar_pad));
        defer column.end(ctx);
        // The timeline above or below takes the bar's height of the last layout.
        // A bar new in this frame has a zero box: the null height lays the frame out again.
        if (ctx.box_of(bar_id)) |bar| {
            const last = app.subagent_bar_height orelse std.math.inf(f32);
            if (@abs(bar.height - last) > 0.01) {
                app.subagent_bar_height = bar.height;
                ctx.redo_frame(@src());
            }
        }
        const subagent_idx = app.subagents.index_at(tab);
        const snap = app.subagents.snapshot(subagent_idx);
        const meta = &app.subagents.meta[subagent_idx];
        var now_buffers: subagent_activity.NowBuffers = .{};
        const now = subagent_activity.subagent_now(meta.now_facts(snap, app.wall_ms), &now_buffers);
        {
            var bar = try column.begin(ctx, div().at(@src()).w(.grow).items_center().bg(.raised)
                .p(.sm).rounded(.card));
            defer bar.end(ctx);

            const back = "Back to main";
            const answer_label = "Answer in session";
            const has_dialog = card_file.open_request(&app.timeline) != null;
            if (has_dialog) app.card.blur(ctx);
            var derived_title_buf: [subagent_activity.DISPLAY_TITLE_BUF_MAX]u8 = undefined;
            const title = app.subagent_tab_display_title(tab, &derived_title_buf);
            const pixel = ctx.metrics.unit == .pixel;
            const inset = ctx.metrics.gap(.sm);
            const wide_pad = if (pixel) ctx.metrics.gap(.lg) else ctx.metrics.gap(.xs);
            const back_w = ctx.text_size(.ui, back).width + 2 * wide_pad;
            const ans_border: f32 = @floatFromInt(ctx.metrics.border(
                ctx.options.theme.style_of(.tinted).border,
            ));
            const ans_pad = if (pixel) inset + ans_border else ctx.metrics.gap(.xs);
            const ans_w = if (has_dialog)
                ctx.text_size(.ui, answer_label).width + 2 * ans_pad + inset
            else
                0;
            // reference: src/gui/app_dialogs.odin:251-253 (subagent bar button reads "planner")
            const planner_label = "planner";
            const planner_w = ctx.text_size(.ui, planner_label).width + 2 * wide_pad;
            const actions_w = back_w + ans_w;
            const inner_w = @max(0, bar_w - 2 * outer_pad - 2 * inset);
            const title_w = ctx.text_size(.ui, title).width;
            const balanced = @max(planner_w, actions_w);
            const max_left = @max(planner_w, inner_w - actions_w - title_w - 2 * inset);
            const left_w = @min(balanced, max_left);
            const title_slot_w = @max(0, inner_w - left_w - actions_w);
            const title_room = @max(0, title_slot_w - 2 * inset);
            {
                const planner_row = try bar.begin(ctx, div().at(@src()).w(.fit).min_w(left_w)
                    .justify_start().items_center());
                defer planner_row.end(ctx);
                var assigned_buf: [plan_popup_file.PLAN_IDS_MAX]i64 = undefined;
                const maybe_facts = app.active_subagent_facts(&assigned_buf);
                const has_plan = if (maybe_facts) |*f|
                    plan_popup_file.has_any_plan(f)
                else
                    app.subagents.plan_lengths[subagent_idx] > 0;
                const can_open = if (maybe_facts) |*f| plan_popup_file.can_open(f) else false;
                if (!can_open and app.subagents.plan_popups[subagent_idx]) {
                    app.subagents.plan_popups[subagent_idx] = false;
                    app.subagent_plan_popup_open = false;
                }
                const planner_tip: []const u8 = if (has_plan)
                    "planner"
                else if (can_open)
                    "Task and report"
                else
                    "No plan or task";
                if (try titan.Button.wide(ctx, @src(), planner_label, .{
                    .tag = "subagent_planner",
                    .on = app.subagents.plan_popups[subagent_idx],
                    .disabled = !can_open,
                })) {
                    if (can_open) {
                        app.subagents.plan_popups[subagent_idx] =
                            !app.subagents.plan_popups[subagent_idx];
                        app.subagent_plan_popup_open = app.subagents.plan_popups[subagent_idx];
                        if (app.subagents.plan_popups[subagent_idx]) {
                            try app.plan.request_read(app.gpa, app.project_root(), true);
                            app.ask(.read_plan);
                        }
                        ctx.refresh(@src());
                    }
                }
                if (ctx.find_tag("subagent_planner")) |pid| {
                    try titan.Tooltip.new(pid).text(planner_tip).side(.above).show(ctx);
                }
            }
            const owner = try ctx.make_id(
                @src(),
                .{ .number = app.subagents.view_keys[subagent_idx] },
            );
            var title_buf: [TITLE_BYTES_MAX]u8 = undefined;
            const fitted_title = subagent_activity.subagent_chrome_fit(
                ctx,
                title,
                .ui,
                title_room,
                &title_buf,
            );
            var title_row = try bar.begin(
                ctx,
                div().with_id(owner).tag("subagent_bar_title").w(.grow).px(.sm)
                    .overflow_x_hidden().gap(.sm).justify_center().items_center()
                    .child(kit.Label.new(fitted_title).whitespace_nowrap()),
            );
            var act_buf: [subagent_activity.STATUS_BYTES_MAX]u8 = undefined;
            if (now.live and snap.state == .running and meta.tool_since_ms > 0 and
                meta.tool_call.len > 0)
            {
                // The seconds of the running tool count up once a second.
                const elapsed: u64 = @intCast(@max(0, app.wall_ms -| meta.tool_since_ms));
                ctx.wake_at(ctx.now_ms +| (1000 - elapsed % 1000), @src());
            }
            const show_now = now.live or snap.state != .running or snap.needs_you or
                snap.paused or snap.is_cleaning() or snap.reason != .none;
            const live_act = if (show_now)
                now.line
            else
                subagent_activity.subagent_footer_activity(snap, &act_buf);
            // The model, the state and the activity follow the title. The activity takes its
            // room first; the model and the state take the room left. An activity that starts
            // with the state ("Done · Issues") says it already.
            const caption = snap.state.caption();
            const act_shown = live_act.len > 0 and !std.mem.eql(u8, live_act, caption);
            const after_title = @max(0, title_room - ctx.text_size(.ui, fitted_title).width - inset);
            const act_width = if (act_shown)
                @min(ctx.text_size(.small, live_act).width, after_title)
            else
                0;
            var room = @max(0, after_title - act_width - (if (act_shown) inset else 0));
            const state_said = act_shown and std.mem.startsWith(u8, live_act, caption);
            const HeaderPart = struct {
                tag: []const u8,
                text: []const u8,
                color: titan.command.ColorToken,
            };
            const header_parts = [_]HeaderPart{
                .{ .tag = "subagent_bar_model", .text = snap.model, .color = .muted },
                .{
                    .tag = "subagent_bar_state",
                    .text = if (state_said) "" else caption,
                    .color = snap.state.color().text_ink(),
                },
            };
            for (header_parts, 0..) |part, index| {
                if (part.text.len == 0) continue;
                var part_buf: [TITLE_BYTES_MAX]u8 = undefined;
                const fitted = subagent_activity.subagent_chrome_fit(
                    ctx,
                    part.text,
                    .small,
                    room,
                    &part_buf,
                );
                if (fitted.len == 0) continue;
                try title_row.lower(ctx, div().key(index).tag(part.tag).child(
                    kit.Label.new(fitted).text_role(.small).text_color(part.color)
                        .whitespace_nowrap(),
                ));
                room = @max(0, room - ctx.text_size(.small, fitted).width - inset);
            }
            if (act_shown) {
                try subagent_activity.subagent_center_label(
                    ctx,
                    .{ .width = act_width },
                    live_act,
                    .small,
                    .muted,
                );
            }
            title_row.end(ctx);
            var status_buf: [subagent_activity.STATUS_BYTES_MAX]u8 = undefined;
            const status_str = subagent_activity.subagent_status_text(snap, &status_buf);
            const tip_cap = TITLE_BYTES_MAX + subagent_activity.STATUS_BYTES_MAX +
                subagent_activity.NOW_BYTES_MAX + 40;
            var buf: [tip_cap]u8 = undefined;
            var tip_w: std.Io.Writer = .fixed(&buf);
            // The buffer holds every part whole: the writes cannot fail.
            tip_w.print("{s}\nRuns on its own · {s}", .{ title, status_str }) catch unreachable;
            if (now.detail.len > 0) tip_w.print("\n{s}", .{now.detail}) catch unreachable;
            try titan.Tooltip.new(owner).text(tip_w.buffered()).side(.above).show(ctx);

            var actions = try bar.begin(
                ctx,
                div().at(@src()).w(.fit).justify_end().gap(.sm),
            );
            defer actions.end(ctx);
            if (has_dialog) {
                if (try titan.Button.draw(ctx, @src(), answer_label, .{
                    .tag = "wbar_answer",
                    .variant = .primary,
                })) {
                    app.activate_subagent_tab(null);
                    ctx.refresh(@src());
                }
            }
            if (try titan.Button.wide(ctx, @src(), back, .{ .tag = "subagent_bar_back" })) {
                app.activate_subagent_tab(null);
                ctx.refresh(@src());
            }
        }
        // The plan step and the net that drive the subagent, under the bar.
        if (now.detail.len > 0) {
            var detail_buf: [subagent_activity.NOW_BYTES_MAX]u8 = undefined;
            const detail_room = @max(0, bar_w - 2 * outer_pad);
            const fitted_detail = subagent_activity.subagent_chrome_fit(
                ctx,
                now.detail,
                .small,
                detail_room,
                &detail_buf,
            );
            const detail_color: titan.command.ColorToken =
                if (now.workflow_failed) .danger else .muted;
            try column.lower(
                ctx,
                div().at(@src()).tag("subagent_bar_detail").w(.grow).pt(.xs)
                    .justify_center().overflow_x_hidden().child(elements.text(fitted_detail)
                    .text_role(.small).text_color(detail_color).whitespace_nowrap()),
            );
        }
    }

    /// Applies trackpad pinch-to-zoom and Cmd/Ctrl + wheel zoom to the active image preview.
    fn handle_image_preview_zoom(app: *App, ctx: *Context, width: f32) void {
        if (app.images.tabs.items.len == 0 or app.image_viewport_id == .none) return;
        const box = ctx.box_of(app.image_viewport_id) orelse return;
        const entry = app.images.cache.get(app.images.panel) orelse return;
        if (entry.source == null or entry.width == 0 or entry.height == 0) return;
        const body_width = @max(1, width);
        const vp_h = @max(1, @min(body_width, ctx.metrics.size.height * 0.65));
        const img_w: f32 = @floatFromInt(entry.width);
        const img_h: f32 = @floatFromInt(entry.height);
        const scale = @max(1, ctx.metrics.density);
        const fit = ImagePipeline.fit_zoom(body_width, vp_h, img_w, img_h, scale);
        if (app.images.zoom <= 0) {
            app.images.at_x = img_w / 2;
            app.images.at_y = img_h / 2;
        }
        _ = app.images.take_preview_zoom(ctx, box, img_w, img_h, fit, scale);
    }

    /// The right pane's card: an image, a terminal or the surface the views show.
    fn draw_views_card(app: *App, ctx: *Context, width: f32, show_strip: bool) Error!void {
        const zone = ctx.zone_begin(@src());
        defer ctx.zone_end(zone);
        try frame_layout.card_begin(ctx, @src(), .right, width);
        const pane_action: diff_view.Action = if (app.composer.image_preview.shown) image: {
            app.handle_image_preview_zoom(ctx, width);
            try app.composer.image_preview.draw(app.gpa, &app.images, ctx, width);
            app.image_viewport_id = ctx.find_tag("image_viewport") orelse .none;
            break :image .none;
        } else if (app.terminals.selected != null)
            try app.draw_terminal(ctx, show_strip)
        else switch (app.diff.surface) {
            .diff => if (app.diff.file_shown and app.files.open_path() != null and
                app.dock.find_opt(.file) == null and app.dock.find_opt(.files) == null)
                try app.draw_files(ctx, width, show_strip)
            else diff: {
                const subagent_active = app.active_subagent_tab() != null;
                if (app.diff.subagent.active != subagent_active) {
                    app.diff.subagent.active = subagent_active;
                    if (!subagent_active) app.diff.subagent.clear();
                    if (app.current() != null and app.diff.source != .pending) {
                        app.diff_pending = true;
                    }
                }
                const changes = ymir_client.diff;
                var turn_buffer: [changes.TURNS_MAX]changes.TurnRef = undefined;
                const turns: []const changes.TurnRef = if (app.diff.source_menu)
                    changes.changed_turns(app.diff_timeline(), &turn_buffer)
                else
                    &.{};
                break :diff try diff_view.draw(&app.diff, ctx, app.panel_maxed, app, .{
                    .width = width,
                    .code_font = app.code_font,
                    .project_open = app.project_root_len > 0,
                    .terminals = &app.terminals,
                    .files = &app.files,
                    .turns = turns,
                    .loading = app.diff_pending,
                    .show_strip = show_strip,
                });
            },
            .files => try app.draw_files(ctx, width, show_strip),
            .git => try app.draw_git(ctx, width, show_strip),
            .plan => try app.draw_plan(ctx, width, show_strip),
            .pulls => try app.draw_pulls(ctx, width, show_strip),
        };
        if (pane_action != .none) ctx.refresh(@src());
        switch (pane_action) {
            .none => {},
            .refresh => if (app.current() != null) app.ask_diff(),
            .close => app.toggle_side(.right),
            .maximize => app.panel_maxed = true,
            .restore => app.panel_maxed = false,
            .focus_terminal => app.focus_terminal(ctx),
            .close_terminal => |id| {
                app.terminals.close(app.gpa, id);
                if (app.terminals.selected != null) app.focus_terminal(ctx);
            },
            .add_selection => try app.add_diff_selection(ctx),
            .send_selection => try app.send_diff_selection(ctx),
            .open_file => |file| {
                if (app.files.open(.{ .path = app.diff.path(@backingInt(file)) })) {
                    app.show_file();
                }
            },
        }
        frame_layout.card_end(ctx);
    }

    /// The Files surface, or an opened file in its own tab beside Diff.
    fn draw_files(app: *App, ctx: *Context, width: f32, show_strip: bool) Error!diff_view.Action {
        const view = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .tag("diff_view").flex_col().size_full());
        defer view.end(ctx);
        const strip: diff_view.Action = if (show_strip)
            try diff_view.panel_strip(
                &app.diff,
                ctx,
                .of(&ctx.metrics),
                app.panel_maxed,
                app,
                &app.files,
                &app.terminals,
            )
        else
            .none;
        try app.files.draw(app.gpa, ctx, width, .{
            .images = &app.images,
            .font = app.code_font,
            .focused = app.focus == .diff_view,
            .composer = ctx.find_tag("prompt_card") orelse .none,
            .diff = &app.diff,
            .paths = &app.paths,
            .session = app.current(),
            .root = app.project_root(),
            .wrap_lines = app.client_settings.wrap_lines,
        });
        try app.finish_files_frame(ctx);
        return strip;
    }

    /// The sidebar's card in `rect`.
    fn draw_sidebar_card(
        app: *App,
        ctx: *Context,
        rect: titan.metrics.Rect,
        sizes: frame_layout.Sizes,
    ) Error!void {
        const zone = ctx.zone_begin(@src());
        defer ctx.zone_end(zone);
        try frame_layout.card_begin(ctx, @src(), .sidebar, rect.width);
        if (ctx.metrics.unit == .pixel) {
            // The empty edge above the search row drags the sidebar panel.
            const space = ctx.metrics.space(.md) + ctx.metrics.space(.sm);
            app.dock_edge = try ctx.make_id(@src(), .none);
            _ = titan.drag.source(ctx, @src(), .{ .id = app.dock_edge, .box = .{
                .x = rect.x,
                .y = rect.y,
                .width = rect.width,
                .height = sizes.gap + @as(f32, @floatFromInt(space)),
            } }, .tab, .both);
            {
                var tree = elements.open(ctx);
                defer tree.close();
                try tree.lower(ctx, div().at(@src()).h(.{ .fixed = sizes.gap }));
            }
            try frame_layout.sidebar_body_begin(ctx, @src());
        }
        try sidebar.draw(app, ctx, .{
            .width = rect.width,
            .height = rect.height - sizes.gap,
            .focused = app.focus == .sidebar,
        });
        if (ctx.metrics.unit == .pixel) titan.column_end(ctx);
        frame_layout.card_end(ctx);
    }

    const DockDraw = struct {
        /// Null in a floating window: the chat stays in the main window.
        center: ?Center,
        sizes: frame_layout.Sizes,
    };

    /// The cards row from the dock tree: the left side card, the center node (a split is a row
    /// or a column of its two children), then the right side card.
    fn draw_dock(
        app: *App,
        ctx: *Context,
        placed: *const frame_layout.Placed,
        args: DockDraw,
    ) Error!void {
        const sides = placed.sides;
        if (sides.left != .none and placed.shown[@backingInt(sides.left)]) {
            try app.draw_dock_leaf(ctx, placed, sides.left, args);
        }
        const center = sides.center;
        if (center != .none and placed.shown[@backingInt(center)]) {
            const Step = struct { node: dock_file.Index, close: bool };
            var stack: [2 * dock_file.NODES_MAX]Step = undefined;
            stack[0] = .{ .node = center, .close = false };
            var depth: u32 = 1;
            while (depth > 0) {
                depth -= 1;
                const step = stack[depth];
                if (step.close) {
                    titan.box_end(ctx);
                    continue;
                }
                const number = @backingInt(step.node);
                const rect = placed.rects[number];
                // A nested node keeps the size its split gives it.
                const nested: titan.element.BoxOptions = .{
                    .key = .{ .number = number },
                    .width = .{ .fixed = rect.width },
                    .height = .{ .fixed = rect.height },
                    .direction = .column,
                };
                if (app.dock.split_of(step.node)) |joint| {
                    var options = nested;
                    options.direction = if (joint.axis == .horizontal) .row else .column;
                    options.gap = if (ctx.metrics.unit == .pixel) .none else .xs;
                    _ = try titan.box_begin(ctx, @src(), options);
                    assert(depth + 3 <= stack.len);
                    stack[depth] = .{ .node = step.node, .close = true };
                    stack[depth + 1] = .{ .node = joint.second, .close = false };
                    stack[depth + 2] = .{ .node = joint.first, .close = false };
                    depth += 3;
                    continue;
                }
                var leaf_box: ?elements.Tree = null;
                if (step.node != center) {
                    leaf_box = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
                        .key(number).flex_col().w(.{ .fixed = rect.width })
                        .h(.{ .fixed = rect.height }));
                }
                try app.draw_dock_leaf(ctx, placed, step.node, args);
                if (leaf_box) |box| box.end(ctx);
            }
        }
        if (sides.right != .none and placed.shown[@backingInt(sides.right)]) {
            try app.draw_dock_leaf(ctx, placed, sides.right, args);
        }
    }

    /// A leaf of the dock tree: the card of the tab it shows.
    fn draw_dock_leaf(
        app: *App,
        ctx: *Context,
        placed: *const frame_layout.Placed,
        node: dock_file.Index,
        args: DockDraw,
    ) Error!void {
        const stack = app.dock.leaf(node) orelse return;
        const item = stack.shown();
        const strip = diff_view.Sizes.of(&ctx.metrics).strip;
        const rect = placed.item_rect(&app.dock, item, strip);
        const tabs_shown = stack.len > 1;
        var tabs_box: ?elements.Tree = null;
        if (tabs_shown) {
            const area = placed.rects[@backingInt(node)];
            tabs_box = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
                .key(@backingInt(node)).flex_col()
                .w(.{ .fixed = area.width }).h(.{ .fixed = area.height }));
            // A closed panel goes from the tree; this frame still draws the body, as before.
            _ = try app.draw_dock_strip(ctx, node, area.width);
        }
        defer if (tabs_box) |box| box.end(ctx);
        switch (item) {
            .sidebar => try app.draw_sidebar_card(ctx, rect, args.sizes),
            .chat => {
                var center = args.center.?;
                center.width = rect.width;
                try app.draw_center(ctx, center);
            },
            .views => try app.draw_views_card(ctx, rect.width, !tabs_shown),
            .files, .file, .plan, .subagent, .settings => try app.draw_dock_panel(
                ctx,
                item,
                rect,
                args.center.?,
                !tabs_shown,
            ),
        }
    }

    /// Opens optional panel `item` in `target` (or activates it) and saves the dock tree.
    pub fn dock_open(app: *App, item: dock_file.Item, target: dock_file.Index) void {
        app.dock.open(item, target) catch |err| {
            std.log.warn("The panel did not open: {t}", .{err});
            return;
        };
        if (item == .files) {
            app.diff.file_shown = false;
            if (app.files.open_path() != null and app.dock.find_opt(.file) == null) {
                if (app.dock.find_opt(.files)) |place| {
                    app.dock.open(.file, place.leaf) catch |err| {
                        std.log.warn("The file panel did not open: {t}", .{err});
                    };
                    app.dock.show(.files);
                }
            }
        } else if (item == .file) {
            app.diff.file_shown = false;
        }
        app.ui_state.docks.last = app.dock;
        app.dock_redraw = true;
    }

    /// Closes optional panel `item` and saves the dock tree.
    pub fn dock_close(app: *App, item: dock_file.Item) void {
        app.dock.close_item(item) catch |err| switch (err) {
            error.Unchanged => return,
            error.NotLeaf, error.NotEmpty, error.Last, error.Pinned => {
                std.log.warn("The panel did not close: {t}", .{err});
                return;
            },
        };
        if (item == .file) {
            app.files.close();
            app.diff.file_shown = false;
        } else if (item == .files and app.dock.find_opt(.file) == null) {
            app.files.close();
            app.diff.file_shown = false;
        }
        app.ui_state.docks.last = app.dock;
        app.dock_redraw = true;
    }

    /// Draws an optional dockable panel (`files`, `file`, `plan`, `subagent`, `settings`) with its
    /// own draggable tab bar when alone in its leaf.
    fn draw_dock_panel(
        app: *App,
        ctx: *Context,
        item: dock_file.Item,
        rect: titan.metrics.Rect,
        center: Center,
        single_tab: bool,
    ) Error!void {
        const zone = ctx.zone_begin(@src());
        defer ctx.zone_end(zone);
        try frame_layout.card_begin(ctx, @src(), .right, rect.width);
        defer frame_layout.card_end(ctx);
        if (single_tab) {
            // The one panel of a pane draws the same tab as a stack's strip.
            if (!try app.draw_dock_strip(ctx, app.dock.find(item).leaf, rect.width)) return;
        }
        switch (item) {
            .files, .file => {
                const view = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
                    .tag("diff_view").flex_col().size_full());
                defer view.end(ctx);
                const opts: @TypeOf(app.files).Options = .{
                    .images = &app.images,
                    .font = app.code_font,
                    .focused = app.focus == .diff_view,
                    .composer = ctx.find_tag("prompt_card") orelse .none,
                    .diff = &app.diff,
                    .paths = &app.paths,
                    .session = app.current(),
                    .root = app.project_root(),
                    .wrap_lines = app.client_settings.wrap_lines,
                };
                if (item == .files) {
                    try app.files.draw_tree_view(ctx, opts);
                } else {
                    try app.files.draw_file_preview(app.gpa, ctx, rect.width, opts);
                }
                try app.finish_files_frame(ctx);
            },
            .plan => try app.draw_plan_body(ctx, rect.width),
            .subagent => {
                if (app.active_subagent_tab() orelse
                    (if (app.subagents.open_count > 0) @as(?u32, 0) else null)) |tab|
                {
                    const tab_height: f32 = if (single_tab)
                        diff_view.Sizes.of(&ctx.metrics).strip
                    else
                        0;
                    var pane = center;
                    pane.width = rect.width;
                    pane.body_height = @max(@as(f32, 0), rect.height - tab_height);
                    try app.draw_subagent(ctx, tab, pane);
                } else if (app.subagents.loading) {
                    const loading = try elements.open(ctx).begin_and_close(
                        ctx,
                        div().at(@src()).tag("subagent_panel_loading").size_full()
                            .items_center().justify_center().p(.lg).gap(.sm),
                    );
                    defer loading.end(ctx);
                    try kit.Spinner.draw(ctx, @src(), .{
                        .tag = "subagent_panel_loading_spinner",
                        .size = .default,
                    });
                    _ = try titan.label(ctx, @src(), "Loading subagents…", .{ .color = .muted });
                } else {
                    const empty_wrap = try elements.open(ctx).begin_and_close(
                        ctx,
                        div().at(@src()).flex_col().size_full()
                            .items_center().justify_center().p(.lg),
                    );
                    defer empty_wrap.end(ctx);
                    var state = kit.EmptyState.new("No subagent open")
                        .tag("subagent_panel_empty")
                        .icon(.bot)
                        .description(if (app.subagents.count > 0)
                        "Select a subagent from the sidebar or open the latest one."
                    else
                        "Start a subagent from chat to follow its transcript here.");
                    if (app.subagents.count > 0) {
                        state = state.action("Open subagent").action_tag("subagent_panel_open");
                    }
                    if (try state.show(ctx, @src())) {
                        app.open_subagent(0);
                        if (app.active_subagent_tab()) |tab| {
                            app.toggle_subagent_tab_pin(tab);
                            app.activate_subagent_tab(null);
                        }
                        ctx.refresh(@src());
                    }
                }
            },
            .settings => {
                var tree = elements.open(ctx);
                defer tree.close();
                try tree.lower(ctx, div().at(@src()).flex_col().size_full().p(.md).gap(.sm)
                    .child(kit.Label.small("Press ⌘, for full settings").text_color(.muted)));
            },
            .sidebar, .chat, .views => unreachable,
        }
    }

    /// The tabs of a stack of more than one panel: a click shows one, a drag moves it.
    /// The tab strip of leaf `node`, `width` wide: each panel is a tab like the Diff tab (icon,
    /// label cut with "…" to its share of the width, × of an optional panel). False when a ×
    /// closed a panel: the leaf may be gone.
    fn draw_dock_strip(
        app: *App,
        ctx: *Context,
        node: dock_file.Index,
        width: f32,
    ) Error!bool {
        const sizes = diff_view.Sizes.of(&ctx.metrics);
        try diff_view.strip_begin(ctx, sizes, "dock_tabs");
        defer diff_view.strip_end(ctx);
        const stack = app.dock.leaf(node).?;
        assert(stack.len > 0);
        const tab_gap: f32 = if (ctx.metrics.unit == .pixel)
            @floatFromInt(ctx.metrics.space(.tab_gap))
        else
            0;
        const sides = app.dock.sides();
        const is_right = node == sides.right;
        const show_plus = node != sides.left and stack.shown() != .chat;
        const expand_width: f32 = if (!is_right)
            0
        else if (app.panel_maxed)
            ctx.text_size(.ui, "Restore layout").width + sizes.strip_button + tab_gap
        else
            sizes.strip_button + tab_gap;
        const plus_width: f32 = if (show_plus) sizes.strip_button + tab_gap else 0;
        const controls_width = plus_width + expand_width;
        const TerminalTabs = @TypeOf(app.terminals);
        var views_slot: ?u8 = null;
        for (stack.slice(), 0..) |item, slot| {
            if (item == .views) views_slot = @intCast(slot);
        }
        var term_ids: [TerminalTabs.TABS_MAX]TerminalTabs.Id = undefined;
        var term_count: usize = 0;
        if (views_slot != null) {
            for (app.terminals.slots) |slot| {
                const tab = slot orelse continue;
                term_ids[term_count] = tab.id;
                term_count += 1;
            }
            var i: usize = 1;
            while (i < term_count) : (i += 1) {
                const key = term_ids[i];
                var j = i;
                while (j > 0 and @backingInt(term_ids[j - 1]) > @backingInt(key)) : (j -= 1) {
                    term_ids[j] = term_ids[j - 1];
                }
                term_ids[j] = key;
            }
        }
        const tabs_width = @max(0, width - controls_width);
        const share = tabs_width / @as(f32, @floatFromInt(stack.len + term_count));
        // A label keeps at least its "…".
        const chrome = titan.components.Tab.chrome(.of(&ctx.metrics));
        const room = @max(ctx.text_size(.small, "…").width, share - chrome);
        var picked: ?u8 = null;
        var picked_terminal: ?TerminalTabs.Id = null;
        var closed_terminal: ?TerminalTabs.Id = null;
        {
            var tree = titan.elements.open(ctx);
            defer tree.close();
            for (stack.slice(), 0..) |item, slot| {
                const id = try ctx.make_id(@src(), .{ .number = @backingInt(item) });
                app.dock_handles.set(item, id);
                const open_path = if (item == .file) app.files.open_path() else null;
                const raw_label = if (open_path) |path|
                    std.fs.path.basenamePosix(path)
                else
                    item.label();
                const file_icon: ?titan.command.FileIcon = if (open_path) |path|
                    titan.command.FileIcon.from_path(path)
                else
                    null;
                var label_buffer: [64]u8 = undefined;
                const label = sidebar.fit_text(ctx, .small, raw_label, room, &label_buffer);
                const tag = switch (item) {
                    inline else => |each| "dock_tab_" ++ @tagName(each),
                };
                try tree.lower(ctx, titan.components.Tab.new(label, .{
                    .icon = dock_icon(item),
                    .file_icon = file_icon,
                    // The views tab closes as the Changes tab does (reference:
                    // src/gui/app_panel.odin:84-86): its × hides the panel and keeps it docked.
                    .close_tag = if (!item.optional() and item != .views) "" else switch (item) {
                        inline else => |each| "dock_close_" ++ @tagName(each),
                    },
                    .active = slot == stack.active and
                        !(item == .views and app.terminals.selected != null),
                    .join = if (slot == 0) .flush_left else .curved,
                    .drag = .both,
                }).with_id(id).tag(tag));
                switch (titan.components.Tab.action(ctx, id)) {
                    .none => {},
                    .select => picked = @intCast(slot),
                    .close => {
                        switch (item) {
                            .views => app.toggle_side(.right),
                            else => app.dock_close(item),
                        }
                        ctx.refresh(@src());
                        return false;
                    },
                }
            }
            for (term_ids[0..term_count]) |tid| {
                const id = try ctx.make_id(@src(), .{ .number = @backingInt(tid) });
                var raw_buf: [24]u8 = undefined;
                const raw_label = std.mem.print(
                    &raw_buf,
                    "Terminal {d}",
                    .{@backingInt(tid)},
                ) catch unreachable;
                var label_buffer: [64]u8 = undefined;
                const label = sidebar.fit_text(ctx, .small, raw_label, room, &label_buffer);
                try tree.lower(ctx, titan.components.Tab.new(label, .{
                    .active = stack.shown() == .views and app.terminals.selected == tid,
                    .close_tag = "terminal_close",
                    .join = .curved,
                }).with_id(id).tag("terminal_tab"));
                switch (titan.components.Tab.action(ctx, id)) {
                    .none => {},
                    .select => picked_terminal = tid,
                    .close => closed_terminal = tid,
                }
            }
        }
        if (picked) |slot| {
            stack.active = slot;
            if (stack.slice()[slot] == .views) {
                app.terminals.selected = null;
                app.diff.file_shown = false;
            }
            ctx.refresh(@src());
        }
        if (picked_terminal) |tid| {
            if (views_slot) |slot| stack.active = slot;
            app.terminals.selected = tid;
            app.composer.image_preview.shown = false;
            app.images.panel_on = false;
            app.focus_terminal(ctx);
        }
        if (closed_terminal) |tid| {
            app.terminals.close(app.gpa, tid);
            if (app.terminals.selected != null and stack.shown() == .views) {
                app.focus_terminal(ctx);
            }
            ctx.refresh(@src());
        }
        if (show_plus or is_right) {
            const plus_tag: []const u8 = if (is_right) "surf_plus" else "dock_plus";
            switch (try diff_view.strip_controls(
                &app.diff,
                ctx,
                sizes,
                app.panel_maxed,
                is_right,
                @backingInt(node),
                plus_tag,
                app,
                &app.terminals,
            )) {
                .maximize => {
                    app.panel_maxed = true;
                    ctx.refresh(@src());
                },
                .restore => {
                    app.panel_maxed = false;
                    ctx.refresh(@src());
                },
                else => {},
            }
        }
        return true;
    }

    /// The icon of a dock panel's tab, the one its view shows elsewhere.
    fn dock_icon(item: dock_file.Item) titan.command.Icon {
        return switch (item) {
            .sidebar => .panel_left,
            .chat => .message_square,
            .views => .file_diff,
            .files => .folder,
            .file => .file,
            .plan => .list_todo,
            .subagent => .bot,
            .settings => .settings,
        };
    }

    /// A layout command of the palette: Save layout keeps the tree in the first free slot (all
    /// full: the last slot), Load layout takes a saved tree, Reset layout the default.
    pub fn dock_command(app: *App, hook: palette_file.CommandHook) void {
        const docks = &app.ui_state.docks;
        switch (hook) {
            .save_layout => {
                var free: u32 = dock_file.LAYOUTS_MAX - 1;
                for (docks.saved, 0..) |saved, slot| {
                    if (saved == null) {
                        free = @intCast(slot);
                        break;
                    }
                }
                docks.saved[free] = app.dock;
                docks.names[free] = .{};
            },
            .reset_layout => app.dock_set(.default),
            .load_layout => |slot| if (docks.saved[slot]) |tree| app.dock_set(tree),
            .delete_layout => |slot| {
                docks.saved[slot] = null;
                docks.names[slot] = .{};
            },
            else => unreachable,
        }
        app.dock_layouts_list();
    }

    /// Saves the current dock tree under a user-chosen name (updating a matching slot or taking
    /// the first free slot). Empty names fall back to the default numbered slot.
    pub fn dock_save_named(app: *App, raw_name: []const u8) void {
        const trimmed = std.mem.trim(u8, raw_name, " \t\r\n");
        if (trimmed.len == 0) {
            app.dock_command(.save_layout);
            return;
        }
        const docks = &app.ui_state.docks;
        var target: u32 = dock_file.LAYOUTS_MAX - 1;
        var found_free = false;
        for (docks.saved, 0..) |saved, slot| {
            if (saved != null and std.mem.eql(u8, docks.name_of(slot), trimmed)) {
                target = @intCast(slot);
                break;
            }
            if (saved == null and !found_free) {
                target = @intCast(slot);
                found_free = true;
            }
        }
        docks.saved[target] = app.dock;
        docks.names[target] = .from(trimmed);
        app.dock_layouts_list();
    }

    /// Takes `tree` as the frame's dock tree and keeps it as the last tree in the state.
    fn dock_set(app: *App, tree: dock_file.Tree) void {
        assert(tree.valid());
        app.dock = tree;
        app.ui_state.docks.last = tree;
    }

    /// The palette lists a Load and a Delete row per saved layout.
    fn dock_layouts_list(app: *App) void {
        app.palette.layouts_saved = .empty;
        for (app.ui_state.docks.saved, 0..) |saved, slot| {
            if (saved != null) {
                app.palette.layouts_saved.set(slot);
                app.palette.set_layout_name(slot, app.ui_state.docks.name_of(slot));
            }
        }
    }

    /// The first frame takes the state's last tree when it is whole, else keeps the default.
    fn dock_restore(app: *App) void {
        if (app.dock_restored) return;
        app.dock_restored = true;
        app.dock_layouts_list();
        const last = app.ui_state.docks.last orelse return;
        if (last.valid()) app.dock = last;
    }

    /// The panel that the drag handle `owner` moves.
    fn dock_item(app: *const App, owner: titan.Id) ?dock_file.Item {
        if (owner == .none) return null;
        if (owner == app.diff.dock_main) return .chat;
        if (owner == app.diff.dock_views) return .views;
        if (owner == app.dock_edge) return .sidebar;
        for (std.enums.values(dock_file.Item)) |item| {
            if (app.dock_handles.get(item) == owner) return item;
        }
        return null;
    }

    const DockDrop = struct {
        drop: frame_layout.Drop,
        /// The stack slot of a join.
        slot: u32,
        /// The part of the leaf the panel takes.
        area: titan.metrics.Rect,
    };

    const DockHover = struct {
        leaf: dock_file.Index,
        drop: ?DockDrop = null,
    };

    /// The leaf under `point` and the drop there: a hint of the cross, or a slot of the stack's
    /// tabs. The dragged panel's own single leaf takes no drop.
    fn dock_hover(
        app: *App,
        ctx: *Context,
        placed: *const frame_layout.Placed,
        item: dock_file.Item,
        point: titan.event.Point,
    ) ?DockHover {
        const strip = diff_view.Sizes.of(&ctx.metrics).strip;
        for (0..dock_file.NODES_MAX) |number| {
            const index: dock_file.Index = .at(@intCast(number));
            const stack = app.dock.leaf(index) orelse continue;
            const area = placed.rects[number];
            if (!placed.shown[number] or !area.contains(point)) continue;
            if (stack.len == 1 and stack.items[0] == item) return null;
            var hover: DockHover = .{ .leaf = index };
            if (point.y < area.y + strip) {
                var slot: u32 = stack.len;
                if (stack.len > 1) {
                    slot = 0;
                    for (stack.slice()) |each| {
                        const tab = ctx.box_of(app.dock_handles.get(each)) orelse break;
                        if (point.x < tab.center().x) break;
                        slot += 1;
                    }
                }
                var row = area;
                row.height = strip;
                hover.drop = .{ .drop = .center, .slot = slot, .area = row };
                return hover;
            }
            const hints = frame_layout.drop_hints(&ctx.metrics, area);
            for (std.enums.values(frame_layout.Drop)) |drop| {
                if (!dock_hint_shown(item, drop)) continue;
                if (!hints.get(drop).contains(point)) continue;
                hover.drop = .{
                    .drop = drop,
                    .slot = stack.len,
                    .area = frame_layout.drop_area(area, drop),
                };
            }
            if (hover.drop == null) {
                if (frame_layout.edge_drop(area, point)) |drop| {
                    hover.drop = .{
                        .drop = drop,
                        .slot = stack.len,
                        .area = frame_layout.drop_area(area, drop),
                    };
                }
            }
            return hover;
        }
        return null;
    }

    /// Every panel can float into its own window, including the chat.
    fn dock_hint_shown(item: dock_file.Item, drop: frame_layout.Drop) bool {
        _ = item;
        _ = drop;
        return true;
    }

    /// The window a frame draws: the main window or the floating window of a slot.
    pub const DockWindow = union(enum) { main, float: u32 };

    const DockForeign = struct {
        /// The floating window the drag started in.
        from: u32,
        item: dock_file.Item,
        /// The pointer in the main frame.
        point: titan.event.Point,
        released: bool,
    };

    /// A new floating window's corner is this far up and left of the pointer, and it is at
    /// least FLOAT_SIZE_MIN big (logical pixels).
    const FLOAT_GRAB: titan.event.Point = .{ .x = 24, .y = 12 };
    const FLOAT_SIZE_MIN: titan.metrics.Size = .{ .width = 320, .height = 240 };

    fn dock_placed_of(app: *App, window: DockWindow) *const frame_layout.Placed {
        return switch (window) {
            .main => &app.dock_placed,
            .float => |slot| &app.dock_float_placed[slot],
        };
    }

    /// A tab dragged over a leaf shows the drop hints there; its release docks the panel.
    /// A release outside the window opens a floating window; a drag from a floating window
    /// over the main window leaves the hints and the drop to the main frame.
    fn dock_drop(app: *App, ctx: *Context, window: DockWindow) Error!void {
        const drag = ctx.drag;
        const dragging = drag.name == .tab and
            (drag.phase == .moving or drag.phase == .released);
        const owned = if (dragging) app.dock_item(drag.owner) else null;
        if (window == .main) app.dock_main_size = ctx.metrics.size;
        const item = owned orelse {
            if (window == .main) try app.dock_drop_foreign(ctx);
            if (window == .float) app.dock_foreign_end(window.float);
            return;
        };
        const released = drag.phase == .released;
        const size = ctx.metrics.size;
        const point = drag.position;
        const inside = point.x >= 0 and point.y >= 0 and point.x < size.width and
            point.y < size.height;
        if (!inside) return app.dock_outside(ctx, window, item, point, released);
        if (window == .float) app.dock_foreign_end(window.float);
        const placed = app.dock_placed_of(window);
        const hover = app.dock_hover(ctx, placed, item, point) orelse return;
        try app.dock_hover_apply(ctx, window, item, point, hover, released);
    }

    /// The drop of `hover` on release, else its hints.
    fn dock_hover_apply(
        app: *App,
        ctx: *Context,
        window: DockWindow,
        item: dock_file.Item,
        point: titan.event.Point,
        hover: DockHover,
        released: bool,
    ) Error!void {
        const placed = app.dock_placed_of(window);
        if (released) {
            const drop = hover.drop orelse return;
            ctx.drag = .{};
            ctx.refresh(@src());
            const result = switch (drop.drop) {
                .center => app.dock.move(item, hover.leaf, drop.slot),
                .left => app.dock.split(item, hover.leaf, .left),
                .right => app.dock.split(item, hover.leaf, .right),
                .top => app.dock.split(item, hover.leaf, .top),
                .bottom => app.dock.split(item, hover.leaf, .bottom),
                .window => return app.dock_float_at(window, item, point),
            };
            result catch |err| switch (err) {
                error.Unchanged => return,
                error.NotLeaf, error.NotEmpty, error.Last, error.Pinned => {
                    std.log.warn("The dock drop failed: {t}", .{err});
                    return;
                },
            };
            app.ui_state.docks.last = app.dock;
            app.dock_redraw = true;
            return;
        }
        // Not `preview`: a drag from a floating window has no drag in this context.
        if (hover.drop) |drop| try titan.drag.overlay(ctx, @src(), drop.area, .{
            .tag = "dock_target",
            .fill = .selection,
            .radius = .round,
        });
        const area = placed.rects[@backingInt(hover.leaf)];
        const hints = frame_layout.drop_hints(&ctx.metrics, area);
        for (std.enums.values(frame_layout.Drop)) |each| {
            if (!dock_hint_shown(item, each)) continue;
            const lit = if (hover.drop) |drop| drop.drop == each else false;
            try titan.drag.overlay(ctx, @src(), hints.get(each), .{
                .key = .{ .number = @backingInt(each) },
                .tag = switch (each) {
                    inline else => |name| "dock_hint_" ++ @tagName(name),
                },
                .fill = if (lit) .accent else .raised,
                .border = .thin,
                .radius = .round,
            });
        }
    }

    /// The top left corner of `window` on the desktop.
    fn dock_origin(app: *const App, window: DockWindow) titan.event.Point {
        return switch (window) {
            .main => app.window_origin,
            .float => |slot| .{
                .x = @floatFromInt(app.dock.floats[slot].rect.x),
                .y = @floatFromInt(app.dock.floats[slot].rect.y),
            },
        };
    }

    /// A tab dragged outside its window: over the main window from a floating window, the
    /// main frame takes it; elsewhere its release opens a floating window under the pointer.
    fn dock_outside(
        app: *App,
        ctx: *Context,
        window: DockWindow,
        item: dock_file.Item,
        point: titan.event.Point,
        released: bool,
    ) Error!void {
        if (window == .float) {
            const origin = app.dock_origin(window);
            const main: titan.event.Point = .{
                .x = origin.x + point.x - app.window_origin.x,
                .y = origin.y + point.y - app.window_origin.y,
            };
            const size = app.dock_main_size;
            if (main.x >= 0 and main.y >= 0 and main.x < size.width and main.y < size.height) {
                app.dock_foreign = .{
                    .from = window.float,
                    .item = item,
                    .point = main,
                    .released = released,
                };
                app.dock_redraw = true;
                if (released) {
                    ctx.drag = .{};
                    ctx.refresh(@src());
                }
                return;
            }
            app.dock_foreign_end(window.float);
        }
        if (!released) return;
        ctx.drag = .{};
        ctx.refresh(@src());
        app.dock_float_at(window, item, point);
    }

    /// `item` goes to a floating window under `point` of `window`: a window that holds only
    /// it moves there, else a new window opens with the size of the panel's leaf.
    fn dock_float_at(
        app: *App,
        window: DockWindow,
        item: dock_file.Item,
        point: titan.event.Point,
    ) void {
        const origin = app.dock_origin(window);
        const x: i32 = @intFromFloat(@round(origin.x + point.x - FLOAT_GRAB.x));
        const y: i32 = @intFromFloat(@round(origin.y + point.y - FLOAT_GRAB.y));
        const found = app.dock.find(item);
        if (app.dock.float_of(found.leaf)) |slot| {
            const alone = app.dock.leaf(found.leaf).?.len == 1 and
                app.dock.parents[@backingInt(found.leaf)] == .none;
            if (alone) {
                app.dock.floats[slot].rect.x = x;
                app.dock.floats[slot].rect.y = y;
                app.ui_state.docks.last = app.dock;
                return;
            }
        }
        const area = app.dock_placed_of(window).rects[@backingInt(found.leaf)];
        const rect: dock_file.WindowRect = .{
            .x = x,
            .y = y,
            .width = @intFromFloat(@round(@max(area.width, FLOAT_SIZE_MIN.width))),
            .height = @intFromFloat(@round(@max(area.height, FLOAT_SIZE_MIN.height))),
        };
        _ = app.dock.float(item, rect) catch |err| switch (err) {
            error.Pinned, error.Unchanged => return,
            error.NotLeaf, error.NotEmpty, error.Last => {
                std.log.warn("The panel did not float: {t}", .{err});
                return;
            },
        };
        app.ui_state.docks.last = app.dock;
        app.dock_redraw = true;
    }

    /// The drag of the floating window `slot` left the main window: its hints go. A release
    /// that the main frame has not taken yet stays.
    fn dock_foreign_end(app: *App, slot: u32) void {
        const foreign = app.dock_foreign orelse return;
        if (foreign.from != slot or foreign.released) return;
        app.dock_foreign = null;
        app.dock_redraw = true;
    }

    /// A tab of a floating window over the main window: the hints, or the drop.
    fn dock_drop_foreign(app: *App, ctx: *Context) Error!void {
        const foreign = app.dock_foreign orelse return;
        if (foreign.released) app.dock_foreign = null;
        const placed = &app.dock_placed;
        const hover = app.dock_hover(ctx, placed, foreign.item, foreign.point) orelse return;
        try app.dock_hover_apply(ctx, .main, foreign.item, foreign.point, hover, foreign.released);
    }

    /// The floating window `slot` closed: its panels dock back in the main window.
    pub fn dock_float_close(app: *App, slot: u32) void {
        if (app.dock.floats[slot].root == .none) return;
        app.dock.unfloat(slot);
        app.ui_state.docks.last = app.dock;
        app.dock_redraw = true;
    }

    /// The floating window `slot` moved or took a new size on the desktop.
    pub fn dock_float_place(app: *App, slot: u32, rect: dock_file.WindowRect) void {
        if (app.dock.floats[slot].root == .none) return;
        if (rect.width <= 0 or rect.height <= 0) return;
        app.dock.floats[slot].rect = rect;
        app.ui_state.docks.last = app.dock;
    }

    /// True once after a frame changed what another window shows.
    pub fn take_dock_redraw(app: *App) bool {
        const redraw = app.dock_redraw;
        app.dock_redraw = false;
        return redraw;
    }

    /// The frame of the floating window `slot`: its subtree fills the window.
    pub fn run_float(app: *App, ctx: *Context, slot: u32) Error!void {
        const window = app.dock.floats[slot];
        if (ctx.metrics.unit == .pixel) ctx.shadows = app.shadows;
        try frame_layout.frame_begin(ctx, @src());
        defer frame_layout.frame_end(ctx);
        // The window closed since the last frame: it draws nothing until it goes.
        if (window.root == .none) return;
        try ctx.set_title(switch (window.panel) {
            .sidebar => "ymir: Explorer",
            .chat => "ymir: Chat",
            .views => "ymir: Diff",
            .files => "ymir: Files",
            .file => "ymir: File",
            .plan => "ymir: Plan",
            .subagent => "ymir: Subagent",
            .settings => "ymir: Settings",
        });
        const sizes = app.panels.sizes_for(&ctx.metrics);
        var placed = frame_layout.place_float(&app.dock, window.root, sizes, ctx.metrics.size);
        if (try frame_layout.dock_splitters(
            &app.dock,
            &placed,
            ctx,
            sizes,
            &app.dock_grab_ratio,
            true,
        )) {
            app.ui_state.docks.last = app.dock;
            placed = frame_layout.place_float(&app.dock, window.root, sizes, ctx.metrics.size);
            ctx.refresh(@src());
        }
        app.dock_float_placed[slot] = placed;
        try frame_layout.cards_begin(ctx, @src());
        defer frame_layout.cards_end(ctx);
        const center = app.float_center(ctx, &placed, sizes);
        try app.draw_dock(ctx, &placed, .{ .center = center, .sizes = sizes });
        try app.dock_drop(ctx, .{ .float = slot });
    }

    /// Computes the chat pane geometry when the chat panel renders inside a floating window.
    fn float_center(
        app: *App,
        ctx: *Context,
        placed: *const frame_layout.Placed,
        sizes: frame_layout.Sizes,
    ) Center {
        const frame_metrics = &ctx.metrics;
        const strip = diff_view.Sizes.of(frame_metrics).strip;
        const chat = placed.item_rect(&app.dock, .chat, strip);
        const pixels = frame_metrics.unit == .pixel;
        const cell_tab = !pixels and chat.height > 1;
        const tab_height: f32 = if (pixels) strip else @floatFromInt(@intFromBool(cell_tab));
        const bottom: f32 = if (pixels) @floatFromInt(frame_metrics.space(.lg)) else 0;
        const pane_height = @max(0, chat.height - tab_height);
        const strips = app.host_status.height(ctx) + app.exited_strip_height(ctx) +
            app.late_prompt_height(ctx) + app.page_tabs.height(ctx);
        const available = @max(0, pane_height - bottom - strips);
        const lines_total = frame_metrics.lines_in(available);
        const status_lines: u16 = @min(1, lines_total);
        const notice_row = pixels and status_lines > 0 and app.composer.notice_len > 0;
        const status_height = @as(f32, @floatFromInt(status_lines + @intFromBool(notice_row))) *
            frame_metrics.line;
        const column = app.column_width();
        const width = composer_file.Composer.card_width(frame_metrics, chat.width, column);
        const prompt = app.composer.extent(ctx, pane_height, width);
        const prompt_height = @min(prompt.height, available - status_height);
        const timeline_height = @max(0, available - prompt_height - status_height);
        _ = sizes;
        return .{
            .width = chat.width,
            .cell_tab = cell_tab,
            .timeline_lines = frame_metrics.lines_in(timeline_height),
            .timeline_height = timeline_height,
            .prompt_height = prompt_height,
            .visible_lines = prompt.visible_lines,
            .status_lines = status_lines,
            .notice = notice_row,
            .flow_lines = 0,
            .popup = .none,
            .above = false,
            .card_row = null,
            .body_height = pane_height,
        };
    }

    /// The `build` of a floating window's frame for `ymui.renderer.run_frame`.
    pub const FloatScreen = struct {
        app: *App,
        slot: u32,

        pub fn run(screen: *FloatScreen, ctx: *Context) Error!void {
            return screen.app.run_float(ctx, screen.slot);
        }
    };

    pub fn float_screen(app: *App, slot: u32) FloatScreen {
        assert(slot < dock_file.FLOATS_MAX);
        return .{ .app = app, .slot = slot };
    }

    /// The center card: the timeline, a popup, the composer and the status row.
    fn draw_center(app: *App, ctx: *Context, center: Center) Error!void {
        const zone = ctx.zone_begin(@src());
        defer ctx.zone_end(zone);
        const pixels = ctx.metrics.unit == .pixel;
        const popup = center.popup;
        const above = center.above;
        const card_row = center.card_row;
        try frame_layout.card_begin(ctx, @src(), .center, center.width);
        if (center.inline_header) {
            if (center.header_sizes) |hs| {
                if (center.owner_choice) |oc| {
                    try app.draw_title_strip(ctx, hs, center.project_entries, oc);
                }
            }
        }
        if (try app.draw_page_tabs(ctx, center)) return frame_layout.card_end(ctx);
        const sizes: diff_view.Sizes = .of(&ctx.metrics);
        const before = app.active_subagent_tab();
        var flow: ?elements.Tree = null;
        if (pixels) {
            const show_center_tabs = app.current() != null and
                (app.subagent_tab_count() > 0 or app.btw_tab());
            if (show_center_tabs) {
                const empty = app.timeline.row_count() == 0 and !app.timeline.busy();
                const underlined = before == null and !app.btw_active() and empty and
                    center.timeline_lines > center.flow_lines;
                if (try diff_view.main_strip(
                    &app.diff,
                    ctx,
                    sizes,
                    app,
                    underlined,
                    center.width,
                )) {
                    if (!app.panels.shown(.right)) app.toggle_side(.right);
                }
                try frame_layout.pane_body_begin(ctx, @src(), !underlined);
            } else {
                try frame_layout.pane_body_begin(ctx, @src(), true);
            }
            flow = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_col()
                .size_full());
        } else if (center.cell_tab) {
            if (app.subagent_tab_count() > 0 or app.btw_tab()) {
                if (try diff_view.main_strip(&app.diff, ctx, sizes, app, false, center.width)) {
                    if (!app.panels.shown(.right)) app.toggle_side(.right);
                }
            } else try tabs.draw(ctx, sizes);
        }
        // Main owns the writable connection and draft. A subagent shows its real run state,
        // never Main's composer or request card. On return, input resumes next frame.
        if (app.active_subagent_tab() != null or before != null) {
            if (app.active_subagent_tab()) |tab| try app.draw_subagent(ctx, tab, center);
            if (popup != .none) try app.draw_popup(ctx, popup, card_row);
            if (flow) |box| {
                box.end(ctx);
                titan.column_end(ctx);
            }
            frame_layout.card_end(ctx);
            return;
        }
        // No timeline or composer before a session (lesson 128): the start view fills the tab.
        if (pixels and app.current() == null) {
            if (app.status.update_mode_highlight(ctx.now_ms)) |wake_ms| {
                ctx.wake_at(wake_ms, @src());
            }
            try app.host_status.draw(ctx);
            if (ctx.find_tag("host_restart")) |restart_id| {
                try titan.Tooltip.new(restart_id).text("ymir --host-stop").side(.above).show(ctx);
            }
            if (center.notice) try app.draw_notice(ctx, center);
            const picked = try start_view.draw(ctx, app, center.width);
            if (popup != .none) try app.draw_popup(ctx, popup, card_row);
            switch (picked) {
                .none => {},
                .model, .access => {
                    app.palette.open_footer(if (picked == .model) .model else .access);
                    if (picked == .model) app.ask(.palette_load);
                    ctx.refresh(@src());
                },
                .start_chat => app.ask(.start_chat),
                .start_worktree => app.ask(.start_worktree),
                .cancel_start => {
                    if (app.intent == .start_chat or app.intent == .start_worktree) {
                        app.intent = .none;
                    }
                },
                .open_folder => app.folder_picker_requested = true,
                .focus_project => |p_idx| app.focus_home_project(ctx, p_idx),
                .focus_no_project => app.focus_home_no_project(ctx),
                .open_worktree => |index| app.ask(.{ .open_worktree = index }),
                .setup_provider => {
                    app.show_settings_window(ctx, .providers);
                    ctx.refresh(@src());
                },
                .open => |index| app.ask(.{ .open = index }),
            }
            flow.?.end(ctx);
            titan.column_end(ctx);
            frame_layout.card_end(ctx);
            return;
        }
        const column = app.column_width();
        const width = composer_file.Composer.card_width(&ctx.metrics, center.width, column);
        const queue_width = if (pixels) width else center.width;
        const local = app.local_queue();
        const rows = if (local) |q| try q.prepare(app.gpa, ctx, queue_width) else 0;
        const steers = try app.pending.prepare(app.gpa, ctx, queue_width);
        const queue_editing: queue_file.Key = switch (app.composer.editing) {
            .none => .none,
            .queue, .steer => |key| key,
        };
        const stopping = app.stop_pending(ctx);
        const queued = (if (local) |q| q.count else 0) + app.pending.count;
        const restore = if (local) |q|
            q.recovered.items.len != 0 or q.hold.kind != .none
        else
            false;
        const room = center.timeline_lines -| center.flow_lines;
        const available = room / 2;
        const late = app.late_prompt();
        const recover_lines: u16 = @intFromBool(restore and late == null and available > 0);
        const budget = available - recover_lines;
        const steer_cap = if (rows == 0) budget else budget / 2;
        const steer_lines: u16 = @intCast(@min(steers, steer_cap));
        const queue_lines: u16 = @intCast(@min(rows, budget - steer_lines));
        const steer_gap = app.spacing.pixels(&ctx.metrics, .queue);
        const steer_room = if (pixels and app.queue_update)
            0
        else
            app.pending.gap_room(steer_lines, steer_gap);
        const timeline_lines = room - steer_lines - queue_lines - recover_lines;
        const flow_recover_h = @as(
            f32,
            @floatFromInt(center.timeline_lines - room + recover_lines),
        ) * ctx.metrics.line;
        const pending_max_h = @max(0, center.timeline_height - flow_recover_h);
        const pixel_pending_h: f32 = if (!pixels)
            0
        else if (app.queue_update and steer_lines > 0)
            app.pending.pixel_view_height_for(
                ctx,
                .remote,
                .none,
                &app.composer.images,
                pending_max_h,
            )
        else
            @as(f32, @floatFromInt(steer_lines)) * ctx.metrics.line + steer_room;
        const finding = app.view.find.shown;
        if (finding and (popup == .card or popup == .palette or popup == .skills or
            (popup == .grammars and !above))) try timeline_view.Find.close(&app.view, ctx);
        if (timeline_lines > 0) {
            const subagent_n = app.subagent_count();
            var subagent_stack: [64]timeline_view.SubagentRef = undefined;
            const subagent_refs = if (subagent_n <= subagent_stack.len)
                subagent_stack[0..subagent_n]
            else
                try app.gpa.alloc(timeline_view.SubagentRef, subagent_n);
            defer if (subagent_n > subagent_stack.len) app.gpa.free(subagent_refs);
            for (0..subagent_n) |wi| {
                const idx: u32 = @intCast(wi);
                subagent_refs[wi] = .{
                    .index = idx,
                    .run_id = app.subagents.session_id(idx),
                    .task = app.subagent_label(idx),
                };
            }
            const MaskedRow = struct {
                index: usize,
                kind: wire.ItemKind,
                body: ymir_client.timeline.Span,
                extra: ymir_client.timeline.Span,
                revision: u32,
            };
            var masked_buf: [64]MaskedRow = undefined;
            var masked_n: usize = 0;
            if (pixels) {
                const kinds = app.timeline.rows.items(.kind);
                const bodies = app.timeline.rows.items(.body);
                const extras = app.timeline.rows.items(.extra);
                const details = app.timeline.rows.items(.detail);
                const revisions = app.timeline.rows.items(.revision);
                var hasher = std.hash.Wyhash.init(0);
                for (kinds, 0..) |kind, row_idx| {
                    if (masked_n >= masked_buf.len) break;
                    const should_mask = switch (kind) {
                        .request => switch (details[row_idx].request.kind) {
                            .tool, .command, .file_change => false,
                            .select, .confirm, .input, .editor => app.popup_style == .modal,
                        },
                        else => false,
                    };
                    if (should_mask) {
                        masked_buf[masked_n] = .{
                            .index = row_idx,
                            .kind = kind,
                            .body = bodies[row_idx],
                            .extra = extras[row_idx],
                            .revision = revisions[row_idx],
                        };
                        masked_n += 1;
                        hasher.update(std.mem.asBytes(&row_idx));
                        kinds[row_idx] = .agent_message;
                        bodies[row_idx] = .{};
                        extras[row_idx] = .{};
                        revisions[row_idx] ^= 0x8000_0000;
                    }
                }
                const next_mask_hash = if (masked_n > 0) hasher.final() else 0;
                if (next_mask_hash != app.masked_hash) {
                    app.masked_hash = next_mask_hash;
                    app.view.revision = null;
                }
            }
            defer if (masked_n > 0) {
                const kinds = app.timeline.rows.items(.kind);
                const bodies = app.timeline.rows.items(.body);
                const extras = app.timeline.rows.items(.extra);
                const revisions = app.timeline.rows.items(.revision);
                for (masked_buf[0..masked_n]) |saved| {
                    kinds[saved.index] = saved.kind;
                    bodies[saved.index] = saved.body;
                    extras[saved.index] = saved.extra;
                    revisions[saved.index] = saved.revision;
                }
            };
            const pixel_other_h = flow_recover_h + pixel_pending_h;
            const queue_max_h = @max(0, center.timeline_height - pixel_other_h);
            const pixel_queue_h: f32 = if (pixels and local != null and queue_lines > 0)
                local.?.pixel_view_height(ctx, queue_editing, &app.composer.images, queue_max_h)
            else
                @as(f32, @floatFromInt(queue_lines)) * ctx.metrics.line;
            const show_first_run = pixels and app.current() != null and
                app.timeline.rows.len == 0 and app.active_subagent_tab() == null and
                !app.timeline.busy() and app.status.model().len == 0 and
                app.palette.providers.providers_none();
            app.pending.focus_seen = false;
            if (local) |q| q.focus_seen = false;
            try timeline_view.draw(&app.view, app.gpa, &app.timeline, ctx, .{
                .lines = timeline_lines,
                .height = if (pixels) @max(0, center.timeline_height - pixel_queue_h - pixel_other_h) else null,
                .diff = &app.diff,
                .focused = app.focus == .timeline,
                .open = app.current() != null,
                .spacing = app.spacing,
                .width = center.width,
                .column_width = app.column_width(),
                .queued = queued,
                .stopping = stopping,
                .root = app.project_root(),
                .paths = &app.paths,
                .session = app.current(),
                .now_unix_ms = app.wall_ms,
                .has_dialog = center.card_row != null,
                .subagents = subagent_refs,
                .rail_hidden = app.client_settings.rail_hidden,
                .tz_offset_s = app.tz_offset_s,
                .images = &app.images,
                .images_folded = app.client_settings.images_folded,
                .voice = if (pixels and app.client_settings.mic_enabled)
                    app.composer.voice
                else
                    .off,
                .first_run = show_first_run,
                .first_run_project = app.project_name(),
            });
            if (app.view.older_wanted) {
                if (app.intent == .none) {
                    app.view.older_wanted = false;
                    app.intent = .{ .older_items = .session };
                } else ctx.wake_at(ctx.now_ms +| 100, @src());
            }
            app.report_lost_place(&app.view, ctx.now_ms);
            if (app.view.take_user_fold_clicked() and app.focus == .timeline) app.focus = .composer;
            if (app.view.take_source()) |target| app.open_source(ctx, target);
            if (app.view.take_open_diff()) |request| {
                app.open_turn_diff(ctx, request.turn, request.path);
            }
            if (app.view.take_open_subagent()) |subagent_index| app.open_subagent(subagent_index);
            if (app.view.take_run()) |command| try app.run_in_terminal(ctx, command);
            if (app.view.take_retry_row()) |prompt_row| {
                if (app.current() != null and !app.turn_running() and !app.switching and
                    !app.awaiting())
                {
                    app.ask(.{ .retry_turn = prompt_row });
                    app.focus = .composer;
                    ctx.refresh(@src());
                }
            }
            if (app.view.take_fork()) |req| {
                if (app.current()) |current_id| {
                    if (!app.switching and !app.awaiting() and app.intent == .none) {
                        const item_id = req.id();
                        const n = @min(item_id.len, app.fork_before_item_bytes.len);
                        @memcpy(app.fork_before_item_bytes[0..n], item_id[0..n]);
                        app.fork_before_item_len = @intCast(n);
                        app.ask(.{
                            .fork_session = app.find_session(current_id) orelse
                                std.math.maxInt(u32),
                        });
                        ctx.refresh(@src());
                    }
                }
            }
            if (app.view.take_cite()) |cite| {
                if (try app.composer.append_cite(app.gpa, cite.body, ctx.now_ms)) {
                    switch (cite.action) {
                        .cite => {},
                        .reply => {
                            app.focus = .composer;
                            app.composer.caret_to = app.composer.len;
                        },
                        .reply_voice => {
                            app.focus = .composer;
                            app.composer.caret_to = app.composer.len;
                            if (app.composer.voice == .idle) {
                                app.composer.mic_clicked = true;
                            }
                        },
                    }
                    ctx.refresh(@src());
                }
            }
            if (app.view.take_setup_provider()) {
                app.focus = .composer;
                app.show_settings_window(ctx, .providers);
                ctx.refresh(@src());
            }
        }
        const session = app.current() orelse "";
        const pending = &app.pending;
        const images = &app.composer.images;
        const preview = &app.composer.image_preview;
        const thumbs: queue_file.Thumbs = .{
            .gpa = app.gpa,
            .pipeline = &app.images,
            .images_folded = app.client_settings.images_folded,
        };
        const has_queue_block = steer_lines > 0 or recover_lines > 0 or
            (local != null and queue_lines > 0);
        var queue_row: ?elements.Tree = null;
        var queue_column: ?elements.Tree = null;
        if (pixels and has_queue_block) {
            var tree = elements.open(ctx);
            queue_row = try tree.begin(ctx, div().at(@src()).w(.grow).justify_center());
            queue_column = try queue_row.?.begin_and_close(ctx, div().at(@src()).flex_col()
                .w(.{ .fixed = width }));
            tree.close();
        }
        const steer = try pending.draw_with(
            ctx,
            @src(),
            session,
            .remote,
            steers,
            steer_lines,
            steer_gap,
            .none,
            images,
            preview,
            thumbs,
            if (pixels and app.queue_update) pending_max_h else null,
            .{ .queue_update = app.queue_update },
        );
        if (app.pending.refocus_pending) {
            app.pending.clear_focus();
            app.focus = .composer;
        }
        if (app.pending.take_focus_lost_to_composer()) app.focus = .composer;
        if (!app.pending.focus_seen) app.pending.clear_focus();
        if (steer) |action| {
            if (action.kind == .cancel_edit and !app.remote_edit.active) {
                app.composer.end_edit();
                ctx.refresh(@src());
            } else app.ask(.{ .queue_action = action });
        }
        if (local) |q| {
            const editing: queue_file.Key = switch (app.composer.editing) {
                .none => .none,
                .queue, .steer => |key| key,
            };
            const local_other_h = flow_recover_h + pixel_pending_h;
            const local_max_h = @max(0, center.timeline_height - local_other_h);
            const action = try q.draw(
                ctx,
                @src(),
                session,
                .local,
                rows,
                queue_lines,
                0,
                editing,
                images,
                preview,
                thumbs,
                if (pixels) local_max_h else null,
            );
            if (action) |picked| {
                if (picked.kind == .cancel_edit) {
                    app.composer.end_edit();
                    ctx.refresh(@src());
                } else app.ask(.{ .queue_action = picked });
            }
            if (q.refocus_pending) {
                q.clear_focus();
                app.focus = .composer;
            }
            if (q.take_focus_lost_to_composer()) app.focus = .composer;
            if (!q.focus_seen) q.clear_focus();
            if (recover_lines != 0) {
                if (q.hold.kind != .none) {
                    const hint = switch (q.hold.kind) {
                        .gap => "Queue history incomplete. Review last known text before sending",
                        .clear => "Clear unconfirmed. Unseen rows may be missing. " ++
                            "Review last known text",
                        .cancel => "Withdrawal unconfirmed. Check host history; recover saved text",
                        .send => "Delivery unconfirmed. Check host history; recover saved text",
                        .none => unreachable,
                    };
                    const key: titan.id.Key = .{ .text = session };
                    if (try queue_file.keyed_control(ctx, @src(), key, hint, "queue_review")) {
                        if (app.composer.editing == .none) {
                            app.composer.restore(app.gpa, &q.hold.bytes, &q.hold.continuing);
                            if (q.hold.bytes.items.len == 0) q.hold.kind = .none;
                        }
                        ctx.refresh(@src());
                    }
                } else if (try queue_file.keyed_control(
                    ctx,
                    @src(),
                    .{ .text = session },
                    "Restore more text",
                    "queue_restore",
                )) {
                    if (app.composer.editing == .none) {
                        app.composer.restore(app.gpa, &q.recovered, &q.continuation);
                    }
                    ctx.refresh(@src());
                }
            }
            if (q.next_send(app.turn_running())) |row| {
                if (popup == .none and app.composer.editing == .none and
                    !app.command_running() and !app.turn_start_blocked(session))
                    app.ask(.{ .queue_action = .{
                        .source = .local,
                        .key = q.keys[row],
                        .kind = .start,
                    } });
            }
        }
        if (late) |pts| {
            const hint = if (std.mem.eql(u8, pts.session.text(), session))
                "No answer for the prompt yet. Stop the wait and put its text in the draft"
            else
                "No answer for a prompt of another session. Stop the wait and keep its text";
            const key: titan.id.Key = .{ .text = session };
            if (try queue_file.keyed_control(ctx, @src(), key, hint, "prompt_leave_wait"))
                app.ask(.leave_late_prompt);
        }
        if (queue_column) |box| box.end(ctx);
        if (queue_row) |box| box.end(ctx);
        if (finding and !app.view.find.shown) app.focus = app.view.find.saved_pane;
        if (flow) |box| {
            box.end(ctx);
            if (center.notice) try app.draw_notice(ctx, center);
            if (pixels and app.host_status.height(ctx) > 0) {
                var host_tree = elements.open(ctx);
                const host_row = try host_tree.begin(
                    ctx,
                    div().at(@src()).w(.grow).justify_center(),
                );
                const host_area = try host_row.begin_and_close(ctx, div().at(@src())
                    .flex_col().w(.{ .fixed = width }));
                host_tree.close();
                try app.host_status.draw(ctx);
                if (ctx.find_tag("host_restart")) |restart_id| {
                    try titan.Tooltip.new(restart_id)
                        .text("ymir --host-stop")
                        .side(.above)
                        .show(ctx);
                }
                host_area.end(ctx);
                host_row.end(ctx);
            }
            if (center.status_lines > 0) try app.draw_status(ctx, center);
        }
        const anchored_popup = popup == .palette and
            (app.palette.level == .models or app.palette.level == .access) and
            pixels and app.popup_style == .modal;
        const card_above = popup == .card and pixels and app.popup_style == .modal;
        if (popup != .none and !above and !anchored_popup and !card_above) try app.draw_popup(ctx, popup, card_row);
        // The menu, the file list, the dialog card and the grammar notice float above the
        // composer: its box is their parent.
        var composer_tree = elements.open(ctx);
        const composer_row = try composer_tree.begin(ctx, div().at(@src()).w(.grow)
            .justify_center().pb(if (pixels) .lg else .none));
        const composer_area = try composer_row.begin_and_close(ctx, div().at(@src())
            .tag("composer_area").flex_col().w(.{ .fixed = width }));
        composer_tree.close();
        const caret_menu = above and popup == .menu and app.popup_style == .modal and
            ctx.metrics.unit == .pixel;
        if (pixels) {
            try app.draw_exited_strip(ctx);
        }
        if (pixels and app.current() != null and app.continuation.active()) {
            const can_run = app.continuation.ready(app.agent_exited, app.switching);
            if (try app.continuation.draw(ctx, width, can_run)) |op| {
                app.ask(.{ .continue_command = op });
            }
        }
        if ((above or card_above) and !caret_menu and !anchored_popup) try app.draw_popup(ctx, popup, card_row);
        if (app.status.update_mode_highlight(ctx.now_ms)) |wake_ms| {
            ctx.wake_at(wake_ms, @src());
        }
        var pointer_drop_at_end: ?usize = null;
        const before_drop_len = app.composer.len;
        if (pixels and app.composer.caret == app.composer.len) {
            for (ctx.frame_events(), 0..) |event, ev_idx| {
                if (!event.handled and event.data == .drop and event.data.drop.source == .pointer) {
                    pointer_drop_at_end = ev_idx;
                    break;
                }
            }
        }
        app.sync_mention_subagents();
        app.composer.triggers = app.client_settings.triggers;
        app.composer.mention_popup_start = if (app.mention.visible() or
            (app.mention.active and !app.mention.dismissed))
            app.mention.start
        else
            null;
        const renaming = app.side.rename.take_drawn();
        app.composer.wall_ms = app.wall_ms;
        const queue_row_focused = app.pending.focus_seen or (local != null and local.?.focus_seen);
        const typed = try app.composer.draw(app.gpa, ctx, .{
            .allow_drop = popup == .none and !app.attach_blocked(),
            .can_find_files = app.current() != null,
            .project_draft = pixels and app.current() == null,
            .focused = app.focus == .composer and !queue_row_focused and !app.dialog_open() and
                !renaming and !app.view.find.shown and !app.diff.body.comment_open and
                !app.files.body.comment_open and
                (popup == .none or (above and popup != .palette) or
                    (popup == .card and !app.card.armed and !app.card.ask.active() and
                        card_row != null and
                        app.timeline.row(card_row.?).detail.request.kind == .confirm)),
            .menu_holds_focus = app.context_menu_open(),
            .timeline = &app.timeline,
            .height = center.prompt_height,
            .visible_lines = center.visible_lines,
            .status = &app.status,
            .width = width,
            .running = app.turn_running(),
            .stopping = stopping,
            .word_edit_mode = switch (app.client_settings.word_edit_mode) {
                .granular => .granular,
                .default => .default,
            },
        });
        if (pointer_drop_at_end) |ev_idx| {
            if (ctx.frame_events()[ev_idx].handled and
                app.composer.len > before_drop_len and
                app.composer.caret == app.composer.len and
                app.composer.bytes[app.composer.len - 1] == ' ' and
                app.composer.images.has_chip(app.composer.text()[before_drop_len..]))
            {
                app.composer.bytes[app.composer.len - 1] = '\n';
                ctx.refresh(@src());
            }
        }
        // The model and access pickers need the chip IDs declared by the composer footer.
        if (anchored_popup or (caret_menu and typed.focused)) try app.draw_popup(ctx, popup, card_row);
        composer_area.end(ctx);
        composer_row.end(ctx);
        switch (typed.action) {
            .none => {},
            .model, .access => {
                const has_session = app.current() != null;
                if (has_session or pixels) {
                    app.palette.open_footer(if (typed.action == .model) .model else .access);
                    if (typed.action == .model) {
                        app.ask(.palette_load);
                    }
                    ctx.refresh(@src());
                }
            },
            .mic => app.composer.mic_clicked = true,
            .mic_cancel => app.composer.mic_cancel_clicked = true,
            .pick_files => if (!app.attach_blocked()) {
                app.composer.pick_files = true;
            },
            .send => try app.ask_submit(ctx, .queue),
            .steer => try app.ask_submit(ctx, .steer),
            .stop => if (!stopping) {
                // One abort per Stop: Stop is off until the run ends or the wait passes.
                app.set_active_stopping_ms(@max(ctx.now_ms, 1));
                app.ask(.interrupt);
                ctx.refresh(@src());
            },
        }
        if (typed.cancel_edit and app.composer.editing != .none) {
            if (app.remote_edit.active) {
                app.ask(.{ .queue_action = .{
                    .source = .remote,
                    .key = .none,
                    .kind = .cancel_edit,
                } });
            } else {
                app.composer.end_edit();
            }
            ctx.refresh(@src());
        }
        if (typed.activated_chip) |chip| app.activate_composer_chip(ctx, chip);
        if (typed.focused) app.focus = .composer;
        if (typed.submitted) |mode| try app.ask_submit(ctx, mode);
        if (app.composer.editing == .none) {
            try app.follow_menu(ctx);
            try app.follow_mention(ctx);
        }
        if (!pixels and center.status_lines > 0) try app.draw_status(ctx, center);
        if (pixels) titan.column_end(ctx);
        frame_layout.card_end(ctx);
    }

    /// The status row's width in the window: the composer card's, inset 12 px on each side.
    fn status_width(app: *const App, ctx: *const Context, center_width: f32) f32 {
        const column = app.column_width();
        const card = composer_file.Composer.card_width(&ctx.metrics, center_width, column);
        return @max(0, card - 24 * ctx.metrics.line / 20);
    }

    /// The notice line above the status row: aligned with the row, its close at the right.
    fn draw_notice(app: *App, ctx: *Context, center: Center) Error!void {
        const width = app.status_width(ctx, center.width);
        const row = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).w(.grow)
            .justify_center());
        defer row.end(ctx);
        const column = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .tag("notice_row").flex_col().w(.{ .fixed = width }));
        defer column.end(ctx);
        const link = app.rebuild.log_link(&app.composer);
        if (try app.composer.draw_notice(ctx, width, link)) app.rebuild.open_log();
    }

    fn draw_status(app: *App, ctx: *Context, center: Center) Error!void {
        const button = app.skills_button();
        const eligible = ctx.metrics.unit == .pixel and
            (center.popup == .none or center.popup == .skills);
        const availability: ?status_file.StatusMore.Skills = if (!eligible)
            null
        else if (button != null)
            .ready
        else if (app.current() != null and !app.palette.loaded and !app.palette.skill_rows)
            .loading
        else
            .empty;
        const pixels = ctx.metrics.unit == .pixel;
        var width = center.width;
        var row: ?elements.Tree = null;
        if (pixels) {
            width = app.status_width(ctx, width);
            row = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).w(.grow)
                .justify_center());
        }
        defer if (row) |box| box.end(ctx);
        app.status.compact_blocked = app.command_running() or
            app.timeline.running_compactions > 0 or app.switching;
        app.status.held_suppressed = app.agent_exited or app.switching;
        if (app.current()) |id| if (app.find_session(id)) |index| {
            app.status.held_count = app.sessions.items[index].held_mail;
        };
        if (pixels) app.set_status_facts();
        const action = try app.status.draw_format(
            ctx,
            app.turn_running(),
            button,
            width,
            availability,
            app.status_format.value(),
        );
        if (row) |box| {
            const customizer = &app.status.customizer;
            try customizer.draw(ctx, box.id, app.status_format.value());
            if (customizer.take()) |layout| app.status_format.set_zones(&layout);
        }
        switch (action) {
            .none => {},
            .opened => {
                app.skills.close();
                app.focus = .composer;
                if (app.current() != null and app.palette_load.commands_failed and
                    !app.palette_load.in_flight())
                {
                    app.ask(.palette_load);
                }
            },
            .closed => app.skills.close(),
            .skills => app.toggle_skills(ctx),
            .subscription, .profiler => unreachable,
            .compact => _ = app.compact_now(ctx.now_ms),
            .compress => {
                app.toasts.push(
                    .info,
                    "The context is compressed on the next request",
                    ctx.now_ms +| toasts_file.ERROR_MS,
                );
                app.ask(.compress);
            },
            .held_continue => app.continue_held(ctx),
            .held_open => if (app.current()) |id| {
                if (app.held_mail.start(id)) app.ask(.held_open);
                ctx.refresh(@src());
            },
        }
        if (availability) |more| {
            try app.draw_more(ctx, action, more, if (button) |b| b.loaded else 0);
        }
    }

    /// What the row's branch, host, plan and workflow fields show.
    fn set_status_facts(app: *App) void {
        const facts = &app.status.facts;
        facts.* = .{};
        if (app.git.has_repo) facts.set(.branch, app.git.branch());
        facts.set(.host, switch (app.host_status.state) {
            .hidden, .online => "Host connected",
            .starting => "Host starting",
            .failed, .retrying => "Host offline",
            .stale => "Host outdated",
            .incompatible => "Host incompatible",
            .stopping => "Host restarting",
            .observing => "Read-only",
        });
        if (app.plan.cached(app.plan.shown)) |plan| {
            if (plan.state == .open) facts.set(.plan, plan.title);
        }
        const count = app.subagents.count;
        for (app.subagents.meta[0..count], app.subagents.states[0..count]) |*meta, state| {
            if (!state.is_live() or !workflow_opening.is_workflow(meta)) continue;
            const name = meta.workflow_name.get();
            facts.set(.workflow, if (name.len > 0) name else "Workflow");
            break;
        }
    }

    /// Gives the held mail to the open session; the notice hides until the host's next count.
    fn continue_held(app: *App, ctx: *Context) void {
        app.held_mail.sent = @intCast(app.status.held_count);
        app.status.held_count = 0;
        if (app.current()) |id| _ = app.set_held_mail(id, 0);
        app.ask(.held_continue);
        ctx.refresh(@src());
    }

    /// The dialog belongs to the open session: a switch closes it.
    fn draw_held_mail(app: *App, ctx: *Context) Error!void {
        const id = app.current() orelse "";
        if (app.held_mail.open and !std.mem.eql(u8, id, app.held_mail.session())) {
            app.held_mail.close();
        }
        const name = if (app.find_session(id)) |index| app.session_title(index) else id;
        switch (try app.held_mail.draw(ctx, name)) {
            .none => {},
            .resume_session => app.continue_held(ctx),
        }
    }

    fn draw_more(
        app: *App,
        ctx: *Context,
        action: status_file.StatusMore.Action,
        availability: status_file.StatusMore.Skills,
        loaded: u32,
    ) Error!void {
        const menu = &app.status.more;
        if (action == .opened or menu.requested or menu.card != .none) {
            if (try menu.draw_bar(
                ctx,
                app.status.row_id,
                availability,
                loaded,
                &app.skills,
                &app.palette,
            )) |choice| switch (choice) {
                .skill => |skill| try app.skills_choice(ctx, skill),
                .subscription => app.open_subscription_settings(ctx),
                .profiler => app.open_profiler(ctx),
            };
        }
    }

    pub fn local_queue(app: *App) ?*queue_file.Queue {
        return app.queues.find(app.current() orelse return null);
    }

    fn queue_keys(app: *App, ctx: *Context) void {
        const local_q = app.local_queue();
        if (local_q == null and app.composer.editing == .none) return;
        for (ctx.frame_events()) |*event| {
            if (event.handled or event.data != .key) continue;
            const key = event.data.key;
            if (key.action != .press) continue;
            if (app.composer.editing != .none) {
                if (key.code != .escape or !key.mods.is_none()) continue;
                if (app.remote_edit.active) {
                    app.ask(.{ .queue_action = .{
                        .source = .remote,
                        .key = .none,
                        .kind = .cancel_edit,
                    } });
                } else {
                    app.composer.end_edit();
                }
            } else if (local_q != null and local_q.?.count != 0 and
                key.code == .up and key.mods.eql(.{ .alt = true }))
            {
                const q = local_q.?;
                if (q.count - 1 >= q.shown()) q.all = true;
                app.ask(.{ .queue_action = .{
                    .source = .local,
                    .key = q.keys[q.count - 1],
                    .kind = .edit,
                } });
            } else if (local_q != null and local_q.?.count != 0 and
                key.code == .enter and key.mods.shift)
            {
                const q = local_q.?;
                var mods = key.mods;
                mods.shift = false;
                if (!mods.is_command()) continue;
                if (std.mem.trim(u8, app.composer.text(), " \t\r\n").len != 0) continue;
                app.ask(.{ .queue_action = .{
                    .source = .local,
                    .key = q.keys[0],
                    .kind = .send,
                } });
            } else continue;
            ctx.handle(event, @src());
            ctx.refresh(@src());
        }
    }

    /// The `/` menu shows over the composer of an open session.
    fn menu_shown(app: *const App) bool {
        if (app.focus != .composer or app.current() == null) return false;
        return app.menu.visible(&app.palette, &app.status);
    }

    /// A right-click menu of the sidebar, the timeline, the files pane or a subagent tab is open:
    /// it holds the key focus, so the composer does not take it back each frame.
    fn context_menu_open(app: *const App) bool {
        return app.side.ctx_menu.open or app.side.target_menu.open or app.view.ctx_menu.open or
            app.subagent_view.ctx_menu.open or app.files.menu != null or
            app.diff.launcher == .subagent;
    }

    /// A window, a dialog or the More menu is open: it owns the keys.
    fn dialog_open(app: *const App) bool {
        return app.settings_window.shown or app.usage_page.shown or app.profiler.open or
            app.workflows.open or
            app.layout_dialog.open or app.quit_dialog.open or app.cleanup.open or
            app.end_session.open or app.held_mail.open or app.drafts_dialog.open or
            app.quick_switcher.shown or app.files.finder_shown or
            app.status.more.card != .none;
    }

    /// Whether the open session draws its timeline where the user can read it.
    pub fn chat_in_view(app: *const App) bool {
        return !app.chat_covered and !app.panel_maxed and !app.dialog_open() and
            app.active_subagent_tab() == null;
    }

    /// The one rule for the keys of an overlay (a dialog, a menu or a popup). It has them while
    /// it is open. When the last one closes, the panel gets them back if it had them, else the
    /// prompt: the sidebar, the timeline and the chrome take no text, and the press that opened
    /// the overlay possibly moved the focus there. An action that moved the focus itself wins.
    fn settle_overlay_focus(app: *App, ctx: *Context) void {
        const open = app.dialog_open() or app.palette.shown or app.skills.shown or
            app.diff.launcher != .closed or app.crumb_menu.anchor != .none or
            app.context_menu_open();
        const before = app.overlay_pane orelse {
            if (open) app.overlay_pane = app.focus;
            return;
        };
        if (open) return;
        app.overlay_pane = null;
        if (app.focus != before or before == .diff_view) return;
        // Copy and Quote read a selection of the timeline while the timeline has the keys. A side
        // that covers the chat keeps them.
        if (before == .timeline and app.view.selection.anchor != null) return;
        if (app.chat_covered) return;
        app.focus = .composer;
        ctx.refresh(@src());
    }

    /// The keys go to what the user sees. A side that takes the room of the chat card also takes
    /// its keys; an action that then gives the keys to the chat shows the chat again.
    fn settle_covered_chat(app: *App, ctx: *Context) void {
        const was_covered = app.chat_covered;
        app.chat_covered = app.dock_placed.cards.center <= 0 and !app.panel_maxed;
        if (!app.chat_covered) return;
        if (app.focus != .composer and app.focus != .timeline) return;
        if (was_covered) {
            app.panels.toggle(if (app.panels.drawn(.right)) .right else .left);
        } else {
            app.focus = if (app.panels.drawn(.right)) .diff_view else .sidebar;
        }
        ctx.refresh(@src());
    }

    /// The tab stops outside the timeline, the prompt and the right panel.
    fn collect_chrome_stops(app: *App, ctx: *const Context) void {
        app.chrome_stop_count = 0;
        if (ctx.metrics.unit != .pixel or ctx.tabs.trap_count > 0) return;
        const prompt = ctx.find_tag("prompt") orelse .none;
        for (ctx.tabs.stops.items) |stop| {
            if (app.chrome_stop_count == CHROME_STOPS_MAX) return;
            const box = ctx.box_of(stop.id) orelse continue;
            const center: titan.metrics.Point = .{
                .x = box.x + box.width / 2,
                .y = box.y + box.height / 2,
            };
            if (stop.id == prompt) continue;
            const chips = app.composer.chip_targets[0..app.composer.chip_target_count];
            const chip = for (chips) |target| {
                if (target.id == stop.id) break true;
            } else false;
            if (chip) continue;
            const in_pane = for ([_]Pane{ .timeline, .diff_view }) |pane| {
                const pane_box = ctx.box_of(app.pane_ids.get(pane)) orelse continue;
                if (pane_box.contains(center)) break true;
            } else false;
            if (in_pane) continue;
            app.chrome_stops[app.chrome_stop_count] = stop.id;
            app.chrome_stop_count += 1;
        }
    }

    /// The chrome control after `from`; null: the walk is at its end.
    fn next_chrome_stop(app: *const App, from: titan.Id) ?titan.Id {
        const stops = app.chrome_stops[0..app.chrome_stop_count];
        const at = std.mem.findScalar(titan.Id, stops, from) orelse return null;
        return if (at + 1 < stops.len) stops[at + 1] else null;
    }

    /// The `/` menu's keys, before the composer's.
    fn menu_keys(app: *App, ctx: *Context) Error!void {
        if (app.current() == null) return;
        app.menu.triggers = app.client_settings.triggers;
        const text_now = app.composer.text();
        const choice = app.menu.take_keys(ctx, &app.palette, &app.status, text_now) orelse return;
        try app.menu_choice(ctx, choice);
    }

    /// The menu follows the composer's new text; the keys that waited for it act. A `/` word
    /// asks for the lists of the session once.
    fn follow_menu(app: *App, ctx: *Context) Error!void {
        const was_active = app.menu.active;
        app.menu.triggers = app.client_settings.triggers;
        if (app.menu.follow(app.composer.text(), app.composer.caret)) ctx.refresh(@src());
        if (app.current() == null) return;
        if (!was_active and app.menu.active and !app.palette.loaded) app.ask(.palette_load);
        if (app.menu.take_pending(&app.palette, &app.status)) |choice| {
            try app.menu_choice(ctx, choice);
        }
    }

    /// Slash completion puts a command or skill in the composer as one undo step.
    fn menu_choice(app: *App, ctx: *Context, choice: slash_menu_file.Choice) Error!void {
        ctx.refresh(@src());
        const action = switch (choice) {
            .submit => return try app.ask_submit(ctx, .queue),
            .row => |action| action,
        };
        switch (action) {
            .builtin, .insert => {
                const name = switch (action) {
                    .builtin => |builtin| @tagName(builtin),
                    .insert => |index| app.palette.text(app.palette.entries.items[index].name),
                    else => unreachable,
                };
                var edit: mention_file.Edit = .{ .count = 1 };
                const part = &edit.parts[0];
                part.* = .{ .start = 0, .end = app.composer.len };
                const value = std.mem.print(&part.bytes, "/{s} ", .{name}) catch unreachable;
                part.len = @intCast(value.len);
                edit.caret = part.len;
                // A `$` token goes and the skill opens the text (src/trigger/trigger.odin:194).
                if (app.menu.trigger == .skill or app.menu.trigger == .workflow) {
                    const prompt = app.composer.text();
                    const caret = app.composer.caret;
                    edit = slash_menu_file.skill_edit(prompt, app.menu.start, caret, value);
                }
                try app.composer.apply(app.gpa, edit, ctx.now_ms);
                app.focus = .composer;
            },
            .settings, .themes, .grammars, .open, .chosen, .models, .page, .usage => unreachable,
            .toggle_changes, .compact, .copy_session_path => unreachable,
            .manage_skills, .skills_menu, .session => unreachable,
        }
        _ = app.menu.follow(app.composer.text(), app.composer.caret_to orelse app.composer.caret);
    }

    /// The lines a popup takes in the frame flow.
    fn popup_lines(app: *const App, popup: Popup, card_row: ?u32) u16 {
        return switch (popup) {
            .none => 0,
            .card => app.card.frame_lines(app.timeline.row(card_row.?)),
            .grammars => app.grammars.frame_lines(),
            .palette => app.palette.frame_lines(&app.status),
            .menu => app.menu.frame_lines(&app.palette, &app.status),
            .mention => app.mention.frame_lines(),
            .skills => app.skills.frame_lines(&app.palette),
        };
    }

    /// The popup in a layer (`modal`) or in a bordered box of the flow (`flow`).
    fn draw_popup(app: *App, ctx: *Context, popup: Popup, card_row: ?u32) Error!void {
        if (popup == .card and (card_row == null or card_row.? >= app.timeline.row_count())) {
            ctx.redo_frame(@src());
            return;
        }
        if (popup == .palette and ctx.metrics.unit == .pixel and app.popup_style == .modal) {
            if (app.palette.level == .models) {
                if (try app.palette.draw_model_popup(ctx, &app.status)) |action| {
                    try app.palette_action(ctx, action);
                }
                return;
            }
            if (app.palette.level == .access) {
                if (try app.palette.draw_access_popup(ctx, &app.status)) |action| {
                    try app.palette_action(ctx, action);
                }
                return;
            }
        }
        if (popup == .skills and ctx.metrics.unit == .pixel and app.popup_style == .modal) {
            const id = ctx.find_tag("status_skills") orelse ctx.find_tag("status_more") orelse {
                app.skills.close();
                return;
            };
            const chip = ctx.box_of(id) orelse {
                ctx.refresh(@src());
                return;
            };
            const status = ctx.box_of(app.status.row_id) orelse return;
            if (try app.skills.draw_anchored(ctx, &app.palette, chip, status)) |choice| {
                try app.skills_choice(ctx, choice);
            }
            return;
        }
        const overlay = titan.Overlay.new();
        var options: titan.Overlay = switch (popup) {
            .none => return,
            .grammars => if (app.grammars.notice())
                overlay.layer(.menu).placement(.above)
            else
                overlay.layer(.modal).placement(.center),
            .card => if (ctx.metrics.unit == .pixel)
                overlay.layer(.modal).placement(.above)
            else
                overlay.layer(.modal).placement(.center),
            .palette => if (app.palette.from_footer)
                if (ctx.metrics.unit == .pixel and app.current() == null)
                    overlay.layer(.menu).placement(.center).trap(true)
                else
                    overlay.layer(.menu).placement(.above).trap(true)
            else
                overlay.layer(.modal).placement(.top),
            .menu, .mention, .skills => overlay.layer(.menu).placement(.above),
        };
        if (popup == .menu and ctx.metrics.unit == .pixel and app.popup_style == .modal) {
            app.menu.place(ctx, &app.palette, &app.status, &options);
        }
        if (popup == .mention and ctx.metrics.unit == .pixel and app.popup_style == .modal) {
            if (app.mention.caret_origin(ctx)) |origin| {
                options.spec.origin = origin;
                options.spec.card.radius = .card;
                options.spec.card.fill = .surface;
                options.spec.card.border_color = .focus;
            }
        }
        if (popup == .card and ctx.metrics.unit == .pixel and app.popup_style == .modal) {
            options.spec.card.fill = .input;
            options.spec.card.padding = .md;
            options.spec.card.border_color = .focus;
            if (ctx.find_tag("composer_area")) |area_id| {
                if (ctx.box_of(area_id)) |box| {
                    if (box.width > 0) options.spec.card.width = .{ .fixed = box.width };
                }
            }
        }
        const command = popup == .palette and app.window_command(ctx);
        if (command) palette_file.Palette.place_command(ctx, &options);
        options.spec.card.tag = @tagName(popup);
        const card_id = switch (app.popup_style) {
            .modal => try options.begin(ctx, @src()),
            .flow => flow: {
                var card = options.spec.card;
                card.width = .grow;
                break :flow try titan.box_begin(ctx, @src(), card);
            },
        };
        if (popup == .skills) app.skills_card = card_id;
        switch (popup) {
            .none => unreachable,
            .card => {
                const view = app.timeline.row(card_row.?);
                var sources: @import("pages/chat/ask/ask_card.zig").Sources = .{
                    .gpa = app.gpa,
                    .session = app.current(),
                    .paths = &app.paths,
                    .timeline = &app.timeline,
                    .io = app.composer.image_io,
                    .cwd = app.project_root(),
                    .tz_offset_s = app.tz_offset_s,
                    .local_time = app.local_time,
                };
                const answer = try app.card.draw(ctx, view, &sources);
                if (sources.open) |target| app.open_source(ctx, target);
                if (sources.goto) |hit| {
                    app.view.goto(ctx, &app.timeline, hit.row, hit.lo, hit.hi, hit.in_output);
                }
                if (answer) |respond| app.respond_card(respond);
            },
            .grammars => {
                if (try app.grammars.draw(ctx)) |answer| app.grammar_answer(answer);
            },
            .palette => {
                const choice = if (command)
                    try app.palette.draw_command(app, ctx)
                else
                    try app.palette.draw(ctx, &app.status);
                if (choice) |action| try app.palette_action(ctx, action);
                try app.apply_palette_hooks(ctx);
            },
            .menu => if (try app.menu.draw(ctx, &app.palette, &app.status)) |choice| {
                try app.menu_choice(ctx, choice);
            },
            .mention => try app.mention.draw(ctx),
            .skills => {
                if (try app.skills.draw(
                    ctx,
                    &app.palette,
                )) |choice| try app.skills_choice(ctx, choice);
            },
        }
        switch (app.popup_style) {
            .modal => titan.Overlay.end(ctx),
            .flow => titan.box_end(ctx),
        }
    }

    /// The terminal's focus: the spinner turns only while the terminal has it.
    fn track_focus(app: *App, ctx: *Context) void {
        for (ctx.frame_events()) |event| {
            switch (event.data) {
                .focus_gained => {
                    app.status.terminal_focused = true;
                    if (ctx.now_ms > 0 and app.panels.shown(.right) and
                        app.diff.source == .git and app.current() != null and
                        (app.diff_focus_refresh_ms == 0 or
                            ctx.now_ms >= app.diff_focus_refresh_ms + 250))
                    {
                        app.diff_pending = true;
                        app.diff_focus_refresh_ms = ctx.now_ms;
                    }
                },
                .focus_lost => app.status.terminal_focused = false,
                else => {},
            }
        }
    }

    /// A left press on a pane of the last frame, among the events from `start` to `end`, gives
    /// the pane the keys. The press stays in the list: the pane's elements take it too (a
    /// sidebar row, a timeline row, the composer's caret). A layer over the pane (a popup)
    /// keeps it.
    fn pointer_focus(app: *App, ctx: *Context, start: u32, end: u32) void {
        assert(start <= end);
        assert(end <= ctx.frame_events().len);
        for (ctx.frame_events()[start..end]) |event| {
            if (event.handled) continue;
            const mouse = switch (event.data) {
                .mouse => |mouse| mouse,
                else => continue,
            };
            if (mouse.button != .left or mouse.action != .press) continue;
            for (std.enums.values(Pane)) |pane| {
                const id = app.pane_ids.get(pane);
                if (id == .none) continue;
                const target = ctx.target_of(id) orelse continue;
                if (ctx.match_point(mouse.position, target) != .yes) continue;
                app.focus = pane;
                break;
            }
        }
    }

    /// The index of the frame's first key or paste that no element took, or the event count.
    fn first_key(ctx: *Context) u32 {
        for (ctx.frame_events(), 0..) |event, index| {
            if (event.handled) continue;
            switch (event.data) {
                .key, .paste => return @intCast(index),
                else => {},
            }
        }
        return @intCast(ctx.frame_events().len);
    }

    /// Syncs current-session subagent display titles and role icons into the composer and `@`
    /// popup (reference: src/gui/app_subagent_refs.odin:61-100).
    fn sync_mention_subagents(app: *App) void {
        var roster: mention_file.SubagentRoster = .{};
        const count = @min(app.subagent_count(), mention_file.SUBAGENTS_MAX);
        for (0..count) |i| {
            const idx: u32 = @intCast(i);
            var title_buf: [subagent_activity.DISPLAY_TITLE_BUF_MAX]u8 = undefined;
            const title = app.subagent_display_title(idx, &title_buf);
            const meta = &app.subagents.meta[idx];
            const role_icon = subagent_activity.subagent_role_icon(meta.role, meta.specialty);
            const role_tag: []const u8 = if (meta.specialty == .review)
                "reviewer"
            else if (meta.role != .unknown)
                meta.role.tag()
            else
                "subagent";
            roster.add(app.subagents.session_id(idx), title, role_tag, role_icon);
        }
        app.composer.subagents = roster;
        app.mention.subagents = roster;
        var sessions: mention_file.SessionRoster = .{};
        const scount = @min(app.session_count(), mention_file.SESSIONS_MAX);
        for (0..scount) |i| {
            const idx: u32 = @intCast(i);
            const p = app.sessions.items[idx].project;
            const proj_name: []const u8 = if (p < app.side.project_count) blk: {
                const proj = &app.side.projects[p];
                if (proj.name.len > 0) break :blk proj.name.get();
                const root = proj.cwd.get();
                if (root.len > 0) break :blk std.fs.path.basename(root);
                break :blk "";
            } else "";
            sessions.add(app.session_id(idx), app.session_title(idx), proj_name);
        }
        app.mention.sessions = sessions;
    }
    /// Records 1-based line numbers from a `x-ymir/symbols/find` answer.
    pub fn record_symbols(app: *App, symbols: []const wire.Symbol) void {
        for (symbols) |sym| {
            if (sym.line <= 0 or sym.line > std.math.maxInt(u32)) continue;
            app.symbol_lines.put(sym.path, sym.name, @intCast(sym.line));
        }
    }

    fn lookup_symbol_line(app: *const App, path_name: []const u8, sym_name: []const u8) ?u32 {
        if (app.mention.symbol_line(path_name, sym_name)) |line| return line;
        return app.symbol_lines.find(path_name, sym_name);
    }

    /// Opens `raw_path` in the Files view, optionally revealing 1-based `line`.
    pub fn open_chip_file(
        app: *App,
        ctx: ?*Context,
        raw_path: []const u8,
        line: ?u32,
    ) void {
        const rel = ymir_client.diff.relative_path(raw_path, app.project_root());
        if (rel.len == 0 or rel.len > markdown.SourceTarget.PATH_BYTES_MAX) return;
        if (app.files.open_path()) |open_p| {
            if (std.mem.eql(u8, open_p, rel) and app.files.preview == .ready) {
                app.files.reveal_line = line;
                app.files.pulse_row = if (line) |l| if (l > 0) l - 1 else null else null;
                app.files.active_line = app.files.pulse_row;
                app.files.pulse_pending = line != null;
                if (line != null) app.files.markdown.reset(.source);
                app.show_file();
                if (ctx) |c| c.refresh(@src());
                return;
            }
        }
        if (app.files.open(.{ .path = rel, .line = line })) {
            app.show_file();
            if (ctx) |c| c.refresh(@src());
        }
    }

    /// Re-resolves and activates a composer file, symbol, or subagent chip
    /// (reference: src/gui/app_mention_chips.odin:142-150, app_subagent_refs.odin:254-278).
    fn activate_composer_chip(
        app: *App,
        ctx: *Context,
        chip: composer_file.ActivatedChip,
    ) void {
        const draft = app.composer.text();
        if (chip.start >= chip.end or chip.end > draft.len) return;
        const tok = draft[chip.start..chip.end];
        switch (chip.kind) {
            .file => {
                const path = mention_file.file_chip_path(tok, &app.composer.triggers) orelse return;
                app.open_chip_file(ctx, path, null);
            },
            .symbol => {
                const ref = mention_file.symbol_chip_ref(tok, &app.composer.triggers) orelse return;
                const rel = ymir_client.diff.relative_path(ref.path, app.project_root());
                if (app.lookup_symbol_line(rel, ref.symbol) orelse
                    app.lookup_symbol_line(ref.path, ref.symbol)) |line|
                {
                    app.open_chip_file(ctx, ref.path, line);
                    return;
                }
                if (app.current() != null and rel.len <= mention_file.PATH_BYTES_MAX and
                    ref.symbol.len <= mention_file.QUERY_BYTES_MAX)
                {
                    var nav: PendingSymbolNav = .{};
                    @memcpy(nav.path_bytes[0..rel.len], rel);
                    nav.path_len = @intCast(rel.len);
                    @memcpy(nav.symbol_bytes[0..ref.symbol.len], ref.symbol);
                    nav.symbol_len = @intCast(ref.symbol.len);
                    app.pending_symbol_nav = nav;
                    app.ask(.find_symbol_nav);
                    ctx.refresh(@src());
                    return;
                }
                app.open_chip_file(ctx, ref.path, null);
            },
            .subagent => {
                const wid = mention_file.subagent_chip_id(tok, &app.composer.triggers) orelse
                    return;
                var match_idx: ?u32 = null;
                for (0..app.subagent_count()) |i| {
                    const idx: u32 = @intCast(i);
                    if (!std.mem.eql(u8, app.subagents.session_id(idx), wid)) continue;
                    if (match_idx != null) return;
                    match_idx = idx;
                }
                const target = match_idx orelse return;
                app.open_subagent(target);
                ctx.refresh(@src());
            },
            else => {},
        }
    }

    /// The `@` popup's keys, before the composer's.
    fn mention_keys(app: *App, ctx: *Context) Error!void {
        app.sync_mention_subagents();
        app.mention.triggers = app.client_settings.triggers;
        const text_now = app.composer.text();
        const choice = app.mention.take_keys(ctx, text_now, app.composer.caret) orelse return;
        try app.mention_choice(ctx, choice);
    }

    /// The popup follows the composer's new text and caret; the keys that waited for it act. A
    /// new path asks the server for the files, a new selector for the declarations.
    fn follow_mention(app: *App, ctx: *Context) Error!void {
        const was_visible = app.mention.visible();
        app.sync_mention_subagents();
        app.mention.triggers = app.client_settings.triggers;
        const text_now = app.composer.text();
        const caret = app.composer.caret;
        if (app.mention.follow(text_now, caret) and app.current() != null) {
            app.ask(if (app.mention.in_selector) .find_symbols else .find_files);
        }
        if (app.mention.visible() != was_visible) ctx.refresh(@src());
        const choice = app.mention.take_pending(text_now, caret) orelse return;
        try app.mention_choice(ctx, choice);
    }

    /// A row of the popup changes the text as one undo step; Enter with no row sends it.
    fn mention_choice(app: *App, ctx: *Context, choice: mention_file.Choice) Error!void {
        ctx.refresh(@src());
        switch (choice) {
            .submit => try app.ask_submit(ctx, .queue),
            .edit => |edit| try app.composer.apply(app.gpa, edit, ctx.now_ms),
        }
    }

    pub fn open_settings_window(app: *App, ctx: *Context) void {
        app.show_settings_window(ctx, null);
    }

    /// The sidebar gear closes Settings or returns to its last page.
    pub fn toggle_settings_window(app: *App, ctx: *Context) void {
        if (ctx.metrics.unit != .pixel) return app.open_settings_window(ctx);
        if (app.settings_window.shown) {
            app.settings_window.close(ctx, &app.palette);
            return;
        }
        const previous = app.settings_window.schema_page;
        app.open_settings_window(ctx);
        if (app.settings_window.shown) app.settings_window.schema_page = previous;
    }

    fn draw_settings(app: *App, ctx: *Context) Error!void {
        const rich_before = app.view.chat_rich_blocks;
        var motion: settings_file.Motion = .{
            .enabled = ctx.reduce_motion,
            .system_default = app.system_reduce_motion orelse false,
        };
        var subagent_opts: @import("pages/settings/SubagentProfiles.zig").PageOptions = .{
            .subagents_max = app.subagents_max,
            .subagents_max_session = app.subagents_max_session,
            .subagents_extra = app.subagents_extra,
            .subagent_quota_confirm = app.subagent_quota_confirm,
            .subagents_cleanup_s = app.subagents_cleanup_s,
            .quit_subagents = app.quit_subagents,
            .prewalk = app.prewalk,
            .project_root = app.project_root(),
            .session_id = app.current() orelse "",
        };
        app.client_settings.subagent_bar_bottom = app.subagent_bar_bottom;
        const action = try app.settings_window.draw(
            app.gpa,
            ctx,
            &app.palette,
            &app.status,
            &app.view.chat_rich_blocks,
            &app.shadows,
            &motion,
            &app.status_format,
            &app.spacing,
            &app.fonts,
            &app.ui_font,
            &app.code_font,
            &app.window_themes,
            &app.subagent_profiles,
            &subagent_opts,
            &app.sandbox_view,
            &app.code_checks,
            &app.storage_page,
            &app.install_skills,
            &app.pulls,
            &app.client_settings,
            &app.contrast,
            &app.hidden_projects,
            &app.hidden_status,
            &app.auto_skills,
            &app.auto_skills_project,
            &app.toasts,
            app.current() != null,
        );
        app.subagent_bar_bottom = app.client_settings.subagent_bar_bottom;
        if (app.storage_page.take_prune_tools()) {
            app.toasts.push(
                .info,
                "Requested old tool output pruning",
                ctx.now_ms +| toasts_file.ERROR_MS,
            );
        }
        app.subagents_max = subagent_opts.subagents_max;
        app.subagents_max_session = subagent_opts.subagents_max_session;
        app.subagents_extra = subagent_opts.subagents_extra;
        app.subagent_quota_confirm = subagent_opts.subagent_quota_confirm;
        app.subagents_cleanup_s = subagent_opts.subagents_cleanup_s;
        app.quit_subagents = subagent_opts.quit_subagents;
        app.prewalk = subagent_opts.prewalk;
        if (motion.enabled != ctx.reduce_motion) {
            app.reduce_motion = motion.enabled;
            app.reduce_motion_changed = true;
            ctx.refresh(@src());
        }
        if (app.view.chat_rich_blocks != rich_before) app.chat_rich_blocks_changed = true;
        if (action) |chosen| try app.palette_action(ctx, chosen);
        if (app.settings_window.take_unhidden_project()) |cwd| {
            defer app.gpa.free(cwd);
            app.unhide_project(cwd) catch |err|
                app.toasts.push_error(@errorName(err), ctx.now_ms);
            ctx.refresh(@src());
        }
        if (app.intent == .open) {
            app.settings_window.reset();
            app.palette.close();
        }
    }

    /// Opens the standalone Usage screen and requests a fresh summary with current prices.
    pub fn open_usage_screen(
        app: *App,
        ctx: *Context,
        scope: ?ymir_client.wire.UsageScope,
    ) void {
        app.status.more.close();
        app.skills.close();
        app.palette.close();
        if (app.settings_window.shown and !app.settings_window.popped)
            app.settings_window.reset();
        app.usage_page.open(scope, ctx);
        if (app.usage_page.popped) app.select_page_tab(ctx, .usage);
        ctx.focus = .none;
        ctx.refresh(@src());
    }

    pub fn toggle_usage_screen(app: *App, ctx: *Context) void {
        if (app.usage_page.shown) {
            app.usage_page.close(ctx);
        } else {
            app.open_usage_screen(ctx, null);
        }
    }

    fn show_settings_window(
        app: *App,
        ctx: *Context,
        page: ?@import("pages/settings/settings_index.zig").Page,
    ) void {
        if (!app.usage_page.popped) app.usage_page.shown = false;
        app.palette.close();
        if (app.settings_window.popped) {
            if (page) |target| app.settings_window.open_page(target);
            app.select_page_tab(ctx, .settings);
        } else if (page) |target| {
            app.settings_window.open_page(target);
        } else app.settings_window.open();
        if (app.current() != null and !app.palette.loaded) app.ask(.palette_load);
        ctx.focus = .none;
        ctx.refresh(@src());
    }

    /// ⌘K: workspace actions, plus session actions when Main is open.
    pub fn open_command_palette(app: *App, ctx: *Context) void {
        app.palette.open_command();
        app.palette.workspace_actions_only = app.current() == null;
        app.palette.can_copy_session_path = app.session_path_len != 0;
        app.palette.can_install_skills = app.install_skills.available;
        if (!app.palette.workspace_actions_only and !app.palette.loaded) app.ask(.palette_load);
        ctx.refresh(@src());
    }

    /// Focuses a known project on Home Hub without creating a session or spawning a runner
    /// (lesson 128, lesson 134).
    pub fn focus_home_project(app: *App, ctx: *Context, index: u8) void {
        if (index >= app.side.project_count) return;
        const proj = &app.side.projects[index];
        if (proj.loose) {
            app.focus_home_no_project(ctx);
            return;
        }
        app.start_worktree.no_project = false;
        const root = proj.cwd.get();
        if (root.len > 0) app.set_project_root(root);
        if (proj.name.len > 0) {
            app.set_project(proj.name.get());
        } else if (root.len > 0) {
            app.set_project(std.fs.path.basename(root));
        }
        app.start_worktree.reset_project();
        ctx.refresh(@src());
    }

    /// Selects "No project" mode on Home Hub without creating a session or spawning a runner.
    pub fn focus_home_no_project(app: *App, ctx: *Context) void {
        app.start_worktree.cancel_start();
        app.start_worktree.no_project = true;
        app.start_worktree.open = false;
        app.start_worktree.base_picker_open = false;
        app.start_worktree.worktree_count = 0;
        app.start_worktree.branch_count = 0;
        app.start_worktree.mark_list_loaded();
        app.start_worktree.branches_state = .idle;
        app.start_worktree.error_len = 0;
        ctx.refresh(@src());
    }
    /// Leaves the open session (if any) and opens the Home Hub creation view with the draft
    /// composer focused. Creates no session and spawns no runner (lessons 128, 134).
    pub fn open_home_hub(app: *App, ctx: *Context) void {
        if (app.hub_refused(ctx)) return;
        if (app.current()) |cur| {
            const len = @min(cur.len, app.hub_left_session_bytes.len);
            @memcpy(app.hub_left_session_bytes[0..len], cur[0..len]);
            app.hub_left_session_len = @intCast(len);
            app.leave_session() catch |err| {
                app.hub_left_session_len = 0;
                app.composer.set_notice(.failure, "Could not leave session: {t}", .{err});
                ctx.refresh(@src());
                return;
            };
        }
        app.start_worktree.cancel_start();
        app.start_worktree.error_len = 0;
        app.start_worktree.focus_draft = true;
        if (!app.start_worktree.no_project and app.start_worktree.list_state != .loading) {
            app.start_worktree.request_list();
        }
        app.ask(.open_hub);
        ctx.refresh(@src());
    }

    /// Opens the Home Hub focused on `index` (a sidebar project group) without spawning a runner.
    pub fn open_home_hub_for_project(app: *App, ctx: *Context, index: u8) void {
        if (app.hub_refused(ctx)) return;
        app.focus_home_project(ctx, index);
        app.open_home_hub(ctx);
    }

    /// Opens the Home Hub in "No project" mode without spawning a runner.
    pub fn open_home_hub_no_project(app: *App, ctx: *Context) void {
        if (app.hub_refused(ctx)) return;
        app.focus_home_no_project(ctx);
        app.open_home_hub(ctx);
    }
    pub fn open_quick_switcher(app: *App, ctx: *Context) void {
        app.palette.workspace_actions_only = app.current() == null;
        app.palette.can_copy_session_path = app.session_path_len != 0;
        app.palette.can_install_skills = app.install_skills.available;
        app.quick_switcher.open(.all);
        if (app.files.result == .loading and app.files_session() != null) {
            app.ask(.list_paths);
        }
        ctx.refresh(@src());
    }

    /// The text of the open session picker goes to the host after a short pause.
    fn update_session_search(app: *App, ctx: *Context) void {
        const palette = &app.palette;
        const query = if (app.quick_switcher.shown)
            app.quick_switcher.session_query()
        else if (palette.shown and palette.level == .command)
            palette.filter()
        else
            "";
        const search = &app.session_search;
        if (search.set_query(query, ctx.now_ms)) ctx.refresh(@src());
        // Without a link the text waits: the frame clock must not spin on a past time.
        if (search.state == .waiting)
            ctx.wake_at(@max(search.due_ms, ctx.now_ms + SessionSearch.DELAY_MS), @src());
    }

    fn draw_quick_switcher(app: *App, ctx: *Context) Error!void {
        if (!app.quick_switcher.shown) return;
        const action = try app.quick_switcher.draw(app, ctx);
        if (app.quick_switcher.take_files_request() and
            app.files.result == .loading and app.files_session() != null)
        {
            app.ask(.list_paths);
        }
        switch (action) {
            .none => {},
            .open_session => |index| {
                app.ask(.{ .open = index });
                app.focus = .composer;
            },
            .focus_project => |p_idx| app.focus_home_project(ctx, p_idx),
            .open_folder => app.folder_picker_requested = true,
            .open_worktree => |index| app.ask(.{ .open_worktree = index }),
            .open_file => |path| app.open_source(ctx, .{ .path = path }),
            .palette_row => |row| {
                if (app.palette.apply_command_row(row, &app.status)) |pal_action| {
                    try app.palette_action(ctx, pal_action);
                }
                try app.apply_palette_hooks(ctx);
            },
        }
    }

    fn apply_palette_hooks(app: *App, ctx: *Context) Error!void {
        const hook = app.palette.take_command();
        switch (hook) {
            .none => {},
            .new_session => {
                app.ask(.create);
                app.focus = .composer;
            },
            .new_session_in => app.folder_picker_requested = true,
            .toggle_left => {
                app.toggle_side(.left);
                ctx.refresh(@src());
            },
            .maximize_panel => {
                app.panel_max_toggle();
                ctx.refresh(@src());
            },
            .close_tab => _ = app.close_key(ctx),
            .previous_session => {
                if (app.intent == .none) {
                    const jump: session_jump.Jump = .previous;
                    if (jump.target(app)) |index| {
                        if (!app.is_current(index) or app.btw_active()) {
                            app.ask(.{ .open = index });
                            app.focus = .composer;
                        }
                    }
                }
                ctx.refresh(@src());
            },
            .next_session => {
                if (app.intent == .none) {
                    const jump: session_jump.Jump = .next;
                    if (jump.target(app)) |index| {
                        if (!app.is_current(index) or app.btw_active()) {
                            app.ask(.{ .open = index });
                            app.focus = .composer;
                        }
                    }
                }
                ctx.refresh(@src());
            },
            .find_in_changes => {
                app.show_views();
                app.diff.surface = .diff;
                app.diff.find.shown = true;
                app.diff.find.focus = true;
                app.focus = .diff_view;
                ctx.focus = .none;
                ctx.refresh(@src());
            },
            .cycle_width => {
                app.client_settings.chat_width =
                    state_file.next_width(app.client_settings.chat_width);
                ctx.refresh(@src());
            },
            .rebuild => {
                app.rebuild.start(&app.composer, ctx.now_ms);
                ctx.refresh(@src());
            },
            .open_files => {
                app.show_files();
                app.files.open_len = 0;
                app.focus = .diff_view;
                ctx.focus = .none;
                ctx.refresh(@src());
            },
            .open_terminal => app.show_terminal(ctx, .new),
            .open_workflows => app.open_workflows(ctx),
            .settings_about => {
                app.show_settings_window(ctx, null);
                app.settings_window.schema_page = null;
            },
            .save_layout => {
                app.layout_dialog.begin();
                ctx.refresh(@src());
            },
            .reset_layout, .load_layout => {
                app.pending_dock_command = hook;
                app.dock_undo = app.dock;
                const label = if (hook == .reset_layout) "Reset layout" else "Loaded layout";
                app.toasts.push_undo(label, .restore_layout, "", "", 0, ctx.now_ms);
                ctx.refresh(@src());
            },
            .delete_layout => {
                app.pending_dock_command = hook;
                app.toasts.push(.info, "Deleted layout", ctx.now_ms +| toasts_file.ERROR_MS);
                ctx.refresh(@src());
            },
        }
        switch (app.palette.take_plugin_command()) {
            .none => {},
            .reload => {
                app.toasts.push(
                    .info,
                    client_plugins.TOAST_RELOADED,
                    ctx.now_ms +| toasts_file.ERROR_MS,
                );
                ctx.refresh(@src());
            },
            .inspect => {
                const diag = try client_plugins.format_inspect_json(
                    app.gpa,
                    &app.palette.plugin_commands,
                );
                defer app.gpa.free(diag);
                try ctx.copy(diag);
                app.toasts.push(
                    .info,
                    client_plugins.TOAST_INSPECT_COPIED,
                    ctx.now_ms +| toasts_file.ERROR_MS,
                );
                ctx.refresh(@src());
            },
            .invoke => {
                app.toasts.push_error("Client plugin runtime is not attached", ctx.now_ms);
                ctx.refresh(@src());
            },
        }
    }

    fn window_command(app: *const App, ctx: *const Context) bool {
        return app.palette.level == .command and app.popup_style == .modal and
            ctx.metrics.unit == .pixel;
    }
    /// The pixel model menu: `draw_popup` draws it with a focused filter field.
    fn window_models(app: *const App, ctx: *const Context) bool {
        return app.palette.level == .models and app.popup_style == .modal and
            ctx.metrics.unit == .pixel;
    }

    fn palette_keys(app: *App, ctx: *Context) Error!void {
        if (app.window_command(ctx)) {
            app.palette.command_keys(app, ctx);
        } else if (app.window_models(ctx)) {
            if (app.palette.model_keys(ctx, &app.status)) |action| {
                try app.palette_action(ctx, action);
            }
        } else if (app.palette.take_keys(ctx, &app.status)) |action| {
            try app.palette_action(ctx, action);
        }
    }

    fn palette_action(app: *App, ctx: *Context, action: palette_file.Action) Error!void {
        switch (action) {
            .session => |index| app.ask(.{ .open = index }),
            .chosen => |chosen| if (app.palette.subagent_pick(chosen)) |pick|
                app.ask(.{ .set_subagent_model = pick })
            else
                app.ask(.{ .write_setting = chosen }),
            .page => |page| app.show_settings_window(ctx, page),
            .usage => app.open_usage_screen(ctx, .global),
            .manage_skills => app.show_settings_window(ctx, .skills),
            .skills_menu => {
                if (ctx.metrics.unit == .pixel and app.popup_style == .modal) {
                    app.status.more.requested = true;
                }
                app.skills.open();
                app.focus = .composer;
                ctx.refresh(@src());
            },
            .toggle_changes => app.toggle_changes(ctx),
            .copy_session_path => if (app.session_path_len > 0) {
                try ctx.copy(app.session_path[0..app.session_path_len]);
                app.toasts.push(.info, "Copied session path", ctx.now_ms +| toasts_file.ERROR_MS);
            } else {
                app.toasts.push_error("Session has no file yet", ctx.now_ms);
            },
            .compact => _ = app.compact_now(ctx.now_ms),
            // The navigation opens its own levels; the top rows are the menu's.
            .settings, .themes, .open, .builtin, .insert, .grammars, .models => {},
        }
    }

    /// The palette's Compact and the context popover's: one compaction, after the turn.
    pub fn compact_now(app: *App, now_ms: u64) bool {
        if (app.turn_running() or app.command_running() or
            app.timeline.running_compactions > 0 or app.switching)
        {
            app.toasts.push_error("Wait until the run has finished", now_ms);
            return false;
        }
        if (app.current() == null) {
            app.toasts.push_error("No active session to compact", now_ms);
            return false;
        }
        app.ask(.compact);
        app.toasts.push(.info, "Compacting context…", now_ms +| toasts_file.ERROR_MS);
        return true;
    }

    /// A turn card's Open diff or file row: the Diff panel shows the recorded edits of that
    /// turn; `path` ("": none) opens when they arrive (`use_recorded_source`).
    /// reference: src/gui/app_diff.odin:190-199 (`diff_open`)
    fn open_turn_diff(app: *App, ctx: *Context, turn: u32, path: []const u8) void {
        assert(path.len <= app.turn_reveal_bytes.len);
        @memcpy(app.turn_reveal_bytes[0..path.len], path);
        app.turn_reveal_len = @intCast(path.len);
        app.diff.pick = .turn;
        app.diff.turn = turn;
        app.diff.surface = .diff;
        app.diff.file_shown = false;
        app.diff.launcher = .closed;
        app.terminals.selected = null;
        app.composer.image_preview.shown = false;
        app.images.panel_on = false;
        if (!app.panels.shown(.right)) app.toggle_side(.right);
        app.diff_pending = app.current() != null;
        ctx.refresh(@src());
    }

    fn toggle_changes(app: *App, ctx: *Context) void {
        const changes = app.diff.surface == .diff and app.terminals.selected == null and
            !app.composer.image_preview.shown;
        const shown = app.panels.shown(.right);
        app.diff.surface = .diff;
        app.diff.launcher = .closed;
        app.terminals.selected = null;
        app.composer.image_preview.shown = false;
        app.images.panel_on = false;
        if (changes or !shown) app.toggle_side(.right);
        ctx.refresh(@src());
    }

    /// What a key of the grammar card asks of the server.
    fn grammar_answer(app: *App, answer: grammar_card_file.Answer) void {
        switch (answer) {
            .install => app.ask(.grammars_install),
            .never => app.ask(.grammars_never),
            .later => {},
        }
    }

    /// The launcher takes its keys before the panes. A press outside still reaches its target.
    fn dismiss_view_menu(app: *App, ctx: *Context) void {
        if (app.diff.launcher == .closed) return;
        for (ctx.frame_events()) |*event| {
            if (event.handled) continue;
            switch (event.data) {
                .key => |key| {
                    var mods = key.mods;
                    mods.shift = false;
                    if (!mods.is_none()) continue;
                    switch (app.diff.launcher) {
                        .subagent, .session => if (key.code != .escape) continue,
                        else => {},
                    }
                    ctx.handle(event, @src());
                    if (key.action != .press) continue;
                    if (key.code != .escape) {
                        const owner = app.diff.launcher;
                        const leaf = app.diff.launcher_leaf;
                        const choice = app.launcher_key(ctx, key) orelse continue;
                        app.open_launcher_choice(ctx, .{
                            .choice = choice,
                            .owner = owner,
                            .leaf = leaf,
                        });
                    }
                },
                .mouse => |mouse| {
                    if (mouse.action != .press) continue;
                    for ([_]titan.Id{ app.launcher_button, app.launcher_menu }) |id| {
                        if (id == .none) continue;
                        const rect = ctx.box_of(id) orelse continue;
                        if (rect.contains(mouse.position)) break;
                    } else {
                        app.diff.launcher = .closed;
                        app.diff.launcher_leaf = null;
                        app.diff.launcher_button_id = .none;
                        ctx.refresh(@src());
                    }
                    continue;
                },
                else => continue,
            }
            app.diff.launcher = .closed;
            ctx.refresh(@src());
            return;
        }
    }

    fn launcher_key(app: *App, ctx: *Context, key: titan.event.Key) ?diff_view.LauncherChoice {
        const terminal = ctx.metrics.unit == .pixel and app.terminals.available;
        const pulls = app.pulls.project;
        const last: diff_view.LauncherChoice =
            if (terminal) .terminal else if (pulls) .pulls else .plan;
        const count = @as(u8, @backingInt(last)) + 1;
        const choice = app.diff.launcher_choice;
        switch (key.code) {
            .enter => return choice orelse .diff,
            .codepoint => return switch (key.codepoint) {
                'd', 'D' => .diff,
                'f', 'F' => .files,
                'g', 'G' => .git,
                'p', 'P' => .plan,
                'l', 'L' => if (pulls) .pulls else null,
                't', 'T' => if (terminal) .terminal else null,
                else => null,
            },
            .up, .down => {
                const back = key.code == .up;
                const step: u8 = if (back) count - 1 else 1;
                var next: diff_view.LauncherChoice = if (choice) |surface|
                    @fromBackingInt((@backingInt(surface) + step) % count)
                else if (back) last else .diff;
                if (next == .pulls and !pulls) {
                    next = @fromBackingInt((@backingInt(next) + step) % count);
                }
                app.diff.launcher_choice = next;
            },
            .home => app.diff.launcher_choice = .diff,
            .end => app.diff.launcher_choice = last,
            else => return null,
        }
        ctx.refresh(@src());
        return null;
    }

    const TerminalOpen = enum { new, latest };

    fn show_terminal(app: *App, ctx: *Context, mode: TerminalOpen) void {
        if (!app.terminals.available or ctx.metrics.unit != .pixel) return;
        const existing = if (mode == .latest) app.terminals.latest() else null;
        if (existing) |id| {
            app.terminals.selected = id;
        } else app.terminals.open() catch |err| switch (err) {
            error.TerminalLimit => {
                app.composer.set_notice(.info, "Close a terminal before opening another", .{});
                ctx.refresh(@src());
                return;
            },
        };
        app.composer.image_preview.shown = false;
        app.images.panel_on = false;
        if (app.dock.find_opt(.views)) |place| {
            app.dock.show(.views);
            app.ensure_dock_leaf_shown(place.leaf);
        } else if (!app.panels.shown(.right)) {
            app.toggle_side(.right);
        }
        app.focus_terminal(ctx);
    }

    fn take_launcher_request(app: *App, ctx: *Context) void {
        const req = app.diff.launcher_request orelse return;
        app.diff.launcher_request = null;
        app.open_launcher_choice(ctx, req);
    }

    fn ensure_dock_leaf_shown(app: *App, leaf: dock_file.Index) void {
        const sides = app.dock.sides();
        if (leaf == sides.right and !app.panels.shown(.right)) app.toggle_side(.right);
        if (leaf == sides.left and !app.panels.shown(.left)) app.toggle_side(.left);
    }

    fn open_launcher_choice(
        app: *App,
        ctx: *Context,
        req: diff_view.LauncherRequest,
    ) void {
        const target = if (req.leaf) |raw| blk: {
            const candidate: dock_file.Index = @fromBackingInt(raw);
            if (app.dock.leaf(candidate) != null) break :blk candidate;
            break :blk if (app.dock.find_opt(.views)) |place|
                place.leaf
            else
                app.dock.first_leaf();
        } else switch (req.owner) {
            .center => if (app.dock.find_opt(.chat)) |place|
                place.leaf
            else
                app.dock.first_leaf(),
            else => if (app.dock.find_opt(.views)) |place|
                place.leaf
            else
                app.dock.first_leaf(),
        };
        switch (req.choice) {
            .diff, .git, .pulls => |choice| {
                app.diff.surface = switch (choice) {
                    .git => .git,
                    .pulls => .pulls,
                    else => .diff,
                };
                if (choice == .git) app.git.refresh_wanted = true;
                app.diff.file_shown = false;
                app.terminals.selected = null;
                app.composer.image_preview.shown = false;
                app.images.panel_on = false;
                app.dock_open(.views, target);
                if (app.dock.find_opt(.views)) |place| app.ensure_dock_leaf_shown(place.leaf);
                app.focus = .diff_view;
            },
            .files => {
                app.dock_open(.files, target);
                if (app.dock.find_opt(.files)) |place| app.ensure_dock_leaf_shown(place.leaf);
                app.focus = .diff_view;
            },
            .plan => {
                app.dock_open(.plan, target);
                if (app.dock.find_opt(.plan)) |place| app.ensure_dock_leaf_shown(place.leaf);
                app.ask(.read_plan);
                app.focus = .diff_view;
            },
            .terminal => app.show_terminal(ctx, .new),
        }
        ctx.refresh(@src());
    }

    /// A code block's Run: the command in the last terminal whose shell still runs, else in a
    /// new one, shown with the focus, as if typed and Enter pressed (line by line).
    fn run_in_terminal(app: *App, ctx: *Context, command: []const u8) Allocator.Error!void {
        const live = if (app.terminals.latest()) |id| live: {
            app.terminals.selected = id;
            const tab = app.terminals.active() orelse break :live false;
            break :live tab.state == .opening or tab.state == .running;
        } else false;
        app.show_terminal(ctx, if (live) .latest else .new);
        try app.terminals.type_line(app.gpa, command);
    }

    fn focus_terminal(app: *App, ctx: *Context) void {
        app.focus = .diff_view;
        ctx.focus = .none;
        ctx.refresh(@src());
    }

    fn terminal_shortcut(app: *App, ctx: *Context) void {
        if (!app.terminals.available or ctx.metrics.unit != .pixel) return;
        if (app.shortcuts_blocked()) return;
        for (ctx.frame_events()) |*event| {
            if (event.handled or event.data != .key) continue;
            const key = event.data.key;
            if (key.code != .codepoint or key.codepoint != '`') continue;
            if (!key.mods.eql(.{ .ctrl = true })) continue;
            ctx.handle(event, @src());
            if (key.action == .press) app.show_terminal(ctx, .latest);
        }
    }

    fn draw_terminal(app: *App, ctx: *Context, show_strip: bool) Error!diff_view.Action {
        const view = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .tag("diff_view").flex_col().size_full());
        defer view.end(ctx);
        const strip: diff_view.Action = if (show_strip)
            try diff_view.panel_strip(
                &app.diff,
                ctx,
                .of(&ctx.metrics),
                app.panel_maxed,
                app,
                &app.files,
                &app.terminals,
            )
        else
            .none;
        try app.draw_terminal_body(ctx);
        return strip;
    }

    fn draw_terminal_body(app: *App, ctx: *Context) Error!void {
        try frame_layout.body_begin(ctx, @src());
        defer titan.column_end(ctx);
        try app.terminals.draw(ctx, app.gpa, app.focus == .diff_view and !app.modal_shown);
    }

    fn draw_plan(app: *App, ctx: *Context, width: f32, show_strip: bool) Error!diff_view.Action {
        _ = try titan.column_begin(ctx, @src(), .{
            .tag = "diff_view",
            .width = .grow,
            .height = .grow,
        });
        defer titan.column_end(ctx);
        const strip: diff_view.Action = if (show_strip)
            try diff_view.panel_strip(
                &app.diff,
                ctx,
                .of(&ctx.metrics),
                app.panel_maxed,
                app,
                null,
                &app.terminals,
            )
        else
            .none;
        if (app.diff.surface != .plan) return strip;
        try app.draw_plan_body(ctx, width);
        return strip;
    }

    fn draw_plan_body(app: *App, ctx: *Context, width: f32) Error!void {
        try app.requests.set_project(app.gpa, app.project_root());
        try requests_view_file.draw(&app.requests, ctx);
        const act = try plan_view_file.draw(
            &app.plan,
            app.gpa,
            ctx,
            app.project_root(),
            width,
        );
        switch (act) {
            .none => {},
            .copied => {
                app.toasts.push(
                    .info,
                    plan_view_file.TEXT_COPIED,
                    ctx.now_ms +| toasts_file.ERROR_MS,
                );
                ctx.refresh(@src());
            },
            .export_requested => ctx.refresh(@src()),
            .selected_other => {
                app.ask(.read_plan);
                ctx.refresh(@src());
            },
        }
        if (app.plan.read_pending) app.ask(.read_plan);
    }

    fn draw_git(app: *App, ctx: *Context, width: f32, show_strip: bool) Error!diff_view.Action {
        if (!app.git.has_repo and !app.diff.no_git) {
            const group: usize = if (app.current()) |id|
                if (app.find_session(id)) |i| app.sessions.items[i].project else 0
            else
                0;
            if (group < app.side.projects.len) {
                const branch = app.side.projects[group].branch.get();
                if (branch.len > 0) app.git.set_branch(branch, false, 0, 0, false);
            }
        }
        if (app.current()) |id| {
            app.git.sync_session(id);
        }
        app.diff.git_is_jj = app.git.is_jj;
        _ = try titan.column_begin(ctx, @src(), .{
            .tag = "diff_view",
            .width = .grow,
            .height = .grow,
        });
        defer titan.column_end(ctx);
        const strip: diff_view.Action = if (show_strip)
            try diff_view.panel_strip(
                &app.diff,
                ctx,
                .of(&ctx.metrics),
                app.panel_maxed,
                app,
                null,
                &app.terminals,
            )
        else
            .none;
        // A choice in the right-hand launcher can have changed the surface this frame.
        if (app.diff.surface != .git) return strip;
        try app.git.draw(ctx, width);
        if (app.git.take_action()) |action| try app.dispatch_git_action(ctx, action);
        return strip;
    }

    fn git_agent_prompt(agent_ask: git_panel.AgentAsk, is_jj: bool) []const u8 {
        // reference: src/i18n/i18n.odin:1330-1337
        return switch (agent_ask) {
            .commit => if (is_jj)
                "This is a jj repository. Split the working-copy change (jj diff) into a few " ++
                    "logical changes (jj split, jj describe) with messages in the style of the " ++
                    "recent ones (jj log). Do not push. Tell me the changes you made."
            else
                "Commit the uncommitted changes of this repository (git status, git diff, " ++
                    "git diff --cached) as a few logical commits: group related files together, " ++
                    "and write each message in the style of the recent ones (git log --oneline " ++
                    "-15). Do not push. Tell me the commits you made.",
            .review => if (is_jj)
                "This is a jj repository. Review the working-copy change (jj diff): bugs, " ++
                    "risky edge cases, missing tests, leftovers. List the findings by severity " ++
                    "with file:line. Do not change any file."
            else
                "Review the uncommitted changes of this repository (git diff HEAD, and the " ++
                    "untracked files): bugs, risky edge cases, missing tests, leftovers. List " ++
                    "the findings by severity with file:line. Do not change any file.",
            .merge => "I want to merge the branch into the current branch. First show me what " ++
                "comes in (git log --oneline HEAD..that branch, the files it touches) and the " ++
                "conflicts you expect, then wait for my OK. After my OK: merge it, resolve " ++
                "conflicts keeping both sides' intent, run the build and the tests, and tell me " ++
                "what you did.",
            .rebase => if (is_jj)
                "This is a jj repository. I want to rebase the working copy's stack. First show " ++
                    "me the plan (the changes that move, the conflicts you expect), then wait " ++
                    "for my OK. After my OK: jj rebase, resolve conflicts, run the build and " ++
                    "the tests, and tell me what you did. Do not push."
            else
                "I want to rebase onto the target branch. First show me the plan (the commits " ++
                    "that move, the conflicts you expect), then wait for my OK. After my OK: " ++
                    "rebase, resolve conflicts keeping both sides' intent, run the build and " ++
                    "the tests, and tell me what you did. Do not force-push.",
            .resolve => "A git operation is paused on conflicts. Resolve them keeping both " ++
                "sides' intent, check that the build passes, git add each file, then continue. " ++
                "Tell me how you resolved each one.",
        };
    }

    fn dispatch_git_action(app: *App, ctx: *Context, action: git_panel.Action) Error!void {
        switch (action) {
            .copy_text => |value| {
                try ctx.copy(value);
                ctx.refresh(@src());
            },
            .ask_agent => |agent_ask| {
                const prompt = git_agent_prompt(agent_ask, app.git.is_jj);
                app.composer.set_text(prompt);
                try app.ask_submit(ctx, .queue);
                app.toasts.push(.info, "Sent to the agent", ctx.now_ms +| toasts_file.UNDO_MS);
                ctx.refresh(@src());
            },
            else => {
                app.pending_git_action = action;
                ctx.refresh(@src());
            },
        }
    }

    fn draw_pulls(app: *App, ctx: *Context, width: f32, show_strip: bool) Error!diff_view.Action {
        _ = try titan.column_begin(ctx, @src(), .{
            .tag = "diff_view",
            .width = .grow,
            .height = .grow,
        });
        defer titan.column_end(ctx);
        const action: diff_view.Action = if (show_strip)
            try diff_view.panel_strip(
                &app.diff,
                ctx,
                .of(&ctx.metrics),
                app.panel_maxed,
                app,
                null,
                &app.terminals,
            )
        else
            .none;
        if (app.diff.pull_tab != app.pulls.selected) app.pulls.open(app.diff.pull_tab);
        // A choice in the right-hand launcher can have changed the surface this frame.
        if (app.diff.surface != .pulls) return action;
        try @import("pages/source_control/pull_requests_view.zig").tabs(&app.pulls, ctx);
        if (try @import("pages/source_control/pull_requests_view.zig").draw(
            &app.pulls,
            ctx,
            width,
        ) == .settings) {
            app.show_settings_window(ctx, .github);
        }
        app.diff.pull_tab = app.pulls.selected;
        return action;
    }

    fn open_source(app: *App, ctx: *Context, target: markdown.SourceTarget) void {
        var source = target;
        source.path = ymir_client.diff.relative_path(target.path, app.project_root());
        if (app.diff.focus_recorded(source.path, source.line)) {
            app.show_views();
        } else if (app.files.open(source)) {
            app.show_file();
            if (app.current() != null and app.diff.source == .pending) {
                app.diff.probe_source = true;
                app.diff_pending = true;
            }
        } else return;
        ctx.refresh(@src());
    }

    pub fn use_recorded_source(app: *App) void {
        if (app.turn_reveal_len > 0) {
            const path = app.turn_reveal_bytes[0..app.turn_reveal_len];
            app.turn_reveal_len = 0;
            _ = app.diff.focus_recorded(path, null);
        }
        if (!app.diff.probe_source) return;
        app.diff.probe_source = false;
        if (app.diff.surface != .files) return;
        const path = app.files.open_path() orelse return;
        if (app.diff.focus_recorded(path, app.files.reveal_line)) app.files.open_len = 0;
    }

    fn show_files(app: *App) void {
        app.show_views();
        app.diff.surface = .files;
        app.diff.file_shown = false;
    }

    /// An opened file: over Diff it gets its own tab and Diff keeps its tab
    /// (reference: src/gui/app_surfaces.odin:132-135, surf_show); over another view it shows
    /// in Files.
    pub fn show_file(app: *App) void {
        if (app.dock.find_opt(.file)) |place| {
            app.diff.file_shown = false;
            app.dock.show(.file);
            app.ensure_dock_leaf_shown(place.leaf);
            app.focus = .diff_view;
            return;
        }
        if (app.dock.find_opt(.files)) |place| {
            app.diff.file_shown = false;
            app.dock_open(.file, place.leaf);
            app.ensure_dock_leaf_shown(place.leaf);
            app.focus = .diff_view;
            return;
        }
        if (app.diff.surface != .diff) return app.show_files();
        app.show_views();
        app.diff.file_shown = true;
    }

    fn show_views(app: *App) void {
        app.terminals.selected = null;
        app.diff.launcher = .closed;
        app.composer.image_preview.shown = false;
        app.images.panel_on = false;
        if (app.dock.find_opt(.views)) |place| {
            app.dock.show(.views);
            app.ensure_dock_leaf_shown(place.leaf);
        } else if (!app.panels.shown(.right)) {
            app.toggle_side(.right);
        }
    }

    fn add_file_mention(app: *App, ctx: *Context, path: []const u8) Error!void {
        if (try app.composer.append_file(app.gpa, path, ctx.now_ms)) {
            app.panel_maxed = false;
            app.focus = .composer;
            ctx.focus = .none;
        } else {
            app.composer.set_notice(.info, "Cannot add this path to the draft", .{});
        }
        ctx.refresh(@src());
    }

    fn dock_item_shown(app: *const App, item: dock_file.Item) bool {
        const place = app.dock.find_opt(item) orelse return false;
        return app.dock.nodes[@backingInt(place.leaf)].leaf.active == place.slot;
    }

    fn files_active(app: *const App) bool {
        return app.diff.surface == .files or
            (app.diff.surface == .diff and app.diff.file_shown) or
            app.dock_item_shown(.files) or app.dock_item_shown(.file);
    }

    fn files_source_active(app: *const App, ctx: *const Context) bool {
        return app.files_active() and app.files.showing_source(ctx);
    }

    fn finish_files_frame(app: *App, ctx: *Context) Error!void {
        if (app.files.take_opened()) {
            app.show_file();
            ctx.refresh(@src());
        }
        if (app.files.markdown.take_source()) |target| app.open_source(ctx, target);
        if (app.files.take_mention()) |path| try app.add_file_mention(ctx, path);
        switch (app.files.body.pick) {
            .none => {},
            .add => try app.add_file_selection(ctx),
            .send => try app.send_file_selection(ctx),
        }
        if (app.files.wanted_path() != null) {
            app.ask(.read_path);
        } else if (app.files.result == .loading and
            (app.files.open_len == 0 or app.dock_item_shown(.files)))
        {
            app.ask(.list_paths);
        }
    }

    fn add_file_selection(app: *App, ctx: *Context) Error!void {
        const selection = app.files.body.selection orelse return;
        const path = app.files.open_path() orelse return;
        const added = app.composer.append_file_lines(
            app.gpa,
            app.files.source.items,
            app.files.lines.items,
            selection,
            path,
            app.files.body.comment(),
            ctx.now_ms,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.WriteFailed => {
                app.composer.set_notice(.failure, "Cannot add selected lines", .{});
                return;
            },
        };
        if (added) {
            app.files.body.clear_selection();
            app.panel_maxed = false;
            app.focus = .composer;
            ctx.focus = .none;
        } else {
            app.composer.set_notice(.info, "Make room in the draft to add these lines", .{});
        }
        ctx.refresh(@src());
    }

    fn send_file_selection(app: *App, ctx: *Context) Error!void {
        const selection = app.files.body.selection orelse return;
        const path = app.files.open_path() orelse return;
        const prompt = composer_file.Composer.format_file_prompt(
            app.gpa,
            app.files.source.items,
            app.files.lines.items,
            selection,
            path,
            app.files.body.comment(),
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.WriteFailed => {
                app.composer.set_notice(.failure, "Cannot add selected lines", .{});
                return;
            },
        };
        defer app.gpa.free(prompt);
        app.direct_prompt.clearRetainingCapacity();
        try app.direct_prompt.appendSlice(app.gpa, prompt);
        app.files.body.clear_selection();
        app.panel_maxed = false;
        ctx.focus = .none;
        app.intent = .send_prompt;
        ctx.refresh(@src());
    }

    fn add_diff_selection(app: *App, ctx: *Context) Error!void {
        const selection = app.diff.body.selection orelse return;
        const added = app.composer.append_diff(
            app.gpa,
            &app.diff.rows,
            selection,
            app.diff.path(selection.file),
            app.diff.body.comment(),
            ctx.now_ms,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.WriteFailed => {
                app.composer.set_notice(.failure, "Cannot add selected lines", .{});
                return;
            },
        };
        if (added) {
            app.diff.body.clear_selection();
            app.panel_maxed = false;
            app.focus = .composer;
            ctx.focus = .none;
        } else {
            app.composer.set_notice(.info, "Make room in the draft to add these lines", .{});
        }
        ctx.refresh(@src());
    }

    fn send_diff_selection(app: *App, ctx: *Context) Error!void {
        const selection = app.diff.body.selection orelse return;
        const prompt = composer_file.Composer.format_diff_prompt(
            app.gpa,
            &app.diff.rows,
            selection,
            app.diff.path(selection.file),
            app.diff.body.comment(),
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.WriteFailed => {
                app.composer.set_notice(.failure, "Cannot add selected lines", .{});
                return;
            },
        };
        defer app.gpa.free(prompt);
        app.direct_prompt.clearRetainingCapacity();
        try app.direct_prompt.appendSlice(app.gpa, prompt);
        app.diff.body.clear_selection();
        app.panel_maxed = false;
        ctx.focus = .none;
        app.intent = .send_prompt;
        ctx.refresh(@src());
    }

    /// The keys no element took: Shift+Escape expands the right pane over the frame or gives
    /// the place back, Escape gives it back; else Escape interrupts the running shell line or
    /// turn.
    fn late_keys(app: *App, ctx: *Context) void {
        for (ctx.frame_events()) |*event| {
            if (event.handled) continue;
            const key = switch (event.data) {
                .key => |key| key,
                else => continue,
            };
            if (key.code != .escape or key.action != .press) continue;
            if (key.mods.eql(.{ .shift = true }) and !app.shortcuts_blocked()) {
                ctx.handle(event, @src());
                app.panel_max_toggle();
                ctx.refresh(@src());
                continue;
            }
            if (!key.mods.is_none()) continue;
            if (app.panel_maxed) {
                ctx.handle(event, @src());
                app.panel_maxed = false;
                ctx.refresh(@src());
                continue;
            }
            // The context popover closes before a queue edit or a stop: one Esc, one thing
            // (src/gui/app_center.odin:279).
            if (app.status.context_open) {
                ctx.handle(event, @src());
                app.status.context_open = false;
                ctx.refresh(@src());
                continue;
            }
            // A queue edit ends first, whatever has the focus: a click in the timeline during the
            // edit must not make Esc stop the run (src/gui/app_center.odin:272).
            if (app.composer.editing != .none) {
                ctx.handle(event, @src());
                if (app.remote_edit.active) {
                    app.ask(.{ .queue_action = .{
                        .source = .remote,
                        .key = .none,
                        .kind = .cancel_edit,
                    } });
                } else {
                    app.composer.end_edit();
                }
                ctx.refresh(@src());
                continue;
            }
            if (!app.turn_running() and !app.command_running()) continue;
            ctx.handle(event, @src());
            if (app.turn_running()) app.set_active_stopping_ms(@max(ctx.now_ms, 1));
            app.ask(.interrupt);
        }
    }

    fn select_owner(app: *App, choice: crumb_menu_file.Choice) void {
        switch (choice) {
            .main => {
                app.activate_subagent_tab(null);
                if (app.btw_active()) app.ask(.btw_leave);
            },
            .subagent => |index| app.open_subagent(index),
            .session => |index| {
                if (index < app.session_count() and (!app.is_current(index) or app.btw_active())) {
                    app.ask(.{ .open = index });
                    app.focus = .composer;
                }
            },
            .new_session => {
                app.ask(.create);
                app.focus = .composer;
            },
        }
    }

    fn terminal_focused(app: *const App) bool {
        return app.focus == .diff_view and app.terminals.selected != null and
            app.panels.shown(.right) and !app.composer.image_preview.shown;
    }
    fn shortcut_places(app: *const App, ctx: *const Context) shortcuts.Places {
        var places: shortcuts.Places = .empty;
        places.setPresent(.queue_editor, app.shortcuts_blocked());
        places.setPresent(.terminal, app.terminal_focused());
        places.setPresent(.window, ctx.metrics.unit == .pixel);
        return places;
    }

    const ShortcutResult = enum { passed, taken, opened };

    fn run_shortcut(
        app: *App,
        ctx: *Context,
        action: shortcuts.Action,
        key_action: titan.event.KeyAction,
    ) ShortcutResult {
        switch (action) {
            .open_folder => {
                app.folder_picker_requested = true;
                return .opened;
            },
            .settings => {
                app.toggle_settings_window(ctx);
                return .opened;
            },
            .usage => {
                app.toggle_usage_screen(ctx);
                return .opened;
            },
            .close_tab => return if (app.close_key(ctx)) .opened else .passed,
            .quick_open => {
                app.open_quick_switcher(ctx);
                return .opened;
            },
            .palette => {
                if (app.diff.surface == .files and
                    app.panels.shown(.right) and app.active_subagent_tab() == null)
                {
                    app.files.open_finder(ctx);
                } else app.open_command_palette(ctx);
                return .opened;
            },
            .show_files => {
                app.show_files();
                app.files.open_len = 0;
                app.focus = .diff_view;
                ctx.focus = .none;
            },
            .rebuild => app.rebuild.start(&app.composer, ctx.now_ms),
            .reload => app.rebuild.reload(&app.composer, app.reload_busy(), ctx.now_ms),
            .debug_overlay => app.debug_overlay = !app.debug_overlay,
            .layout_cache => {
                app.debug_stats.cache_enabled = !app.debug_stats.cache_enabled;
                ctx.set_cache_bypass(!app.debug_stats.cache_enabled);
            },
            .chat_width => {
                const settings = &app.client_settings;
                settings.chat_width = state_file.next_width(settings.chat_width);
            },
            .new_session => {
                app.ask(.create);
                app.focus = .composer;
            },
            .side_chat, .reopen_side_chat => {
                if (app.current() != null) {
                    app.ask(.{ .btw = if (action == .side_chat) .side else .reopen });
                }
                app.focus = .composer;
            },
            .next_tab, .previous_tab => {
                if (key_action != .press) return .taken;
                app.center_tab_step(if (action == .next_tab) .next else .previous);
            },
            .toggle_left => app.toggle_side(.left),
            .toggle_right => app.toggle_side(.right),
            .dictate => {
                if (key_action != .press or ctx.metrics.unit != .pixel) return .taken;
                if (app.shortcuts_blocked()) return .taken;
                if (!app.composer.dictation_key_down(ctx.now_ms)) return .taken;
            },
        }
        ctx.refresh(@src());
        return .taken;
    }
    fn take_keys(app: *App, ctx: *Context) Error!void {
        if (app.focus == .diff_view and !app.panels.shown(.right)) app.focus = .composer;
        // A hidden sidebar gives its keys to the composer.
        if (!app.panels.shown(.left) and app.focus == .sidebar) app.focus = .composer;
        // Shift+Tab moves the focus of the kit; the chrome gives the keys back when it loses it.
        const stops = app.chrome_stops[0..app.chrome_stop_count];
        if (std.mem.findScalar(titan.Id, stops, ctx.focus) != null) {
            if (ctx.tabs.visible) app.focus = .chrome;
        } else if (app.focus == .chrome) app.focus = .composer;
        const blocked = app.shortcuts_blocked();
        for (ctx.frame_events()) |*event| {
            if (event.handled) continue;
            const key = switch (event.data) {
                .key => |key| key,
                else => continue,
            };
            if (shortcuts.find(key, app.shortcut_places(ctx))) |action| {
                switch (app.run_shortcut(ctx, action, key.action)) {
                    .passed => {},
                    .taken => {
                        ctx.handle(event, @src());
                        continue;
                    },
                    // The rest of the keys belong to what opened.
                    .opened => {
                        ctx.handle(event, @src());
                        return;
                    },
                }
            }
            const pane = app.focus;
            if (pane == .diff_view and app.diff.surface == .git and app.panels.shown(.right) and
                app.terminals.selected == null and !app.composer.image_preview.shown and
                ctx.focus == .none and key.action == .press)
            {
                if (app.git.handle_key(key)) {
                    ctx.handle(event, @src());
                    ctx.refresh(@src());
                    continue;
                }
            }
            if (app.diff.surface == .pulls and
                app.panels.shown(.right))
            {
                if (key.code == .tab) continue;
                if (ctx.focus != .none and ctx.tabs.visible and key.code == .enter) continue;
            }
            // A keyboard-focused breadcrumb takes Enter before the sidebar or timeline.
            if (key.code == .enter and ctx.tabs.visible and ctx.focus != .none) {
                if (ctx.focus == app.crumb_menu.session or ctx.focus == app.crumb_menu.subagent) {
                    continue;
                }
            }
            if (pane == .chrome and key.code != .tab) continue;
            if ((key.code == .enter or (key.code == .codepoint and key.codepoint == ' ')) and
                app.composer.chip_focused(ctx)) continue;
            if (blocked) {
                if (session_jump.binding(key) != null) continue;
            } else if (session_jump.binding(key)) |jump| {
                ctx.handle(event, @src());
                if (app.intent != .none) continue;
                const index = jump.target(app) orelse continue;
                if (app.is_current(index) and !app.btw_active()) continue;
                app.ask(.{ .open = index });
                app.focus = .composer;
                continue;
            }
            // A subagent accepts session jumps, not keys for Main's draft or timeline.
            if (app.active_subagent_tab() != null and pane != .sidebar) continue;
            const key_command = command_of(key, pane) orelse continue;
            ctx.handle(event, @src());
            switch (key_command) {
                .switch_pane => {
                    if (pane == .composer and app.composer.has_ghost_suggestion()) {
                        if (try app.composer.accept_suggestion(app.gpa, ctx.now_ms)) {
                            ctx.refresh(@src());
                        }
                    } else if (pane == .composer and !app.composer.chip_focused(ctx) and
                        app.composer.editing == .none and
                        try app.composer.indent_list_lines(app.gpa, false, ctx.now_ms))
                    {
                        ctx.refresh(@src());
                    } else if (pane == .composer and
                        app.composer.next_chip_focus(ctx.focus) != null)
                    {
                        ctx.focus_from_keyboard(
                            app.composer.next_chip_focus(ctx.focus).?,
                            @src(),
                        );
                    } else {
                        // Shift+Tab enters the chrome; its last control goes on to the panes.
                        const next = if (pane == .chrome) app.next_chrome_stop(ctx.focus) else null;
                        if (next) |stop| {
                            ctx.focus_from_keyboard(stop, @src());
                        } else {
                            ctx.focus = .none;
                            ctx.tabs.visible = true;
                            app.focus = next_pane(pane, app.panels.shown(.left));
                            ctx.refresh(@src());
                        }
                    }
                },
                .up,
                .down,
                .enter,
                .new_session,
                .follow,
                .copy,
                .left,
                .right,
                .wrap,
                .show_all,
                .copy_code,
                => switch (pane) {
                    .sidebar => app.sidebar_key(key_command),
                    .timeline => app.view.key(&app.timeline, key_command),
                    // The composer's keys go to its text input.
                    .diff_view => if (app.files_source_active(ctx)) {
                        try app.files.copy_selection(ctx);
                    } else if (app.diff.body.selection) |selection| {
                        try selection.copy(&app.diff.rows, ctx);
                    },
                    .composer, .chrome => unreachable,
                },
            }
        }
    }

    /// The shortcuts that act on the session are off while the queue editor owns the keys
    /// (src/gui/app_popups.odin:120, keys_blocked; the Queue_Edit row of POPUP_TAKES). The
    /// modals turn them off where the frame routes their keys.
    fn shortcuts_blocked(app: *const App) bool {
        return app.composer.editing != .none;
    }

    const TabStep = enum { previous, next };

    /// Control+Tab, Control+Shift+Tab: the next or previous center tab, wrapping. Main, then
    /// the subagent tabs in the order shown (src/gui/app_tabs.odin:442, center_tab_step).
    fn center_tab_step(app: *App, step: TabStep) void {
        const btw = app.btw_tab();
        const off: u32 = if (btw) 2 else 1;
        const count = app.subagent_tab_count() + off;
        if (count <= 1) return;
        const current_tab: u32 = if (app.active_subagent_tab()) |tab|
            tab + off
        else if (btw and app.btw_active())
            1
        else
            0;
        const next: u32 = switch (step) {
            .next => (current_tab + 1) % count,
            .previous => (current_tab + count - 1) % count,
        };
        if (next == 0) {
            if (app.active_subagent_tab() != null) app.activate_subagent_tab(null);
            if (app.btw_active()) app.ask(.btw_leave);
        } else if (btw and next == 1) {
            if (app.active_subagent_tab() != null) app.activate_subagent_tab(null);
            if (!app.btw_active()) app.ask(.{ .btw = .side });
        } else {
            app.activate_subagent_tab(next - off);
        }
    }

    fn sidebar_key(app: *App, key_command: KeyCommand) void {
        const count = app.session_count();
        switch (key_command) {
            .up => sidebar.step(app, .up),
            .down => sidebar.step(app, .down),
            .enter => {
                if (app.selected < count) {
                    app.intent = .{ .open = app.selected };
                    app.focus = .composer;
                }
            },
            .new_session => {
                // The new session's first prompt goes to the composer.
                app.intent = .create;
                app.focus = .composer;
            },
            .switch_pane,
            .follow,
            .copy,
            .left,
            .right,
            .wrap,
            .show_all,
            .copy_code,
            => {},
        }
    }
};

fn signal_label(buffer: []u8, sig: i64) []const u8 {
    return switch (sig) {
        1 => "SIGHUP",
        2 => "SIGINT",
        6 => "SIGABRT",
        9 => "SIGKILL",
        11 => "SIGSEGV",
        15 => "SIGTERM",
        else => std.mem.print(buffer, "signal {d}", .{sig}) catch "signal",
    };
}

/// Tab goes from the sidebar to the timeline, to the composer, and back to the sidebar when it
/// shows; the chrome, which Shift+Tab enters, goes on to the sidebar.
fn next_pane(pane: Pane, show_sidebar: bool) Pane {
    return switch (pane) {
        .sidebar => .timeline,
        .timeline => .composer,
        .composer, .diff_view, .chrome => if (show_sidebar) .sidebar else .timeline,
    };
}

/// The key map: Cmd+B (or Ctrl+B), Cmd+D (or Ctrl+D) and Tab in every pane, `n` in the
/// sidebar, End, `c`, Ctrl+C or Cmd+C, Left and Right in the timeline; the composer's other
/// keys go to its text input. A held Cmd+B or Cmd+D does not repeat its toggle.
pub fn command_of(key: titan.event.Key, pane: Pane) ?KeyCommand {
    const letter_c = key.code == .codepoint and key.codepoint == 'c';
    if ((pane == .timeline or pane == .diff_view) and letter_c and key.mods.is_command()) {
        return .copy;
    }
    // Cmd+Down goes to the end as End does; in the composer it stays the text input's key.
    if (pane == .timeline and key.code == .down and key.mods.is_command()) return .follow;
    if (!key.mods.is_none()) return null;
    if (key.code == .tab) return .switch_pane;
    if (pane == .composer or pane == .diff_view or pane == .chrome) return null;
    return switch (key.code) {
        .up => .up,
        .down => .down,
        .enter => .enter,
        .end => if (pane == .timeline) .follow else null,
        .left => if (pane == .timeline) .left else null,
        .right => if (pane == .timeline) .right else null,
        .codepoint => switch (pane) {
            .sidebar => if (key.codepoint == 'n') .new_session else null,
            .timeline => switch (key.codepoint) {
                'c' => .copy,
                'w' => .wrap,
                'a' => .show_all,
                's' => .copy_code,
                ' ' => .enter,
                else => null,
            },
            .composer, .diff_view, .chrome => null,
        },
        else => null,
    };
}

/// The mark of the open session in the sidebar. The sidebar's header and the empty timeline's
/// hint start after a blank place as wide, with the gap of a row: a session row's title starts
/// there too.
pub const OPEN_MARK = "●";

/// An empty place as wide as `sample` in the text role `.ui`, one line high. A label of only
/// spaces has no height, so a blank place is a box, not a text.
pub fn blank(
    ctx: *Context,
    comptime src: std.lang.SourceLocation,
    sample: []const u8,
) Error!void {
    var tree = elements.open(ctx);
    defer tree.close();
    try tree.lower(ctx, div().at(src).w(.{ .fixed = ctx.text_size(.ui, sample).width })
        .h(.{ .fixed = ctx.metrics.line }));
}

/// One frame of the app from a renderer's input: the per-frame call of a client's loop. The
/// events come in `input`; the commands go out in the frame, and `app.intent` holds what the
/// frame asks of the server.
pub fn frame(app: *App, ctx: *Context, input: titan.context.Input) FrameError!titan.Frame {
    try titan.begin(ctx, input);
    app.run(ctx) catch |err| {
        titan.context.cancel(ctx);
        return err;
    };
    return titan.end(ctx);
}

comptime {
    assert(SESSION_ID_BYTES_MAX <= std.math.maxInt(u8));
}

test {
    _ = @import("layouts/shell/HostStatus.zig");
    _ = @import("pages/files/files_view.zig");
    _ = @import("layouts/overlays/quick_switcher.zig");
    _ = @import("state/warm_sessions.zig");
}
