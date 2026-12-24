//! Session and input state for the terminal client. The host owns the conversation.
const std = @import("std");
const client_file = @import("ymir_client");
const status_file = client_file.status;
const subagent_activity = client_file.workflow_status;
const ProviderUsage = client_file.ProviderUsage;
const event = @import("event.zig");
const cells = @import("cells.zig");
const hit = @import("hit.zig");
const popup = @import("popup.zig");
const renderer = @import("renderer.zig");
const Subagents = @import("subagents.zig");
const Pastes = @import("pastes.zig");
const Attachments = @import("attachments.zig");
const clipboard_image = @import("clipboard_image.zig");
const graphics = @import("graphics.zig");
const prompt_image = client_file.prompt_image;
const cli = @import("cli.zig");
const model_match = @import("model_match.zig");
const theme = @import("theme.zig");
const wire = client_file.wire;
const Client = client_file.Client;
const ask = client_file.ask;
const Timeline = client_file.timeline.Timeline;
const lua_format = client_file.lua_format;
const script_card = client_file.script_card;
const RowView = client_file.timeline.RowView;
const Allocator = std.mem.Allocator;
const App = @This();
pub const Error = client_file.timeline.Error || client_file.client.Error || error{NoSnapshot};

pub const PROMPT_BYTES_MAX = Editor.BYTES_MAX;
/// The settings the footer shows.
const SETTING_KEYS: []const []const u8 = &.{ "thinking", "mode", "theme" };
/// The keys the Access & Security CLI commands read and sync across Global / Project / Session.
const ACCESS_SETTING_KEYS: []const []const u8 = &.{
    "policy_enabled",
    "policy_default",
    "policy",
    "sandbox",
    "sandbox_level",
    "sandbox_net",
    "net_allow",
    "sandbox_bash",
};
/// All keys read when opening the unified tabbed Settings overlay.
const ALL_SETTINGS_KEYS: []const []const u8 = &.{
    "model",
    "fallback",
    "thinking",
    "mode",
    "theme",
    "tools_mode",
    "codemode_stream",
    "codemode_preferred",
    "effort_escalate",
    "fast_mode",
    "thinking_display",
    "search",
    "test_reuse",
    "keep_awake",
    "session_start",
    "grammar_offer",
    "policy_enabled",
    "policy_default",
    "policy",
    "sandbox",
    "sandbox_level",
    "sandbox_net",
    "net_allow",
    "sandbox_bash",
};
/// The session that the launch opens: until it loads, its failure ends the program.
pub const StartState = enum { opening, open, failed };

/// A call the frames do not wait for: the ones `open` starts, and the finds of an `@` mention.
const LoadStep = enum {
    subscribe,
    session_read,
    settings,
    commands,
    files_find,
    symbols_find,

    fn method(comptime step: LoadStep) wire.Method {
        return switch (step) {
            .subscribe => .@"session/subscribe",
            .session_read => .@"session/read",
            .settings => .@"settings/read",
            .commands => .@"commands/list",
            .files_find => .@"x-ymir/files/find",
            .symbols_find => .@"x-ymir/symbols/find",
        };
    }
};

/// The longest item id of a `!` command that Esc can interrupt.
const COMMAND_ITEM_BYTES_MAX = 128;
const MODE = status_file.MODE_SETTING;
const EFFORT = status_file.THINKING_SETTING;
const usage_format = client_file.usage_format;
const BRANCH_BYTES_MAX = 128;
const MODE_NAMES = status_file.SETTINGS[MODE].values;
const EFFORT_NAMES = status_file.SETTINGS[EFFORT].values;
const MODELS_MAX = 4096;
const MESSAGES_MAX = 256;
const NOTICE_BYTES_MAX = 512;
/// The queued prompts the client keeps; the host's queue is shorter.
pub const QUEUE_ENTRIES_MAX = 64;
const QUEUE_ID_BYTES_MAX = 128;
pub const QueueHandoff = enum { waiting, offered, sent };
const SESSION_BYTES_MAX = client_file.client.SESSION_ID_BYTES_MAX;
/// The open approvals and dialogs the TUI keeps; the oldest one shows as a card.
pub const OPEN_REQUESTS_MAX = 16;
/// The options of a select dialog that the TUI keeps; the rest are cut.
const REQUEST_OPTIONS_MAX = 256;
/// The first lines of the content a call wants to write that its approval card keeps.
const REQUEST_CONTENT_LINES_MAX = 6;
/// The last chat rows that are searched for the call an approval is about.
const REQUEST_CALL_ROWS_MAX = 64;
const LONG_ANSWER_NOTICE = "Answer is too long";
const HOST_CLOSING_NOTICE = "Host is shutting down";
const LINK_BACK_NOTICE = "Reconnected to the host";
/// `NO_REPLY_NOTICE` after the link is back.
const LINK_BACK_NO_REPLY_NOTICE = LINK_BACK_NOTICE ++ ": the action with no reply may have run";
const LINK_DOWN_NOTICE = "Not connected to the host: this action did not run";
/// The link ended after the request could have reached the host.
const NO_REPLY_NOTICE = "No reply from the host: this action may have run";

const RESUME_PAGE_LIMIT: i64 = 50;
const RESUME_INITIAL_PAGES_MAX: u32 = 8;
const RESUME_INITIAL_ROWS_TARGET: u32 = 20;
const CONTINUE_PAGES_MAX: u32 = 10;

pub const StartOutcome = union(enum) {
    ok,
    unknown_model: []const u8,
    ambiguous_model: struct { query: []const u8, matches: model_match.Ambiguous },
};

const Command = popup.Command;
pub const Setting = enum { model, effort, mode };
const setting_names: std.EnumArray(Setting, []const u8) = .init(.{
    .model = "model",
    .effort = "thinking",
    .mode = "mode",
});

/// How a request card takes its answer.
pub const RequestForm = enum { approval, select, questions, confirm, input, editor };

/// One row that the choice marks on the card of an `ask_user` question.
pub const AskRow = union(enum) {
    option: u32,
    number,
    /// The user's own text.
    other,
    /// The model decides.
    decide,
};

pub fn ask_row_count(q: ask.Question) u32 {
    return ask_listed(q) + @intFromBool(q.allow_other) + 1;
}

pub fn ask_row(q: ask.Question, draft: *const ask.Draft, index: u32) AskRow {
    const listed = ask_listed(q);
    if (index < listed) return switch (q.kind) {
        .number => .number,
        .rank => .{ .option = draft.order[index] },
        .choice, .confirm, .text => .{ .option = index },
    };
    return if (q.allow_other and index == listed) .other else .decide;
}

fn ask_listed(q: ask.Question) u32 {
    return if (q.kind == .number) 1 else @intCast(q.options.len);
}

/// A copy of an open `wire.Request`: its text lives in its own arena until the answer.
pub const OpenRequest = struct {
    arena: std.heap.ArenaAllocator,
    id: []const u8,
    kind: wire.RequestKind,
    title: []const u8,
    reason: []const u8,
    message: []const u8,
    options: []const []const u8,
    default_text: []const u8,
    decisions: std.EnumSet(wire.ApprovalDecision),
    /// The chat row of the tool call that waits for this answer; "" when it is not known.
    call: []const u8 = "",
    /// The first lines of the content that the call writes, and the number of lines after them.
    content: []const []const u8 = &.{},
    content_more: u32 = 0,
    /// The questions of an `ask_user` call, with one draft answer for each.
    questions: []const ask.Question = &.{},
    drafts: []ask.Draft = &.{},

    /// The place of question `at` among the questions that show now.
    pub fn question_place(request: *const OpenRequest, at: u32) struct { number: u32, count: u32 } {
        var number: u32 = 0;
        var count: u32 = 0;
        for (0..request.questions.len) |index| {
            if (!ask.visible(request.questions, request.drafts, index)) continue;
            count += 1;
            if (index <= at) number = count;
        }
        return .{ .number = number, .count = count };
    }

    /// The nearest question that shows before or after `at`.
    fn question_beside(request: *const OpenRequest, at: u32, side: enum { before, after }) ?u32 {
        var index = at;
        for (0..request.questions.len) |_| {
            switch (side) {
                .before => if (index == 0) return null else {
                    index -= 1;
                },
                .after => if (index + 1 >= request.questions.len) return null else {
                    index += 1;
                },
            }
            if (ask.visible(request.questions, request.drafts, index)) return index;
        }
        return null;
    }

    pub fn form(request: *const OpenRequest) RequestForm {
        return switch (request.kind) {
            .tool, .command, .file_change => .approval,
            .select => if (request.questions.len > 0) .questions else .select,
            .confirm => .confirm,
            .input => .input,
            .editor => .editor,
        };
    }

    /// The decision at `index` in the server's set, in the order of `wire.ApprovalDecision`.
    pub fn decision_at(request: *const OpenRequest, index: u32) ?wire.ApprovalDecision {
        var decisions = request.decisions.iterator();
        var at: u32 = 0;
        while (decisions.next()) |decision| : (at += 1) {
            if (at == index) return decision;
        }
        return null;
    }

    /// The number of choices a card shows: decisions, options, or yes and no.
    pub fn choice_count(request: *const OpenRequest) u32 {
        return switch (request.form()) {
            .approval => @intCast(request.decisions.count()),
            .select => @intCast(request.options.len),
            .confirm => 2,
            .questions, .input, .editor => 0,
        };
    }
};

pub const Editor = @import("editor.zig");

/// A change that the terminal notifies while its window has no focus.
pub const Alert = enum {
    turn_done,
    turn_failed,
    request,

    pub fn text(alert: Alert) []const u8 {
        return switch (alert) {
            .turn_done => "turn done",
            .turn_failed => "turn failed",
            .request => "waits for an answer",
        };
    }
};

timeline: Timeline,
models_arena: std.heap.ArenaAllocator,
models: []const wire.ModelInfo = &.{},
project: wire.SessionCreateParams,
folder: []const u8,
cwd: []const u8,
home: []const u8 = "",
branch_bytes: [BRANCH_BYTES_MAX]u8 = undefined,
branch_len: u8 = 0,
cost_unknown: bool = false,
raw_cost: ?f64 = null,
turns: i64 = 0,
session_bytes: [SESSION_BYTES_MAX]u8 = undefined,
session_len: u8 = 0,
title_bytes: [NOTICE_BYTES_MAX]u8 = undefined,
title_len: u16 = 0,
notice_bytes: [NOTICE_BYTES_MAX]u8 = undefined,
notice_len: u16 = 0,
workflow_bytes: [subagent_activity.NOW_BYTES_MAX]u8 = undefined,
workflow_len: u16 = 0,
workflow_session_bytes: [SESSION_BYTES_MAX]u8 = undefined,
workflow_session_len: u8 = 0,
status: status_file.Status = .{},
busy: bool = false,
/// The terminal window has the focus: its focus reports (mode 1004) change it.
focused: bool = true,
/// What the terminal notifies next: set only while the window has no focus.
alert: ?Alert = null,
/// When the client saw the running turn start, on the awake clock; null while none runs.
turn_started_ms: ?i64 = null,
/// The provider retry that the running turn waits for; null when the model answers again.
retry: ?client_file.timeline.Retry = null,
/// The next try to reach a lost host; 0 while the link is up.
link_try: u32 = 0,
/// An action got no reply before the link ended: the notice of the new link says so.
reply_lost: bool = false,
/// The snapshot of the session has not come yet; a new link asks for it again.
snapshot_due: bool = false,
editor: Editor = .{},
draft: Editor = .{},
/// The kills of the prompt and the dialog editors; it outlives a prompt.
kill_ring: Editor.KillRing = .{},
/// The text of the large pastes that the prompt shows as tokens.
pastes: Pastes = .{},
/// The images of the prompt and of its draft.
attachments: Attachments = .{},
draft_attachments: Attachments = .{},
/// Where Ctrl+V reads an image; `main` gives the clipboard of the system.
clipboard: clipboard_image.Source = .none,
recall_index: ?u32 = null,
resume_picker: popup.ResumePicker,
model_picker: popup.ModelPicker = .{},
fork_picker: popup.ForkPicker,
settings_overlay: popup.SettingsOverlay,
command_popup: popup.CommandPopup,
help_overlay: popup.HelpOverlay = .{},
subagents: Subagents,
btw_parent_bytes: [SESSION_BYTES_MAX]u8 = undefined,
btw_parent_len: u8 = 0,
btw_side_bytes: [SESSION_BYTES_MAX]u8 = undefined,
btw_side_len: u8 = 0,
page_offset: u32 = 0,
page_rows: u32 = 1,
session_serial: u32 = 0,
theme_preset: theme.Preset = .targino,
tools_expanded: bool = false,
/// Alt+W: a long line of a script card goes on in the next row.
script_wrap: bool = false,
/// Alt+A: the open script cards show all their code, calls and output.
scripts_full: bool = false,
/// Ctrl+T: the thinking rows show their whole text, not one line.
thinking_shown: bool = false,
/// The load of the session that the launch opened.
start_state: StartState = .open,
/// The ids of the calls whose replies did not come yet.
loading: std.enums.EnumArray(LoadStep, ?i64) = .initFill(null),
/// The item of the last `!` command: Esc interrupts it while it runs.
command_item_bytes: [COMMAND_ITEM_BYTES_MAX]u8 = undefined,
command_item_len: u8 = 0,
/// The allocator of the open request copies.
gpa: Allocator,
requests: [OPEN_REQUESTS_MAX]OpenRequest = undefined,
request_count: u8 = 0,
/// The chosen decision, option or yes/no of the oldest open request.
request_choice: u32 = 0,
/// The question that the card of an `ask_user` request shows.
request_question: u32 = 0,
/// The first row that shows of a card text that is longer than its rows.
request_scroll: u32 = 0,
/// The rows of that text in the last frame; 0 when the whole text shows.
request_text_rows: u32 = 0,
/// The text of an input or editor dialog, or of the user's own answer to a question.
request_editor: Editor = .{},
/// Waiting on an external browser/provider login flow initiated by `/login`.
login_pending: bool = false,
login_url_bytes: [512]u8 = @splat(0),
login_url_len: u16 = 0,
login_provider_bytes: [64]u8 = @splat(0),
login_provider_len: u8 = 0,
login_message_bytes: [256]u8 = @splat(0),
login_message_len: u16 = 0,
/// The host sent `x-ymir/host/closing`: the frame loop ends.
host_closing: bool = false,
/// The prompts the host holds for the running turn, oldest first; the arena owns the text.
queue_arena: std.heap.ArenaAllocator,
queue: []wire.QueueEntry = &.{},
queue_handoff: []QueueHandoff = &.{},
/// Selected entry id in the queue strip (empty when the composer has focus).
queue_selected_id_buf: [QUEUE_ID_BYTES_MAX]u8 = undefined,
queue_selected_id_len: u8 = 0,
/// First visible row in delivery order while the queue strip is selected.
queue_scroll: usize = 0,
/// Set when `queue.updated` changes the selected entry under the user; cleared on the next key.
queue_selection_stale: bool = false,
/// Whether the connected host supports `queue/update` (fail-closed until confirmed).
queue_update_supported: bool = false,
/// Whether the current layout has room above the composer to show the queue strip.
queue_strip_can_show: bool = true,
/// Active queue-entry edit state (null when not editing a queued/steer message).
queue_edit: ?QueueEdit = null,
/// Layout-driven cell hit map populated by `Screen.draw` each frame.
hit_map: hit.HitMap = .{},
/// Currently hovered interactive target, or null when off-target.
hover: ?hit.HitKind = null,

pub fn init(
    gpa: Allocator,
    project: wire.SessionCreateParams,
    cwd: []const u8,
    home: []const u8,
) App {
    return .{
        .timeline = .init(gpa),
        .models_arena = .init(gpa),
        .resume_picker = .init(gpa),
        .fork_picker = .init(gpa),
        .settings_overlay = .init(gpa),
        .command_popup = .init(gpa),
        .subagents = .init(gpa),
        .queue_arena = .init(gpa),
        .project = project,
        .folder = std.fs.path.basename(cwd),
        .cwd = cwd,
        .home = home,
        .gpa = gpa,
    };
}

pub fn deinit(app: *App) void {
    app.clear_requests();
    app.command_popup.deinit();
    app.subagents.deinit();
    app.resume_picker.deinit();
    app.model_picker.deinit(app.gpa);
    app.fork_picker.deinit();
    app.settings_overlay.deinit();
    app.models_arena.deinit();
    app.queue_arena.deinit();
    app.clear_queue_edit();
    app.pastes.deinit(app.gpa);
    app.attachments.clear(app.gpa);
    app.draft_attachments.clear(app.gpa);
    app.timeline.deinit();
    app.* = undefined;
}

pub fn session(app: *const App) []const u8 {
    return app.session_bytes[0..app.session_len];
}

pub fn title(app: *const App) []const u8 {
    return if (app.title_len > 0) app.title_bytes[0..app.title_len] else app.folder;
}

/// The window title: `ymir · <project folder> · <session title>`; a title past `buffer` is
/// cut, because the terminal shows only its start.
pub fn window_title(app: *const App, buffer: []u8) []const u8 {
    var w: std.Io.Writer = .fixed(buffer);
    write_title(&w, app) catch |err| switch (err) {
        error.WriteFailed => {},
    };
    return w.buffered();
}

fn write_title(w: *std.Io.Writer, app: *const App) std.Io.Writer.Error!void {
    try w.print("ymir · {s}", .{app.folder});
    if (app.title_len > 0) try w.print(" · {s}", .{app.title_bytes[0..app.title_len]});
}

/// The text of a terminal notice: `ymir · <session title>: <change>`, cut at `buffer`.
pub fn alert_text(app: *const App, alert: Alert, buffer: []u8) []const u8 {
    var w: std.Io.Writer = .fixed(buffer);
    w.print("ymir · {s}: {s}", .{ app.title(), alert.text() }) catch |err| switch (err) {
        error.WriteFailed => {},
    };
    return w.buffered();
}

/// The change to notify, once.
pub fn take_alert(app: *App) ?Alert {
    defer app.alert = null;
    return app.alert;
}

/// Why the TUI is currently blocked waiting on user input (OSC 7501), or null when unblocked.
pub fn blocked_kind(app: *const App) ?renderer.BlockedKind {
    if (app.open_request()) |head| {
        return switch (head.form()) {
            .approval => .permission,
            .select, .questions, .confirm, .input, .editor => .question,
        };
    }
    if (app.login_pending) return .login;
    return null;
}

pub fn login_url(app: *const App) []const u8 {
    return app.login_url_bytes[0..app.login_url_len];
}

pub fn login_provider(app: *const App) []const u8 {
    return app.login_provider_bytes[0..app.login_provider_len];
}

pub fn login_message(app: *const App) []const u8 {
    return app.login_message_bytes[0..app.login_message_len];
}

fn clear_login_state(app: *App) void {
    app.login_pending = false;
    app.login_url_len = 0;
    app.login_provider_len = 0;
    app.login_message_len = 0;
}

fn set_login_url(app: *App, url: []const u8) void {
    const n: u16 = @intCast(@min(url.len, app.login_url_bytes.len));
    @memcpy(app.login_url_bytes[0..n], url[0..n]);
    app.login_url_len = n;
}

fn set_login_provider(app: *App, provider: []const u8) void {
    const n: u8 = @intCast(@min(provider.len, app.login_provider_bytes.len));
    @memcpy(app.login_provider_bytes[0..n], provider[0..n]);
    app.login_provider_len = n;
}

fn set_login_message(app: *App, message: []const u8) void {
    const n: u16 = @intCast(@min(message.len, app.login_message_bytes.len));
    @memcpy(app.login_message_bytes[0..n], message[0..n]);
    app.login_message_len = n;
}

fn raise(app: *App, alert: Alert) void {
    if (!app.focused) app.alert = alert;
}
pub fn notice(app: *const App) []const u8 {
    return app.notice_bytes[0..app.notice_len];
}

pub fn workflow_text(app: *const App) []const u8 {
    return app.workflow_bytes[0..app.workflow_len];
}

pub fn is_full_mode(app: *const App) bool {
    return app.status.current[MODE] == @backingInt(status_file.Mode.full);
}

pub fn tools_mode_all(app: *const App) bool {
    const idx = status_file.setting_index("tools_mode") orelse return false;
    const val = app.status.value_name(idx) orelse return false;
    const ToolsMode = enum { all, codemode };
    return std.meta.stringToEnum(ToolsMode, val) == .all;
}
pub fn is_btw_session(app: *const App) bool {
    if (app.session_len == 0 or app.btw_side_len == 0) return false;
    return std.mem.eql(u8, app.session(), app.btw_side_bytes[0..app.btw_side_len]);
}

pub fn has_open_overlay(app: *const App) bool {
    return app.settings_overlay.open or app.status.usage.shown or
        app.resume_picker.open or app.model_picker.open or app.fork_picker.open or
        app.help_overlay.open or app.subagents.open;
}

pub fn close_overlays(app: *App) void {
    app.settings_overlay.close();
    app.status.usage.shown = false;
    app.resume_picker.close();
    app.model_picker.close();
    app.fork_picker.close();
    app.help_overlay.close();
    app.subagents.close();
    app.command_popup.close();
    app.hover = null;
}

pub fn is_hovered(app: *const App, kind: hit.HitKind) bool {
    const cur = app.hover orelse return false;
    return cur.eql(kind);
}
pub fn branch(app: *const App) []const u8 {
    return app.branch_bytes[0..app.branch_len];
}

pub fn cwd_display(app: *const App, buf: []u8) []const u8 {
    if (app.home.len > 0 and std.mem.startsWith(u8, app.cwd, app.home)) {
        const rest = app.cwd[app.home.len..];
        if (rest.len == 0) return "~";
        if (rest[0] == '/') {
            return std.mem.print(buf, "~{s}", .{rest}) catch app.cwd;
        }
    }
    return app.cwd;
}

