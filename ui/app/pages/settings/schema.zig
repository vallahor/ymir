//! The settings the `/` palette lists: the keys of `settings/schema` that a palette can set (a
//! boolean, a number or a string), how it sets each one, the scope it writes at and the value
//! in force as a text. The wire gives a key's JSON type and layers but no list of its values,
//! so the closed sets come from status.SETTINGS; a string key with no list takes a typed text.
//! Before the schema comes (or when the server refuses it), the list is KNOWN: the model, the
//! fallback model and status.SETTINGS at their known scopes.

const std = @import("std");
const ymir_client = @import("ymir_client");
const status_file = @import("../../layouts/status/status.zig");
const markdown = @import("titan").markdown;

const wire = ymir_client.wire;
const SETTINGS = status_file.SETTINGS;
const assert = std.debug.assert;

/// The keys one list keeps; more do not show.
pub const ENTRIES_MAX = 64;
/// A longer key does not show.
pub const KEY_BYTES_MAX = 48;
/// A longer value shows its start.
pub const VALUE_BYTES_MAX = 64;

/// How the palette sets a key.
pub const Edit = enum(u8) {
    /// A boolean: Enter writes the other value.
    toggle,
    /// A string with a closed set in status.SETTINGS: a sub-list of its values.
    choices,
    /// `theme`: the theme picker, with its preview.
    themes,
    /// `model`: the models of `model/list`, or a typed `provider/id`.
    models,
    /// An integer or a number: a typed whole number of NUMBER_MIN or more.
    number,
    /// Another string: a typed text.
    text,
};

/// The smallest value of a number key. The server takes an integer of 1 or more for each of
/// its number keys, up to the largest JSON integer it reads (an i64), and checks no other
/// bound: the client refuses the same values.
pub const NUMBER_MIN: i64 = 1;

pub const Entry = struct {
    key_bytes: [KEY_BYTES_MAX]u8 = @splat(0),
    key_len: u8 = 0,
    edit: Edit,
    scope: wire.WriteScope,
    /// The key's default write scope before any Settings window scope override.
    default_scope: wire.WriteScope = .session,
    /// Writable scopes declared by `settings/schema` for this key.
    allowed_scopes: std.EnumSet(wire.WriteScope) = .empty,
    /// The index in status.SETTINGS of a `choices` or `themes` key.
    known: u8 = 0,
    value_bytes: [VALUE_BYTES_MAX]u8 = @splat(0),
    /// null: the value in force is not known (or the key has none).
    value_len: ?u8 = null,
    default_bytes: [VALUE_BYTES_MAX]u8 = @splat(0),
    /// null: the key has no default, or the schema did not give it.
    default_len: ?u8 = null,
    /// The schema gave the key's default (null included): `dirty` can compare with it.
    default_known: bool = false,
    /// The layer of the value in force; null: not known.
    layer: ?wire.SettingLayer = null,

    pub fn key(entry: *const Entry) []const u8 {
        return entry.key_bytes[0..entry.key_len];
    }

    /// Resolves `preferred` against this key's allowed scopes, falling back to `default_scope`.
    pub fn write_scope_for(entry: *const Entry, preferred: wire.WriteScope) wire.WriteScope {
        if (entry.allowed_scopes.contains(preferred)) return preferred;
        return entry.default_scope;
    }

    pub fn value(entry: *const Entry) ?[]const u8 {
        const len = entry.value_len orelse return null;
        return entry.value_bytes[0..len];
    }

    /// The default as a text, as `value`; null: none.
    pub fn default(entry: *const Entry) ?[]const u8 {
        const len = entry.default_len orelse return null;
        return entry.default_bytes[0..len];
    }

    /// The value in force is known and is not the key's default.
    pub fn dirty(entry: *const Entry) bool {
        if (!entry.default_known) return false;
        const value_text = entry.value() orelse return false;
        const default_text = entry.default() orelse return true;
        return !std.mem.eql(u8, value_text, default_text);
    }

    /// The value as a text: a string, true or false, a number; null and other JSON: unknown.
    fn set_value(entry: *Entry, json: wire.Value) void {
        entry.value_len = text_of(json, &entry.value_bytes);
    }

    fn set_default(entry: *Entry, json: wire.Value) void {
        entry.default_len = text_of(json, &entry.default_bytes);
        entry.default_known = true;
    }

    fn text_of(json: wire.Value, bytes: *[VALUE_BYTES_MAX]u8) ?u8 {
        var w: std.Io.Writer = .fixed(bytes);
        const fits = switch (json) {
            .string, .number_string => |text| w.writeAll(markdown.clip_utf8(text, VALUE_BYTES_MAX)),
            .bool => |on| w.writeAll(if (on) "true" else "false"),
            .integer => |number| w.print("{d}", .{number}),
            .float => |number| w.print("{d}", .{number}),
            .null, .array, .object => return null,
        };
        fits catch return null;
        return @intCast(w.buffered().len);
    }
};

