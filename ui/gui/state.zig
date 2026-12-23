//! Version 1 of the GUI's persistent state. JSON is confined to this boundary.
const std = @import("std");
const ids = @import("state_ids.zig");
const schema = @import("state_settings.zig");
const app_state = @import("ymir_app").state;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
pub const MAX_BYTES = 1 << 20;
pub const ProjectId = ids.ProjectId;
pub const SessionId = ids.SessionId;
pub const TabId = ids.TabId;
pub const DraftKey = ids.DraftKey;
pub const StripKey = ids.StripKey;
pub const Settings = schema.Settings;
pub const Layout = struct {
    sidebar_w: f32 = 256,
    right_w: f32 = 540,
    settings_w: f32 = 960,
    settings_h: f32 = 720,
    chat_width: schema.ChatWidth = .comfortable,
    sidebar_hidden: bool = false,
    right_hidden: bool = false,
    rail_hidden: bool = false,
};
pub const Draft = struct { key: DraftKey, text: []const u8, caret: i32 = 0, at: i64 = 0 };
pub const Tab = struct {
    id: TabId,
    pinned: bool = false,
    pub fn jsonStringify(self: Tab, out: *std.json.Stringify) !void {
        try out.beginWriteRaw();
        try out.writer.writeAll(if (self.pinned) "\"*" else "\"");
        const bytes = switch (self.id) {
            .subagent => |id| blk: {
                try out.writer.writeAll("w:");
                break :blk id.bytes;
            },
            .panel => |id| id.bytes,
        };
        try std.json.Stringify.encodeJsonStringChars(bytes, out.options, out.writer);
        try out.writer.writeByte('"');
        out.endWriteRaw();
    }
};

fn Map(comptime K: type, comptime V: type) type {
    return struct {
        pub const Entry = struct { key: K, value: V };
        entries: []const Entry = &.{},
        pub fn jsonStringify(self: @This(), out: *std.json.Stringify) !void {
            try out.beginObject();
            for (self.entries) |entry| {
                if (K == StripKey) {
                    try entry.key.write_field(out);
                } else {
                    try out.objectField(entry.key.bytes);
                }
                try out.write(entry.value);
            }
            try out.endObject();
        }
    };
}
pub const TabOrders = Map(StripKey, []const Tab);
pub const Dock = struct {
    docks: app_state.Docks = .{},

    pub fn jsonStringify(self: Dock, out: *std.json.Stringify) !void {
        try app_state.write_docks(out, &self.docks);
    }
};
pub const ViewState = struct {
    id: SessionId,
    right_item: ?@import("ymir_app").dock.Item = null,
    surface: @import("ymir_app").diff_view.Surface = .diff,
    file: []const u8 = "",
    file_shown: bool = false,
    terminal: ?u32 = null,
    pick: @import("ymir_app").diff_view.Pick = .changes,
    turn: u32 = 0,
    diff_split: bool = false,
    diff_wrap: bool = true,
    diff_whitespace: bool = false,
    diff_hide_tests: bool = false,
    diff_tree: bool = false,
    first: u32 = 0,
    picked: ?u32 = null,
    open_files: []const bool = &.{},
    top: u32 = 0,
    away: bool = false,
    rows_seen: u32 = 0,
    query: []const u8 = "",
    finding: bool = false,
    diff_query: []const u8 = "",
    diff_finding: bool = false,
    folds: Folds = .{},
    cards: []const struct { key: i64, opened: bool } = &.{},
    notices: []const struct { row: u32, parts: u32 } = &.{},
    user_steps: []const struct { row: u32, steps: u8 } = &.{},
    users_open: []const u32 = &.{},
    blocks_wrap: []const struct { row: u32, start: u32, wrap: bool } = &.{},
    blocks_x: []const struct { row: u32, start: u32, offset: f32 } = &.{},
    outputs_back: []const struct { row: u32, back: u32 } = &.{},
    cursor: ?u32 = null,
    pointed: bool = false,
    shift: u32 = 0,
};
pub const Folds = struct {
    open: []const u16 = &.{},
    groups_open: []const u16 = &.{},
    turn_folds_open: []const u16 = &.{},
    calls_open: []const u16 = &.{},
    calls_full: []const u16 = &.{},
    code_closed: []const u16 = &.{},
    code_full: []const u16 = &.{},
    output_closed: []const u16 = &.{},
    output_full: []const u16 = &.{},
    output_wrap: []const u16 = &.{},
    output_wrap_set: []const u16 = &.{},
    input_executed: []const u16 = &.{},
    diff_full: []const u16 = &.{},
    notice_details_open: []const u16 = &.{},
};
pub const State = struct {
    view_states: []const ViewState = &.{},
    version: u32 = 1,
    pinned_projects: []const ProjectId = &.{},
    pinned_sessions: []const SessionId = &.{},
    hidden_projects: []const ProjectId = &.{},
    hidden_sessions: []const SessionId = &.{},
    ended_sessions: []const SessionId = &.{},
    projects: []const ProjectId = &.{},
    hidden_status: []const ids.StatusId = &.{},
    last_visited: Map(SessionId, i64) = .{},
    open_sessions: []const SessionId = &.{},
    layout: Layout = .{},
    settings: Settings = .{},
    project_modes: Map(ProjectId, schema.SecurityMode) = .{},
    project_vcs: Map(ProjectId, schema.VcsMode) = .{},
    drafts: []const Draft = &.{},
    status_formats_project: Map(ProjectId, []const u8) = .{},
    status_formats_model: Map(ids.ModelId, []const u8) = .{},
    project_models: Map(ProjectId, ids.ModelId) = .{},
    session_names: Map(SessionId, []const u8) = .{},
    folded: Map(ProjectId, bool) = .{},
    auto_skills: []const ids.SkillId = &.{},
    auto_skills_project: Map(ProjectId, []const ids.SkillId) = .{},
    tab_orders: TabOrders = .{},
    dock: ?Dock = null,
};

