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
const Stop = @import("../search/stop.zig");
const confine = @import("../search/confine.zig");
const Ignore = @import("../search/ignore.zig");
const skipped_folder = @import("../harness/files.zig").skipped_folder;
const grammars = @import("../syntax/grammars.zig");
const TreeFinder = @import("../syntax/tree_finder.zig");
const Finder = @import("../scout/finder.zig");

const Def = Finder.Def;
pub const DefKind = Finder.DefKind;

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
    var part_buffer: [confine.PARTS_MAX][]const u8 = undefined;
    const parts = confine.parts_of(request.path, confine.NATIVE, &part_buffer) catch {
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
    const discovery_stop: Stop = .after_ms(io, cancel, DISCOVERY_MS_MAX);
    var walk: Walk = try .init(arena, io, discovery_stop, request.query, &budget);
    // One descent from the root: the path's handle is read or walked, never the path opened
    // again by its name, and the rules above it come from the handles of that descent.
    const scope = walk.open_scope(root, parts, stop) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        // The search deadline passed, or a part does not open: no file is read.
        else => {
            found.state = .partial;
            return found;
        },
    };
    switch (scope.opened) {
        .file => |file| {
            defer file.close(io);
            const data = if (present_grammar(trees, request.path) == null)
                null
            else
                try budget.read(arena, io, file, walk.buffer, stop);
            candidates = try arena.dupe(Candidate, &.{.{ .path = request.path, .data = data }});
        },
        .folder => |dir| {
            defer dir.close(io);
            found.bind_path = request.path.len > 0;
            found.state = .partial;
            if (request.path.len > 0 or walk.needle.len > 0) {
                if (scope.above) |above| {
                    candidates = try walk.discover(dir, scope.path, above, @intCast(parts.len));
                }
            }
        },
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
    /// fills what is left of the budget (it may hold more), when it does not read, or when the
    /// deadline passes. The read never passes the budget. `buffer` holds FILE_BYTES_MAX + 1
    /// bytes.
    fn read(
        budget: *Budget,
        arena: Allocator,
        io: Io,
        file: Io.File,
        buffer: []u8,
        stop: Stop,
    ) Error!?[]const u8 {
        assert(buffer.len == FILE_BYTES_MAX + 1);
        assert(budget.used <= TOTAL_BYTES_MAX);
        const left = TOTAL_BYTES_MAX - budget.used;
        if (left == 0) return null;
        // One byte past the file limit tells a file that is over it, when the budget has it.
        const cap: usize = @intCast(@min(FILE_BYTES_MAX + 1, left));
        const counted = read_counted(io, file, buffer[0..cap], &budget.used, stop) catch |err|
            switch (err) {
                error.Canceled => return error.Canceled,
                error.Timeout => return null,
            };
        const length = counted orelse return null;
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
            stack.appendBounded(.{ .last = def.last, .name = name }) catch |err| switch (err) {
                error.OutOfMemory => {},
            };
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

const WalkError = Allocator.Error || Stop.Error;

const ScopeError = Allocator.Error || confine.OpenError || Stop.Error;

/// The mention's path as one descent from the root opened it.
const Scope = struct {
    opened: confine.Opened,
    /// The path from the root, with `/` separators.
    path: []const u8,
    /// The ignore level above the last part, from the handles of the same descent; null: the
    /// rules are not known (a rule file did not read whole, or the deadline passed).
    above: ?Ignore.Level,
};

/// One open folder of the walk: its handle, its entries left and the ignore rules for them.
const Frame = struct {
    dir: Io.Dir,
    iterator: Io.Dir.Iterator,
    path: []const u8,
    /// The parts of `path`, against confine.PARTS_MAX.
    parts: u32,
    level: Ignore.Level,
};

/// How a file read in discovery came out.
const Part = union(enum) {
    /// No entry has that name, or it is a link or a special file: never read.
    absent,
    /// The file is there but does not open or read, or it fills the buffer or what is left of
    /// DISCOVERY_BYTES_MAX: it may hold more.
    cut,
    /// The whole file: its length in the buffer.
    whole: u32,
};

/// A depth-first walk of the scope. Each folder opens from its parent's held handle, and each
/// file is read from the handle that its folder holds: no path is opened again by its name. At
/// most DISCOVERY_DEPTH_MAX folder handles and one file handle are open at a time.
const Walk = struct {
    arena: Allocator,
    io: Io,
    stop: Stop,
    /// The last dotted part of the query: a candidate holds it (any file when empty).
    needle: []const u8,
    budget: *Budget,
    rules: Ignore = .{},
    /// The bytes that discovery read, against DISCOVERY_BYTES_MAX.
    bytes: u64 = 0,
    /// FILE_BYTES_MAX + 1 bytes: one byte past the limit tells a file that is over it.
    buffer: []u8,
    found: std.ArrayList(Candidate),
    folders: u32 = 0,
    /// The entries read and the folders ended, against DISCOVERY_ENTRIES_MAX.
    steps: u32 = 0,

    fn init(
        arena: Allocator,
        io: Io,
        stop: Stop,
        query: []const u8,
        budget: *Budget,
    ) Allocator.Error!Walk {
        const cut = std.mem.findScalarLast(u8, query, '.');
        return .{
            .arena = arena,
            .io = io,
            .stop = stop,
            .needle = if (cut) |at| query[at + 1 ..] else query,
            .budget = budget,
            .buffer = try arena.alloc(u8, FILE_BYTES_MAX + 1),
            .found = try .initCapacity(arena, CANDIDATES_MAX),
        };
    }

    /// Opens `parts` from `root`, each part from its parent's held handle, and reads on the way
    /// `.git/info/exclude` and the `.gitignore` of each folder above the last part. The rules
    /// come from the same handles that lead to the scope, so a parent swapped later never
    /// lends its rules. The caller closes the opened handle. `stop` is the search's own stop:
    /// it is checked before each open, also once the rules are not known, so a cancel or its
    /// deadline ends the descent with an error, never with a folder to walk.
    fn open_scope(
        walk: *Walk,
        root: Io.Dir,
        parts: []const []const u8,
        stop: Stop,
    ) ScopeError!Scope {
        assert(parts.len <= confine.PARTS_MAX);
        // The whole path before any open: nothing fails after the last part opens.
        const path = try std.mem.join(walk.arena, "/", parts);
        var above: ?Ignore.Level = .none;
        try stop.check();
        // Repository metadata opens only while the rules can still be known.
        if (walk.stop.check()) |_| {
            // Do not follow a .git link or consult metadata outside the project.
            if (confine.open_dir(walk.io, root, ".git/info")) |info| {
                defer info.close(walk.io);
                above = try walk.collect(info, "exclude", "", above);
            } else |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.Missing, error.Skipped => {},
                else => above = null,
            }
        } else |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Timeout => above = null,
        }
        if (parts.len == 0) {
            try stop.check();
            const top = try confine.open_dir(walk.io, root, "");
            return .{ .opened = .{ .folder = top }, .path = path, .above = above };
        }
        var dir = root;
        var owned = false;
        defer if (owned) dir.close(walk.io);
        // The end of the path of the parts opened so far.
        var end: usize = 0;
        for (parts[0 .. parts.len - 1], 0..) |part, index| {
            assert(part.len > 0);
            above = try walk.collect(dir, Ignore.FILE_NAME, path[0..end], above);
            try stop.check();
            const child = try confine.open_folder(walk.io, dir, part);
            if (owned) dir.close(walk.io);
            dir = child;
            owned = true;
            if (index > 0) end += 1;
            end += part.len;
        }
        above = try walk.collect(dir, Ignore.FILE_NAME, path[0..end], above);
        try stop.check();
        const opened = try confine.open_child(walk.io, dir, parts[parts.len - 1]);
        return .{ .opened = opened, .path = path, .above = above };
    }

    /// `enter_ignore` on the way to the scope: null once the rules are not known. The deadline
    /// makes them not known; it does not end the descent, so a file mention still opens.
    fn collect(
        walk: *Walk,
        dir: Io.Dir,
        name: []const u8,
        base: []const u8,
        level: ?Ignore.Level,
    ) Error!?Ignore.Level {
        const known = level orelse return null;
        return walk.enter_ignore(dir, name, base, known) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Canceled => error.Canceled,
            error.Timeout => null,
        };
    }

    /// The candidates under the held `scope` handle, the folder `path` of `parts` parts. The
    /// deadline ends the walk: the files found so far stay.
    fn discover(
        walk: *Walk,
        scope: Io.Dir,
        path: []const u8,
        above: Ignore.Level,
        parts: u32,
    ) Error![]const Candidate {
        walk.descend(scope, path, above, parts) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            error.Timeout => {},
        };
        return walk.found.items;
    }

    /// Walks the held `scope` handle. A folder whose rules are not known is not entered, and no
    /// entry whose path is longer than a request may name (confine.PATH_BYTES_MAX bytes,
    /// confine.PARTS_MAX parts) is opened.
    fn descend(
        walk: *Walk,
        scope: Io.Dir,
        path: []const u8,
        above: Ignore.Level,
        parts: u32,
    ) WalkError!void {
        assert(parts <= confine.PARTS_MAX);
        const frames = try walk.arena.alloc(Frame, DISCOVERY_DEPTH_MAX);
        const io = walk.io;
        const level = try walk.enter_ignore(scope, Ignore.FILE_NAME, path, above) orelse
            return;
        frames[0] = .{
            .dir = scope,
            .iterator = scope.iterate(),
            .path = path,
            .parts = parts,
            .level = level,
        };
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
            // The path a later request names: it must pass that request's text check.
            const separator: usize = if (frame.path.len > 0) 1 else 0;
            if (frame.path.len + separator + entry.name.len > confine.PATH_BYTES_MAX) continue;
            if (frame.parts == confine.PARTS_MAX) continue;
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
                        Ignore.FILE_NAME,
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
                        .parts = frame.parts + 1,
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
    /// `parent`: `parent` when the file is absent. null: the rules are not known, because no
    /// ignore slot or bytes are left, or the file is there but does not open or read whole (a
    /// cut text could end in a part of a pattern that looks whole). A slot is taken before the
    /// open.
    fn enter_ignore(
        walk: *Walk,
        dir: Io.Dir,
        name: []const u8,
        base: []const u8,
        parent: Ignore.Level,
    ) WalkError!?Ignore.Level {
        try walk.stop.check();
        if (!walk.rules.reserve()) return null;
        const length = switch (try walk.read(dir, name)) {
            .absent => {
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
            .absent, .cut => return,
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
    fn read(walk: *Walk, dir: Io.Dir, name: []const u8) WalkError!Part {
        assert(walk.bytes <= DISCOVERY_BYTES_MAX);
        const left = DISCOVERY_BYTES_MAX - walk.bytes;
        if (left == 0) return .cut;
        const file = confine.open_regular(walk.io, dir, name) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Missing, error.Skipped => return .absent,
            else => return .cut,
        };
        defer file.close(walk.io);
        const capped = @min(walk.buffer.len, left);
        assert(capped <= DISCOVERY_BYTES_MAX);
        const cap: u32 = @intCast(capped);
        const buffer = walk.buffer[0..cap];
        const length = try read_counted(walk.io, file, buffer, &walk.bytes, walk.stop) orelse
            return .cut;
        if (length == cap) return .cut;
        assert(length < cap);
        return .{ .whole = @intCast(length) };
    }
};

/// `name` under the folder `path`; `name` alone under the top.
fn join(arena: Allocator, path: []const u8, name: []const u8) Allocator.Error![]const u8 {
    if (path.len == 0) return arena.dupe(u8, name);
    return std.mem.concat(arena, u8, &.{ path, "/", name });
}

/// The most bytes one read takes, so a large file reads in steps with a stop check between.
const READ_CHUNK_BYTES: usize = 64 << 10;

/// Reads `file` from its start into `buffer` in reads of at most READ_CHUNK_BYTES, with a stop
/// check before each, and counts the bytes in `used`; null when a read fails. A failed read may
/// have taken bytes before its error: it counts the rest of the buffer.
fn read_counted(
    io: Io,
    file: Io.File,
    buffer: []u8,
    used: *u64,
    stop: Stop,
) Stop.Error!?usize {
    var length: usize = 0;
    var reads: usize = 0;
    while (length < buffer.len) : (reads += 1) {
        // Each read before the end takes at least one byte.
        assert(reads <= buffer.len);
        try stop.check();
        const chunk = buffer[length..][0..@min(READ_CHUNK_BYTES, buffer.len - length)];
        const count = file.readPositional(io, &.{chunk}, length) catch |err| {
            used.* += buffer.len - length;
            return switch (err) {
                error.Canceled => error.Canceled,
                else => null,
            };
        };
        assert(count <= chunk.len);
        used.* += count;
        if (count == 0) break;
        length += count;
    }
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
    // skip: requires POSIX (not supported on Windows).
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
    // skip: requires POSIX (not supported on Windows).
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
    // skip: requires POSIX (not supported on Windows).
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

/// Discovery under `path` as `search` runs it, with no deadline: one descent from `root`, then
/// the walk of the scope's held handle.
fn discover_in(
    arena: Allocator,
    io: Io,
    root: Io.Dir,
    path: []const u8,
    query: []const u8,
    cancel: ?*const std.atomic.Value(bool),
    budget: *Budget,
) ![]const Candidate {
    var walk: Walk = try .init(arena, io, .{ .io = io, .flag = cancel }, query, budget);
    var part_buffer: [confine.PARTS_MAX][]const u8 = undefined;
    const parts = try confine.parts_of(path, confine.NATIVE, &part_buffer);
    const scope = try walk.open_scope(root, parts, .{ .io = io, .flag = cancel });
    const dir = switch (scope.opened) {
        .file => |file| {
            file.close(io);
            return error.TestUnexpectedResult;
        },
        .folder => |dir| dir,
    };
    defer dir.close(io);
    const above = scope.above orelse return &.{};
    return walk.discover(dir, scope.path, above, @intCast(parts.len));
}

const PASSED_MS: i64 = -1;

fn passed_stop(io: Io) Stop {
    return .{
        .io = io,
        .deadline = .fromNow(io, .{ .raw = .fromMilliseconds(PASSED_MS), .clock = .awake }),
    };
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
    const arena = arena_state.allocator();
    for ([_][]const u8{ "", "answer" }) |query| {
        var budget: Budget = .{};
        const found = try discover_in(arena, io, tmp.dir, "src/./sub", query, null, &budget);
        try testing.expectEqual(1, found.len);
        try testing.expectEqualStrings("src/sub/kept.zig", found[0].path);
        try testing.expectEqualStrings("fn answer() void {}\n", found[0].data.?);
    }
}

test "symbols: the rules above a nested scope come from the descent that opened it" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "a/b/c");
    try tmp.dir.writeFile(io, .{ .sub_path = "a/.gitignore", .data = "/b/c/hidden.zig\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a/b/.gitignore", .data = "/c/hidden_too.zig\n" });
    const names = [_][]const u8{ "a/b/c/hidden.zig", "a/b/c/hidden_too.zig", "a/b/c/shown.zig" };
    for (names) |name| {
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "fn answer() void {}\n" });
    }
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var budget: Budget = .{};
    var walk: Walk = try .init(arena_state.allocator(), io, .{ .io = io }, "answer", &budget);
    const parts = [_][]const u8{ "a", "b", "c" };
    const scope = try walk.open_scope(tmp.dir, &parts, .{ .io = io });
    try testing.expect(scope.opened == .folder);
    defer scope.opened.folder.close(io);
    // After the descent, the parents move away and new ones with other rules take their names.
    try tmp.dir.rename("a", tmp.dir, "old", io);
    try tmp.dir.createDirPath(io, "a/b/c");
    try tmp.dir.writeFile(io, .{ .sub_path = "a/.gitignore", .data = "/b/c/shown.zig\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a/b/.gitignore", .data = "\n" });
    const found = try walk.discover(scope.opened.folder, scope.path, scope.above.?, parts.len);
    try testing.expectEqual(1, found.len);
    try testing.expectEqualStrings("a/b/c/shown.zig", found[0].path);
}

