//! The lists of the `/` commands and the settings navigation. The top rows (`Level.root`) are
//! the session's commands and skills (`commands/list`, a skill as `skill:NAME`) and the rows of
//! this front end: `settings`, `theme` and `grammars`. Slash suggestions use a separate catalog
//! without these navigation actions. The navigation shows the settings (`settings/schema`) and
//! their levels in a popup that takes every key. Typing filters the list of the level that shows
//! (a fuzzy match: the matched characters show in the accent color); the better match comes
//! first, and a tie keeps the list order. Up and Down move and wrap at the ends; a changed
//! filter puts the cursor on the first row. Enter on a boolean setting gives it its other value;
//! on another setting it opens its level in place: its values (a sub-list), the models, the
//! themes, or a typed value (a number in its bounds, a text). A choice closes the navigation and
//! waits in `chosen` for `settings/write` at the setting's scope. Escape goes back one level, to
//! the filter and the row it left, and closes the navigation at its first level. The breadcrumb
//! names the level (`Settings › mode`); each setting row shows its value in force. The theme
//! under the cursor shows at once (`preview`); Escape from the themes ends the preview.

const std = @import("std");
const titan = @import("titan");
const ymir_client = @import("ymir_client");
const status_file = @import("../status/status.zig");
const settings_index = @import("../../pages/settings/settings_index.zig");
const Catalog = settings_index.Catalog;
const Page = settings_index.Page;
const schema_file = @import("../../pages/settings/schema.zig");
const SessionSearch = @import("../../state/SessionSearch.zig");
const model_tools = @import("../../state/model_tools.zig");
const markdown = titan.markdown;
const providers_file = @import("../../pages/settings/settings_providers.zig");
const App = @import("../../app.zig").App;
const sidebar = @import("../sidebar/sidebar.zig");
const HostStatus = @import("../shell/HostStatus.zig");
const client_plugins = @import("../../services/client_plugins.zig");
const frame_layout = @import("../shell/frame_layout.zig");
const dock = @import("../shell/dock.zig");

pub const wire = ymir_client.wire;
const Allocator = std.mem.Allocator;
const Context = titan.Context;
const Error = titan.context.Error || Allocator.Error;
const Status = status_file.Status;
const SETTINGS = status_file.SETTINGS;
const THINKING_SETTING = status_file.THINKING_SETTING;
const Thinking = status_file.Thinking;
const SubagentId = @import("../../pages/chat/subagents/subagent_tabs.zig").RunId;
const THEME_SETTING = status_file.THEME_SETTING;
const Schema = schema_file.Schema;
const themes = titan.themes;
const assert = std.debug.assert;
const ColorToken = titan.command.ColorToken;
const elements = titan.elements;
const Element = elements.Element;
const Window = elements.Window;
const div = elements.div;
const Gap = titan.components.Gap;
const TextLine = titan.components.TextLine;

/// The bytes of the filter (and of a typed value).
pub const FILTER_BYTES_MAX = 64;
/// The commands, skills and models one palette keeps; more do not show.
pub const ENTRIES_MAX = 512;
/// The bytes of the names and texts of the entries.
pub const STORE_BYTES_MAX = 256 * 1024;
/// A longer name or text shows its start.
pub const TEXT_BYTES_MAX = 160;
/// The rows of a level in view.
pub const ROWS_SHOWN = 10;
/// The levels under the first one: a setting's level under the settings.
pub const DEPTH_MAX = 1;
/// The rows of this front end at the top level: `settings`, `theme` and `grammars`.
pub const OWN_ROWS = 3;
/// The rows of a level: at the top the entries and the own rows; the settings; a sub-list.
pub const ROWS_MAX = ENTRIES_MAX + OWN_ROWS + schema_file.ENTRIES_MAX;
/// The prefix of a skill's name in the top rows and in the composer.
pub const SKILL_PREFIX = "skill:";
/// The prefix of a workflow's name in the top rows and in the composer.
pub const WORKFLOW_PREFIX = "workflow:";
/// The prefix of the commands of the front ends' own protocol: no row.
const INTERNAL_PREFIX = "ymir-";
pub const BREADCRUMB_BYTES_MAX = 16 + schema_file.KEY_BYTES_MAX;
pub const NOTE_BYTES_MAX = 128;

comptime {
    assert(std.enums.values(titan.themes.ThemeId).len <= ROWS_MAX);
    for (SETTINGS) |setting| assert(setting.values.len <= ROWS_MAX);
    assert(FILTER_BYTES_MAX <= std.math.maxInt(u8));
}

/// A level of rows. `root` holds the commands, the skills and the own rows: the slash menu shows
/// it. The navigation shows the others: `settings` lists the settings alone; `models`, `themes`,
/// `values` and `edit` belong to one setting (`Palette.setting`). `command` is the command
/// palette (⌘K): its Actions open the models or a Settings page.
pub const Level = enum(u8) { root, settings, models, access, themes, values, edit, command };

/// The models level's filter line when it is empty.
pub const MODEL_PLACEHOLDER = "Filter models…";
/// The heading of the command palette's rows.
pub const ACTIONS_HEADING = "Actions";
pub const SEARCH_HINT = "Search sessions (title or project) and actions";
const COMMAND_WIDTH = 560;
const COMMAND_TOP = 72;
const RECENT_MAX = 12;
/// The best matches that a search shows, of all loaded sessions.
const SESSION_SCAN_MAX = 200;

/// The filter line of the themes when it is empty.
pub const THEME_PLACEHOLDER = "Select Theme...";

pub const EntryKind = enum(u8) { command, skill, workflow, model };

pub const Span = struct {
    start: u32 = 0,
    len: u32 = 0,
};

pub const Builtin = enum { compact, btw, plan };

const descriptions = std.EnumArray(Builtin, []const u8).init(.{
    .compact = "Compress the context now (one summary of the older steps; not sent)",
    .btw = "Ask on the side, in a copy of this session (⌘N)",
    .plan = "Show the project's plan here (not sent)",
});

pub const Entry = struct {
    builtin: ?Builtin = null,
    kind: EntryKind,
    name: Span,
    detail: Span,
    /// A skill that is loaded in the session.
    on: bool = false,
    /// Model context window in tokens (0 when unknown).
    context_window: i64 = 0,
    /// User-starred favorite model in the 2-pane model picker.
    favorite: bool = false,
};

/// What the palette chose for the server.
pub const Chosen = union(enum) {
    /// `model` takes the model at this entry.
    model: u32,
    /// `model` takes the `provider/id` that the filter held (`Palette.typed`): a model that the
    /// list does not hold, such as a model of a provider whose key is set.
    typed,
    /// The setting at this index of SETTINGS takes its value at `value`.
    setting: struct { setting: u8, value: u8 },
    /// The effort band and its command palette actions write to the session.
    thinking: Thinking,
    /// The boolean setting at this index of the schema list takes `on`.
    toggle: struct { entry: u8, on: bool },
    /// The number setting at this index of the schema list takes `value`.
    number: struct { entry: u8, value: i64 },
    /// The text setting at this index of the schema list takes the typed text (`Palette.typed`).
    text: u8,
    /// The setting at this index of the schema list loses its value at `scope`: the layers
    /// below count again.
    reset: struct { entry: u8, scope: wire.WriteScope },
    /// The model setting at this index of the schema list (`model`, `fallback`) takes the
    /// model at entry `model`, at `scope`.
    model_of: struct { entry: u8, model: u32, scope: wire.WriteScope },
    /// The thinking setting at this index of the schema list takes `level`, at `scope`.
    thinking_of: struct { entry: u8, level: Thinking, scope: wire.WriteScope },
    /// Change one member of the global context object.
    context: schema_file.ContextEdit,
    model_tools: model_tools.Edit,
    sandbox: @import("../../pages/settings/SandboxView.zig").Edit,
};

/// A choice of the models level for a subagent: `subagents/set_model`.
pub const SubagentPick = struct {
    subagent: SubagentId,
    chosen: Chosen,
};

/// What a row does on Enter.
pub const Action = union(enum) {
    /// Open the settings level.
    settings,
    /// Open the themes.
    themes,
    /// Run the setting at this index of the schema list: a toggle, or its level.
    open: u8,
    /// The command or the skill at this entry goes into the composer.
    insert: u32,
    builtin: Builtin,
    chosen: Chosen,
    /// The grammar card of the project's languages.
    grammars,
    /// The command palette's "Model…": the models level, as its first level.
    models,
    /// The command palette's "Settings: PAGE": the Settings window at this page.
    page: Page,
    /// Open the standalone Usage screen.
    usage,
    toggle_changes,
    compact,
    copy_session_path,
    manage_skills,
    skills_menu,
    session: u32,
};

/// Command-palette actions wired through `Palette.take_command` without altering `Action`.
pub const CommandHook = union(enum) {
    none,
    new_session,
    new_session_in,
    toggle_left,
    maximize_panel,
    close_tab,
    previous_session,
    next_session,
    find_in_changes,
    cycle_width,
    rebuild,
    open_files,
    open_terminal,
    open_workflows,
    settings_about,
    save_layout,
    reset_layout,
    /// The slot of `dock.LAYOUT_NAMES`.
    load_layout: u8,
    delete_layout: u8,
};

/// Client-plugin palette actions wired through `Palette.take_plugin_command`.
pub const PluginCommandHook = union(enum) {
    none,
    reload,
    inspect,
    invoke: u16,
};

const LOAD_LAYOUT_LABELS = layout_labels("Load layout: ");
const DELETE_LAYOUT_LABELS = layout_labels("Delete layout: ");

fn layout_labels(comptime verb: []const u8) [dock.LAYOUTS_MAX][]const u8 {
    var labels: [dock.LAYOUTS_MAX][]const u8 = undefined;
    for (&labels, dock.LAYOUT_NAMES) |*label, name| label.* = verb ++ name;
    return labels;
}

/// Save layout, Reset layout, and a Load and a Delete row per saved layout, from `count` on
/// while the buffer has room; returns the new count.
fn layout_rows(palette: *const Palette, buffer: *[ROWS_MAX]Row, count: usize) usize {
    var next = count;
    for ([_]Row{
        .{ .label = "Save layout", .action = .settings, .command_hook = .save_layout },
        .{ .label = "Reset layout", .action = .settings, .command_hook = .reset_layout },
    }) |row| {
        if (next >= buffer.len) return next;
        buffer[next] = row;
        next += 1;
    }
    for (0..dock.LAYOUTS_MAX) |slot| {
        if (!palette.layouts_saved.isSet(slot)) continue;
        const number: u8 = @intCast(slot);
        for ([_]Row{
            .{
                .label = palette.load_layout_label(slot),
                .action = .settings,
                .command_hook = .{ .load_layout = number },
            },
            .{
                .label = palette.delete_layout_label(slot),
                .action = .settings,
                .command_hook = .{ .delete_layout = number },
            },
        }) |row| {
            if (next >= buffer.len) return next;
            buffer[next] = row;
            next += 1;
        }
    }
    return next;
}

pub const Row = struct {
    label: []const u8,
    detail: []const u8 = "",
    shortcut: []const u8 = "",
    /// The value in force.
    marked: bool = false,
    /// More than 0: the label shows as two texts, split at this byte, with no match marks
    /// ("Settings:" and " Models").
    split: u8 = 0,
    action: Action,
    command_hook: CommandHook = .none,
    plugin_hook: PluginCommandHook = .none,
    /// How well the filter matches the label (`match_score`): the higher first.
    score: i32 = 0,
};

/// A `settings/write` of a choice.
pub const Write = struct {
    key: []const u8,
    value: wire.Value,
    scope: wire.WriteScope,
};

/// A level the palette left, to come back to on Escape.
const Frame = struct {
    level: Level,
    setting: u8,
    cursor: u32,
    filter_bytes: [FILTER_BYTES_MAX]u8,
    filter_len: u8,
};

