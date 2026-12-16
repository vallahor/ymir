//! The wire form of a script's display (`x-ymir/lua_display`, version 1): the display text, its
//! boundary map as runs, and its colors. A client has no Lua grammar, so the server formats each
//! codemode script and sends the result; a script with no display sends none, and the client
//! shows the script as it is.
//!
//! The format is the one `src/api/lua_display.odin` at a0301b53d reads: map runs are
//! `[count, source boundary, step (0 or 1)]` and expand to one source boundary per display
//! boundary; colors are `[start, end, palette index]` with the palette `protocol.HighlightRole`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const ts = @import("ts.zig");
const grammars = @import("grammars.zig");
const lua_display = @import("lua_display.zig");
const lua_prepare = @import("lua_prepare.zig");
const protocol = @import("../wire/protocol.zig");
const highlight = @import("highlight.zig");

pub const VERSION: u32 = 1;
/// The map runs sent at most; a display that needs more sends none.
pub const RUNS_MAX: u32 = 8192;
/// The color runs sent at most; a display that needs more sends none.
pub const COLORS_MAX: u32 = 8192;

/// The tools whose input gets a display.
const DisplayTool = enum { codemode };

const Wire = struct {
    version: u32,
    source: []const u8,
    text: []const u8,
    map: []const [3]u32,
    colors: []const [3]u32,
};

/// The display JSON of a tool call: a codemode call's `args.code`; "": none. `highlighter`
/// colors the display; null: a display with no colors.
pub fn of_tool(
    arena: Allocator,
    highlighter: ?*highlight.Highlighter,
    tool: []const u8,
    args: []const u8,
) Allocator.Error![]const u8 {
    _ = std.meta.stringToEnum(DisplayTool, tool) orelse return "";
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, args, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return "",
        };
    if (value != .object) return "";
    const code = switch (value.object.get("code") orelse return "") {
        .string => |text| text,
        else => return "",
    };
    return (try encode(arena, highlighter, code)) orelse "";
}

/// The JSON of the display of script `code`; null: no display.
pub fn encode(
    arena: Allocator,
    highlighter: ?*highlight.Highlighter,
    code: []const u8,
) Allocator.Error!?[]const u8 {
    if (code.len == 0 or code.len > lua_display.BYTES_MAX) return null;
    const parser = ts.ts_parser_new() orelse return null;
    defer ts.ts_parser_delete(parser);
    if (!ts.ts_parser_set_language(parser, grammars.builtin_grammar(.lua).language)) return null;
    // The runtime accepts stray backslashes in quoted strings and tagged long brackets
    // (`[=tag[...]=tag]`): normalize to standard Lua for tree-sitter and map boundaries back.
    const prepared = try lua_prepare.prepare(arena, code, .codemode);
    if (prepared.unclosed != null) return null;
    const tree = lua_display.parse(parser, prepared.text) orelse return null;
    defer ts.ts_tree_delete(tree);
    const root = ts.ts_tree_root_node(tree);
    const display = (try lua_display.format(arena, root, code, prepared.positions)) orelse
        return null;
    assert(display.positions.len == display.text.len + 1);
    const map = (try runs_of(arena, display.positions)) orelse return null;
    const colors: []const [3]u32 = if (highlighter) |h|
        (try colors_of(arena, h, display.text)) orelse return null
    else
        &.{};
    const wire: Wire = .{
        .version = VERSION,
        .source = code,
        .text = display.text,
        .map = map,
        .colors = colors,
    };
    return try std.json.Stringify.valueAlloc(arena, wire, .{});
}

/// The runs of a boundary map: each `[count, base, step]` covers `count` boundaries from `base`
/// and grows by `step`; null: more than RUNS_MAX runs.
fn runs_of(arena: Allocator, positions: []const u32) Allocator.Error!?[]const [3]u32 {
    var runs: std.ArrayList([3]u32) = .empty;
    var i: usize = 0;
    while (i < positions.len) {
        const base = positions[i];
        const step: u32 = if (i + 1 < positions.len and positions[i + 1] == base + 1) 1 else 0;
        var end = i + 1;
        while (end < positions.len and
            positions[end] == base + @as(u32, @intCast(end - i)) * step)
        {
            end += 1;
        }
        if (runs.items.len >= RUNS_MAX) return null;
        try runs.append(arena, .{ @intCast(end - i), base, step });
        i = end;
    }
    return runs.items;
}

/// The color runs of the display text, from a highlight of the text itself (the layout puts in
/// bytes the script has not). `highlight.script_spans` runs `lua_prepare` so repaired escapes and
/// tagged long brackets highlight as one string or comment in `text` coordinates. Null: more than
/// COLORS_MAX runs.
fn colors_of(
    arena: Allocator,
    highlighter: *highlight.Highlighter,
    text: []const u8,
) Allocator.Error!?[]const [3]u32 {
    const spans = try highlight.script_spans(highlighter, arena, text);
    var colors: std.ArrayList([3]u32) = .empty;
    var last: u32 = 0;
    for (spans) |span| {
        if (span[2] == @backingInt(protocol.HighlightRole.plain)) continue;
        var start = span[0];
        const end = span[0] +| span[1];
        if (end > text.len) continue;
        start = @max(start, last);
        if (start >= end) continue;
        if (colors.items.len >= COLORS_MAX) return null;
        try colors.append(arena, .{ start, end, span[2] });
        last = end;
    }
    return colors.items;
}

