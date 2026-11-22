//! The `/` palette: a list over the session's commands and skills (`commands/list`), the models
//! (`model/list`), the themes and the settings of the session layer. Typing filters the list of
//! the level that shows; Up and Down move; Enter opens a level (the models, the themes, the
//! settings, a setting's values) or chooses; the `grammars` row shows the grammar card; Escape goes back one level and closes the palette
//! at the top. A command goes into the composer; a model, a theme or a setting's value waits in
//! `chosen` for `settings/write`. The theme under the cursor shows at once (`preview`); Escape
//! from the themes ends the preview, so the theme in force shows again. The palette is a trap:
//! while it shows it takes every key.

const std = @import("std");
const ymui = @import("ymui");
const ymir_client = @import("ymir_client");
const status_file = @import("status.zig");
const markdown = @import("markdown.zig");

const wire = ymir_client.wire;
const Allocator = std.mem.Allocator;
const Context = ymui.Context;
const Error = ymui.context.Error || Allocator.Error;
const Status = status_file.Status;
const SETTINGS = status_file.SETTINGS;
const THEME_SETTING = status_file.THEME_SETTING;
const themes = ymui.themes;
const assert = std.debug.assert;

/// The bytes of the filter.
pub const FILTER_BYTES_MAX = 64;
/// The commands, skills and models one palette keeps; more do not show.
pub const ENTRIES_MAX = 512;
/// The bytes of the names and texts of the entries.
pub const STORE_BYTES_MAX = 256 * 1024;
/// A longer name or text shows its start.
const TEXT_BYTES_MAX = 160;
/// The rows of a level in view.
pub const ROWS_SHOWN = 10;
/// The rows of the top level that are not entries: the models, the themes and the settings.
const ROOT_FIXED = 4;
pub const ROWS_MAX = ENTRIES_MAX + ROOT_FIXED + SETTINGS.len;

comptime {
    assert(std.enums.values(ymui.themes.ThemeId).len <= ROWS_MAX);
}

pub const Level = enum(u8) { root, models, themes, settings, values };

/// The filter line of the themes when it is empty.
pub const THEME_PLACEHOLDER = "Select Theme...";

pub const EntryKind = enum(u8) { command, skill, model };

pub const Span = struct {
    start: u32 = 0,
    len: u32 = 0,
};

pub const Entry = struct {
    kind: EntryKind,
    name: Span,
    detail: Span,
};

/// What the palette chose for the server.
pub const Chosen = union(enum) {
    /// `model` takes the model at this entry.
    model: u32,
    /// `model` takes the `provider/id` that the filter held (`Palette.typed_model`): a model
    /// that the list does not hold, such as a model of a provider whose key is set.
    typed,
    /// The setting at this index of SETTINGS takes its value at `value`.
    setting: struct { setting: u8, value: u8 },
};

/// What a row does on Enter.
pub const Action = union(enum) {
    level: Level,
    /// The values of the setting at this index of SETTINGS.
    values: u8,
    /// The command or the skill at this entry goes into the composer.
    insert: u32,
    chosen: Chosen,
    /// The grammar card of the project's languages.
    grammars,
};

pub const Row = struct {
    label: []const u8,
    detail: []const u8 = "",
    /// The value in force.
    marked: bool = false,
    action: Action,
};

