//! Thinking level catalog, model-menu options, cycling shortcut, and Settings inheritance
//! rows (General, Project, Workers).
//! reference: src/gui/app_thinking_levels.odin:19-200
const std = @import("std");
const ymui = @import("ymui");
const wire = @import("ymir_client").wire;
const controls = @import("settings_controls.zig");

const Context = ymui.Context;
const assert = std.debug.assert;

pub const Error = ymui.context.Error;

pub const THINKING_SELECT_W: f32 = 240;
pub const THINKING_VIEW_MS: u64 = 1000;
pub const LEVELS_MAX: u32 = 8;
pub const LEVEL_BYTES_MAX: u32 = 32;
pub const ROOT_BYTES_MAX: u32 = 512;

pub const Level = enum(u8) {
    adaptive,
    off,
    low,
    medium,
    high,
    xhigh,

    pub fn name(level: Level) []const u8 {
        return @tagName(level);
    }

    pub fn parse(raw: []const u8) ?Level {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0) return .adaptive;
        if (std.ascii.eqlIgnoreCase(trimmed, "max")) return .xhigh;
        if (std.ascii.eqlIgnoreCase(trimmed, "none")) return .off;
        if (std.ascii.eqlIgnoreCase(trimmed, "minimal")) return .low;
        return std.meta.stringToEnum(Level, trimmed);
    }
};

pub const LevelSet = std.EnumSet(Level);

pub const ProviderKind = enum(u8) { anthropic, responses, chat, glm, child };

const PROVIDERS = std.StaticStringMap(ProviderKind).initComptime(.{
    .{ "anthropic", .anthropic },
    .{ "anthropic-subscription", .anthropic },
    .{ "openai-codex", .responses },
    .{ "openai-chatgpt", .responses },
    .{ "openai-responses", .responses },
    .{ "openai", .chat },
    .{ "openrouter", .chat },
    .{ "zai", .glm },
    .{ "claude", .child },
    .{ "claude-code", .child },
    .{ "antigravity", .child },
});

/// reference: src/gui/app_thinking_levels.odin:19 (THINKING_SOURCES)
pub const Source = enum(u8) {
    session,
    worker_start,
    workers,
    project,
    general,
    default,

    pub fn label(source: Source) []const u8 {
        return switch (source) {
            .session => "Session",
            .worker_start => "Worker start",
            .workers => "Workers",
            .project => "Project",
            .general => "General",
            .default => "Default",
        };
    }

    pub fn from_wire(scope: ?wire.SettingScope) Source {
        return switch (scope orelse .default) {
            .session => .session,
            .project, .project_shared => .project,
            .global => .general,
            .default => .default,
        };
    }
};

pub const Driver = enum(u8) { ymir, claude, antigravity };

/// Levels offered by a model (`provider/model_id`), adaptive first.
/// reference: src/gui/app_thinking_levels.odin:29 (session_levels)
pub fn session_levels(model: []const u8, driver: Driver) LevelSet {
    _ = driver;
    if (model.len == 0) return .empty;
    const provider, const model_id = std.mem.cutScalar(u8, model, '/') orelse return .empty;
    return switch (PROVIDERS.get(provider) orelse return .initOne(.adaptive)) {
        .anthropic => if (std.mem.startsWith(u8, model_id, "claude-opus-4-6") or
            std.mem.startsWith(u8, model_id, "claude-sonnet-4-6"))
            .initMany(&.{ .adaptive, .off, .low, .medium, .high })
        else
            .full,
        .responses, .child => .initMany(&.{ .adaptive, .low, .medium, .high, .xhigh }),
        .chat => .initMany(&.{ .adaptive, .low, .medium, .high }),
        .glm => .initMany(&.{ .adaptive, .off }),
    };
}

/// Cycles to the next supported thinking level for `model` (wrapping around).
pub fn cycle_level(model: []const u8, driver: Driver, current: Level) Level {
    const allowed = session_levels(model, driver);
    if (allowed.count() <= 1) return current;
    const all = comptime std.enums.values(Level);
    var found = false;
    var first: ?Level = null;
    for (all) |lvl| {
        if (!allowed.contains(lvl)) continue;
        if (first == null) first = lvl;
        if (found) return lvl;
        if (lvl == current) found = true;
    }
    return first orelse current;
}

