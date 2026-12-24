//! The client's own state: pins, hidden and listed projects, visits, layout, drafts, folds, tab
//! orders and the client settings, in one JSON file `<state dir>/state.json`. It does not draw;
//! the app owns one State and decides when to save. The settings the server owns (mode, model,
//! fallback, thinking, context, tools_mode, tools_mode_models, sandbox, codemode_stream,
//! codemode_preferred, session_start, search, auto_download) are not here: a state file that
//! holds them loads, and a save leaves them out.

const std = @import("std");
const drafts = @import("drafts.zig");
const dock = @import("../layouts/shell/dock.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const Dir = std.Io.Dir;
const assert = std.debug.assert;

/// New fields are optional and keep the version; a file of another version is moved to `.bad`.
pub const VERSION: i64 = 1;
pub const FILE = "state.json";
/// A save waits this long after the last change.
pub const SAVE_DELAY_MS: u64 = 500;
/// The longest wait between tries of a failing save.
pub const RETRY_MAX_MS: u64 = 30_000;
/// A bigger state.json is not read.
pub const MAX_BYTES: u32 = 1 << 20;
/// Visits kept; past this many the oldest go, down to 4/5 (they then read as read).
pub const LAST_VISITED_KEEP: u32 = 500;
/// The sidebar's No Project folder in `folded`.
pub const NO_PROJECT = ":no-project";

pub const DEFAULT_SIDEBAR_W: f32 = 256;
pub const DEFAULT_RIGHT_W: f32 = 540;
pub const WIDTH_MIN: f32 = 100;
pub const WIDTH_MAX: f32 = 4000;

pub const UI_SCALE_MIN: i32 = 90;
pub const UI_SCALE_MAX: i32 = 130;
pub const CODE_FONT_MIN: i32 = 10;
pub const CODE_FONT_MAX: i32 = 20;
pub const UI_FONT_MIN: i32 = 11;
pub const UI_FONT_MAX: i32 = 20;
pub const CONTRAST_MIN: i32 = 50;
pub const CONTRAST_MAX: i32 = 200;
pub const FULL_ACCESS_HIGHLIGHT_MAX: i32 = 300;
pub const FONT_NAME_MAX: u32 = 200;
pub const THEME_ID_MAX: u32 = 260;
pub const STATUS_FORMAT_MAX: u32 = 500;
pub const MIC_ID_MAX: u32 = 100;
pub const SUBAGENTS_CLEANUP_MAX: i32 = 3600;
pub const SUBAGENTS_MAX: i32 = 64;
pub const QUOTA_CONFIRM_MAX: i32 = 100;
pub const STUB_DAYS_MAX: i32 = 3650;
pub const SPACING_SCALE_MIN: i32 = 25;
pub const SPACING_SCALE_MAX: i32 = 200;
pub const SPACING_GAP_MAX: i32 = 40;
pub const SPACING_ROW_MIN: i32 = 18;
pub const SPACING_ROW_MAX: i32 = 40;
pub const SPACING_ICON_MIN: i32 = 10;
pub const SPACING_ICON_MAX: i32 = 20;

/// Bytes below are C0 control characters.
const CONTROL_END: u21 = 0x20;
const DEL: u21 = 0x7f;
const C1_LAST: u21 = 0x9f;

// The enum names are the JSON values.
pub const ChatWidth = enum(u8) { comfortable, wide, full };
pub const SendKey = enum(u8) { enter, cmd_enter };
pub const WordEditMode = enum(u8) { granular, default };
pub const NotifyMode = enum(u8) { off, flash, system };
pub const AskMode = enum(u8) { off, on, prefer };
pub const QuitSubagents = enum(u8) { ask, stop, keep };
pub const VcsMode = enum(u8) { auto, git, jj };
pub const SecurityMode = enum(u8) { read_only, ask, auto, full };
pub const SidebarSort = enum(u8) { attention, updated, manual };
pub const SidebarFilter = enum(u8) { all, running, waiting, unread };
/// Widths are logical pixels.
pub const Layout = struct {
    sidebar_w: f32 = DEFAULT_SIDEBAR_W,
    right_w: f32 = DEFAULT_RIGHT_W,
    chat_width: ChatWidth = .comfortable,
    sidebar_hidden: bool = false,
    right_hidden: bool = false,
    rail_hidden: bool = false,
};

/// The version of the "dock" object: one of another version loads the default tree. Version
/// 2 adds the floating windows ("floats"); a version 1 tree loads as it is, with none.
pub const DOCK_VERSION: i64 = 2;
pub const DOCK_VERSION_FIRST: i64 = 1;

/// The dock trees: the last one, restored at start, and the saved layouts with optional custom
/// names (defaulting to `dock.LAYOUT_NAMES`). A tree that is absent or not whole is null.
pub const Docks = struct {
    last: ?dock.Tree = null,
    saved: [dock.LAYOUTS_MAX]?dock.Tree = @splat(null),
    names: [dock.LAYOUTS_MAX]dock.LayoutName = @splat(.{}),

    pub fn name_of(docks: *const Docks, slot: usize) []const u8 {
        if (docks.names[slot].len > 0) return docks.names[slot].slice();
        return dock.LAYOUT_NAMES[slot];
    }
};

/// The vertical rhythm in logical pixels; scale (percent) multiplies every gap but subagent_row.
pub const Spacing = struct {
    scale: i32 = 100,
    message: i32 = 8,
    footer: i32 = 14,
    reply: i32 = 4,
    run: i32 = 8,
    tool_row: i32 = 2,
    notice: i32 = 3,
    queue: i32 = 12,
    subagent_row: i32 = 24,
    sidebar_icon: i32 = 14,
};

/// What a composer trigger symbol opens.
pub const TriggerAction = enum(u8) { off, files, commands, skills, bash };
pub const Trigger = struct {
    symbol: u21,
    action: TriggerAction,
};
pub const TRIGGER_ROWS = 5;
pub const TriggerTable = [TRIGGER_ROWS]Trigger;
pub const TRIGGERS_DEFAULT: TriggerTable = .{
    .{ .symbol = '@', .action = .files },
    .{ .symbol = '/', .action = .commands },
    .{ .symbol = '$', .action = .skills },
    .{ .symbol = '!', .action = .bash },
    .{ .symbol = '#', .action = .off },
};

/// The client settings, in the file's order. The strings are owned by the State (empty: not
/// allocated).
pub const Settings = struct {
    /// Independent theme ids; empty: the default theme.
    theme_ui: []const u8 = "",
    theme_code: []const u8 = "",
    /// The composer chip loses its warning colour after full_access_highlight_s.
    full_access_quiet: bool = true,
    full_access_highlight_s: i32 = 10,
    ui_scale: i32 = 100,
    code_font: i32 = 13,
    send: SendKey = .enter,
    word_edit_mode: WordEditMode = .granular,
    notify: NotifyMode = .flash,
    notify_attention_only: bool = false,
    ask: AskMode = .on,
    triggers: TriggerTable = TRIGGERS_DEFAULT,
    ui_font: i32 = 14,
    font_ui: []const u8 = "",
    font_code: []const u8 = "",
    status_seeded: bool = false,
    status_format: []const u8 = "",
    mic_enabled: bool = true,
    mic_device: u32 = 0,
    mic_model: []const u8 = "",
    mic_language: []const u8 = "",
    projects_last: bool = false,
    no_tree_sitter: bool = false,
    contrast: i32 = 100,
    diff_split: bool = false,
    diff_tree: bool = false,
    diff_no_wrap: bool = false,
    diff_show_ws: bool = false,
    diff_hide_tests: bool = false,
    images_folded: bool = false,
    wrap_lines: bool = false,
    tabs_wheel_reverse: bool = false,
    subagent_bar_bottom: bool = false,
    /// A file without the key takes the system's Reduce motion (Env).
    reduce_motion: bool = false,
    vsync_off: bool = false,
    spacing: Spacing = .{},
    subagents_max: i32 = 4,
    subagents_max_session: i32 = 4,
    subagents_extra: i32 = 4,
    quit_subagents: QuitSubagents = .ask,
    /// A subagent start asks when its plan's weekly quota is at or past this percent; 0: off.
    subagent_quota_confirm: i32 = 80,
    /// Seconds before finished subagents leave the sidebar; -1: never.
    subagents_cleanup_s: i32 = 10,
    vcs: VcsMode = .auto,
    side_active_only: bool = false,
    side_sort: SidebarSort = .updated,
    side_filter: SidebarFilter = .all,
    stub_days: i32 = 30,
    prewalk: bool = false,
    last_model: []const u8 = "",
    reopen_default: bool = false,
    update_check: bool = false,
    update_url: []const u8 = "",
    profiler_live: bool = false,
};

pub const StringList = std.ArrayList([]const u8);

/// What the host system says, read by the app before a load: the defaults that follow it.
pub const Env = struct {
    reduce_motion: bool = false,
};

pub fn defaults(env: Env) State {
    return .{ .settings = .{ .reduce_motion = env.reduce_motion } };
}

pub const State = struct {
    pinned_projects: StringList = .empty,
    pinned_sessions: StringList = .empty,
    hidden_projects: StringList = .empty,
    hidden_sessions: StringList = .empty,
    ended_sessions: StringList = .empty,
    /// The projects the sidebar lists, in this order; empty: every project.
    projects: StringList = .empty,
    hidden_status: StringList = .empty,
    /// Session file -> unix seconds of the last visit.
    last_visited: std.array_hash_map.String(i64) = .empty,
    open_sessions: StringList = .empty,
    layout: Layout = .{},
    settings: Settings = .{},
    project_modes: std.array_hash_map.String(SecurityMode) = .empty,
    project_vcs: std.array_hash_map.String(VcsMode) = .empty,
    drafts: std.ArrayList(drafts.Draft) = .empty,
    status_formats_project: std.array_hash_map.String([]const u8) = .empty,
    status_formats_model: std.array_hash_map.String([]const u8) = .empty,
    project_models: std.array_hash_map.String([]const u8) = .empty,
    session_names: std.array_hash_map.String([]const u8) = .empty,
    folded: std.array_hash_map.String(bool) = .empty,
    auto_skills: StringList = .empty,
    auto_skills_project: std.array_hash_map.String(StringList) = .empty,
    /// A tab strip's order by "<strip>|<session file>": tab ids, "*id" for a pinned one.
    tab_orders: std.array_hash_map.String(StringList) = .empty,
    docks: Docks = .{},

    pub fn deinit(state: *State, gpa: Allocator) void {
        inline for (.{
            &state.pinned_projects, &state.pinned_sessions, &state.hidden_projects,
            &state.hidden_sessions, &state.ended_sessions,  &state.projects,
            &state.hidden_status,   &state.open_sessions,   &state.auto_skills,
        }) |list| free_list(gpa, list);
        free_keys(gpa, &state.last_visited);
        free_keys(gpa, &state.project_modes);
        free_keys(gpa, &state.project_vcs);
        free_keys(gpa, &state.folded);
        inline for (.{
            &state.status_formats_project, &state.status_formats_model,
            &state.project_models,         &state.session_names,
        }) |map| {
            for (map.values()) |value| gpa.free(value);
            free_keys(gpa, map);
        }
        inline for (.{ &state.auto_skills_project, &state.tab_orders }) |map| {
            for (map.values()) |*list| free_list(gpa, list);
            free_keys(gpa, map);
        }
        for (state.drafts.items) |draft| drafts.free(gpa, draft);
        state.drafts.deinit(gpa);
        settings_free(gpa, &state.settings);
        state.* = undefined;
    }
};

pub fn free_list(gpa: Allocator, list: *StringList) void {
    for (list.items) |item| gpa.free(item);
    list.deinit(gpa);
}

fn free_keys(gpa: Allocator, map: anytype) void {
    for (map.keys()) |key| gpa.free(key);
    map.deinit(gpa);
}

fn settings_free(gpa: Allocator, settings: *Settings) void {
    const info = @typeInfo(Settings).@"struct";
    inline for (info.field_names, info.field_types) |name, F| {
        if (F == []const u8) free_string(gpa, @field(settings, name));
    }
}

fn free_string(gpa: Allocator, text: []const u8) void {
    if (text.len > 0) gpa.free(text);
}

fn dupe_string(gpa: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (text.len == 0) return "";
    return gpa.dupe(u8, text);
}

pub fn mode_name(mode: SecurityMode) []const u8 {
    return switch (mode) {
        .read_only => "read-only",
        .ask => "ask",
        .auto => "auto",
        .full => "full",
    };
}

pub fn mode_parse(name: []const u8) ?SecurityMode {
    for (std.enums.values(SecurityMode)) |mode| {
        if (std.mem.eql(u8, mode_name(mode), name)) return mode;
    }
    return null;
}

/// The mode of project cwd; null: the server's mode setting applies.
pub fn project_mode(state: *const State, cwd: []const u8) ?SecurityMode {
    return state.project_modes.get(cwd);
}

pub fn set_project_mode(
    gpa: Allocator,
    state: *State,
    cwd: []const u8,
    mode: SecurityMode,
) Allocator.Error!void {
    try put_owned_key(gpa, &state.project_modes, cwd, mode);
}

fn put_owned_key(
    gpa: Allocator,
    map: anytype,
    key: []const u8,
    value: anytype,
) Allocator.Error!void {
    if (map.getPtr(key)) |slot| {
        slot.* = value;
        return;
    }
    const owned = try gpa.dupe(u8, key);
    errdefer gpa.free(owned);
    try map.put(gpa, owned, value);
}

/// A family name is short UTF-8 without controls. It is shown and compared, never used as a path.
pub fn font_name_ok(text: []const u8) bool {
    return text.len <= FONT_NAME_MAX and plain_text(text, .no_c0);
}

/// A theme id is data, not a path: `file:` and a 255-byte name fit.
pub fn theme_id_ok(text: []const u8) bool {
    return text.len <= THEME_ID_MAX and plain_text(text, .no_c0_c1);
}

pub fn status_format_ok(text: []const u8) bool {
    return text.len <= STATUS_FORMAT_MAX and plain_text(text, .no_c0);
}

/// A speech model's folder name or a language code: no path separators.
pub fn mic_id_ok(text: []const u8) bool {
    if (text.len > MIC_ID_MAX or !plain_text(text, .no_c0)) return false;
    return std.mem.findAny(u8, text, "/\\") == null;
}

const Controls = enum { no_c0, no_c0_c1 };

fn plain_text(text: []const u8, controls: Controls) bool {
    const view = std.unicode.Utf8View.init(text) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |code| {
        if (code < CONTROL_END or code == DEL) return false;
        switch (controls) {
            .no_c0 => {},
            .no_c0_c1 => if (code >= DEL and code <= C1_LAST) return false,
        }
    }
    return true;
}

/// The status row format for project cwd running model: the project's override, else the
/// model's, else the global one ("": the built-in one).
pub fn status_format(state: *const State, cwd: []const u8, model: []const u8) []const u8 {
    if (state.status_formats_project.get(cwd)) |format| return format;
    if (state.status_formats_model.get(model)) |format| return format;
    return state.settings.status_format;
}

/// Sets the override of key to a copy of format; "" removes it.
pub fn set_status_override(
    gpa: Allocator,
    map: *std.array_hash_map.String([]const u8),
    key: []const u8,
    format: []const u8,
) Allocator.Error!void {
    if (map.getPtr(key)) |slot| {
        if (std.mem.eql(u8, slot.*, format)) return;
        if (format.len > 0) {
            const owned = try gpa.dupe(u8, format);
            gpa.free(slot.*);
            slot.* = owned;
            return;
        }
        const removed = map.fetchOrderedRemove(key).?;
        gpa.free(removed.value);
        gpa.free(removed.key);
        return;
    }
    if (key.len == 0 or format.len == 0) return;
    const owned_format = try gpa.dupe(u8, format);
    errdefer gpa.free(owned_format);
    try put_owned_key(gpa, map, key, owned_format);
}

/// Replaces the family name in dst (a font field of the settings) with a copy of name.
pub fn set_font_name(gpa: Allocator, dst: *[]const u8, name: []const u8) Allocator.Error!void {
    if (std.mem.eql(u8, dst.*, name)) return;
    const owned = try dupe_string(gpa, name);
    free_string(gpa, dst.*);
    dst.* = owned;
}

/// Puts every number of the settings in its range (a hand-edited file may hold anything); a
/// trigger table with a bad or repeated symbol is the default one.
pub fn settings_clamp(settings: *Settings) void {
    const s = settings;
    s.full_access_highlight_s = std.math.clamp(
        s.full_access_highlight_s,
        1,
        FULL_ACCESS_HIGHLIGHT_MAX,
    );
    s.subagents_cleanup_s = std.math.clamp(s.subagents_cleanup_s, -1, SUBAGENTS_CLEANUP_MAX);
    s.subagents_max = std.math.clamp(s.subagents_max, 1, SUBAGENTS_MAX);
    s.subagents_max_session = std.math.clamp(s.subagents_max_session, 1, SUBAGENTS_MAX);
    s.subagents_extra = std.math.clamp(s.subagents_extra, 0, SUBAGENTS_MAX);
    s.subagent_quota_confirm = std.math.clamp(s.subagent_quota_confirm, 0, QUOTA_CONFIRM_MAX);
    s.stub_days = std.math.clamp(s.stub_days, 0, STUB_DAYS_MAX);
    s.ui_scale = std.math.clamp(s.ui_scale, UI_SCALE_MIN, UI_SCALE_MAX);
    s.code_font = std.math.clamp(s.code_font, CODE_FONT_MIN, CODE_FONT_MAX);
    s.ui_font = std.math.clamp(s.ui_font, UI_FONT_MIN, UI_FONT_MAX);
    s.contrast = std.math.clamp(s.contrast, CONTRAST_MIN, CONTRAST_MAX);
    const spacing = &s.spacing;
    spacing.scale = std.math.clamp(spacing.scale, SPACING_SCALE_MIN, SPACING_SCALE_MAX);
    inline for (.{ "message", "footer", "reply", "run", "tool_row", "notice", "queue" }) |gap| {
        @field(spacing, gap) = std.math.clamp(@field(spacing, gap), 0, SPACING_GAP_MAX);
    }
    spacing.subagent_row = std.math.clamp(spacing.subagent_row, SPACING_ROW_MIN, SPACING_ROW_MAX);
    spacing.sidebar_icon = std.math.clamp(spacing.sidebar_icon, SPACING_ICON_MIN, SPACING_ICON_MAX);
    if (!triggers_valid(s.triggers)) s.triggers = TRIGGERS_DEFAULT;
}

/// A trigger symbol is one printable character that is not a letter, a digit or a space. Outside
/// ASCII only the controls and the spaces are known: a letter there passes.
pub fn trigger_symbol_ok(code: u21) bool {
    if (code <= ' ' or code == DEL) return false;
    if (code > 0x10FFFF or code == std.unicode.replacement_character) return false;
    if (code < 0x80) return !std.ascii.isAlphanumeric(@intCast(code));
    if (code <= C1_LAST) return false;
    return switch (code) {
        0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => false,
        else => true,
    };
}

pub fn triggers_valid(table: TriggerTable) bool {
    for (table, 0..) |row, index| {
        if (!trigger_symbol_ok(row.symbol)) return false;
        for (table[index + 1 ..]) |other| {
            if (other.symbol == row.symbol) return false;
        }
    }
    return true;
}

pub fn is_pinned(list: []const []const u8, key: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, key)) return true;
    }
    return false;
}

