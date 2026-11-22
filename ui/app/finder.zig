//! The `@` file popup: while the composer's text ends with `@` and a word, the project's files
//! for that word (`x-ymir/files/find`) show over the composer. Up and Down move; Tab or Enter
//! puts the path in the text; Escape closes the popup for this word.

const std = @import("std");
const ymui = @import("ymui");
const ymir_client = @import("ymir_client");

const Allocator = std.mem.Allocator;
const Context = ymui.Context;
const Error = ymui.context.Error;

/// The server takes a query of at most 256 bytes.
pub const QUERY_BYTES_MAX = 256;
/// The paths one search asks for.
pub const PATHS_MAX = 8;
/// A longer path is not kept.
pub const PATH_BYTES_MAX = 1024;

pub const Span = struct {
    start: u32 = 0,
    len: u32 = 0,
};

pub const Finder = struct {
    /// The word after `@` that the paths are for.
    query_bytes: [QUERY_BYTES_MAX]u8 = undefined,
    query_len: u16 = 0,
    /// The text ends with `@` and a word.
    active: bool = false,
    /// The server was asked for the paths of the query.
    asked: bool = false,
    /// Escape closed the popup for this query.
    dismissed: bool = false,
    cursor: u32 = 0,
    paths: std.ArrayList(Span) = .empty,
    store: std.ArrayList(u8) = .empty,

    pub fn deinit(finder: *Finder, gpa: Allocator) void {
        finder.paths.deinit(gpa);
        finder.store.deinit(gpa);
        finder.* = undefined;
    }

    pub fn query(finder: *const Finder) []const u8 {
        return finder.query_bytes[0..finder.query_len];
    }

    pub fn path_count(finder: *const Finder) u32 {
        return @intCast(finder.paths.items.len);
    }

    pub fn path(finder: *const Finder, index: u32) []const u8 {
        const span = finder.paths.items[index];
        return finder.store.items[span.start..][0..span.len];
    }

    /// The popup shows: a word, paths for it, and no Escape.
    pub fn visible(finder: *const Finder) bool {
        return finder.active and !finder.dismissed and finder.paths.items.len > 0;
    }

    /// Follows the composer's text. True when the server must be asked for a new word.
    pub fn follow(finder: *Finder, text: []const u8) bool {
        const word = at_word(text) orelse {
            finder.active = false;
            return false;
        };
        if (!finder.active or !std.mem.eql(u8, word, finder.query())) {
            @memcpy(finder.query_bytes[0..word.len], word);
            finder.query_len = @intCast(word.len);
            finder.active = true;
            finder.asked = false;
            finder.dismissed = false;
            finder.cursor = 0;
            finder.paths.clearRetainingCapacity();
            finder.store.clearRetainingCapacity();
        }
        return !finder.asked;
    }

    /// Keeps the paths of a search, best first.
    pub fn set_paths(
        finder: *Finder,
        gpa: Allocator,
        paths: []const []const u8,
    ) Allocator.Error!void {
        finder.paths.clearRetainingCapacity();
        finder.store.clearRetainingCapacity();
        finder.cursor = 0;
        for (paths[0..@min(paths.len, PATHS_MAX)]) |item| {
            if (item.len > PATH_BYTES_MAX) continue;
            try finder.paths.ensureUnusedCapacity(gpa, 1);
            try finder.store.ensureUnusedCapacity(gpa, item.len);
            const start: u32 = @intCast(finder.store.items.len);
            finder.store.appendSliceAssumeCapacity(item);
            finder.paths.appendAssumeCapacity(.{ .start = start, .len = @intCast(item.len) });
        }
    }

    /// The popup's keys, before the composer sees them. Returns the path that Tab or Enter
    /// chose.
    pub fn take_keys(finder: *Finder, ctx: *Context) ?[]const u8 {
        if (!finder.visible()) return null;
        var chosen: ?[]const u8 = null;
        for (ctx.frame_events()) |*event| {
            if (event.handled) continue;
            const key = switch (event.data) {
                .key => |key| key,
                else => continue,
            };
            if (!key.mods.is_none()) continue;
            switch (key.code) {
                .up => finder.cursor -|= 1,
                .down => finder.cursor = @min(finder.cursor + 1, finder.path_count() - 1),
                .escape => finder.dismissed = true,
                .tab, .enter => {
                    const index = @min(finder.cursor, finder.path_count() - 1);
                    if (chosen == null) chosen = finder.path(index);
                },
                else => continue,
            }
            ctx.handle(event, @src());
            if (!finder.visible()) break;
        }
        return chosen;
    }

    /// The lines of the popup in the frame flow (the inline style): the paths and the border.
    pub fn frame_lines(finder: *const Finder) u16 {
        return @intCast(finder.paths.items.len + 2);
    }

    pub fn draw(finder: *const Finder, ctx: *Context) Error!void {
        const line = ctx.metrics.line;
        _ = try ymui.column_begin(ctx, @src(), .{ .tag = "finder_body" });
        for (0..finder.paths.items.len) |index_usize| {
            const index: u32 = @intCast(index_usize);
            const selected = index == finder.cursor;
            _ = try ymui.row_begin(ctx, @src(), .{
                .key = .{ .number = index },
                .tag = if (selected) "finder_selected" else "",
                .height = .{ .fixed = line },
                .fill = if (selected) .selection else .none,
            });
            _ = try ymui.label(ctx, @src(), finder.path(index), .{
                .color = if (selected) .strong else .text,
                .wrap = .none,
            });
            ymui.row_end(ctx);
        }
        ymui.column_end(ctx);
    }
};

/// The word after the last `@` when the text ends with it: the `@` starts the text or follows a
/// space, and no space follows it. Null: no such word.
pub fn at_word(text: []const u8) ?[]const u8 {
    const at = std.mem.findScalarLast(u8, text, '@') orelse return null;
    if (at > 0 and !std.ascii.isWhitespace(text[at - 1])) return null;
    const word = text[at + 1 ..];
    if (word.len > QUERY_BYTES_MAX) return null;
    for (word) |byte| {
        if (std.ascii.isWhitespace(byte)) return null;
    }
    return word;
}

const testing = std.testing;

test "finder: the word after @ at the end of the text; a pick puts the path" {
    try testing.expectEqualStrings("src/ma", at_word("look at @src/ma").?);
    try testing.expectEqualStrings("", at_word("@").?);
    try testing.expectEqual(null, at_word("mail@host"));
    try testing.expectEqual(null, at_word("@src done"));

    const gpa = testing.allocator;
    var finder: Finder = .{};
    defer finder.deinit(gpa);
    try testing.expect(finder.follow("see @ma"));
    finder.asked = true;
    try testing.expect(!finder.follow("see @ma"));
    try finder.set_paths(gpa, &.{ "main.zig", "make.lua" });
    try testing.expect(finder.visible());
    try testing.expect(finder.follow("see @mak"));
    try testing.expect(!finder.visible());
    try testing.expect(!finder.follow("see @mak "));
    try testing.expect(!finder.active);
}
