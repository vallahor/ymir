//! The session sidebar: the search row (the Search field; the eye that lists only the open and
//! the busy sessions; open a folder; a new session), the Pinned sessions, a group per project
//! (its name and branch, its newest sessions, "Show N more", a fold), No Project section for
//! loose folders, each session row with its status icon, optional reason line, inline rename,
//! title cut with "…" and age/pin/Cmd+N slot, nested workers and /btw/Oracle rows, drag reorder,
//! deferred hover cards, and the settings gear at the bottom.

const std = @import("std");
const ymui = @import("ymui");
const view_key = @import("view_key.zig");
const app_file = @import("app.zig");
const ask_file = @import("ask.zig");
const markdown = @import("markdown.zig");
const workers = @import("worker_tabs.zig");
const worker_activity = @import("worker_activity.zig");
const sidebar_card = @import("sidebar_card.zig");
const sidebar_detail = @import("sidebar_detail.zig");
const sidebar_actions = @import("sidebar_actions.zig");
const sidebar_plan = @import("sidebar_plan.zig");
const plan_view = @import("plan_view.zig");
const ctx_menu_file = @import("ctx_menu.zig");
const state_file = @import("state.zig");
const toasts_file = @import("toasts.zig");

const Context = ymui.Context;
const ColorToken = ymui.command.ColorToken;
const Icon = ymui.command.Icon;
const Rect = ymui.metrics.Rect;
const SourceLocation = std.lang.SourceLocation;
const App = app_file.App;
const Error = app_file.Error;
const assert = std.debug.assert;

/// A project lists its newest sessions; the rest wait behind "Show N more".
pub const PROJECT_ROWS: u32 = 5;
/// The rows each "Show more" adds.
pub const PROJECT_MORE: u32 = 10;
pub const PROJECTS_MAX: u32 = 32;
/// A longer project name or branch shows its start.
pub const NAME_BYTES_MAX: u32 = 64;
/// The lines of the list: a row per session, a gap, a header and a "Show more" per project,
/// Pinned header, No Project divider/header, and child worker / btw / oracle rows.
pub const LINES_MAX: u32 = app_file.SESSIONS_MAX + 3 * PROJECTS_MAX +
    4 + 3 * workers.WORKERS_MAX;
/// The bytes of a cut title.
pub const TEXT_BYTES_MAX = app_file.TITLE_BYTES_MAX + "…".len;
/// The bytes of a test tag (`session_N`, `project_N`) or of a short number text.
pub const TAG_BYTES_MAX = 24;
/// The wire cursor has up to 20 time digits, a colon and a session id.
pub const CURSOR_BYTES_MAX = 21 + app_file.SESSION_ID_BYTES_MAX;
/// Pointer drag threshold in logical pixels (DRAG_PX, src/gui/app_sidebar.odin:669).
pub const DRAG_PX: f32 = 4;
/// Extra height added to a session row when it shows a waiting/failed reason line.
pub const REASON_H: f32 = 16;
/// Height of the divider above the No Project section.
pub const DIVIDER_H: f32 = 12;
/// Horizontal nesting indent per worker depth level in logical pixels.
pub const WORKER_INDENT: f32 = 14;
/// The deepest indent: a worker below the fourth level keeps the fourth level's indent, so its
/// label stays in the sidebar. The server starts no worker past the fourth level.
pub const WORKER_INDENT_DEPTH_MAX: u32 = 3;
/// Maximum collapsed session IDs tracked across listing refreshes.
const COLLAPSED_MAX: usize = 64;

/// The line height of the pixel metrics at the ui scale 1: the metrics give the scale by it.
const PIXEL_LINE: f32 = 20;

/// The sizes of the sidebar in the unit of the metrics.
const Sizes = struct {
    search: f32,
    icon_tile: f32,
    worker: f32,
    /// A project's header and the Pinned header.
    folder: f32,
    row: f32,
    reason: f32,
    divider: f32,
    more: f32,
    /// Above an open project's card, and between two folded projects.
    folder_gap: f32,
    folded_gap: f32,
    /// The room under a card's last row.
    card_pad: f32,
    foot: f32,
    /// A row's room before its icon, a card row's more, and the room after its age.
    row_left: f32,
    card_indent: f32,
    row_right: f32,
    /// The age's place at the right of a row.
    age: f32,
    /// Where "Show N more" starts: under the titles.
    more_left: f32,
    /// A worker row's room before its arrow, the arrow's slot, and the room from the arrow to
    /// the title (a 4 px gap and the title's 2 px padding: src/gui/app_sidebar.odin:855-868).
    worker_left: f32,
    worker_arrow: f32,
    worker_title_left: f32,
    worker_indent: f32,

    /// In logical pixels at the ui scale 1.
    const PIXELS: Sizes = .{
        .search = 32,
        .icon_tile = 16,
        .worker = 48,
        .folder = 32,
        .row = 30,
        .reason = REASON_H,
        .divider = DIVIDER_H,
        .more = 30,
        .folder_gap = 8,
        .folded_gap = 2,
        .card_pad = 4,
        .foot = 44,
        .row_left = 10,
        .card_indent = 8,
        .row_right = 8,
        .age = 24,
        .more_left = 30,
        .worker_left = 12,
        .worker_arrow = 14,
        .worker_title_left = 6,
        .worker_indent = WORKER_INDENT,
    };

    /// In cells: one line per row, a line between two open projects.
    const CELLS: Sizes = .{
        .search = 1,
        .icon_tile = 1,
        .worker = 2,
        .folder = 1,
        .row = 1,
        .reason = 1,
        .divider = 1,
        .more = 1,
        .folder_gap = 1,
        .folded_gap = 0,
        .card_pad = 0,
        .foot = 1,
        .row_left = 0,
        .card_indent = 1,
        .row_right = 0,
        .age = 3,
        .more_left = 2,
        .worker_left = 1,
        .worker_arrow = 1,
        .worker_title_left = 1,
        .worker_indent = 2,
    };

    fn of(frame_metrics: *const ymui.Metrics) Sizes {
        return switch (frame_metrics.unit) {
            .cell => CELLS,
            .pixel => scaled(frame_metrics.line / PIXEL_LINE),
        };
    }

    fn scaled(scale: f32) Sizes {
        assert(scale > 0);
        var sizes = PIXELS;
        inline for (@typeInfo(Sizes).@"struct".field_names) |name| {
            @field(sizes, name) = @field(PIXELS, name) * scale;
        }
        return sizes;
    }
};

/// A short text kept in place: a project's name or its branch.
pub const Name = struct {
    bytes: [NAME_BYTES_MAX]u8 = undefined,
    len: u8 = 0,

    /// Keeps the start of `text` that fits, at a codepoint's end.
    pub fn set(name: *Name, text: []const u8) void {
        const clipped = markdown.clip_utf8(text, NAME_BYTES_MAX);
        @memcpy(name.bytes[0..clipped.len], clipped);
        name.len = @intCast(clipped.len);
    }

    pub fn get(name: *const Name) []const u8 {
        return name.bytes[0..name.len];
    }
};

/// A project's folder, kept whole so it matches the app's root.
pub const Root = struct {
    bytes: [std.fs.max_path_bytes]u8 = undefined,
    len: u16 = 0,

    /// Keeps the start of `text` that fits, at a codepoint's end.
    pub fn set(root: *Root, text: []const u8) void {
        const clipped = markdown.clip_utf8(text, root.bytes.len);
        @memcpy(root.bytes[0..clipped.len], clipped);
        root.len = @intCast(clipped.len);
    }

    pub fn get(root: *const Root) []const u8 {
        return root.bytes[0..root.len];
    }
};

pub const Project = struct {
    name: Name = .{},
    branch: Name = .{},
    cwd: Root = .{},
    pinned: bool = false,
    /// True when the folder has no `.git` and belongs in the No Project section.
    loose: bool = false,
    /// Worktree indentation depth (0 = main project, 1 = worktree).
    depth: u8 = 0,
    /// Folded the other way than its default (a project with no session is folded).
    toggled: bool = false,
    /// The rows it lists after "Show more"; 0: `PROJECT_ROWS`, and no "Show less".
    shown: u32 = 0,
};

/// A session's status as its row shows it: the pyramid's color
/// (Row_Status, src/gui/app_sidebar.odin:127-190).
pub const RowStatus = enum(u8) { idle, unread, running, waiting, failed };

/// Icon and color token for a sidebar session row (status_icon, src/gui/app_sidebar.odin:136).
pub const StatusMark = struct {
    icon: Icon = .pyramid,
    color: ColorToken,
};

pub fn status_icon(status: RowStatus) StatusMark {
    return .{
        .icon = .pyramid,
        .color = status_color(status),
    };
}

/// Non-idle status label for tooltips and Oracle cards
/// (status_label, src/gui/app_sidebar.odin:150).
pub fn status_label(status: RowStatus) []const u8 {
    return switch (status) {
        .idle => "",
        .unread => "Unread",
        .running => "Running",
        .waiting => "Waiting",
        .failed => "Failed",
    };
}

pub const ProjectHead = struct {
    project: u8,
    folded: bool,
    /// Its sessions, for the count of a folded project.
    sessions: u32,
    /// The most urgent status of its sessions that do not show (a folded project's dot).
    status: RowStatus,
    depth: u8 = 0,
    pinned: bool = false,
};

pub const LooseHead = struct {
    folded: bool,
    sessions: u32,
    status: RowStatus,
};

pub const SessionLine = struct {
    /// The session's index in `App.sessions`.
    index: u32,
    /// A pinned or No Project row names its project.
    show_project: bool,
    /// 1-based Cmd+N jump number in drawn order.
    jump_n: u32 = 0,
    /// True when a waiting/failed reason second line is shown.
    has_reason: bool = false,
};

pub const More = struct {
    project: u8,
    loose: bool = false,
    /// The sessions left out.
    count: u32,
    next_page: bool,
};

pub const Child = struct {
    owner: u32,
    index: u32,
    depth: u8 = 0,
};

pub const SideChild = struct {
    owner: u32,
    oracle: bool,
};

pub const Gap = enum(u8) { folder, folded };

/// One line of the list.
pub const Line = union(enum) {
    pinned_head,
    project: ProjectHead,
    loose: LooseHead,
    session: SessionLine,
    child: Child,
    btw: SideChild,
    more: More,
    gap: Gap,
    divider,
};

pub const Item = struct {
    line: Line,
    /// In an open project's card.
    card: bool = false,
    /// The card's last line: the card's bottom room follows it.
    card_last: bool = false,
};

/// Ordered nested worker entry returned by `side_workers` and `nest_reviews`
/// (Side_Worker, src/gui/app_sidebar.odin:373).
pub const SideWorker = struct {
    index: u32,
    depth: u8 = 0,
};

/// Cached forest of nested worker rows (src/gui/app_sidebar.odin:410-505).
pub const WorkerForestCache = struct {
    rows: [workers.WORKERS_MAX]SideWorker = undefined,
    row_count: u32 = 0,
    inputs: [workers.WORKERS_MAX]u32 = undefined,
    input_count: u32 = 0,
    split: u32 = 0,
    view: ?u32 = null,
    valid: bool = false,

    pub fn invalidate(self: *WorkerForestCache) void {
        self.valid = false;
    }

    pub fn slice(self: *const WorkerForestCache) []const SideWorker {
        return self.rows[0..self.row_count];
    }
};

/// Deferred hover card state drawn after the main columns in `sidebar_post`
/// (src/gui/app_sidebar.odin:1242-1260).
pub const HoverCard = struct {
    active: bool = false,
    kind: sidebar_card.CardKind = .worker,
    row: Rect = .{},
    owner: u32 = 0,
    worker_index: u32 = 0,
};

/// Project header drag state (side_drag, src/gui/app_sidebar.odin:671-710).
pub const DragState = struct {
    project: ?u8 = null,
    drag_y: f32 = 0,
    dragging: bool = false,
    drop_target: ?u8 = null,
    drop_at_end: bool = false,
    dropped: bool = false,
};

/// Inline session rename state (rename_start, rename_end, side_rename_field).
pub const RenameState = struct {
    target: ?workers.RunId = null,
    buf: [app_file.TITLE_BYTES_MAX]u8 = undefined,
    len: u16 = 0,
    focus: bool = false,
    select_all: bool = false,

    pub fn active_for(self: *const RenameState, session_id: []const u8) bool {
        const t = self.target orelse return false;
        return std.mem.eql(u8, t.get(), session_id);
    }

    pub fn text(self: *const RenameState) []const u8 {
        return self.buf[0..self.len];
    }

    pub fn set_text(self: *RenameState, value: []const u8) void {
        const clipped = markdown.clip_utf8(value, self.buf.len);
        @memcpy(self.buf[0..clipped.len], clipped);
        self.len = @intCast(clipped.len);
    }
};

/// The sidebar's state: the projects, the filter, collapse/rename/drag/hover state,
/// the list's lines and its scroll.
pub const Side = struct {
    /// Project 0 is the app's project; its name is the app's when the fixture gives none.
    projects: [PROJECTS_MAX]Project = @splat(.{}),
    project_count: u8 = 1,
    /// Fold toggle for the separate No Project section.
    loose_folded: bool = false,
    loose_shown: u32 = 0,
    /// Only the open session and the running ones (the eye).
    active_only: bool = false,
    /// True while Cmd (macOS) / Ctrl is held to show ⌘1..⌘9 shortcuts.
    cmd_held: bool = false,
    /// The clock of the ages, in seconds since 1970; 0: no ages.
    now_s: i64 = 0,
    /// The first line in view, and the scroll state of the wheel.
    first: u32 = 0,
    wheel_remainder: f32 = 0,
    next_bytes: [CURSOR_BYTES_MAX]u8 = undefined,
    next_len: u16 = 0,
    /// The project group whose next page `next_bytes` asks for.
    next_group: u8 = 0,
    background: workers.Background = .{},
    folded_workers: [app_file.SESSIONS_MAX]bool = @splat(false),
    /// Stable session-ID worker collapse table (toggle_collapsed, src/gui/app_sidebar.odin:252).
    collapsed_ids: [COLLAPSED_MAX]workers.RunId = undefined,
    collapsed_count: u32 = 0,
    pending: ?workers.RunId = null,
    wheeled: bool = false,
    revealed: u32 = 0,
    forest_cache: WorkerForestCache = .{},
    hover_card: HoverCard = .{},
    /// The worker row that the pointer clicked: it shows no hover card over the opened tab
    /// until the pointer leaves it.
    card_closed: ymui.Id = .none,
    drag: DragState = .{},
    rename: RenameState = .{},
    target_menu: sidebar_actions.TargetMenu = .{},
    ctx_menu: ctx_menu_file.CtxMenu = .{},
    items: [LINES_MAX]Item = undefined,
    item_count: u32 = 0,

    pub fn next_cursor(side: *const Side) ?[]const u8 {
        if (side.next_len == 0) return null;
        return side.next_bytes[0..side.next_len];
    }

    pub fn set_next_cursor(side: *Side, next: ?[]const u8) void {
        const cursor = next orelse "";
        assert(cursor.len <= CURSOR_BYTES_MAX);
        @memcpy(side.next_bytes[0..cursor.len], cursor);
        side.next_len = @intCast(cursor.len);
    }

    pub fn lines(side: *const Side) []const Item {
        return side.items[0..side.item_count];
    }

    pub fn is_collapsed_id(side: *const Side, id: []const u8) bool {
        for (side.collapsed_ids[0..side.collapsed_count]) |*entry| {
            if (std.mem.eql(u8, entry.get(), id)) return true;
        }
        return false;
    }

    fn add(side: *Side, item: Item) void {
        assert(side.item_count < LINES_MAX);
        side.items[side.item_count] = item;
        side.item_count += 1;
    }
};

/// What a fixture gives that the host does not serve yet.
pub const Fixture = struct {
    /// The clock of the ages, an RFC 3339 time in UTC.
    now: []const u8 = "",
    /// The projects; the first one is the app's.
    projects: []const ProjectFixture = &.{},
    /// The project, the pin and the unread mark of a session, by its id.
    rows: []const RowFixture = &.{},
};

pub const ProjectFixture = struct {
    name: []const u8 = "",
    branch: []const u8 = "",
    cwd: []const u8 = "",
    loose: bool = false,
    pinned: bool = false,
};

pub const RowFixture = struct {
    id: []const u8,
    project: u8 = 0,
    pinned: bool = false,
    unread: bool = false,
    failed: bool = false,
    fail_msg: []const u8 = "",
    waiting_prompt: []const u8 = "",
    waiting_is_ask: bool = false,
    has_btw: bool = false,
    has_oracle: bool = false,
};

pub const FixtureError = std.mem.Allocator.Error ||
    error{ TooManyProjects, TooManyRows, UnknownSession, UnknownProject, BadTime };

/// Takes a fixture's projects and rows; the sessions are in the app already.
pub fn load_fixture(app: *App, fixture: Fixture) FixtureError!void {
    if (fixture.rows.len > app_file.SESSIONS_MAX) return error.TooManyRows;
    if (fixture.projects.len > PROJECTS_MAX) return error.TooManyProjects;
    const side = &app.side;
    if (fixture.now.len > 0) side.now_s = epoch_seconds(fixture.now) orelse return error.BadTime;
    side.project_count = @intCast(@max(1, fixture.projects.len));
    for (fixture.projects, side.projects[0..fixture.projects.len]) |given, *project| {
        project.name.set(given.name);
        project.branch.set(given.branch);
        if (given.cwd.len > 0) project.cwd.set(given.cwd) else project.cwd.set(given.name);
        project.loose = given.loose;
        project.pinned = given.pinned;
    }
    for (fixture.rows) |row| {
        const index = app.find_session(row.id) orelse return error.UnknownSession;
        if (row.project >= side.project_count) return error.UnknownProject;
        const entry = &app.sessions.items[index];
        entry.project = row.project;
        if (row.pinned) try state_file.add_pin(app.gpa, &app.ui_state.pinned_sessions, row.id);
        entry.unread = row.unread;
        entry.failed = row.failed;
        entry.set_fail_msg(row.fail_msg);
        entry.set_waiting_prompt(row.waiting_prompt, row.waiting_is_ask);
        entry.has_btw = row.has_btw;
        entry.has_oracle = row.has_oracle;
    }
}

/// A project's name: project 0 without a name of its own has the app's.
fn project_name(app: *const App, project: u8) []const u8 {
    const name = app.side.projects[project].name.get();
    if (project == 0 and name.len == 0) return app.project_name();
    return name;
}

/// The end of a project's folder that tells it from the other projects of its name
/// ("projects/ymir" and "work/ymir"); "" when no other project has its name. The reference
/// shows the folder's base name only (src/gui/app_sidebar.odin:985), so two folders of one
/// name looked the same.
pub fn project_place(app: *const App, project: u8) []const u8 {
    const own = app.side.projects[project].cwd.get();
    const name = project_name(app, project);
    var parts: u32 = 0;
    for (0..app.side.project_count) |other_index| {
        const other: u8 = @intCast(other_index);
        if (other == project) continue;
        if (!std.mem.eql(u8, project_name(app, other), name)) continue;
        parts = @max(parts, parts_to_differ(own, app.side.projects[other].cwd.get()));
    }
    if (parts == 0) return "";
    return path_tail(own, parts);
}

/// The count of last path parts that tells `own` from `other`: the parts they share, and one.
fn parts_to_differ(own: []const u8, other: []const u8) u32 {
    var parts: u32 = 1;
    var own_end = own.len;
    var other_end = other.len;
    while (own_end > 0 and other_end > 0) : (parts += 1) {
        const own_start = if (std.mem.findScalarLast(u8, own[0..own_end], '/')) |at| at + 1 else 0;
        const other_start =
            if (std.mem.findScalarLast(u8, other[0..other_end], '/')) |at| at + 1 else 0;
        if (!std.mem.eql(u8, own[own_start..own_end], other[other_start..other_end])) break;
        own_end = own_start -| 1;
        other_end = other_start -| 1;
    }
    return parts;
}