pub const Palette = struct {
    shown: bool = false,
    level: Level = .root,
    /// The setting whose values show (`values`).
    setting: u8 = 0,
    /// The level that opened the themes: Escape goes back to it.
    themes_from: Level = .root,
    filter_bytes: [FILTER_BYTES_MAX]u8 = undefined,
    filter_len: u8 = 0,
    cursor: u32 = 0,
    /// The lists of the open session came.
    loaded: bool = false,
    entries: std.ArrayList(Entry) = .empty,
    store: std.ArrayList(u8) = .empty,
    /// The filter of the last `typed` choice.
    typed_bytes: [FILTER_BYTES_MAX]u8 = undefined,
    typed_len: u8 = 0,

    pub fn deinit(palette: *Palette, gpa: Allocator) void {
        palette.entries.deinit(gpa);
        palette.store.deinit(gpa);
        palette.* = undefined;
    }

    pub fn filter(palette: *const Palette) []const u8 {
        return palette.filter_bytes[0..palette.filter_len];
    }

    pub fn typed_model(palette: *const Palette) []const u8 {
        return palette.typed_bytes[0..palette.typed_len];
    }

    pub fn text(palette: *const Palette, span: Span) []const u8 {
        return palette.store.items[span.start..][0..span.len];
    }

    pub fn open(palette: *Palette) void {
        palette.shown = true;
        palette.go(.root);
    }

    pub fn close(palette: *Palette) void {
        palette.shown = false;
        palette.go(.root);
    }

    fn go(palette: *Palette, level: Level) void {
        palette.level = level;
        palette.filter_len = 0;
        palette.cursor = 0;
    }

    /// Escape: one level up; the top level closes. The settings list comes back on the setting
    /// it opened.
    pub fn back(palette: *Palette) void {
        switch (palette.level) {
            .root => palette.close(),
            .models, .settings => palette.go(.root),
            .themes => {
                const from = palette.themes_from;
                palette.go(from);
                if (from == .settings) palette.cursor = THEME_SETTING;
            },
            .values => {
                palette.go(.settings);
                palette.cursor = palette.setting;
            },
        }
    }

    /// The themes, from the level that shows, with the cursor on the theme in force.
    pub fn open_themes(palette: *Palette, status: *const Status) void {
        palette.themes_from = palette.level;
        palette.go(.themes);
        var buffer: [ROWS_MAX]Row = undefined;
        for (palette.rows(status, &buffer), 0..) |row, index| {
            if (row.marked) palette.cursor = @intCast(index);
        }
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
                .model, .typed => null,
            },
            .level, .values, .insert, .grammars => null,
        };
    }

    /// The lists of another session do not hold for this one.
    pub fn forget(palette: *Palette) void {
        palette.close();
        palette.loaded = false;
        palette.entries.clearRetainingCapacity();
        palette.store.clearRetainingCapacity();
    }

    /// Keeps the commands, the skills and the models of the session.
    pub fn fill(
        palette: *Palette,
        gpa: Allocator,
        commands: wire.CommandsListResult,
        models: wire.ModelListResult,
    ) Allocator.Error!void {
        palette.entries.clearRetainingCapacity();
        palette.store.clearRetainingCapacity();
        palette.loaded = true;
        for (commands.commands) |command| {
            try palette.add(gpa, .command, command.name, command.description);
        }
        for (commands.skills) |skill| try palette.add(gpa, .skill, skill.name, skill.description);
        for (models.models) |model| {
            var name_buffer: [TEXT_BYTES_MAX]u8 = undefined;
            const name = std.mem.print(&name_buffer, "{s}/{s}", .{ model.provider, model.id }) catch
                markdown.clip_utf8(model.id, TEXT_BYTES_MAX);
            try palette.add(gpa, .model, name, model.name);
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
            .name = palette.put(name_kept),
            .detail = palette.put(detail_kept),
        });
    }

    fn put(palette: *Palette, bytes: []const u8) Span {
        const start: u32 = @intCast(palette.store.items.len);
        palette.store.appendSliceAssumeCapacity(bytes);
        return .{ .start = start, .len = @intCast(bytes.len) };
    }

    /// The rows of the level that shows, which the filter keeps.
    pub fn rows(
        palette: *const Palette,
        status: *const Status,
        buffer: *[ROWS_MAX]Row,
    ) []const Row {
        var count: usize = 0;
        switch (palette.level) {
            .root => {
                buffer[count] = .{
                    .label = "model",
                    .detail = status.model(),
                    .action = .{ .level = .models },
                };
                count += 1;
                buffer[count] = .{
                    .label = "theme",
                    .detail = themes.preset(status.theme()).name,
                    .action = .{ .level = .themes },
                };
                count += 1;
                buffer[count] = .{
                    .label = "settings",
                    .detail = "the settings of this session",
                    .action = .{ .level = .settings },
                };
                count += 1;
                buffer[count] = .{
                    .label = "grammars",
                    .detail = "the tree-sitter grammars of the project's languages",
                    .action = .grammars,
                };
                count += 1;
                for (palette.entries.items, 0..) |entry, index| {
                    if (entry.kind == .model) continue;
                    buffer[count] = .{
                        .label = palette.text(entry.name),
                        .detail = palette.text(entry.detail),
                        .action = .{ .insert = @intCast(index) },
                    };
                    count += 1;
                }
            },
            .models => {
                var listed = false;
                for (palette.entries.items, 0..) |entry, index| {
                    if (entry.kind != .model) continue;
                    const name = palette.text(entry.name);
                    if (std.mem.eql(u8, name, palette.filter())) listed = true;
                    buffer[count] = .{
                        .label = name,
                        .detail = palette.text(entry.detail),
                        .marked = std.mem.eql(u8, name, status.model()),
                        .action = .{ .chosen = .{ .model = @intCast(index) } },
                    };
                    count += 1;
                }
                // A typed `provider/id` that the list does not hold is a row too.
                if (!listed and model_shaped(palette.filter())) {
                    buffer[count] = .{
                        .label = palette.filter(),
                        .detail = "use this model",
                        .action = .{ .chosen = .typed },
                    };
                    count += 1;
                }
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
            .settings => for (SETTINGS, 0..) |setting, index| {
                // The theme's values are the themes, with their preview.
                const action: Action = if (index == THEME_SETTING)
                    .{ .level = .themes }
                else
                    .{ .values = @intCast(index) };
                buffer[count] = .{
                    .label = setting.key,
                    .detail = status.value_name(@intCast(index)) orelse setting.about,
                    .action = action,
                };
                count += 1;
            },
            .values => for (SETTINGS[palette.setting].values, 0..) |value, index| {
                const value_index: u8 = @intCast(index);
                const chosen: Chosen = .{
                    .setting = .{ .setting = palette.setting, .value = value_index },
                };
                buffer[count] = .{
                    .label = value,
                    .marked = status.current[palette.setting] == value_index,
                    .action = .{ .chosen = chosen },
                };
                count += 1;
            },
        }
        assert(count <= ROWS_MAX);
        // The filter keeps the rows whose label holds it, in their order.
        var kept: usize = 0;
        for (buffer[0..count]) |row| {
            if (!contains_folded(row.label, palette.filter())) continue;
            buffer[kept] = row;
            kept += 1;
        }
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
                else => {},
            }
        }
        return chosen;
    }

    fn press(
        palette: *Palette,
        ctx: *Context,
        pressed: ymui.event.Key,
        status: *const Status,
    ) ?Action {
        const typing = !pressed.mods.ctrl and !pressed.mods.alt and !pressed.mods.super;
        switch (pressed.code) {
            .escape => palette.back(),
            .up => palette.cursor -|= 1,
            .down => palette.cursor += 1,
            .backspace => palette.filter_len = drop_last_codepoint(palette.filter()),
            .enter => {
                var buffer: [ROWS_MAX]Row = undefined;
                const listed = palette.rows(status, &buffer);
                if (listed.len == 0) return null;
                const action = listed[@min(palette.cursor, listed.len - 1)].action;
                switch (action) {
                    .level => |level| switch (level) {
                        .themes => palette.open_themes(status),
                        .root, .models, .settings, .values => palette.go(level),
                    },
                    .values => |setting| {
                        palette.go(.values);
                        palette.setting = setting;
                        palette.cursor = status.current[setting] orelse 0;
                    },
                    .insert, .chosen, .grammars => {
                        if (action == .chosen and action.chosen == .typed) {
                            @memcpy(palette.typed_bytes[0..palette.filter_len], palette.filter());
                            palette.typed_len = palette.filter_len;
                        }
                        palette.close();
                        return action;
                    },
                }
            },
            .codepoint => if (typing) {
                const typed = ctx.event_text(pressed.text);
                if (palette.filter_len + typed.len <= FILTER_BYTES_MAX) {
                    @memcpy(palette.filter_bytes[palette.filter_len..][0..typed.len], typed);
                    palette.filter_len += @intCast(typed.len);
                    palette.cursor = 0;
                }
            },
            else => {},
        }
        return null;
    }

    /// The lines the palette takes in the frame flow (the inline style): the filter, the rows,
    /// the hint and the border.
    pub fn frame_lines(palette: *const Palette, status: *const Status) u16 {
        var buffer: [ROWS_MAX]Row = undefined;
        const count = palette.rows(status, &buffer).len;
        return @intCast(@max(1, @min(count, ROWS_SHOWN)) + 4);
    }

    /// The filter line, the rows in view and the hint.
    pub fn draw(palette: *Palette, ctx: *Context, status: *const Status) Error!void {
        var buffer: [ROWS_MAX]Row = undefined;
        const listed = palette.rows(status, &buffer);
        if (listed.len > 0) {
            const last: u32 = @intCast(listed.len - 1);
            palette.cursor = @min(palette.cursor, last);
        }
        const line = ctx.metrics.line;
        const char_width = ctx.text_size(.ui, "x").width;
        const width = @min(char_width * 72, ctx.metrics.size.width - 2 * char_width);
        _ = try ymui.column_begin(ctx, @src(), .{
            .tag = "palette_body",
            .width = .{ .fixed = width },
        });
        _ = try ymui.row_begin(ctx, @src(), .{
            .width = .grow,
            .height = .{ .fixed = line },
            .gap = .sm,
        });
        if (palette.level == .themes) {
            _ = try ymui.box_begin(ctx, @src(), .{ .tag = "theme_chip", .fill = .raised });
            _ = try ymui.label(ctx, @src(), path(palette), .{ .color = .accent, .wrap = .none });
            ymui.box_end(ctx);
        } else {
            _ = try ymui.label(ctx, @src(), path(palette), .{ .color = .accent, .wrap = .none });
        }
        const filter_options: ymui.element.LabelOptions = .{
            .tag = "palette_filter",
            .wrap = .none,
        };
        _ = try ymui.label(ctx, @src(), palette.filter(), filter_options);
        _ = try ymui.label(ctx, @src(), "▏", .{ .color = .focus, .wrap = .none });
        if (palette.level == .themes and palette.filter_len == 0) {
            const placeholder: ymui.element.LabelOptions = .{
                .tag = "theme_placeholder",
                .color = .faint,
                .wrap = .none,
            };
            _ = try ymui.label(ctx, @src(), THEME_PLACEHOLDER, placeholder);
        }
        ymui.row_end(ctx);
        if (listed.len == 0) {
            const empty = switch (palette.level) {
                .models => if (palette.loaded) NO_MODEL_TEXT else "Loading",
                .root, .themes, .settings, .values => "No match",
            };
            _ = try ymui.label(ctx, @src(), empty, .{ .color = .muted, .wrap = .none });
        }
        const first = if (palette.cursor >= ROWS_SHOWN) palette.cursor + 1 - ROWS_SHOWN else 0;
        const end = @min(listed.len, first + ROWS_SHOWN);
        for (listed[first..end], first..) |row, index| {
            const selected = index == palette.cursor;
            _ = try ymui.row_begin(ctx, @src(), .{
                .key = .{ .number = @intCast(index) },
                .tag = if (selected) "palette_selected" else "",
                .width = .grow,
                .height = .{ .fixed = line },
                .gap = .sm,
                .clip_x = true,
                .fill = if (selected) .selection else .none,
            });
            const mark = if (row.marked) "●" else " ";
            _ = try ymui.label(ctx, @src(), mark, .{ .color = .accent, .wrap = .none });
            _ = try ymui.label(ctx, @src(), row.label, .{
                .color = if (selected) .strong else .text,
                .wrap = .none,
            });
            _ = try ymui.label(ctx, @src(), row.detail, .{ .color = .muted, .wrap = .none });
            ymui.row_end(ctx);
        }
        _ = try ymui.label(ctx, @src(), hint(palette.level), .{ .color = .faint, .wrap = .none });
        ymui.column_end(ctx);
    }
};

