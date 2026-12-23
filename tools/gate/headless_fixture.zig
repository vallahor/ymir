//! The fixtures of the GUI's headless scripts: the host's state a script starts from.
//!
//! `build` makes the fixture of one script in the empty folder BASE:
//! - BASE/launch: the folder the app starts in (its project), with the files and the git
//!   repositories the fixture names;
//! - BASE/fixture.jsonl: the host's sessions as the wire lines a host sends (`ymir --headless
//!   SCRIPT --fixture FILE`): each session's history as its durable events, its title as a
//!   `session.updated`. The sessions come in the order of their creation, so that the newest
//!   is listed first;
//! - BASE/github (when present): the saved API replies for that case.
//! It returns the app's other arguments (`--session ID` opens a session of the launch folder at
//! the start). One builder serves each shared fixture; USES names the scripts of each builder.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const json = std.json;
const common = @import("common.zig");
const safe_root = @import("safe_root");

const LOCAL = "{\"id\":\"local\",\"name\":\"\",\"via\":\"local\"}";
const GIT_IDENTITY = [_][]const u8{
    "-c", "user.email=headless@ymir.invalid", "-c", "user.name=ymir headless",
};
const GIT_SECONDS = 60;
const SESSIONS_MAX = 64;
const JSON_DEPTH_MAX = 32;
const SUBSCRIPTION_ROWS_MAX = 32;

pub const Error = error{ Failed, OutOfMemory };

const Builder = enum {
    md_mermaid,
    sidebar_dots,
    subagent_menu,
    sidebar_menus,
    btw,
    btw_mode,
    view_keep,
    memory_release,
    panel_keep,
    perf_resize,
    rail_long,
    sidebar_fold_height,
    mention_nav,
    mention_symbols,
    mention_paths,
    mention_chips,
    large_paste,
    fixture_sessions,
    claude_subscription,
    themes_custom,
    theme_accent,
    themes_diff,
    themes_matrix,
    files_tree,
    ymir_subagents,
    subagent_link,
    subagent_states,
    subagent_limits,
    subagent_role_icons,
    subagents_cleanup_resolve,
    btw_tabs,
    subagent_reference_chips,
    subagent_waiting_status,
    subagent_review_nest,
    subagent_spawn_hierarchy,
    tabs_order,
    tabs_scroll,
    ymir_subagent_model,
    subagent_diff_source,
    subagent_shared_diff_source,
    subagent_stats,
    subagent_plan_suite,
    subagent_workflow_activity,
    workflow_opening_block,
    settings_quota_migrate,
    first_run,
};
const Uses = struct { builder: Builder, scripts: []const []const u8 };

/// The scripts of each builder.
const USES = [_]Uses{
    .{ .builder = .md_mermaid, .scripts = &.{"md_mermaid"} },
    .{ .builder = .sidebar_dots, .scripts = &.{
        "a11y_status",       "host_stale",           "qa2_bg_events",
        "qa_agent_exit",     "vis2_subagent_result", "vis3_new",
        "vis3_sidebar",      "reopen_sessions",      "settings_leave",
        "subagents_cleanup",
    } },
    .{ .builder = .subagent_menu, .scripts = &.{
        "menu_covers", "dismiss_subagents", "sidebar_reason_arrow",
    } },
    .{ .builder = .sidebar_menus, .scripts = &.{
        "sidebar_menus",            "a11y_keys_tips",          "a11y_keys_palette",
        "sidebar_hide",             "wave2_menus",             "wave3_end_shortcuts",
        "tooltip",                  "a11y_keys_menus",         "audit_menu_inset",
        "uxa_shell_menus",          "uxa_shell_palette",       "uxa_shell_end_title",
        "uxa_shell_switcher_focus", "uxa_shell_switcher_jump", "uxa_shell_switcher_columns",
        "uxa_shell_switcher_clip",  "uxa_lint_sidebar",        "uxa_lint_sidebar_menu",
        "uxa_lint_palette",         "uxa_lint_switcher",       "uxa_goal_find_session",
        "uxa_goal_rename_escape",
    } },
    .{ .builder = .btw, .scripts = &.{
        "btw", "oracle", "tabs_follow", "queue_images_btw", "queue_images_sessions",
    } },
    .{ .builder = .btw_mode, .scripts = &.{"btw_mode"} },
    .{ .builder = .view_keep, .scripts = &.{"draft_image_deleted"} },
    .{ .builder = .memory_release, .scripts = &.{"memory_release"} },
    .{ .builder = .panel_keep, .scripts = &.{"panel_keep_subagent"} },
    .{ .builder = .perf_resize, .scripts = &.{"perf_resize"} },
    .{ .builder = .rail_long, .scripts = &.{"rail_long"} },
    .{ .builder = .sidebar_fold_height, .scripts = &.{"sidebar_fold_height"} },
    .{ .builder = .mention_nav, .scripts = &.{"mention_nav"} },
    .{ .builder = .mention_symbols, .scripts = &.{"mention_symbols"} },
    .{ .builder = .mention_paths, .scripts = &.{"mention_paths"} },
    .{ .builder = .mention_chips, .scripts = &.{"mention_chips"} },
    .{ .builder = .large_paste, .scripts = &.{
        "paste_replace", "text_edit_basics", "context_tokens",
    } },
    .{ .builder = .fixture_sessions, .scripts = &.{"fixture_sessions"} },
    .{ .builder = .claude_subscription, .scripts = &.{
        "claude_subscription_models", "claude_subscription_kept",
    } },
    .{ .builder = .themes_custom, .scripts = &.{"themes_custom"} },
    .{ .builder = .theme_accent, .scripts = &.{"wave1_text_btns"} },
    .{ .builder = .themes_diff, .scripts = &.{ "themes_diff", "diff_failed" } },
    .{ .builder = .themes_matrix, .scripts = &.{"themes_matrix"} },
    .{ .builder = .files_tree, .scripts = &.{
        "files_chip",             "files_inset",             "files_tree",
        "files_view",             "uxa_work_files",          "uxa_work_files_arrow",
        "uxa_work_files_esc",     "uxa_work_files_long",     "uxa_work_files_image",
        "uxa_work_files_md_find", "uxa_work_tab_label",      "wave1_files_btns",
        "uxa_lint_files",         "uxa_lint_files_markdown",
    } },
    .{ .builder = .ymir_subagents, .scripts = &.{"ymir_subagents"} },
    .{ .builder = .subagent_link, .scripts = &.{
        "subagent_link", "automatic_notices", "subagent_newer_schema",
    } },
    .{ .builder = .subagent_states, .scripts = &.{"subagent_states"} },
    .{ .builder = .subagent_limits, .scripts = &.{"subagent_limits"} },
    .{ .builder = .subagent_role_icons, .scripts = &.{"subagent_role_icons"} },
    .{ .builder = .subagents_cleanup_resolve, .scripts = &.{
        "subagents_cleanup_resolve", "modal_covers", "wave2_wcu",
    } },
    .{ .builder = .btw_tabs, .scripts = &.{ "btw_tabs", "tab_stops", "wave2_quit" } },
    .{ .builder = .subagent_reference_chips, .scripts = &.{
        "subagent_reference_chips", "complete_reference_chip",
    } },
    .{ .builder = .subagent_waiting_status, .scripts = &.{
        "subagent_role_metadata",  "themes_subagents", "sidebar_layout_followup",
        "subagent_chrome_cleanup",
    } },
    .{ .builder = .subagent_review_nest, .scripts = &.{"subagent_review_nest"} },
    .{ .builder = .subagent_spawn_hierarchy, .scripts = &.{"subagent_spawn_hierarchy"} },
    .{ .builder = .tabs_order, .scripts = &.{"tabs_order"} },
    .{ .builder = .tabs_scroll, .scripts = &.{
        "tabs_scroll", "tabs_scroll_reverse", "uxa_shell_tabs", "uxa_shell_crumb_id",
    } },
    .{ .builder = .ymir_subagent_model, .scripts = &.{"ymir_subagent_model"} },
    .{ .builder = .subagent_diff_source, .scripts = &.{
        "subagent_diff_source", "subagent_diff_header",
    } },
    .{ .builder = .subagent_shared_diff_source, .scripts = &.{"subagent_shared_diff_source"} },
    .{ .builder = .subagent_stats, .scripts = &.{
        "subagent_stats", "subagent_repo_counts", "human_agent_cards",
    } },
    .{ .builder = .subagent_plan_suite, .scripts = &.{
        "subagent_plan_task_page", "subagent_own_plan_button", "subagent_detail",
        "subagent_missing_cards",  "uxa_work_plan",            "uxa_work_plan_twice",
        "uxa_lint_plan",           "uxa_goal_plan_end",
    } },
    .{ .builder = .subagent_workflow_activity, .scripts = &.{"subagent_workflow_activity"} },
    .{ .builder = .workflow_opening_block, .scripts = &.{"workflow_opening_block"} },
    .{ .builder = .settings_quota_migrate, .scripts = &.{"settings_quota_migrate"} },
    .{ .builder = .first_run, .scripts = &.{"first_run"} },
};
/// The builder of a script, or null when it has no fixture.
pub fn builder_of(script: []const u8) ?Builder {
    for (USES) |use| {
        for (use.scripts) |name| {
            if (std.mem.eql(u8, name, script)) return use.builder;
        }
    }
    return null;
}

/// The names of the scripts that have a fixture, sorted.
pub fn names(arena: Allocator) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (USES) |use| try out.appendSlice(arena, use.scripts);
    std.mem.sort([]const u8, out.items, {}, common.less);
    return out.items;
}

/// The `created` times of the subagent sessions in the fixtures.
const AT_NOV_02 = "2026-11-02T10:00:00.000Z";
const AT_NOV_04 = "2026-11-04T10:00:00.000Z";

/// One session of the host: its wire lines and its counters.
const Session = struct {
    id: []const u8,
    created: i64,
    order: u32,
    lines: std.ArrayList([]const u8) = .empty,
    seq: u32 = 0,
    items: u32 = 0,
    turns: u32 = 0,
    rev: u32 = 0,
    turn: ?[]const u8 = null,

    fn less(_: void, a: Session, b: Session) bool {
        if (a.created != b.created) return a.created < b.created;
        return a.order < b.order;
    }
};

const File = struct { name: []const u8, text: []const u8 };

/// Wire `Usage` (`server/src/wire/protocol.zig`).
const HostUsage = struct {
    input: i64 = 0,
    output: i64 = 0,
    cache_read: i64 = 0,
    cache_write: i64 = 0,
    cost: f64 = 0,
};

/// Wire `SubagentPlanSummary` (`server/src/wire/protocol.zig:517`).
const HostSubagentPlanSummary = struct {
    id: i64,
    title: []const u8 = "",
    state: []const u8 = "",
    step_title: []const u8 = "",
    step_state: []const u8 = "",
    steps_total: i64 = 0,
    steps_done: i64 = 0,
};

/// Wire `SubagentInfo` (`server/src/wire/protocol.zig:531`).
const HostSubagent = struct {
    session: []const u8,
    state: []const u8,
    plan: ?i64 = null,
    step: ?i64 = null,
    model: []const u8 = "",
    usage: ?HostUsage = null,
    name: []const u8 = "",
    task: []const u8 = "",
    agent: []const u8 = "",
    role: []const u8 = "",
    phase: []const u8 = "",
    reason: []const u8 = "",
    activity: []const u8 = "",
    needs_you: bool = false,
    paused: bool = false,
    held_by: []const u8 = "",
    held_reason: []const u8 = "",
    diff_add: i64 = 0,
    diff_del: i64 = 0,
    diff_files: i64 = 0,
    diff_ready: bool = false,
    parent_id: []const u8 = "",
    of: []const u8 = "",
    depth: i64 = 0,
    started_ms: i64 = 0,
    ended_ms: i64 = 0,
    worktree: []const u8 = "",
    base: []const u8 = "",
    result: []const u8 = "",
    @"error": []const u8 = "",
    plan_summary: ?HostSubagentPlanSummary = null,
    running_tool: ?HostSubagentRunningTool = null,
    workflow: ?HostSubagentWorkflow = null,
    context_tokens: i64 = 0,
};
const HostSubagentRunningTool = struct {
    call: []const u8,
    since_ms: i64,
};

const HostSubagentWorkflow = struct {
    name: []const u8 = "",
    step: u32 = 0,
    verb: []const u8 = "",
    state: []const u8 = "",
    reason: []const u8 = "",
};

const HostSessionSubagents = struct {
    session: []const u8,
    subagents: std.ArrayList(HostSubagent) = .empty,
};

const HostPlanStep = struct {
    step: i64,
    title: []const u8,
    state: []const u8 = "todo",
    subagent: ?[]const u8 = null,
};

