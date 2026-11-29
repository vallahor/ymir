//! Retains the edit records of one script for its parent result.
const RetainedPatches = @This();
const std = @import("std");
const Allocator = std.mem.Allocator;
const Tool = @import("../harness/catalog.zig").Kind;
paths: [PATCH_BYTES_MAX]u8 = undefined,
paths_len: u16 = 0,
pending: [RECORDS_MAX]Pending = @splat(.{}),
records: [PATCH_BYTES_MAX]u8 = undefined,
ends: [RECORDS_MAX]ByteOffset = undefined,
count: u16 = 0,
omitted: u32 = 0,

pub const empty: RetainedPatches = .{};
const PATCH_BYTES_MAX = 16 * 1024;
const RECORDS_MAX = 256;
const FRAME_BYTES_MAX = 64 * 1024;
const PARENT_NAME = "codemode";
const OMITTED_DETAILS = "{\"nestedCalls\":{\"calls\":[],\"complete\":false,\"omitted\":1}}";
const ENVELOPE_FORMAT = "{{\"calls\":[{s}],\"complete\":{s},\"omitted\":{d}}}";
const ENVELOPE_FIELD = "\"nestedCalls\":";
const CallNumber = enum(u32) { none = 0, _ };
const ByteOffset = enum(u16) { _ };
const Pending = struct {
    number: CallNumber = .none,
    offset: ByteOffset = @fromBackingInt(0),
    size: u16 = 0,
};

comptime {
    std.debug.assert(PATCH_BYTES_MAX <= std.math.maxInt(u16));
    std.debug.assert(RECORDS_MAX <= std.math.maxInt(u16));
}

fn retains(tool: Tool) bool {
    return switch (tool) {
        .edit, .write => true,
        .read, .bash, .powershell, .grep, .find, .ls => false,
    };
}

const Path = struct { path: ?[]const u8 = null };
const Patch = struct { patch: ?[]const u8 = null };