pub fn provider_name(app: *const App) []const u8 {
    const provider, _ = std.mem.cutScalar(u8, app.status.model(), '/') orelse return "";
    return provider;
}

fn is_subscription_provider(provider: []const u8) bool {
    const SubProvider = enum {
        @"claude-subscription",
        @"openai-chatgpt",
        @"openai-codex",
        @"claude-code",
        antigravity,
    };
    return std.meta.stringToEnum(SubProvider, provider) != null;
}

fn safe_money(buf: *[usage_format.TEXT_MAX]u8, amount: f64) []const u8 {
    if (!std.math.isFinite(amount) or amount <= 0) return "$0.00";
    return usage_format.money(buf, amount);
}

/// Format cost for the footer: $0.00 before first turn, $X.XX when priced, (sub) or $X.XX (sub)
/// when unknown on subscription backends; never $?.
pub fn format_cost(app: *const App, buf: *[usage_format.TEXT_MAX]u8) []const u8 {
    var money_buf: [usage_format.TEXT_MAX]u8 = undefined;
    if (app.status.tree_cost) |tree| {
        if (tree.unknown > 0) {
            if (tree.total > 0 and std.math.isFinite(tree.total)) {
                const usd = safe_money(&money_buf, tree.total);
                return std.mem.print(buf, "{s} (sub)", .{usd}) catch "(sub)";
            }
            return "(sub)";
        }
        return safe_money(buf, tree.total);
    }
    if (app.cost_unknown) {
        if (app.raw_cost) |raw| {
            if (raw > 0 and std.math.isFinite(raw)) {
                const usd = safe_money(&money_buf, raw);
                return std.mem.print(buf, "{s} (sub)", .{usd}) catch "(sub)";
            }
        }
        return "(sub)";
    }
    if (app.status.effective_cost()) |amount| {
        return safe_money(buf, amount);
    }
    if (is_subscription_provider(app.provider_name()) and
        (app.turns > 0 or app.status.input > 0 or app.status.output > 0 or
            app.status.cache_read > 0 or app.status.cache_write > 0))
    {
        return "(sub)";
    }
    return "$0.00";
}
pub fn update_subagent(app: *App, info: wire.SubagentInfo) void {
    app.subagents.update(info);
    if (info.workflow) |wf| {
        const line = subagent_activity.workflow_line(.{
            .name = wf.name,
            .step = wf.step,
            .verb = wf.verb,
            .state = subagent_activity.WorkflowState.parse(wf.state),
            .reason = wf.reason,
        }, &app.workflow_bytes);
        app.workflow_len = @intCast(line.len);
        app.workflow_session_len = @intCast(@min(info.session.len, app.workflow_session_bytes.len));
        @memcpy(
            app.workflow_session_bytes[0..app.workflow_session_len],
            info.session[0..app.workflow_session_len],
        );
    } else if (app.workflow_session_len > 0 and
        std.mem.eql(u8, app.workflow_session_bytes[0..app.workflow_session_len], info.session))
    {
        app.workflow_len = 0;
        app.workflow_session_len = 0;
    }
}

fn set_title(app: *App, value: []const u8) void {
    app.title_len = @intCast(@min(value.len, app.title_bytes.len));
    @memcpy(app.title_bytes[0..app.title_len], value[0..app.title_len]);
}

fn set_notice(app: *App, value: []const u8) void {
    app.notice_len = @intCast(@min(value.len, app.notice_bytes.len));
    @memcpy(app.notice_bytes[0..app.notice_len], value[0..app.notice_len]);
}

/// The link to the host is back and its subscriptions replay. A session whose snapshot did not
/// come loads again: its reply went with the old link. When this link ends too, the next read
/// of the host sees it.
pub fn relinked(app: *App, client: *Client) Error!void {
    if (app.session_len > 0 and app.loading_session()) {
        app.open(client, app.session()) catch |err| switch (err) {
            error.Closed, error.NotConnected => return,
            else => |rest| return rest,
        };
    }
    app.link_try = 0;
    app.set_notice(if (app.reply_lost) LINK_BACK_NO_REPLY_NOTICE else LINK_BACK_NOTICE);
    app.reply_lost = false;
}

pub fn report(app: *App, client: *const Client, err: Error) void {
    if (err == error.Closed) app.reply_lost = true;
    app.set_notice(switch (err) {
        error.Remote => client.last_error.message(),
        error.Closed => NO_REPLY_NOTICE,
        error.NotConnected => LINK_DOWN_NOTICE,
        else => @errorName(err),
    });
}

pub fn start(
    app: *App,
    client: *Client,
    arena: Allocator,
    launch: cli.TuiLaunch,
) Error!StartOutcome {
    if (launch.theme) |preset| {
        app.theme_preset = switch (preset) {
            .targino => .targino,
            .terminal => .terminal,
        };
    }
    var started_fresh_notice = false;
    const target_id: ?[]const u8 = switch (launch.session) {
        .new, .no_session => blk: {
            if (!client.serves(.@"session/create")) break :blk null;
            const created = try client.call(arena, .@"session/create", app.project);
            break :blk created.session.id;
        },
        .continue_last => blk: {
            if (try app.find_latest_session(client, arena)) |id| break :blk id;
            if (!client.serves(.@"session/create")) break :blk null;
            const created = try client.call(arena, .@"session/create", app.project);
            started_fresh_notice = true;
            break :blk created.session.id;
        },
        .resume_picker => blk: {
            try app.open_resume(client, arena);
            break :blk null;
        },
        .session => |id| id,
    };
    if (target_id) |id| {
        const outcome = try app.apply_launch_settings(client, arena, id, launch);
        if (outcome != .ok) return outcome;
        try app.open(client, id);
        if (started_fresh_notice) app.set_notice("No previous session; started new session");
    }
    if (app.loading_session()) app.start_state = .opening;
    return .ok;
}

fn apply_launch_settings(
    app: *App,
    client: *Client,
    arena: Allocator,
    session_id: []const u8,
    launch: cli.TuiLaunch,
) Error!StartOutcome {
    var resolved_model: ?[]const u8 = null;
    if (launch.model) |query| {
        if (client.serves(.@"model/list")) {
            const listed = try client.call(arena, .@"model/list", .{
                .session = session_id,
                .project = app.project.project,
                .root = app.project.root,
            });
            switch (model_match.match(listed.models, query)) {
                .unique => |m| {
                    resolved_model = try std.fmt.allocPrint(
                        arena,
                        "{s}/{s}",
                        .{ m.provider, m.id },
                    );
                },
                .ambiguous => |amb| return .{
                    .ambiguous_model = .{ .query = query, .matches = amb },
                },
                .none => return .{ .unknown_model = query },
            }
        } else if (std.mem.findScalar(u8, query, '/') != null) {
            resolved_model = query;
        } else {
            return .{ .unknown_model = query };
        }
    }
    if (client.serves(.@"settings/write")) {
        if (resolved_model) |model| {
            _ = try client.call(arena, .@"settings/write", .{
                .session = session_id,
                .scope = .session,
                .key = "model",
                .value = .{ .string = model },
            });
        }
        if (launch.thinking) |thinking| {
            _ = try client.call(arena, .@"settings/write", .{
                .session = session_id,
                .scope = .session,
                .key = "thinking",
                .value = .{ .string = @tagName(thinking) },
            });
        }
        if (launch.mode) |mode| {
            _ = try client.call(arena, .@"settings/write", .{
                .session = session_id,
                .scope = .session,
                .key = "mode",
                .value = .{ .string = @tagName(mode) },
            });
        }
        if (launch.theme) |preset| {
            _ = try client.call(arena, .@"settings/write", .{
                .session = session_id,
                .scope = .session,
                .key = "theme",
                .value = .{ .string = @tagName(preset) },
            });
        }
    }
    return .ok;
}

fn find_latest_session(app: *App, client: *Client, arena: Allocator) Error!?[]const u8 {
    if (!client.serves(.@"project/sessions")) return null;
    var cursor: ?[]const u8 = null;
    for (0..CONTINUE_PAGES_MAX) |_| {
        const listed = try client.call(arena, .@"project/sessions", .{
            .project = app.project.project,
            .root = app.project.root,
            .limit = RESUME_PAGE_LIMIT,
            .before = cursor,
        });
        for (listed.sessions[0..@min(200, listed.sessions.len)]) |entry| {
            if (popup.ResumePicker.is_resumable(entry)) return entry.id;
        }
        cursor = listed.next orelse return null;
    }
    return null;
}

/// Starts the calls that load session `id` and returns: the frames draw while the replies
/// come, and `poll_loading` takes them.
fn open(app: *App, client: *Client, id: []const u8) Error!void {
    if (id.len == 0 or id.len > app.session_bytes.len) return error.SessionIdTooLong;
    const same = app.session_len > 0 and std.mem.eql(u8, app.session(), id);
    if (app.session_len > 0 and !same) {
        if (client.serves(.@"session/unsubscribe")) {
            _ = try client.unsubscribe(app.session());
        }
        app.session_len = 0;
    }
    app.cancel_loading(client);
    // The open session still needs its snapshot when this call fails.
    app.snapshot_due = same;
    const subscribe = try client.begin_subscribe(.{
        .session = id,
        .root = app.project.root,
        .snapshot = .full,
    });
    app.loading.set(.subscribe, subscribe);
    // `id` may be `app.session()` itself.
    @memmove(app.session_bytes[0..id.len], id);
    app.session_len = @intCast(id.len);
    app.snapshot_due = true;
    if (!same) {
        app.timeline.clear();
        app.clear_requests();
        app.recall_index = null;
        app.page_offset = 0;
        app.session_serial +%= 1;
        app.set_notice("");
        app.command_item_len = 0;
        app.workflow_len = 0;
        app.workflow_session_len = 0;
        app.editor = .{};
        app.draft = .{};
        app.attachments.clear(app.gpa);
        app.draft_attachments.clear(app.gpa);
        app.resume_picker.close();
        app.model_picker.close();
        app.fork_picker.close();
        app.settings_overlay.close();
        app.settings_overlay.clear_settings();
        app.settings_overlay.clear_providers();
        app.help_overlay.close();
        app.subagents.reset();
        app.clear_queue_selection();
        app.clear_queue_edit();
        app.queue_update_supported = client.serves(.@"queue/update");
        app.command_popup.set_served(client.served);
        app.tools_expanded = false;
        app.script_wrap = false;
        app.scripts_full = false;
        app.thinking_shown = false;
        app.branch_len = 0;
        app.cost_unknown = false;
        app.raw_cost = null;
        app.turns = 0;
        app.clear_login_state();
        app.status.usage.select(.quota);
        app.status.clear();
        app.status.usage.enabled = client.serves(client_file.provider_usage.METHOD);
    }
    app.status.usage.source_changed();
    if (client.serves(.@"session/read")) {
        const read = try client.begin_async(.session_read, .@"session/read", .{
            .session = app.session(),
        }, .{});
        app.loading.set(.session_read, read);
    }
    if (client.serves(.@"settings/read")) {
        const settings = try client.begin_async(.settings_read, .@"settings/read", .{
            .session = app.session(),
            .keys = SETTING_KEYS,
        }, .{});
        app.loading.set(.settings, settings);
    }
    if (client.serves(.@"commands/list")) {
        const listed = try client.begin_async(.commands_list, .@"commands/list", .{
            .session = app.session(),
        }, .{});
        app.loading.set(.commands, listed);
    }
}

/// The snapshot of the session has not come yet.
pub fn loading_session(app: *const App) bool {
    return app.snapshot_due;
}

fn cancel_loading(app: *App, client: *Client) void {
    for (std.enums.values(LoadStep)) |step| {
        const id = app.loading.get(step) orelse continue;
        client.cancel_async_id(id);
        app.loading.set(step, null);
    }
}

/// Takes the replies of `open` that came; true when one came.
fn poll_loading(app: *App, client: *Client, arena: Allocator) Error!bool {
    var changed = false;
    inline for (comptime std.enums.values(LoadStep)) |step| {
        if (app.loading.get(step)) |id| {
            if (try app.poll_step(client, arena, step, id)) changed = true;
        }
    }
    return changed;
}

fn poll_step(
    app: *App,
    client: *Client,
    arena: Allocator,
    comptime step: LoadStep,
    id: i64,
) Error!bool {
    const reply = client.poll_async(arena, step.method(), id) catch |err| {
        app.loading.set(step, null);
        switch (err) {
            error.Remote, error.Timeout => {
                app.report(client, err);
                if (step == .subscribe) app.start_ended(.failed);
                return true;
            },
            else => |rest| return rest,
        }
    };
    const result = reply orelse return false;
    app.loading.set(step, null);
    switch (step) {
        .subscribe => {
            app.take_snapshot(client, arena, result) catch |err| switch (err) {
                error.NoSnapshot, error.BadMessage => {
                    app.report(client, err);
                    app.start_ended(.failed);
                    return true;
                },
                else => |rest| return rest,
            };
            app.start_ended(.open);
        },
        .session_read => {
            app.apply_session_stats(result.stats);
            app.take_settings(result.settings);
        },
        .settings => app.take_settings(result.settings),
        .commands => try app.command_popup.set_remote(result),
        .files_find => try app.command_popup.set_found_files(result),
        .symbols_find => try app.command_popup.set_found_symbols(result),
    }
    return true;
}

/// Asks the host for the paths or definitions of the `@` mention that ends the prompt.
fn find_mentions(app: *App, client: *Client) Error!void {
    if (app.session_len == 0) return;
    const find = app.command_popup.find_wanted() orelse return;
    switch (find.listing) {
        .commands, .mode_values, .thinking_values, .theme_values, .access_values => unreachable,
        .files => {
            if (!client.serves(.@"x-ymir/files/find")) return;
            if (app.loading.get(.files_find)) |id| client.cancel_async_id(id);
            app.loading.set(.files_find, try client.begin_async(
                .files_find,
                .@"x-ymir/files/find",
                .{ .session = app.session(), .query = find.query },
                .{},
            ));
        },
        .symbols => {
            if (!client.serves(.@"x-ymir/symbols/find")) return;
            if (app.loading.get(.symbols_find)) |id| client.cancel_async_id(id);
            app.loading.set(.symbols_find, try client.begin_async(
                .symbols_find,
                .@"x-ymir/symbols/find",
                .{
                    .session = app.session(),
                    .path = if (find.path.len > 0) find.path else null,
                    .query = find.query,
                },
                .{},
            ));
        },
    }
    app.command_popup.mark_asked();
}

/// The item of the last `!` command while it runs.
fn running_command(app: *const App) ?[]const u8 {
    const item = app.command_item_bytes[0..app.command_item_len];
    if (item.len == 0) return null;
    // Before its first event the command runs too.
    const index = app.timeline.find(item) orelse return item;
    return switch (app.timeline.row(index).state) {
        .pending, .running => item,
        .completed, .failed => null,
    };
}

/// A session loaded, or failed to: a failure of the one the launch opened ends the program.
fn start_ended(app: *App, state: StartState) void {
    std.debug.assert(state != .opening);
    app.snapshot_due = false;
    if (app.start_state == .opening) app.start_state = state;
}

fn take_snapshot(
    app: *App,
    client: *Client,
    arena: Allocator,
    result: wire.SubscribeResult,
) Error!void {
    const snapshot = result.snapshot orelse return error.NoSnapshot;
    if (!std.mem.eql(u8, snapshot.session.id, app.session())) return error.BadMessage;
    try app.timeline.load(arena, snapshot);
    app.clear_requests();
    for (snapshot.requests) |request| _ = try app.push_request(request);
    if (snapshot.stats) |stats| app.apply_session_stats(stats);
    app.set_title(snapshot.session.title);
    app.busy = app.timeline.turn_status == .running;
    app.retry = null;
    app.recall_index = null;
    app.page_offset = 0;
    for (snapshot.subagents) |subagent| app.update_subagent(subagent);
    try app.refresh_vcs(client, arena);
    try app.refresh_queue(client, arena);
}

/// The queue of a session that the client did not follow: `queue.updated` keeps it after.
fn refresh_queue(app: *App, client: *Client, arena: Allocator) Error!void {
    app.queue_update_supported = client.serves(.@"queue/update");
    if (!client.serves(.@"queue/list")) return app.set_queue(&.{});
    const result = client.call(arena, .@"queue/list", .{
        .session = app.session(),
    }) catch |err| switch (err) {
        error.Remote => return app.set_queue(&.{}),
        else => |rest| return rest,
    };
    try app.set_queue(result.queue);
}

pub fn queue_selected(app: *const App) bool {
    return app.queue_selected_id_len > 0 and app.queue.len > 0;
}

pub fn queue_selected_id(app: *const App) ?[]const u8 {
    if (!app.queue_selected()) return null;
    return app.queue_selected_id_buf[0..app.queue_selected_id_len];
}

pub fn queue_handoff_of(app: *const App, raw_index: usize) QueueHandoff {
    if (raw_index < app.queue_handoff.len) return app.queue_handoff[raw_index];
    return .waiting;
}

pub fn queue_selected_order_index(app: *const App, order: []const u32) ?usize {
    const id = app.queue_selected_id() orelse return null;
    for (order, 0..) |raw, idx| {
        if (std.mem.eql(u8, app.queue[raw].id, id)) return idx;
    }
    return null;
}

fn select_queue_id(app: *App, id: []const u8) void {
    if (id.len == 0 or id.len > app.queue_selected_id_buf.len) {
        app.clear_queue_selection();
        return;
    }
    @memcpy(app.queue_selected_id_buf[0..id.len], id);
    app.queue_selected_id_len = @intCast(id.len);
}

pub fn clear_queue_selection(app: *App) void {
    app.queue_selected_id_len = 0;
    app.queue_scroll = 0;
    app.queue_selection_stale = false;
}

/// Copies the entries the strip shows; the copies of the queue before go.
pub fn set_queue(app: *App, entries: []const wire.QueueEntry) Error!void {
    try app.set_queue_with_handoff(entries, &.{});
}

/// Copies the entries and their handoff states; selection follows the entry id.
pub fn set_queue_with_handoff(
    app: *App,
    entries: []const wire.QueueEntry,
    handoffs: []const QueueHandoff,
) Error!void {
    var old_order_buf: [QUEUE_ENTRIES_MAX]u32 = undefined;
    const old_order = client_file.queue_order.delivery_order(app.queue, &old_order_buf);
    const old_pos = app.queue_selected_order_index(old_order);
    const had_selection = app.queue_selected_id_len > 0;

    _ = app.queue_arena.reset(.retain_capacity);
    const arena = app.queue_arena.allocator();
    const count = @min(entries.len, QUEUE_ENTRIES_MAX);
    const copies = try arena.alloc(wire.QueueEntry, count);
    const h_copies = try arena.alloc(QueueHandoff, count);
    for (entries[0..count], copies, h_copies, 0..) |entry, *copy, *h_copy, idx| {
        copy.* = .{
            .id = try arena.dupe(u8, entry.id),
            .text = try arena.dupe(u8, entry.text),
            .mode = entry.mode,
            .image_count = entry.image_count,
        };
        h_copy.* = if (idx < handoffs.len) handoffs[idx] else .waiting;
    }
    app.queue = copies;
    app.queue_handoff = h_copies;

    if (!had_selection) return;
    if (app.queue.len == 0) {
        app.clear_queue_selection();
        return;
    }
    var new_order_buf: [QUEUE_ENTRIES_MAX]u32 = undefined;
    const new_order = client_file.queue_order.delivery_order(app.queue, &new_order_buf);
    if (app.queue_selected_order_index(new_order) != null) return;
    // The selected entry was read or removed under us: move to the next row, then previous,
    // and guard against stray action keys until the next key press.
    const next_pos = @min(old_pos orelse 0, new_order.len - 1);
    app.select_queue_id(app.queue[new_order[next_pos]].id);
    app.queue_selection_stale = true;
}

fn parse_queue_handoffs(
    arena: Allocator,
    data: std.json.Value,
    count: usize,
) Error![]const QueueHandoff {
    const out = try arena.alloc(QueueHandoff, count);
    @memset(out, .waiting);
    if (data != .array) return out;
    const items = data.array.items;
    for (0..@min(count, items.len)) |i| {
        if (items[i] != .object) continue;
        const val = items[i].object.get("handoff") orelse continue;
        if (val != .string) continue;
        if (std.meta.stringToEnum(QueueHandoff, val.string)) |handoff| out[i] = handoff;
    }
    return out;
}

fn remove_local_queue_entry(app: *App, raw_index: usize) void {
    if (raw_index >= app.queue.len) return;
    var i = raw_index;
    while (i + 1 < app.queue.len) : (i += 1) {
        app.queue[i] = app.queue[i + 1];
        if (i + 1 < app.queue_handoff.len) app.queue_handoff[i] = app.queue_handoff[i + 1];
    }
    app.queue = app.queue[0 .. app.queue.len - 1];
    if (app.queue_handoff.len > app.queue.len) {
        app.queue_handoff = app.queue_handoff[0..app.queue.len];
    }
}

/// Alt+Up from the composer: select the last message in the queue strip.
pub fn select_queue_strip(app: *App) void {
    if (app.queue_edit != null) {
        app.set_notice("Finish or cancel the current edit first");
        return;
    }
    if (app.queue.len == 0 or !app.queue_strip_can_show) return;
    var order_buf: [QUEUE_ENTRIES_MAX]u32 = undefined;
    const order = client_file.queue_order.delivery_order(app.queue, &order_buf);
    app.select_queue_id(app.queue[order[order.len - 1]].id);
    app.queue_scroll = order.len;
    app.queue_selection_stale = false;
}