/// Adds a copy of key unless it is there already or empty.
pub fn add_pin(gpa: Allocator, list: *StringList, key: []const u8) Allocator.Error!void {
    if (key.len == 0 or is_pinned(list.items, key)) return;
    const owned = try gpa.dupe(u8, key);
    errdefer gpa.free(owned);
    try list.append(gpa, owned);
}

/// Pins a copy of key or unpins it; true when it is pinned now.
pub fn toggle_pin(gpa: Allocator, list: *StringList, key: []const u8) Allocator.Error!bool {
    for (list.items, 0..) |item, index| {
        if (std.mem.eql(u8, item, key)) {
            gpa.free(list.orderedRemove(index));
            return false;
        }
    }
    const owned = try gpa.dupe(u8, key);
    errdefer gpa.free(owned);
    try list.append(gpa, owned);
    return true;
}

/// Project cwd is left out of the sidebar: hidden, or not one of the listed projects; the open
/// project is always listed.
pub fn is_hidden(state: *const State, cwd: []const u8, open: []const u8) bool {
    if (std.mem.eql(u8, cwd, open)) return false;
    if (is_pinned(state.hidden_projects.items, cwd)) return true;
    return state.projects.items.len > 0 and !is_pinned(state.projects.items, cwd);
}

/// Hides, once, the statuses that mean nothing in the client; the settings show them again.
pub fn seed_hidden_status(gpa: Allocator, state: *State) Allocator.Error!bool {
    if (state.settings.status_seeded) return false;
    for ([_][]const u8{ "voice", "ponytail" }) |key| try add_pin(gpa, &state.hidden_status, key);
    state.settings.status_seeded = true;
    return true;
}

