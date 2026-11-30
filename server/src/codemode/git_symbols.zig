//! The two sides of a full-context patch supply source and changed line spans, without
//! opening paths from the repository or making a Git call for each file.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Finder = @import("../scout/finder.zig");
const line_finder = @import("../scout/line_finder.zig");
const List = std.ArrayList(u8);

pub const FILES_MAX = 40;
const ITEMS_MAX = 30;
const HUNKS_MAX = 12;
const DEFS_MAX = 2048;
const SIGNATURE_BYTES_MAX = 160;

pub const Error = Allocator.Error || error{InvalidPatch};
pub const Change = enum { added, removed, modified };
pub const Item = struct {
    def: Finder.Def,
    parent: []const u8 = "",
    signature: []const u8,
    change: Change,
};
pub const File = struct {
    path: []const u8,
    lang: []const u8,
    items: []const Item = &.{},
    hunks: []const []const u8 = &.{},
    more: u32 = 0,
};
pub const Report = struct { files: []const File, total: u32 };

const Hunk = struct { old: Span, new: Span };
const Span = struct { first: u32, count: u32 = 0 };
const Side = struct {
    source: List = .empty,
    line: u32 = 1,
};
const Snapshot = struct {
    path: []const u8,
    binary: bool = false,
    old: Side = .{},
    new: Side = .{},
    hunks: std.ArrayList(Hunk) = .empty,
};

pub fn collect(arena: Allocator, finder: ?Finder, patch: []const u8) Error!Report {
    const marker = "diff --git ";
    if (std.mem.trim(u8, patch, "\r\n").len == 0) return .{ .files = &.{}, .total = 0 };
    const patch_start = std.mem.trimStart(u8, patch, "\r\n");
    if (!std.mem.startsWith(u8, patch_start, marker)) return error.InvalidPatch;
    var blocks = std.mem.splitSequence(u8, patch_start[marker.len..], "\n" ++ marker);
    var total: u32 = 0;
    var files: std.ArrayList(File) = .empty;
    while (blocks.next()) |block| {
        total += 1;
        if (files.items.len == FILES_MAX) continue;
        const snap = try snapshot(arena, block);
        try files.append(arena, try file_changes(arena, finder, &snap));
    }
    return .{ .files = files.items, .total = total };
}

fn snapshot(arena: Allocator, block: []const u8) Error!Snapshot {
    var lines = std.mem.splitScalar(u8, block, '\n');
    const header = lines.next().?;
    const path_start = std.mem.findLast(u8, header, " b/") orelse
        std.mem.findLast(u8, header, " \"b/");
    var snap: Snapshot = .{ .path = if (path_start) |at| header[at + 1 ..] else header };
    var in_body = false;
    var pending: ?Hunk = null;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "@@ -")) {
            // A full-context text diff has one hunk, starting at the first line of both sides.
            if (in_body) return error.InvalidPatch;
            in_body = true;
        } else if (!in_body) {
            if (std.mem.startsWith(u8, line, "--- ") and !std.mem.eql(u8, line[4..], "/dev/null")) {
                snap.path = line[4..];
            } else if (std.mem.startsWith(u8, line, "+++ ") and !std.mem.eql(u8, line[4..], "/dev/null")) {
                snap.path = line[4..];
            } else if (std.mem.startsWith(u8, line, "Binary files ")) {
                snap.binary = true;
            }
        } else switch (line[0]) {
            ' ' => {
                try finish_hunk(arena, &snap, &pending);
                try source_line(arena, &snap.old, line[1..]);
                try source_line(arena, &snap.new, line[1..]);
            },
            '-', '+' => {
                if (pending == null) pending = .{
                    .old = .{ .first = snap.old.line },
                    .new = .{ .first = snap.new.line },
                };
                if (line[0] == '-') {
                    pending.?.old.count += 1;
                    try source_line(arena, &snap.old, line[1..]);
                } else {
                    pending.?.new.count += 1;
                    try source_line(arena, &snap.new, line[1..]);
                }
            },
            '\\' => {}, // Git's note about a missing terminal newline.
            else => return error.InvalidPatch,
        }
    }
    try finish_hunk(arena, &snap, &pending);
    snap.path = path_name(snap.path);
    return snap;
}