test "symbols: discovery walks the held scope handle, never the scope's name again" {
    // skip: requires POSIX (not supported on Windows).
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
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var budget: Budget = .{};
    var walk: Walk = try .init(arena_state.allocator(), io, .{ .io = io }, "secret", &budget);
    const parts = [_][]const u8{"src"};
    const scope = try walk.open_scope(tmp.dir, &parts, .{ .io = io });
    try testing.expect(scope.opened == .folder);
    defer scope.opened.folder.close(io);
    // After the open, the scope's name moves to a link that leads to another folder.
    try tmp.dir.rename("src", tmp.dir, "moved", io);
    try tmp.dir.symLink(io, "outside", "src", .{ .is_directory = true });
    const found = try walk.discover(scope.opened.folder, scope.path, scope.above.?, parts.len);
    try testing.expectEqual(1, found.len);
    try testing.expectEqualStrings("src/own.zig", found[0].path);
    // The bytes come from the handle that selected the file: no second open by its path.
    try testing.expectEqualStrings(inside, found[0].data.?);
    try testing.expectEqual(inside.len, budget.used);
}

test "symbols: a read counts its bytes, and a failed read counts its whole buffer" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "0123456789" });
    const file = try confine.open_file(io, tmp.dir, "a.zig");
    defer file.close(io);
    const open: Stop = .{ .io = io };
    var buffer: [4]u8 = undefined;
    var used: u64 = 0;
    try testing.expectEqual(4, (try read_counted(io, file, &buffer, &used, open)).?);
    try testing.expectEqual(4, used);
    // A folder's handle fails as a file. The bytes before the error are not known: all count.
    var folder = try tmp.dir.openDir(io, ".", .{});
    defer folder.close(io);
    const not_file: Io.File = .{ .handle = folder.handle, .flags = .{ .nonblocking = false } };
    try testing.expectEqual(null, try read_counted(io, not_file, &buffer, &used, open));
    try testing.expectEqual(8, used);
}