fn path(palette: *const Palette) []const u8 {
    return switch (palette.level) {
        .root => "/",
        .models => "/ model ›",
        // The chip of the themes.
        .themes => "Theme",
        .settings => "/ settings ›",
        .values => switch (palette.setting) {
            inline 0...SETTINGS.len - 1 => |index| "/ settings › " ++
                SETTINGS[index].key ++ " ›",
            else => "/ settings ›",
        },
    };
}

fn hint(level: Level) []const u8 {
    return switch (level) {
        .root => "type to filter · ↑↓ · Enter open · Esc close",
        .models, .values => "type to filter · ↑↓ · Enter choose · Esc back",
        .themes => "type to filter · ↑↓ preview · Enter choose · Esc restore",
        .settings => "type to filter · ↑↓ · Enter open · Esc back",
    };
}

/// The models level with no row: a model of a provider with a key is typed, not listed.
pub const NO_MODEL_TEXT = "No model listed: type provider/id, such as anthropic/MODEL";

/// `provider/id`: a provider, a slash and an id, with no space or control byte.
fn model_shaped(bytes: []const u8) bool {
    const slash = std.mem.findScalar(u8, bytes, '/') orelse return false;
    if (slash == 0 or slash + 1 == bytes.len) return false;
    for (bytes) |byte| {
        if (byte <= ' ' or byte == 0x7f) return false;
    }
    return true;
}