const ReadError = error{ InvalidState, UnknownEnum, OutOfMemory };
/// All strings and collections in the result belong to arena, not to bytes.
pub fn decode(
    arena: Allocator,
    bytes: []const u8,
) (ReadError || error{ TooLarge, UnsupportedVersion })!State {
    if (bytes.len > MAX_BYTES) return error.TooLarge;
    var scratch: std.heap.ArenaAllocator = .init(arena);
    defer scratch.deinit();
    const parsed = std.json.parseFromSliceLeaky(Value, scratch.allocator(), bytes, .{});
    const value = parsed catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidState,
    };
    if (value != .object) return error.InvalidState;
    const version = value.object.get("version") orelse return error.InvalidState;
    if (version != .integer) return error.InvalidState;
    if (version.integer != 1) return error.UnsupportedVersion;
    var state = try read_value(State, arena, value);
    state.layout.sidebar_w = width(state.layout.sidebar_w, 256);
    state.layout.right_w = width(state.layout.right_w, 540);
    state.layout.settings_w = modal_extent(state.layout.settings_w, 960);
    state.layout.settings_h = modal_extent(state.layout.settings_h, 720);
    try schema.validate(&state.settings);
    return state;
}
fn width(px: f32, fallback: f32) f32 {
    return if (px >= 100 and px <= 4000) px else fallback;
}
fn modal_extent(px: f32, fallback: f32) f32 {
    return if (std.math.isFinite(px) and px >= 200 and px <= 8000) px else fallback;
}

