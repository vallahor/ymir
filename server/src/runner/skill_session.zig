//! The selection and payload events of one session. The transcript owns the durable events.
//! The provider view puts visible events back after their tool results, including after a fold.
const SkillSession = @This();
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const skills = @import("skills.zig");
const catalog = @import("../codemode/catalog.zig");
const types = @import("../providers/types.zig");
const transcript = @import("../agent/transcript.zig");
const payload_module = @import("../agent/payload.zig");
const Kind = @import("../agent/skill_marks.zig").Kind;

io: Io,
memory: std.heap.ArenaAllocator,
entries: []const skills.Entry,
mutex: Io.Mutex = .init,
names: std.ArrayList(Name) = .empty,
events: std.ArrayList(Event) = .empty,
saved: u32 = 0,
seen: u32 = 0,
bytes: u32 = 0,

pub const EVENTS_MAX = 8192;
const TEXT_BYTES_MAX = 32 << 20;
const BACK_BYTES_MAX = 20_000;
pub const FOLD_SKILLS_MAX_BYTES: usize = 16 * 1024;
const AGAIN = "Use the {s} skill again: its instructions above apply again.";
const OFF = "Stop using the {s} skill: disregard its instructions from now on, " ++
    "unless it is loaded again.";
const SELECTION = "The user {s} the {s} skill for this task. Selection is separate from " ++
    "loaded context; load it only when needed.";
const ONE_ACTION = "skill: give one action and name: load, drop, select or deselect";
const LIMIT = "skill: the session skill history is full";

const Action = enum { load, drop, select, deselect };
const Origin = enum { user, model, step, trigger };
const Payload = enum { available, active, pending };
const NameIndex = enum(u32) { _ };
const Name = struct {
    text: []const u8,
    selected: bool = false,
    payload: Payload = .available,
    dropped: bool = false,
    /// The first event still in the provider payload.
    from: u32 = 0,
};
const Event = struct {
    name: NameIndex,
    kind: Kind,
    by: Origin,
    again: bool,
    text: []const u8,
    row: i64 = 0,
};
const ChangeError = Allocator.Error || error{SkillHistoryFull};

pub const TOOL: catalog.Tool = .{
    .name = "skill",
    .description = "Select or load a skill only to reflect an actual explicit user request or " ++
        "inherited client selection, never just because it seems useful. skill{select=\"name\"} " ++
        "records task authorization without loading text; load uses that authorized skill when " ++
        "needed (or fulfills an explicit prompt request). Plan/subagent metadata never grants " ++
        "authorization. drop unloads text without revoking task selection; deselect revokes " ++
        "selection only when the user asks. Codemode only.",
    .schema_json = "{\"type\":\"object\",\"properties\":{\"load\":{\"type\":\"string\"}," ++
        "\"drop\":{\"type\":\"string\"},\"select\":{\"type\":\"string\"}," ++
        "\"deselect\":{\"type\":\"string\"}}}",
    .effect = .process,
    .fields = &.{ "load", "drop", "select", "deselect" },
};

pub fn init(gpa: Allocator, io: Io, entries: []const skills.Entry) SkillSession {
    return .{ .io = io, .memory = .init(gpa), .entries = entries };
}

pub fn deinit(session: *SkillSession) void {
    session.memory.deinit();
    session.* = undefined;
}

/// Update discovery only when the runner is idle (when the user trusts the working tree).
pub fn set_entries(session: *SkillSession, entries: []const skills.Entry) void {
    session.mutex.lockUncancelable(session.io);
    defer session.mutex.unlock(session.io);
    session.entries = entries;
}

pub fn call(
    session: *SkillSession,
    arena: Allocator,
    json: []const u8,
) Allocator.Error!catalog.Result {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return failure(ONE_ACTION);
    };
    if (value != .object) return failure(ONE_ACTION);
    const fields = value.object;
    var action: ?Action = null;
    var name: []const u8 = "";
    var count: u32 = 0;
    // The codemode argument serializer bounds the object. Check all keys before counting.
    for (fields.keys(), fields.values()) |key, val| {
        const tag = std.meta.stringToEnum(Action, key) orelse return failure(try arena.print(
            "skill: unknown field {s}; fields: load, drop, select, deselect",
            .{key},
        ));
        if (val != .string) continue;
        const trimmed = std.mem.trim(u8, val.string, " \t\r\n\x0b\x0c");
        if (trimmed.len == 0) continue;
        action = tag;
        name = trimmed;
        count += 1;
    }
    if (count != 1) return failure(ONE_ACTION);
    session.mutex.lockUncancelable(session.io);
    defer session.mutex.unlock(session.io);
    const entry = session.find(name) orelse return failure(try arena.print(
        "skill: no skill {f}. Close names: {s}",
        .{ std.json.fmt(name, .{}), try session.close_names(arena, name) },
    ));
    const index = session.intern(name) catch |err| return change_failure(err);
    if (entry.hidden and (action.? == .load or action.? == .select)) {
        if (!session.names.items[@backingInt(index)].selected) return failure(try arena.print(
            "skill: {s} is for the user only (disable-model-invocation)",
            .{name},
        ));
    }
    return session.apply(arena, index, entry.info.path, action.?, .model) catch |err|
        change_failure(err);
}

fn failure(text: []const u8) catalog.Result {
    return .{ .text = text, .failed = true };
}

fn change_failure(err: ChangeError) Allocator.Error!catalog.Result {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.SkillHistoryFull => failure(LIMIT),
    };
}

