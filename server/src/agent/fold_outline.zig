//! The outline keeps edited paths across folds and refreshes their definitions from disk.
const std = @import("std");
const files = @import("fold_file.zig");
const TreeFinder = @import("../syntax/tree_finder.zig");
const grammars = @import("../syntax/grammars.zig");
const ts = @import("../syntax/ts.zig");
const Message = @import("../providers/types.zig").Message;
const Allocator = std.mem.Allocator;
const mem = std.mem;

pub const HEAD = "Outline of the files you edited (signatures, line ranges; " ++
    "read a body with read{path, offset, limit}):";
const SKIPPED = "not shown (cap): ";
const BODY_BUDGET_BYTES = 1500 * 4;
const FILE_COUNT_MAX = 24;
const LABEL_BYTES_MAX = 160;
const CAPTURE_COUNT_MAX = 64;
const MATCH_COUNT_MAX = 1 << 20;
const DEPTH_MAX = 64;

pub const BuildError = files.Error;
pub const Cut = struct {
    rest: []const u8,
    paths: []const []const u8 = &.{},
};

/// Rebuild the outline using the built-in grammars. Empty when no file has definitions.
fn outline(
    io: std.Io,
    arena: Allocator,
    cwd: []const u8,
    span: []const Message,
    previous_note: []const u8,
    access: files.Access,
) BuildError![]const u8 {
    var trees: TreeFinder = .{ .io = io };
    defer trees.deinit();
    return outline_with(&trees, arena, cwd, span, previous_note, access);
}

/// Use the session's grammar store when it is available. Never guess definitions from lines.
pub fn outline_with(
    trees: *TreeFinder,
    arena: Allocator,
    cwd: []const u8,
    span: []const Message,
    previous_note: []const u8,
    access: files.Access,
) BuildError![]const u8 {
    var scratch_state: std.heap.ArenaAllocator = .init(arena);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const prev = try outline_cut(scratch, previous_note);
    const uses = try files.uses(scratch, span, .outline);
    var paths: std.array_hash_map.String(void) = .empty;
    for (prev.paths) |path| try remember(scratch, &paths, path);
    for (uses) |use| try remember(scratch, &paths, use.path);
    return render(trees, arena, scratch, cwd, paths.keys(), BODY_BUDGET_BYTES, access);
}

fn remember(
    arena: Allocator,
    paths: *std.array_hash_map.String(void),
    path: []const u8,
) Allocator.Error!void {
    _ = paths.orderedRemove(path);
    if (paths.count() == FILE_COUNT_MAX) _ = paths.orderedRemove(paths.keys()[0]);
    try paths.put(arena, path, {});
}

/// Remove the first outline block and return its paths oldest first, including the skipped files.
pub fn outline_cut(arena: Allocator, text: []const u8) Allocator.Error!Cut {
    const at = mem.find(u8, text, HEAD) orelse return .{ .rest = text };
    const block = text[at..];
    const end = mem.find(u8, block, "\n\n") orelse block.len;
    var paths: std.ArrayList([]const u8) = .empty;
    var lines = mem.splitScalar(u8, block[0..end], '\n');
    _ = lines.next();
    while (lines.next()) |line| {
        if (mem.startsWith(u8, line, " ")) continue;
        if (mem.startsWith(u8, line, SKIPPED)) {
            var skipped = mem.splitSequence(u8, line[SKIPPED.len..], ", ");
            while (skipped.next()) |path| {
                if (path.len != 0) try paths.append(arena, path);
            }
            continue;
        }
        if (mem.find(u8, line, ": ")) |colon| {
            if (colon != 0) try paths.append(arena, line[0..colon]);
        }
    }
    mem.reverse([]const u8, paths.items);
    return .{
        .rest = try files.cut_text(arena, text[0..at], block[end..]),
        .paths = paths.items,
    };
}

