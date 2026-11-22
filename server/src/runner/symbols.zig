//! `x-ymir/symbols/find`: the definitions that a client's `@path:symbol` mention can name. A
//! bounded one-shot search with no index: discovery finds the candidate files (a file of the
//! mention, the files of a folder, or the files whose text holds the query), then the tree-sitter
//! outline of each file gives the definitions, and the best ROWS_MAX of them by name are kept.
//! A grammar is used only when it is present: the search never downloads or compiles one.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const backends = @import("../search/backends.zig");
const search_rank = @import("../search/rank.zig");
const Stop = @import("../search/stop.zig").Stop;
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
/// The longest search, discovery included.
pub const SEARCH_MS_MAX: u64 = 300;
/// The longest query and the longest path.
pub const QUERY_BYTES_MAX = search_rank.QUERY_BYTES_MAX;
pub const PATH_BYTES_MAX = 1024;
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
/// deadline makes the answer partial.
pub fn search(
    arena: Allocator,
    io: Io,
    trees: *TreeFinder,
    searcher: ?*backends.Searcher,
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
    if (!path_inside(request.path)) {
        found.state = .partial;
        return found;
    }
    var candidates: []const []const u8 = &.{};
    var complete = true;
    if (request.path.len > 0) {
        const scope = try std.fs.path.join(arena, &.{ request.root, request.path });
        const stat = Io.Dir.cwd().statFile(io, scope, .{}) catch {
            found.state = .partial;
            return found;
        };
        if (stat.kind == .directory) {
            found.bind_path = true;
            complete = false;
            candidates = try discover(arena, io, searcher, scope, request.path, request.query, cancel);
        } else {
            candidates = try arena.dupe([]const u8, &.{request.path});
        }
    } else {
        complete = false;
        candidates = try discover(arena, io, searcher, request.root, "", request.query, cancel);
    }
    if (!complete) found.state = .partial;

    var rows: Rows = .{};
    var bytes: u64 = 0;
    for (candidates) |path| {
        stop.check() catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Timeout => {
                found.state = .partial;
                break;
            },
        };
        const no_grammar: State = if (request.path.len > 0 and !found.bind_path) .unavailable else .partial;
        const full = try std.fs.path.join(arena, &.{ request.root, path });
        const stat = Io.Dir.cwd().statFile(io, full, .{}) catch {
            found.state = .partial;
            continue;
        };
        if (stat.kind != .file or stat.size > FILE_BYTES_MAX or bytes + stat.size > TOTAL_BYTES_MAX) {
            found.state = .partial;
            continue;
        }
        const grammar = present_grammar(trees, path) orelse {
            found.state = no_grammar;
            continue;
        };
        bytes += stat.size;
        const data = Io.Dir.cwd().readFileAlloc(io, full, arena, .limited(FILE_BYTES_MAX + 1)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                found.state = .partial;
                continue;
            },
        };
        const defs = try trees.grammar_defs(arena, grammar, data) orelse {
            found.state = no_grammar;
            continue;
        };
        if (!try rows.add_file(arena, path, data, defs, request.query)) found.state = .partial;
    }
    found.entries = try arena.dupe(Entry, rows.entries[0..rows.count]);
    return found;
}

/// The best rows so far: an exact name first, then the higher score, then the earlier one.
const Rows = struct {
    entries: [ROWS_MAX]Entry = undefined,
    scores: [ROWS_MAX]i32 = undefined,
    exacts: [ROWS_MAX]bool = undefined,
    count: u32 = 0,

    /// Ranks the definitions of one file; false: a row was dropped or a name cannot be a
    /// selector.
    fn add_file(rows: *Rows, arena: Allocator, path: []const u8, data: []const u8, defs: []const Def, query: []const u8) Allocator.Error!bool {
        var complete = true;
        var stack_buffer: [DEPTH_MAX]Open = undefined;
        var stack: std.ArrayList(Open) = .initBuffer(&stack_buffer);
        for (defs) |def| {
            while (stack.items.len > 0 and stack.items[stack.items.len - 1].last < def.first) _ = stack.pop();
            const parent: []const u8 = if (stack.items.len > 0) stack.items[stack.items.len - 1].name else "";
            const name = if (parent.len > 0) try std.mem.concat(arena, u8, &.{ parent, ".", def.name }) else def.name;
            stack.appendBounded(.{ .last = def.last, .name = name }) catch {};
            if (!selector_representable(name)) {
                complete = false;
                continue;
            }
            const score = search_rank.score(query, name) orelse continue;
            const exact = query.len > 0 and (std.mem.eql(u8, query, name) or std.mem.eql(u8, query, def.name));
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
            rows.entries[at] = .{ .path = path, .name = name, .kind = def.kind, .signature = signature_of(data, def.first), .line = def.first };
            rows.scores[at] = score;
            rows.exacts[at] = exact;
        }
        return complete;
    }

    const Open = struct { last: u32, name: []const u8 };
};