pub const Palette = struct {
    /// The navigation shows.
    shown: bool = false,
    from_footer: bool = false,
    command_focus: bool = false,
    command_reveal: bool = false,
    level: Level = .settings,
    workspace_actions_only: bool = false,
    can_copy_session_path: bool = false,
    can_install_skills: bool = false,
    pending_command: CommandHook = .none,
    /// The slots that hold a saved layout: each has a Load and a Delete row.
    layouts_saved: std.bit_set.Static(dock.LAYOUTS_MAX) = .empty,
    layout_load_buf: [dock.LAYOUTS_MAX][13 + dock.LAYOUT_NAME_BYTES_MAX]u8 = @splat(@splat(0)),
    layout_load_len: [dock.LAYOUTS_MAX]u8 = @splat(0),
    layout_delete_buf: [dock.LAYOUTS_MAX][15 + dock.LAYOUT_NAME_BYTES_MAX]u8 = @splat(@splat(0)),
    layout_delete_len: [dock.LAYOUTS_MAX]u8 = @splat(0),
    pending_plugin: PluginCommandHook = .none,
    plugin_commands: client_plugins.PaletteCatalog = .{},
    /// The index in `schema` of the setting whose level shows.
    setting: u8 = 0,
    /// The levels above the one that shows, the top first.
    stack: [DEPTH_MAX]Frame = undefined,
    depth: u8 = 0,
    filter_bytes: [FILTER_BYTES_MAX]u8 = undefined,
    filter_len: u8 = 0,
    model_filter_bytes: [FILTER_BYTES_MAX]u8 = undefined,
    model_filter_len: u8 = 0,
    /// Active filter tab in the 2-pane model picker.
    model_provider_kind: enum(u8) { all, pinned, provider } = .all,
    model_provider_bytes: [64]u8 = @splat(0),
    model_provider_len: u8 = 0,
    /// Pinned favorite model identifiers (`provider/id`), preserved across `fill()` refreshes.
    favorite_names: [FAVORITES_MAX][FAV_NAME_BYTES_MAX]u8 = @splat(@splat(0)),
    favorite_lens: [FAVORITES_MAX]u8 = @splat(0),
    favorite_count: u8 = 0,
    /// A model was picked since the models level opened: its close keeps no filter.
    model_picked: bool = false,
    /// Pending model name chosen in this open models picker (before host ack updates `status`).
    picked_model_bytes: [FAV_NAME_BYTES_MAX]u8 = @splat(0),
    picked_model_len: u8 = 0,
    /// Initialize `cursor` to the active model row when opening with an empty filter.
    model_cursor_init: bool = false,
    model_offset: f32 = 0,
    model_reveal: bool = true,
    /// The pixel model filter puts its caret at the end of the kept text in its next frame.
    model_caret_end: bool = false,
    filter_all: bool = false,
    cursor: u32 = 0,
    /// The mode menu opens without a selected row. Pointer movement and keys share this pick.
    access_selection: ?status_file.Mode = null,
    access_targets: std.EnumArray(status_file.Mode, titan.Id) = .initFill(.none),
    access_layer: titan.layer.Layer = .page,
    /// The lists of the open session came.
    loaded: bool = false,
    /// The model picker's card in the last frame: a press outside it closes the picker.
    model_card: titan.Id = .none,
    /// The subagent whose model the models level picks (a subagent's "Change model…"); null: the
    /// session's model. Each other open of the models level clears it.
    subagent_target: ?SubagentId = null,
    /// The host's state: the models level says why no list comes.
    host: HostStatus.State = .hidden,
    /// The skills are top rows (`skill:NAME`); false in the window, whose skills menu lists
    /// them.
    skill_rows: bool = true,
    entries: std.ArrayList(Entry) = .empty,
    store: std.ArrayList(u8) = .empty,
    /// The settings the palette lists, with their values in force.
    schema: Schema = schema_file.KNOWN,
    catalog: Catalog = known_catalog,
    schema_revision: u32 = 0,
    /// The filter of the last `typed` or `text` choice.
    typed_bytes: [FILTER_BYTES_MAX]u8 = undefined,
    typed_len: u8 = 0,
    /// Why the typed value was refused; empty: no note.
    note_bytes: [NOTE_BYTES_MAX]u8 = undefined,
    note_len: u8 = 0,
    /// The Providers page of Settings.
    providers: providers_file.Providers = .{},
    model_tools: model_tools.Settings = .{},

    pub fn set_layout_name(palette: *Palette, slot: usize, name: []const u8) void {
        const load_prefix = "Load layout: ";
        const delete_prefix = "Delete layout: ";
        const n = @min(name.len, dock.LAYOUT_NAME_BYTES_MAX);
        @memcpy(palette.layout_load_buf[slot][0..load_prefix.len], load_prefix);
        @memcpy(palette.layout_load_buf[slot][load_prefix.len..][0..n], name[0..n]);
        palette.layout_load_len[slot] = @intCast(load_prefix.len + n);
        @memcpy(palette.layout_delete_buf[slot][0..delete_prefix.len], delete_prefix);
        @memcpy(palette.layout_delete_buf[slot][delete_prefix.len..][0..n], name[0..n]);
        palette.layout_delete_len[slot] = @intCast(delete_prefix.len + n);
    }

    pub fn load_layout_label(palette: *const Palette, slot: usize) []const u8 {
        const len = palette.layout_load_len[slot];
        if (len > 0) return palette.layout_load_buf[slot][0..len];
        return LOAD_LAYOUT_LABELS[slot];
    }

    pub fn delete_layout_label(palette: *const Palette, slot: usize) []const u8 {
        const len = palette.layout_delete_len[slot];
        if (len > 0) return palette.layout_delete_buf[slot][0..len];
        return DELETE_LAYOUT_LABELS[slot];
    }

    pub fn deinit(palette: *Palette, gpa: Allocator) void {
        palette.entries.deinit(gpa);
        palette.store.deinit(gpa);
        palette.plugin_commands.deinit(gpa);
        palette.* = undefined;
    }

    pub fn filter(palette: *const Palette) []const u8 {
        return palette.filter_bytes[0..palette.filter_len];
    }
    const FAVORITES_MAX = 32;
    const FAV_NAME_BYTES_MAX = 128;

    pub fn is_favorite(palette: *const Palette, name: []const u8) bool {
        if (name.len == 0 or name.len > FAV_NAME_BYTES_MAX) return false;
        for (0..palette.favorite_count) |i| {
            const len = palette.favorite_lens[i];
            if (std.mem.eql(u8, palette.favorite_names[i][0..len], name)) return true;
        }
        return false;
    }

    pub fn set_favorite(palette: *Palette, name: []const u8, pinned: bool) void {
        if (name.len == 0 or name.len > FAV_NAME_BYTES_MAX) return;
        var found: ?usize = null;
        for (0..palette.favorite_count) |i| {
            const len = palette.favorite_lens[i];
            if (std.mem.eql(u8, palette.favorite_names[i][0..len], name)) {
                found = i;
                break;
            }
        }
        if (pinned) {
            if (found == null and palette.favorite_count < FAVORITES_MAX) {
                const idx = palette.favorite_count;
                @memcpy(palette.favorite_names[idx][0..name.len], name);
                palette.favorite_lens[idx] = @intCast(name.len);
                palette.favorite_count += 1;
            }
        } else if (found) |idx| {
            const last = palette.favorite_count - 1;
            if (idx != last) {
                const last_len = palette.favorite_lens[last];
                @memcpy(
                    palette.favorite_names[idx][0..last_len],
                    palette.favorite_names[last][0..last_len],
                );
                palette.favorite_lens[idx] = last_len;
            }
            palette.favorite_lens[last] = 0;
            palette.favorite_count = last;
        }
        for (palette.entries.items) |*entry| {
            if (entry.kind != .model) continue;
            if (std.mem.eql(u8, palette.text(entry.name), name)) {
                entry.favorite = pinned;
            }
        }
    }

    pub fn toggle_favorite(palette: *Palette, name: []const u8) bool {
        const next = !palette.is_favorite(name);
        palette.set_favorite(name, next);
        return next;
    }

    pub fn typed(palette: *const Palette) []const u8 {
        return palette.typed_bytes[0..palette.typed_len];
    }

    pub fn note(palette: *const Palette) []const u8 {
        return palette.note_bytes[0..palette.note_len];
    }

    pub fn text(palette: *const Palette, span: Span) []const u8 {
        return palette.store.items[span.start..][0..span.len];
    }

    /// The navigation, at the settings.
    pub fn open_settings(palette: *Palette) void {
        palette.shown = true;
        palette.top();
    }

    /// The command palette (⌘K), at its Actions.
    pub fn open_command(palette: *Palette) void {
        palette.open_settings();
        palette.level = .command;
        palette.command_focus = true;
        palette.command_reveal = true;
    }

    pub fn take_command(palette: *Palette) CommandHook {
        const hook = palette.pending_command;
        palette.pending_command = .none;
        return hook;
    }

    pub fn take_plugin_command(palette: *Palette) PluginCommandHook {
        const hook = palette.pending_plugin;
        palette.pending_plugin = .none;
        return hook;
    }

    pub fn set_plugin_commands(
        palette: *Palette,
        gpa: Allocator,
        root_dir: []const u8,
        commands: []const client_plugins.CommandInput,
    ) client_plugins.CatalogError!void {
        try palette.plugin_commands.set(gpa, root_dir, commands);
    }

    /// What the models level says while it has no rows.
    fn models_empty(palette: *const Palette) []const u8 {
        if (palette.loaded) {
            return if (palette.has_models()) "No matching models" else NO_MODEL_TEXT;
        }
        return HostStatus.unavailable(palette.host) orelse "Loading models…";
    }

    /// Open the session's models even while the catalog is loading.
    pub fn open_models(palette: *Palette) void {
        palette.subagent_target = null;
        palette.open_settings();
        palette.level = .models;
        palette.model_picked = false;
        palette.picked_model_len = 0;
        palette.model_cursor_init = true;
        const len = palette.model_filter_len;
        @memcpy(palette.filter_bytes[0..len], palette.model_filter_bytes[0..len]);
        palette.filter_len = len;
        palette.model_caret_end = true;
    }

    /// A subagent's "Change model…": the models level picks the model of `subagent`.
    /// reference: src/gui/app_subagent_model.odin:53 (subagent_model_open).
    pub fn open_subagent_models(palette: *Palette, subagent: SubagentId) void {
        palette.open_models();
        palette.subagent_target = subagent;
    }

    /// The pick for the subagent target: a model row, the typed model, or the thinking column of
    /// the open models level. Null: the choice is the session's (`settings/write`).
    pub fn subagent_pick(palette: *const Palette, chosen: Chosen) ?SubagentPick {
        const subagent = palette.subagent_target orelse return null;
        switch (chosen) {
            .model, .typed => {},
            // The thinking column keeps the models level open; elsewhere it is the session's.
            .thinking => if (!palette.shown or palette.level != .models) return null,
            else => return null,
        }
        return .{ .subagent = subagent, .chosen = chosen };
    }

    pub const FooterMenu = enum { model, access };

    pub fn open_footer(palette: *Palette, menu: FooterMenu) void {
        switch (menu) {
            .model => palette.open_models(),
            .access => {
                palette.open_settings();
                palette.level = .access;
            },
        }
        palette.from_footer = true;
    }

    pub fn close(palette: *Palette) void {
        palette.shown = false;
        palette.providers.clear_secrets();
        palette.top();
    }

    fn top(palette: *Palette) void {
        // Leaving the models level, by a close or by ⌘K: after a pick the next open starts
        // empty; a dismissal keeps the text.
        if (palette.level == .models) {
            const len = if (palette.model_picked) 0 else palette.filter_len;
            @memcpy(palette.model_filter_bytes[0..len], palette.filter()[0..len]);
            palette.model_filter_len = len;
        }
        palette.model_provider_kind = .all;
        palette.model_provider_len = 0;
        palette.from_footer = false;
        palette.model_card = .none;
        palette.access_selection = null;
        palette.access_targets = .initFill(.none);
        palette.depth = 0;
        palette.filter_all = false;
        palette.level = .settings;
        palette.filter_len = 0;
        palette.cursor = 0;
        palette.note_len = 0;
        palette.model_offset = 0;
        palette.model_reveal = true;
        palette.picked_model_len = 0;
        palette.model_cursor_init = false;
    }

    /// Opens `level` under the one that shows; Escape comes back to this filter and row.
    fn push(palette: *Palette, level: Level, setting: u8) void {
        assert(palette.shown);
        assert(palette.depth < DEPTH_MAX);
        assert(level != .root);
        palette.stack[palette.depth] = .{
            .level = palette.level,
            .setting = palette.setting,
            .cursor = palette.cursor,
            .filter_bytes = palette.filter_bytes,
            .filter_len = palette.filter_len,
        };
        palette.depth += 1;
        palette.level = level;
        palette.setting = setting;
        palette.filter_len = 0;
        palette.cursor = 0;
        palette.note_len = 0;
        if (level == .models) palette.model_cursor_init = true;
    }

    /// Escape: back to the level above, with its filter and its row; the first level closes.
    pub fn back(palette: *Palette) void {
        if (palette.depth == 0) return palette.close();
        if (palette.level == .models) {
            palette.model_provider_kind = .all;
            palette.model_provider_len = 0;
        }
        palette.depth -= 1;
        const frame = &palette.stack[palette.depth];
        palette.level = frame.level;
        palette.setting = frame.setting;
        palette.cursor = frame.cursor;
        palette.filter_bytes = frame.filter_bytes;
        palette.filter_len = frame.filter_len;
        palette.note_len = 0;
    }

    /// The path of the level that shows: `/` at the top, `Settings`, `Settings › KEY`.
    pub fn breadcrumb(palette: *const Palette, buffer: *[BREADCRUMB_BYTES_MAX]u8) []const u8 {
        return switch (palette.level) {
            .root => "/",
            .settings => "Settings",
            .access => "Access",
            .command => "⌘K",
            .models => "Model",
            .themes, .values, .edit => {
                const key = palette.schema.entries[palette.setting].key();
                return std.mem.print(buffer, "Settings › {s}", .{key}) catch "Settings";
            },
        };
    }

    /// The themes, under the level that shows, with the cursor on the theme in force. With no
    /// navigation shown they are its first level: Escape closes it.
    pub fn open_themes(palette: *Palette, status: *const Status) void {
        const index = palette.schema.find("theme") orelse return;
        if (palette.shown) {
            palette.push(.themes, index);
        } else {
            palette.open_settings();
            palette.level = .themes;
            palette.setting = index;
        }
        var buffer: [ROWS_MAX]Row = undefined;
        for (palette.rows(status, &buffer), 0..) |row, at| {
            if (row.marked) palette.cursor = @intCast(at);
        }
    }

    /// Enter on a setting: a boolean takes its other value at once; another setting opens its
    /// level. Returns the toggle's choice, or null.
    fn open_setting(palette: *Palette, index: u8, status: *const Status) ?Action {
        assert(index < palette.schema.len);
        const entry = &palette.schema.entries[index];
        switch (entry.edit) {
            .toggle => {
                const on = if (entry.value()) |value| std.mem.eql(u8, value, "true") else false;
                return .{ .chosen = .{ .toggle = .{ .entry = index, .on = !on } } };
            },
            .choices => {
                palette.push(.values, index);
                palette.cursor = status.current[entry.known] orelse 0;
            },
            .themes => palette.open_themes(status),
            .models => palette.push(.models, index),
            .number, .text => {
                palette.push(.edit, index);
                // The value in force, to change in place.
                const value = entry.value() orelse "";
                if (value.len <= FILTER_BYTES_MAX) {
                    @memcpy(palette.filter_bytes[0..value.len], value);
                    palette.filter_len = @intCast(value.len);
                }
            },
        }
        return null;
    }

    /// Open a single field from a Settings page. No command-list frame sits under the field.
    pub fn edit_field(palette: *Palette, index: u8, status: *const Status) ?Action {
        palette.open_settings();
        const action = palette.open_setting(index, status);
        if (action != null) palette.close() else palette.depth = 0;
        return action;
    }

    /// Enter on a typed value: a number out of its bounds or a text that is not one stays, with
    /// a note; a good value closes the palette.
    fn commit_edit(palette: *Palette) ?Action {
        assert(palette.level == .edit);
        const index = palette.setting;
        const entry = &palette.schema.entries[index];
        const typed_value = std.mem.trim(u8, palette.filter(), " \t");
        switch (entry.edit) {
            .number => {
                const number = std.fmt.parseInt(i64, typed_value, 10) catch {
                    palette.set_note("{s}: {s}", .{ entry.key(), NUMBER_ABOUT });
                    return null;
                };
                if (number < schema_file.NUMBER_MIN) {
                    palette.set_note("{s}: {d} is out of bounds: {s}", .{
                        entry.key(),
                        number,
                        NUMBER_ABOUT,
                    });
                    return null;
                }
                palette.close();
                return .{ .chosen = .{ .number = .{ .entry = index, .value = number } } };
            },
            .text => {
                if (typed_value.len == 0) {
                    palette.set_note("{s}: type a value", .{entry.key()});
                    return null;
                }
                palette.keep_typed(typed_value);
                palette.close();
                return .{ .chosen = .{ .text = index } };
            },
            .toggle, .choices, .themes, .models => unreachable,
        }
    }

    fn keep_typed(palette: *Palette, bytes: []const u8) void {
        assert(bytes.len <= FILTER_BYTES_MAX);
        @memcpy(palette.typed_bytes[0..bytes.len], bytes);
        palette.typed_len = @intCast(bytes.len);
    }

    fn set_note(palette: *Palette, comptime format: []const u8, args: anytype) void {
        const written = std.mem.print(&palette.note_bytes, format, args) catch
            palette.note_bytes[0..NOTE_BYTES_MAX];
        palette.note_len = @intCast(markdown.clip_utf8(written, NOTE_BYTES_MAX).len);
    }

    /// The theme under the cursor while the themes show; null: none, the theme in force shows.
    pub fn preview(palette: *const Palette, status: *const Status) ?themes.ThemeId {
        if (!palette.shown or palette.level != .themes) return null;
        var buffer: [ROWS_MAX]Row = undefined;
        const listed = palette.rows(status, &buffer);
        if (listed.len == 0) return null;
        return switch (listed[@min(palette.cursor, listed.len - 1)].action) {
            .chosen => |chosen| switch (chosen) {
                .setting => |setting| @fromBackingInt(setting.value),
                .context, .model_tools, .sandbox => null,
                .model, .typed, .toggle, .number, .text, .reset, .model_of, .thinking => null,
                .thinking_of => null,
            },
            .settings, .themes, .open, .builtin, .insert, .grammars, .models, .page, .usage => null,
            .toggle_changes, .compact, .copy_session_path, .manage_skills => null,
            .skills_menu, .session => null,
        };
    }

    /// The lists of another session do not hold for this one.
    pub fn forget(palette: *Palette) void {
        palette.close();
        palette.loaded = false;
        palette.entries.clearRetainingCapacity();
        palette.store.clearRetainingCapacity();
        palette.schema = schema_file.KNOWN;
        palette.model_tools = .{};
        palette.catalog = known_catalog;
        palette.schema_revision +%= 1;
    }

    /// Keeps the commands, the skills, the models and the settings of the session. With no
    /// settings (a refused `settings/schema`) the known list stays. A setting's level that
    /// shows stays on its key; with no such key the top level shows.
    pub fn fill(
        palette: *Palette,
        gpa: Allocator,
        commands: wire.CommandsListResult,
        models: wire.ModelListResult,
        settings: []const wire.SettingSchema,
    ) Allocator.Error!void {
        for (palette.entries.items) |entry| {
            if (entry.kind == .model and entry.favorite) {
                palette.set_favorite(palette.text(entry.name), true);
            }
        }
        palette.entries.clearRetainingCapacity();
        palette.store.clearRetainingCapacity();
        palette.loaded = true;
        for (commands.commands) |command| {
            // The front ends' own protocol (`/ymir-mode`), not for typing.
            if (std.mem.startsWith(u8, command.name, INTERNAL_PREFIX)) continue;
            try palette.add(gpa, .command, command.name, command.description);
        }
        for (commands.skills) |skill| {
            const trimmed = std.mem.trim(u8, skill.name, " \t\r\n");
            if (trimmed.len == 0) continue;
            var name_buffer: [TEXT_BYTES_MAX]u8 = undefined;
            const name = std.mem.print(&name_buffer, SKILL_PREFIX ++ "{s}", .{trimmed}) catch
                markdown.clip_utf8(trimmed, TEXT_BYTES_MAX);
            const before = palette.entries.items.len;
            try palette.add(gpa, .skill, name, skill.description);
            if (palette.entries.items.len > before) palette.entries.items[before].on = skill.on;
        }
        for (commands.workflows) |wf| {
            const trimmed = std.mem.trim(u8, wf.name, " \t\r\n");
            if (trimmed.len == 0) continue;
            var name_buffer: [TEXT_BYTES_MAX]u8 = undefined;
            const name = std.mem.print(&name_buffer, WORKFLOW_PREFIX ++ "{s}", .{trimmed}) catch
                markdown.clip_utf8(trimmed, TEXT_BYTES_MAX);
            const detail = if (wf.description.len > 0) wf.description else wf.when;
            try palette.add(gpa, .workflow, name, detail);
        }
        for (models.models) |model| {
            var name_buffer: [TEXT_BYTES_MAX]u8 = undefined;
            const name = std.mem.print(&name_buffer, "{s}/{s}", .{ model.provider, model.id }) catch
                markdown.clip_utf8(model.id, TEXT_BYTES_MAX);
            const before = palette.entries.items.len;
            try palette.add(gpa, .model, name, model.name);
            if (palette.entries.items.len > before) {
                palette.entries.items[before].context_window = model.context_window;
                palette.entries.items[before].favorite = palette.is_favorite(name);
            }
        }
        if (settings.len == 0) return;
        var key_buffer: [schema_file.KEY_BYTES_MAX]u8 = undefined;
        const key = if (palette.setting < palette.schema.len)
            palette.schema.entries[palette.setting].key()
        else
            "";
        @memcpy(key_buffer[0..key.len], key);
        palette.schema.fill(settings);
        var default_supported = false;
        var models_supported = false;
        for (settings) |setting| {
            if (std.mem.findScalar(wire.SettingLayer, setting.scopes, .global) == null) continue;
            if (std.mem.eql(u8, setting.key, model_tools.DEFAULT_KEY)) {
                default_supported = setting.type == .string;
            } else if (std.mem.eql(u8, setting.key, model_tools.KEY)) {
                models_supported = setting.type == .object;
            }
        }
        palette.model_tools.supported = default_supported and models_supported;
        palette.catalog = Catalog.init(&palette.schema);
        palette.schema_revision +%= 1;
        switch (palette.level) {
            .root, .settings, .command, .access, .models => {},
            .themes, .values, .edit => {
                palette.setting = palette.schema.find(key_buffer[0..key.len]) orelse
                    return palette.top();
            },
        }
    }

    fn add(
        palette: *Palette,
        gpa: Allocator,
        kind: EntryKind,
        name: []const u8,
        detail: []const u8,
    ) Allocator.Error!void {
        if (palette.entries.items.len >= ENTRIES_MAX) return;
        const name_kept = markdown.clip_utf8(name, TEXT_BYTES_MAX);
        const detail_kept = markdown.clip_utf8(std.mem.trim(u8, detail, " \t\r\n"), TEXT_BYTES_MAX);
        if (palette.store.items.len + name_kept.len + detail_kept.len > STORE_BYTES_MAX) return;
        try palette.entries.ensureUnusedCapacity(gpa, 1);
        try palette.store.ensureUnusedCapacity(gpa, name_kept.len + detail_kept.len);
        palette.entries.appendAssumeCapacity(.{
            .kind = kind,
            .builtin = if (kind == .command) std.meta.stringToEnum(Builtin, name) else null,
            .name = palette.put(name_kept),
            .detail = palette.put(detail_kept),
        });
    }

    fn put(palette: *Palette, bytes: []const u8) Span {
        const start: u32 = @intCast(palette.store.items.len);
        palette.store.appendSliceAssumeCapacity(bytes);
        return .{ .start = start, .len = @intCast(bytes.len) };
    }

    /// The value a setting row shows: the theme that shows, the model, else the value in force.
    pub fn value_text(palette: *const Palette, index: u8, status: *const Status) []const u8 {
        const entry = &palette.schema.entries[index];
        return switch (entry.edit) {
            .themes => themes.preset(status.theme()).name,
            .models => if (status.model().len > 0) status.model() else "unset",
            .toggle, .choices, .number, .text => entry.value() orelse "unset",
        };
    }

    /// A row per visible setting of the schema list.
    fn setting_rows(palette: *const Palette, status: *const Status, rows_out: []Row) usize {
        assert(rows_out.len >= palette.schema.len);
        var count: usize = 0;
        for (palette.schema.slice(), 0..) |*entry, index| {
            if (settings_index.is_hidden_key(entry.key())) continue;
            rows_out[count] = .{
                .label = entry.key(),
                .detail = palette.value_text(@intCast(index), status),
                .action = .{ .open = @intCast(index) },
            };
            count += 1;
        }
        return count;
    }

    /// The rows of the level that shows, which the filter keeps, the better match first; rows
    /// of one score keep the list order.
    pub fn rows(
        palette: *const Palette,
        status: *const Status,
        buffer: *[ROWS_MAX]Row,
    ) []const Row {
        return palette.level_rows(palette.level, palette.filter(), status, buffer);
    }

    /// Command palette action rows filtered by `needle`, for external switchers.
    pub fn command_action_rows(
        palette: *const Palette,
        status: *const Status,
        needle: []const u8,
        buffer: *[ROWS_MAX]Row,
    ) []const Row {
        return palette.level_rows(.command, needle, status, buffer);
    }

    /// Dispatches a chosen command row through the palette's hook and action state.
    pub fn apply_command_row(
        palette: *Palette,
        row: Row,
        status: *const Status,
    ) ?Action {
        if (row.plugin_hook != .none) {
            palette.pending_plugin = row.plugin_hook;
            palette.close();
            return null;
        }
        if (row.command_hook != .none) {
            palette.pending_command = row.command_hook;
            palette.close();
            return null;
        }
        return palette.take(row.action, status);
    }
    pub fn top_rows(
        palette: *const Palette,
        needle: []const u8,
        status: *const Status,
        buffer: *[ROWS_MAX]Row,
    ) []const Row {
        return palette.level_rows(.root, needle, status, buffer);
    }

    pub fn slash_rows(
        palette: *const Palette,
        needle: []const u8,
        buffer: *[ROWS_MAX]Row,
    ) []const Row {
        var count: usize = 0;
        for (std.enums.values(Builtin)) |builtin| {
            buffer[count] = .{
                .label = @tagName(builtin),
                .detail = descriptions.get(builtin),
                .action = .{ .builtin = builtin },
            };
            count += 1;
        }
        for (palette.entries.items, 0..) |entry, index| {
            if (entry.kind == .model or entry.builtin != null) continue;
            if (entry.kind == .skill and !palette.skill_rows) continue;
            buffer[count] = .{
                .label = palette.text(entry.name),
                .detail = palette.text(entry.detail),
                .action = .{ .insert = @intCast(index) },
            };
            count += 1;
        }
        return ranked(buffer, count, needle);
    }

    /// The rows of the skill trigger menu (`$` anywhere or `/` mid-prompt): the session's
    /// skills by name, best match first, each inserting its entry.
    pub fn skill_trigger_rows(
        palette: *const Palette,
        needle: []const u8,
        buffer: *[ROWS_MAX]Row,
    ) []const Row {
        const query = if (std.mem.startsWith(u8, needle, SKILL_PREFIX))
            needle[SKILL_PREFIX.len..]
        else
            needle;
        var count: usize = 0;
        for (palette.entries.items, 0..) |entry, index| {
            if (entry.kind != .skill) continue;
            if (count == ROWS_MAX) break;
            const full = palette.text(entry.name);
            const label = if (std.mem.startsWith(u8, full, SKILL_PREFIX))
                full[SKILL_PREFIX.len..]
            else
                full;
            if (label.len == 0) continue;
            buffer[count] = .{
                .label = label,
                .detail = palette.text(entry.detail),
                .marked = entry.on,
                .action = .{ .insert = @intCast(index) },
            };
            count += 1;
        }
        return ranked(buffer, count, query);
    }
    /// The rows of the workflow trigger menu (`/workflow:...` at start or mid-prompt).
    pub fn workflow_trigger_rows(
        palette: *const Palette,
        needle: []const u8,
        buffer: *[ROWS_MAX]Row,
    ) []const Row {
        const query = if (std.mem.startsWith(u8, needle, WORKFLOW_PREFIX))
            needle[WORKFLOW_PREFIX.len..]
        else
            needle;
        var count: usize = 0;
        for (palette.entries.items, 0..) |entry, index| {
            if (entry.kind != .workflow) continue;
            if (count == ROWS_MAX) break;
            const full = palette.text(entry.name);
            const label = if (std.mem.startsWith(u8, full, WORKFLOW_PREFIX))
                full[WORKFLOW_PREFIX.len..]
            else
                full;
            if (label.len == 0) continue;
            buffer[count] = .{
                .label = label,
                .detail = palette.text(entry.detail),
                .action = .{ .insert = @intCast(index) },
            };
            count += 1;
        }
        return ranked(buffer, count, query);
    }

    fn level_rows(
        palette: *const Palette,
        level: Level,
        needle: []const u8,
        status: *const Status,
        buffer: *[ROWS_MAX]Row,
    ) []const Row {
        assert(needle.len <= FILTER_BYTES_MAX);
        var count: usize = 0;
        switch (level) {
            .root => {
                for (palette.entries.items, 0..) |entry, index| {
                    if (entry.kind == .model) continue;
                    if (entry.kind == .skill and !palette.skill_rows) continue;
                    buffer[count] = .{
                        .label = palette.text(entry.name),
                        .detail = palette.text(entry.detail),
                        .action = .{ .insert = @intCast(index) },
                    };
                    count += 1;
                }
                for (OWN) |own| {
                    buffer[count] = own;
                    count += 1;
                }
            },
            .settings => count = palette.setting_rows(status, buffer),
            .models => {
                const prov_filter = palette.model_provider_bytes[0..palette.model_provider_len];
                var listed = false;
                for (palette.entries.items, 0..) |entry, index| {
                    if (entry.kind != .model) continue;
                    const name = palette.text(entry.name);
                    switch (palette.model_provider_kind) {
                        .all => {},
                        .pinned => if (!entry.favorite) continue,
                        .provider => {
                            const prov, _ = std.mem.cutScalar(u8, name, '/') orelse .{ "", "" };
                            if (!std.mem.eql(u8, prov, prov_filter)) continue;
                        },
                    }
                    if (std.mem.eql(u8, name, needle)) listed = true;
                    buffer[count] = .{
                        .label = name,
                        .detail = palette.text(entry.detail),
                        .marked = std.mem.eql(u8, name, status.model()),
                        .action = .{ .chosen = .{ .model = @intCast(index) } },
                    };
                    count += 1;
                }
                return palette.model_rows(buffer, count, needle, listed);
            },
            .themes => for (std.enums.values(themes.ThemeId)) |id| {
                if (!themes.listed(id, status.host)) continue;
                const chosen: Chosen = .{
                    .setting = .{ .setting = THEME_SETTING, .value = @backingInt(id) },
                };
                buffer[count] = .{
                    .label = themes.preset(id).name,
                    .detail = themes.id_name(id),
                    .marked = id == status.theme(),
                    .action = .{ .chosen = chosen },
                };
                count += 1;
            },
            .access => {
                for (status_file.MODE_NAMES, 0..) |label, index| {
                    const value: u8 = @intCast(index);
                    const mode: status_file.Mode = @fromBackingInt(value);
                    buffer[count] = .{
                        .label = label,
                        .detail = status_file.mode_description_for(mode, status),
                        .marked = status.current[status_file.MODE_SETTING] == value,
                        .action = mode_action(mode),
                    };
                    count += 1;
                }
            },
            .values => {
                const known = palette.schema.entries[palette.setting].known;
                for (SETTINGS[known].values, 0..) |value, index| {
                    const value_index: u8 = @intCast(index);
                    const chosen: Chosen = .{
                        .setting = .{ .setting = known, .value = value_index },
                    };
                    buffer[count] = .{
                        .label = value,
                        .marked = status.current[known] == value_index,
                        .action = .{ .chosen = chosen },
                    };
                    count += 1;
                }
            },
            // The filter line is the typed value.
            .edit => return buffer[0..0],
            .command => {
                buffer[count] = .{
                    .label = "New session",
                    .shortcut = "⌘⇧N",
                    .action = .settings,
                    .command_hook = .new_session,
                };
                count += 1;
                buffer[count] = .{
                    .label = "New session in…",
                    .action = .settings,
                    .command_hook = .new_session_in,
                };
                count += 1;
                buffer[count] = .{
                    .label = "Settings",
                    .shortcut = "⌘,",
                    .action = .{ .page = .general },
                };
                count += 1;
                buffer[count] = .{
                    .label = "Toggle left panel",
                    .shortcut = "⌘B",
                    .action = .settings,
                    .command_hook = .toggle_left,
                };
                count += 1;
                count = layout_rows(palette, buffer, count);
                if (count < buffer.len) {
                    buffer[count] = .{
                        .label = client_plugins.LABEL_RELOAD,
                        .action = .settings,
                        .plugin_hook = .reload,
                    };
                    count += 1;
                }
                if (count < buffer.len) {
                    buffer[count] = .{
                        .label = client_plugins.LABEL_INSPECT,
                        .action = .settings,
                        .plugin_hook = .inspect,
                    };
                    count += 1;
                }
                for (0..palette.plugin_commands.count()) |pi| {
                    if (count >= buffer.len) break;
                    buffer[count] = .{
                        .label = palette.plugin_commands.label_at(pi),
                        .detail = palette.plugin_commands.description_at(pi),
                        .action = .settings,
                        .plugin_hook = .{ .invoke = @intCast(pi) },
                    };
                    count += 1;
                }
                if (!palette.skill_rows and count < buffer.len) {
                    buffer[count] = .{ .label = "Skills…", .action = .skills_menu };
                    count += 1;
                }
                if (palette.can_install_skills) {
                    buffer[count] = .{ .label = "Manage skills…", .action = .manage_skills };
                    count += 1;
                }
                buffer[count] = .{
                    .label = "Usage",
                    .shortcut = "⌘⇧U",
                    .action = .usage,
                };
                count += 1;
                buffer[count] = .{
                    .label = "Toggle Diff panel",
                    .shortcut = "⌘D",
                    .action = .toggle_changes,
                };
                count += 1;
                if (count < buffer.len) {
                    buffer[count] = .{
                        .label = "Maximize panel",
                        .shortcut = "⇧Esc",
                        .action = .settings,
                        .command_hook = .maximize_panel,
                    };
                    count += 1;
                }
                if (count < buffer.len) {
                    buffer[count] = .{
                        .label = "Close tab",
                        .shortcut = "⌘W",
                        .action = .settings,
                        .command_hook = .close_tab,
                    };
                    count += 1;
                }
                if (count < buffer.len) {
                    buffer[count] = .{
                        .label = "Previous session",
                        .shortcut = "⌘⇧[",
                        .action = .settings,
                        .command_hook = .previous_session,
                    };
                    count += 1;
                }
                if (count < buffer.len) {
                    buffer[count] = .{
                        .label = "Next session",
                        .shortcut = "⌘⇧]",
                        .action = .settings,
                        .command_hook = .next_session,
                    };
                    count += 1;
                }
                if (count < buffer.len) {
                    buffer[count] = .{
                        .label = "Find in changes",
                        .shortcut = "⌘F",
                        .action = .settings,
                        .command_hook = .find_in_changes,
                    };
                    count += 1;
                }
                if (count < buffer.len) {
                    buffer[count] = .{
                        .label = "Cycle width",
                        .shortcut = "⌘\\",
                        .action = .settings,
                        .command_hook = .cycle_width,
                    };
                    count += 1;
                }
                if (count < buffer.len) {
                    buffer[count] = .{
                        .label = "Rebuild",
                        .shortcut = "⌘⇧R",
                        .action = .settings,
                        .command_hook = .rebuild,
                    };
                    count += 1;
                }
                if (count < buffer.len) {
                    buffer[count] = .{
                        .label = "Open Files",
                        .shortcut = "⌘⇧E",
                        .action = .settings,
                        .command_hook = .open_files,
                    };
                    count += 1;
                }
                if (count < buffer.len) {
                    buffer[count] = .{
                        .label = "Open Terminal",
                        .shortcut = "⌃`",
                        .action = .settings,
                        .command_hook = .open_terminal,
                    };
                    count += 1;
                }
                if (count < buffer.len) {
                    buffer[count] = .{
                        .label = "Workflows Studio",
                        .action = .settings,
                        .command_hook = .open_workflows,
                    };
                    count += 1;
                }
                if (palette.can_copy_session_path) {
                    buffer[count] = .{
                        .label = "Copy session path",
                        .action = .copy_session_path,
                    };
                    count += 1;
                }
                if (!palette.workspace_actions_only) {
                    buffer[count] = .{ .label = "Compact context", .action = .compact };
                    count += 1;
                    buffer[count] = .{ .label = "Model…", .action = .models };
                    count += 1;
                    const options = status.thinking_options();
                    if (options.count() > 1) {
                        for (std.enums.values(Thinking)) |level_value| {
                            if (!options.contains(level_value)) continue;
                            buffer[count] = .{
                                .label = THINKING_ACTIONS.get(level_value),
                                .split = "Thinking level".len,
                                .marked = status.thinking_level() == level_value,
                                .action = thinking_action(level_value),
                            };
                            count += 1;
                        }
                    }
                    if (status.current[status_file.MODE_SETTING]) |current| {
                        for (std.enums.values(status_file.Mode)) |mode| {
                            const index = @backingInt(mode);
                            buffer[count] = .{
                                .label = MODE_ACTIONS.get(mode),
                                .split = "Mode:".len,
                                .marked = current == index,
                                .action = mode_action(mode),
                            };
                            count += 1;
                        }
                    }
                }
                for (std.enums.values(Page), PAGE_LABELS) |page, label| {
                    if (palette.workspace_actions_only) {
                        switch (page) {
                            .appearance, .github => {},
                            else => continue,
                        }
                    }
                    buffer[count] = .{ .label = label, .split = PAGE_SPLIT, .action = .{
                        .page = page,
                    } };
                    count += 1;
                }
                if (!palette.workspace_actions_only and count < buffer.len) {
                    buffer[count] = .{
                        .label = "Settings: About",
                        .split = PAGE_SPLIT,
                        .action = .settings,
                        .command_hook = .settings_about,
                    };
                    count += 1;
                }
            },
        }
        return if (level == .access) buffer[0..count] else ranked(buffer, count, needle);
    }

    fn model_rows(
        palette: *const Palette,
        buffer: *[ROWS_MAX]Row,
        count: usize,
        needle: []const u8,
        exact: bool,
    ) []const Row {
        var kept: usize = 0;
        for (buffer[0..count]) |row| {
            const provider = row_provider(row) orelse continue;
            const name = palette.provider_name(provider);
            if (!matches_model(row, name, needle)) continue;
            buffer[kept] = row;
            kept += 1;
        }
        // The catalog can interleave providers. Keep its order within each group.
        std.mem.sort(Row, buffer[0..kept], {}, provider_less);
        if (!exact and model_shaped(needle)) {
            buffer[kept] = .{
                .label = needle,
                .detail = "use this model",
                .action = .{ .chosen = .typed },
            };
            kept += 1;
        }
        return buffer[0..kept];
    }

    fn provider_name(palette: *const Palette, provider: []const u8) []const u8 {
        return palette.providers.name_of(provider) orelse provider_label(provider);
    }

    fn ranked(buffer: *[ROWS_MAX]Row, count: usize, needle: []const u8) []const Row {
        assert(count <= ROWS_MAX);
        var kept: usize = 0;
        var runs: [FILTER_BYTES_MAX]Span = undefined;
        for (buffer[0..count]) |row| {
            const found = fuzzy_match(row.label, needle, &runs) orelse continue;
            const score = match_score(row.label, found);
            buffer[kept] = row;
            buffer[kept].score = score;
            kept += 1;
        }
        // Stable: rows of one score keep their order. A block sort: no quadratic cost at
        // ROWS_MAX rows.
        std.mem.sort(Row, buffer[0..kept], {}, score_greater);
        return buffer[0..kept];
    }

    /// The palette's keys, before the frame's elements see them: it takes them all. Returns
    /// what Enter chose, or null.
    pub fn take_keys(palette: *Palette, ctx: *Context, status: *const Status) ?Action {
        var chosen: ?Action = null;
        for (ctx.frame_events()) |*event| {
            if (event.handled) continue;
            switch (event.data) {
                .key => |key| {
                    ctx.handle(event, @src());
                    if (chosen != null or !palette.shown) continue;
                    chosen = palette.press(ctx, key, status);
                },
                .paste => ctx.handle(event, @src()),
                .motion => |motion| {
                    if (palette.shown and palette.level == .access and chosen == null) {
                        palette.access_motion(ctx, motion.position);
                    }
                },
                else => {},
            }
        }
        return chosen;
    }

    /// The pixel model menu's keys, before the frame: the rows take Up, Down, Home, End, Enter
    /// and Escape; the filter field takes the text keys and the pointer.
    /// reference: src/gui/app_header.odin:272-280 (menu_keys before the model_filter text area)
    pub fn model_keys(palette: *Palette, ctx: *Context, status: *const Status) ?Action {
        assert(palette.level == .models);
        var chosen: ?Action = null;
        for (ctx.frame_events()) |*event| {
            if (event.handled) continue;
            const key = switch (event.data) {
                .key => |key| key,
                else => continue,
            };
            switch (key.code) {
                .up, .down, .home, .end, .enter, .escape => {},
                else => continue,
            }
            ctx.handle(event, @src());
            if (chosen != null or !palette.shown or palette.level != .models) continue;
            chosen = palette.press(ctx, key, status);
        }
        return chosen;
    }

    fn access_motion(palette: *Palette, ctx: *Context, point: titan.event.Point) void {
        var selection: ?status_file.Mode = null;
        for (std.enums.values(status_file.Mode)) |mode| {
            var target = ctx.target_of(palette.access_targets.get(mode)) orelse continue;
            // Input runs at page level, before the menu sets the context layer for drawing.
            target.layer = palette.access_layer;
            if (ctx.match_point(point, target) != .yes) continue;
            selection = mode;
            break;
        }
        if (selection != palette.access_selection) ctx.refresh(@src());
        palette.access_selection = selection;
    }

    fn access_key(palette: *Palette, key: titan.event.Key, status: *const Status) ?Action {
        const mode = palette.access_selection;
        const count = status_file.MODE_NAMES.len;
        switch (key.code) {
            .escape => palette.close(),
            .home => palette.access_selection = .read_only,
            .end => palette.access_selection = .full,
            .up, .down => {
                const up = key.code == .up;
                const index = if (mode) |current|
                    step_cursor(@backingInt(current), count, up)
                else if (up) count - 1 else 0;
                palette.access_selection = @fromBackingInt(@as(u8, @intCast(index)));
            },
            .enter => if (key.action == .press) {
                if (mode) |picked| return palette.take(mode_action(picked), status);
            },
            else => {},
        }
        return null;
    }

    fn press(
        palette: *Palette,
        ctx: *Context,
        pressed: titan.event.Key,
        status: *const Status,
    ) ?Action {
        if (palette.level == .access) return palette.access_key(pressed, status);
        const typing = !pressed.mods.ctrl and !pressed.mods.alt and !pressed.mods.super;
        const all = palette.filter_all;
        palette.filter_all = false;
        if (pressed.code == .codepoint and pressed.codepoint == 'a' and pressed.mods.is_command()) {
            palette.filter_all = palette.filter_len > 0;
            return null;
        }
        if (palette.level == .models) switch (pressed.code) {
            .up, .down, .home, .end => palette.model_reveal = true,
            .backspace, .codepoint => if (typing) {
                palette.model_offset = 0;
                palette.model_reveal = true;
            },
            else => {},
        };
        if (all and (pressed.code == .backspace or (pressed.code == .codepoint and typing))) {
            palette.filter_len = 0;
            palette.cursor = 0;
            palette.note_len = 0;
            if (pressed.code == .backspace) return null;
        }
        switch (pressed.code) {
            .escape => palette.back(),
            .up, .down, .home, .end => {
                var buffer: [ROWS_MAX]Row = undefined;
                const listed = palette.rows(status, &buffer);
                if (palette.level == .models) palette.init_model_cursor(listed);
                const count = listed.len;
                if (count == 0) return null;
                palette.cursor = switch (pressed.code) {
                    .home => 0,
                    .end => @intCast(count - 1),
                    else => step_cursor(palette.cursor, count, pressed.code == .up),
                };
            },
            .backspace => {
                palette.filter_len = drop_last_codepoint(palette.filter());
                palette.cursor = 0;
                palette.model_cursor_init = false;
                palette.note_len = 0;
            },
            .enter => {
                if (palette.level == .edit) return palette.commit_edit();
                var buffer: [ROWS_MAX]Row = undefined;
                const listed = palette.rows(status, &buffer);
                if (palette.level == .models) palette.init_model_cursor(listed);
                if (listed.len == 0) return null;
                return palette.take(listed[@min(palette.cursor, listed.len - 1)].action, status);
            },
            .codepoint => if (typing) {
                const typed_text = ctx.event_text(pressed.text);
                if (palette.filter_len + typed_text.len <= FILTER_BYTES_MAX) {
                    const room = palette.filter_bytes[palette.filter_len..];
                    @memcpy(room[0..typed_text.len], typed_text);
                    palette.filter_len += @intCast(typed_text.len);
                    palette.cursor = 0;
                    palette.model_cursor_init = false;
                    palette.note_len = 0;
                }
            },
            else => {},
        }
        return null;
    }

    /// Enter or a click on a row with `action`: a level opens in place, or the palette closes
    /// and returns what the app does.
    fn take(palette: *Palette, action: Action, status: *const Status) ?Action {
        switch (action) {
            .open => |index| {
                const toggled = palette.open_setting(index, status) orelse return null;
                palette.close();
                return toggled;
            },
            // The top rows show in the slash menu, not in the navigation.
            .settings, .themes, .builtin, .insert, .grammars => unreachable,
            .models => {
                palette.open_models();
                return null;
            },
            .skills_menu, .session => {
                palette.close();
                return action;
            },
            .page, .usage, .toggle_changes, .compact, .copy_session_path, .manage_skills => {
                palette.close();
                return action;
            },
            .chosen => |chosen| {
                if (chosen == .typed) palette.keep_typed(palette.filter());
                // The models level stays open after a model, so its thinking level follows in
                // the same picker.
                const models = palette.level == .models;
                switch (chosen) {
                    .model => |index| if (models) {
                        palette.model_picked = true;
                        if (index < palette.entries.items.len) {
                            const entry_name = palette.text(palette.entries.items[index].name);
                            palette.set_picked_model(entry_name);
                        }
                        return action;
                    },
                    .typed => if (models) {
                        palette.model_picked = true;
                        palette.set_picked_model(palette.typed());
                        return action;
                    },
                    .thinking => if (models) return action,
                    else => {},
                }
                palette.close();
                return action;
            },
        }
    }

    /// The `settings/write` of `chosen`, at the scope of its key; null: the entry is gone.
    pub fn write_of(palette: *const Palette, chosen: Chosen) ?Write {
        const schema = &palette.schema;
        switch (chosen) {
            .model => |index| {
                if (index >= palette.entries.items.len) return null;
                const name = palette.text(palette.entries.items[index].name);
                return .{
                    .key = "model",
                    .value = .{ .string = name },
                    .scope = schema.scope_of("model"),
                };
            },
            .typed => return .{
                .key = "model",
                .value = .{ .string = palette.typed() },
                .scope = schema.scope_of("model"),
            },
            .setting => |setting| {
                const entry = &SETTINGS[setting.setting];
                const scope: wire.WriteScope = if (setting.setting == THEME_SETTING)
                    .global
                else
                    schema.scope_of(entry.key);
                return .{
                    .key = entry.key,
                    .value = status_file.value_json(entry, setting.value),
                    .scope = scope,
                };
            },
            .thinking => |level| return .{
                .key = SETTINGS[THINKING_SETTING].key,
                .value = .{ .string = @tagName(level) },
                .scope = .session,
            },
            .toggle => |toggle| {
                if (toggle.entry >= schema.len) return null;
                const entry = &schema.entries[toggle.entry];
                return .{
                    .key = entry.key(),
                    .value = .{ .bool = toggle.on },
                    .scope = entry.scope,
                };
            },
            .number => |number| {
                if (number.entry >= schema.len) return null;
                const entry = &schema.entries[number.entry];
                return .{
                    .key = entry.key(),
                    .value = .{ .integer = number.value },
                    .scope = entry.scope,
                };
            },
            .text => |index| {
                if (index >= schema.len) return null;
                const entry = &schema.entries[index];
                return .{
                    .key = entry.key(),
                    .value = .{ .string = palette.typed() },
                    .scope = entry.scope,
                };
            },
            .reset => |reset| {
                if (reset.entry >= schema.len) return null;
                const entry = &schema.entries[reset.entry];
                return .{ .key = entry.key(), .value = .null, .scope = reset.scope };
            },
            .thinking_of => |pick| {
                if (pick.entry >= schema.len) return null;
                return .{
                    .key = schema.entries[pick.entry].key(),
                    .value = .{ .string = @tagName(pick.level) },
                    .scope = pick.scope,
                };
            },
            .context, .model_tools, .sandbox => return null,
            .model_of => |pick| {
                if (pick.entry >= schema.len) return null;
                if (pick.model >= palette.entries.items.len) return null;
                const entry = &schema.entries[pick.entry];
                const name = palette.text(palette.entries.items[pick.model].name);
                return .{ .key = entry.key(), .value = .{ .string = name }, .scope = pick.scope };
            },
        }
    }

    /// The lines the palette takes in the frame flow (the inline style): the filter, the rows
    /// (or the about line of a typed value), the note, the hint and the border.
    pub fn frame_lines(palette: *const Palette, status: *const Status) u16 {
        var buffer: [ROWS_MAX]Row = undefined;
        const count = palette.rows(status, &buffer).len;
        const body: usize = if (palette.level == .edit) 1 else @max(1, @min(count, ROWS_SHOWN));
        const note_lines: usize = if (palette.note_len > 0) 1 else 0;
        const heading: usize = if (palette.level == .command and count > 0) 1 else 0;
        const band: usize = if (palette.level == .models and
            status.thinking_options().count() > 0) 2 else 0;
        return @intCast(body + note_lines + heading + band + 4);
    }

    /// The pixel picker is a menu anchored to the footer's model chip, even from Cmd+K.
    pub fn draw_model_popup(palette: *Palette, ctx: *Context, status: *const Status) Error!?Action {
        assert(palette.level == .models);
        assert(ctx.metrics.unit == .pixel);
        const anchor = ctx.find_tag("model") orelse ctx.find_tag("composer_area");
        const chip = ctx.box_of(anchor orelse return null) orelse return null;
        const scale = ctx.metrics.line / 20;
        const window = ctx.metrics.size;
        const sem = titan.themes.tokens_of(&ctx.options.theme);
        const edge = 8 * scale;
        const gap = 4 * scale;
        const pad = 6 * scale;
        const row_height = 32 * scale;
        const head_height = 24 * scale;
        const prov_bar_height: f32 = if (palette.total_model_count() > 0)
            ctx.metrics.px(30, 0)
        else
            0;
        const foot_height: f32 = ctx.metrics.px(26, 0);
        const row_gap = ctx.metrics.gap(.menu_row_gap);
        var buffer: [ROWS_MAX]Row = undefined;
        const rows_now = palette.rows(status, &buffer);
        palette.init_model_cursor(rows_now);
        palette.cursor = @min(palette.cursor, @as(u32, @intCast(rows_now.len -| 1)));
        const list = model_list_size(rows_now, palette.cursor, row_height, head_height, row_gap);
        const highlighted: ?Row = if (rows_now.len > 0) rows_now[palette.cursor] else null;
        var title_buffer: [status_file.THINKING_LABEL_BYTES_MAX]u8 = undefined;
        const column: ThinkingColumn = .init(
            ctx,
            status,
            palette,
            highlighted,
            scale,
            &title_buffer,
        );
        const left_base: f32 = if (column.visible())
            ctx.metrics.px(408, 0)
        else
            ctx.metrics.px(420, 0);
        const width = @min(left_base + column.outer_width(ctx), window.width - 2 * edge);
        const chrome = 2 * pad + 40 * scale + prov_bar_height + foot_height;
        const body_wanted = @max(@min(list.height, 320 * scale), column.height);
        const wanted = chrome + body_wanted;
        const below = window.height - chip.y - chip.height - gap - edge;
        const above = chip.y - gap - edge;
        const down = wanted <= below or below >= above;
        const height = @max(0, @min(wanted, if (down) below else above));
        if (width <= 2 * pad or height < 2 * pad + row_height) return null;
        const x = if (chip.x + width <= window.width - edge)
            chip.x
        else
            chip.x + chip.width - width;
        const card = try titan.Overlay.new()
            .trap(true)
            .origin(.{
                .x = std.math.clamp(x, edge, window.width - width - edge),
                .y = if (down) chip.y + chip.height + gap else chip.y - gap - height,
            })
            .card(.{
                .tag = "palette",
                .direction = .column,
                .width = .{ .fixed = width },
                .height = .{ .fixed = height },
                .padding = .toolbar_pad,
                .fill = .raised,
                .fill_override = sem.popover_bg,
                .border = .thin,
                .border_color = .border_focus,
                .border_override = sem.popover_border,
                .overlay_border = true,
                .radius = .card,
                .clip_y = true,
            })
            .begin(ctx, @src());
        defer titan.Overlay.end(ctx);
        palette.model_card = card;
        // A new chip box arrives after layout, for example after a model or window size change.
        if (ctx.box_of(card) == null) ctx.refresh(@src());
        try palette.draw_model_search(ctx, scale);
        if (prov_bar_height > 0) {
            try palette.draw_model_provider_bar(ctx, scale, prov_bar_height);
        }
        const list_height = @max(0, height - chrome);
        var picked: ?Action = null;
        {
            var body_tree = elements.open(ctx);
            const body = try body_tree.begin_free(ctx, div().flex_row().w(.grow)
                .h(.{ .fixed = list_height }).overflow_y_hidden());
            defer body.end(ctx);
            {
                var left_tree = elements.open(ctx);
                const models = try left_tree.begin_free(ctx, div().flex_col().w(.grow).h(.grow));
                defer models.end(ctx);
                picked = try palette.draw_model_view(ctx, status, rows_now, .{
                    .scale = scale,
                    .height = list_height,
                    .content = list,
                });
            }
            if (try column.draw(ctx, scale)) |action| picked = action;
        }
        try palette.draw_model_footer(ctx, rows_now.len, foot_height, sem);
        const action = picked orelse return null;
        ctx.refresh(@src());
        return palette.take(action, status);
    }

    fn total_model_count(palette: *const Palette) usize {
        var n: usize = 0;
        for (palette.entries.items) |entry| {
            if (entry.kind == .model) n += 1;
        }
        return n;
    }
    fn picked_model(palette: *const Palette) []const u8 {
        return palette.picked_model_bytes[0..palette.picked_model_len];
    }

    fn set_picked_model(palette: *Palette, name: []const u8) void {
        const n = @min(name.len, palette.picked_model_bytes.len);
        @memcpy(palette.picked_model_bytes[0..n], name[0..n]);
        palette.picked_model_len = @intCast(n);
    }

    fn init_model_cursor(palette: *Palette, rows_now: []const Row) void {
        if (!palette.model_cursor_init) return;
        if (rows_now.len == 0) {
            if (palette.loaded) palette.model_cursor_init = false;
            return;
        }
        palette.model_cursor_init = false;
        if (palette.filter_len != 0) return;
        for (rows_now, 0..) |row, idx| {
            if (row.marked) {
                palette.cursor = @intCast(idx);
                palette.model_reveal = true;
                return;
            }
        }
    }

    pub fn set_provider_filter(
        palette: *Palette,
        kind: @TypeOf(palette.model_provider_kind),
        filter_text: []const u8,
    ) void {
        palette.model_provider_kind = kind;
        const n = @min(filter_text.len, palette.model_provider_bytes.len);
        @memcpy(palette.model_provider_bytes[0..n], filter_text[0..n]);
        palette.model_provider_len = @intCast(n);
        palette.cursor = 0;
        palette.model_cursor_init = false;
        palette.model_offset = 0;
        palette.model_reveal = true;
    }

    fn draw_model_provider_bar(
        palette: *Palette,
        ctx: *Context,
        scale: f32,
        height: f32,
    ) Error!void {
        const sem = titan.themes.tokens_of(&ctx.options.theme);
        const active_filter = palette.model_provider_bytes[0..palette.model_provider_len];
        var providers_buf: [12][]const u8 = undefined;
        var provider_count: usize = 0;
        var fav_count: usize = 0;
        for (palette.entries.items) |entry| {
            if (entry.kind != .model) continue;
            if (entry.favorite) fav_count += 1;
            const full = palette.text(entry.name);
            const prov, _ = std.mem.cutScalar(u8, full, '/') orelse continue;
            var seen = false;
            for (providers_buf[0..provider_count]) |p| {
                if (std.mem.eql(u8, p, prov)) {
                    seen = true;
                    break;
                }
            }
            if (!seen and provider_count < providers_buf.len) {
                providers_buf[provider_count] = prov;
                provider_count += 1;
            }
        }
        var tree = elements.open(ctx);
        const bar = try tree.begin_free(ctx, div().at(@src()).tag("model_provider_bar")
            .w(.grow).h(.{ .fixed = height }).px(.xs).pb(.xs).gap(.xs)
            .items_center().overflow_x_hidden()
            .border(.thin).border_color(.border_variant).overlay_border()
            .border_sides(.{ .left = false, .right = false, .top = false }));
        defer bar.end(ctx);

        // "All" pill
        const all_on = palette.model_provider_kind == .all;
        if (try draw_provider_pill(ctx, @src(), 0, "All", all_on, sem, scale)) {
            palette.set_provider_filter(.all, "");
            ctx.refresh(@src());
        }
        // "★ Pinned" pill
        var pin_buf: [24]u8 = undefined;
        const pin_label = if (fav_count > 0)
            std.mem.print(&pin_buf, "★ {d}", .{fav_count}) catch "★ Pinned"
        else
            "★ Pinned";
        const pin_on = palette.model_provider_kind == .pinned;
        if (try draw_provider_pill(ctx, @src(), 1, pin_label, pin_on, sem, scale)) {
            palette.set_provider_filter(.pinned, "");
            ctx.refresh(@src());
        }
        for (providers_buf[0..provider_count], 0..) |prov, idx| {
            const on = palette.model_provider_kind == .provider and
                std.mem.eql(u8, active_filter, prov);
            const label = palette.provider_name(prov);
            if (try draw_provider_pill(ctx, @src(), 2 + idx, label, on, sem, scale)) {
                palette.set_provider_filter(.provider, prov);
                ctx.refresh(@src());
            }
        }
    }

    fn draw_provider_pill(
        ctx: *Context,
        comptime src: std.lang.SourceLocation,
        key_num: usize,
        label: []const u8,
        active: bool,
        sem: themes.SemanticTokens,
        scale: f32,
    ) Error!bool {
        const id = try ctx.make_id(src, .{ .number = key_num });
        const hit = try titan.element.interact(ctx, src, id, .{ .tab = null });
        _ = scale;
        const pill_h = ctx.metrics.px(22, 0);
        var t = elements.open(ctx);
        defer t.close();
        var box = div().with_id(id).semantic(.button).accessible_label(label)
            .h(.{ .fixed = pill_h }).px(.sm).items_center().rounded(.group);
        if (active) {
            box = box.bg(.selection).fill_override(sem.badge_accent_bg)
                .border(.thin).border_color(.accent)
                .border_override(sem.badge_accent_border).overlay_border();
        } else if (hit.hovered) {
            box = box.bg(.hover);
        }
        _ = box.child(elements.text(label).text_role(.small)
            .text_color(if (active) .accent_text else if (hit.hovered) .strong else .muted)
            .whitespace_nowrap());
        try t.lower(ctx, box);
        return hit.fired();
    }

    fn draw_model_footer(
        palette: *const Palette,
        ctx: *Context,
        shown: usize,
        height: f32,
        sem: themes.SemanticTokens,
    ) Error!void {
        _ = sem;
        const total = palette.total_model_count();
        var count_buf: [40]u8 = undefined;
        const count_text = std.mem.print(
            &count_buf,
            "{d} of {d} models",
            .{ shown, total },
        ) catch "";
        var tree = elements.open(ctx);
        const foot = try tree.begin_free(ctx, div().at(@src()).tag("model_footer")
            .w(.grow).h(.{ .fixed = height }).px(.sm).pt(.xs).items_center().gap(.sm)
            .border(.thin).border_color(.border_variant).overlay_border()
            .border_sides(.{ .left = false, .right = false, .bottom = false }));
        defer foot.end(ctx);
        _ = try titan.label(ctx, @src(), "↑↓ model · ↵ apply · Esc close", .{
            .role = .small,
            .color = .faint_text,
            .wrap = .none,
        });
        try titan.spacer(ctx, @src(), .none);
        _ = try titan.label(ctx, @src(), count_text, .{
            .role = .small,
            .color = .faint_text,
            .wrap = .none,
        });
    }

    /// The pixel access menu is anchored to the footer or start-view access chip.
    /// reference: src/gui/app_header.odin:172-190 (draw_header_menu .Mode)
    pub fn draw_access_popup(palette: *Palette, ctx: *Context, status: *const Status) Error!?Action {
        assert(palette.level == .access);
        assert(ctx.metrics.unit == .pixel);
        const anchor = ctx.find_tag("access") orelse ctx.find_tag("composer_area");
        const chip = ctx.box_of(anchor orelse return null) orelse return null;
        const scale = ctx.metrics.line / 20;
        const window = ctx.metrics.size;
        const edge = 8 * scale;
        const gap = 4 * scale;
        const pad = ctx.metrics.gap(.menu_hover_inset);
        const row_gap = ctx.metrics.gap(.menu_row_gap);
        const hdr_height = 28 * scale;
        const foot_height = ctx.metrics.px(24, 0);
        const row_height = 50 * scale;
        const width = @min(460 * scale, window.width - 2 * edge);
        const gaps: f32 = @floatFromInt(status_file.MODE_NAMES.len + 1);
        const wanted = hdr_height + foot_height +
            @as(f32, @floatFromInt(status_file.MODE_NAMES.len)) * row_height +
            gaps * row_gap + 2 * pad;
        const below = window.height - chip.y - chip.height - gap - edge;
        const above = chip.y - gap - edge;
        const down = wanted <= below or below >= above;
        const height = @max(0, @min(wanted, if (down) below else above));
        if (width <= 2 * pad or height < 2 * pad + row_height) return null;
        const x = if (chip.center().x < window.width / 2) chip.x else chip.x + chip.width - width;
        const card = try titan.Overlay.new()
            .trap(true)
            .origin(.{
                .x = std.math.clamp(x, edge, window.width - width - edge),
                .y = if (down) chip.y + chip.height + gap else chip.y - gap - height,
            })
            .card(.{
                .tag = "palette",
                .direction = .column,
                .width = .{ .fixed = width },
                .height = .{ .fixed = height },
                .padding = .menu_hover_inset,
                .gap = .menu_row_gap,
                .fill = .raised,
                .fill_override = titan.themes.tokens_of(&ctx.options.theme).popover_bg,
                .border = .thin,
                .border_color = .border_focus,
                .border_override = titan.themes.tokens_of(&ctx.options.theme).popover_border,
                .overlay_border = true,
                .radius = .card,
                .clip_y = true,
            })
            .begin(ctx, @src());
        defer titan.Overlay.end(ctx);
        palette.model_card = card;
        palette.access_layer = ctx.layer;
        palette.access_targets = .initFill(.none);
        if (ctx.box_of(card) == null) ctx.refresh(@src());
        {
            var hdr_tree = elements.open(ctx);
            const hdr = try hdr_tree.begin_free(ctx, div().at(@src()).tag("access_header")
                .w(.grow).h(.{ .fixed = hdr_height }).px(.sm).pb(.xs).items_center().gap(.sm)
                .border(.thin).border_color(.border_variant).overlay_border()
                .border_sides(.{ .left = false, .right = false, .top = false }));
            defer hdr.end(ctx);
            _ = try titan.label(ctx, @src(), "Execution & Access Policy", .{
                .role = .bold,
                .color = .strong,
                .wrap = .none,
            });
            try titan.spacer(ctx, @src(), .none);
            if (status.current[status_file.SANDBOX_SETTING]) |sb_val| {
                const sb_on = sb_val == 0;
                _ = try titan.label(ctx, @src(), if (sb_on) "Sandbox on" else "Sandbox off", .{
                    .role = .small,
                    .color = if (sb_on) .success else .faint_text,
                    .wrap = .none,
                });
            }
        }
        var picked: ?Action = null;
        const line_height = (row_height - 12 * scale) / 2;
        for (status_file.MODE_NAMES, 0..) |label, index| {
            const value: u8 = @intCast(index);
            const mode: status_file.Mode = @fromBackingInt(value);
            const marked = status.current[status_file.MODE_SETTING] == value;
            const row_id = try ctx.make_id(@src(), .{ .number = index });
            palette.access_targets.set(mode, row_id);
            const hit = try titan.element.interact(ctx, @src(), row_id, .{ .tab = null });
            if (hit.target) |target| for (ctx.frame_events()) |event| {
                if (event.data != .motion) continue;
                if (ctx.match_point(event.data.motion.position, target) == .yes) {
                    if (palette.access_selection != mode) ctx.refresh(@src());
                    palette.access_selection = mode;
                }
            };
            const lit = palette.access_selection == mode;
            const mode_icon: titan.command.Icon = switch (mode) {
                .read_only => .lock,
                .ask => .shield,
                .auto => .circle_check,
                .full => .triangle_alert,
            };
            const mode_color: ColorToken = switch (mode) {
                .read_only => .warning,
                .ask => .accent_text,
                .auto => .success,
                .full => .warning,
            };
            var tree = elements.open(ctx);
            defer tree.close();
            const row = div().with_id(row_id).semantic(.button).w(.grow)
                .h(.{ .fixed = row_height }).px(.sm).gap(.sm).items_center()
                .bg(if (lit) .hover else if (marked) .selection else .none).rounded(.round);
            if (lit) _ = row.tag("palette_selected");
            var row_box = try tree.begin(ctx, row);
            defer row_box.end(ctx);
            const icon_box = try row_box.begin(ctx, div().w(.{ .fixed = 22 * scale }).h(.grow)
                .justify_center().items_center());
            _ = try titan.label(ctx, @src(), mode_icon.glyph(), .{
                .key = .{ .number = index },
                .icon = mode_icon,
                .color = mode_color,
                .wrap = .none,
            });
            icon_box.end(ctx);
            const name = elements.text(label).text_role(.medium)
                .text_color(if (mode == .full) .warning else .strong).whitespace_nowrap();
            const about = elements.text(status_file.mode_description_for(mode, status))
                .text_role(.small).text_color(.muted).whitespace_nowrap();
            try row_box.lower(ctx, div().flex_col().w(.grow).h(.grow).py(.toolbar_pad)
                .overflow_x_hidden()
                .child(TextLine.new(name, line_height).overflow_x_hidden())
                .child(TextLine.new(about, line_height).overflow_x_hidden()));
            if (marked) {
                try row_box.lower(ctx, picker_check());
            }
            if (hit.fired()) picked = mode_action(mode);
        }
        {
            var foot_tree = elements.open(ctx);
            const foot = try foot_tree.begin_free(ctx, div().at(@src()).tag("access_footer")
                .w(.grow).h(.{ .fixed = foot_height }).px(.sm).pt(.xs).items_center()
                .border(.thin).border_color(.border_variant).overlay_border()
                .border_sides(.{ .left = false, .right = false, .bottom = false }));
            defer foot.end(ctx);
            _ = try titan.label(ctx, @src(), "Sandbox & rules: Settings → Security", .{
                .role = .small,
                .color = .faint_text,
                .wrap = .none,
            });
        }
        const action = picked orelse return null;
        ctx.refresh(@src());
        return palette.take(action, status);
    }

    fn draw_model_search(palette: *Palette, ctx: *Context, scale: f32) Error!void {
        var tree = elements.open(ctx);
        const icon = elements.text(titan.command.Icon.oct_search.glyph()).icon(.oct_search)
            .text_color(.faint);
        const bar = try tree.begin_free(ctx, div().tag("model_search").w(.grow)
            .h(.{ .fixed = 32 * scale }).px(.md).gap(.sm).items_center().overflow_x_hidden()
            .bg(.input).border(.thin).border_color(.border_focus).overlay_border()
            .rounded(.group).child(icon));
        // reference: src/gui/app_header.odin:279-282: the field holds the focus while the
        // menu is open, and a click places the caret.
        var text_buffer: titan.TextField.TextBuffer = .{
            .bytes = &palette.filter_bytes,
            .len = palette.filter_len,
            .caret_to = if (palette.model_caret_end) palette.filter_len else null,
        };
        palette.model_caret_end = false;
        const input = try titan.TextField.new(.none).value(&text_buffer)
            .tag("palette_filter")
            .label(MODEL_PLACEHOLDER)
            .placeholder(MODEL_PLACEHOLDER)
            .placeholder_focused(true)
            .focus(true)
            .embedded(true)
            .show(ctx, @src());
        bar.end(ctx);
        palette.filter_len = @intCast(text_buffer.len);
        if (input.changed) {
            palette.cursor = 0;
            palette.model_cursor_init = false;
            palette.note_len = 0;
            palette.model_offset = 0;
            palette.model_reveal = true;
            // The rows of this frame came from the text before the edit.
            ctx.refresh(@src());
        }
        try Gap.put_h(ctx, @src(), 8 * scale);
    }

    fn draw_model_view(
        palette: *Palette,
        ctx: *Context,
        status: *const Status,
        rows_now: []const Row,
        view: ModelView,
    ) Error!?Action {
        const id = try ctx.make_id(@src(), .none);
        const height = view.height;
        const row_height = 32 * view.scale;
        const head_height = 24 * view.scale;
        var offset = palette.model_offset;
        if (palette.model_reveal) {
            const cursor_top = view.content.cursor_top;
            if (cursor_top < offset) offset = cursor_top;
            if (cursor_top + row_height > offset + height) offset = cursor_top + row_height - height;
            palette.model_reveal = false;
        }
        if (ctx.target_of(id)) |target| for (ctx.frame_events()) |*event| {
            if (event.handled or event.data != .wheel) continue;
            if (ctx.match(event, target, @src()) != .yes) continue;
            const down, _ = titan.scroll.wheel_axes(event.data.wheel);
            if (!std.math.isFinite(down) or down == 0) continue;
            offset += std.math.clamp(down, -320, 320) * row_height;
            ctx.handle(event, @src());
        };
        offset = std.math.clamp(offset, 0, @max(0, view.content.height - height));
        palette.model_offset = offset;
        const row_gap = ctx.metrics.gap(.menu_row_gap);
        const options: titan.element.BoxOptions = .{
            .direction = .column,
            .width = .grow,
            .height = .{ .fixed = height },
            .gap = .menu_row_gap,
            .clip_y = true,
        };
        var declaration = titan.element.box_declaration(ctx, options);
        declaration.clip.child_offset.y = -offset;
        const tag = try ctx.add_tag(id, "model_list");
        try ctx.open(id, declaration, .{ .tag = tag });
        defer ctx.close();
        if (rows_now.len == 0) {
            const empty = palette.models_empty();
            var tree = elements.open(ctx);
            defer tree.close();
            const label = elements.text(empty).text_color(.faint_text).whitespace_nowrap();
            try tree.lower(ctx, TextLine.new(label, row_height).w(.fit).px(.row_gap));
            return null;
        }
        var y: f32 = 0;
        var has_any = false;
        var started = false;
        var picked: ?Action = null;
        for (rows_now, 0..) |row, index| {
            if (y >= offset + height) break;
            if (picker_heading(rows_now, index)) |provider| {
                if (has_any) y += row_gap;
                has_any = true;
                if (y + head_height > offset) {
                    if (!started and y > 0) try Gap.put_h(ctx, @src(), @max(0, y - row_gap));
                    started = true;
                    try palette.draw_picker_heading(
                        ctx,
                        status,
                        provider,
                        @intCast(index),
                        head_height,
                    );
                }
                y += head_height;
            }
            if (has_any) y += row_gap;
            has_any = true;
            if (y + row_height > offset and y < offset + height) {
                if (!started and y > 0) try Gap.put_h(ctx, @src(), @max(0, y - row_gap));
                started = true;
                if (try palette.draw_picker_row(ctx, row, @intCast(index), row_height)) {
                    picked = row.action;
                }
            }
            y += row_height;
        }
        return picked;
    }

    fn draw_picker_heading(
        palette: *const Palette,
        ctx: *Context,
        status: *const Status,
        provider: []const u8,
        index: u32,
        height: f32,
    ) Error!void {
        const active_provider, _ = std.mem.cutScalar(u8, status.model(), '/') orelse .{ "", "" };
        const active = std.mem.eql(u8, provider, active_provider);
        var tree = elements.open(ctx);
        defer tree.close();
        const band = div().key(index).tag("palette_provider_band").w(.grow)
            .h(.{ .fixed = height }).px(.row_gap).pt(.sm).items_center().gap(.sm)
            .overflow_x_hidden()
            .child(elements.text(palette.provider_name(provider)).tag("palette_provider")
            .text_role(.small).text_color(if (active) .accent_text else .faint_text)
            .whitespace_nowrap());
        if (palette.providers.key_missing(provider)) _ = band.child(no_key_mark());
        if (active) _ = band.child(picker_check());
        try tree.lower(ctx, band);
    }

    fn draw_picker_row(
        palette: *Palette,
        ctx: *Context,
        row: Row,
        index: u32,
        height: f32,
    ) Error!bool {
        const sem = titan.themes.tokens_of(&ctx.options.theme);
        const id = try ctx.make_id(@src(), .{ .number = index });
        const fav_id = try ctx.make_id(@src(), .{ .number = index + ROWS_MAX });
        const fav_hit = try titan.element.interact(ctx, @src(), fav_id, .{ .tab = null });
        const hit = try titan.element.interact(ctx, @src(), id, .{ .tab = null });
        const model_entry_idx: ?u32 = switch (row.action) {
            .chosen => |c| switch (c) {
                .model => |mi| mi,
                else => null,
            },
            else => null,
        };
        const fav_fired = fav_hit.fired();
        if (fav_fired) {
            if (model_entry_idx) |mi| {
                if (mi < palette.entries.items.len) {
                    _ = palette.toggle_favorite(palette.text(palette.entries.items[mi].name));
                    ctx.refresh(@src());
                }
            }
        }
        if (hit.target) |target| for (ctx.frame_events()) |event| {
            if (event.data != .motion) continue;
            if (ctx.match_point(event.data.motion.position, target) == .yes) palette.cursor = index;
        };
        if (!fav_fired and hit.fired()) palette.cursor = index;
        const lit = palette.cursor == index;
        var tree = elements.open(ctx);
        defer tree.close();
        const provider = row_provider(row);
        const model_id = if (provider) |name| row.label[name.len + 1 ..] else row.label;
        const name = if (provider != null and row.detail.len > 0) row.detail else model_id;
        const names = div().w(.grow).gap(.md).items_center().overflow_x_hidden()
            .child(elements.text(name).text_color(if (row.marked) .strong else .text)
            .whitespace_nowrap());
        if (!std.mem.eql(u8, name, model_id)) {
            _ = names.child(elements.text(model_id).text_role(.small).text_color(.faint_text)
                .whitespace_nowrap());
        }
        const box = div().with_id(id).semantic(.button).w(.grow).h(.{ .fixed = height })
            .px(.row_gap).gap(.sm).items_center()
            .bg(if (row.marked) .selection else if (lit) .hover else .none)
            .rounded(.round);
        if (row.marked) {
            // Active 2px left accent bar (HTML .mp-row.active::before).
            const bar_w = ctx.metrics.px(2, 0);
            const bar_h = height * 0.56;
            _ = box.child(div().w(.{ .fixed = bar_w }).h(.{ .fixed = bar_h })
                .rounded(.pill).bg(.accent).fill_override(sem.accent));
        }
        _ = box.child(names);
        var ctx_buf: [16]u8 = undefined;
        if (model_entry_idx) |mi| {
            if (mi < palette.entries.items.len) {
                const entry = palette.entries.items[mi];
                if (entry.context_window > 0) {
                    const ctx_lbl = format_ctx_window(&ctx_buf, entry.context_window);
                    _ = box.child(elements.text(ctx_lbl).text_role(.small).text_color(.muted)
                        .whitespace_nowrap());
                }
                const star_glyph = if (entry.favorite) "★" else "☆";
                const star_color: ColorToken = if (entry.favorite) .warning else .faint_text;
                if (entry.favorite or lit or hit.hovered or fav_hit.hovered) {
                    const fav_lbl = if (entry.favorite) "Unpin model" else "Pin favorite model";
                    _ = box.child(div().with_id(fav_id).tag("model_favorite").semantic(.button)
                        .accessible_label(fav_lbl)
                        .px(.xs).items_center().justify_center().rounded(.group)
                        .bg(if (fav_hit.hovered) .selection else .none)
                        .child(elements.text(star_glyph).text_role(.small).text_color(star_color)
                        .whitespace_nowrap()));
                }
            }
        }
        if (lit) _ = box.tag("palette_selected");
        if (row.marked) _ = box.child(picker_check());
        try tree.lower(ctx, box);
        return !fav_fired and hit.fired();
    }

    const CommandRows = struct {
        sessions: []const Row,
        actions: []const Row,

        fn count(listing: CommandRows) usize {
            return listing.sessions.len + listing.actions.len;
        }

        fn at(listing: CommandRows, index: usize) Row {
            if (index < listing.sessions.len) return listing.sessions[index];
            return listing.actions[index - listing.sessions.len];
        }

        fn display_index(listing: CommandRows, index: usize) usize {
            const past_sessions = listing.sessions.len > 0 and index >= listing.sessions.len;
            return index + 1 + @intFromBool(past_sessions);
        }
    };

    fn command_rows(
        palette: *const Palette,
        app: *const App,
        sessions: *[SESSION_SCAN_MAX]Row,
        actions: *[ROWS_MAX]Row,
    ) CommandRows {
        const query = palette.filter();
        const project = app.project_name();
        var found: usize = 0;
        var runs: [FILTER_BYTES_MAX]Span = undefined;
        const project_score = if (fuzzy_match(project, query, &runs)) |hit|
            match_score(project, hit)
        else
            null;
        for (0..app.session_count()) |index| {
            const session: u32 = @intCast(index);
            if (query.len == 0 and app.is_current(session)) continue;
            const title = app.session_title(session);
            const label = if (title.len > 0) title else "Empty session";
            const title_score = if (fuzzy_match(label, query, &runs)) |hit|
                match_score(label, hit)
            else
                null;
            const missing = std.math.minInt(i32);
            const score = @max(
                project_score orelse missing,
                title_score orelse missing,
                id_score(app.session_id(session), query) orelse missing,
            );
            if (score == missing) continue;
            var place = found;
            if (found < sessions.len) {
                found += 1;
            } else {
                // The list is full: a better match takes the place of the worst, latest row.
                place = std.sort.argMax(Row, sessions, {}, score_greater).?;
                if (score <= sessions[place].score) continue;
                // The rows after it move up, so that equal scores keep the session order.
                @memmove(sessions[place .. found - 1], sessions[place + 1 .. found]);
                place = found - 1;
            }
            sessions[place] = .{
                .label = label,
                .detail = project,
                .score = score,
                .action = .{ .session = session },
            };
            if (query.len == 0 and found == RECENT_MAX) break;
        }
        if (query.len > 0) std.mem.sort(Row, sessions[0..found], {}, score_greater);
        return .{ .sessions = sessions[0..found], .actions = palette.rows(&app.status, actions) };
    }

    fn command_scale(ctx: *const Context) f32 {
        return ctx.metrics.control_height(.medium) / 28;
    }

    pub fn place_command(ctx: *const Context, options: *titan.Overlay) void {
        const scale = command_scale(ctx);
        const width = @max(0, @min(COMMAND_WIDTH * scale, ctx.metrics.size.width - 24 * scale));
        options.spec.origin = .{
            .x = (ctx.metrics.size.width - width) / 2,
            .y = COMMAND_TOP * scale,
        };
        options.spec.card.width = .{ .fixed = width };
        options.spec.card.padding = .none;
        options.spec.card.radius = .bubble;
        options.spec.card.overlay_border = true;
    }

    pub fn command_keys(palette: *Palette, app: *const App, ctx: *Context) void {
        const card = if (ctx.find_tag("palette")) |id| ctx.box_of(id) else null;
        for (ctx.frame_events()) |*event| {
            if (event.handled) continue;
            switch (event.data) {
                .key => |key| switch (key.code) {
                    .escape => {
                        ctx.handle(event, @src());
                        palette.dismiss_command(ctx);
                        return;
                    },
                    .up, .down => {
                        ctx.handle(event, @src());
                        var sessions: [SESSION_SCAN_MAX]Row = undefined;
                        var actions: [ROWS_MAX]Row = undefined;
                        const listing = palette.command_rows(app, &sessions, &actions);
                        if (listing.count() == 0) continue;
                        const count = listing.count();
                        palette.cursor = step_cursor(palette.cursor, count, key.code == .up);
                        palette.command_reveal = true;
                    },
                    else => {},
                },
                .mouse => |mouse| if (mouse.action == .press) {
                    if (card) |bounds| if (!bounds.contains(mouse.position)) {
                        ctx.handle(event, @src());
                        palette.dismiss_command(ctx);
                        return;
                    };
                },
                else => {},
            }
        }
    }

    fn dismiss_command(palette: *Palette, ctx: *Context) void {
        palette.close();
        ctx.focus = .none;
        ctx.refresh(@src());
    }

    pub fn draw_command(palette: *Palette, app: *const App, ctx: *Context) Error!?Action {
        const scale = command_scale(ctx);
        const row_height = ctx.metrics.control_height(.medium);
        const header = ctx.text_size(.ui, " ").height + 22 * scale;
        // Pixels only (`App.window_command`): the overlaid border takes no room, as the old bar.
        var tree = elements.open(ctx);
        const search_icon = elements.text(titan.command.Icon.oct_search.glyph())
            .icon(.oct_search).text_color(.faint);
        const bar = try tree.begin_free(ctx, div().tag("palette_search_bar").w(.grow)
            .h(.{ .fixed = header }).pl(.xl).pr(.md).items_center().gap(.md).border(.thin)
            .border_color(.border_variant).overlay_border()
            .border_sides(.{ .left = false, .right = false, .top = false })
            .child(search_icon));
        var text_buffer: titan.TextField.TextBuffer = .{
            .bytes = &palette.filter_bytes,
            .len = palette.filter_len,
            .caret_to = if (palette.command_focus) palette.filter_len else null,
        };
        const input = try titan.TextField.new(.none).value(&text_buffer)
            .tag("palette_filter")
            .label("Search sessions and actions")
            .placeholder(SEARCH_HINT)
            .placeholder_focused(true)
            .focus(if (palette.command_focus) true else null)
            .embedded(true)
            .enter(.submit)
            .show(ctx, @src());
        var close_tree = elements.open(ctx);
        const close_box = try close_tree.begin_free(ctx, div().flex_col().h(.grow).pt(.sm));
        const close_button = try titan.IconButton.button(ctx, @src(), .close, .{
            .tag = "palette_close",
            .accessible_label = "Close command palette",
            .tab_index = 1,
        });
        close_box.end(ctx);
        bar.end(ctx);
        palette.command_focus = false;
        if (close_button) {
            palette.dismiss_command(ctx);
            return null;
        }
        palette.filter_len = @intCast(text_buffer.len);
        if (input.changed) {
            palette.cursor = 0;
            palette.command_reveal = true;
        }
        var sessions: [SESSION_SCAN_MAX]Row = undefined;
        var actions: [ROWS_MAX]Row = undefined;
        const listing = palette.command_rows(app, &sessions, &actions);
        const search = &app.session_search;
        const footer_height = ctx.metrics.px(26, 0);
        const picked = try palette.draw_command_rows(
            ctx,
            listing,
            search,
            header,
            footer_height,
            row_height,
            scale,
        );
        {
            var foot_tree = elements.open(ctx);
            const foot = try foot_tree.begin_free(ctx, div().at(@src()).tag("palette_footer")
                .w(.grow).h(.{ .fixed = footer_height }).px(.xl).items_center().gap(.sm)
                .bg(.surface)
                .border(.thin).border_color(.border_variant).overlay_border()
                .border_sides(.{ .left = false, .right = false, .bottom = false }));
            defer foot.end(ctx);
            _ = try titan.label(ctx, @src(), "↑↓ navigate · ↵ run · Esc close", .{
                .role = .small,
                .color = .faint_text,
                .wrap = .none,
            });
        }
        const row = picked orelse if (input.submitted and listing.count() > 0)
            listing.at(palette.cursor)
        else
            return null;
        ctx.focus = .none;
        ctx.refresh(@src());
        if (row.plugin_hook != .none) {
            palette.pending_plugin = row.plugin_hook;
            palette.close();
            return null;
        }
        if (row.command_hook != .none) {
            palette.pending_command = row.command_hook;
            palette.close();
            return null;
        }
        return palette.take(row.action, &app.status);
    }

    fn draw_command_rows(
        palette: *Palette,
        ctx: *Context,
        listing: CommandRows,
        search: *const SessionSearch,
        header: f32,
        footer_height: f32,
        row_height: f32,
        scale: f32,
    ) Error!?Row {
        // The rows mount views with listeners: the column frees the builders.
        var tree = elements.open(ctx);
        const column = try tree.begin_free(ctx, div().flex_col().w(.grow).p(.menu_hover_inset));
        defer column.end(ctx);
        if (listing.count() == 0) {
            const empty = search.status_text() orelse NO_MATCH_TEXT;
            try command_heading(ctx, @src(), empty, null, row_height);
            return null;
        }
        palette.cursor = @min(palette.cursor, @as(u32, @intCast(listing.count() - 1)));
        const groups = @as(usize, @intFromBool(listing.sessions.len > 0)) +
            @intFromBool(listing.actions.len > 0);
        const count = listing.count() + groups;
        const row_gap = ctx.metrics.gap(.menu_row_gap);
        const available = ctx.metrics.size.height - (COMMAND_TOP + 24) * scale - header -
            footer_height;
        const fit = @max(3, @floor((available + row_gap) / (row_height + row_gap)));
        const count_f: f32 = @floatFromInt(count);
        const visible: u16 = @intFromFloat(@min(count_f, fit));
        const window = try titan.scroll.scroll_list_begin(ctx, @src(), @intCast(count), .{
            .tag = "palette_results",
            .rows = visible,
            .row_height = row_height,
            .gap = .menu_row_gap,
            .reveal = @intCast(listing.display_index(palette.cursor)),
            .force_reveal = palette.command_reveal,
        });
        defer titan.scroll.scroll_list_end(ctx);
        palette.command_reveal = false;
        const section = if (listing.sessions.len == 0) 0 else listing.sessions.len + 1;
        var picked: ?Row = null;
        for (window.first..window.end) |line_index| {
            if (line_index == 0 and listing.sessions.len > 0) {
                const recent = palette.filter_len == 0;
                const heading = if (recent) "Recent" else "Sessions";
                const status = if (recent) null else search.status_text();
                try command_heading(ctx, @src(), heading, status, row_height);
            } else if (line_index == section) {
                // Without session rows this is the first heading: it tells of the search.
                const status = if (listing.sessions.len == 0) search.status_text() else null;
                try command_heading(ctx, @src(), ACTIONS_HEADING, status, row_height);
            } else {
                const index = line_index - 1 - @intFromBool(line_index > section and section > 0);
                var line: CommandRow = .{
                    .palette = palette,
                    .row = listing.at(index),
                    .index = @intCast(index),
                    .height = row_height,
                    .scale = scale,
                };
                try elements.mount(ctx, CommandRow, &line, CommandRow.render);
                if (line.clicked) picked = line.row;
            }
        }
        return picked;
    }

    /// The breadcrumb and the filter line, the rows in view and the hint.
    pub fn draw(palette: *Palette, ctx: *Context, status: *const Status) Error!?Action {
        // The settings rows open levels in place: Enter only.
        const clickable = palette.from_footer or palette.level == .models or
            palette.level == .command;
        return palette.draw_list(ctx, status, clickable, rows_in_view(ctx));
    }

    /// The rows in view: `ROWS_SHOWN`, or in a window as many as half its height holds.
    fn rows_in_view(ctx: *const Context) u16 {
        if (ctx.metrics.unit != .pixel or ctx.metrics.line <= 0) return ROWS_SHOWN;
        const half = @max(0, ctx.metrics.size.height / 2);
        const fit: u16 = @intFromFloat(@min(half / ctx.metrics.line, @as(f32, ROWS_MAX)));
        return @max(ROWS_SHOWN, fit);
    }

    pub fn draw_list(
        palette: *Palette,
        ctx: *Context,
        status: *const Status,
        clickable: bool,
        rows_shown: u16,
    ) Error!?Action {
        var picked: ?Action = null;
        var buffer: [ROWS_MAX]Row = undefined;
        const listed = palette.rows(status, &buffer);
        if (palette.level == .models) palette.init_model_cursor(listed);
        const last: u32 = @intCast(listed.len -| 1);
        palette.cursor = @min(palette.cursor, last);
        const line = ctx.metrics.line;
        const char_width = ctx.text_size(.ui, "x").width;
        const width = @min(char_width * 72, ctx.metrics.size.width - 2 * char_width);
        var path_buffer: [BREADCRUMB_BYTES_MAX]u8 = undefined;
        const path = palette.breadcrumb(&path_buffer);
        // The rows mount views with listeners: the body frees the builders.
        var tree = elements.open(ctx);
        const path_text = elements.text(path).tag("palette_path").text_color(.accent_text)
            .whitespace_nowrap();
        const filter_text = elements.text(palette.filter()).tag("palette_filter")
            .whitespace_nowrap();
        const crumbs = div().w(.grow).h(.{ .fixed = line }).gap(.sm)
            .child(if (palette.level == .themes)
                div().tag("theme_chip").bg(.raised).child(path_text)
            else
                path_text)
            .child(if (palette.filter_all)
                div().tag("filter_all").bg(.text_selection).child(filter_text)
            else
                filter_text)
            .child(elements.text("▏").text_color(.focus).whitespace_nowrap());
        if (palette.level == .themes and palette.filter_len == 0) {
            _ = crumbs.child(elements.text(THEME_PLACEHOLDER).tag("theme_placeholder")
                .text_color(.faint).whitespace_nowrap());
        }
        if (palette.level == .models and palette.filter_len == 0) {
            _ = crumbs.child(elements.text(MODEL_PLACEHOLDER).tag("model_placeholder")
                .text_color(.faint).whitespace_nowrap());
        }
        const body = try tree.begin_free(ctx, div().flex_col().tag("palette_body")
            .gap(.menu_row_gap).w(.{ .fixed = width }).child(crumbs));
        if (palette.level == .edit) {
            const about = palette.edit_about();
            _ = try titan.label(ctx, @src(), about, .{ .color = .muted, .wrap = .none });
        } else if (listed.len == 0) {
            const empty = switch (palette.level) {
                .models => palette.models_empty(),
                .root, .settings, .access, .themes, .values, .edit, .command => NO_MATCH_TEXT,
            };
            _ = try titan.label(ctx, @src(), empty, .{ .color = .muted, .wrap = .none });
        }
        if (palette.note_len > 0) {
            const note_options: titan.element.LabelOptions = .{
                .tag = "palette_note",
                .color = .warning,
                .wrap = .none,
            };
            _ = try titan.label(ctx, @src(), palette.note(), note_options);
        }
        if (palette.level == .command and listed.len > 0) {
            const heading: titan.element.LabelOptions = .{
                .tag = "palette_heading",
                .color = .muted,
                .wrap = .none,
            };
            _ = try titan.label(ctx, @src(), ACTIONS_HEADING, heading);
        }
        assert(rows_shown > 0);
        const first = (palette.cursor + 1) -| rows_shown;
        const end = @min(listed.len, first + rows_shown);
        const grouped = palette.level == .models;
        const access = palette.level == .access;
        const command = palette.level == .command;
        const row_height = if (command) ctx.metrics.control_height(.medium) else line;
        if (access) {
            palette.access_targets = .initFill(.none);
            palette.access_layer = ctx.layer;
        }
        for (listed[first..end], first..) |row, index| {
            const mode: ?status_file.Mode = if (access)
                @fromBackingInt(@as(u8, @intCast(index)))
            else
                null;
            const selected = if (mode) |value|
                palette.access_selection == value
            else
                index == palette.cursor;
            // A heading over each provider's models, and over the first row in view.
            if (grouped) if (row_provider(row)) |provider| {
                const before = if (index > first) row_provider(listed[index - 1]) else null;
                const same = if (before) |other| std.mem.eql(u8, other, provider) else false;
                if (!same) try palette.draw_heading(ctx, provider, @intCast(index), status);
            };
            const row_id = try ctx.make_id(@src(), .{ .number = @intCast(index) });
            var row_tree = elements.open(ctx);
            const row_div = div().with_id(row_id).w(.grow).h(.{ .fixed = row_height }).gap(.sm)
                .overflow_x_hidden().bg(if (selected) .selection else .none)
                .rounded(if (ctx.metrics.unit == .pixel) .round else .none);
            if (selected) _ = row_div.tag("palette_selected");
            // Give the rounded label ink room above the cap band.
            if (command and ctx.metrics.unit == .pixel) _ = row_div.pt(.label_overhang);
            if (command) _ = row_div.items_center();
            const row_box = try row_tree.begin_free(ctx, row_div);
            if (mode) |value| palette.access_targets.set(value, row_id);
            if (clickable) {
                const hit = try titan.element.interact(ctx, @src(), row_id, .{ .tab = null });
                if (hit.fired()) picked = row.action;
            }
            const mark = if (row.marked) "●" else " ";
            _ = try titan.label(ctx, @src(), mark, .{ .color = .accent_text, .wrap = .none });
            const full = palette.level == .access and index == @backingInt(status_file.Mode.full);
            const color: titan.command.ColorToken = if (full)
                .warning
            else if (selected)
                .strong
            else
                .text;
            if (palette.level == .models) {
                try draw_model_row(ctx, row, color, palette.filter());
            } else if (row.split > 0) {
                const head = row.label[0..row.split];
                const tail = row.label[row.split..];
                _ = try titan.label(ctx, @src(), head, .{ .color = color, .wrap = .none });
                _ = try titan.label(ctx, @src(), tail, .{ .color = color, .wrap = .none });
            } else {
                const style: MatchStyle = if (command) .center else .line;
                try draw_match(ctx, row.label, palette.filter(), 0, color, .ui, style);
                _ = try titan.label(ctx, @src(), row.detail, .{ .color = .muted, .wrap = .none });
            }
            row_box.end(ctx);
        }
        if (palette.level == .models) {
            if (try draw_thinking(ctx, status, width)) |choice| picked = choice;
        }
        _ = try titan.label(ctx, @src(), hint(palette.level), .{ .color = .faint, .wrap = .none });
        body.end(ctx);
        const action = picked orelse return null;
        ctx.refresh(@src());
        return palette.take(action, status);
    }

    /// A provider's heading in the models level: its name, a check on the provider of the
    /// model in force, and the no-key mark of a provider whose key is not set.
    fn draw_heading(
        palette: *const Palette,
        ctx: *Context,
        provider: []const u8,
        index: u32,
        status: *const Status,
    ) Error!void {
        const model = status.model();
        const active = model.len > provider.len and model[provider.len] == '/' and
            std.mem.startsWith(u8, model, provider);
        var tree = elements.open(ctx);
        defer tree.close();
        const heading = div().key(index).w(.grow).h(.{ .fixed = ctx.metrics.line }).gap(.sm)
            .child(elements.text(palette.provider_name(provider)).tag("palette_provider")
            .text_role(.small).text_color(if (active) .accent_text else .faint)
            .whitespace_nowrap());
        if (active) _ = heading.child(elements.text("✓").text_color(.accent_text)
            .whitespace_nowrap());
        if (palette.providers.key_missing(provider)) _ = heading.child(no_key_mark());
        try tree.lower(ctx, heading);
    }

    fn has_models(palette: *const Palette) bool {
        for (palette.entries.items) |entry| {
            if (entry.kind == .model) return true;
        }
        return false;
    }

    /// What the typed value of the `edit` level takes.
    fn edit_about(palette: *const Palette) []const u8 {
        const entry = &palette.schema.entries[palette.setting];
        return switch (entry.edit) {
            .number => NUMBER_ABOUT,
            .text => "a text",
            .toggle, .choices, .themes, .models => "",
        };
    }
};

