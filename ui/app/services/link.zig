//! What the app asks of the server, through the wire client: the session list, a new session,
//! the open session's subscription, settings and stats, its events into the timeline and the
//! status row, a prompt or a shell line, an interrupt, a request's answer, the palette's lists
//! and its setting writes, the files of the `@` list, and the project's grammars (their census,
//! an install with its steps, the `never` of the offer). A client's loop calls `perform` after
//! each frame and `apply` for each message it reads.

test {
    _ = @import("../pages/diff/diff_pending_test.zig");
}

const std = @import("std");
const ymir_client = @import("ymir_client");
const app_file = @import("../app.zig");
const sidebar = @import("../layouts/sidebar/sidebar.zig");
const state_file = @import("../state/state.zig");
const composer_file = @import("../pages/chat/composer/composer.zig");
const card_file = @import("../layouts/overlays/card.zig");
const palette_file = @import("../layouts/overlays/palette.zig");
const Studio = @import("../pages/workflows/Studio.zig");
const status_file = @import("../layouts/status/status.zig");
const ProviderUsage = @import("ymir_client").ProviderUsage;
const mention_file = @import("../pages/chat/composer/mention.zig");
const grammar_card_file = @import("../layouts/overlays/grammar_card.zig");
const schema_file = @import("../pages/settings/schema.zig");
const model_tools = @import("../state/model_tools.zig");
const providers_file = @import("../pages/settings/settings_providers.zig");
const plugins_file = @import("../pages/settings/settings_plugins.zig");
const SubagentDiff = @import("../pages/chat/subagents/SubagentDiff.zig");

const wire = ymir_client.wire;
const queue_link = @import("../pages/chat/composer/queue_link.zig");
const toasts_file = @import("../layouts/shell/toasts.zig");
const git_panel = @import("../pages/source_control/git_panel.zig");
const EndSession = @import("../layouts/overlays/EndSession.zig");
const Btw = @import("../pages/chat/Btw.zig");
const CleanupDialog = @import("../layouts/overlays/CleanupDialog.zig");
const subagent_tabs = @import("../pages/chat/subagents/subagent_tabs.zig");
const SnapshotJob = @import("SnapshotJob.zig");
const Allocator = std.mem.Allocator;
const Timeline = ymir_client.timeline.Timeline;
const assert = std.debug.assert;
const Client = ymir_client.Client;
const App = app_file.App;
const Change = ymir_client.timeline.Change;

/// The sessions one `project/sessions` call asks for.
pub const SESSIONS_PAGE: u32 = 200;
/// The host's messages one `read_host` pass reads before it checks READ_BUDGET_MS.
const MESSAGES_PER_PASS_MIN = 256;
/// After MESSAGES_PER_PASS_MIN, a pass reads the ready messages until this time has passed; the
/// rest wait for the next pass. About the time of the 256 deltas before it (`bench_redraw`,
/// ReleaseFast): a key press waits no longer behind a pass than behind the old fixed cap. The
/// frame gate of the pacing collapses the passes of one burst into one frame.
pub const READ_BUDGET_MS = 1;
/// The messages one pass reads at most: the lines that the client's link can hold.
const MESSAGES_PER_PASS_MAX = ymir_client.Link.LINES_MAX;
/// The paths one `x-ymir/files/find` asks for.
const FIND_LIMIT: i64 = mention_file.PATHS_MAX;
/// The project setting that hides the grammar card on open (`ask` or `never`).
pub const GRAMMAR_OFFER_KEY = "grammar_offer";

pub const Error = queue_link.Error || ymir_client.timeline.Error ||
    app_file.SessionsError || ymir_client.diff.Error ||
    @import("../pages/diff/diff_view.zig").LoadError ||
    error{ NoSnapshot, WrongSession, TooManyProjects, SystemResources };
/// The errors of a user action that end the loop's pass because the link is gone.
/// Every other failure of an action is a notice, and the app goes on.
pub const LinkError = error{ Closed, NotConnected };

/// Controls whether background RPC failures surface in the composer notice and
/// whether user-action notices show raw RPC methods or user-facing labels.
pub const NoticePolicy = composer_file.NoticePolicy;

/// Whether a failed RPC came from background sync or a direct user action.
pub const ReportClass = enum {
    background,
    user_action,
};

/// Where a failed RPC originated, so logs and notices attribute it accurately.
pub const ReportOrigin = union(enum) {
    main,
    subagent: []const u8,
    project,
};

/// Closed action identity for `report_with`: carries debug name and clean release copy.
pub const ReportAction = union(enum) {
    intent: std.meta.Tag(app_file.Intent),
    method: wire.Method,
    open_folder,
    session_details,
    open_session,
    load_diff,

    pub fn debug_name(action: ReportAction) []const u8 {
        return switch (action) {
            .intent => |tag| @tagName(tag),
            .method => |m| @tagName(m),
            .open_folder => "Open folder",
            .session_details => "session details",
            .open_session => "open",
            .load_diff => "load_diff",
        };
    }

    fn is_load_diff(action: ReportAction) bool {
        return switch (action) {
            .intent => |tag| tag == .load_diff,
            .load_diff => true,
            else => false,
        };
    }

    pub fn user_label(action: ReportAction) []const u8 {
        return switch (action) {
            .intent => |tag| intent_label(tag),
            .method => |m| method_label(m),
            .open_folder => "Open folder",
            .session_details => "Load session details",
            .open_session => "Open session",
            .load_diff => "Load changes",
        };
    }
};

/// The project of the app. `id`: the host listed the folder at `initialize`. `root`: an absolute
/// folder the host did not list; the host registers it on its first use in a call.
pub const Project = union(enum) {
    id: []const u8,
    root: []const u8,
};

/// The hex digits of a host's build id that its notice shows.
const HOST_BUILD_SHOWN = 12;

const Rosters = @FieldType(@FieldType(App, "side"), "background");
/// The rosters one session page fetches: the rows its group shows first.
const PAGE_ROSTERS_MAX = sidebar.PROJECT_ROWS;

comptime {
    std.debug.assert(PAGE_ROSTERS_MAX <= Rosters.OWNERS_MAX);
}

pub const SessionPage = struct {
    sessions: []const wire.SessionSummary,
    next: ?[]const u8 = null,
    /// The subagents/list replies; the rosters are built at install, with the dismissals.
    rosters: [PAGE_ROSTERS_MAX][]const wire.SubagentInfo = @splat(&.{}),
    received: [PAGE_ROSTERS_MAX]bool = @splat(false),
    partial: bool = false,
};

/// Fetch a complete page without touching the visible app.
pub fn fetch_sessions(
    client: *Client,
    arena: Allocator,
    project: Project,
    method: *wire.Method,
) ymir_client.client.Error!?*SessionPage {
    if (!client.serves(.@"project/sessions")) return null;
    method.* = .@"project/sessions";
    const listed = try project_sessions(client, arena, project, SESSIONS_PAGE, null);
    return fetch_rosters(client, arena, listed, method);
}

fn project_sessions(
    client: *Client,
    arena: Allocator,
    project: Project,
    limit: u32,
    before: ?[]const u8,
) ymir_client.client.Error!wire.ProjectSessionsResult {
    const params: wire.ProjectSessionsParams = switch (project) {
        .id => |id| .{ .project = id, .limit = limit, .before = before },
        .root => |root| .{ .root = root, .limit = limit, .before = before },
    };
    const listed = try client.call(arena, .@"project/sessions", params);
    if (listed.next) |next| {
        if (next.len == 0 or next.len > sidebar.CURSOR_BYTES_MAX) return error.BadMessage;
        if (before) |cursor| {
            if (std.mem.eql(u8, next, cursor)) return error.BadMessage;
        }
    }
    return listed;
}

fn fetch_rosters(
    client: *Client,
    arena: Allocator,
    listed: wire.ProjectSessionsResult,
    method: *wire.Method,
) ymir_client.client.Error!*SessionPage {
    const page = try arena.create(SessionPage);
    const sessions = listed.sessions;
    page.* = .{ .sessions = sessions, .next = listed.next };
    if (!client.serves(.@"subagents/list")) return page;
    method.* = .@"subagents/list";
    const limit = @min(sessions.len, PAGE_ROSTERS_MAX);
    for (sessions[0..limit], 0..) |summary, index| {
        const rows = client.call(
            arena,
            .@"subagents/list",
            .{ .session = summary.id },
        ) catch |err| {
            page.partial = true;
            // Do not wait for more optional replies if the transport stopped answering.
            if (err != error.Remote) break;
            continue;
        };
        page.rosters[index] = rows.subagents;
        page.received[index] = true;
    }
    return page;
}

/// The page goes to the group of the app's folder; the other groups keep their rows.
pub fn install_sessions(app: *App, page: *const SessionPage) app_file.SessionsError!void {
    try install_group(app, page, sidebar.current_project(app));
}

fn install_group(app: *App, page: *const SessionPage, group: u8) app_file.SessionsError!void {
    try app.refresh_sessions(page.sessions, group, page.next);
    drop_group_rosters(app, page);
    var partial = page.partial;
    for (page.sessions[0..@min(page.sessions.len, PAGE_ROSTERS_MAX)], 0..) |summary, index| {
        if (!page.received[index]) continue;
        const owned = filter_owner_rows(app.gpa, summary.id, page.rosters[index]);
        defer if (owned.allocated) app.gpa.free(owned.rows);
        const rows = owned.rows;
        app.note_workflows(rows);
        const view = app.view_index(summary.id);
        // A dismissed ended subagent takes no slot from a running one.
        const dismissed: *const subagent_tabs.Dismissals =
            if (view) |found| &app.views.items[found].dismissed else &.{};
        app.side.background.append(summary.id, rows, dismissed) catch {
            partial = true;
            continue;
        };
        const row = app.find_session(summary.id) orelse continue;
        if (app.is_current(row)) continue;
        if (view) |found| app.views.items[found].dismissed.load_background(rows);
    }
    if (partial) app.composer.set_notice(.info, "Subagent list is partial", .{});
}

/// The rosters of sessions with a fresh reply in `page` and of sessions no group lists any more
/// go; sessions whose roster reply was not received keep their cached rows.
fn drop_group_rosters(app: *App, page: *const SessionPage) void {
    const background = &app.side.background;
    var index: u32 = 0;
    while (index < background.owner_count) {
        const owner = background.owners[index].get();
        if (app.find_session(owner) != null and !page_received(page, owner)) {
            index += 1;
            continue;
        }
        background.remove(owner);
    }
}

fn page_received(page: *const SessionPage, id: []const u8) bool {
    const limit = @min(page.sessions.len, PAGE_ROSTERS_MAX);
    for (page.sessions[0..limit], 0..) |summary, index| {
        if (std.mem.eql(u8, summary.id, id)) return page.received[index];
    }
    return false;
}

/// The left session's subagents now: its rows in the sidebar were read when its group loaded.
/// A refused or failed list keeps those rows.
fn left_roster(
    client: *Client,
    arena: Allocator,
    id: []const u8,
) ymir_client.client.Error!?[]const wire.SubagentInfo {
    if (!client.serves(.@"subagents/list")) return null;
    const list = client.call(
        arena,
        .@"subagents/list",
        .{ .session = id },
    ) catch |err| switch (err) {
        error.Remote => return null,
        else => |other| return other,
    };
    return list.subagents;
}

/// `owner` gets `rows` in place of its old sidebar rows.
fn replace_roster(app: *App, owner: []const u8, raw_rows: []const wire.SubagentInfo) void {
    const owned = filter_owner_rows(app.gpa, owner, raw_rows);
    defer if (owned.allocated) app.gpa.free(owned.rows);
    const rows = owned.rows;
    app.note_workflows(rows);
    app.side.background.remove(owner);
    const view = app.view_index(owner);
    const dismissed: *const subagent_tabs.Dismissals =
        if (view) |found| &app.views.items[found].dismissed else &.{};
    app.side.background.append(owner, rows, dismissed) catch {
        app.composer.set_notice(.info, "Subagent list is partial", .{});
        app.side.forest_cache.invalidate();
        return;
    };
    if (view) |found| app.views.items[found].dismissed.load_background(rows);
    app.side.forest_cache.invalidate();
}

/// The first page of the project's sessions, newest first.
pub fn load_sessions(app: *App, client: *Client, arena: Allocator, project: Project) Error!void {
    var method: wire.Method = .@"project/sessions";
    const page = fetch_sessions(client, arena, project, &method) catch |err|
        return report_with(app, client, .background, .project, .{ .method = method }, err);
    if (page) |rows| try install_sessions(app, rows);
}

/// Lists local project sessions directly from `.ymir/project.db` via read-only SQLite WAL
/// (`ymir_client.local_store`) with zero `--host` daemon, populating sidebar lock state.
pub fn load_local_sessions(
    app: *App,
    io: std.Io,
    arena: Allocator,
    folder: []const u8,
) (ymir_client.local_store.ListError || app_file.SessionsError)!usize {
    const local_store = ymir_client.local_store;
    const listed = try local_store.list_sessions(arena, io, folder, .{ .kind = .user });
    const summaries = try arena.alloc(wire.SessionSummary, listed.len);
    for (listed, 0..) |entry, i| {
        summaries[i] = .{
            .id = entry.id,
            .title = entry.title,
            .parent = if (entry.parent.len > 0) .{ .session = entry.parent, .item = "" } else null,
            .status = .idle,
            .held = entry.lock.status == .held,
            .held_outside = entry.lock.status == .held,
            .events = entry.last_seq,
        };
    }
    try app.set_sessions(summaries);
    for (listed) |entry| {
        app.set_session_lock(entry.id, entry.lock);
    }
    app.side.forest_cache.invalidate();
    return listed.len;
}
/// Applies read-only WAL events from `local_store.SessionObserver` into `app`.
/// `session.db` stores the full serialized wire event envelope in `event.data`; falls back to
/// wrapping bare payload JSON when a row stores only the inner payload.
pub fn apply_local_events(
    app: *App,
    arena: Allocator,
    session_id: []const u8,
    events: []const ymir_client.local_store.StoredEvent,
) Error!bool {
    var changed = false;
    for (events) |stored| {
        const event_type = std.meta.stringToEnum(wire.EventType, stored.type) orelse continue;
        var wire_event: wire.Event = if (stored.data.len > 0) blk: {
            if (std.json.parseFromSliceLeaky(wire.Event, arena, stored.data, .{
                .ignore_unknown_fields = true,
                .allocate = .alloc_always,
            })) |parsed| {
                break :blk parsed;
            } else |_| {
                const payload = std.json.parseFromSliceLeaky(wire.Value, arena, stored.data, .{
                    .ignore_unknown_fields = true,
                    .allocate = .alloc_always,
                }) catch .null;
                break :blk .{
                    .session = session_id,
                    .seq = stored.seq,
                    .type = event_type,
                    .turn = if (stored.turn.len > 0) stored.turn else null,
                    .item = if (stored.item.len > 0) stored.item else null,
                    .data = payload,
                };
            }
        } else .{
            .session = session_id,
            .seq = stored.seq,
            .type = event_type,
            .turn = if (stored.turn.len > 0) stored.turn else null,
            .item = if (stored.item.len > 0) stored.item else null,
        };
        // Route the event to the requested session (supports Fork copies of another session's WAL).
        wire_event.session = session_id;
        wire_event.seq = stored.seq;
        const result = apply(app, arena, .{ .event = wire_event }) catch |err| switch (err) {
            error.BadData => continue,
            else => return err,
        };
        if (result == .applied) changed = true;
    }
    return changed;
}
/// session and no runner until the user opens one or picks Start (lessons 128 and 134).
/// A null path is a cancelled chooser; it does not call the host or change the app.
pub fn open_folder(app: *App, client: *Client, arena: Allocator, path: ?[]const u8) bool {
    const picked = path orelse return false;
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = ymir_client.discover.real_folder(client.io, picked, &buffer) catch |err| {
        app.composer.set_notice(.failure, "Open folder: {t}", .{err});
        return false;
    };
    if (std.mem.eql(u8, root, app.project_root()) and
        app.current() == null and !app.start_worktree.no_project)
    {
        app.start_worktree.focus_draft = true;
        return false;
    }
    open_folder_session(app, client, arena, root) catch |err| {
        report_with(app, client, .user_action, .project, .open_folder, err) catch {
            app.composer.set_notice(.failure, "Open folder: disconnected from the host", .{});
        };
    };
    return std.mem.eql(u8, root, app.project_root()) and app.current() == null;
}

/// A folder picked while the host is away joins the saved projects and the sidebar, and opens
/// the Home Hub focused on that folder so the creation screen shows immediately.
pub fn list_folder(app: *App, io: std.Io, path: []const u8) void {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = ymir_client.discover.real_folder(io, path, &buffer) catch |err| {
        app.composer.set_notice(.failure, "Open folder: {t}", .{err});
        return;
    };
    list_folder_root(app, root) catch |err|
        app.composer.set_notice(.failure, "Open folder: {t}", .{err});
}

fn list_folder_root(
    app: *App,
    root: []const u8,
) (@import("../pages/chat/composer/queue.zig").Error || error{TooManyProjects})!void {
    try state_file.seed_projects(app.gpa, &app.ui_state, app.project_root());
    try app.unhide_project(root);
    _ = try sidebar.add_project_group(app, root);
    const draft_key = try app.gpa.print("new:{s}", .{root});
    var adopted = false;
    defer if (!adopted) app.gpa.free(draft_key);
    if (!app.may_leave(draft_key)) return;
    try app.leave_session();
    if (app.new_draft_key.len != 0) try app.composer.leave(app.gpa, app.new_draft_key);
    enter_folder(app, root, draft_key);
    adopted = true;
}
fn open_folder_session(app: *App, client: *Client, arena: Allocator, root: []const u8) Error!void {
    const project: Project = .{ .root = root };
    const first = try project_sessions(client, arena, project, SESSIONS_PAGE, null);
    var method: wire.Method = .@"subagents/list";
    const page = try fetch_rosters(client, arena, first, &method);
    var left: ?[]const u8 = null;
    var left_rows: ?[]const wire.SubagentInfo = null;
    if (app.current()) |current| {
        left = try arena.dupe(u8, current);
        left_rows = try left_roster(client, arena, app.btw.parent_of(current));
    }
    const draft_key = try app.gpa.print("new:{s}", .{root});
    var adopted = false;
    defer if (!adopted) app.gpa.free(draft_key);
    if (!app.may_leave(draft_key)) return;
    if (left) |before| {
        // The left session goes on at the host; a watched queue keeps its subscription.
        try app.leave_session();
        try keep_left(app, client, before);
    }
    if (app.new_draft_key.len != 0) try app.composer.leave(app.gpa, app.new_draft_key);
    // The saved order lists the first folder, then the opened one on top
    // (src/state/state.odin:940-954, seed_projects and add_project).
    try state_file.seed_projects(app.gpa, &app.ui_state, app.project_root());
    try app.unhide_project(root);
    const group = try sidebar.add_project_group(app, root);
    try install_group(app, page, group);
    if (left) |before| if (left_rows) |rows| replace_roster(app, app.btw.parent_of(before), rows);
    client.cancel_catalog();
    cancel_session_async(client);
    enter_folder(app, root, draft_key);
    adopted = true;
}

/// The app takes `root` as its project and owns `draft_key`; the other groups stay.
fn enter_folder(app: *App, root: []const u8, draft_key: []u8) void {
    app.set_project_root(root);
    app.set_project(std.fs.path.basename(root));
    app.gpa.free(app.new_draft_key);
    app.new_draft_key = draft_key;
    app.composer.arrive(app.gpa, draft_key);
    app.side.first = 0;
    app.side.first_px = 0;
    app.side.wheeled = false;
    app.side.pending = null;
    app.draft_mode = null;
    app.start_worktree.no_project = false;
    app.start_worktree.reset_project();
    app.start_worktree.focus_draft = true;
    app.focus = .composer;
}
/// The first page of the sessions when the app starts. A failure shows as a notice and the
/// list stays empty: a host that does not serve `project/sessions` still gets a screen.
pub fn start_sessions(
    app: *App,
    client: *Client,
    arena: Allocator,
    project: Project,
) LinkError!void {
    load_sessions(app, client, arena, project) catch |err|
        return report_with(
            app,
            client,
            .background,
            .project,
            .{ .method = .@"project/sessions" },
            err,
        );
}

/// The sessions of one saved project, fetched off the frame thread at an attach.
pub const GroupFetch = struct {
    root: []const u8,
    outcome: Outcome,

    pub const Outcome = union(enum) {
        /// The folder is gone: its group is left out.
        gone,
        /// The host refused the folder as a project folder: it leaves the saved list.
        refused,
        listed: wire.ProjectSessionsResult,
        /// Another failure: a notice, or the lost link; `remote` is the host's error reply.
        failed: struct { err: ymir_client.client.Error, remote: ymir_client.client.RemoteError },
    };
};

/// The saved projects but the app's folder, copied for `fetch_project_groups`. The frame
/// thread calls it, before the attach task starts.
pub fn saved_project_roots(app: *const App, arena: Allocator) Allocator.Error![]const []const u8 {
    var roots: std.ArrayList([]const u8) = .empty;
    try roots.ensureTotalCapacity(arena, app.ui_state.projects.items.len);
    for (app.ui_state.projects.items) |root| {
        if (std.mem.eql(u8, root, app.project_root())) continue;
        roots.appendAssumeCapacity(try arena.dupe(u8, root));
    }
    return roots.items;
}

/// One `project/sessions` call for each of `roots` (src/gui/app_project_list.odin:17-31,
/// src/gui/app_subagents.odin:936-945). It does not touch the app, so the attach task calls
/// it; `install_project_groups` shows the result. A lost link ends the fetch.
pub fn fetch_project_groups(
    client: *Client,
    arena: Allocator,
    roots: []const []const u8,
) Allocator.Error![]const GroupFetch {
    if (!client.serves(.@"project/sessions")) return &.{};
    const fetched = try arena.alloc(GroupFetch, roots.len);
    for (roots, fetched, 0..) |root, *group, index| {
        group.root = root;
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        _ = ymir_client.discover.real_folder(client.io, root, &buffer) catch {
            group.outcome = .gone;
            continue;
        };
        const page = SESSIONS_PAGE;
        const listed = project_sessions(client, arena, .{ .root = root }, page, null) catch |err| {
            if (err == error.Remote and client.last_error.kind == .invalid_params) {
                group.outcome = .refused;
                continue;
            }
            group.outcome = .{ .failed = .{ .err = err, .remote = client.last_error } };
            switch (err) {
                error.Closed, error.NotConnected => return fetched[0 .. index + 1],
                else => continue,
            }
        };
        group.outcome = .{ .listed = listed };
    }
    return fetched;
}

/// Each fetched project in its own sidebar group. A folder that is gone is left out; a folder
/// the host refused as not a project folder (for example `/` or `$HOME` persisted from an
/// earlier bare launch) is pruned silently; any other failure is a notice and the rest load.
pub fn install_project_groups(app: *App, fetched: []const GroupFetch) LinkError!void {
    const action: ReportAction = .{ .method = .@"project/sessions" };
    for (fetched) |group| switch (group.outcome) {
        .gone => {},
        .refused => _ = state_file.remove_project(app.gpa, &app.ui_state, group.root),
        .failed => |failed| try report_from(
            app,
            &failed.remote,
            .background,
            .project,
            action,
            failed.err,
        ),
        .listed => |page| {
            const index = sidebar.add_project_group(app, group.root) catch |err|
                return report_from(app, &.{}, .background, .project, action, err);
            app.refresh_sessions(page.sessions, index, page.next) catch |err|
                try report_from(app, &.{}, .background, .project, action, err);
        },
    };
}

/// Read project launch settings and resolve a saved model's live display name.
pub fn load_project_draft(
    app: *App,
    client: *Client,
    arena: Allocator,
    project: Project,
) LinkError!void {
    try read_project_draft(app, client, arena, project);
    // With no model of the project or of the host, a new session starts on the last model
    // picked (src/gui/app_security.odin:26, start_model; src/session_launch/launch.odin:13-14).
    const last = app.ui_state.settings.last_model;
    if (app.status.model().len == 0 and last.len > 0) {
        app.take_setting(.{ .key = "model", .value = .{ .string = last } });
    }
    if (app.status.model().len == 0 and !app.palette.providers.loaded and
        !app.palette.providers.asked and client.serves(.@"x-ymir/providers/list"))
    {
        provider_call(app, client, arena, project, .list) catch |err| switch (err) {
            error.Closed, error.NotConnected => |fatal| return fatal,
            else => {},
        };
    }
    if (app.status.model().len == 0 or !client.serves(.@"model/list")) return;
    client.begin_catalog_params(project_catalog_params(project)) catch |err|
        return report_with(app, client, .background, .project, .{ .method = .@"model/list" }, err);
    app.palette_load.project_catalog_gen = app.palette_load.generation;
}

fn read_project_draft(
    app: *App,
    client: *Client,
    arena: Allocator,
    project: Project,
) LinkError!void {
    if (!client.serves(.@"settings/read")) return;
    const params: wire.SettingsReadParams = switch (project) {
        .id => |id| .{ .session = "", .project = id },
        .root => |root| .{ .session = "", .root = root },
    };
    const read = client.call(arena, .@"settings/read", params) catch |err| switch (err) {
        error.Remote => {
            // Older hosts route an empty session to the session lookup.
            const kind = client.last_error.kind;
            if (kind == .method_not_found or kind == .not_found) return;
            return report_with(
                app,
                client,
                .background,
                .project,
                .{ .method = .@"settings/read" },
                err,
            );
        },
        else => |other| return report_with(
            app,
            client,
            .background,
            .project,
            .{ .method = .@"settings/read" },
            other,
        ),
    };
    app.sandbox_view.clear_settings(app.gpa);
    for (read.settings) |setting| app.take_setting(setting);
    if (app.draft_mode) |mode| {
        app.status.current[status_file.MODE_SETTING] = @backingInt(mode);
    }
}

/// One line on the host when it is not of the client's build `own_build` (the app passes
/// `ymir_client.client.BUILD_ID`): its name, version and build.
pub fn host_notice(app: *App, server_info: wire.ServerInfo, own_build: []const u8) void {
    if (std.mem.eql(u8, server_info.build, own_build)) return;
    const build = server_info.build[0..@min(server_info.build.len, HOST_BUILD_SHOWN)];
    app.composer.set_notice(.info, "host: {s} {s}, build {s}; this client: build {s}", .{
        server_info.name,
        server_info.version,
        build,
        own_build,
    });
}

fn active_origin(app: *const App) ReportOrigin {
    if (app.active_subagent_tab()) |tab| return .{ .subagent = app.subagent_tab_id(tab) };
    if (app.current() != null) return .main;
    return .project;
}

fn intent_report_class(intent: app_file.Intent) ReportClass {
    return switch (intent) {
        .none,
        .older_items,
        .subagent_read,
        .subagent_poll,
        .find_files,
        .load_diff,
        .list_paths,
        .read_path,
        .find_symbols,
        .read_plan,
        .cancel_dialogs,
        .quit_pause_subagents,
        .refresh_projects,
        => .background,
        .grammars_status => |reason| if (reason == .asked) .user_action else .background,
        .open,
        .fork_session,
        .restart_session,
        .leave_late_prompt,
        .create,
        .open_hub,
        .start_chat,
        .start_worktree,
        .open_worktree,
        .submit,
        .send_prompt,
        .compact,
        .compress,
        .held_continue,
        .held_open,
        .continue_command,
        .retry_turn,
        .queue_action,
        .interrupt,
        .stop_turn,
        .respond,
        .remove_skill,
        .inject_skill,
        .palette_load,
        .write_setting,
        .set_subagent_model,
        .find_symbol_nav,
        .grammars_install,
        .grammars_never,
        .end_request,
        .end_session,
        .subagent_resume,
        .cleanup_request,
        .rename_session,
        .btw,
        .btw_leave,
        .btw_close,
        => .user_action,
    };
}

fn intent_report_origin(app: *const App, intent: app_file.Intent) ReportOrigin {
    return switch (intent) {
        .open,
        .fork_session,
        .create,
        .open_hub,
        .start_chat,
        .start_worktree,
        .open_worktree,
        .refresh_projects,
        => .project,
        .set_subagent_model => |pick| .{ .subagent = pick.subagent.get() },
        .older_items => |target| switch (target) {
            .subagent => active_origin(app),
            .session => .main,
        },
        else => active_origin(app),
    };
}

fn intent_label(tag: std.meta.Tag(app_file.Intent)) []const u8 {
    return switch (tag) {
        .none => "Background sync",
        .open => "Open session",
        .fork_session => "Fork session",
        .restart_session => "Restart session",
        .older_items => "Load history",
        .subagent_read => "Load subagent",
        .subagent_poll => "Update subagent",
        .create => "Create session",
        .open_hub => "Open Home Hub",
        .start_chat => "Start session",
        .start_worktree => "Create worktree",
        .open_worktree => "Open worktree",
        .submit, .send_prompt => "Send message",
        .compact, .compress => "Compact context",
        .held_continue, .continue_command => "Continue session",
        .held_open => "Open held mail",
        .retry_turn => "Retry message",
        .queue_action => "Update queue",
        .leave_late_prompt => "Stop the wait",
        .interrupt => "Stop run",
        .stop_turn => "Stop turn",
        .respond => "Send response",
        .remove_skill => "Remove skill",
        .inject_skill => "Add skill",
        .palette_load => "Load menu",
        .write_setting => "Update setting",
        .set_subagent_model => "Update subagent model",
        .find_files => "Find files",
        .load_diff => "Load changes",
        .list_paths => "List files",
        .read_path => "Read file",
        .find_symbols, .find_symbol_nav => "Find symbol",
        .grammars_status => "Check grammars",
        .grammars_install => "Install grammars",
        .grammars_never => "Update grammar preference",
        .end_request, .end_session => "End session",
        .read_plan => "Read plan",
        .cancel_dialogs => "Cancel dialogs",
        .quit_pause_subagents => "Pause subagents",
        .subagent_resume => "Resume subagent",
        .cleanup_request => "Clean up subagent",
        .rename_session => "Rename session",
        .refresh_projects => "Refresh projects",
        .btw => "Open side session",
        .btw_leave => "Return to main session",
        .btw_close => "Close side session",
    };
}

fn method_label(method: wire.Method) []const u8 {
    return switch (method) {
        .initialize => "Connect to host",
        .@"project/sessions" => "Load sessions",
        .@"x-ymir/sessions/find" => "Find sessions",
        .@"session/create" => "Create session",
        .@"session/close" => "End session",
        .@"session/fork" => "Open side session",
        .@"session/update" => "Rename session",
        .@"session/subscribe" => "Open session",
        .@"session/policy_log" => "Load policy log",
        .@"session/unsubscribe" => "Leave session",
        .@"session/stats" => "Load session stats",
        .@"session/read" => "Load session",
        .@"session/export" => "Export session",
        .@"session/items" => "Load history",
        .@"files/history" => "Load file history",
        .@"files/undo" => "Undo file change",
        .@"turn/start" => "Send message",
        .@"turn/interrupt" => "Stop turn",
        .@"queue/list" => "Load queue",
        .@"queue/cancel", .@"queue/update", .@"queue/clear" => "Update queue",
        .@"context/compact" => "Compact context",
        .@"command/exec" => "Run command",
        .@"command/interrupt" => "Stop command",
        .@"request/respond" => "Send response",
        .@"commands/list" => "Load commands",
        .@"skills/set" => "Update skill",
        .@"model/list" => "Load models",
        .@"settings/read" => "Load settings",
        .@"settings/write" => "Update setting",
        .@"settings/schema" => "Load settings",
        .@"vcs/diff" => "Load changes",
        .@"vcs/status" => "Load status",
        .@"fs/read" => "Read file",
        .@"x-ymir/files/find" => "List files",
        .@"x-ymir/symbols/find" => "Find symbol",
        .@"x-ymir/fs/exists" => "Check files",
        .@"x-ymir/plugin/command",
        .@"x-ymir/plugin/inspect",
        .@"x-ymir/plugin/set",
        => "Update plugin",
        .@"x-ymir/grammars/status" => "Check grammars",
        .@"x-ymir/grammars/install" => "Install grammars",
        .@"x-ymir/usage",
        .@"x-ymir/usage.summary",
        .@"x-ymir/usage.price_override",
        .@"x-ymir/usage.price_refresh",
        => "Load usage",
        .@"x-ymir/providers/list",
        .@"x-ymir/providers/key",
        .@"x-ymir/providers/signin",
        .@"x-ymir/providers/custom",
        .@"x-ymir/providers/models",
        .@"x-ymir/providers/pool",
        => "Update provider",
        .@"subagents/list" => "Load subagents",
        .@"subagents/start" => "Start subagent",
        .@"subagents/pause" => "Pause subagent",
        .@"subagents/resume" => "Resume subagent",
        .@"subagents/cancel" => "Cancel subagent",
        .@"subagents/discard" => "Discard subagent",
        .@"subagents/set_model" => "Update subagent model",
        .@"plan/read" => "Read plan",
        .@"inbox/list" => "Open held mail",
        .@"x-ymir/continuation" => "Load continuation",
        .@"x-ymir/payload" => "Load payload",
        .@"x-ymir/session/trash" => "Trash session",
        .@"x-ymir/session/untrash" => "Restore session",
        .@"x-ymir/session/reload" => "Reload session",
        .@"x-ymir/session/profile" => "Load profile",
        .@"x-ymir/sessions/open" => "Load open sessions",
        .@"x-ymir/host/summary" => "Load host summary",
        .@"x-ymir/host/shutdown" => "Stop host",
        .@"x-ymir/subagents/cleanup" => "Clean up subagent",
        .@"x-ymir/subagents/limits" => "Sync subagent limits",
        .@"x-ymir/worktree/create" => "Create worktree",
        .@"x-ymir/worktree/list" => "List worktrees",
        .@"x-ymir/worktree/branches" => "List branches",
        .@"x-ymir/worktree/remove" => "Remove worktree",
        .@"x-ymir/worktree/merge" => "Merge worktree",
        .@"x-ymir/git/panel" => "Read the repository",
        .@"x-ymir/git/action" => "Git",
        .@"x-ymir/backlog/list" => "Load requests",
    };
}

fn release_error_text(err: Error) []const u8 {
    return switch (err) {
        error.Timeout => "request timed out",
        error.OutOfMemory => "out of memory",
        error.BadMessage,
        error.BadData,
        error.NoSnapshot,
        error.WrongSession,
        => "unexpected host response",
        error.TooManyProjects => "project limit reached",
        else => @errorName(err),
    };
}

fn is_prompt(action: ReportAction) bool {
    return switch (action) {
        .intent => |tag| switch (tag) {
            .submit, .send_prompt, .queue_action => true,
            else => false,
        },
        .method => |method| method == .@"turn/start",
        .open_folder, .session_details, .open_session, .load_diff => false,
    };
}

/// The reason and the next step for a prompt that did not leave the app. The text of the
/// prompt is in the draft, in its queue row or in the hold of its session.
fn kept_prompt_text(err: Error) ?[]const u8 {
    return switch (err) {
        error.Backlog => "The server is behind with other requests. Your text is kept. " ++
            "Send it again in a moment.",
        error.CheckDelivery => "The server did not confirm an earlier prompt. " ++
            "Your text is kept. Review the earlier text above the draft, then send again.",
        error.QueueTooLarge => "The queue is full. Your text is kept. " ++
            "Remove a queued prompt, or wait until one goes.",
        error.LineTooLong, error.TooLarge => "The prompt is too large to send. " ++
            "Your text is kept. Make it shorter or remove an image.",
        error.TooMany => "The prompt has too many images. Your text is kept. " ++
            "Remove an image, then send again.",
        error.FinishEdit => "A queued prompt is open for an edit. Your text is kept. " ++
            "Save or cancel the edit first.",
        error.DraftTooLarge => "The queued prompt is too long for the draft. " ++
            "Your text is kept in the queue. Send it or remove it there.",
        error.OutOfMemory => "The app has no free memory. Your text is kept. " ++
            "Close other apps, then send again.",
        else => null,
    };
}

