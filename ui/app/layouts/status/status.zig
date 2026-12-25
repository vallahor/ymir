//! The open session's settings and stats as the app knows them, and the status row under the
//! composer: a spinner while a turn runs and the terminal has the focus, then the model (with
//! a "no key" mark when the agent cannot run it), the security mode, the context tokens and the
//! cost.

test {
    _ = @import("status_cost_test.zig");
}

const std = @import("std");
const builtin = @import("builtin");
const state_file = @import("../../state/state.zig");
const status_format = @import("status_format.zig");
pub const StatusCustomizer = @import("StatusCustomizer.zig");
pub const status_zones = @import("status_zones.zig");
const titan = @import("titan");
const elements = titan.elements;
const div = elements.div;
const kit = titan.components;
const ymir_client = @import("ymir_client");
const markdown = titan.markdown;

const wire = ymir_client.wire;
const themes = titan.themes;
const Context = titan.Context;
const Usage = @import("ymir_client").ProviderUsage;
const usage_view = @import("../../pages/usage/usage_view.zig");
const subagent_activity = @import("../../pages/chat/subagents/subagent_activity.zig");
const Error = usage_view.Error;
const assert = std.debug.assert;

/// A longer model name shows its start.
pub const MODEL_BYTES_MAX = 128;
pub const HELD_ITEMS_BYTES_MAX = 1536;
/// The bytes of one text of the row.
const PART_BYTES_MAX = 64;
/// One spinner glyph per SPIN_MS.
pub const SPIN_MS = 100;
const SPINNER = [_][]const u8{
    "⠋",
    "⠙",
    "⠹",
    "⠸",
    "⠼",
    "⠴",
    "⠦",
    "⠧",
    "⠇",
    "⠏",
};

fn spinner_glyph(step_ms: ?u64) []const u8 {
    const ms = step_ms orelse return SPINNER[0];
    return SPINNER[@intCast((ms / SPIN_MS) % SPINNER.len)];
}

test "status: spinner respects reduced motion and wraps at one turn" {
    try testing.expectEqualStrings(SPINNER[0], spinner_glyph(null));
    try testing.expectEqualStrings(SPINNER[1], spinner_glyph(SPIN_MS));
    try testing.expectEqualStrings(SPINNER[0], spinner_glyph(SPIN_MS * SPINNER.len));
}

/// A value's JSON type on the wire.
pub const ValueType = enum(u8) { string, boolean };

/// A palette setting with its closed set of values.
pub const Setting = struct {
    key: []const u8,
    about: []const u8,
    type: ValueType = .string,
    /// The write scope before the host sends its schema.
    scope: wire.WriteScope = .session,
    values: []const []const u8,
    /// The names Settings shows for `values`, in their order; null: the values themselves.
    labels: ?[]const []const u8 = null,
};

/// The settings that take one of a closed set of values (the settings
/// table of docs/configuration.md). The wire gives no list of a setting's values
/// (`settings/schema` gives the type alone), so the client keeps it. `model` is not here: its
/// values come from `model/list`.
pub const SETTINGS = [_]Setting{
    .{
        .key = "mode",
        .about = "the security mode: what asks",
        .values = &.{ "read-only", "ask", "auto", "full" },
        // src/i18n/i18n.odin:1819-1822 (mode_read_only ... mode_full)
        .labels = &.{ "Read-only", "Ask", "Auto", "Full access" },
    },
    .{
        .key = "thinking",
        .about = "the thinking level of requests",
        .values = &.{ "adaptive", "off", "low", "medium", "high", "xhigh" },
    },
    .{
        .key = "tools_mode",
        .about = "the tools the provider gets",
        .values = &.{ "all", "codemode" },
    },
    .{
        .key = "sandbox",
        .about = "the OS sandbox around the agent's shells",
        .values = &.{ "on", "off" },
    },
    .{
        .key = "sandbox_net",
        .about = "the network of sandboxed shells",
        .values = &.{ "off", "localhost", "allowlist", "on" },
        // src/i18n/i18n.odin:1866-1868; Allowlist is a value the reference does not have.
        .labels = &.{ "Off", "Localhost", "Allowlist", "On" },
    },
    .{
        .key = "sandbox_bash",
        .about = "in ask mode, the bash calls that run with no card",
        .values = &.{ "ask", "read", "all" },
        // src/i18n/i18n.odin:1878-1880 (set_sandbox_bash_ask, _read, _all)
        .labels = &.{ "Ask", "Read-only", "All" },
    },
    .{
        .key = "codemode_stream",
        .about = "what a codemode call runs while the model writes it",
        .values = &.{ "on", "reads", "off" },
    },
    .{
        .key = "codemode_preferred",
        .about = "the tool texts prefer codemode",
        .type = .boolean,
        .values = &.{ "true", "false" },
    },
    .{
        .key = "effort_escalate",
        .about = "one effort level up after a failure",
        .values = &.{ "off", "on", "force" },
    },
    .{
        .key = "fast_mode",
        .about = "request faster output inference where supported (higher cost)",
        .type = .boolean,
        .values = &.{ "true", "false" },
    },
    .{
        .key = "thinking_display",
        .about = "how thinking blocks are displayed (omitted, summarized, updates)",
        .values = &.{ "omitted", "summarized", "updates" },
    },
    .{
        .key = "search",
        .about = "where grep and find look for files first",
        .values = &.{ "fff", "rg", "builtin" },
        .labels = &.{ "fff", "ripgrep", "Built-in" },
    },
    .{
        .key = "theme",
        .about = "the color theme",
        .values = &THEME_NAMES,
    },
};

/// The ids of the theme presets, in the order of `themes.ThemeId`: the index of a name is the
/// value of its id.
const THEME_NAMES = names: {
    const ids = std.enums.values(themes.ThemeId);
    var names: [ids.len][]const u8 = undefined;
    for (ids, &names, 0..) |id, *name, index| {
        assert(@backingInt(id) == index);
        name.* = themes.id_name(id);
    }
    break :names names;
};

/// The index of `theme` in SETTINGS.
pub const THEME_SETTING: u8 = SETTINGS.len - 1;

/// The keys of SETTINGS, for `settings/read`.
pub const SETTING_KEYS: [SETTINGS.len][]const u8 = keys: {
    var keys: [SETTINGS.len][]const u8 = undefined;
    for (SETTINGS, &keys) |setting, *key| key.* = setting.key;
    break :keys keys;
};
/// The keys fetched on session open (`SETTINGS` plus `policy_enabled`).
pub const READ_SETTING_KEYS: [SETTINGS.len + 1][]const u8 = SETTING_KEYS ++ [_][]const u8{
    "policy_enabled",
};
pub const THINKING_SETTING = setting_index("thinking").?;
const THINKING_SOURCES: std.EnumArray(wire.SettingLayer, []const u8) = .init(.{
    .default = "",
    .session = "",
    .global = "General",
    .project = "Project",
    .project_shared = "Shared project",
});

pub const THINKING_LABEL_BYTES_MAX = size: {
    var max: usize = 0;
    for (SETTINGS[THINKING_SETTING].values) |level| {
        for (THINKING_SOURCES.values) |source| max = @max(max, level.len + " · ".len + source.len);
    }
    break :size max;
};

/// The index of `mode` in SETTINGS.
pub const MODE_SETTING: u8 = 0;
pub const SANDBOX_SETTING: u8 = 3;
pub const PolicySwitch = enum(u8) { off, on };
pub const Mode = enum(u8) { read_only, ask, auto, full };
pub const MODE_NAMES = [_][]const u8{ "Read-only", "Ask", "Auto", "Full access" };
pub const MODE_DETAILS = [_][]const u8{
    "No edits. Only read-only commands run.",
    "Confirm edits and commands that are not read-only.",
    "Edit the project. Ask for risky commands and paths outside the project.",
    "No questions. Hard locks still apply.",
};
pub const MODE_CLAUDE_DETAILS = [_][]const u8{
    "Claude Code Plan mode; no implementation",
    "Claude Code default permission rules",
    "Claude Code accepts edits; commands may still ask",
    "Claude Code bypasses prompts; no ymir hard-lock gate",
};
pub const MODE_ANTIGRAVITY_DETAILS = [_][]const u8{
    "Antigravity read-only mode; no implementation",
    "Antigravity default permission rules",
    "Antigravity accepts edits; commands may still ask",
    "Antigravity bypasses prompts; no ymir hard-lock gate",
};

pub fn mode_description(mode: Mode, claude_code: bool) []const u8 {
    const i = @backingInt(mode);
    return if (claude_code) MODE_CLAUDE_DETAILS[i] else MODE_DETAILS[i];
}

pub fn mode_description_for(mode: Mode, status: *const Status) []const u8 {
    const i = @backingInt(mode);
    if (status.is_claude_code()) return MODE_CLAUDE_DETAILS[i];
    if (status.is_antigravity()) return MODE_ANTIGRAVITY_DETAILS[i];
    return MODE_DETAILS[i];
}