const known_catalog = blk: {
    @setEvalBranchQuota(20_000);
    break :blk Catalog.init(&schema_file.KNOWN);
};

/// The rows of this front end at the top level.
const OWN = [OWN_ROWS]Row{
    .{ .label = "settings", .detail = "the settings and their values", .action = .settings },
    .{ .label = "theme", .detail = "the color theme, with a preview", .action = .themes },
    .{
        .label = "grammars",
        .detail = "the tree-sitter grammars of the project's languages",
        .action = .grammars,
    },
};

/// The command palette's rows of the Settings pages: "Settings: PAGE", in page order.
const PAGE_LABELS = blk: {
    const pages = std.enums.values(Page);
    var labels: [pages.len][]const u8 = undefined;
    for (pages, &labels) |page, *label| label.* = "Settings: " ++ page.title();
    break :blk labels;
};
/// The byte where a page row's second text (" PAGE") starts.
const PAGE_SPLIT = "Settings:".len;

comptime {
    assert(1 + PAGE_LABELS.len <= ROWS_MAX);
}

/// The values a number key takes, as a note says them.
const NUMBER_ABOUT =
    std.fmt.comptimePrint("a whole number of {d} or more", .{schema_file.NUMBER_MIN});

fn score_greater(_: void, a: Row, b: Row) bool {
    return a.score > b.score;
}