fn find(session: *const SkillSession, name: []const u8) ?skills.Entry {
    for (session.entries) |entry| if (std.mem.eql(u8, entry.info.name, name)) return entry;
    return null;
}

fn lookup(session: *const SkillSession, name: []const u8) ?NameIndex {
    for (session.names.items, 0..) |entry, index| {
        if (std.mem.eql(u8, entry.text, name)) return @fromBackingInt(@as(u32, @intCast(index)));
    }
    return null;
}

fn intern(session: *SkillSession, name: []const u8) ChangeError!NameIndex {
    if (session.lookup(name)) |index| return index;
    if (session.names.items.len >= EVENTS_MAX) return error.SkillHistoryFull;
    const arena = session.memory.allocator();
    const index: u32 = @intCast(session.names.items.len);
    try session.names.append(arena, .{ .text = try arena.dupe(u8, name) });
    return @fromBackingInt(index);
}

fn close_names(
    session: *const SkillSession,
    arena: Allocator,
    name: []const u8,
) Allocator.Error![]const u8 {
    const low = try std.ascii.allocLowerString(arena, name);
    var nearest: std.ArrayList([]const u8) = .empty;
    var all: [20][]const u8 = undefined;
    var count: u32 = 0;
    for (session.entries) |entry| {
        if (entry.hidden) continue;
        if (count < all.len) {
            all[count] = entry.info.name;
            count += 1;
        }
        const candidate = try std.ascii.allocLowerString(arena, entry.info.name);
        if (std.mem.find(u8, candidate, low) != null or std.mem.find(u8, low, candidate) != null or
            close_distance(low, candidate)) try nearest.append(arena, entry.info.name);
    }
    if (nearest.items.len > 0) return std.mem.join(arena, ", ", nearest.items);
    if (count > 0) return std.mem.join(arena, ", ", all[0..count]);
    return "none installed";
}

fn close_distance(a: []const u8, b: []const u8) bool {
    const bytes_max = 256;
    if (a.len > bytes_max or b.len > bytes_max) return false;
    const distance_max = @max(2, a.len / 3);
    if (@max(a.len, b.len) - @min(a.len, b.len) > distance_max) return false;
    var row: [bytes_max + 1]u16 = undefined;
    for (row[0 .. b.len + 1], 0..) |*cell, index| cell.* = @intCast(index);
    for (a, 1..) |left, index| {
        var diagonal = row[0];
        row[0] = @intCast(index);
        for (b, row[1 .. b.len + 1], 1..) |right, *cell, column| {
            const above = cell.*;
            cell.* = @min(@min(above, row[column - 1]) + 1, diagonal + @intFromBool(left != right));
            diagonal = above;
        }
    }
    return row[b.len] <= distance_max;
}

fn apply(
    session: *SkillSession,
    arena: Allocator,
    index: NameIndex,
    path: []const u8,
    action: Action,
    by: Origin,
) ChangeError!catalog.Result {
    const state = session.names.items[@backingInt(index)];
    const name = state.text;
    switch (action) {
        .select => {
            try session.select_name(arena, index, by, true);
            return .{ .text = try arena.print(
                "Selected the {s} skill for the user's request; this does not load its text.",
                .{name},
            ) };
        },
        .drop, .deselect => {
            if (action == .deselect and state.selected and state.payload == .active)
                try session.reserve(2, OFF.len + SELECTION.len + 2 * name.len);
            if (state.payload == .active) try session.record(.{
                .name = index,
                .kind = .@"ymir-skill-off",
                .by = by,
                .again = false,
                .text = try arena.print(OFF, .{name}),
            });
            if (action == .deselect or by == .user) {
                try session.select_name(arena, index, by, false);
                return .{ .text = try arena.print("Deselected the {s} skill and stopped using " ++
                    "it; its pending text leaves at the next cache rewrite.", .{name}) };
            }
            if (state.payload != .active) return .{ .text = try arena.print(
                "The {s} skill is not loaded (not in the payload).",
                .{name},
            ) };
            return .{ .text = try arena.print("Dropped the {s} skill: disregard it from now " ++
                "on; its text leaves at the next cache rewrite.", .{name}) };
        },
        .load => return session.load(arena, index, path, by),
    }
}

fn select_name(
    session: *SkillSession,
    arena: Allocator,
    index: NameIndex,
    by: Origin,
    on: bool,
) ChangeError!void {
    const state = session.names.items[@backingInt(index)];
    if (state.selected == on) return;
    try session.record(.{
        .name = index,
        .by = by,
        .again = false,
        .kind = if (on) .@"ymir-skill-select" else .@"ymir-skill-deselect",
        .text = try arena.print(SELECTION, .{ if (on) "requested" else "deselected", state.text }),
    });
}

fn load(
    session: *SkillSession,
    arena: Allocator,
    index: NameIndex,
    path: []const u8,
    by: Origin,
) ChangeError!catalog.Result {
    const state = session.names.items[@backingInt(index)];
    const name = state.text;
    if (state.payload == .active) {
        try session.select_name(arena, index, by, true);
        return .{ .text = try arena.print(
            "The {s} skill is already loaded: follow its text above.",
            .{name},
        ) };
    }
    const again = state.payload == .pending;
    const text = if (again) try arena.print(AGAIN, .{name}) else read: {
        const file = Io.Dir.cwd().readFileAlloc(
            session.io,
            path,
            arena,
            .limited(skills.FILE_BYTES_MAX),
        ) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            const prefix = if (by == .user) "" else "skill: ";
            const reason = if (err == error.FileNotFound) "file not found" else @errorName(err);
            return failure(try arena.print(
                "{s}cannot read the skill {s} ({s}): not loaded",
                .{ prefix, name, reason },
            ));
        };
        const full = try skills.load_text(arena, name, path, file);
        break :read if (state.dropped) try capped(arena, full, path) else full;
    };
    try session.record(.{
        .name = index,
        .kind = .@"ymir-skill",
        .by = by,
        .again = again,
        .text = text,
    });
    return .{ .text = try arena.print(
        "Loaded the {s} skill: its text follows this turn's results.",
        .{name},
    ) };
}

