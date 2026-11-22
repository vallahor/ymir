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
    var root = Io.Dir.cwd().openDir(io, request.root, .{ .iterate = true }) catch |err|
        switch (err) {
            error.Canceled => return error.Canceled,
            else => {
                found.state = .partial;
                return found;
            },
        };
    defer root.close(io);
    var candidates: []const Candidate = &.{};
    var budget: Budget = .{};
    const buffer = try arena.alloc(u8, FILE_BYTES_MAX + 1);
    if (request.path.len > 0) {
        // One open of the path: the kind of its handle decides, and that handle is read or
        // walked, never the path opened again by its name.
        const opened = confine.open_entry(io, root, request.path) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => {
                found.state = .partial;
                return found;
            },
        };
        switch (opened) {
            .file => |file| {
                defer file.close(io);
                const data = if (present_grammar(trees, request.path) == null)
                    null
                else
                    try budget.read(arena, io, file, buffer);
                candidates = try arena.dupe(Candidate, &.{.{ .path = request.path, .data = data }});
            },
            .folder => |scope| {
                defer scope.close(io);
                found.bind_path = true;
                found.state = .partial;
                candidates = try discover(arena, io, .{
                    .root = root,
                    .scope = scope,
                    .prefix = request.path,
                }, request.query, cancel, &budget);
            },
        }
    } else {
        found.state = .partial;
        candidates = try discover(arena, io, .{
            .root = root,
            .scope = root,
            .prefix = "",
        }, request.query, cancel, &budget);
    }

    var rows: Rows = .{};
    for (candidates) |candidate| {
        stop.check() catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Timeout => {
                found.state = .partial;
                break;
            },
        };
        const one_file = request.path.len > 0 and !found.bind_path;
        const no_grammar: State = if (one_file) .unavailable else .partial;
        const path = candidate.path;
        const grammar = present_grammar(trees, path) orelse {
            found.state = no_grammar;
            continue;
        };
        const data = candidate.data orelse {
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

/// A file to outline: its bytes come from the handle that selected it.
const Candidate = struct {
    /// Relative to the project root, with `/` separators.
    path: []const u8,
    /// null: the file did not read whole within the limits.
    data: ?[]const u8,
};

/// The bytes that one search read, against TOTAL_BYTES_MAX: the bytes read, not a size from an
/// earlier stat, so a file that grows counts what came.
const Budget = struct {
    used: u64 = 0,

    /// Counts `length` bytes that discovery read whole; false when they do not fit.
    fn take(budget: *Budget, length: usize) bool {
        assert(budget.used <= TOTAL_BYTES_MAX);
        if (length > TOTAL_BYTES_MAX - budget.used) return false;
        budget.used += length;
        return true;
    }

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
        const length = try read_counted(io, file, buffer[0..cap], &budget.used) orelse
            return null;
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

/// Where discovery starts: the project's handle, the held handle of the scope folder (the root's
/// own for the whole project) and the scope's path from the root.
const Place = struct {
    root: Io.Dir,
    scope: Io.Dir,
    prefix: []const u8,
};

/// The files under the scope that hold the last dotted part of `query` (every file for an empty
/// query), with their bytes. Paths stay relative to the project so an anchored rule in a parent
/// ignore file still matches when the search starts in a child.
fn discover(
    arena: Allocator,
    io: Io,
    place: Place,
    query: []const u8,
    cancel: ?*const std.atomic.Value(bool),
    budget: *Budget,
) Error![]const Candidate {
    const needle = if (std.mem.findScalarLast(u8, query, '.')) |cut| query[cut + 1 ..] else query;
    if (needle.len == 0 and place.prefix.len == 0) return &.{};
    var walk: Walk = .{
        .arena = arena,
        .io = io,
        .stop = .after_ms(io, cancel, DISCOVERY_MS_MAX),
        .needle = needle,
        .budget = budget,
        .buffer = try arena.alloc(u8, FILE_BYTES_MAX + 1),
        .found = try .initCapacity(arena, CANDIDATES_MAX),
    };
    walk.run(place) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        // The deadline ends the walk: the files found so far stay.
        error.Timeout => {},
    };
    return walk.found.items;
}

const WalkError = Allocator.Error || Stop.Error;

/// One open folder of the walk: its handle, its entries left and the ignore rules for them.
const Frame = struct {
    dir: Io.Dir,
    iterator: Io.Dir.Iterator,
    path: []const u8,
    level: ignore_module.Level,
};

/// How a file read in discovery came out.
const Part = union(enum) {
    /// No regular file opens by that name: it is missing, a link or a special file.
    missing,
    /// The read failed, or the file fills the buffer or what is left of DISCOVERY_BYTES_MAX:
    /// it may hold more.
    cut,
    /// The whole file: its length in the buffer.
    whole: usize,
};

/// A depth-first walk of the scope. Each folder opens from its parent's held handle, and each
/// file is read from the handle that its folder holds: no path is opened again by its name. At
/// most DISCOVERY_DEPTH_MAX folder handles and one file handle are open at a time.
const Walk = struct {
    arena: Allocator,
    io: Io,
    stop: Stop,
    needle: []const u8,
    budget: *Budget,
    rules: ignore_module.Ignore = .{},
    /// The bytes that discovery read, against DISCOVERY_BYTES_MAX.
    bytes: u64 = 0,
    /// FILE_BYTES_MAX + 1 bytes: one byte past the limit tells a file that is over it.
    buffer: []u8,
    found: std.ArrayList(Candidate),
    folders: u32 = 0,
    /// The entries read and the folders ended, against DISCOVERY_ENTRIES_MAX.
    steps: u32 = 0,

    fn run(walk: *Walk, place: Place) WalkError!void {
        var part_buffer: [confine.PARTS_MAX][]const u8 = undefined;
        const parts = confine.parts_of(place.prefix, confine.NATIVE, &part_buffer) catch return;
        var path: []const u8 = "";
        for (parts) |part| path = try join(walk.arena, path, part);
        const above = try walk.inherited(place.root, parts) orelse return;
        try walk.descend(place.scope, path, above);
    }

    /// The ignore level above the scope: `.git/info/exclude`, then the `.gitignore` of each
    /// folder from the root down to the scope's parent, each folder opened from its parent's
    /// handle. null: a rule file did not read whole, so nothing is walked.
    fn inherited(
        walk: *Walk,
        root: Io.Dir,
        parts: []const []const u8,
    ) WalkError!?ignore_module.Level {
        var level: ignore_module.Level = .none;
        try walk.stop.check();
        // Do not follow a .git link or consult metadata outside the project.
        if (confine.open_dir(walk.io, root, ".git/info")) |info| {
            defer info.close(walk.io);
            level = try walk.enter_ignore(info, "exclude", "", level) orelse return null;
        } else |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => {},
        }
        if (parts.len == 0) return level;
        var dir = root;
        var owned = false;
        defer if (owned) dir.close(walk.io);
        var base: []const u8 = "";
        for (parts[0 .. parts.len - 1]) |part| {
            level = try walk.enter_ignore(dir, ignore_module.FILE_NAME, base, level) orelse
                return null;
            try walk.stop.check();
            const child = confine.open_folder(walk.io, dir, part) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return null,
            };
            if (owned) dir.close(walk.io);
            dir = child;
            owned = true;
            base = try join(walk.arena, base, part);
        }
        return try walk.enter_ignore(dir, ignore_module.FILE_NAME, base, level);
    }

    /// Walks the held `scope` handle, the folder `path` from the root. A folder whose rules are
    /// not known is not entered.
    fn descend(
        walk: *Walk,
        scope: Io.Dir,
        path: []const u8,
        above: ignore_module.Level,
    ) WalkError!void {
        const frames = try walk.arena.alloc(Frame, DISCOVERY_DEPTH_MAX);
        const io = walk.io;
        const level = try walk.enter_ignore(scope, ignore_module.FILE_NAME, path, above) orelse
            return;
        frames[0] = .{ .dir = scope, .iterator = scope.iterate(), .path = path, .level = level };
        var depth: u32 = 1;
        // The scope's handle belongs to the caller; the deeper ones to the walk.
        defer if (depth > 1) {
            for (frames[1..depth]) |frame| frame.dir.close(io);
        };
        while (depth > 0) : (walk.steps += 1) {
            if (walk.found.items.len == CANDIDATES_MAX) return;
            if (walk.steps >= DISCOVERY_ENTRIES_MAX) return;
            try walk.stop.check();
            const frame = &frames[depth - 1];
            const next = frame.iterator.next(io) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => null,
            };
            const entry = next orelse {
                depth -= 1;
                if (depth > 0) frame.dir.close(io);
                continue;
            };
            if (entry.name.len == 0 or entry.name[0] == '.') continue;
            const child_path = try join(walk.arena, frame.path, entry.name);
            switch (entry.kind) {
                .directory => {
                    if (depth == DISCOVERY_DEPTH_MAX) continue;
                    if (walk.folders == DISCOVERY_FOLDERS_MAX) continue;
                    if (skipped_folder(entry.name)) continue;
                    const ignored = try walk.rules.ignored_until(
                        frame.level,
                        child_path,
                        true,
                        walk.stop,
                    );
                    if (ignored) continue;
                    const child = confine.open_folder(io, frame.dir, entry.name) catch |err|
                        switch (err) {
                            error.Canceled => return error.Canceled,
                            else => continue,
                        };
                    walk.folders += 1;
                    const child_level = walk.enter_ignore(
                        child,
                        ignore_module.FILE_NAME,
                        child_path,
                        frame.level,
                    ) catch |err| {
                        child.close(io);
                        return err;
                    } orelse {
                        child.close(io);
                        continue;
                    };
                    frames[depth] = .{
                        .dir = child,
                        .iterator = child.iterate(),
                        .path = child_path,
                        .level = child_level,
                    };
                    depth += 1;
                },
                .file => {
                    const ignored = try walk.rules.ignored_until(
                        frame.level,
                        child_path,
                        false,
                        walk.stop,
                    );
                    if (ignored) continue;
                    try walk.take(frame.dir, entry.name, child_path);
                },
                // A link, a FIFO, a device or a socket: never followed or read.
                else => {},
            }
        }
    }

    /// The level of the folder `base` (open as `dir`) from its ignore file `name`, under
    /// `parent`: `parent` when the file is missing. null: the rules are not known, because no
    /// ignore slot or bytes are left, or the file does not read whole (a cut text could end in a
    /// part of a pattern that looks whole). A slot is taken before the open.
    fn enter_ignore(
        walk: *Walk,
        dir: Io.Dir,
        name: []const u8,
        base: []const u8,
        parent: ignore_module.Level,
    ) WalkError!?ignore_module.Level {
        try walk.stop.check();
        if (!walk.rules.reserve()) return null;
        const length = switch (try walk.read(dir, name)) {
            .missing => {
                walk.rules.release();
                return parent;
            },
            .cut => return null,
            .whole => |length| length,
        };
        const text = try walk.arena.dupe(u8, walk.buffer[0..length]);
        return walk.rules.enter_text(walk.arena, text, base, parent, walk.stop);
    }

    /// Reads the file `name` in `dir` once: it is a candidate when it holds the needle (ASCII
    /// case ignored; any file for an empty needle), with its bytes when they fit the budget.
    fn take(walk: *Walk, dir: Io.Dir, name: []const u8, path: []const u8) WalkError!void {
        assert(walk.found.items.len < CANDIDATES_MAX);
        const length = switch (try walk.read(dir, name)) {
            .missing, .cut => return,
            .whole => |length| length,
        };
        const text = walk.buffer[0..length];
        if (walk.needle.len > 0) {
            if (std.ascii.findIgnoreCase(text, walk.needle) == null) return;
        }
        const data = if (walk.budget.take(length)) try walk.arena.dupe(u8, text) else null;
        walk.found.appendAssumeCapacity(.{ .path = path, .data = data });
    }

    /// The regular file `name` in `dir`, read into `buffer`; its bytes count in `bytes`.
    fn read(walk: *Walk, dir: Io.Dir, name: []const u8) Error!Part {
        assert(walk.bytes <= DISCOVERY_BYTES_MAX);
        const left = DISCOVERY_BYTES_MAX - walk.bytes;
        if (left == 0) return .cut;
        const file = confine.open_regular(walk.io, dir, name) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return .missing,
        };
        defer file.close(walk.io);
        const cap: usize = @intCast(@min(walk.buffer.len, left));
        const length = try read_counted(walk.io, file, walk.buffer[0..cap], &walk.bytes) orelse
            return .cut;
        if (length == cap) return .cut;
        return .{ .whole = length };
    }
};