/// The last `parts` parts of `path`; the whole path when it has no more.
fn path_tail(path: []const u8, parts: u32) []const u8 {
    std.debug.assert(parts > 0);
    var start = path.len;
    for (0..parts) |_| {
        const at = std.mem.findScalarLast(u8, path[0..start -| 1], '/') orelse return path;
        start = at + 1;
        if (start <= 1) return path;
    }
    return path[start..];
}

/// The group of the app's open folder: the project with the app's root as its folder; 0 when
/// none has it.
pub fn current_project(app: *const App) u8 {
    const root = app.project_root();
    for (0..app.side.project_count) |pi| {
        const p: u8 = @intCast(pi);
        if (std.mem.eql(u8, app.side.projects[p].cwd.get(), root)) return p;
    }
    return 0;
}

/// New session in project `group` (its header's New session and its menu's): that folder
/// becomes the app's folder, so the session starts there (src/gui/app_ctxmenu.odin:278).
pub fn new_session_in(app: *App, group: u8) std.mem.Allocator.Error!void {
    try use_project_folder(app, group);
    app.intent = .create;
    app.focus = .composer;
}

/// Makes the folder of project `group` the app's folder: a new session and the composer's
/// files then use it.
pub fn use_project_folder(app: *App, group: u8) std.mem.Allocator.Error!void {
    if (group >= app.side.project_count or group == current_project(app)) return;
    const root = app.side.projects[group].cwd.get();
    if (root.len == 0) return;
    const draft_key = try app.gpa.print("new:{s}", .{root});
    app.gpa.free(app.new_draft_key);
    app.new_draft_key = draft_key;
    app.set_project_root(root);
    app.set_project(std.fs.path.basename(root));
}

/// The group of folder `root`, added after the others when none has it. Group 0 is the app's
/// first folder: it takes that folder's root and name before another group joins, and it is
/// the new folder's group while it has neither a root nor a session
/// (src/state/state.odin:950-954: an opened folder joins the sidebar; a listed one stays).
pub fn add_project_group(app: *App, root: []const u8) error{TooManyProjects}!u8 {
    const side = &app.side;
    const first = &side.projects[0];
    if (first.cwd.len == 0) {
        if (app.project_root().len > 0) {
            first.cwd.set(app.project_root());
            if (first.name.len == 0) first.name.set(app.project_name());
        } else if (project_session_count(app, 0) == 0) {
            first.cwd.set(root);
            first.name.set(std.fs.path.basename(root));
            return 0;
        }
    }
    for (0..side.project_count) |pi| {
        const p: u8 = @intCast(pi);
        if (std.mem.eql(u8, side.projects[p].cwd.get(), root)) return p;
    }
    if (side.project_count == PROJECTS_MAX) return error.TooManyProjects;
    const added = side.project_count;
    side.projects[added] = .{};
    side.projects[added].cwd.set(root);
    side.projects[added].name.set(std.fs.path.basename(root));
    side.project_count += 1;
    return added;
}

/// Stable project key for persistent fold/order state.
fn project_key(app: *const App, project: u8) []const u8 {
    const cwd = app.side.projects[project].cwd.get();
    if (cwd.len > 0) return cwd;
    return project_name(app, project);
}

/// Combine live session status with unread and failure state
/// (row_status, src/gui/app_sidebar.odin:127-133).
pub fn row_status(app: *const App, index: u32) RowStatus {
    const entry = app.sessions.items[index];
    if (entry.failed) return .failed;
    if (entry.waiting_len > 0) return .waiting;
    return switch (entry.status) {
        .running => .running,
        .interrupted => .waiting,
        .idle => if (entry.unread and !app.is_current(index)) .unread else .idle,
    };
}

/// Format why a waiting or failed session needs attention
/// (row_reason, src/gui/app_sidebar.odin:163-177).
pub fn row_reason(
    app: *const App,
    index: u32,
    status: RowStatus,
    buffer: *[TEXT_BYTES_MAX]u8,
) []const u8 {
    if (status != .waiting and status != .failed) return "";
    const entry = &app.sessions.items[index];
    if (status == .waiting) {
        const prompt = std.mem.trim(u8, entry.waiting_prompt(), " \t\r\n");
        if (prompt.len == 0) return "";
        const prefix = if (entry.waiting_is_ask) "Asked: " else "Awaiting: ";
        return std.mem.print(buffer, "{s}{s}", .{ prefix, prompt }) catch "";
    }
    const msg = std.mem.trim(u8, entry.fail_msg(), " \t\r\n");
    if (msg.len == 0) return "";
    return std.mem.print(buffer, "Failed: {s}", .{msg}) catch "";
}

fn status_color(status: RowStatus) ColorToken {
    return switch (status) {
        .idle => .faint,
        .unread => .success,
        .running => .accent,
        .waiting => .warning,
        .failed => .danger,
    };
}

/// How urgent a folded project's dot is: waiting > failed > running > unread > idle
/// (urgency, src/gui/app_sidebar.odin:179-189).
pub fn urgency(status: RowStatus) u8 {
    return switch (status) {
        .idle => 0,
        .unread => 1,
        .running => 2,
        .failed => 3,
        .waiting => 4,
    };
}

/// The session is in the Pinned section: `ui_state.pinned_sessions` is the one list of pins,
/// and the GUI state saves it (src/gui/app_sidebar.odin:786).
pub fn session_pinned(app: *const App, index: u32) bool {
    return state_file.is_pinned(app.ui_state.pinned_sessions.items, app.session_id(index));
}

/// The menu's Pin and the row's pin button: both toggle the one list
/// (src/gui/app_state.odin:320).
fn toggle_pin_session(app: *App, index: u32) std.mem.Allocator.Error!void {
    _ = try state_file.toggle_pin(app.gpa, &app.ui_state.pinned_sessions, app.session_id(index));
}

/// Folded project hidden-session urgency (hidden_status, src/gui/app_sidebar.odin:516-521).
pub fn hidden_status(app: *const App, index: u32, current: ?u32, best: RowStatus) RowStatus {
    if (current == index or session_pinned(app, index)) return best;
    const each = row_status(app, index);
    return if (urgency(each) > urgency(best)) each else best;
}

/// Wall seconds for row times: a fixture's pinned time, else the frame's wall clock; 0: unknown.
fn now_seconds(app: *const App) i64 {
    if (app.side.now_s > 0) return app.side.now_s;
    return @divFloor(app.wall_ms, 1000);
}

/// Elapsed run time in minutes and hours: "<1m", "3m", "1h 5m"
/// (elapsed_short, src/gui/app_sidebar.odin:202-209).
pub fn elapsed_short(seconds: i64, buffer: *[TAG_BYTES_MAX]u8) []const u8 {
    if (seconds < 60) return "<1m";
    if (seconds < 3600) {
        return std.mem.print(buffer, "{d}m", .{@divFloor(seconds, 60)}) catch unreachable;
    }
    const hours = @divFloor(seconds, 3600);
    const mins = @mod(@divFloor(seconds, 60), 60);
    return std.mem.print(buffer, "{d}h {d}m", .{ hours, mins }) catch unreachable;
}

/// Choose the worker's registered name or agent fallback
/// (worker_who, src/gui/app_sidebar.odin:212-214).
pub fn worker_who(name: []const u8, agent: []const u8) []const u8 {
    return if (name.len > 0) name else agent;
}

/// Combine worker identity and display title: "name: title" or "name"
/// (fmt_worker, src/gui/app_sidebar.odin:217-219).
pub fn fmt_worker(
    name: []const u8,
    agent: []const u8,
    display_title: []const u8,
    buffer: *[TEXT_BYTES_MAX]u8,
) []const u8 {
    const who = worker_who(name, agent);
    if (display_title.len == 0) return who;
    if (who.len == 0) return display_title;
    return std.mem.print(buffer, "{s}: {s}", .{ who, display_title }) catch who;
}

/// Extract readable prose from a prompt title, stripping NBSP chip padding
/// (title_prose, src/gui/app_sidebar.odin:223-236).
pub fn title_prose(text: []const u8, buffer: *[TEXT_BYTES_MAX]u8) []const u8 {
    var out_len: usize = 0;
    var i: usize = 0;
    while (i < text.len and out_len < buffer.len) {
        // UTF-8 U+00A0 (NBSP) is 0xC2 0xA0 -> collapse to ASCII space.
        if (i + 1 < text.len and text[i] == 0xC2 and text[i + 1] == 0xA0) {
            if (out_len > 0 and buffer[out_len - 1] != ' ') {
                buffer[out_len] = ' ';
                out_len += 1;
            }
            i += 2;
            continue;
        }
        buffer[out_len] = text[i];
        out_len += 1;
        i += 1;
    }
    return std.mem.trim(u8, buffer[0..out_len], " \t\r\n");
}

/// Derive a new session title from its first non-empty prompt line, else "New session"
/// (new_title, src/gui/app_sidebar.odin:239-249).
pub fn new_title(first_user_text: []const u8, buffer: *[TEXT_BYTES_MAX]u8) []const u8 {
    const prose = title_prose(first_user_text, buffer);
    const nl = std.mem.indexOfScalar(u8, prose, '\n') orelse prose.len;
    const line = std.mem.trim(u8, prose[0..nl], " \t\r");
    if (line.len > 0) return line;
    return "New session";
}

/// Toggle a session's worker fold by stable session ID
/// (toggle_collapsed, src/gui/app_sidebar.odin:252-259).
pub fn toggle_collapsed(app: *App, session_id: []const u8) void {
    const side = &app.side;
    for (0..side.collapsed_count) |i| {
        if (std.mem.eql(u8, side.collapsed_ids[i].get(), session_id)) {
            side.collapsed_count -= 1;
            side.collapsed_ids[i] = side.collapsed_ids[side.collapsed_count];
            if (app.find_session(session_id)) |idx| side.folded_workers[idx] = false;
            return;
        }
    }
    if (side.collapsed_count < COLLAPSED_MAX) {
        if (workers.RunId.from(session_id)) |rid| {
            side.collapsed_ids[side.collapsed_count] = rid;
            side.collapsed_count += 1;
        } else |_| {}
    }
    if (app.find_session(session_id)) |idx| side.folded_workers[idx] = true;
}

fn is_workers_collapsed(app: *const App, owner: u32) bool {
    return app.side.folded_workers[owner] or app.side.is_collapsed_id(app.session_id(owner));
}

/// Save a project fold choice into persistent state and request a redraw
/// (set_folded, src/gui/app_sidebar.odin:262-266).
pub fn set_folded(app: *App, ctx: ?*Context, key: []const u8, folded: bool) void {
    if (std.mem.eql(u8, key, state_file.NO_PROJECT)) {
        app.side.loose_folded = folded;
    } else {
        for (0..app.side.project_count) |pi| {
            const p: u8 = @intCast(pi);
            if (std.mem.eql(u8, project_key(app, p), key)) {
                // Keep project.toggled aligned with desired folded state.
                const has_sessions = project_session_count(app, p) > 0;
                const default_folded = !has_sessions and p != 0;
                app.side.projects[p].toggled = folded != default_folded;
                break;
            }
        }
    }
    state_file.set_folded(app.gpa, &app.ui_state, key, folded) catch |err| {
        std.log.warn("sidebar fold state update failed: {t}", .{err});
    };
    if (ctx) |c| c.refresh(@src());
}

fn project_session_count(app: *const App, project: u8) u32 {
    var count: u32 = 0;
    for (app.sessions.items) |entry| {
        if (entry.project == project) count += 1;
    }
    return count;
}

/// Reset visit time so a session becomes unread until opened again
/// (mark_unread, src/gui/app_sidebar.odin:275-280).
pub fn mark_unread(app: *App, index: u32) void {
    if (index >= app.session_count()) return;
    const entry = &app.sessions.items[index];
    entry.unread = true;
    const id = app.session_id(index);
    const visit_s = if (entry.active_s > 0) entry.active_s - 1 else 0;
    state_file.mark_visited(app.gpa, &app.ui_state, id, visit_s) catch |err| {
        std.log.warn("sidebar mark_unread state update failed: {t}", .{err});
    };
}

/// Start focused inline rename from a session row's title
/// (rename_start, src/gui/app_sidebar.odin:283-291).
pub fn rename_start(app: *App, ctx: ?*Context, index: u32) void {
    if (index >= app.session_count()) return;
    const id = app.session_id(index);
    const rid = workers.RunId.from(id) catch return;
    app.side.rename.target = rid;
    var title_buf: [TEXT_BYTES_MAX]u8 = undefined;
    const current_title = row_title(app, index, &title_buf);
    app.side.rename.set_text(current_title);
    app.side.rename.focus = true;
    app.side.rename.select_all = true;
    if (ctx) |c| c.refresh(@src());
}

/// Leave inline rename and clear its buffer (rename_end, src/gui/app_sidebar.odin:293-297).
pub fn rename_end(app: *App, ctx: ?*Context) void {
    app.side.rename.target = null;
    app.side.rename.len = 0;
    app.side.rename.focus = false;
    app.side.rename.select_all = false;
    if (ctx) |c| c.refresh(@src());
}

/// Save a nonempty session name into local state and request a host update
/// (session_rename, src/gui/app_sidebar.odin:301-326).
pub fn session_rename(app: *App, ctx: ?*Context, session_id: []const u8, typed: []const u8) bool {
    const trimmed = std.mem.trim(u8, typed, " \t\r\n");
    if (trimmed.len == 0) return false;
    state_file.set_status_override(
        app.gpa,
        &app.ui_state.session_names,
        session_id,
        trimmed,
    ) catch |err| {
        std.log.warn("sidebar rename state update failed: {t}", .{err});
    };
    app.request_rename(session_id, trimmed);
    if (ctx) |c| c.refresh(@src());
    return true;
}

/// Resolve the sidebar title and fallbacks (row_title, src/gui/app_sidebar.odin:329-337).
pub fn row_title(app: *const App, index: u32, buffer: *[TEXT_BYTES_MAX]u8) []const u8 {
    const id = app.session_id(index);
    if (app.ui_state.session_names.get(id)) |override| {
        // Older builds offered the raw id in the rename field; a name kept from it is no name.
        if (override.len > 0 and !std.mem.eql(u8, override, id)) return override;
    }
    if (app.workers.find(id)) |worker| {
        return app.worker_label(@backingInt(worker));
    }
    const title = app.session_title(index);
    if (title.len > 0) return title;
    if (app.is_current(index)) {
        const prompt = app.first_user_prompt();
        if (prompt.len > 0) return new_title(prompt, buffer);
    }
    return "New session";
}

/// Derive provider subagent depth from its session path ("/session/" count)
/// (worker_depth, src/gui/app_sidebar.odin:510-512).
pub fn worker_depth(kind: worker_activity.WorkerKind, id: []const u8) u8 {
    if (kind != .subagent) return 0;
    var count: u8 = 0;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, id, pos, "/session/")) |found| {
        count +|= 1;
        pos = found + "/session/".len;
    }
    return count;
}

/// Input record for `nest_reviews` so nesting is testable independently of App state.
pub const NestInput = struct {
    id: []const u8,
    of: []const u8 = "",
    spawn_parent: []const u8 = "",
    running: bool = false,
    cleaning: bool = false,
    kind: worker_activity.WorkerKind = .ymir,
};

/// Build and cache a cycle-safe display forest from explicit review targets (`of`) or
/// spawning parent IDs (`spawn_parent`), keeping sibling creation order and preserving
/// the explicit review hide-with-target policy
/// (nest_reviews, src/gui/app_sidebar.odin:410-505).
pub fn nest_reviews(
    cache: *WorkerForestCache,
    all: []const NestInput,
    tops: []const u32,
    subs: []const u32,
    viewing_index: ?u32,
) []const SideWorker {
    const total_inputs = tops.len + subs.len;
    var same = cache.valid and cache.view == viewing_index and
        cache.split == tops.len and cache.input_count == total_inputs;
    if (same) {
        for (tops, 0..) |v, i| {
            if (cache.inputs[i] != v) {
                same = false;
                break;
            }
        }
    }
    if (same) {
        for (subs, 0..) |v, i| {
            if (cache.inputs[tops.len + i] != v) {
                same = false;
                break;
            }
        }
    }
    if (same) return cache.slice();

    const n = @min(all.len, workers.WORKERS_MAX);
    var parent: [workers.WORKERS_MAX]?u32 = @splat(null);
    var visible: [workers.WORKERS_MAX]bool = @splat(false);

    // Helper lookups bounded by WORKERS_MAX (64): linear scan avoids heap allocation.
    const find_in_all = struct {
        fn find(items: []const NestInput, id: []const u8) ?u32 {
            if (id.len == 0) return null;
            for (items, 0..) |it, idx| {
                if (std.mem.eql(u8, it.id, id)) return @intCast(idx);
            }
            return null;
        }
    }.find;
    const find_in_tops = struct {
        fn find(items: []const NestInput, top_ids: []const u32, id: []const u8) ?u32 {
            if (id.len == 0) return null;
            for (top_ids) |ti| {
                if (ti < items.len and std.mem.eql(u8, items[ti].id, id)) return ti;
            }
            return null;
        }
    }.find;

    for (tops) |i| {
        if (i >= n) continue;
        const w = all[i];
        // Hide finished explicit review when its target exists in the roster but is not listed.
        if (w.of.len > 0 and find_in_tops(all[0..n], tops, w.of) == null and
            find_in_all(all[0..n], w.of) != null and !w.running and !w.cleaning and
            viewing_index != i)
        {
            continue;
        }
        visible[i] = true;
    }

    for (tops) |i| {
        if (i >= n or !visible[i]) continue;
        const w = all[i];
        var chosen: ?u32 = null;
        if (find_in_tops(all[0..n], tops, w.of)) |k| {
            if (k != i and visible[k]) chosen = k;
        }
        if (chosen == null) {
            if (find_in_tops(all[0..n], tops, w.spawn_parent)) |k| {
                if (k != i and visible[k]) chosen = k;
            }
        }
        parent[i] = chosen;
    }

    // Functional graph cycle flattening: every cycle member becomes a root (parent = null).
    var visit_state: [workers.WORKERS_MAX]u8 = @splat(0);
    var path: [workers.WORKERS_MAX]u32 = undefined;
    for (tops) |i| {
        if (i >= n or visit_state[i] != 0) continue;
        var path_len: usize = 0;
        var k: ?u32 = i;
        while (k) |cur| {
            if (visit_state[cur] != 0) break;
            visit_state[cur] = 1;
            path[path_len] = cur;
            path_len += 1;
            k = parent[cur];
        }
        if (k) |cycle_start| {
            if (visit_state[cycle_start] == 1) {
                var c = cycle_start;
                for (0..workers.WORKERS_MAX) |_| {
                    const next_p = parent[c];
                    parent[c] = null;
                    c = next_p orelse break;
                    if (c == cycle_start) break;
                }
            }
        }
        for (path[0..path_len]) |v| visit_state[v] = 2;
    }

    // Link children in source (creation) order.
    var head: [workers.WORKERS_MAX]?u32 = @splat(null);
    var tail: [workers.WORKERS_MAX]?u32 = @splat(null);
    var next_sib: [workers.WORKERS_MAX]?u32 = @splat(null);
    for (0..n) |idx| {
        const i: u32 = @intCast(idx);
        if (!visible[i]) continue;
        const p = parent[i] orelse continue;
        if (tail[p]) |t| {
            next_sib[t] = i;
        } else {
            head[p] = i;
        }
        tail[p] = i;
    }

    // Iterative DFS emitting roots and nested descendants.
    var out_count: u32 = 0;
    var stack: [workers.WORKERS_MAX]SideWorker = undefined;
    for (tops) |root| {
        if (root >= n or !visible[root] or parent[root] != null) continue;
        var sp: usize = 0;
        stack[sp] = .{ .index = root, .depth = 0 };
        sp += 1;
        while (sp > 0) {
            sp -= 1;
            const r = stack[sp];
            if (out_count < workers.WORKERS_MAX) {
                cache.rows[out_count] = r;
                out_count += 1;
            }
            if (r.index != root) {
                if (next_sib[r.index]) |sib| {
                    if (sp < stack.len) {
                        stack[sp] = .{ .index = sib, .depth = r.depth };
                        sp += 1;
                    }
                }
            }
            if (head[r.index]) |child| {
                if (sp < stack.len) {
                    stack[sp] = .{ .index = child, .depth = r.depth +| 1 };
                    sp += 1;
                }
            }
        }
    }
    for (subs) |sub_idx| {
        if (out_count < workers.WORKERS_MAX) {
            cache.rows[out_count] = .{ .index = sub_idx, .depth = 0 };
            out_count += 1;
        }
    }

    cache.row_count = out_count;
    const saved_inputs = @min(total_inputs, workers.WORKERS_MAX);
    var pos: usize = 0;
    for (tops) |v| {
        if (pos >= saved_inputs) break;
        cache.inputs[pos] = v;
        pos += 1;
    }
    for (subs) |v| {
        if (pos >= saved_inputs) break;
        cache.inputs[pos] = v;
        pos += 1;
    }
    cache.input_count = @intCast(pos);
    cache.split = @intCast(@min(tops.len, saved_inputs));
    cache.view = viewing_index;
    cache.valid = true;
    return cache.slice();
}

