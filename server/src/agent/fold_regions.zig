//! Current on-disk text around the folded span's edits and reads of files then edited.
const std = @import("std");
const files = @import("fold_file.zig");
const model_text = @import("../harness/model_text.zig");
const TreeFinder = @import("../syntax/tree_finder.zig");
const Def = @import("../scout/finder.zig").Def;
const Message = @import("../providers/types.zig").Message;
const Allocator = std.mem.Allocator;
const mem = std.mem;

/// The start of the block in each version, so that a fold also cuts a block of an older session.
const MARK = "[current text] the code you were editing, as the files are now at this fold ";
pub const HEAD = MARK ++ "(newer than your earlier reads). Edit it by position: " ++
    "edit{path=p, lines={\"12#ab\",\"14#cd\"}, replace=...} with these N#tag values, which are " ++
    "current; do not paste old text in find=:";
pub const END = "[end of current text]";
const BLOCK_BYTES_MAX = 7500;
const REGION_BYTES_MAX = 2500;
const PAD_LINES = 3;
const ITEM = "== {s} lines {d}-{d}:";
/// One line as read{} shows it, so that edit{} accepts its position.
const LINE = "\n{d}#{s}\t{s}";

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
    var snapshots: std.hash_map.String(?Snapshot) = .empty;
    var edited: std.hash_map.String(void) = .empty;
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
            var matched_any = false;
            for (use.olds.items, 0..) |old, at| {
                const new = if (at < use.news.items.len) use.news.items[at] else "";
                const range = find(file.text, new) orelse find(file.text, old) orelse
                    find_line(file.lines, old) orelse continue;
                try retain(scratch, &retained, &left, file, path.shown, range);
                matched_any = true;
            }
            if (!matched_any and file.lines.len > 0) {
                for (use.ranges.items) |span_item| {
                    const first = @min(span_item.first, file.lines.len);
                    const last = @min(span_item.last, file.lines.len);
                    try retain(scratch, &retained, &left, file, path.shown, .{
                        .first = first,
                        .last = @max(first, last),
                    });
                }
            }
        } else if (read_range(file, use)) |range| {
            try retain(scratch, &retained, &left, file, path.shown, range);
        }
    }
    return format(arena, retained.items);
}

/// Remove the previous block, including its closing marker if present.
pub fn regions_cut(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const at = mem.find(u8, text, MARK) orelse return text;
    const block = text[at + MARK.len ..];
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

/// The bytes that `format` writes for the lines of `range`.
fn shown_count(lines: []const []const u8, range: Range) usize {
    var bytes: usize = 0;
    for (lines[range.first - 1 .. range.last], range.first..) |line, row|
        bytes += std.fmt.count(LINE, .{ row, "00", line });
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
        const cost = shown_count(file.lines, merged) - shown_count(file.lines, previous);
        if (cost > left.*) return;
        left.* -= cost;
        item.range = merged;
        return;
    }
    const head = std.fmt.count(ITEM, .{ path, range.first, range.last });
    const cost = shown_count(file.lines, range) + head + 1;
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
        for (item.lines[range.first - 1 .. range.last], range.first..) |line, row|
            try out.print(arena, LINE, .{ row, &model_text.line_tag(line), line });
    }
    try out.appendSlice(arena, "\n" ++ END);
    return out.items;
}
const testing = std.testing;
const ToolBlock = @import("../providers/types.zig").Block;
const harness_files = @import("../harness/files.zig");

/// One region of the block: `text` is at line `first` of `path`.
fn shown(
    arena: Allocator,
    path: []const u8,
    first: usize,
    text: []const u8,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "\n" ++ ITEM, .{ path, first, first + mem.count(u8, text, "\n") });
    var lines = mem.splitScalar(u8, text, '\n');
    var row = first;
    while (lines.next()) |line| : (row += 1)
        try out.print(arena, LINE, .{ row, &model_text.line_tag(line), line });
    return out.items;
}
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
        \\{"path":"a.zig","edits":[{"old":"    return 1;","new":"    return 2;"}]}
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
        \\--[=[ read{path='a.zig', symbol='unrelated'} ]=]
        \\text(read{path=path, symbol='module.helper'})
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
    const got = try regions(io, arena, cwd, span, .{ .gate = &gate });
    try testing.expectEqualStrings(try mem.concat(arena, u8, &.{
        HEAD,
        try shown(arena, "a.zig", 8, "/// Last edit.\nfn changed() u8 {\n    return 2;\n}"),
        try shown(arena, "a.zig", 1, "/// Earlier read.\nfn helper() u8 {\n    return 7;\n}"),
        "\n" ++ END,
    }), got);
    const previous = try mem.concat(arena, u8, &.{ "summary\n\n", got, "\n\nafter" });
    // A block that an older version wrote has another head text and the same start.
    const older = "summary\n\n" ++ MARK ++ "(newer; copy old from here):\nold\n" ++ END;
    try testing.expectEqualStrings("summary", try regions_cut(arena, older));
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
        \\edit {path=path, edits={{old=old, new=new}}}
        \\edit {path=path, old=[=[
        \\three
        \\missing]=], new='not applied'}
    ;
    const edit = try harness_files.edit(
        arena,
        &.{ .io = io, .root = cwd },
        .parse(arena, "{\"path\":\"notes.txt\",\"old\":\"seven\",\"new\":\"SEVEN\"}"),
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
                    \\{"path":"notes.txt","old":"seven","new":"SEVEN"}
                    ,
                } },
                .{ .tool_call = .{
                    .id = "",
                    .name = "edit",
                    .args_json =
                    \\{"path":"notes.txt","old":"three\nmissing","new":"not applied"}
                    ,
                } },
            },
        } }} },
    };
    const notes = "one\ntwo\n three\nfour\nfive\nsix\nSEVEN\neight\nnine\nten";
    try testing.expectEqualStrings(
        try mem.concat(arena, u8, &.{
            HEAD, try shown(arena, "notes.txt", 1, notes), "\n" ++ END,
        }),
        try regions(io, arena, cwd, span, .{ .gate = &gate }),
    );
}