/// The sidebar's projects at start: a file with none starts from the pinned ones; the launch
/// folder joins.
pub fn seed_projects(gpa: Allocator, state: *State, launch_dir: []const u8) Allocator.Error!void {
    if (state.projects.items.len == 0) {
        for (state.pinned_projects.items) |project| try add_pin(gpa, &state.projects, project);
    }
    try add_project(gpa, state, launch_dir);
}

/// Lists project cwd on the sidebar: on top, or at the end with projects_last. A listed one stays.
pub fn add_project(gpa: Allocator, state: *State, cwd: []const u8) Allocator.Error!void {
    if (cwd.len == 0 or is_pinned(state.projects.items, cwd)) return;
    const owned = try gpa.dupe(u8, cwd);
    errdefer gpa.free(owned);
    const at = if (state.settings.projects_last) state.projects.items.len else 0;
    try state.projects.insert(gpa, at, owned);
}

/// Removes project cwd from the saved projects list when present.
pub fn remove_project(gpa: Allocator, state: *State, cwd: []const u8) bool {
    const index = index_of(state.projects.items, cwd) orelse return false;
    gpa.free(state.projects.orderedRemove(index));
    return true;
}

/// Moves project cwd just before project before ("" or not listed: the end); one not listed yet
/// joins. False when nothing moved.
pub fn move_project(
    gpa: Allocator,
    state: *State,
    cwd: []const u8,
    before: []const u8,
) Allocator.Error!bool {
    if (cwd.len == 0 or std.mem.eql(u8, cwd, before)) return false;
    const list = &state.projects;
    const from = index_of(list.items, cwd);
    try list.ensureUnusedCapacity(gpa, 1);
    const item = if (from) |index| list.orderedRemove(index) else try gpa.dupe(u8, cwd);
    const at = index_of(list.items, before) orelse list.items.len;
    list.insertAssumeCapacity(at, item);
    return from == null or at != from.?;
}

