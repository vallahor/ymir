//! Structure for the files named by the script's grep hits. No provider tool uses this route.

const std = @import("std");
const catalog = @import("catalog.zig");
const files = @import("files.zig");
const read_defs = @import("read_defs.zig");
const hit_role = @import("hit_role.zig");
const Finder = @import("../scout/finder.zig");
const LineFinder = @import("../scout/line_finder.zig");
const TreeFinder = @import("../syntax/tree_finder.zig");

const Allocator = std.mem.Allocator;
const Json = std.json.Value;
const Result = catalog.Result;
const Args = files.Args;
const Entry = read_defs.Entry;
const SPACE = " \t\r\n\x0b\x0c";
const FILE_BYTES_MAX = 4 << 20;
const INPUT_BYTES_MAX = 4 << 20;

pub const NAME = "code_outline";
pub const DESCRIPTION =
    "Data side of structured grep items (the enclosing declaration and the kind of" ++
    " each {path, line, col}), of reference queries (refs={name, paths}) and of te" ++
    "xt lookups (where={text, hits=[{path, line}], max}). Use grep{...} or query{fr" ++
    "om=\"refs\", ...}.";
pub const SCHEMA =
    "{\"type\":\"object\",\"properties\":{\"items\":{\"type\":\"array\",\"items\":{\"" ++
    "type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"line\":{\"ty" ++
    "pe\":\"integer\"},\"col\":{\"type\":\"integer\"}}}},\"refs\":{\"type\":\"object" ++
    "\",\"properties\":{\"name\":{\"type\":\"string\"},\"paths\":{\"type\":\"array\"," ++
    "\"items\":{\"type\":\"string\"}}}},\"where\":{\"type\":\"object\",\"properties" ++
    "\":{\"text\":{\"type\":\"string\"},\"max\":{\"type\":\"integer\"},\"hits\":{\"typ" ++
    "e\":\"array\",\"items\":{\"type\":\"object\",\"properties\":{\"path\":{\"type\":" ++
    "\"string\"},\"line\":{\"type\":\"integer\"}}}}}}}}";