/// `haystack` holds `needle`, with ASCII letters of either case equal.
fn contains_folded(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    for (0..haystack.len - needle.len + 1) |start| {
        if (std.ascii.eqlIgnoreCase(haystack[start..][0..needle.len], needle)) return true;
    }
    return false;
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

test "palette: the filter keeps rows by label; Escape goes back one level, then closes" {
    const gpa = testing.allocator;
    var palette: Palette = .{};
    defer palette.deinit(gpa);
    var status: Status = .{};
    status.set_setting("search", .{ .string = "rg" });
    const commands: wire.CommandsListResult = .{
        .commands = &.{.{ .name = "ymir-mode", .description = "Set the mode" }},
        .skills = &.{.{ .name = "zig-lang", .description = "Zig" }},
    };
    const models: wire.ModelListResult = .{
        .models = &.{.{ .provider = "fake", .id = "one", .name = "Fake One" }},
    };
    try palette.fill(gpa, commands, models);
    palette.open();
    var buffer: [ROWS_MAX]Row = undefined;
    try testing.expectEqual(6, palette.rows(&status, &buffer).len);
    palette.go(.settings);
    @memcpy(palette.filter_bytes[0..3], "SEA");
    palette.filter_len = 3;
    const listed = palette.rows(&status, &buffer);
    try testing.expectEqual(1, listed.len);
    try testing.expectEqualStrings("search", listed[0].label);
    try testing.expectEqualStrings("rg", listed[0].detail);
    palette.setting = status_file.setting_index("search").?;
    palette.go(.values);
    const values = palette.rows(&status, &buffer);
    try testing.expectEqual(3, values.len);
    try testing.expect(values[1].marked);
    palette.back();
    try testing.expectEqual(Level.settings, palette.level);
    try testing.expectEqual(palette.setting, palette.cursor);
    palette.back();
    try testing.expectEqual(Level.root, palette.level);
    palette.back();
    try testing.expect(!palette.shown);
    try testing.expectEqual(1, drop_last_codepoint("aé"));
}

test "palette: a typed provider/id that the list does not hold is a row; a listed one or a word is not" {
    const gpa = testing.allocator;
    var palette: Palette = .{};
    defer palette.deinit(gpa);
    var status: Status = .{};
    const models: wire.ModelListResult = .{
        .models = &.{.{ .provider = "fake", .id = "one", .name = "Fake One" }},
    };
    try palette.fill(gpa, .{}, models);
    palette.open();
    palette.go(.models);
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
        @memcpy(palette.filter_bytes[0..case.filter.len], case.filter);
        palette.filter_len = @intCast(case.filter.len);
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