fn render(
    trees: *TreeFinder,
    arena: Allocator,
    scratch: Allocator,
    cwd: []const u8,
    paths: []const []const u8,
    budget: usize,
    access: files.Access,
) BuildError![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var skipped: std.ArrayList([]const u8) = .empty;
    var left = budget;
    var index = paths.len;
    while (index > 0) {
        index -= 1;
        const path = try files.path(scratch, cwd, paths[index]);
        const grammar = trees.grammar_of(path.full) orelse continue;
        var file_state: std.heap.ArenaAllocator = .init(scratch);
        defer file_state.deinit();
        const file = file_state.allocator();
        const data = try files.load(trees.io, file, path.full, access) orelse continue;
        const rows = try outline_rows(file, grammar, data);
        if (rows.len == 0) continue;
        var block = try render_file(file, path.shown, grammar.name, rows, false);
        if (block.len > left) block = try render_file(file, path.shown, grammar.name, rows, true);
        if (block.len > left) {
            try skipped.append(scratch, path.shown);
            continue;
        }
        if (out.items.len == 0) try out.appendSlice(arena, HEAD ++ "\n");
        left -= block.len;
        try out.appendSlice(arena, block);
    }
    if (skipped.items.len != 0) {
        if (out.items.len == 0) try out.appendSlice(arena, HEAD ++ "\n");
        try out.appendSlice(arena, SKIPPED);
        for (skipped.items, 0..) |path, at| {
            if (at != 0) try out.appendSlice(arena, ", ");
            try out.appendSlice(arena, path);
        }
    }
    return mem.trimEnd(u8, out.items, "\n");
}

fn render_file(
    arena: Allocator,
    path: []const u8,
    lang: []const u8,
    rows: []const Row,
    top_only: bool,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var count: usize = 0;
    for (rows) |row| count += @intFromBool(!top_only or row.depth == 0);
    try out.print(arena, "{s}: {d} definitions ({s})\n", .{ path, count, lang });
    for (rows) |row| {
        if (top_only and row.depth != 0) continue;
        const padding: [2 * DEPTH_MAX]u8 = @splat(' ');
        try out.appendSlice(arena, padding[0 .. 2 * (@as(usize, row.depth) + 1)]);
        try out.print(arena, "{d}-{d}  {s}\n", .{ row.first, row.last, row.label });
    }
    return out.items;
}

const Row = struct {
    first: u32,
    last: u32,
    label: []const u8,
    depth: u8,
};

const Bytes = struct {
    start: u32,
    end: u32,

    fn of(node: ts.Node) Bytes {
        return .{ .start = ts.ts_node_start_byte(node), .end = ts.ts_node_end_byte(node) };
    }

    fn holds(outer: Bytes, inner: Bytes) bool {
        return outer.start <= inner.start and inner.end <= outer.end;
    }

    fn before(_: void, a: Bytes, b: Bytes) bool {
        return a.start < b.start;
    }
};

const Item = struct {
    range: Bytes,
    name: Bytes,
    first: u32,
    last: u32,
    pattern: u16,
    kind: Kind,
    label: []const u8,

    const Kind = enum { function, value, other };

    fn before(_: void, a: Item, b: Item) bool {
        if (a.range.start != b.range.start) return a.range.start < b.range.start;
        if (a.range.end != b.range.end) return a.range.end > b.range.end;
        if (a.name.start != b.name.start) return a.name.start < b.name.start;
        if (a.name.end != b.name.end) return a.name.end < b.name.end;
        return a.pattern < b.pattern;
    }
};

const Role = enum { item, name, context, ignored };

// The shared queries mark which source tokens belong in the display label. The definition
// finder keeps only names and lines, so read the @context captures here as well as @name.
fn outline_rows(
    arena: Allocator,
    grammar: grammars.Grammar,
    data: []const u8,
) Allocator.Error![]const Row {
    if (grammar.outline.len == 0) return &.{};
    const parser = ts.ts_parser_new() orelse return &.{};
    defer ts.ts_parser_delete(parser);
    if (!ts.ts_parser_set_language(parser, grammar.language)) return &.{};
    const tree = ts.ts_parser_parse_string(parser, null, data.ptr, @intCast(data.len)) orelse
        return &.{};
    defer ts.ts_tree_delete(tree);
    var error_offset: u32 = 0;
    var query_error: ts.QueryError = .none;
    const query = ts.ts_query_new(
        grammar.language,
        grammar.outline.ptr,
        @intCast(grammar.outline.len),
        &error_offset,
        &query_error,
    ) orelse return &.{};
    defer ts.ts_query_delete(query);
    const cursor = ts.ts_query_cursor_new() orelse return &.{};
    defer ts.ts_query_cursor_delete(cursor);
    const roles = capture_roles(query);
    ts.ts_query_cursor_exec(cursor, query, ts.ts_tree_root_node(tree));
    var items: std.ArrayList(Item) = .empty;
    var match: ts.QueryMatch = undefined;
    for (0..MATCH_COUNT_MAX) |_| {
        if (!ts.ts_query_cursor_next_match(cursor, &match)) break;
        if (match.capture_count > CAPTURE_COUNT_MAX or !predicates_pass(query, match, data))
            continue;
        const captures = match.captures[0..match.capture_count];
        for (captures, 0..) |capture, at| {
            if (role_of(&roles, capture.index) != .item) continue;
            if (try item_of(arena, &roles, captures, at, match.pattern_index, data)) |item|
                try items.append(arena, item);
        }
    }
    mem.sort(Item, items.items, {}, Item.before);
    return nest(arena, items.items);
}

