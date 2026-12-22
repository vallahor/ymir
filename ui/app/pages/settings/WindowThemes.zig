//! The window's independently selected interface and code palettes.
const std = @import("std");
const titan = @import("titan");
const presets = @import("theme_presets.zig");
const state = @import("../../state/state.zig");
const WindowThemes = @This();
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Theme = titan.command.Theme;
const ThemeId = titan.themes.ThemeId;
const Rgba = titan.command.Rgba;

pub const FILES_MAX = 64;
pub const CUSTOM_FILE = "custom.json";
pub const CUSTOM_NAME = "Custom";
const DIR_ENTRIES_MAX = 256;
const FILE_BYTES_MAX = 64 * 1024;
const SAVE_BYTES_MAX = 4096;
const JSON_DEPTH_MAX = 4;
const NAME_BYTES_MAX = 128;
const FILENAME_BYTES_MAX = 255;
const FILE_PREFIX = "file:";
pub const ID_BYTES_MAX = FILE_PREFIX.len + FILENAME_BYTES_MAX;
pub const LABEL_BYTES_MAX = NAME_BYTES_MAX + FILENAME_BYTES_MAX + " []".len;
const Filename = struct {
    bytes: [FILENAME_BYTES_MAX]u8 = @splat(0),
    len: u8,

    fn parse(bytes: []const u8) ?Filename {
        if (bytes.len > FILENAME_BYTES_MAX or !state.theme_id_ok(bytes)) return null;
        if (!std.mem.endsWith(u8, bytes, ".json")) return null;
        if (std.mem.findAny(u8, bytes, "/\\") != null) return null;
        var filename: Filename = .{ .len = @intCast(bytes.len) };
        @memcpy(filename.bytes[0..bytes.len], bytes);
        return filename;
    }

    pub fn text(filename: *const Filename) []const u8 {
        return filename.bytes[0..filename.len];
    }
};

pub const Selection = union(enum) {
    inherit,
    classic,
    preset: ThemeId,
    file: Filename,

    pub fn parse(bytes: []const u8) ?Selection {
        if (bytes.len == 0) return .inherit;
        if (std.mem.eql(u8, bytes, presets.CLASSIC_ID)) return .classic;
        if (std.mem.startsWith(u8, bytes, FILE_PREFIX)) {
            return .{ .file = Filename.parse(bytes[FILE_PREFIX.len..]) orelse return null };
        }
        const id = titan.themes.parse(bytes) orelse return null;
        return if (titan.themes.listed(id, .window)) .{ .preset = id } else null;
    }

    pub fn text(selection: *const Selection, buffer: *[ID_BYTES_MAX]u8) []const u8 {
        return switch (selection.*) {
            .inherit => "",
            .classic => presets.CLASSIC_ID,
            .preset => |id| @tagName(id),
            .file => |*file| std.mem.print(buffer, FILE_PREFIX ++ "{s}", .{file.text()}) catch
                unreachable,
        };
    }
};

pub const Part = enum { interface, code };
const Entry = struct {
    file: Filename,
    label: [LABEL_BYTES_MAX]u8 = undefined,
    label_len: u16,
    parts: std.EnumSet(Part) = .empty,
    palette: Theme,

    pub fn text(entry: *const Entry) []const u8 {
        return entry.label[0..entry.label_len];
    }
};

const LoadError = error{
    CannotReadTheme,
    ThemeTooLarge,
    InvalidJson,
    TooDeep,
    InvalidTheme,
    UnknownField,
    InvalidColor,
    UnsupportedVersion,
} || Allocator.Error;
const Diagnostic = struct {
    file: Filename,
    field: [NAME_BYTES_MAX]u8 = undefined,
    len: u8 = 0,
    reason: LoadError = error.InvalidTheme,

    fn name(diag: *Diagnostic, field: []const u8) void {
        if (field.len > NAME_BYTES_MAX or !state.theme_id_ok(field)) return;
        @memcpy(diag.field[0..field.len], field);
        diag.len = @intCast(field.len);
    }

    fn describe(diag: *const Diagnostic) []const u8 {
        return switch (diag.reason) {
            error.CannotReadTheme => "cannot read a regular theme file",
            error.ThemeTooLarge => "theme file exceeds 64 KiB",
            error.InvalidJson => "invalid JSON",
            error.TooDeep => "theme JSON has too many levels",
            error.InvalidTheme => "invalid theme fields",
            error.UnknownField => "unknown theme field or color role",
            error.InvalidColor => "invalid color",
            error.UnsupportedVersion => "only theme versions 1 and 2 are supported",
            error.OutOfMemory => unreachable,
        };
    }

    pub fn text(diag: *const Diagnostic, buffer: []u8) []const u8 {
        return std.mem.print(buffer, "{s}: {s} {s}", .{
            diag.file.text(), diag.describe(), diag.field[0..diag.len],
        }) catch unreachable;
    }
};

