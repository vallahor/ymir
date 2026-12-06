//! The readable scout text: one line per query (`id (op): status`), then its rows. A group of
//! one-line hits is a table under its quoted path (`"path"[n]{line,text:raw}:`), a group of
//! definitions without bodies is a table of identities (`{lines,kind,name}`), and a body is
//! fenced source with each line numbered (`12: text`), so a row can be cited without a read.
//! Metadata stays on one line: a label with a control byte, a quote or a backslash is quoted.
//! Rendering reads no file.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const JsonValue = std.json.Value;
const packet_module = @import("packet.zig");
const query_module = @import("query.zig");
const tree_module = @import("tree.zig");

const Packet = packet_module.Packet;
const QueryResult = packet_module.QueryResult;
const Group = packet_module.Group;
const Symbol = packet_module.Symbol;
const Range = packet_module.Range;
const Op = packet_module.Op;

/// A label for one line: quoted when it has a control byte, a quote, a backslash or U+2028/9.
pub fn label(w: *Writer, text: []const u8) Writer.Error!void {
    var plain = std.mem.find(u8, text, "\u{2028}") == null and std.mem.find(
        u8,
        text,
        "\u{2029}",
    ) == null;
    for (text) |c| {
        if (c < ' ' or c == 0x7f or c == '"' or c == '\\') plain = false;
    }
    if (plain) return w.writeAll(text);
    try key(w, text);
}

/// A primitive cell with the comma delimiter: quoted when it is empty, has outer blanks, holds
/// a delimiter, a quote, a bracket or a control byte, starts with `-`, or reads as a number, a
/// boolean or null.
pub fn cell(w: *Writer, text: []const u8) Writer.Error!void {
    if (!needs_quotes(text)) return w.writeAll(text);
    try key(w, text);
}

fn needs_quotes(text: []const u8) bool {
    if (text.len == 0) return true;
    if (text[0] == ' ' or text[text.len - 1] == ' ' or text[0] == '-') return true;
    for (text) |c| {
        if (c < 0x20 or c == 0x7f) return true;
        switch (c) {
            ',', ':', '"', '\\', '[', ']', '{', '}' => return true,
            else => {},
        }
    }
    for ([_][]const u8{ "true", "false", "null" }) |word| {
        if (std.mem.eql(u8, text, word)) return true;
    }
    _ = std.fmt.parseFloat(f64, text) catch return false;
    return true;
}

/// A quoted key: "..." with \\ \" \n \r \t escaped, other control bytes as \u00XX.
pub fn key(w: *Writer, text: []const u8) Writer.Error!void {
    try w.writeByte('"');
    var index: usize = 0;
    while (index < text.len) : (index += 1) {
        const suffix = text[index..];
        if (std.mem.startsWith(u8, suffix, "\u{2028}")) {
            try w.writeAll("\\u2028");
            index += "\u{2028}".len - 1;
            continue;
        }
        if (std.mem.startsWith(u8, suffix, "\u{2029}")) {
            try w.writeAll("\\u2029");
            index += "\u{2029}".len - 1;
            continue;
        }
        const c = text[index];
        switch (c) {
            '\\' => try w.writeAll("\\\\"),
            '"' => try w.writeAll("\\\""),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => if (c < 0x20 or c == 0x7f) try w.print("\\u{x:0>4}", .{c}) else try w.writeByte(
                c,
            ),
        }
    }
    try w.writeByte('"');
}

/// A rawtail value: one line, the outer blanks trimmed, line breaks as " / ".
pub fn raw(w: *Writer, text: []const u8) Writer.Error!void {
    var rest = std.mem.trim(u8, text, " \t\r\n");
    while (rest.len > 0) {
        const at = std.mem.findAny(u8, rest, "\r\n") orelse return w.writeAll(rest);
        try w.writeAll(rest[0..at]);
        var next = at + 1;
        if (rest[at] == '\r' and next < rest.len and rest[next] == '\n') next += 1;
        rest = rest[next..];
        if (rest.len > 0) try w.writeAll(" / ");
    }
}

/// A Lua string literal: Lua escapes only, control bytes and U+2028/9 as decimal escapes, so a
/// call stays on one line and runs as printed.
pub fn lua_string(w: *Writer, text: []const u8) Writer.Error!void {
    try w.writeByte('"');
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == '"' or c == '\\') {
            try w.writeByte('\\');
            try w.writeByte(c);
        } else if (c == '\n') {
            try w.writeAll("\\n");
        } else if (c == '\r') {
            try w.writeAll("\\r");
        } else if (c == '\t') {
            try w.writeAll("\\t");
        } else if (c < ' ' or c == 127) {
            try w.print("\\{d:0>3}", .{c});
        } else if (std.mem.startsWith(u8, text[i..], "\u{2028}") or std.mem.startsWith(
            u8,
            text[i..],
            "\u{2029}",
        )) {
            assert(i + 2 < text.len);
            try w.print("\\{d:0>3}\\{d:0>3}\\{d:0>3}", .{ text[i], text[i + 1], text[i + 2] });
            i += 2;
        } else {
            try w.writeByte(c);
        }
    }
    try w.writeByte('"');
}

/// The depth a Lua table constructor of a request goes to at most.
const LUA_DEPTH_MAX: u32 = 16;