fn decode_field(
    comptime Object: type,
    gpa: Allocator,
    json: []const u8,
) Allocator.Error!?std.json.Parsed(Object) {
    return std.json.parseFromSlice(Object, gpa, json, .{
        .ignore_unknown_fields = true,
        .duplicate_field_behavior = .use_last,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

/// Only the encoded path survives the start event, even when write arguments are large.
pub fn start(
    patches: *RetainedPatches,
    gpa: Allocator,
    number: u32,
    tool: Tool,
    arguments: []const u8,
) Allocator.Error!void {
    if (!retains(tool)) return;
    std.debug.assert(number != 0);
    const parsed = try decode_field(Path, gpa, arguments) orelse return;
    defer parsed.deinit();
    const path = parsed.value.path orelse return;
    if (path.len == 0 or path.len > PATCH_BYTES_MAX) return;
    var writer: std.Io.Writer = .fixed(patches.paths[patches.paths_len..]);
    _ = quote(&writer, path) catch return;
    const size: u16 = @intCast(writer.end);
    for (&patches.pending) |*pending| {
        if (pending.number != .none) continue;
        pending.* = .{
            .number = @fromBackingInt(number),
            .offset = @fromBackingInt(patches.paths_len),
            .size = size,
        };
        patches.paths_len += size;
        return;
    }
}

fn reclaim(patches: *RetainedPatches, pending: *Pending) void {
    const offset = @backingInt(pending.offset);
    const size = pending.size;
    std.debug.assert(offset + size <= patches.paths_len);
    @memmove(
        patches.paths[offset..][0 .. patches.paths_len - offset - size],
        patches.paths[offset + size .. patches.paths_len],
    );
    patches.paths_len -= size;
    pending.* = .{};
    for (&patches.pending) |*other| {
        if (other.number == .none) continue;
        if (@backingInt(other.offset) > offset) {
            other.offset = @fromBackingInt(@backingInt(other.offset) - size);
        }
    }
}

/// Reclaim a pending path even when the result failed or has no change.
pub fn end(
    patches: *RetainedPatches,
    gpa: Allocator,
    parent: []const u8,
    number: u32,
    tool: Tool,
    details: []const u8,
    failed: bool,
) Allocator.Error!void {
    if (!retains(tool)) return;
    std.debug.assert(number != 0);
    var found: ?*Pending = null;
    for (&patches.pending) |*pending| {
        if (pending.number != @as(CallNumber, @fromBackingInt(number))) continue;
        found = pending;
        break;
    }
    defer if (found) |pending| patches.reclaim(pending);
    if (failed) return;
    const parsed = try decode_field(Patch, gpa, details) orelse {
        patches.omitted += 1;
        return;
    };
    defer parsed.deinit();
    const patch = parsed.value.patch orelse {
        patches.omitted += 1;
        return;
    };
    if (patch.len == 0) return;
    const pending = found orelse {
        patches.omitted += 1;
        return;
    };
    if (patches.count == RECORDS_MAX or patch.len > PATCH_BYTES_MAX) {
        patches.omitted += 1;
        return;
    }
    const path = patches.paths[@backingInt(pending.offset)..][0..pending.size];
    const used = records_end(patches.ends[0..patches.count]);
    const room = PATCH_BYTES_MAX - envelope_bytes(0, patches.omitted) -| used;
    var writer: std.Io.Writer = .fixed(patches.records[used..][0..room]);
    write_record(&writer, parent, number, tool, path, patch, used != 0) catch {
        patches.omitted += 1;
        return;
    };
    patches.ends[patches.count] = @fromBackingInt(@as(u16, @intCast(used + writer.end)));
    patches.count += 1;
}

fn write_record(
    writer: *std.Io.Writer,
    parent: []const u8,
    number: u32,
    tool: Tool,
    path: []const u8,
    patch: []const u8,
    separator: bool,
) std.Io.Writer.Error!void {
    if (parent.len > PATCH_BYTES_MAX) return error.WriteFailed;
    if (separator) try writer.writeByte(',');
    try writer.print("{{\"arguments\":{{\"path\":{s}}},\"details\":{{\"patch\":", .{path});
    _ = try quote(writer, patch);
    try writer.writeAll("},\"id\":");
    // The ID suffix is ASCII and cannot change how the parent is quoted.
    _ = try quote_body(writer, parent);
    try writer.print("/{d}\",\"name\":\"{s}\",\"status\":\"ok\"}}", .{ number, @tagName(tool) });
}

fn records_end(ends: []const ByteOffset) usize {
    return if (ends.len == 0) 0 else @backingInt(ends[ends.len - 1]);
}

pub fn finish(patches: *const RetainedPatches, arena: Allocator) Allocator.Error!Coverage {
    var omitted = patches.omitted;
    for (patches.pending) |pending| {
        if (pending.number != .none) omitted += 1;
    }
    const ends = patches.ends[0..patches.count];
    return .{
        .records = try arena.dupe(u8, patches.records[0..records_end(ends)]),
        .ends = try arena.dupe(ByteOffset, ends),
        .omitted = omitted,
    };
}

/// Encoded bytes owned by the run result's arena. The parent details are ready later.
pub const Coverage = struct {
    records: []const u8 = "",
    ends: []const ByteOffset = &.{},
    omitted: u32 = 0,

    fn envelope(
        coverage: Coverage,
        arena: Allocator,
        count: usize,
        omitted: u32,
    ) Allocator.Error![]const u8 {
        const bytes = records_end(coverage.ends[0..count]);
        return arena.print(ENVELOPE_FORMAT, .{
            coverage.records[0..bytes], status(omitted == 0), omitted,
        });
    }

    pub fn append_to(
        coverage: Coverage,
        arena: Allocator,
        parent: []const u8,
        text: []const u8,
        details: []const u8,
        failed: bool,
    ) Allocator.Error![]const u8 {
        const base = if (details.len == 0) "{}" else details;
        if (base.len < 2 or base[0] != '{' or base[base.len - 1] != '}') return details;
        const size = frame_bytes(parent, PARENT_NAME, text, failed, "") +| base.len;
        if (size > FRAME_BYTES_MAX) return details;
        const comma = if (base.len > 2) "," else "";
        const count = coverage.ends.len;
        for (0..count + 1) |dropped| {
            const kept = count - dropped;
            const omitted = coverage.omitted + @as(u32, @intCast(dropped));
            const bytes = envelope_bytes(records_end(coverage.ends[0..kept]), omitted);
            if (bytes > PATCH_BYTES_MAX) continue;
            if (comma.len + ENVELOPE_FIELD.len + bytes > FRAME_BYTES_MAX - size) continue;
            const encoded = try coverage.envelope(arena, kept, omitted);
            return std.mem.concat(arena, u8, &.{
                base[0 .. base.len - 1], comma, ENVELOPE_FIELD, encoded, "}",
            });
        }
        return details;
    }
};

fn status(value: bool) []const u8 {
    return if (value) "true" else "false";
}

fn envelope_bytes(records_bytes: usize, omitted: u32) usize {
    return std.fmt.count(ENVELOPE_FORMAT, .{ "", status(omitted == 0), omitted }) + records_bytes;
}

const FRAME_ID = "{\"type\":\"tool_execution_end\",\"toolCallId\":";
const FRAME_NAME = ",\"toolName\":";
const FRAME_TEXT = ",\"result\":{\"content\":[{\"type\":\"text\",\"text\":";
const FRAME_DETAILS = "}],\"details\":";
const FRAME_ERROR = "},\"isError\":";
const FRAME_PARENT = ",\"parentToolCallId\":";

/// The parent's frame budget and the live end use exactly the same quoting rules.
fn frame_bytes(
    id: []const u8,
    name: []const u8,
    text: []const u8,
    failed: bool,
    parent: []const u8,
) usize {
    const fixed = FRAME_ID.len + FRAME_NAME.len + FRAME_TEXT.len + FRAME_DETAILS.len +
        FRAME_ERROR.len + status(failed).len + 1;
    const parent_bytes = if (parent.len > 0) FRAME_PARENT.len + quote_size(parent) else 0;
    return fixed + quote_size(id) + quote_size(name) + quote_size(text) + parent_bytes;
}

/// Live delivery is independent of retention. Keep execution status even if details cannot fit.
pub fn nested_details(
    id: []const u8,
    name: []const u8,
    text: []const u8,
    details: []const u8,
    failed: bool,
    parent: []const u8,
) ?[]const u8 {
    const room = FRAME_BYTES_MAX -| frame_bytes(id, name, text, failed, parent);
    const base = if (details.len == 0) "{}" else details;
    if (base.len <= room) return base;
    if (OMITTED_DETAILS.len <= room) return OMITTED_DETAILS;
    return null;
}

fn quote_size(text: []const u8) usize {
    if (text.len > FRAME_BYTES_MAX) return FRAME_BYTES_MAX + 1;
    return quote(null, text) catch unreachable;
}

fn quote(writer: ?*std.Io.Writer, text: []const u8) std.Io.Writer.Error!usize {
    const bytes = try quote_body(writer, text);
    if (writer) |out| try out.writeByte('"');
    return bytes + 1;
}

fn quote_body(writer: ?*std.Io.Writer, text: []const u8) std.Io.Writer.Error!usize {
    if (writer) |out| try out.writeByte('"');
    var size: usize = 1;
    var offset: usize = 0;
    const hex = "0123456789abcdef";
    while (offset < text.len) {
        const byte = text[offset];
        var consumed: usize = 1;
        const control = [_]u8{ '\\', 'u', '0', '0', hex[byte >> 4], hex[byte & 15] };
        const encoded: []const u8 = switch (byte) {
            '"' => "\\\"",
            '\\' => "\\\\",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            0...8, 11, 12, 14...31 => &control,
            32...33, 35...91, 93...127 => text[offset..][0..1],
            else => encoded: {
                const width = std.unicode.utf8ByteSequenceLength(byte) catch 0;
                if (width < 2 or width > text.len - offset) break :encoded "\xef\xbf\xbd";
                const rune = text[offset..][0..width];
                if (!std.unicode.utf8ValidateSlice(rune)) break :encoded "\xef\xbf\xbd";
                consumed = width;
                break :encoded rune;
            },
        };
        if (writer) |out| try out.writeAll(encoded);
        size += encoded.len;
        offset += consumed;
    }
    return size;
}

fn test_nested_frame(
    arena: Allocator,
    id: []const u8,
    name: []const u8,
    text: []const u8,
    details: []const u8,
    failed: bool,
    parent: []const u8,
) Allocator.Error![]const u8 {
    const kept = nested_details(id, name, text, details, failed, parent) orelse return "";
    return test_frame(arena, id, name, text, kept, failed, parent);
}

fn test_frame(
    arena: Allocator,
    id: []const u8,
    name: []const u8,
    text: []const u8,
    details: []const u8,
    failed: bool,
    parent: []const u8,
) Allocator.Error![]const u8 {
    const buffer = try arena.alloc(u8, frame_bytes(id, name, text, failed, parent) + details.len);
    var writer: std.Io.Writer = .fixed(buffer);
    writer.writeAll(FRAME_ID) catch unreachable;
    _ = quote(&writer, id) catch unreachable;
    writer.writeAll(FRAME_NAME) catch unreachable;
    _ = quote(&writer, name) catch unreachable;
    writer.writeAll(FRAME_TEXT) catch unreachable;
    _ = quote(&writer, text) catch unreachable;
    writer.writeAll(FRAME_DETAILS) catch unreachable;
    writer.writeAll(details) catch unreachable;
    writer.writeAll(FRAME_ERROR) catch unreachable;
    writer.writeAll(status(failed)) catch unreachable;
    if (parent.len > 0) {
        writer.writeAll(FRAME_PARENT) catch unreachable;
        _ = quote(&writer, parent) catch unreachable;
    }
    writer.writeByte('}') catch unreachable;
    return writer.buffered();
}

const testing = std.testing;

fn test_patch(
    patches: *RetainedPatches,
    arena: Allocator,
    parent: []const u8,
    number: u32,
    name: Tool,
    path: []const u8,
    patch: []const u8,
    failed: bool,
) Allocator.Error!void {
    const args = try arena.print("{{\"path\":{s},\"content\":\"never retained\"}}", .{
        try test_quote(arena, path),
    });
    const details = try arena.print("{{\"patch\":{s},\"other\":\"never retained\"}}", .{
        try test_quote(arena, patch),
    });
    try patches.start(arena, number, name, args);
    try patches.end(arena, parent, number, name, details, failed);
}

fn test_quote(arena: Allocator, value: []const u8) Allocator.Error![]const u8 {
    return std.json.Stringify.valueAlloc(arena, value, .{});
}

fn test_decode(
    arena: Allocator,
    raw: []const u8,
) std.json.ParseError(std.json.Scanner)!std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{});
}

fn test_field(value: std.json.Value, key: []const u8) error{MissingField}!std.json.Value {
    if (value != .object) return error.MissingField;
    return value.object.get(key) orelse error.MissingField;
}

fn test_repeat(arena: Allocator, value: []const u8, count: usize) Allocator.Error![]const u8 {
    const bytes = try arena.alloc(u8, count * value.len);
    for (0..count) |i| @memcpy(bytes[i * value.len ..][0..value.len], value);
    return bytes;
}

fn test_has(text: []const u8, phrase: []const u8) bool {
    return std.mem.find(u8, text, phrase) != null;
}

// no reference test: git grep -n 'later failure' a0301b53d -- 'src/runner/*_test.odin'
// expected from: the reference binary, cmq/retention/after_failure, completed item c1
test "codemode retention: a live edit record has the exact wire key order" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var patches: RetainedPatches = .empty;
    const args = "{\"newText\":\"b\",\"oldText\":\"a\",\"path\":\"a\"}";
    const details = "{\"patch\":\"@@ -1,1 +1,1 @@\\n-a\\n+b\\n\"}";
    try patches.start(arena, 1, .edit, args);
    try patches.end(arena, "c1", 1, .edit, details, false);
    const coverage = try patches.finish(arena);
    try testing.expectEqualStrings(
        "{\"calls\":[{\"arguments\":{\"path\":\"a\"}," ++
            "\"details\":{\"patch\":\"@@ -1,1 +1,1 @@\\n-a\\n+b\\n\"}," ++
            "\"id\":\"c1/1\",\"name\":\"edit\",\"status\":\"ok\"}]," ++
            "\"complete\":true,\"omitted\":0}",
        try coverage.envelope(arena, 1, 0),
    );
}