pub const Editor = struct {
    open: bool = false,
    open_role: ?presets.UiRole = null,
    overrides: std.EnumArray(presets.UiRole, ?Rgba) = .initFill(null),
    dirty: bool = false,
    save_pending: bool = false,
    status: Status = .none,

    pub const Status = enum(u8) { none, saved, save_failed };
};

io: ?Io = null,
folder: []const u8 = "",
entries: std.ArrayList(Entry) = .empty,
diagnostics: std.ArrayList(Diagnostic) = .empty,
folder_problem: enum { none, unreadable, directory_limit, file_limit } = .none,
selected: std.EnumArray(Part, Selection) = .initFill(.inherit),
changed: bool = false,
reload_pending: bool = false,
editor: Editor = .{},

pub fn start(
    themes: *WindowThemes,
    gpa: Allocator,
    io: Io,
    home: ?[]const u8,
) Allocator.Error!void {
    std.debug.assert(themes.io == null);
    const root = home orelse return;
    if (!std.fs.path.isAbsolute(root) or root.len >= std.fs.max_path_bytes) return;
    themes.folder = try std.fs.path.join(gpa, &.{ root, ".ymir", "themes" });
    themes.io = io;
    try themes.reload(gpa);
}

pub fn deinit(themes: *WindowThemes, gpa: Allocator) void {
    themes.entries.deinit(gpa);
    themes.diagnostics.deinit(gpa);
    gpa.free(themes.folder);
    themes.* = undefined;
}

pub fn problem(themes: *const WindowThemes) []const u8 {
    return switch (themes.folder_problem) {
        .none => "",
        .unreadable => "Cannot read the themes folder.",
        .directory_limit => "The themes folder has more than 256 entries.",
        .file_limit => "Only the first 64 theme files in name order are loaded.",
    };
}

pub fn select(themes: *WindowThemes, part: Part, choice: Selection) void {
    if (part == .interface) themes.reset_editor();
    themes.selected.set(part, choice);
    themes.changed = true;
}

pub fn set_override(themes: *WindowThemes, role: presets.UiRole, color: Rgba) void {
    var solid = color;
    solid.a = 255;
    themes.editor.overrides.set(role, solid);
    themes.editor.dirty = true;
    themes.editor.status = .none;
    themes.changed = true;
}

pub fn clear_override(themes: *WindowThemes, role: presets.UiRole) void {
    themes.editor.overrides.set(role, null);
    var any = false;
    for (std.enums.values(presets.UiRole)) |item| {
        if (themes.editor.overrides.get(item) != null) {
            any = true;
            break;
        }
    }
    themes.editor.dirty = any;
    themes.editor.status = .none;
    themes.changed = true;
}

pub fn reset_editor(themes: *WindowThemes) void {
    themes.editor.open_role = null;
    themes.editor.overrides = .initFill(null);
    themes.editor.dirty = false;
    themes.editor.save_pending = false;
    themes.editor.status = .none;
    themes.changed = true;
}

pub fn base_interface(themes: *const WindowThemes, base: ThemeId) Theme {
    return themes.resolve(.interface, base);
}