pub fn queue_edit_mode(app: *const App) ?wire.TurnMode {
    return if (app.queue_edit) |qe| qe.mode else null;
}

const QueueEdit = struct {
    mode: wire.TurnMode = .queue,
    before_buf: [QUEUE_ID_BYTES_MAX]u8 = undefined,
    before_len: u8 = 0,
    original_text: []u8 = &.{},
    original_images: Attachments = .{},
    saved_draft_text: []u8 = &.{},
    saved_draft_cursor: usize = 0,
    saved_attachments: Attachments = .{},
    saved_pastes: Pastes = .{},
    has_saved_draft: bool = false,

    fn before(self: *const QueueEdit) ?[]const u8 {
        if (self.before_len == 0) return null;
        return self.before_buf[0..self.before_len];
    }

    fn deinit(self: *QueueEdit, gpa: Allocator) void {
        if (self.original_text.len > 0) gpa.free(self.original_text);
        self.original_images.clear(gpa);
        if (self.saved_draft_text.len > 0) gpa.free(self.saved_draft_text);
        self.saved_attachments.clear(gpa);
        self.saved_pastes.deinit(gpa);
        self.* = .{};
    }
};

fn clear_queue_edit(app: *App) void {
    if (app.queue_edit) |*edit_state| {
        edit_state.deinit(app.gpa);
        app.queue_edit = null;
    }
}

fn finish_queue_edit_restore_draft(app: *App) void {
    var edit_state = app.queue_edit orelse return;
    app.queue_edit = null;
    app.editor = .{};
    app.pastes.clear(app.gpa);
    app.attachments.clear(app.gpa);
    if (edit_state.has_saved_draft) {
        if (edit_state.saved_draft_text.len > 0) {
            _ = app.editor.prefill(edit_state.saved_draft_text);
            app.editor.move_to(@min(edit_state.saved_draft_cursor, app.editor.len));
        }
        app.attachments = edit_state.saved_attachments;
        edit_state.saved_attachments = .{};
        app.pastes = edit_state.saved_pastes;
        edit_state.saved_pastes = .{};
    }
    edit_state.deinit(app.gpa);
}

fn start_turn_with_before_fallback(
    client: *Client,
    arena: Allocator,
    params: wire.TurnStartParams,
) Error!wire.TurnStartResult {
    return client.call(arena, .@"turn/start", params) catch |err| switch (err) {
        error.Remote => {
            if (params.before != null and client.last_error.kind == .invalid_params) {
                var fallback = params;
                fallback.before = null;
                return client.call(arena, .@"turn/start", fallback);
            }
            return err;
        },
        else => return err,
    };
}

fn cancel_queue_edit(app: *App, client: *Client, arena: Allocator) Error!void {
    const edit_state = if (app.queue_edit) |*qe| qe else return;
    if (app.session_len == 0) {
        app.finish_queue_edit_restore_draft();
        try app.command_popup.sync_editor(app.editor.text());
        return;
    }
    const orig_images = try edit_state.original_images.wire_images(arena);
    const started = start_turn_with_before_fallback(client, arena, .{
        .session = app.session(),
        .input = .{
            .text = edit_state.original_text,
            .images = orig_images,
        },
        .mode = edit_state.mode,
        .before = edit_state.before(),
    }) catch |err| switch (err) {
        error.Remote => return app.report(client, err),
        else => |rest| return rest,
    };
    if (started.item.len > 0 or started.queued) app.busy = true;
    app.finish_queue_edit_restore_draft();
    try app.command_popup.sync_editor(app.editor.text());
}

/// Key handling while a row in the queue strip is selected.
fn queue_strip_input(
    app: *App,
    client: *Client,
    arena: Allocator,
    key: event.Key,
) Error!void {
    var order_buf: [QUEUE_ENTRIES_MAX]u32 = undefined;
    const order = client_file.queue_order.delivery_order(app.queue, &order_buf);
    const sel = app.queue_selected_order_index(order) orelse {
        app.clear_queue_selection();
        return;
    };
    const raw = order[sel];
    const entry = app.queue[raw];
    const handoff = app.queue_handoff_of(raw);
    const is_sent = entry.mode == .steer and handoff == .sent;

    const plain = !key.mods.ctrl and !key.mods.alt and !key.mods.super and !key.mods.shift;
    const alt_only = key.mods.alt and !key.mods.ctrl and !key.mods.super and !key.mods.shift;

    if (key.code == .escape) {
        app.clear_queue_selection();
        return;
    }
    if (!app.queue_strip_can_show) {
        app.clear_queue_selection();
        return;
    }
    if (key.code == .up and plain) {
        app.queue_selection_stale = false;
        if (sel > 0) app.select_queue_id(app.queue[order[sel - 1]].id);
        return;
    }
    if (key.code == .down and plain) {
        app.queue_selection_stale = false;
        if (sel + 1 < order.len) app.select_queue_id(app.queue[order[sel + 1]].id);
        return;
    }
    // If the list changed under the selection, ignore this action key and disarm the guard.
    if (app.queue_selection_stale) {
        app.queue_selection_stale = false;
        return;
    }
    if (is_sent) return;

    if ((key.code == .up or key.code == .down) and alt_only) {
        const dir: wire.QueueMove = if (key.code == .up) .up else .down;
        const neighbor_order: usize = switch (dir) {
            .up => if (sel > 0) sel - 1 else return,
            .down => if (sel + 1 < order.len) sel + 1 else return,
        };
        const neighbor_raw = order[neighbor_order];
        if (app.queue[neighbor_raw].mode != entry.mode) return;
        if (entry.mode == .steer and app.queue_handoff_of(neighbor_raw) == .sent) return;
        if (!client.serves(.@"queue/update")) {
            app.set_notice("This host does not support moving queued prompts");
            return;
        }
        const id = try arena.dupe(u8, entry.id);
        _ = client.call(arena, .@"queue/update", .{
            .session = app.session(),
            .id = id,
            .move = dir,
        }) catch |err| switch (err) {
            error.Remote => return app.report(client, err),
            else => |rest| return rest,
        };
        return;
    }

    if (key.code == .enter and plain) {
        try app.edit_queue_entry(client, arena, raw);
        return;
    }

    if (key.code == .codepoint and plain) {
        switch (key.codepoint) {
            's' => {
                if (entry.mode != .queue) return;
                if (!client.serves(.@"queue/update")) {
                    app.set_notice("This host does not support changing queue mode");
                    return;
                }
                const id = try arena.dupe(u8, entry.id);
                _ = client.call(arena, .@"queue/update", .{
                    .session = app.session(),
                    .id = id,
                    .mode = .steer,
                }) catch |err| switch (err) {
                    error.Remote => return app.report(client, err),
                    else => |rest| return rest,
                };
            },
            'b' => {
                if (entry.mode != .steer) return;
                if (!client.serves(.@"queue/update")) {
                    app.set_notice("This host does not support changing queue mode");
                    return;
                }
                const id = try arena.dupe(u8, entry.id);
                _ = client.call(arena, .@"queue/update", .{
                    .session = app.session(),
                    .id = id,
                    .mode = .queue,
                }) catch |err| switch (err) {
                    error.Remote => return app.report(client, err),
                    else => |rest| return rest,
                };
            },
            'x' => {
                if (entry.mode != .queue) return;
                if (!client.serves(.@"queue/cancel")) {
                    app.set_notice("This host does not support removing a queued prompt");
                    return;
                }
                const id = try arena.dupe(u8, entry.id);
                _ = client.call(arena, .@"queue/cancel", .{
                    .session = app.session(),
                    .id = id,
                }) catch |err| switch (err) {
                    error.Remote => return app.report(client, err),
                    else => |rest| return rest,
                };
                app.remove_local_queue_entry(raw);
                if (app.queue.len == 0) {
                    app.clear_queue_selection();
                } else {
                    var next_order_buf: [QUEUE_ENTRIES_MAX]u32 = undefined;
                    const next_order = client_file.queue_order.delivery_order(
                        app.queue,
                        &next_order_buf,
                    );
                    const next_pos = @min(sel, next_order.len - 1);
                    app.select_queue_id(app.queue[next_order[next_pos]].id);
                    app.queue_selection_stale = false;
                }
            },
            else => {},
        }
    }
}

/// Takes a queued prompt back into the editor and returns focus to the composer.
fn edit_queue_entry(
    app: *App,
    client: *Client,
    arena: Allocator,
    raw_index: usize,
) Error!void {
    if (app.queue_edit != null) {
        app.set_notice("Finish or cancel the current edit first");
        return;
    }
    if (raw_index >= app.queue.len) return;
    if (!client.serves(.@"queue/cancel")) {
        app.set_notice("This host does not support taking back a queued prompt");
        return;
    }
    const target = app.queue[raw_index];
    if (target.image_count > 0 and !client.cancel_returns_images) {
        app.set_notice("This older host cannot return images; the prompt stays queued");
        return;
    }
    if (target.image_count > prompt_image.COUNT_MAX) {
        app.set_notice("The images of the queued prompt do not fit; remove images first");
        return;
    }
    // A `queue.updated` during the call replaces the copies.
    const id = try arena.dupe(u8, target.id);
    const text = try arena.dupe(u8, target.text);
    const orig_mode = target.mode;
    const before_id: ?[]const u8 = if (raw_index + 1 < app.queue.len)
        try arena.dupe(u8, app.queue[raw_index + 1].id)
    else
        null;
    const image_count = target.image_count;
    const cancelled = client.call(arena, .@"queue/cancel", .{
        .session = app.session(),
        .id = id,
    }) catch |err| switch (err) {
        error.Remote => {
            if (client.last_error.kind == .conflict) {
                app.clear_queue_selection();
                app.set_notice("The agent already read this message");
                return;
            }
            return app.report(client, err);
        },
        else => |rest| return rest,
    };

    // Perform all fallible allocations before mutating app state or moving ownership.
    var edit_state: QueueEdit = .{ .mode = orig_mode };
    errdefer edit_state.deinit(app.gpa);
    if (before_id) |bid| {
        if (bid.len > 0 and bid.len <= edit_state.before_buf.len) {
            @memcpy(edit_state.before_buf[0..bid.len], bid);
            edit_state.before_len = @intCast(bid.len);
        }
    }
    edit_state.original_text = try app.gpa.dupe(u8, text);

    var edit_attachments: Attachments = .{};
    errdefer edit_attachments.clear(app.gpa);
    var first_image_err: ?struct { err: prompt_image.Error, name: []const u8 } = null;
    for (cancelled.images) |image| {
        edit_state.original_images.restore(app.gpa, image.name, image.base64) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (first_image_err == null) first_image_err = .{ .err = err, .name = image.name };
        };
        edit_attachments.restore(app.gpa, image.name, image.base64) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (first_image_err == null) first_image_err = .{ .err = err, .name = image.name };
        };
    }

    const has_draft = app.editor.len > 0 or app.attachments.count > 0;
    if (has_draft) {
        edit_state.has_saved_draft = true;
        if (app.editor.len > 0) {
            edit_state.saved_draft_text = try app.gpa.dupe(u8, app.editor.text());
            edit_state.saved_draft_cursor = app.editor.cursor;
        }
    }

    var next_editor: Editor = .{};
    const text_fit = next_editor.insert(text, .block);
    try app.command_popup.sync_editor(next_editor.text());

    // Point of no return: no fallible operations below this line.
    if (has_draft) {
        edit_state.saved_attachments = app.attachments;
        app.attachments = .{};
        edit_state.saved_pastes = app.pastes;
        app.pastes = .{};
    } else {
        app.pastes.clear(app.gpa);
        app.attachments.clear(app.gpa);
    }
    app.remove_local_queue_entry(raw_index);
    app.clear_queue_selection();
    app.editor = next_editor;
    app.attachments = edit_attachments;
    app.recall_index = null;
    app.page_offset = 0;
    if (!text_fit) app.set_notice("Prompt is too long");
    if (first_image_err) |img_err| {
        app.report_image(img_err.err, img_err.name) catch unreachable;
    }
    // The runner of the session can be older than the host that spoke for it.
    if (cancelled.images.len < image_count) {
        const lost = image_count - cancelled.images.len;
        var note: [NOTICE_BYTES_MAX]u8 = undefined;
        const text_format = "The host did not return {d} image{s} of this prompt";
        const plural = if (lost == 1) "" else "s";
        app.set_notice(std.mem.print(&note, text_format, .{ lost, plural }) catch unreachable);
    }
    app.queue_edit = edit_state;
}

fn create(app: *App, client: *Client, arena: Allocator) Error!void {
    const created = try client.call(arena, .@"session/create", app.project);
    try app.open(client, created.session.id);
}

fn apply_setting(app: *App, value: wire.SettingValue) void {
    app.status.set_setting(value);
    app.settings_overlay.take_setting(value);
    app.command_popup.set_thinking_options(app.status.thinking_options());
    const ExtraKey = enum { theme };
    if (std.meta.stringToEnum(ExtraKey, value.key) == .theme) {
        if (value.value == .string) app.theme_preset = theme.Preset.parse(value.value.string);
    }
}

fn take_settings(app: *App, values: []const wire.SettingValue) void {
    for (values[0..@min(values.len, 256)]) |value| {
        app.apply_setting(value);
    }
}

/// Starts or stops the clock of the running turn; the editor rule shows it.
pub fn track_turn(app: *App, now_ms: i64) void {
    if (!app.busy) {
        app.turn_started_ms = null;
    } else if (app.turn_started_ms == null) {
        app.turn_started_ms = now_ms;
    }
}

pub fn update_usage(app: *App, client: *Client, clock: ProviderUsage.Clock) Error!bool {
    const id = if (app.session_len > 0) app.session() else null;
    return app.status.usage.update(client, id, clock) catch |err| switch (err) {
        // The next read of the host sees the lost link; the usage stays due.
        error.Closed, error.NotConnected => false,
        else => |rest| return rest,
    };
}

/// Returns true when the screen needs a redraw. Limit each batch so keys are not starved.
pub fn read_host(app: *App, client: *Client, arena: Allocator, again: *bool) Error!bool {
    var changed = try app.poll_loading(client, arena);
    again.* = false;
    for (0..MESSAGES_MAX) |_| {
        const message = (try client.poll_message(arena)) orelse {
            // `poll_message` keeps the replies of `open` in their slots.
            if (try app.poll_loading(client, arena)) changed = true;
            return changed;
        };
        const update = switch (message) {
            .event => |update| update,
            .request => |server_request| {
                if (try app.push_request(server_request.request)) {
                    app.raise(.request);
                    changed = true;
                }
                continue;
            },
            .host_closing => {
                app.set_notice(HOST_CLOSING_NOTICE);
                app.host_closing = true;
                return true;
            },
            .unknown => continue,
        };
        if (!std.mem.eql(u8, update.session, app.session())) continue;
        // The reply may have come with this event; the snapshot holds the events before it.
        if (app.loading_session() and try app.poll_loading(client, arena)) changed = true;
        if (app.loading_session()) continue;
        if (update.seq) |seq| if (seq <= app.timeline.last_seq) continue;
        const change = try app.timeline.apply(arena, update);
        if (change == .resync) {
            try app.open(client, app.session());
        } else {
            try app.update_status(arena, update);
            if (update.type == .@"turn.completed") {
                try app.refresh_stats(client, arena);
                try app.refresh_vcs(client, arena);
            }
        }
        changed = true;
    }
    again.* = true;
    return changed;
}

fn apply_session_stats(app: *App, stats: wire.SessionStats) void {
    app.status.set_stats(stats);
    app.turns = stats.turns;
    app.raw_cost = stats.cost;
    const acct_unknown = if (stats.cost_accounting) |account| account.unknown > 0 else false;
    const tree_unknown = if (stats.tree_cost) |tree| tree.unknown > 0 else false;
    app.cost_unknown = acct_unknown or tree_unknown;
}

// The host may report totals only on request, not in a stats.updated event.
fn refresh_stats(app: *App, client: *Client, arena: Allocator) Error!void {
    if (!client.serves(.@"session/stats")) return;
    const stats = try client.call(arena, .@"session/stats", .{ .session = app.session() });
    app.apply_session_stats(stats);
}

fn refresh_vcs(app: *App, client: *Client, arena: Allocator) Error!void {
    if (!client.serves(.@"vcs/status") or app.session_len == 0) return;
    const res = client.call(arena, .@"vcs/status", .{
        .session = app.session(),
    }) catch |err| switch (err) {
        error.Remote => return,
        else => return err,
    };
    const len = @min(res.branch.len, app.branch_bytes.len);
    @memcpy(app.branch_bytes[0..len], res.branch[0..len]);
    app.branch_len = @intCast(len);
}

fn update_status(app: *App, arena: Allocator, update: wire.Event) Error!void {
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    switch (update.type) {
        // The model answers again, or the turn is over.
        .@"turn.started", .@"turn.completed", .@"item.started", .@"item.delta" => app.retry = null,
        else => {},
    }
    switch (update.type) {
        .@"turn.started" => {
            app.busy = true;
            app.clear_login_state();
            if (!app.host_closing) app.set_notice("");
        },
        .@"turn.completed" => {
            app.busy = false;
            const data = std.json.parseFromValueLeaky(
                wire.TurnCompletedData,
                arena,
                update.data,
                options,
            ) catch return error.BadMessage;
            switch (data.status) {
                .completed => app.raise(.turn_done),
                .failed => app.raise(.turn_failed),
                // The user stopped it, or it still runs: nothing to call them back for.
                .interrupted, .running => {},
            }
        },
        .@"session.updated" => {
            const data = std.json.parseFromValueLeaky(
                wire.SessionUpdatedData,
                arena,
                update.data,
                options,
            ) catch return error.BadMessage;
            if (data.title) |value| app.set_title(value);
        },
        .@"status.updated" => {
            const data = std.json.parseFromValueLeaky(
                wire.StatusUpdatedData,
                arena,
                update.data,
                options,
            ) catch return error.BadMessage;
            app.busy = data.busy;
            if (data.retry != null) app.retry = app.timeline.retry;
            if (data.title) |value| app.set_title(value);
            if (data.status_line) |value| app.set_notice(value);
        },
        .@"stats.updated" => {
            const data = std.json.parseFromValueLeaky(
                wire.StatsUpdatedData,
                arena,
                update.data,
                options,
            ) catch return error.BadMessage;
            app.status.update_stats(data);
            if (data.cost) |cost| app.raw_cost = cost;
            if (data.tree_cost) |tree| {
                app.cost_unknown = tree.unknown > 0;
            } else if (data.cost != null) {
                app.cost_unknown = false;
            }
        },
        .@"settings.updated" => {
            const data = std.json.parseFromValueLeaky(
                wire.SettingsUpdatedData,
                arena,
                update.data,
                options,
            ) catch return error.BadMessage;
            app.apply_setting(.{
                .key = data.key,
                .value = data.value,
                .scope = data.scope.layer(),
            });
            if (!app.status.no_key) app.clear_login_state();
        },
        .@"subagent.updated" => {
            const data = std.json.parseFromValueLeaky(
                wire.SubagentUpdatedData,
                arena,
                update.data,
                options,
            ) catch return error.BadMessage;
            app.update_subagent(data);
        },
        .@"request.opened" => {
            const data = std.json.parseFromValueLeaky(
                wire.Request,
                arena,
                update.data,
                options,
            ) catch return error.BadMessage;
            if (try app.push_request(data)) app.raise(.request);
        },
        .@"request.resolved" => {
            const data = std.json.parseFromValueLeaky(
                wire.RequestResolvedData,
                arena,
                update.data,
                options,
            ) catch return error.BadMessage;
            app.remove_request(data.request);
        },
        .@"queue.updated" => {
            const entries = std.json.parseFromValueLeaky(
                []const wire.QueueEntry,
                arena,
                update.data,
                options,
            ) catch return error.BadMessage;
            const handoffs = try parse_queue_handoffs(arena, update.data, entries.len);
            try app.set_queue_with_handoff(entries, handoffs);
        },
        else => {},
    }
}

pub fn open_request(app: *const App) ?*const OpenRequest {
    if (app.request_count == 0) return null;
    return &app.requests[0];
}

/// Keeps a copy of an open request of this session; true when it is new.
fn push_request(app: *App, request: wire.Request) Error!bool {
    if (app.session_len == 0 or !std.mem.eql(u8, request.session, app.session())) return false;
    for (app.requests[0..app.request_count]) |*kept| {
        if (std.mem.eql(u8, kept.id, request.request)) return false;
    }
    if (app.request_count == OPEN_REQUESTS_MAX) {
        app.set_notice("Too many open requests: answer one first");
        return true;
    }
    var entry: OpenRequest = .{
        .arena = .init(app.gpa),
        .id = "",
        .kind = request.kind,
        .title = "",
        .reason = "",
        .message = "",
        .options = &.{},
        .default_text = "",
        .decisions = .empty,
    };
    errdefer entry.arena.deinit();
    const arena = entry.arena.allocator();
    entry.id = try arena.dupe(u8, request.request);
    entry.title = try arena.dupe(u8, request.title);
    entry.reason = try arena.dupe(u8, request.reason);
    entry.message = try arena.dupe(u8, request.message);
    const options = request.options[0..@min(request.options.len, REQUEST_OPTIONS_MAX)];
    const copies = try arena.alloc([]const u8, options.len);
    for (copies, options) |*copy, option| copy.* = try arena.dupe(u8, option);
    entry.options = copies;
    entry.default_text = switch (request.default) {
        .string => |text| try arena.dupe(u8, text),
        else => "",
    };
    for (request.available_decisions) |decision| entry.decisions.insert(decision);
    if (request.kind == .select and std.mem.startsWith(u8, request.title, ask.TITLE)) {
        // A title that is no valid question keeps its text on a plain card.
        if (try ask.parse(arena, request.title)) |questions| {
            entry.questions = questions;
            entry.drafts = try arena.alloc(ask.Draft, questions.len);
            for (questions, entry.drafts) |q, *draft| draft.* = try ask.draft_init(arena, q);
        }
    } else try app.keep_call(&entry);
    app.requests[app.request_count] = entry;
    app.request_count += 1;
    if (app.request_count == 1) app.focus_request();
    return true;
}