test "symbols: a large read goes in chunks with a stop check before each" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const data = try arena.alloc(u8, 3 * READ_CHUNK_BYTES + 5);
    @memset(data, 'x');
    try tmp.dir.writeFile(io, .{ .sub_path = "big.zig", .data = data });
    const file = try confine.open_file(io, tmp.dir, "big.zig");
    defer file.close(io);
    const buffer = try arena.alloc(u8, data.len + 1);
    var used: u64 = 0;
    // An open stop: four chunks to the end of the file, each counted.
    const length = try read_counted(io, file, buffer, &used, .{ .io = io });
    try testing.expectEqual(data.len, length.?);
    try testing.expectEqual(data.len, used);
    // A passed stop: the check before the first chunk ends the read, and nothing more counts.
    try testing.expectError(error.Timeout, read_counted(io, file, buffer, &used, passed_stop(io)));
    try testing.expectEqual(data.len, used);
    // A cancel: the same check ends the read with error.Canceled.
    var cancel: std.atomic.Value(bool) = .init(true);
    const canceled: Stop = .{ .io = io, .flag = &cancel };
    try testing.expectError(error.Canceled, read_counted(io, file, buffer, &used, canceled));
    try testing.expectEqual(data.len, used);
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
    var budget: Budget = .{};
    const cut_found = try discover_in(arena, io, tmp.dir, "src", "own", null, &budget);
    try testing.expectEqual(0, cut_found.len);
    // Negative: the same pattern read whole is used, and it keeps own.zig.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/.gitignore", .data = "own.z\n" });
    const found = try discover_in(arena, io, tmp.dir, "src", "own", null, &budget);
    try testing.expectEqual(1, found.len);
    try testing.expectEqualStrings("src/own.zig", found[0].path);
}

