//! `x-ymir/symbols/find`: the definitions that a client's `@path:symbol` mention can name. A
//! bounded one-shot search with no index: discovery finds the candidate files (a file of the
//! mention, the files of a folder, or the files whose text holds the query), then the tree-sitter
//! outline of each file gives the definitions, and the best ROWS_MAX of them by name are kept.
//! A grammar is used only when it is present: the search never downloads or compiles one.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const search_rank = @import("../search/rank.zig");
const Stop = @import("../search/stop.zig").Stop;
const confine = @import("../search/confine.zig");
const ignore_module = @import("../search/ignore.zig");
const skipped_folder = @import("../harness/files.zig").skipped_folder;
const grammars = @import("../syntax/grammars.zig");
const TreeFinder = @import("../syntax/tree_finder.zig").TreeFinder;
const finder_module = @import("../scout/finder.zig");

const Def = finder_module.Def;
pub const DefKind = finder_module.DefKind;

/// The most definitions in one answer.
pub const ROWS_MAX = 8;
/// The most candidate files that discovery gives.
pub const CANDIDATES_MAX = 48;
/// The largest file read; a larger one makes the answer partial.
pub const FILE_BYTES_MAX: u64 = 256 << 10;
/// The most bytes read by one search.
pub const TOTAL_BYTES_MAX: u64 = 4 << 20;
/// The longest discovery of candidate files.
pub const DISCOVERY_MS_MAX: u64 = 100;
/// The folders that discovery opens at most.
const DISCOVERY_FOLDERS_MAX = 1024;
/// The folder entries that discovery looks at most.
const DISCOVERY_ENTRIES_MAX = 16384;
/// The deepest folder that discovery opens, under the folder it starts from.
const DISCOVERY_DEPTH_MAX = 16;
/// The most bytes that discovery reads to find the query in the files.
const DISCOVERY_BYTES_MAX: u64 = 16 << 20;
/// The longest search, discovery included.
pub const SEARCH_MS_MAX: u64 = 300;
/// The longest query and the longest path.
pub const QUERY_BYTES_MAX = search_rank.QUERY_BYTES_MAX;
/// The definitions ranked between two stop checks.
const RANK_CHECK_DEFS = 64;
/// The bytes of a definition's first line that the answer shows.
pub const SIGNATURE_BYTES_MAX = 160;
/// The enclosing definitions that a qualified name holds at most.
const DEPTH_MAX = 16;

/// `ready`: every candidate was read in full. `partial`: a limit or a missing file cut the answer.
/// `unavailable`: no present grammar reads the file of the mention. `hint`: no path and no query.
pub const State = enum { ready, partial, unavailable, hint };

pub const Entry = struct {
    /// Relative to the project root, with `/` separators.
    path: []const u8,
    /// The dotted name with its enclosing definitions: `Parser.next`.
    name: []const u8,
    kind: DefKind,
    /// The first line of the definition, trimmed and cut.
    signature: []const u8,
    /// From 1.
    line: u32,
};

pub const Found = struct {
    entries: []const Entry,
    state: State,
    /// The path is a folder: a row binds its own file to the mention.
    bind_path: bool,
};

pub const Request = struct {
    /// The project folder: absolute.
    root: []const u8,
    /// The mention's path, relative to the root; empty: the whole project.
    path: []const u8,
    query: []const u8,
};

pub const Error = error{ OutOfMemory, Canceled };