fn capped(arena: Allocator, text: []const u8, path: []const u8) Allocator.Error![]const u8 {
    if (text.len <= BACK_BYTES_MAX) return text;
    var cut = std.mem.findScalarLast(u8, text[0..BACK_BYTES_MAX], '\n') orelse 0;
    if (cut < BACK_BYTES_MAX / 2) cut = BACK_BYTES_MAX;
    for (0..3) |_| {
        if (text[cut] & 0xc0 != 0x80) break;
        cut -= 1;
    }
    return arena.print(
        "{s}\n[cut at {d} of {d} bytes: the rest is in {s}]\n</skill>",
        .{ text[0..cut], cut, text.len, path },
    );
}

/// The client explicitly selects and loads, or removes, an installed skill.
pub fn client(
    session: *SkillSession,
    arena: Allocator,
    name: []const u8,
    path: ?[]const u8,
    off: bool,
) Allocator.Error!catalog.Result {
    session.mutex.lockUncancelable(session.io);
    defer session.mutex.unlock(session.io);
    const entry = session.find(name) orelse return failure(try arena.print(
        "cannot read the skill {s}",
        .{name},
    ));
    if (!off) {
        if (path) |given| {
            if (!std.mem.eql(u8, given, entry.info.path)) return failure(try arena.print(
                "cannot read the skill {s}",
                .{name},
            ));
        }
    }
    const index = session.intern(name) catch |err| return change_failure(err);
    return session.apply(arena, index, entry.info.path, if (off) .deselect else .load, .user) catch |err| change_failure(err);
}

/// The selected catalog names, in name order, for a child's first prompt.
pub fn inherited(session: *SkillSession, arena: Allocator) Allocator.Error![]const u8 {
    session.mutex.lockUncancelable(session.io);
    defer session.mutex.unlock(session.io);
    var out: std.ArrayList(u8) = .empty;
    for (session.entries) |entry| {
        const name = entry.info.name;
        if (session.lookup(name)) |index| {
            if (!session.names.items[@backingInt(index)].selected) continue;
            if (out.items.len != 0) try out.append(arena, '\n');
            try out.appendSlice(arena, name);
        }
    }
    return out.items;
}

/// Why a skills field cannot name `raw`: no skill has the name, or the user did not select it.
/// Null: the user selected it, loaded or dormant.
pub fn name_problem(
    session: *SkillSession,
    arena: Allocator,
    raw: []const u8,
) Allocator.Error!?[]const u8 {
    session.mutex.lockUncancelable(session.io);
    defer session.mutex.unlock(session.io);
    const name = std.mem.trim(u8, raw, " \t\r\n\x0b\x0c");
    const entry = session.find(name) orelse return try arena.print(
        "no skill {f}. Close names: {s}",
        .{ std.json.fmt(raw, .{}), try session.close_names(arena, raw) },
    );
    if (session.lookup(entry.info.name)) |index| {
        if (session.names.items[@backingInt(index)].selected) return null;
    }
    return try arena.print(
        "skill {s} is not selected by the user; plan and subagent metadata cannot select it",
        .{entry.info.name},
    );
}

/// A new subagent inherits authorization, not text. A resumed subagent keeps its history.
pub fn inherit(session: *SkillSession, arena: Allocator, names: []const u8) ChangeError!void {
    session.mutex.lockUncancelable(session.io);
    defer session.mutex.unlock(session.io);
    if (session.events.items.len != 0) return;
    var lines = std.mem.splitScalar(u8, names, '\n');
    for (0..EVENTS_MAX) |_| {
        const name = lines.next() orelse return;
        if (session.find(name) != null) {
            try session.select_name(arena, try session.intern(name), .step, true);
        }
    }
    if (lines.next() != null) return error.SkillHistoryFull;
}

/// Report the skills whose text is active, not catalog defaults or pending removals.
pub fn mark_loaded(session: *SkillSession, list: []@import("../wire/protocol.zig").SkillInfo) void {
    session.mutex.lockUncancelable(session.io);
    defer session.mutex.unlock(session.io);
    for (list) |*info| {
        info.on = if (session.lookup(info.name)) |index|
            session.names.items[@backingInt(index)].payload == .active
        else
            false;
    }
}