test "symbols: an ignore file that does not open keeps its folder out of the walk" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    // The owner of the file can read it whatever its mode only as root.
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/sub");
    const own = "fn own_thing() void {}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sub/own.zig", .data = own });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sub/.gitignore", .data = "own.zig\n" });
    const locked = try tmp.dir.openFile(io, "src/sub/.gitignore", .{});
    try testing.expectEqual(0, std.c.fchmod(locked.handle, 0));
    locked.close(io);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The rules are not known: as absent they would show own.zig, which they hide.
    for ([_][]const u8{ "src", "src/sub" }) |path| {
        var budget: Budget = .{};
        const locked_found = try discover_in(arena, io, tmp.dir, path, "own", null, &budget);
        try testing.expectEqual(0, locked_found.len);
    }
    // Negative: a missing ignore file is absent, and the folder is walked.
    try tmp.dir.deleteFile(io, "src/sub/.gitignore");
    var budget: Budget = .{};
    const found = try discover_in(arena, io, tmp.dir, "src", "own", null, &budget);
    try testing.expectEqual(1, found.len);
    try testing.expectEqualStrings("src/sub/own.zig", found[0].path);
}

test "symbols: discovery names no path past the length or part limits of a request" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = "fn limit() void {}\n";
    // Length: a scope of 4 parts of 250 bytes (1003 bytes). A 20-byte name makes a path of
    // PATH_BYTES_MAX bytes; a 21-byte name one byte more.
    var long_buffer: [4 * 251 - 1]u8 = undefined;
    for (0..4) |index| {
        @memset(long_buffer[index * 251 ..][0..250], @intCast('a' + index));
        if (index < 3) long_buffer[index * 251 + 250] = '/';
    }
    const long = &long_buffer;
    try tmp.dir.createDirPath(io, long);
    var long_dir = try tmp.dir.openDir(io, long, .{});
    defer long_dir.close(io);
    try long_dir.writeFile(io, .{ .sub_path = "ffffffffffffffff.zig", .data = source });
    try long_dir.writeFile(io, .{ .sub_path = "ggggggggggggggggg.zig", .data = source });
    var budget: Budget = .{};
    const long_found = try discover_in(arena, io, tmp.dir, long, "limit", null, &budget);
    try testing.expectEqual(1, long_found.len);
    try testing.expectEqual(confine.PATH_BYTES_MAX, long_found[0].path.len);
    try confine.check_text(long_found[0].path);
    // Parts: a scope of PARTS_MAX - 1 parts. A file in it has PARTS_MAX parts; a file in a
    // folder below it has one part more.
    var parts_buffer: [2 * confine.PARTS_MAX]u8 = undefined;
    for (0..confine.PARTS_MAX - 1) |index| {
        parts_buffer[2 * index] = 'p';
        parts_buffer[2 * index + 1] = '/';
    }
    const deep = parts_buffer[0 .. 2 * (confine.PARTS_MAX - 1) - 1];
    try tmp.dir.createDirPath(io, deep);
    var deep_dir = try tmp.dir.openDir(io, deep, .{});
    defer deep_dir.close(io);
    try deep_dir.createDirPath(io, "q");
    try deep_dir.writeFile(io, .{ .sub_path = "f.zig", .data = source });
    try deep_dir.writeFile(io, .{ .sub_path = "q/g.zig", .data = source });
    budget = .{};
    const deep_found = try discover_in(arena, io, tmp.dir, deep, "limit", null, &budget);
    try testing.expectEqual(1, deep_found.len);
    try testing.expect(std.mem.endsWith(u8, deep_found[0].path, "/p/f.zig"));
    const separators = std.mem.countScalar(u8, deep_found[0].path, '/');
    try testing.expectEqual(confine.PARTS_MAX - 1, separators);
    try confine.check_text(deep_found[0].path);
}