/// The definitions for `request`, best first. `cancel` ends the search with error.Canceled; a
/// deadline makes the answer partial. Every folder and file opens from the root's handle with
/// no link followed (search/confine.zig), in discovery too: a link never takes a read out of
/// the project.
pub fn search(
    arena: Allocator,
    io: Io,
    trees: *TreeFinder,
    request: Request,
    cancel: ?*const std.atomic.Value(bool),
) Error!Found {
    assert(request.root.len > 0);
    assert(request.query.len <= QUERY_BYTES_MAX);
    var found: Found = .{ .entries = &.{}, .state = .ready, .bind_path = false };
    if (request.path.len == 0 and request.query.len == 0) {
        found.state = .hint;
        return found;
    }
    const stop: Stop = .after_ms(io, cancel, SEARCH_MS_MAX);
    // A path outside the root is never read.
    confine.check_text(request.path) catch {
        found.state = .partial;
        return found;
    };
    var root = Io.Dir.cwd().openDir(io, request.root, .{}) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => {
            found.state = .partial;
            return found;
        },
    };
    defer root.close(io);
    var candidates: []const []const u8 = &.{};
    var complete = true;
    if (request.path.len > 0) {
        const kind = confine.kind_of(io, root, request.path) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => {
                found.state = .partial;
                return found;
            },
        };
        if (kind == .directory) {
            found.bind_path = true;
            complete = false;
            candidates = try discover(arena, io, root, request.path, request.query, cancel);
        } else {
            candidates = try arena.dupe([]const u8, &.{request.path});
        }
    } else {
        complete = false;
        candidates = try discover(arena, io, root, "", request.query, cancel);
    }
    if (!complete) found.state = .partial;

    var rows: Rows = .{};
    var budget: Budget = .{};
    const buffer = try arena.alloc(u8, FILE_BYTES_MAX + 1);
    for (candidates) |path| {
        stop.check() catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Timeout => {
                found.state = .partial;
                break;
            },
        };
        const one_file = request.path.len > 0 and !found.bind_path;
        const no_grammar: State = if (one_file) .unavailable else .partial;
        const grammar = present_grammar(trees, path) orelse {
            found.state = no_grammar;
            continue;
        };
        const file = confine.open_file(io, root, path) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => {
                found.state = .partial;
                continue;
            },
        };
        defer file.close(io);
        const data = try budget.read(arena, io, file, buffer) orelse {
            found.state = .partial;
            continue;
        };
        const defs = trees.grammar_defs_until(arena, grammar, data, stop) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            error.Timeout => {
                found.state = .partial;
                break;
            },
        } orelse {
            found.state = no_grammar;
            continue;
        };
        const whole = rows.add_file(arena, path, data, defs, request.query, stop) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Canceled,
                error.Timeout => {
                    found.state = .partial;
                    break;
                },
            };
        if (!whole) found.state = .partial;
    }
    found.entries = try arena.dupe(Entry, rows.entries[0..rows.count]);
    return found;
}

/// The bytes that one search read, against TOTAL_BYTES_MAX: the bytes read, not a size from an
/// earlier stat, so a file that grows counts what came.
const Budget = struct {
    used: u64 = 0,

    /// The bytes of `file`, kept in `arena`; null when it is over FILE_BYTES_MAX, when it
    /// fills what is left of the budget (it may hold more), or when it does not read. The read
    /// never passes the budget. `buffer` holds FILE_BYTES_MAX + 1 bytes.
    fn read(
        budget: *Budget,
        arena: Allocator,
        io: Io,
        file: Io.File,
        buffer: []u8,
    ) Error!?[]const u8 {
        assert(buffer.len == FILE_BYTES_MAX + 1);
        assert(budget.used <= TOTAL_BYTES_MAX);
        const left = TOTAL_BYTES_MAX - budget.used;
        if (left == 0) return null;
        // One byte past the file limit tells a file that is over it, when the budget has it.
        const cap: usize = @intCast(@min(FILE_BYTES_MAX + 1, left));
        const length = file.readPositionalAll(io, buffer[0..cap], 0) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return null,
        };
        assert(length <= cap);
        budget.used += length;
        assert(budget.used <= TOTAL_BYTES_MAX);
        if (length > FILE_BYTES_MAX) return null;
        if (length == left) return null;
        return try arena.dupe(u8, buffer[0..length]);
    }
};