/// Logs the structured failure of `action` and, according to `class` and
/// `app.composer.notice_policy`, updates the composer notice. Lost link errors propagate.
pub fn report_with(
    app: *App,
    client: *const Client,
    class: ReportClass,
    origin: ReportOrigin,
    action: ReportAction,
    err: Error,
) LinkError!void {
    return report_from(app, &client.last_error, class, origin, action, err);
}

/// `report_with` for a failure that came before: `remote` is the error reply it got.
fn report_from(
    app: *App,
    remote: *const ymir_client.client.RemoteError,
    class: ReportClass,
    origin: ReportOrigin,
    action: ReportAction,
    err: Error,
) LinkError!void {
    switch (err) {
        error.Closed, error.NotConnected => |lost| return lost,
        error.QueueSessionsFull => {
            app.composer.set_notice(
                .failure,
                "All queue slots are in use. Open a queued session and recover or remove its rows.",
                .{},
            );
            return;
        },
        else => {},
    }

    const origin_kind: []const u8 = @tagName(origin);
    const origin_id: []const u8 = switch (origin) {
        .main => app.current() orelse "-",
        .subagent => |id| id,
        .project => if (app.project_root().len > 0) app.project_root() else "-",
    };
    const class_name: []const u8 = switch (class) {
        .background => "background",
        .user_action => "action",
    };
    const debug_action: []const u8 = switch (err) {
        error.Remote => if (remote.method) |called|
            @tagName(called)
        else
            action.debug_name(),
        else => action.debug_name(),
    };
    switch (err) {
        error.Remote => std.log.warn(
            "link: {s} {s} failed ({s}:{s}): {s}",
            .{ class_name, debug_action, origin_kind, origin_id, remote.message() },
        ),
        else => std.log.warn(
            "link: {s} {s} failed ({s}:{s}): {t}",
            .{ class_name, debug_action, origin_kind, origin_id, err },
        ),
    }

    // The Diff page shows the failure of its read, over the files of the last good one.
    if (action.is_load_diff()) {
        const refusal = remote.message();
        app.diff.ask_failed(if (err != error.Remote)
            release_error_text(err)
        else if (refusal.len > 0) refusal else "request refused");
        return;
    }

    const policy = app.composer.notice_policy;
    if (class == .background and policy == .release) return;
    if (class == .background and err == error.Timeout and host_silent_shown(app)) return;

    if (is_prompt(action)) if (kept_prompt_text(err)) |text| {
        app.composer.set_notice(.failure, "{s}", .{text});
        return;
    };
    const subagent_prefix: []const u8 = if (origin == .subagent) "Subagent: " else "";
    switch (policy) {
        .debug => switch (err) {
            error.Remote => app.composer.set_notice(
                .failure,
                "{s}{s} failed: {s}",
                .{ subagent_prefix, debug_action, remote.message() },
            ),
            else => |other| app.composer.set_notice(
                .failure,
                "{s}{s} failed: {t}",
                .{ subagent_prefix, action.debug_name(), other },
            ),
        },
        .release => switch (err) {
            error.Remote => {
                const msg = remote.message();
                const reason = if (msg.len > 0) msg else "request refused";
                app.composer.set_notice(
                    .failure,
                    "{s}{s} failed: {s}",
                    .{ subagent_prefix, action.user_label(), reason },
                );
            },
            else => app.composer.set_notice(
                .failure,
                "{s}{s} failed: {s}",
                .{ subagent_prefix, action.user_label(), release_error_text(err) },
            ),
        },
    }
}

/// Subscribes to `id` with a full snapshot and shows it; the session open before is left.
pub fn open(app: *App, client: *Client, arena: Allocator, id: []const u8) Error!void {
    return open_session(app, client, arena, id, .existing, .connected);
}

/// `open`; when the host does not answer in time, the open goes on without a wait and the
/// session gets its snapshot when the host answers.
fn open_or_wait(app: *App, client: *Client, arena: Allocator, id: []const u8) Error!void {
    open(app, client, arena, id) catch |err| switch (err) {
        error.Timeout => {
            show_host_silent(app);
            // The blocking subscribe replaced these at the host.
            cancel_subscribes(client, id);
            try open_sidebar(app, client, arena, id);
        },
        else => |rest| return rest,
    };
}

/// Drops the subscribes of `id` in flight: a newer one of the same session replaces them.
fn cancel_subscribes(client: *Client, id: []const u8) void {
    client.cancel_async_tag(.session_subscribe, id);
    client.cancel_async_tag(.warm_delta_sync, id);
}

pub const HOST_SILENT = "No answer from the server yet. Waiting for its answer…";
pub const HOST_GAVE_UP = "The server gave no answer. Open the session again to read it.";
pub const HISTORY_CHECK = "Reading the session history. " ++
    "Send the prompt again only if it is not there.";
/// How many times a late reply that is not a prompt's gets one more `timeout_ms`.
pub const LATE_EXTENSIONS_MAX: u8 = 4;

fn show_host_silent(app: *App) void {
    if (host_silent_shown(app)) return;
    std.log.warn("link: the host does not answer; its late replies still count", .{});
    app.composer.set_notice(.failure, HOST_SILENT, .{});
    app.composer.notice_host_silent = true;
}

fn host_silent_shown(app: *const App) bool {
    return app.composer.notice_host_silent;
}

/// The requests that keep their slot after the deadline. A prompt must not be lost or sent
/// twice: it waits until the reply or `leave_late_prompt`. The others wait up to
/// `LATE_EXTENSIONS_MAX`, and a subscribe only while its session is wanted.
fn waits_for_late_reply(
    app: *App,
    kind: ymir_client.client.AsyncKind,
    session: []const u8,
    extensions: u8,
) bool {
    return switch (kind) {
        .turn_start => true,
        .queue_list => extensions < LATE_EXTENSIONS_MAX,
        .session_subscribe, .warm_delta_sync => extensions < LATE_EXTENSIONS_MAX and
            subscribe_wanted(app, session),
        else => false,
    };
}

fn subscribe_wanted(app: *App, id: []const u8) bool {
    if (opening_wanted(app, id)) return true;
    if (subagent_subscribe_wanted(app, id)) return true;
    if (app.current()) |current| if (std.mem.eql(u8, current, id)) return true;
    const keep = @import("../state/session_views.zig").RELEASE_KEEP;
    return kept_subscribed(app, id, keep);
}

/// A send was refused because the session history was not read again: reads it now, so that
/// the user is not left without a way to send.
fn check_history(app: *App, client: *Client, arena: Allocator, err: Error) Error!void {
    if (err != error.CheckDelivery) return err;
    const q = app.local_queue() orelse return err;
    if (!q.needs_snapshot) return err;
    const id = try arena.dupe(u8, app.current() orelse return err);
    try open_sidebar(app, client, arena, id);
    app.composer.set_notice(.info, HISTORY_CHECK, .{});
}

/// Opens `id` from the sidebar. On a warm cache hit, restores the cached timeline immediately
/// with zero blocking IPC and kicks off a silent background `session/subscribe` delta sync.
/// On a cold miss, arms the 150 ms previous-frame hold and starts async `session/subscribe`.
pub fn open_sidebar(app: *App, client: *Client, arena: Allocator, id: []const u8) Error!void {
    const before = try arena.dupe(u8, app.current() orelse "");
    const same = before.len > 0 and std.mem.eql(u8, before, id);
    const needs_snapshot = if (app.queues.slot_for(id)) |slot|
        slot.queue.needs_snapshot
    else
        false;
    if (needs_snapshot) _ = app.warm_sessions.evict(id);

    if (!same and !needs_snapshot) {
        if (app.warm_sessions.take(id)) |taken_val| {
            var taken = taken_val;
            defer taken.deinit();
            try open_warm(app, client, arena, id, before, &taken);
            return;
        }
    }

    try prepare_open(app, client, arena, id);
    // The host cancels a subscribe that a second one of the same session replaces: a repeated
    // open waits for the request in flight.
    if (!client.has_async_tag(.session_subscribe, id)) {
        _ = try client.begin_subscribe(.{ .session = id, .snapshot = snapshot_mode(client) });
    }
    app.opening = .of(id);
    const now_ms: u64 = app.toasts.live_ms orelse @intCast(@max(0, app.wall_ms));
    app.warm_sessions.begin_cold_switch(if (before.len > 0) before else null, id, now_ms);
}

fn open_warm(
    app: *App,
    client: *Client,
    arena: Allocator,
    id: []const u8,
    before: []const u8,
    taken: *app_file.warm_sessions_mod.Taken,
) Error!void {
    try prepare_open(app, client, arena, id);
    const before_title = try arena.dupe(u8, current_session_title(app, before));
    const before_status = app.timeline.session_status;
    const restored_seq = taken.timeline.last_seq;

    try app.show_warm(id, &taken.timeline, taken.meta.title(), taken.meta.status);
    if (before.len > 0 and !std.mem.eql(u8, before, id)) {
        stash_warm(app, before, &taken.timeline, before_title, before_status);
    }
    app.opening = null;
    app.warm_sessions.cancel_hold();
    app.status.usage.enabled = client.serves(ymir_client.provider_usage.METHOD);
    app.queue_update = client.serves(.@"queue/update");
    app.open_details = .of(id);
    app.open_palette_due = false;
    client.cancel_catalog();
    cancel_session_async(client);
    client.set_snapshot_hydrated(null);
    if (app.local_queue()) |q| q.due = !app.turn_running() and !app.command_running();
    queue_link.show_turn_start(app, arena);
    if (before.len > 0 and !std.mem.eql(u8, before, id)) {
        try keep_left(app, client, before);
    }
    try leave_subagent(app, client, arena, null);

    const subagent_owner = app.btw.parent_of(id);
    app.subagents_refresh_due = false;
    if (app.subagents.count == 0 and app.subagents.need_you_kept == 0 and
        app.subagents.counts.more == 0 and app.subagents.counts.need_you == 0)
    {
        app.seed_subagents_from_background(subagent_owner);
    }
    app.subagents_refresh_due = true;
    open_pending_subagent(app, false);

    _ = try client.begin_warm_subscribe(.{
        .session = id,
        .after_seq = if (restored_seq > 0) restored_seq else null,
        .snapshot = if (restored_seq > 0) .none else snapshot_mode(client),
    });
    if (client.serves(.@"model/list")) try client.begin_catalog(id);
}

fn current_session_title(app: *const App, id: []const u8) []const u8 {
    if (app.find_session(id)) |index| {
        const title = app.session_title(index);
        if (title.len > 0) return title;
    }
    return app.crumb_title_bytes[0..app.crumb_title_len];
}

fn stash_warm(
    app: *App,
    id: []const u8,
    timeline: *Timeline,
    title: []const u8,
    session_status: wire.SessionStatus,
) void {
    if (id.len == 0) return;
    if (timeline.rows.len == 0 and timeline.last_seq <= 0) return;
    _ = app.warm_sessions.put(id, timeline, .{
        .title = title,
        .status = session_status,
        .last_seq = timeline.last_seq,
    }) catch |err| {
        std.log.warn("link: warm session stash failed ({s}): {t}", .{ id, err });
    };
}
fn open_session(
    app: *App,
    client: *Client,
    arena: Allocator,
    id: []const u8,
    kind: app_file.SessionKind,
    details: OpenDetails,
) Error!void {
    try prepare_open(app, client, arena, id);
    // A sidebar open that waits for its reply is no longer what the user opens.
    app.opening = null;
    app.warm_sessions.cancel_hold();
    _ = app.warm_sessions.evict(id);
    const subscribed = try client.subscribe(arena, .{
        .session = id,
        .snapshot = snapshot_mode(client),
    });
    var built: Timeline = .init(app.gpa);
    defer built.deinit();
    if (subscribed.snapshot) |snapshot| try built.load(arena, snapshot);
    try show_opened(app, client, arena, id, kind, details, subscribed, &built);
}

/// The handle a frame loop waits on: the link's, or the snapshot job's while one runs (the
/// link's lines wait for its end).
pub fn wait_handle(app: *const App, client: *const Client) ?u32 {
    if (app.snapshot_job) |*job| return job.wait_handle();
    return client.wait_handle();
}

const OpenDetails = enum { connected, background };

/// The tail opens the session; the older items come by page as the list reaches its top.
fn snapshot_mode(client: *const Client) wire.SnapshotMode {
    return if (client.serves(.@"session/items")) .auto else .full;
}

/// Before the subscribe of `id`: the dialogs of the session left are cancelled.
fn prepare_open(app: *App, client: *Client, arena: Allocator, id: []const u8) Error!void {
    if (app.current()) |before| {
        if (!std.mem.eql(u8, before, id)) {
            if (app.pending_dialog_cancels.collect_open(before, &app.timeline) > 0) {
                app.card.answered = true;
                try cancel_pending_dialogs(app, client, arena);
            }
        }
    }
    try app.reserve_session(id);
}

/// The subscribe reply of a sidebar open: a job decodes it off the UI thread, and
/// `finish_snapshot` shows the session when the job ends. A reply for a session the user no
/// longer opens lets its subscription go.
fn finish_opening(
    app: *App,
    client: *Client,
    arena: Allocator,
    request: i64,
    tag: []const u8,
) Error!bool {
    const id = try arena.dupe(u8, tag);
    if (!opening_wanted(app, id)) {
        try let_open_go(app, client, request, id);
        return false;
    }
    const line = reply_line(client, request) orelse {
        app.opening = null;
        app.side.pending = null;
        app.warm_sessions.complete_cold_switch(id);
        if (client.take_async(arena, request, .@"session/subscribe")) |_| {
            try report_with(app, client, .user_action, .main, .open_session, error.BadMessage);
        } else |err| {
            try report_with(app, client, .user_action, .main, .open_session, err);
        }
        return true;
    };
    assert(app.snapshot_job == null);
    app.snapshot_job = SnapshotJob.start(app.gpa, client.io, line, request, id) catch |err| {
        app.opening = null;
        app.side.pending = null;
        app.warm_sessions.complete_cold_switch(id);
        client.cancel_async_id(request);
        try report_with(app, client, .user_action, .main, .open_session, err);
        return true;
    };
    return false;
}

/// How `finish_snapshot` takes a job that has not ended.
const SnapshotWait = enum { poll, wait };

/// The end of a snapshot job: the session shows if the user still opens it and its reply
/// is still in the client. False: the job runs.
fn finish_snapshot(app: *App, client: *Client, arena: Allocator, wait: SnapshotWait) Error!bool {
    const job = &(app.snapshot_job orelse return false);
    switch (wait) {
        .poll => if (!try job.ended()) return false,
        .wait => {},
    }
    const request = job.request;
    const id = try arena.dupe(u8, job.session.text());
    var outcome = job.finish();
    app.snapshot_job = null;
    defer outcome.deinit();
    // A lost link dropped the reply: the next attach restores the session.
    if (reply_line(client, request) == null) {
        if (opening_wanted(app, id)) {
            app.opening = null;
            app.side.pending = null;
            app.warm_sessions.complete_cold_switch(id);
        }
        return true;
    }
    if (!opening_wanted(app, id)) {
        try let_open_go(app, client, request, id);
        return true;
    }
    app.opening = null;
    app.warm_sessions.complete_cold_switch(id);
    switch (outcome.result) {
        .ready => |*ready| {
            client.cancel_async_id(request);
            show_opened(
                app,
                client,
                arena,
                id,
                .existing,
                .background,
                ready.subscribed,
                &ready.timeline,
            ) catch |err| {
                app.side.pending = null;
                try report_with(app, client, .user_action, .main, .open_session, err);
            };
        },
        // The client decodes the error reply: `last_error` has its kind.
        .refused => {
            app.side.pending = null;
            if (client.take_async(arena, request, .@"session/subscribe")) |_| {
                try report_with(app, client, .user_action, .main, .open_session, error.BadMessage);
            } else |err| try report_with(app, client, .user_action, .main, .open_session, err);
        },
        .failed => |err| {
            app.side.pending = null;
            client.cancel_async_id(request);
            try report_with(app, client, .user_action, .main, .open_session, err);
        },
    }
    return true;
}
fn opening_wanted(app: *const App, id: []const u8) bool {
    const opening = &(app.opening orelse return false);
    return std.mem.eql(u8, opening.text(), id);
}

/// The reply of a sidebar open that the user no longer opens: its subscription goes,
/// unless a view still keeps it.
fn let_open_go(app: *App, client: *Client, request: i64, id: []const u8) Error!void {
    client.cancel_async_id(request);
    const keep = @import("../state/session_views.zig").RELEASE_KEEP;
    const shown = if (app.current()) |current| std.mem.eql(u8, current, id) else false;
    if (!shown and !kept_subscribed(app, id, keep) and client.delivered_seq(id) != null) {
        _ = try client.unsubscribe(id);
    }
}

/// The reply line of the async request `request`; null: no reply, or the slot was dropped.
fn reply_line(client: *const Client, request: i64) ?[]const u8 {
    for (&client.async_slots) |*slot| {
        if (slot.active and slot.received and slot.id == request) return slot.line.items;
    }
    return null;
}

/// Shows the subscribed session `id`; the session open before is left.
fn show_opened(
    app: *App,
    client: *Client,
    arena: Allocator,
    id: []const u8,
    kind: app_file.SessionKind,
    details: OpenDetails,
    subscribed: wire.SubscribeResult,
    built: *Timeline,
) Error!void {
    const before = try arena.dupe(u8, app.current() orelse "");
    const before_title = try arena.dupe(u8, current_session_title(app, before));
    const before_status = app.timeline.session_status;
    const snapshot = subscribed.snapshot orelse return error.NoSnapshot;
    if (app.queues.slot_for(id)) |slot| {
        if (slot.queue.needs_snapshot and snapshot.snapshot_seq < slot.last_seq) {
            return error.NoSnapshot;
        }
    }
    if (!std.mem.eql(u8, snapshot.session.id, id)) return error.BadMessage;
    _ = app.warm_sessions.evict(id);
    app.warm_sessions.complete_cold_switch(id);
    try app.show_current(id, &snapshot, built, kind);
    if (before.len > 0 and !std.mem.eql(u8, before, id)) {
        stash_warm(app, before, built, before_title, before_status);
    }
    app.status.usage.enabled = client.serves(ymir_client.provider_usage.METHOD);
    app.queue_update = client.serves(.@"queue/update");
    app.set_status(id, snapshot.session.status);
    try install_queue_snapshot(app, arena, snapshot);
    app.open_details = null;
    app.open_palette_due = false;
    client.cancel_catalog();
    cancel_session_async(client);
    const snapshot_hydrated = apply_snapshot_details(app, snapshot);
    client.set_snapshot_hydrated(if (snapshot_hydrated) id else null);
    if (details == .connected and client.serves(.@"queue/list")) {
        // The full snapshot already has a queue. A refusal must not interrupt session open.
        if (client.call(arena, .@"queue/list", .{ .session = id })) |list| {
            try app.pending.load(app.gpa, list.queue);
        } else |err| try report_with(
            app,
            client,
            .background,
            .main,
            .{ .method = .@"queue/list" },
            err,
        );
    }
    if (app.local_queue()) |q| q.due = !app.turn_running() and !app.command_running();
    queue_link.show_turn_start(app, arena);
    if (details == .connected) {
        if (!snapshot_hydrated) try read_session(app, client, arena, id);
        _ = try load_model_catalog(app, client, arena, id);
        app.ask_diff();
        app.offer_grammars();
    }
    if (before.len > 0 and !std.mem.eql(u8, before, id)) {
        try keep_left(app, client, before);
    }
    try leave_subagent(app, client, arena, null);
    // The roster is optional. A refused list does not prevent the root session from opening.
    // A `/btw` side tab shares its parent session's subagent strip.
    const subagent_owner = app.btw.parent_of(id);
    const same_owner = std.mem.eql(u8, subagent_owner, id);
    var subagents = if (same_owner) snapshot.subagents else &.{};
    if (details == .connected and subagents.len == 0 and client.serves(.@"subagents/list")) {
        const list = client.call(
            arena,
            .@"subagents/list",
            .{ .session = subagent_owner },
        ) catch |err| return report_with(
            app,
            client,
            .background,
            .main,
            .{ .method = .@"subagents/list" },
            err,
        );
        subagents = list.subagents;
    }
    app.subagents_refresh_due = false;
    if (details == .background and subagents.len == 0) {
        if (app.subagents.count == 0 and app.subagents.need_you_kept == 0 and
            app.subagents.counts.more == 0 and app.subagents.counts.need_you == 0)
        {
            app.seed_subagents_from_background(subagent_owner);
        }
        app.subagents_refresh_due = true;
    } else if (same_owner or subagents.len > 0) {
        const owned = filter_owner_rows(app.gpa, subagent_owner, subagents);
        defer if (owned.allocated) app.gpa.free(owned.rows);
        if (app.load_subagents(owned.rows)) {
            app.composer.set_notice(.info, "Subagent list is partial", .{});
        }
    }
    open_pending_subagent(app, !app.subagents_refresh_due);
    if (details == .background) {
        app.open_details = .of(id);
        if (client.serves(.@"model/list")) try client.begin_catalog(id);
    }
}
fn open_pending_subagent(app: *App, clear_if_missing: bool) void {
    const pending = app.side.pending orelse return;
    if (app.subagents.find(pending.get())) |subagent| {
        app.side.pending = null;
        app.open_subagent(@backingInt(subagent));
        return;
    }
    if (clear_if_missing) app.side.pending = null;
}

/// The left session goes on in the background (src/gui/app_sessions.odin:251 show_open): its
/// subscription stays while it is one of the `RELEASE_KEEP` most recent views, a queue watches
/// it, or it owns live subagents. The view that a switch moved out of that set lets its
/// subscription go.
fn keep_left(app: *App, client: *Client, before: []const u8) Error!void {
    const keep = @import("../state/session_views.zig").RELEASE_KEEP;
    if (!kept_subscribed(app, before, keep)) _ = try client.unsubscribe(before);
    if (app.views.items.len <= keep) return;
    const old = app.views.items[keep].session.text();
    if (kept_subscribed(app, old, keep)) return;
    if (client.delivered_seq(old) == null) return;
    if (app.subagent_loaded()) |shown| if (std.mem.eql(u8, shown, old)) return;
    _ = try client.unsubscribe(old);
}

fn kept_subscribed(app: *App, id: []const u8, keep: u32) bool {
    if (app.queues.slot_for(id)) |slot| if (slot.watching) return true;
    if (app.side.background.has_live(id)) return true;
    if (app.btw.is_side(id) and app.btw.status_of(app.btw.parent_of(id)) == .running) return true;
    const at = app.view_index(id) orelse return false;
    return at < keep;
}

/// Leaves the subagent whose timeline shows, unless it is `next`: its timeline empties and its
/// subscription ends (the open session keeps its own).
fn leave_subagent(app: *App, client: *Client, arena: Allocator, next: ?[]const u8) Error!void {
    const shown = app.subagent_loaded() orelse return;
    if (next) |id| if (std.mem.eql(u8, id, shown)) return;
    const old = try arena.dupe(u8, shown);
    app.subagent_load = .{};
    app.subagent_timeline.clear();
    if (next == null) app.subagent_view.reset() else app.subagent_view.reset_content();
    if (app.current()) |root| if (std.mem.eql(u8, root, old)) return;
    if (client.has_async_tag(.session_subscribe, old) and !opening_wanted(app, old)) {
        client.cancel_async_tag(.session_subscribe, old);
        _ = try client.unsubscribe(old);
        return;
    }
    if (client.delivered_seq(old) == null) return;
    _ = try client.unsubscribe(old);
}

/// Starts a non-blocking `session/subscribe` for the active subagent tab with the snapshot tail
/// (or full when `session/items` is not served). The reply completes asynchronously in
/// `finish_subagent_subscribe`. When a cached timeline was restored as `.ready`, it stays visible
/// without flicker while an un-polled tab refreshes and restores `SubagentLoad.polled`.
fn begin_subagent_subscribe(app: *App, client: *Client, id: []const u8) Error!void {
    const ready = if (app.subagent_loaded()) |shown|
        std.mem.eql(u8, shown, id) and app.subagent_load.state == .ready
    else
        false;
    if (ready) {
        if (app.subagent_load.polled or app.subagent_load.end_read) return;
    } else {
        app.set_subagent_load(id, .loading);
    }
    // The tail opens the subagent; the older items come by page as the list reaches its top.
    const mode: wire.SnapshotMode = if (client.serves(.@"session/items")) .auto else .full;
    if (!client.has_async_tag(.session_subscribe, id)) {
        _ = try client.begin_subscribe(.{ .session = id, .snapshot = mode });
    }
}

fn subagent_subscribe_wanted(app: *const App, id: []const u8) bool {
    const tab = app.active_subagent_tab() orelse return false;
    if (!std.mem.eql(u8, app.subagent_tab_id(tab), id)) return false;
    const loaded = app.subagent_loaded() orelse return false;
    if (!std.mem.eql(u8, loaded, id)) return false;
    return app.subagent_load.state == .loading or
        (app.subagent_load.state == .ready and !app.subagent_load.polled and !app.subagent_load.end_read);
}

fn finish_subagent_subscribe(
    app: *App,
    client: *Client,
    arena: Allocator,
    request: i64,
    tag: []const u8,
) Error!bool {
    const id = try arena.dupe(u8, tag);
    const subscribed = client.take_async(arena, request, .@"session/subscribe") catch |err| {
        if (err == error.Remote and client.last_error.kind == .not_found) {
            app.set_subagent_load(id, .missing);
            return true;
        }
        if (err == error.Timeout) _ = try client.unsubscribe(id);
        if (app.subagent_load.state != .ready) app.set_subagent_load(id, .failed);
        try report_with(app, client, .user_action, .main, .{ .intent = .subagent_read }, err);
        return true;
    };
    const snapshot = subscribed.snapshot orelse {
        if (app.subagent_load.state != .ready) app.set_subagent_load(id, .failed);
        try report_with(app, client, .user_action, .main, .{ .intent = .subagent_read }, error.NoSnapshot);
        return true;
    };
    if (!std.mem.eql(u8, snapshot.session.id, id)) {
        if (app.subagent_load.state != .ready) app.set_subagent_load(id, .failed);
        try report_with(app, client, .user_action, .main, .{ .intent = .subagent_read }, error.BadMessage);
        return true;
    }
    const unchanged = app.subagent_load.state == .ready and
        snapshot.snapshot_seq != 0 and
        snapshot.snapshot_seq == app.subagent_timeline.last_seq and
        app.subagent_timeline.row_count() >= snapshot.items.len;
    if (!unchanged) {
        try app.subagent_timeline.load(arena, snapshot);
        app.subagent_view.reset_content();
    }
    app.set_subagent_load(id, .ready);
    // A run read from its run folder has no session settings and pushes no live events.
    app.subagent_load.polled = snapshot.settings.len == 0;
    // The recorded diff of a subagent tab lists the edits of the timeline just read.
    if (app.diff.pick.recorded()) app.diff_pending = true;
    if (app.subagents.find(id)) |subagent| {
        const named = (app.subagents.identities[@backingInt(subagent)].name_len orelse 0) > 0;
        const has_title = snapshot.session.title.len > 0 and
            !std.mem.eql(u8, snapshot.session.title, id);
        if (snapshot.settings.len > 0) {
            if (has_title) app.subagents.set_name(subagent, snapshot.session.title);
            app.subagents.set_display(subagent, .null);
            for (snapshot.settings) |setting| {
                if (std.mem.eql(u8, setting.key, "x-ymir/state")) {
                    app.subagents.set_display(subagent, setting.value);
                    break;
                }
            }
        } else if (!named and has_title) {
            app.subagents.set_name(subagent, snapshot.session.title);
        }
    }
    return true;
}

/// An event of the subagent on screen goes into its own timeline. A gap reads it again.
fn apply_subagent(app: *App, scratch: Allocator, event: wire.Event) Error!Change {
    if (event.type == .resync) {
        app.subagent_load.state = .loading;
        if (app.intent == .none and app.active_subagent_tab() != null) app.intent = .subagent_read;
        return .applied;
    }
    if (event.seq) |seq| if (seq <= app.subagent_timeline.last_seq) return .ignored;
    const change = try app.subagent_timeline.apply(scratch, event);
    if (change == .applied and event.type == .@"turn.completed" and app.diff.source == .git) {
        app.diff_pending = true;
    }
    if (change == .applied and event.type == .@"item.completed" and app.diff.source != .pending) {
        const item = event.item orelse return change;
        const index = app.subagent_timeline.find(item) orelse return change;
        const row = app.subagent_timeline.row(index);
        if (row.patch.len != 0 or row.detail == .file_change) app.diff_pending = true;
    }
    return change;
}

/// After a gap, a missing pending ID is not proof of either delivery or withdrawal.
fn install_queue_snapshot(app: *App, arena: Allocator, snapshot: wire.Snapshot) Error!void {
    const q = app.local_queue() orelse return app.pending.load(app.gpa, snapshot.queue);
    var missing: std.ArrayList(u8) = .empty;
    if (q.needs_snapshot) {
        if (snapshot.queue.len > @import("../pages/chat/composer/queue.zig").ROWS_MAX)
            return error.QueueTooLarge;
        for (0..app.pending.count) |i| {
            const index: u32 = @intCast(i);
            const id = app.pending.id(index);
            if (app.timeline.find(id) != null) continue;
            for (snapshot.queue) |row| {
                if (std.mem.eql(u8, row.id, id)) break;
            } else {
                if (missing.items.len != 0 or q.hold.bytes.items.len != 0)
                    try missing.appendSlice(arena, "\n\n");
                try missing.appendSlice(arena, app.pending.text(index));
            }
        }
        if (q.hold.bytes.items.len + missing.items.len > 3 * wire.MESSAGE_BYTES_MAX)
            return error.QueueTooLarge;
        try q.hold.bytes.ensureUnusedCapacity(app.gpa, missing.items.len);
    }
    try app.pending.load(app.gpa, snapshot.queue);
    if (missing.items.len != 0) {
        q.hold.bytes.appendSliceAssumeCapacity(missing.items);
        if (q.hold.kind == .none) q.hold.kind = .gap;
    }
    q.needs_snapshot = false;
    q.awaiting_steer = false;
}

fn apply_session_read_result(app: *App, read: wire.SessionReadResult) void {
    var model_read = false;
    for (read.settings) |setting| {
        if (std.mem.eql(u8, setting.key, "model")) model_read = true;
        app.take_setting(setting);
    }
    // session/read leaves the model out when the session has none: the model is known unset,
    // so the footer offers the picker.
    if (!model_read) app.take_setting(.{ .key = "model", .value = .null });
    app.status.set_stats(read.stats);
}

/// Applies optional 1-shot `settings` and `stats` from a `session/subscribe` snapshot immediately.
/// Returns true when the snapshot supplied both settings and stats so `session/read` and
/// `settings/read` can be skipped.
fn apply_snapshot_details(app: *App, snapshot: wire.Snapshot) bool {
    if (snapshot.settings.len > 0) {
        var model_read = false;
        for (snapshot.settings) |setting| {
            if (std.mem.eql(u8, setting.key, "model")) model_read = true;
            app.take_setting(setting);
        }
        if (!model_read) app.take_setting(.{ .key = "model", .value = .null });
    }
    if (snapshot.stats) |stats| {
        app.status.set_stats(stats);
    }
    return snapshot.settings.len > 0 and snapshot.stats != null;
}

/// The model, the settings and the stats of the open session, for the status row and the
/// palette's marks. `session/read` gives the agent's model; `settings/read` the other values.
fn read_session(app: *App, client: *Client, arena: Allocator, id: []const u8) Error!void {
    const read = try client.call(arena, .@"session/read", .{ .session = id });
    apply_session_read_result(app, read);
    if (!client.serves(.@"settings/read")) return;
    const keys = &status_file.READ_SETTING_KEYS;
    const values = try client.call(arena, .@"settings/read", .{ .session = id, .keys = keys });
    for (values.settings) |setting| app.take_setting(setting);
}

/// The `x-ymir/sessions/find` requests of one kind at a time, one for each group: with many
/// projects the host refuses the rest.
pub const FINDS_MAX = 4;

/// Sends the list requests that the sidebar and the session search wait for: the next page of
/// a group, the pinned sessions that no page has, and the text of the search. A full request
/// table leaves the rest for the next call. True: something on screen changed.
pub fn poll_sessions(app: *App, client: *Client, project: Project, now_ms: u64) Error!bool {
    var pins_out = finds_out(app, client, .pinned_sessions, "");
    for (0..app.side.project_count) |index| {
        const group: u8 = @intCast(index);
        try poll_more(app, client, project, group);
        if (try poll_pins(app, client, project, group, now_ms, pins_out < FINDS_MAX)) pins_out += 1;
    }
    return poll_search(app, client, project, now_ms);
}

/// The time until `poll_sessions` asks again for what the host refused; null: nothing waits.
pub fn sessions_wait_ms(app: *const App, client: *const Client, now_ms: u64) ?u32 {
    if (!client.serves(.@"x-ymir/sessions/find")) return null;
    const search = &app.session_search;
    var due_ms: ?u64 = if (search.state == .loading and search.due_ms > 0) search.due_ms else null;
    for (app.side.projects[0..app.side.project_count]) |*project| {
        const read = &project.paging.pins;
        if (read.state == .waiting) due_ms = @min(due_ms orelse read.due_ms, read.due_ms);
    }
    return @intCast((due_ms orelse return null) -| now_ms);
}

/// The groups that have a request of `kind` with `tag` out.
fn finds_out(
    app: *const App,
    client: *const Client,
    kind: ymir_client.client.AsyncKind,
    tag: []const u8,
) u32 {
    var count: u32 = 0;
    for (0..app.side.project_count) |group| {
        if (client.has_async_tag_u8(kind, tag, @intCast(group))) count += 1;
    }
    return count;
}

/// The project of a sidebar group; a group with no folder is the app's project.
fn group_project(app: *const App, group: u8, project: Project) Project {
    const folder = app.side.projects[group].cwd.get();
    return if (folder.len > 0) .{ .root = folder } else project;
}

fn poll_more(app: *App, client: *Client, project: Project, group: u8) Error!void {
    const paging = &app.side.projects[group].paging;
    const before = paging.cursor() orelse {
        paging.request = .idle;
        return;
    };
    const pending = client.has_async_tag_u8(.more_sessions, before, group);
    switch (paging.request) {
        .idle, .failed => return,
        // The link was lost, or the newest page moved the cursor.
        .loading => {
            if (!pending) paging.request = .idle;
            return;
        },
        .wanted => {},
    }
    if (!pending) {
        const params: wire.ProjectSessionsParams = switch (group_project(app, group, project)) {
            .id => |id| .{ .project = id, .limit = SESSIONS_PAGE, .before = before },
            .root => |root| .{ .root = root, .limit = SESSIONS_PAGE, .before = before },
        };
        _ = client.begin_async(.more_sessions, .@"project/sessions", params, .{
            .tag = before,
            .aux_u8 = group,
        }) catch |err| switch (err) {
            error.Backlog => return,
            else => return err,
        };
    }
    paging.request = .loading;
}

/// The ids of one `x-ymir/sessions/find` call, the host's limit.
const FIND_IDS_MAX = 200;