pub const ModeHighlight = struct {
    active: bool = false,
    since_ms: u64 = 0,
};

pub const GateState = enum(u8) { ok, no_gate, unverified, pending };

pub const ModeChip = struct {
    text: []const u8,
    color: titan.command.ColorToken,
};

/// Per-session Full-access highlight timer (`app_header.odin:787`): leaving and re-entering
/// Full restarts it; switching sessions preserves `h`.
pub fn mode_highlight(
    h: *ModeHighlight,
    mode: Mode,
    quiet: bool,
    seconds: i32,
    now_ms: u64,
) bool {
    if (mode != .full) {
        h.* = .{};
        return false;
    }
    if (!h.active) h.* = .{ .active = true, .since_ms = now_ms };
    const limit_ms = @as(u64, @intCast(@max(seconds, 1))) * 1000;
    return !quiet or now_ms -| h.since_ms < limit_ms;
}

pub const Thinking = enum(u8) { adaptive, off, low, medium, high, xhigh };
pub const ThinkingSet = std.EnumSet(Thinking);
const ThinkingProvider = enum { anthropic, responses, chat, glm, child };
const THINKING_PROVIDERS = std.StaticStringMap(ThinkingProvider).initComptime(.{
    .{ "anthropic", .anthropic },
    .{ "claude-subscription", .anthropic },
    .{ "openai-chatgpt", .responses },
    .{ "openai-codex", .responses },
    .{ "openai-responses", .responses },
    .{ "openai", .chat },
    .{ "openrouter", .chat },
    .{ "zai", .glm },
    .{ "zai-api", .glm },
    .{ "claude-code", .child },
    .{ "antigravity", .child },
});

comptime {
    assert(std.mem.eql(u8, SETTINGS[MODE_SETTING].key, "mode"));
    assert(std.mem.eql(u8, SETTINGS[SANDBOX_SETTING].key, "sandbox"));
    assert(std.mem.eql(u8, SETTINGS[THEME_SETTING].key, "theme"));
    assert(SETTINGS.len < std.math.maxInt(u8));
    for (std.enums.values(Thinking), SETTINGS[THINKING_SETTING].values) |level, name| {
        assert(std.mem.eql(u8, @tagName(level), name));
    }
    for (SETTINGS) |setting| assert(setting.values.len < std.math.maxInt(u8));
}

/// The index of `key` in SETTINGS.
pub fn setting_index(key: []const u8) ?u8 {
    for (SETTINGS, 0..) |setting, index| {
        if (std.mem.eql(u8, setting.key, key)) return @intCast(index);
    }
    return null;
}

/// The index of `value` in the values of `setting`; null: not one of them.
pub fn value_index(setting: *const Setting, value: wire.Value) ?u8 {
    const name = switch (value) {
        .string => |text| text,
        .bool => |on| if (on) "true" else "false",
        else => return null,
    };
    for (setting.values, 0..) |candidate, index| {
        if (std.mem.eql(u8, candidate, name)) return @intCast(index);
    }
    return null;
}

/// The JSON value of the value at `index` of `setting`.
pub fn value_json(setting: *const Setting, index: u8) wire.Value {
    const name = setting.values[index];
    return switch (setting.type) {
        .string => .{ .string = name },
        .boolean => .{ .bool = std.mem.eql(u8, name, "true") },
    };
}

/// The window's "Skills (N)" button: N skills are in the context; `open`: its menu shows.
pub const SkillsButton = struct { loaded: u32, open: bool };

pub const StatusMore = @import("status_more.zig");