fn index_of(list: []const []const u8, key: []const u8) ?usize {
    for (list, 0..) |item, index| {
        if (std.mem.eql(u8, item, key)) return index;
    }
    return null;
}

/// The sidebar's order of keys (project cwds): the pinned ones, then the rest, each group by its
/// place in projects; keys not listed after those, in keys' order. The caller frees the result.
pub fn project_order(
    gpa: Allocator,
    state: *const State,
    keys: []const []const u8,
) Allocator.Error![]u32 {
    const out = try gpa.alloc(u32, keys.len);
    var count: usize = 0;
    for ([_]bool{ true, false }) |pinned| {
        const start = count;
        for (keys, 0..) |key, index| {
            if (is_pinned(state.pinned_projects.items, key) != pinned) continue;
            out[count] = @intCast(index);
            count += 1;
        }
        const Rank = struct {
            state: *const State,
            keys: []const []const u8,
            fn rank(context: @This(), index: u32) usize {
                const projects = context.state.projects.items;
                return index_of(projects, context.keys[index]) orelse projects.len;
            }
            fn less(context: @This(), a: u32, b: u32) bool {
                return context.rank(a) < context.rank(b);
            }
        };
        std.sort.insertion(u32, out[start..count], Rank{ .state = state, .keys = keys }, Rank.less);
    }
    assert(count == keys.len);
    return out;
}

pub fn mark_visited(
    gpa: Allocator,
    state: *State,
    path: []const u8,
    now_s: i64,
) Allocator.Error!void {
    try put_owned_key(gpa, &state.last_visited, path, now_s);
    const count = state.last_visited.count();
    if (count <= LAST_VISITED_KEEP) return;
    const Visit = struct { at: i64, index: u32 };
    const visits = try gpa.alloc(Visit, count);
    defer gpa.free(visits);
    for (state.last_visited.values(), 0..) |at, index| {
        visits[index] = .{ .at = at, .index = @intCast(index) };
    }
    const Order = struct {
        fn less(_: void, a: Visit, b: Visit) bool {
            return a.at < b.at;
        }
    };
    std.sort.pdq(Visit, visits, {}, Order.less);
    const drop = visits[0 .. count - LAST_VISITED_KEEP * 4 / 5];
    // Remove from the highest index down, so the lower indexes stay valid.
    const Index = struct {
        fn greater(_: void, a: Visit, b: Visit) bool {
            return a.index > b.index;
        }
    };
    std.sort.pdq(Visit, drop, {}, Index.greater);
    for (drop) |visit| {
        gpa.free(state.last_visited.keys()[visit.index]);
        state.last_visited.orderedRemoveAt(visit.index);
    }
}

/// The user folded (or unfolded) a sidebar folder: kept across restarts.
pub fn set_folded(
    gpa: Allocator,
    state: *State,
    key: []const u8,
    folded: bool,
) Allocator.Error!void {
    try put_owned_key(gpa, &state.folded, key, folded);
}

/// The file changed after its last visit. A session never opened reads as read.
pub fn unread(state: *const State, path: []const u8, mtime_s: i64) bool {
    const visited = state.last_visited.get(path) orelse return false;
    return mtime_s > visited;
}

/// The widest the timeline and composer column gets, in logical pixels
/// (src/gui/app_state.odin:326, column_width).
pub fn column_width(width: ChatWidth) f32 {
    return switch (width) {
        .comfortable => 736,
        .wide => 1152,
        .full => 1e6,
    };
}
pub fn next_width(width: ChatWidth) ChatWidth {
    return switch (width) {
        .comfortable => .wide,
        .wide => .full,
        .full => .comfortable,
    };
}

pub fn sidebar_sort_label(sort: SidebarSort) []const u8 {
    return switch (sort) {
        .attention => "Attention",
        .updated => "Updated",
        .manual => "Manual",
    };
}

pub fn next_sidebar_sort(sort: SidebarSort) SidebarSort {
    return switch (sort) {
        .updated => .attention,
        .attention => .manual,
        .manual => .updated,
    };
}

pub fn sidebar_filter_label(filter: SidebarFilter) []const u8 {
    return switch (filter) {
        .all => "All",
        .running => "Running",
        .waiting => "Waiting",
        .unread => "Unread",
    };
}