/// Asks each group for the pinned sessions that are not loaded: the pin list does not name the
/// project of a pin. The host leaves out an id that the project does not have.
/// True: a request went out, which `room` allows.
fn poll_pins(
    app: *App,
    client: *Client,
    project: Project,
    group: u8,
    now_ms: u64,
    room: bool,
) Error!bool {
    const paging = &app.side.projects[group].paging;
    const read = &paging.pins;
    const pins = app.ui_state.pinned_sessions.items;
    if (!paging.listed or !client.serves(.@"x-ymir/sessions/find")) return false;
    if (client.has_async_tag_u8(.pinned_sessions, "", group)) return false;
    // The request that was out had no good reply, or was lost with its link.
    read.refused(now_ms);
    if (!read.is_due(now_ms) or !room) return false;
    var ids: [FIND_IDS_MAX][]const u8 = undefined;
    var count: usize = 0;
    var at: usize = @min(read.at.?, pins.len);
    while (at < pins.len and count < ids.len) : (at += 1) {
        if (app.find_session(pins[at]) != null) continue;
        ids[count] = pins[at];
        count += 1;
    }
    const next: ?u32 = if (at < pins.len) @intCast(at) else null;
    if (count == 0) {
        read.at = next;
        return false;
    }
    const wanted = ids[0..count];
    const params: wire.SessionsFindParams = switch (group_project(app, group, project)) {
        .id => |id| .{ .project = id, .ids = wanted, .limit = FIND_IDS_MAX },
        .root => |root| .{ .root = root, .ids = wanted, .limit = FIND_IDS_MAX },
    };
    _ = client.begin_async(.pinned_sessions, .@"x-ymir/sessions/find", params, .{
        .aux_u8 = group,
    }) catch |err| switch (err) {
        error.Backlog => return false,
        else => return err,
    };
    read.sent(next, @intCast(pins.len));
    return true;
}

fn poll_search(app: *App, client: *Client, project: Project, now_ms: u64) Error!bool {
    const search = &app.session_search;
    switch (search.state) {
        .idle, .done, .failed, .unsupported => return false,
        .waiting => {
            if (now_ms < search.due_ms) return false;
            client.cancel_async(.find_sessions);
            if (!client.serves(.@"x-ymir/sessions/find")) {
                search.state = .unsupported;
                return true;
            }
            search.start();
        },
        .loading => {},
    }
    const text = search.query();
    if (now_ms < search.due_ms) return false;
    search.due_ms = 0;
    var out = finds_out(app, client, .find_sessions, text);
    while (out < FINDS_MAX) : (out += 1) {
        const group = search.next(app.side.project_count) orelse break;
        const params: wire.SessionsFindParams = switch (group_project(app, group, project)) {
            .id => |id| .{ .project = id, .query = text, .limit = SESSIONS_PAGE },
            .root => |root| .{ .root = root, .query = text, .limit = SESSIONS_PAGE },
        };
        _ = client.begin_async(.find_sessions, .@"x-ymir/sessions/find", params, .{
            .tag = text,
            .aux_u8 = group,
        }) catch |err| switch (err) {
            error.Backlog => return false,
            else => return err,
        };
        search.sent(group);
    }
    return out == 0 and search.end_round(now_ms);
}

/// The rows of a finished `x-ymir/sessions/find`, for the pins or for the search, join their
/// group. A reply to an older text of the search is dropped.
fn take_found(
    app: *App,
    client: *Client,
    arena: Allocator,
    view: ymir_client.client.AsyncSlotView,
) Error!void {
    const group = view.aux_u8;
    const searched = view.kind == .find_sessions;
    const search = &app.session_search;
    const current = !searched or std.mem.eql(u8, view.tag, search.query());
    const found = client.take_async(arena, view.id, .@"x-ymir/sessions/find") catch |err| {
        // `poll_sessions` asks again; the picker or the Pinned section shows the end of that.
        if (err == error.Remote or err == error.Timeout) return;
        const action: ReportAction = .{ .method = .@"x-ymir/sessions/find" };
        return report_with(app, client, .background, .project, action, err);
    };
    if (!current or group >= app.side.project_count) return;
    if (searched)
        search.answered(group)
    else
        app.side.projects[group].paging.pins.answered(@intCast(
            app.ui_state.pinned_sessions.items.len,
        ));
    try app.append_sessions(found.sessions, group);
}

/// Starts a non-blocking `project/sessions` refresh for session title reconciliation.
pub fn begin_project_sessions_async(app: *App, client: *Client, project: Project) Error!bool {
    if (!client.serves(.@"project/sessions")) return false;
    const tag: []const u8 = switch (project) {
        .id => |id| id,
        .root => |root| root,
    };
    if (client.has_async_tag(.project_sessions, tag)) return false;
    const params: wire.ProjectSessionsParams = switch (project) {
        .id => |id| .{ .project = id, .limit = SESSIONS_PAGE },
        .root => |root| .{ .root = root, .limit = SESSIONS_PAGE },
    };
    _ = client.begin_async(.project_sessions, .@"project/sessions", params, .{
        .tag = tag,
    }) catch |err| switch (err) {
        error.Backlog => return false,
        else => {
            try report_with(
                app,
                client,
                .background,
                .project,
                .{ .method = .@"project/sessions" },
                err,
            );
            return false;
        },
    };
    return true;
}

/// Starts a non-blocking `session/items` page fetch for the open session or subagent tab.
/// Deduplicates in-flight requests per `(id, target)`.
pub fn begin_older_items_async(
    app: *App,
    client: *Client,
    target: app_file.OlderTarget,
) Error!bool {
    const id, const timeline = switch (target) {
        .session => .{ app.current() orelse return false, &app.timeline },
        .subagent => blk: {
            if (app.subagent_load.state != .ready) return false;
            const loaded = app.subagent_loaded() orelse return false;
            break :blk .{ loaded, &app.subagent_timeline };
        },
    };
    const cursor = timeline.history_cursor() orelse return false;
    if (!client.serves(.@"session/items")) return false;
    const target_tag: u8 = @backingInt(target);
    if (client.has_async_tag_u8(.session_items, id, target_tag)) return false;
    _ = client.begin_async(
        .session_items,
        .@"session/items",
        .{ .session = id, .before = cursor },
        .{
            .tag = id,
            .aux = cursor,
            .aux_u8 = target_tag,
        },
    ) catch |err| switch (err) {
        error.Backlog => return false,
        else => {
            switch (target) {
                .session => app.view.note_older_failed(),
                .subagent => app.subagent_view.note_older_failed(),
            }
            return err;
        },
    };
    return true;
}

/// Puts the page of items before the first row of the open session or subagent tab above it
/// asynchronously via `Client.async_slots`.
fn older_items(
    app: *App,
    client: *Client,
    target: app_file.OlderTarget,
) Error!void {
    _ = try begin_older_items_async(app, client, target);
}

/// True when a view queued a host call outside `app.intent` that `perform` will satisfy.
pub fn has_pending_work(app: *const App) bool {
    const has_git_action = if (app.pending_git_action) |action|
        is_worktree_git_action(action) or
            if (app.current()) |id| git_params(app, id, action) != null else false
    else
        false;
    return app.open_details != null or app.plan.read_pending or
        (app.btw_closing != null and app.opening == null) or
        app.grammars.census_wanted or
        app.palette.providers.wanted != null or
        app.settings_window.plugins.wanted != null or
        app.pending_undo != null or
        app.usage_page.wants_call() or
        app.profiler.fetch_wanted or
        app.workflows.wanted.count() > 0 or
        app.start_worktree.wants_list_refresh() or
        app.start_worktree.wants_branches_refresh() or
        app.git.worktrees_refresh_wanted or
        has_git_action or
        (app.git.refresh_wanted and app.current() != null) or
        app.skills_refresh_due or
        (app.current() != null and app.settings_window.fff.wanted != null);
}
/// Does what the last frame asked. A failure is a notice; only a lost link is an error.
pub fn perform(app: *App, client: *Client, arena: Allocator, project: Project) LinkError!void {
    const intent = app.take_intent();
    finish_btw_close(app, client, arena, project) catch |err| try report_with(
        app,
        client,
        .background,
        .main,
        .{ .intent = .btw_close },
        err,
    );
    if (app.open_details != null and intent != .open and intent != .restart_session) {
        if (finish_open(app, client, arena, intent)) |deferred| {
            if (deferred) return;
        } else |err| try report_with(app, client, .background, .main, .session_details, err);
    }
    perform_intent(app, client, arena, project, intent) catch |err| {
        switch (intent) {
            .start_chat, .start_worktree => app.start_worktree.cancel_start(),
            else => {},
        }
        return report_with(
            app,
            client,
            intent_report_class(intent),
            intent_report_origin(app, intent),
            .{ .intent = std.meta.activeTag(intent) },
            err,
        );
    };
}

/// After a frame, finish the current open. Never install the catalog of a session we left.
/// A palette load can arrive while the runner starts: remember it rather than waiting here.
fn finish_open(app: *App, client: *Client, arena: Allocator, intent: app_file.Intent) Error!bool {
    const owner = app.open_details.?;
    const id = owner.text();
    if (!std.mem.eql(u8, id, app.current() orelse "")) {
        app.open_details = null;
        client.cancel_catalog();
        return false;
    }
    // A prompt goes out now; the catalog, session read and roster finish on a later frame.
    if (intent == .submit or intent == .send_prompt) return false;
    app.open_details = null;
    if (client.catalog_id != null) {
        if (client.catalog_wait_ms()) |delay| {
            if (delay == 0) {
                const models = client.take_catalog(arena) catch |err| switch (err) {
                    error.Remote => wire.ModelListResult{},
                    else => |other| return other,
                };
                app.status.set_model_catalog(models.models);
                app.status.model_catalog_due = false;
                resolve_status_model_name(app);
            } else if (intent == .palette_load) {
                app.open_palette_due = true;
            }
        }
    }
    if (!client.is_snapshot_hydrated(id)) {
        try begin_session_read_async(app, client, id);
    }
    if ((app.subagents_refresh_due or app.subagents.count == 0) and
        client.serves(.@"subagents/list"))
    {
        app.subagents_refresh_due = false;
        try begin_subagents_list_async(app, client, app.btw.parent_of(id), id);
    } else if (app.side.pending != null) {
        app.side.pending = null;
    }
    app.offer_grammars();
    app.ask_diff();
    if (app.open_palette_due and intent != .palette_load and client.catalog_id == null) {
        try begin_palette_load_async(app, client, false);
        app.open_palette_due = false;
    }
    return false;
}

fn perform_intent(
    app: *App,
    client: *Client,
    arena: Allocator,
    project: Project,
    intent: app_file.Intent,
) Error!void {
    switch (intent) {
        .none => try queue_link.advance_parked(app, client, arena),
        .open => |index| {
            if (index >= app.session_count()) {
                app.side.pending = null;
                return;
            }
            const id = try arena.dupe(u8, app.session_id(index));
            const group = app.sessions.items[index].project;
            try open_sidebar(app, client, arena, id);
            // A session of another group makes that group's folder the app's folder.
            try sidebar.use_project_folder(app, group);
            return; // Draw the snapshot before any auxiliary session RPC.
        },
        .restart_session => {
            const current = app.current() orelse return;
            const id = try arena.dupe(u8, current);
            _ = app.warm_sessions.evict(id);
            try open_sidebar(app, client, arena, id);
            return;
        },
        .subagent_read => {
            const tab = app.active_subagent_tab() orelse return;
            const id = try arena.dupe(u8, app.subagent_tab_id(tab));
            try leave_subagent(app, client, arena, id);
            try begin_subagent_subscribe(app, client, id);
        },
        .subagent_poll => {
            if (app.subagent_load.state != .ready) return;
            const id = try arena.dupe(u8, app.subagent_loaded() orelse return);
            const params: wire.SubscribeParams = .{
                .session = id,
                .after_seq = app.subagent_timeline.last_seq,
                .snapshot = .none,
            };
            // The events come after the reply, through `apply`; more than one reply holds
            // comes as a resync, which reads the run again.
            _ = client.subscribe(arena, params) catch |err| {
                if (err == error.Remote and client.last_error.kind == .not_found) {
                    return app.set_subagent_load(id, .missing);
                }
                return err;
            };
        },
        .older_items => |target| try older_items(app, client, target),
        .fork_session => |index| {
            const before_item = try arena.dupe(u8, app.take_fork_before_item());
            const source_raw = if (index < app.session_count())
                app.session_id(index)
            else
                app.current() orelse return;
            const source = try arena.dupe(u8, source_raw);
            const forked = try client.call(arena, .@"session/fork", .{
                .session = source,
                .root = project.root,
                .before_item = if (before_item.len > 0) before_item else null,
            });
            try load_sessions(app, client, arena, project);
            try open(app, client, arena, forked.session.id);
        },
        .create => try create(app, client, arena, project),
        .open_hub => try open_hub(app, client, arena, project),
        .start_chat => try start_chat(app, client, arena, project),
        .start_worktree => try start_worktree(app, client, arena, project),
        .open_worktree => |index| try open_start_worktree(app, client, arena, index),
        .submit => |mode| submit(app, client, arena, project, mode) catch |err|
            try check_history(app, client, arena, err),
        .send_prompt => send_prompt(app, client, arena, project) catch |err|
            try check_history(app, client, arena, err),
        .compact => if (app.current()) |id| try compact(client, arena, id),
        .btw => |which| _ = try btw_open(app, client, arena, which),
        .btw_leave => try btw_leave(app, client, arena),
        .btw_close => try btw_close(app, client, arena, project),
        .compress => if (app.current()) |id| try silent_command(client, arena, id, "/compact"),
        .held_continue => if (app.current()) |id| {
            silent_command(client, arena, id, "/ymir-continue") catch |err| {
                // The mail still waits: its notice comes back.
                app.status.held_count = @intCast(app.held_mail.sent);
                _ = app.set_held_mail(id, app.held_mail.sent);
                return err;
            };
        },
        .held_open => if (app.held_mail.open) try begin_inbox_list(app, client),
        .continue_command => |op| if (app.current()) |id| {
            if (app.continuation.ready(app.agent_exited, app.switching)) {
                try silent_command(client, arena, id, op.command_text());
            }
        },
        .retry_turn => |prompt_row| if (app.current()) |id| {
            if (prompt_row < app.timeline.row_count()) {
                const row = app.timeline.row(prompt_row);
                if (row.kind == .user_message and !row.automatic and
                    std.mem.trim(u8, row.body, " \t\r\n").len > 0)
                {
                    try silent_command(client, arena, id, row.body);
                    queue_link.follow_sent(app, id);
                }
            }
        },
        .queue_action => |action| queue_link.act(app, client, arena, action) catch |err|
            try check_history(app, client, arena, err),
        .leave_late_prompt => {
            const session = try queue_link.leave_late_prompt(app, client, arena) orelse return;
            // A subscribe from before the prompt cannot show it.
            cancel_subscribes(client, session);
            const current = app.current() orelse return;
            if (!std.mem.eql(u8, current, session)) return;
            try open_sidebar(app, client, arena, session);
            app.composer.set_notice(.info, HISTORY_CHECK, .{});
        },
        .interrupt => try interrupt(app, client, arena),
        .stop_turn => |index| try stop_turn_at(app, client, arena, index),
        .respond => |answer| try respond(app, client, arena, answer),
        .remove_skill => |index| try set_skill(app, client, arena, index, false),
        .inject_skill => |index| try set_skill(app, client, arena, index, true),
        .load_diff => try load_diff(app, client, arena),
        .palette_load => if (app.current() == null)
            try begin_project_catalog_async(app, client, project)
        else
            try begin_palette_load_async(app, client, false),
        .set_subagent_model => |pick| try set_subagent_model(app, client, arena, pick),
        .write_setting => |chosen| {
            if (app.current() == null) {
                try write_project_draft(app, client, arena, project, chosen);
            } else try write_setting(app, client, arena, chosen);
        },
        .find_files => try find_files(app, client, arena),
        .list_paths => try list_paths(app, client, arena, app.files_session()),
        .read_path => try read_path(app, client, arena, app.current()),
        .find_symbols => try find_symbols(app, client, arena),
        .find_symbol_nav => try find_symbol_nav(app, client, arena),
        .grammars_status => |reason| try grammars_status(app, client, arena, reason),
        .grammars_install => try grammars_install(app, client, arena),
        .grammars_never => try grammars_never(app, client, arena),
        .end_request => |index| {
            if (index >= app.session_count()) return;
            try end_request(app, client, arena, try arena.dupe(u8, app.session_id(index)));
        },
        .end_session => {
            const taken = app.end_taken orelse return;
            app.end_taken = null;
            try end_session(app, client, arena, project, taken.session(), taken.trash);
        },
        .read_plan => try read_plan(app, client, arena, project),
        .cancel_dialogs => try cancel_pending_dialogs(app, client, arena),
        .quit_pause_subagents => try quit_pause_subagents(app, client, arena),
        .subagent_resume => try subagent_resume(app, client, arena),
        .cleanup_request => try dispatch_cleanup_request(app, client, arena, project),
        .rename_session => {
            if (app.pending_rename_id) |rid| {
                const title = app.pending_rename_title[0..app.pending_rename_len];
                app.pending_rename_id = null;
                app.pending_rename_len = 0;
                if (client.serves(.@"session/update")) {
                    _ = client.call(arena, .@"session/update", .{
                        .session = rid.get(),
                        .title = title,
                    }) catch |err| return report_with(
                        app,
                        client,
                        .user_action,
                        active_origin(app),
                        .{ .method = .@"session/update" },
                        err,
                    );
                }
            }
        },
        .refresh_projects => try load_sessions(app, client, arena, project),
    }
    if (app.queues.turn_starts() > 0) {
        _ = try drain_async(app, client, arena, project);
    }
    if (app.plan.take_read()) try begin_read_plan_async(app, client, project);
    if (app.grammars.take_census_wanted(app.project_root())) {
        try grammars_status(app, client, arena, .open);
    }
    try paths_exist(app, client, arena, app.current());
    try read_ask_excerpts(app, client, arena);
    try sync_storage_worktrees(app, client, arena, project);
    try sync_worktrees(app, client, arena, project);
    try sync_git(app, client);
    if (app.skills_refresh_due and client.catalog_id == null) {
        app.skills_refresh_due = false;
        if (app.palette.loaded) try begin_palette_load_async(app, client, false);
    }
    try sync_usage_page(app, client, arena, project);
    try sync_profiler(app, client);
    try sync_workflows(app, client, arena, project);
    try sync_payload_popover(app, client, arena);
    if (app.palette.providers.take_wanted()) |call| {
        try provider_call(app, client, arena, project, call);
    }
    if (app.palette.providers.pool.take_call()) |call| {
        try pool_call(app, client, arena, call);
    }
    if (app.settings_window.plugins.take_wanted()) |call| {
        try plugin_call(app, client, arena, project, call);
    }
    if (app.pending_undo) |*undo| switch (undo.*) {
        .untrash_session => |*u| {
            const session_id = try arena.dupe(u8, u.dest.slice());
            app.pending_undo = null;
            try untrash_session(app, client, arena, project, session_id);
        },
        else => {},
    };
    // Settings uses the current main session's runner. No session is not a host refusal.
    if (app.current()) |session| {
        if (app.settings_window.fff.take_command()) |command| {
            const fff = @import("../pages/settings/settings_fff_link.zig");
            const result = try fff.request(client, arena, session, command);
            app.settings_window.fff.accept(result);
        }
    }
}

const FAILED_DIFFS_MAX = @import("../pages/diff/diff_view.zig").FAILED_ASKS_MAX;

/// Send the Git request via `async_slots`; only the host pump takes its result. Recorded sources
/// stay local.
fn load_diff(app: *App, client: *Client, arena: Allocator) Error!void {
    const session = app.current() orelse return;
    if (app.diff.request) |*pending| {
        if ((client.has_async_id(.vcs_diff, pending.id) or pending.id == client.diff_id) and
            pending.current(app))
        {
            pending.refresh_again = true;
            return;
        }
    }
    app.diff.request = null;
    client.cancel_diff();
    if (app.diff.pick.recorded()) return load_recorded(app, arena);
    if (app.diff.failed_asks >= FAILED_DIFFS_MAX) return;
    _ = try begin_vcs_diff_async(app, client, arena, session);
}

/// Dispatches a non-blocking `vcs/diff` RPC on `Client.async_slots` for `session`.
pub fn begin_vcs_diff_async(
    app: *App,
    client: *Client,
    arena: Allocator,
    session: []const u8,
) Error!bool {
    const subagent: ?[]const u8 = if (app.active_subagent_tab()) |tab|
        app.subagent_tab_id(tab)
    else
        null;
    const id = client.begin_async(
        .vcs_diff,
        .@"vcs/diff",
        .{
            .session = session,
            .against = if (app.diff.pick == .uncommitted) "HEAD" else app.diff.base(),
            .subagent = subagent,
        },
        .{
            .tag = session,
            .aux = subagent orelse "",
        },
    ) catch |err| switch (err) {
        error.Backlog => return false,
        else => {
            try diff_failure(app, client, arena, err);
            return false;
        },
    };
    app.diff.request = .init(app, id);
    return true;
}

fn diff_failure(app: *App, client: *Client, arena: Allocator, err: Error) Error!void {
    if (err == error.Remote) {
        if (client.last_error.kind == .unsupported and client.last_error.missing_git_worktree) {
            app.diff.no_git = true;
            app.diff.pick = .all;
            return load_recorded(app, arena);
        }
    }
    return err;
}

fn finish_vcs_diff_slot(
    app: *App,
    client: *Client,
    arena: Allocator,
    view: ymir_client.client.AsyncSlotView,
) Error!bool {
    const pending = app.diff.request orelse {
        client.cancel_async_id(view.id);
        return false;
    };
    if (pending.id != view.id or !pending.current(app)) {
        client.cancel_async_id(view.id);
        if (pending.id == view.id) app.diff.request = null;
        return false;
    }
    app.diff.request = null;
    // A failure counts also when a newer read replaces this one.
    if (pending.refresh_again) app.diff_pending = true;
    const result = client.take_async(arena, view.id, .@"vcs/diff") catch |err| {
        try diff_failure(app, client, arena, err);
        return true;
    };
    if (pending.refresh_again) return true;
    try install_diff(app, arena, result);
    return true;
}

fn finish_diff(app: *App, client: *Client, arena: Allocator) Error!bool {
    const pending = app.diff.request orelse {
        client.cancel_diff();
        return false;
    };
    if (client.diff_id == null and client.has_async_id(.vcs_diff, pending.id)) {
        if (!pending.current(app)) {
            app.diff.request = null;
            client.cancel_async_id(pending.id);
            return true;
        }
        return false;
    }
    if (pending.id != client.diff_id or !pending.current(app)) {
        app.diff.request = null;
        client.cancel_diff();
        return true;
    }
    if (client.diff_wait_ms() != 0) return false;
    app.diff.request = null;
    if (pending.refresh_again) app.diff_pending = true;
    const result = client.take_diff(arena) catch |err| {
        try diff_failure(app, client, arena, err);
        return true;
    };
    if (pending.refresh_again) return true;
    try install_diff(app, arena, result.?);
    return true;
}
fn install_diff(app: *App, arena: Allocator, result: wire.Result(.@"vcs/diff")) Error!void {
    const files = try ymir_client.diff.files_from_result(
        arena,
        result,
        @import("../pages/diff/diff_view.zig").FILES_MAX,
    );
    app.diff.truncated = result.truncated or files.truncated;
    if (app.active_subagent_tab() != null) {
        app.diff.subagent.set(
            true,
            result.worktree orelse "",
            result.base orelse "",
            result.shared,
            result.removed,
        );
        app.take_diff(files.files);
    } else {
        app.diff.subagent.clear();
        app.take_diff(files.files);
    }
    app.diff.probe_source = false;
    app.put_diff_keep();
}

/// The session's recorded edits for the picked source: all of them, the newest turn's
/// (Last run) or one turn's. A turn that has no changes now lists nothing.
fn load_recorded(app: *App, arena: Allocator) Error!void {
    const changes = ymir_client.diff;
    var turn_buffer: [changes.TURNS_MAX]changes.TurnRef = undefined;
    const turn: ?[]const u8 = switch (app.diff.pick) {
        .changes, .uncommitted, .all => "",
        .last, .turn => turn: {
            for (changes.changed_turns(app.diff_timeline(), &turn_buffer)) |candidate| {
                if (app.diff.pick == .last or candidate.number == app.diff.turn) {
                    break :turn candidate.id;
                }
            }
            break :turn null;
        },
    };
    const recorded: changes.DiffFiles = if (turn) |id| try changes.recorded_turn_files(
        arena,
        app.diff_timeline(),
        app.project_root(),
        @import("../pages/diff/diff_view.zig").FILES_MAX,
        id,
    ) else .{ .files = &.{} };
    try app.diff.load_ordered(recorded.files, "", "");
    app.diff.truncated = recorded.truncated;
    app.diff.source = .recorded;
    app.put_diff_keep();
    app.use_recorded_source();
}

/// Reads the git counts of the open session's subagents for the counts of their sidebar rows:
/// each read is the subagent's Diff view read (`vcs/diff` with the subagent), at most
/// `SubagentDiff.READS_MAX` per call, the most important due subagent first. A failed read keeps
/// the last count, pending; only a lost link is an error.
pub fn poll_subagent_diffs(app: *App, client: *Client, arena: Allocator) LinkError!void {
    const session = app.current() orelse return;
    _ = drain_subagent_diffs(app, client, arena) catch |err| switch (err) {
        error.Closed, error.NotConnected => |lost| return lost,
        else => {},
    };
    if (client.has_async(.subagent_diff)) {
        if (client.has_async_tag(.subagent_diff, session)) return;
        // A leftover request from another session: drop it before polling the active one.
        for (&client.async_slots) |*slot| {
            if (slot.active and slot.kind == .subagent_diff) {
                if (std.mem.eql(u8, slot.aux_buf[0..slot.aux_len], session)) return;
            }
        }
        client.cancel_async(.subagent_diff);
    }
    const now_ms = app.wall_ms;
    var candidates: [SubagentDiff.ENTRIES_MAX]SubagentDiff.Candidate = undefined;
    const total = app.subagents.count;
    var roster: usize = 0;
    if (total <= SubagentDiff.ENTRIES_MAX) {
        for (0..total) |index| {
            const i: u32 = @intCast(index);
            const id = app.subagents.session_id(i);
            candidates[roster] = .of(id, app.subagents.states[i], &app.subagents.meta[i], now_ms);
            roster += 1;
        }
    } else {
        // Prioritize live subagents first, then newest ended subagents, up to `ENTRIES_MAX`.
        for (0..total) |index| {
            if (roster >= SubagentDiff.ENTRIES_MAX) break;
            const i: u32 = @intCast(index);
            if (!app.subagents.states[i].is_live()) continue;
            const id = app.subagents.session_id(i);
            candidates[roster] = .of(id, app.subagents.states[i], &app.subagents.meta[i], now_ms);
            roster += 1;
        }
        var rev = total;
        while (rev > 0 and roster < SubagentDiff.ENTRIES_MAX) {
            rev -= 1;
            const i: u32 = @intCast(rev);
            if (app.subagents.states[i].is_live()) continue;
            const id = app.subagents.session_id(i);
            candidates[roster] = .of(id, app.subagents.states[i], &app.subagents.meta[i], now_ms);
            roster += 1;
        }
    }
    var picks: [SubagentDiff.READS_MAX]u32 = undefined;
    for (app.subagent_diff.begin(candidates[0..roster], now_ms, &picks)) |index| {
        const candidate = candidates[index];
        _ = client.begin_async(.subagent_diff, .@"vcs/diff", .{
            .session = session,
            .subagent = candidate.id,
            .stats_only = true,
        }, .{
            .tag = candidate.id,
            .aux = session,
            .aux_i64 = candidate.started_ms,
            .aux_u8 = @backingInt(candidate.class),
        }) catch |failure| switch (failure) {
            error.Closed, error.NotConnected => |lost| return lost,
            else => {
                app.subagent_diff.finish(candidate, now_ms, .failed);
                continue;
            },
        };
    }
    _ = drain_subagent_diffs(app, client, arena) catch |err| switch (err) {
        error.Closed, error.NotConnected => |lost| return lost,
        else => {},
    };
}
const DraftSettings = struct {
    model_bytes: [status_file.MODEL_BYTES_MAX]u8 = undefined,
    model_len: u8 = 0,
    thinking: []const u8 = "",
    thinking_read_only: bool = false,
    mode: ?[]const u8 = null,

    fn model(self: *const DraftSettings) []const u8 {
        return self.model_bytes[0..self.model_len];
    }

    fn has_any(self: *const DraftSettings) bool {
        return self.model_len != 0 or self.mode != null;
    }
};

fn mode_setting_name(mode: status_file.Mode) []const u8 {
    return status_file.SETTINGS[status_file.MODE_SETTING].values[@backingInt(mode)];
}

fn capture_draft(app: *const App) DraftSettings {
    const status = &app.status;
    var out: DraftSettings = .{
        .thinking = @tagName(status.thinking_level()),
        .thinking_read_only = status.thinking_read_only(),
        .mode = if (app.draft_mode) |m| mode_setting_name(m) else null,
    };
    const m = status.model();
    const n = @min(m.len, out.model_bytes.len);
    @memcpy(out.model_bytes[0..n], m[0..n]);
    out.model_len = @intCast(n);
    return out;
}

fn create(
    app: *App,
    client: *Client,
    arena: Allocator,
    project: Project,
) Error!void {
    const params: wire.SessionCreateParams = switch (project) {
        .id => |id| .{ .project = id },
        .root => |root| .{ .root = root },
    };
    const created = try client.call(arena, .@"session/create", params);
    try app.add_session(created.session.id);
    try list_sessions(app, client, arena, project);
    // The catalog, the session read and the roster come after the new session shows.
    try open_session(app, client, arena, created.session.id, .created, .background);
}

/// The first page of the project's sessions without a subagents/list per session: the rows
/// keep the rosters already read; only the rosters of sessions no group lists go.
fn list_sessions(app: *App, client: *Client, arena: Allocator, project: Project) Error!void {
    if (!client.serves(.@"project/sessions")) return;
    const listed = project_sessions(client, arena, project, SESSIONS_PAGE, null) catch |err|
        return report_with(
            app,
            client,
            .background,
            .project,
            .{ .method = .@"project/sessions" },
            err,
        );
    const group = sidebar.current_project(app);
    try app.refresh_sessions(listed.sessions, group, listed.next);
    // A lost link can have dropped a request for pins; a failed read gets a new chance.
    for (app.side.projects[0..app.side.project_count]) |*project_group| {
        project_group.paging.pins = .start;
    }
    drop_group_rosters(app, &.{ .sessions = &.{} });
}

/// Syncs host subscriptions after opening the Home Hub without spawning a runner.
fn open_hub(app: *App, client: *Client, arena: Allocator, project: Project) Error!void {
    var left_buf: [app_file.SESSION_ID_BYTES_MAX]u8 = undefined;
    if (app.take_hub_left_session(&left_buf)) |before| {
        const left_copy = try arena.dupe(u8, before);
        try keep_left(app, client, left_copy);
    } else if (app.current()) |current| {
        const left_copy = try arena.dupe(u8, current);
        try app.leave_session();
        try keep_left(app, client, left_copy);
    }
    cancel_session_async(client);
    if (!app.start_worktree.no_project) {
        _ = try begin_project_draft_async(app, client, project);
    }
}

/// Start chat on the start view (lesson 128): the session and its runner start here, with the
/// model and thinking level that the start view saved for the project. When the Home Hub draft
/// composer holds text, it is sent immediately as the first turn.
fn start_chat(app: *App, client: *Client, arena: Allocator, project: Project) Error!void {
    if (app.current() != null) {
        app.start_worktree.cancel_start();
        return;
    }
    const initial_prompt = try arena.dupe(u8, app.start_worktree.draft());
    var chat_project = project;
    if (app.start_worktree.no_project) {
        const scratch = app.no_project_root();
        if (scratch.len == 0) {
            app.start_worktree.cancel_start();
            app.composer.set_notice(
                .failure,
                "No scratch workspace is available for No project chats.",
                .{},
            );
            return;
        }
        std.Io.Dir.cwd().createDirPath(client.io, scratch) catch |err| {
            app.start_worktree.cancel_start();
            app.composer.set_notice(.failure, "No project folder: {t}", .{err});
            return;
        };
        var real_buf: [std.fs.max_path_bytes]u8 = undefined;
        const real_scratch = ymir_client.discover.real_folder(
            client.io,
            scratch,
            &real_buf,
        ) catch scratch;
        app.set_no_project_root(real_scratch);
        try state_file.seed_projects(app.gpa, &app.ui_state, app.project_root());
        try app.unhide_project(real_scratch);
        const group = sidebar.add_project_group(app, real_scratch) catch null;
        if (group) |idx| app.side.projects[idx].loose = true;
        app.set_project_root(real_scratch);
        app.set_project("No project");
        chat_project = .{ .root = try arena.dupe(u8, real_scratch) };
    }
    const draft = capture_draft(app);
    try create(app, client, arena, chat_project);
    app.start_worktree.clear_draft();
    app.start_worktree.no_project = false;
    if (draft.has_any()) try pin_draft_settings(app, client, arena, draft);
    if (initial_prompt.len > 0) {
        if (app.current()) |cur| {
            const session = try arena.dupe(u8, cur);
            try queue_link.submit_direct(app, client, arena, initial_prompt, .queue);
            app.btw.mark_asked(session, initial_prompt);
        }
    }
}

/// Start worktree on the start view (lesson 128): creates a git worktree via
/// `x-ymir/worktree/create` and opens a new chat session rooted in that worktree.
fn start_worktree(app: *App, client: *Client, arena: Allocator, project: Project) Error!void {
    const branch = app.start_worktree.branch();
    if (branch.len == 0) {
        app.start_worktree.busy = false;
        return;
    }
    if (!client.serves(.@"x-ymir/worktree/create")) {
        app.start_worktree.set_error("This server does not support worktree creation.");
        return;
    }
    const initial_prompt = try arena.dupe(u8, app.start_worktree.draft());
    const base_ref = app.start_worktree.effective_base_ref();
    const params: wire.XWorktreeCreateParams = switch (project) {
        .id => |id| .{ .branch = branch, .base_ref = base_ref, .project = id },
        .root => |root| .{ .branch = branch, .base_ref = base_ref, .root = root },
    };
    const created = client.call(
        arena,
        .@"x-ymir/worktree/create",
        params,
    ) catch |err| switch (err) {
        error.Remote => {
            const remote_msg = client.last_error.message();
            const msg = if (remote_msg.len > 0)
                remote_msg
            else
                "Could not create worktree.";
            app.start_worktree.set_error(msg);
            return;
        },
        else => {
            app.start_worktree.busy = false;
            return err;
        },
    };
    app.start_worktree.close();
    app.start_worktree.request_list();
    const wt_project: Project = .{ .root = created.path };
    const draft = capture_draft(app);
    try create(app, client, arena, wt_project);
    app.start_worktree.clear_draft();
    if (draft.has_any()) try pin_draft_settings(app, client, arena, draft);
    if (initial_prompt.len > 0) {
        if (app.current()) |cur| {
            const session = try arena.dupe(u8, cur);
            try queue_link.submit_direct(app, client, arena, initial_prompt, .queue);
            app.btw.mark_asked(session, initial_prompt);
        }
    }
}
fn open_start_worktree(
    app: *App,
    client: *Client,
    arena: Allocator,
    index: u32,
) Error!void {
    const items = app.start_worktree.worktree_items();
    if (index >= items.len) return;
    const path = try arena.dupe(u8, items[index].path());
    try open_folder_session(app, client, arena, path);
}

fn is_worktree_git_action(action: git_panel.Action) bool {
    return switch (action) {
        .open_worktree, .remove_worktree, .merge_worktree, .refresh_worktrees => true,
        else => false,
    };
}

/// Starts a non-blocking `x-ymir/worktree/list` request for `project`.
pub fn begin_worktree_list_async(client: *Client, project: Project) Error!bool {
    if (!client.serves(.@"x-ymir/worktree/list")) return false;
    const params: wire.XWorktreeListParams = switch (project) {
        .id => |id| .{ .project = id },
        .root => |root| .{ .root = root },
    };
    client.cancel_async(.worktree_list);
    _ = client.begin_async(.worktree_list, .@"x-ymir/worktree/list", params, .{}) catch |err|
        switch (err) {
            error.Remote, error.Backlog => return false,
            else => return err,
        };
    return true;
}

