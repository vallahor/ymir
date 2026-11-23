//! The project's own hints for a call: the `hints` of `<root>/.ymir/notes.json`, committed with the
//! repo. A hint with `match` joins a failed call whose text holds it; a hint with `command` joins
//! a bash call whose command holds it, failed or not. The file is read on each use: it is small,
//! and an edit applies at once.
const std = @import("std");
const Allocator = std.mem.Allocator;
const notes = @import("../agent/notes.zig");
const catalog = @import("catalog.zig");

pub const FILE = ".ymir/notes.json";
const BYTES_MAX = 1024 * 1024;

pub const Hint = struct {
    /// A part of the failed call's text; "" with a `command`.
    match: []const u8 = "",
    hint: []const u8,
    /// "": any call; else the call's name (bash, codemode, ...).
    tool: []const u8 = "",
    /// A part of a bash call's command: the hint joins that call, failed or not.
    command: []const u8 = "",
};

/// The hints of `<root>/.ymir/notes.json`, in `arena`. No root, no file, a file that is not a
/// JSON object or no `hints` array: none. An entry without a hint, without a match or a
/// command, or with a tool or command that is not a string is skipped.
pub fn load(arena: Allocator, io: std.Io, root: []const u8) Allocator.Error![]const Hint {
    const object = try read_object(arena, io, root) orelse return &.{};
    const list = object.get("hints") orelse return &.{};
    if (list != .array) return &.{};
    var out: std.ArrayList(Hint) = .empty;
    for (list.array.items) |item| {
        if (item != .object) continue;
        const match = field(item.object, "match") orelse "";
        const text = field(item.object, "hint") orelse "";
        const tool = field(item.object, "tool") orelse continue;
        const command = field(item.object, "command") orelse continue;
        if ((match.len == 0 and command.len == 0) or text.len == 0) continue;
        try out.append(arena, .{ .match = match, .hint = text, .tool = tool, .command = command });
    }
    return out.items;
}

/// The `focus` path prefixes of `<root>/.ymir/notes.json`, in `arena`: files that every task
/// of the project may read (a guide, a shared header). An entry that is not a string is skipped.
pub fn load_focus(
    arena: Allocator,
    io: std.Io,
    root: []const u8,
) Allocator.Error![]const []const u8 {
    const object = try read_object(arena, io, root) orelse return &.{};
    const list = object.get("focus") orelse return &.{};
    if (list != .array) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (list.array.items) |item| {
        if (item == .string and item.string.len > 0) try out.append(arena, item.string);
    }
    return out.items;
}