/// Keep the window's base theme when a file is missing or does not provide this part.
pub fn apply(themes: *const WindowThemes, base: ThemeId, contrast: i32) Theme {
    if (themes.selected.get(.interface) == .inherit and
        themes.selected.get(.code) == .inherit and
        !themes.editor.dirty)
    {
        return titan.themes.theme_at_contrast(base, contrast);
    }
    var result = themes.resolve(.interface, base);
    if (themes.editor.dirty) apply_overrides(&result, &themes.editor.overrides);
    result.code = themes.resolve(.code, base).code;
    adjust(&result, contrast);
    if (themes.selected.get(.code) != .inherit) {
        for (&result.code.values) |*color| {
            if (color.a == 0) color.* = result.rgba(.text);
        }
    }
    return result;
}

fn apply_overrides(
    theme: *Theme,
    overrides: *const std.EnumArray(presets.UiRole, ?Rgba),
) void {
    const follows = titan.themes.follows_accent(&theme.colors);
    for (std.enums.values(presets.UiRole)) |role| {
        if (overrides.get(role)) |color| role.apply(theme, color);
    }
    if (follows or overrides.get(.accent) != null) titan.themes.follow_accent(&theme.colors);
    if (theme.source == .rgb) {
        const muted = theme.rgba(.muted);
        const danger = theme.rgba(.danger);
        theme.colors.set(.danger_text, titan.themes.danger_text(muted, danger));
    }
}

/// Write the live overrides to `<HOME>/.ymir/themes/custom.json` using the existing v1 schema.
pub fn save_custom(themes: *WindowThemes, gpa: Allocator, base: ThemeId) Allocator.Error!void {
    themes.editor.save_pending = false;
    const io = themes.io orelse {
        themes.editor.status = .save_failed;
        return;
    };
    if (themes.folder.len == 0) {
        themes.editor.status = .save_failed;
        return;
    }
    var buffer: [SAVE_BYTES_MAX]u8 = undefined;
    const data = format_custom(themes, base, &buffer) orelse {
        themes.editor.status = .save_failed;
        return;
    };
    var dir = Io.Dir.cwd().createDirPathOpen(io, themes.folder, .{}) catch {
        themes.editor.status = .save_failed;
        return;
    };
    defer dir.close(io);
    var pending = dir.createFileAtomic(io, CUSTOM_FILE, .{ .replace = true }) catch {
        themes.editor.status = .save_failed;
        return;
    };
    defer pending.deinit(io);
    pending.file.writeStreamingAll(io, data) catch {
        themes.editor.status = .save_failed;
        return;
    };
    pending.file.sync(io) catch |err| std.log.debug("themes: no fsync: {t}", .{err});
    pending.replace(io) catch {
        themes.editor.status = .save_failed;
        return;
    };
    try themes.reload(gpa);
    const custom_file = Filename.parse(CUSTOM_FILE) orelse unreachable;
    themes.selected.set(.interface, .{ .file = custom_file });
    themes.editor.overrides = .initFill(null);
    themes.editor.dirty = false;
    themes.editor.status = .saved;
    themes.changed = true;
}

fn format_custom(
    themes: *const WindowThemes,
    base: ThemeId,
    buffer: *[SAVE_BYTES_MAX]u8,
) ?[]const u8 {
    const selected = themes.selected.get(.interface);
    const extends_id: []const u8 = switch (selected) {
        .classic => presets.CLASSIC_ID,
        .preset => |id| @tagName(id),
        .inherit, .file => @tagName(base),
    };
    const extends_palette: Theme = switch (selected) {
        .classic => presets.classic(),
        .preset => |id| titan.themes.theme(id),
        .inherit, .file => titan.themes.theme(base),
    };
    var effective = themes.resolve(.interface, base);
    apply_overrides(&effective, &themes.editor.overrides);
    var writer: std.Io.Writer = .fixed(buffer);
    writer.print(
        "{{\"version\":1,\"name\":\"" ++ CUSTOM_NAME ++ "\",\"extends\":\"{s}\",\"ui\":{{",
        .{extends_id},
    ) catch return null;
    var first = true;
    for (std.enums.values(presets.UiRole)) |role| {
        const overridden = themes.editor.overrides.get(role) != null;
        const color = role.read(&effective);
        const keep_from_file = selected == .file and color.a == 255 and
            !std.meta.eql(color, role.read(&extends_palette));
        if (!overridden and !keep_from_file) continue;
        if (color.a != 255) continue;
        if (!first) writer.writeByte(',') catch return null;
        first = false;
        writer.print("\"{s}\":\"#{x:0>2}{x:0>2}{x:0>2}\"", .{
            @tagName(role), color.r, color.g, color.b,
        }) catch return null;
    }
    writer.writeAll("}}\n") catch return null;
    return writer.buffered();
}