/// Starts a non-blocking `x-ymir/worktree/branches` request for `project`.
pub fn begin_worktree_branches_async(client: *Client, project: Project) Error!bool {
    if (!client.serves(.@"x-ymir/worktree/branches")) return false;
    const params: wire.XWorktreeBranchesParams = switch (project) {
        .id => |id| .{ .project = id },
        .root => |root| .{ .root = root },
    };
    client.cancel_async(.worktree_branches);
    _ = client.begin_async(
        .worktree_branches,
        .@"x-ymir/worktree/branches",
        params,
        .{},
    ) catch |err| switch (err) {
        error.Remote, error.Backlog => return false,
        else => return err,
    };
    return true;
}

/// Starts a non-blocking `x-ymir/worktree/remove` request.
pub fn begin_worktree_remove_async(
    client: *Client,
    project: Project,
    path: []const u8,
    force: bool,
) Error!bool {
    if (!client.serves(.@"x-ymir/worktree/remove")) return false;
    const params: wire.XWorktreeRemoveParams = switch (project) {
        .id => |id| .{ .path = path, .force = force, .project = id },
        .root => |root| .{ .path = path, .force = force, .root = root },
    };
    client.cancel_async(.worktree_remove);
    _ = client.begin_async(
        .worktree_remove,
        .@"x-ymir/worktree/remove",
        params,
        .{},
    ) catch |err| switch (err) {
        error.Remote, error.Backlog => return false,
        else => return err,
    };
    return true;
}

/// Starts a non-blocking `x-ymir/worktree/merge` request.
pub fn begin_worktree_merge_async(
    client: *Client,
    project: Project,
    branch: []const u8,
    target: ?[]const u8,
    remove_after: bool,
) Error!bool {
    if (!client.serves(.@"x-ymir/worktree/merge")) return false;
    const params: wire.XWorktreeMergeParams = switch (project) {
        .id => |id| .{
            .branch = branch,
            .target = target,
            .remove_after = remove_after,
            .project = id,
        },
        .root => |root| .{
            .branch = branch,
            .target = target,
            .remove_after = remove_after,
            .root = root,
        },
    };
    client.cancel_async(.worktree_merge);
    _ = client.begin_async(
        .worktree_merge,
        .@"x-ymir/worktree/merge",
        params,
        .{},
    ) catch |err| switch (err) {
        error.Remote, error.Backlog => return false,
        else => return err,
    };
    return true;
}

/// The `x-ymir/git/action` of a panel action; null for one that another call or the client serves.
pub fn git_params(
    app: *const App,
    session: []const u8,
    action: git_panel.Action,
) ?wire.XGitActionParams {
    var params: wire.XGitActionParams = .{ .session = session, .op = .fetch };
    switch (action) {
        .stage_all => params.op = .stage_all,
        .unstage_all => params.op = .unstage_all,
        .discard_all => params.op = .discard_all,
        .undo_commit => params.op = .undo_commit,
        .fetch => params.op = .fetch,
        .pull => params.op = .pull,
        .push => params.op = .push,
        .op_continue => params.op = .resume_paused,
        .op_abort => params.op = .abort_paused,
        .stage_file,
        .unstage_file,
        .discard_file,
        .checkout_branch,
        .create_branch,
        .delete_branch,
        .merge_branch,
        .rebase_branch,
        .cherry_pick,
        .revert_commit,
        .stash_apply,
        .stash_pop,
        .stash_drop,
        => |target, tag| {
            params.target = target;
            params.op = switch (tag) {
                .stage_file => .stage,
                .unstage_file => .unstage,
                .discard_file => .discard,
                .checkout_branch => .switch_branch,
                .create_branch => .create_branch,
                .delete_branch => .delete_branch,
                .merge_branch => .merge,
                .rebase_branch => .rebase,
                .cherry_pick => .cherry_pick,
                .revert_commit => .revert,
                .stash_apply => .stash_apply,
                .stash_pop => .stash_pop,
                .stash_drop => .stash_drop,
                else => unreachable,
            };
            if (tag == .checkout_branch) for (app.git.branches.items) |branch| {
                if (std.mem.eql(u8, branch.name, target)) params.remote = branch.remote;
            };
        },
        .commit => |commit| {
            params.op = if (commit.amend) .amend else .commit;
            params.text = commit.message;
        },
        .rename_branch => |names| {
            params.op = .rename_branch;
            params.target = names.old_name;
            params.text = names.new_name;
        },
        .reset_commit => |reset| {
            params.op = switch (reset.mode) {
                .soft => .reset_soft,
                .mixed => .reset_mixed,
                .hard => .reset_hard,
            };
            params.target = reset.hash;
        },
        .stash_create => |stash| {
            params.op = .stash;
            params.text = stash.message;
            params.untracked = stash.flags.untracked;
            params.staged_only = stash.flags.staged;
            params.keep_index = stash.flags.keep;
        },
        .stage_hunk,
        .unstage_hunk,
        .discard_hunk,
        .open_worktree,
        .merge_worktree,
        .remove_worktree,
        .refresh_worktrees,
        .ask_agent,
        .copy_text,
        .jj,
        => return null,
    }
    return params;
}

/// Sends the panel's operation, then reads the repository again when one is due.
fn sync_git(app: *App, client: *Client) Error!void {
    const session = app.current() orelse return;
    const now = app.toasts.live_ms orelse 0;
    if (app.pending_git_action) |action| if (git_params(app, session, action)) |params| {
        _ = app.take_git_action();
        if (!client.serves(.@"x-ymir/git/action")) {
            app.toasts.push_error("This server does not support the Git panel.", now);
        } else {
            _ = client.begin_async(
                .git_action,
                .@"x-ymir/git/action",
                params,
                .{ .tag = session, .aux_u8 = @backingInt(params.op) },
            ) catch |err| switch (err) {
                error.Backlog => return app.toasts.push_error("The server is busy.", now),
                else => |other| return other,
            };
            app.git.busy = true;
        }
    };
    if (!app.git.refresh_wanted) return;
    app.git.refresh_wanted = false;
    if (!client.serves(.@"x-ymir/git/panel")) {
        app.git.loading = false;
        return;
    }
    client.cancel_async(.git_panel);
    _ = client.begin_async(
        .git_panel,
        .@"x-ymir/git/panel",
        .{ .session = session },
        .{ .tag = session },
    ) catch |err| switch (err) {
        error.Backlog => app.git.loading = false,
        else => |other| return other,
    };
}

fn sync_worktrees(app: *App, client: *Client, arena: Allocator, project: Project) Error!void {
    const start_wants_list = app.start_worktree.take_list_refresh();
    const git_wants_list = app.git.take_worktrees_refresh();
    if (start_wants_list or git_wants_list) {
        if (!try begin_worktree_list_async(client, project)) {
            app.start_worktree.mark_list_loaded();
        }
    }
    if (app.start_worktree.take_branches_refresh()) {
        if (!try begin_worktree_branches_async(client, project)) {
            app.start_worktree.mark_branches_loaded();
        }
    }
    const maybe_action = app.pending_git_action;
    if (maybe_action) |action| {
        if (!is_worktree_git_action(action)) return;
        _ = app.take_git_action();
        switch (action) {
            .open_worktree => |wt_path| {
                const duped = try arena.dupe(u8, wt_path);
                try open_folder_session(app, client, arena, duped);
            },
            .refresh_worktrees => {
                _ = try begin_worktree_list_async(client, project);
            },
            .remove_worktree => |req| {
                const duped = try arena.dupe(u8, req.path);
                app.git.busy = true;
                if (!try begin_worktree_remove_async(client, project, duped, req.force)) {
                    app.git.busy = false;
                    app.toasts.push_error(
                        "This server does not support worktree removal.",
                        app.toasts.live_ms orelse 0,
                    );
                }
            },
            .merge_worktree => |req| {
                const duped = try arena.dupe(u8, req.branch);
                app.git.busy = true;
                if (!try begin_worktree_merge_async(
                    client,
                    project,
                    duped,
                    null,
                    req.remove_after,
                )) {
                    app.git.busy = false;
                    app.toasts.push_error(
                        "This server does not support worktree merge.",
                        app.toasts.live_ms orelse 0,
                    );
                }
            },
            else => {},
        }
    }
}

fn apply_git_panel_worktrees(
    app: *App,
    arena: Allocator,
    entries: []const wire.XWorktreeEntry,
) Allocator.Error!void {
    const count = @min(entries.len, @import("../pages/start/start_view.zig").WORKTREES_MAX);
    var out = try arena.alloc(git_panel.WorktreeEntry, count);
    const cur_root = app.project_root();
    for (entries[0..count], 0..) |wt, i| {
        const ahead: u32 = if (wt.ahead > 0)
            @intCast(@min(wt.ahead, std.math.maxInt(u32)))
        else
            0;
        const behind: u32 = if (wt.behind > 0)
            @intCast(@min(wt.behind, std.math.maxInt(u32)))
        else
            0;
        out[i] = .{
            .path = wt.path,
            .branch = wt.branch,
            .head = wt.head,
            .is_current = cur_root.len > 0 and std.mem.eql(u8, cur_root, wt.path),
            .is_main = wt.is_main,
            .dirty = wt.dirty,
            .ahead = ahead,
            .behind = behind,
            .detached = wt.detached,
        };
    }
    try app.git.set_worktrees(out);
    if (count > 0) app.git.has_repo = true;
}
/// Storage -> Worktrees: reads host worktree summaries and discards requested finished/clean
/// worktrees via `x-ymir/host/summary` and `x-ymir/subagents/cleanup`.
/// reference: src/gui/app_storage.odin:53-103 (storage_worktrees)
/// The calls of Settings → Usage: the price update, the manual prices, then the summary. The
/// host serves usage through a runner: the calls go through the current session, else the
/// first one.
/// Fetches the summary for the status More Usage popover when requested.
fn sync_usage_popover(app: *App, client: *Client, arena: Allocator, project: Project) Error!void {
    app.usage_page.popover_requested = false;
    const scope = app.status.more.take_usage_fetch() orelse return;
    const listed = app.current() orelse if (app.session_count() > 0) app.session_id(0) else {
        app.status.more.set_usage_no_session();
        return;
    };
    const session = try arena.dupe(u8, listed);
    if (!client.serves(.@"x-ymir/usage.summary")) {
        app.status.more.set_usage_failed("This host does not report usage");
        return;
    }
    const wire_scope: wire.UsageScope = switch (scope) {
        .session => .session,
        .project => .project,
    };
    const offset_s = ymir_client.time.local_offset_s(@divTrunc(app.wall_ms, 1000));
    const params: wire.XUsageSummaryParams = .{
        .session = session,
        .scope = wire_scope,
        .project_id = switch (wire_scope) {
            .project => switch (project) {
                .id => |id| id,
                .root => null,
            },
            .global, .session => null,
        },
        .session_id = switch (wire_scope) {
            .session => session,
            .global, .project => null,
        },
        .include_subagents = true,
        .window = switch (wire_scope) {
            .session => .all,
            .project, .global => .d30,
        },
        .group_by = .model,
        .tz_offset_min = @intCast(std.math.clamp(@divTrunc(offset_s, 60), -840, 840)),
    };
    client.cancel_async(.usage_summary);
    _ = client.begin_async(.usage_summary, .@"x-ymir/usage.summary", params, .{
        .tag = session,
        .aux_u8 = @backingInt(UsageSummaryTarget.popover),
    }) catch |err| switch (err) {
        error.Remote => app.status.more.set_usage_failed(client.last_error.message()),
        error.Backlog => app.status.more.set_usage_failed("Too many requests in flight"),
        else => |rest| return rest,
    };
}

/// Copies `value` into a fixed `StatusMore.Text` buffer without allocating.
fn copy_payload_text(dst: anytype, value: []const u8) void {
    const n = @min(value.len, dst.bytes.len);
    @memcpy(dst.bytes[0..n], value[0..n]);
    dst.len = @intCast(n);
}

/// Fetches the last-request payload breakdown (`x-ymir/payload`) for the status Payload popover.
fn sync_payload_popover(app: *App, client: *Client, arena: Allocator) Error!void {
    if (!app.status.more.take_payload_fetch()) return;
    const current = app.current() orelse return;
    if (!client.serves(.@"x-ymir/payload")) return;
    const session = try arena.dupe(u8, current);
    const result = client.call(arena, .@"x-ymir/payload", .{
        .session = session,
    }) catch |err| switch (err) {
        error.Remote => return,
        else => |rest| return rest,
    };
    const obj = switch (result.value) {
        .object => |o| o,
        else => return,
    };
    if (obj.get("known")) |known| {
        if (known == .bool and !known.bool) return;
    }
    const StatusMore = @import("../layouts/status/status_more.zig");
    var snap: StatusMore.PayloadSnapshot = .{};
    copy_payload_text(&snap.model, app.status.model());
    if (obj.get("estimate")) |est| {
        if (est == .integer and est.integer > 0) {
            snap.total_tokens = @intCast(est.integer);
        }
    }
    var seg_tokens: u64 = 0;
    if (obj.get("segments")) |segs_val| {
        if (segs_val == .array) {
            for (segs_val.array.items) |item| {
                if (snap.segments_len >= StatusMore.PAYLOAD_SEGMENTS_MAX) break;
                if (item != .object) continue;
                var seg: StatusMore.PayloadSegment = .{};
                const name = if (item.object.get("name")) |v|
                    (if (v == .string) v.string else "")
                else
                    "";
                const kind = if (item.object.get("kind")) |v|
                    (if (v == .string) v.string else "")
                else
                    "";
                copy_payload_text(&seg.label, if (name.len > 0) name else kind);
                if (kind.len > 0 and !std.mem.eql(u8, kind, seg.label.get())) {
                    copy_payload_text(&seg.preview, kind);
                }
                if (item.object.get("tokens")) |tok| {
                    if (tok == .integer and tok.integer > 0) {
                        seg.tokens = @intCast(tok.integer);
                        seg_tokens += seg.tokens;
                    }
                }
                snap.segments[snap.segments_len] = seg;
                snap.segments_len += 1;
            }
        }
    }
    if (snap.total_tokens == 0) snap.total_tokens = seg_tokens;
    const raw_json = std.json.Stringify.valueAlloc(arena, result.value, .{}) catch "";
    snap.total_bytes = raw_json.len;
    copy_payload_text(&snap.raw_preview, raw_json);
    app.status.more.set_payload(snap);
}

/// The slot kind of the workflow requests. `ymir_client` has no kind for them, and the app sends no
/// request of this one. The studio knows each request by its id.
const WORKFLOW_SLOT: ymir_client.client.AsyncKind = .request_respond;

/// Sends what the Workflows Studio asked for. A newer request replaces the waiting one of its kind.
fn sync_workflows(app: *App, client: *Client, arena: Allocator, project: Project) Error!void {
    const studio = &app.workflows;
    for (studio.in_flight.values) |id| {
        if (id != 0 and workflow_slot(client, id) == null) studio.lose(id);
    }
    const where: Studio.Where = .{
        .project = if (project == .id) project.id else null,
        .root = if (project == .root) project.root else null,
        .session = app.current(),
    };
    while (try studio.take_call(arena, where)) |call| switch (call) {
        inline else => |params, op| {
            client.cancel_async_id(studio.in_flight.get(op));
            const id = begin_workflow(client, arena, op.method(), params) catch |err| switch (err) {
                error.Backlog => {
                    studio.fail(op, "too many requests are in flight");
                    continue;
                },
                error.LineTooLong => {
                    studio.fail(op, "the request is too large");
                    continue;
                },
                else => |rest| {
                    studio.fail(op, "the host is not connected");
                    return rest;
                },
            };
            studio.in_flight.set(op, id);
        },
    };
}

/// Sends a workflow request and returns its id. The reply comes through `drain_async`.
fn begin_workflow(
    client: *Client,
    arena: Allocator,
    comptime method: wire.WorkflowMethod,
    params: wire.WorkflowParams(method),
) ymir_client.client.Error!i64 {
    const slot = for (&client.async_slots) |*slot| {
        if (!slot.active) break slot;
    } else return error.Backlog;
    const link = client.link orelse return error.NotConnected;
    const id = client.next_id;
    var out: std.Io.Writer.Allocating = .init(arena);
    wire.write_workflow_request(&out.writer, method, id, params) catch return error.OutOfMemory;
    if (out.written().len > wire.MESSAGE_BYTES_MAX) return error.LineTooLong;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    try link.send(out.written());
    client.next_id += 1;
    // A free slot is already clear.
    slot.active = true;
    slot.kind = WORKFLOW_SLOT;
    slot.id = id;
    const timeout_ms = client.config.timeout_ms;
    const timeout: std.Io.Timeout = .{ .duration = .{
        .raw = .fromMilliseconds(timeout_ms),
        .clock = .awake,
    } };
    slot.deadline = if (timeout_ms == 0) .none else timeout.toDeadline(client.io);
    return id;
}

fn workflow_slot(
    client: *Client,
    id: i64,
) ?*@typeInfo(@FieldType(Client, "async_slots")).array.child {
    for (&client.async_slots) |*slot| {
        if (slot.active and slot.kind == WORKFLOW_SLOT and slot.id == id) return slot;
    }
    return null;
}

fn finish_workflow(app: *App, client: *Client, id: i64, timed_out: bool) Error!void {
    const slot = workflow_slot(client, id) orelse return;
    defer client.cancel_async_id(id);
    if (timed_out) return app.workflows.time_out(id);
    try app.workflows.receive(app.gpa, id, slot.line.items, app.wall_ms);
}

fn sync_profiler(app: *App, client: *Client) Error!void {
    const view = &app.profiler;
    const session = view.take_fetch() orelse return;
    if (!client.serves(.@"x-ymir/session/profile"))
        return view.set_failed("This host does not report profiles");
    client.cancel_async(.session_profile);
    _ = client.begin_async(.session_profile, .@"x-ymir/session/profile", .{
        .session = session,
    }, .{ .tag = session }) catch |err| switch (err) {
        error.Remote => view.set_failed(client.last_error.message()),
        error.Backlog => view.set_failed("Too many requests in flight"),
        else => |rest| return rest,
    };
}

fn sync_usage_page(app: *App, client: *Client, arena: Allocator, project: Project) Error!void {
    const page = &app.usage_page;
    if (!page.wants_call()) return;
    try sync_usage_popover(app, client, arena, project);
    if (!page.wants_call()) return;
    const listed = app.current() orelse if (app.session_count() > 0) app.session_id(0) else {
        _ = page.take_fetch();
        _ = page.take_override_call();
        _ = page.take_price_refresh();
        page.set_no_session();
        return;
    };
    const session = try arena.dupe(u8, listed);
    if (!client.serves(.@"x-ymir/usage.summary")) {
        _ = page.take_fetch();
        _ = page.take_override_call();
        _ = page.take_price_refresh();
        page.set_failed("This host does not report usage");
        return;
    }
    if (page.take_price_refresh()) {
        if (client.usage_price_refresh(arena, .{ .session = session })) |result| {
            page.prices_refreshed(result);
        } else |err| switch (err) {
            error.Remote => page.price_refresh_failed(client.last_error.message()),
            else => |rest| return rest,
        }
    }
    if (page.take_override_call()) |call| {
        var params = call;
        params.session = session;
        var next: std.heap.ArenaAllocator = .init(app.gpa);
        if (client.usage_price_override(next.allocator(), params)) |result| switch (params.action) {
            .list => page.set_overrides(next, result.overrides),
            .set, .delete => {
                next.deinit();
                page.override_done(params.action, result.deleted);
            },
        } else |err| {
            next.deinit();
            switch (err) {
                error.Remote => page.override_failed(client.last_error.message()),
                else => |rest| return rest,
            }
        }
    }
    const offset_s = ymir_client.time.local_offset_s(@divTrunc(app.wall_ms, 1000));
    const tz_offset_min: i32 = @intCast(std.math.clamp(@divTrunc(offset_s, 60), -840, 840));
    if (page.take_fetch()) |query| {
        const params: wire.XUsageSummaryParams = .{
            .session = session,
            .scope = query.scope,
            .project_id = switch (query.scope) {
                .project => switch (project) {
                    .id => |id| id,
                    // A folder the host did not list: the runner's own project.
                    .root => null,
                },
                .global, .session => null,
            },
            .session_id = switch (query.scope) {
                .session => session,
                .global, .project => null,
            },
            .include_subagents = query.include_subagents,
            .window = query.window,
            .provider = query.provider,
            .group_by = query.group_by,
            .tz_offset_min = tz_offset_min,
        };
        client.cancel_async(.usage_summary);
        _ = client.begin_async(.usage_summary, .@"x-ymir/usage.summary", params, .{
            .tag = session,
            .aux_u8 = @backingInt(UsageSummaryTarget.page),
        }) catch |err| switch (err) {
            error.Remote => page.set_failed(client.last_error.message()),
            error.Backlog => page.set_failed("Too many requests in flight"),
            else => |rest| return rest,
        };
    }
    if (page.take_model_fetch()) |mq| {
        const params: wire.XUsageSummaryParams = .{
            .session = session,
            .scope = mq.scope,
            .project_id = switch (mq.scope) {
                .project => switch (project) {
                    .id => |id| id,
                    .root => null,
                },
                .global, .session => null,
            },
            .session_id = switch (mq.scope) {
                .session => session,
                .global, .project => null,
            },
            .include_subagents = mq.include_subagents,
            .window = mq.window,
            .provider = mq.provider,
            .model = mq.model,
            .group_by = .model,
            .tz_offset_min = tz_offset_min,
        };
        _ = client.begin_async(.usage_summary, .@"x-ymir/usage.summary", params, .{
            .tag = session,
            .aux_u8 = @backingInt(UsageSummaryTarget.model_dialog),
        }) catch |err| switch (err) {
            error.Remote => page.set_model_failed(),
            error.Backlog => page.set_model_failed(),
            else => |rest| return rest,
        };
    }
}

fn sync_storage_worktrees(
    app: *App,
    client: *Client,
    arena: Allocator,
    project: Project,
) Error!void {
    const StoragePage = @import("../pages/settings/StoragePage.zig");
    var cleanup_runs: [StoragePage.WORKTREES_MAX][]const u8 = undefined;
    const to_clean = app.storage_page.take_cleanup_runs(&cleanup_runs);
    if (to_clean.len > 0) {
        if (client.serves(.@"x-ymir/subagents/cleanup")) {
            const params: wire.XSubagentCleanupParams = switch (project) {
                .id => |id| .{ .action = .discard, .runs = to_clean, .project = id },
                .root => |root| .{ .action = .discard, .runs = to_clean, .root = root },
            };
            const result = client.call(
                arena,
                .@"x-ymir/subagents/cleanup",
                params,
            ) catch |err| switch (err) {
                error.Remote => {
                    try report_with(
                        app,
                        client,
                        .background,
                        .project,
                        .{ .method = .@"x-ymir/subagents/cleanup" },
                        err,
                    );
                    app.storage_page.worktrees_state = .requested;
                    return;
                },
                else => return err,
            };
            if (result.failed.len > 0) {
                app.toasts.push_error(result.failed, app.toasts.live_ms orelse 0);
            }
        }
        app.storage_page.worktrees_state = .requested;
    }
    if (!app.storage_page.take_worktrees_refresh()) return;
    if (!client.serves(.@"x-ymir/host/summary")) {
        app.storage_page.set_worktrees(&.{});
        return;
    }
    const params: wire.XHostSummaryParams = switch (project) {
        .id => |id| .{ .project = id },
        .root => |root| .{ .root = root },
    };
    client.cancel_async(.host_summary);
    _ = client.begin_async(
        .host_summary,
        .@"x-ymir/host/summary",
        params,
        .{},
    ) catch |err| switch (err) {
        error.Remote, error.Backlog => {
            app.storage_page.set_worktrees(&.{});
            return;
        },
        else => return err,
    };
}

fn apply_host_summary(app: *App, summary: wire.XHostSummaryResult) void {
    const StoragePage = @import("../pages/settings/StoragePage.zig");
    var entries: [StoragePage.WORKTREES_MAX]StoragePage.Worktree = undefined;
    var count: usize = 0;
    // Active subagents with worktrees (in_use = true).
    for (summary.active_subagents) |w| {
        if (count >= entries.len) break;
        if (w.worktree.len == 0) continue;
        entries[count] = StoragePage.Worktree.init(
            w.session,
            w.worktree,
            w.base,
            0,
            false,
            false,
            0,
            true,
        );
        count += 1;
    }
    // Cleanup candidates (clean or finished worktrees).
    for (summary.cleanup_subagents) |w| {
        if (count >= entries.len) break;
        if (w.worktree.len == 0) continue;
        var bytes: u64 = 0;
        for (summary.caches) |c| {
            if (c.kind == .worktree and std.mem.eql(u8, c.path, w.worktree) and c.bytes > 0) {
                bytes = @intCast(c.bytes);
                break;
            }
        }
        var dirty = false;
        for (summary.dirty_worktrees) |d| {
            if (std.mem.eql(u8, d.run_id, w.session) or std.mem.eql(u8, d.path, w.worktree)) {
                dirty = true;
                break;
            }
        }
        entries[count] = StoragePage.Worktree.init(
            w.session,
            w.worktree,
            w.base,
            bytes,
            !dirty,
            !dirty,
            StoragePage.WORKTREE_IDLE_S,
            false,
        );
        count += 1;
    }
    // Dirty worktrees not already listed.
    for (summary.dirty_worktrees) |d| {
        if (count >= entries.len) break;
        var seen = false;
        for (entries[0..count]) |existing| {
            if (std.mem.eql(u8, existing.run_id(), d.run_id) or
                std.mem.eql(u8, existing.path(), d.path))
            {
                seen = true;
                break;
            }
        }
        if (seen) continue;
        var bytes: u64 = 0;
        for (summary.caches) |c| {
            if (c.kind == .worktree and std.mem.eql(u8, c.path, d.path) and c.bytes > 0) {
                bytes = @intCast(c.bytes);
                break;
            }
        }
        entries[count] = StoragePage.Worktree.init(
            d.run_id,
            d.path,
            d.branch,
            bytes,
            false,
            false,
            0,
            d.needs_you,
        );
        count += 1;
    }
    app.storage_page.set_worktrees(entries[0..count]);
}

/// Both spellings request a context summary, not a new prompt.
pub fn is_compact(text: []const u8) bool {
    const commands = std.StaticStringMap(void).initComptime(.{ .{"/compact"}, .{"/compress"} });
    return commands.has(std.mem.trim(u8, text, " \t\r\n"));
}

fn compact(client: *Client, arena: Allocator, id: []const u8) Error!void {
    _ = try client.call(arena, .@"context/compact", .{ .session = id });
}

fn silent_command(
    client: *Client,
    arena: Allocator,
    id: []const u8,
    text: []const u8,
) Error!void {
    _ = try client.call(arena, .@"turn/start", .{
        .session = id,
        .input = .{ .text = text },
    });
}

/// `turn/start` with the composer's text; while a turn runs the server queues it. With no open
/// session one is made first. A refusal keeps the text and shows the reason.
fn submit(
    app: *App,
    client: *Client,
    arena: Allocator,
    project: Project,
    mode: wire.TurnMode,
) Error!void {
    const typed = app.composer.text();
    if (std.mem.trim(u8, typed, " \t\r\n").len == 0) return;
    if (app.composer.editing != .none) return queue_link.save(app, client, arena);
    // "/btw question": the question goes to the side session (src/gui/app_btw.odin:44).
    if (Btw.command(typed)) |question| {
        if (app.current() == null) {
            app.composer.set_notice(.failure, "{s}", .{Btw.TEXT_FIRST});
            return;
        }
        const asked = try arena.dupe(u8, question);
        const kept = try arena.dupe(u8, typed);
        // Emptied before the side session shows: the switch keeps this draft.
        app.composer.sent();
        const shown = btw_open(app, client, arena, .side) catch |err| {
            queue_link.keep_text(app, kept);
            return err;
        };
        if (!shown) {
            app.composer.set_text(kept);
            return;
        }
        if (asked.len == 0) return;
        app.composer.set_text(asked);
    }
    const plan_view = @import("../pages/plan/plan_view.zig");
    if (try plan_view.local_action(
        &app.plan,
        app.gpa,
        app.project_root(),
        app.current(),
        false,
        typed,
    )) {
        try read_plan(app, client, arena, project);
        return;
    }
    // Opening the first session clears draft options. Capture this submission first.
    var draft: ?DraftSettings = null;
    if (app.current() == null) {
        const captured = capture_draft(app);
        try create(app, client, arena, project);
        if (captured.has_any()) {
            draft = captured;
            app.pin_draft_settings = true;
        }
    }
    if (app.pin_draft_settings) try pin_draft_settings(app, client, arena, draft);
    const session = try arena.dupe(u8, app.current().?);
    if (is_compact(app.composer.text())) {
        compact(client, arena, session) catch |err|
            return report_with(
                app,
                client,
                .user_action,
                active_origin(app),
                .{ .method = .@"context/compact" },
                err,
            );
        app.composer.sent();
        return;
    }
    switch (@import("../pages/settings/SandboxView.zig").parse_command(app.composer.text())) {
        .not_command => {},
        .invalid => {
            app.composer.set_notice(.failure, "Usage: /ymir-sandbox on|off", .{});
            return;
        },
        .set => |sb_mode| {
            const kept = try arena.dupe(u8, typed);
            app.composer.sent();
            write_sandbox(app, client, arena, session, .{
                .set = .{
                    .scope = .session,
                    .key = .sandbox,
                    .value = .{ .sandbox = sb_mode },
                },
            }) catch |err| {
                queue_link.keep_text(app, kept);
                return err;
            };
            return;
        },
    }
    if (app.has_pending_turn_start(session) or
        (mode == .queue and (app.command_running() or (app.turn_running() and !app.queue_update))))
    {
        return queue_link.enqueue(app, session, mode);
    }
    try queue_link.submit(app, client, arena, mode);
}

/// `turn/start` with `app.direct_prompt` without touching the composer draft.
fn send_prompt(
    app: *App,
    client: *Client,
    arena: Allocator,
    project: Project,
) Error!void {
    const raw = app.direct_prompt_text();
    if (std.mem.trim(u8, raw, " \t\r\n").len == 0) {
        app.clear_direct_prompt();
        return;
    }
    const body = try arena.dupe(u8, raw);
    app.clear_direct_prompt();
    errdefer queue_link.keep_text(app, body);
    var draft: ?DraftSettings = null;
    if (app.current() == null) {
        const captured = capture_draft(app);
        try create(app, client, arena, project);
        if (captured.has_any()) {
            draft = captured;
            app.pin_draft_settings = true;
        }
    }
    if (app.pin_draft_settings) try pin_draft_settings(app, client, arena, draft);
    const session = try arena.dupe(u8, app.current().?);
    if (app.turn_running() or app.command_running() or app.has_pending_turn_start(session)) {
        return queue_link.enqueue_text(app, session, body, .queue);
    }
    try queue_link.submit_direct(app, client, arena, body, .queue);
    app.btw.mark_asked(session, body);
}

/// Shows the side session of the open session, a new copy (`session/fork` side "btw") when it
/// has none. When `which == .reopen` (⌘⇧T), reopens the last closed used side session if one
/// exists. False when it cannot; the notice says why (src/gui/app_btw.odin:44, btw_open).
fn btw_open(app: *App, client: *Client, arena: Allocator, which: Btw.Open) Error!bool {
    const current = app.current() orelse {
        app.composer.set_notice(.failure, "{s}", .{Btw.TEXT_FIRST});
        return false;
    };
    const parent = try arena.dupe(u8, app.btw.parent_of(current));
    app.btw_closing = null;
    if (app.btw.side_of(parent)) |known| {
        const side = try arena.dupe(u8, known);
        if (app.active_subagent_tab() != null) app.activate_subagent_tab(null);
        if (!std.mem.eql(u8, side, current)) try open(app, client, arena, side);
        app.focus = .composer;
        return true;
    }
    if (which == .reopen) {
        if (app.btw.last_of(parent)) |last_known| {
            // The parent can still wait for its settings: read them before its mode is used.
            if (client.has_async_tag(.settings_read, current)) {
                try read_session(app, client, arena, parent);
            }
            const parent_mode: ?status_file.Mode = if (!app.btw.is_side(current))
                if (app.status.current[status_file.MODE_SETTING]) |idx|
                    @fromBackingInt(@intCast(idx))
                else
                    null
            else
                null;
            const side = try arena.dupe(u8, last_known);
            try app.btw.reopen(parent, side);
            if (open(app, client, arena, side)) |_| {
                if (parent_mode) |mode| {
                    try apply_btw_mode(app, client, arena, side, mode);
                }
                if (app.active_subagent_tab() != null) app.activate_subagent_tab(null);
                app.focus = .composer;
                return true;
            } else |err| switch (err) {
                error.Remote => {
                    _ = app.btw.close(parent);
                    app.btw.clear_last(parent);
                },
                else => return err,
            }
        }
    }
    const params: wire.ForkParams = .{ .session = parent, .side = "btw" };
    const forked = client.call(arena, .@"session/fork", params) catch |err| {
        try report_with(
            app,
            client,
            .user_action,
            active_origin(app),
            .{ .method = .@"session/fork" },
            err,
        );
        return false;
    };
    try app.btw.set(parent, forked.session.id);
    try open(app, client, arena, forked.session.id);
    if (app.active_subagent_tab() != null) app.activate_subagent_tab(null);
    app.focus = .composer;
    return true;
}

/// Returns from an active `/btw` side tab to its parent session, keeping the `/btw` tab open
/// (src/gui/app_btw.odin:80, btw_leave).
fn btw_leave(app: *App, client: *Client, arena: Allocator) Error!void {
    if (app.active_subagent_tab() != null) app.activate_subagent_tab(null);
    const current = app.current() orelse return;
    if (!app.btw.is_side(current)) return;
    const parent = try arena.dupe(u8, app.btw.parent_of(current));
    try open_sidebar(app, client, arena, parent);
}

/// Closes the `/btw` side tab of the current session (src/gui/app_btw.odin:85, btw_close):
/// returns to its parent if active, removes an unused copy on the host, or closes the runner of
/// a used copy so ⌘⇧T can reopen it with its history. It waits for no reply. A parent that is
/// not warm shows when its subscribe reply comes, and `finish_btw_close` then ends the side.
fn btw_close(app: *App, client: *Client, arena: Allocator, project: Project) Error!void {
    if (app.btw_closing != null) return;
    const current = app.current() orelse return;
    const parent = try arena.dupe(u8, app.btw.parent_of(current));
    const side = try arena.dupe(u8, app.btw.side_of(parent) orelse return);
    if (std.mem.eql(u8, current, side)) {
        try open_sidebar(app, client, arena, parent);
        if (app.opening != null) {
            app.btw_closing = .of(side);
            return;
        }
    }
    try btw_end(app, client, arena, project, side);
}

/// Ends the side of a `btw_close` that waited, once another session shows. The side stays open
/// when the open of its parent failed.
fn finish_btw_close(app: *App, client: *Client, arena: Allocator, project: Project) Error!void {
    const closing = &(app.btw_closing orelse return);
    const side = try arena.dupe(u8, closing.text());
    if (std.mem.eql(u8, app.current() orelse "", side)) {
        if (app.opening == null) app.btw_closing = null;
        return;
    }
    app.btw_closing = null;
    try btw_end(app, client, arena, project, side);
}

/// Drops `side` from the views and asks the host to remove it (unused) or to end its runner.
fn btw_end(
    app: *App,
    client: *Client,
    arena: Allocator,
    project: Project,
    side: []const u8,
) Error!void {
    const parent = try arena.dupe(u8, app.btw.parent_of(side));
    const closed = app.btw.close(parent) orelse return;
    _ = app.warm_sessions.evict(side);
    _ = app.close_open(side);
    if (client.delivered_seq(side) != null) {
        _ = try client.unsubscribe(side);
    }
    if (closed.used or !client.serves(.@"x-ymir/session/trash")) {
        return begin_side_close(client, side);
    }
    const params: wire.XSessionTrashParams = switch (project) {
        .id => |id| .{ .session = side, .project = id, .force = true },
        .root => |root| .{ .session = side, .root = root, .force = true },
    };
    _ = try client.begin_async(.side_trash, .@"x-ymir/session/trash", params, .{ .tag = side });
}