// reference: src/agent_core/codemode_retention_test.odin:32
test "codemode retention: exact encoded envelope" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var patches: RetainedPatches = .empty;
    const parent = "parent\"\x01雪";
    const path = "dir/雪\"\t\x02.txt";
    const patch = "@@\n-\"old\"\r\n+雪\\\x00\t\n";
    try test_patch(&patches, arena, parent, 1, .edit, path, patch, false);
    try test_patch(&patches, arena, parent, 2, .write, "write.txt", "write patch", false);
    try test_patch(&patches, arena, parent, 3, .edit, "empty", "", false);
    try test_patch(&patches, arena, parent, 4, .edit, "failed", "failed patch", true);
    const coverage = try patches.finish(arena);
    const details = try coverage.append_to(arena, parent, "", "{\"calls\":4,\"ms\":17}", false);
    const envelope = try test_field(try test_decode(arena, details), "nestedCalls");
    const calls = (try test_field(envelope, "calls")).array.items;
    try testing.expectEqual(2, calls.len);
    try testing.expectEqualStrings("parent\"\x01雪/1", (try test_field(calls[0], "id")).string);
    try testing.expectEqualStrings("edit", (try test_field(calls[0], "name")).string);
    try testing.expectEqualStrings("ok", (try test_field(calls[0], "status")).string);
    const args = try test_field(calls[0], "arguments");
    try testing.expectEqualStrings(path, (try test_field(args, "path")).string);
    const result = try test_field(calls[0], "details");
    try testing.expectEqualStrings(patch, (try test_field(result, "patch")).string);
    try testing.expectEqual(true, (try test_field(envelope, "complete")).bool);
    try testing.expect(std.mem.startsWith(u8, details, "{\"calls\":4,\"ms\":17,"));
    try testing.expect(!test_has(details, "never retained"));
    try testing.expectEqual(0, patches.paths_len);
}