pub const MenuTarget = struct {
    session_model: []const u8 = "",
    session_thinking: []const u8 = "",
    driver: Driver = .ymir,
    worker_target: []const u8 = "",
    worker_model: []const u8 = "",
    worker_level: []const u8 = "",
    worker_cur_level: []const u8 = "",
};

pub const MenuLevels = struct {
    items: [LEVELS_MAX][]const u8 = undefined,
    count: u8 = 0,
    current: []const u8 = "",
    read_only: bool = false,

    pub fn slice(levels: *const MenuLevels) []const []const u8 {
        return levels.items[0..levels.count];
    }

    fn append(levels: *MenuLevels, label: []const u8) void {
        assert(levels.count < LEVELS_MAX);
        levels.items[levels.count] = label;
        levels.count += 1;
    }
};

/// Resolves the model picker's thinking levels, active choice, and readonly state
/// for the session or a target worker, keeping any unsupported saved value visible.
/// reference: src/gui/app_thinking_levels.odin:37 (model_menu_levels)
pub fn model_menu_levels(target: MenuTarget) MenuLevels {
    var out: MenuLevels = .{};
    if (target.worker_target.len > 0) {
        if (target.worker_model.len == 0) return out;
        const set = session_levels(target.worker_model, .ymir);
        for (std.enums.values(Level)) |lvl| {
            if (set.contains(lvl)) out.append(lvl.name());
        }
        out.current = if (target.worker_level.len > 0)
            target.worker_level
        else
            target.worker_cur_level;
        return out;
    }
    if (target.session_model.len == 0) return out;
    const set = session_levels(target.session_model, target.driver);
    out.current = if (target.session_thinking.len > 0) target.session_thinking else "adaptive";
    var has_current = false;
    for (std.enums.values(Level)) |lvl| {
        if (!set.contains(lvl)) continue;
        const n = lvl.name();
        if (std.mem.eql(u8, n, out.current)) has_current = true;
        out.append(n);
    }
    if (!has_current and out.count < LEVELS_MAX) out.append(out.current);
    return out;
}

/// Band label: "Thinking", or "Thinking · <Scope>" when inherited.
/// reference: src/gui/app_thinking_levels.odin:57 (thinking_band_label)
pub fn band_label(buffer: *[64]u8, source: Source, has_worker_target: bool) []const u8 {
    if (has_worker_target or source == .session or source == .default) return "Thinking";
    return std.mem.print(buffer, "Thinking · {s}", .{source.label()}) catch unreachable;
}

/// Chip badge: empty when adaptive by default; "high" or "high · Project" otherwise.
/// reference: src/gui/app_thinking_levels.odin:65 (thinking_chip)
pub fn chip_label(
    buffer: *[64]u8,
    value: []const u8,
    source: Source,
    driver: Driver,
) []const u8 {
    _ = driver;
    if (value.len == 0) return "";
    if (std.mem.eql(u8, value, "adaptive") and source == .default) return "";
    if (source == .session or source == .default) return value;
    return std.mem.print(buffer, "{s} · {s}", .{ value, source.label() }) catch unreachable;
}

pub const Inherited = struct {
    value: []const u8,
    from: []const u8,
};

/// Resolves General's configured value or adaptive by default.
/// reference: src/gui/app_thinking_levels.odin:106 (thinking_general)
pub fn thinking_general(default_thinking: []const u8) Inherited {
    if (default_thinking.len > 0) {
        if (Level.parse(default_thinking)) |lvl| {
            return .{ .value = lvl.name(), .from = Source.general.label() };
        }
    }
    return .{ .value = "adaptive", .from = Source.default.label() };
}