pub fn next_sidebar_filter(filter: SidebarFilter) SidebarFilter {
    return switch (filter) {
        .all => .running,
        .running => .waiting,
        .waiting => .unread,
        .unread => .all,
    };
}
pub fn jump_index(digit: u32, count: usize) ?u32 {
    if (digit < 1 or digit > 9 or digit > count) return null;
    return digit - 1;
}

/// Milliseconds until the next try after a failed save: doubles, up to RETRY_MAX_MS.
pub fn retry_delay(previous_ms: u64) u64 {
    return @min(@max(previous_ms, SAVE_DELAY_MS) * 2, RETRY_MAX_MS);
}

/// Milliseconds until a save is due (0: now); null when nothing changed.
pub fn save_wait(dirty: bool, changed_ms: u64, now_ms: u64) ?u64 {
    if (!dirty) return null;
    if (now_ms >= changed_ms + SAVE_DELAY_MS) return 0;
    return changed_ms + SAVE_DELAY_MS - now_ms;
}

/// The skills injected in the sessions of project cwd: its own list, else the global one.
pub fn auto_skills(state: *const State, cwd: []const u8) []const []const u8 {
    if (state.auto_skills_project.getPtr(cwd)) |own| return own.items;
    return state.auto_skills.items;
}

/// Turns skill name on or off in the global list (cwd "") or in project cwd's own list (made as
/// a copy of the global one on its first change).
pub fn auto_skill_set(
    gpa: Allocator,
    state: *State,
    cwd: []const u8,
    name: []const u8,
    on: bool,
) Allocator.Error!void {
    const list = if (cwd.len == 0) &state.auto_skills else list: {
        try auto_skills_own(gpa, state, cwd, true);
        break :list state.auto_skills_project.getPtr(cwd).?;
    };
    if (index_of(list.items, name)) |index| {
        if (!on) gpa.free(list.orderedRemove(index));
        return;
    }
    if (on) try add_pin(gpa, list, name);
}

/// Gives project cwd its own list (a copy of the global one) or drops it.
pub fn auto_skills_own(
    gpa: Allocator,
    state: *State,
    cwd: []const u8,
    own: bool,
) Allocator.Error!void {
    const map = &state.auto_skills_project;
    if (own == map.contains(cwd)) return;
    if (!own) {
        var removed = map.fetchOrderedRemove(cwd).?;
        gpa.free(removed.key);
        free_list(gpa, &removed.value);
        return;
    }
    var list: StringList = .empty;
    errdefer free_list(gpa, &list);
    for (state.auto_skills.items) |name| try add_pin(gpa, &list, name);
    try put_owned_key(gpa, map, cwd, list);
}

// ---- the file ---------------------------------------------------------------------------------

pub const ParseError = error{ OutOfMemory, NotState };

/// The state of a version-1 state file. Fields missing or of the wrong type keep their default;
/// a file that is not JSON, holds a repeated key, is over MAX_BYTES or has another version is
/// NotState.
pub fn parse(gpa: Allocator, data: []const u8, env: Env) ParseError!State {
    if (data.len > MAX_BYTES) return error.NotState;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const root_value = std.json.parseFromSliceLeaky(
        Value,
        scratch.allocator(),
        data,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotState,
    };
    if (root_value != .object) return error.NotState;
    const root = root_value.object;
    const version = root.get("version") orelse return error.NotState;
    if (whole(version) != VERSION) return error.NotState;

    var state = defaults(env);
    errdefer state.deinit(gpa);
    try strict_strings(gpa, root.get("pinned_projects"), &state.pinned_projects);
    try strict_strings(gpa, root.get("pinned_sessions"), &state.pinned_sessions);
    inline for (.{
        .{ "hidden_projects", &state.hidden_projects },
        .{ "hidden_sessions", &state.hidden_sessions },
        .{ "ended_sessions", &state.ended_sessions },
        .{ "projects", &state.projects },
        .{ "hidden_status", &state.hidden_status },
        .{ "open_sessions", &state.open_sessions },
        .{ "auto_skills", &state.auto_skills },
    }) |field| try lenient_strings(gpa, root.get(field[0]), field[1]);

    if (try strict_object(root.get("last_visited"))) |object| {
        for (object.keys(), object.values()) |key, value| {
            const at = whole(value) orelse return error.NotState;
            try put_owned_key(gpa, &state.last_visited, key, at);
        }
    }
    if (try strict_object(root.get("project_modes"))) |object| {
        for (object.keys(), object.values()) |key, value| {
            if (enum_of(SecurityMode, value)) |mode| {
                try put_owned_key(gpa, &state.project_modes, key, mode);
            }
        }
    }
    if (try strict_object(root.get("project_vcs"))) |object| {
        for (object.keys(), object.values()) |key, value| {
            if (enum_of(VcsMode, value)) |mode| {
                try put_owned_key(gpa, &state.project_vcs, key, mode);
            }
        }
    }
    if (try strict_object(root.get("layout"))) |object| read_layout(object, &state.layout);
    if (object_of(root.get("dock"))) |object| state.docks = read_docks(object);
    if (try strict_object(root.get("settings"))) |object| {
        try read_settings(gpa, object, &state.settings);
    }
    settings_clamp(&state.settings);

    const draft_list = object_list(root.get("drafts"));
    for (draft_list) |entry| {
        if (entry != .object) continue;
        const key = string_of(entry.object.get("key")) orelse continue;
        const text = string_of(entry.object.get("text")) orelse continue;
        const caret = whole(entry.object.get("caret") orelse continue) orelse continue;
        const at = whole(entry.object.get("at") orelse continue) orelse continue;
        _ = try drafts.load(gpa, &state, key, text, caret, at);
    }
    inline for (.{
        .{ "status_formats_project", &state.status_formats_project, true },
        .{ "status_formats_model", &state.status_formats_model, true },
        .{ "session_names", &state.session_names, false },
        .{ "project_models", &state.project_models, false },
    }) |field| if (object_of(root.get(field[0]))) |object| {
        for (object.keys(), object.values()) |key, value| {
            if (value != .string) continue;
            if (field[2] and !status_format_ok(value.string)) continue;
            try set_status_override(gpa, field[1], key, value.string);
        }
    };
    if (object_of(root.get("folded"))) |object| {
        for (object.keys(), object.values()) |key, value| {
            if (value == .bool) try set_folded(gpa, &state, key, value.bool);
        }
    }
    inline for (.{
        "auto_skills_project",
        "tab_orders",
    }) |name| if (object_of(root.get(name))) |object| {
        for (object.keys(), object.values()) |key, value| {
            if (value != .array) continue;
            var list: StringList = .empty;
            errdefer free_list(gpa, &list);
            try lenient_strings(gpa, value, &list);
            try put_owned_key(gpa, &@field(state, name), key, list);
        }
    };
    return state;
}