const HostPlan = struct {
    id: i64,
    title: []const u8,
    state: []const u8 = "open",
    steps: []const HostPlanStep = &.{},
};

const HostSubagentSession = struct {
    session: []const u8,
    title: []const u8 = "",
    display_title: []const u8 = "",
    display_description: []const u8 = "",
    lines: []const []const u8 = &.{},
    missing: bool = false,
};

const HostSubagentDiff = struct {
    subagent: []const u8,
    diff: []const u8 = "",
    worktree: ?[]const u8 = null,
    base: ?[]const u8 = null,
    shared: bool = false,
    removed: bool = false,
};

const HostCleanupItem = struct {
    run_id: []const u8,
    path: []const u8,
    branch: []const u8 = "",
};

/// One build: its folder, its sessions and the app's arguments. The caller sets the fields
/// before `home`; `build` sets the rest. On error.Failed, `message` says why.
pub const Fixture = struct {
    arena: Allocator,
    gpa: Allocator,
    io: Io,
    base: []const u8,
    /// The repository root and the folder of the headless scripts.
    repo: []const u8,
    folder: []const u8,
    /// The HOME of the app run: the case's private HOME, beside BASE.
    app_home: []const u8,
    home: []const u8 = "",
    tmp: []const u8 = "",
    sessions: std.ArrayList(Session) = .empty,
    subagents_list: std.ArrayList(HostSessionSubagents) = .empty,
    plans: std.ArrayList(HostPlan) = .empty,
    subagent_sessions: std.ArrayList(HostSubagentSession) = .empty,
    subagent_diffs: std.ArrayList(HostSubagentDiff) = .empty,
    cleanup_plan: std.ArrayList(HostCleanupItem) = .empty,
    first_run: bool = false,
    args: std.ArrayList([]const u8) = .empty,
    message: []const u8 = "",
    fn die(fx: *Fixture, comptime format: []const u8, args: anytype) Error {
        fx.message = try fx.arena.print("headless_fixture: " ++ format, args);
        return error.Failed;
    }
    fn join(fx: *Fixture, parts: []const []const u8) Error![]const u8 {
        return common.join(fx.arena, parts);
    }

    fn safe_check(
        fx: *Fixture,
        root: []const u8,
        project: ?[]const u8,
        paths: []const []const u8,
    ) Error!void {
        var failure: safe_root.Failure = .{ .path = root };
        safe_root.check(fx.gpa, fx.io, .{
            .root = root,
            .project = project,
            .paths = paths,
        }, &failure) catch |err| return fx.die("safe-root: {s}{s}: {s}", .{
            failure.path, failure.suffix, safe_root.describe(err),
        });
    }

    fn mkdir_full(fx: *Fixture, full: []const u8) Error!void {
        Io.Dir.cwd().createDirPath(fx.io, full) catch |err|
            return fx.die("{s}: {t}", .{ full, err });
    }

    fn mkdir(fx: *Fixture, relative: []const u8) Error!void {
        try fx.mkdir_full(try fx.join(&.{ fx.base, relative }));
    }

    fn write_full(fx: *Fixture, full: []const u8, text: []const u8) Error!void {
        Io.Dir.cwd().writeFile(fx.io, .{ .sub_path = full, .data = text }) catch |err|
            return fx.die("{s}: {t}", .{ full, err });
    }

    fn write(fx: *Fixture, relative: []const u8, text: []const u8) Error!void {
        try fx.mkdir(common.dir_name(relative));
        try fx.write_full(try fx.join(&.{ fx.base, relative }), text);
    }

    fn read_full(fx: *Fixture, full: []const u8) Error![]const u8 {
        return switch (try common.read_file(fx.arena, fx.io, .cwd(), full)) {
            .ok => |data| data,
            .failed => |why| fx.die("{s}", .{why}),
        };
    }

    fn source_of(fx: *Fixture, relative: []const u8) Error![]const u8 {
        const full = try fx.join(&.{ fx.repo, relative });
        return try common.read_or_null(fx.arena, fx.io, .cwd(), full) orelse
            fx.die("cannot read {s}", .{relative});
    }

    /// git ARGS in the folder dir of the fixture, with a fixed identity; its stdout.
    fn git(fx: *Fixture, dir: []const u8, args: []const []const u8) Error![]const u8 {
        const project = try fx.join(&.{ fx.base, dir });
        const init = std.mem.eql(u8, args[0], "init");
        try fx.safe_check(fx.base, if (init) null else project, &.{ project, fx.home, fx.tmp });
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(fx.arena, &.{
            "/usr/bin/env",
            "-i",
            "PATH=/usr/bin:/bin",
            "GIT_CONFIG_NOSYSTEM=1",
            try fx.arena.print("HOME={s}", .{fx.home}),
            try fx.arena.print("TMPDIR={s}", .{fx.tmp}),
            "/usr/bin/git",
        });
        try argv.appendSlice(fx.arena, &GIT_IDENTITY);
        try argv.appendSlice(fx.arena, args);
        const r = try common.run(fx.arena, fx.io, argv.items, .{
            .cwd = project,
            .timeout_seconds = GIT_SECONDS,
        });
        if (!r.ok()) {
            const joined = try std.mem.join(fx.arena, " ", args);
            return fx.die("git {s}: {s} {s}", .{ joined, r.failure orelse "nil", r.stderr });
        }
        return r.stdout;
    }

    /// A git repository in dir on branch main, with one commit of the files.
    fn repo_of(fx: *Fixture, dir: []const u8, files: []const File) Error!void {
        try fx.safe_check(fx.base, null, &.{try fx.join(&.{ fx.base, dir })});
        try fx.mkdir(dir);
        _ = try fx.git(dir, &.{ "init", "-q", "--template=", "-b", "main" });
        const sorted = try fx.arena.dupe(File, files);
        std.mem.sort(File, sorted, {}, file_less);
        for (sorted) |file| try fx.write(try fx.join(&.{ dir, file.name }), file.text);
        _ = try fx.git(dir, &.{ "add", "." });
        _ = try fx.git(dir, &.{ "commit", "-qm", "first commit" });
    }

    fn set_args(fx: *Fixture, args: []const []const u8) Error!void {
        fx.args.clearRetainingCapacity();
        try fx.args.appendSlice(fx.arena, args);
    }

    // ---- sessions ----

    /// A durable event of session s, its seq the next one and its time one ms after the last.
    fn event(
        fx: *Fixture,
        s: *Session,
        kind: []const u8,
        turn: ?[]const u8,
        item_id: ?[]const u8,
        author: bool,
        data: []const u8,
    ) Error!void {
        s.seq += 1;
        var out: std.ArrayList(u8) = .empty;
        const a = fx.arena;
        try out.appendSlice(a, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"at\":");
        try write_string(a, &out, try iso_of(a, s.created + s.seq));
        if (author) try out.appendSlice(a, ",\"author\":" ++ LOCAL);
        try out.appendSlice(a, ",\"data\":");
        try out.appendSlice(a, data);
        if (item_id) |id| {
            try out.appendSlice(a, ",\"item\":");
            try write_string(a, &out, id);
        }
        try out.print(a, ",\"seq\":{d},\"session\":", .{s.seq});
        try write_string(a, &out, s.id);
        if (turn) |t| {
            try out.appendSlice(a, ",\"turn\":");
            try write_string(a, &out, t);
        }
        try out.appendSlice(a, ",\"type\":");
        try write_string(a, &out, kind);
        try out.appendSlice(a, "}}");
        try s.lines.append(a, out.items);
    }

    fn turn_end(fx: *Fixture, s: *Session) Error!void {
        const turn = s.turn orelse return;
        try fx.event(s, "turn.completed", turn, null, false, "{\"status\":\"completed\"," ++
            "\"usage\":{\"cache_read\":0,\"cache_write\":0,\"cost\":0,\"input\":0,\"output\":0}}");
        s.turn = null;
    }

    /// An item of KIND with its data; a user_message starts a turn (the open one completes
    /// first).
    fn item(
        fx: *Fixture,
        s: *Session,
        kind: []const u8,
        status: []const u8,
        data: []const u8,
    ) Error!void {
        const a = fx.arena;
        s.items += 1;
        const id = try a.print("it_{d}", .{s.items});
        var author = false;
        if (std.mem.eql(u8, kind, "user_message")) {
            try fx.turn_end(s);
            s.turns += 1;
            const turn = try a.print("t_{d}", .{s.turns});
            s.turn = turn;
            var started: std.ArrayList(u8) = .empty;
            try started.appendSlice(a, "{\"author\":" ++ LOCAL ++ ",\"id\":");
            try write_string(a, &started, turn);
            try started.appendSlice(a, ",\"input_item\":");
            try write_string(a, &started, id);
            try started.appendSlice(a, ",\"started_at\":");
            try write_string(a, &started, try iso_of(a, s.created + s.seq + 1));
            try started.print(a, ",\"started_seq\":{d},\"status\":\"running\"}}", .{s.seq + 1});
            try fx.event(s, "turn.started", turn, null, true, started.items);
            author = true;
        }
        var whole: std.ArrayList(u8) = .empty;
        try whole.appendSlice(a, "{\"at\":");
        try write_string(a, &whole, try iso_of(a, s.created + s.seq + 1));
        if (author) try whole.appendSlice(a, ",\"author\":" ++ LOCAL);
        try whole.appendSlice(a, ",\"data\":");
        try whole.appendSlice(a, data);
        try whole.appendSlice(a, ",\"id\":");
        try write_string(a, &whole, id);
        try whole.appendSlice(a, ",\"kind\":");
        try write_string(a, &whole, kind);
        try whole.appendSlice(a, ",\"status\":");
        try write_string(a, &whole, status);
        if (s.turn) |turn| {
            try whole.appendSlice(a, ",\"turn\":");
            try write_string(a, &whole, turn);
        }
        try whole.append(a, '}');
        try fx.event(s, "item.completed", s.turn, id, author, whole.items);
    }

    fn decode(fx: *Fixture, text: []const u8) Error!json.Value {
        return json.parseFromSliceLeaky(json.Value, fx.arena, text, .{}) catch
            fx.die("not JSON: {s}", .{text});
    }

    fn encoded(fx: *Fixture, value: json.Value) Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        if (!try encode_sorted(fx.arena, &out, value, 0)) {
            return fx.die("JSON nested deeper than {d}", .{JSON_DEPTH_MAX});
        }
        return out.items;
    }

    /// One session of the host. CREATED is an ISO time or unix ms; each event is one ms later.
    /// The words, in order:
    ///   user TEXT          a user_message that starts a turn
    ///   agent TEXT         an agent_message in the open turn
    ///   item KIND DATA     an item of KIND with DATA (its data object, JSON)
    ///   failed KIND DATA   the same, status failed
    ///   title TEXT         a session.updated with the title
    ///   setting KEY JSON   a settings.updated of the session
    /// A session with no title takes its first prompt as its title.
    fn session(
        fx: *Fixture,
        id: []const u8,
        created: []const u8,
        words: []const []const u8,
    ) Error!void {
        if (fx.sessions.items.len >= SESSIONS_MAX) {
            return fx.die("more than {d} sessions", .{SESSIONS_MAX});
        }
        const s = try fx.build_session(id, created, words, @intCast(fx.sessions.items.len));
        try fx.sessions.append(fx.arena, s);
    }

    fn build_session(
        fx: *Fixture,
        id: []const u8,
        created: []const u8,
        words: []const []const u8,
        order: u32,
    ) Error!Session {
        const a = fx.arena;
        var s: Session = .{
            .id = id,
            .created = try fx.ms_of(created),
            .order = order,
        };
        var first: ?[]const u8 = null;
        var titled = false;
        var i: usize = 0;
        while (i < words.len) {
            const op = words[i];
            if (i + 1 >= words.len) return fx.die("{s}: {s} lacks its arguments", .{ id, op });
            const arg = words[i + 1];
            const data: ?[]const u8 = if (i + 2 < words.len) words[i + 2] else null;
            if (std.mem.eql(u8, op, "user")) {
                if (first == null) first = arg;
                var text: std.ArrayList(u8) = .empty;
                try text.appendSlice(a, "{\"client\":\"fixture\",\"mode\":\"queue\",\"text\":");
                try write_string(a, &text, arg);
                try text.append(a, '}');
                try fx.item(&s, "user_message", "completed", text.items);
                i += 2;
            } else if (std.mem.eql(u8, op, "agent")) {
                var text: std.ArrayList(u8) = .empty;
                try text.appendSlice(a, "{\"text\":");
                try write_string(a, &text, arg);
                try text.append(a, '}');
                try fx.item(&s, "agent_message", "completed", text.items);
                i += 2;
            } else if (std.mem.eql(u8, op, "item") or std.mem.eql(u8, op, "failed")) {
                const raw = data orelse return fx.die("{s}: {s} lacks its data", .{ id, op });
                const value = try fx.decode(raw);
                if (std.mem.eql(u8, arg, "user_message") and first == null) {
                    first = text_of(value);
                }
                const status = if (std.mem.eql(u8, op, "item")) "completed" else "failed";
                try fx.item(&s, arg, status, try fx.encoded(value));
                i += 3;
            } else if (std.mem.eql(u8, op, "title")) {
                titled = true;
                try fx.event(&s, "session.updated", null, null, false, try title_data(a, arg));
                i += 2;
            } else if (std.mem.eql(u8, op, "setting")) {
                const raw = data orelse return fx.die("{s}: setting lacks its value", .{id});
                const value = try fx.encoded(try fx.decode(raw));
                s.rev += 1;
                var text: std.ArrayList(u8) = .empty;
                try text.appendSlice(a, "{\"key\":");
                try write_string(a, &text, arg);
                try text.print(a, ",\"rev\":{d},\"scope\":\"session\",\"value\":{s}}}", .{
                    s.rev, value,
                });
                try fx.event(&s, "settings.updated", null, null, false, text.items);
                i += 3;
            } else {
                return fx.die("{s}: unknown word {s}", .{ id, op });
            }
        }
        try fx.turn_end(&s);
        if (!titled) {
            if (first) |title| {
                try fx.event(&s, "session.updated", null, null, false, try title_data(a, title));
            }
        }
        return s;
    }

    fn add_subagent(fx: *Fixture, root_session: []const u8, subagent: HostSubagent) Error!void {
        for (fx.subagents_list.items) |*entry| {
            if (std.mem.eql(u8, entry.session, root_session)) {
                try entry.subagents.append(fx.arena, subagent);
                return;
            }
        }
        var entry: HostSessionSubagents = .{ .session = root_session };
        try entry.subagents.append(fx.arena, subagent);
        try fx.subagents_list.append(fx.arena, entry);
    }

    const HostRecordedPatch = struct {
        tool: []const u8,
        path: []const u8,
        patch: []const u8,
    };

    fn add_subagent_session(
        fx: *Fixture,
        id: []const u8,
        title: []const u8,
        display_title: []const u8,
        display_description: []const u8,
        created: []const u8,
        words: []const []const u8,
    ) Error!void {
        try fx.add_subagent_session_with_patches(
            id,
            title,
            display_title,
            display_description,
            created,
            words,
            &.{},
        );
    }

    fn add_subagent_session_with_patches(
        fx: *Fixture,
        id: []const u8,
        title: []const u8,
        display_title: []const u8,
        display_description: []const u8,
        created: []const u8,
        words: []const []const u8,
        patches: []const HostRecordedPatch,
    ) Error!void {
        var s = try fx.build_session(id, created, words, 0);
        for (patches) |p| {
            var data: std.ArrayList(u8) = .empty;
            try data.appendSlice(fx.arena, "{\"tool\":");
            try write_string(fx.arena, &data, p.tool);
            try data.appendSlice(fx.arena, ",\"args\":{\"path\":");
            try write_string(fx.arena, &data, p.path);
            try data.appendSlice(fx.arena, "},\"result\":{\"patch\":");
            try write_string(fx.arena, &data, p.patch);
            try data.appendSlice(fx.arena, "}}");
            try fx.item(&s, "tool_call", "completed", data.items);
        }
        try fx.subagent_sessions.append(fx.arena, .{
            .session = id,
            .title = title,
            .display_title = display_title,
            .display_description = display_description,
            .lines = s.lines.items,
        });
    }

    fn add_subagent_display(
        fx: *Fixture,
        id: []const u8,
        title: []const u8,
        display_title: []const u8,
        display_description: []const u8,
    ) Error!void {
        try fx.subagent_sessions.append(fx.arena, .{
            .session = id,
            .title = title,
            .display_title = display_title,
            .display_description = display_description,
            .missing = true,
        });
    }

    fn add_plan(fx: *Fixture, plan: HostPlan) Error!void {
        var copy = plan;
        copy.steps = try fx.arena.dupe(HostPlanStep, plan.steps);
        try fx.plans.append(fx.arena, copy);
    }

    fn add_subagent_diff(fx: *Fixture, diff: HostSubagentDiff) Error!void {
        try fx.subagent_diffs.append(fx.arena, diff);
    }

    fn add_cleanup_item(fx: *Fixture, item_spec: HostCleanupItem) Error!void {
        try fx.cleanup_plan.append(fx.arena, item_spec);
    }

    fn write_host_json(fx: *Fixture) Error!void {
        if (fx.subagents_list.items.len == 0 and fx.plans.items.len == 0 and
            fx.subagent_sessions.items.len == 0 and fx.subagent_diffs.items.len == 0 and
            fx.cleanup_plan.items.len == 0 and !fx.first_run) return;
        const a = fx.arena;
        var out: std.ArrayList(u8) = .empty;
        try out.append(a, '{');
        var first_top = true;

        if (fx.subagents_list.items.len > 0) {
            first_top = false;
            try out.appendSlice(a, "\"subagents_list\":[");
            for (fx.subagents_list.items, 0..) |sw, i| {
                if (i > 0) try out.append(a, ',');
                try out.appendSlice(a, "{\"session\":");
                try write_string(a, &out, sw.session);
                try out.appendSlice(a, ",\"subagents\":[");
                for (sw.subagents.items, 0..) |w, j| {
                    if (j > 0) try out.append(a, ',');
                    try out.print(
                        a,
                        "{f}",
                        .{std.json.fmt(w, .{ .emit_null_optional_fields = false })},
                    );
                }
                try out.appendSlice(a, "]}");
            }
            try out.append(a, ']');
        }

        if (fx.plans.items.len > 0) {
            if (!first_top) try out.append(a, ',');
            first_top = false;
            try out.appendSlice(a, "\"plan_read\":{\"plans\":[");
            for (fx.plans.items, 0..) |plan, i| {
                if (i > 0) try out.append(a, ',');
                try out.print(
                    a,
                    "{f}",
                    .{std.json.fmt(plan, .{ .emit_null_optional_fields = false })},
                );
            }
            try out.appendSlice(a, "]}");
        }

        if (fx.subagent_sessions.items.len > 0) {
            if (!first_top) try out.append(a, ',');
            first_top = false;
            try out.appendSlice(a, "\"subagent_sessions\":[");
            for (fx.subagent_sessions.items, 0..) |ws, i| {
                if (i > 0) try out.append(a, ',');
                try out.appendSlice(a, "{\"session\":");
                try write_string(a, &out, ws.session);
                if (ws.title.len > 0) {
                    try out.appendSlice(a, ",\"title\":");
                    try write_string(a, &out, ws.title);
                }
                if (ws.display_title.len > 0 or ws.display_description.len > 0) {
                    try out.appendSlice(a, ",\"settings\":[{\"key\":\"x-ymir/state\",\"value\":{");
                    var has_field = false;
                    if (ws.display_title.len > 0) {
                        try out.appendSlice(a, "\"display_title\":");
                        try write_string(a, &out, ws.display_title);
                        has_field = true;
                    }
                    if (ws.display_description.len > 0) {
                        if (has_field) try out.append(a, ',');
                        try out.appendSlice(a, "\"display_description\":");
                        try write_string(a, &out, ws.display_description);
                    }
                    try out.appendSlice(a, "}}]");
                }
                if (ws.lines.len > 0) {
                    try out.appendSlice(a, ",\"lines\":[");
                    for (ws.lines, 0..) |line, j| {
                        if (j > 0) try out.append(a, ',');
                        try write_string(a, &out, line);
                    }
                    try out.append(a, ']');
                }
                if (ws.missing) try out.appendSlice(a, ",\"missing\":true");
                try out.append(a, '}');
            }
            try out.append(a, ']');
        }

        if (fx.subagent_diffs.items.len > 0) {
            if (!first_top) try out.append(a, ',');
            first_top = false;
            try out.appendSlice(a, "\"subagent_diffs\":[");
            for (fx.subagent_diffs.items, 0..) |wd, i| {
                if (i > 0) try out.append(a, ',');
                try out.appendSlice(a, "{\"subagent\":");
                try write_string(a, &out, wd.subagent);
                try out.appendSlice(a, ",\"result\":{\"diff\":");
                try write_string(a, &out, wd.diff);
                if (wd.worktree) |wt| {
                    try out.appendSlice(a, ",\"worktree\":");
                    try write_string(a, &out, wt);
                }
                if (wd.base) |b| {
                    try out.appendSlice(a, ",\"base\":");
                    try write_string(a, &out, b);
                }
                if (wd.shared) try out.appendSlice(a, ",\"shared\":true");
                if (wd.removed) try out.appendSlice(a, ",\"removed\":true");
                try out.appendSlice(a, "}}");
            }
            try out.append(a, ']');
        }

        if (fx.cleanup_plan.items.len > 0) {
            if (!first_top) try out.append(a, ',');
            first_top = false;
            try out.appendSlice(a, "\"cleanup_plan\":[");
            for (fx.cleanup_plan.items, 0..) |item_spec, i| {
                if (i > 0) try out.append(a, ',');
                try out.print(a, "{f}", .{std.json.fmt(item_spec, .{})});
            }
            try out.append(a, ']');
        }

        if (fx.first_run) {
            if (!first_top) try out.append(a, ',');
            first_top = false;
            try out.appendSlice(a, "\"first_run\":true");
        }

        try out.appendSlice(a, "}\n");
        try fx.write("host.json", out.items);
    }

    /// Unix ms of an ISO time (2026-01-01T10:00:00.000Z) or of a number of ms.
    fn ms_of(fx: *Fixture, created: []const u8) Error!i64 {
        if (created.len > 0 and all_digits(created)) {
            return std.fmt.parseInt(i64, created, 10) catch fx.die("not a time: {s}", .{created});
        }
        const fields = iso_fields(created) orelse return fx.die("not an ISO time: {s}", .{created});
        const days = days_of(fields[0], fields[1], fields[2]);
        return ((days * 24 + fields[3]) * 60 + fields[4]) * 60000 + fields[5] * 1000 + fields[6];
    }
};

