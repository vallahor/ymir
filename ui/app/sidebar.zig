//! The session sidebar: the search row (the Search field; the eye that lists only the open and
//! the busy sessions; open a folder; a new session), the Pinned sessions, a group per project
//! (its name and branch, its newest sessions, "Show N more", a fold), each session row with its
//! status icon, its title cut with "…" and its age, and the settings gear at the bottom. Up and
//! Down move along the drawn session rows, Enter or a click opens, `n` makes a session.
//!
//! The host serves the open project's sessions with their status and last activity. The other
//! projects, the branch, the pins and the unread marks come from a fixture (`Fixture`) until
//! the host serves them.

const std = @import("std");
const ymui = @import("ymui");
const view_key = @import("view_key.zig");
const app_file = @import("app.zig");
const markdown = @import("markdown.zig");
const workers = @import("worker_tabs.zig");
const sidebar_card = @import("sidebar_card.zig");

const Context = ymui.Context;
const ColorToken = ymui.command.ColorToken;
const Icon = ymui.command.Icon;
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
/// and the Pinned header.
pub const LINES_MAX: u32 = app_file.SESSIONS_MAX + 3 * PROJECTS_MAX +
    1 + 2 * workers.WORKERS_MAX;
/// The bytes of a cut title.
pub const TEXT_BYTES_MAX = app_file.TITLE_BYTES_MAX + "…".len;
/// The bytes of a test tag (`session_N`, `project_N`) or of a short number text.
pub const TAG_BYTES_MAX = 24;
/// The wire cursor has up to 20 time digits, a colon and a session id.
pub const CURSOR_BYTES_MAX = 21 + app_file.SESSION_ID_BYTES_MAX;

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

    /// In logical pixels at the ui scale 1.
    const PIXELS: Sizes = .{
        .search = 32,
        .icon_tile = 16,
        .worker = 48,
        .folder = 32,
        .row = 30,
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
    };

    /// In cells: one line per row, a line between two open projects.
    const CELLS: Sizes = .{
        .search = 1,
        .icon_tile = 1,
        .worker = 2,
        .folder = 1,
        .row = 1,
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

pub const Project = struct {
    name: Name = .{},
    branch: Name = .{},
    /// Folded the other way than its default (a project with no session is folded).
    toggled: bool = false,
    /// The rows it lists after "Show more"; 0: `PROJECT_ROWS`, and no "Show less".
    shown: u32 = 0,
};

/// A session's status as its row shows it: the icon's color.
pub const RowStatus = enum(u8) { idle, unread, running, interrupted };

pub const ProjectHead = struct {
    project: u8,
    folded: bool,
    /// Its sessions, for the count of a folded project.
    sessions: u32,
    /// The most urgent status of its sessions that do not show (a folded project's dot).
    status: RowStatus,
};

pub const SessionLine = struct {
    /// The session's index in `App.sessions`.
    index: u32,
    /// A pinned row names its project.
    show_project: bool,
};

pub const More = struct {
    project: u8,
    /// The sessions left out.
    count: u32,
    next_page: bool,
};

const Child = struct {
    owner: u32,
    index: u32,
};

pub const Gap = enum(u8) { folder, folded };

/// One line of the list.
pub const Line = union(enum) {
    pinned_head,
    project: ProjectHead,
    session: SessionLine,
    child: Child,
    more: More,
    gap: Gap,
};

pub const Item = struct {
    line: Line,
    /// In an open project's card.
    card: bool = false,
    /// The card's last line: the card's bottom room follows it.
    card_last: bool = false,
};

/// The sidebar's state: the projects, the filter, the list's lines and its scroll.
pub const Side = struct {
    /// Project 0 is the app's project; its name is the app's when the fixture gives none.
    projects: [PROJECTS_MAX]Project = @splat(.{}),
    project_count: u8 = 1,
    /// Only the open session and the running ones (the eye).
    active_only: bool = false,
    /// The clock of the ages, in seconds since 1970; 0: no ages.
    now_s: i64 = 0,
    /// The first line in view, and the scroll state of the wheel.
    first: u32 = 0,
    wheel_remainder: f32 = 0,
    next_bytes: [CURSOR_BYTES_MAX]u8 = undefined,
    next_len: u16 = 0,
    background: workers.Background = .{},
    folded_workers: [app_file.SESSIONS_MAX]bool = @splat(false),
    pending: ?workers.RunId = null,
    wheeled: bool = false,
    revealed: u32 = 0,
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
};

pub const RowFixture = struct {
    id: []const u8,
    project: u8 = 0,
    pinned: bool = false,
    unread: bool = false,
};

pub const FixtureError = error{ TooManyProjects, TooManyRows, UnknownSession, UnknownProject, BadTime };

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
    }
    for (fixture.rows) |row| {
        const index = app.find_session(row.id) orelse return error.UnknownSession;
        if (row.project >= side.project_count) return error.UnknownProject;
        const entry = &app.sessions.items[index];
        entry.project = row.project;
        entry.pinned = row.pinned;
        entry.unread = row.unread;
    }
}