fn role_of(roles: *const [CAPTURE_COUNT_MAX]Role, index: u32) Role {
    return if (index < roles.len) roles[index] else .ignored;
}

fn capture_roles(query: *const ts.Query) [CAPTURE_COUNT_MAX]Role {
    var roles: [CAPTURE_COUNT_MAX]Role = @splat(.ignored);
    for (0..@min(ts.ts_query_capture_count(query), roles.len)) |index| {
        var len: u32 = 0;
        const name = ts.ts_query_capture_name_for_id(query, @intCast(index), &len);
        roles[index] = std.meta.stringToEnum(Role, name[0..len]) orelse .ignored;
    }
    return roles;
}

fn owns(
    roles: *const [CAPTURE_COUNT_MAX]Role,
    captures: []const ts.QueryCapture,
    item_at: usize,
    name: Bytes,
) bool {
    var sole: ?usize = null;
    var count: u32 = 0;
    var owner: ?usize = null;
    var size: u32 = std.math.maxInt(u32);
    for (captures, 0..) |capture, at| {
        if (role_of(roles, capture.index) != .item) continue;
        sole = at;
        count += 1;
        const range = Bytes.of(capture.node);
        if (range.holds(name) and range.end - range.start < size) {
            owner = at;
            size = range.end - range.start;
        }
    }
    if (owner) |index| return index == item_at;
    return count == 1 and sole == item_at;
}

fn item_of(
    arena: Allocator,
    roles: *const [CAPTURE_COUNT_MAX]Role,
    captures: []const ts.QueryCapture,
    at: usize,
    pattern: u16,
    data: []const u8,
) Allocator.Error!?Item {
    var pieces_buffer: [CAPTURE_COUNT_MAX]Bytes = undefined;
    var pieces: std.ArrayList(Bytes) = .initBuffer(&pieces_buffer);
    var name: Bytes = .{ .start = std.math.maxInt(u32), .end = 0 };
    for (captures) |capture| {
        const range = Bytes.of(capture.node);
        switch (role_of(roles, capture.index)) {
            .name => {
                if (!owns(roles, captures, at, range)) continue;
                name.start = @min(name.start, range.start);
                name.end = @max(name.end, range.end);
            },
            .context => {},
            else => continue,
        }
        pieces.appendAssumeCapacity(range);
    }
    if (name.start == std.math.maxInt(u32)) return null;
    var node = captures[at].node;
    for (0..DEPTH_MAX) |_| {
        if (Bytes.of(node).holds(name)) break;
        const parent = ts.ts_node_parent(node);
        if (ts.ts_node_is_null(parent)) break;
        node = parent;
    }
    const kind = item_kind(node);
    node = wrapper(node);
    const start = ts.ts_node_start_point(node);
    const end = ts.ts_node_end_point(node);
    const last = if (end.column == 0 and end.row > start.row) end.row else end.row + 1;
    mem.sort(Bytes, pieces.items, {}, Bytes.before);
    return .{
        .range = Bytes.of(node),
        .name = name,
        .first = start.row + 1,
        .last = last,
        .pattern = pattern,
        .kind = kind,
        .label = try label_of(arena, pieces.items, data),
    };
}