fn whole(value: Value) ?i64 {
    return switch (value) {
        .integer => |number| number,
        .float => |number| if (number == @trunc(number) and @abs(number) < 9.0e18)
            @intFromFloat(number)
        else
            null,
        else => null,
    };
}

/// The items of a list; anything else is no items.
fn object_list(value: ?Value) []const Value {
    const present = value orelse return &.{};
    return if (present == .array) present.array.items else &.{};
}

fn string_of(value: ?Value) ?[]const u8 {
    const present = value orelse return null;
    return if (present == .string) present.string else null;
}

fn object_of(value: ?Value) ?ObjectMap {
    const present = value orelse return null;
    return if (present == .object) present.object else null;
}

/// An object, or nothing when absent or null; any other value is not a state file.
fn strict_object(value: ?Value) error{NotState}!?ObjectMap {
    const present = value orelse return null;
    return switch (present) {
        .null => null,
        .object => |object| object,
        else => error.NotState,
    };
}

/// A name of E, or its number; anything else is no value.
fn enum_of(comptime E: type, value: Value) ?E {
    if (value == .string) return std.meta.stringToEnum(E, value.string);
    const number = whole(value) orelse return null;
    const values = std.enums.values(E);
    if (number < 0 or number >= values.len) return null;
    return values[@intCast(number)];
}

fn clamp_i32(number: i64) i32 {
    return @intCast(std.math.clamp(number, std.math.minInt(i32), std.math.maxInt(i32)));
}

/// A list of strings (absent or null: empty); anything else is not a state file.
fn strict_strings(gpa: Allocator, value: ?Value, list: *StringList) ParseError!void {
    const present = value orelse return;
    switch (present) {
        .null => {},
        .array => |array| {
            for (array.items) |item| {
                if (item != .string) return error.NotState;
                try add_pin(gpa, list, item.string);
            }
        },
        else => return error.NotState,
    }
}

/// The strings of a list; other entries, and a value that is not a list, are dropped.
fn lenient_strings(gpa: Allocator, value: ?Value, list: *StringList) Allocator.Error!void {
    const present = value orelse return;
    if (present != .array) return;
    for (present.array.items) |item| {
        if (item == .string) try add_pin(gpa, list, item.string);
    }
}

fn read_layout(object: ObjectMap, layout: *Layout) void {
    inline for (.{ "sidebar_w", "right_w" }) |name| if (object.get(name)) |value| {
        const width: ?f64 = switch (value) {
            .integer => |number| @floatFromInt(number),
            .float => |number| number,
            else => null,
        };
        if (width) |w| if (w >= WIDTH_MIN and w <= WIDTH_MAX) {
            @field(layout, name) = @floatCast(w);
        };
    };
    if (object.get("chat_width")) |value| if (enum_of(ChatWidth, value)) |width| {
        layout.chat_width = width;
    };
    inline for (.{
        "sidebar_hidden",
        "right_hidden",
        "rail_hidden",
    }) |name| if (object.get(name)) |value| {
        if (value == .bool) @field(layout, name) = value.bool;
    };
}

/// The trees of a "dock" object of DOCK_VERSION; another version, a name that is not of
/// `dock.LAYOUT_NAMES` and a tree that is not whole give no tree.
pub fn read_docks(object: ObjectMap) Docks {
    var docks: Docks = .{};
    const version = whole(object.get("version") orelse return docks) orelse return docks;
    if (version < DOCK_VERSION_FIRST or version > DOCK_VERSION) return docks;
    docks.last = read_tree(object.get("tree"), version);
    const saved = object_of(object.get("saved")) orelse return docks;
    for (saved.keys(), saved.values()) |key, value| {
        var matched = false;
        for (dock.LAYOUT_NAMES, &docks.saved, &docks.names) |name, *slot, *label| {
            if (std.mem.eql(u8, name, key)) {
                slot.* = read_tree(value, version);
                label.* = .{};
                matched = true;
                break;
            }
        }
        if (matched or key.len == 0 or key.len > dock.LAYOUT_NAME_BYTES_MAX) continue;
        const parsed = read_tree(value, version) orelse continue;
        for (&docks.saved, &docks.names) |*slot, *label| {
            if (slot.* != null) continue;
            slot.* = parsed;
            label.* = .from(key);
            break;
        }
    }
    return docks;
}

/// {"root": n, "nodes": [node or null for a free node], "floats": [window]} (floats from
/// version 2); the parents follow from the splits.
pub fn read_tree(value: ?Value, version: i64) ?dock.Tree {
    const object = object_of(value) orelse return null;
    const root = whole(object.get("root") orelse return null) orelse return null;
    const nodes = object_list(object.get("nodes"));
    if (nodes.len > dock.NODES_MAX) return null;
    if (root < 0 or root >= nodes.len) return null;
    var tree: dock.Tree = .{ .root = .at(@intCast(root)) };
    for (nodes, 0..) |node, number| tree.nodes[number] = read_node(node) orelse return null;
    if (version >= 2) {
        const floats = object_list(object.get("floats"));
        if (floats.len > dock.FLOATS_MAX) return null;
        for (floats, 0..) |float, slot| {
            tree.floats[slot] = read_float(float, nodes.len) orelse return null;
        }
    }
    for (tree.nodes, 0..) |node, number| {
        if (node != .split) continue;
        for ([_]dock.Index{ node.split.first, node.split.second }) |child| {
            tree.parents[@backingInt(child)] = .at(@intCast(number));
        }
    }
    return if (tree.valid()) tree else null;
}

/// {"root": n, "x", "y", "width", "height": logical pixels, "panel": name, "home": {"default":
/// {}} or {"join": {"anchor", "slot"}} or {"split": {"anchor", "levels", "side", "ratio"}}}.
fn read_float(value: Value, nodes_len: usize) ?dock.Float {
    const object = object_of(value) orelse return null;
    const root = whole(object.get("root") orelse return null) orelse return null;
    if (root < 0 or root >= nodes_len) return null;
    var float: dock.Float = .{ .root = .at(@intCast(root)) };
    const fields = [_][]const u8{ "x", "y", "width", "height" };
    const places = [_]*i32{ &float.rect.x, &float.rect.y, &float.rect.width, &float.rect.height };
    for (fields, places) |name, place| {
        const number = whole(object.get(name) orelse return null) orelse return null;
        place.* = std.math.cast(i32, number) orelse return null;
    }
    float.panel = enum_of(dock.Item, object.get("panel") orelse return null) orelse return null;
    const home = object_of(object.get("home")) orelse return null;
    if (home.get("default") != null) return float;
    if (object_of(home.get("join"))) |join| {
        const anchor = enum_of(dock.Item, join.get("anchor") orelse return null) orelse
            return null;
        const slot = whole(join.get("slot") orelse return null) orelse return null;
        if (slot < 0 or slot >= dock.ITEMS_MAX) return null;
        float.home = .{ .join = .{ .anchor = anchor, .slot = @intCast(slot) } };
        return float;
    }
    const split = object_of(home.get("split")) orelse return null;
    const anchor = enum_of(dock.Item, split.get("anchor") orelse return null) orelse return null;
    const levels = whole(split.get("levels") orelse return null) orelse return null;
    if (levels < 0 or levels >= dock.NODES_MAX) return null;
    const side = enum_of(dock.Side, split.get("side") orelse return null) orelse return null;
    const ratio = ratio_of(split.get("ratio") orelse return null) orelse return null;
    float.home = .{ .split = .{
        .anchor = anchor,
        .levels = @intCast(levels),
        .side = side,
        .ratio = ratio,
    } };
    return float;
}