/// `name` under the folder `path`; `name` alone under the top.
fn join(arena: Allocator, path: []const u8, name: []const u8) Allocator.Error![]const u8 {
    if (path.len == 0) return arena.dupe(u8, name);
    return std.mem.concat(arena, u8, &.{ path, "/", name });
}

/// Reads `file` from its start into `buffer` and counts the bytes in `used`; null when the read
/// fails. A failed read may have taken bytes before its error: it counts the whole buffer.
fn read_counted(io: Io, file: Io.File, buffer: []u8, used: *u64) Error!?usize {
    const length = file.readPositionalAll(io, buffer, 0) catch |err| {
        used.* += buffer.len;
        return switch (err) {
            error.Canceled => error.Canceled,
            else => null,
        };
    };
    assert(length <= buffer.len);
    used.* += length;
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
    var scope = try confine.open_dir(io, tmp.dir, "src/sub");
    defer scope.close(io);
    for ([_][]const u8{ "", "answer" }) |query| {
        var budget: Budget = .{};
        const found = try discover(
            arena_state.allocator(),
            io,
            .{ .root = tmp.dir, .scope = scope, .prefix = "src/./sub" },
            query,
            null,
            &budget,
        );
        try testing.expectEqual(1, found.len);
        try testing.expectEqualStrings("src/sub/kept.zig", found[0].path);
        try testing.expectEqualStrings("fn answer() void {}\n", found[0].data.?);
    }
}