fn begin_side_close(client: *Client, side: []const u8) Error!void {
    const params: wire.Params(.@"session/close") = .{ .session = side, .force = true };
    _ = try client.begin_async(.side_close, .@"session/close", params, .{ .tag = side });
}

/// `command/interrupt` of the running shell line, else `turn/interrupt` of the open session;
/// a refusal (nothing runs) shows its reason.
fn interrupt(app: *App, client: *Client, arena: Allocator) Error!void {
    const session = try arena.dupe(u8, app.current() orelse return);
    if (app.command_running()) {
        const item = try arena.dupe(u8, app.shell_item());
        const params: wire.Params(.@"command/interrupt") = .{ .session = session, .item = item };
        _ = client.call(arena, .@"command/interrupt", params) catch |err| switch (err) {
            error.Remote => return app.composer.refused(&client.last_error),
            else => |other| return other,
        };
        return;
    }
    if (app.turn_running()) try queue_link.clear(app, client, arena);
    _ = client.call(arena, .@"turn/interrupt", .{ .session = session }) catch |err| switch (err) {
        error.Remote => {
            app.clear_stopping_ms(session);
            return app.composer.refused(&client.last_error);
        },
        else => |other| return other,
    };
}

fn stop_turn_at(app: *App, client: *Client, arena: Allocator, index: u32) Error!void {
    if (index >= app.session_count()) return;
    if (app.is_active_session(index)) return interrupt(app, client, arena);
    const session = try arena.dupe(u8, app.session_id(index));
    _ = client.call(arena, .@"turn/interrupt", .{ .session = session }) catch |err| switch (err) {
        error.Remote => return app.composer.refused(&client.last_error),
        else => |other| return other,
    };
}

/// The row menu's End session of a session that is not open here
/// (src/gui/app_end_session.odin:85): the host closes an idle runner at once; for a busy one it
/// says why, and the dialog asks before an end with force.
fn end_request(app: *App, client: *Client, arena: Allocator, session: []const u8) Error!void {
    _ = client.call(arena, .@"session/close", .{ .session = session }) catch |err| switch (err) {
        error.Remote => {
            const remote = &client.last_error;
            if (remote.kind != .conflict) return err;
            _ = app.end_session.ask(session, remote.message(), false);
            return;
        },
        else => |other| return other,
    };
    _ = app.warm_sessions.evict(session);
    app.toasts.push(.info, "Session ended", (app.toasts.live_ms orelse 0) +| toasts_file.ERROR_MS);
}

/// The dialog's End session (src/gui/app_end_session.odin:108): the host ends the runner with
/// force; a refusal says why in a toast.
fn quit_pause_subagents(app: *App, client: *Client, arena: Allocator) Error!void {
    defer app.quit_dialog.pause_completed();
    if (!client.serves(.@"subagents/pause")) return;
    const n = app.subagent_count();
    for (0..n) |i| {
        const idx: u32 = @intCast(i);
        if (app.subagents.states[idx] != .running) continue;
        const subagent_id = try arena.dupe(u8, app.subagents.session_id(idx));
        const pause_params: wire.Params(.@"subagents/pause") = .{ .session = subagent_id };
        _ = client.call(arena, .@"subagents/pause", pause_params) catch |err| switch (err) {
            error.Remote => continue,
            else => |other| return other,
        };
    }
}

/// Settings > Subagents to the host (`x-ymir/subagents/limits`), which writes them where every
/// project's scheduler reads them. Edge-triggered, as limits_due
/// (src/agent/ymir_subagents.odin:248-266): the first send on a link writes only where no limits
/// are yet, a later one only when the Settings change, so the last change of any window wins.
pub fn sync_limits(app: *App, client: *Client, arena: Allocator) LinkError!void {
    sync_subagent_limits(app, client, arena) catch |err|
        return report_with(
            app,
            client,
            .background,
            .project,
            .{ .method = .@"x-ymir/subagents/limits" },
            err,
        );
}

fn sync_subagent_limits(app: *App, client: *Client, arena: Allocator) Error!void {
    if (!client.serves(.@"x-ymir/subagents/limits")) return;
    const sync = &app.limits_sync;
    const global = std.math.clamp(app.subagents_max, 1, state_file.SUBAGENTS_MAX);
    const session = std.math.clamp(app.subagents_max_session, 1, state_file.SUBAGENTS_MAX);
    if (sync.started and sync.global == global and sync.session == session) return;
    const missing = !sync.started;
    // Marked first: a refusal is a notice once, not a request at every frame.
    sync.* = .{ .global = global, .session = session, .started = true };
    const params: wire.Params(.@"x-ymir/subagents/limits") = .{
        .global = @intCast(global),
        .session = @intCast(session),
        .missing = missing,
    };
    _ = try client.call(arena, .@"x-ymir/subagents/limits", params);
}

/// A paused subagent's Resume (subagent_resume and wm_tick, app_subagent_model.odin:177-221):
/// the host wakes it; a toast says "Resume: <run>", or "Resume: <why>" when the host refuses.
fn subagent_resume(app: *App, client: *Client, arena: Allocator) Error!void {
    const pending = app.pending_resume orelse return;
    app.pending_resume = null;
    if (!client.serves(.@"subagents/resume")) return;
    const run = try arena.dupe(u8, pending.get());
    const until = (app.toasts.live_ms orelse 0) +| toasts_file.ERROR_MS;
    _ = client.call(arena, .@"subagents/resume", .{ .session = run }) catch |err| switch (err) {
        error.Remote => {
            const why = try arena.print("Resume: {s}", .{client.last_error.message()});
            app.toasts.push(.failure, why, until);
            return;
        },
        else => |other| return other,
    };
    app.toasts.push(.info, try arena.print("Resume: {s}", .{run}), until);
}

/// A subagent's model pick (`subagents/set_model`): a toast says the change, or why the host
/// refused it.
/// reference: src/gui/app_subagent_model.odin:222-224 (wm_tick), :117 (subagent_apply_text).
fn set_subagent_model(
    app: *App,
    client: *Client,
    arena: Allocator,
    pick: palette_file.SubagentPick,
) Error!void {
    var params: wire.Params(.@"subagents/set_model") = .{
        .session = try arena.dupe(u8, pick.subagent.get()),
    };
    const sent = switch (pick.chosen) {
        .model, .typed => blk: {
            const write = app.palette.write_of(pick.chosen) orelse return;
            if (write.value != .string) return;
            params.model = try arena.dupe(u8, write.value.string);
            break :blk params.model.?;
        },
        .thinking => |level| blk: {
            params.thinking = @tagName(level);
            break :blk params.thinking.?;
        },
        else => return,
    };
    const now = app.toasts.live_ms orelse 0;
    var text_buffer: [toasts_file.TEXT_BYTES_MAX]u8 = undefined;
    _ = client.call(arena, .@"subagents/set_model", params) catch |err| switch (err) {
        error.Remote => {
            const why = client.last_error.message();
            const text = std.mem.print(&text_buffer, "Change model…: {s}", .{why}) catch why;
            return app.toasts.push_error(text, now);
        },
        else => |other| return other,
    };
    const text = std.mem.print(&text_buffer, "{s} → {s}", .{ params.session, sent }) catch sent;
    app.toasts.push(.info, text, now +| toasts_file.ERROR_MS);
}

fn dispatch_cleanup_request(
    app: *App,
    client: *Client,
    arena: Allocator,
    project: Project,
) Error!void {
    const req = app.cleanup_pending orelse app.cleanup.take_request() orelse return;
    app.cleanup_pending = null;
    if (!client.serves(.@"x-ymir/subagents/cleanup")) {
        apply_cleanup_error(app, req, "Subagent cleanup requires host support");
        return;
    }
    const runs = try arena.alloc([]const u8, req.count);
    for (0..req.count) |i| {
        runs[i] = try arena.dupe(u8, req.id_at(@intCast(i)));
    }
    const wire_action: wire.XSubagentCleanupAction = switch (req.action) {
        .plan => .plan,
        .keep => .keep,
        .retry => .retry,
        .discard => .discard,
    };
    const params: wire.XSubagentCleanupParams = switch (project) {
        .id => |id| .{ .action = wire_action, .runs = runs, .project = id },
        .root => |root| .{ .action = wire_action, .runs = runs, .root = root },
    };
    const res = client.call(arena, .@"x-ymir/subagents/cleanup", params) catch |err| switch (err) {
        error.Remote => {
            const msg = client.last_error.message();
            const failed = if (msg.len > 0) msg else "Subagent cleanup failed";
            apply_cleanup_error(app, req, failed);
            return;
        },
        else => |other| return other,
    };
    switch (req.action) {
        .plan => {
            const trees = try arena.alloc(CleanupDialog.DiscardTree, res.plan.len);
            for (res.plan, 0..) |item, i| {
                trees[i] = .{ .path = item.path, .branch = item.branch };
            }
            app.cleanup.apply_plan(req.generation, trees, &.{}, res.failed);
        },
        .keep, .retry, .discard => {
            app.cleanup.apply_result(req.generation, res.ended, res.failed);
        },
    }
}

fn apply_cleanup_error(app: *App, req: CleanupDialog.PendingRequest, message: []const u8) void {
    switch (req.action) {
        .plan => app.cleanup.apply_plan(req.generation, &.{}, &.{}, message),
        .keep, .retry, .discard => app.cleanup.apply_result(req.generation, &.{}, message),
    }
}

fn end_session(
    app: *App,
    client: *Client,
    arena: Allocator,
    project: Project,
    session: []const u8,
    trash: bool,
) Error!void {
    const now = app.toasts.live_ms orelse 0;
    const target = try arena.dupe(u8, session);
    if (app.current()) |cur| {
        if (std.mem.eql(u8, cur, target)) {
            if (app.close_session(target, false, now) == .blocked) {
                app.toasts.push_error(EndSession.STILL_OPEN_TEXT, now);
                return;
            }
            if (app.current()) |after| if (std.mem.eql(u8, after, target)) {
                app.toasts.push_error(EndSession.STILL_OPEN_TEXT, now);
                return;
            };
        }
    }
    const params: wire.Params(.@"session/close") = .{ .session = target, .force = true };
    _ = client.call(arena, .@"session/close", params) catch |err| switch (err) {
        error.Remote => {
            var buffer: [ymir_client.client.ERROR_MESSAGE_BYTES_MAX + 96]u8 = undefined;
            const text = EndSession.format_in_use(&buffer, client.last_error.message());
            app.toasts.push_error(text, now);
            return;
        },
        else => |other| return other,
    };
    _ = app.warm_sessions.evict(target);
    if (trash) {
        if (!client.serves(.@"x-ymir/session/trash")) {
            app.toasts.push_error("Move to Trash is not available on this host", now);
            return;
        }
        const trash_params: wire.XSessionTrashParams = switch (project) {
            .id => |id| .{ .session = target, .project = id, .force = true },
            .root => |root| .{ .session = target, .root = root, .force = true },
        };
        const trashed = client.call(
            arena,
            .@"x-ymir/session/trash",
            trash_params,
        ) catch |err| switch (err) {
            error.Remote => {
                var buffer: [ymir_client.client.ERROR_MESSAGE_BYTES_MAX + 96]u8 = undefined;
                const text = EndSession.format_in_use(&buffer, client.last_error.message());
                app.toasts.push_error(text, now);
                return;
            },
            else => |other| return other,
        };
        if (!trashed.trashed) {
            const msg = if (trashed.held_outside)
                EndSession.HELD_OUTSIDE_TEXT
            else
                "Could not move session to Trash";
            app.toasts.push_error(msg, now);
            return;
        }
        try load_sessions(app, client, arena, project);
        const scope_arg = switch (project) {
            .id => |id| id,
            .root => |root| root,
        };
        app.toasts.push_undo("Moved to Trash", .untrash_session, target, scope_arg, 0, now);
        return;
    }
    app.toasts.push(.info, "Session ended", now +| toasts_file.ERROR_MS);
}

fn untrash_session(
    app: *App,
    client: *Client,
    arena: Allocator,
    project: Project,
    session: []const u8,
) Error!void {
    const now = app.toasts.live_ms orelse 0;
    const target = try arena.dupe(u8, session);
    if (!client.serves(.@"x-ymir/session/untrash")) {
        app.toasts.push_error("Restore from Trash is not available on this host", now);
        return;
    }
    const params: wire.XSessionUntrashParams = switch (project) {
        .id => |id| .{ .session = target, .project = id },
        .root => |root| .{ .session = target, .root = root },
    };
    const res = client.call(arena, .@"x-ymir/session/untrash", params) catch |err| switch (err) {
        error.Remote => {
            const msg = client.last_error.message();
            app.toasts.push_error(
                if (msg.len > 0) msg else "Could not restore session from Trash",
                now,
            );
            return;
        },
        else => |other| return other,
    };
    if (!res.restored) {
        app.toasts.push_error("Could not restore session from Trash", now);
        return;
    }
    try load_sessions(app, client, arena, project);
    app.toasts.push(.info, "Session restored", now +| toasts_file.ERROR_MS);
}

/// `request/respond` with the card's answer. The card hides until `request.resolved` comes; a
/// refusal (another client answered first) shows its reason.
fn respond(app: *App, client: *Client, arena: Allocator, answer: card_file.Answer) Error!void {
    const session = try arena.dupe(u8, app.current() orelse return);
    const request = try arena.dupe(u8, app.card.request());
    const index = app.timeline.find(request) orelse return;
    const view = app.timeline.row(index);
    const decision = try card_file.decision_json(arena, &app.card, view, answer);
    app.card.answered = true;
    const params: wire.Params(.@"request/respond") = .{
        .session = session,
        .request = request,
        .decision = decision,
    };
    _ = client.call(arena, .@"request/respond", params) catch |err| switch (err) {
        error.Remote => return app.composer.refused(&client.last_error),
        else => |other| return other,
    };
}

/// Sends a `{ cancelled = true }` response for every pending open dialog collected by
/// `app.cancel_all_dialogs` (src/gui/app_dialogs.odin:75).
fn cancel_pending_dialogs(app: *App, client: *Client, arena: Allocator) Error!void {
    var pending = app.pending_dialog_cancels;
    app.pending_dialog_cancels.clear();
    for (pending.slice()) |entry| {
        const session = try arena.dupe(u8, entry.session());
        const request = try arena.dupe(u8, entry.request());
        var decision_obj: std.json.ObjectMap = .empty;
        try decision_obj.put(arena, "cancelled", .{ .bool = true });
        const params: wire.Params(.@"request/respond") = .{
            .session = session,
            .request = request,
            .decision = .{ .object = decision_obj },
        };
        _ = client.call(arena, .@"request/respond", params) catch |err| switch (err) {
            error.Remote => continue,
            else => |other| return other,
        };
    }
}

/// Change the skill in the session and reload the two lists. A refusal shows its reason.
fn set_skill(
    app: *App,
    client: *Client,
    arena: Allocator,
    index: u32,
    on: bool,
) Error!void {
    const session = try arena.dupe(u8, app.current() orelse return);
    const entries = app.palette.entries.items;
    if (index >= entries.len or entries[index].kind != .skill) return;
    const label = app.palette.text(entries[index].name);
    const name = try arena.dupe(
        u8,
        @import("../pages/chat/composer/skills_menu.zig").skill_name(label),
    );
    const params: wire.SkillsSetParams = .{ .session = session, .name = name, .on = on };
    _ = client.call(arena, .@"skills/set", params) catch |err| switch (err) {
        error.Remote => return app.composer.refused(&client.last_error),
        else => |other| return other,
    };
    try begin_palette_load_async(app, client, true);
}

/// Catalog names are optional; a refused list leaves an id in the footer.
fn load_model_catalog(
    app: *App,
    client: *Client,
    arena: Allocator,
    session: []const u8,
) Error!wire.ModelListResult {
    var models: wire.ModelListResult = .{};
    if (client.serves(.@"model/list")) {
        models = client.call(arena, .@"model/list", .{ .session = session }) catch |err|
            switch (err) {
                error.Remote => .{},
                else => |other| return other,
            };
    }
    app.status.set_model_catalog(models.models);
    app.status.model_catalog_due = false;
    return models;
}

/// Copy a saved draft model and effort to the session before it receives its first prompt.
fn pin_draft_settings(
    app: *App,
    client: *Client,
    arena: Allocator,
    captured: ?DraftSettings,
) Error!void {
    const id = app.current().?;
    const model = if (captured) |*d| d.model() else app.status.model();
    const level = if (captured) |*d| d.thinking else @tagName(app.status.thinking_level());
    const thinking_ro = if (captured) |*d| d.thinking_read_only else app.status.thinking_read_only();
    const mode = if (captured) |*d|
        d.mode
    else if (app.draft_mode) |m|
        mode_setting_name(m)
    else
        null;
    var values: std.json.ObjectMap = .empty;
    if (model.len != 0) try values.put(arena, "model", .{ .string = model });
    if (!thinking_ro and level.len != 0) {
        try values.put(arena, "thinking", .{ .string = level });
    }
    if (mode) |m| try values.put(arena, "mode", .{ .string = m });
    if (values.count() > 0) {
        _ = try client.call(arena, .@"settings/write", .{
            .session = id,
            .scope = .session,
            .values = .{ .object = values },
        });
    }
    app.pin_draft_settings = false;
    app.draft_mode = null;
    try read_session(app, client, arena, id);
}

fn project_catalog_params(project: Project) wire.ModelListParams {
    return switch (project) {
        .id => |id| .{ .session = "", .project = id },
        .root => |root| .{ .session = "", .root = root },
    };
}

/// Starts a non-blocking `model/list` for the current project when no session is open,
/// reusing an already in-flight project catalog request for the current generation.
fn begin_project_catalog_async(
    app: *App,
    client: *Client,
    project: Project,
) Error!void {
    if (!client.serves(.@"model/list")) return;
    if (app.open_details == null and client.catalog_id != null and
        app.palette_load.project_catalog_gen == app.palette_load.generation)
    {
        return;
    }
    try client.begin_catalog_params(project_catalog_params(project));
    app.palette_load.project_catalog_gen = app.palette_load.generation;
}

fn finish_project_catalog(app: *App, client: *Client, arena: Allocator) Error!bool {
    if (app.open_details != null or client.catalog_id == null) return false;
    if (client.catalog_wait_ms() != 0) return false;
    if (app.current() == null and
        app.palette_load.project_catalog_gen != app.palette_load.generation)
    {
        _ = client.take_catalog(arena) catch |err| switch (err) {
            error.Closed, error.NotConnected => return err,
            else => {},
        };
        return false;
    }
    const models = client.take_catalog(arena) catch |err| {
        const origin: ReportOrigin = if (app.current() != null) .main else .project;
        try report_with(app, client, .background, origin, .{ .method = .@"model/list" }, err);
        return true;
    };
    app.status.set_model_catalog(models.models);
    app.status.model_catalog_due = false;
    if (app.current() == null) {
        try app.palette.fill(app.gpa, .{ .skills = models.skills }, models, &.{});
        // No session can load a skill yet: a choice goes in the prompt.
        app.skills.removable = false;
    } else {
        resolve_status_model_name(app);
        if (app.open_palette_due) {
            app.open_palette_due = false;
            try begin_palette_load_async(app, client, false);
        }
    }
    return true;
}

fn cancel_palette_async(app: *App, client: *Client) void {
    client.cancel_async(.commands_list);
    app.palette_load.cancel();
}

/// Dispatches the open session's palette lists asynchronously without blocking the frame loop:
/// commands and skills, models, settings schema, providers, and current setting values.
/// Deduplicates while a refresh for the same session is already in flight unless `force` is true.
fn begin_palette_load_async(app: *App, client: *Client, force: bool) Error!void {
    const session = app.current() orelse return;
    if (!force and app.palette_load.in_flight_for(session)) return;
    cancel_palette_async(app, client);
    const gen = app.palette_load.begin(app.gpa, session);
    const gen_i64: i64 = @bitCast(gen);
    app.skills.removable = client.serves(.@"skills/set");

    if (client.begin_async(
        .commands_list,
        .@"commands/list",
        .{ .session = session },
        .{
            .tag = session,
            .aux_i64 = gen_i64,
            .aux_u8 = @backingInt(PaletteAsyncStep.commands),
        },
    )) |_| {
        app.palette_load.core_pending.commands = true;
    } else |err| switch (err) {
        error.Backlog => {},
        else => {
            cancel_palette_async(app, client);
            return err;
        },
    }

    if (client.serves(.@"model/list")) {
        if (client.begin_async(
            .commands_list,
            .@"model/list",
            .{ .session = session },
            .{
                .tag = session,
                .aux_i64 = gen_i64,
                .aux_u8 = @backingInt(PaletteAsyncStep.models),
            },
        )) |_| {
            app.palette_load.core_pending.models = true;
        } else |err| switch (err) {
            error.Backlog => {},
            else => {
                cancel_palette_async(app, client);
                return err;
            },
        }
    }

    if (client.begin_async(
        .commands_list,
        .@"settings/schema",
        .{ .session = session },
        .{
            .tag = session,
            .aux_i64 = gen_i64,
            .aux_u8 = @backingInt(PaletteAsyncStep.schema),
        },
    )) |_| {
        app.palette_load.core_pending.schema = true;
    } else |err| switch (err) {
        error.Backlog => {},
        else => {
            cancel_palette_async(app, client);
            return err;
        },
    }

    // The providers' names and key states head the model groups.
    if (client.serves(.@"x-ymir/providers/list")) {
        if (client.begin_async(
            .commands_list,
            .@"x-ymir/providers/list",
            .{ .session = session },
            .{
                .tag = session,
                .aux_i64 = gen_i64,
                .aux_u8 = @backingInt(PaletteAsyncStep.providers),
            },
        )) |_| {
            app.palette_load.extra_pending.providers = true;
        } else |err| switch (err) {
            error.Backlog => {},
            else => {
                cancel_palette_async(app, client);
                return err;
            },
        }
    }

    // No keys: the values of every key.
    if (client.begin_async(
        .commands_list,
        .@"settings/read",
        .{ .session = session },
        .{
            .tag = session,
            .aux_i64 = gen_i64,
            .aux_u8 = @backingInt(PaletteAsyncStep.settings),
        },
    )) |_| {
        app.palette_load.extra_pending.settings = true;
    } else |err| switch (err) {
        error.Backlog => {},
        else => {
            cancel_palette_async(app, client);
            return err;
        },
    }

    if (client.serves(.@"session/policy_log")) {
        if (client.begin_async(
            .commands_list,
            .@"session/policy_log",
            .{
                .session = session,
                .limit = @import("../pages/settings/SandboxView.zig").POLICY_LOG_MAX,
            },
            .{
                .tag = session,
                .aux_i64 = gen_i64,
                .aux_u8 = @backingInt(PaletteAsyncStep.policy_log),
            },
        )) |_| {
            app.palette_load.extra_pending.policy_log = true;
        } else |err| switch (err) {
            error.Backlog => {},
            else => {
                cancel_palette_async(app, client);
                return err;
            },
        }
    }

    app.palette_load.finish_if_idle();
}

/// Commits the staged core replies once commands, models, and schema have all settled, then
/// dispatches any schema-dependent follow-ups (`model_tools`, `context`, auto-skills).
fn finish_palette_core(
    app: *App,
    client: *Client,
    session: []const u8,
    gen: u64,
) Error!void {
    app.palette_load.core_applied = true;
    const commands = app.palette_load.commands;
    const models = app.palette_load.models;
    const settings = app.palette_load.settings;
    const any_ok = app.palette_load.core_any_ok;
    defer app.palette_load.clear_stage();

    if (!client.serves(.@"model/list")) {
        app.status.set_model_catalog(&.{});
        app.status.model_catalog_due = false;
    } else if (models.models.len > 0) {
        app.status.set_model_catalog(models.models);
    }
    if (any_ok or !app.palette.loaded) {
        try app.palette.fill(app.gpa, commands, models, settings);
        app.continuation.set_from_commands(commands.commands);
    }
    app.skills.removable = client.serves(.@"skills/set");

    const gen_i64: i64 = @bitCast(gen);
    if (app.palette.model_tools.supported) {
        if (client.begin_async(
            .commands_list,
            .@"settings/read",
            .{
                .session = session,
                .scope = .global,
                .keys = &.{ model_tools.DEFAULT_KEY, model_tools.KEY },
            },
            .{
                .tag = session,
                .aux_i64 = gen_i64,
                .aux_u8 = @backingInt(PaletteAsyncStep.model_tools),
            },
        )) |_| {
            app.palette_load.extra_pending.model_tools = true;
        } else |err| switch (err) {
            error.Backlog => {},
            else => return err,
        }
    }
    if (app.palette.schema.context != null) {
        if (client.begin_async(
            .commands_list,
            .@"settings/read",
            .{
                .session = session,
                .scope = .global,
                .keys = &.{"context"},
            },
            .{
                .tag = session,
                .aux_i64 = gen_i64,
                .aux_u8 = @backingInt(PaletteAsyncStep.context),
            },
        )) |_| {
            app.palette_load.extra_pending.context = true;
        } else |err| switch (err) {
            error.Backlog => {},
            else => return err,
        }
    }
    if (client.serves(.@"skills/set") and
        app.auto_skills_guard < @import("../app.zig").AUTO_SKILLS_MAX)
    {
        if (app.auto_skills_tick()) |skill_idx| {
            const entries = app.palette.entries.items;
            if (skill_idx < entries.len and entries[skill_idx].kind == .skill) {
                const label = app.palette.text(entries[skill_idx].name);
                const name = @import("../pages/chat/composer/skills_menu.zig").skill_name(label);
                app.auto_skills_guard += 1;
                if (client.begin_async(
                    .commands_list,
                    .@"skills/set",
                    .{ .session = session, .name = name, .on = true },
                    .{
                        .tag = session,
                        .aux_i64 = gen_i64,
                        .aux_u8 = @backingInt(PaletteAsyncStep.auto_skill),
                    },
                )) |_| {
                    app.palette_load.extra_pending.auto_skill = true;
                } else |err| switch (err) {
                    error.Backlog => {},
                    else => return err,
                }
            }
        }
    }
}

fn read_context(
    client: *Client,
    arena: Allocator,
    session: []const u8,
) ymir_client.client.Error!wire.Value {
    const read = try client.call(arena, .@"settings/read", .{
        .session = session,
        .scope = .global,
        .keys = &.{"context"},
    });
    return if (read.settings.len == 0) .null else read.settings[0].value;
}

/// The wire replaces the whole object. Keep all other members, including unknown ones.
pub fn edit_context(
    arena: Allocator,
    current: wire.Value,
    edit: schema_file.ContextEdit,
) Allocator.Error!wire.Value {
    var object: std.json.ObjectMap = .empty;
    if (current == .object) object = try current.object.clone(arena);
    errdefer object.deinit(arena);
    const key = @tagName(edit.limit);
    if (edit.value) |value| {
        try object.put(arena, key, .{ .integer = value });
    } else {
        _ = object.orderedRemove(key);
    }
    if (object.count() > 0) return .{ .object = object };
    object.deinit(arena);
    return .null;
}

fn write_context(
    app: *App,
    client: *Client,
    arena: Allocator,
    session: []const u8,
    edit: schema_file.ContextEdit,
) Error!void {
    const current = read_context(client, arena, session) catch |err| switch (err) {
        error.Remote => return app.composer.refused(&client.last_error),
        else => |other| return other,
    };
    const value = try edit_context(arena, current, edit);
    _ = client.call(arena, .@"settings/write", .{
        .session = session,
        .scope = .global,
        .key = "context",
        .value = value,
    }) catch |err| switch (err) {
        error.Remote => return app.composer.refused(&client.last_error),
        else => |other| return other,
    };
    app.take_setting(.{ .key = "context", .value = value, .scope = .global });
}

/// A model picked for ymir's agent is the last model: a new session starts on it when nothing
/// else names one (src/gui/app_header.odin:122-127). A model of another backend (Claude Code,
/// Antigravity) is not kept: the reference hands its pick to that agent (model_pick). Called
/// after the app took the value.
fn remember_model(app: *App, key: []const u8, value: wire.Value) Allocator.Error!void {
    if (std.meta.stringToEnum(enum { model }, key) == null) return;
    if (value != .string or value.string.len == 0) return;
    if (app.status.is_child_backend()) return;
    try state_file.set_font_name(app.gpa, &app.ui_state.settings.last_model, value.string);
}

/// Save a launch choice without creating a session, then read the effective settings.
fn write_project_draft(
    app: *App,
    client: *Client,
    arena: Allocator,
    project: Project,
    chosen: palette_file.Chosen,
) Error!void {
    const is_mode = switch (chosen) {
        .setting => |setting| blk: {
            if (setting.setting != status_file.MODE_SETTING) return;
            break :blk true;
        },
        .model, .typed, .thinking => false,
        .toggle, .number, .text, .reset, .model_of, .thinking_of => return,
        .context, .model_tools, .sandbox => return,
    };
    const write = app.palette.write_of(chosen) orelse return;
    var params: wire.SettingsWriteParams = .{
        .session = "",
        .key = write.key,
        .scope = .project,
        .value = write.value,
    };
    switch (project) {
        .id => |id| params.project = id,
        .root => |root| params.root = root,
    }
    _ = client.call(arena, .@"settings/write", params) catch |err| switch (err) {
        error.Remote => {
            // Untrusted working tree or narrower shared policy: cannot widen `.ymir/local/settings.json`
            // before a session exists, so keep the launch choice in memory until session creation pins it.
            if (client.last_error.kind == .conflict) {
                if (chosen == .model or chosen == .typed or chosen == .thinking) {
                    app.take_setting(.{ .key = write.key, .value = write.value });
                    try remember_model(app, write.key, write.value);
                    if (chosen == .model and write.value == .string) {
                        const entry = app.palette.entries.items[chosen.model];
                        app.status.set_model_name(app.palette.text(entry.detail));
                    }
                    return;
                }
                if (is_mode and std.mem.eql(u8, client.last_error.message(), "mode would widen project policy")) {
                    app.take_setting(.{ .key = write.key, .value = write.value });
                    app.draft_mode = if (app.status.current[status_file.MODE_SETTING]) |idx|
                        @fromBackingInt(idx)
                    else
                        null;
                    return;
                }
            }
            return err;
        },
        else => return err,
    };
    if (is_mode) app.draft_mode = null;
    app.take_setting(.{ .key = write.key, .value = write.value });
    _ = try begin_project_draft_async(app, client, project);
    try remember_model(app, write.key, write.value);
    if (chosen == .model and write.value == .string) {
        if (std.mem.eql(u8, app.status.model(), write.value.string)) {
            const entry = app.palette.entries.items[chosen.model];
            app.status.set_model_name(app.palette.text(entry.detail));
        }
    }
}

/// The same edit is used by the scripted link, backed by its own settings state.
pub const edit_model_tools = model_tools.apply;

fn write_model_tools(
    app: *App,
    client: *Client,
    arena: Allocator,
    session: []const u8,
    edit: model_tools.Edit,
) Error!void {
    const settings = &app.palette.model_tools;
    if (!settings.supported or !settings.ready) return;
    const key = switch (edit) {
        .default => model_tools.DEFAULT_KEY,
        .model => model_tools.KEY,
    };
    var current: wire.Value = .null;
    if (edit == .model) {
        const read = client.call(arena, .@"settings/read", .{
            .session = session,
            .scope = .global,
            .keys = &.{key},
        }) catch |err| switch (err) {
            error.Remote => return app.composer.refused(&client.last_error),
            else => |other| return other,
        };
        if (read.settings.len > 0) current = read.settings[0].value;
    }
    const value = model_tools.apply(arena, current, edit) catch |err| switch (err) {
        error.InvalidToolsModes, error.TooManyToolsModes => return app.composer.set_notice(
            .info,
            "Cannot change the saved model tools modes: {t}",
            .{err},
        ),
        error.OutOfMemory => return error.OutOfMemory,
    };
    _ = client.call(arena, .@"settings/write", .{
        .session = session,
        .scope = .global,
        .key = key,
        .value = value,
    }) catch |err| switch (err) {
        error.Remote => return app.composer.refused(&client.last_error),
        else => |other| return other,
    };
    switch (edit) {
        .default => settings.take_default(value),
        .model => settings.take_models(value),
    }
}

/// `settings/write` of the palette's choice at the scope of its key. The value counts at once;
/// the notice says what was set and where.
fn write_setting(
    app: *App,
    client: *Client,
    arena: Allocator,
    chosen: palette_file.Chosen,
) Error!void {
    const session = try arena.dupe(u8, app.current() orelse return);
    switch (chosen) {
        .context => |edit| return write_context(app, client, arena, session, edit),
        .model_tools => |edit| return write_model_tools(app, client, arena, session, edit),
        .sandbox => |edit| return write_sandbox(app, client, arena, session, edit),
        else => {},
    }
    const write = app.palette.write_of(chosen) orelse return;
    // The palette's texts change with its lists: the call and the notice keep copies.
    const key = try arena.dupe(u8, write.key);
    const value: wire.Value = switch (write.value) {
        .string => |name| .{ .string = try arena.dupe(u8, name) },
        else => |other| other,
    };
    const WriteKey = enum { mode, model };
    const key_kind = std.meta.stringToEnum(WriteKey, key);
    const scope: wire.WriteScope = if (key_kind == .mode and app.btw.is_side(session))
        .session
    else
        write.scope;
    const params: wire.Params(.@"settings/write") = .{
        .session = session,
        .scope = scope,
        .key = key,
        .value = value,
    };
    _ = client.call(arena, .@"settings/write", params) catch |err| switch (err) {
        error.Remote => return app.composer.refused(&client.last_error),
        else => |other| return other,
    };
    // The value counts at once: a chosen theme stays, with no frame of the one before it.
    app.take_setting(.{ .key = key, .value = value, .scope = scope.layer() });
    if (key_kind == .mode and !app.btw.is_side(session)) {
        try lower_btw_mode(app, client, arena, session, value);
    }
    try remember_model(app, key, value);
    if (key_kind == .model) {
        try read_session(app, client, arena, session);
        _ = try load_model_catalog(app, client, arena, session);
    }
    var number_buffer: [24]u8 = undefined;
    const shown = switch (value) {
        .string => |name| name,
        .bool => |on| if (on) "on" else "off",
        .integer => |number| std.mem.print(&number_buffer, "{d}", .{number}) catch "",
        else => "",
    };
    const place = switch (write.scope) {
        .session => "for this session",
        .project => "for the project",
        .global => "for every project",
    };
    // A null value removes the key at its layer: the layers below count again.
    if (value == .null) return app.composer.set_notice(.info, "{s}: reset {s}", .{ key, place });
    app.composer.set_notice(.info, "{s}: {s} {s}", .{ key, shown, place });
}

/// Resets a reopened `/btw` side session's mode to its parent session's current mode.
fn apply_btw_mode(
    app: *App,
    client: *Client,
    arena: Allocator,
    side: []const u8,
    mode: status_file.Mode,
) Error!void {
    const value: wire.Value = .{ .string = mode_setting_name(mode) };
    const params: wire.Params(.@"settings/write") = .{
        .session = side,
        .scope = .session,
        .key = "mode",
        .value = value,
    };
    _ = client.call(arena, .@"settings/write", params) catch |err| switch (err) {
        error.Remote => return,
        else => |other| return other,
    };
    app.take_setting(.{ .key = "mode", .value = value, .scope = .session });
}

/// Lowering a session's security mode lowers its open `/btw` too; raising leaves `/btw` alone.
fn lower_btw_mode(
    app: *App,
    client: *Client,
    arena: Allocator,
    parent: []const u8,
    value: wire.Value,
) Error!void {
    const side_known = app.btw.side_of(parent) orelse return;
    const mode_idx = status_file.value_index(
        &status_file.SETTINGS[status_file.MODE_SETTING],
        value,
    ) orelse return;
    const new_mode: status_file.Mode = @fromBackingInt(@intCast(mode_idx));
    if (app.btw.mode_of(parent)) |side_mode| {
        if (@backingInt(new_mode) >= @backingInt(side_mode)) return;
    }
    const side = try arena.dupe(u8, side_known);
    const params: wire.Params(.@"settings/write") = .{
        .session = side,
        .scope = .session,
        .key = "mode",
        .value = value,
    };
    _ = client.call(arena, .@"settings/write", params) catch |err| switch (err) {
        error.Remote => return,
        else => |other| return other,
    };
    app.btw.set_mode(side, new_mode);
}