/// The best rows so far: an exact name first, then the higher score, then the earlier one.
const Rows = struct {
    entries: [ROWS_MAX]Entry = undefined,
    scores: [ROWS_MAX]i32 = undefined,
    exacts: [ROWS_MAX]bool = undefined,
    count: u32 = 0,

    /// Ranks the definitions of one file, with a stop check every RANK_CHECK_DEFS of them;
    /// false: a row was dropped or a name cannot be a selector.
    fn add_file(
        rows: *Rows,
        arena: Allocator,
        path: []const u8,
        data: []const u8,
        defs: []const Def,
        query: []const u8,
        stop: Stop,
    ) (Allocator.Error || Stop.Error)!bool {
        var complete = true;
        var stack_buffer: [DEPTH_MAX]Open = undefined;
        var stack: std.ArrayList(Open) = .initBuffer(&stack_buffer);
        for (defs, 0..) |def, index_def| {
            if (index_def % RANK_CHECK_DEFS == 0) try stop.check();
            while (stack.getLastOrNull()) |open| {
                if (open.last >= def.first) break;
                _ = stack.pop();
            }
            const parent: []const u8 = if (stack.getLastOrNull()) |open| open.name else "";
            const name = if (parent.len > 0) try std.mem.concat(
                arena,
                u8,
                &.{ parent, ".", def.name },
            ) else def.name;
            stack.appendBounded(.{ .last = def.last, .name = name }) catch {};
            if (!selector_representable(name)) {
                complete = false;
                continue;
            }
            const score = search_rank.score(query, name) orelse continue;
            const exact = query.len > 0 and (std.mem.eql(u8, query, name) or std.mem.eql(
                u8,
                query,
                def.name,
            ));
            var at: u32 = 0;
            while (at < rows.count) : (at += 1) {
                if (exact and !rows.exacts[at]) break;
                if (exact == rows.exacts[at] and score > rows.scores[at]) break;
            }
            if (rows.count == ROWS_MAX) {
                complete = false;
                if (at == ROWS_MAX) continue;
            } else rows.count += 1;
            var index = rows.count - 1;
            while (index > at) : (index -= 1) {
                rows.entries[index] = rows.entries[index - 1];
                rows.scores[index] = rows.scores[index - 1];
                rows.exacts[index] = rows.exacts[index - 1];
            }
            rows.entries[at] = .{
                .path = path,
                .name = name,
                .kind = def.kind,
                .signature = signature_of(data, def.first),
                .line = def.first,
            };
            rows.scores[at] = score;
            rows.exacts[at] = exact;
        }
        return complete;
    }

    const Open = struct { last: u32, name: []const u8 };
};

/// A folder that discovery opens: its path from the scope and the ignore rules above it.
const Folder = struct {
    path: []const u8,
    depth: u32,
    level: ignore_module.Level,
};

/// Walk the requested folder from the project handle. Keep paths relative to the project so
/// an anchored rule in a parent ignore file still matches when the search starts in a child.
fn discover(
    arena: Allocator,
    io: Io,
    root: Io.Dir,
    prefix: []const u8,
    query: []const u8,
    cancel: ?*const std.atomic.Value(bool),
) Error![]const []const u8 {
    const needle = if (std.mem.findScalarLast(u8, query, '.')) |cut| query[cut + 1 ..] else query;
    if (needle.len == 0 and prefix.len == 0) return &.{};
    const stop: Stop = .after_ms(io, cancel, DISCOVERY_MS_MAX);
    var paths: std.ArrayList([]const u8) = try .initCapacity(arena, CANDIDATES_MAX);
    var folders: std.ArrayList(Folder) = .empty;
    var rules: ignore_module.Ignore = .{};
    var bytes: u64 = 0;
    const buffer = try arena.alloc(u8, FILE_BYTES_MAX);
    // Do not follow a .git link or consult metadata outside the project.
    var inherited: ignore_module.Level = .none;
    if (confine.open_dir(io, root, ".git/info")) |info| {
        defer info.close(io);
        if (try read_part(io, info, "exclude", buffer, &bytes)) |length| {
            const body = try arena.dupe(u8, buffer[0..length]);
            inherited = try rules.enter_text(arena, body, "", inherited);
        }
    } else |err| if (err == error.Canceled) return error.Canceled;
    var part_buffer: [confine.PARTS_MAX][]const u8 = undefined;
    const parts = confine.parts_of(prefix, confine.NATIVE, &part_buffer) catch return &.{};
    var base: []const u8 = "";
    for (parts) |part| {
        stop.check() catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Timeout => return &.{},
        };
        const parent = confine.open_dir(io, root, base) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return &.{},
        };
        defer parent.close(io);
        inherited = try enter_ignore(arena, io, parent, &rules, .{
            .path = base,
            .level = inherited,
            .depth = 0,
        }, buffer, &bytes);
        base = try join(arena, base, part);
    }
    try folders.append(arena, .{ .path = base, .depth = 0, .level = inherited });
    var entries: u32 = 0;
    var head: usize = 0;
    walk: while (head < folders.items.len) : (head += 1) {
        const folder = folders.items[head];
        if (entries >= DISCOVERY_ENTRIES_MAX) break;
        stop.check() catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Timeout => break,
        };
        var dir = confine.open_dir(io, root, folder.path) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => continue,
        };
        defer dir.close(io);
        const level = try enter_ignore(arena, io, dir, &rules, folder, buffer, &bytes);
        var iterator = dir.iterate();
        while (entries < DISCOVERY_ENTRIES_MAX) : (entries += 1) {
            if (paths.items.len == CANDIDATES_MAX) break :walk;
            stop.check() catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.Timeout => break :walk,
            };
            const entry = (iterator.next(io) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => break,
            }) orelse break;
            if (entry.name.len == 0 or entry.name[0] == '.') continue;
            const path = try join(arena, folder.path, entry.name);
            switch (entry.kind) {
                .directory => {
                    if (folder.depth + 1 >= DISCOVERY_DEPTH_MAX) continue;
                    if (folders.items.len == DISCOVERY_FOLDERS_MAX) continue;
                    if (skipped_folder(entry.name)) continue;
                    if (rules.ignored(level, path, true)) continue;
                    const depth = folder.depth + 1;
                    try folders.append(arena, .{ .path = path, .depth = depth, .level = level });
                },
                .file => {
                    if (rules.ignored(level, path, false)) continue;
                    if (needle.len > 0) {
                        if (!try holds(io, dir, entry.name, needle, buffer, &bytes)) continue;
                    }
                    paths.appendAssumeCapacity(path);
                },
                // A link, a FIFO, a device or a socket: never followed or read.
                else => {},
            }
        }
    }
    return paths.items;
}