fn less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// A JSON value as a Lua table constructor, object keys sorted.
pub fn lua_value(
    w: *Writer,
    arena: Allocator,
    v: JsonValue,
    depth: u32,
) (Writer.Error || Allocator.Error)!void {
    if (depth >= LUA_DEPTH_MAX) return w.writeAll("nil");
    switch (v) {
        .object => |o| {
            const keys = try arena.dupe([]const u8, o.keys());
            std.mem.sort([]const u8, keys, {}, less);
            try w.writeByte('{');
            for (keys, 0..) |k, i| {
                if (i > 0) try w.writeByte(',');
                var identifier = k.len > 0 and !std.ascii.isDigit(k[0]);
                for (k) |c| identifier = identifier and (c == '_' or std.ascii.isAlphanumeric(c));
                if (identifier) {
                    try w.print("{s}=", .{k});
                } else {
                    try w.writeByte('[');
                    try lua_string(w, k);
                    try w.writeAll("]=");
                }
                try lua_value(w, arena, o.get(k).?, depth + 1);
            }
            try w.writeByte('}');
        },
        .array => |a| {
            try w.writeByte('{');
            for (a.items, 0..) |item, i| {
                if (i > 0) try w.writeByte(',');
                try lua_value(w, arena, item, depth + 1);
            }
            try w.writeByte('}');
        },
        .string => |s| try lua_string(w, s),
        .integer => |n| try w.print("{d}", .{n}),
        .float => |f| try w.print("{d}", .{f}),
        .number_string => |s| try w.writeAll(s),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .null => try w.writeAll("nil"),
    }
}

fn get(v: JsonValue, name: []const u8) ?JsonValue {
    return switch (v) {
        .object => |o| o.get(name),
        else => null,
    };
}

fn string_of(v: ?JsonValue) []const u8 {
    const x = v orelse return "";
    return switch (x) {
        .string => |s| s,
        else => "",
    };
}

/// The query with `id` and the queries it depends on through `from`, in request order. `paged`
/// gets `offset`; `drop_scope` drops each query's path and offset.
fn chain(
    arena: Allocator,
    request: JsonValue,
    id: []const u8,
    paged: []const u8,
    offset: u32,
    drop_scope: bool,
) Allocator.Error!JsonValue {
    var out = std.json.Array.init(arena);
    const all = get(request, "queries") orelse return .{ .array = out };
    if (all != .array) return .{ .array = out };
    const items = all.array.items;
    const needed = try arena.alloc(bool, items.len);
    @memset(needed, false);
    var index = items.len;
    var wanted = id;
    // From names an earlier query: one pass from the end finds every dependency.
    while (index > 0) {
        index -= 1;
        if (!std.mem.eql(u8, string_of(get(items[index], "id")), wanted)) continue;
        needed[index] = true;
        wanted = string_of(get(items[index], "from"));
        if (wanted.len == 0) break;
    }
    for (items, needed) |item, need| {
        if (!need or item != .object) continue;
        var own: std.json.ObjectMap = .empty;
        var it = item.object.iterator();
        while (it.next()) |entry| {
            if (drop_scope and std.meta.stringToEnum(
                enum { path, offset },
                entry.key_ptr.*,
            ) != null) continue;
            try own.put(arena, entry.key_ptr.*, entry.value_ptr.*);
        }
        if (paged.len > 0 and std.mem.eql(u8, string_of(get(item, "id")), paged)) {
            try own.put(arena, "offset", .{ .integer = offset });
        }
        try out.append(.{ .object = own });
    }
    return .{ .array = out };
}

/// The request as a runnable call with query `id` at `offset`; json and watch dropped, view only
/// when full.
fn continuation(
    w: *Writer,
    arena: Allocator,
    request: JsonValue,
    id: []const u8,
    offset: u32,
    investigation: ?packet_module.Investigation,
) (Writer.Error || Allocator.Error)!void {
    var call: std.json.ObjectMap = .empty;
    if (request == .object) {
        var it = request.object.iterator();
        while (it.next()) |entry| {
            const k = entry.key_ptr.*;
            if (std.meta.stringToEnum(query_module.Control, k)) |control| switch (control) {
                .json, .watch => continue,
                .view => if (query_module.VIEWS.get(
                    string_of(entry.value_ptr.*),
                ) != .full) continue,
                .path, .paths, .queries => {},
            };
            try call.put(arena, k, entry.value_ptr.*);
        }
    }
    if (get(request, "expand")) |expansion| {
        try call.put(arena, "expand", try with_offset(arena, expansion, offset));
    } else if (investigation) |meta| {
        if (meta.mode == .run and !has_spec(request, id)) {
            for (meta.mode.run.next_specs) |spec| {
                if (!std.mem.eql(u8, string_of(get(spec, "id")), id)) continue;
                var queries = std.json.Array.init(arena);
                try queries.append(try with_offset(arena, spec, offset));
                var run = std.json.Array.init(arena);
                try run.append(.{ .string = id });
                try call.put(arena, "run", .{ .array = run });
                try call.put(arena, "queries", .{ .array = queries });
                if (meta.id.len > 0) try call.put(arena, "investigation_id", .{ .string = meta.id });
                break;
            }
        } else try call.put(arena, "queries", try chain(arena, request, id, id, offset, false));
    } else try call.put(arena, "queries", try chain(arena, request, id, id, offset, false));
    try w.writeAll("tools.scout");
    try lua_value(w, arena, .{ .object = call }, 0);
}

fn has_spec(request: JsonValue, id: []const u8) bool {
    const queries = get(request, "queries") orelse return false;
    if (queries != .array) return false;
    for (queries.array.items) |spec| {
        if (std.mem.eql(u8, string_of(get(spec, "id")), id)) return true;
    }
    return false;
}

fn with_offset(arena: Allocator, value: JsonValue, offset: u32) Allocator.Error!JsonValue {
    std.debug.assert(value == .object);
    var copy: std.json.ObjectMap = .empty;
    try copy.ensureTotalCapacity(arena, value.object.count() + 1);
    for (value.object.keys(), value.object.values()) |field_name, field| copy.putAssumeCapacity(field_name, field);
    copy.putAssumeCapacity("offset", .{ .integer = offset });
    return .{ .object = copy };
}