pub const ContextLimit = enum { at, keep };
pub const ContextEdit = struct { limit: ContextLimit, value: ?i64 };

/// The Context page edits the global layer, not the effective session policy.
pub const ContextSettings = struct {
    at: ?i64 = null,
    keep: ?i64 = null,

    fn from_json(json: wire.Value) ContextSettings {
        if (json != .object) return .{};
        return .{ .at = read_limit(json, .at), .keep = read_limit(json, .keep) };
    }

    fn read_limit(json: wire.Value, limit: ContextLimit) ?i64 {
        const value = json.object.get(@tagName(limit)) orelse return null;
        if (value != .integer or value.integer <= 0) return null;
        return value.integer;
    }
};

pub const Schema = struct {
    context: ?ContextSettings = null,
    entries: [ENTRIES_MAX]Entry = undefined,
    len: u8 = 0,

    pub fn slice(schema: *const Schema) []const Entry {
        return schema.entries[0..schema.len];
    }

    /// The index of `key`, or null.
    pub fn find(schema: *const Schema, key: []const u8) ?u8 {
        for (schema.slice(), 0..) |*entry, index| {
            if (std.mem.eql(u8, entry.key(), key)) return @intCast(index);
        }
        return null;
    }

    /// The scope a write of `key` takes; a key the list does not hold takes the session's.
    pub fn scope_of(schema: *const Schema, key: []const u8) wire.WriteScope {
        const index = schema.find(key) orelse return .session;
        return schema.entries[index].scope;
    }

    /// Restores every entry's active `scope` back to its schema `default_scope`.
    pub fn restore_default_scopes(schema: *Schema) void {
        for (schema.entries[0..schema.len]) |*entry| {
            entry.scope = entry.default_scope;
        }
    }

    /// A value of `session/read`, `settings/read` or `settings.updated`; a key the list does not
    /// hold is left out.
    pub fn take(schema: *Schema, key: []const u8, json: wire.Value) void {
        const index = schema.find(key) orelse return;
        schema.entries[index].set_value(json);
        if (json == .null) schema.entries[index].layer = null;
    }

    /// `take`, with the layer that gave the value in force.
    pub fn take_layer(
        schema: *Schema,
        key: []const u8,
        json: wire.Value,
        layer: ?wire.SettingLayer,
    ) void {
        if (schema.context != null and std.mem.eql(u8, key, "context")) {
            if (layer == .global) schema.context = ContextSettings.from_json(json);
            return;
        }
        const index = schema.find(key) orelse return;
        schema.entries[index].set_value(json);
        schema.entries[index].layer = if (json == .null) null else layer;
    }

    /// The keys of `settings/schema` that a palette can set, in their order. A value the list
    /// had for a key stays; else the key's default shows.
    pub fn fill(schema: *Schema, settings: []const wire.SettingSchema) void {
        var next: Schema = .{};
        for (settings) |setting| {
            if (setting.type == .object and std.mem.eql(u8, setting.key, "context")) {
                if (std.mem.findScalar(wire.SettingLayer, setting.scopes, .global) != null)
                    next.context = .{};
                continue;
            }
            if (next.len >= ENTRIES_MAX) break;
            const edit = edit_of(setting.key, setting.type) orelse continue;
            const scope = write_scope(setting.scopes) orelse continue;
            if (setting.key.len == 0 or setting.key.len > KEY_BYTES_MAX) continue;
            const entry = next.add(setting.key, edit, scope);
            entry.allowed_scopes = allowed_write_scopes(setting.scopes);
            entry.set_value(setting.default);
            entry.set_default(setting.default);
            if (schema.find(setting.key)) |old| {
                const kept = &schema.entries[old];
                if (kept.value_len != null) {
                    entry.value_bytes = kept.value_bytes;
                    entry.value_len = kept.value_len;
                    entry.layer = kept.layer;
                }
            }
        }
        schema.* = next;
    }

    fn add(schema: *Schema, key: []const u8, edit: Edit, scope: wire.WriteScope) *Entry {
        assert(schema.len < ENTRIES_MAX);
        assert(key.len <= KEY_BYTES_MAX);
        const entry = &schema.entries[schema.len];
        var allowed: std.EnumSet(wire.WriteScope) = .empty;
        allowed.insert(scope);
        entry.* = .{
            .edit = edit,
            .scope = scope,
            .default_scope = scope,
            .allowed_scopes = allowed,
        };
        @memcpy(entry.key_bytes[0..key.len], key);
        entry.key_len = @intCast(key.len);
        if (status_file.setting_index(key)) |known| entry.known = known;
        schema.len += 1;
        return entry;
    }
};