/// The row after (or before) `cursor` among `count` rows; past an end it wraps to the other.
pub fn step_cursor(cursor: u32, count: usize, up: bool) u32 {
    assert(count > 0);
    const last: u32 = @intCast(count - 1);
    const at = @min(cursor, last);
    if (up) return if (at == 0) last else at - 1;
    return if (at == last) 0 else at + 1;
}

/// The label with the characters that the filter matched in the accent color.
pub fn draw_matched(
    ctx: *Context,
    label: []const u8,
    typed_filter: []const u8,
    color: titan.command.ColorToken,
    role: titan.metrics.TextRole,
) Error!void {
    try draw_match(ctx, label, typed_filter, 0, color, role, .line);
}

/// Like `draw_matched`, keeping the first `skip` bytes unhighlighted in one run.
pub fn draw_matched_skip(
    ctx: *Context,
    label: []const u8,
    typed_filter: []const u8,
    skip: usize,
    color: titan.command.ColorToken,
    role: titan.metrics.TextRole,
) Error!void {
    try draw_match(ctx, label, typed_filter, @min(skip, label.len), color, role, .line);
}

const MatchStyle = enum { line, center };

/// One row of the ⌘K list: the label with its match, and its shortcut or its detail at the end.
const CommandRow = struct {
    palette: *const Palette,
    row: Row,
    index: u32,
    height: f32,
    scale: f32,
    label_buffer: [@import("../../app.zig").TITLE_BYTES_MAX + "…".len]u8 = undefined,
    clicked: bool = false,

    fn render(line: *CommandRow, window: *Window, cx: *elements.Cx(CommandRow)) Element {
        const ctx = window.context();
        const row = line.row;
        const selected = line.index == line.palette.cursor;
        const box = div().key(line.index).w_full().h(.{ .fixed = line.height })
            .px(.row_gap).items_center().gap(.row_gap).rounded(.round).semantic(.button)
            .accessible_label(row.label).on_click(cx.listener(click));
        if (selected) {
            _ = box.tag("palette_selected").bg(.selection);
        } else _ = box.tag("palette_result").hover(.{ .bg = .hover });
        const width = @min(COMMAND_WIDTH * line.scale, ctx.metrics.size.width - 24 * line.scale);
        const label = sidebar.fit_text(ctx, .ui, row.label, width / 2, &line.label_buffer);
        // All UI labels share the renderer’s cap-band baseline in this row.
        const color: ColorToken = if (selected) .strong else .text;
        const plain: MatchText = .{ .label = label, .typed_filter = "", .color = color };
        if (row.split > 0 and row.split < label.len) {
            _ = box.child(plain.segment(label[0..row.split]))
                .child(plain.segment(label[row.split..]));
        } else {
            const filter = line.palette.filter();
            _ = box.child(match_text(.{ .label = label, .typed_filter = filter, .color = color }));
        }
        const keys = if (row.shortcut.len > 0)
            row.shortcut
        else if (row.action == .toggle_changes)
            "⌘D"
        else
            "";
        const end = div().w_full().h_full().items_center().overflow_x_hidden();
        if (keys.len > 0) {
            _ = end.justify_end().child(titan.components.KeyHint.new(keys));
        } else if (row.detail.len > 0) {
            _ = end.child(elements.text(row.detail).text_role(.small).text_color(.muted)
                .whitespace_nowrap());
        }
        return box.child(end);
    }

    fn click(line: *CommandRow, cx: *elements.Cx(CommandRow)) void {
        _ = cx;
        line.clicked = true;
    }
};

