//! Builds the ordered checker list from the language table and checks.json layers.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Io = std.Io;
const languages = @import("../settings/languages.zig");
const json5 = @import("../settings/json5.zig");
const star_match = @import("../platform/glob.zig").star_match;

const CHECKERS_MAX = 512;
pub const Per = enum { dir, root, file };
pub const Checker = struct {
    id: []const u8,
    enabled: bool = true,
    include: std.ArrayList([]const u8) = .empty,
    markers: []const []const u8 = &.{},
    run: []const []const u8 = &.{},
    format: []const []const u8 = &.{},
    format_stdin: bool = false,
    format_on: bool = false,
    per: Per = .dir,
    available: ?bool = null,

    pub fn matches(checker: *const Checker, path: []const u8) bool {
        const name = std.fs.path.basename(path);
        for (checker.include.items) |pattern| {
            if (star_match(pattern, name)) return true;
        }
        return false;
    }
};

pub fn load(arena: Allocator, io: Io, table: *const languages.Table, files: []const []const u8) Allocator.Error![]Checker {
    var checkers: std.ArrayList(Checker) = .empty;
    for (table.entries) |entry| {
        const lint = entry.get("lint") orelse continue;
        const value = try parse(arena, lint) orelse continue;
        const id = field(value, "id");
        if (id.len == 0) continue;
        const checker = try slot(arena, &checkers, id) orelse break;
        for ([_][]const u8{ "extensions", "files" }) |key| {
            const raw = entry.get(key) orelse continue;
            const items = try strings(arena, try parse(arena, raw) orelse .null);
            for (items) |item| try checker.include.append(arena, if (std.mem.eql(u8, key, "extensions"))
                try arena.print("*{s}", .{item})
            else
                item);
        }
        try apply(arena, checker, value);
    }
    for (files) |file| {
        if (file.len == 0) continue;
        const data = Io.Dir.cwd().readFileAlloc(io, file, arena, .limited(json5.BYTES_MAX_DEFAULT)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        const value = try parse(arena, data) orelse continue;
        for (array(member(value, "checks"))) |item| {
            const id = field(item, "id");
            if (id.len == 0) continue;
            const checker = try slot(arena, &checkers, id) orelse break;
            try apply(arena, checker, item);
        }
    }
    return checkers.items;
}

fn parse(arena: Allocator, text: []const u8) Allocator.Error!?Value {
    return json5.parse(arena, text, .{}, null) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

fn slot(arena: Allocator, checkers: *std.ArrayList(Checker), id: []const u8) Allocator.Error!?*Checker {
    for (checkers.items) |*checker| {
        if (std.mem.eql(u8, id, checker.id)) return checker;
    }
    if (checkers.items.len == CHECKERS_MAX) return null;
    const next = try checkers.addOne(arena);
    next.* = .{ .id = id };
    return next;
}

fn apply(arena: Allocator, checker: *Checker, value: Value) Allocator.Error!void {
    if (value != .object) return;
    if (value.object.get("enabled")) |enabled| {
        if (enabled == .bool) checker.enabled = enabled.bool;
    }
    if (value.object.get("include")) |include| {
        checker.include.clearRetainingCapacity();
        try checker.include.appendSlice(arena, try strings(arena, include));
    }
    if (value.object.get("markers")) |markers| checker.markers = try strings(arena, markers);
    if (member(value, "run") == .array) checker.run = try strings(arena, member(value, "run"));
    if (member(value, "format") == .array) checker.format = try strings(arena, member(value, "format"));
    if (member(value, "format_stdin") == .bool) checker.format_stdin = member(value, "format_stdin").bool;
    if (member(value, "format_on") == .bool) checker.format_on = member(value, "format_on").bool;
    checker.per = std.meta.stringToEnum(Per, field(value, "per")) orelse checker.per;
}

fn member(value: Value, key: []const u8) Value {
    return if (value == .object) value.object.get(key) orelse .null else .null;
}

fn field(value: Value, key: []const u8) []const u8 {
    const item = member(value, key);
    return if (item == .string) item.string else "";
}

fn array(value: Value) []const Value {
    return if (value == .array) value.array.items else &.{};
}

fn strings(arena: Allocator, value: Value) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (array(value)) |item| {
        if (item == .string) try out.append(arena, item.string);
    }
    return out.items;
}

pub fn fill(arena: Allocator, words: []const []const u8, paths: []const []const u8, dir: []const u8, root: []const u8) Allocator.Error![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    for (words) |word| {
        if (std.mem.eql(u8, word, "{files}")) {
            try argv.appendSlice(arena, paths);
            continue;
        }
        var expanded = word;
        if (paths.len > 0) expanded = try replace(arena, expanded, "{file}", paths[0]);
        expanded = try replace(arena, expanded, "{dir}", dir);
        expanded = try replace(arena, expanded, "{root}", root);
        try argv.append(arena, expanded);
    }
    return argv.items;
}

fn replace(arena: Allocator, text: []const u8, token: []const u8, value: []const u8) Allocator.Error![]const u8 {
    if (std.mem.find(u8, text, token) == null) return text;
    return std.mem.replaceOwned(u8, arena, text, token, value);
}