/// `name` under the folder `path`; `name` alone under the top.
fn join(arena: Allocator, path: []const u8, name: []const u8) Allocator.Error![]const u8 {
    if (path.len == 0) return arena.dupe(u8, name);
    return std.mem.concat(arena, u8, &.{ path, "/", name });
}

/// The ignore level of `folder` (open as `dir`): its `.gitignore`, read from the handle, under
/// the rules above it. The rules above when the file is missing or the bytes are used up.
fn enter_ignore(
    arena: Allocator,
    io: Io,
    dir: Io.Dir,
    rules: *ignore_module.Ignore,
    folder: Folder,
    buffer: []u8,
    bytes: *u64,
) Error!ignore_module.Level {
    const length = try read_part(io, dir, ignore_module.FILE_NAME, buffer, bytes) orelse
        return folder.level;
    const text = try arena.dupe(u8, buffer[0..length]);
    return rules.enter_text(arena, text, folder.path, folder.level);
}

/// The file `name` in `dir` holds `needle` (ASCII case ignored) in its first bytes.
fn holds(
    io: Io,
    dir: Io.Dir,
    name: []const u8,
    needle: []const u8,
    buffer: []u8,
    bytes: *u64,
) Error!bool {
    assert(needle.len > 0);
    const length = try read_part(io, dir, name, buffer, bytes) orelse return false;
    return std.ascii.findIgnoreCase(buffer[0..length], needle) != null;
}

/// The length of the first bytes of the regular file `name` in `dir`, read into `buffer`
/// (at most what is left of DISCOVERY_BYTES_MAX, counted in `bytes`); null when it does not
/// open as a regular file, does not read, or the bytes are used up.
fn read_part(io: Io, dir: Io.Dir, name: []const u8, buffer: []u8, bytes: *u64) Error!?usize {
    assert(bytes.* <= DISCOVERY_BYTES_MAX);
    const left = DISCOVERY_BYTES_MAX - bytes.*;
    if (left == 0) return null;
    const file = confine.open_regular(io, dir, name) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return null,
    };
    defer file.close(io);
    const cap: usize = @intCast(@min(buffer.len, left));
    const length = file.readPositionalAll(io, buffer[0..cap], 0) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return null,
    };
    bytes.* += length;
    return length;
}

/// A grammar that reads `path` without a download or a compile: a user grammar or an installed
/// pinned grammar of the store, else a built-in grammar.
fn present_grammar(trees: *TreeFinder, path: []const u8) ?grammars.Grammar {
    const extension = grammars.extension_of(path);
    if (trees.store) |store| {
        if (store.present_grammar(extension)) |grammar| return grammar;
    }
    const known = grammars.known_of_extension(extension) orelse return null;
    return switch (known) {
        .builtin => |builtin| grammars.builtin_grammar(builtin),
        .download => null,
    };
}

