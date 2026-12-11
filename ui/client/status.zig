//! Pure wire-data status state and setting metadata shared by the terminal and desktop clients.
const std = @import("std");
const wire = @import("wire.zig");
const markdown = @import("markdown.zig");
const ProviderUsage = @import("ProviderUsage.zig");
const assert = std.debug.assert;

/// A longer model name shows its start.
pub const MODEL_BYTES_MAX = 128;
/// A longer root of an untrusted working tree shows its start.
pub const TRUST_ROOT_BYTES_MAX = 512;
pub const HELD_ITEMS_BYTES_MAX = 1536;
pub const COST_TOOLTIP_BYTES_MAX = 160;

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

/// The wire settings that take one of a closed set of values (excluding GUI-only `theme`).
pub const SETTINGS = [_]Setting{
    .{
        .key = "mode",
        .about = "the security mode: what asks",
        .values = &.{ "read-only", "ask", "auto", "full" },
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
        .labels = &.{ "Off", "Localhost", "Allowlist", "On" },
    },
    .{
        .key = "sandbox_bash",
        .about = "in ask mode, the bash calls that run with no card",
        .values = &.{ "ask", "read", "all" },
        .labels = &.{ "Ask", "Read-only", "All" },
    },
    .{
        .key = "codemode_stream",
        .about = "what a codemode call runs while the model writes it",
        .values = &.{ "on", "reads", "off" },
        .labels = &.{ "On", "Reads", "Off" },
    },
    .{
        .key = "provider_usage",
        .about = "show provider plan usage in the status bar",
        .type = .boolean,
        .scope = .global,
        .values = &.{ "true", "false" },
        .labels = &.{ "On", "Off" },
    },
    .{
        .key = "memory",
        .about = "project notes kept between sessions",
        .values = &.{ "off", "on" },
    },
    .{
        .key = "search",
        .about = "where grep and find look for files first",
        .values = &.{ "fff", "rg", "builtin" },
        .labels = &.{ "fff", "ripgrep", "Built-in" },
    },
};

pub const MODE_SETTING: u8 = 0;
pub const THINKING_SETTING: u8 = setting_index("thinking").?;
pub const SANDBOX_SETTING: u8 = 3;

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

pub const ModeHighlight = struct {
    active: bool = false,
    since_ms: u64 = 0,
};

pub const GateState = enum(u8) { ok, no_gate, unverified, pending };

/// Per-session Full-access highlight timer: leaving and re-entering Full restarts it;
/// switching sessions preserves `h`.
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

