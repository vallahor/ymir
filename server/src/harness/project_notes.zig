//! The project's own notes in `<root>/.ymir/notes.json`, committed with the repo. A hint with
//! `match` joins a failed call whose text holds it; a hint with `command` joins a bash call whose
//! command holds it, failed or not. A `db` entry gives the notes of a database to a db{} miss and
//! to db{schema=true}. The file is read on each use: it is small, and an edit applies at once.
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

/// The text of `<root>/.ymir/notes.json`; null: no root or no file.
fn read_text(
    arena: Allocator,
    io: std.Io,
    root: []const u8,
    path: []const u8,
) Allocator.Error!?[]const u8 {
    const roots = @import("library_roots.zig");
    const file = roots.open_folder_file(arena, io, root, root, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    return reader.interface.allocRemaining(arena, .limited(BYTES_MAX)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

/// The JSON object of `<root>/.ymir/notes.json`; null: no root, no file or not an object.
fn read_object(arena: Allocator, io: std.Io, root: []const u8) Allocator.Error!?std.json.ObjectMap {
    if (root.len == 0) return null;
    const path = try std.fs.path.join(arena, &.{ root, FILE });
    const data = try read_text(arena, io, root, path) orelse return null;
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

/// A name and its text: a table and what it holds, or an alias and what to write.
pub const Pair = struct { key: []const u8, text: []const u8 };

/// The notes of one database.
pub const DbNote = struct {
    /// project, session (also a session or run id), planner, a db{} name, or a glob of the
    /// file's path or name.
    name: []const u8,
    note: []const u8 = "",
    /// Sorted by table.
    tables: []const Pair = &.{},
    joins: []const []const u8 = &.{},
    /// A name models guess and what to write; sorted by the name.
    aliases: []const Pair = &.{},
};

pub const DbNotes = struct {
    notes: []const DbNote,
    /// What was skipped and why, one line each.
    warnings: []const []const u8,
};

const KEYS = [_][]const u8{ "codemode", "focus", "db", "hints" };

/// The `db` entries of the file's value. What does not fit the shape is skipped, with a line in
/// the warnings: an entry without a name, a note that is not a string, a table or alias that
/// is not a string, a join that is not a non-empty string.
pub fn parse_db(arena: Allocator, value: std.json.Value) Allocator.Error!DbNotes {
    var warnings: std.ArrayList([]const u8) = .empty;
    if (value != .object) {
        try warnings.append(arena, "not a JSON object");
        return .{ .notes = &.{}, .warnings = warnings.items };
    }
    for (value.object.keys()) |key| {
        for (KEYS) |known| {
            if (std.mem.eql(u8, key, known)) break;
        } else try warnings.append(arena, try arena.print(
            "unknown key {f} (keys: codemode, focus, db, hints)",
            .{std.json.fmt(key, .{})},
        ));
    }
    const list = value.object.get("db") orelse
        return .{ .notes = &.{}, .warnings = warnings.items };
    if (list != .array) {
        try warnings.append(arena, "db: not an array");
        return .{ .notes = &.{}, .warnings = warnings.items };
    }
    var out: std.ArrayList(DbNote) = .empty;
    for (list.array.items, 0..) |item, index| {
        const name = if (item == .object) item.object.get("name") else null;
        const named = if (name) |given| given == .string and given.string.len > 0 else false;
        if (!named) {
            try warnings.append(
                arena,
                try arena.print("db[{d}]: an object with a name is needed", .{index}),
            );
            continue;
        }
        const object = item.object;
        const at = try arena.print("db {f}", .{std.json.fmt(name.?.string, .{})});
        const tables_at = try arena.print("{s} tables", .{at});
        const joins_at = try arena.print("{s} joins", .{at});
        const aliases_at = try arena.print("{s} aliases", .{at});
        try out.append(arena, .{
            .name = name.?.string,
            .note = try note_of(arena, object.get("note"), at, &warnings),
            .tables = try pairs_of(arena, object.get("tables"), tables_at, &warnings),
            .joins = try strings_of(arena, object.get("joins"), joins_at, &warnings),
            .aliases = try pairs_of(arena, object.get("aliases"), aliases_at, &warnings),
        });
    }
    return .{ .notes = out.items, .warnings = warnings.items };
}

fn note_of(
    arena: Allocator,
    value: ?std.json.Value,
    at: []const u8,
    warnings: *std.ArrayList([]const u8),
) Allocator.Error![]const u8 {
    const given = value orelse return "";
    if (given == .string) return given.string;
    try warnings.append(arena, try arena.print("{s} note: not a string", .{at}));
    return "";
}

fn strings_of(
    arena: Allocator,
    value: ?std.json.Value,
    at: []const u8,
    warnings: *std.ArrayList([]const u8),
) Allocator.Error![]const []const u8 {
    const given = value orelse return &.{};
    if (given != .array) {
        try warnings.append(arena, try arena.print("{s}: not an array of strings", .{at}));
        return &.{};
    }
    var out: std.ArrayList([]const u8) = .empty;
    for (given.array.items, 0..) |item, index| {
        if (item != .string or item.string.len == 0) {
            try warnings.append(arena, try arena.print("{s}[{d}]: not a string", .{ at, index }));
            continue;
        }
        try out.append(arena, item.string);
    }
    return out.items;
}

fn pairs_of(
    arena: Allocator,
    value: ?std.json.Value,
    at: []const u8,
    warnings: *std.ArrayList([]const u8),
) Allocator.Error![]const Pair {
    const given = value orelse return &.{};
    if (given != .object) {
        try warnings.append(arena, try arena.print("{s}: not an object of strings", .{at}));
        return &.{};
    }
    var out: std.ArrayList(Pair) = .empty;
    for (given.object.keys(), given.object.values()) |key, item| {
        if (item != .string) {
            try warnings.append(arena, try arena.print(
                "{s} {f}: not a string",
                .{ at, std.json.fmt(key, .{}) },
            ));
            continue;
        }
        try out.append(arena, .{ .key = key, .text = item.string });
    }
    std.mem.sort(Pair, out.items, {}, pair_less);
    return out.items;
}

fn pair_less(_: void, left: Pair, right: Pair) bool {
    return std.mem.lessThan(u8, left.key, right.key);
}

/// The hash of the last file content whose warnings went to the log.
var warned: std.atomic.Value(u64) = .init(0);

/// The `db` entries of `<root>/.ymir/notes.json`, in `arena`. No root, no file or a file that
/// is not JSON: none. The warnings of a file go to the log once per content.
pub fn load_db(arena: Allocator, io: std.Io, root: []const u8) Allocator.Error![]const DbNote {
    if (root.len == 0) return &.{};
    const path = try std.fs.path.join(arena, &.{ root, FILE });
    const data = try read_text(arena, io, root, path) orelse return &.{};
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, data, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => std.json.Value{ .null = {} },
        };
    const parsed = try parse_db(arena, value);
    if (parsed.warnings.len > 0) {
        const hash = std.hash.Fnv1a_64.hash(data) ^ std.hash.Fnv1a_64.hash(path);
        if (warned.swap(hash, .monotonic) != hash) {
            for (parsed.warnings) |line| std.log.warn("{s}: {s} (skipped)", .{ path, line });
        }
    }
    return parsed.notes;
}

/// The notes for db{} name `name` and the file it opened (`path`, "" when none): an entry
/// whose name is the given name or its kind (project, session, planner), or a glob that
/// matches the path, the path's last part or the given name.
pub fn db_notes(
    arena: Allocator,
    all: []const DbNote,
    name: []const u8,
    path: []const u8,
) Allocator.Error![]const DbNote {
    const kind: []const u8 = if (name.len == 0 or std.mem.eql(u8, name, "project"))
        "project"
    else if (std.mem.eql(u8, name, "session") or std.mem.eql(u8, name, "planner"))
        name
    else if (std.mem.findScalar(u8, name, '/') == null and !std.mem.endsWith(u8, name, ".db"))
        "session"
    else
        "";
    var out: std.ArrayList(DbNote) = .empty;
    for (all) |note| {
        var matched = std.mem.eql(u8, note.name, name) or
            (kind.len > 0 and std.mem.eql(u8, note.name, kind));
        if (!matched and path.len > 0) {
            matched = glob_match(note.name, path) or
                glob_match(note.name, std.fs.path.basenamePosix(path)) or
                glob_match(note.name, name);
        }
        if (matched) try out.append(arena, note);
    }
    return out.items;
}

const GlobError = error{PatternSyntax};

/// Whether the whole of `name` matches `pattern`: `*` is any run of characters without `/`,
/// `?` one character other than `/`, `[a-z]` and `[^a-z]` a class, `\` takes the next
/// character as it is, and `/` and `\` match each other. A pattern with a syntax error
/// matches nothing.
pub fn glob_match(pattern_text: []const u8, name_text: []const u8) bool {
    return glob_try(pattern_text, name_text) catch false;
}

fn glob_try(pattern_text: []const u8, name_text: []const u8) GlobError!bool {
    var pattern = pattern_text;
    var name = name_text;
    // Each turn takes one chunk of the pattern, so the turns are at most its length.
    var turns: usize = 0;
    chunks: while (pattern.len > 0) : (turns += 1) {
        std.debug.assert(turns <= pattern_text.len);
        const chunk = glob_chunk(pattern);
        pattern = chunk.rest;
        if (chunk.star and chunk.text.len == 0) return std.mem.findScalar(u8, name, '/') == null;
        if (try glob_part(chunk.text, name)) |rest| {
            if (rest.len == 0 or pattern.len > 0) {
                name = rest;
                continue;
            }
        }
        if (chunk.star) {
            var index: usize = 0;
            while (index < name.len and name[index] != '/') : (index += 1) {
                const rest = try glob_part(chunk.text, name[index + 1 ..]) orelse continue;
                if (pattern.len == 0 and rest.len > 0) continue;
                name = rest;
                continue :chunks;
            }
        }
        return false;
    }
    return name.len == 0;
}

const GlobChunk = struct { star: bool, text: []const u8, rest: []const u8 };

fn glob_chunk(pattern_text: []const u8) GlobChunk {
    var pattern = pattern_text;
    var star = false;
    while (pattern.len > 0 and pattern[0] == '*') {
        pattern = pattern[1..];
        star = true;
    }
    var in_range = false;
    var index: usize = 0;
    while (index < pattern.len) : (index += 1) {
        switch (pattern[index]) {
            '\\' => if (index + 1 < pattern.len) {
                index += 1;
            },
            '[' => in_range = true,
            ']' => in_range = false,
            '*' => if (!in_range) break,
            else => {},
        }
    }
    return .{ .star = star, .text = pattern[0..index], .rest = pattern[index..] };
}

const Rune = struct { value: u21, width: u3 };

/// The character at the start of `text`; a byte that starts no valid character is U+FFFD of
/// width 1.
fn rune_at(text: []const u8) Rune {
    const replacement: Rune = .{ .value = 0xFFFD, .width = 1 };
    const width = std.unicode.utf8ByteSequenceLength(text[0]) catch return replacement;
    if (width > text.len) return replacement;
    const value = std.unicode.utf8Decode(text[0..width]) catch return replacement;
    return .{ .value = value, .width = width };
}

/// The rest of `name` after `chunk` matched its start; null: no match.
fn glob_part(chunk_text: []const u8, name_text: []const u8) GlobError!?[]const u8 {
    var chunk = chunk_text;
    var name = name_text;
    while (chunk.len > 0) {
        if (name.len == 0) return null;
        switch (chunk[0]) {
            '[' => {
                const at = rune_at(name);
                name = name[at.width..];
                chunk = chunk[1..];
                var negated = false;
                if (chunk.len > 0 and chunk[0] == '^') {
                    negated = true;
                    chunk = chunk[1..];
                }
                var matched = false;
                var ranges: usize = 0;
                while (true) : (ranges += 1) {
                    if (chunk.len > 0 and chunk[0] == ']' and ranges > 0) {
                        chunk = chunk[1..];
                        break;
                    }
                    const low = try glob_escape(chunk);
                    chunk = low.rest;
                    var high = low.value;
                    if (chunk[0] == '-') {
                        const upper = try glob_escape(chunk[1..]);
                        chunk = upper.rest;
                        high = upper.value;
                    }
                    if (low.value <= at.value and at.value <= high) matched = true;
                }
                if (matched == negated) return null;
            },
            '?' => {
                if (name[0] == '/') return null;
                name = name[rune_at(name).width..];
                chunk = chunk[1..];
            },
            else => {
                if (chunk[0] == '\\') {
                    chunk = chunk[1..];
                    if (chunk.len == 0) return error.PatternSyntax;
                }
                if (!slash_equal(chunk[0], name[0])) return null;
                name = name[1..];
                chunk = chunk[1..];
            },
        }
    }
    return name;
}

fn slash_equal(left: u8, right: u8) bool {
    return switch (left) {
        '/', '\\' => right == '/' or right == '\\',
        else => left == right,
    };
}

const Escape = struct { value: u21, rest: []const u8 };

/// One character of a class; its rest is never empty.
fn glob_escape(chunk_text: []const u8) GlobError!Escape {
    var chunk = chunk_text;
    if (chunk.len == 0 or chunk[0] == '-' or chunk[0] == ']') return error.PatternSyntax;
    if (chunk[0] == '\\') {
        chunk = chunk[1..];
        if (chunk.len == 0) return error.PatternSyntax;
    }
    const at = rune_at(chunk);
    if (at.value == 0xFFFD and at.width == 1) return error.PatternSyntax;
    const rest = chunk[at.width..];
    if (rest.len == 0) return error.PatternSyntax;
    return .{ .value = at.value, .rest = rest };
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

pub const HintOptions = struct { spill_dir: []const u8 = "" };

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
    options: HintOptions,
) Allocator.Error![]const u8 {
    var bash_command: ?[]const u8 = if (catalog.kind_of(name) == .bash)
        try command_of(arena, args_json)
    else
        null;
    if (bash_command) |command| {
        if (options.spill_dir.len != 0) {
            if (std.mem.find(u8, command, options.spill_dir) != null) bash_command = null;
        }
    }
    const command: []const u8 = bash_command orelse "";
    if (!failed and command.len == 0) return "";
    return match_hints(arena, try load(arena, io, root), name, text, failed, bash_command);
}

/// The project slot of the agent's notes after a batch: the hint lines of `<root>/.ymir/notes.json`
/// for each result. The other slots have no source here and give none.
pub const Source = struct {
    io: std.Io,
    root: []const u8,
    options: HintOptions = .{},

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
            call.incomplete(),
            source.options,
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

test "project notes: db entries parse, a bad entry is skipped with a warning, db_notes matches" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"codemode": ["./run.sh -> tests{}", 3],
        \\ "db": [{"name": "project", "note": "times in ms", "tables": {"run": "runs", "bad": 1},
        \\         "joins": ["run JOIN event", ""],
        \\         "aliases": {"model": "json_extract(data,'$.model')", "created_at": "created"}},
        \\        {"note": "no name"}, "text",
        \\        {"name": "*/other.db", "note": 2}],
        \\ "extra": true}
    , .{});
    const parsed = try parse_db(arena, value);
    try testing.expectEqual(@as(usize, 2), parsed.notes.len);
    const first = parsed.notes[0];
    try testing.expectEqualStrings("times in ms", first.note);
    try testing.expectEqual(@as(usize, 1), first.tables.len);
    try testing.expectEqualStrings("run", first.tables[0].key);
    try testing.expectEqual(@as(usize, 1), first.joins.len);
    // Sorted by the name.
    try testing.expectEqualStrings("created_at", first.aliases[0].key);
    try testing.expectEqualStrings("model", first.aliases[1].key);
    try testing.expectEqualStrings("", parsed.notes[1].note);
    const joined = try std.mem.join(arena, "\n", parsed.warnings);
    try testing.expectEqualStrings(
        \\unknown key "extra" (keys: codemode, focus, db, hints)
        \\db "project" tables "bad": not a string
        \\db "project" joins[1]: not a string
        \\db[1]: an object with a name is needed
        \\db[2]: an object with a name is needed
        \\db "*/other.db" note: not a string
    , joined);
    const all = parsed.notes;
    try testing.expectEqual(1, (try db_notes(arena, all, "", "/r/.ymir/local/project.db")).len);
    try testing.expectEqual(0, (try db_notes(arena, all, "session", "/r/s.db")).len);
    try testing.expectEqual(1, (try db_notes(arena, all, "x/other.db", "/r/x/other.db")).len);
    const not_object = try parse_db(arena, .{ .integer = 1 });
    try testing.expectEqual(@as(usize, 0), not_object.notes.len);
    try testing.expectEqual(@as(usize, 1), not_object.warnings.len);
    const Value = std.json.Value;
    const db_not_array = try std.json.parseFromSliceLeaky(Value, arena, "{\"db\":{}}", .{});
    const not_array = try parse_db(arena, db_not_array);
    try testing.expectEqualStrings("db: not an array", not_array.warnings[0]);
}

test "project notes: a db glob matches the whole name, one part at a time" {
    try testing.expect(glob_match("*.db", "example.db"));
    try testing.expect(!glob_match("*.db", "x/example.db"));
    try testing.expect(glob_match("*/other.db", "x/other.db"));
    try testing.expect(glob_match("x/other.db", "x\\other.db"));
    try testing.expect(!glob_match("x\\other.db", "x/other.db"));
    try testing.expect(glob_match("s?.db", "s1.db"));
    try testing.expect(!glob_match("s?.db", "s/.db"));
    try testing.expect(glob_match("[a-c]x", "bx"));
    try testing.expect(!glob_match("[^a-c]x", "bx"));
    try testing.expect(glob_match("\\*", "*"));
    try testing.expect(!glob_match("project", "project.db"));
    // A syntax error matches nothing.
    try testing.expect(!glob_match("[a-", "a"));
    try testing.expect(!glob_match("a\\", "a"));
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

// reference: src/agent_core/project_notes_test.odin:37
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
        try hint(arena, testing.io, root, "bash", "{\"command\":\"./test.sh\"}", "ok", false, .{}),
    );
    try testing.expectEqualStrings(
        "",
        try hint(arena, testing.io, root, "read", "{\"path\":\"a\"}", "boom", false, .{}),
    );
    try testing.expectEqualStrings(
        "hint: read the log",
        try hint(arena, testing.io, root, "read", "{\"path\":\"a\"}", "boom", true, .{}),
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
        \\{"hints":[{"command":"ls","hint":"list with grep{path='.'}"}]}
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
        "hint: list with grep{path='.'}",
        try sources.vtable.project(sources.context, arena, call),
    );
    // A script's read miss outside the error flag is a failure for a hint that matches errors.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = FILE, .data =
        \\{"hints":[{"match":"no such file","hint":"list the folder first"}]}
    });
    var missed: notes.Call = .{
        .name = "codemode",
        .args_json = "{}",
        .text = "alpha\n\n[tool error: read]\nmissing: no such file",
        .is_error = false,
    };
    try testing.expectEqualStrings("", try sources.vtable.project(sources.context, arena, missed));
    missed.unflagged = .read_miss;
    try testing.expectEqualStrings(
        "hint: list the folder first",
        try sources.vtable.project(sources.context, arena, missed),
    );
    try testing.expectEqualStrings("", try sources.vtable.nav(sources.context, arena, call));
    try testing.expectEqualStrings("", try sources.vtable.lesson(sources.context, arena, call));
    try testing.expectEqualStrings("", try sources.vtable.status(sources.context, arena));
    try testing.expectEqualStrings("", try sources.vtable.focus(sources.context, arena, &.{call}));
    try testing.expectEqual(@as(u32, 0), sources.vtable.live_children(sources.context));
}
