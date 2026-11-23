//! Current on-disk text around the folded span's edits and reads of files then edited.
const std = @import("std");
const files = @import("fold_file.zig");
const TreeFinder = @import("../syntax/tree_finder.zig");
const Def = @import("../scout/finder.zig").Def;
const Message = @import("../providers/types.zig").Message;
const Allocator = std.mem.Allocator;
const mem = std.mem;

pub const HEAD = "[current text] the code you were editing, as the files are now at this fold " ++
    "(newer than your earlier reads; copy oldText from here, not from memory):";
pub const END = "[end of current text]";
const BLOCK_BYTES_MAX = 6000;
const REGION_BYTES_MAX = 2500;
const PAD_LINES = 3;
const ITEM = "== {s} lines {d}-{d}:";

pub const BuildError = files.Error;

const Range = struct {
    first: usize,
    last: usize,
};

const Snapshot = struct {
    text: []const u8,
    lines: []const []const u8,
    defs: []const Def,
};

const Region = struct {
    path: []const u8,
    range: Range,
    lines: []const []const u8,
};

/// Rebuild the current-text block. Unlike an outline, it carries no entries from the old note.
fn regions(
    io: std.Io,
    arena: Allocator,
    cwd: []const u8,
    span: []const Message,
    access: files.Access,
) BuildError![]const u8 {
    var trees: TreeFinder = .{ .io = io };
    defer trees.deinit();
    return regions_with(&trees, arena, cwd, span, access);
}

/// Use the session's grammar store when it is available. No line-based definitions are used.
pub fn regions_with(
    trees: *TreeFinder,
    arena: Allocator,
    cwd: []const u8,
    span: []const Message,
    access: files.Access,
) BuildError![]const u8 {
    var scratch_state: std.heap.ArenaAllocator = .init(arena);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const uses = try files.uses(scratch, span, .regions);
    const paths = try scratch.alloc(files.Path, uses.len);
    for (uses, paths) |use, *path| path.* = try files.path(scratch, cwd, use.path);
    var snapshots: std.StringHashMapUnmanaged(?Snapshot) = .empty;
    var edited: std.StringHashMapUnmanaged(void) = .empty;
    var retained: std.ArrayList(Region) = .empty;
    var left: usize = BLOCK_BYTES_MAX - HEAD.len - END.len - 2;
    var index = uses.len;
    while (index > 0) {
        index -= 1;
        const use = &uses[index];
        const path = paths[index];
        if (use.kind == .edit) {
            try edited.put(scratch, path.shown, {});
        } else if (!edited.contains(path.shown)) continue;
        const entry = try snapshots.getOrPut(scratch, path.shown);
        if (!entry.found_existing) {
            entry.value_ptr.* = try snapshot(trees, scratch, path.full, access);
        }
        const file = if (entry.value_ptr.*) |*file| file else continue;
        if (use.kind == .edit) {
            for (use.olds.items, 0..) |old, at| {
                const new = if (at < use.news.items.len) use.news.items[at] else "";
                const range = find(file.text, new) orelse find(file.text, old) orelse
                    find_line(file.lines, old) orelse continue;
                try retain(scratch, &retained, &left, file, path.shown, range);
            }
        } else if (read_range(file, use)) |range| {
            try retain(scratch, &retained, &left, file, path.shown, range);
        }
    }
    return format(arena, retained.items);
}

/// Remove the previous block, including its closing marker if present.
pub fn regions_cut(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const at = mem.find(u8, text, HEAD) orelse return text;
    const block = text[at + HEAD.len ..];
    const tail = if (mem.find(u8, block, END)) |end| block[end + END.len ..] else "";
    return files.cut_text(arena, text[0..at], tail);
}