/// Write a scoped policy/sandbox setting, rule list, net_allow, or revoke a secret grant.
fn write_sandbox(
    app: *App,
    client: *Client,
    arena: Allocator,
    session: []const u8,
    edit: @import("../pages/settings/SandboxView.zig").Edit,
) Error!void {
    switch (edit) {
        .set => |set| {
            const key = set.key.wire_key();
            const val = set.value.wire_value();
            const params: wire.Params(.@"settings/write") = .{
                .session = session,
                .scope = set.scope.write_scope(),
                .key = key,
                .value = val,
            };
            _ = client.call(arena, .@"settings/write", params) catch |err| switch (err) {
                error.Remote => return app.composer.refused(&client.last_error),
                else => |other| return other,
            };
            app.sandbox_view.apply_write(set.scope, set.key, set.value);
            const eff = app.sandbox_view.combine_layers();
            const eff_val: wire.Value = switch (set.key) {
                .policy_enabled => .{ .string = eff.policy_enabled.wire_str() },
                .policy_default => .{ .string = eff.policy_default.wire_str() },
                .sandbox => .{ .string = eff.sandbox.wire_str() },
                .sandbox_level => .{ .string = eff.sandbox_level.wire_str() },
                .sandbox_net => .{ .string = eff.net.wire_str() },
                .sandbox_bash => .{ .string = eff.bash.wire_str() },
            };
            app.status.set_setting(.{ .key = key, .value = eff_val });
            const place = switch (set.scope) {
                .global => "globally",
                .project => "for the project",
                .session => "for this session",
            };
            if (set.key == .sandbox and set.scope == .session and val != .null) {
                const security_flow = @import("security_flow.zig");
                const msg = if (eff.sandbox == .on)
                    security_flow.SANDBOX_CMD_ON
                else
                    security_flow.SANDBOX_CMD_OFF;
                app.composer.set_notice(.info, "{s}", .{msg});
            } else if (val == .null) {
                app.composer.set_notice(.info, "{s}: reset {s}", .{ key, place });
            } else {
                app.composer.set_notice(.info, "{s}: {s} {s}", .{ key, val.string, place });
            }
        },
        .toggle_deny_cap => |toggle| {
            const changed = app.sandbox_view.apply_deny_cap(toggle.scope, toggle.cap, toggle.deny);
            if (!changed) return;
            const val = try app.sandbox_view.build_policy_value(arena, toggle.scope);
            const params: wire.Params(.@"settings/write") = .{
                .session = session,
                .scope = toggle.scope.write_scope(),
                .key = "policy",
                .value = val,
            };
            _ = client.call(arena, .@"settings/write", params) catch |err| switch (err) {
                error.Remote => {
                    _ = app.sandbox_view.apply_deny_cap(toggle.scope, toggle.cap, !toggle.deny);
                    return app.composer.refused(&client.last_error);
                },
                else => |other| return other,
            };
            app.composer.set_notice(
                .info,
                "deny_caps: {s} {s}",
                .{ toggle.cap.wire_str(), if (toggle.deny) "blocked" else "allowed" },
            );
        },
        .add_policy_rule => |add| {
            const added = try app.sandbox_view.apply_policy_add(
                app.gpa,
                add.scope,
                add.list,
                add.text.slice(),
            );
            if (!added) return;
            const val = try app.sandbox_view.build_policy_value(arena, add.scope);
            const params: wire.Params(.@"settings/write") = .{
                .session = session,
                .scope = add.scope.write_scope(),
                .key = "policy",
                .value = val,
            };
            _ = client.call(arena, .@"settings/write", params) catch |err| switch (err) {
                error.Remote => {
                    const items = app.sandbox_view.policy_scopes.getPtrConst(add.scope)
                        .items_of(add.list);
                    if (items.len > 0) {
                        _ = app.sandbox_view.apply_policy_remove(
                            app.gpa,
                            add.scope,
                            add.list,
                            @intCast(items.len - 1),
                        );
                    }
                    return app.composer.refused(&client.last_error);
                },
                else => |other| return other,
            };
            app.composer.set_notice(
                .info,
                "policy.{s}: added {s}",
                .{ add.list.wire_key(), add.text.slice() },
            );
        },
        .remove_policy_rule => |rem| {
            const items = app.sandbox_view.policy_scopes.getPtrConst(rem.scope).items_of(rem.list);
            if (rem.index >= items.len) return;
            const saved = try arena.dupe(u8, items[rem.index]);
            _ = app.sandbox_view.apply_policy_remove(app.gpa, rem.scope, rem.list, rem.index);
            const val = try app.sandbox_view.build_policy_value(arena, rem.scope);
            const params: wire.Params(.@"settings/write") = .{
                .session = session,
                .scope = rem.scope.write_scope(),
                .key = "policy",
                .value = val,
            };
            _ = client.call(arena, .@"settings/write", params) catch |err| switch (err) {
                error.Remote => {
                    _ = try app.sandbox_view.apply_policy_add(
                        app.gpa,
                        rem.scope,
                        rem.list,
                        saved,
                    );
                    return app.composer.refused(&client.last_error);
                },
                else => |other| return other,
            };
            app.composer.set_notice(
                .info,
                "policy.{s}: removed {s}",
                .{ rem.list.wire_key(), saved },
            );
        },
        .add_net_allow => |add| {
            if (!add.scope.allows_net_allow()) return;
            const added = try app.sandbox_view.apply_net_allow_add(
                app.gpa,
                add.scope,
                add.host.slice(),
            );
            if (!added) return;
            const val = try app.sandbox_view.build_net_allow_value(arena, add.scope);
            const params: wire.Params(.@"settings/write") = .{
                .session = session,
                .scope = add.scope.write_scope(),
                .key = "net_allow",
                .value = val,
            };
            _ = client.call(arena, .@"settings/write", params) catch |err| switch (err) {
                error.Remote => {
                    const list = app.sandbox_view.net_allow_scopes.getPtrConst(add.scope);
                    const hosts = list.items.items;
                    if (hosts.len > 0) {
                        _ = app.sandbox_view.apply_net_allow_remove(
                            app.gpa,
                            add.scope,
                            @intCast(hosts.len - 1),
                        );
                    }
                    return app.composer.refused(&client.last_error);
                },
                else => |other| return other,
            };
            app.composer.set_notice(.info, "net_allow: added {s}", .{add.host.slice()});
        },
        .remove_net_allow => |rem| {
            if (!rem.scope.allows_net_allow()) return;
            const hosts = app.sandbox_view.net_allow_scopes.getPtrConst(rem.scope).items.items;
            if (rem.index >= hosts.len) return;
            const saved = try arena.dupe(u8, hosts[rem.index]);
            _ = app.sandbox_view.apply_net_allow_remove(app.gpa, rem.scope, rem.index);
            const val = try app.sandbox_view.build_net_allow_value(arena, rem.scope);
            const params: wire.Params(.@"settings/write") = .{
                .session = session,
                .scope = rem.scope.write_scope(),
                .key = "net_allow",
                .value = val,
            };
            _ = client.call(arena, .@"settings/write", params) catch |err| switch (err) {
                error.Remote => {
                    _ = try app.sandbox_view.apply_net_allow_add(app.gpa, rem.scope, saved);
                    return app.composer.refused(&client.last_error);
                },
                else => |other| return other,
            };
            app.composer.set_notice(.info, "net_allow: removed {s}", .{saved});
        },
        .revoke_grant => |rev| {
            if (!rev.scope.allows_secret_grants()) return;
            const list = app.sandbox_view.grants.getPtr(rev.scope);
            if (rev.index >= list.count) return;
            var arr: std.json.Array = .empty;
            for (list.slice(), 0..) |grant, idx| {
                if (idx == rev.index) continue;
                try arr.append(arena, .{ .string = try arena.dupe(u8, grant.slice()) });
            }
            const val: wire.Value = if (arr.items.len == 0) .null else .{ .array = arr };
            const params: wire.Params(.@"settings/write") = .{
                .session = session,
                .scope = rev.scope.write_scope(),
                .key = "secret_grants",
                .value = val,
            };
            _ = client.call(arena, .@"settings/write", params) catch |err| switch (err) {
                error.Remote => return app.composer.refused(&client.last_error),
                else => |other| return other,
            };
            list.remove_at(rev.index);
        },
        .revoke_policy_grant => |rev| {
            if (!rev.scope.allows_secret_grants()) return;
            const list = app.sandbox_view.policy_grants.getPtr(rev.scope);
            if (rev.index >= list.count) return;
            var arr: std.json.Array = .empty;
            for (list.slice(), 0..) |grant, idx| {
                if (idx == rev.index) continue;
                try arr.append(arena, .{ .string = try arena.dupe(u8, grant.slice()) });
            }
            const val: wire.Value = if (arr.items.len == 0) .null else .{ .array = arr };
            const params: wire.Params(.@"settings/write") = .{
                .session = session,
                .scope = rev.scope.write_scope(),
                .key = "policy_grants",
                .value = val,
            };
            _ = client.call(arena, .@"settings/write", params) catch |err| switch (err) {
                error.Remote => return app.composer.refused(&client.last_error),
                else => |other| return other,
            };
            list.remove_at(rev.index);
            app.composer.set_notice(.info, "policy_grants: revoked", .{});
        },
        .refresh_policy_log => {
            if (session.len == 0) return;
            if (!client.serves(.@"session/policy_log")) {
                app.sandbox_view.take_policy_log_error(
                    "Server does not support session/policy_log.",
                );
                return;
            }
            const res = client.call(arena, .@"session/policy_log", .{
                .session = session,
                .limit = @import("../pages/settings/SandboxView.zig").POLICY_LOG_MAX,
            }) catch |err| switch (err) {
                error.Remote => {
                    app.sandbox_view.take_policy_log_error(client.last_error.message());
                    return app.composer.refused(&client.last_error);
                },
                else => |other| return other,
            };
            app.sandbox_view.take_policy_log(res);
        },
    }
}

/// The session selects the host's project for both Files operations.
pub fn list_paths(app: *App, client: *Client, arena: Allocator, session: ?[]const u8) Error!void {
    if (app.files.result != .loading) return;
    const id = session orelse {
        app.files.result = .{ .failed = .session_required };
        return;
    };
    const limit = @import("../pages/files/files_view.zig").PATHS_MAX;
    const result = client.call(arena, .@"x-ymir/files/find", .{
        .session = id,
        .query = "",
        .limit = limit,
    }) catch |err| switch (err) {
        error.Remote => {
            if (app.current()) |root_id| {
                if (!std.mem.eql(u8, id, root_id)) {
                    std.log.warn(
                        "link: x-ymir/files/find failed for subagent {s} ({s}); retrying {s}",
                        .{ id, client.last_error.message(), root_id },
                    );
                    const retry = client.call(arena, .@"x-ymir/files/find", .{
                        .session = root_id,
                        .query = "",
                        .limit = limit,
                    }) catch |retry_err| switch (retry_err) {
                        error.Remote => {
                            std.log.warn(
                                "link: x-ymir/files/find failed for session {s}: {s}",
                                .{ root_id, client.last_error.message() },
                            );
                            app.files.result = .{ .failed = .refused };
                            return;
                        },
                        else => {
                            app.files.result = .{ .failed = .unavailable };
                            return retry_err;
                        },
                    };
                    app.files.receive(retry.paths);
                    return;
                }
            }
            std.log.warn(
                "link: x-ymir/files/find failed for session {s}: {s}",
                .{ id, client.last_error.message() },
            );
            app.files.result = .{ .failed = .refused };
            return;
        },
        else => {
            app.files.result = .{ .failed = .unavailable };
            return err;
        },
    };
    app.files.receive(result.paths);
}

/// Read project plans via `plan/read` and update the plan cache and any pending `/plan` row.
pub fn read_plan(app: *App, client: *Client, arena: Allocator, project: Project) Error!void {
    _ = app.plan.take_read();
    if (!client.serves(.@"plan/read")) return;
    const root = app.project_root();
    const params: wire.PlanReadParams = switch (project) {
        .id => |id| .{ .project = id },
        .root => |folder| .{ .root = if (folder.len > 0) folder else root },
    };
    const result = client.call(arena, .@"plan/read", params) catch |err| switch (err) {
        error.Remote => return,
        else => return err,
    };
    const outcome = try app.plan.apply_wire(app.gpa, arena, root, app.current(), result);
    app.apply_plan_outcome(outcome) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooManyRows, error.TextTooLarge, error.BadData => {},
    };
    try read_requests(app, client, arena);
}

/// Reads the project's open requests via `x-ymir/backlog/list` for the Requests list.
pub fn read_requests(app: *App, client: *Client, arena: Allocator) Error!void {
    if (!client.serves(.@"x-ymir/backlog/list")) return;
    const session = app.current() orelse return;
    const result = client.call(arena, .@"x-ymir/backlog/list", .{
        .session = session,
    }) catch |err| switch (err) {
        error.Remote => return,
        else => return err,
    };
    try app.requests.apply_wire(app.gpa, app.project_root(), result);
}

pub fn read_path(app: *App, client: *Client, arena: Allocator, session: ?[]const u8) Error!void {
    const path = app.files.wanted_path() orelse return;
    const id = session orelse return app.files.missing();
    if (!client.serves(.@"fs/read")) return app.files.missing();
    const result = client.call(arena, .@"fs/read", .{
        .session = id,
        .subagent = if (app.active_subagent_tab()) |tab| app.subagent_tab_id(tab) else null,
        .path = path,
        .range = .{
            .offset = 0,
            .length = @import("../pages/files/files_view.zig").SOURCE_BYTES_MAX,
        },
    }) catch |err| {
        app.files.missing();
        if (err == error.Remote) return;
        return err;
    };
    if (result.size < 0) return app.files.missing();
    const size: u64 = @intCast(result.size);
    const bytes = result.text orelse {
        app.files.preview = .{ .binary = size };
        return;
    };
    if (bytes.len > size) return app.files.missing();
    app.files.receive_source(app.gpa, bytes, size, result.spans) catch |err| {
        app.files.missing();
        return err;
    };
}

/// Non-blocking `x-ymir/files/find` for the path of the composer's `@` mention. Cancels any
/// superseded in-flight mention search so rapid typing never stalls the GUI frame thread.
fn find_files(app: *App, client: *Client, arena: Allocator) Error!void {
    const session = try arena.dupe(u8, app.current() orelse return);
    if (!app.mention.active or app.mention.in_selector) return;
    const query = try arena.dupe(u8, app.mention.query());
    client.cancel_async(.files_find);
    app.mention.inflight_files_id = null;
    const params: wire.Params(.@"x-ymir/files/find") = .{
        .session = session,
        .query = query,
        .limit = FIND_LIMIT,
    };
    const id = client.begin_async(
        .files_find,
        .@"x-ymir/files/find",
        params,
        .{ .tag = session },
    ) catch |err| switch (err) {
        error.Backlog => {
            app.mention.asked = false;
            return;
        },
        else => |other| return other,
    };
    app.mention.asked = true;
    app.mention.set_inflight_files(id, query);
}
pub fn find_files_for(
    app: *App,
    client: *Client,
    arena: Allocator,
    session: []const u8,
) Error!void {
    if (!app.mention.active or app.mention.in_selector) return;
    app.mention.asked = true;
    const query = try arena.dupe(u8, app.mention.query());
    const params: wire.Params(.@"x-ymir/files/find") = .{
        .session = session,
        .query = query,
        .limit = FIND_LIMIT,
    };
    const found = client.call(arena, .@"x-ymir/files/find", params) catch |err| switch (err) {
        error.Remote => return app.composer.refused(&client.last_error),
        else => |other| return other,
    };
    try app.mention.set_paths(app.gpa, query, found.paths);
}

/// `x-ymir/fs/exists` for the paths the last frame asked about: one batch per frame, asked
/// in `session` (the current one; headless: its Files host session). A refusal or a server
/// without the method makes them missing.
pub fn paths_exist(
    app: *App,
    client: *Client,
    arena: Allocator,
    session_id: ?[]const u8,
) Error!void {
    app.paths.sync_session(app.current());
    const session = try arena.dupe(u8, session_id orelse return);
    if (client.has_async(.fs_exists)) return;
    const batch = try app.paths.take_batch(arena);
    if (batch.len == 0) return;
    if (!client.serves(.@"x-ymir/fs/exists")) return app.paths.refuse_asked();
    const params: wire.Params(.@"x-ymir/fs/exists") = .{ .session = session, .paths = batch };
    _ = client.begin_async(
        .fs_exists,
        .@"x-ymir/fs/exists",
        params,
        .{ .tag = session },
    ) catch |err| switch (err) {
        error.Backlog => return app.paths.refuse_asked(),
        else => |other| return other,
    };
}

/// Bounded `fs/read` (`line_range`) for ask_user file reference excerpts (`ask_ref_text`).
/// reference: src/gui/app_ask_refs.odin:168-191 (ask_ref_text)
pub fn read_ask_excerpts(app: *App, client: *Client, arena: Allocator) Error!void {
    const session = app.current() orelse return;
    const ask_card = @import("../pages/chat/ask/ask_card.zig");
    while (app.card.ask.take_excerpt_request()) |req| {
        if (!client.serves(.@"fs/read")) {
            app.card.ask.refuse_excerpt(req.key);
            continue;
        }
        const result = client.call(arena, .@"fs/read", .{
            .session = session,
            .subagent = if (app.active_subagent_tab()) |tab| app.subagent_tab_id(tab) else null,
            .path = req.path,
            .line_range = .{
                .start = req.start_line,
                .end = req.end_line,
                .max_line_bytes = ask_card.ASK_EXCERPT_LINE_BYTES,
            },
        }) catch |err| switch (err) {
            error.Remote => {
                app.card.ask.refuse_excerpt(req.key);
                continue;
            },
            else => |other| return other,
        };
        const first_line: u32 = if (result.first_line) |fl|
            (if (fl > 0) @intCast(fl) else 1)
        else
            1;
        try app.card.ask.receive_excerpt(
            app.gpa,
            req.key,
            result.text orelse "",
            first_line,
            req.target_line,
        );
    }
}

/// Non-blocking `x-ymir/symbols/find` for the selector of the composer's `@` mention. Cancels
/// any superseded in-flight symbol search so rapid typing never stalls the GUI frame thread.
fn find_symbols(app: *App, client: *Client, arena: Allocator) Error!void {
    const session = try arena.dupe(u8, app.current() orelse return);
    if (!app.mention.active or !app.mention.in_selector) return;
    const query = try arena.dupe(u8, app.mention.query());
    const path = try arena.dupe(u8, app.mention.mention_path());
    client.cancel_async(.symbols_find);
    app.mention.inflight_symbols_id = null;
    const params: wire.Params(.@"x-ymir/symbols/find") = .{
        .session = session,
        .path = path,
        .query = query,
    };
    const id = client.begin_async(
        .symbols_find,
        .@"x-ymir/symbols/find",
        params,
        .{ .tag = session },
    ) catch |err| switch (err) {
        error.Backlog => {
            app.mention.asked = false;
            return;
        },
        else => |other| return other,
    };
    app.mention.asked = true;
    app.mention.set_inflight_symbols(id, path, query);
}
/// `x-ymir/symbols/find` for a clicked or focused symbol chip whose line was not cached.
fn find_symbol_nav(app: *App, client: *Client, arena: Allocator) Error!void {
    const session = try arena.dupe(u8, app.current() orelse return);
    return find_symbol_nav_for(app, client, arena, session);
}

pub fn find_symbol_nav_for(
    app: *App,
    client: *Client,
    arena: Allocator,
    session: []const u8,
) Error!void {
    const nav = app.pending_symbol_nav orelse return;
    app.pending_symbol_nav = null;
    const path = try arena.dupe(u8, nav.path());
    const sym_name = try arena.dupe(u8, nav.symbol());
    const params: wire.Params(.@"x-ymir/symbols/find") = .{
        .session = session,
        .path = path,
        .query = sym_name,
    };
    const found = client.call(arena, .@"x-ymir/symbols/find", params) catch |err| switch (err) {
        error.Remote => return app.open_chip_file(null, path, null),
        else => |other| return other,
    };
    app.record_symbols(found.symbols);
    var best_path: []const u8 = path;
    var best_line: ?u32 = null;
    for (found.symbols) |sym| {
        if (sym.line <= 0 or sym.line > std.math.maxInt(u32)) continue;
        if (std.mem.eql(u8, sym.name, sym_name)) {
            best_path = sym.path;
            best_line = @intCast(sym.line);
            break;
        }
    }
    if (best_line == null and found.symbols.len == 1 and
        found.symbols[0].line > 0 and found.symbols[0].line <= std.math.maxInt(u32))
    {
        best_path = found.symbols[0].path;
        best_line = @intCast(found.symbols[0].line);
    }
    app.open_chip_file(null, best_path, best_line);
}

/// `x-ymir/grammars/status` for the grammar card. On the first open the card shows only when a
/// grammar is missing and `grammar_offer` is not `never`; a refusal then shows nothing. Asked
/// from the palette, it shows always, and a refusal shows its reason.
fn grammars_status(
    app: *App,
    client: *Client,
    arena: Allocator,
    reason: grammar_card_file.Reason,
) Error!void {
    const session = try arena.dupe(u8, app.current() orelse return);
    if (!client.serves(.@"x-ymir/grammars/status")) return;
    if (client.has_async_tag(.grammars_status, session)) return;
    const params: wire.SessionParams = .{ .session = session };
    _ = client.begin_async(
        .grammars_status,
        .@"x-ymir/grammars/status",
        params,
        .{ .tag = session, .aux_u8 = @backingInt(reason) },
    ) catch |err| switch (err) {
        error.Backlog => {},
        else => |other| return other,
    };
}

/// The Providers page's call: the list, a key to set or remove, or a sign-in to start, stop or
/// end. The reply is the new list; a refusal shows its reason on the page. With no session the
/// host answers the list and the keys for `project`; a sign-in needs a session's runner.
fn provider_call(
    app: *App,
    client: *Client,
    arena: Allocator,
    project: Project,
    call: providers_file.Call,
) Error!void {
    const page = &app.palette.providers;
    const session = if (app.current()) |current| try arena.dupe(u8, current) else "";
    var project_id: ?[]const u8 = null;
    var root: ?[]const u8 = null;
    if (session.len == 0) {
        switch (call) {
            .list, .set, .remove, .custom_save, .custom_remove, .models => {},
            .sign_in, .cancel, .sign_out => return page.refused("No open session"),
        }
        switch (project) {
            .id => |id| project_id = id,
            .root => |path| root = path,
        }
    }
    if (call == .models) {
        const index = call.models;
        const params: wire.ProviderModelsParams = .{
            .session = session,
            .provider = try arena.dupe(u8, page.id(index)),
            .project = project_id,
            .root = root,
        };
        const models_result = client.call(
            arena,
            .@"x-ymir/providers/models",
            params,
        ) catch |err| switch (err) {
            error.Remote => return page.refused(client.last_error.message()),
            else => |other| return other,
        };
        page.fill_models(models_result);
        if (models_result.models.len > 0 and session.len > 0 and app.intent == .none) {
            app.intent = .palette_load;
        }
        return;
    }
    const result = switch (call) {
        .list => client.call(arena, .@"x-ymir/providers/list", .{
            .session = session,
            .project = project_id,
            .root = root,
        }),
        .set, .remove => |index| set: {
            const params: wire.ProviderKeyParams = .{
                .session = session,
                .provider = try arena.dupe(u8, page.id(index)),
                .key = if (call == .set) try arena.dupe(u8, page.key()) else null,
                .project = project_id,
                .root = root,
            };
            break :set client.call(arena, .@"x-ymir/providers/key", params);
        },
        .custom_save => custom_save: {
            const params: wire.ProviderCustomParams = .{
                .session = session,
                .name = try arena.dupe(u8, page.custom_name()),
                .url = try arena.dupe(u8, page.custom_url()),
                .key = try arena.dupe(u8, page.key()),
                .models = try arena.dupe(u8, page.custom_models()),
                .remove = false,
                .project = project_id,
                .root = root,
            };
            break :custom_save client.call(arena, .@"x-ymir/providers/custom", params);
        },
        .custom_remove => custom_rm: {
            const params: wire.ProviderCustomParams = .{
                .session = session,
                .name = try arena.dupe(u8, page.custom_remove_name()),
                .remove = true,
                .project = project_id,
                .root = root,
            };
            break :custom_rm client.call(arena, .@"x-ymir/providers/custom", params);
        },
        .sign_in => |index| signin_call(page, client, arena, session, index, .sign_in),
        .cancel => |index| signin_call(page, client, arena, session, index, .cancel),
        .sign_out => |index| signin_call(page, client, arena, session, index, .sign_out),
        .models => unreachable,
    } catch |err| switch (err) {
        error.Remote => return page.refused(client.last_error.message()),
        else => |other| return other,
    };
    switch (call) {
        .list, .cancel, .models => {},
        .set, .remove, .custom_save, .custom_remove, .sign_in, .sign_out => {
            app.status.usage.source_changed();
            if (session.len > 0 and app.intent == .none) app.intent = .palette_load;
        },
    }
    page.fill(result, call);
}

/// Credential pool & failover call (`x-ymir/providers/pool`) from Settings > Providers.
fn pool_call(
    app: *App,
    client: *Client,
    arena: Allocator,
    call: providers_file.settings_pool.Call,
) Error!void {
    const pool = &app.palette.providers.pool;
    defer pool.clear_pending_secret();
    if (!client.serves(.@"x-ymir/providers/pool")) {
        pool.set_unsupported();
        return;
    }
    const params: wire.PoolParams = switch (call) {
        .list => .{ .action = .list },
        .add_slot => .{
            .action = .add_slot,
            .id = try arena.dupe(u8, pool.slot_id()),
            .provider = try arena.dupe(u8, pool.slot_provider()),
            .kind = pool.slot_kind,
            .secret = try arena.dupe(u8, pool.pending_secret()),
            .batch = try arena.dupe(u8, pool.slot_batch()),
            .priority = pool.slot_priority(),
        },
        .remove_slot => |idx| if (idx < pool.slot_count) .{
            .action = .remove_slot,
            .id = try arena.dupe(u8, pool.slots[idx].id()),
        } else return pool.apply_error("Slot index out of range"),
        .clear_auth => |idx| if (idx < pool.slot_count) .{
            .action = .clear_auth,
            .id = try arena.dupe(u8, pool.slots[idx].id()),
        } else return pool.apply_error("Slot index out of range"),
        .add_failover => .{
            .action = .add_failover,
            .scope_kind = pool.rule_scope,
            .scope_key = try arena.dupe(u8, pool.rule_key()),
            .priority = pool.rule_priority(),
            .provider = try arena.dupe(u8, pool.rule_provider()),
            .model = try arena.dupe(u8, pool.rule_model()),
            .effort = pool.rule_effort,
            .batch = try arena.dupe(u8, pool.rule_batch()),
        },
        .remove_failover => |idx| if (idx < pool.rule_count) .{
            .action = .remove_failover,
            .scope_kind = pool.rules[idx].scope_kind,
            .scope_key = try arena.dupe(u8, pool.rules[idx].scope_key()),
            .priority = pool.rules[idx].priority,
        } else return pool.apply_error("Failover rule index out of range"),
        .set_safety_cap => .{
            .action = .set_safety_cap,
            .max_effort = pool.max_effort,
            .allow_provider_escalation = pool.allow_provider_escalation,
            .allow_cross_tier_model_escalation = pool.allow_cross_tier_model_escalation,
        },
        .import_env => .{ .action = .import_env },
    };
    const result = client.call(arena, .@"x-ymir/providers/pool", params) catch |err| switch (err) {
        error.Remote => return pool.apply_error(client.last_error.message()),
        else => |other| return other,
    };
    pool.apply(result);
}

/// The Plugins page's call, always for the project (consent is per working tree, not per
/// session): the list, or an install, trust, enable or disable. A trust, enable or disable
/// takes the page's scope ("All projects" is `global`); an install has none. The reply is the
/// new list; a refusal shows its reason. A change asks Providers for its list again: an
/// enabled provider plugin adds its row.
fn plugin_call(
    app: *App,
    client: *Client,
    arena: Allocator,
    project: Project,
    call: plugins_file.Call,
) Error!void {
    const page = &app.settings_window.plugins;
    var project_id: ?[]const u8 = null;
    var root: ?[]const u8 = null;
    switch (project) {
        .id => |id| project_id = id,
        .root => |path| root = path,
    }
    const result = if (call.action()) |action| set: {
        const plugin = switch (call) {
            .list => unreachable,
            .install => page.path(),
            .trust, .enable, .disable => |index| page.id(index),
        };
        const params: wire.PluginSetParams = .{
            .session = "",
            .action = action,
            .plugin = try arena.dupe(u8, plugin),
            .project = project_id,
            .root = root,
            .scope = switch (call) {
                .list, .install => .project,
                .trust, .enable, .disable => page.scope,
            },
        };
        break :set client.call(arena, .@"x-ymir/plugin/set", params);
    } else client.call(arena, .@"x-ymir/plugin/inspect", .{
        .session = "",
        .project = project_id,
        .root = root,
    });
    const listed = result catch |err| switch (err) {
        error.Remote => return page.refused(client.last_error.message()),
        else => |other| return other,
    };
    if (call != .list and !app.palette.providers.asked) app.palette.providers.loaded = false;
    page.fill(listed, call);
}

/// `x-ymir/providers/signin` for the provider at `index`: a started sign-in's page goes to the
/// browser after the frame.
fn signin_call(
    page: *providers_file.Providers,
    client: *Client,
    arena: Allocator,
    session: []const u8,
    index: u8,
    action: wire.SigninAction,
) ymir_client.client.Error!wire.ProvidersResult {
    const params: wire.ProviderSigninParams = .{
        .session = session,
        .provider = try arena.dupe(u8, page.id(index)),
        .action = action,
    };
    const signed = try client.call(arena, .@"x-ymir/providers/signin", params);
    if (signed.url) |url| page.want_web_url(url);
    return signed.list;
}

/// The project said `never` to the grammar offer.
pub fn offer_never(settings: []const wire.SettingValue) bool {
    for (settings) |setting| {
        if (!std.mem.eql(u8, setting.key, GRAMMAR_OFFER_KEY)) continue;
        return switch (setting.value) {
            .string => |value| std.mem.eql(u8, value, "never"),
            else => false,
        };
    }
    return false;
}

/// The params of the install of the card's queued grammars; null: none waits.
pub fn install_params(
    app: *const App,
    session: []const u8,
    buffer: *[grammar_card_file.LANGUAGES_MAX][]const u8,
) ?wire.GrammarsInstallParams {
    const ids = app.grammars.queued_ids(buffer);
    if (ids.len == 0) return null;
    return .{ .session = session, .ids = ids };
}

/// The `settings/write` of the card's `never`: the project scope, so only this project's card
/// hides.
pub fn never_params(session: []const u8) wire.SettingsWriteParams {
    return .{
        .session = session,
        .scope = .project,
        .key = GRAMMAR_OFFER_KEY,
        .value = .{ .string = "never" },
    };
}

/// `x-ymir/grammars/install` of the card's queued grammars. The steps come as events; a
/// refusal (another install runs) shows its reason and the card offers them again.
fn grammars_install(app: *App, client: *Client, arena: Allocator) Error!void {
    const session = try arena.dupe(u8, app.current() orelse return);
    var buffer: [grammar_card_file.LANGUAGES_MAX][]const u8 = undefined;
    const params = install_params(app, session, &buffer) orelse return;
    _ = client.call(arena, .@"x-ymir/grammars/install", params) catch |err| switch (err) {
        error.Remote => {
            app.grammars.refused();
            return app.composer.refused(&client.last_error);
        },
        else => |other| return other,
    };
}

/// `grammar_offer` `never` for this project; the palette's `grammars` row still shows the card.
fn grammars_never(app: *App, client: *Client, arena: Allocator) Error!void {
    const session = try arena.dupe(u8, app.current() orelse return);
    _ = client.call(arena, .@"settings/write", never_params(session)) catch |err| switch (err) {
        error.Remote => return app.composer.refused(&client.last_error),
        else => |other| return other,
    };
    const notice = "grammars: no offer for this project; / grammars shows them";
    app.composer.set_notice(.info, notice, .{});
}
fn is_queue_retry_notice(text: []const u8) bool {
    return std.mem.startsWith(u8, text, "the queue waits:");
}