/// Choose and order workers below an open session (side_workers, src/gui/app_sidebar.odin:380-406).
fn side_workers(app: *App, owner: u32) []const SideWorker {
    const range = app.worker_rows(owner);
    if (range.count == 0) return &.{};
    const is_cur = app.is_current(owner);
    var all: [workers.WORKERS_MAX]NestInput = undefined;
    var tops: [workers.WORKERS_MAX]u32 = undefined;
    var top_count: usize = 0;
    var subs: [workers.WORKERS_MAX]u32 = undefined;
    var sub_count: usize = 0;

    if (is_cur) {
        const n = @min(app.worker_count(), workers.WORKERS_MAX);
        for (0..n) |i| {
            const idx: u32 = @intCast(i);
            all[i] = .{
                .id = app.workers.session_id(idx),
                .of = app.workers.meta[idx].of.get(),
                .spawn_parent = app.workers.meta[idx].parent_id.get(),
                .running = app.workers.states[idx] == .running,
                .cleaning = app.workers.meta[idx].cleanup != .none,
                .kind = app.workers.meta[idx].kind,
            };
        }
        // Preserve roster order for legacy tests while supporting nesting edges.
        for (0..n) |i| {
            const idx: u32 = @intCast(i);
            if (!app.worker_listed(owner, idx)) continue;
            const run = app.workers.session_id(idx);
            if (app.find_session(run)) |session| {
                if (session == owner or session_pinned(app, session)) continue;
            }
            if (all[i].kind == .subagent) {
                subs[sub_count] = idx;
                sub_count += 1;
            } else {
                tops[top_count] = idx;
                top_count += 1;
            }
        }
        // Sort subagents by session id.
        if (sub_count > 1) {
            for (1..sub_count) |x| {
                const k = subs[x];
                var y = x;
                while (y > 0 and std.mem.order(u8, all[subs[y - 1]].id, all[k].id) == .gt) {
                    subs[y] = subs[y - 1];
                    y -= 1;
                }
                subs[y] = k;
            }
        }
        const viewing: ?u32 = if (app.active_worker_tab()) |tab| app.workers.index_at(tab) else null;
        return nest_reviews(&app.side.forest_cache, all[0..n], tops[0..top_count], subs[0..sub_count], viewing);
    }

    // Background session workers.
    const count = @min(range.count, workers.WORKERS_MAX);
    var bg_cache: WorkerForestCache = .{};
    for (0..count) |offset| {
        const bg_idx = range.start + @as(u32, @intCast(offset));
        all[offset] = .{
            .id = app.side.background.ids[bg_idx].get(),
            .of = app.side.background.meta[bg_idx].of.get(),
            .spawn_parent = app.side.background.meta[bg_idx].parent_id.get(),
            .running = app.side.background.states[bg_idx] == .running,
        };
        if (app.worker_listed(owner, bg_idx)) {
            tops[top_count] = @intCast(offset);
            top_count += 1;
        }
    }
    const nested = nest_reviews(&bg_cache, all[0..count], tops[0..top_count], &.{}, null);
    // Remap relative offsets back to background indices in app.side.forest_cache.
    app.side.forest_cache.valid = false;
    app.side.forest_cache.row_count = @intCast(nested.len);
    for (nested, 0..) |entry, k| {
        app.side.forest_cache.rows[k] = .{
            .index = range.start + entry.index,
            .depth = entry.depth,
        };
    }
    return app.side.forest_cache.slice();
}

/// A session the filter keeps: the open one and the running ones.
fn kept(app: *const App, index: u32, current: ?u32) bool {
    if (current == index) return true;
    return app.sessions.items[index].status == .running;
}

/// A worker in the open session's roster belongs under its owner, not in the flat page too.
fn in_live_roster(app: *const App, index: u32, owner: ?u32) bool {
    const root = owner orelse return false;
    return index != root and app.workers.find(app.session_id(index)) != null;
}

/// Add a numbered session row and its Oracle, /btw and worker children
/// (add_session, src/gui/app_sidebar.odin:350-367).
fn add_session(app: *App, index: u32, show_project: bool, card: bool, jump_n: *u32) void {
    const entry = &app.sessions.items[index];
    jump_n.* += 1;
    if (entry.has_oracle) {
        app.side.add(.{
            .line = .{ .btw = .{ .owner = index, .oracle = true } },
            .card = card,
        });
    }
    const st = row_status(app, index);
    var reason_buf: [TEXT_BYTES_MAX]u8 = undefined;
    const has_reason = row_reason(app, index, st, &reason_buf).len > 0;
    app.side.add(.{
        .line = .{ .session = .{
            .index = index,
            .show_project = show_project,
            .jump_n = jump_n.*,
            .has_reason = has_reason,
        } },
        .card = card,
    });
    if (entry.has_btw) {
        app.side.add(.{
            .line = .{ .btw = .{ .owner = index, .oracle = false } },
            .card = card,
        });
    }
    add_children(app, index, card);
}

/// The lines of the list into `app.side`: Pinned, then each project with its header, its rows
/// and "Show N more", then No Project for loose folders
/// (side_lines, src/gui/app_sidebar.odin:524-563).
pub fn plan(app: *App) void {
    plan_inner(app) catch |err| {
        std.log.warn("sidebar plan failed: {t}", .{err});
    };
}

fn plan_inner(app: *App) std.mem.Allocator.Error!void {
    const side = &app.side;
    side.item_count = 0;
    const current: ?u32 = if (app.current()) |id| app.find_session(id) else null;
    const current_id: []const u8 = if (current) |idx| app.session_id(idx) else "";
    const count = app.session_count();

    var arena_state: std.heap.ArenaAllocator = .init(app.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Build `sidebar_plan.Project` inputs and a temporary overlay `state_file.State` that merges
    // persistent `app.ui_state` with live fixture pins so both fixture rows and persisted UI state
    // flow through `sidebar_plan.plan`.
    var plan_projects: [PROJECTS_MAX]sidebar_plan.Project = undefined;
    var project_indices: [PROJECTS_MAX]std.ArrayList(u32) = @splat(.empty);
    var loose_flags: [PROJECTS_MAX]bool = @splat(false);
    var toggled_buf: [PROJECTS_MAX + 1][]const u8 = undefined;
    var toggled_n: usize = 0;
    var shown_buf: [PROJECTS_MAX + 1]sidebar_plan.Shown = undefined;
    var shown_n: usize = 0;
    var keep_buf: [app_file.SESSIONS_MAX][]const u8 = undefined;
    var keep_n: usize = 0;

    for (0..count) |index_usize| {
        const index: u32 = @intCast(index_usize);
        if (in_live_roster(app, index, current)) continue;
        const p = app.sessions.items[index].project;
        if (p < side.project_count) {
            try project_indices[p].append(arena, index);
        }
        if (kept(app, index, current) and keep_n < keep_buf.len) {
            keep_buf[keep_n] = app.session_id(index);
            keep_n += 1;
        }
    }

    var key_bufs: [PROJECTS_MAX][NAME_BYTES_MAX + 12]u8 = undefined;
    var proj_keys: [PROJECTS_MAX][]const u8 = undefined;
    for (0..side.project_count) |pi| {
        const p: u8 = @intCast(pi);
        const st = &side.projects[p];
        const raw_key = project_key(app, p);
        proj_keys[p] = if (raw_key.len > 0)
            raw_key
        else
            std.mem.print(&key_bufs[p], ":project:{d}", .{p}) catch ":project";
        loose_flags[p] = st.loose;
        if (st.toggled) {
            toggled_buf[toggled_n] = proj_keys[p];
            toggled_n += 1;
        }
        if (st.shown > 0) {
            shown_buf[shown_n] = .{ .key = proj_keys[p], .rows = st.shown };
            shown_n += 1;
        }
        const idxs = project_indices[p].items;
        const refs = try arena.alloc(sidebar_plan.SessionRef, idxs.len);
        for (idxs, 0..) |s_idx, ri| {
            refs[ri] = .{
                .path = app.session_id(s_idx),
                .created = app.sessions.items[s_idx].active_s * 1000,
            };
        }
        plan_projects[p] = .{
            .cwd = proj_keys[p],
            .dir = proj_keys[p],
            .sessions = refs,
        };
    }
    if (!side.loose_folded) {
        toggled_buf[toggled_n] = sidebar_plan.NO_PROJECT;
        toggled_n += 1;
    }
    if (side.loose_shown > 0) {
        shown_buf[shown_n] = .{ .key = sidebar_plan.NO_PROJECT, .rows = side.loose_shown };
        shown_n += 1;
    }

    var merged: state_file.State = .{};
    // Merge persisted state + live fixture pins into `merged` (allocated from `arena`).
    for (app.ui_state.pinned_sessions.items) |ps| {
        try merged.pinned_sessions.append(arena, ps);
    }
    for (app.ui_state.pinned_projects.items) |pp| {
        try merged.pinned_projects.append(arena, pp);
    }
    for (0..side.project_count) |pi| {
        const p: u8 = @intCast(pi);
        if (!side.projects[p].pinned) continue;
        if (!state_file.is_pinned(merged.pinned_projects.items, proj_keys[p])) {
            try merged.pinned_projects.append(arena, proj_keys[p]);
        }
    }
    for (app.ui_state.hidden_sessions.items) |hs| {
        try merged.hidden_sessions.append(arena, hs);
    }
    for (app.ui_state.hidden_projects.items) |hp| {
        try merged.hidden_projects.append(arena, hp);
    }
    var fold_it = app.ui_state.folded.iterator();
    while (fold_it.next()) |kv| {
        try merged.folded.put(arena, kv.key_ptr.*, kv.value_ptr.*);
    }
    // The saved order first (an opened folder goes on top), then the groups it does not list.
    for (app.ui_state.projects.items) |key| try merged.projects.append(arena, key);
    for (0..side.project_count) |pi| {
        const p: u8 = @intCast(pi);
        if (state_file.is_pinned(merged.projects.items, proj_keys[p])) continue;
        try merged.projects.append(arena, proj_keys[p]);
    }

    const planned = try sidebar_plan.plan(
        arena,
        &merged,
        plan_projects[0..side.project_count],
        .{
            .current = current_id,
            .launch_dir = proj_keys[0],
            .keep = keep_buf[0..keep_n],
            .toggled = toggled_buf[0..toggled_n],
            .shown = shown_buf[0..shown_n],
            .loose = loose_flags[0..side.project_count],
            .active_only = side.active_only,
        },
    );

    var jump_n: u32 = 0;
    if (planned.pins.len > 0) {
        side.add(.{ .line = .pinned_head });
        for (planned.pins) |ref| {
            const s_idx = project_indices[ref.project].items[ref.session];
            add_session(app, s_idx, true, false, &jump_n);
        }
    }
    var card = planned.pins.len > 0;

    for (planned.projects) |prow| {
        const project: u8 = @intCast(prow.project);
        const st = &side.projects[project];
        const idxs = project_indices[project].items;
        var holds_current = false;
        var status: RowStatus = .idle;
        for (idxs) |s_idx| {
            if (state_file.is_pinned(merged.pinned_sessions.items, app.session_id(s_idx))) continue;
            if (current == s_idx) holds_current = true;
            if (side.active_only and !kept(app, s_idx, current)) continue;
            status = hidden_status(app, s_idx, current, status);
        }
        const this = !prow.folded or holds_current;
        if (side.item_count > 0) {
            side.add(.{ .line = .{ .gap = if (card or this) .folder else .folded } });
        }
        card = this;
        side.add(.{ .line = .{ .project = .{
            .project = project,
            .folded = prow.folded,
            .sessions = @intCast(idxs.len),
            .status = status,
            .depth = st.depth,
            .pinned = prow.pinned,
        } }, .card = card });
        for (prow.rows) |slot| {
            const s_idx = idxs[slot];
            add_session(app, s_idx, false, card, &jump_n);
        }
        const next = project == side.next_group and !prow.folded and !side.active_only and
            side.next_cursor() != null and app.session_count() < app_file.SESSIONS_MAX;
        if (prow.more > 0 or next or (!prow.folded and st.shown > 0)) {
            side.add(.{
                .line = .{ .more = .{ .project = project, .count = prow.more, .next_page = next } },
                .card = card,
            });
        }
        if (card) side.items[side.item_count - 1].card_last = true;
    }

    // Separate No Project section for loose folders (`sidebar_plan.Plan.loose`).
    if (planned.loose.count > 0) {
        var loose_holds_current = false;
        var loose_status: RowStatus = .idle;
        for (planned.loose.all) |ref| {
            const s_idx = project_indices[ref.project].items[ref.session];
            if (current == s_idx) loose_holds_current = true;
            loose_status = hidden_status(app, s_idx, current, loose_status);
        }
        if (side.item_count > 0) side.add(.{ .line = .divider });
        const folded = planned.loose.folded;
        card = !folded or loose_holds_current;
        side.add(.{
            .line = .{ .loose = .{
                .folded = folded,
                .sessions = planned.loose.count,
                .status = loose_status,
            } },
            .card = card,
        });
        for (planned.loose.rows) |ref| {
            const s_idx = project_indices[ref.project].items[ref.session];
            add_session(app, s_idx, true, card, &jump_n);
        }
        if (planned.loose.more > 0 or (!folded and side.loose_shown > 0)) {
            side.add(.{
                .line = .{ .more = .{
                    .project = 0,
                    .loose = true,
                    .count = planned.loose.more,
                    .next_page = false,
                } },
                .card = card,
            });
        }
        if (card) side.items[side.item_count - 1].card_last = true;
    }
}

fn add_children(app: *App, owner: u32, card: bool) void {
    if (is_workers_collapsed(app, owner)) return;
    const is_cur = app.is_current(owner);
    const list = side_workers(app, owner);
    for (list) |entry| {
        const base_depth: u8 = if (is_cur)
            worker_depth(app.workers.meta[entry.index].kind, app.workers.session_id(entry.index))
        else
            app.side.background.meta[entry.index].depth;
        app.side.add(.{
            .line = .{ .child = .{
                .owner = owner,
                .index = entry.index,
                .depth = base_depth +| entry.depth,
            } },
            .card = card,
        });
    }
}

pub const Direction = enum(u8) { up, down };

/// Moves the cursor to the session row above or below it in the drawn order; a cursor on no
/// drawn row goes to the first one.
pub fn step(app: *App, direction: Direction) void {
    plan(app);
    var previous: ?u32 = null;
    var first: ?u32 = null;
    var found = false;
    for (app.side.lines()) |item| {
        const index = switch (item.line) {
            .session => |session| session.index,
            else => continue,
        };
        if (first == null) first = index;
        if (found) {
            app.selected = index;
            return;
        }
        if (index == app.selected) {
            switch (direction) {
                .up => {
                    if (previous) |above| app.selected = above;
                    return;
                },
                .down => found = true,
            }
        }
        previous = index;
    }
    if (!found) {
        if (first) |index| app.selected = index;
    }
}

/// Choose project card background token from theme (side_card_color, src/gui/app_sidebar.odin:1213).
pub fn side_card_color(ctx: *const Context) ColorToken {
    if (ctx.options.theme.rgba(.pane_border).a != 0) return .surface;
    return if (ctx.options.theme.panel_fill != .surface) ctx.options.theme.panel_fill else .hover;
}

/// Top border drop-line indicator for a dragged project header
/// (drop_line, src/gui/app_sidebar.odin:661).
pub fn drop_line_border(on: bool) ymui.metrics.BorderKind {
    return if (on) .thin else .none;
}

/// Update project drag state from current pointer position and release state
/// (side_drag, src/gui/app_sidebar.odin:671-710).
pub fn side_drag(app: *App, ctx: *Context) void {
    const sd = &app.side.drag;
    sd.dropped = false;
    const dragged_proj = sd.project orelse return;
    const scale = if (ctx.metrics.unit == .pixel) ctx.metrics.line / PIXEL_LINE else 1;
    const mouse_y = ctx.pointer.y;
    if (!sd.dragging and @abs(mouse_y - sd.drag_y) > DRAG_PX * scale) {
        sd.dragging = true;
    }
    if (sd.dragging) {
        sd.drop_target = null;
        sd.drop_at_end = false;
        var seen = false;
        for (app.side.lines()) |item| {
            switch (item.line) {
                .project => |head| {
                    if (head.depth > 0) continue;
                    var tag_buf: [TAG_BYTES_MAX]u8 = undefined;
                    const tag = std.mem.print(&tag_buf, "project_{d}", .{head.project}) catch continue;
                    const box = if (ctx.find_tag(tag)) |id| ctx.box_of(id) else null;
                    if (box) |r| {
                        seen = true;
                        if (mouse_y < r.y + r.height / 2) {
                            sd.drop_target = head.project;
                            break;
                        }
                    } else if (seen) {
                        sd.drop_target = head.project;
                        break;
                    }
                },
                .loose => {
                    sd.drop_at_end = true;
                    break;
                },
                else => continue,
            }
        }
    }
    if (ctx.pointer_down) return;
    if (sd.dragging) {
        const from_key = project_key(app, dragged_proj);
        const before_key = if (sd.drop_target) |target| project_key(app, target) else "";
        if (from_key.len > 0) {
            if (state_file.move_project(app.gpa, &app.ui_state, from_key, before_key) catch false) {
                ctx.refresh(@src());
            }
        }
        sd.dropped = true;
    }
    sd.project = null;
    sd.dragging = false;
    sd.drop_target = null;
    sd.drop_at_end = false;
}

/// The room the frame gives the sidebar.
pub const Frame = struct {
    width: f32,
    height: f32,
    focused: bool,
};

const WAITING_PROMPT_BYTES_MAX: usize = 160;
const ASK_PARSE_BYTES_MAX: usize = 16 * 1024;

/// Extract the first question from an `ymir.ask_user {...}` dialog title into `buf`.
fn ask_first_question(title: []const u8, buf: *[WAITING_PROMPT_BYTES_MAX]u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, title, ask_file.TITLE)) return null;
    var arena_mem: [ASK_PARSE_BYTES_MAX]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&arena_mem);
    const questions = ask_file.parse(fba.allocator(), title) catch return null;
    const list = questions orelse return null;
    if (list.len == 0) return null;
    const q = std.mem.trim(u8, list[0].question, " \t\r\n");
    if (q.len == 0) return null;
    const clipped = markdown.clip_utf8(q, buf.len);
    @memcpy(buf[0..clipped.len], clipped);
    return buf[0..clipped.len];
}

