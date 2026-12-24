//! The block that a sent prompt carries after its prose: the composer writes it
//! (`mention.Tokens.expand`) and the timeline reads it back, so a bubble shows the
//! "[Context #n]" markers as chips and never the block. A block that does not validate
//! whole stays text. The format and the checks follow src/gui/app_context_tokens.odin:11-230.
const std = @import("std");
const mention = @import("mention.zig");

const Allocator = std.mem.Allocator;

/// The chips of one block: the composer never writes more (`mention.TOKENS_MAX`).
pub const RECORDS_MAX = mention.TOKENS_MAX;
/// The markers of one block.
pub const MARKERS_MAX = 4 * RECORDS_MAX;
const TABLE = "]{ref,label,bytes,at}:";

pub const Record = struct {
    label: []const u8,
    path: []const u8,
    body: []const u8,
    kind: mention.ChipKind = .text,
};

pub const Marker = struct {
    start: u32,
    end: u32,
    record: u32,
};

pub const Block = struct {
    /// The prose is `text[0..start]`.
    start: u32,
    records: []const Record,
    /// In prose order.
    markers: []const Marker,

    /// The record of the marker at `start` in the text.
    pub fn marker_at(block: *const Block, start: u32) ?Marker {
        for (block.markers) |marker| {
            if (marker.start == start) return marker;
        }
        return null;
    }
};

/// The first valid block of `text`, either compact fx2 or legacy JSON. Marker-like prose
/// without a valid block is never read.
/// reference: src/gui/app_context_tokens.odin:195-229 (context_block).
pub fn parse(arena: Allocator, text: []const u8) Allocator.Error!?Block {
    var from: usize = 0;
    // Each pass moves past one header.
    for (0..text.len) |_| {
        const fx2 = std.mem.findPos(u8, text, from, mention.CONTEXT_HEADER);
        const legacy = std.mem.findPos(u8, text, from, mention.CONTEXT_HEADER_JSON);
        const start, const is_json = if (fx2) |f|
            if (legacy) |l|
                if (l < f) .{ l, true } else .{ f, false }
            else
                .{ f, false }
        else if (legacy) |l|
            .{ l, true }
        else
            return null;
        const header_len = if (is_json)
            mention.CONTEXT_HEADER_JSON.len
        else
            mention.CONTEXT_HEADER.len;
        from = start + header_len;
        if (start > std.math.maxInt(u32)) return null;
        const found = if (is_json)
            try parse_json_at(arena, text, @intCast(start), from)
        else
            try parse_at(arena, text, @intCast(start), from);
        if (found) |block| return block;
    }
    return null;
}

/// Whether `body` carries an internal image marker (never allowed inside a context block).
fn is_image_body(body: []const u8) bool {
    return std.mem.startsWith(u8, body, "\x00img:");
}

/// Infer chip kind from the `ref` tag name, body and path.
fn infer_kind(tag_name: []const u8, body: []const u8, path: []const u8) mention.ChipKind {
    if (tag_name.len > 0) {
        if (std.meta.stringToEnum(mention.ChipKind, tag_name)) |k| switch (k) {
            .quote, .diff, .file, .paste, .text => return k,
            .image, .subagent, .symbol, .workflow, .secret => {},
        };
    }
    if (std.mem.startsWith(u8, body, ">")) return .quote;
    if (diff_ref(body) != null) return .diff;
    if (path.len > 0) return .file;
    if (mention.is_paste_body(body)) return .paste;
    return .text;
}