/// A name that a mention selector can hold: dotted parts of letters, `_` and `$`, with digits
/// after the first byte, not `$` first (that is a kind). A byte past ASCII counts as a letter; the
/// client checks the code points again.
pub fn selector_representable(name: []const u8) bool {
    if (name.len == 0 or name[0] == '$') return false;
    var first = true;
    for (name) |byte| {
        if (byte == '.' and !first) {
            first = true;
            continue;
        }
        const letter = std.ascii.isAlphabetic(byte) or byte == '_' or byte == '$' or byte >= 0x80;
        if (!(letter or (!first and std.ascii.isDigit(byte)))) return false;
        first = false;
    }
    return !first;
}

/// The line `line` (from 1) of `data`, trimmed and cut at SIGNATURE_BYTES_MAX on a UTF-8 start.
fn signature_of(data: []const u8, line: u32) []const u8 {
    assert(line >= 1);
    var start: usize = 0;
    var row: u32 = 1;
    while (row < line) : (row += 1) {
        const end = std.mem.findScalarPos(u8, data, start, '\n') orelse return "";
        start = end + 1;
    }
    const end = std.mem.findScalarPos(u8, data, start, '\n') orelse data.len;
    const text = std.mem.trim(u8, data[start..end], " \t\r");
    if (text.len <= SIGNATURE_BYTES_MAX) return text;
    var cut: usize = SIGNATURE_BYTES_MAX;
    while (cut > 0 and text[cut] & 0xc0 == 0x80) cut -= 1;
    return text[0..cut];
}

const testing = std.testing;

test "symbols: a selector name and a signature line" {
    try testing.expect(selector_representable("Parser.next"));
    try testing.expect(selector_representable("_a1.$b"));
    try testing.expect(!selector_representable("$functions"));
    try testing.expect(!selector_representable("impl A for B"));
    try testing.expect(!selector_representable("a..b"));
    try testing.expect(!selector_representable("1a"));
    try testing.expectEqualStrings("fn b() void {", signature_of("a\n  fn b() void {  \nc", 2));
    try testing.expectEqualStrings("", signature_of("a", 3));
}

test "symbols: the outline of one file, best first; a dotted name; hint and unavailable" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(
        testing.io,
        .{
            .sub_path = "src/a.zig",
            .data = "const Parser = struct {\n    fn next() void {}\n    fn peek() void {}\n};\n" ++
                "fn parse_all() void {}\n",
        },
    );
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "notes.unknown_ext", .data = "x" });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(root);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var trees: TreeFinder = .{ .io = testing.io };
    defer trees.deinit();

    const next = try search(
        arena,
        testing.io,
        &trees,
        .{ .root = root, .path = "src/a.zig", .query = "next" },
        null,
    );
    try testing.expectEqual(State.ready, next.state);
    try testing.expectEqual(1, next.entries.len);
    try testing.expectEqualStrings("Parser.next", next.entries[0].name);
    try testing.expectEqualStrings("src/a.zig", next.entries[0].path);
    try testing.expectEqual(DefKind.method, next.entries[0].kind);
    try testing.expectEqual(2, next.entries[0].line);
    try testing.expectEqualStrings("fn next() void {}", next.entries[0].signature);

    const all = try search(
        arena,
        testing.io,
        &trees,
        .{ .root = root, .path = "src/a.zig", .query = "" },
        null,
    );
    try testing.expectEqual(4, all.entries.len);
    const parse = try search(
        arena,
        testing.io,
        &trees,
        .{ .root = root, .path = "src/a.zig", .query = "parse_all" },
        null,
    );
    try testing.expectEqualStrings("parse_all", parse.entries[0].name);

    const hint = try search(
        arena,
        testing.io,
        &trees,
        .{ .root = root, .path = "", .query = "" },
        null,
    );
    try testing.expectEqual(State.hint, hint.state);
    const unknown = try search(
        arena,
        testing.io,
        &trees,
        .{ .root = root, .path = "notes.unknown_ext", .query = "x" },
        null,
    );
    try testing.expectEqual(State.unavailable, unknown.state);
    const missing = try search(
        arena,
        testing.io,
        &trees,
        .{ .root = root, .path = "gone.zig", .query = "x" },
        null,
    );
    try testing.expectEqual(State.partial, missing.state);
    const outside = try search(
        arena,
        testing.io,
        &trees,
        .{ .root = root, .path = "../a.zig", .query = "x" },
        null,
    );
    try testing.expectEqual(State.partial, outside.state);
    try testing.expectEqual(0, outside.entries.len);
    // The project-wide search walks the root: it finds the file, and a discovery is partial.
    const project = try search(arena, testing.io, &trees, .{
        .root = root,
        .path = "",
        .query = "next",
    }, null);
    try testing.expectEqual(State.partial, project.state);
    try testing.expectEqualStrings("Parser.next", project.entries[0].name);
    try testing.expectEqualStrings("src/a.zig", project.entries[0].path);
}