/// The list before the schema comes: the model, the fallback model, then status.SETTINGS.
/// Every host has both model keys, so Settings shows them before the schema.
pub const KNOWN: Schema = known: {
    @setEvalBranchQuota(20_000);
    var schema: Schema = .{};
    const all_scopes = std.EnumSet(wire.WriteScope).initMany(&.{ .global, .project, .session });
    const model_e = schema.add("model", .models, .session);
    model_e.allowed_scopes = all_scopes;
    const fallback_e = schema.add("fallback", .text, .session);
    fallback_e.allowed_scopes = all_scopes;
    for (SETTINGS, 0..) |setting, idx| {
        const wire_type: wire.SettingType = switch (setting.type) {
            .string => .string,
            .boolean => .boolean,
        };
        const e = schema.add(setting.key, edit_of(setting.key, wire_type).?, setting.scope);
        if (idx == status_file.THINKING_SETTING or idx == status_file.MODE_SETTING) {
            e.allowed_scopes = all_scopes;
        }
    }
    break :known schema;
};

comptime {
    assert(SETTINGS.len + 2 <= ENTRIES_MAX);
    for (SETTINGS) |setting| assert(setting.key.len <= KEY_BYTES_MAX);
}

/// How the palette sets a key of `type`; null: it does not (an array or an object).
fn edit_of(key: []const u8, setting_type: wire.SettingType) ?Edit {
    return switch (setting_type) {
        .boolean => .toggle,
        .integer, .number => .number,
        .string => if (std.mem.eql(u8, key, "model"))
            .models
        else if (std.mem.eql(u8, key, "theme"))
            .themes
        else if (status_file.setting_index(key) != null)
            .choices
        else
            .text,
        .array, .object => null,
    };
}

/// The narrowest layer the client can write: the session, else the project's local file, else
/// the global file. null: no layer the wire writes (the shared project file alone).
fn write_scope(layers: []const wire.SettingLayer) ?wire.WriteScope {
    var best: ?wire.WriteScope = null;
    for (layers) |layer| {
        const scope: wire.WriteScope = switch (layer) {
            .session => .session,
            .project => .project,
            .global => .global,
            .default, .project_shared => continue,
        };
        if (best == null or @backingInt(scope) < @backingInt(best.?)) best = scope;
    }
    return best;
}

fn allowed_write_scopes(layers: []const wire.SettingLayer) std.EnumSet(wire.WriteScope) {
    var set: std.EnumSet(wire.WriteScope) = .empty;
    for (layers) |layer| {
        switch (layer) {
            .session => set.insert(.session),
            .project => set.insert(.project),
            .global => set.insert(.global),
            .default, .project_shared => {},
        }
    }
    return set;
}

comptime {
    // write_scope picks the lowest tag: the session first, the global file last.
    assert(@backingInt(wire.WriteScope.session) < @backingInt(wire.WriteScope.project));
    assert(@backingInt(wire.WriteScope.project) < @backingInt(wire.WriteScope.global));
}

const testing = std.testing;