/// Sync the active session's waiting dialog prompt and failure reason from its live timeline
/// onto `App.sessions` so both the active row and background rows keep accurate attention lines
/// (src/gui/app_sidebar.odin:163-177).
pub fn sync_active_session_attention(app: *App) void {
    const count = app.session_count();
    var current_index: ?u32 = null;
    for (0..count) |i| {
        const idx: u32 = @intCast(i);
        if (app.is_current(idx)) {
            current_index = idx;
            break;
        }
    }
    const idx = current_index orelse return;
    const row_total = app.timeline.row_count();
    if (row_total == 0) return;

    const entry = &app.sessions.items[idx];
    var saw_request = false;
    var open_req: ?u32 = null;
    var last_agent: ?u32 = null;
    for (0..row_total) |r| {
        const row = app.timeline.row(@intCast(r));
        switch (row.kind) {
            .request => {
                saw_request = true;
                if (open_req == null and row.detail == .request and
                    row.detail.request.answer == .open)
                {
                    open_req = @intCast(r);
                }
            },
            .agent_message => last_agent = @intCast(r),
            else => {},
        }
    }

    if (open_req) |req_idx| {
        const row = app.timeline.row(req_idx);
        const raw_title = std.mem.trim(u8, row.title, " \t\r\n");
        var q_buf: [WAITING_PROMPT_BYTES_MAX]u8 = undefined;
        if (ask_first_question(raw_title, &q_buf)) |question| {
            entry.set_waiting_prompt(question, true);
        } else {
            const text = if (raw_title.len > 0)
                raw_title
            else
                std.mem.trim(u8, row.body, " \t\r\n");
            entry.set_waiting_prompt(text, false);
        }
    } else if (saw_request) {
        entry.set_waiting_prompt("", false);
    }

    if (last_agent) |agent_idx| {
        const row = app.timeline.row(agent_idx);
        if (row.state == .failed) {
            entry.failed = true;
            entry.set_fail_msg(row.extra);
        } else {
            entry.failed = false;
            entry.set_fail_msg("");
        }
    }
}

pub fn draw(app: *App, ctx: *Context, frame: Frame) Error!void {
    var sizes: Sizes = .of(&ctx.metrics);
    sizes.worker = app.spacing.worker_height(&ctx.metrics, sizes.worker);
    const cells = ctx.metrics.unit == .cell;
    sync_active_session_attention(app);
    plan(app);
    side_drag(app, ctx);
    app.side.hover_card.active = false;
    const padding: ymui.metrics.Space = if (cells) .none else .md;
    const pad: f32 = @floatFromInt(ctx.metrics.space(padding));
    // A side card in cells has its line at its right.
    const border: f32 = if (cells) @floatFromInt(ctx.metrics.border(.thin)) else 0;
    _ = try ymui.column_begin(ctx, @src(), .{
        .tag = "sidebar",
        .width = if (cells) .grow else .{ .fixed = frame.width },
        .height = .grow,
        .padding_x = padding,
    });
    // The search row starts as far below the card's top as the list's rows are from its sides.
    const top: f32 = if (cells) 0 else pad + @as(f32, @floatFromInt(ctx.metrics.space(.sm)));
    try gap_box(ctx, @src(), top);
    try draw_search(app, ctx, sizes, frame.width - 2 * pad);
    const search_gap: f32 = if (cells) 0 else @floatFromInt(ctx.metrics.space(.toolbar_pad));
    try gap_box(ctx, @src(), search_gap);
    const list_height = frame.height - top - search_gap - sizes.search - sizes.foot;
    if (list_height > 0) {
        try draw_list(app, ctx, sizes, .{
            .width = frame.width - 2 * pad - border,
            .height = list_height,
            .focused = frame.focused,
        });
    }
    try ymui.spacer(ctx, @src(), .none);
    try draw_foot(app, ctx, sizes);
    ymui.column_end(ctx);
}

/// Draw the deferred hovered Worker or Oracle card above all columns
/// (sidebar_post, worker_card, src/gui/app_sidebar.odin:1242-1260).
pub fn sidebar_post(app: *App, ctx: *Context) Error!void {
    try draw_target_menu(app, ctx);
    try draw_ctx_menu(app, ctx);
    if (!app.side.hover_card.active or app.side.ctx_menu.open) return;
    if (app.side.drag.dragging or ctx.pointer_down) return;
    const hc = app.side.hover_card;
    switch (hc.kind) {
        .worker => try draw_worker_card(app, ctx, hc.row, hc.owner, hc.worker_index),
        .oracle => try draw_oracle_card(app, ctx, hc.row, hc.owner),
    }
}

/// Build and draw a hover card for a valid worker (worker_card, src/gui/app_sidebar.odin:1257).
fn draw_worker_card(app: *App, ctx: *Context, row: Rect, owner: u32, i: u32) Error!void {
    const current = app.is_current(owner);
    if (current and i >= app.worker_count()) return;
    if (!current and i >= app.side.background.count) return;
    const run = if (current) app.workers.session_id(i) else app.side.background.ids[i].get();
    const bg_name = if (!current) app.side.background.meta[i].name.get() else "";
    const title = if (current) app.worker_label(i) else if (bg_name.len > 0)
        bg_name
    else if (app.find_session(run)) |s|
        app.session_title(s)
    else
        "";
    const state = if (current) app.workers.states[i] else app.side.background.states[i];
    var progress_buf: [1024]u8 = undefined;
    var worker: sidebar_card.Worker = .{
        .title = if (title.len > 0) title else "Unnamed worker",
        .id = run,
        .state = state,
        .now_s = now_seconds(app),
    };
    if (current) {
        const identity = &app.workers.identities[i];
        worker.display = identity.display_len > 0;
        if (identity.name_len) |len| worker.name = identity.name[0..len];
        worker.description = app.workers.description(i);
        worker.snapshot = app.workers.snapshot(i);
        worker.result = app.workers.meta[i].result.get();
        var owned_buf: [16]i64 = undefined;
        const owned = app.plan.owned_plans_for(run, &owned_buf);
        const own_plan = if (owned.active > 0) owned.active else app.workers.own_plans[i];
        const plan_id = app.workers.plans[i];
        const plan_step = app.workers.plan_steps[i];
        const detail = plan_view.worker_progress_detail_buf(
            &app.plan,
            plan_id,
            plan_step,
            own_plan,
            run,
            &progress_buf,
        );
        worker.progress = if (detail.len > 0) detail else app.workers.meta[i].plan_summary.get();
        if (app.workers.meta[i].ended_ms > 0) {
            worker.ended_s = @divTrunc(app.workers.meta[i].ended_ms, 1000);
        }
    } else {
        const bg = &app.side.background.meta[i];
        worker.snapshot = .{
            .state = state,
            .role = bg.role,
            .needs_you = bg.needs_you,
            .paused = bg.paused,
        };
        if (bg.ended_ms > 0) worker.ended_s = @divTrunc(bg.ended_ms, 1000);
    }
    var buffers: sidebar_card.Buffers = .{};
    try sidebar_card.draw(
        ctx,
        row,
        sidebar_card.worker_view(worker, &buffers),
        app.spacing.pixels(&ctx.metrics, .run),
        app.spacing.pixels(&ctx.metrics, .reply),
    );
}

fn draw_oracle_card(app: *App, ctx: *Context, row: Rect, owner: u32) Error!void {
    if (owner >= app.session_count()) return;
    const entry = &app.sessions.items[owner];
    var buffers: sidebar_card.Buffers = .{};
    const st = row_status(app, owner);
    const view = sidebar_card.oracle_view(.{
        .session_name = app.session_title(owner),
        .session_id = app.session_id(owner),
        .status = st,
        .failed = entry.failed,
        .fail_msg = entry.fail_msg(),
        .now_s = app.side.now_s,
    }, &buffers);
    try sidebar_card.draw(
        ctx,
        row,
        view,
        app.spacing.pixels(&ctx.metrics, .run),
        app.spacing.pixels(&ctx.metrics, .reply),
    );
}

/// The Search field, then the eye, open a folder and a new session. In the window the row has
/// the list's edges: the search icon starts where a project's folder does, and the last
/// button's icon ends where a project's chevron does (draw_search, search_build).
fn draw_search(app: *App, ctx: *Context, sizes: Sizes, width: f32) Error!void {
    const pixels = ctx.metrics.unit == .pixel;
    const button_count = 3;
    const row_gap: f32 = @floatFromInt(ctx.metrics.space(.xs));
    const field_pad: f32 = @floatFromInt(ctx.metrics.space(.md));
    // A project card's side padding, and a project header's room before its folder.
    const inset: f32 = if (pixels) @floatFromInt(ctx.metrics.space(.sm)) else 0;
    const field_left: f32 = @floatFromInt(ctx.metrics.space(.row_gap));
    // Reserve the field's two insets, its icon and its gap before the caption. The buttons
    // keep their targets even when the surrounding card clips the end of the toolbar.
    const field_min = field_left + sizes.icon_tile + 2 * field_pad;
    const row_min = 2 * inset + field_min + button_count * (sizes.search + row_gap);
    _ = try ymui.row_begin(ctx, @src(), .{
        .tag = "side_search_row",
        .width = if (pixels) .{ .fixed = @max(width, row_min) } else .grow,
        .height = .{ .fixed = sizes.search },
        .padding_x = if (pixels) .sm else .none,
        .gap = .xs,
        .align_y = .center,
    });
    const key = view_key.hash(.{ .search = .{
        .width = width,
        .active_only = app.side.active_only,
    } });
    if (try ymui.view.begin(ctx, @src(), key)) {
        defer ymui.view.end(ctx);
        try search_build(app, ctx, sizes, width, row_min, pixels);
    }
    ymui.row_end(ctx);
}

/// Build the sidebar header controls (search_build, src/gui/app_sidebar.odin:1083-1111).
fn search_build(
    app: *App,
    ctx: *Context,
    sizes: Sizes,
    width: f32,
    row_min: f32,
    pixels: bool,
) Error!void {
    const id = try ctx.make_id(@src(), .none);
    const hit = try ymui.element.interact(ctx, @src(), id, .{ .tab = null });
    try ymui.element.box_open(ctx, id, .{
        .tag = "side_search",
        .semantic = .button,
        .insets = if (pixels) .{ .left = .row_gap, .right = .md } else .{},
        .width = .grow,
        .height = .{ .fixed = sizes.search },
        .gap = .md,
        .fill = if (hit.hovered) .hover else if (pixels) ctx.options.theme.title_fill else .none,
        .radius = .round,
        .align_y = .center,
    });
    const color: ColorToken = if (hit.hovered) .strong else .muted;
    try side_icon(ctx, @src(), sizes.icon_tile, .oct_search, color, null);
    var buffer: [TEXT_BYTES_MAX]u8 = undefined;
    const caption = if (pixels)
        fit_text(ctx, .ui, "Search", @max(0, width - row_min), &buffer)
    else
        "Search";
    if (caption.len > 0) {
        _ = try ymui.label(ctx, @src(), caption, .{ .color = color, .wrap = .none });
    }
    ymui.box_end(ctx);
    const eye: Icon = if (app.side.active_only) .eye_off else .eye;
    const eye_tip = if (app.side.active_only) "Show all sessions" else "Show active sessions only";
    if (try icon_button_tip(ctx, @src(), eye, sizes.search, "side_active_only", eye_tip)) {
        app.side.active_only = !app.side.active_only;
        app.side.first = 0;
        ctx.refresh(@src());
    }
    if (try icon_button_tip(ctx, @src(), .folder_plus, sizes.search, "side_open_folder", "Open folder")) {
        if (pixels) app.folder_picker_requested = true;
    }
    if (try icon_button_tip(ctx, @src(), .square_pen, sizes.search, "side_new_session", "New session")) {
        app.intent = .create;
        app.focus = .composer;
    }
}

/// The settings gear at the bottom left: it shows or hides Settings.
fn draw_foot(app: *App, ctx: *Context, sizes: Sizes) Error!void {
    _ = try ymui.row_begin(ctx, @src(), .{
        .tag = "side_foot",
        .width = .grow,
        .height = .{ .fixed = sizes.foot },
        .align_y = .center,
    });
    const button = @min(sizes.foot, sizes.search);
    if (try icon_button_tip(ctx, @src(), .oct_gear, button, "side_settings", "Settings")) {
        app.toggle_settings_window(ctx);
    }
    ymui.row_end(ctx);
}

/// The height of a line of the list.
fn line_height(sizes: Sizes, item: Item) f32 {
    const height = switch (item.line) {
        .pinned_head, .project, .loose => sizes.folder,
        .session => |s| sizes.row + (if (s.has_reason) sizes.reason else 0),
        .child => sizes.worker,
        .btw => sizes.row,
        .more => sizes.more,
        .divider => sizes.divider,
        .gap => |gap| switch (gap) {
            .folder => sizes.folder_gap,
            .folded => sizes.folded_gap,
        },
    };
    const head = item.line == .project or item.line == .loose;
    return if (item.card_last and !head) height + sizes.card_pad else height;
}

/// The first line in view: the wheel over the list moves it, and the cursor's row stays in
/// view until the wheel moves the list.
fn scroll_first(app: *App, ctx: *Context, sizes: Sizes, id: ymui.Id, height: f32) i64 {
    const side = &app.side;
    const items = side.lines();
    var first: i64 = side.first;
    if (side.revealed != app.selected) side.wheeled = false;
    side.revealed = app.selected;
    if (ctx.target_of(id)) |target| {
        for (ctx.frame_events()) |*event| {
            const wheel = switch (event.data) {
                .wheel => |wheel| wheel,
                else => continue,
            };
            if (ctx.match(event, target, @src()) != .yes) continue;
            ctx.handle(event, @src());
            const down, _ = ymui.scroll.wheel_axes(wheel);
            if (down == 0) continue;
            first += ymui.scroll.wheel_rows(&side.wheel_remainder, down);
            side.wheeled = true;
        }
    }
    // The last first line: the lines from it on fill the list.
    var last: usize = items.len;
    var below: f32 = 0;
    while (last > 0) {
        const added = below + line_height(sizes, items[last - 1]);
        if (added > height) break;
        below = added;
        last -= 1;
    }
    first = std.math.clamp(first, 0, @as(i64, @intCast(last)));
    if (side.wheeled) return first;
    for (items, 0..) |item, at| {
        const index = switch (item.line) {
            .session => |session| session.index,
            else => continue,
        };
        if (index != app.selected) continue;
        if (at < first) first = @intCast(at);
        var above: f32 = 0;
        for (items[@intCast(first) .. at + 1]) |each| above += line_height(sizes, each);
        var moved: usize = @intCast(first);
        while (above > height and moved < at) {
            above -= line_height(sizes, items[moved]);
            moved += 1;
        }
        first = @intCast(moved);
        break;
    }
    return first;
}

fn draw_list(app: *App, ctx: *Context, sizes: Sizes, frame: Frame) Error!void {
    const id = try ctx.make_id(@src(), .none);
    const first: u32 = @intCast(scroll_first(app, ctx, sizes, id, frame.height));
    app.side.first = first;
    try ymui.element.box_open(ctx, id, .{
        .tag = "sessions",
        .direction = .column,
        .width = .grow,
        .height = .{ .fixed = frame.height },
        .clip_x = true,
        .clip_y = true,
    });
    var y: f32 = 0;
    var in_card = false;
    const items = app.side.lines();
    for (items[first..], first..) |item, at| {
        if (y >= frame.height) break;
        y += line_height(sizes, item);
        if (item.card and !in_card) {
            _ = try ymui.column_begin(ctx, @src(), .{
                .key = .{ .number = @intCast(at) },
                .width = .{ .percent = 1 },
                .padding_x = if (ctx.metrics.unit == .pixel) .sm else .none,
                .fill = side_card_color(ctx),
                .radius = if (ctx.metrics.unit == .pixel) .card else .round,
            });
            in_card = true;
        }
        try draw_line(app, ctx, sizes, item, frame);
        if (in_card and item.card_last) {
            if (item.line != .project and item.line != .loose) try gap_box(ctx, @src(), sizes.card_pad);
            ymui.column_end(ctx);
            in_card = false;
        }
    }
    if (in_card) ymui.column_end(ctx);
    ymui.element.box_end(ctx);
}

/// Dispatch each sidebar line to its renderer (side_item, src/gui/app_sidebar.odin:1220).
fn draw_line(app: *App, ctx: *Context, sizes: Sizes, item: Item, frame: Frame) Error!void {
    switch (item.line) {
        .pinned_head => {
            _ = try ymui.row_begin(ctx, @src(), .{
                .tag = "pinned",
                .width = .{ .percent = 1 },
                .height = .{ .fixed = sizes.folder },
                .gap = .md,
                .align_y = .center,
            });
            try space(ctx, @src(), sizes.row_left);
            _ = try ymui.label(ctx, @src(), Icon.oct_pin.glyph(), .{
                .icon = .oct_pin,
                .color = .faint,
                .wrap = .none,
            });
            _ = try ymui.label(ctx, @src(), "Pinned", .{
                .role = .small,
                .color = .muted,
                .wrap = .none,
            });
            ymui.row_end(ctx);
        },
        .project => |head| try draw_project(app, ctx, sizes, head, item.card),
        .loose => |head| try draw_loose(app, ctx, sizes, head, item.card),
        .session => |session| try draw_session(app, ctx, sizes, session, item.card, frame),
        .child => |child| try draw_child(app, ctx, sizes, frame.width, child, item.card),
        .btw => |btw| try draw_btw(app, ctx, sizes, btw, item.card),
        .more => |more| try draw_more(app, ctx, sizes, more, item.card),
        .gap => try gap_box(ctx, @src(), line_height(sizes, item)),
        .divider => {
            _ = try ymui.box_begin(ctx, @src(), .{
                .tag = "side_divider",
                .width = .{ .percent = 1 },
                .height = .{ .fixed = sizes.divider },
                .align_y = .center,
            });
            _ = try ymui.box_begin(ctx, @src(), .{
                .width = .{ .percent = 1 },
                .height = .{ .fixed = 1 },
                .fill = .border,
            });
            ymui.box_end(ctx);
            ymui.box_end(ctx);
        },
    }
}