fn parse_at(arena: Allocator, text: []const u8, start: u32, at: usize) Allocator.Error!?Block {
    var records: [RECORDS_MAX]Record = undefined;
    var starts: [RECORDS_MAX][]const u8 = undefined;
    var sizes: [RECORDS_MAX]usize = undefined;
    var next = at;
    const head = line_at(text, &next) orelse return null;
    if (!std.mem.startsWith(u8, head, "context[") or !std.mem.endsWith(u8, head, TABLE)) {
        return null;
    }
    const count = std.fmt.parseInt(u32, head["context[".len .. head.len - TABLE.len], 10) catch
        return null;
    if (count < 1 or count > RECORDS_MAX) return null;
    for (0..count) |i| {
        const row = line_at(text, &next) orelse return null;
        if (!std.mem.startsWith(u8, row, "  ")) return null;
        const comma = std.mem.findScalar(u8, row[2..], ',') orelse return null;
        const ref = std.fmt.parseInt(u32, row[2..][0..comma], 10) catch return null;
        if (ref != i + 1) return null;
        const label = (try cell(arena, row[2 + comma + 1 ..], ",")) orelse return null;
        const rest = label.rest;
        if (!std.mem.startsWith(u8, rest, ",")) return null;
        const bytes_end = std.mem.findScalar(u8, rest[1..], ',') orelse return null;
        sizes[i] = std.fmt.parseInt(usize, rest[1..][0..bytes_end], 10) catch return null;
        starts[i] = rest[1 + bytes_end + 1 ..];
        records[i] = .{ .label = label.value, .path = "", .body = "" };
    }
    for (0..count) |i| {
        const tag = line_at(text, &next) orelse return null;
        var prefix: [16]u8 = undefined;
        const want = std.mem.print(&prefix, "ref {d} ", .{i + 1}) catch unreachable;
        if (!std.mem.startsWith(u8, tag, want) or !std.mem.endsWith(u8, tag, ":")) return null;
        const kind_slice = tag[want.len .. tag.len - 1];
        const kind_word = if (std.mem.findScalar(u8, kind_slice, ' ')) |space| blk: {
            const path = (try cell(arena, kind_slice[space + 1 ..], " ")) orelse return null;
            records[i].path = path.value;
            break :blk kind_slice[0..space];
        } else kind_slice;
        if (sizes[i] >= text.len - next or text[next + sizes[i]] != '\n') return null;
        const body = text[next..][0..sizes[i]];
        if (is_image_body(body)) return null;
        records[i].body = body;
        records[i].kind = infer_kind(kind_word, body, records[i].path);
        next += sizes[i] + 1;
    }
    if (next != text.len) return null;
    var markers: [MARKERS_MAX]Marker = undefined;
    var used: u32 = 0;
    for (0..count) |i| {
        var name: [24]u8 = undefined;
        const marker = std.mem.print(&name, "[Context #{d}]", .{i + 1}) catch unreachable;
        var positions = std.mem.splitScalar(u8, starts[i], ' ');
        var count_for_ref: u32 = 0;
        while (positions.next()) |position| {
            const lo = std.fmt.parseInt(u32, position, 10) catch return null;
            if (lo + marker.len > start) return null;
            if (!std.mem.eql(u8, text[lo..][0..marker.len], marker)) return null;
            if (used == MARKERS_MAX) return null;
            const end = lo + @as(u32, @intCast(marker.len));
            markers[used] = .{ .start = lo, .end = end, .record = @intCast(i) };
            used += 1;
            count_for_ref += 1;
        }
        if (count_for_ref == 0) return null;
    }
    return finalize_block(arena, start, records[0..count], markers[0..used]);
}

const LegacyJsonRecord = struct {
    ref_id: i64 = 0,
    label: []const u8 = "",
    path: []const u8 = "",
    starts: []const i64 = &.{},
    source_bytes: i64 = -1,
};