// reference: src/agent_core/code_outline.odin:28
pub fn run(
    arena: Allocator,
    context: *const files.Context,
    input: []const u8,
) Allocator.Error!Result {
    if (input.len > INPUT_BYTES_MAX) return refusal("code_outline: the arguments are not JSON");
    const parsed = std.json.parseFromSliceLeaky(Json, arena, input, .{
        .allocate = .alloc_if_needed,
        .duplicate_field_behavior = .use_last,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return refusal("code_outline: the arguments are not JSON"),
    };
    const args = fields(parsed);
    const refs = args.get("refs") orelse .null;
    if (refs == .object) {
        const request = fields(refs);
        const name = request.string("name") orelse "";
        if (name.len == 0) return refusal("code_outline: refs needs a name");
        return .{ .text = try refs_answer(arena, context, name, array(request.get("paths"))) };
    }
    const where = args.get("where") orelse .null;
    if (where == .object) return .{ .text = try where_answer(arena, context, fields(where)) };
    const items = args.get("items") orelse .null;
    if (items != .array)
        return refusal("code_outline: items must be an array of {path, line, col}");
    return .{ .text = try items_answer(arena, context, items.array.items) };
}

fn refusal(text: []const u8) Result {
    return .{ .text = text, .failed = true };
}

fn fields(value: Json) Args {
    return .{ .object = if (value == .object) value.object else null };
}

fn array(value: ?Json) []const Json {
    const found = value orelse return &.{};
    return if (found == .array) found.array.items else &.{};
}

const Location = struct {
    path: []const u8,
    line: u32,
    column: u32,

    fn decode(input: Json) ?Location {
        const item = fields(input);
        const path = item.string("path") orelse return null;
        if (path.len == 0) return null;
        const line = item.int("line") orelse return null;
        if (line < 1 or line > std.math.maxInt(u32)) return null;
        const col = item.int("col") orelse 0;
        return .{ .path = path, .line = @intCast(line), .column = @intCast(
            std.math.clamp(col, 0, std.math.maxInt(u32)),
        ) };
    }
};

const SourceMode = enum { items, where };
const Source = struct {
    lines: []const []const u8 = &.{},
    defs: []const Entry = &.{},

    fn read(
        arena: Allocator,
        context: *const files.Context,
        path: []const u8,
        mode: SourceMode,
    ) Allocator.Error!Source {
        const file = (try files.outline_file(arena, context, path, FILE_BYTES_MAX)) orelse
            return .{};
        const binary_prefix_bytes_max = 8000;
        const binary = std.mem.findScalar(
            u8,
            file.data[0..@min(file.data.len, binary_prefix_bytes_max)],
            0,
        ) != null;
        if (mode == .where and binary) return .{};
        const defs = if (!binary) try tree_defs(arena, context, file) else null;
        return .{
            .lines = try LineFinder.split_lines(arena, file.data),
            .defs = defs orelse switch (mode) {
                .items => try read_defs.entries_of(
                    arena,
                    "",
                    try LineFinder.guess_defs(arena, file.data),
                    0,
                ),
                .where => &.{},
            },
        };
    }
};

fn tree_defs(
    arena: Allocator,
    context: *const files.Context,
    file: files.OutlineFile,
) Allocator.Error!?[]const Entry {
    const finder = context.finder orelse return null;
    const defs = (try TreeFinder.outline_defs(finder, arena, file.path, file.data)) orelse
        return null;
    return try read_defs.entries_of(arena, "", defs, 0);
}

const ItemKind = enum { definition, call, use, comment, string, @"test" };
const Item = struct {
    kind: ?ItemKind = null,
    symbol: ?[]const u8 = null,
    symbol_kind: ?Finder.DefKind = null,
    first: ?u32 = null,
    last: ?u32 = null,
};

// reference: src/agent_core/code_outline.odin:48
fn items_answer(
    arena: Allocator,
    context: *const files.Context,
    input: []const Json,
) Allocator.Error![]const u8 {
    const items_max = 500;
    const output = try arena.alloc(Item, input.len);
    @memset(output, .{});
    var sources: std.StringHashMapUnmanaged(Source) = .empty;
    for (input[0..@min(input.len, items_max)], output[0..@min(input.len, items_max)]) |row, *out| {
        const hit = Location.decode(row) orelse continue;
        const cached = try sources.getOrPut(arena, hit.path);
        if (!cached.found_existing) cached.value_ptr.* = try Source.read(
            arena,
            context,
            hit.path,
            .items,
        );
        const source = cached.value_ptr.*;
        if (hit.line > source.lines.len) continue;
        const owner = read_defs.innermost(source.defs, hit.line, false);
        const symbol = if (owner) |entry| entry.name else "";
        out.kind = switch (hit_role.of(
            hit.path,
            source.lines[hit.line - 1],
            hit.column -| 1,
            source.defs,
            symbol,
            hit.line,
        )) {
            .def => .definition,
            .call => .call,
            .ref => .use,
            .comment => .comment,
            .string => .string,
            .@"test" => .@"test",
        };
        if (owner) |entry| {
            out.symbol = entry.name;
            out.symbol_kind = entry.kind;
            out.first = entry.first;
            out.last = entry.last;
        }
    }
    return std.json.Stringify.valueAlloc(arena, output, .{ .emit_null_optional_fields = false });
}

const Reference = struct {
    path: []const u8,
    line: u32,
    col: u32,
    kind: TreeFinder.NamedRef.Kind,
    symbol: ?[]const u8,
    text: []const u8,
};

const REF_FILES_MAX = 200;
const REF_LINES_MAX = 100;
const REF_TEXT_BYTES_MAX = 160;
const SKIPPED_SHOWN_MAX = 5;

// reference: src/agent_core/code_outline.odin:100
fn refs_answer(
    arena: Allocator,
    context: *const files.Context,
    name: []const u8,
    input: []const Json,
) Allocator.Error![]const u8 {
    var references: std.MultiArrayList(Reference) = .empty;
    var skipped: std.ArrayList([]const u8) = .empty;
    var total: u32 = 0;
    var parsed: u32 = 0;
    var capped = false;
    for (input) |value| {
        const path = if (value == .string) value.string else continue;
        if (path.len == 0) continue;
        total += 1;
        if (total > REF_FILES_MAX) continue;
        var scratch: std.heap.ArenaAllocator = .init(arena);
        defer scratch.deinit();
        if (try scan_refs(arena, scratch.allocator(), context, name, path, &references)) |partial| {
            parsed += 1;
            capped = capped or partial;
        } else try skipped.append(arena, path);
    }
    const partial = capped or skipped.items.len > 0 or total > REF_FILES_MAX;
    const text = try refs_text(arena, name, references, skipped.items, parsed, total, partial);
    const rows = try arena.alloc(Reference, references.len);
    for (rows, 0..) |*row, index| row.* = references.get(index);
    return std.json.Stringify.valueAlloc(arena, .{
        .items = rows,
        .files = parsed,
        .skipped = skipped.items,
        .text = text,
        .partial = partial,
    }, .{ .emit_null_optional_fields = false });
}

fn scan_refs(
    arena: Allocator,
    scratch: Allocator,
    context: *const files.Context,
    name: []const u8,
    path: []const u8,
    references: *std.MultiArrayList(Reference),
) Allocator.Error!?bool {
    const finder = context.finder orelse return null;
    if (finder.language(path) == null) return null;
    const file = (try files.outline_file(scratch, context, path, FILE_BYTES_MAX)) orelse
        return null;
    const binary_prefix_bytes_max = 8192;
    const prefix = file.data[0..@min(file.data.len, binary_prefix_bytes_max)];
    if (std.mem.findScalar(u8, prefix, 0) != null) return null;
    const found = (try TreeFinder.named_refs(finder, scratch, file.path, file.data, name)) orelse
        return null;
    if (found.rows.len == 0) return found.partial;
    const defs = (try tree_defs(scratch, context, file)) orelse &.{};
    const lines = try LineFinder.split_lines(scratch, file.data);
    const references_max = REF_FILES_MAX * Finder.REFS_MAX;
    for (found.rows) |row| {
        if (references.len == references_max) return true;
        if (row.line == 0 or row.line > lines.len) continue;
        const line = std.mem.trim(u8, lines[row.line - 1], SPACE);
        const owner = read_defs.innermost(defs, row.line, false);
        const symbol = if (owner) |entry| blk: {
            if (row.kind == .definition and entry.first == row.line) break :blk null;
            break :blk try arena.dupe(u8, entry.name);
        } else null;
        try references.append(arena, .{
            .path = path,
            .line = row.line,
            .col = row.col,
            .kind = row.kind,
            .symbol = symbol,
            .text = try arena.dupe(u8, files.utf8_prefix(line, REF_TEXT_BYTES_MAX)),
        });
    }
    return found.partial;
}

fn refs_text(
    arena: Allocator,
    name: []const u8,
    references: std.MultiArrayList(Reference),
    skipped: []const []const u8,
    parsed: u32,
    total: u32,
    partial: bool,
) Allocator.Error![]const u8 {
    var text: std.Io.Writer.Allocating = .init(arena);
    const out = &text.writer;
    out.print("refs of {s} (tree-sitter, by name): {d} in {d} of {d} files", .{
        name, references.len, parsed, total,
    }) catch return error.OutOfMemory;
    if (total > REF_FILES_MAX) out.print(" (the first {d} parsed; path= narrows)", .{
        REF_FILES_MAX,
    }) catch return error.OutOfMemory;
    if (skipped.len > 0) {
        const shown = skipped[0..@min(skipped.len, SKIPPED_SHOWN_MAX)];
        const listed = try std.mem.join(arena, ", ", shown);
        out.print("; reference scan unavailable, not searched: {s}{s}", .{
            listed,
            if (skipped.len > SKIPPED_SHOWN_MAX) " …" else "",
        }) catch return error.OutOfMemory;
    }
    if (partial) out.writeAll(
        "; partial search, not proof of absent references; use a configured LSP for " ++
            "semantic navigation",
    ) catch return error.OutOfMemory;
    for (0..@min(references.len, REF_LINES_MAX)) |index| {
        const row = references.get(index);
        out.print("\n{s}:{d}:{d} {t}", .{ row.path, row.line, row.col, row.kind }) catch
            return error.OutOfMemory;
        if (row.symbol) |symbol| out.print(" in {s}", .{symbol}) catch return error.OutOfMemory;
        out.print(": {s}", .{row.text}) catch return error.OutOfMemory;
    }
    if (references.len > REF_LINES_MAX) out.print(
        "\n… {d} more (structured=true or path= narrows)",
        .{references.len - REF_LINES_MAX},
    ) catch return error.OutOfMemory;
    return text.written();
}

const WhereItem = struct {
    path: []const u8,
    name: []const u8,
    kind: Finder.DefKind,
    first: u32,
    last: u32,
    signature: []const u8,
    lines: []const u32,
};
const Outside = struct { path: []const u8, line: u32, text: []const u8 };
const Group = struct { item: WhereItem, lines: std.ArrayList(u32) = .empty };
const WHERE_DEFS_DEFAULT = 20;
const WHERE_BODIES_MAX = 3;
const WHERE_BODY_LINES_MAX = 80;
const WHERE_LINES_MAX = 5;
const WHERE_OUTSIDE_MAX = 20;

// reference: src/agent_core/code_outline.odin:171
fn where_answer(
    arena: Allocator,
    context: *const files.Context,
    args: Args,
) Allocator.Error![]const u8 {
    var sources: std.StringHashMapUnmanaged(Source) = .empty;
    var index_by_key: std.StringHashMapUnmanaged(u32) = .empty;
    var groups: std.MultiArrayList(Group) = .empty;
    var outside: std.ArrayList(Outside) = .empty;
    var hits: u32 = 0;
    for (array(args.get("hits"))) |row| {
        const hit = Location.decode(row) orelse continue;
        const cached = try sources.getOrPut(arena, hit.path);
        if (!cached.found_existing) cached.value_ptr.* = try Source.read(
            arena,
            context,
            hit.path,
            .where,
        );
        const source = cached.value_ptr.*;
        if (hit.line > source.lines.len) continue;
        hits += 1;
        const owner = read_defs.innermost(source.defs, hit.line, false) orelse {
            try outside.append(arena, .{
                .path = hit.path,
                .line = hit.line,
                .text = std.mem.trim(u8, source.lines[hit.line - 1], SPACE),
            });
            continue;
        };
        const key = try arena.print("{s}\x00{d}\x00{d}\x00{s}", .{
            hit.path, owner.first, owner.last, owner.name,
        });
        const position = try index_by_key.getOrPut(arena, key);
        if (!position.found_existing) {
            position.value_ptr.* = @intCast(groups.len);
            const qualified = if (owner.parent.len == 0) owner.name else try arena.print(
                "{s}.{s}",
                .{ owner.parent, owner.name },
            );
            try groups.append(arena, .{ .item = .{
                .path = hit.path,
                .name = qualified,
                .kind = owner.kind,
                .first = owner.first,
                .last = owner.last,
                .signature = owner.signature,
                .lines = &.{},
            } });
        }
        try groups.items(.lines)[position.value_ptr.*].append(arena, hit.line);
    }
    const items = groups.items(.item);
    for (items, groups.items(.lines)) |*item, lines| item.lines = lines.items;
    const limit = args.int("max") orelse 0;
    const text = where_text(
        arena,
        args.string("text") orelse "",
        hits,
        items,
        outside.items,
        sources,
        if (limit > 0) @min(@as(u64, @intCast(limit)), items.len) else WHERE_DEFS_DEFAULT,
    ) catch return error.OutOfMemory;
    return std.json.Stringify.valueAlloc(arena, .{
        .items = items,
        .outside = outside.items,
        .text = text,
    }, .{});
}

fn where_text(
    arena: Allocator,
    needle: []const u8,
    hits: u32,
    items: []const WhereItem,
    outside: []const Outside,
    sources: std.StringHashMapUnmanaged(Source),
    limit: usize,
) std.Io.Writer.Error![]const u8 {
    var text: std.Io.Writer.Allocating = .init(arena);
    const out = &text.writer;
    try out.print("where {f}: {d} hit{s} in {d} definition{s} (tree-sitter)", .{
        std.json.fmt(needle, .{}), hits, plural(hits), items.len, plural(items.len),
    });
    if (outside.len > 0) try out.print(", {d} outside any", .{outside.len});
    try out.writeByte('\n');
    for (items[0..@min(items.len, limit)]) |item| {
        const source = sources.get(item.path).?;
        try out.print("{s} ({t}) {s}:{d}-{d}\n", .{
            item.name, item.kind, item.path, item.first, item.last,
        });
        if (items.len <= WHERE_BODIES_MAX) {
            try where_body(out, item, source.lines);
        } else {
            try out.print("  {s}\n", .{item.signature});
            for (item.lines[0..@min(item.lines.len, WHERE_LINES_MAX)]) |line| {
                try out.print("  {d}: {s}\n", .{
                    line, std.mem.trim(u8, source.lines[line - 1], SPACE),
                });
            }
            if (item.lines.len > WHERE_LINES_MAX)
                try out.print("  … {d} more hits\n", .{item.lines.len - WHERE_LINES_MAX});
        }
    }
    if (items.len > limit) try out.print(
        "… {d} more definitions (max= or path= narrows; structured=true gives all)\n",
        .{items.len - limit},
    );
    if (outside.len > 0) try out.writeAll("outside any definition:\n");
    for (outside[0..@min(outside.len, WHERE_OUTSIDE_MAX)]) |row| {
        try out.print("{s}:{d}: {s}\n", .{ row.path, row.line, row.text });
    }
    if (outside.len > WHERE_OUTSIDE_MAX)
        try out.print("… {d} more\n", .{outside.len - WHERE_OUTSIDE_MAX});
    return std.mem.trimEnd(u8, text.written(), "\n");
}

fn where_body(
    out: *std.Io.Writer,
    item: WhereItem,
    lines: []const []const u8,
) std.Io.Writer.Error!void {
    try out.writeAll("  hits at line ");
    for (item.lines, 0..) |line, index| {
        if (index > 0) try out.writeAll(", ");
        try out.print("{d}", .{line});
    }
    try out.writeByte('\n');
    const last = @min(item.last, lines.len, item.first + WHERE_BODY_LINES_MAX - 1);
    if (item.first <= last) for (item.first..last + 1) |line| {
        try out.print("{d:>6}\t{s}\n", .{ line, lines[line - 1] });
    };
    if (last < item.last) try out.print(
        "  [{d} more lines: read{{path={f}, lines={{{d}, {d}}}}}]\n",
        .{ item.last - last, std.json.fmt(item.path, .{}), last + 1, item.last },
    );
}

fn plural(count: usize) []const u8 {
    return if (count == 1) "" else "s";
}