/// A project's name: project 0 without a name of its own has the app's.
fn project_name(app: *const App, project: u8) []const u8 {
    const name = app.side.projects[project].name.get();
    if (project == 0 and name.len == 0) return app.project_name();
    return name;
}

fn row_status(app: *const App, index: u32) RowStatus {
    const entry = app.sessions.items[index];
    return switch (entry.status) {
        .running => .running,
        .interrupted => .interrupted,
        .idle => if (entry.unread and !app.is_current(index)) .unread else .idle,
    };
}

fn status_color(status: RowStatus) ColorToken {
    return switch (status) {
        .idle => .faint,
        .unread => .success,
        .running => .accent,
        .interrupted => .warning,
    };
}

/// How urgent a folded project's dot is.
fn urgency(status: RowStatus) u8 {
    return switch (status) {
        .idle => 0,
        .unread => 1,
        .running => 2,
        .interrupted => 3,
    };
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

/// The lines of the list into `app.side`: Pinned, then each project with its header, its rows
/// and "Show N more".
pub fn plan(app: *App) void {
    const side = &app.side;
    side.item_count = 0;
    const current: ?u32 = if (app.current()) |id| app.find_session(id) else null;
    const count = app.session_count();
    var pins: u32 = 0;
    for (0..count) |index_usize| {
        const index: u32 = @intCast(index_usize);
        if (!app.sessions.items[index].pinned) continue;
        if (pins == 0) side.add(.{ .line = .pinned_head });
        side.add(.{ .line = .{ .session = .{ .index = index, .show_project = true } } });
        add_children(app, index, false);
        pins += 1;
    }
    // The line before stands apart: a card, or the pinned list.
    var card = pins > 0;
    for (0..side.project_count) |project_usize| {
        const project: u8 = @intCast(project_usize);
        const state = &side.projects[project];
        var sessions: u32 = 0;
        var listable: u32 = 0;
        var holds_current = false;
        var status: RowStatus = .idle;
        for (app.sessions.items, 0..) |entry, index_usize| {
            const index: u32 = @intCast(index_usize);
            if (entry.project != project or in_live_roster(app, index, current)) continue;
            sessions += 1;
            if (entry.pinned) continue;
            if (current == index) holds_current = true;
            if (side.active_only and !kept(app, index, current)) continue;
            listable += 1;
            if (current == index) continue;
            const each = row_status(app, index);
            if (urgency(each) > urgency(status)) status = each;
        }
        if (side.active_only and listable == 0 and project != 0) continue;
        const folded = (sessions == 0 and project != 0) != state.toggled;
        const this = !folded or holds_current;
        if (side.item_count > 0) {
            side.add(.{ .line = .{ .gap = if (card or this) .folder else .folded } });
        }
        card = this;
        side.add(.{ .line = .{ .project = .{
            .project = project,
            .folded = folded,
            .sessions = sessions,
            .status = status,
        } }, .card = card });
        const limit = if (state.shown > 0) state.shown else PROJECT_ROWS;
        var seen: u32 = 0;
        var listed: u32 = 0;
        for (app.sessions.items, 0..) |entry, index_usize| {
            const index: u32 = @intCast(index_usize);
            if (entry.project != project or entry.pinned) continue;
            if (in_live_roster(app, index, current)) continue;
            if (side.active_only and !kept(app, index, current)) continue;
            seen += 1;
            const shown = if (folded)
                current == index
            else
                seen <= limit or kept(app, index, current);
            if (!shown) continue;
            listed += 1;
            side.add(.{
                .line = .{ .session = .{ .index = index, .show_project = false } },
                .card = card,
            });
            add_children(app, index, card);
        }
        const more = if (folded) 0 else listable - listed;
        const next = project == 0 and !folded and !side.active_only and
            side.next_cursor() != null and app.session_count() < app_file.SESSIONS_MAX;
        if (more > 0 or next or (!folded and state.shown > 0)) {
            side.add(.{
                .line = .{ .more = .{ .project = project, .count = more, .next_page = next } },
                .card = card,
            });
        }
        if (card) side.items[side.item_count - 1].card_last = true;
    }
}

fn add_children(app: *App, owner: u32, card: bool) void {
    if (app.side.folded_workers[owner]) return;
    const range = app.worker_rows(owner);
    for (range.start..range.start + range.count) |i| {
        if (!app.worker_listed(owner, @intCast(i))) continue;
        if (app.is_current(owner)) {
            const run = app.workers.session_id(@intCast(i));
            if (app.find_session(run)) |session| {
                if (session == owner or app.sessions.items[session].pinned) continue;
            }
        }
        app.side.add(.{
            .line = .{ .child = .{ .owner = owner, .index = @intCast(i) } },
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

/// The room the frame gives the sidebar.
pub const Frame = struct {
    width: f32,
    height: f32,
    focused: bool,
};

pub fn draw(app: *App, ctx: *Context, frame: Frame) Error!void {
    var sizes: Sizes = .of(&ctx.metrics);
    sizes.worker = app.spacing.worker_height(&ctx.metrics, sizes.worker);
    const cells = ctx.metrics.unit == .cell;
    plan(app);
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

/// The Search field, then the eye, open a folder and a new session. In the window the row has
/// the list's edges: the search icon starts where a project's folder does, and the last
/// button's icon ends where a project's chevron does.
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
        try icon_tile(ctx, @src(), sizes.icon_tile, .oct_search, color, null);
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
        if (try icon_button(ctx, @src(), eye, sizes.search, "side_active_only")) {
            app.side.active_only = !app.side.active_only;
            app.side.first = 0;
            ctx.refresh(@src());
        }
        if (try icon_button(ctx, @src(), .folder_plus, sizes.search, "side_open_folder")) {
            if (pixels) app.folder_picker_requested = true;
        }
        if (try icon_button(ctx, @src(), .square_pen, sizes.search, "side_new_session")) {
            app.intent = .create;
            app.focus = .composer;
        }
    }
    ymui.row_end(ctx);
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
    if (try icon_button(ctx, @src(), .oct_gear, button, "side_settings")) {
        app.toggle_settings_window(ctx);
    }
    ymui.row_end(ctx);
}

/// The height of a line of the list.
fn line_height(sizes: Sizes, item: Item) f32 {
    const height = switch (item.line) {
        .pinned_head, .project => sizes.folder,
        .session => sizes.row,
        .child => sizes.worker,
        .more => sizes.more,
        .gap => |gap| switch (gap) {
            .folder => sizes.folder_gap,
            .folded => sizes.folded_gap,
        },
    };
    const head = item.line == .project;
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
                .fill = .hover,
                .radius = if (ctx.metrics.unit == .pixel) .card else .round,
            });
            in_card = true;
        }
        try draw_line(app, ctx, sizes, item, frame);
        if (in_card and item.card_last) {
            if (item.line != .project) try gap_box(ctx, @src(), sizes.card_pad);
            ymui.column_end(ctx);
            in_card = false;
        }
    }
    if (in_card) ymui.column_end(ctx);
    ymui.element.box_end(ctx);
}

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
        .session => |session| try draw_session(app, ctx, sizes, session, item.card, frame),
        .child => |child| try draw_child(app, ctx, sizes, child, item.card),
        .more => |more| try draw_more(app, ctx, sizes, more, item.card),
        .gap => try gap_box(ctx, @src(), line_height(sizes, item)),
    }
}

