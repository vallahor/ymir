//! The language table: what the server knows per language (extensions and file names, project
//! markers, comment syntax, lint entries, test and check commands, tools,
//! skill words and the icon). The built-in list is `languages.json`; the `languages` value of each
//! settings layer merges over it, lowest layer first. The table is part of a settings snapshot,
//! so every load (runner start, a reload) builds it from the layers: a user language stays, and
//! the same files give the same table.

const std = @import("std");
const assert = std.debug.assert;
const table = @import("table.zig");
const layers = @import("layers.zig");
const Document = @import("../wire/document.zig");
const Index = Document.Index;

const Layer = table.Layer;
const Member = layers.Member;

/// The built-in list: a valid `languages` value.
pub const DEFAULT_JSON = @embedFile("languages.json");
pub const KEY = "languages";
/// The most fields an entry keeps: one per known field name.
const FIELDS_MAX: u32 = 24;
/// The most entries of a table: the built-in list and a full value of each layer.
pub const ENTRIES_MAX: u32 = 256 + 4 * layers.LANGUAGE_ENTRIES_MAX;

/// One language: its id and its other fields in the order they were first given, each value as
/// compact JSON text.
pub const Entry = struct {
    id: []const u8,
    fields: []const Member,

    pub fn get(entry: *const Entry, name: []const u8) ?[]const u8 {
        for (entry.fields) |field| {
            if (std.mem.eql(u8, field.key, name)) return field.value;
        }
        return null;
    }
};

pub const Table = struct {
    entries: []const Entry = &.{},

    /// The position of the language `id`.
    pub fn find(languages: *const Table, id: []const u8) ?u32 {
        for (languages.entries, 0..) |entry, position| {
            if (std.mem.eql(u8, entry.id, id)) return @intCast(position);
        }
        return null;
    }

    /// The same languages in the same order, with the same fields and values.
    pub fn equal(a: *const Table, b: *const Table) bool {
        if (a.entries.len != b.entries.len) return false;
        for (a.entries, b.entries) |x, y| {
            if (!std.mem.eql(u8, x.id, y.id)) return false;
            if (x.fields.len != y.fields.len) return false;
            for (x.fields, y.fields) |f, g| {
                if (!std.mem.eql(u8, f.key, g.key) or !std.mem.eql(u8, f.value, g.value))
                    return false;
            }
        }
        return true;
    }
};

/// The valid `languages` values of the layers, lowest first; a value that is not valid is
/// skipped (the settings files name it). Views into `stack`.
pub const Texts = struct {
    items: [4][]const u8 = undefined,
    len: u32 = 0,

    pub fn slice(texts: *const Texts) []const []const u8 {
        return texts.items[0..texts.len];
    }
};

pub fn texts_of(gpa: std.mem.Allocator, stack: *const layers.Stack) std.mem.Allocator.Error!Texts {
    const setting = table.find(KEY).?;
    var out: Texts = .{};
    for ([_]Layer{ .global, .project_shared, .project, .session }) |layer| {
        const text = stack.get(layer).get(KEY) orelse continue;
        if (!setting.layers.contains(layer)) continue;
        if (!try layers.valid(gpa, setting, text)) continue;
        out.items[out.len] = text;
        out.len += 1;
    }
    return out;
}

/// The table of a settings stack: the built-in list with each layer's valid value merged over it.
pub fn of_stack(
    arena: std.mem.Allocator,
    stack: *const layers.Stack,
) std.mem.Allocator.Error!Table {
    const texts = try texts_of(arena, stack);
    return merge(arena, texts.slice());
}

const Building = struct {
    id: []const u8,
    fields: std.ArrayList(Member),
};

/// The built-in list with each of `texts` (valid `languages` values, lowest layer first) merged
/// over it: an entry with a known id replaces the fields it gives in place (null removes a
/// field), `"remove": true` removes the id, and a new id goes before the built-in entries, after
/// the new ids of the layers below. Strings live in `arena`.
pub fn merge(arena: std.mem.Allocator, texts: []const []const u8) std.mem.Allocator.Error!Table {
    var list: std.ArrayList(Building) = .empty;
    _ = try apply(arena, &list, DEFAULT_JSON, 0);
    var at: u32 = 0;
    for (texts) |text| at = try apply(arena, &list, text, at);
    const entries = try arena.alloc(Entry, list.items.len);
    for (list.items, entries) |*building, *entry| {
        entry.* = .{ .id = building.id, .fields = try building.fields.toOwnedSlice(arena) };
    }
    return .{ .entries = entries };
}