pub const Status = struct {
    pub const Action = StatusMore.Action;
    /// The card that puts each item of the row in a zone.
    customizer: StatusCustomizer = .{},
    /// The branch, host, plan and workflow; the app sets them before it draws the row.
    facts: status_zones.Facts = .{},

    more: StatusMore = .{},
    row_id: titan.Id = .none,
    model_bytes: [MODEL_BYTES_MAX]u8 = undefined,
    model_len: u8 = 0,
    model_known: bool = false,
    model_label: [MODEL_BYTES_MAX]u8 = undefined,
    model_label_len: u8 = 0,
    model_catalog_due: bool = false,
    /// The agent cannot run the model: `x-ymir/state` gives its model `"x-ymir/usable": false`.
    no_key: bool = false,
    /// Effective `policy_enabled` from the host (`off` by default); null until reported.
    policy_enabled: ?PolicySwitch = null,
    /// The value in force of each of SETTINGS, as an index in its values; null: unknown.
    current: [SETTINGS.len]?u8 = @splat(null),
    thinking_scope: ?wire.SettingLayer = null,
    context_tokens: ?i64 = null,
    context_window: i64 = 0,
    input: i64 = 0,
    output: i64 = 0,
    cache_read: i64 = 0,
    cache_write: i64 = 0,
    /// The context popover above the ring shows; `context_card` is its card.
    context_open: bool = false,
    context_card: titan.Id = .none,
    /// True while a compaction or session switch blocks Compact even when no turn runs.
    compact_blocked: bool = false,
    /// Held mail waiting for Continue (cleared on click or when the host reports 0).
    held_count: u32 = 0,
    held_items_bytes: [HELD_ITEMS_BYTES_MAX]u8 = undefined,
    held_items_len: u16 = 0,
    /// True while the runner exited or a switch is in flight (hides Continue).
    held_suppressed: bool = false,
    /// Security gate verification state for the access chip.
    gate_state: GateState = .ok,
    pending_mode: Mode = .auto,
    /// Per-session Full-access highlight timer and settings.
    mode_highlight_state: ModeHighlight = .{},
    mode_highlighted: bool = false,
    full_access_quiet: bool = true,
    full_access_highlight_s: i32 = 10,
    usage: Usage = .{},
    usage_popover: usage_view.Popover = .{},
    cost_popover: CostPopover = .{},
    cost: ?f64 = null,
    tree_cost: ?wire.TreeCost = null,
    /// Concise live runner CPU/RSS metric sampled natively from the active runner PID.
    runner_metrics_bytes: [64]u8 = undefined,
    runner_metrics_len: u8 = 0,
    /// The terminal has the focus: the spinner turns only then.
    terminal_focused: bool = true,
    /// The kind of front end: it gives the themes it lists and its default theme.
    host: themes.Host = .window,
    /// Timestamp of the last live `statvfs` disk-space check (0 = never checked).
    disk_check_at_ms: u64 = 0,
    /// Most recently observed available bytes on the checked volume.
    disk_free_bytes: ?u64 = null,
    /// Read in place of the volume: a scripted run must not show the disk of the machine.
    disk_free_fixed: ?u64 = null,

    pub const DISK_CHECK_MS: u64 = 60_000;

    /// Measures available bytes on the volume containing `path` using POSIX `statvfs` on
    /// macOS and Linux, returning `null` gracefully on unsupported platforms or OS errors.
    pub fn free_disk_bytes(path: []const u8) ?u64 {
        if (Statvfs == void) return null;
        if (path.len == 0 or path.len > std.fs.max_path_bytes) return null;
        var buffer: [std.fs.max_path_bytes + 1]u8 = undefined;
        @memcpy(buffer[0..path.len], path);
        buffer[path.len] = 0;
        var facts: Statvfs = undefined;
        if (statvfs(buffer[0..path.len :0], &facts) != 0) return null;
        const unit: u64 = if (facts.frsize > 0) @intCast(facts.frsize) else @intCast(facts.bsize);
        return std.math.mul(u64, @intCast(facts.bavail), unit) catch std.math.maxInt(u64);
    }

    /// Periodically samples live available disk space (at most once per `DISK_CHECK_MS`) for
    /// feeding low-space toast observers (`toasts.observe_disk`). Returns the fresh byte count
    /// only on frames where a new sample was taken.
    pub fn poll_disk_free(status: *Status, now_ms: u64, path: []const u8) ?u64 {
        if (status.disk_check_at_ms != 0 and now_ms -| status.disk_check_at_ms < DISK_CHECK_MS) {
            return null;
        }
        status.disk_check_at_ms = if (now_ms == 0) 1 else now_ms;
        const free = status.disk_free_fixed orelse free_disk_bytes(path) orelse return null;
        status.disk_free_bytes = free;
        return free;
    }

    pub fn set_runner_metrics(status: *Status, text: []const u8) void {
        const len = @min(text.len, status.runner_metrics_bytes.len);
        @memcpy(status.runner_metrics_bytes[0..len], text[0..len]);
        status.runner_metrics_len = @intCast(len);
    }

    pub fn runner_metrics(status: *const Status) []const u8 {
        return status.runner_metrics_bytes[0..status.runner_metrics_len];
    }

    /// Forgets the session's values; the terminal's focus and the host stay.
    pub fn clear(status: *Status) void {
        var usage = status.usage;
        usage.source_changed();
        usage.shown = false;
        status.* = .{
            .terminal_focused = status.terminal_focused,
            .host = status.host,
            .usage = usage,
            .full_access_quiet = status.full_access_quiet,
            .full_access_highlight_s = status.full_access_highlight_s,
            .disk_check_at_ms = status.disk_check_at_ms,
            .disk_free_bytes = status.disk_free_bytes,
            .disk_free_fixed = status.disk_free_fixed,
        };
    }

    /// The theme in force: the host's `theme` setting when it is listed for this host, else the
    /// front end's default.
    pub fn theme(status: *const Status) themes.ThemeId {
        const default = themes.default_of(status.host);
        const index = status.current[THEME_SETTING] orelse return default;
        const id: themes.ThemeId = @fromBackingInt(index);
        return if (themes.listed(id, status.host)) id else default;
    }

    pub fn access_label(status: *const Status) []const u8 {
        if (status.policy_enabled == .off) return "Policy off";
        const index = status.current[MODE_SETTING] orelse return "Access";
        const mode: Mode = @fromBackingInt(index);
        return MODE_NAMES[@backingInt(mode)];
    }
    /// Updates Full-access highlight timing; returns the wake deadline when quiet and active.
    pub fn update_mode_highlight(status: *Status, now_ms: u64) ?u64 {
        const index = status.current[MODE_SETTING] orelse {
            status.mode_highlight_state = .{};
            status.mode_highlighted = false;
            return null;
        };
        const mode: Mode = @fromBackingInt(index);
        const lit = mode_highlight(
            &status.mode_highlight_state,
            mode,
            status.full_access_quiet,
            status.full_access_highlight_s,
            now_ms,
        );
        status.mode_highlighted = lit;
        if (lit and status.full_access_quiet) {
            const secs: u64 = @intCast(@max(status.full_access_highlight_s, 1));
            return status.mode_highlight_state.since_ms +| secs * 1000;
        }
        return null;
    }

    /// Access chip label and color for the current gate state and highlight timer.
    pub fn mode_chip(status: *const Status, buffer: *[64]u8, project_draft: bool) ModeChip {
        switch (status.gate_state) {
            .no_gate => return .{ .text = "⚠ no security gate", .color = .danger },
            .unverified => return .{ .text = "gate unverified", .color = .faint_text },
            .pending => {
                const name = MODE_NAMES[@backingInt(status.pending_mode)];
                const text = std.mem.print(buffer, "{s} …", .{name}) catch name;
                return .{ .text = text, .color = .faint_text };
            },
            .ok => {},
        }
        if (status.policy_enabled == .off) {
            return .{ .text = "Policy off", .color = .faint_text };
        }
        const label = if (project_draft and status.current[MODE_SETTING] == null)
            "Auto"
        else
            status.access_label();
        return .{
            .text = label,
            .color = if (status.mode_highlighted) .warning else .muted,
        };
    }

    pub fn thinking_source(status: *const Status) []const u8 {
        return THINKING_SOURCES.get(status.thinking_scope orelse .default);
    }

    pub fn thinking_level(status: *const Status) Thinking {
        return @fromBackingInt(status.current[THINKING_SETTING] orelse 0);
    }

    /// The model's choices, without any stored value that this model cannot send.
    pub fn thinking_options(status: *const Status) ThinkingSet {
        return thinking_options_for(status.model());
    }

    /// Thinking choices available for a given `provider/model_id` string.
    pub fn thinking_options_for(model_name: []const u8) ThinkingSet {
        const provider, const model_id = std.mem.cutScalar(u8, model_name, '/') orelse
            return .empty;
        return switch (THINKING_PROVIDERS.get(provider) orelse return .initOne(.adaptive)) {
            .anthropic => if (std.mem.startsWith(u8, model_id, "claude-opus-4-6") or
                std.mem.startsWith(u8, model_id, "claude-sonnet-4-6"))
                .initMany(&.{ .adaptive, .off, .low, .medium, .high })
            else
                .full,
            .responses => .initMany(&.{ .adaptive, .low, .medium, .high, .xhigh }),
            .chat => .initMany(&.{ .adaptive, .low, .medium, .high }),
            .glm => .initMany(&.{ .adaptive, .off }),
            .child => .initMany(&.{ .adaptive, .low, .medium, .high, .xhigh }),
        };
    }

    pub fn thinking_read_only(status: *const Status) bool {
        _ = status;
        return false;
    }

    pub fn thinking_label(status: *const Status, buf: *[THINKING_LABEL_BYTES_MAX]u8) ?[]const u8 {
        if (status.thinking_read_only()) return null;
        const level = status.value_name(THINKING_SETTING) orelse return null;
        const scope = status.thinking_scope orelse .default;
        const adaptive = comptime value_index(
            &SETTINGS[THINKING_SETTING],
            .{ .string = "adaptive" },
        ).?;
        if (scope == .default and status.current[THINKING_SETTING] == adaptive) return null;
        const source = THINKING_SOURCES.get(scope);
        if (source.len == 0) return level;
        return std.mem.print(buf, "{s} · {s}", .{ level, source }) catch unreachable;
    }

    pub fn model(status: *const Status) []const u8 {
        return status.model_bytes[0..status.model_len];
    }

    pub fn is_claude_code(status: *const Status) bool {
        return std.mem.startsWith(u8, status.model(), "claude-code/");
    }

    pub fn is_antigravity(status: *const Status) bool {
        return std.mem.startsWith(u8, status.model(), "antigravity/");
    }

    pub fn is_child_backend(status: *const Status) bool {
        return status.is_claude_code() or status.is_antigravity();
    }

    pub fn held_items(status: *const Status) []const u8 {
        return status.held_items_bytes[0..status.held_items_len];
    }

    pub fn set_held(status: *Status, count: i64, items: []const wire.MailEntry) void {
        if (count <= 0) {
            status.held_count = 0;
            status.held_items_len = 0;
            return;
        }
        status.held_count = @intCast(@min(count, std.math.maxInt(u32)));
        var w: std.Io.Writer = .fixed(&status.held_items_bytes);
        for (items, 0..) |entry, i| {
            if (i > 0) w.writeByte('\n') catch break;
            w.writeAll(entry.text) catch break;
        }
        status.held_items_len = @intCast(w.buffered().len);
    }

    pub fn held_button(status: *const Status) ?StatusMore.Held {
        if (status.held_count == 0 or status.held_suppressed) return null;
        return .{ .count = status.held_count, .items = status.held_items() };
    }

    /// Only the active provider and id select a name. The setting still holds the id.
    pub fn set_model_catalog(status: *Status, models: []const wire.ModelInfo) void {
        status.model_label_len = 0;
        const provider, const id = std.mem.cutScalar(u8, status.model(), '/') orelse return;
        for (models[0..@min(models.len, 65_536)]) |row| {
            if (!std.mem.eql(u8, row.provider, provider)) continue;
            if (!std.mem.eql(u8, row.id, id)) continue;
            return status.set_model_name(row.name);
        }
    }

    /// The live catalog's display name for the model in force.
    pub fn set_model_name(status: *Status, name: []const u8) void {
        const label = markdown.clip_utf8(name, MODEL_BYTES_MAX);
        @memcpy(status.model_label[0..label.len], label);
        status.model_label_len = @intCast(label.len);
    }

    pub fn model_chip_name(status: *const Status) []const u8 {
        if (status.model_label_len != 0) return status.model_label[0..status.model_label_len];
        _, const id = std.mem.cutScalar(u8, status.model(), '/') orelse
            return status.model();
        return id;
    }
    /// The value in force of the setting at `index`, or null.
    pub fn value_name(status: *const Status, index: u8) ?[]const u8 {
        const value = status.current[index] orelse return null;
        return SETTINGS[index].values[value];
    }

    /// A value of `session/read` or of `settings.updated`. A key the status does not show is
    /// left out.
    pub fn set_setting(status: *Status, setting: wire.SettingValue) void {
        const key = setting.key;
        const value = setting.value;
        const SourceKey = enum { model, @"x-ymir/state", policy_enabled };
        const source_key = std.meta.stringToEnum(SourceKey, key);
        if (source_key == .model) {
            status.model_known = true;
            const name = switch (value) {
                .string => |text| markdown.clip_utf8(text, MODEL_BYTES_MAX),
                else => "",
            };
            if (!std.mem.eql(u8, status.model(), name)) {
                status.model_label_len = 0;
                status.usage.set_model(name);
                status.usage.select(.from_model(name, !status.no_key));
            }
            @memcpy(status.model_bytes[0..name.len], name);
            status.model_len = @intCast(name.len);
            return;
        }
        if (source_key == .@"x-ymir/state") {
            const no_key = !model_usable(value);
            if (status.no_key != no_key) {
                status.usage.select(.from_model(status.model(), !no_key));
            }
            status.no_key = no_key;
            return;
        }
        if (source_key == .policy_enabled) {
            status.policy_enabled = switch (value) {
                .string => |s| std.meta.stringToEnum(PolicySwitch, s),
                .bool => |b| if (b) .on else .off,
                else => null,
            };
            return;
        }
        const index = setting_index(key) orelse return;
        if (index == THINKING_SETTING) status.thinking_scope = setting.scope;
        status.current[index] = value_index(&SETTINGS[index], value);
    }

    pub fn context_percent(status: *const Status) ?i128 {
        return context_percent_of(status.context_tokens, status.context_window);
    }

    /// The unrounded context use in percent, for the ring and its color
    /// (src/agent/api_events.odin:707); null until a measured count arrives.
    pub fn context_share(status: *const Status) ?f64 {
        const used = status.context_tokens orelse return null;
        if (status.context_window <= 0) return null;
        const tokens: f64 = @floatFromInt(@max(0, used));
        const window: f64 = @floatFromInt(status.context_window);
        return 100 * tokens / window;
    }

    pub const COST_TOOLTIP_BYTES_MAX = 160;

    pub fn set_stats(status: *Status, stats: wire.SessionStats) void {
        status.input = stats.input;
        status.output = stats.output;
        status.cache_read = stats.cache_read;
        status.cache_write = stats.cache_write;
        status.context_tokens = stats.context_tokens;
        status.context_window = stats.context_window;
        // A zero subtotal does not price calls the agent could not account for.
        const priced = if (stats.cost_accounting) |account| account.unknown == 0 else false;
        status.cost = known_cost(stats.cost, priced);
        status.tree_cost = stats.tree_cost;
        if (status.tree_cost == null) status.cost_popover.reset();
    }

    pub fn update_stats(status: *Status, stats: wire.StatsUpdatedData) void {
        status.context_tokens = stats.context_tokens;
        status.context_window = stats.context_window;
        status.cost = known_cost(stats.cost, true);
        status.tree_cost = stats.tree_cost;
        if (status.tree_cost == null) status.cost_popover.reset();
    }

    /// Effective total cost shown in the prompt status bar: `tree_cost.total` when present
    /// (main + subagents, reported + list-price estimated), falling back to `status.cost`.
    pub fn effective_cost(status: *const Status) ?f64 {
        if (status.tree_cost) |tree| {
            return known_cost(tree.total, tree.unknown == 0);
        }
        return status.cost;
    }

    /// Hover breakdown for the status bar cost slot when `tree_cost` is available.
    pub fn cost_tooltip(status: *const Status, buf: *[COST_TOOLTIP_BYTES_MAX]u8) ?[]const u8 {
        const tree = status.tree_cost orelse return null;
        var w: std.Io.Writer = .fixed(buf);
        w.print("Main session: ${d:.2}\nSubagents: ${d:.2}\nTotal: ${d:.2}", .{
            tree.main,
            tree.subagents,
            tree.total,
        }) catch return null;
        if (tree.unknown > 0) {
            w.print("\nUnpriced calls: {d}", .{tree.unknown}) catch |err| switch (err) {
                error.WriteFailed => {},
            };
        }
        return w.buffered();
    }

    fn known_cost(cost: ?f64, zero_known: bool) ?f64 {
        const amount = cost orelse return null;
        if (amount > 0 or (amount == 0 and zero_known)) return amount;
        return null;
    }

    fn draw_cost_part(
        status: *Status,
        ctx: *Context,
        text: []const u8,
        small: titan.element.LabelOptions,
        key: titan.id.Key,
    ) Error!void {
        var part = small;
        part.key = key;
        part.tag = "status_cost";
        const id = try titan.label(ctx, @src(), text, part);
        const tree = status.tree_cost orelse {
            if (status.cost_popover.open or status.cost_popover.card != .none) {
                status.cost_popover.reset();
                ctx.refresh(@src());
            }
            return;
        };
        if (ctx.metrics.unit != .pixel) {
            status.cost_popover.reset();
            var tip_buf: [COST_TOOLTIP_BYTES_MAX]u8 = undefined;
            if (status.cost_tooltip(&tip_buf)) |tip| {
                try kit.Tooltip.new(id).text(tip).side(.above).show(ctx);
            }
            return;
        }
        const hovering_chip = if (ctx.target_of(id)) |target| ctx.hovered(target) else false;
        const card_active = status.cost_popover.open and status.cost_popover.card != .none;
        const hovering_card = if (card_active) card: {
            var target = ctx.target_of(status.cost_popover.card) orelse break :card false;
            target.layer = .menu;
            break :card ctx.hovered(target);
        } else false;
        const open = ctx.support_hover and ctx.window_focused and (hovering_chip or hovering_card);
        if (open != status.cost_popover.open) ctx.refresh(@src());
        status.cost_popover.open = open;
        const chip = ctx.box_of(id);
        const row = ctx.box_of(status.row_id) orelse chip;
        status.cost_popover.card = if (open and chip != null)
            try draw_cost_popup(ctx, tree, chip.?, row.?)
        else
            .none;
        if (open and chip == null) ctx.refresh(@src());
    }

    /// The row, one line high. `running`: a turn of the open session runs. `skills`: the
    /// terminal's "Skills (N)" button at the right end; the window reaches the skills through
    /// the More bar. Both entries use the same session catalog.
    pub fn draw(
        status: *Status,
        ctx: *Context,
        running: bool,
        skills: ?SkillsButton,
        width: f32,
        more_skills: ?StatusMore.Skills,
    ) Error!StatusMore.Action {
        var leading: f32 = 0;
        const pixels = ctx.metrics.unit == .pixel;
        const gap_token: titan.metrics.Space = if (pixels) .row_gap else .sm;
        const gap: f32 = @floatFromInt(ctx.metrics.space(gap_token));
        const line = ctx.metrics.line;
        status.row_id = try ctx.make_id(@src(), .none);
        const tree = elements.open(ctx);
        const face = div().with_id(status.row_id).tag("status")
            .w(if (pixels) .{ .fixed = width } else .grow).h(.{ .fixed = line }).gap(gap_token)
            .items_center();
        // The center card clips horizontally. Leave the plain 24 px face its full height.
        const bar = try tree.begin_and_close(ctx, if (more_skills == null)
            face.overflow_x_hidden()
        else
            face);
        if (!pixels and running and status.terminal_focused) {
            const glyph = spinner_glyph(titan.animation.step_at(ctx, @src(), SPIN_MS));
            const spinner: titan.element.LabelOptions = .{
                .tag = "spinner",
                .role = .ui,
                .color = .accent,
                .wrap = .none,
            };
            _ = try titan.label(ctx, @src(), glyph, spinner);
            if (more_skills != null) leading += ctx.text_size(spinner.role, glyph).width + gap;
        }
        if (status.no_key) {
            const options: titan.element.LabelOptions = .{
                .tag = "status_no_key",
                .role = if (pixels) .small else .ui,
                .color = .warning,
                .wrap = .none,
            };
            _ = try titan.label(ctx, @src(), "no key", options);
            if (more_skills != null) leading += ctx.text_size(options.role, "no key").width + gap;
        }
        const small: titan.element.LabelOptions = .{
            .role = .small,
            .color = if (pixels) .faint_text else .muted,
            .wrap = .none,
        };
        var buffers: [3][PART_BYTES_MAX]u8 = undefined;
        var totals: [3][]const u8 = undefined;
        var count: usize = 0;
        for ([_]i64{ status.input, status.output }, [_][]const u8{ "↑", "↓" }) |value, arrow| {
            if (value <= 0) continue;
            var w: std.Io.Writer = .fixed(&buffers[count]);
            w.writeAll(arrow) catch unreachable;
            write_count(&w, value) catch unreachable;
            totals[count] = w.buffered();
            count += 1;
        }
        var cost_index: ?usize = null;
        if (status.effective_cost()) |amount| {
            totals[count] = std.mem.print(&buffers[count], "${d:.2}", .{amount}) catch "$?";
            cost_index = count;
            count += 1;
        } else {
            status.cost_popover.reset();
        }
        var ring_action: StatusMore.Action = .none;
        if (status.context_window > 0 and pixels) {
            // A narrow row keeps the counts; the row's end cuts them
            // (src/gui/app_ctxmeter.odin:37-44, src/gui/app_statusrow.odin:36-46).
            ring_action = try status.draw_ring_part(ctx, .none, running);
            if (more_skills != null) leading += status.ring_part_width(ctx) + gap;
        } else if (status.context_window > 0) {
            var buffer: [PART_BYTES_MAX]u8 = undefined;
            const tokens = format_tokens(&buffer, status.context_tokens, status.context_window);
            _ = try titan.label(ctx, @src(), tokens, small);
            if (more_skills != null) leading += ctx.text_size(.small, tokens).width + gap;
        }
        // Reserve the handle before placing the optional totals. Keep their order. When the
        // left flank fills, continue the totals on the right if the whole suffix fits there.
        // When the totals before the handle would push it past the row's end, they go after
        // it, and the row's end cuts them (src/gui/app_statusrow.odin:36-46).
        var insert_at = count;
        var widths: [3]f32 = @splat(0);
        if (more_skills != null) {
            const room = StatusMore.flank(width, line / 20);
            var right: f32 = 2 * gap; // the grow spacer and the next field
            right += usage_view.width_of(&status.usage, ctx);
            var left = leading;
            for (totals[0..count], widths[0..count]) |label, *w| {
                w.* = ctx.text_size(.small, label).width + gap;
                left += w.*;
            }
            const handle_out = left + StatusMore.slot_width(line / 20) > width;
            var split = count;
            while (split > 0 and left > room) {
                split -= 1;
                left -= widths[split];
                right += widths[split];
            }
            if (left <= room and right <= room) insert_at = split;
            if (handle_out) insert_at = split;
        }
        var action: StatusMore.Action = .none;
        for (0..count + 1) |i| {
            if (i == insert_at) {
                if (more_skills != null) {
                    action = try status.more.draw(
                        ctx,
                        width,
                        leading,
                        status.held_button(),
                    );
                } else {
                    status.more = .{};
                    if (ctx.metrics.unit == .cell) _ = try titan.label(ctx, @src(), "…", small);
                }
            }
            if (i == count) break;
            if (cost_index == i) {
                try status.draw_cost_part(ctx, totals[i], small, .{ .number = @intCast(i) });
            } else {
                var part = small;
                part.key = .{ .number = @intCast(i) };
                _ = try titan.label(ctx, @src(), totals[i], part);
            }
            leading += widths[i];
        }
        try titan.spacer(ctx, @src(), .none);
        if (!pixels) {
            if (skills) |button| {
                if (try draw_skills_chip(ctx, button)) action = .skills;
            }
        }
        try usage_view.draw(
            &status.usage_popover,
            &status.usage,
            ctx,
            more_skills != null and action == .none and status.more.card == .none,
            @max(0, StatusMore.flank(width, line / 20) - 2 * gap),
            status.row_id,
        );
        bar.end(ctx);
        return if (action == .none) ring_action else action;
    }

    /// Use an edited format in the GUI. Empty or built-in text takes the existing fixed path.
    pub fn draw_format(
        status: *Status,
        ctx: *Context,
        running: bool,
        skills: ?SkillsButton,
        width: f32,
        more_skills: ?StatusMore.Skills,
        format: []const u8,
    ) Error!StatusMore.Action {
        if (ctx.metrics.unit != .pixel or format.len == 0 or
            std.mem.eql(u8, format, status_format.DEFAULT) or !state_file.status_format_ok(format))
        {
            return status.draw(ctx, running, skills, width, more_skills);
        }
        var line: status_format.Line = undefined;
        line.parse(format);
        var measurements: [status_format.BYTES_MAX]f32 = undefined;
        const widths = measurements[0..line.count];
        status.measure_format(ctx, &line, widths, more_skills != null, skills);
        line.collapse(widths);
        line.fit(widths, width);
        status.row_id = try ctx.make_id(@src(), .none);
        const bar = try elements.open(ctx).begin_and_close(ctx, div().with_id(status.row_id)
            .tag("status").w(.{ .fixed = width }).h(.{ .fixed = ctx.metrics.line }).items_center()
            .overflow_x_hidden());
        defer bar.end(ctx);
        return status.draw_format_parts(ctx, &line, widths, width, skills, running);
    }

    fn measure_format(
        status: *const Status,
        ctx: *Context,
        line: *const status_format.Line,
        widths: []f32,
        more_available: bool,
        skills: ?SkillsButton,
    ) void {
        var buffer: [PART_BYTES_MAX]u8 = undefined;
        const scale = ctx.metrics.line / 20;
        var has_more = false;
        var has_skills = false;
        for (line.kinds[0..line.count], widths, 0..) |kind, *width, index| {
            const text = line.text(index);
            width.* = switch (kind) {
                .more => more: {
                    // The row owns one opener and one popup.
                    if (!more_available or has_more) break :more -1;
                    has_more = true;
                    break :more StatusMore.slot_width(scale);
                },
                .usage => if (text.len == 0 or std.mem.eql(u8, text, "wk")) usage: {
                    const span = usage_view.width_of(&status.usage, ctx);
                    break :usage if (span > 0) span else -1;
                } else -1,
                .skills => chip: {
                    if (has_skills or text.len > 0) break :chip -1;
                    const button = skills orelse break :chip -1;
                    has_skills = true;
                    const label = skills_chip_label(&buffer, button);
                    break :chip ctx.text_size(.small, label).width + 2 * ctx.metrics.gap(.lg);
                },
                .fill => 0,
                .ctx => if (status.context_window > 0) status.ring_part_width(ctx) else -1,
                else => if (status.format_text(&buffer, kind, text)) |label|
                    ctx.text_size(.small, label).width
                else
                    -1,
            };
        }
    }

    fn draw_format_parts(
        status: *Status,
        ctx: *Context,
        line: *const status_format.Line,
        widths: []const f32,
        row_width: f32,
        skills: ?SkillsButton,
        running: bool,
    ) Error!StatusMore.Action {
        const small: titan.element.LabelOptions = .{
            .role = .small,
            .color = .faint_text,
            .wrap = .none,
        };
        var buffer: [PART_BYTES_MAX]u8 = undefined;
        var action: StatusMore.Action = .none;
        var more_drawn = false;
        var cost_drawn = false;
        var gap: f32 = 0;
        var x: f32 = 0;
        for (line.kinds[0..line.count], widths, 0..) |kind, width, index| {
            if (width < 0) continue;
            if (x >= row_width) break;
            const left = x;
            x += width;
            switch (kind) {
                .space, .fill => {
                    gap += width;
                    continue;
                },
                .more => {
                    const more_action = try status.more.draw_at(ctx, row_width, left - gap, .{
                        .free = gap,
                        .held = status.held_button(),
                    });
                    if (more_action != .none) action = more_action;
                    more_drawn = true;
                    gap = 0;
                    continue;
                },
                else => {},
            }
            if (gap > 0) {
                var tree = elements.open(ctx);
                defer tree.close();
                try tree.lower(ctx, kit.Gap.w(gap).key(index));
                gap = 0;
            }
            if (kind == .usage) {
                try usage_view.draw(
                    &status.usage_popover,
                    &status.usage,
                    ctx,
                    true,
                    width,
                    status.row_id,
                );
            } else if (kind == .skills) {
                if (try draw_skills_chip(ctx, skills.?)) action = .skills;
            } else if (kind == .ctx) {
                const ring = try status.draw_ring_part(ctx, .{ .number = index }, running);
                if (ring != .none) action = ring;
            } else if (kind == .cost) {
                const text = status.format_text(&buffer, kind, line.text(index)).?;
                try status.draw_cost_part(ctx, text, small, .{ .number = index });
                cost_drawn = true;
            } else {
                var label = small;
                label.key = .{ .number = index };
                const text = status.format_text(&buffer, kind, line.text(index)).?;
                _ = try titan.label(ctx, @src(), text, label);
            }
        }
        if (!more_drawn) status.more = .{};
        if (!cost_drawn) status.cost_popover.reset();
        return action;
    }

    fn format_text(
        status: *const Status,
        buffer: *[PART_BYTES_MAX]u8,
        kind: status_format.Kind,
        text: []const u8,
    ) ?[]const u8 {
        return switch (kind) {
            .text, .space, .separator => text,
            .tokens => format_totals(buffer, status.input, status.output),
            .cost => if (status.effective_cost()) |amount|
                std.mem.print(buffer, "${d:.2}", .{amount}) catch "$?"
            else
                null,
            // The name the model chip shows; absent until the session has a model.
            .model => if (status.model_chip_name().len > 0) status.model_chip_name() else null,
            .thinking => status.value_name(THINKING_SETTING),
            .mode => status.access_label(),
            .branch => status.facts.get(.branch),
            .host => status.facts.get(.host),
            .plan => status.facts.get(.plan),
            .workflow => status.facts.get(.workflow),
            .ctx, .more, .usage, .skills, .fill => unreachable,
        };
    }

    /// The text after the ring: "42% · 84k/200k", or "–/200k" while the agent has no count.
    fn ring_text(status: *const Status, buffer: *[PART_BYTES_MAX]u8) []const u8 {
        var window_buffer: [subagent_activity.TOKEN_BYTES_MAX]u8 = undefined;
        const window = subagent_activity.fmt_tokens(status.context_window, &window_buffer);
        if (status.context_percent()) |percent| {
            var used_buffer: [subagent_activity.TOKEN_BYTES_MAX]u8 = undefined;
            const used = subagent_activity.fmt_tokens(status.context_tokens.?, &used_buffer);
            return std.mem.print(buffer, "{d}% · {s}/{s}", .{ percent, used, window }) catch
                unreachable;
        }
        return std.mem.print(buffer, "–/{s}", .{window}) catch unreachable;
    }

    fn ring_part_width(status: *const Status, ctx: *Context) f32 {
        var buffer: [PART_BYTES_MAX]u8 = undefined;
        const scale = ctx.metrics.line / 20;
        const text = status.ring_text(&buffer);
        return (RING_PX + RING_GAP_PX) * scale + ctx.text_size(.small, text).width;
    }

    /// The {ctx} part in pixels: a ring filled clockwise from 12 o'clock by the context use,
    /// then its text. A click opens the context popover; its Compact gives `.compact`.
    fn draw_ring_part(
        status: *Status,
        ctx: *Context,
        key: titan.id.Key,
        running: bool,
    ) Error!StatusMore.Action {
        const id = try ctx.make_id(@src(), key);
        const hit = try titan.element.interact(ctx, @src(), id, .{});
        if (hit.fired()) {
            status.context_open = !status.context_open;
            ctx.refresh(@src());
        } else if (status.context_open) status.close_on_press_outside(ctx, id);
        const face = try elements.open(ctx).begin_and_close(ctx, div().with_id(id)
            .tag("status_ctx").semantic(.button).accessible_label("Context").hit(hit)
            .selected(status.context_open).h(.{ .fixed = ctx.metrics.line }).items_center());
        defer face.end(ctx);
        try status.draw_ring(ctx);
        status.context_card = .none;
        if (!status.context_open) return .none;
        const chip = ctx.box_of(id) orelse {
            ctx.refresh(@src());
            return .none;
        };
        const row = ctx.box_of(status.row_id) orelse chip;
        return status.draw_context_popup(ctx, chip, row, running);
    }

    /// A press outside the ring and its card closes the card.
    fn close_on_press_outside(status: *Status, ctx: *Context, ring: titan.Id) void {
        const chip = ctx.box_of(ring) orelse return;
        const card = ctx.box_of(status.context_card) orelse return;
        for (ctx.frame_events()) |event| {
            if (event.handled) continue;
            const mouse = switch (event.data) {
                .mouse => |mouse| mouse,
                else => continue,
            };
            if (mouse.action != .press) continue;
            if (card.contains(mouse.position) or chip.contains(mouse.position)) continue;
            status.context_open = false;
            ctx.refresh(@src());
            return;
        }
    }

    /// The card above the status row, left-aligned to the ring: the context, the tokens in
    /// and out, the cache reads and writes when any, the known cost, then Compact, which
    /// waits for the run to end.
    fn draw_context_popup(
        status: *Status,
        ctx: *Context,
        chip: titan.metrics.Rect,
        row: titan.metrics.Rect,
        running: bool,
    ) Error!StatusMore.Action {
        const scale = ctx.metrics.line / 20;
        const pad = 10 * scale;
        const row_height = ctx.label_size(.{}, "").height + 4 * scale;
        const button_height = ctx.metrics.control_height(.medium);
        var buffers: [CONTEXT_ROWS_MAX][PART_BYTES_MAX]u8 = undefined;
        var labels: [CONTEXT_ROWS_MAX][]const u8 = undefined;
        var values: [CONTEXT_ROWS_MAX][]const u8 = undefined;
        const count = status.context_rows(&buffers, &labels, &values);
        const width = @min(CONTEXT_POPUP_PX * scale, row.width);
        const rows_height = @as(f32, @floatFromInt(count)) * row_height;
        const bar_extra = if (status.context_share() != null) ctx.metrics.gap(.md) else 0;
        const height = rows_height + bar_extra + button_height + 3 * pad;
        const x = std.math.clamp(chip.x - pad, row.x, @max(row.x + row.width - width, row.x));
        const sem = titan.themes.tokens_of(&ctx.options.theme);
        status.context_card = try titan.Overlay.new()
            .layer(.menu)
            .origin(.{ .x = x, .y = row.y - 4 * scale - height })
            .card(.{
                .tag = "status_ctx_popover",
                .direction = .column,
                .width = .{ .fixed = width },
                .height = .{ .fixed = height },
                // row_gap is 10 px: the card's inner margin.
                .padding = .row_gap,
                .clip_x = true,
                .clip_y = true,
                .border = .thin,
                .border_color = .border_focus,
                .border_override = sem.popover_border,
                .overlay_border = true,
                .radius = .card,
                .fill = .surface,
                .fill_override = sem.popover_bg,
            })
            .begin(ctx, @src());
        defer titan.Overlay.end(ctx);
        for (labels[0..count], values[0..count], 0..) |label, value, index| {
            const key: titan.id.Key = .{ .number = index };
            const row_id = try ctx.make_id(@src(), key);
            {
                const line = try elements.open(ctx).begin_and_close(
                    ctx,
                    div().with_id(row_id).w(.grow).h(.{ .fixed = row_height }).items_center(),
                );
                defer line.end(ctx);
                _ = try titan.label(ctx, @src(), label, .{
                    .key = key,
                    .role = .small,
                    .color = .faint_text,
                    .wrap = .none,
                });
                try titan.spacer(ctx, @src(), .none);
                _ = try titan.label(ctx, @src(), value, .{
                    .key = key,
                    .color = .text,
                    .wrap = .none,
                });
            }
            if (index == 0) {
                if (status.context_share()) |share| {
                    const pct: f32 = @floatCast(std.math.clamp(share / 100.0, 0.0, 1.0));
                    const tone: titan.badges.Tone = if (share >= 85.0)
                        .danger
                    else if (share >= 65.0)
                        .warning
                    else
                        .accent;
                    try titan.progress_bar(ctx, @src(), pct, .{
                        .tag = "status_ctx_progress",
                        .track = .thin,
                        .tone = tone,
                        .accessible_label = "Context fill",
                    });
                }
            }
        }
        try kit.Gap.put_h(ctx, @src(), pad);
        const busy = running or status.compact_blocked;
        const can_compress = !status.is_child_backend();
        var compact = false;
        var compress = false;
        if (can_compress) {
            const btn_gap = 6 * scale;
            const half = @max(1, (width - 2 * pad - btn_gap) / 2);
            const buttons = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).w(.grow)
                .items_center());
            defer buttons.end(ctx);
            {
                const box = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
                    .w(.{ .fixed = half }));
                defer box.end(ctx);
                compact = try titan.Button.draw(ctx, @src(), "Compact", .{
                    .tag = "status_ctx_compact",
                    .size = .medium,
                    .disabled = busy,
                    .full_width = true,
                });
            }
            try kit.Gap.put_w(ctx, @src(), btn_gap);
            {
                const box = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
                    .w(.{ .fixed = half }));
                defer box.end(ctx);
                compress = try titan.Button.draw(ctx, @src(), "Compress", .{
                    .tag = "status_ctx_compress",
                    .size = .medium,
                    .full_width = true,
                });
            }
            if (ctx.find_tag("status_ctx_compress")) |button| {
                try titan.Tooltip.new(button).text(COMPRESS_TIP).side(.above).show(ctx);
            }
        } else {
            compact = try titan.Button.draw(ctx, @src(), "Compact", .{
                .tag = "status_ctx_compact",
                .size = .medium,
                .disabled = busy,
                .full_width = true,
            });
        }
        if (busy) {
            if (ctx.find_tag("status_ctx_compact")) |button| {
                try titan.Tooltip.new(button)
                    .text("Wait until the run has finished")
                    .side(.above)
                    .show(ctx);
            }
        }
        if (compress) {
            status.context_open = false;
            ctx.refresh(@src());
            return .compress;
        }
        if (!compact) return .none;
        status.context_open = false;
        ctx.refresh(@src());
        return .compact;
    }

    /// The popover's rows; the cache row only when a cache count is known.
    fn context_rows(
        status: *const Status,
        buffers: *[CONTEXT_ROWS_MAX][PART_BYTES_MAX]u8,
        labels: *[CONTEXT_ROWS_MAX][]const u8,
        values: *[CONTEXT_ROWS_MAX][]const u8,
    ) u8 {
        var count: u8 = 0;
        labels[count] = "Context";
        values[count] = status.context_text(&buffers[count]);
        count += 1;
        labels[count] = "Tokens in";
        values[count] = count_text(&buffers[count], status.input);
        count += 1;
        labels[count] = "Tokens out";
        values[count] = count_text(&buffers[count], status.output);
        count += 1;
        if (status.cache_read > 0 or status.cache_write > 0) {
            var w: std.Io.Writer = .fixed(&buffers[count]);
            write_count(&w, status.cache_read) catch unreachable;
            w.writeAll(" / ") catch unreachable;
            write_count(&w, status.cache_write) catch unreachable;
            labels[count] = "Cache read / write";
            values[count] = w.buffered();
            count += 1;
        }
        if (status.cost) |amount| {
            labels[count] = "Cost";
            values[count] = std.mem.print(&buffers[count], "${d:.2}", .{amount}) catch "$?";
            count += 1;
        }
        assert(count <= CONTEXT_ROWS_MAX);
        return count;
    }

    /// "42% · 84k/200k"; "–/200k" while the agent has no count.
    fn context_text(status: *const Status, buffer: *[PART_BYTES_MAX]u8) []const u8 {
        var w: std.Io.Writer = .fixed(buffer);
        if (status.context_percent()) |percent| {
            w.print("{d}% · ", .{percent}) catch unreachable;
            write_count(&w, status.context_tokens) catch unreachable;
        } else w.writeAll("–") catch unreachable;
        w.writeByte('/') catch unreachable;
        write_count(&w, status.context_window) catch unreachable;
        return w.buffered();
    }

    fn draw_ring(status: *const Status, ctx: *Context) Error!void {
        var buffer: [PART_BYTES_MAX]u8 = undefined;
        try draw_context_ring(ctx, status.context_share(), status.ring_text(&buffer));
    }
};

