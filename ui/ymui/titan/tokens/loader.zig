//! The runtime theme loader. A theme file (JSON or ZON) becomes a flat list of entries, each a
//! dotted path and a value; each entry is decoded once, here, into typed token values
//! (`std.meta.stringToEnum` on every name). An unknown name or a bad value is an error with a
//! diagnostic; the caller keeps its comptime defaults (it applies a whole file or nothing).
//!
//! JSON: nested objects, `{"colors": {"dark": {"accent_bg": "#ff8800"}}, "space": {"md": 14}}`.
//! ZON: `.{ .entries = .{ .{ .path = "colors.dark.accent_bg", .value = "#ff8800" } } }`.
//! Color values: `#rrggbb`, `#rrggbbaa`, `@role` (alias of a core role) or a palette name.
//! Recipe paths: `recipes.<component>.base.<part>.<field>` and
//! `recipes.<component>.<variants|sizes|states>.<name>.<part>.<field>`. Design-system data
//! goes under `extensions.<namespace>.colors.<mode>.<role>` and
//! `extensions.<namespace>.recipes.<component>...`.

const std = @import("std");
const tokens = @import("tokens.zig");
const recipe = @import("../recipe.zig");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

pub const MAX_THEME_BYTES: u32 = 512 * 1024;
pub const MAX_THEME_ENTRIES: u32 = 1024;
pub const MAX_PATH_SEGMENTS: u32 = 8;
pub const MAX_ALIAS_DEPTH = tokens.MAX_ALIAS_DEPTH;

pub const Format = enum(u8) { json, zon };

pub const Value = union(enum) {
    text: []const u8,
    number: f64,
};

/// One leaf of a theme file. The text slices live in the load arena.
pub const Entry = struct {
    segments: [MAX_PATH_SEGMENTS][]const u8,
    segment_len: u8,
    value: Value,

    pub fn path(entry: *const Entry) []const []const u8 {
        return entry.segments[0..entry.segment_len];
    }
};

pub const Reason = enum(u8) {
    none,
    too_large,
    too_many_entries,
    path_too_deep,
    syntax,
    unknown_section,
    unknown_name,
    bad_value,
    path_too_short,
    alias_cycle,
    wrong_namespace,
};

pub const Diagnostics = struct {
    reason: Reason = .none,
    entry_index: u32 = 0,
    /// The first unknown or bad segment, copied for the message.
    segment: [64]u8 = undefined,
    segment_len: u8 = 0,

    pub fn set(diag: *Diagnostics, reason: Reason, entry_index: u32, segment: []const u8) void {
        diag.reason = reason;
        diag.entry_index = entry_index;
        const n: u8 = @intCast(@min(segment.len, diag.segment.len));
        @memcpy(diag.segment[0..n], segment[0..n]);
        diag.segment_len = n;
    }

    pub fn segment_text(diag: *const Diagnostics) []const u8 {
        return diag.segment[0..diag.segment_len];
    }
};

pub const ParseError = error{
    ThemeTooLarge,
    TooManyEntries,
    PathTooDeep,
    InvalidSyntax,
    OutOfMemory,
};
pub const DecodeError = error{
    UnknownSection,
    UnknownName,
    InvalidValue,
    PathTooShort,
    WrongNamespace,
};

/// The core sections of a file; `recipes` and `extensions` go to the design-system layer.
pub const Section = enum(u8) {
    name,
    palette,
    colors,
    space,
    radius,
    border,
    type,
    components,
    recipes,
    extensions,
};

/// Parses `bytes` into entries in `arena`.
pub fn parse_entries(
    arena: Allocator,
    format: Format,
    bytes: []const u8,
    diag: *Diagnostics,
) ParseError![]Entry {
    if (bytes.len > MAX_THEME_BYTES) {
        diag.set(.too_large, 0, "");
        return error.ThemeTooLarge;
    }
    var list: std.ArrayList(Entry) = .empty;
    switch (format) {
        .json => try parse_json(arena, bytes, &list, diag),
        .zon => try parse_zon(arena, bytes, &list, diag),
    }
    return list.items;
}

const ZonFile = struct {
    entries: []const ZonEntry = &.{},
};
const ZonEntry = struct {
    path: []const u8,
    value: []const u8,
};