fn resolve(themes: *const WindowThemes, part: Part, base: ThemeId) Theme {
    switch (themes.selected.get(part)) {
        .inherit => {},
        .classic => return presets.classic(),
        .preset => |id| return titan.themes.theme(id),
        .file => |file| if (themes.find(&file)) |entry| {
            if (entry.parts.contains(part)) return entry.palette;
        },
    }
    return titan.themes.theme(base);
}

fn find(themes: *const WindowThemes, target: *const Filename) ?*const Entry {
    for (themes.entries.items) |*entry| {
        if (std.mem.eql(u8, entry.file.text(), target.text())) return entry;
    }
    return null;
}

// Keep the same foreground adjustment for built-in and file colors.
fn adjust(theme: *Theme, percent: i32) void {
    if (theme.source == .terminal or percent == 100) return;
    const pct = std.math.clamp(percent, 50, 200);
    const surface = theme.rgba(.surface);
    const follows = titan.themes.follows_accent(&theme.colors);
    for ([_]titan.command.ColorToken{
        .text,         .strong, .muted, .faint_text, .faint,    .border,
        .border_focus, .focus,  .tool,  .off,        .splitter, .pane_border,
    }) |role| {
        const color = theme.colors.getPtr(role);
        if (color.a == 0) continue;
        inline for (.{ "r", "g", "b" }) |channel| {
            const origin: i32 = @field(surface, channel);
            const delta = @as(i32, @field(color, channel)) - origin;
            @field(color, channel) = @intCast(@min(255, @max(
                0,
                origin + @divFloor(delta * pct + 50, 100),
            )));
        }
    }
    if (follows) titan.themes.follow_accent(&theme.colors);
}

/// Swap in a complete directory scan; a failed file keeps its last good value.
pub fn reload(themes: *WindowThemes, gpa: Allocator) Allocator.Error!void {
    themes.reload_pending = false;
    const io = themes.io orelse return;
    const dir = Io.Dir.openDirAbsolute(io, themes.folder, .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.FileNotFound => {
            themes.entries.clearRetainingCapacity();
            themes.diagnostics.clearRetainingCapacity();
            themes.folder_problem = .none;
            themes.changed = true;
            return;
        },
        else => {
            themes.folder_problem = .unreadable;
            return;
        },
    };
    defer dir.close(io);
    var iterator = dir.iterate();
    var files: [DIR_ENTRIES_MAX]Filename = undefined;
    var count: u32 = 0;
    for (0..DIR_ENTRIES_MAX + 1) |seen| {
        const item = (iterator.next(io) catch {
            themes.folder_problem = .unreadable;
            return;
        }) orelse break;
        if (seen == DIR_ENTRIES_MAX) {
            themes.folder_problem = .directory_limit;
            return;
        }
        if (item.kind == .directory) continue;
        files[count] = Filename.parse(item.name) orelse continue;
        count += 1;
    }
    std.mem.sort(Filename, files[0..count], {}, less_than);
    try themes.replace(gpa, io, dir, files[0..@min(count, FILES_MAX)]);
    themes.folder_problem = if (count > FILES_MAX) .file_limit else .none;
    themes.changed = true;
}

fn less_than(_: void, left: Filename, right: Filename) bool {
    return std.mem.order(u8, left.text(), right.text()) == .lt;
}