/// Fit a project name, the place that tells it from a project of the same name, and optional
/// branch, showing a hover tooltip when ellipsized (side_name, src/gui/app_sidebar.odin:643-658).
fn side_name(
    ctx: *Context,
    name: []const u8,
    place: []const u8,
    branch: []const u8,
    name_color: ColorToken,
) Error!void {
    const row_id = try ymui.row_begin(ctx, @src(), .{
        .width = .grow,
        .gap = .label_gap,
        .align_y = .center,
        .clip_x = true,
    });
    const shown_name = if (name.len > 0) name else "Sessions";
    _ = try ymui.label(ctx, @src(), shown_name, .{
        .role = .bold,
        .color = name_color,
        .wrap = .none,
    });
    if (place.len > 0) {
        // The row's width of the frame before; the first frame shows the whole place.
        const row_width = if (ctx.box_of(row_id)) |box| box.width else 0;
        const room = row_width - ctx.text_size(.bold, shown_name).width -
            ctx.metrics.gap(.label_gap);
        var place_buffer: [TEXT_BYTES_MAX]u8 = undefined;
        const shown_place = if (row_width > 0)
            fit_text(ctx, .small, place, @max(0, room), &place_buffer)
        else
            place;
        _ = try ymui.label(ctx, @src(), shown_place, .{
            .role = .small,
            .color = .muted,
            .wrap = .none,
        });
    }
    if (branch.len > 0) {
        _ = try ymui.label(ctx, @src(), branch, .{
            .role = .small,
            .color = .faint,
            .wrap = .none,
        });
    }
    ymui.row_end(ctx);
    if (ctx.box_of(row_id)) |box| {
        const needed = ctx.text_size(.bold, shown_name).width +
            (if (branch.len > 0) ctx.text_size(.small, branch).width + 8 else 0);
        if (needed > box.width and box.width > 0) {
            try ymui.tooltip(ctx, row_id, shown_name, .above);
        }
    }
}

/// A project's header: its folder, name and branch; folded: the dot of its most urgent hidden
/// session and its session count; hover actions; drag handle and drop line; the chevron at the right.
fn draw_project(app: *App, ctx: *Context, sizes: Sizes, head: ProjectHead, card: bool) Error!void {
    const state = &app.side.projects[head.project];
    const id = try ctx.make_id(@src(), .{ .number = head.project });
    const hit = try ymui.element.interact(ctx, @src(), id, .{ .tab = null });
    if (hit.hovered and hit.pressed and head.depth == 0 and app.side.drag.project == null) {
        app.side.drag.project = head.project;
        app.side.drag.drag_y = ctx.pointer.y;
        app.side.drag.dragging = false;
    }
    if (hit.target) |target| for (ctx.frame_events()) |*event| {
        if (event.handled or event.data != .mouse) continue;
        const mouse = event.data.mouse;
        if (mouse.button != .right or mouse.action != .press) continue;
        if (ctx.match(event, target, @src()) != .yes) continue;
        ctx.handle(event, @src());
        app.diff.launcher = .closed;
        app.side.ctx_menu.open_row("", project_key(app, head.project), mouse.position, false);
        ctx.refresh(@src());
    };
    if (hit.fired() and !app.side.drag.dropped) {
        set_folded(app, ctx, project_key(app, head.project), !head.folded);
    }
    const dragged = app.side.drag.dragging and app.side.drag.project == head.project;
    const hot = if (app.side.drag.dragging) dragged else hit.hovered;
    const show_drop = app.side.drag.dragging and head.depth == 0 and
        app.side.drag.drop_target == head.project and !dragged;

    var tag_buffer: [TAG_BYTES_MAX]u8 = undefined;
    const tag = std.mem.print(&tag_buffer, "project_{d}", .{head.project}) catch unreachable;
    try ymui.element.box_open(ctx, id, .{
        .tag = tag,
        .semantic = .button,
        .width = .{ .percent = 1 },
        .height = .{ .fixed = sizes.folder },
        .gap = .row_gap,
        .insets = if (ctx.metrics.unit == .pixel) .{ .left = .row_gap, .right = .md } else .{},
        .fill = if (hot) .raised else .none,
        .border = drop_line_border(show_drop),
        .border_color = .accent,
        .radius = .card,
        .align_y = .center,
    });
    if (head.depth > 0) {
        try space(ctx, @src(), @as(f32, @floatFromInt(head.depth)) * sizes.icon_tile);
    }
    const folder_color: ColorToken = if (hot) .text else .muted;
    try side_icon(ctx, @src(), sizes.icon_tile, .oct_folder, folder_color, null);
    const name_color: ColorToken = if (card or hot) .strong else .text;
    const name = project_name(app, head.project);
    try side_name(ctx, name, project_place(app, head.project), state.branch.get(), name_color);
    if (hot and ctx.metrics.unit == .pixel and !app.side.cmd_held) {
        const pin_tip = if (head.pinned) "Unpin" else "Pin";
        if (try icon_button_tip(ctx, @src(), .oct_pin, sizes.icon_tile + 6, "project_pin", pin_tip)) {
            state.pinned = !state.pinned;
            ctx.refresh(@src());
        }
        if (try icon_button_tip(ctx, @src(), .square_pen, sizes.icon_tile + 6, "project_new", "New session")) {
            try new_session_in(app, head.project);
        }
    } else if (head.folded) {
        if (head.status != .idle) {
            _ = try ymui.label(ctx, @src(), Icon.circle_dot.glyph(), .{
                .icon = .circle_dot,
                .role = .small,
                .color = status_color(head.status),
                .wrap = .none,
            });
        }
        if (head.sessions > 0) {
            var count_buffer: [TAG_BYTES_MAX]u8 = undefined;
            const count = std.mem.print(&count_buffer, "{d}", .{head.sessions}) catch unreachable;
            _ = try ymui.label(ctx, @src(), count, .{
                .role = .small,
                .color = .faint,
                .wrap = .none,
            });
        }
    }
    const chevron: Icon = if (head.folded) .oct_chevron_right else .oct_chevron_down;
    try side_icon(ctx, @src(), sizes.icon_tile, chevron, .faint, null);
    ymui.element.box_end(ctx);
}

/// Separate No Project section header (draw_loose, src/gui/app_sidebar.odin:1012-1030).
fn draw_loose(app: *App, ctx: *Context, sizes: Sizes, head: LooseHead, card: bool) Error!void {
    const id = try ctx.make_id(@src(), .none);
    const hit = try ymui.element.interact(ctx, @src(), id, .{ .tab = null });
    if (hit.fired() and !app.side.drag.dropped) {
        set_folded(app, ctx, state_file.NO_PROJECT, !head.folded);
    }
    const show_drop = app.side.drag.dragging and app.side.drag.drop_at_end;
    try ymui.element.box_open(ctx, id, .{
        .tag = "project_loose",
        .semantic = .button,
        .width = .{ .percent = 1 },
        .height = .{ .fixed = sizes.folder },
        .gap = .row_gap,
        .insets = if (ctx.metrics.unit == .pixel) .{ .left = .row_gap, .right = .md } else .{},
        .fill = if (hit.hovered) .raised else .none,
        .border = drop_line_border(show_drop),
        .border_color = .accent,
        .radius = .card,
        .align_y = .center,
    });
    try side_icon(ctx, @src(), sizes.icon_tile, .archive, if (hit.hovered) .muted else .faint, null);
    _ = try ymui.box_begin(ctx, @src(), .{ .width = .grow, .clip_x = true });
    _ = try ymui.label(ctx, @src(), "No Project", .{
        .role = .ui,
        .color = if (hit.hovered or card) .strong else .muted,
        .wrap = .none,
    });
    ymui.box_end(ctx);
    if (head.folded) {
        if (head.status != .idle) {
            _ = try ymui.label(ctx, @src(), Icon.circle_dot.glyph(), .{
                .icon = .circle_dot,
                .role = .small,
                .color = status_color(head.status),
                .wrap = .none,
            });
        }
        if (head.sessions > 0) {
            var count_buffer: [TAG_BYTES_MAX]u8 = undefined;
            const count = std.mem.print(&count_buffer, "{d}", .{head.sessions}) catch unreachable;
            _ = try ymui.label(ctx, @src(), count, .{
                .role = .small,
                .color = .faint,
                .wrap = .none,
            });
        }
    }
    const chevron: Icon = if (head.folded) .oct_chevron_right else .oct_chevron_down;
    try side_icon(ctx, @src(), sizes.icon_tile, chevron, .faint, null);
    ymui.element.box_end(ctx);
}

/// Inline rename field for a session row: Enter commits, Escape cancels
/// (side_rename_field, src/gui/app_sidebar.odin:797-824).
fn side_rename_field(app: *App, ctx: *Context, session_id: []const u8) Error!void {
    const id = try ctx.make_id(@src(), .{ .text = session_id });
    const rename = &app.side.rename;
    if (rename.focus) {
        ctx.focus = id;
        rename.focus = false;
    }
    for (ctx.frame_events()) |*event| {
        if (event.data != .key) continue;
        const key = event.data.key;
        if (key.action != .press and key.action != .repeat) continue;
        switch (key.code) {
            .escape => {
                ctx.handle(event, @src());
                rename_end(app, ctx);
                return;
            },
            .enter => {
                ctx.handle(event, @src());
                _ = session_rename(app, ctx, session_id, rename.text());
                rename_end(app, ctx);
                return;
            },
            .backspace => {
                ctx.handle(event, @src());
                if (rename.select_all) {
                    rename.len = 0;
                    rename.select_all = false;
                    ctx.refresh(@src());
                } else if (rename.len > 0) {
                    var n: usize = rename.len - 1;
                    while (n > 0 and rename.buf[n] & 0xC0 == 0x80) n -= 1;
                    rename.len = @intCast(n);
                    ctx.refresh(@src());
                }
            },
            else => if (key.codepoint >= 0x20 and !key.mods.super and !key.mods.ctrl) {
                var enc: [4]u8 = undefined;
                if (std.unicode.utf8Encode(key.codepoint, &enc)) |enc_len| {
                    if (rename.select_all) {
                        rename.len = 0;
                        rename.select_all = false;
                    }
                    if (rename.len + enc_len <= rename.buf.len) {
                        @memcpy(rename.buf[rename.len..][0..enc_len], enc[0..enc_len]);
                        rename.len += @intCast(enc_len);
                        ctx.handle(event, @src());
                        ctx.refresh(@src());
                    }
                } else |_| {}
            },
        }
    }
    try ymui.element.box_open(ctx, id, .{
        .tag = "side_rename_field",
        .width = .grow,
        .padding_x = .xs,
        .fill = .surface,
        .border = .thin,
        .border_color = .border_focus,
        .radius = .round,
        .align_y = .center,
        .clip_x = true,
    });
    _ = try ymui.label(ctx, @src(), rename.text(), .{
        .role = .medium,
        .color = .strong,
        .wrap = .none,
    });
    ymui.element.box_end(ctx);
}

/// A session row: its status icon, its title cut with "…", optional waiting/failed reason line,
/// inline rename field, worker fold pill, a pinned row's project, and its trailing slot (⌘N,
/// hover pin button, or age).
fn draw_session(
    app: *App,
    ctx: *Context,
    sizes: Sizes,
    session: SessionLine,
    card: bool,
    frame: Frame,
) Error!void {
    const index = session.index;
    const session_id = app.session_id(index);
    const count = app.listed_worker_count(index);
    const fold_id = try ctx.make_id(@src(), .{ .text = session_id });
    // The fold target consumes its click before the enclosing row sees it.
    if (count > 0) {
        if ((try ymui.element.interact(ctx, @src(), fold_id, .{ .tab = null })).clicked) {
            toggle_collapsed(app, session_id);
            ctx.refresh(@src());
        }
    }
    // The hover pin button, like the fold target, takes its click before the row.
    const pin_id = try ctx.make_id(@src(), .{ .text = session_id });
    const pin_hit = try ymui.element.interact(ctx, @src(), pin_id, .{ .tab = null });
    if (pin_hit.fired()) {
        try toggle_pin_session(app, index);
        ctx.refresh(@src());
    }
    const renaming = app.side.rename.active_for(session_id);
    // A menu and its input belong to the session, not the slot in the latest listing.
    const id = try ctx.make_id(@src(), .{ .text = session_id });
    const hit = try ymui.element.interact(ctx, @src(), id, .{ .tab = null });
    if (hit.clicked and !renaming) {
        app.selected = index;
        app.side.pending = null;
        if (app.is_current(index) and app.active_worker_tab() != null) {
            app.activate_worker_tab(null);
            ctx.refresh(@src());
        } else app.intent = .{ .open = index };
        app.focus = .composer;
    }
    const current = app.is_current(index);
    const cursor = index == app.selected and frame.focused;
    var tag_buffer: [TAG_BYTES_MAX]u8 = undefined;
    const tag = std.mem.print(&tag_buffer, "session_{d}", .{index}) catch unreachable;
    var fill: ColorToken = if (hit.hovered) .hover else .none;
    if (cursor and ctx.metrics.unit == .cell) fill = .raised;
    const selected = current and app.active_worker_tab() == null;
    if (selected) fill = .selection;
    const row_h = sizes.row + (if (session.has_reason) sizes.reason else 0);
    try ymui.element.box_open(ctx, id, .{
        .tag = tag,
        .width = .{ .percent = 1 },
        .height = .{ .fixed = row_h },
        .gap = if (ctx.metrics.unit == .pixel) .none else .md,
        .fill = fill,
        .radius = .round,
        .align_y = .center,
    });
    const left = sizes.row_left + if (card) sizes.card_indent else 0;
    try space(ctx, @src(), left);
    const status = row_status(app, index);
    var reason_buf: [TEXT_BYTES_MAX]u8 = undefined;
    const reason = row_reason(app, index, status, &reason_buf);
    // The icon, the title over its reason, and the rest share the row's vertical center
    // (src/gui/app_sidebar.odin:740-765).
    _ = try ymui.row_begin(ctx, @src(), .{
        .width = .grow,
        .height = .fit,
        .gap = .row_gap,
        .align_y = .center,
    });
    const mark = status_icon(status);
    var icon_color = mark.color;
    if (status == .idle and hit.hovered) icon_color = .muted;
    const tinted = current and status != .waiting and status != .failed;
    if (tinted) icon_color = .focus;
    const ungrouped = project_name(app, app.sessions.items[index].project).len == 0;
    if (ctx.metrics.unit == .pixel) {
        const ink = if (tinted) ctx.options.theme.session_current_ink else null;
        try side_icon(ctx, @src(), sizes.icon_tile, mark.icon, icon_color, ink);
    } else if (ungrouped and current) {
        _ = try ymui.label(ctx, @src(), app_file.OPEN_MARK, .{ .color = icon_color });
    } else {
        try side_icon(ctx, @src(), sizes.icon_tile, mark.icon, icon_color, null);
    }
    const status_text = @tagName(app.session_status(index));
    const detail_width = if (ungrouped) ctx.text_size(.small, status_text).width else sizes.age;
    // The title takes the room the icon, the project and the age leave, with a gap after
    // each box before it and before the age.
    const gap: f32 = @floatFromInt(ctx.metrics.space(.row_gap));
    const inset = if (card and ctx.metrics.unit == .pixel) sizes.card_pad * 2 else 0;
    const cell_gap = if (ctx.metrics.unit == .cell and left > 0) gap else 0;
    const min_title: f32 = 64;
    const cmd_jump = app.side.cmd_held and session.jump_n > 0 and session.jump_n <= 9;
    const base_room = frame.width - inset - cell_gap - left - sizes.icon_tile - gap -
        sizes.row_right;
    const show_detail = ctx.metrics.unit != .pixel or cmd_jump or
        base_room - detail_width - gap >= min_title;
    var room = if (show_detail) base_room - detail_width - gap else base_room;
    var fold_buf: [TAG_BYTES_MAX]u8 = undefined;
    const arrow: Icon = if (is_workers_collapsed(app, index)) .chevron_right else .chevron_down;
    const fold_text = if (count > 0)
        std.mem.print(&fold_buf, "{s} {d}", .{ arrow.glyph(), count }) catch unreachable
    else
        "";
    if (count > 0) room -= ctx.text_size(.small, fold_text).width + gap;
    var project_buffer: [TEXT_BYTES_MAX]u8 = undefined;
    var project_text: []const u8 = "";
    if (session.show_project) {
        const entry = app.sessions.items[index];
        const quarter = frame.width / 4;
        const name = project_name(app, entry.project);
        const candidate = fit_text(ctx, .small, name, quarter, &project_buffer);
        const proj_w = if (candidate.len > 0) ctx.text_size(.small, candidate).width + gap else 0;
        if (candidate.len > 0 and (ctx.metrics.unit != .pixel or room - proj_w >= min_title)) {
            project_text = candidate;
            room -= proj_w;
        }
    }
    var resolved_buf: [TEXT_BYTES_MAX]u8 = undefined;
    const title_or_id = row_title(app, index, &resolved_buf);
    var title_buffer: [TEXT_BYTES_MAX]u8 = undefined;
    const shown = fit_text(ctx, .medium, title_or_id, room, &title_buffer);

    if (renaming) {
        try side_rename_field(app, ctx, session_id);
    } else if (reason.len > 0) {
        _ = try ymui.column_begin(ctx, @src(), .{ .width = .grow, .clip_x = true });
        const strong = cursor or selected or status == .unread or hit.hovered;
        _ = try ymui.label(ctx, @src(), shown, .{
            .role = .medium,
            .color = if (strong) .strong else .text,
            .wrap = .none,
        });
        var reason_fit_buf: [TEXT_BYTES_MAX]u8 = undefined;
        const first_nl = std.mem.indexOfScalar(u8, reason, '\n') orelse reason.len;
        const shown_reason = fit_text(ctx, .small, reason[0..first_nl], room, &reason_fit_buf);
        _ = try ymui.label(ctx, @src(), shown_reason, .{
            .role = .small,
            .color = .muted,
            .wrap = .none,
        });
        ymui.column_end(ctx);
    } else {
        _ = try ymui.box_begin(ctx, @src(), .{ .width = .grow, .clip_x = true });
        const strong = cursor or selected or status == .unread or hit.hovered;
        _ = try ymui.label(ctx, @src(), shown, .{
            .role = .medium,
            .color = if (strong) .strong else .text,
            .wrap = .none,
        });
        ymui.box_end(ctx);
    }
    if (count > 0) {
        var fold_tag: [TAG_BYTES_MAX]u8 = undefined;
        try ymui.element.box_open(ctx, fold_id, .{
            .tag = std.mem.print(&fold_tag, "worker_fold_{d}", .{index}) catch unreachable,
            .semantic = .button,
            .height = .grow,
            .align_y = .center,
        });
        _ = try ymui.label(ctx, @src(), fold_text, .{ .role = .small, .color = .muted });
        ymui.box_end(ctx);
    }
    if (project_text.len > 0) {
        _ = try ymui.label(ctx, @src(), project_text, .{
            .role = .small,
            .color = .faint,
            .wrap = .none,
        });
    }
    if (show_detail) {
        _ = try ymui.box_begin(ctx, @src(), .{
            .width = .{ .fixed = detail_width },
            .align_x = .end,
            .align_y = .center,
        });
        const active_s = app.sessions.items[index].active_s;
        if (cmd_jump) {
            var cmd_buf: [TAG_BYTES_MAX]u8 = undefined;
            const cmd_text = std.mem.print(&cmd_buf, "⌘{d}", .{session.jump_n}) catch "";
            _ = try ymui.label(ctx, @src(), cmd_text, .{
                .role = .small,
                .color = .faint,
                .wrap = .none,
            });
        } else if (hit.hovered and ctx.metrics.unit == .pixel and !ungrouped) {
            const pinned = session_pinned(app, index);
            const pin_tip = if (pinned) "Unpin session" else "Pin session";
            try icon_button_box(ctx, @src(), pin_id, pin_hit, .{
                .icon = .oct_pin,
                .size = sizes.icon_tile + 4,
                .tag = "session_pin",
                .tip = pin_tip,
            });
        } else if (ungrouped) {
            _ = try ymui.label(ctx, @src(), status_text, .{
                .role = .small,
                .color = status_color(status),
                .wrap = .none,
            });
        } else if (app.side.now_s > 0 and active_s > 0) {
            var age_buffer: [TAG_BYTES_MAX]u8 = undefined;
            const age = age_short(app.side.now_s - active_s, &age_buffer);
            _ = try ymui.label(ctx, @src(), age, .{
                .role = .small,
                .color = .faint,
                .wrap = .none,
            });
        }
        ymui.box_end(ctx);
    }
    ymui.row_end(ctx);
    try space(ctx, @src(), sizes.row_right);
    if (hit.hovered and !renaming) {
        const cut = !std.mem.eql(u8, shown, title_or_id);
        const why = if (status == .idle)
            ""
        else if (reason.len > 0)
            reason
        else if (status == .unread)
            "Done"
        else
            status_label(status);
        var tip_buf: [2 * TEXT_BYTES_MAX + 2]u8 = undefined;
        const tip = if (cut and why.len > 0)
            std.mem.print(&tip_buf, "{s}\n{s}", .{ title_or_id, why }) catch title_or_id
        else if (cut)
            title_or_id
        else
            why;
        if (tip.len > 0) try ymui.tooltip(ctx, id, tip, .beside);
    }
    try session_menu(app, ctx, hit, index);
    ymui.element.box_end(ctx);
}