/// The context ring filled clockwise from 12 o'clock by `percent`, then `text` in its color.
/// `percent` is unrounded: the color thresholds compare it, not the shown whole percent.
pub fn draw_context_ring(ctx: *Context, percent: ?f64, text: []const u8) Error!void {
    const scale = ctx.metrics.line / 20;
    const diameter = RING_PX * scale;
    const color = ring_color(percent);
    const sem = titan.themes.tokens_of(&ctx.options.theme);
    {
        const canvas = try titan.canvas_begin(ctx, @src(), .{
            .tag = "status_ctx_ring",
            .width = .{ .fixed = diameter },
            .height = .{ .fixed = diameter },
        });
        defer titan.canvas_end(ctx);
        const thick = @max(2.5 * scale, 1);
        const center: titan.Canvas.Point = .{ .x = diameter / 2, .y = diameter / 2 };
        const radius = diameter / 2 - thick / 2;
        const track: titan.Canvas.LineOptions = .{
            .color = .border_focus,
            .color_rgba = sem.ring_track,
            .width = thick,
        };
        try canvas.arc(center, radius, 0, std.math.tau, track);
        const used: f32 = @floatCast(std.math.clamp(percent orelse 0, 0, 100));
        if (used > 0) {
            // A sliver shows that something is used.
            const sweep = @max(used / 100, 0.04) * std.math.tau;
            const fill: titan.Canvas.LineOptions = .{
                .color = color,
                .color_rgba = if (color == .muted or color == .faint_text) sem.ring_fill else null,
                .width = thick,
            };
            try canvas.arc(center, radius, -std.math.pi / 2.0, sweep, fill);
        }
    }
    try kit.Gap.put_w(ctx, @src(), RING_GAP_PX * scale);
    const label: titan.element.LabelOptions = .{
        .role = .small,
        .color = color,
        .ink_override = if (color == .muted or color == .faint_text) sem.strip_fg else null,
        .wrap = .none,
    };
    _ = try titan.label(ctx, @src(), text, label);
}