const testing = std.testing;
// reference: src/gui/app_lua_display_test.odin:35 (the shown text, the original source, and
// the String color of every byte of the quoted and long-bracket literals)
test "lua display: the wire display of a script keeps its source and colors its literals" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const regex = "testing\\.benchmark|@\\(benchmark\\)|time\\.tick_now";
    const src = "if ready then local t={a=1,b={2,3}};local s=[=[x\t雪\nb]=];text(t,s) " ++
        "else text('no') end;finish()" ++
        ";local pattern=\"close\\(&.*db\";text(pattern)" ++ ";local raw=\"first\n雪\";text(raw)" ++
        ";local quoted=\"" ++ regex ++ "\";local long=[=[" ++ regex ++ "]=];text(quoted,long)";
    var highlighter: highlight.Highlighter = .init(testing.allocator, testing.io, null);
    defer highlighter.deinit();
    const args = try std.json.Stringify.valueAlloc(arena, .{ .code = src }, .{});
    const json = try of_tool(arena, &highlighter, "codemode", args);
    try testing.expect(json.len > 0);
    const wire = try std.json.parseFromSliceLeaky(Wire, arena, json, .{});
    try testing.expectEqual(VERSION, wire.version);
    try testing.expectEqualStrings(src, wire.source);
    try testing.expect(std.mem.find(u8, wire.text, "\n  local t = {\n    a = 1,") != null);
    // The runs expand to one source boundary per display boundary, up to the source's end.
    var total: u32 = 0;
    var last: u32 = 0;
    for (wire.map) |run| {
        total += run[0];
        last = run[1] + (run[0] - 1) * run[2];
    }
    try testing.expectEqual(wire.text.len + 1, total);
    try testing.expectEqual(src.len, last);
    // Each byte of the regex literals is a String byte.
    const string_role = @backingInt(protocol.HighlightRole.string);
    const escape_role = @backingInt(protocol.HighlightRole.string_escape);
    var from: usize = 0;
    var found: u32 = 0;
    while (std.mem.findPos(u8, wire.text, from, regex)) |at| {
        for (at..at + regex.len) |byte| {
            var role: ?u32 = null;
            for (wire.colors) |color| {
                if (color[0] <= byte and byte < color[1]) role = color[2];
            }
            try testing.expect(role == string_role or role == escape_role);
        }
        found += 1;
        from = at + regex.len;
    }
    try testing.expectEqual(2, found);
    // Inserted indent shifts the start of the literal; colors are in display coordinates.
    const nested = "if x then text('a;b') end";
    const encoded = (try encode(arena, &highlighter, nested)) orelse return error.NoDisplay;
    const shown = try std.json.parseFromSliceLeaky(Wire, arena, encoded, .{});
    try testing.expectEqualStrings("if x then\n  text('a;b')\nend", shown.text);
    const literal = "'a;b'";
    const at = std.mem.find(u8, shown.text, literal) orelse return error.NoLiteral;
    for (shown.colors) |color| {
        if (color[0] == at and color[1] == at + literal.len and color[2] == string_role) break;
    } else return error.NoStringColor;
    // Another tool, a script with no display, and an oversize script send none.
    try testing.expectEqualStrings("", try of_tool(arena, &highlighter, "bash", args));
    const unfinished = "{\"code\":\"if x then\"}";
    try testing.expectEqualStrings("", try of_tool(arena, &highlighter, "codemode", unfinished));
    const oversize = try arena.alloc(u8, lua_display.BYTES_MAX + 1);
    @memset(oversize, ' ');
    try testing.expect(try encode(arena, &highlighter, oversize) == null);
}
test "lua display: tagged long brackets format cleanly and color as strings" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var highlighter: highlight.Highlighter = .init(testing.allocator, testing.io, null);
    defer highlighter.deinit();

    const edit_lit = "[=edit[const x = true and local in y]=edit]";
    const msg_lit = "[=msg[Decode and surface error in CleanScanner]=msg]";
    const conflict_lit = "[=a[body ]==] end ]==]=a]";
    const src = "edit{replace=" ++ edit_lit ++ "};local msg=" ++ msg_lit ++
        ";local c=" ++ conflict_lit ++ ";git{\"commit\",\"-m\",msg}";
    const encoded = (try encode(arena, &highlighter, src)) orelse return error.NoDisplay;
    const wire = try std.json.parseFromSliceLeaky(Wire, arena, encoded, .{});
    try testing.expectEqualStrings(src, wire.source);
    try testing.expect(std.mem.find(u8, wire.text, edit_lit) != null);
    try testing.expect(std.mem.find(u8, wire.text, msg_lit) != null);
    try testing.expect(std.mem.find(u8, wire.text, conflict_lit) != null);
    // Boundary map covers every byte of display text up to source end.
    var total: u32 = 0;
    var last: u32 = 0;
    for (wire.map) |run| {
        total += run[0];
        last = run[1] + (run[0] - 1) * run[2];
    }
    try testing.expectEqual(wire.text.len + 1, total);
    try testing.expectEqual(src.len, last);
    // Every byte of every tagged long literal carries the String role.
    const string_role = @backingInt(protocol.HighlightRole.string);
    for ([_][]const u8{ edit_lit, msg_lit, conflict_lit }) |lit| {
        const at = std.mem.find(u8, wire.text, lit) orelse return error.NoLiteral;
        for (at..at + lit.len) |byte| {
            var role: ?u32 = null;
            for (wire.colors) |color| {
                if (color[0] <= byte and byte < color[1]) role = color[2];
            }
            try testing.expectEqual(@as(?u32, string_role), role);
        }
    }
}