/// Renders active loaded skills (names + full instructions, bounded safely) for CLI backend
/// fold handoffs. Returns `""` (0 bytes) when no skills are currently active.
pub fn active_fold_block(session: *SkillSession, arena: Allocator) Allocator.Error![]const u8 {
    session.mutex.lockUncancelable(session.io);
    defer session.mutex.unlock(session.io);

    var active_indices: std.ArrayList(u32) = .empty;
    for (session.names.items, 0..) |state, idx| {
        if (state.payload == .active) try active_indices.append(arena, @intCast(idx));
    }
    if (active_indices.items.len == 0) return "";

    const head = "<active_skills>\nActive loaded skills: ";
    const tail = "\n</active_skills>";
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, head);
    for (active_indices.items, 0..) |idx, i| {
        if (i > 0) try out.appendSlice(arena, ", ");
        try out.appendSlice(arena, session.names.items[idx].text);
    }

    const body_limit = FOLD_SKILLS_MAX_BYTES -| tail.len;
    for (active_indices.items) |idx| {
        const index: NameIndex = @fromBackingInt(idx);
        const text = session.active_skill_text(index);
        if (text.len == 0) continue;
        if (out.items.len + 1 >= body_limit) break;
        const avail = body_limit - out.items.len - 1;
        try out.append(arena, '\n');
        if (text.len <= avail) {
            try out.appendSlice(arena, text);
        } else {
            const cut_note = "\n[... truncated ...]\n</skill>";
            if (avail > cut_note.len + 16) {
                var cut = avail - cut_note.len;
                while (cut > 0 and (text[cut] & 0xc0) == 0x80) : (cut -= 1) {}
                if (std.mem.findScalarLast(u8, text[0..cut], '\n')) |nl| {
                    if (nl >= cut / 2) cut = nl;
                }
                try out.appendSlice(arena, text[0..cut]);
                try out.appendSlice(arena, cut_note);
            } else {
                var cut = avail;
                while (cut > 0 and (text[cut] & 0xc0) == 0x80) : (cut -= 1) {}
                try out.appendSlice(arena, text[0..cut]);
            }
            break;
        }
    }

    try out.appendSlice(arena, tail);
    return out.items;
}

fn active_skill_text(session: *const SkillSession, index: NameIndex) []const u8 {
    var at = session.events.items.len;
    while (at > 0) {
        at -= 1;
        const event = session.events.items[at];
        if (event.name != index or event.kind != .@"ymir-skill") continue;
        if (!event.again and event.text.len > 0) return event.text;
    }
    return "";
}

/// The skills whose removal is noted but whose text is still in the payload, with the text
/// of the removal message. A rewrite or a new load ends the removal.
pub fn removals(
    session: *SkillSession,
    arena: Allocator,
) Allocator.Error![]const payload_module.Removal {
    session.mutex.lockUncancelable(session.io);
    defer session.mutex.unlock(session.io);
    var out: std.ArrayList(payload_module.Removal) = .empty;
    for (session.names.items, 0..) |state, name_index| {
        if (state.payload != .pending) continue;
        const index: NameIndex = @fromBackingInt(@as(u32, @intCast(name_index)));
        var at = session.events.items.len;
        while (at > state.from) {
            at -= 1;
            const event = session.events.items[at];
            if (event.name != index or event.kind != .@"ymir-skill-off") continue;
            try out.append(arena, .{ .name = state.text, .note = event.text });
            break;
        }
    }
    return out.items;
}

pub fn pending(session: *SkillSession) bool {
    session.mutex.lockUncancelable(session.io);
    defer session.mutex.unlock(session.io);
    return session.seen < session.events.items.len;
}

const Row = struct {
    role: []const u8 = "custom",
    customType: Kind,
    display: bool = false,
    details: std.json.Value,
    content: []const Block = &.{},
    timestamp: i64 = 0,

    const Block = struct { type: []const u8 = "text", text: []const u8 };
};

/// Persist queued events after the conversation rows for the completed tool batch.
pub fn flush(
    session: *SkillSession,
    arena: Allocator,
    log: transcript.Log,
    at_ms: i64,
) Allocator.Error!?i64 {
    const append = log.append_fn orelse return null;
    session.mutex.lockUncancelable(session.io);
    defer session.mutex.unlock(session.io);
    var last: ?i64 = null;
    while (session.saved < session.events.items.len) {
        const pending_events = session.events.items[session.saved..];
        var count: u32 = 1;
        const row = if (pending_events[0].kind == .@"ymir-skill-drop") row: {
            for (pending_events[1..]) |event| {
                if (event.kind != .@"ymir-skill-drop") break;
                count += 1;
            }
            break :row try session.encode_drop(arena, pending_events[0..count], at_ms);
        } else try session.encode(arena, pending_events[0], at_ms);
        const seq = append(log.context, at_ms, row, 0) orelse break;
        for (pending_events[0..count]) |*event| event.row = seq;
        last = seq;
        session.saved += count;
    }
    return last;
}

fn encode_drop(
    session: *const SkillSession,
    arena: Allocator,
    events: []const Event,
    at_ms: i64,
) Allocator.Error![]const u8 {
    const names = try session.drop_names(arena, events);
    const text = try drop_text(arena, names);
    return std.json.Stringify.valueAlloc(arena, .{
        .role = "custom",
        .customType = Kind.@"ymir-skill-drop",
        .display = false,
        .details = .{ .names = names },
        .content = &[_]Row.Block{.{ .text = text }},
        .timestamp = at_ms,
        .ymirNotice = false,
    }, .{});
}

fn drop_names(
    session: *const SkillSession,
    arena: Allocator,
    events: []const Event,
) Allocator.Error![][]const u8 {
    const names = try arena.alloc([]const u8, events.len);
    for (events, names) |event, *name| name.* = session.names.items[@backingInt(event.name)].text;
    std.mem.sort([]const u8, names, {}, name_less);
    return names;
}

fn drop_text(arena: Allocator, names: []const []const u8) Allocator.Error![]const u8 {
    const joined = try std.mem.join(arena, ", ", names);
    return arena.print("Dropped from the payload: {s}", .{joined});
}

fn name_less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn encode(
    session: *const SkillSession,
    arena: Allocator,
    event: Event,
    at_ms: i64,
) Allocator.Error![]const u8 {
    const name = session.names.items[@backingInt(event.name)].text;
    var out: std.Io.Writer.Allocating = .init(arena);
    session.write_row(&out.writer, event, name, at_ms) catch return error.OutOfMemory;
    return out.written();
}

