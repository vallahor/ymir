//! Tests of the Lua display layout over the pinned tree-sitter Lua grammar.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const ts = @import("ts.zig");
const grammars = @import("grammars.zig");
const repair = @import("../codemode/repair.zig");
const lua_display = @import("lua_display.zig");

/// The kinds and the leaf bytes of a tree, in order. Statement separators that the layout may
/// drop are left out.
fn token_bytes(arena: Allocator, root: ts.Node, src: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try collect(arena, &out, root, src, "", 0);
    return out.items;
}

fn collect(
    arena: Allocator,
    out: *std.ArrayList(u8),
    node: ts.Node,
    src: []const u8,
    parent: []const u8,
    depth: u32,
) Allocator.Error!void {
    if (depth > 4 * lua_display.DEPTH_MAX) return;
    const kind = std.mem.span(ts.ts_node_type(node));
    if (std.mem.eql(u8, kind, "empty_statement")) return;
    if (std.mem.eql(u8, kind, ";") and std.mem.eql(u8, parent, "return_statement")) return;
    try out.appendSlice(arena, kind);
    try out.append(arena, 0);
    const count = ts.ts_node_child_count(node);
    if (std.mem.eql(u8, kind, "string") or std.mem.eql(u8, kind, "comment") or count == 0) {
        try out.appendSlice(arena, src[ts.ts_node_start_byte(node)..ts.ts_node_end_byte(node)]);
        try out.append(arena, 0);
        return;
    }
    for (0..count) |i| {
        try collect(arena, out, ts.ts_node_child(node, @intCast(i)), src, kind, depth + 1);
    }
}

fn new_parser() !*ts.Parser {
    const parser = ts.ts_parser_new() orelse return error.NoParser;
    if (!ts.ts_parser_set_language(parser, grammars.builtin_grammar(.lua).language)) {
        ts.ts_parser_delete(parser);
        return error.NoLanguage;
    }
    return parser;
}

fn format_tree(
    gpa: Allocator,
    tree: ?*ts.Tree,
    src: []const u8,
    positions: []const u32,
) Allocator.Error!?lua_display.Display {
    const root: ts.Node = if (tree) |t| ts.ts_tree_root_node(t) else std.mem.zeroes(ts.Node);
    return lua_display.format(gpa, root, src, positions);
}

