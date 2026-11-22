//! Run the server's two item highlight paths without starting a host or a provider.
//! Stage in server/src of the pinned export (see README). The only output is JSON on stdout.
const std = @import("std");
const highlight = @import("syntax/highlight.zig");
const protocol = @import("wire/protocol.zig");
const Allocator = std.mem.Allocator;
const Span = protocol.HighlightSpan;
const SNAPSHOT_SHA256 = "4dfce8a25deca38bf21313fca11534ea1fb1466174bfffd1dab1cb4fede2c964";

const Input = struct {
    snapshot: struct {
        items: []const struct {
            id: []const u8,
            data: struct {
                text: ?[]const u8 = null,
            },
        },
    },
    diff: struct { files: []const struct { path: []const u8, patch: []const u8 } },
};
const Item = struct { id: []const u8, field: []const u8, spans: []const Span };
const File = struct { path: []const u8, spans: []const Span };
const Status = enum { unknown, known };

// The production API omits a field without highlights. Preserve every triple unchanged.
fn field_spans(
    fields: []const protocol.Highlight,
    field: protocol.HighlightField,
    size: usize,
) ![]const Span {
    if (fields.len == 0) return &.{};
    if (fields.len != 1 or fields[0].field != field or fields[0].index != 0)
        return error.UnexpectedField;
    var end: u64 = 0;
    for (fields[0].spans) |s| {
        if (s[0] < end or s[1] == 0 or
            s[2] >= @typeInfo(protocol.HighlightRole).@"enum".field_names.len)
            return error.InvalidWireSpan;
        end = @as(u64, s[0]) + s[1];
        if (end > size) return error.InvalidWireSpan;
    }
    return fields[0].spans;
}

fn patch_spans(
    h: *highlight.Highlighter,
    arena: Allocator,
    path: []const u8,
    patch: []const u8,
) ![]const Span {
    const args = try std.json.Stringify.valueAlloc(arena, .{ .path = path }, .{});
    const details = try std.json.Stringify.valueAlloc(arena, .{ .patch = patch }, .{});
    const fields = try highlight.tool_highlights(
        h,
        arena,
        .{ .tool = "edit", .args = args, .details = details },
    );
    return field_spans(fields, .@"result.patch", patch.len);
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) return error.ExpectedSnapshotPathAndStatus;
    const expected = std.meta.stringToEnum(Status, args[2]) orelse return error.InvalidStatus;
    const raw = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(1 << 20));
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    if (!std.mem.eql(u8, &hex, SNAPSHOT_SHA256)) return error.NotFrozenSnapshot;
    const input = try std.json.parseFromSliceLeaky(
        Input,
        arena,
        raw,
        .{ .ignore_unknown_fields = true },
    );
    var h = highlight.Highlighter.init(init.gpa, init.io, null);
    defer h.deinit();
    const text = for (input.snapshot.items) |row| {
        if (std.mem.eql(u8, row.id, "a2")) break row.data.text orelse return error.MissingText;
    } else return error.MissingMessage;
    const fields = try highlight.message_highlights(&h, arena, text);
    const item: Item = .{
        .id = "a2",
        .field = "text",
        .spans = try field_spans(fields, .text, text.len),
    };
    var files: [2]File = undefined;
    if (input.diff.files.len != files.len) return error.WrongFiles;
    for (&files, input.diff.files) |*dest, file| {
        dest.* = .{ .path = file.path, .spans = try patch_spans(&h, arena, file.path, file.patch) };
    }
    if (files[1].spans.len != 0) return error.UnexpectedNotesHighlight;
    if ((item.spans.len == 0) != (files[0].spans.len == 0)) return error.IncompleteOdinHighlight;
    const status: Status = if (item.spans.len == 0) .unknown else .known;
    if (status != expected) return error.GrammarStatusMismatch;
    const out = .{
        .version = @as(u32, 1),
        .snapshot_sha256 = @as([]const u8, &hex),
        .odin = @tagName(status),
        .items = [1]Item{item},
        .files = files,
    };
    var buffer: [8192]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    try stdout.interface.print("{f}\n", .{std.json.fmt(out, .{})});
    try stdout.interface.flush();
}