/// A label and the filter that it matched.
const MatchText = struct {
    label: []const u8,
    typed_filter: []const u8,
    skip: usize = 0,
    color: ColorToken,
    role: titan.metrics.TextRole = .ui,
    style: MatchStyle = .center,

    fn segment(match: *const MatchText, bytes: []const u8) Element {
        return elements.text(bytes).text_role(match.role).text_color(match.color)
            .whitespace_nowrap();
    }

    fn render(match: *MatchText, window: *Window, cx: *elements.Cx(MatchText)) Element {
        _ = window;
        _ = cx;
        return match_text(match.*);
    }
};

/// The label with the characters that the filter matched in the accent color.
fn match_text(match: MatchText) Element {
    const skip = @min(match.skip, match.label.len);
    var runs_buffer: [FILTER_BYTES_MAX]Span = undefined;
    const found = fuzzy_match(match.label[skip..], match.typed_filter, &runs_buffer);
    const runs = if (found) |matched| matched.runs else &.{};
    if (runs.len == 0) return match.segment(match.label);
    const line = elements.active_window().context().metrics.line;
    const row = if (match.style == .center)
        div().h_full().items_center()
    else
        div().h(.{ .fixed = line });
    var at: u32 = 0;
    const shift: u32 = @intCast(skip);
    for (runs) |run| {
        const run_start = run.start + shift;
        if (run_start > at) _ = row.child(match.segment(match.label[at..run_start]));
        const bytes = match.label[run_start..][0..run.len];
        _ = row.child(match.segment(bytes).tag("palette_match").text_color(.accent_text));
        at = run_start + run.len;
    }
    if (at < match.label.len) _ = row.child(match.segment(match.label[at..]));
    return row;
}