/// Finds the tool call that `entry` asks about and keeps the first lines that it writes.
fn keep_call(app: *App, entry: *OpenRequest) Error!void {
    const rows = app.timeline.row_count();
    for (0..@min(rows, REQUEST_CALL_ROWS_MAX)) |back| {
        const row = app.timeline.row(rows - 1 - @as(u32, @intCast(back)));
        if (row.kind != .tool_call or row.subject.len == 0) continue;
        if (row.state != .pending and row.state != .running) continue;
        if (!asks_about(entry, row.subject)) continue;
        const arena = entry.arena.allocator();
        entry.call = try arena.dupe(u8, row.id);
        var scratch: std.heap.ArenaAllocator = .init(app.gpa);
        defer scratch.deinit();
        const args = std.json.parseFromSliceLeaky(
            struct { content: []const u8 = "" },
            scratch.allocator(),
            row.extra,
            .{ .ignore_unknown_fields = true },
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // The call of another tool: it has no text content to show.
            else => return,
        };
        const content = std.mem.trimEnd(u8, args.content, "\r\n");
        if (content.len == 0) return;
        const total = std.mem.countScalar(u8, content, '\n') + 1;
        const kept = try arena.alloc([]const u8, @min(total, REQUEST_CONTENT_LINES_MAX));
        var parts = std.mem.splitScalar(u8, content, '\n');
        for (kept) |*line| {
            const part = std.mem.trimEnd(u8, parts.next() orelse "", "\r");
            line.* = try std.mem.replaceOwned(u8, arena, part, "\t", "    ");
        }
        entry.content = kept;
        entry.content_more = @intCast(total - kept.len);
        return;
    }
}

/// An approval names its call in the message; a policy question names it on a title line.
fn asks_about(entry: *const OpenRequest, subject: []const u8) bool {
    return switch (entry.kind) {
        .tool, .command, .file_change => std.mem.eql(u8, entry.message, subject),
        .select => {
            const heading = std.mem.find(u8, entry.title, "\n\n") orelse return false;
            const named = entry.title[heading + 2 ..];
            if (!std.mem.startsWith(u8, named, subject)) return false;
            return named.len == subject.len or named[subject.len] == '\n';
        },
        .confirm, .input, .editor => false,
    };
}

fn remove_request(app: *App, id: []const u8) void {
    for (app.requests[0..app.request_count], 0..) |*kept, index| {
        if (!std.mem.eql(u8, kept.id, id)) continue;
        kept.arena.deinit();
        for (index + 1..app.request_count) |next| app.requests[next - 1] = app.requests[next];
        app.request_count -= 1;
        if (index == 0) app.focus_request();
        return;
    }
}

fn clear_requests(app: *App) void {
    for (app.requests[0..app.request_count]) |*kept| kept.arena.deinit();
    app.request_count = 0;
    app.focus_request();
}

/// Sets the choice and the text of the card for the oldest open request.
fn focus_request(app: *App) void {
    app.request_choice = 0;
    app.request_question = 0;
    app.request_scroll = 0;
    app.request_text_rows = 0;
    app.request_editor = .{};
    app.hover = null;
    const head = app.open_request() orelse return;
    switch (head.form()) {
        .select => for (head.options, 0..) |option, index| {
            if (std.mem.eql(u8, option, head.default_text)) {
                app.request_choice = @intCast(index);
                break;
            }
        },
        .questions => app.focus_question(0),
        .input, .editor => _ = app.request_editor.prefill(head.default_text),
        .approval, .confirm => {},
    }
}

/// Shows question `index` with its draft answer; the choice marks the row of that answer.
fn focus_question(app: *App, index: u32) void {
    const head = app.open_request() orelse return;
    const q = head.questions[index];
    const draft = &head.drafts[index];
    app.request_question = index;
    app.request_editor = .{};
    _ = app.request_editor.prefill(draft.text());
    app.hover = null;
    app.request_choice = 0;
    const answer: std.meta.Tag(AskRow) = if (draft.delegated)
        .decide
    else if (ask.custom(q, draft).len > 0)
        .other
    else
        .option;
    for (0..ask_row_count(q)) |at| {
        const marked = switch (ask_row(q, draft, @intCast(at))) {
            .option => |option| answer == .option and ask.is_picked(draft, option),
            .number => false,
            .other => answer == .other,
            .decide => answer == .decide,
        };
        if (!marked) continue;
        app.request_choice = @intCast(at);
        return;
    }
}

/// Opens the next question; after the last one it sends all the answers in one reply.
fn finish_question(app: *App, client: *Client, arena: Allocator) Error!void {
    const head = app.open_request() orelse return;
    if (head.question_beside(app.request_question, .after)) |next| return app.focus_question(next);
    for (head.questions, head.drafts, 0..) |q, *draft, index| {
        if (!ask.visible(head.questions, head.drafts, index) or ask.answered(q, draft)) continue;
        app.set_notice("Answer this question first");
        return app.focus_question(@intCast(index));
    }
    const text = try ask.reply(arena, head.questions, head.drafts);
    try app.answer_dialog(client, arena, .{ .string = text });
}

/// Takes the marked row as the answer: Enter, or a click on the row.
fn choose_ask_row(app: *App, client: *Client, arena: Allocator) Error!void {
    const head = app.open_request() orelse return;
    const q = head.questions[app.request_question];
    const draft = &head.drafts[app.request_question];
    switch (ask_row(q, draft, app.request_choice)) {
        .option => |option| if (q.kind == .rank) {
            draft.delegated = false;
        } else if (!q.multi) {
            _ = ask.toggle(q, draft, option);
        } else if (!ask.answered(q, draft)) {
            // Only Space and a click check an option of several.
            app.set_notice("Check an option first");
            return;
        },
        .number => {
            draft.delegated = false;
            draft.text_len = 0;
        },
        .other => if (ask.custom(q, draft).len == 0) {
            app.set_notice("Type an answer first");
            return;
        },
        .decide => {
            @memset(draft.picked, false);
            draft.text_len = 0;
            draft.delegated = true;
        },
    }
    try app.finish_question(client, arena);
}

/// A click answers with its row; it only checks an option of several, and only opens a text.
fn click_ask_row(app: *App, client: *Client, arena: Allocator, index: u32) Error!void {
    const head = app.open_request() orelse return;
    const q = head.questions[app.request_question];
    const draft = &head.drafts[app.request_question];
    if (index >= ask_row_count(q)) return;
    app.request_choice = index;
    switch (ask_row(q, draft, index)) {
        .option => |option| if (q.kind == .rank) return else if (q.multi) {
            _ = ask.toggle(q, draft, option);
            app.request_editor = .{};
            return;
        },
        .number, .other => return,
        .decide => {},
    }
    try app.choose_ask_row(client, arena);
}

/// Copies the typed answer to its draft; a text over the limit goes back to the draft's text.
fn keep_typed_answer(app: *App) void {
    const head = app.open_request() orelse return;
    const draft = &head.drafts[app.request_question];
    const text = app.request_editor.text();
    if (text.len > draft.text_bytes.len) {
        app.request_editor = .{};
        _ = app.request_editor.prefill(draft.text());
        app.set_notice(LONG_ANSWER_NOTICE);
        return;
    }
    @memcpy(draft.text_bytes[0..text.len], text);
    draft.text_len = @intCast(text.len);
    ask.typed(head.questions[app.request_question], draft);
}

fn question_input(
    app: *App,
    client: *Client,
    arena: Allocator,
    key: event.Key,
    events: *const event.EventList,
) Error!void {
    const head = app.open_request() orelse return;
    const q = head.questions[app.request_question];
    const draft = &head.drafts[app.request_question];
    const row = ask_row(q, draft, app.request_choice);
    switch (key.code) {
        .escape => return app.answer_dialog(client, arena, null),
        .up => app.request_choice -|= 1,
        .down => app.request_choice = @min(app.request_choice + 1, ask_row_count(q) - 1),
        .tab => {
            const beside = head.question_beside(
                app.request_question,
                if (key.mods.shift) .before else .after,
            );
            if (beside) |index| app.focus_question(index);
        },
        .enter => return app.choose_ask_row(client, arena),
        else => switch (row) {
            .option => |option| switch (key.code) {
                .left, .right => if (q.kind == .rank) {
                    const from = app.request_choice;
                    const to = if (key.code == .left)
                        from -| 1
                    else
                        @min(from + 1, ask_listed(q) - 1);
                    ask.move(draft, from, to);
                    draft.delegated = false;
                    app.request_choice = to;
                },
                .codepoint => if (key.codepoint == ' ' and q.kind != .rank) {
                    _ = ask.toggle(q, draft, option);
                    app.request_editor = .{};
                },
                else => {},
            },
            .number => switch (key.code) {
                .left, .right => {
                    ask.step(q, draft, if (key.code == .left) -1 else 1);
                    draft.delegated = false;
                },
                else => {},
            },
            .other => {
                if (Editor.Action.of(key)) |action| {
                    app.request_editor.apply(&app.kill_ring, action);
                } else if (key.code == .codepoint and key.text.len > 0 and
                    !app.request_editor.insert(events.text(key.text), .typed))
                {
                    app.set_notice(LONG_ANSWER_NOTICE);
                }
                app.keep_typed_answer();
            },
            .decide => {},
        },
    }
}

/// Sends the answer of the oldest open request and closes its card.
fn answer_request(app: *App, client: *Client, arena: Allocator, decision: wire.Value) Error!void {
    const head = app.open_request() orelse return;
    if (!client.serves(.@"request/respond")) {
        app.set_notice("This host does not support request/respond");
        return;
    }
    _ = try client.call(arena, .@"request/respond", .{
        .session = app.session(),
        .request = head.id,
        .decision = decision,
    });
    app.remove_request(head.id);
}

fn answer_approval(
    app: *App,
    client: *Client,
    arena: Allocator,
    decision: wire.ApprovalDecision,
) Error!void {
    const head = app.open_request() orelse return;
    if (!head.decisions.contains(decision)) return;
    try app.answer_request(client, arena, .{ .string = @tagName(decision) });
}

fn answer_dialog(app: *App, client: *Client, arena: Allocator, value: ?wire.Value) Error!void {
    var object: std.json.ObjectMap = .empty;
    if (value) |chosen| {
        try object.put(arena, "value", chosen);
    } else try object.put(arena, "cancelled", .{ .bool = true });
    try app.answer_request(client, arena, .{ .object = object });
}

/// Moves the text of a card that is longer than its rows. True when the key moved it.
fn scroll_request(app: *App, form: RequestForm, key: event.Key) bool {
    // The next frame limits the offset to the last part of the text.
    const page = app.request_text_rows;
    if (page == 0) return false;
    const by_row = form == .approval or form == .confirm;
    switch (key.code) {
        .page_up => app.request_scroll -|= page,
        .page_down => app.request_scroll +|= page,
        .up => if (by_row) {
            app.request_scroll -|= 1;
        } else return false,
        .down => if (by_row) {
            app.request_scroll +|= 1;
        } else return false,
        else => return false,
    }
    return true;
}

fn request_input(
    app: *App,
    client: *Client,
    arena: Allocator,
    key: event.Key,
    events: *const event.EventList,
) Error!void {
    const head = app.open_request() orelse return;
    const count = head.choice_count();
    const plain = !key.mods.ctrl and !key.mods.alt and !key.mods.super;
    const form = head.form();
    if (app.scroll_request(form, key)) return;
    switch (form) {
        .approval => switch (key.code) {
            .escape => {
                const fallback: wire.ApprovalDecision =
                    if (head.decisions.contains(.cancel)) .cancel else .deny;
                try app.answer_approval(client, arena, fallback);
            },
            .left => app.request_choice -|= 1,
            .right => app.request_choice = @min(app.request_choice + 1, count -| 1),
            .tab => app.request_choice = if (key.mods.shift)
                app.request_choice -| 1
            else
                @min(app.request_choice + 1, count -| 1),
            .enter => if (head.decision_at(app.request_choice)) |decision| {
                try app.answer_approval(client, arena, decision);
            },
            .codepoint => if (plain) {
                const decision: wire.ApprovalDecision = switch (key.codepoint) {
                    'y' => .once,
                    's' => .session,
                    'p' => .project,
                    'n' => .deny,
                    else => return,
                };
                try app.answer_approval(client, arena, decision);
            },
            else => {},
        },
        .select => switch (key.code) {
            .escape => try app.answer_dialog(client, arena, null),
            .up => app.request_choice -|= 1,
            .down => app.request_choice = @min(app.request_choice + 1, count -| 1),
            .enter => if (app.request_choice < count) {
                const option = head.options[app.request_choice];
                try app.answer_dialog(client, arena, .{ .string = option });
            },
            else => {},
        },
        .questions => try app.question_input(client, arena, key, events),
        .confirm => switch (key.code) {
            .escape => try app.answer_dialog(client, arena, null),
            .left, .right, .tab => app.request_choice = 1 - @min(app.request_choice, 1),
            .enter => try app.answer_dialog(client, arena, .{ .bool = app.request_choice == 0 }),
            .codepoint => if (plain) switch (key.codepoint) {
                'y' => try app.answer_dialog(client, arena, .{ .bool = true }),
                'n' => try app.answer_dialog(client, arena, .{ .bool = false }),
                else => {},
            },
            else => {},
        },
        .input, .editor => {
            const editor = &app.request_editor;
            if (Editor.Action.of(key)) |action| return editor.apply(&app.kill_ring, action);
            switch (key.code) {
                .escape => try app.answer_dialog(client, arena, null),
                .enter => if (form == .input or key.mods.alt or key.mods.ctrl) {
                    try app.answer_dialog(client, arena, .{ .string = editor.text() });
                } else if (!editor.insert("\n", .typed)) app.set_notice(LONG_ANSWER_NOTICE),
                .codepoint => if (key.text.len > 0 and
                    !editor.insert(events.text(key.text), .typed))
                {
                    app.set_notice(LONG_ANSWER_NOTICE);
                },
                .up => _ = editor.move_line(.up),
                .down => _ = editor.move_line(.down),
                else => {},
            }
        },
    }
}

/// A typed built-in command and the text after its name.
const Typed = struct { command: Command, argument: []const u8 };

/// Splits a prompt starting with `/` into its command token and trimmed argument.
fn split_slash(prompt: []const u8) struct { name: []const u8, argument: []const u8 } {
    const end = std.mem.findAny(u8, prompt, " \t\r\n") orelse prompt.len;
    const argument = std.mem.trim(u8, prompt[end..], " \t\r\n");
    return .{ .name = prompt[0..end], .argument = argument };
}

const ShellCommand = struct {
    command: []const u8,
    exclude: bool,
};

/// A `!cmd` (in context) or `!!cmd` (excluded from context) shell command prompt.
fn shell_command(prompt: []const u8) ?ShellCommand {
    if (prompt.len == 0 or prompt[0] != '!') return null;
    const exclude = prompt.len > 1 and prompt[1] == '!';
    const rest = if (exclude) prompt[2..] else prompt[1..];
    const command = std.mem.trim(u8, rest, " \t\r\n");
    if (command.len == 0) return null;
    return .{ .command = command, .exclude = exclude };
}

/// The mode of a prompt that Enter sends: it starts a turn, or waits for the end of the
/// running one.
fn enter_mode(app: *const App) wire.TurnMode {
    return if (app.busy) .queue else .steer;
}
/// Sends the prompt or runs its command; while a turn runs, `mode` says when the prompt goes.
fn submit(app: *App, client: *Client, arena: Allocator, mode: wire.TurnMode) Error!InputOutcome {
    var prompt = try app.pastes.expand(arena, app.editor.text());
    const trimmed = std.mem.trim(u8, prompt, " \t\r\n");
    if (trimmed.len == 0 and app.attachments.count == 0) return .stay;
    if (!app.host_closing) app.set_notice("");
    var outcome: InputOutcome = .stay;
    // A command that takes no images leaves them in the composer.
    var images_sent = false;
    const shell = if (client.serves(.@"command/exec")) shell_command(trimmed) else null;
    if (std.mem.startsWith(u8, trimmed, "/")) {
        const parts = split_slash(trimmed);
        if (Command.parse(parts.name)) |command| {
            if (parts.argument.len > 0 and command.info().argument == .none) {
                var note: [NOTICE_BYTES_MAX]u8 = undefined;
                app.set_notice(std.mem.print(&note, "{s} does not take arguments", .{
                    command.info().name,
                }) catch "Command does not take arguments");
            } else {
                outcome = try app.run_command(client, arena, command, parts.argument);
                if (outcome == .quit) return .quit;
            }
        } else if (std.mem.startsWith(u8, trimmed, "/skill:")) {
            const skill_name = std.mem.trim(u8, trimmed["/skill:".len..], " \t");
            if (!client.serves(.@"skills/set")) {
                app.set_notice("This host does not support /skill:");
            } else if (skill_name.len == 0) {
                app.set_notice("Usage: /skill:<name>");
            } else {
                if (app.session_len == 0) try app.create(client, arena);
                const next_on = !(app.command_popup.skill_on(skill_name) orelse false);
                _ = try client.call(arena, .@"skills/set", .{
                    .session = app.session(),
                    .name = skill_name,
                    .on = next_on,
                });
                app.command_popup.set_skill_on(skill_name, next_on);
                var note: [NOTICE_BYTES_MAX]u8 = undefined;
                const msg = std.mem.print(&note, "Skill {s}: {s}", .{
                    skill_name,
                    if (next_on) "on" else "off",
                }) catch "Skill updated";
                app.set_notice(msg);
            }
        } else if (std.mem.startsWith(u8, trimmed, "/workflow:") or
            app.command_popup.is_remote_command(parts.name))
        {
            if (app.session_len == 0) try app.create(client, arena);
            const started = try client.call(arena, .@"turn/start", .{
                .session = app.session(),
                .input = .{
                    .text = prompt,
                    .images = try app.attachments.wire_images(arena),
                },
                .mode = mode,
            });
            images_sent = true;
            if (started.item.len > 0 or started.queued) app.busy = true;
        } else {
            var note: [NOTICE_BYTES_MAX]u8 = undefined;
            app.set_notice(std.mem.print(
                &note,
                "Unknown command: {s} (type /help for commands)",
                .{parts.name},
            ) catch "Unknown command (type /help for commands)");
        }
    } else if (shell) |cmd| {
        if (app.session_len == 0) try app.create(client, arena);
        const started = try client.call(arena, .@"command/exec", .{
            .session = app.session(),
            .command = cmd.command,
            .exclude = cmd.exclude,
        });
        app.command_item_len = 0;
        if (started.item.len <= COMMAND_ITEM_BYTES_MAX) {
            @memcpy(app.command_item_bytes[0..started.item.len], started.item);
            app.command_item_len = @intCast(started.item.len);
        }
    } else {
        if (!try app.attach_mentions(client, arena)) return .stay;
        prompt = try app.pastes.expand(arena, app.editor.text());
        if (app.session_len == 0) try app.create(client, arena);
        const effective_mode = if (app.queue_edit) |qe| qe.mode else mode;
        const before_id: ?[]const u8 = if (app.queue_edit) |*qe| qe.before() else null;
        const started = try start_turn_with_before_fallback(client, arena, .{
            .session = app.session(),
            .input = .{ .text = prompt, .images = try app.attachments.wire_images(arena) },
            .mode = effective_mode,
            .before = before_id,
        });
        images_sent = true;
        if (started.item.len > 0 or started.queued) app.busy = true;
    }
    if (app.queue_edit != null) {
        app.finish_queue_edit_restore_draft();
    } else {
        app.editor = .{};
        app.pastes.clear(app.gpa);
        if (images_sent) app.attachments.clear(app.gpa);
    }
    app.draft_attachments.clear(app.gpa);
    app.recall_index = null;
    app.page_offset = 0;
    try app.command_popup.sync_editor(app.editor.text());
    return outcome;
}

fn run_command(
    app: *App,
    client: *Client,
    arena: Allocator,
    command: Command,
    argument: []const u8,
) Error!InputOutcome {
    const info = command.info();
    if (info.method) |method| {
        if (!client.serves(method)) {
            var note: [NOTICE_BYTES_MAX]u8 = undefined;
            app.set_notice(std.mem.print(&note, "This host does not support {s}", .{
                info.name,
            }) catch "This host does not support the command");
            return .stay;
        }
    }
    if (info.argument == .required and argument.len == 0) {
        var note: [NOTICE_BYTES_MAX]u8 = undefined;
        app.set_notice(std.mem.print(&note, "{s} needs text after it", .{info.name}) catch
            "The command needs text after it");
        return .stay;
    }
    switch (command) {
        .help, .hotkeys => app.open_help(),
        .quit => return .quit,
        .new => try app.create(client, arena),
        .fork => try app.open_fork(),
        .clone => try app.clone_session(client, arena),
        .resume_session => try app.open_resume(client, arena),
        .btw => try app.run_btw(client, arena, argument),
        .model => try app.open_model_picker(client, arena),
        .subagents => try app.open_subagents(client, arena),
        .settings => try app.open_settings(client, arena),
        .access => try app.run_access(client, arena, argument),
        .compact => try app.compact(client, arena, argument),
        .name => try app.rename(client, arena, argument),
        .session => try app.show_session(client, arena),
        .mode => try app.set_mode(client, arena, argument),
        .thinking => try app.set_thinking(client, arena, argument),
        .fast => try app.set_fast_mode(client, arena, argument),
        .thinking_display => try app.set_thinking_display(client, arena, argument),
        .theme => try app.set_theme(client, arena, argument),
        .@"export" => try app.export_session(client, arena),
        .copy => return app.copy_reply(),
        .login => try app.sign_in(client, arena, .sign_in),
        .logout => try app.sign_in(client, arena, .sign_out),
    }
    return .stay;
}