test "symbols: a link to a file outside the project is never read" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "project");
    try tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "secret.zig", .data = "fn secret() void {}\n" },
    );
    try tmp.dir.symLink(testing.io, "../secret.zig", "project/link.zig", .{});
    const root = try tmp.dir.realPathFileAlloc(testing.io, "project", gpa);
    defer gpa.free(root);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var trees: TreeFinder = .{ .io = testing.io };
    defer trees.deinit();
    const found = try search(
        arena_state.allocator(),
        testing.io,
        &trees,
        .{ .root = root, .path = "link.zig", .query = "secret" },
        null,
    );
    try testing.expectEqual(State.partial, found.state);
    try testing.expectEqual(0, found.entries.len);
}

test "symbols: a file under a linked folder is never read, nor the folder searched" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "project");
    try tmp.dir.createDirPath(testing.io, "outside/deep");
    try tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "outside/deep/secret.zig", .data = "fn secret() void {}\n" },
    );
    try tmp.dir.symLink(testing.io, "../outside", "project/linked", .{ .is_directory = true });
    const root = try tmp.dir.realPathFileAlloc(testing.io, "project", gpa);
    defer gpa.free(root);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var trees: TreeFinder = .{ .io = testing.io };
    defer trees.deinit();
    // The link is an intermediate folder: the last part is a plain file behind it.
    const file = try search(
        arena,
        testing.io,
        &trees,
        .{ .root = root, .path = "linked/deep/secret.zig", .query = "secret" },
        null,
    );
    try testing.expectEqual(State.partial, file.state);
    try testing.expectEqual(0, file.entries.len);
    const folder = try search(
        arena,
        testing.io,
        &trees,
        .{ .root = root, .path = "linked/deep", .query = "" },
        null,
    );
    try testing.expectEqual(State.partial, folder.state);
    try testing.expect(!folder.bind_path);
    try testing.expectEqual(0, folder.entries.len);
    // The link is the scope folder itself: discovery does not start.
    for ([_][]const u8{ "", "secret" }) |query| {
        const scope = try search(arena, testing.io, &trees, .{
            .root = root,
            .path = "linked",
            .query = query,
        }, null);
        try testing.expectEqual(State.partial, scope.state);
        try testing.expect(!scope.bind_path);
        try testing.expectEqual(0, scope.entries.len);
    }
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

test "symbols: discovery walks no linked folder, linked file or FIFO under the scope" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "project/src");
    try tmp.dir.createDirPath(io, "outside/deep");
    const secret = "fn secret_outside() void {}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/deep/far.zig", .data = secret });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/near.zig", .data = secret });
    const own = "fn secret_inside() void {}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "project/src/own.zig", .data = own });
    try tmp.dir.symLink(io, "../../outside", "project/src/linked", .{ .is_directory = true });
    try tmp.dir.symLink(io, "../../outside/near.zig", "project/src/near.zig", .{});
    const root = try tmp.dir.realPathFileAlloc(io, "project", gpa);
    defer gpa.free(root);
    // A FIFO with no writer: a blocking open of it would hold the find thread forever.
    var fifo_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const fifo_path = try std.mem.print(&fifo_buffer, "{s}/src/pipe.zig", .{root});
    try testing.expectEqual(0, mkfifo(&(try std.posix.toPosixPath(fifo_path)), 0o600));
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var trees: TreeFinder = .{ .io = io };
    defer trees.deinit();
    const requests = [_]Request{
        .{ .root = root, .path = "src", .query = "secret" },
        .{ .root = root, .path = "src", .query = "" },
        .{ .root = root, .path = "", .query = "secret" },
    };
    for (requests) |request| {
        const found = try search(arena, io, &trees, request, null);
        try testing.expectEqual(State.partial, found.state);
        try testing.expectEqual(1, found.entries.len);
        try testing.expectEqualStrings("secret_inside", found.entries[0].name);
        try testing.expectEqualStrings("src/own.zig", found.entries[0].path);
    }
    // The FIFO named as the mention's file is refused at its open, without a block.
    const pipe = try search(arena, io, &trees, .{
        .root = root,
        .path = "src/pipe.zig",
        .query = "x",
    }, null);
    try testing.expectEqual(State.partial, pipe.state);
    try testing.expectEqual(0, pipe.entries.len);
}