const HEAD_SOURCE_BYTES_MAX = 1 << 20;
const HEAD_PATCH_BYTES_MAX = 4 << 20;
const FileSide = enum { old, new };

/// Pair the display patch with full-context blocks. The index record must agree so a second
/// diff of a moving worktree cannot give a hunk the coordinates of a different file version.
pub const HeadLookup = struct {
    blocks: std.StringHashMapUnmanaged([]const u8) = .empty,
    block: []const u8 = "",
    index_matches: bool = false,
    sources: ?std.EnumArray(FileSide, []const u8) = null,
    path: []const u8 = "",
    parsed: std.EnumArray(FileSide, ?[]const Finder.Def) = .initFill(null),

    pub fn init(arena: Allocator, patch: []const u8) Allocator.Error!HeadLookup {
        var lookup: HeadLookup = .{};
        if (patch.len > HEAD_PATCH_BYTES_MAX) return lookup;
        const marker = "diff --git ";
        const start = std.mem.trimStart(u8, patch, "\r\n");
        if (!std.mem.startsWith(u8, start, marker)) return lookup;
        var blocks = std.mem.splitSequence(u8, start[marker.len..], "\n" ++ marker);
        for (0..FILES_MAX) |_| {
            const block = blocks.next() orelse break;
            const header, _ = std.mem.cutScalar(u8, block, '\n') orelse break;
            try lookup.blocks.put(arena, header, block);
        }
        return lookup;
    }

    pub fn select(lookup: *HeadLookup, header: []const u8) void {
        lookup.block = lookup.blocks.get(header) orelse "";
        lookup.index_matches = false;
        lookup.sources = null;
        lookup.parsed = .initFill(null);
    }

    pub fn check_index(lookup: *HeadLookup, line: []const u8) void {
        const start = std.mem.find(u8, lookup.block, "\nindex ") orelse return;
        const rest = lookup.block[start + 1 ..];
        const stop = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
        lookup.index_matches = std.mem.eql(u8, rest[0..stop], line);
    }

    pub fn head(
        lookup: *HeadLookup,
        arena: Allocator,
        finder: Finder,
        original: []const u8,
        body: []const u8,
    ) Allocator.Error![]const u8 {
        if (!lookup.index_matches) return original;
        if (!std.mem.startsWith(u8, original, "@@ -")) return original;
        const ranges = original[4..];
        const end = std.mem.find(u8, ranges, " @@") orelse return original;
        const split = std.mem.find(u8, ranges[0..end], " +") orelse return original;
        const line = changed_line(ranges[0..split], ranges[split + 2 .. end], body) orelse
            return original;
        const defs = try lookup.definitions(arena, finder, line.side);
        const def = Finder.enclosing(defs, line.number) orelse return original;
        if (def.kind == .variable and def.first == def.last) return original;
        const prefix = original[0 .. "@@ -".len + end + " @@".len];
        if (def.parent.len == 0) {
            return arena.print("{s} {s} {d}-{d}", .{ prefix, def.name, def.first, def.last });
        }
        return arena.print("{s} {s}.{s} {d}-{d}", .{
            prefix, def.parent, def.name, def.first, def.last,
        });
    }

    fn definitions(
        lookup: *HeadLookup,
        arena: Allocator,
        finder: Finder,
        side: FileSide,
    ) Allocator.Error![]const Finder.Def {
        if (lookup.parsed.get(side)) |defs| return defs;
        if (lookup.sources == null) {
            const snap = snapshot(arena, lookup.block) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidPatch => {
                    lookup.index_matches = false;
                    return &.{};
                },
            };
            lookup.path = std.mem.trimEnd(u8, snap.path, "\"");
            lookup.sources = .init(.{ .old = snap.old.source.items, .new = snap.new.source.items });
        }
        const defs = try heading_defs(arena, finder, lookup.path, lookup.sources.?.get(side));
        lookup.parsed.set(side, defs);
        return defs;
    }
};