fn parse_zon(
    arena: Allocator,
    bytes: []const u8,
    list: *std.ArrayList(Entry),
    diag: *Diagnostics,
) ParseError!void {
    const source = try arena.dupeSentinel(u8, bytes, 0);
    var zon_diag: std.zon.parse.Diagnostics = undefined;
    const file = std.zon.parse.fromSlice(ZonFile, .{
        .gpa = arena,
        .arena = arena,
        .source = source,
        .diagnostics = &zon_diag,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => {
            diag.set(.syntax, 0, "");
            return error.InvalidSyntax;
        },
    };
    if (file.entries.len > MAX_THEME_ENTRIES) {
        diag.set(.too_many_entries, MAX_THEME_ENTRIES, "");
        return error.TooManyEntries;
    }
    try list.ensureTotalCapacity(arena, file.entries.len);
    for (file.entries, 0..) |zon_entry, i| {
        var entry: Entry = .{
            .segments = undefined,
            .segment_len = 0,
            .value = .{ .text = zon_entry.value },
        };
        var it = std.mem.splitScalar(u8, zon_entry.path, '.');
        while (it.next()) |segment| {
            if (entry.segment_len >= MAX_PATH_SEGMENTS) {
                diag.set(.path_too_deep, @intCast(i), zon_entry.path);
                return error.PathTooDeep;
            }
            entry.segments[entry.segment_len] = segment;
            entry.segment_len += 1;
        }
        list.appendAssumeCapacity(entry);
    }
}

fn parse_json(
    arena: Allocator,
    bytes: []const u8,
    list: *std.ArrayList(Entry),
    diag: *Diagnostics,
) ParseError!void {
    const root = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        bytes,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            diag.set(.syntax, 0, "");
            return error.InvalidSyntax;
        },
    };
    if (root != .object) {
        diag.set(.syntax, 0, "");
        return error.InvalidSyntax;
    }
    // An explicit stack of open objects, at most `MAX_PATH_SEGMENTS` deep (no recursion).
    const Frame = struct {
        keys: []const []const u8,
        values: []const std.json.Value,
        index: usize,
    };
    var stack: [MAX_PATH_SEGMENTS]Frame = undefined;
    var depth: u32 = 1;
    stack[0] = .{ .keys = root.object.keys(), .values = root.object.values(), .index = 0 };
    var path: [MAX_PATH_SEGMENTS][]const u8 = undefined;
    while (depth > 0) {
        const frame = &stack[depth - 1];
        if (frame.index >= frame.keys.len) {
            depth -= 1;
            continue;
        }
        const key = frame.keys[frame.index];
        const value = frame.values[frame.index];
        frame.index += 1;
        path[depth - 1] = key;
        const leaf: Value = switch (value) {
            .object => |object| {
                if (depth >= MAX_PATH_SEGMENTS) {
                    diag.set(.path_too_deep, @intCast(list.items.len), key);
                    return error.PathTooDeep;
                }
                stack[depth] = .{ .keys = object.keys(), .values = object.values(), .index = 0 };
                depth += 1;
                continue;
            },
            .string => |s| .{ .text = s },
            .integer => |n| .{ .number = @floatFromInt(n) },
            .float => |f| .{ .number = f },
            .number_string => |s| .{ .text = s },
            .null, .bool, .array => {
                diag.set(.syntax, @intCast(list.items.len), key);
                return error.InvalidSyntax;
            },
        };
        if (list.items.len >= MAX_THEME_ENTRIES) {
            diag.set(.too_many_entries, MAX_THEME_ENTRIES, key);
            return error.TooManyEntries;
        }
        var entry: Entry = .{
            .segments = undefined,
            .segment_len = @intCast(depth),
            .value = leaf,
        };
        @memcpy(entry.segments[0..depth], path[0..depth]);
        try list.append(arena, entry);
    }
}

pub fn name_of(comptime E: type, text: []const u8) DecodeError!E {
    return std.meta.stringToEnum(E, text) orelse error.UnknownName;
}

pub fn number_of(value: Value) DecodeError!f32 {
    const n: f64 = switch (value) {
        .number => |v| v,
        .text => |t| std.fmt.parseFloat(f64, t) catch return error.InvalidValue,
    };
    if (!std.math.isFinite(n) or n < 0 or n > 100_000) return error.InvalidValue;
    return @floatCast(n);
}