test "symbols: a nested search inherits project, parent and repository ignores" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".git/info");
    try tmp.dir.createDirPath(io, "src/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/info/exclude", .data = "from_info.zig\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "/src/sub/from_root.zig\n" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/.gitignore",
        .data = "/sub/from_parent.zig\n/sub/kept.zig\n",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sub/.gitignore", .data = "!kept.zig\n" });
    var dir = try tmp.dir.openDir(io, "src/sub", .{});
    defer dir.close(io);
    for ([_][]const u8{ "from_info.zig", "from_root.zig", "from_parent.zig", "kept.zig" }) |name| {
        try dir.writeFile(io, .{ .sub_path = name, .data = "fn answer() void {}\n" });
    }
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for ([_][]const u8{ "", "answer" }) |query| {
        const paths = try discover(arena_state.allocator(), io, tmp.dir, "src/./sub", query, null);
        try testing.expectEqual(1, paths.len);
        try testing.expectEqualStrings("src/sub/kept.zig", paths[0]);
    }
}

test "symbols: the budget counts the bytes read, not the size of an earlier stat" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "fn a() void {}\n" });
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const buffer = try arena.alloc(u8, FILE_BYTES_MAX + 1);
    const file = try confine.open_file(io, tmp.dir, "a.zig");
    defer file.close(io);
    const stat = try file.stat(io);
    // The file grows after the stat, on the open handle's file.
    const grown = try arena.alloc(u8, 1000);
    @memset(grown, '\n');
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = grown });
    var budget: Budget = .{};
    const data = (try budget.read(
        arena,
        io,
        file,
        buffer,
    )) orelse return error.TestUnexpectedResult;
    try testing.expect(stat.size < 1000);
    try testing.expectEqual(1000, data.len);
    try testing.expectEqual(1000, budget.used);
    // Grown past the file limit: the read stops one byte past it, and that byte counts too.
    const huge = try arena.alloc(u8, FILE_BYTES_MAX + 100);
    @memset(huge, '\n');
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = huge });
    try testing.expectEqual(null, try budget.read(arena, io, file, buffer));
    try testing.expectEqual(1000 + FILE_BYTES_MAX + 1, budget.used);
    // Near the shared limit: what is left caps the read; the file fills it, so it may hold more.
    budget.used = TOTAL_BYTES_MAX - 10;
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = grown });
    try testing.expectEqual(null, try budget.read(arena, io, file, buffer));
    try testing.expectEqual(TOTAL_BYTES_MAX, budget.used);
    // The budget is used up: nothing more is read.
    try testing.expectEqual(null, try budget.read(arena, io, file, buffer));
    try testing.expectEqual(TOTAL_BYTES_MAX, budget.used);
    // A file shorter than what is left reads whole.
    budget.used = TOTAL_BYTES_MAX - 1001;
    const short = (try budget.read(arena, io, file, buffer)) orelse
        return error.TestUnexpectedResult;
    try testing.expectEqual(1000, short.len);
    try testing.expectEqual(TOTAL_BYTES_MAX - 1, budget.used);
}

test "symbols: more definitions than the rows keep make the answer partial" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(gpa);
    for (0..ROWS_MAX + 2) |index| try source.print(gpa, "fn f{d}() void {{}}\n", .{index});
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "many.zig", .data = source.items });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(root);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var trees: TreeFinder = .{ .io = testing.io };
    defer trees.deinit();
    const found = try search(
        arena_state.allocator(),
        testing.io,
        &trees,
        .{ .root = root, .path = "many.zig", .query = "f" },
        null,
    );
    try testing.expectEqual(State.partial, found.state);
    try testing.expectEqual(ROWS_MAX, found.entries.len);
}