/// The lowest free handle: POSIX gives the lowest one to each open, so a handle left open by a
/// call moves it.
fn lowest_free_handle(io: Io, dir: Io.Dir) !Io.File.Handle {
    const file = try dir.createFile(io, "probe", .{});
    defer file.close(io);
    return file.handle;
}

test "symbols: a failed allocation in the descent leaves no handle open" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "a/b/c");
    try tmp.dir.writeFile(io, .{ .sub_path = "a/.gitignore", .data = "x.zig\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a/b/.gitignore", .data = "y.zig\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a/b/c/leaf.zig", .data = "fn leaf() void {}\n" });
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const baseline = try lowest_free_handle(io, tmp.dir);
    const parts = [_][]const u8{ "a", "b", "c", "leaf.zig" };
    // Each allocation of the descent fails in turn, the path join first; the last run has
    // none left to fail and opens the file.
    var opened = false;
    for (0..64) |fail_index| {
        var failing: testing.FailingAllocator = .init(arena, .{ .fail_index = fail_index });
        var budget: Budget = .{};
        var walk: Walk = try .init(arena, io, .{ .io = io }, "leaf", &budget);
        walk.arena = failing.allocator();
        if (walk.open_scope(tmp.dir, &parts, .{ .io = io })) |scope| {
            try testing.expect(fail_index > 0);
            try testing.expect(scope.opened == .file);
            try testing.expectEqualStrings("a/b/c/leaf.zig", scope.path);
            scope.opened.file.close(io);
            opened = true;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
        }
        try testing.expectEqual(baseline, try lowest_free_handle(io, tmp.dir));
        if (opened) break;
    }
    try testing.expect(opened);
}