fn heading_defs(
    arena: Allocator,
    finder: Finder,
    path: []const u8,
    source: []const u8,
) Allocator.Error![]const Finder.Def {
    if (source.len == 0 or source.len > HEAD_SOURCE_BYTES_MAX) return &.{};
    const trees = @import("../syntax/tree_finder.zig");
    const defs = try trees.outline_defs(finder, arena, path, source) orelse return &.{};
    return if (defs.len <= DEFS_MAX) defs else &.{};
}

const ChangedLine = struct { side: FileSide, number: u32 };

fn changed_line(old: []const u8, new: []const u8, body: []const u8) ?ChangedLine {
    const old_first = std.mem.cutScalar(u8, old, ',');
    const new_first = std.mem.cutScalar(u8, new, ',');
    var old_line = std.fmt.parseInt(u32, if (old_first) |p| p[0] else old, 10) catch return null;
    var new_line = std.fmt.parseInt(u32, if (new_first) |p| p[0] else new, 10) catch return null;
    var first_removed: ?ChangedLine = null;
    var lines = std.mem.tokenizeScalar(u8, body, '\n');
    // The body is bounded by the display patch. Context is not a change.
    while (lines.next()) |line| switch (line[0]) {
        ' ' => {
            old_line +|= 1;
            new_line +|= 1;
        },
        '+' => return .{ .side = .new, .number = new_line },
        '-' => {
            if (first_removed == null) first_removed = .{ .side = .old, .number = old_line };
            old_line +|= 1;
        },
        else => {},
    };
    return first_removed;
}

fn path_name(raw: []const u8) []const u8 {
    const path = std.mem.trimEnd(u8, raw, "\t\r");
    if (std.mem.startsWith(u8, path, "a/") or std.mem.startsWith(u8, path, "b/")) {
        return path[2..];
    }
    return path;
}

fn source_line(arena: Allocator, side: *Side, line: []const u8) Allocator.Error!void {
    try side.source.appendSlice(arena, line);
    try side.source.append(arena, '\n');
    side.line += 1;
}

fn finish_hunk(arena: Allocator, snap: *Snapshot, pending: *?Hunk) Allocator.Error!void {
    if (pending.*) |hunk| try snap.hunks.append(arena, hunk);
    pending.* = null;
}

fn file_changes(arena: Allocator, finder: ?Finder, snap: *const Snapshot) Error!File {
    const path = snap.path;
    if (snap.binary) return .{ .path = path, .lang = "binary" };
    if (finder) |find| {
        if (find.language(path)) |lang| {
            const old = try find.defs(arena, path, snap.old.source.items) orelse &.{};
            const new = try find.defs(arena, path, snap.new.source.items) orelse &.{};
            if (old.len <= DEFS_MAX and new.len <= DEFS_MAX) {
                return changes(arena, snap, lang, old, new);
            }
        }
    }
    const count = @min(snap.hunks.items.len, HUNKS_MAX);
    const hunks = try arena.alloc([]const u8, count);
    for (hunks, snap.hunks.items[0..count]) |*out, hunk| {
        out.* = try arena.print("-{d},{d} +{d},{d}", .{
            hunk.old.first - @intFromBool(hunk.old.count == 0), hunk.old.count,
            hunk.new.first - @intFromBool(hunk.new.count == 0), hunk.new.count,
        });
    }
    return .{ .path = path, .lang = "", .hunks = hunks, .more = @intCast(snap.hunks.items.len - count) };
}

const DefIndex = enum(u32) {
    none = std.math.maxInt(u32),
    _,

    fn optional(index: DefIndex) ?usize {
        return if (index == .none) null else @backingInt(index);
    }
};