/// Fixed-width ellipsis hover actions button for Oracle rows
/// (side_target_button, src/gui/app_sidebar.odin:882-887).
fn side_target_button(ctx: *Context, show: bool, size: f32) Error!ymui.element.Interaction {
    const id = try ctx.make_id(@src(), .none);
    const hit = try ymui.element.interact(ctx, @src(), id, .{ .tab = null });
    try ymui.element.box_open(ctx, id, .{
        .tag = "target_actions",
        .semantic = .button,
        .width = .{ .fixed = size },
        .height = .{ .fixed = size },
        .align_x = .center,
        .align_y = .center,
    });
    if (show) {
        _ = try ymui.label(ctx, @src(), Icon.more.glyph(), .{
            .icon = .more,
            .icon_size = .small,
            .color = .muted,
            .wrap = .none,
        });
    }
    ymui.element.box_end(ctx);
    if (hit.hovered) try ymui.tooltip(ctx, id, "Actions", .above);
    return hit;
}

/// Open the target menu on right-click (or button click for Oracle) without activating its row
/// (side_target_row, src/gui/app_sidebar.odin:889-903).
fn side_target_row(
    app: *App,
    ctx: *Context,
    row_hit: ymui.element.Interaction,
    btn_hit: ?ymui.element.Interaction,
    owner: u32,
    kind: sidebar_actions.SideTargetKind,
    target_id: []const u8,
    worker_kind: worker_activity.WorkerKind,
    enabled: bool,
) bool {
    if (!enabled) return false;
    const btn_clicked = if (btn_hit) |bh| bh.clicked else false;
    var right_clicked = false;
    if (row_hit.target) |target| {
        for (ctx.frame_events()) |*event| {
            if (event.data != .mouse) continue;
            const mouse = event.data.mouse;
            if (mouse.button != .right or mouse.action != .press) continue;
            if (ctx.match(event, target, @src()) != .yes) continue;
            ctx.handle(event, @src());
            right_clicked = true;
            break;
        }
    }
    if (btn_clicked or right_clicked) {
        sidebar_actions.ctxm_open_target(
            &app.side.target_menu,
            ctx,
            app.session_id(owner),
            kind,
            target_id,
            worker_kind,
            ctx.pointer,
        );
        app.side.hover_card.active = false;
        ctx.refresh(@src());
        return true;
    }
    if (btn_hit) |bh| {
        if (bh.hovered and (bh.pressed or bh.clicked)) return true;
    }
    return false;
}

/// Escape, a press outside the card or a lost focus closes the target menu
/// (src/gui/app_ctxmenu.odin:131). The right press that opened it does not.
fn target_menu_dismissed(menu: *sidebar_actions.TargetMenu, ctx: *Context) bool {
    for (ctx.frame_events()) |*event| {
        if (event.handled) continue;
        switch (event.data) {
            .key => |key| {
                if (key.action != .press or key.code != .escape) continue;
                ctx.handle(event, @src());
            },
            .mouse => |mouse| {
                if (mouse.action != .press) continue;
                const same_open_click = mouse.button == .right and
                    mouse.position.x == menu.at.x and mouse.position.y == menu.at.y;
                if (same_open_click) continue;
                if (ctx.box_of(menu.card)) |box| {
                    if (box.contains(mouse.position)) continue;
                }
                ctx.drop_presses(@src());
            },
            .focus_lost => {},
            else => continue,
        }
        menu.clear();
        ctx.refresh(@src());
        return true;
    }
    return false;
}

/// Render the open target action context menu (Copy ID / Cite / Message) when open.
fn draw_target_menu(app: *App, ctx: *Context) Error!void {
    const menu = &app.side.target_menu;
    if (!menu.open) return;
    const owner_id = menu.target.owner_id();
    const owner_idx = app.find_session(owner_id) orelse {
        menu.clear();
        return;
    };
    const is_cur = app.is_current(owner_idx);
    var live_workers: [workers.WORKERS_MAX]sidebar_actions.LiveWorker = undefined;
    var live_count: usize = 0;
    // A paused worker's menu has Resume (src/gui/app_ctxmenu.odin:155).
    var paused = false;
    const target_id = menu.target.target_id();
    if (is_cur) {
        const n = @min(app.worker_count(), workers.WORKERS_MAX);
        for (0..n) |k| {
            const idx: u32 = @intCast(k);
            if (std.mem.eql(u8, app.workers.session_id(idx), target_id)) {
                paused = app.workers.meta[idx].paused;
            }
            live_workers[live_count] = .{
                .id = app.workers.session_id(idx),
                .name = app.worker_label(idx),
                .kind = app.workers.meta[idx].kind,
                .role = app.workers.meta[idx].role,
            };
            live_count += 1;
        }
    } else {
        const range = app.side.background.range(owner_id);
        const end = @min(range.start + range.count, app.side.background.count);
        for (range.start..end) |k| {
            if (live_count >= workers.WORKERS_MAX) break;
            if (std.mem.eql(u8, app.side.background.ids[k].get(), target_id)) {
                paused = app.side.background.meta[k].paused;
            }
            live_workers[live_count] = .{
                .id = app.side.background.ids[k].get(),
                .name = app.side.background.meta[k].name.get(),
                .role = app.side.background.meta[k].role,
            };
            live_count += 1;
        }
    }
    const sessions = [_]sidebar_actions.LiveSession{.{
        .id = owner_id,
        .oracle_id = if (app.sessions.items[owner_idx].has_oracle) owner_id else "",
        .workers = live_workers[0..live_count],
    }};
    const draft_state: sidebar_actions.DraftState = .{
        .owner_is_current = is_cur,
        .keys_blocked = app.card.request_len > 0 or app.ask_open,
    };
    const resolved = sidebar_actions.side_target_resolve(&menu.target, &sessions);
    const cite_disabled = sidebar_actions.side_target_draft_reason(draft_state).len > 0;
    const ask_disabled = if (resolved) |r|
        sidebar_actions.side_target_ask_reason(&menu.target, draft_state, r.worker).len > 0
    else
        true;

    if (target_menu_dismissed(menu, ctx)) return;
    // The card opens at the pointer and stays inside the window (src/gui/app_ctxmenu.odin:123).
    const last = if (ctx.box_of(menu.card)) |box| box else Rect{};
    const pad: f32 = 4;
    const origin: ymui.metrics.Point = .{
        .x = std.math.clamp(menu.at.x, pad, @max(ctx.metrics.size.width - last.width - pad, pad)),
        .y = std.math.clamp(menu.at.y, pad, @max(ctx.metrics.size.height - last.height - pad, pad)),
    };
    const layer = try ymui.layer_begin(ctx, @src(), .{ .origin = origin, .trap = true, .card = .{
        .tag = "target_menu",
        .direction = .column,
        .width = .fit,
        .padding = .sm,
        .fill = .surface,
        .border = .thin,
        .radius = .round,
    } });
    defer ymui.layer_end(ctx);
    menu.card = layer;

    const actions = [_]struct {
        act: sidebar_actions.TargetAction,
        label: []const u8,
        tag: []const u8,
    }{
        .{ .act = .copy_id, .label = "Copy ID", .tag = "target_copy_id" },
        .{ .act = if (cite_disabled) .cite_disabled else .cite, .label = "Cite in Main", .tag = "target_cite" },
        .{ .act = if (ask_disabled) .ask_disabled else .ask, .label = "Ask to send message…", .tag = "target_message" },
    };
    const has_model_row = menu.target.kind == .worker and
        menu.target.worker_kind == .ymir and menu.target.id != null;
    const extra_rows: usize = @intFromBool(has_model_row) + @intFromBool(paused);
    const total_rows: u8 = @intCast(actions.len + extra_rows);
    var key_enter = false;
    for (ctx.frame_events()) |*ev| {
        if (ev.handled or ev.data != .key) continue;
        const key = ev.data.key;
        if (key.action != .press or total_rows == 0) continue;
        switch (key.code) {
            .down => {
                menu.hi = if (menu.hi) |h| (h + 1) % total_rows else 0;
                ctx.handle(ev, @src());
                ctx.refresh(@src());
            },
            .up => {
                menu.hi = if (menu.hi) |h|
                    (if (h == 0) total_rows - 1 else h - 1)
                else
                    total_rows - 1;
                ctx.handle(ev, @src());
                ctx.refresh(@src());
            },
            .home => {
                menu.hi = 0;
                ctx.handle(ev, @src());
                ctx.refresh(@src());
            },
            .end => {
                menu.hi = total_rows - 1;
                ctx.handle(ev, @src());
                ctx.refresh(@src());
            },
            .enter => {
                if (menu.hi != null) {
                    key_enter = true;
                    ctx.handle(ev, @src());
                }
            },
            else => {},
        }
    }
    for (actions, 0..) |item, row_i| {
        const src = @src();
        const tip = sidebar_actions.side_target_tip(&menu.target, &sessions, draft_state, item.act);
        const hi = menu.hi != null and menu.hi.? == row_i;
        const picked = try ymui.list_item(ctx, src, item.label, .{
            .tag = item.tag,
            .selected = hi,
        }) or (key_enter and hi);
        const item_id = ymui.id.make(layer, src, .none);
        if (tip.len > 0) try ymui.tooltip(ctx, item_id, tip, .beside);
        if (picked) {
            var out_buf: [sidebar_actions.INSERT_BYTES_MAX]u8 = undefined;
            const existing = app.composer.text();
            const outcome = sidebar_actions.side_target_pick(
                &menu.target,
                &sessions,
                draft_state,
                item.act,
                existing,
                existing.len,
                app.active_worker_tab() != null,
                &out_buf,
            );
            switch (outcome) {
                .none => {},
                .copy => |copied| try ctx.copy(copied),
                .insert => |ins| {
                    app.composer.set_text(ins.text);
                    if (ins.close_worker) app.activate_worker_tab(null);
                    app.focus = .composer;
                },
            }
            menu.clear();
            ctx.refresh(@src());
            return;
        }
    }
    // A Ymir worker's "Change model…": the models level picks the worker's model.
    // reference: src/gui/app_ctxmenu.odin:154 (draw_ctx_menu) and src/i18n/i18n.odin:2112.
    if (menu.target.kind == .worker and menu.target.worker_kind == .ymir) {
        if (menu.target.id) |worker| {
            if (try ymui.list_item(ctx, @src(), "Change model…", .{ .tag = "target_model" })) {
                app.palette.open_worker_models(worker);
                if (app.intent == .none) app.intent = .palette_load;
                menu.clear();
                ctx.refresh(@src());
                return;
            }
        }
    }
    if (menu.target.kind == .worker and paused) {
        if (try ymui.list_item(ctx, @src(), "Resume", .{ .tag = "target_resume" })) {
            if (menu.target.id) |id| app.request_resume(id);
            menu.clear();
            ctx.refresh(@src());
        }
    }
}

/// Worker nesting arrow (worker_arrow_icon, src/gui/app_sidebar.odin:599-612).
/// The arrow's id: its caller places its ink on the title's capitals or on the row's middle.
fn worker_arrow_icon(ctx: *Context, sizes: Sizes) Error!ymui.Id {
    _ = try ymui.box_begin(ctx, @src(), .{
        .width = .{ .fixed = sizes.worker_arrow },
        .height = .{ .fixed = sizes.worker_arrow },
        .align_x = .center,
        .align_y = .center,
    });
    const arrow = try ymui.label(ctx, @src(), Icon.corner_down_right.glyph(), .{
        .icon = .corner_down_right,
        .icon_size = .small,
        .color = .faint,
        .wrap = .none,
    });
    ymui.box_end(ctx);
    return arrow;
}

/// Optically centered square worker badge (worker_square_icon, src/gui/app_sidebar.odin:616-625).
pub fn worker_square_icon(ctx: *Context, side: f32, color: ColorToken) Error!void {
    _ = try ymui.box_begin(ctx, @src(), .{
        .width = .{ .fixed = side },
        .height = .{ .fixed = side },
        .align_x = .center,
        .align_y = .center,
    });
    _ = try ymui.label(ctx, @src(), Icon.square.glyph(), .{
        .icon = .square,
        .icon_size = .small,
        .color = color,
        .wrap = .none,
    });
    ymui.box_end(ctx);
}

fn draw_child(
    app: *App,
    ctx: *Context,
    sizes: Sizes,
    row_width: f32,
    child: Child,
    card: bool,
) Error!void {
    const current = app.is_current(child.owner);
    const i = child.index;
    const run = if (current) app.workers.session_id(i) else app.side.background.ids[i].get();
    const bg_name = if (!current) app.side.background.meta[i].name.get() else "";
    const title = if (current) app.worker_label(i) else if (bg_name.len > 0)
        bg_name
    else if (app.find_session(run)) |s|
        app.session_title(s)
    else
        "";
    const state = if (current) app.workers.states[i] else app.side.background.states[i];
    const role: worker_activity.WorkerRole = if (current)
        app.workers.meta[i].role
    else
        app.side.background.meta[i].role;
    const needs_you = if (current) app.workers.meta[i].needs_you else app.side.background.meta[i].needs_you;
    const cleaning = if (current) app.workers.meta[i].cleanup != .none else false;
    const worker_kind: worker_activity.WorkerKind = if (current) app.workers.meta[i].kind else .ymir;

    const id = try ctx.make_id(@src(), .{ .text = run });
    const hit = try ymui.element.interact(ctx, @src(), id, .{ .tab = null });
    const menu_hit = side_target_row(app, ctx, hit, null, child.owner, .worker, run, worker_kind, true);
    if (!menu_hit and hit.clicked) {
        app.selected = child.owner;
        app.side.card_closed = id;
        if (current) {
            if (needs_you) {
                app.cleanup.open_worker(.{
                    .id = run,
                    .label = title,
                    .result = app.workers.meta[i].result.get(),
                    .project_dir = app.project_root(),
                    .needs_you = true,
                });
            } else {
                app.open_worker(i);
            }
        } else {
            app.side.pending = app.side.background.ids[i];
            app.intent = .{ .open = child.owner };
        }
        app.focus = .sidebar;
        ctx.refresh(@src());
    }
    const selected = current and if (app.active_worker_tab()) |tab|
        app.workers.index_at(tab) == i
    else
        false;
    var tag: [TAG_BYTES_MAX]u8 = undefined;
    try ymui.element.box_open(ctx, id, .{
        .tag = std.mem.print(&tag, "child_{d}_{d}", .{ child.owner, i }) catch unreachable,
        .semantic = .button,
        .width = .{ .percent = 1 },
        .height = .{ .fixed = sizes.worker },
        .align_y = .center,
        .fill = if (selected) .selection else if (hit.hovered) .hover else .none,
        .radius = .round,
        .clip_x = true,
    });
    const indent_depth = @min(child.depth, WORKER_INDENT_DEPTH_MAX);
    const depth_indent = @as(f32, @floatFromInt(indent_depth)) * sizes.worker_indent;
    try space(ctx, @src(), sizes.worker_left + depth_indent + if (card) sizes.card_indent else 0);
    // User layout (issue #8979): the arrow takes the middle of the whole two-line row, and the
    // name, the time and the state line sit in a column right of it.
    const arrow = try worker_arrow_icon(ctx, sizes);
    ctx.center_icon_ink(arrow, id);
    _ = try ymui.column_begin(ctx, @src(), .{ .width = .grow, .clip_x = true });
    _ = try ymui.row_begin(ctx, @src(), .{ .width = .grow, .align_y = .center });
    const col: ColorToken = if (cleaning and state != .failed) .warning else state.color();
    // Lesson 129: default/worker/reviewer rows show no role icon before title; supervisor/oracle do.
    var extra_indent: f32 = 0;
    if (worker_activity.worker_role_icon(role)) |role_ic| {
        try side_icon(ctx, @src(), sizes.icon_tile, role_ic, col, null);
        extra_indent += sizes.icon_tile;
    }
    if (needs_you) {
        try side_icon(ctx, @src(), sizes.icon_tile, .triangle_alert, .warning, null);
        extra_indent += sizes.icon_tile;
    }
    var time_buf: [TAG_BYTES_MAX]u8 = undefined;
    const now_s = now_seconds(app);
    const took: []const u8 = if (now_s > 0) blk: {
        const started_ms = if (current)
            app.workers.meta[i].started_ms
        else
            app.side.background.meta[i].started_ms;
        const ended_ms = if (current)
            app.workers.meta[i].ended_ms
        else
            app.side.background.meta[i].ended_ms;
        if (state == .running and started_ms > 0) {
            break :blk elapsed_short(now_s - @divTrunc(started_ms, 1000), &time_buf);
        }
        if (state != .running and ended_ms > 0) {
            break :blk age_short(now_s - @divTrunc(ended_ms, 1000), &time_buf);
        }
        break :blk "";
    } else "";
    const inset = if (card and ctx.metrics.unit == .pixel) sizes.card_pad * 2 else 0;
    const row_left = sizes.worker_left + depth_indent + if (card) sizes.card_indent else 0;
    const left_used = row_left + sizes.worker_arrow + extra_indent + sizes.worker_title_left;
    const time_w = if (took.len > 0) ctx.text_size(.small, took).width else 0;
    const title_room = @max(0, row_width - inset - left_used - sizes.row_right - time_w);
    const raw_title = if (title.len > 0) title else "Unnamed worker";
    var title_buf: [TEXT_BYTES_MAX]u8 = undefined;
    const shown_title = fit_text(ctx, .small, raw_title, title_room, &title_buf);
    try space(ctx, @src(), sizes.worker_title_left);
    _ = try ymui.box_begin(ctx, @src(), .{ .width = .grow, .clip_x = true });
    _ = try ymui.label(ctx, @src(), shown_title, .{
        .role = .small,
        .color = if (selected or hit.hovered) .strong else .muted,
        .wrap = .none,
    });
    ymui.box_end(ctx);
    if (took.len > 0) {
        _ = try ymui.label(ctx, @src(), took, .{ .role = .small, .color = .faint, .wrap = .none });
    }
    ymui.row_end(ctx);

    // Second line: status, plan progress hover, and verified diff counts via sidebar_detail.
    const snap = if (current) app.workers.snapshot(i) else worker_activity.Snapshot{
        .state = state,
        .role = role,
        .needs_you = needs_you,
        .paused = app.side.background.meta[i].paused,
    };
    // Verified Git worktree counts from the host win; otherwise recorded transcript counts show.
    const host_ready = current and app.workers.meta[i].diff_ready;
    const live = if (current and !host_ready) app.worker_diff.shown(run) else null;
    const counts: sidebar_detail.DiffCounts = if (live) |transcript| transcript else if (current) .{
        .added = app.workers.meta[i].diff_add,
        .deleted = app.workers.meta[i].diff_del,
        .ready = app.workers.meta[i].diff_ready,
        .pending = app.workers.meta[i].diff_pending,
        .shared = app.workers.meta[i].diff_shared,
    } else .{
        .added = app.side.background.meta[i].diff_add,
        .deleted = app.side.background.meta[i].diff_del,
        .ready = app.side.background.meta[i].diff_ready,
    };
    var prog_buf: [256]u8 = undefined;
    const progress_text: []const u8 = if (current) blk: {
        var owned_buf: [16]i64 = undefined;
        const owned = app.plan.owned_plans_for(run, &owned_buf);
        const own_plan = if (owned.active > 0) owned.active else app.workers.own_plans[i];
        const plan_id = app.workers.plans[i];
        const plan_step = app.workers.plan_steps[i];
        if (plan_id != 0 or own_plan != 0) {
            try app.plan.request_read(app.gpa, app.project_root(), false);
        }
        const computed = plan_view.worker_progress_text_buf(
            &app.plan,
            plan_id,
            plan_step,
            own_plan,
            run,
            &prog_buf,
        );
        break :blk if (computed.len > 0) computed else app.workers.meta[i].plan_summary.get();
    } else "";
    const col_width = @max(0, row_width - inset - row_left - sizes.worker_arrow - sizes.row_right);
    try sidebar_detail.draw(
        ctx,
        snap,
        counts,
        progress_text,
        col,
        extra_indent + sizes.worker_title_left,
        app.spacing.pixels(&ctx.metrics, .run),
        col_width,
    );
    ymui.column_end(ctx);
    try space(ctx, @src(), sizes.row_right);
    ymui.box_end(ctx);

    // Record hover target for deferred rendering in `sidebar_post` (above other columns).
    if (!hit.hovered and app.side.card_closed == id) app.side.card_closed = .none;
    const card_shown = app.side.card_closed != id;
    if (card_shown and hit.hovered and !hit.pressed and !app.side.drag.dragging) {
        if (ctx.box_of(id)) |row| {
            app.side.hover_card = .{
                .active = true,
                .kind = .worker,
                .row = row,
                .owner = child.owner,
                .worker_index = i,
            };
        }
    }
}