test "symbols: a cancel ends the descent with an error, also once the rules are not known" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".git/info");
    try tmp.dir.createDirPath(io, "src/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/info/exclude", .data = "a.zig\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sub/own.zig", .data = "fn own() void {}\n" });
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cancel: std.atomic.Value(bool) = .init(true);
    const canceled: Stop = .{ .io = io, .flag = &cancel };
    const parts = [_][]const u8{ "src", "sub" };
    // The discovery deadline passed, so no rule is known: the cancel still ends the descent.
    for ([_][]const []const u8{ &parts, &.{} }) |scope_parts| {
        var budget: Budget = .{};
        var walk: Walk = try .init(arena, io, passed_stop(io), "own", &budget);
        try testing.expectError(error.Canceled, walk.open_scope(tmp.dir, scope_parts, canceled));
        try testing.expectEqual(0, walk.rules.files_read);
    }
    // The same cancel through the search: an error, never an empty partial folder answer.
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var trees: TreeFinder = .{ .io = io };
    defer trees.deinit();
    const request: Request = .{ .root = root, .path = "src/sub", .query = "own" };
    try testing.expectError(error.Canceled, search(arena, io, &trees, request, &cancel));
    // Negative: with no cancel, the descent opens the folder with its rules not known.
    var budget: Budget = .{};
    var walk: Walk = try .init(arena, io, passed_stop(io), "own", &budget);
    const scope = try walk.open_scope(tmp.dir, &parts, .{ .io = io });
    try testing.expect(scope.opened == .folder);
    defer scope.opened.folder.close(io);
    try testing.expectEqual(null, scope.above);
}