/// A project's header: its folder, name and branch; folded: the dot of its most urgent hidden
/// session and its session count; the chevron at the right. A click folds or unfolds it.
fn draw_project(app: *App, ctx: *Context, sizes: Sizes, head: ProjectHead, card: bool) Error!void {
    const state = &app.side.projects[head.project];
    const id = try ctx.make_id(@src(), .{ .number = head.project });
    const hit = try ymui.element.interact(ctx, @src(), id, .{ .tab = null });
    if (hit.fired()) {
        state.toggled = !state.toggled;
        ctx.refresh(@src());
    }
    var tag_buffer: [TAG_BYTES_MAX]u8 = undefined;
    const tag = std.mem.print(&tag_buffer, "project_{d}", .{head.project}) catch unreachable;
    try ymui.element.box_open(ctx, id, .{
        .tag = tag,
        .semantic = .button,
        .width = .{ .percent = 1 },
        .height = .{ .fixed = sizes.folder },
        .gap = .row_gap,
        .insets = if (ctx.metrics.unit == .pixel) .{ .left = .row_gap, .right = .md } else .{},
        .fill = if (hit.hovered) .raised else .none,
        .radius = .card,
        .align_y = .center,
    });
    const folder_color: ColorToken = if (hit.hovered) .text else .muted;
    try icon_tile(ctx, @src(), sizes.icon_tile, .oct_folder, folder_color, null);
    _ = try ymui.row_begin(ctx, @src(), .{
        .width = .grow,
        .gap = .label_gap,
        .align_y = .center,
        .clip_x = true,
    });
    const name_color: ColorToken = if (card or hit.hovered) .strong else .text;
    const name = project_name(app, head.project);
    _ = try ymui.label(ctx, @src(), if (name.len > 0) name else "Sessions", .{
        .role = .bold,
        .color = name_color,
        .wrap = .none,
    });
    const branch = state.branch.get();
    if (branch.len > 0) {
        _ = try ymui.label(ctx, @src(), branch, .{
            .role = .small,
            .color = .faint,
            .wrap = .none,
        });
    }
    ymui.row_end(ctx);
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
    try icon_tile(ctx, @src(), sizes.icon_tile, chevron, .faint, null);
    ymui.element.box_end(ctx);
}