pub const SelectList = struct {
    labels: [LEVELS_MAX][]const u8 = undefined,
    values: [LEVELS_MAX][]const u8 = undefined,
    count: u8 = 0,
    active: ?u32 = null,
    default_buf: [LEVEL_BYTES_MAX]u8 = undefined,

    pub fn build(
        list: *SelectList,
        inherit_label: []const u8,
        current: []const u8,
    ) void {
        list.count = 0;
        list.active = if (current.len == 0 and inherit_label.len > 0) 0 else null;
        if (inherit_label.len > 0) {
            list.labels[0] = inherit_label;
            list.values[0] = "";
            list.count = 1;
        }
        for (std.enums.values(Level)) |lvl| {
            const val = lvl.name();
            if (std.mem.eql(u8, val, current)) list.active = list.count;
            list.labels[list.count] = if (lvl == .adaptive and inherit_label.len == 0)
                std.mem.print(&list.default_buf, "{s} (default)", .{val}) catch unreachable
            else
                val;
            list.values[list.count] = val;
            list.count += 1;
        }
        if (list.active == null and current.len > 0 and list.count < LEVELS_MAX) {
            list.active = list.count;
            list.labels[list.count] = current;
            list.values[list.count] = current;
            list.count += 1;
        }
    }
};

/// Settings select for thinking levels with optional Inherit row and legacy-value preservation.
/// reference: src/gui/app_thinking_levels.odin:80 (thinking_select)
pub fn thinking_select(
    ctx: *Context,
    select_state: *controls.Select,
    tag: []const u8,
    inherit_label: []const u8,
    current: []const u8,
) Error!?[]const u8 {
    var list: SelectList = .{};
    list.build(inherit_label, current);
    const picked = try controls.select(
        ctx,
        @src(),
        select_state,
        list.labels[0..list.count],
        list.active,
        .{
            .tag = tag,
            .width = THINKING_SELECT_W,
            .text = if (list.active) |at| list.labels[at] else "",
        },
    ) orelse return null;
    const next = list.values[picked];
    if (std.mem.eql(u8, next, current)) return null;
    return next;
}

/// Cached project thinking override read/write state (1000 ms refresh window).
/// reference: src/gui/app_thinking_levels.odin:128-183 (Thinking_View)
pub const ProjectThinkingView = struct {
    at_ms: u64 = 0,
    root_bytes: [ROOT_BYTES_MAX]u8 = undefined,
    root_len: u16 = 0,
    value_bytes: [LEVEL_BYTES_MAX]u8 = undefined,
    value_len: u8 = 0,

    pub fn root(view: *const ProjectThinkingView) []const u8 {
        return view.root_bytes[0..view.root_len];
    }

    pub fn value(view: *const ProjectThinkingView) []const u8 {
        return view.value_bytes[0..view.value_len];
    }

    pub fn clear(view: *ProjectThinkingView) void {
        view.* = .{};
    }

    /// Reads and caches the project's own thinking override when stale or root changed.
    /// reference: src/gui/app_thinking_levels.odin:141 (thinking_view_read)
    pub fn read(
        view: *ProjectThinkingView,
        project_root: []const u8,
        project_override: []const u8,
        now_ms: u64,
    ) void {
        if (view.at_ms != 0 and now_ms < view.at_ms +| THINKING_VIEW_MS and
            std.mem.eql(u8, view.root(), project_root)) return;
        view.clear();
        view.at_ms = @max(now_ms, 1);
        const rlen: u16 = @intCast(@min(project_root.len, ROOT_BYTES_MAX));
        @memcpy(view.root_bytes[0..rlen], project_root[0..rlen]);
        view.root_len = rlen;
        if (rlen == 0 or project_override.len == 0) return;
        const normalized = if (Level.parse(project_override)) |lvl|
            lvl.name()
        else
            project_override;
        const vlen: u8 = @intCast(@min(normalized.len, LEVEL_BYTES_MAX));
        @memcpy(view.value_bytes[0..vlen], normalized[0..vlen]);
        view.value_len = vlen;
    }

    /// Applies a write/reset to the project override and invalidates the cache for reload.
    /// reference: src/gui/app_thinking_levels.odin:174 (thinking_project_write)
    pub fn write(view: *ProjectThinkingView, next: ?[]const u8) void {
        view.value_len = 0;
        if (next) |val| {
            const vlen: u8 = @intCast(@min(val.len, LEVEL_BYTES_MAX));
            @memcpy(view.value_bytes[0..vlen], val[0..vlen]);
            view.value_len = vlen;
        }
        view.at_ms = 0;
    }
};