pub fn text_of(value: Value) DecodeError![]const u8 {
    return switch (value) {
        .text => |t| t,
        .number => error.InvalidValue,
    };
}

/// `#rrggbb` or `#rrggbbaa`.
pub fn hex_color(text: []const u8) DecodeError!tokens.Rgba {
    if (text.len != 7 and text.len != 9) return error.InvalidValue;
    if (text[0] != '#') return error.InvalidValue;
    const n = std.fmt.parseInt(u32, text[1..], 16) catch return error.InvalidValue;
    if (text.len == 7) return tokens.rgb(@intCast(n));
    return tokens.rgba(n);
}

pub fn color_value(value: Value) DecodeError!tokens.ColorValue {
    const text = try text_of(value);
    if (text.len == 0) return error.InvalidValue;
    return switch (text[0]) {
        '#' => .{ .literal = try hex_color(text) },
        '@' => .{ .alias = try name_of(tokens.ColorRole, text[1..]) },
        else => .{ .primitive = try name_of(tokens.PrimitiveColor, text) },
    };
}

/// Applies one core entry. Returns false for `recipes` and `extensions` entries, which the
/// design-system layer decodes.
pub fn apply_core(
    source: *tokens.ThemeSource,
    path: []const []const u8,
    value: Value,
) DecodeError!bool {
    if (path.len == 0) return error.PathTooShort;
    const section = std.meta.stringToEnum(Section, path[0]) orelse return error.UnknownSection;
    switch (section) {
        .name => return true,
        .recipes, .extensions => return false,
        .palette => {
            if (path.len != 2) return error.PathTooShort;
            source.primitives.palette.set(
                try name_of(tokens.PrimitiveColor, path[1]),
                try hex_color(try text_of(value)),
            );
        },
        .colors => {
            if (path.len != 3) return error.PathTooShort;
            const mode = try name_of(tokens.ThemeMode, path[1]);
            const role = try name_of(tokens.ColorRole, path[2]);
            source.colors.getPtr(mode).set(role, try color_value(value));
        },
        .space => {
            if (path.len != 2) return error.PathTooShort;
            const token = try name_of(tokens.SpaceToken, path[1]);
            source.primitives.space_px[@backingInt(token)] = try number_of(value);
        },
        .radius => {
            if (path.len != 2) return error.PathTooShort;
            const token = try name_of(tokens.RadiusToken, path[1]);
            source.primitives.radius_px[@backingInt(token)] = try number_of(value);
        },
        .border => {
            if (path.len != 2) return error.PathTooShort;
            source.border_px.set(try name_of(tokens.BorderToken, path[1]), try number_of(value));
        },
        .type => {
            if (path.len != 3) return error.PathTooShort;
            const spec = source.type_roles.getPtr(try name_of(tokens.TypeRole, path[1]));
            const Field = enum { step, weight, family };
            switch (try name_of(Field, path[2])) {
                .step => {
                    const step = try number_of(value);
                    if (step >= tokens.SCALE_STEPS) return error.InvalidValue;
                    spec.step = @intFromFloat(step);
                },
                .weight => spec.weight = try name_of(tokens.FontWeight, try text_of(value)),
                .family => spec.family = try name_of(tokens.FontFamily, try text_of(value)),
            }
        },
        .components => {
            if (path.len != 3) return error.PathTooShort;
            const comp = &source.components;
            const size = try name_of(tokens.ControlSize, path[2]);
            const Field = enum {
                control_height,
                control_pad_x,
                control_pad_y,
                control_radius,
                control_gap,
                control_type,
            };
            switch (try name_of(Field, path[1])) {
                .control_height => comp.control_height_px.set(size, try number_of(value)),
                .control_pad_x => comp.control_pad_x.set(
                    size,
                    try name_of(tokens.SpaceToken, try text_of(value)),
                ),
                .control_pad_y => comp.control_pad_y.set(
                    size,
                    try name_of(tokens.SpaceToken, try text_of(value)),
                ),
                .control_radius => comp.control_radius.set(
                    size,
                    try name_of(tokens.RadiusToken, try text_of(value)),
                ),
                .control_gap => comp.control_gap.set(
                    size,
                    try name_of(tokens.SpaceToken, try text_of(value)),
                ),
                .control_type => comp.control_type.set(
                    size,
                    try name_of(tokens.TypeRole, try text_of(value)),
                ),
            }
        },
    }
    return true;
}