fn item_kind(node: ts.Node) Item.Kind {
    const node_kind = grammars.kind_of_node_type(ts.kind(node));
    switch (node_kind) {
        .function, .method, .procedure => return .function,
        .constant, .variable => {},
        else => return .other,
    }
    for (0..@min(ts.ts_node_named_child_count(node), 8)) |index| {
        const child = ts.ts_node_named_child(node, @intCast(index));
        if (mem.startsWith(u8, ts.kind(child), "builtin_")) continue;
        switch (grammars.kind_of_node_type(ts.kind(child))) {
            .function, .method, .procedure => return .function,
            .@"struct", .@"enum", .@"union", .class, .interface, .type => return .other,
            else => {},
        }
    }
    return .value;
}

fn wrapper(declaration: ts.Node) ts.Node {
    var node = declaration;
    for (0..DEPTH_MAX) |_| {
        const parent = ts.ts_node_parent(node);
        if (ts.ts_node_is_null(parent)) break;
        if (ts.ts_node_is_null(ts.ts_node_parent(parent))) break;
        if (!wraps(parent, node)) break;
        node = parent;
    }
    return node;
}

fn wraps(parent: ts.Node, child: ts.Node) bool {
    var cursor = ts.ts_tree_cursor_new(parent);
    defer ts.ts_tree_cursor_delete(&cursor);
    if (!ts.ts_tree_cursor_goto_first_child(&cursor)) return false;
    const count = ts.ts_node_child_count(parent);
    for (0..count) |_| {
        if (ts.ts_node_eq(ts.ts_tree_cursor_current_node(&cursor), child)) {
            const field = ts.ts_tree_cursor_current_field_name(&cursor) orelse return false;
            const name = mem.span(field);
            return mem.eql(u8, name, "definition") or mem.eql(u8, name, "declaration");
        }
        if (!ts.ts_tree_cursor_goto_next_sibling(&cursor)) break;
    }
    return false;
}

fn label_of(arena: Allocator, pieces: []const Bytes, data: []const u8) Allocator.Error![]const u8 {
    var buffer: [LABEL_BYTES_MAX + "…".len]u8 = undefined;
    var output: std.ArrayList(u8) = .initBuffer(&buffer);
    var end: u32 = 0;
    var space = false;
    for (pieces) |piece| {
        if (piece.end <= end) continue;
        if (end != 0 and piece.start > end and
            mem.findScalar(u8, "([{", data[end - 1]) == null and
            mem.findScalar(u8, ")]},;", data[piece.start]) == null) space = true;
        for (data[@max(piece.start, end)..piece.end]) |byte| {
            if (mem.findScalar(u8, " \t\n\r", byte) != null) {
                space = true;
                continue;
            }
            const gap: usize = @intFromBool(space and output.items.len != 0);
            if (output.items.len + gap >= LABEL_BYTES_MAX) {
                if (gap != 0 and output.items.len < LABEL_BYTES_MAX)
                    output.appendAssumeCapacity(' ');
                if (byte & 0xc0 == 0x80) {
                    while (output.items.len > 0) {
                        const dropped = output.pop().?;
                        if (dropped & 0xc0 != 0x80) break;
                    }
                }
                output.appendSliceAssumeCapacity("…");
                return arena.dupe(u8, output.items);
            }
            if (gap != 0) output.appendAssumeCapacity(' ');
            output.appendAssumeCapacity(byte);
            space = false;
        }
        end = piece.end;
    }
    return arena.dupe(u8, output.items);
}

fn nest(arena: Allocator, items: []const Item) Allocator.Error![]const Row {
    const Open = struct { range: Bytes, hides_values: bool, kept: bool };
    var open_buffer: [DEPTH_MAX]Open = undefined;
    var open: std.ArrayList(Open) = .initBuffer(&open_buffer);
    var rows: std.ArrayList(Row) = .empty;
    var previous: ?Item = null;
    for (items) |item| {
        if (previous) |last| {
            if (std.meta.eql(last.range, item.range) and std.meta.eql(last.name, item.name))
                continue;
        }
        previous = item;
        while (open.last()) |top| {
            if (top.range.end > item.range.start and !std.meta.eql(top.range, item.range)) break;
            _ = open.pop();
        }
        const parent = open.last();
        const depth = open.items.len;
        const hides_values = if (parent) |top| top.hides_values else false;
        const kept = (if (parent) |top| top.kept else true) and
            !(item.kind == .value and hides_values);
        open.appendBounded(.{
            .range = item.range,
            .hides_values = hides_values or item.kind == .function,
            .kept = kept,
        }) catch continue;
        if (!kept) continue;
        try rows.append(arena, .{
            .first = item.first,
            .last = item.last,
            .label = item.label,
            .depth = @intCast(depth),
        });
    }
    return rows.items;
}