fn run_btw(app: *App, client: *Client, arena: Allocator, question: []const u8) Error!void {
    if (app.session_len == 0) {
        app.set_notice("/btw starts after the session's first message");
        return;
    }
    const in_side = app.is_btw_session();
    if (in_side and question.len == 0) {
        var parent_buf: [SESSION_BYTES_MAX]u8 = undefined;
        const plen = app.btw_parent_len;
        @memcpy(parent_buf[0..plen], app.btw_parent_bytes[0..plen]);
        try app.open(client, parent_buf[0..plen]);
        app.set_notice("Returned to main session");
        return;
    }
    const has_existing_side = !in_side and app.btw_parent_len > 0 and app.btw_side_len > 0 and
        std.mem.eql(u8, app.session(), app.btw_parent_bytes[0..app.btw_parent_len]);
    if (!in_side) {
        if (has_existing_side) {
            var side_buf: [SESSION_BYTES_MAX]u8 = undefined;
            const slen = app.btw_side_len;
            @memcpy(side_buf[0..slen], app.btw_side_bytes[0..slen]);
            try app.open(client, side_buf[0..slen]);
            if (question.len == 0) {
                app.set_notice("Switched to /btw side chat (/btw to return)");
                return;
            }
        } else {
            var parent_buf: [SESSION_BYTES_MAX]u8 = undefined;
            const plen = app.session_len;
            @memcpy(parent_buf[0..plen], app.session_bytes[0..plen]);
            const forked = client.call(arena, .@"session/fork", .{
                .session = parent_buf[0..plen],
                .root = app.project.root,
                .side = "btw",
            }) catch |err| switch (err) {
                error.Remote => return app.report(client, err),
                else => |rest| return rest,
            };
            const side_id = forked.session.id;
            if (side_id.len <= SESSION_BYTES_MAX) {
                @memcpy(app.btw_parent_bytes[0..plen], parent_buf[0..plen]);
                app.btw_parent_len = plen;
                @memcpy(app.btw_side_bytes[0..side_id.len], side_id);
                app.btw_side_len = @intCast(side_id.len);
            }
            try app.open(client, side_id);
            if (question.len == 0) {
                app.set_notice("Opened /btw side chat (/btw to return)");
                return;
            }
        }
    }
    if (question.len > 0) {
        const started = try client.call(arena, .@"turn/start", .{
            .session = app.session(),
            .input = .{ .text = question },
            .mode = .steer,
        });
        if (started.item.len > 0 or started.queued) app.busy = true;
    }
}
fn rename(app: *App, client: *Client, arena: Allocator, new_title: []const u8) Error!void {
    if (app.session_len == 0) try app.create(client, arena);
    const updated = try client.call(arena, .@"session/update", .{
        .session = app.session(),
        .title = new_title,
    });
    app.set_title(if (updated.session.title.len > 0) updated.session.title else new_title);
    var note: [NOTICE_BYTES_MAX]u8 = undefined;
    app.set_notice(std.mem.print(&note, "Session title: {s}", .{app.title()}) catch
        "Session renamed");
}

fn show_session(app: *App, client: *Client, arena: Allocator) Error!void {
    if (app.session_len == 0) {
        app.set_notice("No session yet");
        return;
    }
    const stats = try client.call(arena, .@"session/stats", .{ .session = app.session() });
    app.apply_session_stats(stats);
    var cost_buffer: [usage_format.TEXT_MAX]u8 = undefined;
    var note: [NOTICE_BYTES_MAX]u8 = undefined;
    app.set_notice(std.mem.print(&note, "Session {s} · {d} turns · {d} context tokens · {s}", .{
        app.session(),
        stats.turns,
        stats.context_tokens orelse 0,
        app.format_cost(&cost_buffer),
    }) catch app.session());
}

/// `/mode <mode>` writes the mode; `/mode` alone opens the mode picker.
fn set_mode(app: *App, client: *Client, arena: Allocator, name: []const u8) Error!void {
    if (name.len == 0) {
        try app.open_settings_tab(
            client,
            arena,
            .general,
            @backingInt(popup.SettingsOverlay.GeneralRow.mode),
        );
        return;
    }
    for (MODE_NAMES) |mode_name| {
        if (std.mem.eql(u8, mode_name, name)) {
            if (app.session_len == 0) try app.create(client, arena);
            return app.write_setting(client, arena, .mode, mode_name);
        }
    }
    var note: [NOTICE_BYTES_MAX]u8 = undefined;
    app.set_notice(std.mem.print(&note, "No mode {s}: read-only, ask, auto or full", .{name}) catch
        "No such mode");
}

/// `/thinking <level>` writes the thinking effort; `/thinking` alone opens the effort picker.
fn set_thinking(app: *App, client: *Client, arena: Allocator, name: []const u8) Error!void {
    if (name.len == 0) {
        try app.open_settings_tab(
            client,
            arena,
            .model,
            @backingInt(popup.SettingsOverlay.ModelRow.thinking),
        );
        return;
    }
    const aliases = std.StaticStringMap(status_file.Thinking).initComptime(.{
        .{ "minimal", .low },
        .{ "max", .xhigh },
    });
    const parsed = aliases.get(name) orelse std.meta.stringToEnum(status_file.Thinking, name);
    const options = app.status.thinking_options();
    if (parsed) |level| {
        if (options.contains(level)) {
            const option_name = EFFORT_NAMES[@backingInt(level)];
            if (app.session_len == 0) try app.create(client, arena);
            try app.write_setting(client, arena, .effort, option_name);
            var note: [NOTICE_BYTES_MAX]u8 = undefined;
            app.set_notice(
                std.mem.print(&note, "Thinking: {s}", .{option_name}) catch "Thinking updated",
            );
            return;
        }
    }
    var list_buf: [128]u8 = undefined;
    var lw: std.Io.Writer = .fixed(&list_buf);
    var opts_iter = options.iterator();
    var first = true;
    while (opts_iter.next()) |option| {
        if (!first) lw.writeAll(", ") catch break;
        first = false;
        lw.writeAll(EFFORT_NAMES[@backingInt(option)]) catch break;
    }
    var note: [NOTICE_BYTES_MAX]u8 = undefined;
    app.set_notice(std.mem.print(
        &note,
        "Thinking {s} not available; options: {s}",
        .{ name, lw.buffered() },
    ) catch "Invalid thinking level");
}
/// `/fast [on|off]` toggles or sets session fast mode (higher output throughput and pricing).
fn set_fast_mode(app: *App, client: *Client, arena: Allocator, arg: []const u8) Error!void {
    const Arg = enum { on, off, true, false, fast, standard };
    const next_val: bool = if (arg.len == 0)
        !app.settings_overlay.general.fast_mode
    else switch (std.meta.stringToEnum(Arg, arg) orelse {
        app.set_notice("Use /fast [on|off]");
        return;
    }) {
        .on, .true, .fast => true,
        .off, .false, .standard => false,
    };
    if (app.session_len == 0) try app.create(client, arena);
    try app.write_wire_setting(client, arena, .session, "fast_mode", .{ .bool = next_val });
    app.settings_overlay.general.fast_mode = next_val;
    app.settings_overlay.general.fast_mode_layer = .session;
    app.set_notice(if (next_val) "Fast mode: on (higher token pricing)" else "Fast mode: off");
}
/// `/thinking-display [omitted|summarized|updates]` toggles or sets session thinking display.
fn set_thinking_display(app: *App, client: *Client, arena: Allocator, arg: []const u8) Error!void {
    const TD = popup.SettingsOverlay.ThinkingDisplay;
    const next_val: TD = if (arg.len == 0)
        if (app.settings_overlay.general.thinking_display == .omitted) .summarized else .omitted
    else
        TD.parse(arg) orelse {
            app.set_notice("Use /thinking-display [omitted|summarized|updates]");
            return;
        };
    if (app.session_len == 0) try app.create(client, arena);
    try app.write_wire_setting(client, arena, .session, "thinking_display", .{
        .string = next_val.wire_str(),
    });
    app.settings_overlay.general.thinking_display = next_val;
    app.settings_overlay.general.thinking_display_layer = .session;
    var note: [NOTICE_BYTES_MAX]u8 = undefined;
    app.set_notice(
        std.mem.print(&note, "Thinking display: {s}", .{next_val.wire_str()}) catch
            "Thinking display updated",
    );
}
fn export_session(app: *App, client: *Client, arena: Allocator) Error!void {
    if (app.session_len == 0) {
        app.set_notice("No session to export");
        return;
    }
    const written = try client.call(arena, .@"session/export", .{
        .session = app.session(),
        .target = .file,
    });
    var note: [NOTICE_BYTES_MAX]u8 = undefined;
    app.set_notice(std.mem.print(&note, "Exported to {s}", .{written.path orelse "?"}) catch
        "Exported the session");
}

fn sign_in(app: *App, client: *Client, arena: Allocator, action: wire.SigninAction) Error!void {
    const provider = app.provider_name();
    if (provider.len == 0) {
        app.set_notice("No provider in the model setting");
        return;
    }
    try app.sign_in_provider(client, arena, provider, action, true);
}

fn sign_in_provider(
    app: *App,
    client: *Client,
    arena: Allocator,
    provider: []const u8,
    action: wire.SigninAction,
    open_account_on_pending: bool,
) Error!void {
    if (!client.serves(.@"x-ymir/providers/signin")) {
        app.set_notice("This host does not support provider sign-in");
        return;
    }
    if (app.session_len == 0) try app.create(client, arena);
    const signed = client.call(arena, .@"x-ymir/providers/signin", .{
        .session = app.session(),
        .provider = provider,
        .action = action,
    }) catch |err| switch (err) {
        error.Remote => {
            app.clear_login_state();
            app.report(client, err);
            return;
        },
        else => |other| return other,
    };
    if (signed.list.providers.len > 0 or signed.list.signin.phase != .none or
        signed.list.message.len > 0 or signed.list.claude.known)
    {
        app.settings_overlay.providers.load(signed.list);
    }
    var note: [NOTICE_BYTES_MAX]u8 = undefined;
    switch (action) {
        .sign_in => if (signed.url) |url| {
            app.login_pending = true;
            app.set_login_url(url);
            app.set_login_provider(provider);
            const msg = if (signed.list.signin.message.len > 0)
                signed.list.signin.message
            else
                "Waiting for browser sign-in…";
            app.set_login_message(msg);
            app.set_notice(std.mem.print(
                &note,
                "Open {s} to sign in to {s}",
                .{ url, provider },
            ) catch url);
            if (open_account_on_pending and !app.settings_overlay.open) {
                app.close_overlays();
                app.settings_overlay.show(.account);
            }
        } else if (signed.list.signin.phase == .failed) {
            app.clear_login_state();
            const reason = if (signed.list.signin.message.len > 0)
                signed.list.signin.message
            else
                "Sign-in failed";
            app.set_login_message(reason);
            app.set_notice(reason);
        } else {
            app.clear_login_state();
            const msg = if (signed.list.signin.message.len > 0)
                signed.list.signin.message
            else
                std.mem.print(&note, "Signed in to {s}", .{provider}) catch "Signed in";
            app.set_notice(msg);
        },
        .cancel => {
            app.clear_login_state();
            app.set_notice(std.mem.print(
                &note,
                "Cancelled sign-in for {s}",
                .{provider},
            ) catch "Cancelled sign-in");
        },
        .sign_out => {
            app.clear_login_state();
            app.set_notice(std.mem.print(
                &note,
                "Signed out of {s}",
                .{provider},
            ) catch "Signed out");
        },
    }
}

/// The text of the newest reply of the agent; null when there is none.
pub fn last_reply(app: *const App) ?[]const u8 {
    var index = app.timeline.row_count();
    while (index > 0) {
        index -= 1;
        const row = app.timeline.row(index);
        if (row.kind == .agent_message) return row.body;
    }
    return null;
}

/// The code of the newest script in the chat; null when there is none.
pub fn last_script(app: *const App) ?[]const u8 {
    const source = app.chat_timeline();
    var index = source.row_count();
    while (index > 0) {
        index -= 1;
        const row = source.row(index);
        if (row.detail != .tool or row.detail.tool.verb != .codemode) continue;
        if (row.subject.len == 0) continue;
        return if (app.shows_executed(row)) script_card.source_of(row) else row.subject;
    }
    return null;
}

/// Whether the card of script `row` shows its raw code because the code has no formatted layout.
fn shows_executed(app: *const App, row: RowView) bool {
    // With no repair the two views copy the same bytes.
    if (row.source.len == 0) return false;
    var script = lua_format.Script.init(app.gpa, row.source, &.{}) catch return true;
    defer script.deinit(app.gpa);
    return !script.has_layout(row.state == .running);
}

fn copy_script(app: *App) InputOutcome {
    const script = app.last_script() orelse {
        app.set_notice("No script to copy");
        return .stay;
    };
    if (script.len > renderer.CLIPBOARD_BYTES_MAX) {
        app.set_notice("The last script is too long to copy");
        return .stay;
    }
    app.set_notice("Copied the last script");
    return .copy_script;
}

/// `/copy`: the loop puts `last_reply` on the clipboard.
fn copy_reply(app: *App) InputOutcome {
    const reply = app.last_reply() orelse {
        app.set_notice("No reply to copy");
        return .stay;
    };
    if (reply.len > renderer.CLIPBOARD_BYTES_MAX) {
        app.set_notice("The last reply is too long to copy");
        return .stay;
    }
    app.set_notice("Copied the last reply");
    return .copy_reply;
}

fn compact(
    app: *App,
    client: *Client,
    arena: Allocator,
    instructions: []const u8,
) Error!void {
    if (app.session_len == 0) {
        app.set_notice("No session to compact");
        return;
    }
    _ = try client.call(arena, .@"context/compact", .{
        .session = app.session(),
        .instructions = if (instructions.len > 0) instructions else null,
    });
    try app.refresh_stats(client, arena);
}

fn set_theme(app: *App, client: *Client, arena: Allocator, name: []const u8) Error!void {
    const next_preset: theme.Preset = if (name.len == 0)
        switch (app.theme_preset) {
            .targino => .terminal,
            .terminal => .targino,
        }
    else
        std.meta.stringToEnum(theme.Preset, name) orelse {
            var note: [NOTICE_BYTES_MAX]u8 = undefined;
            app.set_notice(std.mem.print(&note, "No theme {s}: targino or terminal", .{name}) catch
                "No such theme");
            return;
        };
    app.theme_preset = next_preset;
    const preset_name = @tagName(next_preset);
    if (app.session_len > 0 and client.serves(.@"settings/write")) {
        _ = client.call(arena, .@"settings/write", .{
            .session = app.session(),
            .scope = .session,
            .key = "theme",
            .value = .{ .string = preset_name },
        }) catch |err| switch (err) {
            error.Remote => return app.report(client, err),
            else => |other| return other,
        };
        app.apply_setting(.{
            .key = "theme",
            .value = .{ .string = preset_name },
            .scope = .session,
        });
    }
    var note: [NOTICE_BYTES_MAX]u8 = undefined;
    app.set_notice(std.mem.print(&note, "Theme: {s}", .{preset_name}) catch "Theme updated");
}

fn open_fork(app: *App) Error!void {
    if (app.session_len == 0) {
        app.set_notice("No session to fork");
        return;
    }
    app.close_overlays();
    try app.fork_picker.open_from_timeline(&app.timeline);
    if (!app.fork_picker.open) {
        app.set_notice("No user messages to fork from");
    }
}
fn fork_input(app: *App, client: *Client, arena: Allocator, key: event.Key) Error!void {
    try app.apply_fork_action(client, arena, app.fork_picker.handle_key(key, app.page_rows));
}

fn apply_fork_action(
    app: *App,
    client: *Client,
    arena: Allocator,
    action: popup.ForkPicker.Action,
) Error!void {
    switch (action) {
        .none, .close => {},
        .fork => |entry| {
            const item_id = try arena.dupe(u8, entry.item_id);
            const saved_text = try arena.dupe(u8, entry.text);
            const saved_images = try app.message_images(arena, item_id);
            const forked = client.call(arena, .@"session/fork", .{
                .session = app.session(),
                .before_item = item_id,
            }) catch |err| switch (err) {
                error.Remote => return app.report(client, err),
                else => |rest| return rest,
            };
            try app.open(client, forked.session.id);
            if (saved_text.len > 0 and saved_text.len <= PROMPT_BYTES_MAX) {
                _ = app.editor.prefill(saved_text);
                try app.command_popup.sync_editor(app.editor.text());
            }
            app.set_notice("Forked session");
            try app.restore_images(saved_images.names, saved_images.list);
        },
    }
}

fn clone_session(app: *App, client: *Client, arena: Allocator) Error!void {
    if (app.session_len == 0) {
        app.set_notice("No session to clone");
        return;
    }
    const forked = client.call(arena, .@"session/fork", .{
        .session = app.session(),
    }) catch |err| switch (err) {
        error.Remote => return app.report(client, err),
        else => |rest| return rest,
    };
    try app.open(client, forked.session.id);
    app.set_notice("Cloned session");
}

fn open_model_picker(app: *App, client: *Client, arena: Allocator) Error!void {
    if (!client.serves(.@"model/list")) {
        app.set_notice("This host does not support model selection");
        return;
    }
    app.close_overlays();
    if (app.session_len == 0) try app.create(client, arena);
    app.models = &.{};
    _ = app.models_arena.reset(.retain_capacity);
    const list = try client.call(app.models_arena.allocator(), .@"model/list", .{
        .session = app.session(),
    });
    app.models = list.models[0..@min(list.models.len, MODELS_MAX)];
    try app.model_picker.open_with(app.gpa, app.models, app.status.model());
}
fn model_picker_input(
    app: *App,
    client: *Client,
    arena: Allocator,
    key: event.Key,
    events: *const event.EventList,
) Error!void {
    const typed = if (key.text.len > 0) events.text(key.text) else "";
    const action = try app.model_picker.handle_key(
        app.gpa,
        app.models,
        key,
        typed,
        app.page_rows,
    );
    try app.apply_model_picker_action(client, arena, action);
}

fn apply_model_picker_action(
    app: *App,
    client: *Client,
    arena: Allocator,
    action: popup.ModelPicker.Action,
) Error!void {
    switch (action) {
        .none, .close => {},
        .select => |index| {
            if (index >= app.models.len) return;
            var buf: [256]u8 = undefined;
            const model = app.models[index];
            const full = std.mem.print(&buf, "{s}/{s}", .{ model.provider, model.id }) catch return;
            try app.write_setting(client, arena, .model, full);
            var note: [NOTICE_BYTES_MAX]u8 = undefined;
            app.set_notice(std.mem.print(&note, "Model: {s}", .{full}) catch "Model updated");
        },
    }
}

fn cycle_model(app: *App, client: *Client, arena: Allocator, reverse: bool) Error!void {
    if (!client.serves(.@"model/list") or !client.serves(.@"settings/write")) {
        app.set_notice("This host does not support model cycling");
        return;
    }
    if (app.session_len == 0) try app.create(client, arena);
    if (app.models.len == 0) {
        _ = app.models_arena.reset(.retain_capacity);
        const list = try client.call(app.models_arena.allocator(), .@"model/list", .{
            .session = app.session(),
        });
        app.models = list.models[0..@min(list.models.len, MODELS_MAX)];
    }
    if (app.models.len == 0) {
        app.set_notice("No models available");
        return;
    }
    const current = app.status.model();
    var buf: [256]u8 = undefined;
    var cur_idx: ?usize = null;
    for (app.models, 0..) |model, idx| {
        const full = std.mem.print(&buf, "{s}/{s}", .{ model.provider, model.id }) catch continue;
        if (std.mem.eql(u8, full, current)) {
            cur_idx = idx;
            break;
        }
    }
    const next_idx: usize = if (cur_idx) |idx|
        if (reverse)
            (if (idx == 0) app.models.len - 1 else idx - 1)
        else
            (idx + 1) % app.models.len
    else if (reverse)
        app.models.len - 1
    else
        0;
    const chosen = app.models[next_idx];
    const full = std.mem.print(&buf, "{s}/{s}", .{ chosen.provider, chosen.id }) catch return;
    try app.write_setting(client, arena, .model, full);
    var note: [NOTICE_BYTES_MAX]u8 = undefined;
    app.set_notice(std.mem.print(&note, "Model: {s}", .{full}) catch "Model updated");
}

fn cycle_thinking(app: *App, client: *Client, arena: Allocator) Error!void {
    if (!client.serves(.@"settings/write")) {
        app.set_notice("This host does not support changing thinking effort");
        return;
    }
    if (app.session_len == 0) try app.create(client, arena);
    const current = app.setting_value(.effort);
    var options = app.status.thinking_options().iterator();
    var first: ?[]const u8 = null;
    var found_current = false;
    var next_value: ?[]const u8 = null;
    while (options.next()) |option| {
        const name = EFFORT_NAMES[@backingInt(option)];
        if (first == null) first = name;
        if (found_current) {
            next_value = name;
            break;
        }
        if (std.mem.eql(u8, name, current)) found_current = true;
    }
    const chosen = next_value orelse first orelse return;
    try app.write_setting(client, arena, .effort, chosen);
    var note: [NOTICE_BYTES_MAX]u8 = undefined;
    app.set_notice(std.mem.print(&note, "Thinking: {s}", .{chosen}) catch "Thinking updated");
}