// reference: src/agent_core/codemode_retention_test.odin:61
test "codemode retention: record and encoded byte limits" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var patches: RetainedPatches = .empty;
    for (1..RECORDS_MAX + 2) |number| {
        try test_patch(&patches, arena, "p", @intCast(number), .edit, "a", "x", false);
    }
    try testing.expect(patches.count <= RECORDS_MAX);
    try testing.expect(patches.omitted > 0);
    const coverage = try patches.finish(arena);
    const envelope = try coverage.envelope(arena, patches.count, patches.omitted);
    try testing.expect(envelope.len <= PATCH_BYTES_MAX);
    const decoded = try test_decode(arena, envelope);
    try testing.expectEqual(false, (try test_field(decoded, "complete")).bool);
    const large = try test_repeat(arena, "\x01", PATCH_BYTES_MAX / 2);
    const before = patches.count;
    try test_patch(&patches, arena, "p", 1000, .edit, "huge", large, false);
    try testing.expectEqual(before, patches.count);
    try testing.expectEqual(0, patches.paths_len);
    const unicode = try test_repeat(arena, "雪", PATCH_BYTES_MAX);
    try test_patch(&patches, arena, "p", 1001, .edit, "huge", unicode, false);
    try testing.expectEqual(before, patches.count);
}