/// Merges one value over `list`; new ids go at `at`. Returns where the next new id goes.
fn apply(
    arena: std.mem.Allocator,
    list: *std.ArrayList(Building),
    text: []const u8,
    at_start: u32,
) std.mem.Allocator.Error!u32 {
    var document = Document.parse(arena, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // The callers pass valid values only.
        else => unreachable,
    };
    const root: Index = .root;
    assert(document.tag(root) == .array);
    var at = at_start;
    for (0..document.len(root)) |position| {
        const object = document.element(root, @intCast(position));
        const id = document.string(document.find(object, "id").?);
        var found: ?usize = null;
        for (list.items, 0..) |entry, index| {
            if (std.mem.eql(u8, entry.id, id)) found = index;
        }
        const remove = if (document.find(object, "remove")) |flag|
            document.tag(flag) == .true
        else
            false;
        if (remove) {
            if (found) |index| {
                _ = list.orderedRemove(index);
                if (index < at) at -= 1;
            }
            continue;
        }
        var entry: Building = if (found) |index|
            list.items[index]
        else
            .{ .id = try arena.dupe(u8, id), .fields = .empty };
        for (0..document.len(object)) |field| {
            const member = document.member(object, @intCast(field));
            const name = std.meta.stringToEnum(layers.LanguageField, member.name);
            if (name) |known| switch (known) {
                .id, .remove => continue,
                else => {},
            };
            try set_field(arena, &entry.fields, &document, member);
        }
        if (found) |index| {
            list.items[index] = entry;
        } else {
            assert(list.items.len < ENTRIES_MAX);
            try list.insert(arena, at, entry);
            at += 1;
        }
    }
    return at;
}

/// Sets the field to the member's value, or removes it when the value is null.
fn set_field(
    arena: std.mem.Allocator,
    fields: *std.ArrayList(Member),
    document: *const Document,
    member: Document.Member,
) std.mem.Allocator.Error!void {
    var found: ?usize = null;
    for (fields.items, 0..) |field, index| {
        if (std.mem.eql(u8, field.key, member.name)) found = index;
    }
    if (document.tag(member.value) == .null) {
        if (found) |index| _ = fields.orderedRemove(index);
        return;
    }
    var text: std.Io.Writer.Allocating = .init(arena);
    document.encode(&text.writer, member.value) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        // A parsed document is finite and within the depth limit.
        error.TooDeep, error.NonFiniteFloat => unreachable,
    };
    if (found) |index| {
        fields.items[index].value = text.written();
        return;
    }
    // A valid entry names only known fields, each at most once here.
    assert(fields.items.len < FIELDS_MAX);
    try fields.append(arena, .{ .key = try arena.dupe(u8, member.name), .value = text.written() });
}

const testing = std.testing;

test "settings languages: the built-in list is a valid value" {
    try testing.expect(try layers.valid(testing.allocator, table.find(KEY).?, DEFAULT_JSON));
}

test "settings languages: the default list, a new id first, an override, remove and a null field" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const default = try merge(arena, &.{});
    try testing.expectEqualStrings("go", default.entries[0].id);
    try testing.expectEqualStrings(
        "{\"run\":[\"go\",\"test\",\"{args}\"],\"args\":[\"./...\"]," ++
            "\"filter\":\"-run={name}\",\"format\":\"gotest\"}",
        default.entries[0].get("test").?,
    );
    const rust = default.find("rust").?;

    var stack = layers.empty_stack();
    stack.set(.global, .{ .members = &.{.{ .key = KEY, .value = "[{\"id\":\"zq\"," ++
        "\"extensions\":[\".zq\"],\"comment\":\";\"},{\"id\":\"go\",\"test\":{\"run\":[\"go\"," ++
        "\"test\",\"-race\",\"{args}\"],\"format\":\"gotest\"}}]" }} });
    stack.set(.project, .{ .members = &.{.{
        .key = KEY,
        .value = "[{\"id\":\"rust\",\"remove\":true},{\"id\":\"go\",\"icon\":null}]",
    }} });
    stack.set(
        .session,
        .{ .members = &.{.{ .key = KEY, .value = "[{\"id\":\"x\",\"extensions\":[\"noext\"]}]" }} },
    );
    const got = try of_stack(arena, &stack);
    // A new id goes first, with its fields.
    try testing.expectEqualStrings("zq", got.entries[0].id);
    try testing.expectEqualStrings("\";\"", got.entries[0].get("comment").?);
    // An override replaces only the fields it gives.
    try testing.expectEqualStrings("go", got.entries[1].id);
    try testing.expectEqualStrings(
        "{\"run\":[\"go\",\"test\",\"-race\",\"{args}\"],\"format\":\"gotest\"}",
        got.entries[1].get("test").?,
    );
    try testing.expectEqualStrings("[\".go\"]", got.entries[1].get("extensions").?);
    // A null field is gone.
    try testing.expectEqual(@as(?[]const u8, null), got.entries[1].get("icon"));
    // remove takes the id out.
    try testing.expectEqual(@as(?u32, null), got.find("rust"));
    try testing.expect(rust > 0);
    // A value that is not valid (the session's) is skipped.
    try testing.expectEqual(@as(?u32, null), got.find("x"));
    try testing.expectEqual(@as(u32, 2), (try texts_of(arena, &stack)).len);
    try testing.expectEqual(default.entries.len, got.entries.len);
}

test "settings languages: the same layers give an equal table" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stack = layers.empty_stack();
    stack.set(
        .global,
        .{ .members = &.{.{ .key = KEY, .value = "[{\"id\":\"zq\",\"extensions\":[\".zq\"]}]" }} },
    );
    const a = try of_stack(arena, &stack);
    const b = try of_stack(arena, &stack);
    try testing.expect(a.equal(&b));
    const default = try merge(arena, &.{});
    try testing.expect(!a.equal(&default));
}