const REGION_SOURCE = "package a\n\nPoint :: struct {\n\tx, y: int,\n}\n\n" ++
    "scale :: proc(p: Point, k: int) -> Point {\n\tq := p\n\treturn {q.x * k, q.y * k}\n}\n\n" ++
    "keep :: proc() {}\n";

/// A call of the span: a codemode call (its Lua code) with the file call it ran, or a
/// direct tool call. `failed` marks the result as an error; `refused`, as a policy refusal.
const RegionCall = struct {
    code: []const u8 = "",
    name: []const u8,
    args: []const u8,
    failed: bool = false,
    refused: bool = false,
};

/// Each call and its result, as the history holds them: the result of a codemode call keeps
/// its file calls.
fn region_span(arena: Allocator, calls: []const RegionCall) ![]const Message {
    const out = try arena.alloc(Message, calls.len * 2);
    for (calls, 0..) |call, index| {
        const id = try arena.print("c{d}", .{index});
        const blocks = try arena.alloc(ToolBlock, 1);
        blocks[0] = if (call.code.len > 0) .{ .tool_call = .{
            .id = id,
            .name = "codemode",
            .args_json = try std.json.Stringify.valueAlloc(arena, .{ .code = call.code }, .{}),
        } } else .{ .tool_call = .{ .id = id, .name = call.name, .args_json = call.args } };
        const nested = try arena.alloc(ToolBlock, 1);
        nested[0] = .{ .tool_call = .{ .id = "", .name = call.name, .args_json = call.args } };
        const results = try arena.alloc(ToolBlock, 1);
        results[0] = .{ .tool_result = .{
            .call_id = id,
            .parts = &.{},
            .is_error = call.failed,
            .refused = call.refused,
            .file_calls = if (call.code.len > 0) nested else &.{},
        } };
        out[index * 2] = .{ .role = .assistant, .blocks = blocks };
        out[index * 2 + 1] = .{ .role = .user, .blocks = results };
    }
    return out;
}

// reference: src/agent_core/fold_regions_test.odin:28
// The span holds each call's result, as the history does: a codemode call reports its file
// calls there, and the failed direct edit has an error result.
test "reference: fold regions" {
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
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/a.odin", .data = REGION_SOURCE });
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/other.odin",
        .data = "package a\n\nother :: proc() {}\n",
    });
    const access: files.Access = .{ .gate = &gate };
    const span = try region_span(arena, &.{
        .{
            .code = "read{path=\"src/other.odin\"}",
            .name = "read",
            .args = "{\"path\":\"src/other.odin\"}",
        },
        .{
            .code = "read{path=\"src/a.odin\", offset=3, limit=3}",
            .name = "read",
            .args = "{\"path\":\"src/a.odin\",\"offset\":3,\"limit\":3}",
        },
        .{
            .code = "local p = \"src/a.odin\"\nedit{path=p, old=[=[\treturn " ++
                "{p.x * k, p.y * k}]=], new=[=[\tq := p\n\treturn {q.x * k, q.y * k}]=]}",
            .name = "edit",
            .args = "{\"path\":\"src/a.odin\",\"old\":\"\\treturn {p.x * k, p.y * k}\"," ++
                "\"new\":\"\\tq := p\\n\\treturn {q.x * k, q.y * k}\"}",
        },
    });
    const got = try regions(io, arena, cwd, span, access);
    try testing.expectEqualStrings(try mem.concat(arena, u8, &.{
        HEAD,
        try shown(arena, "src/a.odin", 7, "scale :: proc(p: Point, k: int) -> Point {\n" ++
            "\tq := p\n\treturn {q.x * k, q.y * k}\n}"),
        try shown(arena, "src/a.odin", 3, "Point :: struct {\n\tx, y: int,\n}"),
        "\n" ++ END,
    }), got);

    // a failed edit (native tool): its first line is found, indentation ignored
    const failed = try region_span(arena, &.{.{
        .name = "edit",
        .args = "{\"path\":\"src/a.odin\",\"edits\":[{\"old\":\"keep :: proc() {}\\n" ++
            "not there\",\"new\":\"not applied\"}]}",
        .failed = true,
    }});
    try testing.expectEqualStrings(
        try mem.concat(arena, u8, &.{
            HEAD, try shown(arena, "src/a.odin", 12, "keep :: proc() {}"), "\n" ++ END,
        }),
        try regions(io, arena, cwd, failed, access),
    );
    try testing.expectEqualStrings("", try regions(io, arena, cwd, &.{}, access));
    // An edit that the policy refused ran nothing: no region, unlike the reference.
    const refused = try region_span(arena, &.{.{
        .name = "edit",
        .args = "{\"path\":\"src/a.odin\",\"old\":\"keep :: proc() {}\",\"new\":\"x\"}",
        .failed = true,
        .refused = true,
    }});
    try testing.expectEqualStrings("", try regions(io, arena, cwd, refused, access));

    const note = try std.mem.concat(arena, u8, &.{ "summary\n\n", got, "\n\nskill x was loaded" });
    try testing.expectEqualStrings("summary\n\nskill x was loaded", try regions_cut(arena, note));
}