test "symbols: discovery walks the held scope handle, never the scope's name again" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.createDirPath(io, "outside");
    const inside = "fn secret_inside() void {}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "src/own.zig", .data = inside });
    const outside = "fn secret_outside() void {}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/far.zig", .data = outside });
    const opened = try confine.open_entry(io, tmp.dir, "src");
    try testing.expect(opened == .folder);
    defer opened.folder.close(io);
    // After the open, the scope's name moves to a link that leads to another folder.
    try tmp.dir.rename("src", tmp.dir, "moved", io);
    try tmp.dir.symLink(io, "outside", "src", .{ .is_directory = true });
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var budget: Budget = .{};
    const found = try discover(
        arena_state.allocator(),
        io,
        .{ .root = tmp.dir, .scope = opened.folder, .prefix = "src" },
        "secret",
        null,
        &budget,
    );
    try testing.expectEqual(1, found.len);
    try testing.expectEqualStrings("src/own.zig", found[0].path);
    // The bytes come from the handle that selected the file: no second open by its path.
    try testing.expectEqualStrings(inside, found[0].data.?);
    try testing.expectEqual(inside.len, budget.used);
}

test "symbols: a read counts its bytes, and a failed read counts its whole buffer" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "0123456789" });
    const file = try confine.open_file(io, tmp.dir, "a.zig");
    defer file.close(io);
    var buffer: [4]u8 = undefined;
    var used: u64 = 0;
    try testing.expectEqual(4, (try read_counted(io, file, &buffer, &used)).?);
    try testing.expectEqual(4, used);
    // A folder's handle fails as a file. The bytes before the error are not known: all count.
    var folder = try tmp.dir.openDir(io, ".", .{});
    defer folder.close(io);
    const not_file: Io.File = .{ .handle = folder.handle, .flags = .{ .nonblocking = false } };
    try testing.expectEqual(null, try read_counted(io, not_file, &buffer, &used));
    try testing.expectEqual(8, used);
}