/// `extensions.<ns>.colors.<mode>.<role>`: `path` starts at the mode.
pub fn apply_extra_color(
    comptime Extra: type,
    colors: *std.EnumArray(tokens.ThemeMode, std.EnumArray(Extra, ?tokens.ColorValue)),
    path: []const []const u8,
    value: Value,
) DecodeError!void {
    if (path.len != 2) return error.PathTooShort;
    const mode = try name_of(tokens.ThemeMode, path[0]);
    const role = try name_of(Extra, path[1]);
    colors.getPtr(mode).set(role, try color_value(value));
}

pub const PatchField = enum(u8) {
    fill,
    text_color,
    icon_color,
    border_color,
    border,
    radius,
    pad_x,
    pad_y,
    gap,
    height,
    type_role,
    opacity,
    shadow,
    motion,
    cursor,
};

/// A recipe entry: `path` starts after the component name.
pub fn apply_recipe(
    comptime R: type,
    target: *R,
    path: []const []const u8,
    value: Value,
) DecodeError!void {
    if (path.len < 3) return error.PathTooShort;
    const Layer = enum { base, variants, sizes, states };
    const Part = R.PartEnum;
    const layer = try name_of(Layer, path[0]);
    const patch: *R.Patch = switch (layer) {
        .base => blk: {
            if (path.len != 3) return error.PathTooShort;
            break :blk target.base.getPtr(try name_of(Part, path[1]));
        },
        .variants, .sizes, .states => blk: {
            if (path.len != 4) return error.PathTooShort;
            const part = try name_of(Part, path[2]);
            break :blk switch (layer) {
                .variants => target.variants.getPtr(try name_of(
                    R.VariantEnum,
                    path[1],
                )).getPtr(part),
                .sizes => target.sizes.getPtr(try name_of(R.SizeEnum, path[1])).getPtr(part),
                .states => target.states.getPtr(try name_of(
                    recipe.StateAxis,
                    path[1],
                )).getPtr(part),
                .base => unreachable,
            };
        },
    };
    try apply_patch_field(
        R.ExtraColorRole,
        patch,
        try name_of(PatchField, path[path.len - 1]),
        value,
    );
}

pub fn apply_patch_field(
    comptime Extra: type,
    patch: *recipe.StylePatch(Extra),
    field: PatchField,
    value: Value,
) DecodeError!void {
    switch (field) {
        .fill => patch.fill = try color_ref(Extra, value),
        .text_color => patch.text_color = try color_ref(Extra, value),
        .icon_color => patch.icon_color = try color_ref(Extra, value),
        .border_color => patch.border_color = try color_ref(Extra, value),
        .border => patch.border = try name_of(tokens.BorderToken, try text_of(value)),
        .radius => patch.radius = try name_of(recipe.RadiusRef, try text_of(value)),
        .pad_x => patch.pad_x = try space_ref(value),
        .pad_y => patch.pad_y = try space_ref(value),
        .gap => patch.gap = try space_ref(value),
        .height => patch.height = try height_ref(value),
        .type_role => patch.type_role = try name_of(recipe.TypeRef, try text_of(value)),
        .opacity => {
            const n = try number_of(value);
            if (n > 1) return error.InvalidValue;
            patch.opacity = n;
        },
        .shadow => patch.shadow = try name_of(tokens.ElevationToken, try text_of(value)),
        .motion => patch.motion = try name_of(tokens.MotionRole, try text_of(value)),
        .cursor => patch.cursor = try name_of(recipe.CursorKind, try text_of(value)),
    }
}

/// A recipe color: `#hex`, a core role name, or a design-system role name.
pub fn color_ref(comptime Extra: type, value: Value) DecodeError!recipe.ColorRef(Extra) {
    const text = try text_of(value);
    if (text.len > 0 and text[0] == '#') return .{ .literal = try hex_color(text) };
    if (std.meta.stringToEnum(tokens.ColorRole, text)) |role| return .{ .core = role };
    if (std.meta.stringToEnum(Extra, text)) |role| return .{ .extra = role };
    return error.UnknownName;
}