/// The narrower call a stop line prints: the query and its dependencies under the part of its
/// scope with the most hits, else the largest unread part.
fn narrow(
    w: *Writer,
    arena: Allocator,
    request: JsonValue,
    q: *const QueryResult,
    checkout: []const u8,
) (Writer.Error || Allocator.Error)!void {
    var part = q.focus;
    if (q.unsearched.items.len > 0 and !std.mem.eql(u8, q.unsearched.items[0].path, "…")) {
        var unread = false;
        for (q.unsearched.items) |u| unread = unread or std.mem.eql(u8, u.path, part);
        if (!unread) part = q.unsearched.items[0].path;
    }
    if (checkout.len > 0 and std.fs.path.isAbsolute(part)) {
        const root = try tree_module.slash_path(arena, checkout);
        if (tree_module.relative(root, part)) |tail| part = if (tail.len > 0) tail else ".";
    }
    var spec: ?JsonValue = null;
    if (get(request, "queries")) |all| {
        if (all == .array) for (all.array.items) |item| {
            if (std.mem.eql(u8, string_of(get(item, "id")), q.id)) spec = item;
        };
    }
    if (part.len == 0 or spec == null) {
        try w.writeAll("rerun query ");
        try label(w, q.id);
        return w.writeAll(" with a narrower path");
    }
    var scope = string_of(get(spec.?, "path"));
    if (scope.len == 0) scope = string_of(get(request, "path"));
    if (scope.len > 0 and try same_scope(arena, checkout, scope, part)) {
        try w.writeAll("no narrower scope than ");
        try label(w, part);
        try w.writeAll("; read known line ranges with tools.read{path=");
        try lua_string(w, part);
        return w.writeAll(",offset=N,limit=M}");
    }
    var call: std.json.ObjectMap = .empty;
    try call.put(arena, "path", .{ .string = part });
    if (query_module.VIEWS.get(string_of(get(request, "view"))) == .full) try call.put(
        arena,
        "view",
        .{ .string = "full" },
    );
    try call.put(arena, "queries", try chain(arena, request, q.id, "", 0, true));
    try w.writeAll("tools.scout");
    try lua_value(w, arena, .{ .object = call }, 0);
}

// The displayed focus can be relative even when the caller gave an absolute path.
fn same_scope(
    arena: Allocator,
    checkout: []const u8,
    scope: []const u8,
    focus: []const u8,
) Allocator.Error!bool {
    if (std.mem.eql(u8, std.mem.trimEnd(u8, scope, "/"), focus)) return true;
    if (checkout.len == 0) return false;
    const original = try tree_module.canonical(arena, checkout, scope);
    const next = try tree_module.canonical(arena, checkout, focus);
    return std.mem.eql(u8, original, next);
}

fn symbol_key(arena: Allocator, s: Symbol) Allocator.Error![]const u8 {
    return arena.print("{s}:{s}:{d}:{d}", .{ s.path, s.name, s.first, s.last });
}

/// A range is a symbol's body when it starts at the symbol and ends with it (or carries its
/// name: cut).
fn body_of(s: Symbol, r: Range) bool {
    return std.mem.eql(
        u8,
        r.path,
        s.path,
    ) and r.first == s.first and (r.last == s.last or std.mem.eql(u8, r.name, s.name));
}

const Rows = enum { none, identities, hits };

fn rows_of(
    g: *const Group,
    bodies: *const std.StringHashMapUnmanaged(Range),
    arena: Allocator,
) Allocator.Error!Rows {
    if (g.symbols.items.len > 0) {
        if (g.ranges.items.len > 0) return .none;
        for (g.symbols.items) |s| {
            if (!std.mem.eql(u8, s.path, g.path)) return .none;
            if (bodies.contains(try symbol_key(arena, s))) return .none;
        }
        return .identities;
    }
    if (g.ranges.items.len == 0) return .none;
    for (g.ranges.items) |r| {
        const line = std.mem.trimEnd(u8, r.text, "\n");
        if (r.name.len > 0 or r.first != r.last or line.len == 0 or std.mem.findScalar(
            u8,
            line,
            '\n',
        ) != null) return .none;
        if (!std.mem.eql(u8, r.path, g.path)) return .none;
    }
    return .hits;
}

fn write_range_path(w: *Writer, path: []const u8) Writer.Error!void {
    try w.writeAll(" [");
    try label(w, path);
    try w.writeByte(']');
}

fn lines_label(w: *Writer, first: u32, last: u32) Writer.Error!void {
    if (first == last) return w.print(":{d}", .{first});
    try w.print(":{d}-{d}", .{ first, last });
}

/// The folder, ending in "/", that holds every group of a query; "" for one group or none.
fn common_dir(arena: Allocator, groups: []const Group) Allocator.Error![]const u8 {
    if (groups.len < 2) return "";
    var common: []const u8 = "";
    for (groups, 0..) |g, i| {
        const p = if (g.kind == .directory) try arena.print("{s}/", .{g.path}) else g.path;
        if (i == 0) {
            common = p;
            continue;
        }
        var n: usize = 0;
        while (n < common.len and n < p.len and common[n] == p[n]) n += 1;
        common = common[0..n];
    }
    const cut = std.mem.findScalarLast(u8, common, '/') orelse return "";
    assert(cut < common.len);
    return common[0 .. cut + 1];
}

/// Source text as it is, fenced (a longer fence when the text holds one), each line numbered.
fn source_text(
    w: *Writer,
    arena: Allocator,
    text: []const u8,
    pad: []const u8,
    first: u32,
) (Writer.Error || Allocator.Error)!void {
    if (text.len == 0) return w.print("{s}  Text omitted.\n", .{pad});
    var fence: []const u8 = "```";
    var round: u32 = 0;
    while (std.mem.find(u8, text, fence) != null and round < 64) : (round += 1) {
        fence = try arena.print("{s}`", .{fence});
    }
    try w.print("{s}\n", .{fence});
    var number = first;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    while (it.next()) |line| : (number += 1) {
        try w.print("{d}: {s}\n", .{ number, line });
    }
    try w.print("{s}\n", .{fence});
}