fn snapshot(
    trees: *TreeFinder,
    arena: Allocator,
    full: []const u8,
    access: files.Access,
) BuildError!?Snapshot {
    const data = try files.load(trees.io, arena, full, access) orelse return null;
    const raw = if (mem.endsWith(u8, data, "\n")) data[0 .. data.len - 1] else data;
    var lines: std.ArrayList([]const u8) = .empty;
    var iterator = mem.splitScalar(u8, raw, '\n');
    var has_crlf = false;
    while (iterator.next()) |line| {
        const clean = if (mem.endsWith(u8, line, "\r")) line[0 .. line.len - 1] else line;
        has_crlf = has_crlf or clean.len != line.len;
        try lines.append(arena, clean);
    }
    const defs = if (trees.grammar_of(full)) |grammar|
        try trees.grammar_defs(arena, grammar, data) orelse &.{}
    else
        &.{};
    return .{
        .text = if (has_crlf) try mem.join(arena, "\n", lines.items) else raw,
        .lines = lines.items,
        .defs = defs,
    };
}

fn find(text: []const u8, needle: []const u8) ?Range {
    const exact = mem.trimEnd(u8, needle, "\n");
    if (mem.trim(u8, exact, files.SPACE).len == 0) return null;
    const index = mem.find(u8, text, exact) orelse return null;
    const first = 1 + mem.count(u8, text[0..index], "\n");
    return .{ .first = first, .last = first + mem.count(u8, exact, "\n") };
}

fn find_line(lines: []const []const u8, old: []const u8) ?Range {
    var iterator = mem.splitScalar(u8, old, '\n');
    while (iterator.next()) |line| {
        const target = mem.trim(u8, line, files.SPACE);
        if (target.len == 0) continue;
        for (lines, 1..) |current, row| {
            if (mem.eql(u8, target, mem.trim(u8, current, files.SPACE)))
                return .{ .first = row, .last = row };
        }
        break;
    }
    return null;
}

fn read_range(file: *const Snapshot, use: *const files.Use) ?Range {
    if (use.symbol.len != 0) {
        const start = if (mem.findLastAny(u8, use.symbol, ".:")) |at| at + 1 else 0;
        const name = use.symbol[start..];
        for (file.defs) |def| {
            if (!mem.eql(u8, name, def.name)) continue;
            return .{ .first = def.first - def.doc, .last = def.last };
        }
        return null;
    }
    const line_count: i64 = @intCast(file.lines.len);
    const first: usize = @intCast(@min(@max(use.offset, 1), line_count + 1));
    const extra: usize = @intCast(std.math.clamp(use.limit -| 1, 0, line_count));
    const last = if (use.limit <= 0) file.lines.len else first + extra;
    if (use.offset <= 0 and use.limit <= 0 and file.text.len + 1 > REGION_BYTES_MAX) return null;
    return .{ .first = first, .last = @min(last, file.lines.len) };
}

fn byte_count(lines: []const []const u8, range: Range) usize {
    var bytes: usize = 0;
    for (lines[range.first - 1 .. range.last]) |line| bytes += line.len + 1;
    return bytes;
}

fn expand(file: *const Snapshot, range: Range) ?Range {
    if (file.lines.len == 0) return null;
    const first = std.math.clamp(range.first, 1, file.lines.len);
    const last = std.math.clamp(range.last, 1, file.lines.len);
    if (first > last) return null;
    var best: ?Range = null;
    for (file.defs) |def| {
        const start = def.first - def.doc;
        if (start > first or def.last < last or def.last > file.lines.len) continue;
        if (best) |prev| {
            if (def.last - start >= prev.last - prev.first) continue;
        }
        best = .{ .first = start, .last = def.last };
    }
    if (best) |inner| {
        if (byte_count(file.lines, inner) <= REGION_BYTES_MAX) return inner;
    }
    const low = @max(first -| PAD_LINES, 1);
    const high = @min(last + PAD_LINES, file.lines.len);
    var bytes: usize = 0;
    for (file.lines[low - 1 .. high], low..) |line, row| {
        bytes += line.len + 1;
        if (bytes > REGION_BYTES_MAX) {
            return if (row > low) .{ .first = low, .last = row - 1 } else null;
        }
    }
    return .{ .first = low, .last = high };
}