fn space_ref(value: Value) DecodeError!recipe.SpaceRef {
    switch (value) {
        .number => return .{ .px = try number_of(value) },
        .text => |text| {
            // ZON writes every value as text: a leading digit is a pixel count.
            if (starts_with_digit(text)) return .{ .px = try number_of(value) };
            const Named = enum { control_pad_x, control_pad_y, control_gap };
            if (std.meta.stringToEnum(Named, text)) |named| return switch (named) {
                .control_pad_x => .control_pad_x,
                .control_pad_y => .control_pad_y,
                .control_gap => .control_gap,
            };
            return .{ .token = try name_of(tokens.SpaceToken, text) };
        },
    }
}

fn height_ref(value: Value) DecodeError!recipe.HeightRef {
    switch (value) {
        .number => return .{ .px = try number_of(value) },
        .text => |text| {
            if (starts_with_digit(text)) return .{ .px = try number_of(value) };
            const Named = enum { auto, control };
            if (std.meta.stringToEnum(Named, text)) |named| return switch (named) {
                .auto => .auto,
                .control => .control,
            };
            return .{ .control_size = try name_of(tokens.ControlSize, text) };
        },
    }
}
fn starts_with_digit(text: []const u8) bool {
    return text.len > 0 and std.ascii.isDigit(text[0]);
}

/// Writes every level-2 and level-3 token of `theme`, one `name value` line each.
pub fn dump_tokens(
    writer: *std.Io.Writer,
    theme: *const tokens.CompiledTheme,
) std.Io.Writer.Error!void {
    try writer.print("env mode={t} density={t} unit={t} contrast={t}\n", .{
        theme.env.mode, theme.env.density, theme.env.unit, theme.env.contrast,
    });
    for (std.enums.values(tokens.ColorRole)) |role| {
        const c = theme.semantic.colors.get(role);
        try writer.print(
            "color.{t} #{x:0>2}{x:0>2}{x:0>2}{x:0>2}\n",
            .{ role, c.r, c.g, c.b, c.a },
        );
    }
    for (std.enums.values(tokens.SpaceToken)) |t| try writer.print(
        "space.{t} {d}\n",
        .{ t, theme.semantic.space.get(t) },
    );
    for (std.enums.values(tokens.RadiusToken)) |t| try writer.print(
        "radius.{t} {d}\n",
        .{ t, theme.semantic.radius.get(t) },
    );
    for (std.enums.values(tokens.BorderToken)) |t| try writer.print(
        "border.{t} {d}\n",
        .{ t, theme.semantic.border.get(t) },
    );
    for (std.enums.values(tokens.TypeRole)) |t| {
        const ty = theme.semantic.typography.get(t);
        try writer.print(
            "type.{t} {t} {d}/{d} {t}\n",
            .{ t, ty.family, ty.em_px, ty.line_height_px, ty.weight },
        );
    }
    for (std.enums.values(tokens.MotionRole)) |t| try writer.print(
        "motion.{t} {d}ms\n",
        .{ t, theme.semantic.motion.get(t).duration_ms },
    );
    for (std.enums.values(tokens.ControlSize)) |s| {
        try writer.print("control.{t} height={d} pad_x={d} pad_y={d} gap={d} " ++
            "radius={t} type={t}\n", .{
            s,
            theme.component.control_height.get(s),
            theme.component.control_pad_x.get(s),
            theme.component.control_pad_y.get(s),
            theme.component.control_gap.get(s),
            theme.component.control_radius.get(s),
            theme.component.control_type.get(s),
        });
    }
}

/// Applies every core entry of a file to `source`; on any error `source` is unchanged.
pub fn load_core(
    arena: Allocator,
    format: Format,
    bytes: []const u8,
    source: *tokens.ThemeSource,
    diag: *Diagnostics,
) (ParseError || DecodeError || tokens.ResolveError)!void {
    const entries = try parse_entries(arena, format, bytes, diag);
    var candidate = source.*;
    for (entries, 0..) |*entry, i| {
        const applied = apply_core(&candidate, entry.path(), entry.value) catch |err| {
            diag.set(reason_of(err), @intCast(i), entry.segments[0]);
            return err;
        };
        if (!applied) {
            diag.set(.unknown_section, @intCast(i), entry.segments[0]);
            return error.UnknownSection;
        }
    }
    try validate(&candidate, diag);
    source.* = candidate;
}

