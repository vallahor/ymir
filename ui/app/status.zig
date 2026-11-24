//! The open session's settings and stats as the app knows them, and the status row under the
//! composer: a spinner while a turn runs and the terminal has the focus, then the model (with
//! a "no key" mark when the agent cannot run it), the security mode, the context tokens and the
//! cost.

test {
    _ = @import("status_cost_test.zig");
}

const std = @import("std");
const state_file = @import("state.zig");
const status_format = @import("status_format.zig");
const ymui = @import("ymui");
const ymir_client = @import("ymir_client");
const markdown = @import("markdown.zig");

const wire = ymir_client.wire;
const themes = ymui.themes;
const Context = ymui.Context;
const Error = ymui.context.Error;
const assert = std.debug.assert;

/// A longer model name shows its start.
pub const MODEL_BYTES_MAX = 128;
/// A longer root of an untrusted working tree shows its start.
pub const TRUST_ROOT_BYTES_MAX = 512;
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
    },
    .{
        .key = "sandbox_bash",
        .about = "in ask mode, the bash calls that run with no card",
        .values = &.{ "ask", "read", "all" },
    },
    .{
        .key = "codemode_stream",
        .about = "what a codemode call runs while the model writes it",
        .values = &.{ "on", "reads", "off" },
    },
    .{
        .key = "driver",
        .about = "the backend of new sessions",
        .scope = .global,
        .values = &.{ "ymir", "claude-code" },
        .labels = &.{ "ymir", "Claude Code" },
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
        .key = "review_risky",
        .about = "a risky worker diff gets a review",
        .values = &.{ "off", "on" },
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
pub const Mode = enum(u8) { read_only, ask, auto, full };
pub const MODE_NAMES = [_][]const u8{ "Read-only", "Ask", "Auto", "Full access" };
pub const MODE_DETAILS = [_][]const u8{
    "No edits. Only read-only commands run.",
    "Confirm edits and commands that are not read-only.",
    "Edit the project. Ask for risky commands and paths outside the project.",
    "No questions. Hard locks still apply.",
};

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
    more: StatusMore = .{},
    row_id: ymui.Id = .none,
    model_bytes: [MODEL_BYTES_MAX]u8 = undefined,
    model_len: u8 = 0,
    /// The agent cannot run the model: `x-ymir/state` gives its model `"x-ymir/usable": false`.
    no_key: bool = false,
    /// The session's working tree is not trusted: `x-ymir/state` gives `workspaceTrust` with
    /// `"trusted": false`. Its files do not reach the agent, and its Git diff is not read.
    untrusted: bool = false,
    trust_root_bytes: [TRUST_ROOT_BYTES_MAX]u8 = undefined,
    trust_root_len: u16 = 0,
    /// The value in force of each of SETTINGS, as an index in its values; null: unknown.
    current: [SETTINGS.len]?u8 = @splat(null),
    thinking_scope: ?wire.SettingLayer = null,
    context_tokens: ?i64 = null,
    context_window: i64 = 0,
    input: i64 = 0,
    output: i64 = 0,
    /// No live quota window is sent by the host yet.
    weekly_percent: ?u8 = null,
    cost: ?f64 = null,
    /// The terminal has the focus: the spinner turns only then.
    terminal_focused: bool = true,
    /// The kind of front end: it gives the themes it lists and its default theme.
    host: themes.Host = .window,

    /// Forgets the session's values; the terminal's focus and the host stay.
    pub fn clear(status: *Status) void {
        status.* = .{ .terminal_focused = status.terminal_focused, .host = status.host };
    }

    /// The theme that shows: the setting's preset when this front end lists it, else the
    /// front end's default.
    pub fn theme(status: *const Status) themes.ThemeId {
        const default = themes.default_of(status.host);
        const index = status.current[THEME_SETTING] orelse return default;
        const id: themes.ThemeId = @fromBackingInt(index);
        return if (themes.listed(id, status.host)) id else default;
    }

    pub fn access_label(status: *const Status) []const u8 {
        const index = status.current[MODE_SETTING] orelse return "Access";
        const mode: Mode = @fromBackingInt(index);
        return switch (mode) {
            inline else => |each| switch (status.current[SANDBOX_SETTING] orelse 2) {
                0 => MODE_NAMES[@backingInt(each)] ++ " · sandbox",
                1 => MODE_NAMES[@backingInt(each)] ++ " · no sandbox",
                else => MODE_NAMES[@backingInt(each)],
            },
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
        const provider, const model_id = std.mem.cutScalar(u8, status.model(), '/') orelse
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
            .child => .initOne(.adaptive),
        };
    }

    pub fn thinking_read_only(status: *const Status) bool {
        const provider, _ = std.mem.cutScalar(u8, status.model(), '/') orelse return false;
        return THINKING_PROVIDERS.get(provider) == .child;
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

    /// The chip shows the model ID; writes and effort lookup use the qualified name.
    pub fn model_chip_name(status: *const Status) []const u8 {
        _, const id = std.mem.cutScalar(u8, status.model(), '/') orelse
            return status.model();
        return id;
    }

    /// The root of the untrusted working tree; empty when the agent did not name it.
    pub fn trust_root(status: *const Status) []const u8 {
        return status.trust_root_bytes[0..status.trust_root_len];
    }

    /// The `workspaceTrust` of an `x-ymir/state` value. A state without it changes nothing.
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
        if (std.mem.eql(u8, key, "model")) {
            const name = switch (value) {
                .string => |text| markdown.clip_utf8(text, MODEL_BYTES_MAX),
                else => "",
            };
            @memcpy(status.model_bytes[0..name.len], name);
            status.model_len = @intCast(name.len);
            return;
        }
        if (std.mem.eql(u8, key, "x-ymir/state")) {
            status.no_key = !model_usable(value);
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

    pub fn set_stats(status: *Status, stats: wire.SessionStats) void {
        status.input = stats.input;
        status.output = stats.output;
        status.context_tokens = stats.context_tokens;
        status.context_window = stats.context_window;
        // A zero subtotal does not price calls the agent could not account for.
        const priced = if (stats.cost_accounting) |account| account.unknown == 0 else false;
        status.cost = known_cost(stats.cost, priced);
    }

    pub fn update_stats(status: *Status, stats: wire.StatsUpdatedData) void {
        status.context_tokens = stats.context_tokens;
        status.context_window = stats.context_window;
        status.cost = known_cost(stats.cost, true);
    }

    fn known_cost(cost: ?f64, zero_known: bool) ?f64 {
        const amount = cost orelse return null;
        if (amount > 0 or (amount == 0 and zero_known)) return amount;
        return null;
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
        const gap_token: ymui.metrics.Space = if (pixels) .row_gap else .sm;
        const gap: f32 = @floatFromInt(ctx.metrics.space(gap_token));
        const line = ctx.metrics.line;
        status.row_id = try ymui.row_begin(ctx, @src(), .{
            .tag = "status",
            .width = if (ctx.metrics.unit == .pixel) .{ .fixed = width } else .grow,
            .height = .{ .fixed = line },
            .gap = gap_token,
            .align_y = .center,
            // The center card clips horizontally. Leave the plain 24 px face its full height.
            .clip_x = more_skills == null,
        });
        if (running and status.terminal_focused) {
            const glyph = spinner_glyph(ymui.animation.step_at(ctx, @src(), SPIN_MS));
            const spinner: ymui.element.LabelOptions = .{
                .tag = "spinner",
                .role = if (pixels) .small else .ui,
                .color = .accent,
                .wrap = .none,
            };
            _ = try ymui.label(ctx, @src(), glyph, spinner);
            if (more_skills != null) leading += ctx.text_size(spinner.role, glyph).width + gap;
        }
        if (status.no_key) {
            const options: ymui.element.LabelOptions = .{
                .tag = "status_no_key",
                .role = if (pixels) .small else .ui,
                .color = .warning,
                .wrap = .none,
            };
            _ = try ymui.label(ctx, @src(), "no key", options);
            if (more_skills != null) leading += ctx.text_size(options.role, "no key").width + gap;
        }
        const small: ymui.element.LabelOptions = .{
            .role = .small,
            .color = if (pixels) .faint_text else .muted,
            .wrap = .none,
        };
        if (status.context_window > 0) {
            var buffer: [PART_BYTES_MAX]u8 = undefined;
            const tokens = format_tokens(&buffer, status.context_tokens, status.context_window);
            _ = try ymui.label(ctx, @src(), tokens, small);
            if (more_skills != null) leading += ctx.text_size(.small, tokens).width + gap;
        }
        // Reserve the handle before placing the optional totals. Keep their order. When the
        // left flank fills, continue the totals on the right if the whole suffix fits there.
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
        if (status.cost) |amount| {
            totals[count] = std.mem.print(&buffers[count], "${d:.2}", .{amount}) catch "$?";
            count += 1;
        }
        var percent_buffer: [4]u8 = undefined;
        const percent_text = if (status.weekly_percent) |percent|
            std.mem.print(&percent_buffer, "{d}%", .{percent}) catch unreachable
        else
            "";
        var insert_at = count;
        var widths: [3]f32 = @splat(0);
        if (more_skills != null) {
            const room = StatusMore.flank(width, line / 20);
            var right: f32 = 2 * gap; // the grow spacer and the next field
            if (status.weekly_percent != null) {
                right += ctx.text_size(.small, "wk").width + 24 * line / 20 +
                    ctx.text_size(.small, percent_text).width + 3 * gap;
            }
            var left = leading;
            for (totals[0..count], widths[0..count]) |label, *w| {
                w.* = ctx.text_size(.small, label).width + gap;
                left += w.*;
            }
            var split = count;
            while (split > 0 and left > room) {
                split -= 1;
                left -= widths[split];
                right += widths[split];
            }
            if (left <= room and right <= room) insert_at = split;
        }
        var action: StatusMore.Action = .none;
        for (0..count + 1) |i| {
            if (i == insert_at) {
                if (more_skills != null) {
                    const trust = if (status.untrusted) status.trust_root() else null;
                    action = try status.more.draw(ctx, width, leading, trust);
                } else {
                    status.more = .{};
                    if (ctx.metrics.unit == .cell) _ = try ymui.label(ctx, @src(), "…", small);
                }
            }
            if (i == count) break;
            var part = small;
            part.key = .{ .number = @intCast(i) };
            _ = try ymui.label(ctx, @src(), totals[i], part);
            leading += widths[i];
        }
        try ymui.spacer(ctx, @src(), .none);
        if (skills) |button| if (!pixels) {
            var skills_buffer: [PART_BYTES_MAX]u8 = undefined;
            const skills_text =
                std.mem.print(&skills_buffer, "Skills ({d})", .{button.loaded}) catch "Skills";
            if (try ymui.button(ctx, @src(), skills_text, .{
                .tag = "status_skills",
                .style = .subtle,
                .on = button.open,
            })) action = .skills;
        };
        if (status.weekly_percent) |percent| {
            try draw_usage(ctx, percent, percent_text, small);
        }
        ymui.row_end(ctx);
        return action;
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
        status.measure_format(ctx, &line, widths, more_skills != null);
        line.collapse(widths);
        line.fit(widths, width);
        status.row_id = try ymui.row_begin(ctx, @src(), .{
            .tag = "status",
            .width = .{ .fixed = width },
            .height = .{ .fixed = ctx.metrics.line },
            .align_y = .center,
            .clip_x = true,
        });
        defer ymui.row_end(ctx);
        return status.draw_format_parts(ctx, &line, widths, width);
    }

    fn measure_format(
        status: *const Status,
        ctx: *Context,
        line: *const status_format.Line,
        widths: []f32,
        more_available: bool,
    ) void {
        var buffer: [PART_BYTES_MAX]u8 = undefined;
        const scale = ctx.metrics.line / 20;
        var has_more = false;
        for (line.kinds[0..line.count], widths, 0..) |kind, *width, index| {
            const text = line.text(index);
            width.* = switch (kind) {
                .more => more: {
                    // The row owns one opener and one popup.
                    if (!more_available or has_more) break :more -1;
                    has_more = true;
                    break :more StatusMore.slot_width(scale);
                },
                .usage => usage: {
                    const percent = status.weekly_percent orelse break :usage -1;
                    if (text.len > 0 and !std.mem.eql(u8, text, "wk")) break :usage -1;
                    const shown = usage_percent(&buffer, percent);
                    break :usage ctx.text_size(.small, "wk").width + 24 * scale +
                        ctx.text_size(.small, shown).width + 2 * ctx.metrics.gap(.row_gap);
                },
                .fill => 0,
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
    ) Error!StatusMore.Action {
        const small: ymui.element.LabelOptions = .{
            .role = .small,
            .color = .faint_text,
            .wrap = .none,
        };
        var buffer: [PART_BYTES_MAX]u8 = undefined;
        var action: StatusMore.Action = .none;
        var more_drawn = false;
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
                    action = try status.more.draw_at(ctx, row_width, left - gap, .{
                        .free = gap,
                        .trust = if (status.untrusted) status.trust_root() else null,
                    });
                    more_drawn = true;
                    gap = 0;
                    continue;
                },
                else => {},
            }
            if (gap > 0) {
                _ = try ymui.box_begin(ctx, @src(), .{
                    .key = .{ .number = index },
                    .width = .{ .fixed = gap },
                });
                ymui.box_end(ctx);
                gap = 0;
            }
            if (kind == .usage) {
                _ = try ymui.row_begin(ctx, @src(), .{
                    .key = .{ .number = index },
                    .width = .{ .fixed = width },
                    .align_y = .center,
                    .gap = .row_gap,
                });
                const percent = status.weekly_percent.?;
                try draw_usage(ctx, percent, usage_percent(&buffer, percent), small);
                ymui.row_end(ctx);
            } else {
                var label = small;
                label.key = .{ .number = index };
                const text = status.format_text(&buffer, kind, line.text(index)).?;
                _ = try ymui.label(ctx, @src(), text, label);
            }
        }
        if (!more_drawn) status.more = .{};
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
            .ctx => if (status.context_window > 0)
                format_tokens(buffer, status.context_tokens, status.context_window)
            else
                null,
            .tokens => format_totals(buffer, status.input, status.output),
            .cost => if (status.cost) |amount|
                std.mem.print(buffer, "${d:.2}", .{amount}) catch "$?"
            else
                null,
            .more, .usage, .fill => unreachable,
        };
    }
};