fn incomplete(q: *const QueryResult) bool {
    return q.partial and q.incomplete;
}

/// The packet as the text a model reads.
const Targets = struct {
    available: packet_module.Retention.Available,
    shown: std.bit_set.Static(@import("store.zig").TARGETS_MAX) = .empty,
    need_id: bool = false,

    fn take(targets: *Targets, symbol: Symbol) []const u8 {
        for (targets.available.targets, 0..) |target, index| {
            if (targets.shown.isSet(index)) continue;
            if (target.first != symbol.first or target.last != symbol.last) continue;
            if (!std.mem.eql(u8, target.path, symbol.path)) continue;
            if (!std.mem.eql(u8, target.name, symbol.name)) continue;
            targets.shown.set(index);
            return target.id;
        }
        return "";
    }

    fn suffix(targets: *const Targets, id: []const u8) ?[]const u8 {
        const result = targets.available.result_id;
        if (result.len == 0 or id.len <= result.len or id[result.len] != ':') return null;
        if (!std.mem.startsWith(u8, id, result)) return null;
        return id[result.len..];
    }
};

fn write_investigation(w: *Writer, packet: *const Packet) Writer.Error!void {
    const meta = packet.investigation orelse return;
    if (meta.id.len > 0) {
        try w.writeAll("investigation_id: ");
        try label(w, meta.id);
        try w.writeByte('\n');
    }
    if (meta.refusal.len > 0) {
        try w.writeAll("Investigation: ");
        try label(w, meta.refusal);
        try w.writeAll("; ");
        try label(w, meta.freshness());
        try w.writeByte('\n');
    }
    switch (meta.mode) {
        .listing => |specs| for (specs) |spec| {
            try label(w, string_of(get(spec, "id")));
            try w.writeAll(" (");
            try label(w, string_of(get(spec, "op")));
            try w.writeAll(") [stored; not executed]\n");
        },
        .run => |run| for (run.names) |name| {
            for (packet.queries.items) |item| {
                if (std.mem.eql(u8, item.id, name)) break;
            } else {
                try label(w, name);
                try w.writeAll(" [stored; not executed]\n");
            }
        },
    }
}

/// Project the root arguments used by Scout call examples and saved rerun recipes. Scout
/// dispatch resolves aliases only in these two fields; query selectors must stay native.
pub fn display_request(
    arena: Allocator,
    request: JsonValue,
    aliases: packet_module.PathAliases,
) Allocator.Error!JsonValue {
    if (aliases.roots.len == 0 or request != .object) return request;
    var copy: std.json.ObjectMap = .empty;
    try copy.ensureTotalCapacity(arena, request.object.count());
    for (request.object.keys(), request.object.values()) |field, value| {
        const control = std.meta.stringToEnum(query_module.Control, field);
        const shown: JsonValue = if (control) |kind| switch (kind) {
            .path => try display_path_value(arena, value, aliases),
            .paths => if (value == .array) items: {
                var paths = try std.json.Array.initCapacity(arena, value.array.items.len);
                for (value.array.items) |item| {
                    paths.appendAssumeCapacity(try display_path_value(arena, item, aliases));
                }
                break :items .{ .array = paths };
            } else value,
            .queries, .view, .watch, .json => value,
        } else value;
        copy.putAssumeCapacity(field, shown);
    }
    return .{ .object = copy };
}

fn display_path_value(
    arena: Allocator,
    value: JsonValue,
    aliases: packet_module.PathAliases,
) Allocator.Error!JsonValue {
    if (value != .string) return value;
    return .{ .string = try aliases.path(arena, value.string) };
}

fn write_roots(w: *Writer, request: JsonValue) Writer.Error!void {
    const path = string_of(get(request, "path"));
    if (path.len > 0) {
        try w.writeAll("path=");
        return lua_string(w, path);
    }
    if (get(request, "paths")) |paths| {
        if (paths == .array and paths.array.items.len > 0) {
            try w.writeAll("paths={");
            for (paths.array.items, 0..) |item, index| {
                if (index > 0) try w.writeByte(',');
                try lua_string(w, string_of(item));
            }
            return w.writeByte('}');
        }
    }
    try w.writeAll("path=\".\"");
}

pub fn render(
    arena: Allocator,
    packet: *const Packet,
    request: JsonValue,
    checkout: []const u8,
) (Writer.Error || Allocator.Error)![]const u8 {
    var out: Writer.Allocating = .init(arena);
    try write_investigation(&out.writer, packet);
    var rows: Writer.Allocating = .init(arena);
    const w = &rows.writer;
    var targets: Targets = .{ .available = switch (packet.retention) {
        .available => |available| available,
        else => .{ .result_id = "" },
    } };
    if (packet.retention == .unavailable) {
        try w.writeAll("Retention: ");
        try label(w, packet.retention.unavailable);
        try w.writeByte('\n');
    }
    var bodies: std.StringHashMapUnmanaged(Range) = .empty;
    for (packet.queries.items) |q| for (q.groups.items) |g| for (g.symbols.items) |s| for (
        g.ranges.items,
    ) |r| {
        if (r.text.len > 0 and body_of(s, r)) try bodies.put(arena, try symbol_key(arena, s), r);
    };
    var shown_bodies: std.StringHashMapUnmanaged(void) = .empty;
    var any_partial_query = false;
    for (packet.queries.items) |q| any_partial_query = any_partial_query or q.partial;
    if (packet.partial and !any_partial_query) try w.writeAll(
        "Partial coverage; evidence may be omitted.\n",
    );
    var ops: std.EnumSet(Op) = .empty;
    for (packet.queries.items) |*q| {
        if (incomplete(q) and !q.stop.any()) ops.insert(q.op);
    }
    if (ops.count() > 0) {
        try w.writeAll("Partial: incomplete ");
        var it = ops.iterator();
        var first = true;
        while (it.next()) |op| {
            if (!first) try w.writeByte('/');
            first = false;
            try w.writeAll(@tagName(op));
        }
        try w.writeAll(" scan; narrow path and rerun. Missing results do not prove absence.\n");
    }
    for (packet.queries.items) |*q| try render_query(
        w,
        arena,
        q,
        request,
        checkout,
        packet,
        &bodies,
        &shown_bodies,
        &targets,
    );
    if (packet.partial and packet.queries.items.len == 0) try w.writeAll(
        "Inconclusive: partial coverage; no returned evidence does not prove absence.\n",
    );
    if (targets.need_id and targets.available.result_id.len > 0) {
        try out.writer.writeAll("result_id: ");
        try label(&out.writer, targets.available.result_id);
        try out.writer.writeByte('\n');
    }
    try out.writer.writeAll(rows.written());
    return out.written();
}