fn retain(
    arena: Allocator,
    kept: *std.ArrayList(Region),
    left: *usize,
    file: *const Snapshot,
    path: []const u8,
    span: Range,
) Allocator.Error!void {
    const range = expand(file, span) orelse return;
    for (kept.items) |*item| {
        if (!mem.eql(u8, path, item.path)) continue;
        const previous = item.range;
        if (previous.first <= range.first and range.last <= previous.last) return;
        if (range.first > previous.last + 1 or previous.first > range.last + 1) continue;
        const merged: Range = .{
            .first = @min(range.first, previous.first),
            .last = @max(range.last, previous.last),
        };
        const cost = byte_count(file.lines, merged) - byte_count(file.lines, previous);
        if (cost > left.*) return;
        left.* -= cost;
        item.range = merged;
        return;
    }
    const head = std.fmt.count(ITEM, .{ path, range.first, range.last });
    const cost = byte_count(file.lines, range) + head + 1;
    if (cost > left.*) return;
    left.* -= cost;
    try kept.append(arena, .{ .path = path, .range = range, .lines = file.lines });
}

fn format(arena: Allocator, kept: []const Region) Allocator.Error![]const u8 {
    if (kept.len == 0) return "";
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, HEAD);
    for (kept) |item| {
        const range = item.range;
        try out.print(arena, "\n" ++ ITEM, .{ item.path, range.first, range.last });
        for (item.lines[range.first - 1 .. range.last]) |line|
            try out.print(arena, "\n{s}", .{line});
    }
    try out.appendSlice(arena, "\n" ++ END);
    return out.items;
}
const testing = std.testing;
const ToolBlock = @import("../providers/types.zig").Block;
const harness_files = @import("../harness/files.zig");

test "fold regions: current edit text and earlier reads of the edited file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const io = testing.io;
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var clock: @import("../clock.zig").FakeClock = .{};
    const Policy = @import("../policy/layers.zig").Policy;
    var gate: @import("../policy/gate.zig") = .init(
        testing.allocator,
        io,
        try Policy.load(testing.allocator, &.{}, .{ .workspace = cwd, .project = cwd }),
        .main,
        clock.clock(),
    );
    defer gate.deinit();
    const source =
        \\/// Earlier read.
        \\fn helper() u8 {
        \\    return 7;
        \\}
        \\
        \\fn unrelated() void {}
        \\
        \\/// Last edit.
        \\fn changed() u8 {
        \\    return 1;
        \\}
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = source ++ "\n" });
    const edit_json =
        \\{"path":"a.zig","edits":[{"oldText":"    return 1;","newText":"    return 2;"}]}
    ;
    const edit = try harness_files.edit(
        arena,
        &.{ .io = io, .root = cwd },
        .parse(arena, edit_json),
        false,
    );
    try testing.expect(!edit.failed);
    const read =
        \\local path = './a.zig'
        \\--[=[ tools.read{path='a.zig', symbol='unrelated'} ]=]
        \\text(tools.read{path=path, symbol='module.helper'})
    ;
    const blocks = [_]ToolBlock{
        .{ .tool_call = .{
            .id = "1",
            .name = "codemode",
            .args_json = try std.json.Stringify.valueAlloc(arena, .{ .code = read }, .{}),
        } },
        .{ .tool_call = .{ .id = "2", .name = "edit", .args_json = edit_json } },
        .{ .tool_call = .{
            .id = "3",
            .name = "read",
            .args_json = "{\"path\":\"a.zig\",\"symbol\":\"unrelated\"}",
        } },
    };
    const span: []const Message = &.{
        .{ .role = .assistant, .blocks = &blocks },
        .{ .role = .user, .blocks = &.{
            .{ .tool_result = .{
                .call_id = "1",
                .parts = &.{},
                .file_calls = &.{.{ .tool_call = .{
                    .id = "",
                    .name = "read",
                    .args_json = "{\"path\":\"a.zig\",\"symbol\":\"module.helper\"}",
                } }},
            } },
            .{ .tool_result = .{ .call_id = "2", .parts = &.{} } },
            .{ .tool_result = .{ .call_id = "3", .parts = &.{} } },
        } },
    };
    const expected =
        \\[current text] the code you were editing, as the files are now at this fold (newer than
    ;
    const head = expected ++ " your earlier reads; copy oldText from here, not from memory):\n";
    const body =
        \\== a.zig lines 8-11:
        \\/// Last edit.
        \\fn changed() u8 {
        \\    return 2;
        \\}
        \\== a.zig lines 1-4:
        \\/// Earlier read.
        \\fn helper() u8 {
        \\    return 7;
        \\}
        \\[end of current text]
    ;
    const got = try regions(io, arena, cwd, span, .{ .gate = &gate });
    try testing.expectEqualStrings(head ++ body, got);
    const previous = try mem.concat(arena, u8, &.{ "summary\n\n", got, "\n\nafter" });
    try testing.expectEqualStrings("summary\n\nafter", try regions_cut(arena, previous));
    try testing.expectEqualStrings("summary", try regions_cut(arena, "summary\n\n" ++ HEAD));
    try testing.expectEqualStrings("", try regions(io, arena, cwd, &.{}, .{ .gate = &gate }));
}