fn parents(arena: Allocator, defs: []const Finder.Def) Allocator.Error![]DefIndex {
    const out = try arena.alloc(DefIndex, defs.len);
    var stack: std.ArrayList(DefIndex) = .empty;
    for (defs, 0..) |*def, i| {
        while (stack.items.len > 0) {
            const parent = &defs[stack.items[stack.items.len - 1].optional().?];
            if (parent.first <= def.first and parent.last >= def.last and
                (parent.first != def.first or parent.last != def.last)) break;
            _ = stack.pop();
        }
        out[i] = if (stack.items.len == 0) .none else stack.items[stack.items.len - 1];
        try stack.append(arena, @fromBackingInt(@as(u32, @intCast(i))));
    }
    return out;
}

fn touches(arena: Allocator, defs: []const Finder.Def, hunks: []const Hunk, old: bool) Allocator.Error![]bool {
    const touched = try arena.alloc(bool, defs.len);
    @memset(touched, false);
    // The definitions and changed lines are sorted. Keep the deepest enclosing definition
    // on the stack; a changed line in a method does not also change its enclosing type.
    var stack: std.ArrayList(DefIndex) = .empty;
    var next: usize = 0;
    for (hunks) |hunk| {
        const span = if (old) hunk.old else hunk.new;
        for (span.first..span.first + span.count) |line| {
            while (next < defs.len and first(&defs[next]) <= line) : (next += 1) {
                try stack.append(arena, @fromBackingInt(@as(u32, @intCast(next))));
            }
            while (stack.items.len > 0) {
                const i = stack.items[stack.items.len - 1].optional().?;
                if (defs[i].last >= line) {
                    touched[i] = true;
                    break;
                }
                _ = stack.pop();
            }
        }
    }
    return touched;
}

pub fn first(def: *const Finder.Def) u32 {
    return if (def.doc > 0 and def.doc < def.first) def.doc else def.first;
}

fn changes(
    arena: Allocator,
    snap: *const Snapshot,
    lang: []const u8,
    old: []const Finder.Def,
    new: []const Finder.Def,
) Error!File {
    const old_parents = try parents(arena, old);
    const new_parents = try parents(arena, new);
    const touched_old = try touches(arena, old, snap.hunks.items, true);
    const touched_new = try touches(arena, new, snap.hunks.items, false);
    const matched_old = try arena.alloc(bool, old.len);
    @memset(matched_old, false);
    const pairs = try arena.alloc(DefIndex, new.len);
    @memset(pairs, .none);
    for (new, 0..) |*def, i| {
        const parent = parent_name(new, new_parents[i]);
        for (old, 0..) |*prev, j| {
            if (matched_old[j] or !std.mem.eql(u8, prev.name, def.name)) continue;
            if (!std.mem.eql(u8, parent_name(old, old_parents[j]), parent)) continue;
            pairs[i] = @fromBackingInt(@as(u32, @intCast(j)));
            matched_old[j] = true;
            break;
        }
    }
    const new_rows = try index_lines(arena, snap.new.source.items);
    const old_rows = try index_lines(arena, snap.old.source.items);
    var items: std.ArrayList(Item) = .empty;
    var more: u32 = 0;
    for (new, 0..) |*def, i| {
        const change: Change = if (pairs[i].optional()) |j| blk: {
            if (!touched_new[i] and !touched_old[j]) continue;
            break :blk .modified;
        } else blk: {
            if (new_parents[i].optional()) |parent| if (pairs[parent] == .none) continue;
            break :blk .added;
        };
        try append_change(arena, &items, &more, .{
            .def = def.*,
            .parent = parent_name(new, new_parents[i]),
            .signature = signature(new_rows, def.first),
            .change = change,
        });
    }
    for (old, 0..) |*def, i| {
        if (matched_old[i]) continue;
        if (old_parents[i].optional()) |parent| if (!matched_old[parent]) continue;
        try append_change(arena, &items, &more, .{
            .def = def.*,
            .parent = parent_name(old, old_parents[i]),
            .signature = signature(old_rows, def.first),
            .change = .removed,
        });
    }
    return .{ .path = snap.path, .lang = lang, .items = items.items, .more = more };
}