/// An event of the open session goes into its timeline; its status goes to the list. On
/// `resync` the caller calls `open` again for a new snapshot.
pub fn apply(app: *App, scratch: Allocator, message: ymir_client.Message) Error!Change {
    const event = switch (message) {
        .event => |event| event,
        .host_closing => |closing| {
            if (closing.close_clients) {
                app.quit_dialog.go = .host_closing;
                return .applied;
            }
            return .ignored;
        },
        .request, .unknown => return .ignored,
    };
    if (event.type == .@"turn.started") app.btw.mark_used(event.session);
    if (event.type == .@"inbox.updated") {
        const data = decode(wire.InboxUpdatedData, scratch, event.data) orelse return .ignored;
        const listed = app.set_held_mail(event.session, data.count);
        const is_open = if (app.current()) |id| std.mem.eql(u8, event.session, id) else false;
        if (listed and !is_open) {
            _ = try apply_parked(app, scratch, event);
            return .applied;
        }
    }
    const id = app.current() orelse return apply_parked(app, scratch, event);
    if (!std.mem.eql(u8, event.session, id)) {
        if (event.type == .@"subagent.updated") {
            const data = decode(wire.SubagentUpdatedData, scratch, event.data) orelse
                return .ignored;
            const cur_owner = app.btw.parent_of(id);
            const owner = subagent_owner_of(app, data.parent_id, app.btw.parent_of(event.session));
            if (std.mem.eql(u8, owner, cur_owner)) {
                app.update_subagent(data) catch
                    app.composer.set_notice(.info, "Subagent list is partial", .{});
                return .applied;
            }
            if (app.queues.slot_for(event.session) != null or app.find_session(owner) != null or
                app.view_index(owner) != null or app.side.background.range(owner).count > 0)
            {
                app.update_background_subagent(owner, data) catch
                    app.composer.set_notice(.info, "Subagent list is partial", .{});
                return .applied;
            }
            return .ignored;
        }
        const subagent = app.subagents.find(event.session) orelse {
            if (app.subagents.find_need_you(event.session) != null) {
                switch (event.type) {
                    .@"session.updated" => {
                        const data = decode(wire.SessionUpdatedData, scratch, event.data) orelse
                            return .ignored;
                        const title = data.title orelse return .ignored;
                        if (title.len > 0) app.subagents.set_need_you_name(event.session, title);
                        return .applied;
                    },
                    .@"settings.updated" => {
                        const data = decode(wire.SettingsUpdatedData, scratch, event.data) orelse
                            return .ignored;
                        if (!std.mem.eql(u8, data.key, "x-ymir/state")) return .ignored;
                        app.subagents.set_need_you_display(event.session, data.value);
                        return .applied;
                    },
                    else => {},
                }
            }
            return apply_parked(app, scratch, event);
        };
        const loaded = if (app.subagent_loaded()) |shown|
            std.mem.eql(u8, shown, event.session)
        else
            false;
        const shown: Change = if (loaded) try apply_subagent(app, scratch, event) else .ignored;
        switch (event.type) {
            .@"session.updated" => {
                const data = decode(wire.SessionUpdatedData, scratch, event.data) orelse
                    return shown;
                const title = data.title orelse return shown;
                if (title.len > 0) app.subagents.set_name(subagent, title);
            },
            .@"settings.updated" => {
                const data = decode(wire.SettingsUpdatedData, scratch, event.data) orelse
                    return shown;
                if (!std.mem.eql(u8, data.key, "x-ymir/state")) return shown;
                app.subagents.set_display(subagent, data.value);
            },
            else => return shown,
        }
        return .applied;
    }
    if (event.seq) |seq| if (seq <= app.timeline.last_seq) return .ignored;
    if (app.local_queue()) |q| {
        if (event.type == .resync) {
            q.needs_snapshot = true;
            app.queues.slot_for(id).?.last_seq = @max(app.timeline.last_seq, event.seq orelse 0);
        }
        if (q.needs_snapshot) return .resync;
    }
    if (event.type == .@"queue.updated") {
        const seq = event.seq orelse return .ignored;
        if (seq < app.pending.floor_seq) return .ignored;
        const rows = decode([]const wire.QueueEntry, scratch, event.data) orelse return .ignored;
        const prev_count = app.pending.count;
        try app.pending.load(app.gpa, rows);
        if ((rows.len == 0 or rows.len < prev_count) and
            is_queue_retry_notice(app.composer.notice()))
        {
            app.composer.clear_failure_notice();
        }
        if (app.local_queue()) |q| q.awaiting_steer = false;
        _ = try app.timeline.apply(scratch, event);
        return .applied;
    }
    app.session_up = true;
    if (event.type == .@"status.updated") {
        const status = decode(wire.StatusUpdatedData, scratch, event.data) orelse return .ignored;
        if (status.@"x-ymir/exit") |exit_info| if (!status.busy) {
            app.agent_exited = true;
            app.prompt_wait = false;
            app.clear_wait = false;
            app.timeline.turn_status = .failed;
            app.set_status(id, .interrupted);
            if (app.btw.is_side(id)) app.btw.set_attention(id, false, true);
            if (app.local_queue()) |q| q.due = false;
            var exit_buf: [256]u8 = undefined;
            const exit_msg = App.ymir_exit_text(
                &exit_buf,
                exit_info.code,
                exit_info.signal,
                status.status_line orelse "",
            );
            if (exit_msg.len > 0) {
                app.toasts.push_error(exit_msg, app.toasts.live_ms orelse 0);
            }
            queue_link.exited(app) catch |err| {
                app.composer.set_notice(.failure, "Recovery held: {t}. Rows remain here.", .{err});
            };
            _ = try app.timeline.apply(scratch, event);
            return .applied;
        };
        app.agent_exited = false;
        // A status line (an extension's notify, a refused settings file) shows above the
        // composer until cleared by an empty status line or dismissed by the user.
        if (status.status_line) |line| {
            if (line.len > 0) {
                const failed = status.@"x-ymir/level" == .@"error";
                const level: composer_file.NoticeLevel = if (failed) .failure else .info;
                app.composer.set_notice(level, "{s}", .{line});
            } else if (is_queue_retry_notice(app.composer.notice())) {
                app.composer.clear_failure_notice();
            }
        }
    }
    if (event.type == .@"subagent.updated") {
        const data = decode(wire.SubagentUpdatedData, scratch, event.data) orelse return .ignored;
        const cur_owner = app.btw.parent_of(id);
        const owner = subagent_owner_of(app, data.parent_id, cur_owner);
        if (std.mem.eql(u8, owner, cur_owner)) {
            app.update_subagent(data) catch
                app.composer.set_notice(.info, "Subagent list is partial", .{});
            _ = try app.timeline.apply(scratch, event);
        } else {
            app.update_background_subagent(owner, data) catch
                app.composer.set_notice(.info, "Subagent list is partial", .{});
        }
        return .applied;
    }
    const before = app.timeline.revision;
    const was_compacting = app.timeline.running_compactions > 0;
    const draft_item = new_draft_item(app, event);
    const change = try app.timeline.apply(scratch, event);
    if (change == .applied and event.type == .@"turn.started") {
        app.agent_exited = false;
        if (is_queue_retry_notice(app.composer.notice())) app.composer.clear_failure_notice();
    }
    const item_event = event.type == .@"item.started" or event.type == .@"item.completed";
    if (change == .applied and item_event) {
        if (event.item) |item| app.pending.delivered(item);
    }
    if (change == .applied and event.type == .@"turn.completed") {
        if (app.local_queue()) |q| q.due = true;
        app.paths.forget_misses();
        if (app.diff.source == .git and app.active_subagent_tab() == null) app.diff_pending = true;
        if (decode(wire.TurnCompletedData, scratch, event.data)) |data| {
            app.observe_turn_usage(id, data.usage);
        }
    }
    if (change == .applied and event.type == .@"item.completed") {
        if (was_compacting and !app.timeline.busy()) {
            if (app.local_queue()) |q| q.due = true;
        }
        if (draft_item) |item| take_draft(app, item);
        if (event.item) |item| {
            if (app.diff.source != .pending and app.active_subagent_tab() == null) {
                if (app.timeline.find(item)) |index| {
                    const row = app.timeline.row(index);
                    if (row.patch.len != 0 or row.detail == .file_change) app.diff_pending = true;
                }
            }
            if (std.mem.eql(u8, app.shell_item(), item)) {
                if (app.local_queue()) |q| q.due = true;
            }
        }
    }
    if (change == .applied) {
        if (event.type == .@"session.updated") {
            if (decode(wire.SessionUpdatedData, scratch, event.data)) |data| {
                if (data.title) |title| app.set_session_title(id, title);
            }
        }
        app.set_status(id, app.timeline.session_status);
        if (app.timeline.revision != before) app.take_crumb_prompt(before);
    }
    // A stop the user asked for adds the notice "Interrupted" under the kept text: no toast
    // (src/agent/adapter.odin:487: an aborted message gets no message error notice).
    if (change == .applied and event.type == .@"item.completed" and
        app.active_stopping_ms() == null)
    {
        if (app.toasts.live_ms) |now| {
            if (event.item) |item| {
                if (app.timeline.find(item)) |at| {
                    app.toasts.observe_item(&app.timeline.row(at), app.chat_in_view(), now);
                }
            }
        }
    }
    switch (event.type) {
        .@"settings.updated" => {
            const data = decode(wire.SettingsUpdatedData, scratch, event.data) orelse return change;
            if (data.scope == .global and data.stored and app.palette.model_tools.ready) {
                app.palette.model_tools.take(data.key, data.value);
            }
            app.take_setting(.{
                .key = data.key,
                .value = data.value,
                .scope = data.scope.layer(),
            });
            const Key = enum { model, @"x-ymir/state" };
            if (std.meta.stringToEnum(Key, data.key) != null) {
                app.status.model_catalog_due = true;
            }
            return .applied;
        },
        .@"stats.updated" => {
            const data = decode(wire.StatsUpdatedData, scratch, event.data) orelse return change;
            app.status.update_stats(data);
            return .applied;
        },
        .@"inbox.updated" => {
            const data = decode(wire.InboxUpdatedData, scratch, event.data) orelse return change;
            app.status.set_held(data.count, data.items);
            return .applied;
        },
        .@"x-ymir/grammar.progress" => {
            const data = decode(wire.GrammarProgressData, scratch, event.data) orelse return change;
            app.grammars.progress(data);
            return .applied;
        },
        .@"x-ymir/grammars.installed" => {
            const data = decode(wire.GrammarsInstalledData, scratch, event.data) orelse
                return change;
            app.grammars.ended(data);
            const note = "grammars: {d} installed, {d} failed";
            app.composer.set_notice(.info, note, .{ data.installed.len, data.failed.len });
            return .applied;
        },
        else => return change,
    }
}

fn new_draft_item(app: *const App, event: wire.Event) ?[]const u8 {
    if (event.type != .@"item.completed" or app.timeline.turn_status != .running) return null;
    if (app.composer.editing != .none or app.composer.text().len == 0) return null;
    const item = event.item orelse return null;
    if (app.timeline.find(item)) |index| {
        if (app.timeline.row(index).state == .completed) return null;
    }
    return item;
}

fn take_draft(app: *App, item: []const u8) void {
    const index = app.timeline.find(item) orelse return;
    const row = app.timeline.row(index);
    if (row.kind != .user_message or row.state != .completed or row.automatic) return;
    if (std.mem.eql(u8, app.composer.text(), row.body)) app.composer.sent();
}

/// Only sessions with pending work stay subscribed. These events must not touch the active
/// timeline, draft or selection. A snapshot gap suspends automatic delivery until reopen.
fn apply_parked(app: *App, scratch: Allocator, event: wire.Event) Error!Change {
    const slot = app.queues.slot_for(event.session) orelse
        return apply_background(app, scratch, event);
    if (!slot.watching) return apply_background(app, scratch, event);
    _ = app.warm_sessions.apply_live_event(scratch, event);
    if (slot.queue.needs_snapshot) {
        slot.last_seq = @max(slot.last_seq, event.seq orelse 0);
        return .ignored;
    }
    if (event.seq) |seq| {
        if (seq <= slot.last_seq) return .ignored;
        slot.last_seq = seq;
    }
    const q = &slot.queue;
    switch (event.type) {
        .@"queue.updated" => {
            if ((event.seq orelse return .ignored) < slot.pending.floor_seq) return .ignored;
            const rows = decode([]const wire.QueueEntry, scratch, event.data) orelse
                return .ignored;
            try slot.pending.load(app.gpa, rows);
            q.awaiting_steer = false;
        },
        .@"session.updated" => {
            const data = decode(wire.SessionUpdatedData, scratch, event.data) orelse
                return .ignored;
            if (data.title) |title| app.set_session_title(event.session, title);
            if (data.status) |status| app.set_status(event.session, status);
        },
        .@"subagent.updated" => {
            const data = decode(wire.SubagentUpdatedData, scratch, event.data) orelse
                return .ignored;
            const owner = subagent_owner_of(app, data.parent_id, app.btw.parent_of(event.session));
            app.update_background_subagent(owner, data) catch
                app.composer.set_notice(.info, "Subagent list is partial", .{});
        },
        .@"turn.started" => {
            q.due = false;
            app.set_status(event.session, .running);
        },
        .@"turn.completed" => {
            q.due = true;
            const data = decode(wire.TurnCompletedData, scratch, event.data);
            const done_status: wire.SessionStatus = if (data != null and
                data.?.status == .interrupted) .interrupted else .idle;
            app.set_status(event.session, done_status);
            if (app.btw.is_side(event.session)) {
                if (data != null and data.?.status == .failed) {
                    app.btw.set_failed(event.session, true);
                } else if (done_status == .idle) {
                    app.btw.set_unread(event.session, true);
                }
            }
            if (data) |completed| {
                app.observe_turn_usage(event.session, completed.usage);
            }
        },
        .@"request.opened" => {
            if (app.btw.is_side(event.session)) app.btw.set_waiting(event.session, true);
        },
        .@"request.resolved" => {
            if (app.btw.is_side(event.session)) app.btw.set_waiting(event.session, false);
        },
        .@"item.started", .@"item.completed" => {
            const item = event.item orelse return .ignored;
            slot.pending.delivered(item);
            const shell = slot.shell[0..slot.shell_len];
            if (event.type == .@"item.completed" and std.mem.eql(u8, shell, item)) q.due = true;
        },
        .@"status.updated" => {
            const status = decode(wire.StatusUpdatedData, scratch, event.data) orelse
                return .ignored;
            if (status.busy) return .ignored;
            const exit_info = status.@"x-ymir/exit" orelse return .ignored;
            q.awaiting_steer = false;
            q.due = false;
            app.set_status(event.session, .interrupted);
            if (app.btw.is_side(event.session)) app.btw.set_attention(event.session, false, true);
            var exit_buf: [256]u8 = undefined;
            const exit_msg = App.ymir_exit_text(
                &exit_buf,
                exit_info.code,
                exit_info.signal,
                status.status_line orelse "",
            );
            if (exit_msg.len > 0) {
                app.toasts.push_error(exit_msg, app.toasts.live_ms orelse 0);
            }
            queue_link.recover_parked(app.gpa, slot) catch |err| {
                app.composer.set_notice(
                    .failure,
                    "Recovery held in {s}: {t}",
                    .{ event.session, err },
                );
            };
        },
        .resync => {
            q.needs_snapshot = true;
            q.due = false;
            app.composer.set_notice(.info, "Reopen {s} to check its queue", .{event.session});
        },
        else => return .ignored,
    }
    return .applied;
}

/// A session in the background with no queue to deliver: its sidebar row follows its turns and
/// its title (src/gui/app_sessions_test.odin:50: its own turn.started turns its row Running).
fn apply_background(app: *App, scratch: Allocator, event: wire.Event) Error!Change {
    const warm_changed = app.warm_sessions.apply_live_event(scratch, event);
    switch (event.type) {
        .@"turn.started" => app.set_status(event.session, .running),
        .@"turn.completed" => {
            const data = decode(wire.TurnCompletedData, scratch, event.data);
            const done_status: wire.SessionStatus = if (data != null and
                data.?.status == .interrupted) .interrupted else .idle;
            app.set_status(event.session, done_status);
            if (app.btw.is_side(event.session)) {
                if (data != null and data.?.status == .failed) {
                    app.btw.set_failed(event.session, true);
                } else if (done_status == .idle) {
                    app.btw.set_unread(event.session, true);
                }
            }
        },
        .@"request.opened" => {
            if (!app.btw.is_side(event.session)) return if (warm_changed) .applied else .ignored;
            app.btw.set_waiting(event.session, true);
        },
        .@"request.resolved" => {
            if (!app.btw.is_side(event.session)) return if (warm_changed) .applied else .ignored;
            app.btw.set_waiting(event.session, false);
        },
        .@"session.updated" => {
            const data = decode(wire.SessionUpdatedData, scratch, event.data) orelse
                return .ignored;
            if (data.title) |title| app.set_session_title(event.session, title);
            if (data.status) |status| app.set_status(event.session, status);
            if (data.title == null and data.status == null) return .ignored;
        },
        .@"status.updated" => {
            const status = decode(wire.StatusUpdatedData, scratch, event.data) orelse
                return .ignored;
            if (status.busy or status.@"x-ymir/exit" == null) return .ignored;
            app.set_status(event.session, .interrupted);
            if (app.btw.is_side(event.session)) app.btw.set_attention(event.session, false, true);
        },
        .@"subagent.updated" => {
            const data = decode(wire.SubagentUpdatedData, scratch, event.data) orelse
                return .ignored;
            const owner = subagent_owner_of(app, data.parent_id, app.btw.parent_of(event.session));
            if (app.find_session(owner) == null and app.view_index(owner) == null and
                app.side.background.range(owner).count == 0)
            {
                return .ignored;
            }
            app.update_background_subagent(owner, data) catch
                app.composer.set_notice(.info, "Subagent list is partial", .{});
        },
        else => return if (warm_changed) .applied else .ignored,
    }
    return .applied;
}

pub const RelinkError = Error || ymir_client.client.ConnectError;

/// Process replies and start a due read only after the settings events for this pass.
pub fn update_usage(app: *App, client: *Client, clock: ProviderUsage.Clock) Error!bool {
    return app.status.usage.update(client, app.current(), clock);
}

/// For callers without a connection controller: at most one attempt, with no retry sleep.
pub fn read_host(app: *App, client: *Client, arena: Allocator, project: Project) !bool {
    return read_connected(app, client, arena, project) catch |err| switch (err) {
        error.Closed, error.NotConnected => {
            mark_disconnected(app, client);
            relink(app, client, arena, project) catch |failure| switch (failure) {
                error.FileNotFound, error.ConnectionRefused, error.Closed, error.NotConnected => {},
                else => |other| return other,
            };
            return true;
        },
        else => |other| return other,
    };
}

const UsageSummaryTarget = enum(u8) { popover, page, model_dialog };

const PaletteAsyncStep = enum(u8) {
    legacy_commands = 0,
    commands = 1,
    models = 2,
    schema = 3,
    providers = 4,
    settings = 5,
    model_tools = 6,
    context = 7,
    auto_skill = 8,
    policy_log = 9,
};
fn cancel_session_async(client: *Client) void {
    const kinds = [_]ymir_client.client.AsyncKind{
        .subagent_diff,
        .session_read,
        .settings_read,
        .queue_list,
        .session_items,
        .vcs_diff,
        .warm_delta_sync,
        .commands_list,
        .session_stats,
        .untitled_session_read,
        .untitled_project_sessions,
        .fs_exists,
        .grammars_status,
        .grammar_offer_read,
    };
    for (kinds) |kind| client.cancel_async(kind);
}

/// Starts non-blocking `session/read` and `settings/read` RPCs for `id`, deduplicating per session.
pub fn begin_session_read_async(app: *App, client: *Client, id: []const u8) Error!void {
    if (client.serves(.@"session/read") and !client.has_async_tag(.session_read, id)) {
        _ = client.begin_async(
            .session_read,
            .@"session/read",
            .{ .session = id },
            .{ .tag = id },
        ) catch |err| switch (err) {
            error.Backlog => {},
            else => try report_with(
                app,
                client,
                .background,
                .main,
                .{ .method = .@"session/read" },
                err,
            ),
        };
    }
    _ = try begin_settings_read_async(app, client, id);
}

/// Starts a non-blocking `settings/read` RPC for `id`, deduplicating per session.
pub fn begin_settings_read_async(app: *App, client: *Client, id: []const u8) Error!bool {
    if (!client.serves(.@"settings/read")) return false;
    if (client.has_async_tag(.settings_read, id)) return false;
    _ = client.begin_async(
        .settings_read,
        .@"settings/read",
        .{ .session = id, .keys = &status_file.READ_SETTING_KEYS },
        .{ .tag = id },
    ) catch |err| switch (err) {
        error.Backlog => return false,
        else => {
            try report_with(
                app,
                client,
                .background,
                .main,
                .{ .method = .@"settings/read" },
                err,
            );
            return false;
        },
    };
    return true;
}

/// Starts a non-blocking `queue/list` RPC for `id`, deduplicating per session.
pub fn begin_queue_list_async(app: *App, client: *Client, id: []const u8) Error!bool {
    if (!client.serves(.@"queue/list")) return false;
    if (client.has_async_tag(.queue_list, id)) return false;
    _ = client.begin_async(
        .queue_list,
        .@"queue/list",
        .{ .session = id },
        .{ .tag = id },
    ) catch |err| switch (err) {
        error.Backlog => return false,
        else => {
            try report_with(
                app,
                client,
                .background,
                .main,
                .{ .method = .@"queue/list" },
                err,
            );
            return false;
        },
    };
    return true;
}

/// Starts a non-blocking project-level `settings/read` for draft launch settings.
pub fn begin_project_draft_async(app: *App, client: *Client, project: Project) Error!bool {
    if (!client.serves(.@"settings/read")) return false;
    const tag: []const u8 = switch (project) {
        .id => |id| id,
        .root => |root| root,
    };
    if (client.has_async_tag(.project_draft_read, tag)) return false;
    const params: wire.SettingsReadParams = switch (project) {
        .id => |id| .{ .session = "", .project = id },
        .root => |root| .{ .session = "", .root = root },
    };
    _ = client.begin_async(
        .project_draft_read,
        .@"settings/read",
        params,
        .{ .tag = tag },
    ) catch |err| switch (err) {
        error.Backlog => return false,
        else => {
            try report_with(
                app,
                client,
                .background,
                .project,
                .{ .method = .@"settings/read" },
                err,
            );
            return false;
        },
    };
    return true;
}
fn begin_subagents_list_async(
    app: *App,
    client: *Client,
    owner: []const u8,
    current_id: []const u8,
) Error!void {
    if (client.has_async_tag(.subagents_list, owner)) return;
    _ = client.begin_async(
        .subagents_list,
        .@"subagents/list",
        .{ .session = owner },
        .{
            .tag = owner,
            .aux = current_id,
            .aux_i64 = @bitCast(app.subagent_event_epoch),
        },
    ) catch |err| switch (err) {
        error.Backlog => {},
        else => try report_with(
            app,
            client,
            .background,
            .main,
            .{ .method = .@"subagents/list" },
            err,
        ),
    };
}

fn begin_read_plan_async(app: *App, client: *Client, project: Project) Error!void {
    if (!client.serves(.@"plan/read")) return;
    if (client.has_async(.plan_read)) return;
    const root = app.project_root();
    const params: wire.PlanReadParams = switch (project) {
        .id => |id| .{ .project = id },
        .root => |folder| .{ .root = if (folder.len > 0) folder else root },
    };
    _ = client.begin_async(.plan_read, .@"plan/read", params, .{}) catch |err| switch (err) {
        error.Remote, error.Backlog => {},
        else => return err,
    };
}

fn begin_inbox_list(app: *App, client: *Client) Error!void {
    const session = app.held_mail.session();
    if (!client.serves(.@"inbox/list")) return app.held_mail.fail(session);
    if (client.has_async_tag(.inbox_list, session)) return;
    _ = client.begin_async(
        .inbox_list,
        .@"inbox/list",
        .{ .session = session },
        .{ .tag = session },
    ) catch |err| switch (err) {
        error.Remote, error.Backlog => app.held_mail.fail(session),
        else => return err,
    };
}

fn begin_backlog_list_async(app: *App, client: *Client) Error!void {
    if (!client.serves(.@"x-ymir/backlog/list")) return;
    const session = app.current() orelse return;
    if (client.has_async_tag(.backlog_list, session)) return;
    _ = client.begin_async(
        .backlog_list,
        .@"x-ymir/backlog/list",
        .{ .session = session },
        .{ .tag = session },
    ) catch |err| switch (err) {
        error.Remote, error.Backlog => {},
        else => return err,
    };
}

fn finish_subagent_diff_slot(
    app: *App,
    client: *Client,
    arena: Allocator,
    view: ymir_client.client.AsyncSlotView,
) Error!bool {
    var subagent_buf: [128]u8 = undefined;
    const subagent_len = @min(view.tag.len, subagent_buf.len);
    @memcpy(subagent_buf[0..subagent_len], view.tag[0..subagent_len]);
    const subagent_id = subagent_buf[0..subagent_len];

    var session_buf: [128]u8 = undefined;
    const session_len = @min(view.aux.len, session_buf.len);
    @memcpy(session_buf[0..session_len], view.aux[0..session_len]);
    const session_id = session_buf[0..session_len];

    const started_ms = view.aux_i64;
    const class: SubagentDiff.Class = @fromBackingInt(@intCast(view.aux_u8));

    const read: SubagentDiff.Read = read: {
        const result = client.take_async(
            arena,
            view.id,
            .@"vcs/diff",
        ) catch |failure| switch (failure) {
            error.Closed, error.NotConnected => |lost| return lost,
            else => break :read .failed,
        };
        if (result.removed) break :read .gone;
        const counts = SubagentDiff.count_result(arena, result) catch |err| switch (err) {
            error.OutOfMemory, error.TooManyFiles => break :read .failed,
        };
        break :read .{ .counts = counts };
    };
    const current = app.current() orelse return false;
    if (!std.mem.eql(u8, current, session_id)) return false;
    app.subagent_diff.finish(.{
        .id = subagent_id,
        .started_ms = started_ms,
        .class = class,
    }, app.wall_ms, read);
    return true;
}

/// Re-applies the active model's display name after async `settings/read` updates `status.model`,
/// regardless of whether `model/list` arrived before or after `settings/read`.
fn resolve_status_model_name(app: *App) void {
    if (app.palette_load.models.models.len > 0) {
        app.status.set_model_catalog(app.palette_load.models.models);
        return;
    }
    if (!app.palette.loaded) return;
    const active = app.status.model();
    if (active.len == 0) return;
    for (app.palette.entries.items) |entry| {
        if (entry.kind != .model) continue;
        if (!std.mem.eql(u8, app.palette.text(entry.name), active)) continue;
        const detail = app.palette.text(entry.detail);
        if (detail.len > 0) app.status.set_model_name(detail);
        return;
    }
}

fn finish_palette_async_slot(
    app: *App,
    client: *Client,
    arena: Allocator,
    view: ymir_client.client.AsyncSlotView,
    tag: []const u8,
) Error!bool {
    const step = std.enums.fromInt(PaletteAsyncStep, view.aux_u8) orelse {
        client.cancel_async_id(view.id);
        return false;
    };
    if (step == .legacy_commands) {
        const listed = client.take_async(arena, view.id, .@"commands/list") catch |err| {
            try report_with(app, client, .background, .main, .{ .method = .@"commands/list" }, err);
            return true;
        };
        if (app.current()) |cur| if (std.mem.eql(u8, cur, tag)) {
            app.continuation.set_from_commands(listed.commands);
            return true;
        };
        return false;
    }

    const gen: u64 = @bitCast(view.aux_i64);
    const cur = app.current();
    if (cur == null or !std.mem.eql(u8, cur.?, tag) or !app.palette_load.matches(tag, gen)) {
        client.cancel_async_id(view.id);
        return false;
    }

    switch (step) {
        .legacy_commands => unreachable,
        .commands => {
            app.palette_load.core_pending.commands = false;
            const stage_alloc = app.palette_load.stage_arena.?.allocator();
            if (client.take_async(stage_alloc, view.id, .@"commands/list")) |listed| {
                app.palette_load.commands = listed;
                app.palette_load.core_any_ok = true;
                app.palette_load.commands_failed = false;
            } else |err| switch (err) {
                error.Remote => {
                    app.palette_load.commands_failed = true;
                    app.composer.refused(&client.last_error);
                },
                error.Closed, error.NotConnected, error.OutOfMemory => |fatal| {
                    app.palette_load.cancel();
                    return fatal;
                },
                else => {
                    app.palette_load.commands_failed = true;
                    try report_with(
                        app,
                        client,
                        .background,
                        .main,
                        .{ .method = .@"commands/list" },
                        err,
                    );
                },
            }
            if (!app.palette_load.core_pending.any() and !app.palette_load.core_applied) {
                try finish_palette_core(app, client, tag, gen);
            }
            app.palette_load.finish_if_idle();
            return true;
        },
        .models => {
            app.palette_load.core_pending.models = false;
            const stage_alloc = app.palette_load.stage_arena.?.allocator();
            if (client.take_async(stage_alloc, view.id, .@"model/list")) |listed| {
                app.palette_load.models = listed;
                app.palette_load.core_any_ok = true;
                app.status.set_model_catalog(listed.models);
                app.status.model_catalog_due = false;
            } else |err| switch (err) {
                error.Remote => {
                    app.status.set_model_catalog(&.{});
                    app.status.model_catalog_due = false;
                },
                error.Closed, error.NotConnected, error.OutOfMemory => |fatal| {
                    app.palette_load.cancel();
                    return fatal;
                },
                else => try report_with(
                    app,
                    client,
                    .background,
                    .main,
                    .{ .method = .@"model/list" },
                    err,
                ),
            }
            if (!app.palette_load.core_pending.any() and !app.palette_load.core_applied) {
                try finish_palette_core(app, client, tag, gen);
            }
            app.palette_load.finish_if_idle();
            return true;
        },
        .schema => {
            app.palette_load.core_pending.schema = false;
            const stage_alloc = app.palette_load.stage_arena.?.allocator();
            if (client.take_async(stage_alloc, view.id, .@"settings/schema")) |listed| {
                app.palette_load.settings = listed.settings;
                app.palette_load.core_any_ok = true;
            } else |err| switch (err) {
                error.Remote => app.composer.refused(&client.last_error),
                error.Closed, error.NotConnected, error.OutOfMemory => |fatal| {
                    app.palette_load.cancel();
                    return fatal;
                },
                else => try report_with(
                    app,
                    client,
                    .background,
                    .main,
                    .{ .method = .@"settings/schema" },
                    err,
                ),
            }
            if (!app.palette_load.core_pending.any() and !app.palette_load.core_applied) {
                try finish_palette_core(app, client, tag, gen);
            }
            app.palette_load.finish_if_idle();
            return true;
        },
        .providers => {
            app.palette_load.extra_pending.providers = false;
            if (client.take_async(arena, view.id, .@"x-ymir/providers/list")) |listed| {
                app.palette.providers.fill(listed, .list);
            } else |err| switch (err) {
                error.Remote => {},
                error.Closed, error.NotConnected, error.OutOfMemory => |fatal| {
                    app.palette_load.cancel();
                    return fatal;
                },
                else => try report_with(
                    app,
                    client,
                    .background,
                    .main,
                    .{ .method = .@"x-ymir/providers/list" },
                    err,
                ),
            }
            app.palette_load.finish_if_idle();
            return true;
        },
        .settings => {
            app.palette_load.extra_pending.settings = false;
            if (client.take_async(arena, view.id, .@"settings/read")) |values| {
                app.sandbox_view.clear_settings(app.gpa);
                for (values.settings) |setting| app.take_setting(setting);
                resolve_status_model_name(app);
            } else |err| switch (err) {
                error.Remote => app.composer.refused(&client.last_error),
                error.Closed, error.NotConnected, error.OutOfMemory => |fatal| {
                    app.palette_load.cancel();
                    return fatal;
                },
                else => try report_with(
                    app,
                    client,
                    .background,
                    .main,
                    .{ .method = .@"settings/read" },
                    err,
                ),
            }
            app.palette_load.finish_if_idle();
            return true;
        },
        .model_tools => {
            app.palette_load.extra_pending.model_tools = false;
            if (client.take_async(arena, view.id, .@"settings/read")) |result| {
                const settings = &app.palette.model_tools;
                settings.take_default(.null);
                settings.take_models(.null);
                for (result.settings) |setting| settings.take(setting.key, setting.value);
                settings.ready = true;
            } else |err| switch (err) {
                error.Remote => app.composer.refused(&client.last_error),
                error.Closed, error.NotConnected, error.OutOfMemory => |fatal| {
                    app.palette_load.cancel();
                    return fatal;
                },
                else => try report_with(
                    app,
                    client,
                    .background,
                    .main,
                    .{ .method = .@"settings/read" },
                    err,
                ),
            }
            app.palette_load.finish_if_idle();
            return true;
        },
        .context => {
            app.palette_load.extra_pending.context = false;
            if (client.take_async(arena, view.id, .@"settings/read")) |read| {
                const value: wire.Value = if (read.settings.len == 0)
                    .null
                else
                    read.settings[0].value;
                app.take_setting(.{ .key = "context", .value = value, .scope = .global });
            } else |err| switch (err) {
                error.Remote => app.composer.refused(&client.last_error),
                error.Closed, error.NotConnected, error.OutOfMemory => |fatal| {
                    app.palette_load.cancel();
                    return fatal;
                },
                else => try report_with(
                    app,
                    client,
                    .background,
                    .main,
                    .{ .method = .@"settings/read" },
                    err,
                ),
            }
            app.palette_load.finish_if_idle();
            return true;
        },
        .auto_skill => {
            app.palette_load.extra_pending.auto_skill = false;
            if (client.take_async(arena, view.id, .@"skills/set")) |_| {
                try begin_palette_load_async(app, client, true);
                return true;
            } else |err| switch (err) {
                error.Remote => {
                    app.composer.refused(&client.last_error);
                    app.auto_skills_checked = true;
                },
                error.Closed, error.NotConnected, error.OutOfMemory => |fatal| {
                    app.palette_load.cancel();
                    return fatal;
                },
                else => try report_with(
                    app,
                    client,
                    .background,
                    .main,
                    .{ .method = .@"skills/set" },
                    err,
                ),
            }
            app.palette_load.finish_if_idle();
            return true;
        },
        .policy_log => {
            app.palette_load.extra_pending.policy_log = false;
            if (client.take_async(arena, view.id, .@"session/policy_log")) |res| {
                app.sandbox_view.take_policy_log(res);
            } else |err| switch (err) {
                error.Remote => app.sandbox_view.take_policy_log_error(
                    client.last_error.message(),
                ),
                error.Closed, error.NotConnected, error.OutOfMemory => |fatal| {
                    app.palette_load.cancel();
                    return fatal;
                },
                else => try report_with(
                    app,
                    client,
                    .background,
                    .main,
                    .{ .method = .@"session/policy_log" },
                    err,
                ),
            }
            app.palette_load.finish_if_idle();
            return true;
        },
    }
}