fn command_heading(
    ctx: *Context,
    comptime src: std.lang.SourceLocation,
    text: []const u8,
    status: ?[]const u8,
    height: f32,
) Error!void {
    var tree = elements.open(ctx);
    defer tree.close();
    const label = elements.text(text).text_role(.small).text_color(.muted).whitespace_nowrap();
    const line = TextLine.new(label, height).px(.row_gap).at(src);
    const told = status orelse return tree.lower(ctx, line);
    const note = elements.text(told).text_role(.small).text_color(.muted).whitespace_nowrap();
    try tree.lower(ctx, div().flex_row().w(.grow)
        .child(line.w(.fit))
        .child(TextLine.new(note, height).px(.row_gap).overflow_x_hidden()));
}

fn draw_match(
    ctx: *Context,
    label: []const u8,
    typed_filter: []const u8,
    skip: usize,
    color: ColorToken,
    role: titan.metrics.TextRole,
    style: MatchStyle,
) Error!void {
    var match: MatchText = .{
        .label = label,
        .typed_filter = typed_filter,
        .skip = skip,
        .color = color,
        .role = role,
        .style = style,
    };
    try elements.mount(ctx, MatchText, &match, MatchText.render);
}

fn hint(level: Level) []const u8 {
    return switch (level) {
        .root, .command => "type to filter · ↑↓ · Enter run · Esc close",
        .settings => "type to filter · ↑↓ · Enter open or toggle · Esc close",
        .models, .values => "type to filter · ↑↓ · Enter choose · Esc back",
        .access => "↑↓ · Enter choose · Esc close",
        .themes => "type to filter · ↑↓ preview · Enter choose · Esc restore",
        .edit => "type a value · Enter set · Esc back",
    };
}

/// The models level with no row: a model of a provider with a key is typed, not listed.
/// The mark of a provider with no key: its models are listed, but a turn needs the key.
pub const NO_KEY_MARK = "no key: connect it in Settings → Providers";

/// Names to use until the provider list arrives.
const PROVIDER_NAMES = std.StaticStringMap([]const u8).initComptime(.{
    .{ "anthropic", "Anthropic" },
    .{ "antigravity", "Antigravity" },
    .{ "claude-code", "Claude Code" },
    .{ "claude-subscription", "Claude Subscription (native)" },
    .{ "openai", "OpenAI" },
    .{ "openai-codex", "Codex (ChatGPT login)" },
    .{ "zai", "Z.ai Coding Plan" },
    .{ "zai-api", "Z.ai API" },
});

fn provider_label(provider: []const u8) []const u8 {
    return PROVIDER_NAMES.get(provider) orelse provider;
}

fn provider_less(_: void, left: Row, right: Row) bool {
    return std.mem.lessThan(u8, row_provider(left).?, row_provider(right).?);
}

const MODE_ACTIONS: std.EnumArray(status_file.Mode, []const u8) = .init(.{
    .read_only = "Mode: " ++ status_file.MODE_NAMES[0],
    .ask = "Mode: " ++ status_file.MODE_NAMES[1],
    .auto = "Mode: " ++ status_file.MODE_NAMES[2],
    .full = "Mode: " ++ status_file.MODE_NAMES[3],
});

fn mode_action(mode: status_file.Mode) Action {
    return .{ .chosen = .{ .setting = .{
        .setting = status_file.MODE_SETTING,
        .value = @backingInt(mode),
    } } };
}

const THINKING_ACTIONS: std.EnumArray(Thinking, []const u8) = .init(.{
    .adaptive = "Thinking level: adaptive",
    .off = "Thinking level: off",
    .low = "Thinking level: low",
    .medium = "Thinking level: medium",
    .high = "Thinking level: high",
    .xhigh = "Thinking level: xhigh",
});

fn thinking_action(level: Thinking) Action {
    return .{ .chosen = .{ .thinking = level } };
}

/// Each word can match the provider or the model, by ID or by display name.
fn matches_model(row: Row, provider: []const u8, needle: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, needle, " \t\r\n");
    while (words.next()) |word| {
        if (find_folded(row.label, word, 0) != null) continue;
        if (find_folded(row.detail, word, 0) != null) continue;
        if (find_folded(provider, word, 0) == null) return false;
    }
    return true;
}

fn draw_model_row(
    ctx: *Context,
    row: Row,
    color: titan.command.ColorToken,
    filter_text: []const u8,
) Error!void {
    const provider = row_provider(row) orelse {
        try draw_matched(ctx, row.label, filter_text, color, .ui);
        _ = try titan.label(ctx, @src(), row.detail, .{ .color = .muted, .wrap = .none });
        return;
    };
    const id = row.label[provider.len + 1 ..];
    const name = std.mem.cutSuffix(u8, row.detail, " (latest)") orelse row.detail;
    const display = if (name.len > 0) name else id;
    _ = try titan.label(ctx, @src(), display, .{ .color = color, .wrap = .none });
    if (!std.mem.eql(u8, display, id)) {
        _ = try titan.label(ctx, @src(), id, .{ .color = .muted, .wrap = .none });
    }
}

fn draw_thinking(ctx: *Context, status: *const Status, width: f32) Error!?Action {
    const options = status.thinking_options();
    if (options.count() == 0) return null;
    const read_only = status.thinking_read_only();
    const current = if (read_only) .adaptive else status.thinking_level();
    const extra = !options.contains(current);
    const source = if (read_only) "" else status.thinking_source();
    var buffer: [status_file.THINKING_LABEL_BYTES_MAX]u8 = undefined;
    const title = if (source.len == 0)
        "Thinking"
    else
        std.mem.print(&buffer, "Thinking · {s}", .{source}) catch unreachable;
    _ = try titan.label(ctx, @src(), title, .{ .color = .muted, .wrap = .none });

    // Size for the widest label and the button padding. Keep the choices in order on wrap.
    const segment = ctx.text_size(.small, "adaptive").width + 2 * ctx.metrics.line;
    const limit: usize = @intFromFloat(@min(@as(f32, 6), @max(1, width / segment)));
    var index: usize = 0;
    var picked: ?Action = null;
    var levels: [std.enums.values(Thinking).len]Thinking = undefined;
    var iterator = options.iterator();
    while (iterator.next()) |level| : (index += 1) levels[index] = level;
    if (extra) {
        levels[index] = current;
        index += 1;
    }
    var row: usize = 0;
    while (row < index) : (row += limit) {
        var tree = elements.open(ctx);
        defer tree.close();
        var line = try tree.begin(ctx, div().key(row));
        defer line.end(ctx);
        for (levels[row..@min(row + limit, index)]) |level| {
            if (try titan.Button.wide(ctx, @src(), @tagName(level), .{
                .key = .{ .number = @backingInt(level) },
                .role = .small,
                .size = .compact,
                .on = level == current,
                .disabled = read_only,
            })) picked = thinking_action(level);
        }
    }
    return picked;
}

const ModelListSize = struct { height: f32, cursor_top: f32 };
const ModelView = struct { scale: f32, height: f32, content: ModelListSize };

fn model_list_size(
    rows_now: []const Row,
    cursor: u32,
    row: f32,
    head: f32,
    row_gap: f32,
) ModelListSize {
    var size: ModelListSize = .{ .height = 0, .cursor_top = 0 };
    var has_any = false;
    for (rows_now, 0..) |_, index| {
        if (picker_heading(rows_now, index) != null) {
            if (has_any) size.height += row_gap;
            has_any = true;
            size.height += head;
        }
        if (has_any) size.height += row_gap;
        has_any = true;
        if (index == cursor) size.cursor_top = size.height;
        size.height += row;
    }
    size.height = @max(size.height, row);
    return size;
}

fn picker_heading(rows_now: []const Row, index: usize) ?[]const u8 {
    const provider = row_provider(rows_now[index]) orelse return null;
    if (index == 0) return provider;
    const previous = row_provider(rows_now[index - 1]) orelse return provider;
    return if (std.mem.eql(u8, provider, previous)) null else provider;
}

fn no_key_mark() Element {
    return elements.text(NO_KEY_MARK).tag("palette_no_key").text_role(.small)
        .text_color(.warning).whitespace_nowrap();
}

fn picker_check() Element {
    return elements.text("✓").icon(.check).text_color(.accent_text);
}

/// The thinking levels of the model picker: a column beside the list, a title and one row per
/// level with a check on the level in force, each row as wide as the widest level.
const ThinkingColumn = struct {
    levels: [std.enums.values(Thinking).len]Thinking = undefined,
    count: u8 = 0,
    current: Thinking,
    read_only: bool,
    is_active_model: bool = false,
    title: []const u8,
    model_label: []const u8 = "",
    context_window: i64 = 0,
    /// The width of the rows, from the widest label, the check and the row insets.
    width: f32 = 0,
    /// The title band and the rows; 0 with no level.
    height: f32 = 0,

    const ROW_HEIGHT: f32 = 38;
    const TITLE_HEIGHT: f32 = 24;
    const SPEC_HEIGHT: f32 = 58;
    /// The box of `picker_check`.
    const CHECK_WIDTH: f32 = 16;

    fn visible(column: *const ThinkingColumn) bool {
        return column.count > 0 or column.model_label.len > 0;
    }

    fn init(
        ctx: *Context,
        status: *const Status,
        palette: *const Palette,
        highlighted: ?Row,
        scale: f32,
        title_buffer: *[status_file.THINKING_LABEL_BYTES_MAX]u8,
    ) ThinkingColumn {
        const read_only = status.thinking_read_only();
        const source = if (read_only) "" else status.thinking_source();
        const title = if (source.len == 0)
            "Thinking"
        else
            std.mem.print(title_buffer, "Thinking · {s}", .{source}) catch unreachable;

        var inspected_full: []const u8 = status.model();
        var model_label: []const u8 = status.model_chip_name();
        var ctx_win: i64 = status.context_window;
        var inspected_from_row = false;

        if (highlighted) |row| {
            switch (row.action) {
                .chosen => |chosen| switch (chosen) {
                    .model => |mi| if (mi < palette.entries.items.len) {
                        const entry = palette.entries.items[mi];
                        inspected_full = palette.text(entry.name);
                        const detail = palette.text(entry.detail);
                        if (detail.len > 0) {
                            model_label = detail;
                        } else if (std.mem.cutScalar(u8, inspected_full, '/')) |parts| {
                            model_label = parts[1];
                        } else {
                            model_label = inspected_full;
                        }
                        ctx_win = entry.context_window;
                        if (ctx_win <= 0 and std.mem.eql(u8, inspected_full, status.model())) {
                            ctx_win = status.context_window;
                        }
                        inspected_from_row = true;
                    },
                    else => {},
                },
                else => {},
            }
        }
        if (!inspected_from_row and ctx_win <= 0) {
            for (palette.entries.items) |entry| {
                if (entry.kind != .model) continue;
                if (std.mem.eql(u8, palette.text(entry.name), status.model())) {
                    ctx_win = entry.context_window;
                    break;
                }
            }
        }

        const active_model = if (palette.picked_model().len > 0)
            palette.picked_model()
        else
            status.model();
        const session_has_model = active_model.len > 0;
        const is_active_model = session_has_model and
            inspected_full.len > 0 and
            std.mem.eql(u8, inspected_full, active_model);
        const is_confirmed_session_model = status.model().len > 0 and
            std.mem.eql(u8, inspected_full, status.model());
        var column: ThinkingColumn = .{
            .current = if (read_only) .adaptive else status.thinking_level(),
            .read_only = read_only,
            .is_active_model = is_active_model,
            .title = if (session_has_model) title else "Model details",
            .model_label = model_label,
            .context_window = ctx_win,
        };
        const options = if (session_has_model)
            Status.thinking_options_for(inspected_full)
        else
            status_file.ThinkingSet.empty;
        if (options.count() == 0 and column.model_label.len == 0) return column;
        var iterator = options.iterator();
        while (iterator.next()) |level| {
            column.levels[column.count] = level;
            column.count += 1;
        }
        if (options.count() > 0 and is_confirmed_session_model and
            !options.contains(column.current))
        {
            column.levels[column.count] = column.current;
            column.count += 1;
        }
        const metrics = &ctx.metrics;
        const inset = 2 * metrics.gap(.row_gap);
        var label: f32 = 0;
        for (column.levels[0..column.count]) |level| {
            label = @max(label, metrics.text_width(ctx.text_size(.ui, @tagName(level)).width));
            const sub_w = ctx.text_size(.small, effort_subtitle(level)).width;
            label = @max(label, metrics.text_width(sub_w));
        }
        const row_width = inset + label + metrics.gap(.md) + CHECK_WIDTH * scale;
        const heading = inset + metrics.text_width(ctx.text_size(.small, title).width);
        const min_col = metrics.px(196, 0);
        column.width = @ceil(@max(min_col, @max(row_width, heading)));
        const rows_h: f32 = if (column.count > 0)
            ROW_HEIGHT * @as(f32, @floatFromInt(column.count))
        else
            ROW_HEIGHT;
        column.height = (TITLE_HEIGHT + rows_h + SPEC_HEIGHT) * scale;
        return column;
    }

    /// The column with the gap and the rule before it; 0 when hidden.
    fn outer_width(column: *const ThinkingColumn, ctx: *const Context) f32 {
        if (!column.visible()) return 0;
        const metrics = &ctx.metrics;
        return 2 * metrics.gap(.toolbar_pad) + titan.components.Rule.hairline(ctx) + column.width;
    }

    fn draw(column: *const ThinkingColumn, ctx: *Context, scale: f32) Error!?Action {
        if (!column.visible()) return null;
        var tree = elements.open(ctx);
        defer tree.close();
        const rule = titan.components.Rule.v(titan.components.Rule.hairline(ctx));
        try tree.lower(ctx, div().h(.grow).px(.toolbar_pad).child(rule));
        var rows = try tree.begin(ctx, div().flex_col().tag("model_thinking")
            .w(.{ .fixed = column.width }).h(.grow).overflow_y_hidden());
        defer rows.end(ctx);
        const title = elements.text(column.title).tag("model_thinking_title").text_role(.small)
            .text_color(.faint_text).whitespace_nowrap();
        try rows.lower(ctx, div().w(.grow).h(.{ .fixed = TITLE_HEIGHT * scale }).px(.row_gap)
            .pt(.sm).items_center().overflow_x_hidden().child(title));
        var picked: ?Action = null;
        if (column.count > 0) {
            for (column.levels[0..column.count]) |level| {
                if (try column.draw_row(ctx, level, scale)) picked = thinking_action(level);
            }
        } else {
            try rows.lower(ctx, div().w(.grow).h(.{ .fixed = ROW_HEIGHT * scale }).px(.row_gap)
                .items_center().overflow_x_hidden()
                .child(elements.text("No reasoning options").text_role(.small)
                .text_color(.faint_text).whitespace_nowrap()));
        }
        try titan.spacer(ctx, @src(), .none);
        if (column.model_label.len > 0) {
            var ctx_win_buf: [16]u8 = undefined;
            var ctx_buf: [48]u8 = undefined;
            const kind_suffix = if (column.count > 0) "Reasoning" else "Standard";
            const ctx_line = if (column.context_window > 0)
                std.mem.print(&ctx_buf, "{s} ctx · {s}", .{
                    format_ctx_window(&ctx_win_buf, column.context_window),
                    kind_suffix,
                }) catch kind_suffix
            else
                std.mem.print(&ctx_buf, "{s} · Tools", .{kind_suffix}) catch kind_suffix;
            try rows.lower(ctx, div().tag("model_spec_box").flex_col().w(.grow).p(.sm).gap(.xs)
                .bg(.input).border(.thin).border_color(.border_variant).overlay_border()
                .rounded(.group).overflow_x_hidden()
                .child(elements.text(column.model_label).text_role(.small).text_color(.strong)
                    .whitespace_nowrap())
                .child(elements.text(ctx_line).text_role(.small).text_color(.faint_text)
                .whitespace_nowrap()));
        }
        return picked;
    }

    fn draw_row(
        column: *const ThinkingColumn,
        ctx: *Context,
        level: Thinking,
        scale: f32,
    ) Error!bool {
        const name = @tagName(level);
        const sub = effort_subtitle(level);
        const id = try ctx.make_id(@src(), .{ .number = @backingInt(level) });
        const disabled = column.read_only or !column.is_active_model;
        const hit = try titan.element.interact(ctx, @src(), id, .{
            .tab = null,
            .disabled = disabled,
        });
        const on = column.is_active_model and level == column.current;
        const tag = switch (level) {
            inline else => |value| "model_effort_" ++ @tagName(value),
        };
        var tree = elements.open(ctx);
        defer tree.close();
        const fill: ColorToken = if (on)
            .selection
        else if (hit.hovered and !disabled)
            .hover
        else
            .none;
        const ink: ColorToken = if (disabled)
            .faint_text
        else if (on)
            .strong
        else
            .text;
        // The check keeps its slot when it is off, so a label does not move with the choice.
        const check = div().w(.{ .fixed = CHECK_WIDTH * scale }).h(.grow).items_center();
        if (on) _ = check.child(picker_check());
        const top_row = div().flex_row().w(.grow).items_center().gap(.sm)
            .child(elements.text(name).text_color(ink).whitespace_nowrap().w(.grow))
            .child(check);
        try tree.lower(ctx, div().with_id(id).tag(tag).semantic(.button).accessible_label(name)
            .flex_col().w(.grow).h(.{ .fixed = ROW_HEIGHT * scale }).px(.row_gap).py(.xs)
            .justify_center().overflow_x_hidden().bg(fill).rounded(.round)
            .child(top_row)
            .child(elements.text(sub).text_role(.small).text_color(.faint_text)
            .whitespace_nowrap()));
        // A draft can save its effective default explicitly, even when it is checked.
        return !disabled and hit.fired();
    }
};