/// The candidate files under `scope` (a folder), relative to the root: the files whose text holds
/// the query's last dotted part, or every file for an empty query in a folder. None when no
/// search backend answers or the discovery does not end in DISCOVERY_MS_MAX.
fn discover(
    arena: Allocator,
    io: Io,
    searcher: ?*backends.Searcher,
    scope: []const u8,
    prefix: []const u8,
    query: []const u8,
    cancel: ?*const std.atomic.Value(bool),
) Error![]const []const u8 {
    const needle = if (std.mem.findScalarLast(u8, query, '.')) |cut| query[cut + 1 ..] else query;
    if (needle.len == 0 and prefix.len == 0) return &.{};
    const backend = searcher orelse return &.{};
    const stop: Stop = .after_ms(io, cancel, DISCOVERY_MS_MAX);
    const files_query: backends.Query = if (needle.len == 0) .list else .{ .grep = .{ .pattern = needle, .literal = true, .ignore_case = true } };
    const listed = backend.files(arena, scope, files_query, CANDIDATES_MAX, stop) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        error.Timeout => return &.{},
    } orelse return &.{};
    const paths = try arena.alloc([]const u8, @min(listed.paths.len, CANDIDATES_MAX));
    for (paths, listed.paths[0..paths.len]) |*path, relative| {
        path.* = if (prefix.len == 0) relative else try std.mem.concat(arena, u8, &.{ std.mem.trimEnd(u8, prefix, "/"), "/", relative });
    }
    return paths;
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

/// A relative path with no `..` part, at most PATH_BYTES_MAX bytes; empty is the root.
pub fn path_inside(path: []const u8) bool {
    if (path.len > PATH_BYTES_MAX) return false;
    if (path.len > 0 and (path[0] == '/' or path[0] == '\\' or path[0] == '~')) return false;
    if (std.mem.findScalar(u8, path, ':') != null and std.mem.findScalar(u8, path, '\\') != null) return false;
    var parts = std.mem.splitAny(u8, path, "/\\");
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return false;
    }
    return true;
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

test "symbols: a selector name, a path inside the root, a signature line" {
    try testing.expect(selector_representable("Parser.next"));
    try testing.expect(selector_representable("_a1.$b"));
    try testing.expect(!selector_representable("$functions"));
    try testing.expect(!selector_representable("impl A for B"));
    try testing.expect(!selector_representable("a..b"));
    try testing.expect(!selector_representable("1a"));
    try testing.expect(path_inside("src/a.zig"));
    try testing.expect(path_inside(""));
    try testing.expect(!path_inside("/etc/passwd"));
    try testing.expect(!path_inside("~/x"));
    try testing.expect(!path_inside("src/../../x"));
    try testing.expectEqualStrings("fn b() void {", signature_of("a\n  fn b() void {  \nc", 2));
    try testing.expectEqualStrings("", signature_of("a", 3));
}

test "symbols: the outline of one file, best first; a dotted name; hint and unavailable" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/a.zig", .data = "const Parser = struct {\n    fn next() void {}\n    fn peek() void {}\n};\nfn parse_all() void {}\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "notes.unknown_ext", .data = "x" });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(root);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var trees: TreeFinder = .{ .io = testing.io };
    defer trees.deinit();

    const next = try search(arena, testing.io, &trees, null, .{ .root = root, .path = "src/a.zig", .query = "next" }, null);
    try testing.expectEqual(State.ready, next.state);
    try testing.expectEqual(1, next.entries.len);
    try testing.expectEqualStrings("Parser.next", next.entries[0].name);
    try testing.expectEqualStrings("src/a.zig", next.entries[0].path);
    try testing.expectEqual(DefKind.method, next.entries[0].kind);
    try testing.expectEqual(2, next.entries[0].line);
    try testing.expectEqualStrings("fn next() void {}", next.entries[0].signature);

    const all = try search(arena, testing.io, &trees, null, .{ .root = root, .path = "src/a.zig", .query = "" }, null);
    try testing.expectEqual(4, all.entries.len);
    const parse = try search(arena, testing.io, &trees, null, .{ .root = root, .path = "src/a.zig", .query = "parse_all" }, null);
    try testing.expectEqualStrings("parse_all", parse.entries[0].name);

    const hint = try search(arena, testing.io, &trees, null, .{ .root = root, .path = "", .query = "" }, null);
    try testing.expectEqual(State.hint, hint.state);
    const unknown = try search(arena, testing.io, &trees, null, .{ .root = root, .path = "notes.unknown_ext", .query = "x" }, null);
    try testing.expectEqual(State.unavailable, unknown.state);
    const missing = try search(arena, testing.io, &trees, null, .{ .root = root, .path = "gone.zig", .query = "x" }, null);
    try testing.expectEqual(State.partial, missing.state);
    const outside = try search(arena, testing.io, &trees, null, .{ .root = root, .path = "../a.zig", .query = "x" }, null);
    try testing.expectEqual(State.partial, outside.state);
    try testing.expectEqual(0, outside.entries.len);
    // No search backend: the project-wide search finds no candidate and says partial.
    const project = try search(arena, testing.io, &trees, null, .{ .root = root, .path = "", .query = "next" }, null);
    try testing.expectEqual(State.partial, project.state);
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
    const found = try search(arena_state.allocator(), testing.io, &trees, null, .{ .root = root, .path = "many.zig", .query = "f" }, null);
    try testing.expectEqual(State.partial, found.state);
    try testing.expectEqual(ROWS_MAX, found.entries.len);
}