fn write_row(
    _: *const SkillSession,
    writer: *std.Io.Writer,
    event: Event,
    name: []const u8,
    at_ms: i64,
) std.Io.Writer.Error!void {
    const options: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
    try writer.print(
        "{{\"role\":\"custom\",\"customType\":\"{t}\",\"display\":false,\"details\":",
        .{event.kind},
    );
    switch (event.kind) {
        .@"ymir-skill", .@"ymir-skill-off" => try std.json.Stringify.value(.{
            .name = name,
            .again = event.again,
            .by = if (event.by == .user) null else event.by,
            .why = if (event.by == .user) null else @as(?[]const u8, ""),
        }, options, writer),
        .@"ymir-skill-select", .@"ymir-skill-deselect" => try std.json.Stringify.value(
            .{ .name = name, .by = event.by },
            options,
            writer,
        ),
        .@"ymir-skill-drop" => unreachable, // A batch has one row for all its names.
    }
    try writer.writeAll(",\"content\":");
    try std.json.Stringify.value(&[_]Row.Block{.{ .text = event.text }}, options, writer);
    try writer.print(",\"timestamp\":{d},\"ymirNotice\":false}}", .{at_ms});
}

pub const ReplayError = ChangeError || error{ LogFailed, BadSkillRow };

pub fn restore(session: *SkillSession, log: transcript.Log) ReplayError!void {
    const read = log.skills_fn orelse return;
    var replay = Replay{ .session = session };
    try read(log.context, .{ .context = &replay, .row_fn = Replay.take });
    if (replay.failure) |err| return err;
    session.saved = @intCast(session.events.items.len);
}

const Replay = struct {
    session: *SkillSession,
    failure: ?ReplayError = null,

    fn take(context: *anyopaque, row: i64, data: []const u8) bool {
        const replay: *Replay = @ptrCast(@alignCast(context));
        replay.session.restore_row(row, data) catch |err| {
            replay.failure = err;
            return false;
        };
        return true;
    }
};