fn append_change(arena: Allocator, items: *std.ArrayList(Item), more: *u32, item: Item) Allocator.Error!void {
    if (items.items.len < ITEMS_MAX) try items.append(arena, item) else more.* += 1;
}

fn parent_name(defs: []const Finder.Def, parent: DefIndex) []const u8 {
    return if (parent.optional()) |i| defs[i].name else "";
}

fn index_lines(arena: Allocator, source: []const u8) Allocator.Error![]const []const u8 {
    var lines = std.mem.splitScalar(u8, source, '\n');
    var out: std.ArrayList([]const u8) = .empty;
    while (lines.next()) |line| try out.append(arena, line);
    return out.items;
}

fn signature(rows: []const []const u8, line: u32) []const u8 {
    if (line == 0 or line > rows.len) return "";
    const row = rows[line - 1];
    const body = std.mem.findScalar(u8, row, '{') orelse row.len;
    const text = std.mem.trim(u8, row[0..body], " \t\r");
    return text[0..@min(text.len, SIGNATURE_BYTES_MAX)];
}

pub const Outline = struct {
    defs: []const Finder.Def,
    lines: []const []const u8,
    parents: []const DefIndex,
    lang: ?[]const u8,

    pub fn item(result: Outline, i: usize) Item {
        const def = result.defs[i];
        return .{
            .def = def,
            .parent = parent_name(result.defs, result.parents[i]),
            .signature = signature(result.lines, def.first),
            .change = .added,
        };
    }

    pub fn depth(result: Outline, i: usize) u32 {
        var n: u32 = 0;
        var parent = result.parents[i];
        while (parent.optional()) |at| {
            n += 1;
            parent = result.parents[at];
        }
        return n;
    }
};

pub fn outline(arena: Allocator, finder: ?Finder, path: []const u8, source: []const u8) Error!Outline {
    var fallback: line_finder.LineFinder = .{};
    const find = finder orelse fallback.finder();
    const defs = try find.defs_with_metadata(arena, path, source) orelse &.{};
    if (defs.len > DEFS_MAX) return error.InvalidPatch;
    return .{
        .defs = defs,
        .lines = try index_lines(arena, std.mem.trimEnd(u8, source, "\n")),
        .parents = try parents(arena, defs),
        .lang = find.language(path),
    };
}

pub fn append_text(arena: Allocator, out: *List, report: Report) Allocator.Error!void {
    try out.print(arena, "\nsymbols (+ added, - removed with its old lines, ~ modified): {d} file{s}", .{
        report.total, if (report.total == 1) "" else "s",
    });
    for (report.files) |*file| {
        if (std.mem.eql(u8, file.lang, "binary")) {
            try out.print(arena, "\n{s} (binary)", .{file.path});
        } else if (file.lang.len == 0) {
            try out.print(arena, "\n{s} (no grammar) hunks: {s}", .{
                file.path, try std.mem.join(arena, ", ", file.hunks),
            });
            if (file.more > 0) try out.print(arena, " … {d} more", .{file.more});
        } else {
            try out.print(arena, "\n{s} ({s}){s}", .{
                file.path, file.lang, if (file.items.len == 0) ": no definition changed" else "",
            });
            for (file.items) |*item| {
                const mark: u8 = switch (item.change) {
                    .added => '+',
                    .removed => '-',
                    .modified => '~',
                };
                try out.print(arena, "\n  {c} {t} {s} {d}-{d}", .{
                    mark, item.def.kind, item.def.name, first(&item.def), item.def.last,
                });
                if (item.parent.len > 0) try out.print(arena, " in {s}", .{item.parent});
            }
            if (file.more > 0) try out.print(arena, "\n  … {d} more (paths= narrows)", .{file.more});
        }
    }
    if (report.total > report.files.len) {
        try out.print(arena, "\n… {d} more files (paths= narrows)", .{report.total - report.files.len});
    }
}