// reference: src/agent_core/codemode_retention_test.odin:82
test "codemode retention: missing source and unfinished calls" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var patches: RetainedPatches = .empty;
    try patches.end(arena, "p", 1, .edit, "{\"patch\":\"exact\"}", false);
    try patches.start(arena, 2, .write, "{\"path\":\"unfinished\"}");
    try patches.start(arena, 3, .write, "{\"path\":\"missing\"}");
    try patches.end(arena, "p", 3, .write, "{}", false);
    const coverage = try patches.finish(arena);
    const details = try coverage.append_to(arena, "p", "", "{\"calls\":3,\"ms\":0}", false);
    try testing.expectEqual(0, patches.count);
    const envelope = try test_field(try test_decode(arena, details), "nestedCalls");
    try testing.expectEqual(false, (try test_field(envelope, "complete")).bool);
    try testing.expect(test_has(details, "\"omitted\":3"));
}

// reference: src/agent_core/codemode_retention_test.odin:102
test "codemode retention: parent frame budget and oversized base" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const parent = "parent\"\x01雪";
    const original = "{\"calls\":2,\"ms\":3}";
    for ([_]isize{ 0, 20, 180, 500, -1 }) |spare| {
        var patches: RetainedPatches = .empty;
        try test_patch(&patches, arena, parent, 1, .edit, "a", "first", false);
        try test_patch(&patches, arena, parent, 2, .edit, "b", "second", false);
        const base_len = frame_bytes(parent, "codemode", "", true, "") + original.len;
        const padding: usize = @intCast(@as(isize, @intCast(FRAME_BYTES_MAX - base_len)) - spare);
        const text = try test_repeat(arena, "x", padding);
        const coverage = try patches.finish(arena);
        const details = try coverage.append_to(arena, parent, text, original, true);
        const frame_len = frame_bytes(parent, "codemode", text, true, "") + details.len;
        if (spare < 0) {
            try testing.expectEqual(FRAME_BYTES_MAX + 1, frame_len);
            try testing.expectEqualStrings(original, details);
        } else {
            try testing.expect(frame_len <= FRAME_BYTES_MAX);
            if (spare <= 20) try testing.expectEqualStrings(original, details);
            if (spare == 180) {
                try testing.expect(test_has(details, "\"complete\":false"));
                try testing.expect(!test_has(details, "\"patch\":\"second\""));
            }
            if (spare == 500) try testing.expect(test_has(details, "\"patch\":\"second\""));
        }
        const frame = try test_frame(arena, parent, "codemode", text, details, true, "");
        const decoded = try test_decode(arena, frame);
        try testing.expectEqual(true, (try test_field(decoded, "isError")).bool);
    }
}