fn read_value(comptime T: type, arena: Allocator, v: Value) ReadError!T {
    if (T == []const u8) return if (v == .string) arena.dupe(u8, v.string) else error.InvalidState;
    if (T == Dock) {
        if (v != .object) return error.InvalidState;
        return .{ .docks = app_state.read_docks(v.object) };
    }
    if (T == Tab) {
        if (v != .string) return error.InvalidState;
        const pin = std.mem.startsWith(u8, v.string, "*");
        const bytes = v.string[@intFromBool(pin)..];
        const id: TabId = if (std.mem.startsWith(u8, bytes, "w:"))
            .{ .subagent = .{ .bytes = try arena.dupe(u8, bytes[2..]) } }
        else
            .{ .panel = .{ .bytes = try arena.dupe(u8, bytes) } };
        return .{ .id = id, .pinned = pin };
    }
    switch (@typeInfo(T)) {
        .@"enum" => return if (v == .string)
            std.meta.stringToEnum(T, v.string) orelse error.UnknownEnum
        else
            error.InvalidState,
        .bool => return if (v == .bool) v.bool else error.InvalidState,
        .optional => |o| return if (v == .null) null else try read_value(o.child, arena, v),
        .int => return if (v == .integer)
            std.math.cast(T, v.integer) orelse error.InvalidState
        else
            error.InvalidState,
        .float => return switch (v) {
            .integer => |n| @floatFromInt(n),
            .float => |n| @floatCast(n),
            else => error.InvalidState,
        },
        .pointer => |p| {
            if (v != .array) return error.InvalidState;
            const out = try arena.alloc(p.child, v.array.items.len);
            // Identity lists keep the first occurrence; open_sessions is newest first.
            if (@typeInfo(p.child) == .@"struct" and @hasDecl(p.child, "identity")) {
                var seen: std.hash_map.String(void) = .empty;
                defer seen.deinit(arena);
                var len: usize = 0;
                for (v.array.items) |item| {
                    if (item != .string) return error.InvalidState;
                    if (item.string.len == 0) continue;
                    if ((try seen.getOrPut(arena, item.string)).found_existing) continue;
                    out[len] = try read_value(p.child, arena, item);
                    len += 1;
                }
                return out[0..len];
            }
            if (p.child == ViewState) {
                // A session's view is a cache: one that an older build wrote (a dock item that
                // is gone) is left out, so the projects and the other choices stay.
                var len: usize = 0;
                for (v.array.items) |src| {
                    out[len] = read_value(ViewState, arena, src) catch |err| switch (err) {
                        error.InvalidState, error.UnknownEnum => continue,
                        error.OutOfMemory => return error.OutOfMemory,
                    };
                    len += 1;
                }
                return out[0..len];
            }
            for (out, v.array.items) |*dst, src| dst.* = try read_value(p.child, arena, src);
            return out;
        },
        .array => |a| {
            if (v != .array or v.array.items.len != a.len) return error.InvalidState;
            var out: T = undefined;
            for (&out, v.array.items) |*dst, src| dst.* = try read_value(a.child, arena, src);
            return out;
        },
        .@"struct" => |s| {
            if (@hasDecl(T, "identity")) return .{ .bytes = try read_value([]const u8, arena, v) };
            if (v != .object) return error.InvalidState;
            if (@hasDecl(T, "Entry")) {
                const entries = try arena.alloc(T.Entry, v.object.count());
                for (entries, v.object.keys(), v.object.values()) |*entry, key, item| {
                    const K = @FieldType(T.Entry, "key");
                    const parsed: K = if (K == StripKey) blk: {
                        const strip, const session = std.mem.cutScalar(u8, key, '|') orelse
                            return error.InvalidState;
                        break :blk .{
                            .strip = std.meta.stringToEnum(ids.Strip, strip) orelse
                                return error.UnknownEnum,
                            .session = .{ .bytes = try arena.dupe(u8, session) },
                        };
                    } else .{ .bytes = try arena.dupe(u8, key) };
                    entry.* = .{
                        .key = parsed,
                        .value = try read_value(@FieldType(T.Entry, "value"), arena, item),
                    };
                }
                return .{ .entries = entries };
            }
            if (T == schema.Budget) for (v.object.keys()) |key| {
                if (std.meta.stringToEnum(std.meta.FieldEnum(T), key) == null)
                    return error.InvalidState;
            };
            var out: T = undefined;
            inline for (s.field_names, s.field_types, s.field_attrs) |field, F, attr| {
                @field(out, field) = if (v.object.get(field)) |item|
                    try read_value(F, arena, item)
                else if (attr.default_value_ptr) |ptr|
                    @as(*const F, @ptrCast(@alignCast(ptr))).*
                else
                    return error.InvalidState;
            }
            if (T == Draft) {
                // The composer cuts a text over its limit, and says so.
                const end_i32: i32 = @intCast(out.text.len);
                const caret: usize = @intCast(std.math.clamp(out.caret, 0, end_i32));
                out.caret = @intCast(codepoint_start(out.text, caret));
            }
            return out;
        },
        else => @compileError("not a state field: " ++ @typeName(T)),
    }
}

fn codepoint_start(bytes: []const u8, offset: usize) usize {
    var pos = offset;
    while (pos > 0 and pos < bytes.len and bytes[pos] & 0xc0 == 0x80) pos -= 1;
    return pos;
}

/// Return caller-owned bytes. The fixed writer cannot grow past the file limit.
pub fn encode(
    gpa: Allocator,
    state: *const State,
) error{ TooLarge, OutOfMemory, UnsupportedVersion }![]u8 {
    if (state.version != 1) return error.UnsupportedVersion;
    var capacity: usize = 4096;
    while (true) : (capacity *= 2) {
        const bytes = try gpa.alloc(u8, capacity);
        var writer: std.Io.Writer = .fixed(bytes);
        const options: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
        std.json.Stringify.value(state.*, options, &writer) catch {
            gpa.free(bytes);
            if (capacity == MAX_BYTES) return error.TooLarge;
            continue;
        };
        errdefer gpa.free(bytes);
        return try gpa.realloc(bytes, writer.end);
    }
}

test "GUI state unknown enum is rejected at the JSON edge" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{
        \\{"version":1,"settings":{"send":"return"}}
        ,
        \\{"version":1,"settings":{"word_edit_mode":"bogus"}}
        ,
        \\{"version":1,"layout":{"chat_width":"narrow"}}
        ,
        \\{"version":1,"project_modes":{"/p":"future"}}
        ,
    }) |bytes| try std.testing.expectError(error.UnknownEnum, decode(arena.allocator(), bytes));
}