fn file_less(_: void, a: File, b: File) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

fn all_digits(text: []const u8) bool {
    for (text) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

fn text_of(value: json.Value) ?[]const u8 {
    if (value != .object) return null;
    const text = value.object.get("text") orelse return null;
    return if (text == .string) text.string else null;
}

fn title_data(arena: Allocator, title: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "{\"title\":");
    try write_string(arena, &out, title);
    try out.append(arena, '}');
    return out.items;
}

/// The seven numbers of `Y-M-DTh:m:s.fffZ`, or null.
fn iso_fields(text: []const u8) ?[7]i64 {
    const separators = "--T::.Z";
    var fields: [7]i64 = undefined;
    var at: usize = 0;
    for (separators, 0..) |separator, n| {
        const start = at;
        while (at < text.len and std.ascii.isDigit(text[at])) at += 1;
        if (at == start or at >= text.len or text[at] != separator) return null;
        fields[n] = std.fmt.parseInt(i64, text[start..at], 10) catch return null;
        at += 1;
    }
    if (at != text.len) return null;
    return fields;
}

/// Days from 1970-01-01 to the civil date y-m-d (the proleptic Gregorian calendar; the
/// algorithm of Howard Hinnant's "chrono-Compatible Low-Level Date Algorithms").
fn days_of(year: i64, m: i64, d: i64) i64 {
    const y = if (m <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const year_of_era = y - era * 400;
    const month = if (m > 2) m - 3 else m + 9;
    const day_of_year = @divFloor(153 * month + 2, 5) + d - 1;
    const day_of_era = year_of_era * 365 + @divFloor(year_of_era, 4) -
        @divFloor(year_of_era, 100) + day_of_year;
    return era * 146097 + day_of_era - 719468;
}

/// The civil date of a day count from 1970-01-01 (the same source as days_of).
fn civil_of(day_count: i64) [3]i64 {
    const days = day_count + 719468;
    const era = @divFloor(days, 146097);
    const day_of_era = days - era * 146097;
    const year_of_era = @divFloor(day_of_era - @divFloor(day_of_era, 1460) +
        @divFloor(day_of_era, 36524) - @divFloor(day_of_era, 146096), 365);
    const day_of_year = day_of_era - (365 * year_of_era + @divFloor(year_of_era, 4) -
        @divFloor(year_of_era, 100));
    const month = @divFloor(5 * day_of_year + 2, 153);
    const d = day_of_year - @divFloor(153 * month + 2, 5) + 1;
    const m = if (month < 10) month + 3 else month - 9;
    const y = year_of_era + era * 400;
    return .{ if (m <= 2) y + 1 else y, m, d };
}

fn iso_of(arena: Allocator, ms: i64) error{OutOfMemory}![]const u8 {
    const days = @divFloor(ms, 86400000);
    const rest: u64 = @intCast(ms - days * 86400000);
    const date = civil_of(days);
    const year: u64 = @intCast(date[0]);
    const month: u64 = @intCast(date[1]);
    const day: u64 = @intCast(date[2]);
    return arena.print("{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        year,           month,               day,
        rest / 3600000, (rest / 60000) % 60, (rest / 1000) % 60,
        rest % 1000,
    });
}