/// Draw a `/btw` or Oracle child conversation row (draw_btw, src/gui/app_sidebar.odin:909-960).
fn draw_btw(app: *App, ctx: *Context, sizes: Sizes, btw: SideChild, card: bool) Error!void {
    const owner = btw.owner;
    const session_id = app.session_id(owner);
    const id = try ctx.make_id(@src(), .{ .text = session_id });
    const hit = try ymui.element.interact(ctx, @src(), id, .{ .tab = null });
    const key_tag = if (btw.oracle) "oracle_row" else "btw_row";
    try ymui.element.box_open(ctx, id, .{
        .tag = key_tag,
        .semantic = .button,
        .width = .{ .percent = 1 },
        .height = .{ .fixed = sizes.row },
        .align_y = .center,
        .fill = if (hit.hovered) .hover else .none,
        .radius = .round,
        .clip_x = true,
    });
    const st = row_status(app, owner);
    const color = status_color(st);
    if (!btw.oracle) {
        try space(ctx, @src(), sizes.worker_left + if (card) sizes.card_indent else 0);
        const arrow = try worker_arrow_icon(ctx, sizes);
        try side_icon(ctx, @src(), sizes.icon_tile, .diamond, color, null);
        try space(ctx, @src(), sizes.worker_title_left);
        const btw_title = try ymui.label(ctx, @src(), "/btw", .{
            .role = .small,
            .color = if (hit.hovered) .strong else .muted,
            .wrap = .none,
        });
        ctx.align_icon_to_capital(arrow, btw_title);
    } else {
        try space(ctx, @src(), sizes.worker_left + sizes.worker_arrow + if (card) sizes.card_indent else 0);
        try side_icon(ctx, @src(), sizes.worker_arrow, .circle, color, null);
        try space(ctx, @src(), sizes.worker_title_left);
        _ = try ymui.box_begin(ctx, @src(), .{ .width = .grow, .clip_x = true });
        _ = try ymui.label(ctx, @src(), "Oracle", .{
            .role = .small,
            .color = if (hit.hovered) .strong else .muted,
            .wrap = .none,
        });
        ymui.box_end(ctx);
        const btn_hit = try side_target_button(ctx, hit.hovered, sizes.icon_tile + 2);
        _ = side_target_row(app, ctx, hit, btn_hit, owner, .oracle, session_id, .ymir, true);
        if (hit.hovered and !hit.pressed and !app.side.drag.dragging) {
            if (ctx.box_of(id)) |row| {
                app.side.hover_card = .{
                    .active = true,
                    .kind = .oracle,
                    .row = row,
                    .owner = owner,
                };
            }
        }
    }
    try space(ctx, @src(), sizes.row_right);
    ymui.element.box_end(ctx);
}

fn session_menu(app: *App, ctx: *Context, hit: ymui.element.Interaction, index: u32) Error!void {
    if (hit.target) |target| for (ctx.frame_events()) |*event| {
        if (event.handled or event.data != .mouse) continue;
        const mouse = event.data.mouse;
        if (mouse.button != .right or mouse.action != .press) continue;
        if (ctx.match(event, target, @src()) != .yes) continue;
        ctx.handle(event, @src());
        app.diff.launcher = .closed;
        const sid = app.session_id(index);
        const cwd = project_key(app, app.sessions.items[index].project);
        const held = app.is_current(index) or app.session_status(index) == .running;
        app.side.ctx_menu.open_row(sid, cwd, mouse.position, held);
        ctx.refresh(@src());
    };
    if (app.diff.launcher != .session or app.launcher_button != hit.id) return;
    try draw_session_menu_card(app, ctx, index, null);
}

/// Takes project cwd off the sidebar and the ⌘N jumps, with an Undo toast; the open project
/// stays (src/gui/app_state.odin:207-216). ⌘O adds it back.
pub fn hide_project(app: *App, cwd: []const u8, now_ms: u64) std.mem.Allocator.Error!void {
    const projects = &app.ui_state.projects;
    if (std.mem.eql(u8, cwd, app.project_root())) return;
    if (!state_file.is_pinned(projects.items, cwd)) return;
    var at: u32 = 0;
    for (projects.items, 0..) |p, i| {
        if (std.mem.eql(u8, p, cwd)) at = @intCast(i);
    }
    // i18n.T.toast_hidden: "Hidden project %s"; push_undo clips a long name.
    const prefix = "Hidden project ";
    var text_buffer: [toasts_file.TEXT_BYTES_MAX]u8 = undefined;
    const base = std.fs.path.basename(cwd);
    const base_len = @min(base.len, text_buffer.len - prefix.len);
    @memcpy(text_buffer[0..prefix.len], prefix);
    @memcpy(text_buffer[prefix.len..][0..base_len], base[0..base_len]);
    const text = text_buffer[0 .. prefix.len + base_len];
    // The toast keeps its own copy: toggle_pin frees cwd when cwd is the list's item.
    app.toasts.push_undo(text, .unhide_project, cwd, "", at, now_ms);
    _ = try state_file.toggle_pin(app.gpa, projects, cwd);
}

fn find_project_by_key(app: *const App, key: []const u8) ?u8 {
    for (0..app.side.project_count) |pi| {
        const p: u8 = @intCast(pi);
        if (std.mem.eql(u8, project_key(app, p), key)) return p;
    }
    return null;
}

/// Draws and dispatches the sidebar right-click context menu (`ctx_menu.CtxMenu`).
fn draw_ctx_menu(app: *App, ctx: *Context) Error!void {
    const menu = &app.side.ctx_menu;
    if (!menu.open) return;
    var items_buf: [ctx_menu_file.ROWS_MAX]ctx_menu_file.MenuItem = undefined;
    var hidden_buf: [64]u8 = undefined;
    var cleanup_buf: [64]u8 = undefined;
    var blocked_buf: [@import("Rebuild.zig").NOTE_BYTES_MAX]u8 = undefined;
    const items: []const ctx_menu_file.MenuItem = switch (menu.kind) {
        .session => blk: {
            const idx = app.find_session(menu.path()) orelse {
                menu.close();
                return;
            };
            const sid = app.session_id(idx);
            const is_cur = app.is_current(idx);
            const is_open = is_cur or app.find_open(sid) != null;
            const pinned = session_pinned(app, idx);
            break :blk menu.session_rows(.{
                .is_current = is_cur,
                .is_open = is_open,
                .has_workers = ctx.metrics.unit == .pixel and app.listed_worker_count(idx) > 0,
                .turn_running = app.turn_runs(idx),
                .is_listed_current = is_cur,
                .pinned = pinned,
                .dev_blocked = app.rebuild.blocked(&blocked_buf),
            }, &items_buf);
        },
        .project => blk: {
            const p_idx = find_project_by_key(app, menu.cwd()) orelse {
                menu.close();
                return;
            };
            const pkey = project_key(app, p_idx);
            const pinned = app.side.projects[p_idx].pinned or
                state_file.is_pinned(app.ui_state.pinned_projects.items, pkey);
            var hidden_count: u32 = 0;
            for (app.sessions.items, 0..) |entry, si| {
                if (entry.project != p_idx) continue;
                const sid = app.session_id(@intCast(si));
                if (state_file.is_pinned(app.ui_state.hidden_sessions.items, sid)) {
                    hidden_count += 1;
                }
            }
            var cleanup_count: u32 = 0;
            if (p_idx == current_project(app)) {
                for (0..app.workers.count) |wi| {
                    if (app.workers.meta[wi].needs_you) cleanup_count += 1;
                }
            }
            break :blk ctx_menu_file.CtxMenu.project_rows(.{
                .pinned = pinned,
                .is_current_dir = p_idx == 0,
                .hidden_count = hidden_count,
                .cleanup_waiting = cleanup_count,
            }, &items_buf, &hidden_buf, &cleanup_buf);
        },
        else => {
            menu.close();
            return;
        },
    };

    const raw_target = if (menu.kind == .project) menu.cwd() else menu.path();
    var target_path_buf: [ctx_menu_file.TEXT_BYTES_MAX]u8 = undefined;
    const target_path_len = raw_target.len;
    @memcpy(target_path_buf[0..target_path_len], raw_target);
    const target_path = target_path_buf[0..target_path_len];

    const chosen = menu.take_input(ctx, items, false) orelse try menu.draw(ctx, items);
    const action = chosen orelse return;

    switch (action) {
        .rename_session => {
            if (app.find_session(target_path)) |idx| rename_start(app, ctx, idx);
        },
        .mark_unread => {
            if (app.find_session(target_path)) |idx| {
                mark_unread(app, idx);
                ctx.refresh(@src());
            }
        },
        .dismiss_workers => {
            if (app.find_session(target_path)) |idx| {
                app.dismiss_workers(idx) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.TooManyWorkers => app.composer.set_notice(
                        .info,
                        "Worker list is full",
                        .{},
                    ),
                };
                ctx.refresh(@src());
            }
        },
        .stop_turn => {
            if (app.find_session(target_path)) |idx| {
                app.stop_turn(idx, ctx.now_ms);
                ctx.refresh(@src());
            }
        },
        .close_session => {
            _ = app.close_session(target_path, true, ctx.now_ms);
            ctx.refresh(@src());
        },
        .end_session => {
            if (app.find_session(target_path)) |idx| {
                app.request_end(idx);
                ctx.refresh(@src());
            }
        },
        .copy_session_id => {
            try ctx.copy(target_path);
            ctx.refresh(@src());
        },
        .reveal_finder => {
            // Copy path as non-destructive fallback when host reveal is not wired.
            try ctx.copy(target_path);
            ctx.refresh(@src());
        },
        .toggle_pin_session => {
            if (app.find_session(target_path)) |idx| {
                try toggle_pin_session(app, idx);
                ctx.refresh(@src());
            }
        },
        .hide_session => {
            if (app.find_session(target_path)) |idx| {
                if (!app.is_current(idx)) {
                    try state_file.add_pin(
                        app.gpa,
                        &app.ui_state.hidden_sessions,
                        target_path,
                    );
                    ctx.refresh(@src());
                }
            }
        },
        .trash_session => {
            if (app.find_session(target_path)) |idx| {
                if (!app.is_current(idx)) {
                    try state_file.add_pin(
                        app.gpa,
                        &app.ui_state.hidden_sessions,
                        target_path,
                    );
                    ctx.refresh(@src());
                }
            }
        },
        .rebuild_reload => {
            app.rebuild.start(&app.composer, ctx.now_ms);
            ctx.refresh(@src());
        },
        .new_session_here => {
            if (find_project_by_key(app, target_path)) |group| {
                try new_session_in(app, group);
            } else {
                app.intent = .create;
                app.focus = .composer;
            }
            ctx.refresh(@src());
        },
        .copy_project_path => {
            try ctx.copy(target_path);
            ctx.refresh(@src());
        },
        .toggle_pin_project => {
            if (find_project_by_key(app, target_path)) |p_idx| {
                app.side.projects[p_idx].pinned = !app.side.projects[p_idx].pinned;
                _ = try state_file.toggle_pin(
                    app.gpa,
                    &app.ui_state.pinned_projects,
                    target_path,
                );
                ctx.refresh(@src());
            }
        },
        .hide_project => {
            try hide_project(app, target_path, ctx.now_ms);
            ctx.refresh(@src());
        },
        .show_hidden_sessions => {
            if (find_project_by_key(app, target_path)) |p_idx| {
                var i: usize = 0;
                while (i < app.ui_state.hidden_sessions.items.len) {
                    const sid = app.ui_state.hidden_sessions.items[i];
                    if (app.find_session(sid)) |idx| {
                        if (app.sessions.items[idx].project == p_idx) {
                            app.gpa.free(app.ui_state.hidden_sessions.orderedRemove(i));
                            continue;
                        }
                    }
                    i += 1;
                }
                ctx.refresh(@src());
            }
        },
        .worker_cleanup => {
            const CleanupDialog = @import("CleanupDialog.zig");
            var buf: [workers.WORKERS_MAX]CleanupDialog.WorkerInput = undefined;
            var n: usize = 0;
            for (0..app.workers.count) |wi| {
                const idx: u32 = @intCast(wi);
                if (!app.workers.meta[wi].needs_you) continue;
                buf[n] = .{
                    .id = app.workers.session_id(idx),
                    .label = app.worker_label(idx),
                    .result = app.workers.meta[wi].result.get(),
                    .project_dir = target_path,
                    .needs_you = true,
                };
                n += 1;
            }
            if (n > 0) {
                app.cleanup.open_project(buf[0..n], target_path);
                ctx.refresh(@src());
            }
        },
        else => {},
    }
}

pub fn draw_session_menu_card(
    app: *App,
    ctx: *Context,
    index: u32,
    origin: ?ymui.metrics.Point,
) Error!void {
    const can_dismiss = ctx.metrics.unit == .pixel and app.listed_worker_count(index) != 0;
    const width = @min(ctx.metrics.size.width, 8 * ctx.metrics.line);
    const menu = try ymui.layer_begin(ctx, @src(), .{
        .origin = origin,
        .trap = true,
        .card = .{
            .tag = "view_menu",
            .direction = .column,
            .width = if (can_dismiss) .{ .fixed = width } else .fit,
            .padding = .sm,
            .fill = .surface,
            .border = .thin,
            .radius = .round,
        },
    });
    defer ymui.layer_end(ctx);
    if (app.turn_runs(index)) {
        if (try ymui.list_item(ctx, @src(), "Stop turn", .{ .tag = "session_stop_turn" })) {
            app.diff.launcher = .closed;
            app.stop_turn(index, ctx.now_ms);
            ctx.refresh(@src());
            return;
        }
    }
    if (app.is_current(index) or app.find_open(app.session_id(index)) != null) {
        if (try ymui.list_item(ctx, @src(), "Close session", .{ .tag = "session_close" })) {
            app.diff.launcher = .closed;
            _ = app.close_session(app.session_id(index), true, ctx.now_ms);
            ctx.refresh(@src());
            return;
        }
    }
    // End session (src/gui/app_ctxmenu.odin:203): open in this window, or held by a runner; the
    // wire lists only a running one as held.
    if (app.is_current(index) or app.session_status(index) == .running) {
        if (try ymui.list_item(ctx, @src(), "End session", .{ .tag = "session_end" })) {
            app.diff.launcher = .closed;
            app.request_end(index);
            ctx.refresh(@src());
            return;
        }
    }
    if (try ymui.list_item(ctx, @src(), "Rename", .{ .tag = "session_rename" })) {
        app.diff.launcher = .closed;
        rename_start(app, ctx, index);
        return;
    }
    if (!app.is_current(index)) {
        if (try ymui.list_item(ctx, @src(), "Mark unread", .{ .tag = "session_mark_unread" })) {
            app.diff.launcher = .closed;
            mark_unread(app, index);
            ctx.refresh(@src());
            return;
        }
    }
    if (try ymui.list_item(ctx, @src(), "Copy ID", .{ .tag = "session_copy_id" })) {
        try ctx.copy(app.session_id(index));
        app.diff.launcher = .closed;
        ctx.refresh(@src());
        return;
    }
    if (!can_dismiss) return;
    const source = @src();
    const dismiss = try ymui.list_item(ctx, source, "Dismiss workers", .{
        .tag = "session_dismiss_workers",
        .tab_index = 1,
    });
    const id = ymui.id.make(menu, source, .none);
    const tip = "Remove this session's workers from the sidebar and close their tabs";
    try ymui.tooltip(ctx, id, tip, .beside);
    if (dismiss) {
        app.dismiss_workers(index) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooManyWorkers => app.composer.set_notice(.info, "Worker list is full", .{}),
        };
        app.diff.launcher = .closed;
        ctx.refresh(@src());
    }
}

/// "Show N more" under a project's rows, and "Show less" once it shows more.
fn draw_more(app: *App, ctx: *Context, sizes: Sizes, more: More, card: bool) Error!void {
    const shown_ptr: *u32 = if (more.loose)
        &app.side.loose_shown
    else
        &app.side.projects[more.project].shown;
    _ = try ymui.row_begin(ctx, @src(), .{
        .key = .{ .number = if (more.loose) PROJECTS_MAX else more.project },
        .width = .{ .percent = 1 },
        .height = .{ .fixed = sizes.more },
        .gap = .xs,
        .align_y = .center,
    });
    try space(ctx, @src(), sizes.more_left + if (card) sizes.card_indent else 0);
    if (more.count > 0) {
        var text_buffer: [TAG_BYTES_MAX]u8 = undefined;
        const text = std.mem.print(&text_buffer, "Show {d} more", .{more.count}) catch unreachable;
        if (try link(ctx, @src(), text, "show_more")) {
            shown_ptr.* = (if (shown_ptr.* > 0) shown_ptr.* else PROJECT_ROWS) +| PROJECT_MORE;
            ctx.refresh(@src());
        }
    } else if (more.next_page) {
        if (try link(ctx, @src(), "Show more", "show_more")) {
            if (app.intent == .none) app.intent = .more_sessions;
        }
    }
    if (shown_ptr.* > 0) {
        if (try link(ctx, @src(), "Show less", "show_less")) {
            shown_ptr.* = 0;
            ctx.refresh(@src());
        }
    }
    ymui.row_end(ctx);
}