/// A session row: its status icon, its title cut with "…", a pinned row's project, its age.
/// The open row has the selection fill; the cursor shows while the sidebar has the keys.
fn draw_session(
    app: *App,
    ctx: *Context,
    sizes: Sizes,
    session: SessionLine,
    card: bool,
    frame: Frame,
) Error!void {
    const index = session.index;
    const count = app.listed_worker_count(index);
    const fold_id = try ctx.make_id(@src(), .{ .text = app.session_id(index) });
    // The fold target consumes its click before the enclosing row sees it.
    if (count > 0) {
        if ((try ymui.element.interact(ctx, @src(), fold_id, .{ .tab = null })).clicked) {
            app.side.folded_workers[index] = !app.side.folded_workers[index];
            ctx.refresh(@src());
        }
    }
    // A menu and its input belong to the session, not the slot in the latest listing.
    const id = try ctx.make_id(@src(), .{ .text = app.session_id(index) });
    const hit = try ymui.element.interact(ctx, @src(), id, .{ .tab = null });
    if (hit.clicked) {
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
    try ymui.element.box_open(ctx, id, .{
        .tag = tag,
        .width = .{ .percent = 1 },
        .height = .{ .fixed = sizes.row },
        .gap = if (ctx.metrics.unit == .pixel) .none else .md,
        .fill = fill,
        .radius = .round,
        .align_y = .center,
    });
    const left = sizes.row_left + if (card) sizes.card_indent else 0;
    try space(ctx, @src(), left);
    _ = try ymui.row_begin(ctx, @src(), .{ .width = .grow, .gap = .row_gap, .align_y = .center });
    const status = row_status(app, index);
    var icon_color = status_color(status);
    if (status == .idle and hit.hovered) icon_color = .muted;
    const tinted = current and status != .interrupted;
    if (tinted) icon_color = .focus;
    const ungrouped = project_name(app, app.sessions.items[index].project).len == 0;
    if (ctx.metrics.unit == .pixel) {
        // Lucide's pyramid in every state; only its colour marks the current session
        // (reference a0301b53d src/gui/app_sidebar.odin:135-144, 745-749).
        const ink = if (tinted) ctx.options.theme.session_current_ink else null;
        try icon_tile(ctx, @src(), sizes.icon_tile, .pyramid, icon_color, ink);
    } else if (ungrouped and current) {
        _ = try ymui.label(ctx, @src(), app_file.OPEN_MARK, .{ .color = icon_color });
    } else {
        try icon_tile(ctx, @src(), sizes.icon_tile, .pyramid, icon_color, null);
    }
    const status_text = @tagName(app.session_status(index));
    const detail_width = if (ungrouped) ctx.text_size(.small, status_text).width else sizes.age;
    // The title takes the room the icon, the project and the age leave, with a gap after
    // each box before it and before the age.
    const gap: f32 = @floatFromInt(ctx.metrics.space(.row_gap));
    const inset = if (card and ctx.metrics.unit == .pixel) sizes.card_pad * 2 else 0;
    const cell_gap = if (ctx.metrics.unit == .cell and left > 0) gap else 0;
    var room = frame.width - inset - cell_gap - left - sizes.icon_tile - 2 * gap -
        detail_width - sizes.row_right;
    var fold_buf: [TAG_BYTES_MAX]u8 = undefined;
    const arrow: Icon = if (app.side.folded_workers[index]) .chevron_right else .chevron_down;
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
        project_text = fit_text(ctx, .small, name, quarter, &project_buffer);
        if (project_text.len > 0) room -= ctx.text_size(.small, project_text).width + gap;
    }
    const title = app.session_title(index);
    var title_buffer: [TEXT_BYTES_MAX]u8 = undefined;
    const session_id = app.session_id(index);
    const title_or_id = if (app.workers.find(session_id)) |worker|
        app.worker_label(@backingInt(worker))
    else if (title.len > 0) title else session_id;
    const shown = fit_text(ctx, .medium, title_or_id, room, &title_buffer);
    _ = try ymui.box_begin(ctx, @src(), .{ .width = .grow, .clip_x = true });
    const strong = cursor or selected or status == .unread or hit.hovered;
    _ = try ymui.label(ctx, @src(), shown, .{
        .role = .medium,
        .color = if (strong) .strong else .text,
        .wrap = .none,
    });
    ymui.box_end(ctx);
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
    _ = try ymui.box_begin(ctx, @src(), .{
        .width = .{ .fixed = detail_width },
        .align_x = .end,
        .align_y = .center,
    });
    const active_s = app.sessions.items[index].active_s;
    if (ungrouped) {
        _ = try ymui.label(ctx, @src(), status_text, .{
            .role = .small,
            .color = status_color(status),
            .wrap = .none,
        });
    } else if (app.side.now_s > 0 and active_s > 0) {
        var age_buffer: [TAG_BYTES_MAX]u8 = undefined;
        const age = age_short(app.side.now_s - active_s, &age_buffer);
        _ = try ymui.label(ctx, @src(), age, .{ .role = .small, .color = .faint, .wrap = .none });
    }
    ymui.box_end(ctx);
    ymui.row_end(ctx);
    try space(ctx, @src(), sizes.row_right);
    try session_menu(app, ctx, hit, index);
    ymui.element.box_end(ctx);
}