test "symbols: the discovery deadline and the search deadline end a file mention apart" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src");
    const source = "fn own() void {}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "src/own.zig", .data = source });
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parts = [_][]const u8{ "src", "own.zig" };
    // The discovery deadline: the rules are not known, but the file opens and reads whole.
    var budget: Budget = .{};
    var walk: Walk = try .init(arena, io, passed_stop(io), "own", &budget);
    const scope = try walk.open_scope(tmp.dir, &parts, .{ .io = io });
    try testing.expect(scope.opened == .file);
    defer scope.opened.file.close(io);
    try testing.expectEqual(null, scope.above);
    const data = try budget.read(arena, io, scope.opened.file, walk.buffer, .{ .io = io });
    try testing.expectEqualStrings(source, data.?);
    // The search deadline: the descent ends before any open, with error.Timeout.
    var late_budget: Budget = .{};
    var late: Walk = try .init(arena, io, .{ .io = io }, "own", &late_budget);
    try testing.expectError(error.Timeout, late.open_scope(tmp.dir, &parts, passed_stop(io)));
    try testing.expectEqual(0, late.rules.files_read);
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
    var walk: Walk = try .init(arena, io, passed_stop(io), "own", &budget);
    const parts = [_][]const u8{ "src", "sub" };
    const scope = try walk.open_scope(tmp.dir, &parts, .{ .io = io });
    try testing.expect(scope.opened == .folder);
    defer scope.opened.folder.close(io);
    // The mention still opens, but its rules are not known, so nothing is walked.
    try testing.expectEqual(null, scope.above);
    try testing.expectEqual(0, walk.rules.files_read);
    try testing.expectEqual(0, walk.bytes);
    // A cancel before the descent: discovery ends with no file read.
    var cancel: std.atomic.Value(bool) = .init(true);
    try testing.expectError(
        error.Canceled,
        discover_in(arena, io, tmp.dir, "src/sub", "own", &cancel, &budget),
    );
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
    const open: Stop = .{ .io = io };
    const data = (try budget.read(
        arena,
        io,
        file,
        buffer,
        open,
    )) orelse return error.TestUnexpectedResult;
    try testing.expect(stat.size < 1000);
    try testing.expectEqual(1000, data.len);
    try testing.expectEqual(1000, budget.used);
    // Grown past the file limit: the read stops one byte past it, and that byte counts too.
    const huge = try arena.alloc(u8, FILE_BYTES_MAX + 100);
    @memset(huge, '\n');
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = huge });
    try testing.expectEqual(null, try budget.read(arena, io, file, buffer, open));
    try testing.expectEqual(1000 + FILE_BYTES_MAX + 1, budget.used);
    // Near the shared limit: what is left caps the read; the file fills it, so it may hold more.
    budget.used = TOTAL_BYTES_MAX - 10;
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = grown });
    try testing.expectEqual(null, try budget.read(arena, io, file, buffer, open));
    try testing.expectEqual(TOTAL_BYTES_MAX, budget.used);
    // The budget is used up: nothing more is read.
    try testing.expectEqual(null, try budget.read(arena, io, file, buffer, open));
    try testing.expectEqual(TOTAL_BYTES_MAX, budget.used);
    // A file shorter than what is left reads whole.
    budget.used = TOTAL_BYTES_MAX - 1001;
    const short = (try budget.read(arena, io, file, buffer, open)) orelse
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