/// Compiles both modes once, so an alias cycle is an error at load time, not at frame time.
pub fn validate(source: *const tokens.ThemeSource, diag: *Diagnostics) tokens.ResolveError!void {
    for (std.enums.values(tokens.ThemeMode)) |mode| {
        _ = tokens.CompiledTheme.compile(source, .{ .mode = mode }) catch |err| {
            diag.set(.alias_cycle, 0, @tagName(mode));
            return err;
        };
    }
}

pub fn reason_of(err: DecodeError) Reason {
    return switch (err) {
        error.UnknownSection => .unknown_section,
        error.UnknownName => .unknown_name,
        error.InvalidValue => .bad_value,
        error.PathTooShort => .path_too_short,
        error.WrongNamespace => .wrong_namespace,
    };
}

test "titan: loader applies a JSON theme and dumps the tokens" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var source: tokens.ThemeSource = .{};
    var diag: Diagnostics = .{};
    const json =
        \\{"name": "warm", "colors": {"dark": {"accent_bg": "#ff8800",
        \\ "accent_border": "@accent_bg"}},
        \\ "space": {"md": 14}, "components": {"control_height": {"md": 30}}}
    ;
    try load_core(arena_state.allocator(), .json, json, &source, &diag);
    const theme = try tokens.CompiledTheme.compile(&source, .{});
    try std.testing.expect(tokens.rgba_eql(tokens.rgb(0xff8800), theme.color(.accent_border)));
    try std.testing.expectEqual(14, theme.semantic.space.get(.md));
    try std.testing.expectEqual(30, theme.component.control_height.get(.md));

    var buffer: [8192]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try dump_tokens(&writer, &theme);
    try std.testing.expect(std.mem.find(
        u8,
        writer.buffered(),
        "color.accent_bg #ff8800ff\n",
    ) != null);
}

test "titan: loader reads ZON entries" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var source: tokens.ThemeSource = .{};
    var diag: Diagnostics = .{};
    const zon =
        \\.{ .entries = .{
        \\    .{ .path = "colors.light.surface", .value = "gray_200" },
        \\    .{ .path = "radius.md", .value = "10" },
        \\} }
    ;
    try load_core(arena_state.allocator(), .zon, zon, &source, &diag);
    const theme = try tokens.CompiledTheme.compile(&source, .{ .mode = .light });
    try std.testing.expect(tokens.rgba_eql(
        tokens.palette_default.get(.gray_200),
        theme.color(.surface),
    ));
    try std.testing.expectEqual(10, theme.semantic.radius.get(.md));
}

test "titan: loader rejects unknown names, cycles and large files and keeps the defaults" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var source: tokens.ThemeSource = .{};
    var diag: Diagnostics = .{};
    try std.testing.expectError(
        error.UnknownName,
        load_core(
            arena,
            .json,
            "{\"colors\": {\"dark\": {\"acent_bg\": \"#ffffff\"}}}",
            &source,
            &diag,
        ),
    );
    try std.testing.expectEqual(Reason.unknown_name, diag.reason);
    try std.testing.expectEqualStrings("colors", diag.segment_text());
    const cycle = "{\"colors\": {\"dark\": {\"accent_bg\": \"@accent_fg\", " ++
        "\"accent_fg\": \"@accent_bg\"}}}";
    try std.testing.expectError(error.AliasCycle, load_core(arena, .json, cycle, &source, &diag));
    try std.testing.expectError(
        error.InvalidValue,
        load_core(arena, .json, "{\"space\": {\"md\": \"wide\"}}", &source, &diag),
    );
    try std.testing.expectError(
        error.InvalidSyntax,
        load_core(arena, .json, "{\"space\": [1]}", &source, &diag),
    );
    const big = try arena.alloc(u8, MAX_THEME_BYTES + 1);
    @memset(big, ' ');
    try std.testing.expectError(error.ThemeTooLarge, load_core(arena, .json, big, &source, &diag));
    const defaults: tokens.ThemeSource = .{};
    try std.testing.expect(std.meta.eql(defaults.colors, source.colors));
    try std.testing.expect(std.meta.eql(defaults.primitives.space_px, source.primitives.space_px));
}