const Predicate = enum { @"eq?", @"not-eq?", @"any-of?", @"not-any-of?" };

fn predicates_pass(query: *const ts.Query, match: ts.QueryMatch, data: []const u8) bool {
    var count: u32 = 0;
    const steps = ts.ts_query_predicates_for_pattern(query, match.pattern_index, &count);
    var at: u32 = 0;
    while (at < count) {
        var end = at;
        while (end < count and steps[end].type != .done) end += 1;
        const parts = steps[at..end];
        at = end + 1;
        if (parts.len == 0 or parts[0].type != .string) continue;
        const operator = string_value(query, parts[0].value_id);
        if (mem.endsWith(u8, operator, "!")) continue;
        const predicate = std.meta.stringToEnum(Predicate, operator) orelse return false;
        if (parts.len < 3 or parts[1].type != .capture) return false;
        const subject = capture_text(match, parts[1].value_id, data) orelse continue;
        var equal = false;
        for (parts[2..]) |part| {
            const other = switch (part.type) {
                .string => string_value(query, part.value_id),
                .capture => capture_text(match, part.value_id, data) orelse "",
                .done => unreachable,
            };
            equal = equal or mem.eql(u8, subject, other);
        }
        switch (predicate) {
            .@"eq?", .@"any-of?" => if (!equal) return false,
            .@"not-eq?", .@"not-any-of?" => if (equal) return false,
        }
    }
    return true;
}

fn capture_text(match: ts.QueryMatch, id: u32, data: []const u8) ?[]const u8 {
    for (match.captures[0..match.capture_count]) |capture| {
        if (capture.index == id) return ts.text(capture.node, data);
    }
    return null;
}

fn string_value(query: *const ts.Query, id: u32) []const u8 {
    var length: u32 = 0;
    const value = ts.ts_query_string_value_for_id(query, id, &length);
    return value[0..length];
}
const testing = std.testing;
const ToolBlock = @import("../providers/types.zig").Block;
const harness_files = @import("../harness/files.zig");

test "fold outline: refresh edited files in last-edit order and carry previous paths" {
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
    try tmp.dir.writeFile(io, .{ .sub_path = "main.zig", .data = "fn before() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "carry.zig", .data = "fn carry() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "helper.zig", .data = "pub fn helper() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "binary.zig", .data = "\x00fn junk() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "fn ignored() void {}\n" });

    const edit_json =
        \\{"path":"main.zig","oldText":"fn before()","newText":"// docs\n\npub fn after()"}
    ;
    const edit = try harness_files.edit(
        arena,
        &.{ .io = io, .root = cwd },
        .parse(arena, edit_json),
        false,
    );
    try testing.expect(!edit.failed);
    const code =
        \\local target = 'helper.zig'
        \\-- tools.write{path='fake.zig'}
        \\tools.write({path=target, content=[=[pub fn helper() void {}]=]})
    ;
    const blocks = [_]ToolBlock{
        .{ .tool_call = .{ .id = "1", .name = "write", .args_json = "{\"path\":\"main.zig\"}" } },
        .{ .tool_call = .{
            .id = "2",
            .name = "codemode",
            .args_json = try std.json.Stringify.valueAlloc(arena, .{ .code = code }, .{}),
        } },
        .{ .tool_call = .{ .id = "3", .name = "edit", .args_json = edit_json } },
    };
    const previous = "summary\n\n" ++ HEAD ++ "\n" ++
        "carry.zig: 1 definitions (zig)\n  8-8  fn carry\n" ++
        "not shown (cap): binary.zig, notes.txt, missing.zig\n\nnext";
    const cut = try outline_cut(arena, previous);
    try testing.expectEqualStrings("summary\n\nnext", cut.rest);
    const paths = [_][]const u8{ "missing.zig", "notes.txt", "binary.zig", "carry.zig" };
    try testing.expectEqual(paths.len, cut.paths.len);
    for (paths, cut.paths) |expected, actual| try testing.expectEqualStrings(expected, actual);

    const expected =
        "Outline of the files you edited (signatures, line ranges; " ++
        "read a body with read{path, offset, limit}):\n" ++
        "main.zig: 1 definitions (zig)\n  3-3  pub fn after\n" ++
        "helper.zig: 1 definitions (zig)\n  1-1  pub fn helper\n" ++
        "carry.zig: 1 definitions (zig)\n  1-1  fn carry";
    const span: []const Message = &.{
        .{ .role = .assistant, .blocks = &blocks },
        .{ .role = .user, .blocks = &.{
            .{ .tool_result = .{ .call_id = "1", .parts = &.{} } },
            .{ .tool_result = .{
                .call_id = "2",
                .parts = &.{},
                .file_calls = &.{.{ .tool_call = .{
                    .id = "",
                    .name = "write",
                    .args_json = "{\"path\":\"helper.zig\"}",
                } }},
            } },
            .{ .tool_result = .{ .call_id = "3", .parts = &.{} } },
        } },
    };
    const got = try outline(io, arena, cwd, span, previous, .{ .gate = &gate });
    try testing.expectEqualStrings(expected, got);
    const access: files.Access = .{ .gate = &gate };
    try testing.expectEqualStrings(expected, try outline(io, arena, cwd, &.{}, got, access));
    try testing.expectEqualStrings("", try outline(io, arena, cwd, &.{}, "no outline", access));
}