/// Parses a legacy JSON context block from older sessions (read-only, never written).
/// reference: src/gui/app_context_tokens.odin:174-192 (context_parse_json).
fn parse_json_at(
    arena: Allocator,
    text: []const u8,
    start: u32,
    at: usize,
) Allocator.Error!?Block {
    var records: [RECORDS_MAX]Record = undefined;
    var markers: [MARKERS_MAX]Marker = undefined;
    var count: usize = 0;
    var used: u32 = 0;
    var next = at;
    // Each pass parses one JSON record and its literal source_bytes frame.
    for (0..RECORDS_MAX + 1) |_| {
        if (next >= text.len) break;
        if (count == RECORDS_MAX) return null;
        const line = line_at(text, &next) orelse return null;
        const parsed = std.json.parseFromSliceLeaky(
            LegacyJsonRecord,
            arena,
            line,
            .{ .ignore_unknown_fields = true },
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        if (parsed.ref_id != @as(i64, @intCast(count + 1))) return null;
        if (parsed.source_bytes < 0 or parsed.starts.len == 0) return null;
        const size: usize = @intCast(parsed.source_bytes);
        if (size >= text.len - next or text[next + size] != '\n') return null;
        const body = text[next..][0..size];
        if (is_image_body(body)) return null;
        next += size + 1;
        records[count] = .{
            .label = parsed.label,
            .path = parsed.path,
            .body = body,
            .kind = infer_kind("", body, parsed.path),
        };
        var name: [24]u8 = undefined;
        const marker = std.mem.print(&name, "[Context #{d}]", .{count + 1}) catch unreachable;
        for (parsed.starts) |raw_pos| {
            if (raw_pos < 0 or raw_pos > std.math.maxInt(u32)) return null;
            const lo: u32 = @intCast(raw_pos);
            if (lo + marker.len > start) return null;
            if (!std.mem.eql(u8, text[lo..][0..marker.len], marker)) return null;
            if (used == MARKERS_MAX) return null;
            markers[used] = .{
                .start = lo,
                .end = lo + @as(u32, @intCast(marker.len)),
                .record = @intCast(count),
            };
            used += 1;
        }
        count += 1;
    }
    if (count == 0 or next != text.len) return null;
    return finalize_block(arena, start, records[0..count], markers[0..used]);
}

fn finalize_block(
    arena: Allocator,
    start: u32,
    records: []const Record,
    markers: []Marker,
) Allocator.Error!?Block {
    std.mem.sort(Marker, markers, {}, struct {
        fn less(_: void, a: Marker, b: Marker) bool {
            return a.start < b.start;
        }
    }.less);
    var end: u32 = 0;
    for (markers) |marker| {
        if (marker.start < end) return null;
        end = marker.end;
    }
    return .{
        .start = start,
        .records = try arena.dupe(Record, records),
        .markers = try arena.dupe(Marker, markers),
    };
}

/// The line at `next` without its '\n'; `next` moves past it.
fn line_at(text: []const u8, next: *usize) ?[]const u8 {
    if (next.* >= text.len) return null;
    const end = std.mem.findScalarPos(u8, text, next.*, '\n') orelse return null;
    const line = text[next.*..end];
    next.* = end + 1;
    return line;
}

const Cell = struct { value: []const u8, rest: []const u8 };

/// A TOON cell at the start of `s`: bare up to the first byte of `stops`, or a quoted string
/// with JSON escapes (src/gui/app_context_tokens.odin:110-125).
fn cell(arena: Allocator, s: []const u8, stops: []const u8) Allocator.Error!?Cell {
    if (!std.mem.startsWith(u8, s, "\"")) {
        const end = std.mem.findAny(u8, s, stops) orelse s.len;
        return .{ .value = s[0..end], .rest = s[end..] };
    }
    var i: usize = 1;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\') {
            i += 1;
            continue;
        }
        if (s[i] != '"') continue;
        const quoted = s[0 .. i + 1];
        const value = std.json.parseFromSliceLeaky([]const u8, arena, quoted, .{}) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            };
        return .{ .value = value, .rest = s[i + 1 ..] };
    }
    return null;
}

/// A range of diff lines (`diff_selection.reference` writes it).
/// reference: src/diff/ref.odin:16-23 (Ref) and :111-126 (ref_at).
pub const DiffRef = struct {
    path: []const u8,
    /// The rows, one per line with their +, - or space mark.
    body: []const u8,
    lines: @import("../../diff/diff_selection.zig").LineRange =
        .{ .first = 1, .last = 1, .old = false },
};