/// Hover state for the status bar cost breakdown popover.
pub const CostPopover = struct {
    open: bool = false,
    card: titan.Id = .none,

    pub fn reset(popover: *CostPopover) void {
        popover.* = .{};
    }
};

const COST_POPUP_PX = 260;

fn cost_share(part: f64, total: f64) f32 {
    if (!std.math.isFinite(part) or !std.math.isFinite(total) or total <= 0 or part <= 0) {
        return 0;
    }
    return @floatCast(std.math.clamp(part / total, 0.0, 1.0));
}

/// Structured cost breakdown card above the status bar, matching `provider_usage_popover`.
fn draw_cost_popup(
    ctx: *Context,
    tree: wire.TreeCost,
    chip: titan.metrics.Rect,
    row: titan.metrics.Rect,
) Error!titan.Id {
    const gap = ctx.metrics.px(6, 0);
    const pad = ctx.metrics.gap(.md);
    const row_pad = ctx.metrics.gap(.xs);
    const row_height = ctx.label_size(.{}, "").height + row_pad;
    const small_height = ctx.label_size(.{ .role = .small }, "").height + row_pad;
    const bar_height = ctx.metrics.gap(.lg);
    const section_gap = ctx.metrics.gap(.row_gap);
    const note_gap = ctx.metrics.gap(.sm);
    const slop = ctx.metrics.px(1, 0);
    const faint: titan.element.LabelOptions = .{
        .role = .small,
        .color = .faint_text,
        .wrap = .none,
    };

    var total_buf: [PART_BYTES_MAX]u8 = undefined;
    const total_text = std.mem.print(&total_buf, "${d:.2}", .{tree.total}) catch "$?";

    const BreakdownRow = struct {
        label: []const u8,
        amount: f64,
        share: f32,
        tone: titan.badges.Tone,
    };
    const breakdown = [_]BreakdownRow{
        .{
            .label = "Main session",
            .amount = tree.main,
            .share = cost_share(tree.main, tree.total),
            .tone = .accent,
        },
        .{
            .label = "Subagents",
            .amount = tree.subagents,
            .share = cost_share(tree.subagents, tree.total),
            .tone = .neutral,
        },
    };

    var amount_bufs: [breakdown.len][PART_BYTES_MAX]u8 = undefined;
    var share_bufs: [breakdown.len][PART_BYTES_MAX]u8 = undefined;
    var amount_texts: [breakdown.len][]const u8 = undefined;
    var share_texts: [breakdown.len][]const u8 = undefined;
    for (breakdown, 0..) |item, index| {
        amount_texts[index] = std.mem.print(
            &amount_bufs[index],
            "${d:.2}",
            .{item.amount},
        ) catch "$?";
        const pct: u8 = @intFromFloat(@round(item.share * 100));
        share_texts[index] = std.mem.print(&share_bufs[index], " · {d}%", .{pct}) catch "";
    }

    var note_buf: [PART_BYTES_MAX]u8 = undefined;
    const unpriced_note: ?[]const u8 = if (tree.unknown > 0)
        std.mem.print(&note_buf, "Unpriced calls: {d}", .{tree.unknown}) catch null
    else
        null;

    var width = ctx.metrics.px(COST_POPUP_PX, 0);
    const header_w = ctx.text_size(.small, "Session cost").width + gap +
        ctx.text_size(.small, total_text).width;
    width = @max(width, header_w + 2 * pad + slop);
    for (breakdown, 0..) |item, index| {
        const line_w = ctx.text_size(.ui, item.label).width + gap +
            ctx.text_size(.ui, amount_texts[index]).width +
            ctx.text_size(.ui, share_texts[index]).width;
        width = @max(width, line_w + 2 * pad + slop);
    }
    if (unpriced_note) |note| {
        width = @max(width, ctx.text_size(.small, note).width + 2 * pad + slop);
    }
    const frame = ctx.metrics.size;
    if (frame.width > 0) width = @min(width, frame.width);

    var height = 2 * pad + small_height + gap + 2 * (row_height + bar_height) + section_gap;
    if (unpriced_note != null) height += note_gap + small_height;

    const min_x = @max(0, row.x);
    const row_right = row.x + row.width;
    const right_bound = if (frame.width > 0) @min(row_right, frame.width) else row_right;
    const max_x = @max(min_x, right_bound - width);
    const x = std.math.clamp(chip.x - pad, min_x, max_x);
    const y = @max(0, row.y - gap - height);

    const sem = titan.themes.tokens_of(&ctx.options.theme);
    const card = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
        .anchored().left(x).top(y).layer(.menu).popup_shadow().semantic(.group)
        .tag("status_cost_popover").flex_col()
        .w(.{ .fixed = width }).h(.{ .fixed = height })
        .p(.md).overflow_hidden()
        .border_1().border_color(.border_focus).border_override(sem.popover_border).overlay_border()
        .rounded(.card).bg(.surface).fill_override(sem.popover_bg));
    defer card.end(ctx);

    var tree_ui = elements.open(ctx);
    defer tree_ui.close();
    {
        var head = try tree_ui.begin(
            ctx,
            div().w(.grow).h(.{ .fixed = small_height }).items_center(),
        );
        defer head.end(ctx);
        _ = try titan.label(ctx, @src(), "Session cost", faint);
        try head.lower(ctx, div().w(.grow).h(.grow));
        _ = try titan.label(ctx, @src(), total_text, faint);
    }
    try kit.Gap.put_h(ctx, @src(), gap);

    for (breakdown, 0..) |item, index| {
        if (index > 0) try tree_ui.lower(ctx, kit.Gap.h(section_gap).key(index * 3));
        try tree_ui.lower(ctx, div().key(index * 3 + 1).w(.grow).h(.{ .fixed = row_height })
            .items_center()
            .child(elements.text(item.label).text_color(.muted).whitespace_nowrap())
            .child(div().w(.grow).h(.grow))
            .child(elements.text(amount_texts[index]).text_color(.text).whitespace_nowrap())
            .child(elements.text(share_texts[index]).text_color(.faint_text).whitespace_nowrap()));
        if (bar_height > 0) {
            const slot = try tree_ui.begin(ctx, div().key(index * 3 + 2).w(.grow)
                .h(.{ .fixed = bar_height }).items_center());
            defer slot.end(ctx);
            try titan.progress_bar(ctx, @src(), item.share, .{
                .key = .{ .number = index },
                .track = .medium,
                .tone = item.tone,
                .accessible_label = item.label,
            });
        }
    }
    if (unpriced_note) |note| {
        try kit.Gap.put_h(ctx, @src(), note_gap);
        _ = try titan.label(ctx, @src(), note, faint);
    }
    return card.id;
}