// reference: src/lua_display/lua_display_test.odin:26
test "lua display: node layout of the real Lua grammar" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parser = try new_parser();
    defer ts.ts_parser_delete(parser);
    const cases = [_][]const u8{
        "if a then if b then f() elseif c then g() else h() end else j() end",
        "for i=1,3 do while ok do f(i);break end end;for k,v in pairs(t) do use(k,v) end",
        "local function f(x,...) do repeat x=x-1 until x<1 end;return ... end;f(1)",
        "local t={a=1,b={2,3},[f()]=function(x) return x+1 end};text(t):next().done()",
        "local t={a=1;b=2};text(t)",
        "local t={ [ [=[key]=] ]=2 };text(t[ [==[key]==] ])",
        "local s=\"\\x41\\u{1f600}\\123\\z  x\";text(s)",
        "local s=\"continued\\\n string\";text(s)",
        "local s='é \\' \\\\';-- exact 雪\nlocal r=[==[a\n  b ]=] regex \\d+\n]==];--[====[\n" ++
            " embedded \"x\"\n]====]\ntext(s,r)",
        "local s=[=[\n```\n]=];text(s)",
    };
    for (cases) |src| {
        const tree = lua_display.parse(parser, src) orelse return error.NoTree;
        defer ts.ts_tree_delete(tree);
        var display = (try format_tree(gpa, tree, src, &.{})) orelse {
            std.debug.print("no display: {s}\n", .{src});
            return error.NoDisplay;
        };
        defer display.deinit(gpa);
        try testing.expect(std.mem.findScalar(u8, display.text, '\n') != null);
        try testing.expectEqual(display.text.len + 1, display.positions.len);
        for (0..display.text.len) |i| {
            const a = display.positions[i];
            const b = display.positions[i + 1];
            try testing.expect(a <= b and b <= src.len);
        }
        const tree2 = ts.ts_parser_parse_string(
            parser,
            null,
            display.text.ptr,
            @intCast(display.text.len),
        ) orelse return error.NoTree;
        defer ts.ts_tree_delete(tree2);
        // The display still parses.
        try testing.expect(!ts.ts_node_has_error(ts.ts_tree_root_node(tree2)));
        try testing.expectEqualStrings(
            try token_bytes(arena, ts.ts_tree_root_node(tree), src),
            try token_bytes(arena, ts.ts_tree_root_node(tree2), display.text),
        );
        var again = (try format_tree(gpa, tree2, display.text, &.{})) orelse
            return error.NoDisplay;
        defer again.deinit(gpa);
        try testing.expectEqualStrings(display.text, again.text);
    }
    // Screenshot cases, opaque punctuation, and semicolons needed before parenthesized calls.
    const pairs = [_][2][]const u8{
        .{
            "local states, tracking, attempts = {}, {}, {};gate{};text(r);",
            "local states, tracking, attempts = {}, {}, {}\ngate {}\ntext(r)",
        },
        .{
            "f({}, {}, {});local ok=a or(r.exit==0) and(not(r.failed));text(ok)",
            "f({}, {}, {})\nlocal ok = a or (r.exit == 0) and (not (r.failed))\ntext(ok)",
        },
        .{ "do text(r); end;", "do\n  text(r)\nend" },
        .{ "return {};", "return {}" },
        .{ "local function f() return 1; end", "local function f()\n  return 1\nend" },
        .{ "local function f() return; end", "local function f()\n  return\nend" },
        .{ "local x=f;(g)()", "local x = f;\n(g)()" },
        .{ "f();-- boundary\n(g)()", "f();\n-- boundary\n(g)()" },
        .{ "f();;(g)()", "f()\n;\n(g)()" },
        .{
            "local s=\"end; or(x) {}\";-- keep ;\ntext(s);",
            "local s = \"end; or(x) {}\"\n-- keep ;\ntext(s)",
        },
        // A unary operator holds its operand; - - stays apart (-- opens a comment); not is a
        // word.
        .{
            "for i=math.max(1,#rows-7),#rows do local r=rows[#rows]; f(-x,- -y,~m,not ok) end",
            "for i = math.max(1, #rows - 7), #rows do\n  local r = rows[#rows]\n" ++
                "  f(-x, - -y, ~m, not ok)\nend",
        },
    };
    const calls = [_][]const u8{
        "text(tools.read{path='a;b'})",
        "text(tools.read{path=[=[x;y]=]})",
        "text(tools.bash{command='rg -n \"a|b\" ui/app/{X,Y}.zig | head -50'})",
    };
    const sample = calls[0] ++ ";" ++ calls[1] ++ ";" ++ calls[2] ++
        " local function f() text('nested') end";
    const tree_sample = lua_display.parse(parser, sample) orelse return error.NoTree;
    defer ts.ts_tree_delete(tree_sample);
    var shown = (try format_tree(gpa, tree_sample, sample, &.{})) orelse return error.NoDisplay;
    defer shown.deinit(gpa);
    try testing.expectEqualStrings(
        "text(tools.read {\n  path = 'a;b'\n})\n" ++
            "text(tools.read {\n  path = [=[x;y]=]\n})\n" ++
            "text(tools.bash {\n  command = 'rg -n \"a|b\" ui/app/{X,Y}.zig | head -50'\n})\n" ++
            "local function f()\n  text('nested')\nend",
        shown.text,
    );
    for (pairs) |pair| {
        const tree = lua_display.parse(parser, pair[0]) orelse return error.NoTree;
        defer ts.ts_tree_delete(tree);
        var display = (try format_tree(gpa, tree, pair[0], &.{})) orelse {
            try testing.expectEqualStrings(pair[1], "");
            continue;
        };
        defer display.deinit(gpa);
        try testing.expectEqualStrings(pair[1], display.text);
        try testing.expectEqual(pair[0].len, display.positions[display.positions.len - 1]);
        const tree2 = lua_display.parse(parser, display.text) orelse return error.NoTree;
        defer ts.ts_tree_delete(tree2);
        try testing.expectEqualStrings(
            try token_bytes(arena, ts.ts_tree_root_node(tree), pair[0]),
            try token_bytes(arena, ts.ts_tree_root_node(tree2), display.text),
        );
    }
    const deep_open: [lua_display.DEPTH_MAX * 2]u8 = @splat('(');
    const deep_close: [lua_display.DEPTH_MAX * 2]u8 = @splat(')');
    const failures = [_][]const u8{
        "if x then",
        "local x=",
        "text('open",
        "text([====[unfinished",
        "if then end",
        "local x={a=}",
        "end",
        "::again:: goto again",
        "local x <const> = 1",
        &deep_open ++ "a" ++ &deep_close,
    };
    for (failures) |src| {
        const tree = lua_display.parse(parser, src);
        defer if (tree) |t| ts.ts_tree_delete(t);
        var display = try format_tree(gpa, tree, src, &.{});
        defer if (display) |*d| d.deinit(gpa);
        try testing.expect(display == null);
    }
    // Parse the runtime's repaired source, but retain every original string byte in display
    // and selection.
    const repaired_cases = [_][]const u8{
        "local p=\"close\\(&.*db\";text(p)",
        "local p=\"é\\q雪\";text(p)",
        "local p=\"first\n雪\";text(p)",
    };
    for (repaired_cases) |src| {
        const prepared = try repair.escapes(arena, src);
        const positions = (try lua_display.escape_positions(arena, src, prepared)) orelse
            return error.NoPositions;
        const tree = lua_display.parse(parser, prepared) orelse return error.NoTree;
        defer ts.ts_tree_delete(tree);
        var display = (try format_tree(gpa, tree, src, positions)) orelse
            return error.NoDisplay;
        defer display.deinit(gpa);
        try testing.expect(std.mem.findScalar(u8, display.text, '\n') != null);
        try testing.expectEqual(display.text.len + 1, display.positions.len);
        try testing.expectEqual(src.len, display.positions[display.positions.len - 1]);
        const prepared_display = try repair.escapes(arena, display.text);
        const tree2 = lua_display.parse(parser, prepared_display) orelse return error.NoTree;
        defer ts.ts_tree_delete(tree2);
        try testing.expect(!ts.ts_node_has_error(ts.ts_tree_root_node(tree2)));
        try testing.expectEqualStrings(
            try token_bytes(arena, ts.ts_tree_root_node(tree), prepared),
            try token_bytes(arena, ts.ts_tree_root_node(tree2), prepared_display),
        );
    }
    // The reference's {-1} map has no u32 form: the type refuses it.
    const tree_map = lua_display.parse(parser, "text(1)") orelse return error.NoTree;
    defer ts.ts_tree_delete(tree_map);
    const bad_maps = [_][]const u32{ &.{ 0, 7 }, &.{ 0, 2, 1, 7 }, &.{ 0, 8 } };
    for (bad_maps) |positions| {
        var display = try format_tree(gpa, tree_map, "text(1)", positions);
        defer if (display) |*d| d.deinit(gpa);
        try testing.expect(display == null);
    }
    // Bound work even for a large, shallow, valid chunk and cancellation itself.
    const large = try arena.alloc(u8, lua_display.BYTES_MAX);
    for (0..lua_display.BYTES_MAX / 4) |i| @memcpy(large[i * 4 ..][0..4], "f();");
    if (lua_display.parse(parser, large)) |tree| {
        defer ts.ts_tree_delete(tree);
        var display = try format_tree(gpa, tree, large, &.{});
        defer if (display) |*d| d.deinit(gpa);
        try testing.expect(display == null);
    }
    var budget: lua_display.ParseInput = .{ .src = "", .checks = lua_display.PARSE_CHECKS_MAX };
    var state: ts.ParseState = .{ .payload = &budget, .current_byte_offset = 0, .has_error = false };
    try testing.expect(lua_display.parse_progress(&state));
    try testing.expect(try format_tree(gpa, null, "text(1)", &.{}) == null);
    const oversize = try arena.alloc(u8, lua_display.BYTES_MAX + 1);
    @memset(oversize, 'x');
    try testing.expect(try format_tree(gpa, null, oversize, &.{}) == null);
}