fn render_query(
    w: *Writer,
    arena: Allocator,
    q: *const QueryResult,
    request: JsonValue,
    checkout: []const u8,
    packet: *const Packet,
    bodies: *const std.StringHashMapUnmanaged(Range),
    shown_bodies: *std.StringHashMapUnmanaged(void),
    targets: *Targets,
) (Writer.Error || Allocator.Error)!void {
    // Groups whose every symbol body was shown above are skipped.
    var groups: std.ArrayList(Group) = .empty;
    for (q.groups.items) |g| {
        if (g.symbols.items.len == 0) {
            try groups.append(arena, g);
            continue;
        }
        var visible = false;
        for (g.symbols.items) |s| visible = visible or !shown_bodies.contains(
            try symbol_key(arena, s),
        );
        for (g.ranges.items) |r| {
            var matched = false;
            for (g.symbols.items) |s| matched = matched or body_of(s, r);
            visible = visible or !matched;
        }
        if (visible) try groups.append(arena, g);
    }
    const op = @tagName(q.op);
    try label(w, q.id);
    try w.print(" ({s}): ", .{op});
    try w.writeAll(@tagName(q.status));
    const noted = incomplete(q);
    if (q.partial) try w.writeAll("; partial");
    if (noted and q.status == .no_match and !q.stop.any()) try w.writeAll("; inconclusive");
    if (q.op == .occurrences and q.hits > 0) {
        var shown: u32 = 0;
        for (q.groups.items) |g| shown += @intCast(g.ranges.items.len);
        try w.print(
            "; {d} {s}{s} in {d} {s}",
            .{
                q.hits,
                if (q.hits == 1) "hit" else "hits",
                if (q.partial) " so far" else "",
                q.hit_files,
                if (q.hit_files == 1) "file" else "files",
            },
        );
        if (shown > 0 and shown < q.hits) {
            const last = if (q.more) q.next else q.hits;
            try w.print(", shown {d}-{d}", .{ last - shown + 1, last });
        }
        if (q.tests.items.len > 0) {
            var n: u32 = 0;
            for (q.tests.items) |f| n += f.hits;
            try w.print("; +{d} in test files", .{n});
        }
    }
    if (q.groups.items.len > 0 and groups.items.len == 0) try w.writeAll("; shown above");
    try w.writeByte('\n');
    if (q.stop.any()) {
        try w.writeAll("  Stopped: ");
        try w.writeAll(try q.stop.text(arena));
        try w.print(
            "; {d} files searched{s}.",
            .{
                q.searched,
                if (q.status == .no_match) "; no match here does not establish absence" else "; " ++
                    "unlisted matches may exist",
            },
        );
        for (q.unsearched.items, 0..) |u, i| {
            var shown = std.mem.trimEnd(u8, u.path, "/");
            const base = shown[(std.mem.findScalarLast(u8, shown, '/') orelse 0)..];
            if (!std.mem.eql(u8, shown, "…") and std.mem.findScalar(
                u8,
                base,
                '.',
            ) == null) shown = try arena.print("{s}/", .{shown});
            try w.writeAll(if (i == 0) " Not searched: " else ", ");
            try label(w, shown);
            try w.print(
                " ({d}{s})",
                .{ u.files, if (i > 0) "" else if (u.files == 1) " file" else " files" },
            );
        }
        if (q.unsearched.items.len > 0) try w.writeByte('.');
        try w.writeAll(" Next: ");
        if (q.stop.read_scope and !q.stop.deadline and !q.stop.entries and !q.stop.source_size and
            !q.stop.scan_bytes and !q.stop.parses and !q.stop.output)
        {
            try w.writeAll("denied paths stay unread; no rerun reaches them");
        } else {
            try narrow(w, arena, request, q, checkout);
        }
        try w.writeByte('\n');
    } else if (q.status == .no_match and q.searched > 0) {
        try w.print("  Complete: {d} files searched.\n", .{q.searched});
    }
    if (q.note != .none) {
        try w.writeAll("  Note: ");
        try w.writeAll(q.note.message());
        try w.writeAll(".\n");
    }
    // A semantic query with rows shown needs no account of the bounded language server lookup.
    const semantic_rows = (q.op == .definition or q.op == .references) and groups.items.len > 0;
    const ok = q.status == .ok or q.status == .no_match;
    if (!noted and !semantic_rows and (q.partial or !ok)) {
        const coverage = try q.coverage_text(arena);
        if (coverage.len > 0) {
            try w.writeAll("  ");
            try label(w, coverage);
            try w.writeByte('\n');
        }
    }
    if (!noted and !q.stop.any() and q.status == .no_match and (q.partial or packet.partial)) {
        try w.writeAll(
            "  Inconclusive: partial coverage; no returned matches does not prove absence.\n",
        );
    }
    if (q.status == .ambiguous) try w.writeAll(
        "  Ambiguous: select an exact path, name and first line; bodies omitted.\n",
    );
    if (q.more) {
        try w.writeAll("  Continuation: ");
        try continuation(w, arena, request, q.id, q.next, packet.investigation);
        try w.writeByte('\n');
    }
    const tabular = try arena.alloc(Rows, groups.items.len);
    var any_tab = false;
    for (groups.items, tabular) |*g, *t| {
        t.* = try rows_of(g, bodies, arena);
        any_tab = any_tab or t.* != .none;
    }
    const dir = if (any_tab) "" else try common_dir(arena, groups.items);
    var file_pad: []const u8 = "  ";
    if (dir.len > 0) {
        try w.writeAll("  ");
        try label(w, dir);
        try w.writeByte('\n');
        file_pad = "    ";
    }
    const pad = try arena.print("{s}  ", .{file_pad});
    var last_fields: []const u8 = "";
    var omitted: u32 = 0;
    var hint: ?Symbol = null;
    var hint_target: []const u8 = "";
    var query_target = false;
    for (groups.items, tabular) |g, rows| {
        switch (rows) {
            .hits => {
                var with_def = false;
                for (g.ranges.items) |r| with_def = with_def or r.def.len > 0;
                const fields: []const u8 =
                    if (with_def) "{line,enclosing,text:raw}" else "{line,text:raw}";
                try w.writeAll("  ");
                try key(w, g.path);
                try w.print(
                    "[{d}]{s}:\n",
                    .{
                        g.ranges.items.len,
                        if (std.mem.eql(u8, fields, last_fields)) "" else fields,
                    },
                );
                last_fields = fields;
                var above: []const u8 = "";
                for (g.ranges.items) |r| {
                    try w.print("    {d},", .{r.first});
                    if (with_def) {
                        // An enclosing name the row above has is left empty.
                        if (r.def.len == 0 or !std.mem.eql(u8, r.def, above)) try cell(w, r.def);
                        try w.writeByte(',');
                    }
                    above = r.def;
                    try raw(w, r.text);
                    try w.writeByte('\n');
                }
                continue;
            },
            .identities => {
                const group_targets = try arena.alloc([]const u8, g.symbols.items.len);
                var has_target = false;
                for (g.symbols.items, group_targets) |s, *target| {
                    const id = targets.take(s);
                    target.* = if (targets.suffix(id)) |suffix| suffix[1..] else id;
                    if (omitted == 0) hint = s;
                    omitted += 1;
                    if (id.len == 0) continue;
                    has_target = true;
                    query_target = true;
                    if (hint_target.len == 0) hint_target = id;
                }
                const fields = if (has_target) "{lines,kind,name,target}" else "{lines,kind,name}";
                try w.writeAll("  ");
                try key(w, g.path);
                try w.print(
                    "[{d}]{s}:\n",
                    .{
                        g.symbols.items.len,
                        if (std.mem.eql(u8, fields, last_fields)) "" else fields,
                    },
                );
                last_fields = fields;
                for (g.symbols.items, group_targets) |s, id| {
                    try w.print("    {d}-{d},", .{ s.first, s.last });
                    try cell(w, @tagName(s.kind));
                    try w.writeByte(',');
                    try cell(w, s.name);
                    if (has_target) {
                        try w.writeByte(',');
                        try cell(w, id);
                    }
                    try w.writeByte('\n');
                }
                continue;
            },
            .none => {},
        }
        last_fields = "";
        var rest: []const u8 = if (std.mem.startsWith(
            u8,
            g.path,
            dir,
        )) g.path[dir.len..] else g.path;
        if (dir.len > 0 and std.mem.eql(u8, g.path, std.mem.trimEnd(u8, dir, "/"))) {
            if (g.symbols.items.len + g.ranges.items.len == 0) continue;
            rest = ".";
        }
        try w.writeAll(file_pad);
        try label(w, rest);
        try w.writeByte('\n');
        for (g.symbols.items) |s| {
            const k = try symbol_key(arena, s);
            if (shown_bodies.contains(k)) continue;
            try w.writeAll(pad);
            try w.writeAll(@tagName(s.kind));
            try w.writeByte(' ');
            try label(w, s.name);
            try lines_label(w, s.first, s.last);
            if (!std.mem.eql(u8, s.path, g.path)) {
                try w.writeAll(" [");
                try label(w, s.path);
                try w.writeByte(']');
            }
            try w.writeByte('\n');
            if (bodies.get(k)) |r| {
                try shown_bodies.put(arena, k, {});
                if (r.last != s.last) try w.print(
                    "{s}  Body truncated at line {d}.\n",
                    .{ pad, r.last },
                );
                try source_text(w, arena, r.text, pad, r.first);
                continue;
            }
            const id = targets.take(s);
            if (id.len > 0) {
                query_target = true;
                try w.writeAll(pad);
                if (targets.suffix(id)) |suffix| {
                    try w.writeAll("  target_id = result_id .. ");
                    try lua_string(w, suffix);
                } else {
                    try w.writeAll("  target_id: ");
                    try label(w, id);
                }
                try w.writeByte('\n');
            }
            var found = false;
            for (g.ranges.items) |r| {
                if (!body_of(s, r)) continue;
                try source_text(w, arena, r.text, pad, r.first);
                found = true;
            }
            if (!found) {
                if (omitted == 0) hint = s;
                omitted += 1;
                if (hint_target.len == 0) hint_target = id;
            }
        }
        for (g.ranges.items) |r| {
            var matched = false;
            for (g.symbols.items) |s| matched = matched or body_of(s, r);
            if (matched) continue;
            const show_path = !std.mem.eql(u8, r.path, g.path);
            const line = std.mem.trimEnd(u8, r.text, "\n");
            if (r.name.len == 0 and r.first == r.last and line.len > 0 and std.mem.findScalar(
                u8,
                line,
                '\n',
            ) == null) {
                // One line: its number, then the line as it is.
                try w.print("{s}{d}", .{ pad, r.first });
                if (r.def.len > 0) {
                    try w.writeAll(" [in ");
                    try label(w, r.def);
                    try w.writeByte(']');
                }
                if (show_path) try write_range_path(w, r.path);
                try w.print(": {s}\n", .{line});
                continue;
            }
            try w.writeAll(pad);
            if (r.name.len > 0) {
                try label(w, r.name);
                try w.writeByte(' ');
            }
            try lines_label(w, r.first, r.last);
            if (show_path) try write_range_path(w, r.path);
            try w.writeByte('\n');
            try source_text(w, arena, r.text, pad, r.first);
        }
    }
    // One line says how to get a body the compact view left out.
    const names_body = q.op == .symbols or q.op == .body or q.op == .definition;
    var hinted = false;
    if (omitted > 0 and q.status != .ambiguous and names_body) {
        const s = hint.?;
        try w.writeAll("  body: tools.scout{");
        const id = targets.available.result_id;
        if (id.len > 0 and hint_target.len > 0) {
            try write_roots(w, request);
            try w.writeAll(",expand={result_id=");
            try lua_string(w, id);
            try w.writeAll(",targets={");
            try lua_string(w, hint_target);
            try w.writeAll("},op=\"body\"},view=\"full\"}\n");
            hinted = true;
        } else {
            try w.writeAll("path=");
            try lua_string(w, s.path);
            try w.writeAll(",queries={{id=\"b\",op=\"body\",symbol=");
            try lua_string(w, s.name);
            try w.writeAll("}},view=\"full\"}\n");
        }
    }
    targets.need_id = targets.need_id or (query_target and !hinted);
    if (q.rest.items.len > 0) {
        try w.writeAll("  rest by file:");
        var listed: u32 = 0;
        for (q.rest.items, 0..) |f, i| {
            try w.writeAll(if (i == 0) " " else ", ");
            try label(w, f.path);
            try w.print(" {d}", .{f.hits});
            listed += f.hits;
        }
        const last = if (q.more) q.next else q.hits;
        if (q.hits - last > listed or
            (q.groups.items.len == 0 and q.hit_files > q.rest.items.len)) try w.writeAll(", …");
        try w.writeByte('\n');
    }
    if (q.tests.items.len > 0) {
        try w.writeAll("  test files (rows hidden; path= one to see them):");
        for (q.tests.items, 0..) |f, i| {
            try w.writeAll(if (i == 0) " " else ", ");
            try label(w, f.path);
            try w.print(" {d}", .{f.hits});
        }
        try w.writeByte('\n');
    }
}
// reference: src/harness/scout_followup_test.odin:64
// reference: src/harness/scout_followup_test.odin:64-78
test "reference scout: quote narrow and continue follow-up calls" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var text: Writer.Allocating = .init(arena);
    try lua_string(&text.writer, "a\"b\\c\n\u{2028}\x1b");
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\n\\226\\128\\168\\027\"", text.written());
    text.clearRetainingCapacity();
    const request = try std.json.parseFromSliceLeaky(
        JsonValue,
        arena,
        "{\"path\":\".\",\"queries\":[{\"id\":\"h\",\"op\":\"occurrences\",\"pattern\":\"x\"}," ++
            "{\"id\":\"b\",\"op\":\"body\",\"from\":\"h\"}," ++
            "{\"id\":\"c\",\"op\":\"occurrences\",\"from\":\"b\"}," ++
            "{\"id\":\"o\",\"op\":\"occurrences\",\"pattern\":\"y\",\"path\":\"docs\"}]," ++
            "\"view\":\"full\"}",
        .{},
    );
    const checkout = "/w";
    const dependency: QueryResult = .{ .id = "b", .op = .body, .focus = "/w/src" };
    try narrow(&text.writer, arena, request, &dependency, checkout);
    try std.testing.expectEqualStrings(
        "tools.scout{path=\"src\",queries={{id=\"h\",op=\"occurrences\",pattern=\"x\"}," ++
            "{from=\"h\",id=\"b\",op=\"body\"}},view=\"full\"}",
        text.written(),
    );
    text.clearRetainingCapacity();
    const file_args = "{\"path\":\"big.odin\",\"queries\":[" ++
        "{\"id\":\"h\",\"op\":\"occurrences\",\"pattern\":\"x\"}]}";
    const file = try std.json.parseFromSliceLeaky(JsonValue, arena, file_args, .{});
    const file_result: QueryResult = .{ .id = "h", .op = .occurrences, .focus = "/w/big.odin" };
    try narrow(&text.writer, arena, file, &file_result, checkout);
    try std.testing.expectStringStartsWith(text.written(), "no narrower scope than big.odin");
    text.clearRetainingCapacity();
    const run_args = "{\"path\":\"src\",\"investigation_id\":\"scout:i\",\"run\":[\"h\"]}";
    const investigation = try std.json.parseFromSliceLeaky(JsonValue, arena, run_args, .{});
    const meta_args =
        \\{"id":"scout:i","continue":[{"id":"h","op":"occurrences","pattern":"x","offset":0}]}
    ;
    const Meta = struct { id: []const u8, @"continue": [1]JsonValue };
    const meta = try std.json.parseFromSliceLeaky(Meta, arena, meta_args, .{});
    try continuation(&text.writer, arena, investigation, "h", 9, .{
        .id = meta.id,
        .mode = .{ .run = .{
            .names = &.{"h"},
            .executed = &.{"h"},
            .next_specs = &meta.@"continue",
        } },
    });
    try std.testing.expectEqualStrings(
        "tools.scout{investigation_id=\"scout:i\",path=\"src\",queries=" ++
            "{{id=\"h\",offset=9,op=\"occurrences\",pattern=\"x\"}},run={\"h\"}}",
        text.written(),
    );
}