fn replace(
    themes: *WindowThemes,
    gpa: Allocator,
    io: Io,
    dir: Io.Dir,
    files: []const Filename,
) Allocator.Error!void {
    std.debug.assert(files.len <= FILES_MAX);
    var entries: std.ArrayList(Entry) = try .initCapacity(gpa, files.len);
    errdefer entries.deinit(gpa);
    var diagnostics: std.ArrayList(Diagnostic) = try .initCapacity(gpa, files.len);
    errdefer diagnostics.deinit(gpa);
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const buffer = try gpa.alloc(u8, FILE_BYTES_MAX + 1);
    defer gpa.free(buffer);
    for (files) |*filename| {
        defer _ = scratch.reset(.retain_capacity);
        var diag: Diagnostic = .{ .file = filename.* };
        const entry = read(io, dir, filename, buffer, scratch.allocator(), &diag) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            diag.reason = err;
            diagnostics.appendAssumeCapacity(diag);
            if (themes.find(filename)) |last| entries.appendAssumeCapacity(last.*);
            continue;
        };
        entries.appendAssumeCapacity(entry);
    }
    themes.entries.deinit(gpa);
    themes.diagnostics.deinit(gpa);
    themes.entries = entries;
    themes.diagnostics = diagnostics;
}

fn read(
    io: Io,
    dir: Io.Dir,
    filename: *const Filename,
    buffer: []u8,
    scratch: Allocator,
    diag: *Diagnostic,
) LoadError!Entry {
    const path = filename.text();
    const stat = dir.statFile(io, path, .{ .follow_symlinks = false }) catch
        return error.CannotReadTheme;
    if (stat.kind != .file) return error.CannotReadTheme;
    if (stat.size > FILE_BYTES_MAX) return error.ThemeTooLarge;
    const file = dir.openFile(io, path, .{ .follow_symlinks = false }) catch
        return error.CannotReadTheme;
    defer file.close(io);
    const opened = file.stat(io) catch return error.CannotReadTheme;
    if (opened.kind != .file) return error.CannotReadTheme;
    const len = file.readPositionalAll(io, buffer, 0) catch return error.CannotReadTheme;
    if (len > FILE_BYTES_MAX) return error.ThemeTooLarge;
    return parse(scratch, filename, buffer[0..len], diag);
}

const Field = enum { version, name, extends, ui, code, styles };
const FIELDS = std.StaticStringMap(Field).initEnum();
const UI_ROLES = std.StaticStringMap(presets.UiRole).initEnum();

fn parse(
    scratch: Allocator,
    file: *const Filename,
    json: []const u8,
    diag: *Diagnostic,
) LoadError!Entry {
    const depth = try check_depth(scratch, json);
    const value = std.json.parseFromSliceLeaky(std.json.Value, scratch, json, .{}) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidJson;
    if (value != .object) return error.InvalidTheme;
    var fields = value.object.iterator();
    while (fields.next()) |field| {
        if (FIELDS.get(field.key_ptr.*) != null) continue;
        diag.name(field.key_ptr.*);
        return error.UnknownField;
    }
    const version = value.object.get("version") orelse return error.InvalidTheme;
    if (version != .integer) return error.UnsupportedVersion;
    if (version.integer != 1 and version.integer != 2) return error.UnsupportedVersion;
    if (version.integer == 1 and depth > 2) return error.TooDeep;
    const name = value.object.get("name") orelse return error.InvalidTheme;
    if (name != .string or !valid_name(name.string)) return error.InvalidTheme;
    var entry: Entry = .{ .file = file.*, .label_len = 0, .palette = presets.classic() };
    if (value.object.get("extends")) |base| {
        if (base != .string) return error.InvalidTheme;
        switch (Selection.parse(base.string) orelse return error.InvalidTheme) {
            .classic => {},
            .preset => |id| entry.palette = titan.themes.theme(id),
            else => return error.InvalidTheme,
        }
    }
    // A file that names an accent has not the accent text, ink and pressed fill of its base.
    const follows = titan.themes.follows_accent(&entry.palette.colors);
    var own_accent = false;
    inline for (.{ Part.interface, Part.code }, .{ "ui", "code" }) |part, key| {
        if (value.object.get(key)) |section| {
            if (section != .object) return error.InvalidTheme;
            var roles = section.object.iterator();
            while (roles.next()) |role| {
                const word = role.key_ptr.*;
                const roles_map = if (part == .interface) UI_ROLES else presets.CODE_ROLE;
                const mapped = roles_map.get(word) orelse {
                    diag.name(word);
                    return error.UnknownField;
                };
                const color = parse_color(role.value_ptr.*, part) orelse {
                    diag.name(word);
                    return error.InvalidColor;
                };
                if (part == .interface) {
                    mapped.apply(&entry.palette, color);
                    if (mapped == .accent) own_accent = true;
                } else {
                    entry.palette.code.set(mapped, color);
                }
            }
            entry.parts.insert(part);
        }
    }
    if (follows or own_accent) titan.themes.follow_accent(&entry.palette.colors);
    // The file's own muted and danger colors make its danger_text, as a preset's do.
    if (entry.palette.source == .rgb) {
        const muted = entry.palette.rgba(.muted);
        const danger = entry.palette.rgba(.danger);
        entry.palette.colors.set(.danger_text, titan.themes.danger_text(muted, danger));
    }
    if (value.object.get("styles")) |styles| {
        if (version.integer != 2) return error.UnsupportedVersion;
        try patch_styles(&entry.palette, styles, diag);
        entry.parts.insert(.interface);
    }
    if (entry.parts.count() == 0) return error.InvalidTheme;
    const label = std.mem.print(&entry.label, "{s} [{s}]", .{ name.string, file.text() }) catch
        unreachable;
    entry.label_len = @intCast(label.len);
    return entry;
}