/// The draft stays available when the user goes down past the newest recalled prompt.
fn recall(app: *App, direction: enum { older, newer }) Error!void {
    const count = app.timeline.row_count();
    const current = app.recall_index orelse count;
    if (direction == .newer and current == count) return;
    for (0..count) |step| {
        const distance: u32 = @intCast(step + 1);
        const index = switch (direction) {
            .older => if (distance <= current) current - distance else return,
            .newer => current + distance,
        };
        if (index == count) {
            app.take_draft();
            return;
        }
        const row = app.timeline.row(index);
        if (row.kind != .user_message or row.body.len > PROMPT_BYTES_MAX) continue;
        if (app.recall_index == null) {
            app.draft = app.editor;
            app.draft_attachments.clear(app.gpa);
            app.draft_attachments = app.attachments;
            app.attachments = .{};
        }
        if (!app.editor.prefill(row.body)) unreachable;
        app.recall_index = index;
        try app.restore_images(row.image_names, row.images);
        return;
    }
    if (direction == .newer) app.take_draft();
}

fn take_draft(app: *App) void {
    app.editor = app.draft;
    app.attachments.clear(app.gpa);
    app.attachments = app.draft_attachments;
    app.draft_attachments = .{};
    app.recall_index = null;
}

/// The images of a sent message replace those of the composer; both texts have a line for each.
fn restore_images(app: *App, image_names: []const u8, list: []const u8) Allocator.Error!void {
    app.attachments.clear(app.gpa);
    if (list.len == 0) return;
    var names = std.mem.splitScalar(u8, image_names, '\n');
    var images = std.mem.splitScalar(u8, list, '\n');
    while (images.next()) |base64| try app.restore_image(names.next() orelse "", base64);
}

fn restore_image(app: *App, name: []const u8, base64: []const u8) Allocator.Error!void {
    app.attachments.restore(app.gpa, name, base64) catch |err| try app.report_image(err, name);
}

const MessageImages = struct { names: []const u8 = "", list: []const u8 = "" };

/// The images of the user message `item`, copied: a change of the session frees its rows.
fn message_images(app: *const App, arena: Allocator, item: []const u8) Error!MessageImages {
    for (0..app.timeline.row_count()) |index| {
        const row = app.timeline.row(@intCast(index));
        if (row.kind != .user_message or !std.mem.eql(u8, row.id, item)) continue;
        return .{
            .names = try arena.dupe(u8, row.image_names),
            .list = try arena.dupe(u8, row.images),
        };
    }
    return .{};
}

/// The notice for an image that the prompt does not take.
fn report_image(app: *App, err: prompt_image.Error, name: []const u8) Allocator.Error!void {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    var name_buffer: [Attachments.NAME_BYTES_MAX]u8 = undefined;
    var note: [NOTICE_BYTES_MAX]u8 = undefined;
    const label = graphics.safe_name(&name_buffer, name);
    app.set_notice(prompt_image.format_error(&note, err, label));
}

fn attach_file(app: *App, client: *Client, path: []const u8) prompt_image.Error!void {
    const data = try prompt_image.read_file(client.io, app.gpa, path);
    defer app.gpa.free(data);
    try app.attachments.add(app.gpa, std.fs.path.basename(path), data);
}

/// Attaches the images that a paste or a drop names. False: the paste is text, also when no
/// file is at the path; the notice says that then.
fn attach_paths(app: *App, client: *Client, arena: Allocator, text: []const u8) Error!bool {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len > prompt_image.PASTED_PATHS_MAX * prompt_image.PATH_BYTES_MAX) return false;
    const paths = try prompt_image.pasted_paths(arena, trimmed, app.home) orelse one: {
        // A path that was copied as text has its spaces with no escape.
        if (!prompt_image.path_is_image(trimmed)) return false;
        const buffer = try arena.alloc(u8, prompt_image.PATH_BYTES_MAX);
        const path = prompt_image.drop_path(client.io, buffer, trimmed) orelse return false;
        break :one try arena.dupe([]const u8, &.{path});
    };
    var is_text = true;
    var failed = false;
    if (!app.host_closing) app.set_notice("");
    for (paths) |path| {
        app.attach_file(client, path) catch |err| {
            if (err != error.Unreadable) is_text = false;
            // The first failure explains the others.
            if (!failed) try app.report_image(err, std.fs.path.basename(path));
            failed = true;
            continue;
        };
        is_text = false;
    }
    return !is_text;
}

/// Ctrl+V, or the empty paste that a terminal sends when the clipboard has no text.
fn paste_clipboard(app: *App, client: *Client, arena: Allocator) Error!void {
    const NAME = "clipboard image";
    const result = app.clipboard.read(client.io, arena) catch |err|
        return app.report_image(err, NAME);
    switch (result) {
        .image => |data| {
            if (!app.host_closing) app.set_notice("");
            app.attachments.add(app.gpa, NAME, data) catch |err|
                return app.report_image(err, NAME);
        },
        .file => |path| {
            if (!app.host_closing) app.set_notice("");
            app.attach_file(client, path) catch |err|
                return app.report_image(err, std.fs.path.basename(path));
        },
        .empty => app.set_notice("The clipboard has no image"),
        .unavailable => |message| app.set_notice(message),
    }
}

/// Attaches each `@image` of the prompt; its name stays in the text without the `@`, so that
/// the server does not look for a text file. False: an image did not attach, the notice says
/// why and the prompt stays in the composer.
fn attach_mentions(app: *App, client: *Client, arena: Allocator) Error!bool {
    const text = app.editor.text();
    var kept: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    var at: usize = 0;
    var attached = true;
    while (std.mem.findScalarPos(u8, text, at, '@')) |sigil| {
        at = sigil + 1;
        if (sigil > 0 and !std.ascii.isWhitespace(text[sigil - 1])) continue;
        const quoted = at < text.len and text[at] == '"';
        const first = if (quoted) at + 1 else at;
        const last = std.mem.findAnyPos(u8, text, first, if (quoted) "\"" else " \t\r\n") orelse
            text.len;
        const word = text[first..last];
        const path = if (quoted) word else std.mem.trimEnd(u8, word, ".,;:!?)");
        if (!prompt_image.path_is_image(path)) continue;
        const resolved = if (std.mem.startsWith(u8, path, "~/"))
            try std.fs.path.resolve(arena, &.{ app.home, path[2..] })
        else
            try std.fs.path.resolve(arena, &.{ app.cwd, path });
        app.attach_file(client, resolved) catch |err| {
            try app.report_image(err, std.fs.path.basename(path));
            attached = false;
            break;
        };
        try kept.appendSlice(arena, text[copied..sigil]);
        try kept.appendSlice(arena, path);
        copied = first + path.len + @intFromBool(quoted and last < text.len);
        at = copied;
    }
    if (copied > 0) {
        try kept.appendSlice(arena, text[copied..]);
        // The text only becomes shorter.
        if (!app.editor.replace(kept.items)) unreachable;
        app.editor.move_to(app.editor.len);
    }
    return attached;
}

/// A large paste goes into the prompt as a token; a small one as its text.
fn insert_paste(app: *App, client: *Client, arena: Allocator, text: []const u8) Error!void {
    if (text.len == 0) return app.paste_clipboard(client, arena);
    if (try app.attach_paths(client, arena, text)) return;
    if (!Pastes.is_large(text)) return app.insert(text, .block);
    const token = try app.pastes.add(app.gpa, text) orelse {
        app.set_notice("Too many large pastes in the prompt");
        return;
    };
    app.insert(token, .block);
}

/// An editor action on the prompt; a paste token goes, or the cursor passes it, whole.
fn edit_prompt(app: *App, action: Editor.Action) void {
    const editor = &app.editor;
    const token = switch (action) {
        .delete_back, .left => app.pastes.token_before(editor.text(), editor.cursor),
        .delete_forward, .right => app.pastes.token_after(editor.text(), editor.cursor),
        else => null,
    } orelse return editor.apply(&app.kill_ring, action);
    switch (action) {
        .delete_back, .delete_forward => editor.erase_span(token.start, token.end),
        .left => editor.move_to(token.start),
        .right => editor.move_to(token.end),
        else => unreachable,
    }
}

fn insert(app: *App, bytes: []const u8, kind: Editor.InsertKind) void {
    if (!app.editor.insert(bytes, kind)) app.set_notice("Prompt is too long");
    app.recall_index = null;
    app.page_offset = 0;
}

/// How a Ctrl+G edit ended.
pub const ExternalEdit = union(enum) {
    /// The editor wrote the new prompt.
    done: []const u8,
    /// Neither `$VISUAL` nor `$EDITOR` is set.
    no_editor,
    /// The editor did not start, or it ended with an error.
    failed,
};

pub fn end_external_edit(app: *App, edit: ExternalEdit) Error!void {
    switch (edit) {
        .done => |text| if (!app.editor.replace(text)) app.set_notice("Prompt is too long"),
        .no_editor => app.set_notice("Set $VISUAL or $EDITOR to edit the prompt in an editor"),
        .failed => app.set_notice("The editor failed; the prompt did not change"),
    }
    try app.command_popup.sync_editor(app.editor.text());
}

/// What the loop does after a key.
pub const InputOutcome = enum {
    stay,
    quit,
    /// Ctrl+G: the loop gives the terminal to `$VISUAL` or `$EDITOR` on the prompt.
    edit_externally,
    /// `/copy`: the loop puts `App.last_reply` on the clipboard.
    copy_reply,
    /// Alt+C: the loop puts `App.last_script` on the clipboard.
    copy_script,

    fn of_quit(quit: bool) InputOutcome {
        return if (quit) .quit else .stay;
    }
};

fn is_ctrl(key: event.Key, codepoint: u21) bool {
    return key.code == .codepoint and key.codepoint == codepoint and
        key.mods.ctrl and !key.mods.alt and !key.mods.super;
}

/// Whether more keys came in the same read as this event. A terminal without bracketed
/// paste sends a paste as keys, faster than a person types them.
pub const Batch = enum { last, more_keys };

pub fn input(
    app: *App,
    client: *Client,
    arena: Allocator,
    data: event.Data,
    events: *const event.EventList,
    batch: Batch,
) Error!InputOutcome {
    const key = switch (data) {
        .key => |key| blk: {
            app.hover = null;
            break :blk key;
        },
        .focus_gained => {
            app.focused = true;
            return .stay;
        },
        .focus_lost => {
            app.focused = false;
            app.hover = null;
            return .stay;
        },
        .resize => {
            app.hit_map.clear();
            app.hover = null;
            return .stay;
        },
        .motion => |motion| {
            app.handle_motion(motion);
            return .stay;
        },
        .mouse => |mouse| return app.handle_mouse(client, arena, mouse),
        .wheel => |wheel| {
            try app.handle_wheel(client, arena, wheel);
            return .stay;
        },
        .paste => |paste| {
            app.hover = null;
            const pasted = events.text(paste.text);
            if (app.resume_picker.open) {
                app.resume_picker.paste(pasted);
            } else if (app.model_picker.open) {
                try app.model_picker.paste(app.gpa, app.models, pasted);
            } else if (app.settings_overlay.open) {
                app.settings_overlay.paste(pasted);
            } else if (app.has_open_overlay()) {
                // Other overlays have no text input.
            } else if (app.open_request()) |head| {
                switch (head.form()) {
                    .input, .editor => if (!app.request_editor.insert(pasted, .block)) {
                        app.set_notice(LONG_ANSWER_NOTICE);
                    },
                    .questions => {
                        const q = head.questions[app.request_question];
                        const draft = &head.drafts[app.request_question];
                        if (ask_row(q, draft, app.request_choice) == .other) {
                            if (!app.request_editor.insert(pasted, .block)) {
                                app.set_notice(LONG_ANSWER_NOTICE);
                            }
                            app.keep_typed_answer();
                        }
                    },
                    .approval, .select, .confirm => {},
                }
            } else if (app.queue_selected()) {
                // Ignore paste while a queue strip row is selected.
            } else {
                try app.insert_paste(client, arena, pasted);
                try app.command_popup.sync_editor(app.editor.text());
                try app.find_mentions(client);
            }
            return .stay;
        },
        else => return .stay,
    };
    // Ctrl+C priority: (1) close open overlay -> (2) clear non-empty draft ->
    // (3) interrupt active request/command/turn -> (4) quit when idle & empty.
    if (is_ctrl(key, 'c')) {
        if (app.has_open_overlay()) {
            app.close_overlays();
            return .stay;
        }
        if (app.queue_edit != null) {
            app.finish_queue_edit_restore_draft();
            app.recall_index = null;
            try app.command_popup.sync_editor(app.editor.text());
            return .stay;
        }
        if (app.editor.len > 0 or app.attachments.count > 0) {
            app.editor.discard();
            app.pastes.clear(app.gpa);
            app.attachments.clear(app.gpa);
            app.recall_index = null;
            try app.command_popup.sync_editor("");
            return .stay;
        }
        if (app.open_request()) |head| {
            switch (head.form()) {
                .approval => {
                    const fallback: wire.ApprovalDecision =
                        if (head.decisions.contains(.cancel)) .cancel else .deny;
                    try app.answer_approval(client, arena, fallback);
                },
                .select, .questions, .confirm, .input, .editor => {
                    try app.answer_dialog(client, arena, null);
                },
            }
            return .stay;
        }
        if (app.running_command()) |item| {
            _ = try client.call(arena, .@"command/interrupt", .{
                .session = app.session(),
                .item = item,
            });
            return .stay;
        }
        if (app.busy) {
            _ = try client.call(arena, .@"turn/interrupt", .{ .session = app.session() });
            return .stay;
        }
        return .quit;
    }
    const usage = &app.status.usage;
    if (key.code == .f3 and usage.available()) {
        if (key.action == .press) {
            if (usage.shown) {
                usage.shown = false;
            } else if (!app.has_open_overlay()) {
                app.close_overlays();
                usage.shown = true;
            }
        }
        return .stay;
    }
    if (usage.shown) {
        if (key.code == .escape) usage.shown = false;
        return .stay;
    }
    if (app.help_overlay.open) {
        _ = app.help_overlay.handle_key(key, app.page_rows);
        return .stay;
    }
    if (app.subagents.open) {
        try app.subagents_input(client, arena, key);
        return .stay;
    }
    if (app.resume_picker.open) {
        return .of_quit(try app.resume_input(client, arena, key, events));
    }
    if (app.model_picker.open) {
        try app.model_picker_input(client, arena, key, events);
        return .stay;
    }
    if (app.fork_picker.open) {
        try app.fork_input(client, arena, key);
        return .stay;
    }
    if (app.settings_overlay.open) {
        try app.settings_overlay_input(client, arena, key);
        return .stay;
    }
    if (app.request_count > 0) {
        try app.request_input(client, arena, key, events);
        return .stay;
    }
    if (app.command_popup.open) {
        switch (key.code) {
            .escape => {
                app.command_popup.dismiss();
                return .stay;
            },
            .up => {
                app.command_popup.move_up();
                return .stay;
            },
            .down => {
                app.command_popup.move_down();
                return .stay;
            },
            .tab => {
                if (app.command_popup.selected_entry()) |entry| {
                    try app.complete_command(arena, entry);
                }
                return .stay;
            },
            .enter => if (!key.mods.shift and batch == .last) {
                if (app.command_popup.selected_entry()) |entry| {
                    const source = entry.source;
                    const argument = entry_argument(entry);
                    try app.complete_command(arena, entry);
                    if (key.mods.alt) {
                        if (app.busy) {
                            if (argument == .required) return .stay;
                            return app.submit(client, arena, .steer);
                        }
                        app.insert("\n", .typed);
                        try app.command_popup.sync_editor(app.editor.text());
                        return .stay;
                    }
                    // A mention stays in the prompt; a command that needs its argument waits
                    // for it in the editor.
                    if (source == .file or source == .symbol or source == .workflow) return .stay;
                    if (argument == .required) return .stay;
                    return app.submit(client, arena, app.enter_mode());
                }
            },
            else => {},
        }
    }
    if (key.code == .codepoint and (key.codepoint == 'o' or key.codepoint == 'O') and
        key.mods.ctrl and !key.mods.alt and !key.mods.super)
    {
        if (key.action == .press) app.tools_expanded = !app.tools_expanded;
        return .stay;
    }
    if (key.code == .codepoint and key.mods.alt and !key.mods.ctrl and !key.mods.super) {
        const pressed = key.action == .press;
        switch (key.codepoint) {
            'w' => {
                if (pressed) app.script_wrap = !app.script_wrap;
                return .stay;
            },
            'a' => {
                if (pressed) app.scripts_full = !app.scripts_full;
                return .stay;
            },
            'c' => return if (pressed) app.copy_script() else .stay,
            else => {},
        }
    }
    if (key.code == .codepoint and (key.codepoint == 't' or key.codepoint == 'T') and
        key.mods.ctrl and !key.mods.alt and !key.mods.super)
    {
        if (key.action == .press) app.thinking_shown = !app.thinking_shown;
        return .stay;
    }
    if (key.code == .codepoint and key.codepoint == 's' and
        key.mods.ctrl and !key.mods.alt and !key.mods.super)
    {
        if (key.action == .press) try app.open_subagents(client, arena);
        return .stay;
    }
    if (key.code == .codepoint and (key.codepoint == 'l' or key.codepoint == 'L') and
        key.mods.ctrl and !key.mods.alt and !key.mods.super)
    {
        if (key.action == .press) try app.open_model_picker(client, arena);
        return .stay;
    }
    if (key.code == .codepoint and (key.codepoint == 'p' or key.codepoint == 'P') and
        key.mods.ctrl and !key.mods.alt and !key.mods.super)
    {
        if (key.action == .press) try app.cycle_model(client, arena, key.mods.shift);
        return .stay;
    }
    if (key.code == .codepoint and (key.codepoint == 'x' or key.codepoint == 'X') and
        key.mods.ctrl and !key.mods.alt and !key.mods.super)
    {
        if (key.action == .press) return app.copy_reply();
        return .stay;
    }
    if (key.code == .tab and key.mods.shift and
        !key.mods.ctrl and !key.mods.alt and !key.mods.super)
    {
        if (key.action == .press) try app.cycle_thinking(client, arena);
        return .stay;
    }
    if (app.queue_selected()) {
        if (is_ctrl(key, 'd') and app.editor.len == 0 and app.attachments.count == 0) return .quit;
        try app.queue_strip_input(client, arena, key);
        return .stay;
    }
    if (key.code == .escape) {
        if (app.queue_edit != null) {
            try app.cancel_queue_edit(client, arena);
            return .stay;
        }
        if (app.running_command()) |item| {
            _ = try client.call(arena, .@"command/interrupt", .{
                .session = app.session(),
                .item = item,
            });
        } else if (app.busy) {
            _ = try client.call(arena, .@"turn/interrupt", .{ .session = app.session() });
        }
        return .stay;
    }
    const plain = !key.mods.ctrl and !key.mods.alt and !key.mods.super;
    if (app.editor.len == 0 and plain and key.code == .codepoint and key.codepoint == '?') {
        app.open_help();
        return .stay;
    }
    const editor = &app.editor;
    if (key.code == .end and !key.mods.alt and !key.mods.super and
        (app.page_offset > 0 or editor.len == 0))
    {
        app.page_offset = 0;
        return .stay;
    }
    if (key.code == .home and !key.mods.alt and !key.mods.super and
        (editor.len == 0 or key.mods.ctrl))
    {
        app.page_offset = std.math.maxInt(u32);
        return .stay;
    }
    if (is_ctrl(key, 'd')) {
        if (editor.len == 0 and app.attachments.count == 0) return .quit;
        app.edit_prompt(.delete_forward);
    } else if (is_ctrl(key, 'g')) {
        return .edit_externally;
    } else if (is_ctrl(key, 'v')) {
        try app.paste_clipboard(client, arena);
    } else if (Editor.Action.of(key)) |action| {
        if (action == .delete_back and editor.cursor == 0) {
            app.attachments.remove_last(app.gpa);
        } else app.edit_prompt(action);
    } else switch (key.code) {
        // Alt+Enter steers the running turn; with no turn it makes a new line.
        // Keys that follow in the same read are a paste: its line breaks do not send.
        .enter => if (key.mods.alt and app.busy) {
            return app.submit(client, arena, .steer);
        } else if (key.mods.shift or key.mods.alt or batch == .more_keys) {
            app.insert("\n", .typed);
        } else return app.submit(client, arena, app.enter_mode()),
        .codepoint => if (key.text.len > 0) app.insert(events.text(key.text), .typed),
        .up => if (key.mods.alt) {
            app.select_queue_strip();
        } else if (!editor.move_line(.up)) try app.recall(.older),
        .down => if (!editor.move_line(.down)) try app.recall(.newer),
        .page_up => app.page_offset +|= app.page_rows,
        .page_down => app.page_offset -|= app.page_rows,
        else => {},
    }
    try app.command_popup.sync_editor(app.editor.text());
    // Keys that follow in the same read change the mention again: ask after the last one.
    if (batch == .last) try app.find_mentions(client);
    return .stay;
}

/// The argument a built-in entry of the popup takes; none for any other entry.
fn entry_argument(entry: *const popup.CommandPopup.Entry) Command.Argument {
    if (entry.source != .builtin) return .none;
    return entry.command.?.info().argument;
}