// no reference test: user report 2026-12-05 (the saved projects were lost after a restart).
test "GUI state: a stale view state is left out and the rest of the state stays" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const fixture =
        \\{"version":1,"projects":["/a","/b"],
        \\ "view_states":[{"id":"old","right_item":"terminal"},{"id":"new","right_item":"files"}]}
    ;
    const state = try decode(arena.allocator(), fixture);
    try std.testing.expectEqual(2, state.projects.len);
    try std.testing.expectEqualStrings("/a", state.projects[0].bytes);
    try std.testing.expectEqualStrings("/b", state.projects[1].bytes);
    try std.testing.expectEqual(1, state.view_states.len);
    try std.testing.expectEqualStrings("new", state.view_states[0].id.bytes);
    try std.testing.expectEqual(.files, state.view_states[0].right_item.?);
}

test "GUI state tab order keeps the pin flag and escaped ids" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const fixture =
        \\{"version":1,"tab_orders":{"center_tabs|s":["*w:b\"","w:a"],"panel_tabs|s":["*z"]}}
    ;
    const state = try decode(arena.allocator(), fixture);
    const bytes = try encode(std.testing.allocator, &state);
    defer std.testing.allocator.free(bytes);
    const restored = try decode(arena.allocator(), bytes);
    const entries = restored.tab_orders.entries;
    try std.testing.expectEqual(2, entries.len);
    try std.testing.expectEqual(.center_tabs, entries[0].key.strip);
    try std.testing.expectEqualStrings("s", entries[0].key.session.bytes);
    try std.testing.expectEqual(2, entries[0].value.len);
    try std.testing.expectEqualStrings("b\"", entries[0].value[0].id.subagent.bytes);
    try std.testing.expect(entries[0].value[0].pinned);
    try std.testing.expectEqualStrings("a", entries[0].value[1].id.subagent.bytes);
    try std.testing.expect(!entries[0].value[1].pinned);
    try std.testing.expectEqualStrings("z", entries[1].value[0].id.panel.bytes);
}

test "GUI state open_sessions order survives encode and decode" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const state: State = .{ .open_sessions = &.{
        .{ .bytes = "/s/z" },
        .{ .bytes = "/s/a" },
        .{ .bytes = "/s/z" },
    } };
    const bytes = try encode(std.testing.allocator, &state);
    defer std.testing.allocator.free(bytes);
    const restored = try decode(arena.allocator(), bytes);
    try std.testing.expectEqual(2, restored.open_sessions.len);
    try std.testing.expectEqualStrings("/s/z", restored.open_sessions[0].bytes);
    try std.testing.expectEqualStrings("/s/a", restored.open_sessions[1].bytes);
}

test "GUI state enforces version, budget policy and file size" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try std.testing.expectError(error.InvalidState, decode(alloc, "{}"));
    try std.testing.expectError(error.UnsupportedVersion, decode(alloc, "{\"version\":2}"));
    const invalid_budget = "{\"version\":1,\"settings\":{\"subagents_budget\":{\"extra\":true}}}";
    try std.testing.expectError(error.InvalidState, decode(alloc, invalid_budget));
    const huge = try alloc.alloc(u8, MAX_BYTES + 1);
    @memset(huge, ' ');
    try std.testing.expectError(error.TooLarge, decode(alloc, huge));
    const state: State = .{ .settings = .{ .update_url = huge } };
    try std.testing.expectError(error.TooLarge, encode(std.testing.allocator, &state));
}

test "GUI state: settings modal size persists and validates bounds" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const saved_custom =
        \\{"version":1,"layout":{"settings_w":1180,"settings_h":820}}
    ;
    const custom = try decode(alloc, saved_custom);
    try std.testing.expectEqual(@as(f32, 1180), custom.layout.settings_w);
    try std.testing.expectEqual(@as(f32, 820), custom.layout.settings_h);

    const bytes = try encode(std.testing.allocator, &custom);
    defer std.testing.allocator.free(bytes);
    const roundtrip = try decode(alloc, bytes);
    try std.testing.expectEqual(@as(f32, 1180), roundtrip.layout.settings_w);
    try std.testing.expectEqual(@as(f32, 820), roundtrip.layout.settings_h);

    const bad =
        \\{"version":1,"layout":{"settings_w":10,"settings_h":99999}}
    ;
    const clamped = try decode(alloc, bad);
    try std.testing.expectEqual(@as(f32, 960), clamped.layout.settings_w);
    try std.testing.expectEqual(@as(f32, 720), clamped.layout.settings_h);
}