const ButtonStyle = enum { panel_btn };
const LookField = enum { bg, fg, border };
const ButtonStyles = std.StaticStringMap(ButtonStyle).initEnum();
const LookStates = std.StaticStringMap(titan.style.State).initEnum();
const LookFields = std.StaticStringMap(LookField).initEnum();
const Tokens = std.StaticStringMap(titan.command.ColorToken).initComptime(.{
    .{ "canvas", .background },
    .{ "accent", .accent },
    .{ "tool", .tool },
    .{ "hover", .hover },
    .{ "text", .text },
    .{ "border", .border },
    .{ "border_focus", .border_focus },
});

fn patch_styles(palette: *Theme, value: std.json.Value, diag: *Diagnostic) LoadError!void {
    if (value != .object) return error.InvalidTheme;
    var styles = value.object.iterator();
    while (styles.next()) |item| {
        const name = item.key_ptr.*;
        const style = ButtonStyles.get(name) orelse {
            diag.name(name);
            return error.UnknownField;
        };
        const native: titan.style.StyleId = switch (style) {
            .panel_btn => .filled,
        };
        const states = item.value_ptr.*;
        if (states != .object) return error.InvalidTheme;
        var it = states.object.iterator();
        while (it.next()) |style_state| {
            const word = style_state.key_ptr.*;
            const key = LookStates.get(word) orelse {
                diag.name(word);
                return error.UnknownField;
            };
            const look = palette.styles.getPtr(native).looks.getPtr(key);
            try patch_look(look, style_state.value_ptr.*, diag);
        }
    }
}

fn patch_look(look: *titan.style.Look, value: std.json.Value, diag: *Diagnostic) LoadError!void {
    if (value != .object) return error.InvalidTheme;
    var fields = value.object.iterator();
    while (fields.next()) |field| {
        const name = field.key_ptr.*;
        const key = LookFields.get(name) orelse {
            diag.name(name);
            return error.UnknownField;
        };
        const token = field.value_ptr.*;
        if (token != .string) return error.InvalidColor;
        const color = Tokens.get(token.string) orelse {
            diag.name(token.string);
            return error.InvalidColor;
        };
        switch (key) {
            .bg => look.fill = color,
            .fg => look.text = color,
            .border => look.border = color,
        }
    }
}

fn valid_name(name: []const u8) bool {
    return name.len <= NAME_BYTES_MAX and state.theme_id_ok(name) and
        std.mem.trim(u8, name, " ").len > 0;
}

fn check_depth(scratch: Allocator, json: []const u8) LoadError!u8 {
    std.debug.assert(json.len <= FILE_BYTES_MAX);
    var scanner = std.json.Scanner.initCompleteInput(scratch, json);
    defer scanner.deinit();
    var depth: u8 = 0;
    var deepest: u8 = 0;
    for (0..json.len + 1) |_| {
        switch (scanner.next() catch |err| {
            return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidJson;
        }) {
            .object_begin, .array_begin => {
                if (depth == JSON_DEPTH_MAX) return error.TooDeep;
                depth += 1;
                deepest = @max(deepest, depth);
            },
            .object_end, .array_end => depth -= 1,
            .end_of_document => return deepest,
            else => {},
        }
    }
    return error.InvalidJson;
}