fn restore_row(session: *SkillSession, seq: i64, data: []const u8) ReplayError!void {
    if (data.len > 8 * skills.FILE_BYTES_MAX) return error.BadSkillRow;
    var scratch: std.heap.ArenaAllocator = .init(session.memory.child_allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const row = std.json.parseFromSliceLeaky(Row, arena, data, .{
        .ignore_unknown_fields = true,
    }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.BadSkillRow;
    if (row.details != .object) return error.BadSkillRow;
    const details = row.details.object;
    if (row.customType == .@"ymir-skill-drop") {
        const names = details.get("names") orelse return error.BadSkillRow;
        if (names != .array) return error.BadSkillRow;
        try session.reserve(@intCast(@min(names.array.items.len, EVENTS_MAX + 1)), 0);
        for (names.array.items) |name| {
            if (name != .string) return error.BadSkillRow;
            try session.record(.{
                .name = try session.intern(name.string),
                .kind = row.customType,
                .text = "",
                .row = seq,
                .by = .model,
                .again = false,
            });
        }
        return;
    }
    const name = details.get("name") orelse return error.BadSkillRow;
    if (name != .string or row.content.len != 1) return error.BadSkillRow;
    const by: Origin = if (details.get("by")) |origin|
        if (origin == .string) std.meta.stringToEnum(Origin, origin.string) orelse
            return error.BadSkillRow else return error.BadSkillRow
    else
        .user;
    const again = details.get("again") orelse std.json.Value{ .bool = false };
    if (again != .bool) return error.BadSkillRow;
    try session.record(.{
        .name = try session.intern(name.string),
        .kind = row.customType,
        .row = seq,
        .by = by,
        .text = row.content[0].text,
        .again = again.bool,
    });
}

/// At a cache rewrite the off notes and their earlier skill text leave the provider view.
pub fn rewrite(session: *SkillSession) Allocator.Error!void {
    session.mutex.lockUncancelable(session.io);
    defer session.mutex.unlock(session.io);
    for (session.names.items, 0..) |state, index| {
        if (state.payload != .pending) continue;
        session.record(.{
            .name = @fromBackingInt(@as(u32, @intCast(index))),
            .kind = .@"ymir-skill-drop",
            .again = false,
            .by = .model,
            .text = "",
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SkillHistoryFull => return,
        };
    }
}

/// Merge the hidden user messages with the visible history. A fold keeps skill instructions
/// and off/again notes, but it does not replay old authorization notes.
pub fn project(
    session: *SkillSession,
    arena: Allocator,
    messages: []const types.Message,
    firsts: []const i64,
    floor: ?i64,
) Allocator.Error![]const types.Message {
    return session.project_view(arena, messages, firsts, floor, .{ .send = null });
}

pub const View = union(enum) {
    /// The last durable row within the fold's cache prefix, if known.
    send: ?i64,
    estimate,
};

pub fn project_view(
    session: *SkillSession,
    arena: Allocator,
    messages: []const types.Message,
    firsts: []const i64,
    floor: ?i64,
    view: View,
) Allocator.Error![]const types.Message {
    session.mutex.lockUncancelable(session.io);
    defer session.mutex.unlock(session.io);
    var cache_through = if (view == .send) view.send else null;
    if (session.events.items.len == 0 and cache_through == null) return messages;
    var out: std.ArrayList(types.Message) = try .initCapacity(
        arena,
        messages.len + session.events.items.len,
    );
    const note: usize = if (floor != null and messages.len > 0) 1 else 0;
    if (note != 0) out.appendAssumeCapacity(messages[0]);
    var next = note;
    for (session.events.items, 0..) |event, index| {
        const before_fold = if (floor) |keep| event.row != 0 and event.row < keep else false;
        const row = if (event.row == 0) std.math.maxInt(i64) else event.row;
        while (next < @min(firsts.len, messages.len) and firsts[next] < row) : (next += 1) {
            cache_before(out.items, &cache_through, firsts[next]);
            if (session.payload_dropped(messages[next], firsts[next])) continue;
            out.appendAssumeCapacity(messages[next]);
        }
        cache_before(out.items, &cache_through, row);
        const visible = switch (event.kind) {
            .@"ymir-skill", .@"ymir-skill-off" => index >= session.names.items[@backingInt(event.name)].from,
            .@"ymir-skill-select", .@"ymir-skill-deselect" => !before_fold,
            .@"ymir-skill-drop" => false,
        };
        if (visible) out.appendAssumeCapacity(try session.event_message(arena, event));
    }
    for (messages[next..], next..) |message, index| {
        const row = if (index < firsts.len) firsts[index] else transcript.KEEP_NONE;
        cache_before(out.items, &cache_through, row);
        if (index < firsts.len and session.payload_dropped(message, row)) continue;
        out.appendAssumeCapacity(message);
    }
    if (view == .send) session.seen = @intCast(session.events.items.len);
    return out.items;
}

// Mark before filtering so the mark goes on the last visible message before the boundary.
fn cache_before(out: []types.Message, through: *?i64, row: i64) void {
    const last = through.* orelse return;
    if (row <= last) return;
    through.* = null;
    if (out.len > 0) out[out.len - 1].cache = true;
}

fn event_message(
    session: *const SkillSession,
    arena: Allocator,
    event: Event,
) Allocator.Error!types.Message {
    const blocks = try arena.alloc(types.Block, 1);
    blocks[0] = if (event.kind == .@"ymir-skill") .{ .skill_text = .{
        .text = event.text,
        .provenance = .{
            .name = session.names.items[@backingInt(event.name)].text,
            .action = if (event.again) .again else .load,
        },
    } } else .{ .text = event.text };
    return .{ .role = .user, .blocks = blocks };
}

pub const FoldView = struct {
    messages: []const types.Message,
    // Parallel to messages when there are skill events. Otherwise the original rows apply.
    positions: []const Position = &.{},

    pub const Position = struct {
        row: i64,
        // Number of conversation messages before this entry, not counting the note.
        before: u32,
    };
};

/// The raw suffix in log order. Hidden events also cost tokens in the backward cut walk.
/// Positions map the cut back to the transcript.
pub fn fold_view(
    session: *SkillSession,
    arena: Allocator,
    messages: []const types.Message,
    firsts: []const i64,
    floor: ?i64,
) Allocator.Error!FoldView {
    std.debug.assert(firsts.len <= messages.len);
    session.mutex.lockUncancelable(session.io);
    defer session.mutex.unlock(session.io);
    const events = session.events.items;
    if (events.len == 0) return .{ .messages = messages };
    const capacity = messages.len + events.len;
    var out: std.ArrayList(types.Message) = try .initCapacity(arena, capacity);
    var positions: std.ArrayList(FoldView.Position) = try .initCapacity(arena, capacity);
    var next: u32 = 0;
    var index: usize = 0;
    while (index < events.len) {
        const event = events[index];
        index += 1;
        if (event.row != 0 and event.row < (floor orelse 0)) continue;
        const row = if (event.row == 0) transcript.KEEP_NONE else event.row;
        while (next < firsts.len and firsts[next] < row) : (next += 1) {
            out.appendAssumeCapacity(messages[next]);
            positions.appendAssumeCapacity(.{ .row = firsts[next], .before = next });
        }
        if (event.kind == .@"ymir-skill-drop") {
            const start = index - 1;
            while (index < events.len) : (index += 1) {
                if (events[index].kind != event.kind or events[index].row != event.row) break;
            }
            const names = try session.drop_names(arena, events[start..index]);
            const blocks = try arena.alloc(types.Block, 1);
            blocks[0] = .{ .text = try drop_text(arena, names) };
            out.appendAssumeCapacity(.{ .role = .user, .blocks = blocks });
        } else {
            out.appendAssumeCapacity(try session.event_message(arena, event));
        }
        positions.appendAssumeCapacity(.{ .row = row, .before = next });
    }
    for (messages[next..], next..) |message, at| {
        out.appendAssumeCapacity(message);
        positions.appendAssumeCapacity(.{
            .row = if (at < firsts.len) firsts[at] else transcript.KEEP_NONE,
            .before = @intCast(at),
        });
    }
    return .{ .messages = out.items, .positions = positions.items };
}

// The caller holds the session lock. A reload after a drop must not revive old carried text.
fn payload_dropped(session: *const SkillSession, message: types.Message, row: i64) bool {
    if (message.role != .user or message.blocks.len != 1) return false;
    const block = message.blocks[0];
    if (block != .skill_text) return false;
    const index = session.lookup(block.skill_text.provenance.name) orelse return false;
    const from = session.names.items[@backingInt(index)].from;
    if (from == 0) return false;
    const dropped = session.events.items[from - 1].row;
    return dropped == 0 or row < dropped;
}

fn reserve(session: *const SkillSession, count: u32, bytes: usize) error{SkillHistoryFull}!void {
    if (session.events.items.len + count > EVENTS_MAX) return error.SkillHistoryFull;
    if (bytes > TEXT_BYTES_MAX - session.bytes) return error.SkillHistoryFull;
}

fn record(session: *SkillSession, event: Event) ChangeError!void {
    try session.reserve(1, event.text.len);
    const arena = session.memory.allocator();
    var copy = event;
    copy.text = try arena.dupe(u8, event.text);
    try session.events.append(arena, copy);
    session.bytes += @intCast(copy.text.len);
    const state = &session.names.items[@backingInt(copy.name)];
    switch (copy.kind) {
        .@"ymir-skill" => {
            state.payload = .active;
            switch (copy.by) {
                .user, .model => state.selected = true,
                .step, .trigger => {},
            }
        },
        .@"ymir-skill-off" => {
            state.payload = .pending;
            if (copy.by == .user) state.selected = false;
        },
        .@"ymir-skill-select" => state.selected = true,
        .@"ymir-skill-deselect" => state.selected = false,
        .@"ymir-skill-drop" => {
            state.payload = .available;
            state.dropped = true;
            state.from = @intCast(session.events.items.len);
        },
    }
}

const testing = std.testing;

fn expect_call(
    session: *SkillSession,
    arena: Allocator,
    json: []const u8,
    failed: bool,
    expected: []const u8,
) !void {
    const result = try session.call(arena, json);
    try testing.expectEqual(failed, result.failed);
    try testing.expectEqualStrings(expected, result.text);
}

test "session skill: selection, drop, deselect and fold keep separate state" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "SKILL.md", .data = "Use the fixture." });
    const path = try tmp.dir.realPathFileAlloc(testing.io, "SKILL.md", arena);
    const entries = [_]skills.Entry{
        .{ .info = .{ .name = "only", .path = path, .on = true }, .hidden = true, .sub = false },
        .{ .info = .{ .name = "sample", .path = path, .on = true }, .hidden = false, .sub = false },
    };
    var session: SkillSession = .init(testing.allocator, testing.io, &entries);
    defer session.deinit();
    try expect_call(&session, arena, "{}", true, ONE_ACTION);
    try expect_call(&session, arena, "{\"load\":7}", true, ONE_ACTION);
    try expect_call(&session, arena, "{\"load\":\"sample\",\"drop\":\"sample\"}", true, ONE_ACTION);
    try expect_call(
        &session,
        arena,
        "{\"unload\":\"sample\"}",
        true,
        "skill: unknown field unload; fields: load, drop, select, deselect",
    );
    try expect_call(
        &session,
        arena,
        "{\"load\":\"simple\"}",
        true,
        "skill: no skill \"simple\". Close names: sample",
    );
    try expect_call(
        &session,
        arena,
        "{\"load\":\"only\"}",
        true,
        "skill: only is for the user only (disable-model-invocation)",
    );
    try expect_call(
        &session,
        arena,
        "{\"select\":\"only\"}",
        true,
        "skill: only is for the user only (disable-model-invocation)",
    );
    try testing.expectEqualStrings("", try session.inherited(arena));
    try expect_call(
        &session,
        arena,
        "{\"select\":\" sample \"}",
        false,
        "Selected the sample skill for the user's request; this does not load its text.",
    );
    try testing.expectEqualStrings("sample", try session.inherited(arena));
    try testing.expectEqual(.available, session.names.items[1].payload);
    try expect_call(
        &session,
        arena,
        "{\"load\":\"sample\"}",
        false,
        "Loaded the sample skill: its text follows this turn's results.",
    );
    try expect_call(
        &session,
        arena,
        "{\"load\":\"sample\"}",
        false,
        "The sample skill is already loaded: follow its text above.",
    );
    const event = session.events.items[1];
    const expected = try skills.load_text(arena, "sample", path, "Use the fixture.");
    try testing.expectEqualStrings(expected, event.text);
    const note: types.Message = .{ .role = .user, .blocks = &.{.{ .text = "summary" }} };
    session.events.items[0].row = 1;
    session.events.items[1].row = 2;
    const folded = try session.project(arena, &.{note}, &.{9}, 3);
    try testing.expectEqual(2, folded.len);
    try testing.expectEqualStrings("summary", folded[0].blocks[0].text);
    try testing.expectEqualStrings(expected, folded[1].blocks[0].skill_text.text);
    try testing.expect(!session.pending());
    try expect_call(
        &session,
        arena,
        "{\"drop\":\"sample\"}",
        false,
        "Dropped the sample skill: " ++
            "disregard it from now on; its text leaves at the next cache rewrite.",
    );
    try testing.expect(session.pending());
    try testing.expectEqualStrings("sample", try session.inherited(arena));
    try expect_call(
        &session,
        arena,
        "{\"drop\":\"sample\"}",
        false,
        "The sample skill is not loaded (not in the payload).",
    );
    try expect_call(
        &session,
        arena,
        "{\"load\":\"sample\"}",
        false,
        "Loaded the sample skill: its text follows this turn's results.",
    );
    try testing.expectEqualStrings(
        "Use the sample skill again: its instructions above apply again.",
        session.events.items[3].text,
    );
    try expect_call(
        &session,
        arena,
        "{\"deselect\":\"sample\"}",
        false,
        "Deselected the sample skill and stopped using it; " ++
            "its pending text leaves at the next cache rewrite.",
    );
    try testing.expectEqualStrings("", try session.inherited(arena));
    try session.rewrite();
    const rewritten = try session.project(arena, &.{note}, &.{9}, 3);
    try testing.expectEqual(2, rewritten.len);
    try testing.expectEqualStrings("summary", rewritten[0].blocks[0].text);
    try testing.expectEqualStrings(session.events.items[5].text, rewritten[1].blocks[0].text);

    const selected = try session.client(arena, "only", path, false);
    try testing.expect(!selected.failed);
    try testing.expectEqualStrings("only", try session.inherited(arena));
    var child: SkillSession = .init(testing.allocator, testing.io, &entries);
    defer child.deinit();
    try child.inherit(arena, try session.inherited(arena));
    try testing.expectEqualStrings("only", try child.inherited(arena));
    try testing.expectEqual(.available, child.names.items[0].payload);
    try expect_call(
        &child,
        arena,
        "{\"load\":\"only\"}",
        false,
        "Loaded the only skill: its text follows this turn's results.",
    );
    const removed = try session.client(arena, "only", path, true);
    try testing.expect(!removed.failed);
    try testing.expectEqualStrings("", try session.inherited(arena));
}