const ESCAPED_ROOT = "/outside/quo\"ted\\root";
const ESCAPED_FILE = "/file\"with\\tab\t.zig";
const ESCAPED_ALIASES: packet_module.PathAliases = .{
    .checkout = "/project",
    .roots = &.{.{ .name = "lib", .path = ESCAPED_ROOT, .source = .config }},
};

test "scout display: alias escaped paths without changing evidence payloads" {
    // no reference test: searched pinned Scout tests for alias/escape and payload/alias.
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const testing = std.testing;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const native = ESCAPED_ROOT ++ ESCAPED_FILE;
    const aliased = "lib:" ++ ESCAPED_FILE[1..];
    const symbol: Symbol = .{
        .path = native,
        .name = native,
        .kind = .constant,
        .first = 1,
        .last = 1,
    };
    var packet: Packet = .{};
    try packet.queries.append(arena, .{
        .id = "test",
        .op = .body,
    });
    const query = &packet.queries.items[0];
    const group = try query.group(arena, native);
    try group.symbols.append(arena, symbol);
    try group.ranges.append(arena, .{
        .path = native,
        .name = native,
        .first = 1,
        .last = 1,
        .text = native,
        .def = native,
    });
    packet.retention = .{ .available = .{ .result_id = "result", .targets = &.{.{
        .id = "result:1",
        .path = native,
        .name = native,
        .first = 1,
        .last = 1,
        .version = 0,
        .body = .present,
    }} } };
    const shown = try packet_module.display_packet(arena, &packet, ESCAPED_ALIASES);
    try testing.expectEqualStrings(native, group.path);
    try testing.expectEqualStrings(native, group.symbols.items[0].path);
    try testing.expectEqualStrings(native, group.ranges.items[0].path);
    try testing.expectEqualStrings(native, packet.retention.available.targets[0].path);

    const text = try render(arena, &shown, .null, "");
    try testing.expect(std.mem.find(u8, text, "\"lib:file\\\"with\\\\tab\\t.zig\"") != null);
    try testing.expect(std.mem.find(u8, text, "1: " ++ native ++ "\n") != null);

    const encoded = try packet_module.details(arena, &shown, "");
    const json = try std.json.parseFromSliceLeaky(JsonValue, arena, encoded, .{});
    const row = get(json, "queries").?.array.items[0];
    const file = get(row, "groups").?.array.items[0];
    const definition = get(file, "symbols").?.array.items[0];
    const range = get(file, "ranges").?.array.items[0];
    const target = get(get(json, "retention").?, "targets").?.array.items[0];
    for ([_]JsonValue{ file, definition, range, target }) |entry| {
        try testing.expectEqualStrings(aliased, string_of(get(entry, "path")));
    }
    try testing.expectEqualStrings(native, string_of(get(definition, "name")));
    try testing.expectEqualStrings(native, string_of(get(range, "text")));
    try testing.expectEqualStrings(native, string_of(get(range, "def")));
}