fn parse_color(value: std.json.Value, part: Part) ?Rgba {
    if (value != .string) return null;
    const hex = value.string;
    if (hex.len != 7 and hex.len != 9) return null;
    if (hex[0] != '#') return null;
    var bytes: [4]u8 = .{ 0, 0, 0, 255 };
    const parsed = std.fmt.hexToBytes(&bytes, hex[1..]) catch return null;
    std.debug.assert(parsed.len == 3 or parsed.len == 4);
    if (part == .interface and bytes[3] != 255) return null;
    return .{ .r = bytes[0], .g = bytes[1], .b = bytes[2], .a = bytes[3] };
}

test "window themes: reload retains a valid file until fixed or removed" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var dir = try tmp.dir.createDirPathOpen(io, ".ymir/themes", .{});
    defer dir.close(io);
    const file = "colors.json";
    try dir.writeFile(io, .{ .sub_path = file, .data =
        \\{"version":1,"name":"Colors","ui":{"canvas":"#21192b"},"code":{"string":"#ff99cc"}}
    });
    var themes: WindowThemes = .{};
    defer themes.deinit(gpa);
    try themes.start(gpa, io, root);
    try testing.expectEqual(1, themes.entries.items.len);
    try testing.expectEqual(0, themes.diagnostics.items.len);
    const selected = Selection.parse("file:" ++ file).?;
    const builtin = titan.themes.theme(.targino);
    const canvas: Rgba = .{ .r = 0x21, .g = 0x19, .b = 0x2b, .a = 255 };
    const string: Rgba = .{ .r = 255, .g = 153, .b = 204, .a = 255 };
    themes.select(.interface, selected);
    try testing.expectEqual(canvas, themes.apply(.targino, 100).rgba(.background));
    try testing.expectEqual(
        builtin.code.get(.string),
        themes.apply(.targino, 100).code.get(.string),
    );
    themes.select(.code, selected);
    try testing.expectEqual(string, themes.apply(.targino, 100).code.get(.string));
    try dir.writeFile(io, .{ .sub_path = file, .data =
        \\{"version":1,"name":"Colors","ui":{"unknown":"#21192b"}}
    });
    try themes.reload(gpa);
    try testing.expectEqual(1, themes.diagnostics.items.len);
    try testing.expectEqual(error.UnknownField, themes.diagnostics.items[0].reason);
    try testing.expectEqual(canvas, themes.apply(.targino, 100).rgba(.background));
    try testing.expectEqual(string, themes.apply(.targino, 100).code.get(.string));
    try dir.writeFile(io, .{ .sub_path = file, .data =
        \\{"version":1,"name":"Colors","code":{"string":"#aabbcc"}}
    });
    try themes.reload(gpa);
    try testing.expectEqual(0, themes.diagnostics.items.len);
    try testing.expectEqual(
        builtin.rgba(.background),
        themes.apply(.targino, 100).rgba(.background),
    );
    const new_string: Rgba = .{ .r = 0xaa, .g = 0xbb, .b = 0xcc, .a = 255 };
    try testing.expectEqual(new_string, themes.apply(.targino, 100).code.get(.string));
    try dir.deleteFile(io, file);
    try themes.reload(gpa);
    try testing.expectEqual(0, themes.entries.items.len);
    try testing.expectEqual(
        builtin.code.get(.string),
        themes.apply(.targino, 100).code.get(.string),
    );
}

test "window themes: reject nested, ambiguous and non-opaque interface data" {
    const testing = std.testing;
    var mem: std.heap.ArenaAllocator = .init(testing.allocator);
    defer mem.deinit();
    const scratch = mem.allocator();
    const file = Filename.parse("test.json").?;
    var diag: Diagnostic = .{ .file = file };
    try testing.expectError(error.TooDeep, parse(scratch, &file,
        \\{"version":1,"name":"Theme","ui":{"text":{"r":42}}}
    , &diag));
    try testing.expectError(error.InvalidJson, parse(scratch, &file,
        \\{"version":1,"version":1,"name":"Theme","ui":{}}
    , &diag));
    try testing.expectError(error.InvalidColor, parse(scratch, &file,
        \\{"version":1,"name":"Theme","ui":{"text":"#abcdef88"}}
    , &diag));
    try testing.expectEqual(null, Selection.parse("file:../test.json"));
}