/// A small text button. True on a click.
fn link(ctx: *Context, src: SourceLocation, text: []const u8, tag: []const u8) Error!bool {
    const id = try ctx.make_id(src, .none);
    const hit = try ymui.element.interact(ctx, src, id, .{ .tab = null });
    try ymui.element.box_open(ctx, id, .{
        .tag = tag,
        .semantic = .button,
        .padding = if (ctx.metrics.unit == .cell) .none else .xs,
        .fill = if (hit.hovered) .raised else .none,
        .radius = .round,
        .align_y = .center,
    });
    const color: ColorToken = if (hit.hovered) .strong else .muted;
    _ = try ymui.label(ctx, src, text, .{ .role = .small, .color = color, .wrap = .none });
    ymui.element.box_end(ctx);
    return hit.fired();
}

/// A square button `size` wide with an icon in its middle and an optional hover tooltip.
fn icon_button_tip(
    ctx: *Context,
    src: SourceLocation,
    icon: Icon,
    size: f32,
    tag: []const u8,
    tip: []const u8,
) Error!bool {
    assert(icon != .none);
    const id = try ctx.make_id(src, .none);
    const hit = try ymui.element.interact(ctx, src, id, .{ .tab = null });
    try icon_button_box(ctx, src, id, hit, .{ .icon = icon, .size = size, .tag = tag, .tip = tip });
    return hit.fired();
}

const IconButton = struct {
    icon: Icon,
    size: f32,
    tag: []const u8,
    tip: []const u8,
};

/// Draws the icon button whose input `hit` was read before its row's.
fn icon_button_box(
    ctx: *Context,
    src: SourceLocation,
    id: ymui.Id,
    hit: ymui.element.Interaction,
    button: IconButton,
) Error!void {
    assert(button.icon != .none);
    try ymui.element.box_open(ctx, id, .{
        .tag = button.tag,
        .semantic = .button,
        .width = .{ .fixed = button.size },
        .height = .{ .fixed = button.size },
        .fill = if (hit.hovered) .hover else .none,
        .radius = .round,
        .align_x = .center,
        .align_y = .center,
    });
    const color: ColorToken = if (hit.hovered) .strong else .muted;
    _ = try ymui.label(ctx, src, button.icon.glyph(), .{
        .icon = button.icon,
        .icon_size = .medium,
        .color = color,
        .wrap = .none,
    });
    ymui.element.box_end(ctx);
    if (hit.hovered and button.tip.len > 0) try ymui.tooltip(ctx, id, button.tip, .above);
}

/// Centered fixed-square sidebar icon tile (side_icon, src/gui/app_sidebar.odin:584-595).
/// Note: `.broom` is rendered via the unified icon tile with `.medium` size when requested.
fn side_icon(
    ctx: *Context,
    src: SourceLocation,
    side: f32,
    icon: Icon,
    color: ColorToken,
    ink_override: ?ymui.command.Rgba,
) Error!void {
    _ = try ymui.box_begin(ctx, src, .{
        .width = .{ .fixed = side },
        .height = .{ .fixed = side },
        .align_x = .center,
        .align_y = .center,
    });
    _ = try ymui.label(ctx, @src(), icon.glyph(), .{
        .icon = icon,
        .icon_size = .medium,
        .color = color,
        .ink_override = ink_override,
        .wrap = .none,
    });
    ymui.box_end(ctx);
}

/// An empty place `width` wide; none for a width of 0.
fn space(ctx: *Context, src: SourceLocation, width: f32) Error!void {
    if (width <= 0) return;
    _ = try ymui.box_begin(ctx, src, .{ .width = .{ .fixed = width } });
    ymui.box_end(ctx);
}

/// An empty line `height` high; none for a height of 0.
fn gap_box(ctx: *Context, src: SourceLocation, height: f32) Error!void {
    if (height <= 0) return;
    _ = try ymui.box_begin(ctx, src, .{ .width = .grow, .height = .{ .fixed = height } });
    ymui.box_end(ctx);
}

/// `text` when it fits in `width` in `role`, else its longest start with "…" that fits; whole
/// codepoints.
pub fn fit_text(
    ctx: *const Context,
    role: ymui.metrics.TextRole,
    text: []const u8,
    width: f32,
    buffer: []u8,
) []const u8 {
    if (ctx.text_size(role, text).width <= width) return text;
    const ellipsis = "…";
    assert(buffer.len >= ellipsis.len);
    const kept_max = @min(text.len, buffer.len - ellipsis.len);
    // The longest start that fits: a binary search over the byte count, at codepoint starts.
    var low: usize = 0;
    var high: usize = kept_max;
    var best: ?usize = null;
    for (0..64) |_| {
        if (low > high) break;
        const probe = low + (high - low) / 2;
        var middle = probe;
        while (middle > 0 and middle < text.len and text[middle] & 0xC0 == 0x80) middle -= 1;
        @memcpy(buffer[0..middle], text[0..middle]);
        @memcpy(buffer[middle..][0..ellipsis.len], ellipsis);
        if (ctx.text_size(role, buffer[0 .. middle + ellipsis.len]).width <= width) {
            best = middle;
            low = probe + 1;
        } else {
            if (middle == 0) break;
            high = middle - 1;
        }
    }
    const kept_len = best orelse return "";
    @memcpy(buffer[0..kept_len], text[0..kept_len]);
    @memcpy(buffer[kept_len..][0..ellipsis.len], ellipsis);
    return buffer[0 .. kept_len + ellipsis.len];
}

/// A row's age: "now", "5m", "3h", "2d", "4w".
pub fn age_short(seconds: i64, buffer: *[TAG_BYTES_MAX]u8) []const u8 {
    if (seconds < 60) return "now";
    const minute = 60;
    const hour = 60 * minute;
    const day = 24 * hour;
    return if (seconds < hour)
        std.mem.print(buffer, "{d}m", .{@divFloor(seconds, minute)}) catch unreachable
    else if (seconds < day)
        std.mem.print(buffer, "{d}h", .{@divFloor(seconds, hour)}) catch unreachable
    else if (seconds < 14 * day)
        std.mem.print(buffer, "{d}d", .{@divFloor(seconds, day)}) catch unreachable
    else
        std.mem.print(buffer, "{d}w", .{@divFloor(seconds, 7 * day)}) catch unreachable;
}

pub const epoch_seconds = @import("ymir_client").time.epoch_seconds;

const testing = std.testing;

// reference: src/gui/app_toasts_test.odin:28 (test_hide_project_undo)
test "sidebar: Hide project takes it off the list and Undo puts it back in place" {
    const gpa = testing.allocator;
    var app: App = .init(gpa);
    defer app.deinit();
    for ([_][]const u8{ "/a", "/b", "/c" }) |p| {
        try state_file.add_pin(gpa, &app.ui_state.projects, p);
    }
    try hide_project(&app, "/b", 100);
    try testing.expectEqual(2, app.ui_state.projects.items.len);
    try testing.expectEqual(1, app.toasts.count);
    try testing.expectEqualStrings("Hidden project b", app.toasts.list[0].text());
    // A text field has the keys: ⌘Z is its own.
    try testing.expectEqual(toasts_file.Action.none, app.toasts.undo_key(false));
    const action = app.toasts.undo_key(true);
    try testing.expectEqual(0, app.toasts.count);
    switch (action) {
        .unhide_project => |p| try app.undo_hide_project(p.cwd.slice(), p.index),
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(3, app.ui_state.projects.items.len);
    try testing.expectEqualStrings("/b", app.ui_state.projects.items[1]); // back where it was
}

// reference: src/gui/app_state.odin:209 (the open project and one not listed stay as they are)
test "sidebar: Hide project leaves the open project and an unlisted one alone" {
    const gpa = testing.allocator;
    var app: App = .init(gpa);
    defer app.deinit();
    app.set_project_root("/a");
    try state_file.add_pin(gpa, &app.ui_state.projects, "/a");
    try hide_project(&app, "/a", 100);
    try hide_project(&app, "/z", 100);
    try testing.expectEqual(1, app.ui_state.projects.items.len);
    try testing.expectEqual(0, app.toasts.count);
}

// reference: src/gui/app_sidebar.odin:191 (age_short)
test "sidebar: an RFC 3339 time in UTC to seconds, another form to null" {
    try testing.expectEqual(0, epoch_seconds("1970-01-01T00:00:00Z").?);
    try testing.expectEqual(11017 * 86400, epoch_seconds("2000-03-01T00:00:00.000Z").?);
    try testing.expectEqual(1795339445, epoch_seconds("2026-11-22T09:24:05.123Z").?);
    try testing.expectEqual(null, epoch_seconds("2026-11-22T09:24:05+01:00"));
    try testing.expectEqual(null, epoch_seconds("2026-13-22T09:24:05Z"));
    try testing.expectEqual(null, epoch_seconds(""));
}

test {
    _ = @import("sidebar_child_test.zig");
}

// reference: src/gui/app_sidebar.odin:191 (age_short)
test "sidebar: an age is now, minutes, hours, days, then weeks" {
    var buffer: [TAG_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings("now", age_short(59, &buffer));
    try testing.expectEqualStrings("3m", age_short(3 * 60 + 5, &buffer));
    try testing.expectEqualStrings("2h", age_short(2 * 3600, &buffer));
    try testing.expectEqualStrings("1d", age_short(86400, &buffer));
    try testing.expectEqualStrings("13d", age_short(14 * 86400 - 1, &buffer));
    try testing.expectEqualStrings("2w", age_short(14 * 86400, &buffer));
}

// reference: src/gui/app_sidebar.odin:202 (elapsed_short), :179 (urgency), :150 (status_label)
test "sidebar: elapsed_short, status_label and urgency follow reference ordering" {
    var buffer: [TAG_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings("<1m", elapsed_short(45, &buffer));
    try testing.expectEqualStrings("3m", elapsed_short(185, &buffer));
    try testing.expectEqualStrings("1h 5m", elapsed_short(3900, &buffer));

    try testing.expectEqualStrings("", status_label(.idle));
    try testing.expectEqualStrings("Unread", status_label(.unread));
    try testing.expectEqualStrings("Running", status_label(.running));
    try testing.expectEqualStrings("Waiting", status_label(.waiting));
    try testing.expectEqualStrings("Failed", status_label(.failed));

    try testing.expect(urgency(.waiting) > urgency(.failed));
    try testing.expect(urgency(.failed) > urgency(.running));
    try testing.expect(urgency(.running) > urgency(.unread));
    try testing.expect(urgency(.unread) > urgency(.idle));
}

// reference: src/gui/app_sidebar.odin:212 (worker_who), :217 (fmt_worker), :223 (title_prose), :239 (new_title)
test "sidebar: worker_who, fmt_worker, title_prose and new_title format labels" {
    try testing.expectEqualStrings("entry-store", worker_who("entry-store", "worker"));
    try testing.expectEqualStrings("reviewer", worker_who("", "reviewer"));

    var buf: [TEXT_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings("entry-store: Add cache", fmt_worker("entry-store", "worker", "Add cache", &buf));
    try testing.expectEqualStrings("worker", fmt_worker("", "worker", "", &buf));

    try testing.expectEqualStrings("Fix parser", title_prose("  Fix\u{00a0}parser\u{00a0} ", &buf));
    try testing.expectEqualStrings("First line", new_title("First line\nSecond line", &buf));
    try testing.expectEqualStrings("New session", new_title("   \n  ", &buf));
}

// reference: src/gui/app_sidebar.odin:410 (nest_reviews), :510 (worker_depth)
test "sidebar: nest_reviews nests explicit reviews, flattens cycles, and worker_depth counts subagents" {
    var cache: WorkerForestCache = .{};
    const inputs = [_]NestInput{
        .{ .id = "yw_a", .running = true },
        .{ .id = "yw_rev", .of = "yw_a", .running = true },
        .{ .id = "yw_cyc1", .spawn_parent = "yw_cyc2", .running = true },
        .{ .id = "yw_cyc2", .spawn_parent = "yw_cyc1", .running = true },
    };
    const tops = [_]u32{ 0, 1, 2, 3 };
    const forest = nest_reviews(&cache, &inputs, &tops, &.{}, null);
    try testing.expectEqual(@as(usize, 4), forest.len);
    // yw_rev nests under yw_a at depth 1.
    try testing.expectEqual(@as(u32, 0), forest[0].index);
    try testing.expectEqual(@as(u8, 0), forest[0].depth);
    try testing.expectEqual(@as(u32, 1), forest[1].index);
    try testing.expectEqual(@as(u8, 1), forest[1].depth);
    // Cycle members yw_cyc1 and yw_cyc2 flatten to depth 0.
    try testing.expectEqual(@as(u8, 0), forest[2].depth);
    try testing.expectEqual(@as(u8, 0), forest[3].depth);

    try testing.expectEqual(@as(u8, 0), worker_depth(.ymir, "a/session/b"));
    try testing.expectEqual(@as(u8, 2), worker_depth(.subagent, "root/session/child/session/leaf"));
}

// reference: src/agent/model.odin:233 (fail_msg is the agent's error while failed, "" otherwise:
// never the answer's words)
test "sidebar: a failed answer with no error gives no reason; its words never show" {
    const gpa = testing.allocator;
    const wire = @import("ymir_client").wire;
    var app = App.init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{.{ .id = "s1", .title = "alpha", .status = .idle }});
    try app.set_current("s1");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const json = "{\"snapshot_seq\":1,\"session\":{\"id\":\"s1\",\"status\":\"idle\"," ++
        "\"last_seq\":1},\"items\":[{\"id\":\"a\",\"kind\":\"agent_message\"," ++
        "\"status\":\"failed\",\"data\":{\"text\":\"word word word\"}}]}";
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena.allocator(), json, .{});
    try app.timeline.load(arena.allocator(), snapshot);
    sync_active_session_attention(&app);
    try testing.expect(app.sessions.items[0].failed);
    try testing.expectEqualStrings("", app.sessions.items[0].fail_msg());
}

// reference: src/gui/app_sidebar.odin:163
test "sidebar: row_reason formats Awaiting, Asked, and Failed prefixes" {
    const gpa = testing.allocator;
    var app = App.init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{
        .{ .id = "s1", .title = "alpha one", .status = .idle },
        .{ .id = "s2", .title = "beta one", .status = .idle },
        .{ .id = "s3", .title = "alpha two", .status = .idle },
    });
    app.sessions.items[0].set_waiting_prompt("Allow rm -rf build?\nrm -rf build/", false);
    app.sessions.items[1].failed = true;
    app.sessions.items[1].set_fail_msg("429 rate limit");
    app.sessions.items[2].set_waiting_prompt("Which database?", true);

    var buf: [TEXT_BYTES_MAX]u8 = undefined;
    try testing.expectEqual(RowStatus.waiting, row_status(&app, 0));
    try testing.expectEqualStrings(
        "Awaiting: Allow rm -rf build?\nrm -rf build/",
        row_reason(&app, 0, .waiting, &buf),
    );
    try testing.expectEqual(RowStatus.failed, row_status(&app, 1));
    try testing.expectEqualStrings(
        "Failed: 429 rate limit",
        row_reason(&app, 1, .failed, &buf),
    );
    try testing.expectEqual(RowStatus.waiting, row_status(&app, 2));
    try testing.expectEqualStrings(
        "Asked: Which database?",
        row_reason(&app, 2, .waiting, &buf),
    );

    var q_buf: [WAITING_PROMPT_BYTES_MAX]u8 = undefined;
    const ask_title =
        "ymir.ask_user {\"questions\":[{\"question\":\"Which database should the service use?\"," ++
        "\"header\":\"Database\",\"options\":[{\"label\":\"Postgres\",\"description\":\"\"}]}]}";
    const parsed_q = ask_first_question(ask_title, &q_buf) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("Which database should the service use?", parsed_q);
}

// reference: src/gui/app_sidebar.odin:329-337 (row_title never returns a raw session id)
test "sidebar: row_title shows New session for untitled sessions instead of raw id" {
    const gpa = testing.allocator;
    var app = App.init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{
        .{ .id = "s_f0cc0240da88be9d", .title = "", .status = .idle },
    });
    var buf: [TEXT_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings("New session", row_title(&app, 0, &buf));
}

// no reference test: row_title (src/gui/app_sidebar.odin:329-337) returns any name; builds before
// b5213d13 put the raw id in the rename field, so Enter kept the id as the session's name.
test "sidebar: row_title shows New session when the kept name is the raw session id" {
    const gpa = testing.allocator;
    var app = App.init(gpa);
    defer app.deinit();
    const id = "s_3da66f0ca17248d1";
    try app.set_sessions(&.{.{ .id = id, .title = "", .status = .idle }});
    try state_file.set_status_override(gpa, &app.ui_state.session_names, id, id);
    var buf: [TEXT_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings("New session", row_title(&app, 0, &buf));
}

// no reference test: git grep -n '760' a0301b53d -- 'src/gui/*_test.odin' finds none.
test "sidebar: narrow pixel row hides detail column to keep title readable" {
    const gpa = testing.allocator;
    var app = App.init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{
        .{ .id = "s_1", .title = "Refactor auth middleware", .status = .idle },
    });
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 760, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "Refactor") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "\"…\"") == null);
}

// no reference test: `git grep -n -i 'same name\|duplicate\|disambig' a0301b53d -- src/gui`
// finds no rule for two projects of one name; the reference header shows filepath.base(p.cwd)
// (src/gui/app_sidebar.odin:985). The user could not tell two "ymir" projects apart.
test "sidebar: two projects of one name show the end of their folders; a unique name does not" {
    const gpa = testing.allocator;
    for ([_]f32{ 1, 2 }) |scale| {
        var app = App.init(gpa);
        defer app.deinit();
        try app.set_sessions(&.{
            .{ .id = "s_1", .title = "One", .status = .idle },
            .{ .id = "s_2", .title = "Two", .status = .idle },
            .{ .id = "s_3", .title = "Three", .status = .idle },
        });
        try load_fixture(&app, .{
            .projects = &.{
                .{ .name = "ymir", .cwd = "/Users/u/projects/ymir" },
                .{ .name = "ymir", .cwd = "/Users/u/work/ymir" },
                .{ .name = "mtg_kassio_clone", .cwd = "/Users/u/projects/mtg_kassio_clone" },
            },
            .rows = &.{
                .{ .id = "s_1", .project = 0 },
                .{ .id = "s_2", .project = 1 },
                .{ .id = "s_3", .project = 2 },
            },
        });
        try testing.expectEqualStrings("projects/ymir", project_place(&app, 0));
        try testing.expectEqualStrings("work/ymir", project_place(&app, 1));
        try testing.expectEqualStrings("", project_place(&app, 2));
        const ctx = try ymui.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: ymui.testing.Testing =
            .init(gpa, .pixels(.{ .width = 1400 * scale, .height = 900 * scale }, scale));
        defer t.deinit();
        _ = try t.settle(ctx, &app);
        const drawn = t.recorded();
        try testing.expect(std.mem.find(u8, drawn, "\"projects/ymir\"") != null);
        try testing.expect(std.mem.find(u8, drawn, "\"work/ymir\"") != null);
        try testing.expect(std.mem.find(u8, drawn, "\"mtg_kassio_clone\"") != null);
        try testing.expect(std.mem.find(u8, drawn, "projects/mtg_kassio_clone") == null);
    }
}

// no reference test: the same search; a folder that ends a deeper one of its name shows whole.
test "sidebar: a folder that is the end of another folder of its name shows its whole path" {
    try testing.expectEqual(3, parts_to_differ("/a/ymir", "/b/a/ymir"));
    try testing.expectEqualStrings("/a/ymir", path_tail("/a/ymir", 3));
    // Three parts of "/b/a/ymir" reach its root: it shows whole too.
    try testing.expectEqualStrings("/b/a/ymir", path_tail("/b/a/ymir", 3));
    try testing.expectEqualStrings("a/ymir", path_tail("/b/a/ymir", 2));
}