/// The ring's diameter and the gap before its text, in logical px at a 20 px line.
const RING_PX = 13;
const RING_GAP_PX = 5;
/// The context popover's width at a 20 px line, and its rows at most.
const CONTEXT_POPUP_PX = 240;
const CONTEXT_ROWS_MAX = 5;
const COMPRESS_TIP = "The model writes one summary of this context; the summary and the " ++
    "newest steps stay. Happens on the next request, also during a run";

fn count_text(buffer: *[PART_BYTES_MAX]u8, count: i64) []const u8 {
    var w: std.Io.Writer = .fixed(buffer);
    write_count(&w, count) catch unreachable;
    return w.buffered();
}

/// Dim under 70 %, warning under 90 %, danger above.
pub fn ring_color(percent: ?f64) titan.command.ColorToken {
    const value = percent orelse 0;
    if (value < 70) return .muted;
    if (value < 90) return .warning;
    return .danger;
}

fn skills_chip_label(buffer: *[PART_BYTES_MAX]u8, button: SkillsButton) []const u8 {
    return std.mem.print(buffer, "Skills ({d})", .{button.loaded}) catch unreachable;
}

fn draw_skills_chip(ctx: *Context, button: SkillsButton) Error!bool {
    var chip: SkillsChip = .{ .button = button };
    try titan.elements.mount(ctx, SkillsChip, &chip, SkillsChip.render);
    return chip.clicked;
}