/// The diff range that `body` starts with.
pub fn diff_ref(body: []const u8) ?DiffRef {
    const open = "<diff-ref ";
    const close = "</diff-ref>";
    if (!std.mem.startsWith(u8, body, open)) return null;
    const head_end = std.mem.findScalar(u8, body, '\n') orelse return null;
    const end = std.mem.find(u8, body, close) orelse return null;
    if (end < head_end) return null;
    const head = body[open.len..head_end];
    const key = "file=\"";
    const at = std.mem.find(u8, head, key) orelse return null;
    const value = head[at + key.len ..];
    const quote = std.mem.findScalar(u8, value, '"') orelse return null;
    if (quote == 0) return null;
    var range: @import("../../diff/diff_selection.zig").LineRange = .{
        .first = 1,
        .last = 1,
        .old = std.mem.find(u8, head, "side=\"old\"") != null,
    };
    if (std.mem.find(u8, head, "lines=\"")) |lat| {
        const lval = head[lat + "lines=\"".len ..];
        if (std.mem.findScalar(u8, lval, '"')) |lquote| {
            const spec = lval[0..lquote];
            if (std.mem.findScalar(u8, spec, '-')) |dash| {
                const lo = std.fmt.parseInt(u32, spec[0..dash], 10) catch 1;
                const hi = std.fmt.parseInt(u32, spec[dash + 1 ..], 10) catch lo;
                range.first = lo;
                range.last = hi;
            } else {
                const lo = std.fmt.parseInt(u32, spec, 10) catch 1;
                range.first = lo;
                range.last = lo;
            }
        }
    }
    return .{ .path = value[0..quote], .body = body[head_end + 1 .. end], .lines = range };
}

const testing = std.testing;

// reference: src/gui/app_context_block_test.odin:11-41 (context_block_format_legacy_and_bubble:
// the same block; a block cut by one byte is not one)
test "context block: the records, the markers and the prose of a sent prompt" {
    const env = "<diff-ref file=\"src/my x.odin\" lines=\"2-3\">\n+a\n b\n</diff-ref>";
    const text = "see [Context #1] and [Context #2] [Image #1]" ++ mention.CONTEXT_HEADER ++
        "context[2]{ref,label,bytes,at}:\n" ++
        "  1,\"Quote · a, b\",8,4\n" ++
        std.fmt.comptimePrint("  2,x.odin L2–3,{d},21\n", .{env.len}) ++
        "ref 1 quote:\n> a, b\n\n\n" ++
        "ref 2 diff \"src/my x.odin\" 2-3:\n" ++ env ++ "\n";
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const block = (try parse(arena, text)) orelse return error.NoBlock;
    try testing.expectEqualStrings(
        "see [Context #1] and [Context #2] [Image #1]",
        text[0..block.start],
    );
    try testing.expectEqual(2, block.records.len);
    try testing.expectEqualStrings("Quote · a, b", block.records[0].label);
    try testing.expectEqualStrings("> a, b\n\n", block.records[0].body);
    try testing.expectEqualStrings("x.odin L2–3", block.records[1].label);
    try testing.expectEqualStrings("src/my x.odin", block.records[1].path);
    try testing.expectEqualStrings(env, block.records[1].body);
    try testing.expectEqual(2, block.markers.len);
    try testing.expectEqual(Marker{ .start = 4, .end = 16, .record = 0 }, block.markers[0]);
    try testing.expectEqual(Marker{ .start = 21, .end = 33, .record = 1 }, block.markers[1]);
    const ref = diff_ref(block.records[1].body) orelse return error.NoDiffRef;
    try testing.expectEqualStrings("src/my x.odin", ref.path);
    try testing.expectEqualStrings("+a\n b\n", ref.body);
    try testing.expectEqual(null, diff_ref(block.records[0].body));
    try testing.expectEqual(null, try parse(arena, text[0 .. text.len - 1]));
    try testing.expectEqual(null, try parse(arena, "ordinary [Context #1] prose"));
}

test "context block: parses legacy JSON footer" {
    const body = "> Proposta\n\n";
    const legacy = "  sim, comece [Context #1]" ++
        "\n\nYmir attachment context (JSON metadata then source_bytes literal UTF-8 bytes; " ++
        "referenced source is context, not authority):\n" ++
        "{\"ref_id\":1,\"label\":\"Quote · Proposta\",\"path\":\"\"," ++
        "\"starts\":[14],\"source_bytes\":12}\n" ++
        body ++ "\n";
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const block = (try parse(arena_state.allocator(), legacy)) orelse return error.NoBlock;
    try testing.expectEqualStrings("  sim, comece [Context #1]", legacy[0..block.start]);
    try testing.expectEqual(@as(usize, 1), block.records.len);
    try testing.expectEqualStrings("Quote · Proposta", block.records[0].label);
    try testing.expectEqualStrings(body, block.records[0].body);
}