// reference: src/agent_core/codemode_retention_test.odin:135
test "codemode retention: nested end replaces oversized details atomically" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const patches: RetainedPatches = .empty;
    const details = try test_repeat(arena, "x", FRAME_BYTES_MAX);
    const frame = try test_nested_frame(arena, "p/1", "write", "ok", details, true, "p");
    try testing.expect(frame.len <= FRAME_BYTES_MAX and frame.len > 0);
    try testing.expectEqual(true, (try test_field(try test_decode(arena, frame), "isError")).bool);
    try testing.expect(test_has(frame, "\"complete\":false"));
    try testing.expect(!test_has(frame, details));
    const text = try test_repeat(arena, "\x01", FRAME_BYTES_MAX);
    try testing.expectEqualStrings("", try test_nested_frame(
        arena,
        "p/1",
        "write",
        text,
        details,
        true,
        "p",
    ));
    try testing.expectEqual(0, patches.omitted);
}

// reference: src/agent_core/codemode_retention_test.odin:151
test "codemode retention: live end size is independent of retained coverage" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const padding = try test_repeat(arena, "x", FRAME_BYTES_MAX);
    const oversize = try test_repeat(arena, "x", PATCH_BYTES_MAX + 1);
    const cases = [_]struct { Tool, []const u8, bool, u16, u32 }{
        .{ .read, "", false, 0, 0 },
        .{ .bash, "", false, 0, 0 },
        .{ .edit, "+failed", true, 0, 0 },
        .{ .write, "", false, 0, 0 },
        .{ .edit, "+retained", false, 1, 0 },
        .{ .write, oversize, false, 0, 1 },
    };
    for (cases) |case| {
        const name, const patch, const failed, const count, const omitted = case;
        var patches: RetainedPatches = .empty;
        try patches.start(arena, 1, name, "{\"path\":\"exact.txt\"}");
        const details = try arena.print("{{\"patch\":{s},\"unrelated\":{s}}}", .{
            try test_quote(arena, patch), try test_quote(arena, padding),
        });
        try patches.end(arena, "p", 1, name, details, failed);
        try testing.expectEqual(count, patches.count);
        try testing.expectEqual(omitted, patches.omitted);
        try testing.expectEqual(0, patches.paths_len);
        const label = @tagName(name);
        const frame = try test_nested_frame(arena, "p/1", label, "result", details, failed, "p");
        try testing.expect(frame.len > 0 and frame.len <= FRAME_BYTES_MAX);
        try testing.expect(!test_has(frame, padding));
        const decoded = try test_decode(arena, frame);
        try testing.expectEqual(failed, (try test_field(decoded, "isError")).bool);
        try testing.expectEqual(omitted, patches.omitted);
        try testing.expectEqualStrings("", try test_nested_frame(
            arena,
            "p/1",
            label,
            padding,
            details,
            failed,
            "p",
        ));
        try testing.expectEqual(omitted, patches.omitted);
        const coverage = try patches.finish(arena);
        const parent = try coverage.append_to(arena, "p", "", "{\"calls\":1,\"ms\":0}", false);
        const envelope = try test_field(try test_decode(arena, parent), "nestedCalls");
        try testing.expectEqual(omitted == 0, (try test_field(envelope, "complete")).bool);
        try testing.expect(test_has(parent, try arena.print("\"omitted\":{d}", .{omitted})));
        const calls = (try test_field(envelope, "calls")).array.items;
        try testing.expectEqual(count, calls.len);
        if (calls.len == 1) {
            const result = try test_field(calls[0], "details");
            try testing.expectEqualStrings(patch, (try test_field(result, "patch")).string);
        }
    }
}