/// s as a quoted JSON string, as the script library's json.encode writes it: '"' and '\\'
/// escaped, \b \f \n \r \t, other control bytes as \u escapes, other bytes as they are.
pub fn write_string(
    arena: Allocator,
    out: *std.ArrayList(u8),
    s: []const u8,
) error{OutOfMemory}!void {
    try out.append(arena, '"');
    for (s) |c| {
        switch (c) {
            '"', '\\' => try out.appendSlice(arena, &.{ '\\', c }),
            0x08 => try out.appendSlice(arena, "\\b"),
            0x0C => try out.appendSlice(arena, "\\f"),
            '\n' => try out.appendSlice(arena, "\\n"),
            '\r' => try out.appendSlice(arena, "\\r"),
            '\t' => try out.appendSlice(arena, "\\t"),
            0x00...0x07, 0x0B, 0x0E...0x1F, 0x7F => try out.print(arena, "\\u{x:0>4}", .{c}),
            else => try out.append(arena, c),
        }
    }
    try out.append(arena, '"');
}

/// A JSON value with its object keys sorted by their bytes, as json.encode writes it; false
/// when it nests deeper than JSON_DEPTH_MAX.
fn encode_sorted(
    arena: Allocator,
    out: *std.ArrayList(u8),
    value: json.Value,
    depth: u32,
) error{OutOfMemory}!bool {
    if (depth >= JSON_DEPTH_MAX) return false;
    switch (value) {
        .null => try out.appendSlice(arena, "null"),
        .bool => |b| try out.appendSlice(arena, if (b) "true" else "false"),
        .integer => |n| try out.print(arena, "{d}", .{n}),
        .float => |f| try out.print(arena, "{d}", .{f}),
        .number_string, .string => |s| try write_string(arena, out, s),
        .array => |items| {
            try out.append(arena, '[');
            for (items.items, 0..) |entry, i| {
                if (i > 0) try out.append(arena, ',');
                if (!try encode_sorted(arena, out, entry, depth + 1)) return false;
            }
            try out.append(arena, ']');
        },
        .object => |object| {
            const keys = try arena.dupe([]const u8, object.keys());
            std.mem.sort([]const u8, keys, {}, common.less);
            try out.append(arena, '{');
            for (keys, 0..) |key, i| {
                if (i > 0) try out.append(arena, ',');
                try write_string(arena, out, key);
                try out.append(arena, ':');
                if (!try encode_sorted(arena, out, object.get(key).?, depth + 1)) return false;
            }
            try out.append(arena, '}');
        },
    }
    return true;
}

/// Builds the fixture of script in fx.base; the app's other arguments.
pub fn build(fx: *Fixture, script: []const u8) Error![]const []const u8 {
    const builder = builder_of(script) orelse return fx.die("no fixture for {s}", .{script});
    try fx.safe_check(fx.base, null, &.{});
    const listed = common.list_sorted(fx.arena, fx.io, .cwd(), fx.base) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooManyEntries => return fx.die("fixture base must be empty", .{}),
    };
    switch (listed) {
        .ok => |entries| if (entries.len != 0) return fx.die("fixture base must be empty", .{}),
        .failed => return fx.die("no folder {s}", .{fx.base}),
    }
    fx.home = try fx.join(&.{ fx.base, "home" });
    fx.tmp = try fx.join(&.{ fx.base, "tmp" });
    try fx.safe_check(fx.base, null, &.{ fx.home, fx.tmp });
    try fx.mkdir_full(fx.home);
    try fx.mkdir_full(fx.tmp);
    try fx.mkdir("launch");
    switch (builder) {
        inline else => |tag| try @field(builders, @tagName(tag))(fx, script),
    }
    std.mem.sort(Session, fx.sessions.items, {}, Session.less);
    var text: std.ArrayList(u8) = .empty;
    for (fx.sessions.items) |s| {
        for (s.lines.items) |line| {
            try text.appendSlice(fx.arena, line);
            try text.append(fx.arena, '\n');
        }
    }
    try fx.write_full(try fx.join(&.{ fx.base, "fixture.jsonl" }), text.items);
    try fx.write_host_json();
    return fx.args.items;
}