/// The "Skills (N)" chip of the status row, in the element API.
const SkillsChip = struct {
    button: SkillsButton,
    clicked: bool = false,
    buffer: [PART_BYTES_MAX]u8 = undefined,

    const Cx = titan.elements.Cx(SkillsChip);

    fn render(chip: *SkillsChip, window: *titan.elements.Window, cx: *Cx) titan.elements.Element {
        const pixels = window.context().metrics.unit == .pixel;
        return titan.Tag.chip("status_skills", skills_chip_label(&chip.buffer, chip.button))
            .tag("status_skills")
            .text_role(if (pixels) .small else .ui)
            .selected(chip.button.open)
            .on_click(cx.listener(on_click));
    }

    fn on_click(chip: *SkillsChip, cx: *Cx) void {
        _ = cx;
        chip.clicked = true;
    }
};

fn format_totals(buffer: *[PART_BYTES_MAX]u8, input: i64, output: i64) ?[]const u8 {
    var w: std.Io.Writer = .fixed(buffer);
    if (input > 0) {
        w.writeAll("↑") catch unreachable;
        write_count(&w, input) catch unreachable;
    }
    if (output > 0) {
        if (input > 0) w.writeByte(' ') catch unreachable;
        w.writeAll("↓") catch unreachable;
        write_count(&w, output) catch unreachable;
    }
    const text = w.buffered();
    return if (text.len > 0) text else null;
}