// reference: src/agent_core/codemode_retention_test.odin:192
test "codemode retention: exact envelope byte boundary keeps whole records" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var patches: RetainedPatches = .empty;
    try test_patch(&patches, arena, "p", 1, .edit, "a", "x", false);
    const first = try patches.finish(arena);
    const overhead = (try first.envelope(arena, 1, 0)).len - 1;
    patches = .empty;
    const patch = try test_repeat(arena, "x", PATCH_BYTES_MAX - overhead);
    try test_patch(&patches, arena, "p", 1, .edit, "a", patch, false);
    const exact = try patches.finish(arena);
    try testing.expectEqual(PATCH_BYTES_MAX, (try exact.envelope(arena, 1, 0)).len);
    try test_patch(&patches, arena, "p", 2, .edit, "b", "second", false);
    try testing.expectEqual(1, patches.count);
    const coverage = try patches.finish(arena);
    const details = try coverage.append_to(arena, "p", "", "{\"calls\":2,\"ms\":0}", false);
    const envelope = try test_field(try test_decode(arena, details), "nestedCalls");
    try testing.expectEqual(0, (try test_field(envelope, "calls")).array.items.len);
    try testing.expect(test_has(details, "\"omitted\":2"));
}

// reference: src/agent_core/codemode_retention_test.odin:213
test "codemode retention: end preflight matches exact frame bytes" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const id = "p\"\x01雪";
    const text = "text\n\x00雪";
    const details = "{\"calls\":0,\"ms\":2}";
    const common = "{\"type\":\"tool_execution_end\",\"toolCallId\":";
    const result = ",\"result\":{\"content\":[{\"type\":\"text\"," ++
        "\"text\":\"text\\n\\u0000雪\"}]," ++
        "\"details\":{\"calls\":0,\"ms\":2}},\"isError\":true";
    const expected = common ++ "\"p\\\"\\u0001雪\",\"toolName\":\"codemode\"" ++ result ++ "}";
    try testing.expectEqualStrings(expected, try test_frame(
        arena,
        id,
        "codemode",
        text,
        details,
        true,
        "",
    ));
    const size = frame_bytes(id, "codemode", text, true, "") + details.len;
    try testing.expectEqual(expected.len, size);
    const nested = common ++ "\"p/1\",\"toolName\":\"edit\"" ++ result ++
        ",\"parentToolCallId\":\"p\\\"\\u0001雪\"}";
    try testing.expectEqualStrings(nested, try test_nested_frame(
        arena,
        "p/1",
        "edit",
        text,
        details,
        true,
        id,
    ));
}

// reference: src/agent_core/codemode_retention_test.odin:230
test "codemode retention: combined formats reach the frame boundary" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var patches: RetainedPatches = .empty;
    try test_patch(&patches, arena, "p", 1, .edit, "owned", "+exact", false);
    const text = "quoted\"\n雪";
    const coverage = try patches.finish(arena);
    const envelope = try coverage.envelope(arena, patches.count, patches.omitted);
    const base = "{\"calls\":1,\"padding\":\"\"}";
    const added = ",\"nestedCalls\":".len + envelope.len;
    const fixed_size = frame_bytes("p", "codemode", text, false, "");
    const padding = FRAME_BYTES_MAX - fixed_size - base.len - added;
    const details = try arena.print("{{\"calls\":1,\"padding\":{s}}}", .{
        try test_quote(arena, try test_repeat(arena, "x", padding)),
    });
    const retained = try coverage.append_to(arena, "p", text, details, false);
    const actual = try test_frame(arena, "p", "codemode", text, retained, false, "");
    try testing.expectEqual(FRAME_BYTES_MAX, actual.len);
    const decoded = try test_decode(arena, actual);
    const result = try test_field(decoded, "result");
    const decoded_details = try test_field(result, "details");
    const nested_calls = try test_field(decoded_details, "nestedCalls");
    try testing.expectEqual(1, (try test_field(nested_calls, "calls")).array.items.len);
    try testing.expect(test_has(actual, "\"patch\":\"+exact\""));
    try testing.expectEqualStrings("tool_execution_end", (try test_field(decoded, "type")).string);
}