/// The builders, by the shared fixture they make. Each takes the fixture and the script.
const builders = struct {
    /// First run: fresh `launch` project with no sessions and no configured providers.
    fn first_run(fx: *Fixture, _: []const u8) Error!void {
        fx.first_run = true;
    }
    /// Projects projA (alpha one, two, three), projB (beta one) and the folder scratch
    /// (scratch one); the launch folder has no session.
    fn sidebar_dots(fx: *Fixture, _: []const u8) Error!void {
        for ([_][]const u8{ "projA", "projB", "scratch" }) |dir| try fx.mkdir(dir);
        try fx.session("aaa", "2026-01-01T10:00:00.000Z", &.{ "user", "alpha one" });
        try fx.session("aab", "2026-01-02T10:00:00.000Z", &.{ "user", "alpha two" });
        try fx.session("aac", "2025-12-31T10:00:00.000Z", &.{ "user", "alpha three" });
        try fx.session("bbb", "2026-01-03T10:00:00.000Z", &.{ "user", "beta one" });
        try fx.session("ccc", "2026-01-04T10:00:00.000Z", &.{ "user", "scratch one" });
    }

    /// Keep the owner in the second sidebar row, where the menu scripts right-click it.
    fn subagent_menu(fx: *Fixture, _: []const u8) Error!void {
        try fx.session("aaa", "2026-01-01T10:00:00.000Z", &.{ "user", "alpha one" });
        try fx.session("aab", "2026-01-02T10:00:00.000Z", &.{ "user", "alpha two" });
        try fx.event(
            &fx.sessions.items[0],
            "subagent.updated",
            null,
            null,
            false,
            "{\"session\":\"yw_menu_1\",\"state\":\"running\"}",
        );
    }

    /// Projects projA (alpha one, two) and projB (beta one); the launch folder has no session.
    fn sidebar_menus(fx: *Fixture, _: []const u8) Error!void {
        for ([_][]const u8{ "projA", "projB" }) |dir| try fx.mkdir(dir);
        try fx.session("aaa", "2026-01-01T10:00:00.000Z", &.{ "user", "alpha one" });
        try fx.session("aab", "2026-01-02T10:00:00.000Z", &.{ "user", "alpha two" });
        try fx.session("bbb", "2026-01-03T10:00:00.000Z", &.{ "user", "beta one" });
        // Each fixture session has its own transcript as well as the launch index.
        for (fx.sessions.items) |s| {
            var text: std.ArrayList(u8) = .empty;
            for (s.lines.items, 0..) |line, i| {
                if (i > 0) try text.append(fx.arena, '\n');
                try text.appendSlice(fx.arena, line);
            }
            try text.append(fx.arena, '\n');
            try fx.write(try fx.arena.print("sessions/{s}.jsonl", .{s.id}), text.items);
        }
    }

    /// One session of the launch folder, open at the start: a prompt and its answer.
    fn btw(fx: *Fixture, _: []const u8) Error!void {
        try fx.session("main", "2026-01-01T10:00:00.000Z", &.{
            "user", "refactor the parser", "agent", "Parser refactored.",
        });
        try fx.set_args(&.{ "--session", "main" });
    }

    /// The `btw` session started in Full access mode.
    fn btw_mode(fx: *Fixture, _: []const u8) Error!void {
        try fx.session("main", "2026-01-01T10:00:00.000Z", &.{
            "user",     "refactor the parser",
            "agent",    "Parser refactored.",
            "setting",  "mode",
            "\"full\"",
        });
        try fx.set_args(&.{ "--session", "main" });
    }

    /// A git project proj with two sessions whose histories are taller than the view: "alpha
    /// one" (replies a-01 to a-40) and "beta one" (b-01 to b-40).
    fn view_keep(fx: *Fixture, _: []const u8) Error!void {
        try fx.repo_of("proj", &.{.{ .name = "f.txt", .text = "one\n" }});
        for ([_][3][]const u8{
            .{ "aaa", "alpha one", "a" },
            .{ "bbb", "beta one", "b" },
        }) |long| {
            var words: std.ArrayList([]const u8) = .empty;
            try words.appendSlice(fx.arena, &.{ "user", long[1] });
            for (1..41) |i| {
                try words.appendSlice(fx.arena, &.{
                    "user",
                    try fx.arena.print("next {d:0>2}", .{i}),
                    "agent",
                    try fx.arena.print("{s}-{d:0>2} done.", .{ long[2], i }),
                });
            }
            try fx.session(long[0], "2026-01-01T10:00:00.000Z", words.items);
        }
    }

    /// Project projA with 10 sessions: "topic N", answered "answer N".
    fn memory_release(fx: *Fixture, _: []const u8) Error!void {
        try fx.mkdir("projA");
        for (0..10) |i| {
            try fx.session(
                try fx.arena.print("s{d}", .{i}),
                try fx.arena.print("2026-01-1{d}T10:00:00.000Z", .{i}),
                &.{
                    "user",
                    try fx.arena.print("topic {d}", .{i}),
                    "agent",
                    try fx.arena.print("answer {d}", .{i}),
                },
            );
        }
    }

    /// Git projects projA (alpha one; a01.txt to a30.txt changed) and projB (beta one; b.txt
    /// changed).
    fn panel_keep(fx: *Fixture, _: []const u8) Error!void {
        var files: [30]File = undefined;
        for (&files, 1..) |*file, i| {
            file.* = .{ .name = try fx.arena.print("a{d:0>2}.txt", .{i}), .text = "one\n" };
        }
        try fx.repo_of("projA", &files);
        try fx.repo_of("projB", &.{.{ .name = "b.txt", .text = "one\n" }});
        for (files) |file| {
            try fx.write(try fx.join(&.{ "projA", file.name }), "one\ntwo\nthree\n");
        }
        try fx.write("projB/b.txt", "one\ntwo\nthree\n");
        try fx.session("aaa", "2026-01-01T10:00:00.000Z", &.{ "user", "alpha one" });
        try fx.session("bbb", "2026-01-03T10:00:00.000Z", &.{ "user", "beta one" });
    }

    /// One long session of the launch folder, open at the start: 120 turns of a prompt, a
    /// reply, a bash call and a long answer between two markers (MKnnnK, ZEnnnZ).
    fn perf_resize(fx: *Fixture, _: []const u8) Error!void {
        const words_text = " the painter repaints dirty tiles while the shader evaluates " ++
            "signed distances for every pixel of each quad and";
        var words: std.ArrayList([]const u8) = .empty;
        for (0..120) |i| {
            var long: std.ArrayList(u8) = .empty;
            try long.print(fx.arena, "MK{d:0>3}K", .{i});
            for (0..8) |_| try long.appendSlice(fx.arena, words_text);
            try long.print(fx.arena, " ZE{d:0>3}Z.", .{i});
            try words.appendSlice(fx.arena, &.{
                "user",
                try fx.arena.print("question {d:0>3}", .{i}),
                "agent",
                "Looking.",
                "item",
                "tool_call",
                "{\"tool\":\"bash\",\"args\":{\"command\":\"ls\"},\"output\":\"a.txt\"}",
                "agent",
                long.items,
            });
        }
        try fx.session("perf", "2026-01-01T10:00:00.000Z", words.items);
        try fx.set_args(&.{ "--session", "perf" });
    }

    /// One long session of the launch folder, open at the start: 300 turns of a prompt
    /// (PQnnnQ), three bash calls and a short answer (ANnnnA).
    fn rail_long(fx: *Fixture, _: []const u8) Error!void {
        var words: std.ArrayList([]const u8) = .empty;
        for (0..300) |i| {
            try words.appendSlice(fx.arena, &.{
                "user", try fx.arena.print("PQ{d:0>3}Q run the checks", .{i}),
            });
            for (1..4) |t| {
                try words.appendSlice(fx.arena, &.{ "item", "tool_call", try fx.arena.print(
                    "{{\"tool\":\"bash\",\"args\":{{\"command\":\"make check{d}\"}}," ++
                        "\"output\":\"ok\"}}",
                    .{t},
                ) });
            }
            try words.appendSlice(fx.arena, &.{
                "agent", try fx.arena.print("AN{d:0>3}A all green.", .{i}),
            });
        }
        try fx.session("rail", "2026-01-01T10:00:00.000Z", words.items);
        try fx.set_args(&.{ "--session", "rail" });
    }

    /// The launch folder with no session and one session in the folder loose (loose one).
    fn sidebar_fold_height(fx: *Fixture, _: []const u8) Error!void {
        try fx.mkdir("loose");
        try fx.session("lll", "2026-01-01T10:00:00.000Z", &.{ "user", "loose one" });
    }

    /// Two Lua files in the launch folder for @file:symbol mentions.
    fn mention_nav(fx: *Fixture, _: []const u8) Error!void {
        try fx.write("launch/nav.lua", "-- comment\nfunction first_target() end\n\n" ++
            "function second_target() end\nfunction second_guess() end\n");
        try fx.write("launch/other.lua", "function same_target() end\n");
    }

    /// The files of mention_symbols.txt: Lua and other sources for @path:symbol completion, a
    /// quoted path with a space, nested and non-ASCII folders, and files with no outline.
    fn mention_symbols(fx: *Fixture, _: []const u8) Error!void {
        try fx.write("launch/symbols.lua", "-- function fake_comment() end\n" ++
            "function actual_name(value) return value end\n" ++
            "function other_name() return 1 end\n" ++
            "function ask_refs_parse() end\n" ++
            "function ask_parse_num() end\n" ++
            "function ask_parse() end\n");
        try fx.write("launch/quoted symbols.lua", "function quoted_name() return 2 end\n");
        try fx.write("launch/src/agent/ask.odin", "package fixture\nask_parse :: proc() {}\n");
        try fx.write("launch/no_outline.xyz", "fake_name :: proc() {}\n");
        try fx.write("launch/scoped/nested/target.lua", "function directory_other() end\n" ++
            "function directory_target() return \"SOURCE_RECOVERABLE\" end\n");
        try fx.write("launch/scoped/unsupported.xyz", "function directory_wrong() end\n");
        try fx.write("launch/世界 dir/file.lua", "function unicode_target() end\n");
    }

    /// Fixture of mention_paths.txt: BASE/files outside BASE/launch with folders, files,
    /// and more dot folders than menu rows (reference: testdata/headless/mention_paths.sh).
    fn mention_paths(fx: *Fixture, _: []const u8) Error!void {
        try fx.mkdir("files/notes");
        try fx.mkdir("files/deep/nested");
        try fx.mkdir("files/.hidden");
        const dots = "abcdefghij";
        for (dots) |ch| {
            const sub = try fx.arena.print("files/.d{c}", .{ch});
            try fx.mkdir(sub);
        }
        try fx.write("files/report-2026.pdf", "r\n");
        try fx.write("files/notes/todo.md", "n\n");
        try fx.write("files/deep/nested/target.txt", "t\n");
    }

    /// Fixture of mention_chips.txt: app_tokens.odin in launch and chip_home.lua in private HOME
    /// (reference: testdata/headless/mention_chips.sh).
    fn mention_chips(fx: *Fixture, _: []const u8) Error!void {
        try fx.write(
            "launch/src/gui/app_tokens.odin",
            "package gui\nbubble_tokens :: proc(text: string) {}\n",
        );
        const case = common.dir_name(fx.base);
        try fx.safe_check(case, null, &.{ fx.app_home, fx.base });
        const home_file = try fx.join(&.{ fx.app_home, "chip_home.lua" });
        try fx.write_full(home_file, "function HOME_CHIP_RESOLVED() end\n");
    }

    /// Give the script enough text to use the large-paste path, regardless of where it runs.
    fn large_paste(fx: *Fixture, script: []const u8) Error!void {
        const name = try fx.arena.print("{s}.txt", .{script});
        const source = try fx.read_full(try fx.join(&.{ fx.folder, name }));
        const file = paste_file(source) orelse return fx.die("no paste file in {s}", .{script});
        var text: std.ArrayList(u8) = .empty;
        for (1..241) |line| try text.print(fx.arena, "Paste fixture line {d:0>3}.\n", .{line});
        try fx.write(try fx.join(&.{ "launch", file }), text.items);
    }

    /// Three sessions in an order other than their creation, one titled, for
    /// fixture_sessions.txt: the newest is listed first, and a title event names a session.
    fn fixture_sessions(fx: *Fixture, _: []const u8) Error!void {
        try fx.session("f_old", "2026-01-01T10:00:00.000Z", &.{ "user", "the oldest prompt" });
        try fx.session("f_new", "2026-01-03T10:00:00.000Z", &.{
            "user", "the newest prompt", "agent", "The newest answer.",
        });
        try fx.session("f_mid", "2026-01-02T10:00:00.000Z", &.{
            "user", "a middle prompt", "title", "The titled middle",
        });
    }

    /// A cold Claude Code launch session (`--backends`, ui/gui/headless_run.zig Backends): it
    /// lists Claude Code's and the subscription's models; a subscription pick moves it to the
    /// native agent, whose fake transport opens with "Fake Model" and lists the subscription's
    /// models.
    fn claude_subscription(fx: *Fixture, _: []const u8) Error!void {
        const a = fx.arena;
        const catalog = try fx.source_of(
            "ui/gui/testdata/headless/claude_subscription_data/catalog.json",
        );
        const rows = try fx.decode(catalog);
        const valid = rows == .array and rows.array.items.len > 0 and
            rows.array.items.len <= SUBSCRIPTION_ROWS_MAX;
        if (!valid) return fx.die("invalid subscription catalog fixture", .{});
        var subscription: std.ArrayList(u8) = .empty;
        for (rows.array.items, 0..) |row, i| {
            if (i > 0) try subscription.append(a, ',');
            try subscription.appendSlice(a, try fx.encoded(row));
        }
        const fake = "{\"id\":\"Fake Model\",\"name\":\"Fake Model\",\"provider\":\"fake\"}";
        const file = try fx.join(&.{ fx.base, "backends.json" });
        try fx.write_full(file, try a.print(
            "{{\"claude_code\":{s},\"native\":[{s},{s}],\"native_model\":{s}," ++
                "\"subscription\":[{s}]}}",
            .{ try claude_code_models(fx), fake, subscription.items, fake, subscription.items },
        ));
        try fx.args.appendSlice(a, &.{ "--backends", file });
    }

    /// The checker gives this builder the case's private HOME, beside BASE.
    fn themes_custom(fx: *Fixture, script: []const u8) Error!void {
        const case = common.dir_name(fx.base);
        const dir = try themes_dir(fx, case);
        try fx.safe_check(case, null, &.{ fx.app_home, fx.base });
        try fx.mkdir_full(dir);
        try fx.safe_check(case, null, &.{dir});
        try fx.write_full(try fx.join(&.{ dir, "p.json" }), "{\"code\":{\"string\":" ++
            "\"#ff99cc\"},\"name\":\"Plum\",\"ui\":{\"canvas\":\"#21192b\"},\"version\":1}\n");
        try fx.write_full(try fx.join(&.{ dir, "fixture-broken.json" }), "{\"name\":" ++
            "\"Broken Fixture\",\"ui\":{\"unknown\":\"#ffffff\"},\"version\":1}\n");
        try themes_matrix(fx, script);
    }

    fn theme_accent(fx: *Fixture, script: []const u8) Error!void {
        const case = common.dir_name(fx.base);
        const dir = try themes_dir(fx, case);
        try fx.safe_check(case, null, &.{dir});
        try fx.mkdir_full(dir);
        const sample = "examples/themes/accent-buttons.json";
        const data = try fx.read_full(try fx.join(&.{ fx.repo, sample }));
        try fx.write_full(try fx.join(&.{ dir, "accent-buttons.json" }), data);
        try themes_matrix(fx, script);
    }

    /// Start with the same two palette choices as the matrix, not the window's own defaults.
    fn themes_matrix(fx: *Fixture, _: []const u8) Error!void {
        try fx.write("state.json", "{\"settings\":{\"theme_code\":\"classic\"," ++
            "\"theme_ui\":\"classic\"},\"version\":1}\n");
    }

    fn themes_diff(fx: *Fixture, script: []const u8) Error!void {
        const file = "owner.odin";
        try fx.repo_of("launch", &.{.{ .name = file, .text =
            \\package demo
            \\// old comment remains readable
            \\Owner :: struct { count: int }
            \\main :: proc() {
            \\    value := false
            \\    if value { old_call("old") }
            \\}
            \\
        }});
        _ = try fx.git("launch", &.{ "checkout", "-qb", "feat" });
        try fx.write("launch/" ++ file,
            \\package demo
            \\// new comment remains readable
            \\Owner :: struct { count: int }
            \\main :: proc() {
            \\    value := true
            \\    if value { warm_call("rose", 42) }
            \\}
            \\
        );
        _ = try fx.git("launch", &.{ "add", "--", file });
        _ = try fx.git("launch", &.{ "commit", "-qm", "change" });
        const diff = try fx.git("launch", &.{
            "diff", "--no-color", "--no-ext-diff", "--no-renames", "main", "feat", "--", file,
        });
        if (diff.len == 0) return fx.die("git diff main feat is empty", .{});
        try fx.write("changes.patch", diff);
        try themes_matrix(fx, script);
    }

    /// A clean repository with a nested file, a 60-line source file and two non-text files.
    fn files_tree(fx: *Fixture, _: []const u8) Error!void {
        const a = fx.arena;
        var lines: std.ArrayList(u8) = .empty;
        for (1..61) |n| try lines.print(a, "line {d} of main\n", .{n});
        const png_hex = "89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c489" ++
            "0000000d4944415478da63fccfc0f01f00050102015fc8f1d20000000049454e44ae426082";
        var png: [png_hex.len / 2]u8 = undefined;
        _ = std.fmt.hexToBytes(&png, png_hex) catch unreachable;
        const blob: [3000]u8 = @splat(0);
        try fx.repo_of("launch", &.{
            .{ .name = ".gitignore", .text = "secret.log\n" },
            .{ .name = "secret.log", .text = "do not list me\n" },
            .{ .name = "README.md", .text = "# Title here\n\nSome **bold** words.\n" },
            .{ .name = "src/main.txt", .text = lines.items },
            .{ .name = "src/nested/deep.txt", .text = "hello deep\n" },
            .{ .name = "logo.png", .text = &png },
            .{ .name = "blob.bin", .text = &blob },
        });
    }

    /// A working file with flowcharts and a sequence diagram in the uncommitted changes.
    fn md_mermaid(fx: *Fixture, _: []const u8) Error!void {
        try fx.repo_of("launch", &.{.{ .name = "flow.md", .text = "# Flow\n" }});
        try fx.write("launch/flow.md",
            \\# Flow
            \\
            \\```mermaid
            \\flowchart TD
            \\  A[Prompt typed] --> B{Agent busy?}
            \\  B -->|yes| Q[Queued]
            \\  B -->|no| S([Sent])
            \\  Q -. run ends .-> S
            \\  S --> D((Done))
            \\  D --> A
            \\```
            \\
            \\```mermaid
            \\graph LR
            \\  ui[ymir] ==> agent[agent rpc] --> llm[(model)]
            \\  agent --> tools & files
            \\```
            \\
            \\```mermaid
            \\sequenceDiagram
            \\  participant U as User
            \\  participant Y as ymir
            \\  participant P as agent
            \\  U->>Y: Enter
            \\  Y->>P: prompt
            \\  loop streaming
            \\    P-->>Y: message_update
            \\  end
            \\  Note right of P: compaction
            \\  P-->>Y: agent_end
            \\  Y->>Y: queue_next
            \\```
            \\
        );
        const diff = try fx.git("launch", &.{
            "diff", "--no-color", "--no-ext-diff", "--no-renames", "HEAD", "--", "flow.md",
        });
        if (diff.len == 0) return fx.die("git diff HEAD is empty", .{});
        try fx.write("changes.patch", diff);
    }

    fn ymir_subagents(fx: *Fixture, _: []const u8) Error!void {
        try fx.session("main", "2026-11-02T09:00:00.000Z", &.{});
        try fx.set_args(&.{ "--session", "main" });
        try fx.add_subagent("main", .{
            .session = "yw_1",
            .state = "running",
            .agent = "researcher",
            .role = "subagent",
            .parent_id = "sup:main",
            .depth = 0,
            .task = "Private execution instructions for yw_1",
        });
        try fx.add_subagent("main", .{
            .session = "yw_3",
            .state = "running",
            .agent = "subagent",
            .role = "subagent",
            .parent_id = "yw_1",
            .depth = 1,
            .task = "Private execution instructions for yw_3",
        });
        try fx.add_subagent("main", .{
            .session = "yw_4",
            .state = "queued",
            .agent = "researcher",
            .role = "subagent",
            .parent_id = "sup:main",
            .depth = 0,
            .task = "Private queued instructions",
        });
        try fx.add_subagent_session("yw_1", "", "Survey the harness", "", AT_NOV_02, &.{
            "user",  "Survey the harness of agent",
            "agent", "Found 22 features so far",
        });
        try fx.add_subagent_display("yw_3", "", "Child of the survey", "");
        try fx.add_subagent_display("yw_4", "", "Waiting in line", "");
    }

    fn subagent_link(fx: *Fixture, _: []const u8) Error!void {
        try fx.session("main", "2026-11-02T09:00:00.000Z", &.{ "title", "Main work" });
        try fx.set_args(&.{ "--session", "main" });
        try fx.add_subagent("main", .{
            .session = "yw_0123456789abcdef",
            .state = "running",
            .name = "lexer",
            .agent = "subagent",
            .role = "subagent",
            .parent_id = "sup:main",
            .task = "Private execution instructions for yw_0123456789abcdef",
        });
        try fx.add_subagent_session(
            "yw_0123456789abcdef",
            "lexer",
            "Write the lexer",
            "",
            "2026-11-02T10:00:00.000Z",
            &.{
                "user",  "Write the lexer",
                "agent", "Tokens done, keywords next",
            },
        );
    }

    fn subagent_states(fx: *Fixture, _: []const u8) Error!void {
        try fx.session("main", "2026-11-02T09:00:00.000Z", &.{ "user", "Split the work" });
        try fx.set_args(&.{ "--session", "main" });
        try fx.add_subagent("main", .{
            .session = "yw_7",
            .state = "done",
            .plan = 7,
            .step = 1,
            .agent = "subagent",
            .phase = "done",
            .reason = "no_report",
            .parent_id = "sup:main",
            .result = "Wrote the parser",
        });
        try fx.add_subagent("main", .{
            .session = "yw_8",
            .state = "failed",
            .agent = "subagent",
            .phase = "failed",
            .reason = "provider",
            .parent_id = "sup:main",
            .@"error" = "credential validation failed",
        });
        try fx.add_subagent("main", .{
            .session = "yw_9",
            .state = "done",
            .agent = "subagent",
            .phase = "done",
            .parent_id = "sup:main",
            .result = "Answered the question",
        });
        try fx.add_subagent_display("yw_7", "", "Step without report", "");
        try fx.add_subagent_display("yw_8", "", "Provider refused", "");
        try fx.add_subagent_display("yw_9", "", "Plain answer", "");
    }

    fn subagent_limits(fx: *Fixture, _: []const u8) Error!void {
        try fx.session("main", "2026-11-02T09:00:00.000Z", &.{});
        try fx.set_args(&.{ "--session", "main" });
        try fx.add_subagent("main", .{
            .session = "yw_s",
            .state = "queued",
            .agent = "subagent",
            .held_by = "session",
            .held_reason = "at most 2 subagents of this session run at once",
            .parent_id = "sup:main",
        });
        try fx.add_subagent("main", .{
            .session = "yw_g",
            .state = "queued",
            .agent = "subagent",
            .held_by = "global",
            .held_reason = "at most 3 subagents run at once",
            .parent_id = "sup:main",
        });
        try fx.add_subagent("main", .{
            .session = "yw_o",
            .state = "queued",
            .agent = "subagent",
            .parent_id = "sup:main",
        });
        try fx.add_subagent("main", .{
            .session = "yw_p",
            .state = "queued",
            .agent = "subagent",
            .held_by = "session",
            .held_reason = "at most 2 subagents of this session run at once, and the 4 extra " ++
                "slots for priority work are taken too",
            .parent_id = "sup:main",
        });
        try fx.add_subagent_display("yw_s", "", "Held by the session", "");
        try fx.add_subagent_display("yw_g", "", "Held by everyone", "");
        try fx.add_subagent_display("yw_o", "", "Held long ago", "");
        try fx.add_subagent_display("yw_p", "", "Held with priority", "");
    }

    fn subagent_role_icons(fx: *Fixture, _: []const u8) Error!void {
        try fx.session("icons", "2026-11-04T09:00:00.000Z", &.{ "user", "Compare role icons" });
        try fx.set_args(&.{ "--session", "icons" });
        try fx.add_subagent("icons", .{
            .session = "icon-orchestrator",
            .state = "running",
            .agent = "orchestrator",
            .role = "orchestrator",
            .parent_id = "sup:icons",
        });
        try fx.add_subagent("icons", .{
            .session = "icon-subagent",
            .state = "running",
            .agent = "subagent",
            .role = "subagent",
            .parent_id = "sup:icons",
        });
        try fx.add_subagent("icons", .{
            .session = "icon-reviewer",
            .state = "running",
            .agent = "reviewer",
            .role = "reviewer",
            .parent_id = "sup:icons",
        });
        try fx.add_subagent("icons", .{
            .session = "icon-oracle",
            .state = "running",
            .agent = "oracle",
            .role = "oracle",
            .parent_id = "sup:icons",
        });
        const roles = [_][2][]const u8{
            .{ "icon-orchestrator", "Role orchestrator" },
            .{ "icon-subagent", "Role subagent" },
            .{ "icon-reviewer", "Role reviewer" },
            .{ "icon-oracle", "Role oracle" },
        };
        for (roles) |role| {
            try fx.add_subagent_session(role[0], "", role[1], "", AT_NOV_04, &.{
                "user", "Compare role icons",
            });
        }
    }

    fn subagents_cleanup_resolve(fx: *Fixture, script: []const u8) Error!void {
        const launch = try fx.join(&.{ fx.base, "launch" });
        const wt3 = try fx.join(&.{ fx.base, "launch-yr3" });
        try fx.session("lll", "2026-01-01T10:00:00.000Z", &.{ "user", "split the cleanup" });
        try fx.write(
            "state.json",
            try fx.arena.print(
                "{{\"version\":1,\"projects\":[{f}]}}\n",
                .{std.json.fmt(launch, .{})},
            ),
        );
        const modal = std.mem.eql(u8, script, "modal_covers");
        try fx.add_subagent("lll", .{
            .session = "yr_3",
            .state = "done",
            .agent = "subagent",
            .phase = "cleanup_waiting",
            .needs_you = true,
            .held_by = "user",
            .held_reason = try fx.arena.print("- {s} (branch b3) has uncommitted changes", .{wt3}),
            .parent_id = "sup:lll",
            .worktree = wt3,
            .base = "main",
        });
        try fx.add_subagent("lll", .{
            .session = "yr_2",
            .state = "done",
            .agent = "subagent",
            .phase = "cleanup_waiting",
            .needs_you = true,
            .held_by = "user",
            .held_reason = "- /nowhere/yr-2 has uncommitted changes",
            .parent_id = "sup:lll",
            .base = "main",
        });
        try fx.add_subagent("lll", .{
            .session = "yr_1",
            .state = "done",
            .agent = "subagent",
            .phase = "cleanup_waiting",
            .needs_you = true,
            .held_by = "user",
            .held_reason = "- /nowhere/yr-1 (branch b1) has uncommitted changes\n- and a " ++
                "second line of why",
            .parent_id = "sup:lll",
            .base = "main",
        });
        if (!modal) {
            try fx.add_subagent_display("yr_1", "", "subagent: Tune the parser", "");
            try fx.add_subagent_display("yr_2", "", "subagent: Fuzz the lexer", "");
            try fx.add_subagent_display("yr_3", "", "subagent: Drop the cache", "");
        }
        try fx.add_cleanup_item(.{ .run_id = "yr_1", .path = "/nowhere/yr-1", .branch = "b1" });
        try fx.add_cleanup_item(.{ .run_id = "yr_2", .path = "/nowhere/yr-2", .branch = "" });
        try fx.add_cleanup_item(.{ .run_id = "yr_3", .path = wt3, .branch = "b3" });
    }

    fn btw_tabs(fx: *Fixture, _: []const u8) Error!void {
        try builders.btw(fx, "btw");
        try fx.add_subagent("main", .{
            .session = "yw_1",
            .state = "running",
            .agent = "subagent",
            .parent_id = "sup:main",
            .task = "Private execution instructions for yw_1",
        });
        try fx.add_subagent("main", .{
            .session = "yw_2",
            .state = "running",
            .agent = "subagent",
            .parent_id = "sup:main",
            .task = "Private execution instructions for yw_2",
        });
        try fx.add_subagent_display("yw_1", "", "Alpha task", "");
        try fx.add_subagent_display("yw_2", "", "Beta task", "");
    }

    fn subagent_reference_chips(fx: *Fixture, _: []const u8) Error!void {
        try builders.subagent_link(fx, "subagent_link");
        try fx.add_subagent("main", .{
            .session = "yw_da91e6f9c88e15b4",
            .state = "running",
            .name = "typed-runtime-implementation",
            .agent = "subagent",
            .role = "orchestrator",
            .parent_id = "sup:main",
            .task = "Private execution instructions for yw_da91e6f9c88e15b4",
        });
        try fx.add_subagent_session(
            "yw_da91e6f9c88e15b4",
            "typed-runtime-implementation",
            "Subagent reference target",
            "",
            "2026-11-02T10:00:00.000Z",
            &.{
                "user",  "Subagent reference target",
                "agent", "Stable subagent click reached the intended transcript",
            },
        );
    }

    fn subagent_waiting_status(fx: *Fixture, script: []const u8) Error!void {
        try fx.session("waiting_root", "2026-11-06T09:00:00.000Z", &.{
            "user", "Check subagent status presentation",
        });
        try fx.set_args(&.{ "--session", "waiting_root" });
        const is_role = std.mem.eql(u8, script, "subagent_role_metadata") or
            std.mem.eql(u8, script, "themes_subagents");
        const is_followup = std.mem.eql(u8, script, "sidebar_layout_followup") or
            std.mem.eql(u8, script, "subagent_chrome_cleanup");
        try fx.add_subagent("waiting_root", .{
            .session = "waiting",
            .state = "done",
            .name = if (is_followup) "card-diff-finite" else "",
            .agent = "subagent",
            .role = if (is_role) "orchestrator" else "subagent",
            .phase = "cleanup_waiting",
            .plan = 1,
            .step = if (is_followup) 3 else null,
            .diff_add = 12,
            .diff_del = 3,
            .diff_files = 1,
            .diff_ready = true,
            .parent_id = "sup:waiting_root",
            .result = if (is_followup) "awaiting cleanup" else "",
        });
        try fx.add_subagent("waiting_root", .{
            .session = "running",
            .state = "sleeping",
            .agent = "subagent",
            .role = "subagent",
            .parent_id = "sup:waiting_root",
        });
        if (is_followup) {
            try fx.add_subagent("waiting_root", .{
                .session = "failed",
                .state = "done",
                .agent = "subagent",
                .role = "subagent",
                .phase = "cleanup_waiting",
                .plan = 1,
                .diff_add = 12,
                .diff_del = 3,
                .diff_files = 1,
                .diff_ready = true,
                .parent_id = "sup:waiting_root",
            });
            try fx.add_subagent("waiting_root", .{
                .session = "legacy-own",
                .state = "done",
                .name = "automatic-lesson-retrieval",
                .agent = "subagent",
                .role = "subagent",
                .phase = "cleanup_waiting",
                .plan = 1,
                .diff_add = 12,
                .diff_del = 3,
                .diff_files = 1,
                .diff_ready = true,
                .parent_id = "sup:waiting_root",
            });
            try fx.add_subagent_display(
                "waiting",
                "card-diff-finite",
                "subagent: Waiting fixture",
                "",
            );
            try fx.add_subagent_display("running", "", "subagent: Running fixture", "");
            try fx.add_subagent_display(
                "failed",
                "",
                "Preserve saved entries",
                "Keep entries safe.",
            );
            try fx.add_subagent_display("legacy-own", "automatic-lesson-retrieval", "subagent: " ++
                "Waiting fixture", "");
        } else {
            try fx.add_subagent("waiting_root", .{
                .session = "failed",
                .state = "failed",
                .agent = "subagent",
                .role = "subagent",
                .parent_id = "sup:waiting_root",
                .@"error" = "Failed fixture",
            });
            try fx.add_subagent_display("waiting", "", "subagent: Waiting fixture", "");
            try fx.add_subagent_display("running", "", "subagent: Running fixture", "");
            try fx.add_subagent_display("failed", "", "subagent: Failed fixture", "");
        }
        try fx.add_plan(.{
            .id = 1,
            .title = "Finished plan",
            .state = "done",
            .steps = &.{
                .{ .step = 1, .title = "Read", .state = "done" },
                .{ .step = 2, .title = "Change", .state = "done" },
                .{ .step = 3, .title = "Check", .state = "done" },
            },
        });
    }

    fn subagent_review_nest(fx: *Fixture, _: []const u8) Error!void {
        try builders.sidebar_dots(fx, "sidebar_dots");
        // Top-level rows newest-first (other, then doorbell), reviews oldest-first under doorbell.
        // The host resolves "doorbell-rereview" to target "yw_d".
        try fx.add_subagent("aaa", .{
            .session = "yw_o",
            .state = "running",
            .name = "other",
            .agent = "subagent",
            .parent_id = "sup:aaa",
            .started_ms = 2000,
        });
        try fx.add_subagent("aaa", .{
            .session = "yw_d",
            .state = "running",
            .name = "doorbell",
            .agent = "subagent",
            .parent_id = "sup:aaa",
            .started_ms = 1000,
        });
        try fx.add_subagent("aaa", .{
            .session = "yw_r",
            .state = "running",
            .name = "doorbell-review",
            .of = "yw_d",
            .agent = "subagent",
            .parent_id = "sup:aaa",
            .started_ms = 3000,
        });
        try fx.add_subagent("aaa", .{
            .session = "yw_rr",
            .state = "running",
            .name = "doorbell-rereview",
            .of = "yw_d",
            .agent = "subagent",
            .parent_id = "sup:aaa",
            .started_ms = 4000,
        });
        try fx.add_subagent_display("yw_d", "doorbell", "Build the doorbell", "");
        try fx.add_subagent_display("yw_o", "other", "Another job", "");
        try fx.add_subagent_display("yw_r", "doorbell-review", "Review the doorbell", "");
        try fx.add_subagent_display("yw_rr", "doorbell-rereview", "Look again at the doorbell", "");
    }

    fn subagent_spawn_hierarchy(fx: *Fixture, _: []const u8) Error!void {
        try builders.subagent_review_nest(fx, "subagent_review_nest");
        try fx.add_subagent("aaa", .{
            .session = "yw_child",
            .state = "running",
            .name = "child",
            .agent = "subagent",
            .parent_id = "yw_d",
            .depth = 1,
            .started_ms = 5000,
        });
        try fx.add_subagent("aaa", .{
            .session = "yw_grand",
            .state = "running",
            .name = "leaf",
            .agent = "subagent",
            .parent_id = "yw_child",
            .depth = 2,
            .started_ms = 6000,
        });
        try fx.add_subagent("aaa", .{
            .session = "yw_child_review",
            .state = "running",
            .name = "check",
            .of = "yw_child",
            .agent = "subagent",
            .parent_id = "yw_d",
            .depth = 2,
            .started_ms = 7000,
        });
        try fx.add_subagent_display("yw_child", "child", "Child job", "");
        try fx.add_subagent_display("yw_grand", "leaf", "Leaf job", "");
        try fx.add_subagent_display("yw_child_review", "check", "Check job", "");
    }

    fn tabs_order(fx: *Fixture, _: []const u8) Error!void {
        try fx.session("icons", "2026-11-04T09:00:00.000Z", &.{ "user", "Compare role icons" });
        try fx.set_args(&.{ "--session", "icons" });
        const specs = [_][2][]const u8{
            .{ "ui_alpha", "Alpha task that runs long" },
            .{ "ui_bravo", "Bravo task that runs long" },
            .{ "ui_charlie", "Charlie task that runs long" },
            .{ "ui_delta", "Delta task that runs long" },
        };
        for (specs, 1..) |spec, pos| {
            try fx.add_subagent("icons", .{
                .session = spec[0],
                .state = "running",
                .name = spec[0],
                .agent = "reviewer",
                .role = "reviewer",
                .parent_id = "sup:icons",
                .started_ms = @intCast(pos),
            });
            try fx.add_subagent_display(spec[0], spec[0], spec[1], "");
        }
    }

    fn tabs_scroll(fx: *Fixture, _: []const u8) Error!void {
        try fx.session("icons", "2026-11-04T09:00:00.000Z", &.{ "user", "Compare role icons" });
        try fx.set_args(&.{ "--session", "icons" });
        for (1..8) |n| {
            const id = try fx.arena.print("del_{d}", .{n});
            const title = try fx.arena.print("Task number {d} for the strip", .{n});
            try fx.add_subagent("icons", .{
                .session = id,
                .state = "running",
                .name = id,
                .agent = "reviewer",
                .role = "reviewer",
                .parent_id = "sup:icons",
                .started_ms = @intCast(n),
            });
            try fx.add_subagent_display(id, id, title, "");
        }
    }

    fn ymir_subagent_model(fx: *Fixture, _: []const u8) Error!void {
        try fx.session("main", "2026-11-02T09:00:00.000Z", &.{});
        try fx.set_args(&.{ "--session", "main" });
        try fx.add_subagent("main", .{
            .session = "yw_1",
            .state = "sleeping",
            .agent = "subagent",
            .model = "openai/gpt-5:xhigh",
            .paused = true,
            .parent_id = "sup:main",
        });
        try fx.add_subagent_display("yw_1", "", "Tune the model", "");
    }

    fn subagent_diff_source(fx: *Fixture, script: []const u8) Error!void {
        try builders.ymir_subagents(fx, "ymir_subagents");
        const wt = if (std.mem.eql(u8, script, "subagent_diff_header"))
            "/Users/someuser/projects/odin/ymir-wt/yw_911f8c8d9163ce77"
        else
            try fx.join(&.{ fx.base, "tree" });
        const patch =
            "diff --git a/subagent-only.txt b/subagent-only.txt\n" ++
            "--- a/subagent-only.txt\n" ++
            "+++ b/subagent-only.txt\n" ++
            "@@ -1 +1,2 @@\n" ++
            " base\n" ++
            "+subagent edit\n";
        try fx.add_subagent_diff(.{
            .subagent = "yw_1",
            .diff = patch,
            .worktree = wt,
            .base = "main",
        });
    }

    fn subagent_shared_diff_source(fx: *Fixture, _: []const u8) Error!void {
        const wt = try fx.join(&.{ fx.base, "tree" });
        try fx.session("main", "2026-01-01T10:00:00.000Z", &.{
            "user",  "Shared fixture Main",
            "agent", "Shared fixture ready",
        });
        try fx.add_subagent("main", .{
            .session = "yw_1",
            .state = "running",
            .agent = "researcher",
            .parent_id = "sup:main",
            .worktree = wt,
            .base = "main",
        });
        try fx.add_subagent("main", .{
            .session = "yw_3",
            .state = "running",
            .agent = "subagent",
            .parent_id = "yw_1",
            .depth = 1,
            .worktree = wt,
            .base = "main",
        });
        try fx.add_subagent_session("yw_1", "", "Survey the harness", "", AT_NOV_02, &.{
            "user",  "Survey the harness of agent",
            "agent", "Found 22 features so far",
        });
        try fx.add_subagent_session("yw_3", "", "Child of the survey", "", AT_NOV_02, &.{
            "user",  "Survey the harness of agent",
            "agent", "Found 22 features so far",
        });
        const patch =
            "diff --git a/subagent-only.txt b/subagent-only.txt\n" ++
            "--- a/subagent-only.txt\n" ++
            "+++ b/subagent-only.txt\n" ++
            "@@ -1 +1,2 @@\n" ++
            " base\n" ++
            "+subagent edit\n";
        try fx.add_subagent_diff(
            .{ .subagent = "yw_1", .diff = patch, .worktree = wt, .base = "main" },
        );
        try fx.add_subagent_diff(
            .{ .subagent = "yw_3", .diff = patch, .worktree = wt, .base = "main", .shared = true },
        );
    }

    fn subagent_stats(fx: *Fixture, script: []const u8) Error!void {
        try fx.session("ppp", "2026-11-04T09:00:00.000Z", &.{ "user", "Supervise the stats" });
        try fx.set_args(&.{ "--session", "ppp" });
        const is_repo_counts = std.mem.eql(u8, script, "subagent_repo_counts");
        const is_human = std.mem.eql(u8, script, "human_agent_cards");
        try fx.add_subagent("ppp", .{
            .session = "yw_s",
            .state = "running",
            .name = if (is_human) "entry-store-slug" else "",
            .agent = "subagent",
            .model = "claude-subscription/claude-sonnet-4-6:high",
            .usage = .{ .input = 12345, .output = 1100, .cache_read = 63655, .cost = 0.42 },
            .context_tokens = 76_000,
            .plan = 1,
            .step = 2,
            .diff_add = if (is_repo_counts) 2 else 0,
            .diff_del = 0,
            .diff_files = if (is_repo_counts) 1 else 0,
            .diff_ready = is_repo_counts,
            .worktree = if (is_repo_counts) try fx.join(&.{ fx.base, "launch" }) else "",
            .base = if (is_repo_counts) "main" else "",
            .parent_id = "sup:ppp",
            .task = if (is_human) "Protect saved entries during storage " ++
                "changes." else "Count the stats",
        });
        try fx.add_subagent("ppp", .{
            .session = "yw_t",
            .state = "running",
            .name = if (is_human) "legacy-review-slug" else "",
            .agent = if (is_human) "orchestrator" else "reviewer",
            .model = "claude-subscription/claude-haiku-4-5",
            .usage = .{ .input = 50000, .output = 3000, .cost = 1.23 },
            .context_tokens = 20_000,
            .parent_id = "sup:ppp",
            .task = "Tally the rest",
        });
        if (is_repo_counts) {
            const repo_patch =
                "diff --git a/new.txt b/new.txt\n" ++
                "new file mode 100644\n" ++
                "--- /dev/null\n" ++
                "+++ b/new.txt\n" ++
                "@@ -0,0 +1,2 @@\n" ++
                "+one\n" ++
                "+two\n";
            try fx.add_subagent_diff(.{
                .subagent = "yw_s",
                .diff = repo_patch,
                .worktree = try fx.join(&.{ fx.base, "launch" }),
                .base = "main",
            });
            try fx.write("launch/new.txt", "one\ntwo\n");
        }
        if (is_human) {
            try fx.add_subagent_session("yw_s", "entry-store-slug", "Keep entry storage " ++
                "reliable", "Preserve saved entries when storage changes.", AT_NOV_04, &.{
                "user",  "Count the stats",
                "agent", "Counting now",
            });
            try fx.add_subagent_session("yw_t", "legacy-review-slug", "", "", AT_NOV_04, &.{
                "user",  "Tally the rest",
                "agent", "Tallying now",
            });
        } else {
            try fx.add_subagent_session("yw_s", "", "subagent: Count", "", AT_NOV_04, &.{
                "user",  "Count the stats",
                "agent", "Counting now",
            });
            try fx.add_subagent_session("yw_t", "", "reviewer: Tally", "", AT_NOV_04, &.{
                "user",  "Tally the rest",
                "agent", "Tallying now",
            });
        }
    }

    fn subagent_plan_suite(fx: *Fixture, script: []const u8) Error!void {
        const is_detail = std.mem.eql(u8, script, "subagent_detail") or
            std.mem.eql(u8, script, "subagent_missing_cards");
        const is_own = std.mem.eql(u8, script, "subagent_own_plan_button");
        const is_task_page = std.mem.eql(u8, script, "subagent_plan_task_page");

        try fx.session("ppp", "2026-11-04T09:00:00.000Z", &.{ "user", "Supervise the stats" });
        try fx.set_args(&.{ "--session", "ppp" });
        const plan_id: ?i64 = if (is_own or is_task_page) null else 1;
        const step_n: ?i64 = if (is_own or is_task_page) null else 2;
        try fx.add_subagent("ppp", .{
            .session = "yw_s",
            .state = "running",
            .agent = "subagent",
            .role = "subagent",
            .model = "claude-subscription/claude-sonnet-4-6:high",
            .usage = .{ .input = 12345, .output = 1100, .cache_read = 63655, .cost = 0.42 },
            .plan = plan_id,
            .step = step_n,
            .diff_add = if (is_detail) 4 else 0,
            .diff_del = if (is_detail) 2 else 0,
            .diff_files = if (is_detail) 1 else 0,
            .diff_ready = is_detail,
            .parent_id = "sup:ppp",
            .task = "Count the stats",
        });
        try fx.add_subagent("ppp", .{
            .session = "yw_t",
            .state = "running",
            .agent = "reviewer",
            .role = "reviewer",
            .model = "claude-subscription/claude-haiku-4-5",
            .usage = .{ .input = 50000, .output = 3000, .cost = 1.23 },
            .parent_id = "sup:ppp",
            .task = "Tally the rest",
        });
        if (is_task_page) {
            try fx.add_subagent_session("yw_s", "", "subagent: Count", "", AT_NOV_04, &.{
                "user",  "Count the stats",
                "agent", "Counting now",
                "agent",
                "Chat behind popup row 0\n\nChat behind popup row 1\n\nChat behind " ++
                    "popup row 2\n\nChat behind popup row 3\n\nChat behind popup row " ++
                    "4\n\nChat behind popup row 5\n\nChat behind popup row 6\n\nChat " ++
                    "behind popup row 7\n\nChat behind popup row 8\n\nChat behind " ++
                    "popup row 9\n\nChat behind popup row 10\n\nChat behind " ++
                    "popup row 11\n\nChat behind popup row 12\n\nChat " ++
                    "behind popup row 13\n\nChat behind popup row " ++
                    "14\n\nChat behind popup row 15\n\nChat behind " ++
                    "popup row 16\n\nChat behind popup row " ++
                    "17\n\nChat behind popup row 18\n\nChat " ++
                    "behind popup row 19",
            });
        } else if (is_detail) {
            const p_write =
                "--- /dev/null\n" ++
                "+++ b/src/detail.odin\n" ++
                "@@ -0,0 +1,2 @@\n" ++
                "+one\n" ++
                "+two\n";
            const p_edit =
                "--- a/src/other.odin\n" ++
                "+++ b/src/other.odin\n" ++
                "@@ -1 +1 @@\n" ++
                "-old\n" ++
                "+new\n";
            const p_rev =
                "--- a/src/other.odin\n" ++
                "+++ b/src/other.odin\n" ++
                "@@ -1 +1 @@\n" ++
                "-new\n" ++
                "+old\n";
            try fx.add_subagent_session_with_patches(
                "yw_s",
                "",
                "subagent: Count",
                "",
                "2026-11-04T10:00:00.000Z",
                &.{
                    "user",  "Count the stats",
                    "agent", "Counting now",
                },
                &.{
                    .{ .tool = "write", .path = "src/detail.odin", .patch = p_write },
                    .{ .tool = "edit", .path = "src/other.odin", .patch = p_edit },
                    .{ .tool = "edit", .path = "src/other.odin", .patch = p_rev },
                },
            );
        } else {
            try fx.add_subagent_session("yw_s", "", "subagent: Count", "", AT_NOV_04, &.{
                "user",  "Count the stats",
                "agent", "Counting now",
            });
        }
        try fx.add_subagent_session("yw_t", "", "reviewer: Tally", "", AT_NOV_04, &.{
            "user",  "Tally the rest",
            "agent", "Tallying now",
        });

        const p1_steps_basic = [_]HostPlanStep{
            .{ .step = 1, .title = "Read the old parser", .state = "done", .subagent = "main" },
            .{ .step = 2, .title = "Write the new lexer", .state = "active", .subagent = "yw_s" },
            .{ .step = 3, .title = "Wire it in", .state = "todo" },
        };
        const p1_steps_popup = [_]HostPlanStep{
            .{ .step = 1, .title = "Read the old parser", .state = "done", .subagent = "main" },
            .{ .step = 2, .title = "Write the new lexer", .state = "active", .subagent = null },
            .{ .step = 3, .title = "Wire it in", .state = "todo" },
            .{ .step = 4, .title = "Review popup coverage over the transcript", .state = "todo" },
            .{ .step = 5, .title = "Check scroll handling", .state = "todo" },
            .{ .step = 6, .title = "Check a smaller window", .state = "todo" },
            .{ .step = 7, .title = "Final verification", .state = "todo" },
        };
        try fx.add_plan(.{
            .id = 2,
            .title = "Current plan B",
            .state = "open",
            .steps = &.{
                .{
                    .step = 1,
                    .title = "Other current work",
                    .state = "active",
                    .subagent = "other",
                },
                .{ .step = 2, .title = "Other todo", .state = "todo" },
            },
        });
        try fx.add_plan(.{
            .id = 1,
            .title = "Subagent plan A",
            .state = "open",
            .steps = if (is_task_page) &p1_steps_popup else &p1_steps_basic,
        });
    }

    fn subagent_workflow_activity(fx: *Fixture, _: []const u8) Error!void {
        try fx.session("wf_root", "2026-11-06T09:00:00.000Z", &.{
            "user", "Check subagent workflow activity",
        });
        try fx.set_args(&.{ "--session", "wf_root" });
        try fx.add_subagent("wf_root", .{
            .session = "w_wf",
            .state = "running",
            .agent = "workflow",
            .role = "workflow",
            .activity = "tool",
            .parent_id = "sup:wf_root",
            .running_tool = .{ .call = "zig build", .since_ms = 1000 },
            .workflow = .{
                .name = "review",
                .step = 4,
                .verb = "check",
                .state = "failed",
                .reason = "the check failed",
            },
        });
        try fx.add_subagent_session("w_wf", "", "workflow: review", "", AT_NOV_04, &.{
            "user",  "Run the review workflow",
            "agent", "Running review workflow now.",
        });
    }

    fn workflow_opening_block(fx: *Fixture, _: []const u8) Error!void {
        try fx.session("wf_open_root", "2026-11-06T09:00:00.000Z", &.{
            "user", "Inspect phased workflow opening block",
        });
        try fx.set_args(&.{ "--session", "wf_open_root" });
        try fx.add_subagent("wf_open_root", .{
            .session = "w_wf_open",
            .state = "running",
            .agent = "workflow",
            .role = "workflow",
            .parent_id = "wf_open_root",
            .workflow = .{
                .name = "release-check",
                .step = 2,
                .verb = "verify",
                .state = "running",
            },
        });
        try fx.add_subagent("wf_open_root", .{
            .session = "w_build_a",
            .state = "done",
            .role = "subagent",
            .name = "Build binary",
            .phase = "Build",
            .parent_id = "w_wf_open",
            .model = "anthropic/claude-sonnet-4",
            .started_ms = 50_000,
            .ended_ms = 95_000,
            .result = "Compiled release binary",
        });
        try fx.add_subagent("wf_open_root", .{
            .session = "w_verify_a",
            .state = "running",
            .role = "reviewer",
            .name = "Verify reviewer",
            .phase = "Verify",
            .parent_id = "w_wf_open",
            .model = "openai/gpt-5.4",
            .started_ms = 100_000,
            .running_tool = .{ .call = "zig build test", .since_ms = 105_000 },
        });
        try fx.add_subagent("wf_open_root", .{
            .session = "w_verify_b",
            .state = "failed",
            .role = "subagent",
            .name = "Verify lint",
            .phase = "Verify",
            .parent_id = "w_wf_open",
            .model = "claude-haiku-4",
            .started_ms = 100_000,
            .ended_ms = 108_000,
            .@"error" = "Lint failed on line 42",
        });
        try fx.add_subagent("wf_open_root", .{
            .session = "w_notes",
            .state = "queued",
            .role = "oracle",
            .name = "Release notes",
            .parent_id = "w_wf_open",
            .task = "Draft release notes",
        });
        const wf_script =
            \\Run release workflow:
            \\```lua
            \\local s1 = run("build_step_one")
            \\local s2 = run("build_step_two")
            \\local s3 = run("verify_step_three")
            \\local s4 = run("verify_step_four")
            \\local s5 = run("verify_step_five")
            \\local s6 = run("verify_step_six")
            \\local s7 = run("step_seven_expanded_marker")
            \\return s7
            \\```
        ;
        try fx.add_subagent_session("w_wf_open", "", "workflow: release-check", "", AT_NOV_04, &.{
            "user",  wf_script,
            "agent", "Release workflow running.",
        });
        try fx.add_subagent_session("w_verify_a", "", "Verify reviewer", "", AT_NOV_04, &.{
            "user",  "Review release test suite",
            "agent", "Checking release test suite now.",
        });
    }

    fn settings_quota_migrate(fx: *Fixture, _: []const u8) Error!void {
        try fx.write("state.json", "{\"version\":1,\"settings\":{\"subagent_quota_confirm\":0}}\n");
    }
};