pub const RowChange = union(enum) {
    none,
    reset,
    set: []const u8,
};

/// Settings > General: global thinking level row ("" = adaptive default).
/// reference: src/gui/app_thinking_levels.odin:112 (thinking_general_row)
pub fn draw_general_row(
    ctx: *Context,
    select_state: *controls.Select,
    current: []const u8,
) Error!RowChange {
    const line = try controls.settings_row_begin(ctx, @src(), .{
        .tag = "thinking_general_row",
        .title = "Thinking",
        .description = "How much the model thinks before it answers; adaptive: the model " ++
            "decides. A session takes it when it starts; its model menu changes a session's own.",
        .dirty = current.len > 0,
    });
    defer controls.settings_row_end(ctx);
    if (line.reset) return .reset;
    const normalized = if (Level.parse(current)) |lvl| lvl.name() else current;
    if (try thinking_select(ctx, select_state, "thinking_general", "", normalized)) |picked| {
        if (std.mem.eql(u8, picked, "adaptive")) return .reset;
        return .{ .set = picked };
    }
    return .none;
}

/// Settings > Projects: project thinking override with inherited value and source shown.
/// reference: src/gui/app_thinking_levels.odin:158 (thinking_project_row)
pub fn draw_project_row(
    ctx: *Context,
    select_state: *controls.Select,
    view: *ProjectThinkingView,
    project_name: []const u8,
    general_thinking: []const u8,
) Error!RowChange {
    if (view.root_len == 0) return .none;
    const gen = thinking_general(general_thinking);
    var title_buf: [128]u8 = undefined;
    var inherit_buf: [64]u8 = undefined;
    const title = std.mem.print(
        &title_buf,
        "Thinking in {s}",
        .{project_name},
    ) catch "Thinking in project";
    const inherit = std.mem.print(
        &inherit_buf,
        "Inherit ({s} from {s})",
        .{ gen.value, gen.from },
    ) catch unreachable;
    const line = try controls.settings_row_begin(ctx, @src(), .{
        .tag = "thinking_project_row",
        .title = title,
        .description = "This project's value, over General's.",
        .dirty = view.value_len > 0,
    });
    defer controls.settings_row_end(ctx);
    if (line.reset) {
        view.write(null);
        return .reset;
    }
    if (try thinking_select(ctx, select_state, "thinking_project", inherit, view.value())) |val| {
        if (val.len == 0) {
            view.write(null);
            return .reset;
        }
        view.write(val);
        return .{ .set = val };
    }
    return .none;
}

/// Settings > Workers: worker default thinking with project-else-general inheritance.
/// reference: src/gui/app_thinking_levels.odin:186 (thinking_workers_row)
pub fn draw_workers_row(
    ctx: *Context,
    select_state: *controls.Select,
    project_view: *const ProjectThinkingView,
    general_thinking: []const u8,
    worker_thinking: []const u8,
) Error!RowChange {
    var base = thinking_general(general_thinking);
    if (project_view.value_len > 0) {
        base = .{ .value = project_view.value(), .from = Source.project.label() };
    }
    var inherit_buf: [64]u8 = undefined;
    const inherit = std.mem.print(
        &inherit_buf,
        "Inherit ({s} from {s})",
        .{ base.value, base.from },
    ) catch unreachable;
    const cur = if (worker_thinking.len > 0)
        (if (Level.parse(worker_thinking)) |lvl| lvl.name() else worker_thinking)
    else
        "";
    const line = try controls.settings_row_begin(ctx, @src(), .{
        .tag = "thinking_workers_row",
        .title = "Workers' thinking",
        .description = "The workers' value, over the project's and General's. " ++
            "A worker start's effort wins over it.",
        .dirty = worker_thinking.len > 0,
    });
    defer controls.settings_row_end(ctx);
    if (line.reset) return .reset;
    if (try thinking_select(ctx, select_state, "thinking_workers", inherit, cur)) |val| {
        if (val.len == 0) return .reset;
        return .{ .set = val };
    }
    return .none;
}

const testing = std.testing;