/// The JSON object of `<root>/.ymir/notes.json`; null: no root, no file or not an object.
fn read_object(arena: Allocator, io: std.Io, root: []const u8) Allocator.Error!?std.json.ObjectMap {
    if (root.len == 0) return null;
    const path = try std.fs.path.join(arena, &.{ root, FILE });
    const data = std.Io.Dir.cwd().readFileAlloc(
        io,
        path,
        arena,
        .limited(BYTES_MAX),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const value = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        data,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return if (value == .object) value.object else null;
}

/// A string field: "" when absent, null when it is not a string.
fn field(object: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = object.get(key) orelse return "";
    return if (v == .string) v.string else null;
}

/// The hint lines for one call: `tool` its name, `text` its result, `command` a bash call's
/// command. One "hint: " line each, "\n"-joined; "" for none. A match hint needs a failed call;
/// a command hint a bash command that holds it. A hint the text holds already (a nested call's
/// hint in a script's output) is not repeated.
pub fn hints_for(
    arena: Allocator,
    hints: []const Hint,
    tool: []const u8,
    text: []const u8,
    failed: bool,
    command: []const u8,
) Allocator.Error![]const u8 {
    const bash_command = if (catalog.kind_of(tool) == .bash) command else null;
    return match_hints(arena, hints, tool, text, failed, bash_command);
}

fn match_hints(
    arena: Allocator,
    hints: []const Hint,
    tool: []const u8,
    text: []const u8,
    failed: bool,
    bash_command: ?[]const u8,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (hints) |h| {
        if (h.tool.len > 0 and !std.mem.eql(u8, h.tool, tool)) continue;
        if (h.command.len > 0) {
            const command = bash_command orelse continue;
            if (std.mem.find(u8, command, h.command) == null) continue;
        } else if (!failed) continue;
        if (std.mem.find(u8, text, h.match) == null or std.mem.find(u8, text, h.hint) != null)
            continue;
        if (out.items.len > 0) try out.append(arena, '\n');
        try out.print(arena, "hint: {s}", .{h.hint});
    }
    return out.items;
}

/// The project's hint lines for call `name` (`args_json`) and its result: none for a call that
/// worked, unless it is a bash call (its command may match).
pub fn hint(
    arena: Allocator,
    io: std.Io,
    root: []const u8,
    name: []const u8,
    args_json: []const u8,
    text: []const u8,
    failed: bool,
) Allocator.Error![]const u8 {
    const bash_command: ?[]const u8 = if (catalog.kind_of(name) == .bash)
        try command_of(arena, args_json)
    else
        null;
    const command: []const u8 = bash_command orelse "";
    if (!failed and command.len == 0) return "";
    return match_hints(arena, try load(arena, io, root), name, text, failed, bash_command);
}

/// The project slot of the agent's notes after a batch: the hint lines of `<root>/.ymir/notes.json`
/// for each result. The other slots have no source here and give none.
pub const Source = struct {
    io: std.Io,
    root: []const u8,

    const VTABLE: notes.Sources.VTable = .{
        .nav = notes.Sources.none.vtable.nav,
        .lesson = notes.Sources.none.vtable.lesson,
        .project = project,
        .live_children = notes.Sources.none.vtable.live_children,
        .status = notes.Sources.none.vtable.status,
        .focus = notes.Sources.none.vtable.focus,
    };

    pub fn sources(source: *Source) notes.Sources {
        return .{ .context = source, .vtable = &VTABLE };
    }

    fn project(context: *anyopaque, arena: Allocator, call: notes.Call) Allocator.Error![]const u8 {
        const source: *Source = @ptrCast(@alignCast(context));
        return hint(
            arena,
            source.io,
            source.root,
            call.name,
            call.args_json,
            call.text,
            call.is_error,
        );
    }
};

fn command_of(arena: Allocator, args_json: []const u8) Allocator.Error![]const u8 {
    const value = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        args_json,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return "",
    };
    if (value != .object) return "";
    const command = value.object.get("command") orelse return "";
    return if (command == .string) command.string else "";
}

const testing = std.testing;

test "project notes: the hints of .ymir/notes.json; a bad entry is skipped" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    // No root, no file: none.
    try testing.expectEqual(@as(usize, 0), (try load(arena, testing.io, "")).len);
    try testing.expectEqual(@as(usize, 0), (try load(arena, testing.io, root)).len);
    try tmp.dir.createDirPath(testing.io, ".ymir");
    // Not strict JSON: none.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = FILE, .data = "{hints:[]}" });
    try testing.expectEqual(@as(usize, 0), (try load(arena, testing.io, root)).len);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = FILE, .data =
        \\{"codemode":["a -> b{}"],"hints":[
        \\ {"match":"no such table","hint":"run the migration first","tool":"db"},
        \\ {"command":"./test.sh","hint":"use tests{}"},
        \\ {"match":"x"},
        \\ {"hint":"no match or command"},
        \\ {"match":"x","hint":"y","tool":3},
        \\ {"match":"x","hint":"y","command":false},
        \\ 7]}
    });
    const hints = try load(arena, testing.io, root);
    try testing.expectEqual(@as(usize, 2), hints.len);
    try testing.expectEqualStrings("no such table", hints[0].match);
    try testing.expectEqualStrings("db", hints[0].tool);
    try testing.expectEqualStrings("./test.sh", hints[1].command);
    try testing.expectEqualStrings("use tests{}", hints[1].hint);
    try testing.expectEqual(@as(usize, 0), (try load_focus(arena, testing.io, root)).len);
}