/// The case's themes folder; the case's HOME must be the app's HOME.
fn themes_dir(fx: *Fixture, case: []const u8) Error![]const u8 {
    const home = try fx.join(&.{ case, "home" });
    if (!std.mem.eql(u8, fx.app_home, home)) {
        return fx.die("HOME {s} is not {s}", .{ fx.app_home, home });
    }
    return fx.join(&.{ home, ".ymir", "themes" });
}

/// The `src/NAME.EXT` of a `paste file` line of a script (the pattern
/// `\npaste file (src/[%w_]+%.[%w]+)%s`), or null.
fn paste_file(source: []const u8) ?[]const u8 {
    const marker = "\npaste file src/";
    var from: usize = 0;
    while (std.mem.findPos(u8, source, from, marker)) |at| {
        from = at + 1;
        const start = at + "\npaste file ".len;
        var i = start + "src/".len;
        const name_start = i;
        while (i < source.len and common.is_word(source[i])) i += 1;
        if (i == name_start or i >= source.len or source[i] != '.') continue;
        i += 1;
        const ext_start = i;
        while (i < source.len and common.is_alnum(source[i])) i += 1;
        if (i == ext_start or i >= source.len or !common.is_space(source[i])) continue;
        return source[start..i];
    }
    return null;
}

/// Claude Code's aliases (`MODELS` of server/src/runner/claude.zig) as a JSON array.
fn claude_code_models(fx: *Fixture) Error![]const u8 {
    const a = fx.arena;
    const text = try fx.source_of("server/src/runner/claude.zig");
    const provider = between(text, "pub const PROVIDER = \"", "\";");
    const head = "pub const MODELS = [_]agent_module.Model{";
    const block = between(text, head, "\n};");
    if (provider == null or block == null) return fx.die("no MODELS in claude.zig", .{});
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '[');
    var count: u32 = 0;
    var rest = block.?;
    while (std.mem.find(u8, rest, ".id = \"")) |at| {
        rest = rest[at + ".id = \"".len ..];
        const id_end = std.mem.findScalar(u8, rest, '"') orelse break;
        const id = rest[0..id_end];
        var after = rest[id_end + 1 ..];
        if (after.len == 0 or after[0] != ',') continue;
        after = std.mem.trimStart(u8, after[1..], " \t\r\n\x0b\x0c");
        if (!std.mem.startsWith(u8, after, ".name = \"")) continue;
        after = after[".name = \"".len..];
        const name_end = std.mem.findScalar(u8, after, '"') orelse break;
        if (count > 0) try out.append(a, ',');
        count += 1;
        try out.appendSlice(a, "{\"id\":");
        try write_string(a, &out, id);
        try out.appendSlice(a, ",\"name\":");
        try write_string(a, &out, after[0..name_end]);
        try out.appendSlice(a, ",\"provider\":");
        try write_string(a, &out, provider.?);
        try out.append(a, '}');
        rest = after[name_end + 1 ..];
    }
    if (count == 0) return fx.die("no models in claude.zig MODELS", .{});
    try out.append(a, ']');
    return out.items;
}

