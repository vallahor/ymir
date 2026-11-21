//! docs/configuration.md lists every setting. Its table is rendered from `table.SETTINGS`, and
//! a test compares the file with the rendering, so the two cannot drift.

const std = @import("std");
const table = @import("table.zig");

/// The lines around the rendered table in docs/configuration.md.
pub const TABLE_START = "<!-- settings table: rendered from server/src/settings/table.zig -->\n";
pub const TABLE_END = "<!-- end of settings table -->\n";

/// Writes the settings table as Markdown: one row per setting, in table order.
pub fn render(w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.writeAll("| Name | Value | Default | Layers | Effect |\n");
    try w.writeAll("|---|---|---|---|---|\n");
    inline for (table.SETTINGS) |setting| {
        try w.print("| `{s}` | {s} | ", .{ setting.name, comptime setting.expect() });
        if (setting.default.len > 0) {
            try w.print("`{s}`", .{setting.default});
        } else try w.writeAll("none");
        try w.writeAll(" | ");
        var first = true;
        for ([_]table.Layer{ .global, .project_shared, .project, .session }) |layer| {
            if (!setting.layers.contains(layer)) continue;
            if (!first) try w.writeAll(", ");
            try w.writeAll(layer.name());
            first = false;
        }
        try w.print(" | {s} |\n", .{setting.effect});
    }
}

/// The table part of a doc text: the text between the start and end lines.
pub fn table_part(doc: []const u8) ?[]const u8 {
    const start = std.mem.find(u8, doc, TABLE_START) orelse return null;
    const body = start + TABLE_START.len;
    const end = std.mem.findPos(u8, doc, body, TABLE_END) orelse return null;
    return doc[body..end];
}

const testing = std.testing;

test "settings doc: docs/configuration.md matches the table" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try render(&out.writer);
    const doc = @embedFile("configuration_doc");
    const part = table_part(doc) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings(out.written(), part);
    // Every removed key is named in the doc.
    for (table.REMOVED) |name| try testing.expect(std.mem.find(u8, doc, name) != null);
}