test "symbols: an ignore file cut by the byte cap is not used, and its folder is not walked" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/own.zig", .data = "fn own_thing() void {}\n" });
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The read stops one byte past FILE_BYTES_MAX, inside the last pattern: `own.zig` would
    // look like the whole pattern `own.z`, which keeps own.zig.
    const cut = FILE_BYTES_MAX + 1 - "\nown.z".len;
    const text = try arena.alloc(u8, cut + "\nown.zig\n".len);
    @memset(text[0..cut], '#');
    @memcpy(text[cut..], "\nown.zig\n");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/.gitignore", .data = text });
    var scope = try confine.open_dir(io, tmp.dir, "src");
    defer scope.close(io);
    const place: Place = .{ .root = tmp.dir, .scope = scope, .prefix = "src" };
    var budget: Budget = .{};
    try testing.expectEqual(0, (try discover(arena, io, place, "own", null, &budget)).len);
    // Negative: the same pattern read whole is used, and it keeps own.zig.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/.gitignore", .data = "own.z\n" });
    const found = try discover(arena, io, place, "own", null, &budget);
    try testing.expectEqual(1, found.len);
    try testing.expectEqualStrings("src/own.zig", found[0].path);
}

test "symbols: a passed stop or a cancel opens no ignore file" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".git/info");
    try tmp.dir.createDirPath(io, "src/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/info/exclude", .data = "a.zig\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "b.zig\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/.gitignore", .data = "c.zig\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sub/own.zig", .data = "fn own() void {}\n" });
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var budget: Budget = .{};
    var walk: Walk = .{
        .arena = arena,
        .io = io,
        .stop = .{
            .io = io,
            .deadline = .fromNow(io, .{ .raw = .fromMilliseconds(-1), .clock = .awake }),
        },
        .needle = "own",
        .budget = &budget,
        .buffer = try arena.alloc(u8, FILE_BYTES_MAX + 1),
        .found = try .initCapacity(arena, CANDIDATES_MAX),
    };
    const parts = [_][]const u8{ "src", "sub" };
    try testing.expectError(error.Timeout, walk.inherited(tmp.dir, &parts));
    try testing.expectEqual(0, walk.rules.files_read);
    try testing.expectEqual(0, walk.bytes);
    // A cancel before the walk: discovery ends with no file found.
    var cancel: std.atomic.Value(bool) = .init(true);
    var scope = try confine.open_dir(io, tmp.dir, "src/sub");
    defer scope.close(io);
    try testing.expectError(error.Canceled, discover(
        arena,
        io,
        .{ .root = tmp.dir, .scope = scope, .prefix = "src/sub" },
        "own",
        &cancel,
        &budget,
    ));
    try testing.expectEqual(0, budget.used);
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