/// The text between the first `head` and the next `tail` after it, or null.
fn between(text: []const u8, head: []const u8, tail: []const u8) ?[]const u8 {
    const at = std.mem.find(u8, text, head) orelse return null;
    const rest = text[at + head.len ..];
    const end = std.mem.find(u8, rest, tail) orelse return null;
    return rest[0..end];
}

const testing = std.testing;

// no reference test: build tool moved from tools/headless_fixture.lua;
// proof: headless-lua.txt vs headless-zig.txt
test "headless fixture: dates, a paste file and one builder per script" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("2026-01-01T10:00:00.001Z", try iso_of(
        arena,
        days_of(2026, 1, 1) * 86400000 + 10 * 3600000 + 1,
    ));
    try testing.expectEqualStrings("2025-12-31T00:00:00.000Z", try iso_of(
        arena,
        days_of(2025, 12, 31) * 86400000,
    ));
    try testing.expectEqual(null, iso_fields("2026-01-01T10:00:00Z"));
    try testing.expectEqualStrings("src/a_b.txt", paste_file("x\npaste file src/a_b.txt\n").?);
    try testing.expectEqual(null, paste_file("x\npaste file src/a.txt"));
    const all = try names(arena);
    for (all[1..], all[0 .. all.len - 1]) |name, before| {
        try testing.expect(std.mem.order(u8, before, name) == .lt);
    }
    try testing.expectEqual(.large_paste, builder_of("text_edit_basics").?);
    try testing.expectEqual(null, builder_of("no_such_script"));
}