test "schema: each type gets its edit and the narrowest scope; arrays, objects and long keys stay out" {
    var schema: Schema = KNOWN;
    schema.take("search", .{ .string = "rg" });
    const long_key: [KEY_BYTES_MAX + 1]u8 = @splat('k');
    const settings = [_]wire.SettingSchema{
        .{ .key = "mode", .type = .string, .scopes = &.{ .global, .project, .session } },
        .{ .key = "model", .type = .string, .scopes = &.{.session} },
        .{ .key = "fallback", .type = .string, .scopes = &.{.session} },
        .{
            .key = "codemode_preferred",
            .type = .boolean,
            .scopes = &.{.session},
            .default = .{ .bool = true },
        },
        .{
            .key = "review_timeout",
            .type = .integer,
            .scopes = &.{.session},
            .default = .{ .integer = 15 },
        },
        .{ .key = "auto_download", .type = .boolean, .scopes = &.{ .global, .project } },
        .{ .key = "net_allow", .type = .array, .scopes = &.{.global} },
        .{ .key = "env", .type = .object, .scopes = &.{.global} },
        .{ .key = "shared_only", .type = .string, .scopes = &.{.project_shared} },
        .{ .key = &long_key, .type = .string, .scopes = &.{.session} },
        .{
            .key = "search",
            .type = .string,
            .scopes = &.{.session},
            .default = .{ .string = "fff" },
        },
        .{ .key = "theme", .type = .string, .scopes = &.{.session} },
    };
    schema.fill(&settings);
    const Wanted = struct {
        key: []const u8,
        edit: Edit,
        scope: wire.WriteScope,
        value: ?[]const u8,
    };
    const wanted = [_]Wanted{
        .{ .key = "mode", .edit = .choices, .scope = .session, .value = null },
        .{ .key = "model", .edit = .models, .scope = .session, .value = null },
        .{ .key = "fallback", .edit = .text, .scope = .session, .value = null },
        .{ .key = "codemode_preferred", .edit = .toggle, .scope = .session, .value = "true" },
        .{ .key = "review_timeout", .edit = .number, .scope = .session, .value = "15" },
        .{ .key = "auto_download", .edit = .toggle, .scope = .project, .value = null },
        // The value the list had stays over the default.
        .{ .key = "search", .edit = .choices, .scope = .session, .value = "rg" },
        .{ .key = "theme", .edit = .themes, .scope = .session, .value = null },
    };
    try testing.expectEqual(wanted.len, schema.len);
    for (wanted, schema.slice()) |want, *entry| {
        try testing.expectEqualStrings(want.key, entry.key());
        try testing.expectEqual(want.edit, entry.edit);
        try testing.expectEqual(want.scope, entry.scope);
        if (want.value) |text| {
            try testing.expectEqualStrings(text, entry.value().?);
        } else {
            try testing.expectEqual(null, entry.value());
        }
    }
    const search = schema.find("search").?;
    try testing.expectEqual(status_file.setting_index("search").?, schema.entries[search].known);
    try testing.expectEqual(wire.WriteScope.project, schema.scope_of("auto_download"));
    try testing.expectEqual(wire.WriteScope.session, schema.scope_of("not_listed"));
    schema.take("review_timeout", .{ .integer = 30 });
    try testing.expectEqualStrings("30", schema.entries[schema.find("review_timeout").?].value().?);
    schema.take("review_timeout", .null);
    try testing.expectEqual(null, schema.entries[schema.find("review_timeout").?].value());
}

test "schema: the known list holds the model, the fallback and every status setting" {
    try testing.expectEqual(SETTINGS.len + 2, KNOWN.len);
    try testing.expectEqual(Edit.models, KNOWN.entries[0].edit);
    try testing.expectEqual(Edit.text, KNOWN.entries[KNOWN.find("fallback").?].edit);
    try testing.expectEqual(Edit.toggle, KNOWN.entries[KNOWN.find("codemode_preferred").?].edit);
    try testing.expectEqual(Edit.themes, KNOWN.entries[KNOWN.find("theme").?].edit);
    try testing.expectEqual(Edit.choices, KNOWN.entries[KNOWN.find("mode").?].edit);
}

test "schema: dirty needs a known value and default; take_layer keeps the layer" {
    var schema: Schema = KNOWN;
    schema.take("mode", .{ .string = "full" });
    try testing.expect(!schema.entries[schema.find("mode").?].dirty());
    schema.fill(&.{
        .{
            .key = "mode",
            .type = .string,
            .scopes = &.{.session},
            .default = .{ .string = "auto" },
        },
        .{ .key = "model", .type = .string, .scopes = &.{.session} },
    });
    const mode = &schema.entries[schema.find("mode").?];
    try testing.expectEqualStrings("auto", mode.default().?);
    try testing.expect(mode.dirty());
    schema.take_layer("mode", .{ .string = "auto" }, .global);
    try testing.expect(!mode.dirty());
    try testing.expectEqual(wire.SettingLayer.global, mode.layer.?);
    const model = &schema.entries[schema.find("model").?];
    try testing.expect(!model.dirty());
    schema.take_layer("model", .{ .string = "fake/one" }, .project);
    try testing.expect(model.dirty());
    try testing.expectEqual(wire.SettingLayer.project, model.layer.?);
    schema.take_layer("model", .null, .project);
    try testing.expect(!model.dirty());
    try testing.expectEqual(null, model.layer);
}