test "fold outline: cut the older file at the cap" {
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
    var trees: TreeFinder = .{ .io = io };
    defer trees.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "fn a() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.zig", .data = "fn b() void {}\n" });
    const row = "b.zig: 1 definitions (zig)\n  1-1  fn b\n";
    const order = &.{ "a.zig", "b.zig" };
    const got = try render(&trees, arena, arena, cwd, order, row.len, .{ .gate = &gate });
    try testing.expectEqualStrings(HEAD ++ "\n" ++ row ++ "not shown (cap): a.zig", got);
}
const REFERENCE_PYTHON = "class Store:\n    def get(self, key):\n        return key\n\n" ++
    "def load(path):\n    return Store()\n";
const REFERENCE_TYPESCRIPT = "export function run(n: number): number {\n  return n * 2\n}\n";

// reference: src/agent_core/fold_outline_test.odin:105
test "fold reference: cap the outline and recover the paths in order" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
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
    const access: files.Access = .{ .gate = &gate };
    var trees: TreeFinder = .{ .io = io };
    defer trees.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "b.py", .data = REFERENCE_PYTHON });
    try tmp.dir.writeFile(io, .{ .sub_path = "c.ts", .data = REFERENCE_TYPESCRIPT });
    const paths = &.{ "b.py", "c.ts" };
    const full = try render(&trees, arena, arena, cwd, paths, BODY_BUDGET_BYTES, access);
    const ts_outline = "\nc.ts: 1 definitions (typescript)\n  1-3  function run()";
    const head = "Outline of the files you edited (signatures, line ranges; " ++
        "read a body with read{path, offset, limit}):";
    const small = try render(&trees, arena, arena, cwd, paths, 30 * 4, access);
    try testing.expectEqualStrings(head ++ ts_outline ++
        "\nb.py: 2 definitions (python)\n  1-3  class Store\n  5-6  def load", small);
    const tiny = try render(&trees, arena, arena, cwd, paths, 25 * 4, access);
    try testing.expectEqualStrings(head ++ ts_outline ++ "\nnot shown (cap): b.py", tiny);
    const missing = &.{ "missing.odin", "x.txt" };
    try testing.expectEqualStrings("", try render(
        &trees,
        arena,
        arena,
        cwd,
        missing,
        BODY_BUDGET_BYTES,
        access,
    ));
    for ([_][]const u8{ full, tiny }) |block| {
        const cut = try outline_cut(arena, try arena.print("before\n\n{s}\n\nafter", .{block}));
        try testing.expectEqualStrings("before\n\nafter", cut.rest);
        try testing.expectEqualStrings("b.py,c.ts", try mem.join(arena, ",", cut.paths));
    }
    var merged: std.array_hash_map.String(void) = .empty;
    for ([_][]const u8{ "x", "b.py" }) |path| try remember(arena, &merged, path);
    for ([_][]const u8{ "b.py", "y" }) |path| try remember(arena, &merged, path);
    try testing.expectEqualStrings("x,b.py,y", try mem.join(arena, ",", merged.keys()));
}