test "project notes: the focus prefixes of .ymir/notes.json; an entry that is not a string is skipped" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    try testing.expectEqual(@as(usize, 0), (try load_focus(arena, testing.io, root)).len);
    try tmp.dir.createDirPath(testing.io, ".ymir");
    try tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = FILE, .data = "{\"focus\":[\"docs/guide.md\",3,\"\",\"src/common/\"]}" },
    );
    const focus = try load_focus(arena, testing.io, root);
    try testing.expectEqual(@as(usize, 2), focus.len);
    try testing.expectEqualStrings("docs/guide.md", focus[0]);
    try testing.expectEqualStrings("src/common/", focus[1]);
}

test "project notes: hints_for joins the lines of the hints that apply" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const hints = [_]Hint{
        .{ .match = "no such table", .hint = "run the migration first", .tool = "db" },
        .{ .match = "linker", .hint = "zig build check does not link" },
        .{ .command = "./test.sh", .hint = "use tests{}" },
    };
    // A match hint needs a failed call whose text holds the match, of its tool.
    try testing.expectEqualStrings(
        "hint: run the migration first",
        try hints_for(arena, &hints, "db", "error: no such table: run", true, ""),
    );
    try testing.expectEqualStrings(
        "",
        try hints_for(arena, &hints, "db", "error: no such table: run", false, ""),
    );
    try testing.expectEqualStrings(
        "",
        try hints_for(arena, &hints, "bash", "error: no such table: run", true, ""),
    );
    // A hint without a tool applies to any call; two lines join with "\n".
    try testing.expectEqualStrings(
        "hint: run the migration first\nhint: zig build check does not link",
        try hints_for(arena, &hints, "db", "no such table; linker", true, ""),
    );
    // A command hint: a bash call whose command holds it, failed or not.
    try testing.expectEqualStrings(
        "hint: use tests{}",
        try hints_for(arena, &hints, "bash", "ok", false, "cd x && ./test.sh -v"),
    );
    try testing.expectEqualStrings("", try hints_for(arena, &hints, "bash", "ok", false, "make"));
    try testing.expectEqualStrings(
        "",
        try hints_for(arena, &hints, "codemode", "ok", false, "./test.sh"),
    );
    // A hint the text holds already is not repeated.
    try testing.expectEqualStrings(
        "",
        try hints_for(
            arena,
            &hints,
            "codemode",
            "linker\nhint: zig build check does not link",
            true,
            "",
        ),
    );
}

test "project notes: hint reads the bash command; a call that worked gets no match hint" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    try tmp.dir.createDirPath(testing.io, ".ymir");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = FILE, .data =
        \\{"hints":[{"command":"./test.sh","hint":"use tests{}"},{"match":"boom","hint":"read the log"}]}
    });
    try testing.expectEqualStrings(
        "hint: use tests{}",
        try hint(arena, testing.io, root, "bash", "{\"command\":\"./test.sh\"}", "ok", false),
    );
    try testing.expectEqualStrings(
        "",
        try hint(arena, testing.io, root, "read", "{\"path\":\"a\"}", "boom", false),
    );
    try testing.expectEqualStrings(
        "hint: read the log",
        try hint(arena, testing.io, root, "read", "{\"path\":\"a\"}", "boom", true),
    );
}

test "project notes: the Source gives the project slot of the agent's notes, the other slots none" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    try tmp.dir.createDirPath(testing.io, ".ymir");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = FILE, .data =
        \\{"hints":[{"command":"ls","hint":"list with tools.ls{}"}]}
    });
    var source: Source = .{ .io = testing.io, .root = root };
    const sources = source.sources();
    const call: notes.Call = .{
        .name = "bash",
        .args_json = "{\"command\":\"ls -l\"}",
        .text = "a.txt",
        .is_error = false,
    };
    try testing.expectEqualStrings(
        "hint: list with tools.ls{}",
        try sources.vtable.project(sources.context, arena, call),
    );
    try testing.expectEqualStrings("", try sources.vtable.nav(sources.context, arena, call));
    try testing.expectEqualStrings("", try sources.vtable.lesson(sources.context, arena, call));
    try testing.expectEqualStrings("", try sources.vtable.status(sources.context, arena));
    try testing.expectEqualStrings("", try sources.vtable.focus(sources.context, arena, &.{call}));
    try testing.expectEqual(@as(u32, 0), sources.vtable.live_children(sources.context));
}