fn draw_child(app: *App, ctx: *Context, sizes: Sizes, child: Child, card: bool) Error!void {
    const current = app.is_current(child.owner);
    const i = child.index;
    const run = if (current) app.workers.session_id(i) else app.side.background.ids[i].get();
    const title = if (current) app.worker_label(i) else if (app.find_session(run)) |s|
        app.session_title(s)
    else
        "";
    const state = if (current) app.workers.states[i] else app.side.background.states[i];
    const id = try ctx.make_id(@src(), .{ .text = run });
    const hit = try ymui.element.interact(ctx, @src(), id, .{ .tab = null });
    if (hit.clicked) {
        app.selected = child.owner;
        if (current) {
            app.open_worker(i);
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
    // The reference row (src/gui/app_sidebar.odin:855-878): the arrow and the title on the
    // first line, the status and the git counts on the second (worker_detail). A default or
    // review worker has no role icon (lesson 129); the wire has no role, no diff counts and no
    // run times, so every row is a default worker with unknown counts and no age.
    try space(ctx, @src(), sizes.worker_left + if (card) sizes.card_indent else 0);
    _ = try ymui.column_begin(ctx, @src(), .{ .width = .grow, .clip_x = true });
    _ = try ymui.row_begin(ctx, @src(), .{ .width = .grow, .align_y = .center });
    _ = try ymui.box_begin(ctx, @src(), .{
        .width = .{ .fixed = sizes.worker_arrow },
        .height = .{ .fixed = sizes.worker_arrow },
        .align_x = .center,
        .align_y = .center,
    });
    _ = try ymui.label(ctx, @src(), Icon.corner_down_right.glyph(), .{
        .icon = .corner_down_right,
        .icon_size = .small,
        .color = .faint,
        .wrap = .none,
    });
    ymui.box_end(ctx);
    try space(ctx, @src(), sizes.worker_title_left);
    _ = try ymui.label(ctx, @src(), if (title.len > 0) title else "Unnamed worker", .{
        .role = .small,
        .color = if (selected or hit.hovered) .strong else .muted,
        .wrap = .none,
    });
    ymui.row_end(ctx);
    try draw_worker_detail(ctx, sizes, state);
    ymui.column_end(ctx);
    try space(ctx, @src(), sizes.row_right);
    ymui.box_end(ctx);
    // The hovered row's card, beside the sidebar (src/gui/app_sidebar.odin:1243-1252).
    if (!hit.hovered or hit.pressed) return;
    const row = ctx.box_of(id) orelse return;
    var worker: sidebar_card.Worker = .{
        .title = if (title.len > 0) title else "Unnamed worker",
        .id = run,
        .state = state,
    };
    if (current) {
        const identity = &app.workers.identities[i];
        worker.display = identity.display_len > 0;
        if (identity.name_len) |len| worker.name = identity.name[0..len];
        worker.description = app.workers.description(i);
    }
    var identity_buffer: [sidebar_card.IDENTITY_BYTES_MAX]u8 = undefined;
    try sidebar_card.draw(
        ctx,
        row,
        sidebar_card.worker_view(worker, &identity_buffer),
        app.spacing.pixels(&ctx.metrics, .run),
        app.spacing.pixels(&ctx.metrics, .reply),
    );
}

/// The second line of a worker row (src/gui/app_sidebar_detail.odin:40-89): the status under
/// the title, the git counts at the right edge; "—" while the diff is unknown.
fn draw_worker_detail(ctx: *Context, sizes: Sizes, state: workers.State) Error!void {
    _ = try ymui.row_begin(ctx, @src(), .{ .width = .grow, .align_y = .center });
    try space(ctx, @src(), sizes.worker_arrow + sizes.worker_title_left);
    _ = try ymui.box_begin(ctx, @src(), .{ .width = .grow, .clip_x = true });
    _ = try ymui.label(ctx, @src(), state.caption(), .{
        .role = .mono,
        .type_style = .stat,
        .color = state.color(),
        .wrap = .none,
    });
    ymui.box_end(ctx);
    _ = try ymui.label(ctx, @src(), "—", .{
        .role = .mono,
        .type_style = .stat,
        .color = .muted,
        .wrap = .none,
    });
    ymui.row_end(ctx);
}

fn session_menu(app: *App, ctx: *Context, hit: ymui.element.Interaction, index: u32) Error!void {
    if (hit.target) |target| for (ctx.frame_events()) |*event| {
        if (event.data != .mouse) continue;
        const mouse = event.data.mouse;
        if (mouse.button != .right or mouse.action != .press) continue;
        if (ctx.match(event, target, @src()) != .yes) continue;
        ctx.handle(event, @src());
        app.diff.launcher = .session;
        app.launcher_button = hit.id;
        ctx.refresh(@src());
    };
    if (app.diff.launcher != .session or app.launcher_button != hit.id) return;
    try draw_session_menu_card(app, ctx, index, null);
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
    const state = &app.side.projects[more.project];
    _ = try ymui.row_begin(ctx, @src(), .{
        .key = .{ .number = more.project },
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
            state.shown = (if (state.shown > 0) state.shown else PROJECT_ROWS) +| PROJECT_MORE;
            ctx.refresh(@src());
        }
    } else if (more.next_page) {
        if (try link(ctx, @src(), "Show more", "show_more")) {
            if (app.intent == .none) app.intent = .more_sessions;
        }
    }
    if (state.shown > 0) {
        if (try link(ctx, @src(), "Show less", "show_less")) {
            state.shown = 0;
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

/// A square button `size` wide with an icon in its middle. True on a click.
fn icon_button(
    ctx: *Context,
    src: SourceLocation,
    icon: Icon,
    size: f32,
    tag: []const u8,
) Error!bool {
    assert(icon != .none);
    const id = try ctx.make_id(src, .none);
    const hit = try ymui.element.interact(ctx, src, id, .{ .tab = null });
    try ymui.element.box_open(ctx, id, .{
        .tag = tag,
        .semantic = .button,
        .width = .{ .fixed = size },
        .height = .{ .fixed = size },
        .fill = if (hit.hovered) .hover else .none,
        .radius = .round,
        .align_x = .center,
        .align_y = .center,
    });
    const color: ColorToken = if (hit.hovered) .strong else .muted;
    _ = try ymui.label(ctx, src, icon.glyph(), .{
        .icon = icon,
        .icon_size = .medium,
        .color = color,
        .wrap = .none,
    });
    ymui.element.box_end(ctx);
    return hit.fired();
}

/// A fixed column aligns labels independently of the size of the glyph.
fn icon_tile(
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

test "sidebar: an age is now, minutes, hours, days, then weeks" {
    var buffer: [TAG_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings("now", age_short(59, &buffer));
    try testing.expectEqualStrings("3m", age_short(3 * 60 + 5, &buffer));
    try testing.expectEqualStrings("2h", age_short(2 * 3600, &buffer));
    try testing.expectEqualStrings("1d", age_short(86400, &buffer));
    try testing.expectEqualStrings("13d", age_short(14 * 86400 - 1, &buffer));
    try testing.expectEqualStrings("2w", age_short(14 * 86400, &buffer));
}
