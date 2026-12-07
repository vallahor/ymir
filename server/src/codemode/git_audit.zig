//! Classify zero-context Git hunks and changed paths for the audit report.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Bus = @import("../subagent/bus.zig");
const file_helpers = @import("file_helpers.zig");
const languages = @import("../settings/languages.zig");

pub const ITEMS_MAX = 100;
pub const EMPTY_TREE = "4b825dc642cb6eb9a060e54bf8d69288fbee4904";
pub const Hunk = struct { path: []const u8, head: []const u8, text: []const u8 };
pub const Kind = enum { @"whitespace-only", @"comment-only", @"outside-claim" };
pub const Item = struct { path: []const u8, line: u32, kind: Kind };
pub const Report = struct { items: []const Item, total: u32 };
pub const Scope = struct {
    root: []const u8,
    tracked: []const u8,
    untracked: []const u8,
    claims: []const []const u8,
};

pub fn collect(arena: Allocator, hunks: []const Hunk, scope: Scope) Allocator.Error!Report {
    const table = try languages.merge(arena, &.{});
    var items: std.ArrayList(Item) = .empty;
    var total: u32 = 0;
    var first_lines: std.StringHashMapUnmanaged(u32) = .empty;
    var scratch_state: std.heap.ArenaAllocator = .init(arena);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    for (hunks) |*hunk| {
        const path = std.mem.trimEnd(u8, hunk.path, "\t");
        if (path.len == 0) continue;
        const line = first_line(hunk.head);
        if (scope.claims.len > 0) {
            const entry = try first_lines.getOrPut(arena, path);
            if (!entry.found_existing) entry.value_ptr.* = line;
        }
        if (try classify(scratch, &table, path, hunk.text)) |kind| {
            try append(arena, &items, &total, .{ .path = path, .line = line, .kind = kind });
        }
        _ = scratch_state.reset(.retain_capacity);
    }
    if (scope.claims.len > 0) {
        for ([_][]const u8{ scope.tracked, scope.untracked }) |section| {
            var paths = std.mem.tokenizeScalar(u8, section, '\n');
            while (paths.next()) |path| {
                const absolute = try std.fs.path.join(scratch, &.{ scope.root, path });
                if (!covered(scope.claims, absolute)) {
                    try append(arena, &items, &total, .{
                        .path = path,
                        .line = first_lines.get(path) orelse 1,
                        .kind = .@"outside-claim",
                    });
                }
                _ = scratch_state.reset(.retain_capacity);
            }
        }
    }
    return .{ .items = items.items, .total = total };
}

fn append(
    arena: Allocator,
    items: *std.ArrayList(Item),
    total: *u32,
    item: Item,
) Allocator.Error!void {
    if (items.items.len < ITEMS_MAX) try items.append(arena, item);
    total.* += 1;
}

fn covered(claims: []const []const u8, absolute: []const u8) bool {
    for (claims) |pattern| {
        if (Bus.covers(pattern, absolute)) return true;
        const folder = std.mem.trimEnd(u8, pattern, "/");
        if (absolute.len > folder.len and absolute[folder.len] == '/' and
            std.mem.startsWith(u8, absolute, folder)) return true;
    }
    return false;
}

fn first_line(head: []const u8) u32 {
    const at = std.mem.find(u8, head, " +") orelse return 1;
    const rest = head[at + 2 ..];
    const end = std.mem.findAny(u8, rest, ", ") orelse rest.len;
    return @max(1, std.fmt.parseInt(u32, rest[0..end], 10) catch 1);
}

fn classify(
    scratch: Allocator,
    table: *const languages.Table,
    path: []const u8,
    text: []const u8,
) Allocator.Error!?Kind {
    var old: std.ArrayList(u8) = .empty;
    var new: std.ArrayList(u8) = .empty;
    if (!try compare(scratch, text, null, &old, &new)) return null;
    if (std.mem.eql(u8, old.items, new.items)) return .@"whitespace-only";
    const syntax = try file_helpers.comment_of(scratch, table, path);
    if (!syntax.known) return null;
    _ = try compare(scratch, text, syntax, &old, &new);
    return if (std.mem.eql(u8, old.items, new.items)) .@"comment-only" else null;
}

const WHITESPACE = " \t\n\r\x0b\x0c";

fn compare(
    scratch: Allocator,
    text: []const u8,
    syntax: ?file_helpers.Comment,
    old: *std.ArrayList(u8),
    new: *std.ArrayList(u8),
) Allocator.Error!bool {
    old.clearRetainingCapacity();
    new.clearRetainingCapacity();
    var changed = false;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const side = switch (line[0]) {
            '-' => old,
            '+' => new,
            else => continue,
        };
        changed = true;
        const content = if (syntax) |tokens| strip_comment(line[1..], tokens) else line[1..];
        for (content) |byte| {
            if (std.mem.findScalar(u8, WHITESPACE, byte) == null) try side.append(scratch, byte);
        }
    }
    return changed;
}

fn strip_comment(line: []const u8, syntax: file_helpers.Comment) []const u8 {
    const trimmed = std.mem.trim(u8, line, WHITESPACE);
    for (syntax.block) |token| {
        if (token.len == 0) continue;
        if (std.mem.startsWith(u8, trimmed, token) or
            std.mem.eql(u8, trimmed, std.mem.trim(u8, token, WHITESPACE)) or
            (std.mem.eql(u8, token, "-->") and std.mem.endsWith(u8, trimmed, token))) return "";
    }
    if (syntax.line.len == 0) return trimmed;
    if (std.mem.startsWith(u8, trimmed, syntax.line)) return "";
    var offset: usize = 1;
    while (offset < trimmed.len) : (offset += 1) {
        if (trimmed[offset - 1] == ' ' and std.mem.startsWith(u8, trimmed[offset..], syntax.line)) {
            return trimmed[0..offset];
        }
    }
    return trimmed;
}

test "codemode helpers: git audit checks tracked and untracked paths against claims" {
    const t = std.testing;
    var owner: std.heap.ArenaAllocator = .init(t.allocator);
    defer owner.deinit();
    const report = try collect(owner.allocator(), &.{
        .{ .path = "src/a.zig", .head = "@@ -2 +2 @@", .text = "-a\n+ a" },
        .{ .path = "b.zig", .head = "@@ -4 +4 @@", .text = "-// old\n+// new" },
    }, .{
        .root = "/repo",
        .tracked = "src/a.zig\nb.zig\nmode-only\n",
        .untracked = "src/new.zig\nnotes.txt\n",
        .claims = &.{"/repo/src/"},
    });
    try t.expectEqual(5, report.total);
    try t.expectEqual(Kind.@"whitespace-only", report.items[0].kind);
    try t.expectEqual(Kind.@"comment-only", report.items[1].kind);
    try t.expectEqual(Kind.@"outside-claim", report.items[2].kind);
    try t.expectEqual(4, report.items[2].line);
    try t.expectEqualStrings("b.zig", report.items[2].path);
    try t.expectEqualStrings("mode-only", report.items[3].path);
    try t.expectEqualStrings("notes.txt", report.items[4].path);
    try t.expectEqual(1, report.items[4].line);
}