fn usage_percent(buffer: []u8, percent: u8) []const u8 {
    return std.mem.print(buffer, "{d}%", .{percent}) catch unreachable;
}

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

fn draw_usage(
    ctx: *Context,
    percent: u8,
    percent_text: []const u8,
    small: ymui.element.LabelOptions,
) Error!void {
    const pixels = ctx.metrics.unit == .pixel;
    const line = ctx.metrics.line;
    const meter_width = if (pixels) 24 * line / 20 else line * 3;
    const height: f32 = @floatFromInt(@max(1, ctx.metrics.space(.sm)));
    _ = try ymui.label(ctx, @src(), "wk", small);
    _ = try ymui.row_begin(ctx, @src(), .{
        .width = .{ .fixed = meter_width },
        .height = .{ .fixed = height },
        .fill = .border,
        .radius = .round,
    });
    const fraction = @as(f32, @floatFromInt(percent)) / 100;
    _ = try ymui.box_begin(ctx, @src(), .{
        .width = if (pixels) .{ .fixed = if (percent > 0)
            @min(meter_width, @max(height, meter_width * fraction))
        else
            0 } else .{ .percent = fraction },
        .height = .grow,
        .fill = if (!pixels)
            .accent
        else if (percent < 70)
            .muted
        else if (percent < 90)
            .warning
        else
            .danger,
        .radius = .round,
    });
    ymui.box_end(ctx);
    ymui.row_end(ctx);
    _ = try ymui.label(ctx, @src(), percent_text, small);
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