fn effort_subtitle(level: Thinking) []const u8 {
    return switch (level) {
        .adaptive => "Auto-tuned depth",
        .off => "Direct reply",
        .low => "Fast · light reasoning",
        .medium => "Balanced depth",
        .high => "Deep analysis",
        .xhigh => "Maximum reasoning",
    };
}

fn format_ctx_window(buf: *[16]u8, tokens: i64) []const u8 {
    if (tokens >= 1_000_000) {
        const m = @divTrunc(tokens, 1_000_000);
        return std.mem.print(buf, "{d}M", .{m}) catch "1M";
    }
    if (tokens >= 1_000) {
        const k = @divTrunc(tokens, 1_000);
        return std.mem.print(buf, "{d}k", .{k}) catch "1k";
    }
    return std.mem.print(buf, "{d}", .{tokens}) catch "";
}

/// The provider part of a models-level row; null: a typed row.
fn row_provider(row: Row) ?[]const u8 {
    if (row.action != .chosen or row.action.chosen != .model) return null;
    const slash = std.mem.findScalar(u8, row.label, '/') orelse return null;
    return row.label[0..slash];
}

/// The providers of `rows`, counted up to 2.
fn providers_count(rows: []const Row) u8 {
    var first: ?[]const u8 = null;
    for (rows) |row| {
        const provider = row_provider(row) orelse continue;
        const seen = first orelse {
            first = provider;
            continue;
        };
        if (!std.mem.eql(u8, seen, provider)) return 2;
    }
    return if (first == null) 0 else 1;
}

pub const NO_MODEL_TEXT = "No model listed: type provider/id, such as anthropic/MODEL";
/// What a list with no row for the typed text says.
const NO_MATCH_TEXT = "No match: type fewer letters";

/// `provider/id`: a provider, a slash and an id, with no space or control byte.
fn model_shaped(bytes: []const u8) bool {
    const slash = std.mem.findScalar(u8, bytes, '/') orelse return false;
    if (slash == 0 or slash + 1 == bytes.len) return false;
    for (bytes) |byte| {
        if (byte <= ' ' or byte == 0x7f) return false;
    }
    return true;
}

/// How a filter matches a label.
pub const MatchKind = enum(u8) {
    /// The label starts with the filter.
    prefix,
    /// The label holds the filter at the start of a word (after `/ _ - . :` or a space).
    word_start,
    /// The label holds the filter inside a word.
    substring,
    /// The label holds the filter's characters in order, with gaps.
    subsequence,
};

pub const Match = struct {
    kind: MatchKind,
    /// The matched bytes of the label, in order; adjacent runs are one.
    runs: []const Span,
};

/// How `needle` matches `label`, with ASCII letters of either case equal; null: no match. A
/// codepoint of the needle matches whole: a run never splits a codepoint of the label.
pub fn fuzzy_match(label: []const u8, needle: []const u8, runs: *[FILTER_BYTES_MAX]Span) ?Match {
    assert(needle.len <= FILTER_BYTES_MAX);
    if (needle.len == 0) return .{ .kind = .prefix, .runs = runs[0..0] };
    if (find_folded(label, needle, 0)) |first| {
        // A later place at a word start matches better than the first inside a word.
        var start = first;
        if (!word_start(label, first)) {
            var from = first + 1;
            for (0..label.len) |_| {
                const later = find_folded(label, needle, from) orelse break;
                if (word_start(label, later)) {
                    start = later;
                    break;
                }
                from = later + 1;
            }
        }
        runs[0] = .{ .start = @intCast(start), .len = @intCast(needle.len) };
        const kind: MatchKind = if (start == 0)
            .prefix
        else if (word_start(label, start)) .word_start else .substring;
        return .{ .kind = kind, .runs = runs[0..1] };
    }
    // For paths, prefer matching inside the basename when the whole needle fits there
    // (reference: src/trigger/mention.odin match, testdata/headless/mention_paths.txt:11-12).
    var start_at: usize = 0;
    if (std.mem.findScalarLast(u8, label, '/')) |slash| {
        const base_start = slash + 1;
        var probe: usize = base_start;
        var check = needle;
        var fits = true;
        for (0..FILTER_BYTES_MAX) |_| {
            if (check.len == 0) break;
            const seq = std.unicode.utf8ByteSequenceLength(check[0]) catch 1;
            const piece = check[0..@min(seq, check.len)];
            const hit = find_folded(label, piece, probe) orelse {
                fits = false;
                break;
            };
            probe = hit + piece.len;
            check = check[piece.len..];
        }
        if (fits and check.len == 0) start_at = base_start;
    }
    var count: usize = 0;
    var at: usize = start_at;
    var rest = needle;
    for (0..FILTER_BYTES_MAX) |_| {
        if (rest.len == 0) break;
        const sequence = std.unicode.utf8ByteSequenceLength(rest[0]) catch 1;
        const piece = rest[0..@min(sequence, rest.len)];
        const start = find_folded(label, piece, at) orelse return null;
        const extends = count > 0 and runs[count - 1].start + runs[count - 1].len == start;
        if (extends) {
            runs[count - 1].len += @intCast(piece.len);
        } else {
            runs[count] = .{ .start = @intCast(start), .len = @intCast(piece.len) };
            count += 1;
        }
        at = start + piece.len;
        rest = rest[piece.len..];
    }
    assert(rest.len == 0);
    return .{ .kind = .subsequence, .runs = runs[0..count] };
}

/// Shorter text matches too many ids by chance.
const ID_NEEDLE_BYTES_MIN = 4;

/// How well a part of a session id matches, as `match_score`; null: the id does not have it.
pub fn id_score(id: []const u8, needle: []const u8) ?i32 {
    if (needle.len < ID_NEEDLE_BYTES_MIN) return null;
    const at = find_folded(id, needle, 0) orelse return null;
    const run: [1]Span = .{.{ .start = @intCast(at), .len = @intCast(needle.len) }};
    return match_score(id, .{ .kind = if (at == 0) .prefix else .substring, .runs = &run });
}
/// How well `found` matches `label`, the higher the better: the whole filter in one place beats
/// its characters with gaps; in one place, the label's start beats a word start, which beats
/// the inside of a word; with gaps, each run at a word start and each adjacent character gain,
/// each gap loses; a longer label loses a little. No filter: 0, the list order stays.
pub fn match_score(label: []const u8, found: Match) i32 {
    if (found.runs.len == 0) return 0;
    const length_cost: i32 = @intCast(@divFloor(@min(label.len, LABEL_SCORED_BYTES_MAX), 4));
    switch (found.kind) {
        .prefix, .word_start, .substring => {
            const matched: i32 = @intCast(found.runs[0].len);
            const place: i32 = switch (found.kind) {
                .prefix => 60,
                .word_start => 40,
                .substring, .subsequence => 0,
            };
            return 100 + 8 * matched + place - length_cost;
        },
        .subsequence => {
            var score: i32 = 20;
            for (found.runs, 0..) |run, index| {
                if (word_start(label, run.start)) score += 12;
                const run_text = label[run.start..][0..run.len];
                const codepoints = std.unicode.utf8CountCodepoints(run_text) catch run_text.len;
                score += 10 * @as(i32, @intCast(codepoints - 1));
                if (index > 0) {
                    const before = found.runs[index - 1];
                    const gap = run.start - (before.start + before.len);
                    score -= @intCast(@min(gap, 20));
                }
            }
            return score - length_cost;
        },
    }
}

/// The label bytes that count against a match's score.
const LABEL_SCORED_BYTES_MAX = 1024;

/// A word starts at `at`: the label's start, or after `/ _ - . :` or a space.
fn word_start(label: []const u8, at: usize) bool {
    assert(at < label.len);
    if (at == 0) return true;
    return switch (label[at - 1]) {
        '/', '_', '-', '.', ':', ' ' => true,
        else => false,
    };
}

/// The first place at or after `from` where `haystack` holds `needle`, with ASCII letters of
/// either case equal.
fn find_folded(haystack: []const u8, needle: []const u8, from: usize) ?usize {
    assert(needle.len > 0);
    if (from > haystack.len or needle.len > haystack.len - from) return null;
    for (from..haystack.len - needle.len + 1) |start| {
        if (std.ascii.eqlIgnoreCase(haystack[start..][0..needle.len], needle)) return start;
    }
    return null;
}

/// The length of `bytes` without its last codepoint.
fn drop_last_codepoint(bytes: []const u8) u8 {
    var len = bytes.len;
    while (len > 0) {
        len -= 1;
        // A continuation byte is part of the codepoint before it.
        if (bytes[len] & 0xC0 != 0x80) break;
    }
    return @intCast(len);
}

const testing = std.testing;

test {
    _ = @import("../../pages/settings/settings_window_test.zig");
    _ = providers_file;
}

/// A filter typed in place.
fn set_filter(palette: *Palette, typed_filter: []const u8) void {
    @memcpy(palette.filter_bytes[0..typed_filter.len], typed_filter);
    palette.filter_len = @intCast(typed_filter.len);
}

fn labels_equal(wanted: []const []const u8, listed: []const Row) !void {
    try testing.expectEqual(wanted.len, listed.len);
    for (wanted, listed) |label, row| try testing.expectEqualStrings(label, row.label);
}

test "palette: the top rows are the commands, the skills as skill:NAME and the own rows; the settings level lists each setting" {
    const gpa = testing.allocator;
    var palette: Palette = .{};
    defer palette.deinit(gpa);
    var status: Status = .{};
    const commands: wire.CommandsListResult = .{
        .commands = &.{
            .{ .name = "ymir-mode", .description = "Set the mode" },
            .{ .name = "compact", .description = "Compact the context" },
        },
        .skills = &.{.{ .name = "zig-lang", .description = "Zig" }},
    };
    try palette.fill(gpa, commands, .{}, &.{});
    var buffer: [ROWS_MAX]Row = undefined;
    // `ymir-` commands are the front ends' own protocol: no row.
    const top = palette.top_rows("", &status, &buffer);
    try labels_equal(&.{ "compact", "skill:zig-lang", "settings", "theme", "grammars" }, top);
    try testing.expectEqualStrings("Compact the context", top[0].detail);
    try testing.expectEqualStrings("Zig", top[1].detail);
    try testing.expectEqual(Action{ .insert = 1 }, top[1].action);
    try testing.expectEqual(Action.settings, top[2].action);
    try testing.expectEqual(Action.themes, top[3].action);
    try testing.expectEqual(Action.grammars, top[4].action);
    // The word after `/` filters them.
    try labels_equal(&.{"skill:zig-lang"}, palette.top_rows("zig", &status, &buffer));
    try testing.expectEqual(0, palette.top_rows("qqq", &status, &buffer).len);

    palette.open_settings();
    try testing.expectEqual(Level.settings, palette.level);
    palette.schema.take("search", .{ .string = "rg" });
    status.set_setting(.{ .key = "model", .value = .{ .string = "fake/one" } });
    const listed = palette.rows(&status, &buffer);
    var visible_count: usize = 0;
    for (schema_file.KNOWN.slice()) |*known| {
        if (!settings_index.is_hidden_key(known.key())) visible_count += 1;
    }
    try testing.expectEqual(visible_count, listed.len);
    try testing.expectEqualStrings("model", listed[0].label);
    try testing.expectEqualStrings("fake/one", listed[0].detail);
    var search_detail: ?[]const u8 = null;
    for (listed) |row| {
        if (std.mem.eql(u8, row.label, "search")) search_detail = row.detail;
    }
    try testing.expectEqualStrings("rg", search_detail.?);
}

test "palette: the better match first; a tie keeps the list order" {
    const gpa = testing.allocator;
    var palette: Palette = .{};
    defer palette.deinit(gpa);
    var status: Status = .{};
    const commands: wire.CommandsListResult = .{
        .commands = &.{
            .{ .name = "ymir-mode" },
            .{ .name = "review" },
            .{ .name = "reload_settings" },
            .{ .name = "mode" },
        },
    };
    const settings = [_]wire.SettingSchema{
        .{ .key = "mo_de_x", .type = .string, .scopes = &.{.session} },
        .{ .key = "alpha_mode", .type = .string, .scopes = &.{.session} },
        .{ .key = "mode", .type = .string, .scopes = &.{.session} },
        .{ .key = "xmodex", .type = .string, .scopes = &.{.session} },
        .{ .key = "other", .type = .string, .scopes = &.{.session} },
    };
    try palette.fill(gpa, commands, .{}, &settings);
    var buffer: [ROWS_MAX]Row = undefined;
    // The settings row starts with "set": it comes before the command that holds it.
    const set = palette.top_rows("set", &status, &buffer);
    try labels_equal(&.{ "settings", "reload_settings" }, set);
    try testing.expectEqual(Action.settings, set[0].action);
    // The top rows have no setting.
    try labels_equal(&.{"mode"}, palette.top_rows("MODE", &status, &buffer));
    // The label's start, a word start (the shorter label first, then the list order), the
    // inside of a word, the characters with gaps.
    palette.open_settings();
    set_filter(&palette, "MODE");
    const kept = palette.rows(&status, &buffer);
    try labels_equal(&.{ "mode", "alpha_mode", "xmodex", "mo_de_x" }, kept);
    try testing.expect(kept[0].action == .open);
    set_filter(&palette, "zz");
    try testing.expectEqual(0, palette.rows(&status, &buffer).len);
}

test "palette: the matched bytes of a label, whole codepoints, adjacent runs as one" {
    var runs: [FILTER_BYTES_MAX]Span = undefined;
    const prefix = fuzzy_match("search", "SEA", &runs).?;
    try testing.expectEqual(MatchKind.prefix, prefix.kind);
    try testing.expectEqualSlices(Span, &.{.{ .start = 0, .len = 3 }}, prefix.runs);
    const word = fuzzy_match("sandbox_net", "net", &runs).?;
    try testing.expectEqual(MatchKind.word_start, word.kind);
    try testing.expectEqualSlices(Span, &.{.{ .start = 8, .len = 3 }}, word.runs);
    // A later word start wins over the first place, inside a word.
    const later = fuzzy_match("internet_net", "net", &runs).?;
    try testing.expectEqual(MatchKind.word_start, later.kind);
    try testing.expectEqualSlices(Span, &.{.{ .start = 9, .len = 3 }}, later.runs);
    const substring = fuzzy_match("internet", "net", &runs).?;
    try testing.expectEqual(MatchKind.substring, substring.kind);
    try testing.expectEqualSlices(Span, &.{.{ .start = 5, .len = 3 }}, substring.runs);
    const gaps = fuzzy_match("sandbox_net", "sbn", &runs).?;
    try testing.expectEqual(MatchKind.subsequence, gaps.kind);
    const gap_runs = [_]Span{
        .{ .start = 0, .len = 1 },
        .{ .start = 4, .len = 1 },
        .{ .start = 8, .len = 1 },
    };
    try testing.expectEqualSlices(Span, &gap_runs, gaps.runs);
    // "é" is two bytes: it matches whole, and joins the run before it.
    const wide = fuzzy_match("aéxb", "aéb", &runs).?;
    try testing.expectEqual(MatchKind.subsequence, wide.kind);
    const wide_runs = [_]Span{ .{ .start = 0, .len = 3 }, .{ .start = 4, .len = 1 } };
    try testing.expectEqualSlices(Span, &wide_runs, wide.runs);
    try testing.expectEqual(null, fuzzy_match("abc", "x", &runs));
    try testing.expectEqual(null, fuzzy_match("ab", "ba", &runs));
    try testing.expectEqual(0, fuzzy_match("abc", "", &runs).?.runs.len);
}

test "palette: a match's score: start, word start, inside, gaps; a shorter label; no filter is 0" {
    var runs: [FILTER_BYTES_MAX]Span = undefined;
    const prefix = match_score("netx", fuzzy_match("netx", "net", &runs).?);
    const word = match_score("a_net", fuzzy_match("a_net", "net", &runs).?);
    const inside = match_score("anet", fuzzy_match("anet", "net", &runs).?);
    const gaps = match_score("nxext", fuzzy_match("nxext", "net", &runs).?);
    try testing.expect(prefix > word);
    try testing.expect(word > inside);
    try testing.expect(inside > gaps);
    const short = match_score("net", fuzzy_match("net", "net", &runs).?);
    const long = match_score("net_and_more", fuzzy_match("net_and_more", "net", &runs).?);
    try testing.expect(short > long);
    // With gaps: a run at a word start and adjacent characters gain; a wider gap loses.
    const at_words = match_score("n_e_t", fuzzy_match("n_e_t", "net", &runs).?);
    const adjacent = match_score("nexxt", fuzzy_match("nexxt", "net", &runs).?);
    const wide = match_score("nxxexxt", fuzzy_match("nxxexxt", "net", &runs).?);
    try testing.expect(at_words > wide);
    try testing.expect(adjacent > wide);
    try testing.expectEqual(0, match_score("abc", fuzzy_match("abc", "", &runs).?));
}

test "palette: Up and Down wrap at the ends" {
    try testing.expectEqual(4, step_cursor(0, 5, true));
    try testing.expectEqual(0, step_cursor(4, 5, false));
    try testing.expectEqual(1, step_cursor(0, 5, false));
    try testing.expectEqual(3, step_cursor(4, 5, true));
    // A cursor past the last row (fewer rows after a filter) moves from the last row.
    try testing.expectEqual(3, step_cursor(9, 5, true));
    try testing.expectEqual(0, step_cursor(0, 1, false));
}