test "fold regions: merge padded spans and find an unapplied edit by its first line" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const io = testing.io;
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var clock: @import("../clock.zig").FakeClock = .{};
    const Policy = @import("../policy/layers.zig").Policy;
    var gate: @import("../policy/gate.zig") = .init(
        testing.allocator,
        io,
        try Policy.load(testing.allocator, &.{}, .{ .workspace = cwd, .project = cwd }),
        .main,
        clock.clock(),
    );
    defer gate.deinit();
    try tmp.dir.writeFile(io, .{
        .sub_path = "notes.txt",
        .data = "one\ntwo\n three\nfour\nfive\nsix\nseven\neight\nnine\nten\neleven\n",
    });
    const code =
        \\local path = 'notes.txt'
        \\local old = 'seven'
        \\local new = 'SEVEN'
        \\tools.edit {path=path, edits={{oldText=old, newText=new}}}
        \\tools.edit {path=path, oldText=[=[
        \\three
        \\missing]=], newText='not applied'}
    ;
    const edit = try harness_files.edit(
        arena,
        &.{ .io = io, .root = cwd },
        .parse(arena, "{\"path\":\"notes.txt\",\"oldText\":\"seven\",\"newText\":\"SEVEN\"}"),
        false,
    );
    try testing.expect(!edit.failed);
    const span: []const Message = &.{
        .{ .role = .assistant, .blocks = &.{.{ .tool_call = .{
            .id = "1",
            .name = "codemode",
            .args_json = try std.json.Stringify.valueAlloc(arena, .{ .code = code }, .{}),
        } }} },
        .{ .role = .user, .blocks = &.{.{ .tool_result = .{
            .call_id = "1",
            .parts = &.{},
            .file_calls = &.{
                .{ .tool_call = .{
                    .id = "",
                    .name = "edit",
                    .args_json =
                    \\{"path":"notes.txt","oldText":"seven","newText":"SEVEN"}
                    ,
                } },
                .{ .tool_call = .{
                    .id = "",
                    .name = "edit",
                    .args_json =
                    \\{"path":"notes.txt","oldText":"three\nmissing","newText":"not applied"}
                    ,
                } },
            },
        } }} },
    };
    try testing.expectEqualStrings(
        HEAD ++ "\n== notes.txt lines 1-10:\none\ntwo\n three\nfour\nfive\nsix\n" ++
            "SEVEN\neight\nnine\nten\n" ++ END,
        try regions(io, arena, cwd, span, .{ .gate = &gate }),
    );
}
