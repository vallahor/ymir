//! The global tools mode and the modes saved for individual models.

const std = @import("std");
const wire = @import("ymir_client").wire;

pub const KEY = "tools_mode_models";
pub const DEFAULT_KEY = "tools_mode";
pub const Mode = enum(u8) {
    all,
    codemode,

    pub fn decode(json: wire.Value) ?Mode {
        if (json != .string) return null;
        return std.meta.stringToEnum(Mode, json.string);
    }

    pub fn value(mode: Mode) wire.Value {
        return .{ .string = @tagName(mode) };
    }
};

pub const Model = struct {
    const BYTES_MAX = 256;
    bytes: [BYTES_MAX]u8 = @splat(0),
    len: u16,

    pub fn parse(text: []const u8) ?Model {
        if (text.len > BYTES_MAX) return null;
        const provider, const id = std.mem.cutScalar(u8, text, '/') orelse return null;
        if (provider.len == 0 or id.len == 0) return null;
        for (text) |byte| if (byte <= ' ' or byte == 0x7f) return null;
        var model: Model = .{ .len = @intCast(text.len) };
        @memcpy(model.bytes[0..text.len], text);
        return model;
    }

    pub fn name(model: *const Model) []const u8 {
        return model.bytes[0..model.len];
    }
};

pub const Edit = union(enum) {
    default: ?Mode,
    model: struct { target: Model, mode: ?Mode },
};
comptime {
    std.debug.assert(@sizeOf(Edit) == 262);
}

pub const ROWS_MAX = 64;
const Id = enum(u8) { _ };
const OBJECT_ROWS_MAX = 4096;

pub const Settings = struct {
    supported: bool = false,
    ready: bool = false,
    default: Mode = .all,
    has_default: bool = false,
    models: [ROWS_MAX]Model = undefined,
    modes: [ROWS_MAX]Mode = undefined,
    count: u8 = 0,
    limited: bool = false,

    pub fn take(settings: *Settings, key: []const u8, value: wire.Value) void {
        const Setting = enum { tools_mode, tools_mode_models };
        switch (std.meta.stringToEnum(Setting, key) orelse return) {
            .tools_mode => settings.take_default(value),
            .tools_mode_models => settings.take_models(value),
        }
    }

    pub fn take_default(settings: *Settings, value: wire.Value) void {
        const decoded = Mode.decode(value);
        settings.default = decoded orelse .all;
        settings.has_default = decoded != null;
    }

    pub fn take_models(settings: *Settings, value: wire.Value) void {
        settings.count = 0;
        settings.limited = false;
        if (value != .object) return;
        for (value.object.keys(), value.object.values(), 0..) |name, json, index| {
            if (index >= OBJECT_ROWS_MAX or settings.count >= ROWS_MAX) {
                settings.limited = true;
                break;
            }
            const id = Model.parse(name) orelse continue;
            const decoded = Mode.decode(json) orelse continue;
            settings.models[settings.count] = id;
            settings.modes[settings.count] = decoded;
            settings.count += 1;
        }
    }

    fn find(settings: *const Settings, name: []const u8) ?Id {
        for (settings.models[0..settings.count], 0..) |*model, index| {
            const id: Id = @fromBackingInt(@as(u8, @intCast(index)));
            if (std.mem.eql(u8, model.name(), name)) return id;
        }
        return null;
    }

    pub fn mode(settings: *const Settings, name: []const u8) ?Mode {
        const id = settings.find(name) orelse return null;
        return settings.modes[@backingInt(id)];
    }

    pub fn object(
        settings: *const Settings,
        arena: std.mem.Allocator,
    ) std.mem.Allocator.Error!wire.Value {
        var rows: std.json.ObjectMap = .empty;
        errdefer rows.deinit(arena);
        for (settings.models[0..settings.count], settings.modes[0..settings.count]) |*model, m| {
            try rows.put(arena, try arena.dupe(u8, model.name()), m.value());
        }
        return .{ .object = rows };
    }
};

pub const ApplyError = std.mem.Allocator.Error || error{ InvalidToolsModes, TooManyToolsModes };

/// The wire replaces this whole key at its layer. Keep the other members unchanged.
pub fn apply(arena: std.mem.Allocator, current: wire.Value, edit: Edit) ApplyError!wire.Value {
    const change = switch (edit) {
        .default => |mode| return if (mode) |m| m.value() else .null,
        .model => |model| model,
    };
    var rows: std.json.ObjectMap = .empty;
    switch (current) {
        .null => {},
        .object => |source| {
            if (source.count() >= OBJECT_ROWS_MAX) return error.TooManyToolsModes;
            rows = try source.clone(arena);
        },
        else => return error.InvalidToolsModes,
    }
    errdefer rows.deinit(arena);
    if (change.mode) |mode| {
        // The edit is a value on this frame's stack, not the lifetime of the result.
        const name = try arena.dupe(u8, change.target.name());
        errdefer arena.free(name);
        try rows.put(arena, name, mode.value());
    } else {
        _ = rows.orderedRemove(change.target.name());
    }
    if (rows.count() > 0) return .{ .object = rows };
    rows.deinit(arena);
    return .null;
}

test "model tools: edit one global model and keep every other row" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var settings: Settings = .{};
    settings.take_default(.{ .string = "codemode" });
    try testing.expectEqual(Mode.codemode, settings.default);
    try testing.expect(settings.has_default);
    const first = Model.parse("p/first").?;
    const other = Model.parse("p/not-in-catalog").?;
    var rows = try apply(arena, .null, .{ .model = .{ .target = first, .mode = .all } });
    rows = try apply(arena, rows, .{ .model = .{ .target = other, .mode = .codemode } });
    settings.take_models(rows);
    try testing.expectEqual(Mode.all, settings.mode(first.name()).?);
    try testing.expectEqual(Mode.codemode, settings.mode(other.name()).?);
    rows = try apply(arena, rows, .{ .model = .{ .target = first, .mode = null } });
    settings.take_models(rows);
    try testing.expectEqual(1, settings.count);
    try testing.expectEqual(null, settings.mode(first.name()));
    try testing.expectEqual(Mode.codemode, settings.mode(first.name()) orelse settings.default);
    try testing.expectEqual(Mode.codemode, settings.mode(other.name()).?);
    rows = try apply(arena, rows, .{ .model = .{ .target = other, .mode = null } });
    try testing.expectEqual(wire.Value.null, rows);
    const reset = try apply(arena, .null, .{ .default = null });
    settings.take_default(reset);
    try testing.expect(!settings.has_default);
    try testing.expectEqual(Mode.all, settings.default);
    try testing.expectEqual(null, Model.parse("p/"));
    try testing.expectError(error.InvalidToolsModes, apply(
        arena,
        .{ .bool = true },
        .{ .model = .{ .target = first, .mode = .all } },
    ));
}