test "palette: Enter opens a level in place; Escape comes back to its filter and row; the breadcrumb" {
    const gpa = testing.allocator;
    var palette: Palette = .{};
    defer palette.deinit(gpa);
    var status: Status = .{};
    status.set_setting(.{ .key = "search", .value = .{ .string = "rg" } });
    try palette.fill(gpa, .{}, .{}, &.{});
    palette.open_settings();
    var path_buffer: [BREADCRUMB_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings("Settings", palette.breadcrumb(&path_buffer));
    try testing.expectEqual(0, palette.filter().len);
    set_filter(&palette, "sea");
    var buffer: [ROWS_MAX]Row = undefined;
    const listed = palette.rows(&status, &buffer);
    try testing.expectEqualStrings("search", listed[0].label);
    try testing.expectEqual(null, palette.open_setting(listed[0].action.open, &status));
    try testing.expectEqual(Level.values, palette.level);
    try testing.expectEqual(DEPTH_MAX, palette.depth);
    try testing.expectEqualStrings("Settings › search", palette.breadcrumb(&path_buffer));
    // The cursor starts on the value in force.
    try testing.expectEqual(1, palette.cursor);
    try labels_equal(&.{ "fff", "rg", "builtin" }, palette.rows(&status, &buffer));
    try testing.expect(palette.rows(&status, &buffer)[1].marked);
    palette.back();
    try testing.expectEqual(Level.settings, palette.level);
    try testing.expectEqualStrings("sea", palette.filter());
    try testing.expectEqual(0, palette.cursor);
    palette.back();
    try testing.expect(!palette.shown);
    try testing.expectEqual(Level.settings, palette.level);
    try testing.expectEqual(1, drop_last_codepoint("aé"));
}

test "palette: Enter on a boolean writes its other value at the key's scope, and the level stays" {
    const gpa = testing.allocator;
    var palette: Palette = .{};
    defer palette.deinit(gpa);
    var status: Status = .{};
    const settings = [_]wire.SettingSchema{
        .{
            .key = "codemode_preferred",
            .type = .boolean,
            .scopes = &.{ .global, .session },
            .default = .{ .bool = true },
        },
        .{ .key = "auto_download", .type = .boolean, .scopes = &.{ .global, .project } },
    };
    try palette.fill(gpa, .{}, .{}, &settings);
    palette.open_settings();
    const preferred = palette.open_setting(0, &status).?;
    const turned_off: Action = .{ .chosen = .{ .toggle = .{ .entry = 0, .on = false } } };
    try testing.expectEqual(turned_off, preferred);
    try testing.expectEqual(Level.settings, palette.level);
    const preferred_write = palette.write_of(preferred.chosen).?;
    try testing.expectEqualStrings("codemode_preferred", preferred_write.key);
    try testing.expectEqual(wire.Value{ .bool = false }, preferred_write.value);
    try testing.expectEqual(wire.WriteScope.session, preferred_write.scope);
    // No value known: Enter turns it on, at the project's layer (the key has no session one).
    const download = palette.open_setting(1, &status).?;
    const download_write = palette.write_of(download.chosen).?;
    try testing.expectEqual(wire.Value{ .bool = true }, download_write.value);
    try testing.expectEqual(wire.WriteScope.project, download_write.scope);
}

test "palette: a typed number out of its bounds stays with a note; one in them closes and writes" {
    const gpa = testing.allocator;
    var palette: Palette = .{};
    defer palette.deinit(gpa);
    var status: Status = .{};
    const settings = [_]wire.SettingSchema{
        .{
            .key = "review_timeout",
            .type = .integer,
            .scopes = &.{.session},
            .default = .{ .integer = 15 },
        },
        .{ .key = "fallback", .type = .string, .scopes = &.{.session} },
    };
    try palette.fill(gpa, .{}, .{}, &settings);
    palette.open_settings();
    try testing.expectEqual(null, palette.open_setting(0, &status));
    try testing.expectEqual(Level.edit, palette.level);
    var path_buffer: [BREADCRUMB_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings("Settings › review_timeout", palette.breadcrumb(&path_buffer));
    // The value in force, to change in place.
    try testing.expectEqualStrings("15", palette.filter());
    // The server's rule: an integer of 1 or more, with no top bound but the i64's.
    set_filter(&palette, "0");
    try testing.expectEqual(null, palette.commit_edit());
    const below = "review_timeout: 0 is out of bounds: a whole number of 1 or more";
    try testing.expectEqualStrings(below, palette.note());
    try testing.expectEqual(Level.edit, palette.level);
    set_filter(&palette, "ten");
    try testing.expectEqual(null, palette.commit_edit());
    const word = "review_timeout: a whole number of 1 or more";
    try testing.expectEqualStrings(word, palette.note());
    set_filter(&palette, "9223372036854775808");
    try testing.expectEqual(null, palette.commit_edit());
    try testing.expectEqualStrings(word, palette.note());
    set_filter(&palette, "2000");
    try testing.expect(palette.commit_edit() != null);
    try testing.expectEqual(Level.settings, palette.level);
    try testing.expect(!palette.shown);
    palette.open_settings();
    try testing.expectEqual(null, palette.open_setting(0, &status));
    set_filter(&palette, "30");
    const chosen = palette.commit_edit().?;
    try testing.expect(!palette.shown);
    try testing.expectEqual(0, palette.note().len);
    const write = palette.write_of(chosen.chosen).?;
    try testing.expectEqualStrings("review_timeout", write.key);
    try testing.expectEqual(wire.Value{ .integer = 30 }, write.value);
    try testing.expectEqual(wire.WriteScope.session, write.scope);

    // A text: empty is no value; another text writes.
    palette.open_settings();
    try testing.expectEqual(null, palette.open_setting(1, &status));
    try testing.expectEqual(null, palette.commit_edit());
    try testing.expectEqualStrings("fallback: type a value", palette.note());
    set_filter(&palette, "anthropic/x");
    const text_chosen = palette.commit_edit().?;
    const text_write = palette.write_of(text_chosen.chosen).?;
    try testing.expectEqualStrings("anthropic/x", text_write.value.string);
}

test "palette: new settings keep a setting's level on its key; with no such key the top shows" {
    const gpa = testing.allocator;
    var palette: Palette = .{};
    defer palette.deinit(gpa);
    var status: Status = .{};
    palette.open_settings();
    _ = palette.open_setting(palette.schema.find("search").?, &status);
    try testing.expectEqual(Level.values, palette.level);
    const with_search = [_]wire.SettingSchema{
        .{ .key = "search", .type = .string, .scopes = &.{.session} },
    };
    try palette.fill(gpa, .{}, .{}, &with_search);
    try testing.expectEqual(Level.values, palette.level);
    try testing.expectEqual(0, palette.setting);
    const without = [_]wire.SettingSchema{
        .{ .key = "mode", .type = .string, .scopes = &.{.session} },
    };
    try palette.fill(gpa, .{}, .{}, &without);
    try testing.expectEqual(Level.settings, palette.level);
    try testing.expectEqual(0, palette.depth);
}

test "palette: a reset writes null at its scope; a model_of writes the entry's model at its scope" {
    const gpa = testing.allocator;
    var palette: Palette = .{};
    defer palette.deinit(gpa);
    const models: wire.ModelListResult = .{
        .models = &.{.{ .provider = "zai", .id = "glm-5.3", .name = "GLM 5.3" }},
    };
    const settings = [_]wire.SettingSchema{
        .{ .key = "fallback", .type = .string, .scopes = &.{ .global, .session } },
    };
    try palette.fill(gpa, .{}, models, &settings);
    const reset = palette.write_of(.{ .reset = .{ .entry = 0, .scope = .global } }).?;
    try testing.expectEqualStrings("fallback", reset.key);
    try testing.expectEqual(wire.Value.null, reset.value);
    try testing.expectEqual(wire.WriteScope.global, reset.scope);
    const pick: Chosen = .{ .model_of = .{ .entry = 0, .model = 0, .scope = .project } };
    const picked = palette.write_of(pick).?;
    try testing.expectEqualStrings("fallback", picked.key);
    try testing.expectEqualStrings("zai/glm-5.3", picked.value.string);
    try testing.expectEqual(wire.WriteScope.project, picked.scope);
    // An entry or a model that is gone: no write.
    const lost: Chosen = .{ .reset = .{ .entry = 9, .scope = .global } };
    try testing.expectEqual(null, palette.write_of(lost));
    const gone: Chosen = .{ .model_of = .{ .entry = 0, .model = 7, .scope = .session } };
    try testing.expectEqual(null, palette.write_of(gone));
}

test "palette: the model chip opens the models level; it lists the models with no key set" {
    const gpa = testing.allocator;
    var palette: Palette = .{};
    defer palette.deinit(gpa);
    var status: Status = .{};
    // A fresh project: no model, no key; model/list gives the published models.
    const models: wire.ModelListResult = .{ .models = &.{
        .{ .provider = "anthropic", .id = "claude-opus-4-7", .name = "Claude Opus 4.7" },
        .{ .provider = "zai", .id = "glm-5.3", .name = "GLM 5.3" },
    } };
    try palette.fill(gpa, .{}, models, &.{});
    palette.open_footer(.model);
    try testing.expect(palette.shown);
    try testing.expect(palette.from_footer);
    try testing.expectEqual(Level.models, palette.level);
    var buffer: [ROWS_MAX]Row = undefined;
    const listed = palette.rows(&status, &buffer);
    try labels_equal(&.{ "anthropic/claude-opus-4-7", "zai/glm-5.3" }, listed);
    try testing.expectEqualStrings("GLM 5.3", listed[1].detail);
    const write = palette.write_of(listed[1].action.chosen).?;
    try testing.expectEqualStrings("model", write.key);
    try testing.expectEqualStrings("zai/glm-5.3", write.value.string);
}

test "palette: the models stay grouped by provider under a filter; a provider with no key is marked" {
    const gpa = testing.allocator;
    var palette: Palette = .{};
    defer palette.deinit(gpa);
    var status: Status = .{};
    const models: wire.ModelListResult = .{ .models = &.{
        .{ .provider = "anthropic", .id = "claude-opus-5-5", .name = "Claude Opus 5.5" },
        .{ .provider = "anthropic", .id = "claude-sonnet-4-6", .name = "Claude Sonnet 4.6" },
        .{ .provider = "zai", .id = "glm-5.3", .name = "GLM 5.3" },
    } };
    try palette.fill(gpa, .{}, models, &.{});
    const listed = [_]wire.ProviderInfo{
        .{ .id = "anthropic", .name = "Anthropic", .key_env = "ANTHROPIC_API_KEY" },
        .{ .id = "zai", .name = "Z.ai Coding Plan", .key_env = "ZAI_API_KEY", .key = .file },
    };
    palette.providers.fill(.{ .providers = &listed }, .list);
    palette.open_footer(.model);
    var buffer: [ROWS_MAX]Row = undefined;
    // The list's order, not the best match first: "5" matches glm-5.3 sooner.
    set_filter(&palette, "5");
    const rows = palette.rows(&status, &buffer);
    try labels_equal(&.{ "anthropic/claude-opus-5-5", "zai/glm-5.3" }, rows);
    try testing.expectEqual(2, providers_count(rows));
    try testing.expectEqualStrings("zai", row_provider(rows[1]).?);
    try testing.expectEqual(1, providers_count(rows[0..1]));
    set_filter(&palette, "");
    try testing.expectEqual(3, palette.rows(&status, &buffer).len);
    // The headings: the server's names, and the no-key mark of a provider with no key.
    try testing.expectEqualStrings("Anthropic", palette.providers.name_of("anthropic").?);
    try testing.expect(palette.providers.key_missing("anthropic"));
    try testing.expect(!palette.providers.key_missing("zai"));
    // A provider the list does not hold: its own label, no mark.
    try testing.expect(!palette.providers.key_missing("claude-subscription"));
    try testing.expectEqual(null, palette.providers.name_of("claude-subscription"));
    const native = "Claude Subscription (native)";
    try testing.expectEqualStrings(native, provider_label("claude-subscription"));
    // A typed provider/id has no provider heading.
    set_filter(&palette, "openai/gpt-x");
    const typed = palette.rows(&status, &buffer);
    try testing.expectEqual(null, row_provider(typed[typed.len - 1]));
}

// reference: src/gui/app_subagent_model.odin:53 (subagent_model_open: the model menu opens with the
// subagent as its target); no reference test: git grep -n subagent_model_open a0301b53d --
// 'src/gui/*_test.odin' (none).
test "palette: a subagent's Change model picks for the subagent until the next open" {
    var palette: Palette = .{};
    defer palette.deinit(testing.allocator);
    const status: Status = .{};
    const models: wire.ModelListResult = .{ .models = &.{
        .{ .provider = "zai", .id = "glm-flash", .name = "GLM Flash" },
    } };
    try palette.fill(testing.allocator, .{}, models, &.{});
    const subagent = try SubagentId.from("yw_1");
    palette.open_subagent_models(subagent);
    try testing.expectEqual(Level.models, palette.level);
    var buffer: [ROWS_MAX]Row = undefined;
    const rows = palette.rows(&status, &buffer);
    const action = palette.take(rows[0].action, &status).?;
    const pick = palette.subagent_pick(action.chosen).?;
    try testing.expectEqualStrings("yw_1", pick.subagent.get());
    try testing.expectEqualStrings("zai/glm-flash", palette.write_of(pick.chosen).?.value.string);
    // The thinking column of the open models level is the subagent's; a theme is not.
    palette.open_subagent_models(subagent);
    try testing.expect(palette.subagent_pick(.{ .thinking = .high }) != null);
    const theme: Chosen = .{ .setting = .{ .setting = 0, .value = 0 } };
    try testing.expectEqual(null, palette.subagent_pick(theme));
    // The session's model chip opens the models level for the session again.
    palette.close();
    palette.open_footer(.model);
    try testing.expectEqual(null, palette.subagent_pick(action.chosen));
}

test "palette: model groups match words across the provider and model; a pick clears the filter" {
    var palette: Palette = .{};
    defer palette.deinit(testing.allocator);
    const status: Status = .{};
    const models: wire.ModelListResult = .{ .models = &.{
        .{ .provider = "zai", .id = "glm-first", .name = "GLM First" },
        .{ .provider = "openai-codex", .id = "codex-a", .name = "Codex A" },
        .{ .provider = "zai", .id = "glm-flash", .name = "GLM Flash" },
        .{ .provider = "zai-api", .id = "glm-first", .name = "GLM First" },
    } };
    try palette.fill(testing.allocator, .{}, models, &.{});
    palette.open_footer(.model);
    var buffer: [ROWS_MAX]Row = undefined;
    try labels_equal(&.{
        "openai-codex/codex-a", "zai/glm-first", "zai/glm-flash", "zai-api/glm-first",
    }, palette.rows(&status, &buffer));
    set_filter(&palette, "Z.ai Flash");
    const rows = palette.rows(&status, &buffer);
    try labels_equal(&.{"zai/glm-flash"}, rows);
    const action = palette.take(rows[0].action, &status).?;
    const write = palette.write_of(action.chosen).?;
    try testing.expectEqualStrings("zai/glm-flash", write.value.string);
    try testing.expectEqual(wire.WriteScope.session, write.scope);
    // The picker stays open for the thinking level; the next open starts empty.
    try testing.expect(palette.shown);
    try testing.expectEqualStrings("Z.ai Flash", palette.filter());
    palette.close();
    palette.open_models();
    try testing.expectEqualStrings("", palette.filter());
    set_filter(&palette, "Z.ai API");
    try labels_equal(&.{"zai-api/glm-first"}, palette.rows(&status, &buffer));
    // A close with no pick keeps the filter for the next open.
    palette.close();
    palette.open_models();
    try testing.expectEqualStrings("Z.ai API", palette.filter());
}

// no reference test: grep for thinking in a0301b53d src/gui/*test* returned no palette thinking test; Zig palette effort actions
test "palette: thinking actions use available efforts and write the session's choice" {
    var palette: Palette = .{};
    var status: Status = .{};
    status.set_setting(.{ .key = "model", .value = .{ .string = "anthropic/claude-opus-5-5" } });
    try testing.expectEqual(Thinking.adaptive, status.thinking_level());
    status.set_setting(.{ .key = "thinking", .value = .{ .string = "medium" }, .scope = .project });
    try testing.expectEqualStrings("Project", status.thinking_source());
    palette.open_command();
    set_filter(&palette, "Thinking level");
    var buffer: [ROWS_MAX]Row = undefined;
    const rows = palette.rows(&status, &buffer);
    try testing.expectEqual(6, rows.len);
    for (rows) |row| try testing.expectEqual(row.action.chosen.thinking == .medium, row.marked);
    palette.open_models();
    const action = palette.take(thinking_action(.high), &status).?;
    try testing.expect(palette.shown);
    const write = palette.write_of(action.chosen).?;
    try testing.expectEqualStrings("thinking", write.key);
    try testing.expectEqualStrings("high", write.value.string);
    try testing.expectEqual(wire.WriteScope.session, write.scope);
    status.set_setting(.{ .key = "model", .value = .{ .string = "zai/glm-5" } });
    try testing.expectEqual(Thinking.medium, status.thinking_level());
    palette.open_command();
    set_filter(&palette, "Thinking level");
    const glm_labels = &.{ "Thinking level: off", "Thinking level: adaptive" };
    try labels_equal(glm_labels, palette.rows(&status, &buffer));
    status.set_setting(.{ .key = "model", .value = .{ .string = "claude-code/opus" } });
    try testing.expect(!status.thinking_read_only());
    try testing.expectEqual(5, palette.rows(&status, &buffer).len);
    status.set_setting(.{ .key = "model", .value = .{ .string = "antigravity/default" } });
    try testing.expect(!status.thinking_read_only());
    try testing.expectEqual(5, palette.rows(&status, &buffer).len);
}

// no reference test: Zig GUI palette Actions shortcuts and Antigravity provider label
test "palette: Actions include shortcuts and antigravity provider label" {
    var palette: Palette = .{};
    var status: Status = .{};
    try testing.expectEqualStrings("Antigravity", provider_label("antigravity"));
    palette.open_command();
    var buffer: [ROWS_MAX]Row = undefined;
    const listed = palette.rows(&status, &buffer);
    var saw_new = false;
    var saw_new_in = false;
    var saw_settings = false;
    var saw_left = false;
    var saw_diff = false;
    for (listed) |row| {
        if (std.mem.eql(u8, row.label, "New session")) {
            try testing.expectEqualStrings("⌘⇧N", row.shortcut);
            try testing.expectEqual(CommandHook.new_session, row.command_hook);
            saw_new = true;
        } else if (std.mem.eql(u8, row.label, "New session in…")) {
            try testing.expectEqual(CommandHook.new_session_in, row.command_hook);
            saw_new_in = true;
        } else if (std.mem.eql(u8, row.label, "Settings")) {
            try testing.expectEqualStrings("⌘,", row.shortcut);
            try testing.expectEqual(Action{ .page = .general }, row.action);
            saw_settings = true;
        } else if (std.mem.eql(u8, row.label, "Toggle left panel")) {
            try testing.expectEqualStrings("⌘B", row.shortcut);
            try testing.expectEqual(CommandHook.toggle_left, row.command_hook);
            saw_left = true;
        } else if (std.mem.eql(u8, row.label, "Toggle Diff panel")) {
            try testing.expectEqualStrings("⌘D", row.shortcut);
            saw_diff = true;
        }
    }
    try testing.expect(saw_new and saw_new_in and saw_settings and saw_left and saw_diff);
}

test "palette: the mode chip marks the current mode and writes the selected mode" {
    var palette: Palette = .{};
    var status: Status = .{};
    status.set_setting(.{ .key = "mode", .value = .{ .string = "auto" } });
    status.set_setting(.{ .key = "sandbox", .value = .{ .string = "on" } });
    try testing.expectEqualStrings("Auto", status.access_label());
    palette.open_footer(.access);
    var buffer: [ROWS_MAX]Row = undefined;
    const rows = palette.rows(&status, &buffer);
    try labels_equal(&status_file.MODE_NAMES, rows);
    for (rows, 0..) |row, index| try testing.expectEqual(index == 2, row.marked);
    const action = palette.take(rows[1].action, &status).?;
    try testing.expect(!palette.shown);
    const write = palette.write_of(action.chosen).?;
    try testing.expectEqualStrings("mode", write.key);
    try testing.expectEqualStrings("ask", write.value.string);
    try testing.expectEqual(wire.WriteScope.session, write.scope);
}

test "palette: ⌘K: model shows the Model action; Enter opens the models, filtered by name or id" {
    const gpa = testing.allocator;
    var palette: Palette = .{};
    defer palette.deinit(gpa);
    var status: Status = .{};
    const provider = "claude-subscription";
    const models: wire.ModelListResult = .{ .models = &.{
        .{ .provider = provider, .id = "claude-fable-5-1", .name = "Claude Fable 5.1" },
        .{ .provider = provider, .id = "claude-opus-4-7", .name = "Claude Opus 4.7" },
    } };
    try palette.fill(gpa, .{}, models, &.{});
    palette.open_command();
    try testing.expectEqual(Level.command, palette.level);
    set_filter(&palette, "model");
    var buffer: [ROWS_MAX]Row = undefined;
    const actions = palette.rows(&status, &buffer);
    try testing.expectEqualStrings("Model…", actions[0].label);
    try testing.expectEqual(Action.models, actions[0].action);
    // Enter: the models as the first level, with an empty filter.
    try testing.expectEqual(null, palette.take(actions[0].action, &status));
    try testing.expect(palette.shown);
    try testing.expectEqual(Level.models, palette.level);
    try testing.expectEqual(0, palette.depth);
    try testing.expectEqual(0, palette.filter().len);
    try testing.expectEqual(2, palette.rows(&status, &buffer).len);
    // The id matches, and the name.
    set_filter(&palette, "4-7");
    try labels_equal(&.{"claude-subscription/claude-opus-4-7"}, palette.rows(&status, &buffer));
    set_filter(&palette, "Fable 5.1");
    try labels_equal(&.{"claude-subscription/claude-fable-5-1"}, palette.rows(&status, &buffer));
    set_filter(&palette, "zzz");
    try testing.expectEqual(0, palette.rows(&status, &buffer).len);
    // Escape closes.
    palette.back();
    try testing.expect(!palette.shown);
}

test "palette: ⌘K: a Settings row per page, drawn as two texts; Enter returns its page" {
    const gpa = testing.allocator;
    var palette: Palette = .{};
    defer palette.deinit(gpa);
    var status: Status = .{};
    palette.open_command();
    set_filter(&palette, "Settings:");
    var buffer: [ROWS_MAX]Row = undefined;
    const listed = palette.rows(&status, &buffer);
    const pages = std.enums.values(Page);
    try testing.expectEqual(pages.len + 1, listed.len);
    // The shorter label ranks first: each page has its row, in some order.
    for (pages) |page| {
        const row = for (listed) |row| {
            if (row.action == .page and row.action.page == page) break row;
        } else return error.TestExpectedEqual;
        try testing.expectEqualStrings("Settings:", row.label[0..row.split]);
        try testing.expectEqualStrings(page.title(), row.label[row.split + 1 ..]);
    }
    const about_row = for (listed) |row| {
        if (row.command_hook == .settings_about) break row;
    } else return error.TestExpectedEqual;
    try testing.expectEqualStrings("Settings:", about_row.label[0..about_row.split]);
    try testing.expectEqualStrings("About", about_row.label[about_row.split + 1 ..]);
    const chosen = palette.take(listed[0].action, &status).?;
    try testing.expectEqual(listed[0].action, chosen);
    try testing.expect(!palette.shown);
}

test "palette: a typed provider/id that the list does not hold is a row; a listed one or a word is not" {
    const gpa = testing.allocator;
    var palette: Palette = .{};
    defer palette.deinit(gpa);
    var status: Status = .{};
    const models: wire.ModelListResult = .{
        .models = &.{.{ .provider = "fake", .id = "one", .name = "Fake One" }},
    };
    try palette.fill(gpa, .{}, models, &.{});
    palette.open_settings();
    palette.push(.models, palette.schema.find("model").?);
    var buffer: [ROWS_MAX]Row = undefined;
    const cases = [_]struct { filter: []const u8, typed_row: bool }{
        .{ .filter = "anthropic/claude-x", .typed_row = true },
        // The listed model is its own row only.
        .{ .filter = "fake/one", .typed_row = false },
        .{ .filter = "anthropic", .typed_row = false },
        .{ .filter = "/x", .typed_row = false },
        .{ .filter = "a/", .typed_row = false },
        .{ .filter = "a/b c", .typed_row = false },
        .{ .filter = "a/b\x01", .typed_row = false },
    };
    for (cases) |case| {
        set_filter(&palette, case.filter);
        const listed = palette.rows(&status, &buffer);
        var found = false;
        for (listed) |row| {
            if (row.action == .chosen and row.action.chosen == .typed) {
                try testing.expectEqualStrings(case.filter, row.label);
                found = true;
            }
        }
        try testing.expectEqual(case.typed_row, found);
    }
}

test {
    _ = client_plugins;
}

// reference: src/gui/app_palette.odin:355
test "palette: command level lists client plugin reload, inspect, and callback rows" {
    const gpa = testing.allocator;
    var palette: Palette = .{};
    defer palette.deinit(gpa);
    const status: Status = .{};
    try palette.set_plugin_commands(gpa, "/proj", &.{
        .{
            .plugin = "client-demo",
            .id = "hello",
            .description = "A client-only palette callback",
        },
    });
    palette.open_command();
    var buffer: [ROWS_MAX]Row = undefined;

    set_filter(&palette, "Plugin client-demo: hello");
    const cmd_rows = palette.rows(&status, &buffer);
    try testing.expectEqual(@as(usize, 1), cmd_rows.len);
    try testing.expectEqualStrings("Plugin client-demo: hello", cmd_rows[0].label);
    try testing.expectEqualStrings("A client-only palette callback", cmd_rows[0].detail);
    try testing.expectEqual(PluginCommandHook{ .invoke = 0 }, cmd_rows[0].plugin_hook);

    set_filter(&palette, "Plugins: Inspect");
    const inspect_rows = palette.rows(&status, &buffer);
    try testing.expectEqual(@as(usize, 1), inspect_rows.len);
    try testing.expectEqualStrings(
        "Plugins: Inspect (copy diagnostics)",
        inspect_rows[0].label,
    );
    try testing.expectEqual(PluginCommandHook.inspect, inspect_rows[0].plugin_hook);

    set_filter(&palette, "Plugins: Reload");
    const reload_rows = palette.rows(&status, &buffer);
    try testing.expectEqual(@as(usize, 1), reload_rows.len);
    try testing.expectEqualStrings("Plugins: Reload", reload_rows[0].label);
    try testing.expectEqual(PluginCommandHook.reload, reload_rows[0].plugin_hook);
}

// no reference test: git grep -n 'theme_ui' a0301b53d -- 'src/*_test.odin' finds none.
test "palette: write_of writes theme setting at global scope" {
    var palette: Palette = .{};
    defer palette.deinit(testing.allocator);
    palette.schema.fill(&.{
        .{ .key = "theme", .type = .string, .scopes = &.{ .global, .session } },
    });
    const write = palette.write_of(.{
        .setting = .{ .setting = THEME_SETTING, .value = 1 },
    }) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("theme", write.key);
    try testing.expectEqual(wire.WriteScope.global, write.scope);
}