// The reference passes a budget of the head, the end and 60 bytes. Zig has one fixed limit
// (BLOCK_BYTES_MAX, 7500 bytes), so three large definitions edited later fill the block: the
// older failed edit does not fit, and the field edit, the newest, comes first as "lines 4-4".
// reference: src/agent_core/fold_regions_test.odin:52
test "reference: fold regions keep the newest regions under the block limit" {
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
    const fill: [74]u8 = @splat('x');
    const line_old = "\t// o" ++ fill[1..];
    const line_a = "\t// a" ++ fill[1..];
    const line_b = "\t// b" ++ fill[1..];
    var old_body: std.ArrayList(u8) = .empty;
    var a_body: std.ArrayList(u8) = .empty;
    var b_body: std.ArrayList(u8) = .empty;
    for (0..30) |_| try old_body.appendSlice(arena, line_old ++ "\n");
    for (0..30) |_| try a_body.appendSlice(arena, line_a ++ "\n");
    for (0..26) |_| try b_body.appendSlice(arena, line_b ++ "\n");
    const a_region = try std.mem.concat(arena, u8, &.{ "a_big :: proc() {\n", a_body.items, "}" });
    const b_region = try std.mem.concat(arena, u8, &.{ "b_big :: proc() {\n", b_body.items, "}" });
    const source = try std.mem.concat(arena, u8, &.{
        REGION_SOURCE,
        "\nold_big :: proc() {\n",
        old_body.items,
        "}\n\n",
        a_region,
        "\n\n",
        b_region,
        "\n",
    });
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/a.odin", .data = source });
    const span = try region_span(arena, &.{
        .{
            .code = "edit{path=\"src/a.odin\", old=\"old_big :: proc() {\\n" ++
                "not there\", new=\"not applied\"}",
            .name = "edit",
            .args = "{\"path\":\"src/a.odin\",\"old\":\"old_big :: proc() {\\nnot there\"," ++
                "\"new\":\"not applied\"}",
            .failed = true,
        },
        .{
            .code = "edit{path=\"src/a.odin\", old=\"x\", new=\"" ++ line_a ++ "\"}",
            .name = "edit",
            .args = "{\"path\":\"src/a.odin\",\"old\":\"x\",\"new\":\"\\" ++ line_a[1..] ++
                "\"}",
        },
        .{
            .code = "edit{path=\"src/a.odin\", old=\"x\", new=\"" ++ line_b ++ "\"}",
            .name = "edit",
            .args = "{\"path\":\"src/a.odin\",\"old\":\"x\",\"new\":\"\\" ++ line_b[1..] ++
                "\"}",
        },
        .{
            .code = "edit{path=\"src/a.odin\", old=\"x\", new='\\tx, y: int,'}",
            .name = "edit",
            .args = "{\"path\":\"src/a.odin\",\"old\":\"x\",\"new\":\"\\tx, y: int,\"}",
        },
    });
    const got = try regions(io, arena, cwd, span, .{ .gate = &gate });
    const expected = try std.mem.concat(arena, u8, &.{
        HEAD,
        try shown(arena, "src/a.odin", 4, "\tx, y: int,"),
        try shown(arena, "src/a.odin", 80, b_region),
        try shown(arena, "src/a.odin", 47, a_region),
        "\n" ++ END,
    });
    try testing.expectEqualStrings(expected, got);
    try testing.expect(got.len <= BLOCK_BYTES_MAX);
}