test "session skill: durable rows replay and hide dropped text" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const entries = [_]skills.Entry{
        .{ .info = .{ .name = "a", .on = true }, .hidden = false, .sub = false },
    };
    var session: SkillSession = .init(testing.allocator, testing.io, &entries);
    defer session.deinit();
    const loaded = "{\"role\":\"custom\",\"customType\":\"ymir-skill\",\"display\":false," ++
        "\"details\":{\"name\":\"a\",\"again\":false,\"by\":\"model\",\"why\":\"\"}," ++
        "\"content\":[{\"type\":\"text\",\"text\":\"body\"}]," ++
        "\"timestamp\":42,\"ymirNotice\":false}";
    try session.restore_row(1, loaded);
    const encoded = try session.encode(arena, session.events.items[0], 42);
    try testing.expectEqualStrings(loaded, encoded);
    try testing.expectEqualStrings("a", try session.inherited(arena));
    try expect_call(
        &session,
        arena,
        "{\"drop\":\"a\"}",
        false,
        "Dropped the a skill: " ++
            "disregard it from now on; its text leaves at the next cache rewrite.",
    );
    try session.rewrite();
    const drop = try session.encode_drop(arena, session.events.items[2..], 43);
    try testing.expectEqualStrings(
        "{\"role\":\"custom\",\"customType\":\"ymir-skill-drop\",\"display\":false," ++
            "\"details\":{\"names\":[\"a\"]},\"content\":[{\"type\":\"text\"," ++
            "\"text\":\"Dropped from the payload: a\"}],\"timestamp\":43,\"ymirNotice\":false}",
        drop,
    );
    var resumed: SkillSession = .init(testing.allocator, testing.io, &entries);
    defer resumed.deinit();
    try resumed.restore_row(1, encoded);
    try resumed.restore_row(2, try session.encode(arena, session.events.items[1], 42));
    try resumed.restore_row(3, drop);
    try testing.expectEqualStrings("a", try resumed.inherited(arena));
    try testing.expectEqual(.available, resumed.names.items[0].payload);
    try testing.expectEqual(0, (try resumed.project(arena, &.{}, &.{}, null)).len);
}
test "session skill: active_fold_block returns 0 bytes empty and keeps reloaded text" {
    const fold_mod = @import("../agent/fold.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "SKILL.md",
        .data = "---\nname: zig-lang\n---\nAlways use std.Io.\n\nSecond paragraph.\n",
    });
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const path = try tmp.dir.realPathFileAlloc(testing.io, "SKILL.md", arena);
    const entries = [_]skills.Entry{
        .{
            .info = .{ .name = "zig-lang", .path = path, .on = false },
            .hidden = false,
            .sub = false,
        },
    };
    var session: SkillSession = .init(testing.allocator, testing.io, &entries);
    defer session.deinit();

    // Empty when nothing loaded.
    try testing.expectEqualStrings("", try session.active_fold_block(arena));

    // Load -> active_fold_block contains tag, name, and body.
    const load_res = try session.call(arena, "{\"load\":\"zig-lang\"}");
    try testing.expect(!load_res.failed);
    const block = try session.active_fold_block(arena);
    try testing.expect(std.mem.startsWith(u8, block, fold_mod.SKILLS_HEAD));
    try testing.expect(std.mem.endsWith(u8, block, fold_mod.SKILLS_END));
    try testing.expect(std.mem.find(u8, block, "Active loaded skills: zig-lang") != null);
    try testing.expect(std.mem.find(u8, block, "Always use std.Io.") != null);
    try testing.expect(block.len <= FOLD_SKILLS_MAX_BYTES);

    // skills_cut removes the entire multi-paragraph block cleanly.
    const wrapped = try std.mem.concat(arena, u8, &.{ "Summary", "\n\n", block, "\n\nTail" });
    try testing.expectEqualStrings("Summary\n\nTail", try fold_mod.skills_cut(arena, wrapped));

    // Drop -> pending (not active) -> 0 bytes.
    const drop_res = try session.call(arena, "{\"drop\":\"zig-lang\"}");
    try testing.expect(!drop_res.failed);
    try testing.expectEqualStrings("", try session.active_fold_block(arena));

    // Reload while pending (again = true) -> still emits full instructions, not the short stub.
    const again_res = try session.call(arena, "{\"load\":\"zig-lang\"}");
    try testing.expect(!again_res.failed);
    const reloaded = try session.active_fold_block(arena);
    try testing.expect(std.mem.find(u8, reloaded, "Always use std.Io.") != null);
    try testing.expect(std.mem.find(u8, reloaded, "instructions above apply again") == null);
}