/// A number inside (0, 1).
fn ratio_of(value: Value) ?f32 {
    const ratio: f64 = switch (value) {
        .float => |number| number,
        .integer => |number| @floatFromInt(number),
        else => return null,
    };
    if (!(ratio > 0 and ratio < 1)) return null;
    return @floatCast(ratio);
}

/// {"leaf": {"items": [names], "active": slot}} or {"split": {"axis", "ratio", "first",
/// "second"}}; null is a free node. Anything else is not a node.
fn read_node(value: Value) ?dock.Node {
    if (value == .null) return .free;
    const object = object_of(value) orelse return null;
    if (object_of(object.get("leaf"))) |leaf| {
        const items = object_list(leaf.get("items"));
        if (items.len == 0 or items.len > dock.ITEMS_MAX) return null;
        var result: dock.Leaf = .{ .len = @intCast(items.len) };
        for (items, 0..) |item, slot| {
            result.items[slot] = enum_of(dock.Item, item) orelse return null;
        }
        const active = whole(leaf.get("active") orelse return null) orelse return null;
        if (active < 0 or active >= items.len) return null;
        result.active = @intCast(active);
        return .{ .leaf = result };
    }
    const split = object_of(object.get("split")) orelse return null;
    const axis = enum_of(dock.Axis, split.get("axis") orelse return null) orelse return null;
    const ratio = ratio_of(split.get("ratio") orelse return null) orelse return null;
    var children: [2]dock.Index = undefined;
    for (&children, [_][]const u8{ "first", "second" }) |*child, name| {
        const number = whole(split.get(name) orelse return null) orelse return null;
        if (number < 0 or number >= dock.NODES_MAX) return null;
        child.* = .at(@intCast(number));
    }
    return .{ .split = .{
        .axis = axis,
        .ratio = ratio,
        .first = children[0],
        .second = children[1],
    } };
}

fn read_settings(gpa: Allocator, object: ObjectMap, settings: *Settings) Allocator.Error!void {
    const info = @typeInfo(Settings).@"struct";
    inline for (info.field_names, info.field_types) |name, F| if (object.get(name)) |value| {
        const field = &@field(settings, name);
        switch (F) {
            bool => if (value == .bool) {
                field.* = value.bool;
            },
            u32 => if (whole(value)) |number| {
                field.* = std.math.cast(u32, number) orelse 0;
            },
            i32 => if (whole(value)) |number| {
                field.* = clamp_i32(number);
            },
            []const u8 => if (value == .string and string_ok(name, value.string)) {
                field.* = try dupe_string(gpa, value.string);
            },
            Spacing => if (value == .object) read_spacing(value.object, field),
            TriggerTable => if (read_triggers(value)) |table| {
                field.* = table;
            },
            else => switch (@typeInfo(F)) {
                .@"enum" => if (enum_of(F, value)) |choice| {
                    field.* = choice;
                },
                else => @compileError("no reader for " ++ @typeName(F)),
            },
        }
    };
}

fn string_ok(comptime name: []const u8, text: []const u8) bool {
    if (comptime std.mem.startsWith(u8, name, "theme_")) return theme_id_ok(text);
    if (comptime std.mem.startsWith(u8, name, "font_")) return font_name_ok(text);
    if (comptime std.mem.startsWith(u8, name, "mic_")) return mic_id_ok(text);
    if (comptime std.mem.eql(u8, name, "status_format")) return status_format_ok(text);
    return true;
}

fn read_spacing(object: ObjectMap, spacing: *Spacing) void {
    const info = @typeInfo(Spacing).@"struct";
    inline for (info.field_names) |name| if (object.get(name)) |value| {
        if (whole(value)) |number| @field(spacing, name) = clamp_i32(number);
    };
}

/// Five {symbol: code point, action: known name} objects, else nothing (the defaults stay).
fn read_triggers(value: Value) ?TriggerTable {
    if (value != .array or value.array.items.len != TRIGGER_ROWS) return null;
    var table: TriggerTable = undefined;
    for (value.array.items, &table) |item, *row| {
        if (item != .object) return null;
        const symbol = whole(item.object.get("symbol") orelse return null) orelse return null;
        if (symbol < 0 or symbol > 0x10FFFF) return null;
        const action = string_of(item.object.get("action")) orelse return null;
        row.* = .{
            .symbol = @intCast(symbol),
            .action = std.meta.stringToEnum(TriggerAction, action) orelse return null,
        };
    }
    return table;
}

/// The JSON text of the state; the caller frees it.
pub fn marshal(gpa: Allocator, state: *const State) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    write_state(gpa, &out.writer, state) catch |err| switch (err) {
        error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
    };
    return out.toOwnedSlice();
}

fn write_state(
    gpa: Allocator,
    writer: *std.Io.Writer,
    state: *const State,
) (std.Io.Writer.Error || Allocator.Error)!void {
    var w: std.json.Stringify = .{ .writer = writer, .options = .{ .whitespace = .indent_tab } };
    try w.beginObject();
    try w.objectField("version");
    try w.write(VERSION);
    inline for (.{
        "pinned_projects", "pinned_sessions", "hidden_projects", "hidden_sessions",
        "ended_sessions",  "projects",        "hidden_status",
    }) |name| {
        try w.objectField(name);
        try w.write(@field(state, name).items);
    }
    try w.objectField("last_visited");
    try write_map(gpa, &w, &state.last_visited);
    try w.objectField("open_sessions");
    try w.write(state.open_sessions.items);
    try w.objectField("layout");
    try w.write(state.layout);
    try w.objectField("settings");
    try w.write(state.settings);
    try w.objectField("project_modes");
    try write_map(gpa, &w, &state.project_modes);
    try w.objectField("project_vcs");
    try write_map(gpa, &w, &state.project_vcs);
    try w.objectField("drafts");
    try w.write(state.drafts.items);
    inline for (.{
        "status_formats_project", "status_formats_model", "project_models",
        "session_names",          "folded",
    }) |name| {
        try w.objectField(name);
        try write_map(gpa, &w, &@field(state, name));
    }
    try w.objectField("auto_skills");
    try w.write(state.auto_skills.items);
    inline for (.{ "auto_skills_project", "tab_orders" }) |name| {
        try w.objectField(name);
        try write_map(gpa, &w, &@field(state, name));
    }
    if (docks_kept(&state.docks)) {
        try w.objectField("dock");
        try write_docks(&w, &state.docks);
    }
    try w.endObject();
}