pub fn thinking_options_for(provider: []const u8, model_id: []const u8) ThinkingSet {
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

comptime {
    assert(std.mem.eql(u8, SETTINGS[MODE_SETTING].key, "mode"));
    assert(std.mem.eql(u8, SETTINGS[SANDBOX_SETTING].key, "sandbox"));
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

/// False when the model of an `x-ymir/state` value says `"x-ymir/usable": false`.
pub fn model_usable(state: wire.Value) bool {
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
pub fn context_percent_of(used: ?i64, window: i64) ?i128 {
    const count = used orelse return null;
    if (window <= 0) return null;
    return @divTrunc(@as(i128, @max(0, count)) * 100 + @divTrunc(window, 2), window);
}

pub fn known_cost(cost: ?f64, zero_known: bool) ?f64 {
    const amount = cost orelse return null;
    if (amount > 0 or (amount == 0 and zero_known)) return amount;
    return null;
}

/// Pure wire-data status state for an open session (model, settings, token counts, cost, usage).
pub const Status = struct {
    model_bytes: [MODEL_BYTES_MAX]u8 = undefined,
    model_len: u8 = 0,
    model_known: bool = false,
    model_label: [MODEL_BYTES_MAX]u8 = undefined,
    model_label_len: u8 = 0,
    no_key: bool = false,
    untrusted: bool = false,
    trust_root_bytes: [TRUST_ROOT_BYTES_MAX]u8 = undefined,
    trust_root_len: u16 = 0,
    current: [SETTINGS.len]?u8 = @splat(null),
    thinking_scope: ?wire.SettingLayer = null,
    context_tokens: ?i64 = null,
    context_window: i64 = 0,
    input: i64 = 0,
    output: i64 = 0,
    cache_read: i64 = 0,
    cache_write: i64 = 0,
    usage: ProviderUsage = .{},
    cost: ?f64 = null,
    tree_cost: ?wire.TreeCost = null,

    pub fn clear(status: *Status) void {
        var usage = status.usage;
        usage.source_changed();
        usage.shown = false;
        status.* = .{ .usage = usage };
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

    pub fn set_model_catalog(status: *Status, models: []const wire.ModelInfo) void {
        status.model_label_len = 0;
        const provider, const id = std.mem.cutScalar(u8, status.model(), '/') orelse return;
        for (models[0..@min(models.len, 65_536)]) |row| {
            if (!std.mem.eql(u8, row.provider, provider)) continue;
            if (!std.mem.eql(u8, row.id, id)) continue;
            return status.set_model_name(row.name);
        }
    }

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

    pub fn trust_root(status: *const Status) []const u8 {
        return status.trust_root_bytes[0..status.trust_root_len];
    }

    fn take_trust(status: *Status, state: wire.Value) void {
        const fields = switch (state) {
            .object => |object| object,
            else => return,
        };
        const trust = switch (fields.get("workspaceTrust") orelse return) {
            .object => |object| object,
            else => return,
        };
        status.untrusted = switch (trust.get("trusted") orelse return) {
            .bool => |trusted| !trusted,
            else => return,
        };
        const root = switch (trust.get("root") orelse .null) {
            .string => |text| markdown.clip_utf8(text, TRUST_ROOT_BYTES_MAX),
            else => "",
        };
        @memcpy(status.trust_root_bytes[0..root.len], root);
        status.trust_root_len = @intCast(root.len);
    }

    pub fn value_name(status: *const Status, index: u8) ?[]const u8 {
        const value = status.current[index] orelse return null;
        return SETTINGS[index].values[value];
    }

    pub fn thinking_level(status: *const Status) Thinking {
        return @fromBackingInt(status.current[THINKING_SETTING] orelse 0);
    }

    /// The model's choices, without any stored value that this model cannot send.
    pub fn thinking_options(status: *const Status) ThinkingSet {
        const provider, const model_id = std.mem.cutScalar(u8, status.model(), '/') orelse
            return .empty;
        return thinking_options_for(provider, model_id);
    }

    pub fn set_setting(status: *Status, setting: wire.SettingValue) void {
        const key = setting.key;
        const value = setting.value;
        const SourceKey = enum { model, @"x-ymir/state" };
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
            status.take_trust(value);
            return;
        }
        const index = setting_index(key) orelse return;
        if (index == THINKING_SETTING) status.thinking_scope = setting.scope;
        status.current[index] = value_index(&SETTINGS[index], value);
    }

    pub fn context_percent(status: *const Status) ?i128 {
        return context_percent_of(status.context_tokens, status.context_window);
    }

    pub fn context_share(status: *const Status) ?f64 {
        const used = status.context_tokens orelse return null;
        if (status.context_window <= 0) return null;
        const tokens: f64 = @floatFromInt(@max(0, used));
        const window: f64 = @floatFromInt(status.context_window);
        return 100 * tokens / window;
    }

    pub fn set_stats(status: *Status, stats: wire.SessionStats) void {
        status.input = stats.input;
        status.output = stats.output;
        status.cache_read = stats.cache_read;
        status.cache_write = stats.cache_write;
        status.context_tokens = stats.context_tokens;
        status.context_window = stats.context_window;
        const priced = if (stats.cost_accounting) |account| account.unknown == 0 else false;
        status.cost = known_cost(stats.cost, priced);
        status.tree_cost = stats.tree_cost;
    }

    pub fn update_stats(status: *Status, stats: wire.StatsUpdatedData) void {
        status.context_tokens = stats.context_tokens;
        status.context_window = stats.context_window;
        status.cost = known_cost(stats.cost, true);
        status.tree_cost = stats.tree_cost;
    }

    pub fn effective_cost(status: *const Status) ?f64 {
        if (status.tree_cost) |tree| {
            return known_cost(tree.total, tree.unknown == 0);
        }
        return status.cost;
    }
};

test "status: setting and stats updates" {
    var st: Status = .{};
    st.set_setting(.{ .key = "model", .value = .{ .string = "anthropic/claude-opus-4-6" } });
    try std.testing.expectEqualStrings("anthropic/claude-opus-4-6", st.model());
    try std.testing.expectEqualStrings("claude-opus-4-6", st.model_chip_name());
    try std.testing.expect(st.thinking_options().contains(.high));
    try std.testing.expect(!st.thinking_options().contains(.xhigh));
    st.set_setting(.{ .key = "mode", .value = .{ .string = "auto" } });
    try std.testing.expectEqualStrings("auto", st.value_name(MODE_SETTING).?);
    st.update_stats(.{ .context_tokens = 500, .context_window = 1000, .cost = 0.25 });
    try std.testing.expectEqual(@as(?i128, 50), st.context_percent());
    try std.testing.expectEqual(@as(?f64, 0.25), st.effective_cost());
}