test "scout display: use aliases in Lua call roots before escaping" {
    // no reference test: searched pinned Scout tests for alias/escape and follow-up roots.
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const testing = std.testing;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const native = ESCAPED_ROOT ++ ESCAPED_FILE;
    const call = try std.json.Stringify.valueAlloc(arena, .{
        .paths = .{ native, "/outside/other" },
        .queries = .{.{ .id = "h", .op = "occurrences", .pattern = native }},
    }, .{});
    const request = try std.json.parseFromSliceLeaky(JsonValue, arena, call, .{});
    const shown = try display_request(arena, request, ESCAPED_ALIASES);
    const shown_roots = get(shown, "paths").?.array.items;
    try testing.expectEqualStrings("lib:" ++ ESCAPED_FILE[1..], shown_roots[0].string);
    try testing.expectEqualStrings("/outside/other", shown_roots[1].string);
    try testing.expectEqualStrings(native, get(request, "paths").?.array.items[0].string);

    var packet: Packet = .{};
    try packet.queries.append(arena, .{
        .id = "h",
        .op = .occurrences,
        .more = true,
        .next = 1,
        .stop = .{ .entries = true },
        .focus = native,
    });
    const projected = try packet_module.display_packet(arena, &packet, ESCAPED_ALIASES);
    const rendered = try render(arena, &projected, shown, "");
    const part = "path=\"lib:file\\\"with\\\\tab\\t.zig\"";
    try testing.expect(std.mem.find(u8, rendered, "Next: tools.scout{" ++ part) != null);
    const roots = "paths={\"lib:file\\\"with\\\\tab\\t.zig\",\"/outside/other\"}";
    try testing.expect(std.mem.find(u8, rendered, "Continuation: tools.scout{" ++ roots) != null);
    const pattern = "pattern=\"/outside/quo\\\"ted\\\\root/file\\\"with\\\\tab\\t.zig\"";
    try testing.expect(std.mem.find(u8, rendered, pattern) != null);
}

// reference: src/harness/scout_occurrence_render_test.odin:30
test "scout reference: render an orient directory once" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const Fixture = struct {
        queries: []const struct {
            id: []const u8,
            op: Op,
            status: packet_module.Status,
            groups: []const struct { path: []const u8, kind: @import("tree.zig").Kind },
        },
    };
    const input = try std.json.parseFromSliceLeaky(
        Fixture,
        arena,
        @embedFile("testdata/orient-directory.json"),
        .{},
    );
    try std.testing.expectEqual(2, input.queries.len);
    var packet: Packet = .{};
    for (input.queries) |q| {
        try std.testing.expect(q.groups.len <= 3);
        var result: QueryResult = .{ .id = q.id, .op = q.op, .status = q.status };
        for (q.groups) |g| try result.groups.append(arena, .{ .path = g.path, .kind = g.kind });
        try packet.queries.append(arena, result);
    }
    try std.testing.expectEqualStrings(
        "o (orient): ok\n  src/c/\n    a.odin\n    b.odin\none (files): ok\n  src/c/a.odin\n",
        try render(arena, &packet, .null, ""),
    );
}