/// False when the model of an `x-ymir/state` value says `"x-ymir/usable": false`.
fn model_usable(state: wire.Value) bool {
    const fields = switch (state) {
        .object => |object| object,
        else => return true,
    };
    const model_fields = switch (fields.get("model") orelse return true) {
        .object => |object| object,
        else => return true,
    };
    return switch (model_fields.get("x-ymir/usable") orelse return true) {
        .bool => |usable| usable,
        else => true,
    };
}

/// The percentage is not known until a measured token count arrives.
fn context_percent_of(used: ?i64, window: i64) ?i128 {
    const count = used orelse return null;
    if (window <= 0) return null;
    return @divTrunc(@as(i128, @max(0, count)) * 100 + @divTrunc(window, 2), window);
}

fn format_tokens(buffer: *[PART_BYTES_MAX]u8, used: ?i64, window: i64) []const u8 {
    var w: std.Io.Writer = .fixed(buffer);
    if (context_percent_of(used, window)) |percent| {
        w.print("◔ {d}% · ", .{percent}) catch return "";
    }
    write_count(&w, used) catch return "";
    w.writeByte('/') catch return "";
    write_count(&w, if (window > 0) window else null) catch return "";
    return w.buffered();
}

fn write_count(w: *std.Io.Writer, count: ?i64) std.Io.Writer.Error!void {
    const value = count orelse return w.writeByte('-');
    if (value < 1000) return w.print("{d}", .{value});
    const divisor: i64, const suffix: u8 = if (value < 1_000_000)
        .{ 1000, 'k' }
    else
        .{ 1_000_000, 'M' };
    const tenths = @divTrunc(value +| @divTrunc(divisor, 20), @divTrunc(divisor, 10));
    try w.print("{d}", .{@divTrunc(tenths, 10)});
    if (@rem(tenths, 10) != 0) try w.print(".{d}", .{@rem(tenths, 10)});
    try w.writeByte(suffix);
}

const testing = std.testing;

test "status: the thinking label shows the level and its source" {
    var status: Status = .{};
    var buf: [THINKING_LABEL_BYTES_MAX]u8 = undefined;
    const Case = struct { level: []const u8, scope: ?wire.SettingLayer, label: ?[]const u8 };
    const cases = [_]Case{
        .{ .level = "", .scope = .project, .label = null },
        .{ .level = "adaptive", .scope = null, .label = null },
        .{ .level = "adaptive", .scope = .default, .label = null },
        .{ .level = "adaptive", .scope = .session, .label = "adaptive" },
        .{ .level = "medium", .scope = null, .label = "medium" },
        .{ .level = "medium", .scope = .default, .label = "medium" },
        .{ .level = "high", .scope = .session, .label = "high" },
        .{ .level = "adaptive", .scope = .project, .label = "adaptive · Project" },
        .{ .level = "high", .scope = .project_shared, .label = "high · Shared project" },
        .{ .level = "low", .scope = .global, .label = "low · General" },
    };
    for (cases) |case| {
        status.set_setting(.{
            .key = "thinking",
            .value = .{ .string = case.level },
            .scope = case.scope,
        });
        if (case.label) |label| {
            const actual = status.thinking_label(&buf) orelse return error.NoLevel;
            try std.testing.expectEqualStrings(label, actual);
        } else try std.testing.expectEqual(null, status.thinking_label(&buf));
    }
}

test "status: a setting value maps to its index; the model and the stats are kept" {
    var status: Status = .{};
    status.set_setting(.{ .key = "mode", .value = .{ .string = "ask" } });
    try testing.expectEqualStrings("ask", status.value_name(MODE_SETTING).?);
    status.set_setting(.{ .key = "mode", .value = .{ .string = "nothing" } });
    try testing.expectEqual(null, status.value_name(MODE_SETTING));
    const preferred = setting_index("codemode_preferred").?;
    status.set_setting(.{ .key = "codemode_preferred", .value = .{ .bool = false } });
    try testing.expectEqualStrings("false", status.value_name(preferred).?);
    try testing.expectEqual(wire.Value{ .bool = true }, value_json(&SETTINGS[preferred], 0));
    status.set_setting(.{ .key = "model", .value = .{ .string = "fake/one" } });
    try testing.expectEqualStrings("fake/one", status.model());
    status.set_setting(.{ .key = "other", .value = .{ .string = "x" } });
    status.update_stats(.{ .context_tokens = 12_345, .context_window = 200_000, .cost = 0.5 });
    var buffer: [PART_BYTES_MAX]u8 = undefined;
    const tokens = format_tokens(&buffer, status.context_tokens, status.context_window);
    try testing.expectEqualStrings("◔ 6% · 12.3k/200k", tokens);
    try testing.expectEqualStrings("-/-", format_tokens(&buffer, null, 0));
    status.terminal_focused = false;
    status.clear();
    try testing.expectEqual(0, status.model().len);
    try testing.expect(!status.no_key);
    try testing.expect(!status.terminal_focused);
}

test "status: thinking provider and backend model checks support antigravity" {
    var status: Status = .{};
    try testing.expectEqual(@as(?u8, null), setting_index("driver"));

    status.set_setting(.{ .key = "model", .value = .{ .string = "antigravity/default" } });
    try testing.expect(status.is_antigravity());
    try testing.expect(!status.is_claude_code());
    try testing.expect(status.is_child_backend());
    try testing.expect(!status.thinking_read_only());
    try testing.expectEqual(
        ThinkingSet.initMany(&.{ .adaptive, .low, .medium, .high, .xhigh }),
        status.thinking_options(),
    );
    const desc = mode_description_for(.auto, &status);
    try testing.expect(std.mem.find(u8, desc, "Antigravity") != null);
}

/// The head of `struct statvfs` (the C library's); `rest` covers the fields after it.
const Statvfs = switch (builtin.os.tag) {
    .linux => if (@sizeOf(c_ulong) == 8) extern struct {
        bsize: c_ulong,
        frsize: c_ulong,
        blocks: u64,
        bfree: u64,
        bavail: u64,
        rest: [16]u64,
    } else void,
    .macos => extern struct {
        bsize: c_ulong,
        frsize: c_ulong,
        blocks: c_uint,
        bfree: c_uint,
        bavail: c_uint,
        rest: [16]u64,
    },
    else => void,
};

extern "c" fn statvfs(path: [*:0]const u8, facts: *Statvfs) c_int;