/// The display text of `src`; error when the layout gives none.
fn display_of(gpa: Allocator, parser: *ts.Parser, src: []const u8) !lua_display.Display {
    const tree = lua_display.parse(parser, src) orelse return error.NoTree;
    defer ts.ts_tree_delete(tree);
    return (try format_tree(gpa, tree, src, &.{})) orelse error.NoDisplay;
}

// reference: src/lua_display/lua_display.odin:42 (emit: one statement per line, a space
// between tokens, two spaces of indent per block, table fields one per line)
test "lua display: the script card layout of the reference printer" {
    const gpa = testing.allocator;
    const parser = try new_parser();
    defer ts.ts_parser_delete(parser);
    // A one-line script of several statements: one statement per line.
    {
        var shown = try display_of(gpa, parser, "a=1;b=2;text(a,b)");
        defer shown.deinit(gpa);
        try testing.expectEqualStrings("a = 1\nb = 2\ntext(a, b)", shown.text);
    }
    // Nested blocks indent by two spaces per level.
    {
        var shown = try display_of(gpa, parser, "if a then for i=1,2 do f(i) end end");
        defer shown.deinit(gpa);
        try testing.expectEqualStrings(
            "if a then\n  for i = 1, 2 do\n    f(i)\n  end\nend",
            shown.text,
        );
    }
    // A long bracket string with line ends keeps all its lines, byte for byte.
    {
        const src = "local s=[=[one\ntwo\n  three]=];text(s)";
        var shown = try display_of(gpa, parser, src);
        defer shown.deinit(gpa);
        try testing.expectEqualStrings("local s = [=[one\ntwo\n  three]=]\ntext(s)", shown.text);
        try testing.expectEqual(src.len, shown.positions[shown.positions.len - 1]);
    }
    // A two-line bash command: both lines and the closing brace show; each shown byte of
    // the command maps to its own source byte.
    {
        const src = "tools.bash{command=[=[a\nb]=]}";
        var shown = try display_of(gpa, parser, src);
        defer shown.deinit(gpa);
        try testing.expectEqualStrings("tools.bash {\n  command = [=[a\nb]=]\n}", shown.text);
        const at = std.mem.find(u8, shown.text, "[=[a\nb]=]") orelse return error.NoString;
        const from = std.mem.find(u8, src, "[=[a\nb]=]") orelse return error.NoString;
        for (0..9) |i| try testing.expectEqual(from + i + 1, shown.positions[at + i + 1]);
        try testing.expectEqual(src.len, shown.positions[shown.positions.len - 1]);
    }
}