// reference: src/gui/app_thinking_levels.odin:29
test "thinking levels: session_levels, cycle_level, and model_menu_levels cover targets" {
    const claude46 = session_levels("anthropic/claude-opus-4-6", .ymir);
    try testing.expect(claude46.contains(.adaptive));
    try testing.expect(claude46.contains(.high));
    try testing.expect(!claude46.contains(.xhigh));
    try testing.expectEqual(Level.off, cycle_level("anthropic/claude-opus-4-6", .ymir, .adaptive));
    try testing.expectEqual(Level.adaptive, cycle_level("anthropic/claude-opus-4-6", .ymir, .high));

    // External backends (Claude Code and Antigravity) offer selectable effort levels.
    const claude_menu = model_menu_levels(.{
        .session_model = "claude-code/opus",
        .session_thinking = "high",
        .driver = .claude,
    });
    try testing.expect(!claude_menu.read_only);
    try testing.expectEqualStrings("high", claude_menu.current);
    try testing.expectEqual(@as(usize, 5), claude_menu.slice().len);

    // Unsupported saved level stays appended to the offered list.
    const saved = model_menu_levels(.{
        .session_model = "zai/glm-4",
        .session_thinking = "xhigh",
        .driver = .ymir,
    });
    try testing.expect(!saved.read_only);
    try testing.expectEqual(@as(usize, 3), saved.slice().len);
    try testing.expectEqualStrings("xhigh", saved.slice()[2]);

    // Worker target uses worker_model and worker_level / worker_cur_level.
    const worker = model_menu_levels(.{
        .worker_target = "w1",
        .worker_model = "openai-codex/gpt-5",
        .worker_cur_level = "medium",
    });
    try testing.expectEqualStrings("medium", worker.current);
    try testing.expectEqual(@as(usize, 5), worker.slice().len);
}

// reference: src/gui/app_thinking_levels.odin:80
test "thinking levels: select list, general default, project cache, and badges" {
    var list: SelectList = .{};
    list.build("", "adaptive");
    try testing.expectEqualStrings("adaptive (default)", list.labels[0]);
    try testing.expectEqual(@as(?u32, 0), list.active);

    list.build("Inherit (high from General)", "legacy");
    try testing.expectEqualStrings("Inherit (high from General)", list.labels[0]);
    try testing.expectEqual(@as(?u32, 7), list.active);
    try testing.expectEqualStrings("legacy", list.values[7]);

    const def = thinking_general("");
    try testing.expectEqualStrings("adaptive", def.value);
    try testing.expectEqualStrings("Default", def.from);
    const set = thinking_general("high");
    try testing.expectEqualStrings("high", set.value);
    try testing.expectEqualStrings("General", set.from);

    var pv: ProjectThinkingView = .{};
    pv.read("/repo/a", "low", 100);
    try testing.expectEqualStrings("low", pv.value());
    // Cached within 1000 ms for the same root.
    pv.read("/repo/a", "high", 500);
    try testing.expectEqualStrings("low", pv.value());
    // Write clears timestamp so next read refreshes.
    pv.write("medium");
    try testing.expectEqual(@as(u64, 0), pv.at_ms);
    pv.read("/repo/a", "high", 600);
    try testing.expectEqualStrings("high", pv.value());

    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("", chip_label(&buf, "adaptive", .default, .ymir));
    try testing.expectEqualStrings("high · Project", chip_label(&buf, "high", .project, .ymir));
    try testing.expectEqualStrings("Thinking · Project", band_label(&buf, .project, false));
}

// no reference test: Zig GUI thinking levels for antigravity backend driver and provider
test "thinking levels: antigravity provider and driver offer effort levels" {
    const expected = LevelSet.initMany(&.{ .adaptive, .low, .medium, .high, .xhigh });
    try testing.expectEqual(expected, session_levels("antigravity/gemini-4-neon", .ymir));
    try testing.expectEqual(expected, session_levels("antigravity/gemini-4-neon", .antigravity));
    const menu = model_menu_levels(.{
        .session_model = "antigravity/gemini-4-neon",
        .session_thinking = "medium",
        .driver = .antigravity,
    });
    try testing.expect(!menu.read_only);
    try testing.expectEqualStrings("medium", menu.current);
    try testing.expectEqual(@as(usize, 5), menu.slice().len);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("high", chip_label(&buf, "high", .session, .antigravity));
}