fn drain_subagent_diffs(app: *App, client: *Client, arena: Allocator) Error!bool {
    try client.poll_async_ready();
    var changed = false;
    while (client.peek_async_kind(.subagent_diff)) |view| {
        if (try finish_subagent_diff_slot(app, client, arena, view)) changed = true;
    }
    return changed;
}
pub fn drain_async(app: *App, client: *Client, arena: Allocator, project: Project) Error!bool {
    // The reply under decode keeps its slot, and the other replies wait with it: only
    // `finish_snapshot` ends that wait.
    if (app.snapshot_job != null) return false;
    try client.poll_async_ready();
    // A lost link drops the subscribe of a sidebar open; the next attach restores the session.
    if (app.opening) |*opening| {
        if (!client.has_async_tag(.session_subscribe, opening.text())) {
            app.opening = null;
            app.side.pending = null;
            app.warm_sessions.cancel_hold();
        }
    }
    var changed = false;
    // The notice stays while a request is late: a reply to another one does not end its wait.
    // An open after a blocking read without an answer waits too, before it is late itself.
    defer if (host_silent_shown(app) and app.opening == null and !client.has_late_async())
        app.composer.clear_notice();
    var guard: usize = 0;
    while (guard < ymir_client.client.ASYNC_SLOTS_MAX) : (guard += 1) {
        const view = client.peek_async() orelse break;
        if (view.kind == WORKFLOW_SLOT) {
            changed = true;
            try finish_workflow(app, client, view.id, view.timed_out);
            continue;
        }
        var tag_buf: [128]u8 = undefined;
        const tag_len = @min(view.tag.len, tag_buf.len);
        @memcpy(tag_buf[0..tag_len], view.tag[0..tag_len]);
        const tag = tag_buf[0..tag_len];

        var aux_buf: [128]u8 = undefined;
        const aux_len = @min(view.aux.len, aux_buf.len);
        @memcpy(aux_buf[0..aux_len], view.aux[0..aux_len]);
        const aux = aux_buf[0..aux_len];

        if (view.timed_out) {
            changed = true;
            if (waits_for_late_reply(app, view.kind, tag, view.extensions)) {
                client.extend_async(view.id);
                if (view.kind == .turn_start) queue_link.mark_late(app, arena, view.id);
                show_host_silent(app);
                continue;
            }
            switch (view.kind) {
                .session_subscribe, .warm_delta_sync => if (!subscribe_wanted(app, tag)) {
                    // The host can still make this subscription: it must not keep it.
                    client.cancel_async_id(view.id);
                    _ = try client.unsubscribe(tag);
                    continue;
                } else if (view.kind == .warm_delta_sync) {
                    client.cancel_async_id(view.id);
                    app.composer.set_notice(.failure, HOST_GAVE_UP, .{});
                    continue;
                },
                else => {},
            }
        }
        switch (view.kind) {
            .subagent_diff => {
                if (try finish_subagent_diff_slot(app, client, arena, view)) changed = true;
            },
            .session_read => {
                const read = client.take_async(arena, view.id, .@"session/read") catch |err| {
                    try report_with(
                        app,
                        client,
                        .background,
                        .main,
                        .{ .method = .@"session/read" },
                        err,
                    );
                    changed = true;
                    continue;
                };
                if (app.current()) |cur| if (std.mem.eql(u8, cur, tag)) {
                    apply_session_read_result(app, read);
                    changed = true;
                };
            },
            .settings_read => {
                const values = client.take_async(arena, view.id, .@"settings/read") catch |err| {
                    try report_with(
                        app,
                        client,
                        .background,
                        .main,
                        .{ .method = .@"settings/read" },
                        err,
                    );
                    changed = true;
                    continue;
                };
                if (app.current()) |cur| if (std.mem.eql(u8, cur, tag)) {
                    for (values.settings) |setting| app.take_setting(setting);
                    resolve_status_model_name(app);
                    changed = true;
                };
            },
            .subagents_list => {
                const list = client.take_async(arena, view.id, .@"subagents/list") catch |err| {
                    try report_with(
                        app,
                        client,
                        .background,
                        .main,
                        .{ .method = .@"subagents/list" },
                        err,
                    );
                    if (app.current()) |cur| {
                        if (std.mem.eql(u8, app.btw.parent_of(cur), tag)) app.side.pending = null;
                    }
                    changed = true;
                    continue;
                };
                const owner = tag;
                const expected = if (aux.len > 0) aux else tag;
                const is_current_owner = if (app.current()) |cur|
                    std.mem.eql(u8, cur, expected) or
                        std.mem.eql(u8, app.btw.parent_of(cur), owner)
                else
                    false;
                const list_epoch: u64 = @bitCast(view.aux_i64);
                const stale = app.subagent_event_epoch != list_epoch;
                apply_subagents_list(app, owner, list.subagents, is_current_owner, stale);
                changed = true;
            },
            .queue_list => {
                const list = client.take_async(arena, view.id, .@"queue/list") catch |err| {
                    try report_with(
                        app,
                        client,
                        .background,
                        .main,
                        .{ .method = .@"queue/list" },
                        err,
                    );
                    changed = true;
                    continue;
                };
                if (app.current()) |cur| if (std.mem.eql(u8, cur, tag)) {
                    try app.pending.load(app.gpa, list.queue);
                    changed = true;
                };
            },
            .session_subscribe => {
                if (!opening_wanted(app, tag) and subagent_subscribe_wanted(app, tag)) {
                    if (try finish_subagent_subscribe(app, client, arena, view.id, tag)) {
                        changed = true;
                    }
                    continue;
                }
                if (try finish_opening(app, client, arena, view.id, tag)) changed = true;
                // Its slot stays until the decode ends; the other replies wait with it.
                if (app.snapshot_job != null) return changed;
            },
            .warm_delta_sync => {
                const current = app.current();
                if (current == null or !std.mem.eql(u8, current.?, tag)) {
                    try let_open_go(app, client, view.id, tag);
                    continue;
                }
                const subscribed = client.take_async(
                    arena,
                    view.id,
                    .@"session/subscribe",
                ) catch |err| {
                    try report_with(
                        app,
                        client,
                        .background,
                        .main,
                        .{ .method = .@"session/subscribe" },
                        err,
                    );
                    changed = true;
                    continue;
                };
                app.view.caught_up_seq = subscribed.last_seq;
                if (subscribed.snapshot) |snapshot| {
                    if (std.mem.eql(u8, snapshot.session.id, tag)) {
                        app.set_status(tag, snapshot.session.status);
                        const hydrated = apply_snapshot_details(app, snapshot);
                        if (hydrated) client.set_snapshot_hydrated(tag);
                        if (snapshot.items.len > 0 and
                            snapshot.snapshot_seq > app.timeline.last_seq)
                        {
                            var rebuilt: Timeline = .init(app.gpa);
                            defer rebuilt.deinit();
                            try rebuilt.load(arena, snapshot);
                            std.mem.swap(Timeline, &app.timeline, &rebuilt);
                            app.view.restore_scroll_anchor();
                        } else if (snapshot.snapshot_seq > app.timeline.last_seq) {
                            app.timeline.last_seq = snapshot.snapshot_seq;
                        }
                        try install_queue_snapshot(app, arena, snapshot);
                        changed = true;
                    }
                }
            },
            .session_items => {
                const target: app_file.OlderTarget = @fromBackingInt(@intCast(view.aux_u8));
                const page = client.take_async(arena, view.id, .@"session/items") catch |err| {
                    const still_current = switch (target) {
                        .session => if (app.current()) |cur|
                            std.mem.eql(u8, cur, tag)
                        else
                            false,
                        .subagent => app.subagent_load.state == .ready and
                            if (app.subagent_loaded()) |cur|
                                std.mem.eql(u8, cur, tag)
                            else
                                false,
                    };
                    if (!still_current) continue;
                    switch (target) {
                        .session => app.view.note_older_failed(),
                        .subagent => app.subagent_view.note_older_failed(),
                    }
                    const origin: ReportOrigin = switch (target) {
                        .session => .main,
                        .subagent => .{ .subagent = tag },
                    };
                    try report_with(
                        app,
                        client,
                        .background,
                        origin,
                        .{ .method = .@"session/items" },
                        err,
                    );
                    changed = true;
                    continue;
                };
                switch (target) {
                    .session => {
                        const cur = app.current() orelse continue;
                        if (!std.mem.eql(u8, cur, tag)) continue;
                        const cursor = app.timeline.history_cursor() orelse continue;
                        if (!std.mem.eql(u8, cursor, aux)) continue;
                        app.view.clear_older_retry();
                        const added = try app.timeline.prepend(arena, page);
                        try app.view.prepend_rows(app.gpa, added);
                        changed = true;
                    },
                    .subagent => {
                        if (app.subagent_load.state != .ready) continue;
                        const cur = app.subagent_loaded() orelse continue;
                        if (!std.mem.eql(u8, cur, tag)) continue;
                        const cursor = app.subagent_timeline.history_cursor() orelse continue;
                        if (!std.mem.eql(u8, cursor, aux)) continue;
                        app.subagent_view.clear_older_retry();
                        const added = try app.subagent_timeline.prepend(arena, page);
                        try app.subagent_view.prepend_rows(app.gpa, added);
                        changed = true;
                    },
                }
            },
            .more_sessions => {
                const group: u8 = view.aux_u8;
                if (group >= app.side.project_count) {
                    client.cancel_async_id(view.id);
                    continue;
                }
                const paging = &app.side.projects[group].paging;
                const cursor = paging.cursor() orelse "";
                const current = std.mem.eql(u8, cursor, tag);
                const page = client.take_async(
                    arena,
                    view.id,
                    .@"project/sessions",
                ) catch |err| {
                    if (current) paging.request = .failed;
                    try report_with(
                        app,
                        client,
                        .background,
                        .project,
                        .{ .method = .@"project/sessions" },
                        err,
                    );
                    changed = true;
                    continue;
                };
                if (page.next) |next| {
                    if (next.len == 0 or next.len > sidebar.CURSOR_BYTES_MAX or
                        std.mem.eql(u8, next, tag))
                    {
                        if (current) paging.request = .failed;
                        try report_with(
                            app,
                            client,
                            .background,
                            .project,
                            .{ .method = .@"project/sessions" },
                            error.BadMessage,
                        );
                        changed = true;
                        continue;
                    }
                }
                if (!current) continue;
                app.append_sessions(page.sessions, group) catch |err| {
                    paging.request = .failed;
                    return err;
                };
                paging.set_cursor(page.next);
                paging.request = .idle;
                const shown = &app.side.projects[group].shown;
                shown.* = @max(shown.*, sidebar.PROJECT_ROWS) +| @max(
                    sidebar.PROJECT_MORE,
                    @as(u32, @intCast(page.sessions.len)),
                );
                changed = true;
            },
            .pinned_sessions, .find_sessions => {
                try take_found(app, client, arena, view);
                changed = true;
            },
            .vcs_diff => {
                if (finish_vcs_diff_slot(app, client, arena, view)) |finished| {
                    if (finished) changed = true;
                } else |err| {
                    try report_with(app, client, .background, active_origin(app), .load_diff, err);
                    changed = true;
                }
            },
            .project_draft_read => {
                const read = client.take_async(arena, view.id, .@"settings/read") catch |err| {
                    if (err == error.Remote) {
                        const kind = client.last_error.kind;
                        if (kind == .method_not_found or kind == .not_found) continue;
                    }
                    try report_with(
                        app,
                        client,
                        .background,
                        .project,
                        .{ .method = .@"settings/read" },
                        err,
                    );
                    changed = true;
                    continue;
                };
                if (app.current() != null) continue;
                app.sandbox_view.clear_settings(app.gpa);
                for (read.settings) |setting| app.take_setting(setting);
                if (app.draft_mode) |mode| {
                    app.status.current[status_file.MODE_SETTING] = @backingInt(mode);
                }
                const last = app.ui_state.settings.last_model;
                if (app.status.model().len == 0 and last.len > 0) {
                    app.take_setting(.{ .key = "model", .value = .{ .string = last } });
                }
                if (app.status.model().len > 0 and client.serves(.@"model/list") and
                    client.catalog_id == null)
                {
                    client.begin_catalog_params(project_catalog_params(project)) catch |err|
                        try report_with(
                            app,
                            client,
                            .background,
                            .project,
                            .{ .method = .@"model/list" },
                            err,
                        );
                    app.palette_load.project_catalog_gen = app.palette_load.generation;
                }
                changed = true;
            },
            .files_find => {
                const found = client.take_async(
                    arena,
                    view.id,
                    .@"x-ymir/files/find",
                ) catch |err| switch (err) {
                    error.Remote => {
                        if (app.mention.inflight_files_id == view.id) {
                            app.mention.inflight_files_id = null;
                            app.composer.refused(&client.last_error);
                            changed = true;
                        }
                        continue;
                    },
                    error.Timeout => {
                        if (app.mention.inflight_files_id == view.id) {
                            app.mention.inflight_files_id = null;
                        }
                        continue;
                    },
                    else => return err,
                };
                if (app.mention.inflight_files_id == view.id) {
                    app.mention.inflight_files_id = null;
                    if (app.current()) |cur| if (std.mem.eql(u8, cur, tag) and
                        app.mention.active and !app.mention.in_selector)
                    {
                        const asked_query = try arena.dupe(u8, app.mention.inflight_files_query());
                        try app.mention.set_paths(app.gpa, asked_query, found.paths);
                        changed = true;
                    };
                }
            },
            .symbols_find => {
                const found = client.take_async(
                    arena,
                    view.id,
                    .@"x-ymir/symbols/find",
                ) catch |err| switch (err) {
                    error.Remote => {
                        if (app.mention.inflight_symbols_id == view.id) {
                            app.mention.inflight_symbols_id = null;
                            app.composer.refused(&client.last_error);
                            changed = true;
                        }
                        continue;
                    },
                    error.Timeout => {
                        if (app.mention.inflight_symbols_id == view.id) {
                            app.mention.inflight_symbols_id = null;
                        }
                        continue;
                    },
                    else => return err,
                };
                if (app.mention.inflight_symbols_id == view.id) {
                    app.mention.inflight_symbols_id = null;
                    if (app.current()) |cur| if (std.mem.eql(u8, cur, tag) and
                        app.mention.active and app.mention.in_selector)
                    {
                        const asked_path = try arena.dupe(u8, app.mention.inflight_symbols_path());
                        const asked_query = try arena.dupe(
                            u8,
                            app.mention.inflight_symbols_query(),
                        );
                        try app.mention.set_symbols(app.gpa, asked_path, asked_query, found);
                        app.record_symbols(found.symbols);
                        changed = true;
                    };
                }
            },
            .request_respond,
            .turn_interrupt,
            .subagents_cancel,
            => client.cancel_async_id(view.id),
            .commands_list => {
                if (try finish_palette_async_slot(app, client, arena, view, tag)) {
                    changed = true;
                }
            },
            .session_stats => {
                const stats = client.take_async(arena, view.id, .@"session/stats") catch |err| {
                    try report_with(
                        app,
                        client,
                        .background,
                        .main,
                        .{ .method = .@"session/stats" },
                        err,
                    );
                    changed = true;
                    continue;
                };
                if (app.current()) |cur| if (std.mem.eql(u8, cur, tag)) {
                    app.status.set_stats(stats);
                    changed = true;
                };
            },
            .plan_read => {
                const result = client.take_async(
                    arena,
                    view.id,
                    .@"plan/read",
                ) catch |err| switch (err) {
                    error.Remote, error.Timeout => continue,
                    else => return err,
                };
                const outcome = try app.plan.apply_wire(
                    app.gpa,
                    arena,
                    app.project_root(),
                    app.current(),
                    result,
                );
                app.apply_plan_outcome(outcome) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.TooManyRows, error.TextTooLarge, error.BadData => {},
                };
                try begin_backlog_list_async(app, client);
                changed = true;
            },
            .inbox_list => {
                changed = true;
                var next: std.heap.ArenaAllocator = .init(app.gpa);
                const result = client.take_async(
                    next.allocator(),
                    view.id,
                    .@"inbox/list",
                ) catch |err| {
                    next.deinit();
                    app.held_mail.fail(tag);
                    switch (err) {
                        error.Remote, error.Timeout => continue,
                        else => return err,
                    }
                };
                app.held_mail.show(tag, next, result);
            },
            .backlog_list => {
                const result = client.take_async(
                    arena,
                    view.id,
                    .@"x-ymir/backlog/list",
                ) catch |err| switch (err) {
                    error.Remote, error.Timeout => continue,
                    else => return err,
                };
                try app.requests.apply_wire(app.gpa, app.project_root(), result);
                changed = true;
            },
            .host_summary => {
                const summary = client.take_async(
                    arena,
                    view.id,
                    .@"x-ymir/host/summary",
                ) catch |err| switch (err) {
                    error.Remote, error.Timeout => {
                        app.storage_page.set_worktrees(&.{});
                        changed = true;
                        continue;
                    },
                    else => return err,
                };
                apply_host_summary(app, summary);
                changed = true;
            },
            .usage_summary => {
                const target: UsageSummaryTarget = @fromBackingInt(@intCast(view.aux_u8));
                switch (target) {
                    .popover => {
                        if (client.take_async(arena, view.id, .@"x-ymir/usage.summary")) |result| {
                            app.status.more.set_usage_summary(result);
                        } else |err| switch (err) {
                            error.Remote => app.status.more.set_usage_failed(
                                client.last_error.message(),
                            ),
                            error.Timeout => app.status.more.set_usage_failed(
                                "Usage request timed out",
                            ),
                            else => return err,
                        }
                    },
                    .page => {
                        var next: std.heap.ArenaAllocator = .init(app.gpa);
                        const page_res = client.take_async(
                            next.allocator(),
                            view.id,
                            .@"x-ymir/usage.summary",
                        );
                        if (page_res) |result| {
                            app.usage_page.set_summary(next, result, app.wall_ms);
                        } else |err| {
                            next.deinit();
                            switch (err) {
                                error.Remote => app.usage_page.set_failed(
                                    client.last_error.message(),
                                ),
                                error.Timeout => app.usage_page.set_failed(
                                    "Usage request timed out",
                                ),
                                else => return err,
                            }
                        }
                    },
                    .model_dialog => {
                        var next: std.heap.ArenaAllocator = .init(app.gpa);
                        const model_res = client.take_async(
                            next.allocator(),
                            view.id,
                            .@"x-ymir/usage.summary",
                        );
                        if (model_res) |result| {
                            app.usage_page.set_model_summary(next, result);
                        } else |err| {
                            next.deinit();
                            switch (err) {
                                error.Remote, error.Timeout => app.usage_page.set_model_failed(),
                                else => return err,
                            }
                        }
                    },
                }
                changed = true;
            },
            .session_profile => {
                var next: std.heap.ArenaAllocator = .init(app.gpa);
                const profile = client.take_async(
                    next.allocator(),
                    view.id,
                    .@"x-ymir/session/profile",
                );
                if (profile) |result| {
                    try app.profiler.set_profile(next, result, app.wall_ms);
                } else |err| {
                    next.deinit();
                    switch (err) {
                        error.Remote => app.profiler.set_failed(client.last_error.message()),
                        error.Timeout => app.profiler.set_failed("Profile request timed out"),
                        else => return err,
                    }
                }
                changed = true;
            },
            .project_sessions => {
                const page = client.take_async(arena, view.id, .@"project/sessions") catch |err| {
                    try report_with(
                        app,
                        client,
                        .background,
                        .project,
                        .{ .method = .@"project/sessions" },
                        err,
                    );
                    changed = true;
                    continue;
                };
                for (page.sessions) |row| {
                    if (row.title.len != 0) app.set_session_title(row.id, row.title);
                }
                changed = true;
            },
            .untitled_session_read => {
                const read = client.take_async(arena, view.id, .@"session/read") catch |err| {
                    try report_with(
                        app,
                        client,
                        .background,
                        .main,
                        .{ .method = .@"session/read" },
                        err,
                    );
                    changed = true;
                    continue;
                };
                if (!std.mem.eql(u8, read.session.id, tag)) continue;
                if (read.session.title.len != 0) {
                    app.set_session_title(tag, read.session.title);
                    changed = true;
                    continue;
                }
                const wants_sessions = client.serves(.@"project/sessions") and
                    !client.has_async_tag(.untitled_project_sessions, tag);
                if (wants_sessions) {
                    const params: wire.ProjectSessionsParams = switch (project) {
                        .id => |pid| .{ .project = pid, .limit = SESSIONS_PAGE },
                        .root => |root| .{ .root = root, .limit = SESSIONS_PAGE },
                    };
                    _ = client.begin_async(
                        .untitled_project_sessions,
                        .@"project/sessions",
                        params,
                        .{ .tag = tag },
                    ) catch |err| switch (err) {
                        error.Backlog => {},
                        else => try report_with(
                            app,
                            client,
                            .background,
                            .main,
                            .{ .method = .@"project/sessions" },
                            err,
                        ),
                    };
                }
            },
            .untitled_project_sessions => {
                const page = client.take_async(arena, view.id, .@"project/sessions") catch |err| {
                    try report_with(
                        app,
                        client,
                        .background,
                        .main,
                        .{ .method = .@"project/sessions" },
                        err,
                    );
                    changed = true;
                    continue;
                };
                for (page.sessions) |row| {
                    if (!std.mem.eql(u8, row.id, tag)) continue;
                    app.set_session_title(tag, row.title);
                    changed = true;
                    break;
                }
            },
            .worktree_list => {
                const res = client.take_async(
                    arena,
                    view.id,
                    .@"x-ymir/worktree/list",
                ) catch |err| switch (err) {
                    error.Remote, error.Timeout => {
                        app.start_worktree.mark_list_loaded();
                        changed = true;
                        continue;
                    },
                    else => return err,
                };
                app.start_worktree.set_worktrees(res.worktrees);
                try apply_git_panel_worktrees(app, arena, res.worktrees);
                changed = true;
            },
            .worktree_branches => {
                const res = client.take_async(
                    arena,
                    view.id,
                    .@"x-ymir/worktree/branches",
                ) catch |err| switch (err) {
                    error.Remote, error.Timeout => {
                        app.start_worktree.mark_branches_loaded();
                        changed = true;
                        continue;
                    },
                    else => return err,
                };
                app.start_worktree.set_branches(res.current, res.branches);
                changed = true;
            },
            .worktree_remove => {
                app.git.busy = false;
                _ = client.take_async(
                    arena,
                    view.id,
                    .@"x-ymir/worktree/remove",
                ) catch |err| switch (err) {
                    error.Remote => {
                        const msg = client.last_error.message();
                        app.toasts.push_error(
                            if (msg.len > 0) msg else "Could not remove worktree",
                            app.toasts.live_ms orelse 0,
                        );
                        changed = true;
                        continue;
                    },
                    error.Timeout => {
                        app.toasts.push_error(
                            "Worktree removal timed out",
                            app.toasts.live_ms orelse 0,
                        );
                        changed = true;
                        continue;
                    },
                    else => return err,
                };
                app.toasts.push(
                    .info,
                    "Worktree removed",
                    (app.toasts.live_ms orelse 0) +| toasts_file.UNDO_MS,
                );
                _ = try begin_worktree_list_async(client, project);
                changed = true;
            },
            .worktree_merge => {
                app.git.busy = false;
                const res = client.take_async(
                    arena,
                    view.id,
                    .@"x-ymir/worktree/merge",
                ) catch |err| switch (err) {
                    error.Remote => {
                        const msg = client.last_error.message();
                        app.toasts.push_error(
                            if (msg.len > 0) msg else "Could not merge worktree",
                            app.toasts.live_ms orelse 0,
                        );
                        changed = true;
                        continue;
                    },
                    error.Timeout => {
                        app.toasts.push_error(
                            "Worktree merge timed out",
                            app.toasts.live_ms orelse 0,
                        );
                        changed = true;
                        continue;
                    },
                    else => return err,
                };
                const msg = if (res.removed)
                    "Merged and removed worktree"
                else
                    "Merged worktree branch";
                app.toasts.push(
                    .info,
                    msg,
                    (app.toasts.live_ms orelse 0) +| toasts_file.UNDO_MS,
                );
                _ = try begin_worktree_list_async(client, project);
                changed = true;
            },
            .git_panel => {
                const now = app.toasts.live_ms orelse 0;
                changed = true;
                const result = client.take_async(
                    arena,
                    view.id,
                    .@"x-ymir/git/panel",
                ) catch |err| switch (err) {
                    error.Remote, error.Timeout => {
                        app.git.loading = false;
                        app.toasts.push_error("Could not read the repository", now);
                        continue;
                    },
                    else => return err,
                };
                if (app.current()) |id| if (std.mem.eql(u8, id, tag)) {
                    try app.git.receive(&result);
                    if (result.failure.len > 0) app.toasts.push_error(result.failure, now);
                };
            },
            .git_action => {
                const now = app.toasts.live_ms orelse 0;
                app.git.busy = false;
                app.git.refresh_wanted = true;
                changed = true;
                const result = client.take_async(
                    arena,
                    view.id,
                    .@"x-ymir/git/action",
                ) catch |err| switch (err) {
                    error.Remote => {
                        const message = client.last_error.message();
                        app.toasts.push_error(
                            if (message.len > 0) message else "Git could not run",
                            now,
                        );
                        continue;
                    },
                    error.Timeout => {
                        app.toasts.push_error("Git has not finished yet", now);
                        continue;
                    },
                    else => return err,
                };
                if (!result.ok) {
                    app.toasts.push_error(
                        if (result.message.len > 0) result.message else "Git failed",
                        now,
                    );
                    continue;
                }
                const op: wire.XGitOp = @fromBackingInt(@intCast(view.aux_u8));
                const done: []const u8 = switch (op) {
                    .commit, .amend => "Committed",
                    .push => "Pushed",
                    .pull => "Pulled",
                    .fetch => "Fetched",
                    else => "",
                };
                if (op == .commit or op == .amend) {
                    app.git.set_commit_msg("");
                    app.git.amend = false;
                }
                if (done.len > 0) app.toasts.push(.info, done, now +| toasts_file.UNDO_MS);
            },
            .fs_exists => {
                const found = client.take_async(
                    arena,
                    view.id,
                    .@"x-ymir/fs/exists",
                ) catch |err| switch (err) {
                    error.Remote, error.Timeout => {
                        if (app.current()) |cur| if (std.mem.eql(u8, cur, tag)) {
                            app.paths.refuse_asked();
                            changed = true;
                        };
                        continue;
                    },
                    else => return err,
                };
                if (app.current()) |cur| if (std.mem.eql(u8, cur, tag)) {
                    try app.paths.receive(app.gpa, found.paths);
                    changed = true;
                };
            },
            .grammars_status => {
                const reason: grammar_card_file.Reason = @fromBackingInt(@intCast(view.aux_u8));
                const census = client.take_async(
                    arena,
                    view.id,
                    .@"x-ymir/grammars/status",
                ) catch |err| switch (err) {
                    error.Remote => {
                        if (reason == .asked) app.composer.refused(&client.last_error);
                        changed = true;
                        continue;
                    },
                    error.Timeout => continue,
                    else => return err,
                };
                if (app.current()) |cur| if (std.mem.eql(u8, cur, tag)) {
                    app.grammars.fill(census, reason, false);
                    if (reason == .open and app.grammars.mode == .offer and
                        client.serves(.@"settings/read"))
                    {
                        app.grammars.mode = .hidden;
                        const keys = [_][]const u8{GRAMMAR_OFFER_KEY};
                        _ = client.begin_async(
                            .grammar_offer_read,
                            .@"settings/read",
                            .{ .session = cur, .keys = &keys },
                            .{ .tag = cur },
                        ) catch |err| switch (err) {
                            error.Backlog => {},
                            else => |other| return other,
                        };
                    }
                    changed = true;
                };
            },
            .grammar_offer_read => {
                const read = client.take_async(
                    arena,
                    view.id,
                    .@"settings/read",
                ) catch |err| switch (err) {
                    error.Remote, error.Timeout => continue,
                    else => return err,
                };
                if (app.current()) |cur| if (std.mem.eql(u8, cur, tag)) {
                    if (offer_never(read.settings)) {
                        app.grammars.settle();
                    } else if (app.grammars.installable_count() > 0) {
                        app.grammars.mode = .offer;
                        changed = true;
                    }
                };
            },
            .turn_start => {
                if (queue_link.finish_turn_start(app, client, arena, view)) |finished| {
                    if (finished) changed = true;
                } else |err| {
                    try report_with(
                        app,
                        client,
                        .user_action,
                        active_origin(app),
                        .{ .method = .@"turn/start" },
                        err,
                    );
                    changed = true;
                }
            },
            .side_trash => {
                if (client.take_async(arena, view.id, .@"x-ymir/session/trash")) |_| {} else |err| {
                    // The host kept the copy: end its runner.
                    if (err == error.Remote) {
                        try begin_side_close(client, tag);
                        continue;
                    }
                    const action: ReportAction = .{ .method = .@"x-ymir/session/trash" };
                    try report_with(app, client, .background, .main, action, err);
                }
            },
            .side_close => {
                if (client.take_async(arena, view.id, .@"session/close")) |_| {} else |err| {
                    // A refusal: the host has no such session, so nothing runs.
                    if (err == error.Remote) continue;
                    const action: ReportAction = .{ .method = .@"session/close" };
                    try report_with(app, client, .background, .main, action, err);
                }
            },
        }
    }
    return changed;
}

/// Read MESSAGES_PER_PASS_MIN ready messages, then more until READ_BUDGET_MS has passed,
/// without waiting for another event.
pub fn read_connected(app: *App, client: *Client, arena: Allocator, project: Project) Error!bool {
    // The lines after a subscribe reply wait for its decode: they apply to its timeline.
    if (app.snapshot_job != null) return finish_snapshot(app, client, arena, .poll);
    var changed = false;
    const start = std.Io.Timestamp.now(client.io, .awake);
    for (0..MESSAGES_PER_PASS_MAX) |index| {
        if (!pass_reads(index, start.untilNow(client.io, .awake).toMilliseconds())) break;
        // A reply taken here, before the message read, leaves the lines after it queued.
        if (try drain_async(app, client, arena, project)) changed = true;
        if (app.snapshot_job != null) return changed;
        const polled = try client.poll_message(arena);
        if (finish_diff(app, client, arena)) |finished| {
            changed = changed or finished;
        } else |err| {
            try report_with(app, client, .background, active_origin(app), .load_diff, err);
            changed = true;
        }
        if (try drain_async(app, client, arena, project)) changed = true;
        if (app.snapshot_job != null) {
            // A message read after the reply applies to its timeline: this frame waits.
            if (polled == null) return changed;
            if (try finish_snapshot(app, client, arena, .wait)) changed = true;
        }
        const message = polled orelse {
            // A sidebar open waits for its subscribe reply: no read of the session it leaves.
            if (app.opening != null) return changed;
            if (app.open_details != null)
                return changed or client.catalog_id == null or client.catalog_wait_ms() == 0;
            if (try finish_project_catalog(app, client, arena)) return true;
            if (!app.status.model_catalog_due or app.turn_running()) return changed;
            const id = try arena.dupe(u8, app.current() orelse return changed);
            app.status.model_catalog_due = false;
            try begin_session_read_async(app, client, id);
            if (client.serves(.@"model/list")) {
                client.begin_catalog(id) catch |err| try report_with(
                    app,
                    client,
                    .background,
                    .main,
                    .{ .method = .@"model/list" },
                    err,
                );
            }
            return true;
        };
        switch (try apply(app, arena, message)) {
            .ignored => {},
            .applied => {
                changed = true;
                if (message == .event) {
                    if (message.event.type == .@"turn.completed") {
                        const id = message.event.session;
                        try refresh_untitled_session(app, client, id);
                        try refresh_stats(app, client, id);
                    }
                }
            },
            // The host lost events for this client: a new snapshot of the open session.
            .resync => if (app.current()) |current| {
                const id = try arena.dupe(u8, current);
                open_or_wait(app, client, arena, id) catch |err|
                    try report_with(app, client, .background, .main, .open_session, err);
                changed = true;
            },
        }
    }
    return true;
}

/// Whether a read pass reads its message `index` after `elapsed_ms`.
fn pass_reads(index: usize, elapsed_ms: i64) bool {
    if (index < MESSAGES_PER_PASS_MIN) return true;
    return elapsed_ms < READ_BUDGET_MS;
}

test "link: a read pass reads 256 messages, then more until its time budget" {
    try std.testing.expect(pass_reads(0, 50));
    try std.testing.expect(pass_reads(MESSAGES_PER_PASS_MIN - 1, 50));
    try std.testing.expect(pass_reads(MESSAGES_PER_PASS_MIN, 0));
    try std.testing.expect(pass_reads(MESSAGES_PER_PASS_MIN + 1000, READ_BUDGET_MS - 1));
    try std.testing.expect(!pass_reads(MESSAGES_PER_PASS_MIN, READ_BUDGET_MS));
}

// The host sends the token totals on request only: stats.updated has no token counts
// (src/gui/main.odin:1216 asks again after each settled run).
fn refresh_stats(app: *App, client: *Client, id: []const u8) Error!void {
    if (!client.serves(.@"session/stats")) return;
    const cur = app.current() orelse return;
    if (!std.mem.eql(u8, cur, id)) return;
    if (client.has_async_tag(.session_stats, id)) return;
    _ = client.begin_async(
        .session_stats,
        .@"session/stats",
        .{ .session = id },
        .{ .tag = id },
    ) catch |err| switch (err) {
        error.Backlog => {},
        else => return report_with(
            app,
            client,
            .background,
            .main,
            .{ .method = .@"session/stats" },
            err,
        ),
    };
}

// The project index can derive a title from the first prompt even if the runner has none.
fn refresh_untitled_session(
    app: *App,
    client: *Client,
    id: []const u8,
) Error!void {
    if (!client.serves(.@"session/read")) return;
    const index = app.find_session(id) orelse return;
    if (!app.is_current(index) or app.session_title(index).len != 0) return;
    if (client.has_async_tag(.untitled_session_read, id)) return;
    _ = client.begin_async(
        .untitled_session_read,
        .@"session/read",
        .{ .session = id },
        .{ .tag = id },
    ) catch |err| switch (err) {
        error.Backlog => {},
        else => return report_with(
            app,
            client,
            .background,
            .main,
            .{ .method = .@"session/read" },
            err,
        ),
    };
}

/// Freeze uncertain deliveries; an offline frame cannot send or acknowledge them.
pub fn mark_disconnected(app: *App, client: *Client) void {
    client.close_link();
    app.palette_load.cancel();
    app.start_worktree.cancel_inflight_loads();
    freeze_deliveries(app);
}

const FilteredRows = struct {
    rows: []const wire.SubagentInfo,
    allocated: bool = false,
};

/// Resolves the authoritative root session ID for a subagent event from `parent_id` (`sup:<id>`),
/// falling back to the background owner of a nested parent run and finally `fallback_owner`.
fn subagent_owner_of(
    app: *const App,
    parent_id: []const u8,
    fallback_owner: []const u8,
) []const u8 {
    if (std.mem.cutPrefix(u8, parent_id, "sup:")) |root| {
        if (root.len > 0) return root;
    }
    if (parent_id.len > 0 and app.subagents.find(parent_id) == null) {
        if (app.side.background.owner_of_run(parent_id)) |bg_owner| return bg_owner;
    }
    return fallback_owner;
}

/// True unless `row` (or an ancestor in `rows`) explicitly declares a different `sup:<other>` root.
fn row_belongs_to_owner(
    owner: []const u8,
    row: wire.SubagentInfo,
    rows: []const wire.SubagentInfo,
) bool {
    if (owner.len == 0) return true;
    var parent = row.parent_id;
    for (0..16) |_| {
        if (parent.len == 0) return true;
        if (std.mem.cutPrefix(u8, parent, "sup:")) |root| {
            return root.len == 0 or std.mem.eql(u8, root, owner);
        }
        parent = for (rows) |candidate| {
            if (std.mem.eql(u8, candidate.session, parent)) break candidate.parent_id;
        } else return true;
    }
    return true;
}

/// Filters out rows explicitly rooted under another session (`sup:<other>`). Zero allocations on
/// the normal path where all rows belong to `owner`.
fn filter_owner_rows(
    gpa: Allocator,
    owner: []const u8,
    rows: []const wire.SubagentInfo,
) FilteredRows {
    var keep_count: usize = 0;
    for (rows) |row| {
        if (row_belongs_to_owner(owner, row, rows)) keep_count += 1;
    }
    if (keep_count == rows.len) return .{ .rows = rows };
    if (keep_count == 0) return .{ .rows = &.{} };
    const out = gpa.alloc(wire.SubagentInfo, keep_count) catch return .{ .rows = &.{} };
    var at: usize = 0;
    for (rows) |row| {
        if (!row_belongs_to_owner(owner, row, rows)) continue;
        out[at] = row;
        at += 1;
    }
    return .{ .rows = out, .allocated = true };
}

fn apply_subagents_list(
    app: *App,
    owner: []const u8,
    raw_rows: []const wire.SubagentInfo,
    is_current_owner: bool,
    stale: bool,
) void {
    const owned = filter_owner_rows(app.gpa, owner, raw_rows);
    defer if (owned.allocated) app.gpa.free(owned.rows);
    const rows = owned.rows;
    if (!stale) {
        if (is_current_owner) {
            if (app.load_subagents(rows)) {
                app.composer.set_notice(.info, "Subagent list is partial", .{});
            }
            open_pending_subagent(app, true);
        } else if (owner.len > 0) {
            replace_roster(app, owner, rows);
        }
        return;
    }
    var partial = false;
    if (is_current_owner) {
        for (rows) |row| {
            app.merge_stale_subagent(row) catch {
                partial = true;
            };
        }
        open_pending_subagent(app, true);
    } else if (owner.len > 0) {
        for (rows) |row| {
            app.merge_stale_background_subagent(owner, row) catch {
                partial = true;
            };
        }
    }
    if (partial) app.composer.set_notice(.info, "Subagent list is partial", .{});
}

/// Preserve the app projection while the transport is offline or stopping.
pub fn freeze_deliveries(app: *App) void {
    queue_link.freeze_turn_starts(app);
    if (host_silent_shown(app)) app.composer.clear_notice();
    app.open_details = null;
    app.open_palette_due = false;
    app.subagents_refresh_due = false;
    app.side.pending = null;
    app.warm_sessions.cancel_hold();
    app.diff.request = null;
    app.status.usage.connected(false);
    app.card.answered = false;
    // A runner can exit during the gap. Durable replay alone cannot account for a pending
    // steer. The active projection lives on App; parked projections live in their slots.
    for (app.queues.slots.items) |*slot| {
        const active = if (app.current()) |id| std.mem.eql(u8, slot.session(), id) else false;
        const pending = if (active) app.pending.count else slot.pending.count;
        const q = &slot.queue;
        const busy = q.awaiting_steer or q.count != 0 or q.hold.kind != .none;
        if (slot.watching or pending != 0 or busy) {
            q.needs_snapshot = true;
            q.due = false;
            if (active) slot.last_seq = app.timeline.last_seq;
        }
    }
}

fn relink(app: *App, client: *Client, arena: Allocator, project: Project) RelinkError!void {
    errdefer client.close_link();
    _ = try client.reconnect(arena);
    try start_sessions(app, client, arena, project);
    try restore_link(app, client, arena, project);
}

/// Reconcile uncertain deliveries, rather than resending user actions after the gap.
pub fn restore_link(app: *App, client: *Client, arena: Allocator, project: Project) Error!void {
    // A host that started again has not had the Settings > Subagents limits yet.
    app.limits_sync.started = false;
    app.status.usage.connected(client.serves(ymir_client.provider_usage.METHOD));
    if (app.current()) |current| {
        if (app.local_queue()) |q| if (q.needs_snapshot) {
            const id = try arena.dupe(u8, current);
            try open_or_wait(app, client, arena, id);
        };
    } else try load_project_draft(app, client, arena, project);
}

/// The data of an event for the status row; null: it does not decode, and the row keeps what
/// it had.
fn decode(comptime T: type, scratch: Allocator, data: wire.Value) ?T {
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    return std.json.parseFromValueLeaky(T, scratch, data, options) catch null;
}
