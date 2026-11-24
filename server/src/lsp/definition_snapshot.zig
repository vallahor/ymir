//! Match server coordinates to a declaration across a change. Never infer a move from a name alone.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const DEPTH_MAX: u32 = 32;
const SYMBOLS_MAX: u32 = 8192;

pub const Position = struct { line: u32, character: u32 };

pub const Document = struct { symbols: Value, source: []const u8 };

pub fn repair(arena: Allocator, name: []const u8, reported: Position, before: Document, after: Document) Allocator.Error!?Position {
    const at_reported = try find(arena, before.symbols, name, reported);
    const fresh = at_reported.count == 0;
    const old = if (fresh) try find(arena, before.symbols, name, null) else at_reported;
    const new = try find(arena, after.symbols, name, null);
    if (old.count != 1 or new.count != 1) return null;
    if (old.kind != new.kind or !std.mem.eql(u8, old.scope, new.scope)) return null;
    const declaration = source_line(before.source, old.start.line);
    if (declaration.len == 0 or !std.mem.eql(u8, declaration, source_line(after.source, new.start.line)))
        return null;
    if (fresh and !new.contains(reported)) return null;
    return new.start;
}

const Match = struct {
    count: u32 = 0,
    start: Position = .{ .line = 0, .character = 0 },
    end_column: u32 = 0,
    range_start: u32 = 0,
    range_end: u32 = 0,
    kind: u32 = 0,
    scope: []const u8 = "",

    fn contains(match: Match, position: Position) bool {
        return position.line >= match.range_start and position.line <= match.range_end and
            match.start.line == position.line and match.start.character <= position.character and
            position.character <= match.end_column;
    }
};

fn find(arena: Allocator, symbols: Value, name: []const u8, reported: ?Position) Allocator.Error!Match {
    var match: Match = .{};
    if (symbols != .array) return match;
    const Frame = struct { items: []const Value, next: usize = 0, scope: []const u8 = "" };
    var frames: [DEPTH_MAX]Frame = undefined;
    frames[0] = .{ .items = symbols.array.items };
    var depth: u32 = 1;
    var seen: u32 = 0;
    while (depth > 0) {
        const frame = &frames[depth - 1];
        if (frame.next == frame.items.len) {
            depth -= 1;
            continue;
        }
        if (seen == SYMBOLS_MAX) return .{ .count = 2 };
        seen += 1;
        const symbol = frame.items[frame.next];
        frame.next += 1;
        const label = field(symbol, "name");
        if (label != .string) continue;
        const kind = number(field(symbol, "kind")) orelse 0;
        if (std.mem.eql(u8, label.string, name)) {
            if (selection(symbol, frame.scope, kind)) |candidate| {
                if (reported == null or candidate.contains(reported.?)) {
                    if (match.count != 0) {
                        match.count = 2;
                        return match;
                    }
                    match = candidate;
                }
            }
        }
        const children = field(symbol, "children");
        if (children != .array or children.array.items.len == 0) continue;
        // A skipped subtree could hide a second declaration.
        if (depth == frames.len) return .{ .count = 2 };
        frames[depth] = .{
            .items = children.array.items,
            .scope = try arena.print("{s}/{f}#{d}", .{ frame.scope, std.json.fmt(label.string, .{}), kind }),
        };
        depth += 1;
    }
    return match;
}

fn selection(symbol: Value, scope: []const u8, kind: u32) ?Match {
    const range = field(symbol, "selectionRange");
    const start = field(range, "start");
    const end = field(range, "end");
    const line = number(field(start, "line")) orelse return null;
    const character = number(field(start, "character")) orelse return null;
    if (line == std.math.maxInt(u32) or character == std.math.maxInt(u32)) return null;
    const full = field(symbol, "range");
    return .{
        .count = 1,
        .range_start = number(field(field(full, "start"), "line")) orelse 0,
        .range_end = number(field(field(full, "end"), "line")) orelse line,
        .scope = scope,
        .kind = kind,
        .start = .{
            .line = line,
            .character = character,
        },
        .end_column = number(field(end, "character")) orelse return null,
    };
}

fn source_line(source: []const u8, line: u32) []const u8 {
    var lines = std.mem.splitScalar(u8, source, '\n');
    for (0..line) |_| _ = lines.next() orelse return "";
    return std.mem.trim(u8, lines.next() orelse "", &std.ascii.whitespace);
}

fn field(value: Value, name: []const u8) Value {
    return if (value == .object) value.object.get(name) orelse .null else .null;
}

fn number(value: Value) ?u32 {
    if (value != .integer) return null;
    return std.math.cast(u32, value.integer);
}