test "Settings text controls: a file theme changes the framed button hover look" {
    const testing = std.testing;
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const filename = Filename.parse("buttons.json").?;
    var diag: Diagnostic = .{ .file = filename };
    const entry = try parse(scratch.allocator(), &filename,
        \\{"version":2,"name":"Buttons","styles":{"panel_btn":{"hover":{
        \\"bg":"accent","fg":"canvas"}}}}
    , &diag);
    const style = entry.palette.styles.get(.filled);
    try testing.expectEqual(.accent, style.look(.hover).fill);
    try testing.expectEqual(.background, style.look(.hover).text);
    try testing.expectEqual(.input, style.look(.normal).fill);
    try testing.expectError(error.InvalidColor, parse(scratch.allocator(), &filename,
        \\{"version":2,"name":"Buttons","styles":{"panel_btn":{"hover":{"bg":"invalid"}}}}
    , &diag));
}

test "window themes: editor overrides apply live, save v1 json, preserve edits, reset" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    // Without io, save fails safely without losing overrides.
    var offline: WindowThemes = .{};
    defer offline.deinit(gpa);
    const translucent: Rgba = .{ .r = 0x11, .g = 0x22, .b = 0x33, .a = 128 };
    offline.set_override(.canvas, translucent);
    try testing.expectEqual(@as(u8, 255), offline.editor.overrides.get(.canvas).?.a);
    try offline.save_custom(gpa, .targino);
    try testing.expectEqual(WindowThemes.Editor.Status.save_failed, offline.editor.status);
    try testing.expect(offline.editor.dirty);

    var themes: WindowThemes = .{};
    defer themes.deinit(gpa);
    try themes.start(gpa, io, root);
    const base_canvas = titan.themes.theme(.targino).rgba(.background);
    const base_surface = titan.themes.theme(.targino).rgba(.surface);
    const edited_canvas: Rgba = .{ .r = 0x21, .g = 0x19, .b = 0x2b, .a = 255 };
    const edited_surface: Rgba = .{ .r = 0x33, .g = 0x44, .b = 0x55, .a = 255 };

    themes.set_override(.canvas, edited_canvas);
    themes.set_override(.surface, edited_surface);
    try testing.expectEqual(edited_canvas, themes.apply(.targino, 100).rgba(.background));
    try testing.expectEqual(edited_surface, themes.apply(.targino, 100).rgba(.surface));

    // Per-role clear restores one role while keeping the other.
    themes.clear_override(.surface);
    try testing.expect(themes.editor.dirty);
    try testing.expectEqual(edited_canvas, themes.apply(.targino, 100).rgba(.background));
    try testing.expectEqual(base_surface, themes.apply(.targino, 100).rgba(.surface));

    // Reset restores the base theme.
    themes.reset_editor();
    try testing.expect(!themes.editor.dirty);
    try testing.expectEqual(base_canvas, themes.apply(.targino, 100).rgba(.background));

    // Save writes v1 JSON, reloads cleanly, and selects custom.json.
    themes.set_override(.canvas, edited_canvas);
    try themes.save_custom(gpa, .targino);
    try testing.expectEqual(WindowThemes.Editor.Status.saved, themes.editor.status);
    try testing.expect(!themes.editor.dirty);
    try testing.expectEqual(@as(usize, 0), themes.diagnostics.items.len);
    try testing.expect(themes.selected.get(.interface) == .file);
    try testing.expectEqual(edited_canvas, themes.apply(.targino, 100).rgba(.background));

    // Second edit on top of file:custom.json preserves the earlier saved canvas color.
    themes.set_override(.surface, edited_surface);
    try themes.save_custom(gpa, .targino);
    try testing.expectEqual(@as(usize, 0), themes.diagnostics.items.len);
    try testing.expectEqual(edited_canvas, themes.apply(.targino, 100).rgba(.background));
    try testing.expectEqual(edited_surface, themes.apply(.targino, 100).rgba(.surface));
}