/// Puts the name of a popup entry in the editor. A command that takes text gets a space,
/// and the popup lists its values. A path or a definition takes the place of its mention.
fn complete_command(
    app: *App,
    arena: Allocator,
    entry: *const popup.CommandPopup.Entry,
) Error!void {
    switch (entry.source) {
        .builtin, .server, .skill, .argument => {},
        .file, .symbol => {
            const before = app.editor.text()[0..app.command_popup.mention_start];
            const mention = try std.mem.concat(arena, u8, &.{ before, "@", entry.name, " " });
            if (!app.editor.replace(mention)) app.set_notice("The prompt is too long");
            app.command_popup.close();
            return app.command_popup.sync_editor(app.editor.text());
        },
        .workflow => {
            const before = app.editor.text()[0..app.command_popup.mention_start];
            const inserted = try std.mem.concat(arena, u8, &.{ before, entry.name, " " });
            if (!app.editor.replace(inserted)) app.set_notice("The prompt is too long");
            app.command_popup.close();
            return app.command_popup.sync_editor(app.editor.text());
        },
    }
    const argument = entry_argument(entry);
    _ = app.editor.replace(entry.name);
    if (argument == .none) return app.command_popup.dismiss();
    app.insert(" ", .typed);
    app.command_popup.close();
    try app.command_popup.sync_editor(app.editor.text());
}

fn open_help(app: *App) void {
    app.close_overlays();
    app.help_overlay.show();
}

/// The timeline the chat lays out: the transcript of a subagent while the drawer shows it.
pub fn chat_timeline(app: *const App) *const Timeline {
    if (app.subagents.open and app.subagents.view == .transcript) return &app.subagents.transcript;
    return &app.timeline;
}

fn open_subagents(app: *App, client: *Client, arena: Allocator) Error!void {
    app.close_overlays();
    app.subagents.show();
    if (!client.serves(.@"subagents/list")) {
        app.set_notice("This host does not serve subagents");
        return;
    }
    if (app.session_len == 0) return;
    const result = client.call(arena, .@"subagents/list", .{ .session = app.session() }) catch |err|
        switch (err) {
            error.Remote => return app.report(client, err),
            else => |rest| return rest,
        };
    app.subagents.replace(result.subagents);
    app.subagents.show();
}

fn subagents_input(app: *App, client: *Client, arena: Allocator, key: event.Key) Error!void {
    try app.apply_subagents_action(client, arena, app.subagents.handle_key(key, app.page_rows));
}

fn apply_subagents_action(
    app: *App,
    client: *Client,
    arena: Allocator,
    action: Subagents.Action,
) Error!void {
    switch (action) {
        .none => {},
        .close => app.subagents.close(),
        .open_transcript => |index| {
            if (!client.serves(.@"session/items")) {
                app.set_notice("This host does not serve subagent transcripts");
                return;
            }
            const page = client.call(arena, .@"session/items", .{
                .session = app.subagents.list()[index].session(),
                .limit = Subagents.TRANSCRIPT_ITEMS_MAX,
            }) catch |err| switch (err) {
                error.Remote => return app.report(client, err),
                else => |rest| return rest,
            };
            try app.subagents.show_transcript(arena, index, page);
        },
        .cancel => |index| {
            if (!client.serves(.@"subagents/cancel")) {
                app.set_notice("This host does not support cancelling subagents");
                return;
            }
            const run_id = app.subagents.list()[index].session();
            _ = client.call(arena, .@"subagents/cancel", .{
                .session = run_id,
            }) catch |err| switch (err) {
                error.Remote => return app.report(client, err),
                else => |rest| return rest,
            };
            app.set_notice("Cancelled subagent");
        },
        .resume_run => |index| {
            if (!client.serves(.@"subagents/resume")) {
                app.set_notice("This host does not support resuming subagents");
                return;
            }
            const run_id = app.subagents.list()[index].session();
            _ = client.call(arena, .@"subagents/resume", .{
                .session = run_id,
            }) catch |err| switch (err) {
                error.Remote => return app.report(client, err),
                else => |rest| return rest,
            };
            app.set_notice("Resumed subagent");
        },
    }
}

fn open_resume(app: *App, client: *Client, arena: Allocator) Error!void {
    app.close_overlays();
    app.resume_picker.reset_open();
    if (!client.serves(.@"project/sessions")) {
        app.set_notice("This host does not support /resume");
        return;
    }
    for (0..RESUME_INITIAL_PAGES_MAX) |_| {
        _ = try app.fetch_resume_page(client, arena);
        if (app.resume_picker.entries.items.len >= RESUME_INITIAL_ROWS_TARGET) break;
        if (app.resume_picker.next_cursor == null) break;
    }
}
fn fetch_resume_page(app: *App, client: *Client, arena: Allocator) Error!u32 {
    if (!client.serves(.@"project/sessions")) return 0;
    const listed = try client.call(arena, .@"project/sessions", .{
        .project = app.project.project,
        .root = app.project.root,
        .limit = RESUME_PAGE_LIMIT,
        .before = app.resume_picker.next_cursor,
    });
    return app.resume_picker.append_page(listed);
}

fn resume_input(
    app: *App,
    client: *Client,
    arena: Allocator,
    key: event.Key,
    events: *const event.EventList,
) Error!bool {
    const typed = if (key.text.len > 0) events.text(key.text) else "";
    const action = app.resume_picker.handle_key(key, typed, app.session_len > 0, app.page_rows);
    return app.apply_resume_action(client, arena, action);
}

fn apply_resume_action(
    app: *App,
    client: *Client,
    arena: Allocator,
    action: popup.ResumePicker.Action,
) Error!bool {
    switch (action) {
        .none, .close => return false,
        .exit => return true,
        .new_session => {
            app.resume_picker.close();
            if (client.serves(.@"session/create")) try app.create(client, arena);
            return false;
        },
        .open => |target_id| {
            var id_buf: [SESSION_BYTES_MAX]u8 = undefined;
            const len = @min(target_id.len, id_buf.len);
            @memcpy(id_buf[0..len], target_id[0..len]);
            app.resume_picker.close();
            try app.open(client, id_buf[0..len]);
            return false;
        },
        .rename => |req| {
            var id_buf: [SESSION_BYTES_MAX]u8 = undefined;
            const id_len = @min(req.id.len, id_buf.len);
            @memcpy(id_buf[0..id_len], req.id[0..id_len]);
            var title_buf: [popup.ResumePicker.RENAME_BYTES_MAX]u8 = undefined;
            const title_len = @min(req.title.len, title_buf.len);
            @memcpy(title_buf[0..title_len], req.title[0..title_len]);
            const id = id_buf[0..id_len];
            const new_title = title_buf[0..title_len];
            if (!client.serves(.@"session/update")) {
                app.set_notice("This host does not support renaming sessions");
                return false;
            }
            _ = try client.call(arena, .@"session/update", .{
                .session = id,
                .title = new_title,
            });
            try app.resume_picker.update_title(id, new_title);
            if (app.session_len > 0 and std.mem.eql(u8, id, app.session())) {
                app.set_title(new_title);
            }
            return false;
        },
        .trash => |target_id| {
            var id_buf: [SESSION_BYTES_MAX]u8 = undefined;
            const id_len = @min(target_id.len, id_buf.len);
            @memcpy(id_buf[0..id_len], target_id[0..id_len]);
            const id = id_buf[0..id_len];
            if (!client.serves(.@"x-ymir/session/trash")) {
                app.set_notice("This host does not support trashing sessions");
                return false;
            }
            const res = try client.call(arena, .@"x-ymir/session/trash", .{
                .session = id,
                .project = app.project.project,
                .root = app.project.root,
            });
            if (res.trashed) {
                app.resume_picker.remove_entry(id);
                if (app.session_len > 0 and std.mem.eql(u8, id, app.session())) {
                    app.session_len = 0;
                    app.clear_requests();
                    app.set_title("");
                    app.timeline.clear();
                    app.session_serial +%= 1;
                }
            } else if (res.held_outside) {
                app.set_notice("Session is locked by another process");
            }
            return false;
        },
        .fetch_more => {
            if (app.resume_picker.next_cursor != null) {
                _ = try app.fetch_resume_page(client, arena);
            }
            return false;
        },
    }
}

fn read_all_settings(app: *App, client: *Client, arena: Allocator) Error!void {
    if (!client.serves(.@"settings/read")) return;
    const read = try client.call(arena, .@"settings/read", .{
        .session = app.session(),
        .keys = ALL_SETTINGS_KEYS,
    });
    app.settings_overlay.clear_settings();
    app.take_settings(read.settings);
}

fn open_settings(app: *App, client: *Client, arena: Allocator) Error!void {
    try app.open_settings_tab(client, arena, .general, null);
}

fn open_settings_tab(
    app: *App,
    client: *Client,
    arena: Allocator,
    tab: popup.SettingsTab,
    row: ?u32,
) Error!void {
    app.close_overlays();
    if (app.session_len == 0) try app.create(client, arena);
    try app.read_all_settings(client, arena);
    if (tab == .account) try app.refresh_providers(client, arena, false);
    if (row) |r| {
        app.settings_overlay.show_row(tab, r);
    } else {
        app.settings_overlay.show(tab);
    }
}

fn read_access_settings(app: *App, client: *Client, arena: Allocator) Error!void {
    if (!client.serves(.@"settings/read")) return;
    const read = try client.call(arena, .@"settings/read", .{
        .session = app.session(),
        .keys = ACCESS_SETTING_KEYS,
    });
    app.settings_overlay.access.clear_settings();
    app.take_settings(read.settings);
}

fn open_access(app: *App, client: *Client, arena: Allocator) Error!void {
    try app.open_settings_tab(client, arena, .policy, null);
}

fn refresh_providers(
    app: *App,
    client: *Client,
    arena: Allocator,
    notify: bool,
) Error!void {
    if (!client.serves(.@"x-ymir/providers/list")) {
        if (notify) app.set_notice("This host does not support provider status");
        return;
    }
    if (app.session_len == 0) try app.create(client, arena);
    const listed = client.call(arena, .@"x-ymir/providers/list", .{
        .session = app.session(),
    }) catch |err| switch (err) {
        error.Remote => {
            if (notify) app.report(client, err);
            return;
        },
        else => |other| return other,
    };
    app.settings_overlay.providers.load(listed);
    switch (listed.signin.phase) {
        .signed_in => {
            app.clear_login_state();
            if (notify) app.set_notice("Signed in");
        },
        .failed => {
            app.clear_login_state();
            if (listed.signin.message.len > 0) {
                app.set_login_message(listed.signin.message);
                if (notify) app.set_notice(listed.signin.message);
            } else if (notify) {
                app.set_notice("Sign-in failed");
            }
        },
        .waiting => {
            if (listed.signin.message.len > 0) app.set_login_message(listed.signin.message);
            if (notify) app.set_notice("Still waiting for browser sign-in…");
        },
        .none => if (notify) app.set_notice("Provider auth status refreshed"),
    }
    app.settings_overlay.clamp_selection();
}

fn write_provider_key(
    app: *App,
    client: *Client,
    arena: Allocator,
    provider_index: u8,
    key_value: ?[]const u8,
) Error!void {
    if (!client.serves(.@"x-ymir/providers/key")) {
        app.set_notice("This host does not support saving API keys");
        return;
    }
    if (provider_index >= app.settings_overlay.providers.count) return;
    if (app.session_len == 0) try app.create(client, arena);
    const entry = app.settings_overlay.providers.entries[provider_index];
    const result = client.call(arena, .@"x-ymir/providers/key", .{
        .session = app.session(),
        .provider = entry.id(),
        .key = key_value,
    }) catch |err| switch (err) {
        error.Remote => return app.report(client, err),
        else => |other| return other,
    };
    app.settings_overlay.providers.load(result);
    if (key_value != null) app.clear_login_state();
    var note: [NOTICE_BYTES_MAX]u8 = undefined;
    const msg = if (result.message.len > 0)
        result.message
    else if (key_value != null)
        (std.mem.print(&note, "Saved key for {s}", .{entry.name()}) catch "API key saved")
    else
        (std.mem.print(&note, "Removed key for {s}", .{entry.name()}) catch "API key removed");
    app.set_notice(msg);
}

fn run_access(app: *App, client: *Client, arena: Allocator, argument: []const u8) Error!void {
    const ap = &app.settings_overlay.access;
    switch (popup.parse_access_command(argument)) {
        .open_popup => try app.open_access(client, arena),
        .invalid => app.set_notice(
            "Usage: /access [global|project|session] policy on|off | default ask|deny | " ++
                "sandbox on|off | level <lvl> | net <mode> | allow-dir|deny-dir|allow-cmd|" ++
                "deny-cmd|allow-net|deny-net|net-allow <val>",
        ),
        .net_allow_session_forbidden => app.set_notice(
            "net_allow is only supported on global or project scope (not session)",
        ),
        .set_scalar => |cmd| {
            if (app.session_len == 0) try app.create(client, arena);
            try app.write_access_scalar(client, arena, cmd.scope, cmd.key, cmd.value);
        },
        .add_policy_rule => |cmd| {
            if (app.session_len == 0) try app.create(client, arena);
            try app.read_access_settings(client, arena);
            const added = try ap.policy_scopes.getPtr(cmd.scope).add_item(
                app.gpa,
                cmd.list,
                cmd.text,
            );
            if (!added) {
                app.set_notice("Rule already present");
                return;
            }
            try app.write_access_policy(client, arena, cmd.scope, cmd.list, cmd.text, true);
        },
        .remove_policy_rule => |cmd| {
            if (app.session_len == 0) try app.create(client, arena);
            try app.read_access_settings(client, arena);
            if (!ap.policy_scopes.getPtr(cmd.scope).remove_by_value(
                app.gpa,
                cmd.list,
                cmd.text,
            )) {
                app.set_notice("Rule not found in that scope");
                return;
            }
            try app.write_access_policy(client, arena, cmd.scope, cmd.list, cmd.text, false);
        },
        .add_net_allow => |cmd| {
            if (!popup.AccessPopup.allows_net_allow(cmd.scope)) {
                app.set_notice("net_allow is only supported on global or project scope");
                return;
            }
            if (app.session_len == 0) try app.create(client, arena);
            try app.read_access_settings(client, arena);
            const added = try ap.net_allow_scopes.getPtr(cmd.scope).add(
                app.gpa,
                cmd.host,
            );
            if (!added) {
                app.set_notice("Host already in net_allow");
                return;
            }
            try app.write_access_net_allow(client, arena, cmd.scope, cmd.host, true);
        },
        .remove_net_allow => |cmd| {
            if (!popup.AccessPopup.allows_net_allow(cmd.scope)) {
                app.set_notice("net_allow is only supported on global or project scope");
                return;
            }
            if (app.session_len == 0) try app.create(client, arena);
            try app.read_access_settings(client, arena);
            if (!ap.net_allow_scopes.getPtr(cmd.scope).remove_by_value(
                app.gpa,
                cmd.host,
            )) {
                app.set_notice("Host not found in net_allow");
                return;
            }
            try app.write_access_net_allow(client, arena, cmd.scope, cmd.host, false);
        },
    }
}

fn settings_overlay_input(
    app: *App,
    client: *Client,
    arena: Allocator,
    key: event.Key,
) Error!void {
    const action = app.settings_overlay.handle_key(key, app.page_rows, app.login_pending);
    try app.apply_settings_action(client, arena, action);
}

fn apply_settings_action(
    app: *App,
    client: *Client,
    arena: Allocator,
    action: popup.SettingsOverlay.Action,
) Error!void {
    const ov = &app.settings_overlay;
    const ap = &ov.access;
    switch (action) {
        .none, .close => {},
        .tab_changed => |next_tab| {
            if (next_tab == .account and !ov.providers.loaded) {
                try app.refresh_providers(client, arena, false);
            }
        },
        .open_model_picker => try app.open_model_picker(client, arena),
        .toggle_show_thinking => {
            app.thinking_shown = !app.thinking_shown;
            app.set_notice(if (app.thinking_shown)
                "Show thinking: expanded"
            else
                "Show thinking: compact");
        },
        .toggle_tools_expanded => {
            app.tools_expanded = !app.tools_expanded;
            app.set_notice(if (app.tools_expanded)
                "Tool output: expanded"
            else
                "Tool output: compact");
        },
        .cycle_general => |row| try app.cycle_general_setting(client, arena, row),
        .cycle_model => |row| try app.cycle_model_setting(client, arena, row),
        .clear_fallback => try app.write_wire_setting(client, arena, .session, "fallback", .null),
        .write_access_scalar => |w| {
            try app.write_access_scalar(client, arena, w.scope, w.key, w.value);
        },
        .toggle_deny_cap => |tc| {
            const denied = ap.policy_scopes.getPtr(tc.scope).toggle_cap(tc.cap);
            try app.write_access_policy_cap(client, arena, tc.scope, tc.cap, denied);
        },
        .add_policy_rule => |add| {
            const added = try ap.policy_scopes.getPtr(add.scope).add_item(
                app.gpa,
                add.list,
                add.text.slice(),
            );
            if (!added) return;
            try app.write_access_policy(client, arena, add.scope, add.list, add.text.slice(), true);
        },
        .remove_policy_rule => |rem| {
            const items = ap.policy_scopes.getPtrConst(rem.scope).items_of(rem.list);
            if (rem.index >= items.len) return;
            const saved = try arena.dupe(u8, items[rem.index]);
            _ = ap.policy_scopes.getPtr(rem.scope).remove_item(
                app.gpa,
                rem.list,
                rem.index,
            );
            ov.clamp_selection();
            try app.write_access_policy(client, arena, rem.scope, rem.list, saved, false);
        },
        .add_net_allow => |add| {
            if (!popup.AccessPopup.allows_net_allow(add.scope)) return;
            const added = try ap.net_allow_scopes.getPtr(add.scope).add(
                app.gpa,
                add.host.slice(),
            );
            if (!added) return;
            try app.write_access_net_allow(client, arena, add.scope, add.host.slice(), true);
        },
        .remove_net_allow => |rem| {
            if (!popup.AccessPopup.allows_net_allow(rem.scope)) return;
            const hosts = ap.net_allow_scopes.getPtrConst(rem.scope).items.items;
            if (rem.index >= hosts.len) return;
            const saved = try arena.dupe(u8, hosts[rem.index]);
            _ = ap.net_allow_scopes.getPtr(rem.scope).remove_at(app.gpa, rem.index);
            ov.clamp_selection();
            try app.write_access_net_allow(client, arena, rem.scope, saved, false);
        },
        .signin => |s| {
            const provider: []const u8 = if (s.provider_index) |idx| blk: {
                if (idx >= ov.providers.count) return;
                break :blk ov.providers.entries[idx].id();
            } else blk: {
                const active = app.provider_name();
                if (active.len == 0) {
                    app.set_notice("No provider in the model setting");
                    return;
                }
                break :blk active;
            };
            try app.sign_in_provider(client, arena, provider, s.action, false);
        },
        .set_provider_key => |sk| {
            try app.write_provider_key(client, arena, sk.provider_index, sk.key.slice());
        },
        .remove_provider_key => |idx| {
            try app.write_provider_key(client, arena, idx, null);
        },
        .refresh_providers => try app.refresh_providers(client, arena, true),
    }
}

fn handle_motion(app: *App, motion: event.Motion) void {
    if (motion.button != null or motion.mods.shift) {
        app.hover = null;
        return;
    }
    const cell = app.hit_map.point_to_cell(motion.position) orelse {
        app.hover = null;
        return;
    };
    const target = app.hit_map.hit_test(cell.x, cell.y) orelse {
        app.hover = null;
        return;
    };
    app.hover = if (target.is_hoverable()) target else null;
}

fn handle_wheel(
    app: *App,
    client: *Client,
    arena: Allocator,
    wheel: event.Wheel,
) Error!void {
    if (!std.math.isFinite(wheel.delta.y) or wheel.delta.y == 0) return;
    const dir: i32 = if (wheel.delta.y < 0) -1 else 1;
    const mag_f = @min(@abs(wheel.delta.y), 16.0);
    const raw_steps: i32 = @max(1, @as(i32, @intFromFloat(@round(mag_f))));
    const list_delta: i32 = dir * raw_steps;
    const text_step: u32 = @intCast(@min(raw_steps * 3, 48));

    // Open full-screen overlays own wheel input exclusively (never leak to chat underneath).
    if (app.status.usage.shown) return;
    if (app.help_overlay.open) {
        app.help_overlay.scroll_wheel(dir * @as(i32, @intCast(text_step)), app.page_rows);
        return;
    }
    if (app.subagents.open) {
        const sub_delta: i32 = switch (app.subagents.view) {
            .list => list_delta,
            .transcript => dir * @as(i32, @intCast(text_step)),
        };
        app.subagents.scroll_wheel(sub_delta, app.page_rows);
        return;
    }
    if (app.resume_picker.open) {
        const action = app.resume_picker.scroll_wheel(list_delta, app.page_rows);
        _ = try app.apply_resume_action(client, arena, action);
        return;
    }
    if (app.model_picker.open) {
        app.model_picker.scroll_wheel(list_delta, app.page_rows);
        return;
    }
    if (app.fork_picker.open) {
        app.fork_picker.scroll_wheel(list_delta, app.page_rows);
        return;
    }
    if (app.settings_overlay.open) {
        app.settings_overlay.scroll_wheel(list_delta, app.page_rows);
        return;
    }

    const hit_target: ?hit.HitKind = if (app.hit_map.point_to_cell(wheel.position)) |cell|
        app.hit_map.hit_test(cell.x, cell.y)
    else
        null;

    if (app.command_popup.open) {
        if (hit_target) |target| {
            if (target == .command_row) {
                app.command_popup.scroll_wheel(list_delta);
                return;
            }
        }
    }
    if (app.open_request()) |head| {
        const form = head.form();
        if (form == .select or form == .questions) {
            if (hit_target) |target| {
                if (target == .select_option) {
                    const count = if (form == .questions)
                        ask_row_count(head.questions[app.request_question])
                    else
                        head.choice_count();
                    if (count > 0) {
                        const step_u32: u32 = @intCast(raw_steps);
                        if (dir < 0) {
                            app.request_choice -|= step_u32;
                        } else {
                            app.request_choice = @min(app.request_choice +| step_u32, count - 1);
                        }
                    }
                    return;
                }
            }
        }
    }

    if (dir < 0) {
        app.page_offset +|= text_step;
    } else {
        app.page_offset -|= text_step;
    }
}