/// A state with no dock tree leaves the "dock" object out.
pub fn docks_kept(docks: *const Docks) bool {
    if (docks.last != null) return true;
    for (docks.saved) |saved| {
        if (saved != null) return true;
    }
    return false;
}

pub fn write_docks(w: *std.json.Stringify, docks: *const Docks) std.Io.Writer.Error!void {
    try w.beginObject();
    try w.objectField("version");
    try w.write(DOCK_VERSION);
    if (docks.last) |tree| {
        try w.objectField("tree");
        try write_tree(w, &tree);
    }
    try w.objectField("saved");
    try w.beginObject();
    for (docks.saved, 0..) |saved, slot| {
        const tree = saved orelse continue;
        try w.objectField(docks.name_of(slot));
        try write_tree(w, &tree);
    }
    try w.endObject();
    try w.endObject();
}

pub fn write_tree(w: *std.json.Stringify, tree: *const dock.Tree) std.Io.Writer.Error!void {
    try w.beginObject();
    try w.objectField("root");
    try w.write(@backingInt(tree.root));
    try w.objectField("nodes");
    try w.beginArray();
    for (tree.nodes) |node| switch (node) {
        .free => try w.write(null),
        .leaf => |leaf| {
            try w.beginObject();
            try w.objectField("leaf");
            try w.beginObject();
            try w.objectField("items");
            try w.write(leaf.slice());
            try w.objectField("active");
            try w.write(leaf.active);
            try w.endObject();
            try w.endObject();
        },
        .split => |joint| {
            try w.beginObject();
            try w.objectField("split");
            try w.beginObject();
            try w.objectField("axis");
            try w.write(joint.axis);
            try w.objectField("ratio");
            try w.write(joint.ratio);
            try w.objectField("first");
            try w.write(@backingInt(joint.first));
            try w.objectField("second");
            try w.write(@backingInt(joint.second));
            try w.endObject();
            try w.endObject();
        },
    };
    try w.endArray();
    var floating = false;
    for (tree.floats) |float| floating = floating or float.root != .none;
    if (floating) {
        try w.objectField("floats");
        try w.beginArray();
        for (tree.floats) |float| {
            if (float.root != .none) try write_float(w, &float);
        }
        try w.endArray();
    }
    try w.endObject();
}

fn write_float(w: *std.json.Stringify, float: *const dock.Float) std.Io.Writer.Error!void {
    try w.beginObject();
    try w.objectField("root");
    try w.write(@backingInt(float.root));
    inline for (.{ "x", "y", "width", "height" }) |name| {
        try w.objectField(name);
        try w.write(@field(float.rect, name));
    }
    try w.objectField("panel");
    try w.write(float.panel);
    try w.objectField("home");
    try w.beginObject();
    switch (float.home) {
        .default => {
            try w.objectField("default");
            try w.beginObject();
            try w.endObject();
        },
        .join => |at| {
            try w.objectField("join");
            try w.beginObject();
            try w.objectField("anchor");
            try w.write(at.anchor);
            try w.objectField("slot");
            try w.write(at.slot);
            try w.endObject();
        },
        .split => |at| {
            try w.objectField("split");
            try w.beginObject();
            try w.objectField("anchor");
            try w.write(at.anchor);
            try w.objectField("levels");
            try w.write(at.levels);
            try w.objectField("side");
            try w.write(at.side);
            try w.objectField("ratio");
            try w.write(at.ratio);
            try w.endObject();
        },
    }
    try w.endObject();
    try w.endObject();
}

/// An object with the keys sorted, so a save of the same state gives the same bytes.
fn write_map(
    gpa: Allocator,
    w: *std.json.Stringify,
    map: anytype,
) (std.Io.Writer.Error || Allocator.Error)!void {
    const keys = map.keys();
    const order = try gpa.alloc(u32, keys.len);
    defer gpa.free(order);
    for (order, 0..) |*slot, index| slot.* = @intCast(index);
    const Order = struct {
        fn less(names: []const []const u8, a: u32, b: u32) bool {
            return std.mem.lessThan(u8, names[a], names[b]);
        }
    };
    std.sort.pdq(u32, order, keys, Order.less);
    try w.beginObject();
    for (order) |index| {
        try w.objectField(keys[index]);
        const value = map.values()[index];
        if (@TypeOf(value) == StringList) try w.write(value.items) else try w.write(value);
    }
    try w.endObject();
}

pub const SaveError = error{ OutOfMemory, CannotSave, CannotReplace };

/// Reads `<dir_path>/state.json` under parent. Missing or unreadable: the defaults; a file that
/// is not a state file (or over MAX_BYTES) is moved to `state.json.bad` for the user.
pub fn load(
    gpa: Allocator,
    io: std.Io,
    parent: Dir,
    dir_path: []const u8,
    env: Env,
) Allocator.Error!State {
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.mem.print(
        &path_buffer,
        "{s}/" ++ FILE,
        .{dir_path},
    ) catch return defaults(env);
    const stat = parent.statFile(io, path, .{}) catch return defaults(env);
    if (stat.size <= MAX_BYTES) {
        const data = parent.readFileAlloc(
            io,
            path,
            gpa,
            .limited(MAX_BYTES + 1),
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return defaults(env),
        };
        defer gpa.free(data);
        if (parse(gpa, data, env)) |state| return state else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotState => {},
        }
    }
    var bad_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const bad = std.mem.print(&bad_buffer, "{s}.bad", .{path}) catch return defaults(env);
    parent.rename(path, parent, bad, io) catch |err| {
        std.log.warn("state: cannot keep {s} as .bad: {t}", .{ path, err });
    };
    return defaults(env);
}

/// Each save writes its own exclusive file next to the target before it replaces the state.
pub fn save(
    gpa: Allocator,
    io: std.Io,
    parent: Dir,
    dir_path: []const u8,
    state: *const State,
) SaveError!void {
    const data = try marshal(gpa, state);
    defer gpa.free(data);
    var dir = parent.createDirPathOpen(io, dir_path, .{}) catch return error.CannotSave;
    defer dir.close(io);
    var pending = dir.createFileAtomic(
        io,
        FILE,
        .{ .replace = true },
    ) catch return error.CannotSave;
    defer pending.deinit(io);
    pending.file.writeStreamingAll(io, data) catch return error.CannotSave;
    // Best effort: some network mounts refuse fsync, and the save must still land.
    pending.file.sync(io) catch |err| std.log.debug("state: no fsync: {t}", .{err});
    pending.replace(io) catch return error.CannotReplace;
}