fn handle_mouse(
    app: *App,
    client: *Client,
    arena: Allocator,
    mouse: event.Mouse,
) Error!InputOutcome {
    if (mouse.button != .left or mouse.action != .press or mouse.mods.shift) return .stay;
    const cell = app.hit_map.point_to_cell(mouse.position) orelse {
        app.hover = null;
        return .stay;
    };
    const target = app.hit_map.hit_test(cell.x, cell.y) orelse {
        app.hover = null;
        return .stay;
    };

    // Footer interactive chips are always accessible at the bottom status bar.
    switch (target) {
        .footer_workflow => {
            try app.open_subagents(client, arena);
            return .stay;
        },
        .footer_chip => |chip| {
            try app.handle_footer_chip_click(client, arena, chip);
            return .stay;
        },
        else => {},
    }

    // Active full-screen overlays own clicks exclusively (never leak behind overlays).
    if (app.status.usage.shown) return .stay;
    if (app.help_overlay.open) return .stay;
    if (app.subagents.open) {
        switch (target) {
            .subagents_row => |idx| {
                try app.apply_subagents_action(client, arena, app.subagents.select_at(idx));
            },
            .subagents_transcript_back => app.subagents.back_to_list(),
            else => {},
        }
        return .stay;
    }
    if (app.resume_picker.open) {
        switch (target) {
            .resume_row => |idx| {
                return .of_quit(
                    try app.apply_resume_action(client, arena, app.resume_picker.open_at(idx)),
                );
            },
            else => return .stay,
        }
    }
    if (app.model_picker.open) {
        switch (target) {
            .model_row => |idx| {
                try app.apply_model_picker_action(client, arena, app.model_picker.select_at(idx));
            },
            else => {},
        }
        return .stay;
    }
    if (app.fork_picker.open) {
        switch (target) {
            .fork_row => |idx| {
                try app.apply_fork_action(client, arena, app.fork_picker.select_at(idx));
            },
            else => {},
        }
        return .stay;
    }
    if (app.settings_overlay.open) {
        switch (target) {
            .settings_tab => |tab| {
                const action = app.settings_overlay.switch_tab(tab);
                try app.apply_settings_action(client, arena, action);
            },
            .settings_row => |idx| {
                const action = app.settings_overlay.activate_at(idx, app.login_pending);
                try app.apply_settings_action(client, arena, action);
            },
            else => {},
        }
        return .stay;
    }

    if (app.open_request()) |head| {
        switch (target) {
            .approval_chip => |decision| {
                if (head.form() == .approval and head.decisions.contains(decision)) {
                    try app.answer_approval(client, arena, decision);
                }
            },
            .select_option => |idx| {
                if (head.form() == .select and idx < head.options.len) {
                    app.request_choice = idx;
                    try app.answer_dialog(client, arena, .{ .string = head.options[idx] });
                } else if (head.form() == .questions) {
                    try app.click_ask_row(client, arena, idx);
                }
            },
            .confirm_choice => |yes| {
                if (head.form() == .confirm) {
                    app.request_choice = if (yes) 0 else 1;
                    try app.answer_dialog(client, arena, .{ .bool = yes });
                }
            },
            .chat_tool_toggle => app.tools_expanded = !app.tools_expanded,
            .chat_reasoning_toggle => app.thinking_shown = !app.thinking_shown,
            else => {},
        }
        return .stay;
    }

    switch (target) {
        .command_row => |idx| {
            if (app.command_popup.open) {
                if (app.command_popup.select_at(idx)) |entry| {
                    const source = entry.source;
                    const argument = entry_argument(entry);
                    try app.complete_command(arena, entry);
                    if (source == .file or source == .symbol or argument == .required) {
                        return .stay;
                    }
                    return app.submit(client, arena, app.enter_mode());
                }
            }
        },
        .chat_tool_toggle => app.tools_expanded = !app.tools_expanded,
        .chat_reasoning_toggle => app.thinking_shown = !app.thinking_shown,
        .composer_area => app.place_composer_cursor(cell.x, cell.y),
        else => {},
    }
    return .stay;
}

fn handle_footer_chip_click(
    app: *App,
    client: *Client,
    arena: Allocator,
    chip: hit.FooterChip,
) Error!void {
    switch (chip) {
        .login => try app.open_settings_tab(client, arena, .account, null),
        .tools_all, .mode => try app.open_settings_tab(client, arena, .general, null),
        .subagents => try app.open_subagents(client, arena),
        .usage => {
            const usage = &app.status.usage;
            if (usage.shown) {
                usage.shown = false;
            } else if (usage.available()) {
                app.close_overlays();
                usage.shown = true;
            }
        },
        .model => try app.open_model_picker(client, arena),
    }
}

fn place_composer_cursor(app: *App, col: u16, row: u16) void {
    if (app.editor.len == 0) return;
    const span = app.hit_map.prompt_row_at(row) orelse return;
    const text = app.editor.text();
    const row_start = @min(@as(usize, span.byte_start), text.len);
    const row_end = @min(@as(usize, span.byte_end), text.len);
    if (row_end < row_start) return;
    var byte_pos = row_start;
    if (col > span.start_col) {
        var x: u16 = span.start_col;
        var segmenter: cells.Segmenter = .{
            .text = text[row_start..row_end],
            .method = app.hit_map.width_method,
        };
        while (segmenter.next()) |g| {
            const next_x = x +| g.width;
            if (col < next_x) break;
            x = next_x;
            byte_pos = row_start + segmenter.position;
        }
    }
    const clamped: u32 = @intCast(@min(byte_pos, app.editor.len));
    app.editor.move_to(clamped);
}

fn write_wire_setting(
    app: *App,
    client: *Client,
    arena: Allocator,
    scope: wire.WriteScope,
    key: []const u8,
    value: wire.Value,
) Error!void {
    if (!client.serves(.@"settings/write")) {
        app.set_notice("This host does not support changing settings");
        return;
    }
    _ = client.call(arena, .@"settings/write", .{
        .session = app.session(),
        .scope = scope,
        .key = key,
        .value = value,
    }) catch |err| switch (err) {
        error.Remote => return app.report(client, err),
        else => |other| return other,
    };
    app.apply_setting(.{
        .key = key,
        .value = value,
        .scope = scope.layer(),
    });
    var note: [NOTICE_BYTES_MAX]u8 = undefined;
    const shown: []const u8 = switch (value) {
        .string => |s| s,
        .bool => |b| if (b) "true" else "false",
        .null => "default",
        else => "updated",
    };
    app.set_notice(std.mem.print(
        &note,
        "{s}: {s}",
        .{ key, shown },
    ) catch "Setting updated");
}

fn cycle_general_setting(
    app: *App,
    client: *Client,
    arena: Allocator,
    row: popup.SettingsOverlay.GeneralRow,
) Error!void {
    const g = &app.settings_overlay.general;
    switch (row) {
        .mode => {
            const cur = app.setting_value(.mode);
            var next_idx: usize = 0;
            for (MODE_NAMES, 0..) |m, i| {
                if (std.mem.eql(u8, m, cur)) {
                    next_idx = (i + 1) % MODE_NAMES.len;
                    break;
                }
            }
            try app.write_wire_setting(client, arena, .session, "mode", .{
                .string = MODE_NAMES[next_idx],
            });
        },
        .theme => try app.set_theme(client, arena, ""),
        .thinking => try app.cycle_thinking(client, arena),
        .show_thinking, .tools_expanded => {},
        .codemode_stream => {
            const idx = status_file.setting_index("codemode_stream") orelse return;
            const choices = status_file.SETTINGS[idx].values;
            const cur = app.status.value_name(idx) orelse "on";
            var next_idx: usize = 0;
            for (choices, 0..) |c, i| {
                if (std.mem.eql(u8, c, cur)) {
                    next_idx = (i + 1) % choices.len;
                    break;
                }
            }
            try app.write_wire_setting(client, arena, .session, "codemode_stream", .{
                .string = choices[next_idx],
            });
        },
        .search => {
            const idx = status_file.setting_index("search") orelse return;
            const choices = status_file.SETTINGS[idx].values;
            const cur = app.status.value_name(idx) orelse "fff";
            var next_idx: usize = 0;
            for (choices, 0..) |c, i| {
                if (std.mem.eql(u8, c, cur)) {
                    next_idx = (i + 1) % choices.len;
                    break;
                }
            }
            try app.write_wire_setting(client, arena, .session, "search", .{
                .string = choices[next_idx],
            });
        },
        .test_reuse => {
            const next_val: popup.AccessPopup.PolicySwitch = switch (g.test_reuse) {
                .on => .off,
                .off => .on,
            };
            try app.write_wire_setting(client, arena, .session, "test_reuse", .{
                .string = next_val.wire_str(),
            });
        },
        .keep_awake => {
            const next_val = g.keep_awake.next();
            try app.write_wire_setting(client, arena, .global, "keep_awake", .{
                .string = next_val.wire_str(),
            });
        },
        .session_start => {
            const next_val = g.session_start.next();
            try app.write_wire_setting(client, arena, .global, "session_start", .{
                .string = next_val.wire_str(),
            });
        },
        .grammar_offer => {
            const next_val = g.grammar_offer.next();
            try app.write_wire_setting(client, arena, .global, "grammar_offer", .{
                .string = next_val.wire_str(),
            });
        },
    }
}

fn cycle_model_setting(
    app: *App,
    client: *Client,
    arena: Allocator,
    row: popup.SettingsOverlay.ModelRow,
) Error!void {
    const g = &app.settings_overlay.general;
    switch (row) {
        .thinking => try app.cycle_thinking(client, arena),
        .effort_escalate => {
            const next_val = g.effort_escalate.next();
            try app.write_wire_setting(client, arena, .session, "effort_escalate", .{
                .string = next_val.wire_str(),
            });
        },
        .fast_mode => {
            try app.write_wire_setting(client, arena, .session, "fast_mode", .{
                .bool = !g.fast_mode,
            });
        },
        .thinking_display => {
            const next_val = g.thinking_display.next();
            try app.write_wire_setting(client, arena, .session, "thinking_display", .{
                .string = next_val.wire_str(),
            });
        },
        .tools_mode => {
            const next_str: []const u8 = if (app.tools_mode_all()) "codemode" else "all";
            try app.write_wire_setting(client, arena, .session, "tools_mode", .{
                .string = next_str,
            });
        },
        .codemode_preferred => {
            try app.write_wire_setting(client, arena, .session, "codemode_preferred", .{
                .bool = !g.codemode_preferred,
            });
        },
        .model, .provider, .fallback => {},
    }
}

fn write_access_scalar(
    app: *App,
    client: *Client,
    arena: Allocator,
    scope: wire.WriteScope,
    key: popup.AccessPopup.ScalarKey,
    value: ?[]const u8,
) Error!void {
    const wire_val: wire.Value = if (value) |v| .{ .string = v } else .null;
    _ = client.call(arena, .@"settings/write", .{
        .session = app.session(),
        .scope = scope,
        .key = key.wire_key(),
        .value = wire_val,
    }) catch |err| switch (err) {
        error.Remote => return app.report(client, err),
        else => |other| return other,
    };
    app.settings_overlay.access.apply_scalar(scope, key, value);
    var note: [NOTICE_BYTES_MAX]u8 = undefined;
    const shown = value orelse "inherit";
    app.set_notice(std.mem.print(
        &note,
        "{s}: {s} ({s})",
        .{ key.wire_key(), shown, popup.AccessPopup.scope_label(scope) },
    ) catch "Access setting updated");
}

fn write_access_policy_cap(
    app: *App,
    client: *Client,
    arena: Allocator,
    scope: wire.WriteScope,
    cap: popup.AccessPopup.Capability,
    denied: bool,
) Error!void {
    const ap = &app.settings_overlay.access;
    const val = try ap.policy_scopes.getPtrConst(scope).build_wire_value(arena);
    _ = client.call(arena, .@"settings/write", .{
        .session = app.session(),
        .scope = scope,
        .key = "policy",
        .value = val,
    }) catch |err| switch (err) {
        error.Remote => {
            _ = ap.policy_scopes.getPtr(scope).toggle_cap(cap);
            return app.report(client, err);
        },
        else => |other| return other,
    };
    var note: [NOTICE_BYTES_MAX]u8 = undefined;
    app.set_notice(std.mem.print(
        &note,
        "policy.deny_caps: {s} {s} ({s})",
        .{
            cap.wire_name(),
            if (denied) "denied" else "allowed",
            popup.AccessPopup.scope_label(scope),
        },
    ) catch "Policy updated");
}

fn write_access_policy(
    app: *App,
    client: *Client,
    arena: Allocator,
    scope: wire.WriteScope,
    list: popup.AccessPopup.SimpleRuleList,
    text: []const u8,
    added: bool,
) Error!void {
    const ap = &app.settings_overlay.access;
    const val = try ap.policy_scopes.getPtrConst(scope).build_wire_value(arena);
    _ = client.call(arena, .@"settings/write", .{
        .session = app.session(),
        .scope = scope,
        .key = "policy",
        .value = val,
    }) catch |err| switch (err) {
        error.Remote => {
            if (added) {
                _ = ap.policy_scopes.getPtr(scope).remove_by_value(
                    app.gpa,
                    list,
                    text,
                );
            } else {
                _ = try ap.policy_scopes.getPtr(scope).add_item(
                    app.gpa,
                    list,
                    text,
                );
            }
            app.settings_overlay.clamp_selection();
            return app.report(client, err);
        },
        else => |other| return other,
    };
    var note: [NOTICE_BYTES_MAX]u8 = undefined;
    app.set_notice(std.mem.print(
        &note,
        "policy.{s}: {s} {s} ({s})",
        .{
            list.wire_key(),
            if (added) "added" else "removed",
            text,
            popup.AccessPopup.scope_label(scope),
        },
    ) catch "Policy updated");
}

fn write_access_net_allow(
    app: *App,
    client: *Client,
    arena: Allocator,
    scope: wire.WriteScope,
    host: []const u8,
    added: bool,
) Error!void {
    const ap = &app.settings_overlay.access;
    const val = try ap.net_allow_scopes.getPtrConst(scope).build_wire_value(arena);
    _ = client.call(arena, .@"settings/write", .{
        .session = app.session(),
        .scope = scope,
        .key = "net_allow",
        .value = val,
    }) catch |err| switch (err) {
        error.Remote => {
            if (added) {
                _ = ap.net_allow_scopes.getPtr(scope).remove_by_value(app.gpa, host);
            } else {
                _ = try ap.net_allow_scopes.getPtr(scope).add(app.gpa, host);
            }
            app.settings_overlay.clamp_selection();
            return app.report(client, err);
        },
        else => |other| return other,
    };
    var note: [NOTICE_BYTES_MAX]u8 = undefined;
    app.set_notice(std.mem.print(
        &note,
        "net_allow: {s} {s} ({s})",
        .{
            if (added) "added" else "removed",
            host,
            popup.AccessPopup.scope_label(scope),
        },
    ) catch "net_allow updated");
}

pub fn setting_value(app: *const App, setting: Setting) []const u8 {
    return switch (setting) {
        .model => app.status.model(),
        .effort => app.status.value_name(EFFORT) orelse "adaptive",
        .mode => app.status.value_name(MODE) orelse "?",
    };
}

fn write_setting(
    app: *App,
    client: *Client,
    arena: Allocator,
    setting: Setting,
    value: []const u8,
) Error!void {
    const name = setting_names.get(setting);
    _ = try client.call(arena, .@"settings/write", .{
        .session = app.session(),
        .scope = .session,
        .key = name,
        .value = .{ .string = value },
    });
    app.apply_setting(.{
        .key = name,
        .value = .{ .string = value },
        .scope = .session,
    });
}

test "tui: workflow line formats from subagent info and drops empty parts" {
    var app = App.init(std.testing.allocator, .{ .root = "/tmp" }, "/tmp", "");
    defer app.deinit();

    app.update_subagent(.{
        .session = "yw_wf",
        .state = "running",
        .agent = "workflow",
        .role = "workflow",
        .workflow = .{
            .name = "deploy",
            .step = 4,
            .verb = "check",
            .state = "failed",
            .reason = "the check failed",
        },
    });
    try std.testing.expectEqualStrings(
        "Workflow deploy step 4 check · failed: the check failed",
        app.workflow_text(),
    );

    app.update_subagent(.{
        .session = "yw_wf",
        .state = "running",
        .agent = "workflow",
        .role = "workflow",
        .workflow = .{
            .name = "deploy",
            .step = 2,
            .verb = "code",
            .state = "running",
        },
    });
    try std.testing.expectEqualStrings(
        "Workflow deploy step 2 code · running",
        app.workflow_text(),
    );

    app.update_subagent(.{
        .session = "yw_wf",
        .state = "done",
    });
    try std.testing.expectEqualStrings("", app.workflow_text());
}

test "tui app: blocked_kind tracks permission, question, login, and clear transitions" {
    const testing = std.testing;
    var app = App.init(testing.allocator, .{ .root = "/proj", .cwd = "/proj" }, "/proj", "/home/u");
    defer app.deinit();
    @memcpy(app.session_bytes[0..2], "s1");
    app.session_len = 2;

    try testing.expectEqual(@as(?renderer.BlockedKind, null), app.blocked_kind());

    // Login pending -> .login.
    app.login_pending = true;
    try testing.expectEqual(@as(?renderer.BlockedKind, .login), app.blocked_kind());
    app.login_pending = false;
    try testing.expectEqual(@as(?renderer.BlockedKind, null), app.blocked_kind());

    // Approval request -> .permission.
    _ = try app.push_request(.{
        .session = "s1",
        .request = "r_perm",
        .kind = .command,
        .title = "Run build",
    });
    try testing.expectEqual(@as(?renderer.BlockedKind, .permission), app.blocked_kind());
    app.remove_request("r_perm");
    try testing.expectEqual(@as(?renderer.BlockedKind, null), app.blocked_kind());

    // Input request -> .question, and prefilled default_text places cursor at end.
    _ = try app.push_request(.{
        .session = "s1",
        .request = "r_q",
        .kind = .input,
        .title = "Branch name",
        .default = .{ .string = "feat/wave3" },
    });
    try testing.expectEqual(@as(?renderer.BlockedKind, .question), app.blocked_kind());
    try testing.expectEqualStrings("feat/wave3", app.request_editor.text());
    try testing.expectEqual(@as(u32, 10), app.request_editor.cursor);
    app.remove_request("r_q");
    try testing.expectEqual(@as(?renderer.BlockedKind, null), app.blocked_kind());
}

test "tui app: footer cost formatting matches session stats consistently" {
    const testing = std.testing;
    var app = App.init(testing.allocator, .{ .root = "/proj", .cwd = "/proj" }, "/proj", "/home/u");
    defer app.deinit();
    var buf: [usage_format.TEXT_MAX]u8 = undefined;

    try testing.expectEqualStrings("$0.00", app.format_cost(&buf));

    app.apply_session_stats(.{
        .input = 5000,
        .output = 500,
        .cache_read = 2000,
        .cache_write = 1000,
        .cost = 0.002,
        .cost_accounting = .{ .unknown = 0 },
        .turns = 1,
    });
    try testing.expectEqualStrings("<$0.01", app.format_cost(&buf));

    app.apply_session_stats(.{
        .input = 10000,
        .output = 1000,
        .tree_cost = .{ .main = 0.25, .subagents = 0.15, .total = 0.40, .unknown = 0 },
        .turns = 2,
    });
    try testing.expectEqualStrings("$0.40", app.format_cost(&buf));

    app.apply_session_stats(.{
        .input = 10000,
        .output = 1000,
        .tree_cost = .{ .main = 0.25, .subagents = 0.0, .total = 0.25, .unknown = 1 },
        .turns = 2,
    });
    try testing.expectEqualStrings("$0.25 (sub)", app.format_cost(&buf));
}

test "tui app: a link that ends in the usage read or the session load is no error" {
    const testing = std.testing;
    var client: Client = try .init(testing.allocator, testing.io, .{});
    defer client.deinit();
    var app = App.init(testing.allocator, .{ .root = "/proj", .cwd = "/proj" }, "/proj", "/home/u");
    defer app.deinit();
    app.session_bytes[0] = 's';
    app.session_len = 1;
    app.status.usage.enabled = true;
    app.status.usage.due = true;
    const clock: ProviderUsage.Clock = .{ .elapsed_ms = 1000, .unix_ms = 1000 };
    client.served.insert(client_file.provider_usage.METHOD);
    try testing.expectError(error.NotConnected, client.begin_provider_usage("s"));
    try testing.expect(!try app.update_usage(&client, clock));
    // The new link reads the usage at once.
    try testing.expectEqual(0, app.status.usage.wait_ms(clock));

    app.snapshot_due = true;
    app.link_try = 4;
    try app.relinked(&client);
    // The next read of the host sees the lost link; the session still waits for its snapshot.
    try testing.expect(app.loading_session());
    try testing.expectEqual(4, app.link_try);
    try testing.expectEqualStrings("", app.notice());
}
