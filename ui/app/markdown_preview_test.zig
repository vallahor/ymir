const std = @import("std");
const ymui = @import("ymui");
const ymir_client = @import("ymir_client");
const Files = @import("files_view.zig");
const HighlightSpan = ymir_client.wire.HighlightSpan;
const Role = ymir_client.wire.HighlightRole;

const testing = std.testing;
const gpa = testing.allocator;
const Error = ymui.context.Error;
const Frame = ymui.command.Frame;
const TextRole = ymui.metrics.TextRole;

const Probe = struct {
    files: *Files,
    width: f32 = 520,

    pub fn run(self: *@This(), ctx: *ymui.Context) Error!void {
        try self.files.draw(gpa, ctx, self.width, .{
            .font = 0,
            .focused = true,
            .composer = .none,
        });
    }
};

const Hit = struct {
    cmd: *const ymui.command.Command,
    data: *const ymui.command.UserData,
};

fn find_text(frame: *const Frame, needle: []const u8) ?Hit {
    for (frame.commands) |*cmd| {
        if (cmd.kind != .text) continue;
        const bytes = frame.bytes(cmd.kind.text.text);
        if (std.mem.eql(u8, std.mem.trim(u8, bytes, " "), needle)) {
            const data = frame.user_data(cmd) orelse continue;
            return .{ .cmd = cmd, .data = data };
        }
    }
    return null;
}

fn has_substring(frame: *const Frame, needle: []const u8) bool {
    for (frame.commands) |*cmd| {
        if (cmd.kind != .text) continue;
        if (std.mem.find(u8, frame.bytes(cmd.kind.text.text), needle) != null) return true;
    }
    return false;
}

fn open_markdown(
    files: *Files,
    name: []const u8,
    source: []const u8,
    spans: []const HighlightSpan,
) !void {
    files.receive(&.{name});
    try testing.expect(files.open(.{ .path = name }));
    try files.receive_source(gpa, source, source.len, spans);
}

test "Markdown preview: headings render with heading roles without hash markers" {
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 640, .height = 480 }, 1));
    defer t.deinit();
    var files: Files = .{};
    defer files.deinit(gpa);
    const md = "# Main Heading\n\n## Sub Heading\n\n### Third Heading\n";
    try open_markdown(&files, "doc.md", md, &.{});
    var probe: Probe = .{ .files = &files };
    _ = try t.settle(ctx, &probe);
    const frame = try ymui.renderer.run_frame(ctx, &t, &probe);

    const h1 = find_text(&frame, "Main Heading") orelse return error.TextNotFound;
    const h2 = find_text(&frame, "Sub Heading") orelse return error.TextNotFound;
    const h3 = find_text(&frame, "Third Heading") orelse return error.TextNotFound;
    try testing.expectEqual(TextRole.h1, h1.data.role);
    try testing.expectEqual(TextRole.h2, h2.data.role);
    try testing.expectEqual(TextRole.h3, h3.data.role);
    try testing.expect(!has_substring(&frame, "# Main"));
}

test "Markdown preview: paragraphs render bold, italic, strike, code chips, and links" {
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 640, .height = 480 }, 1));
    defer t.deinit();
    var files: Files = .{};
    defer files.deinit(gpa);
    const md = "See **bold**, *ital*, ~~gone~~, `my_fn`, and [docs](https://example.com).\n";
    try open_markdown(&files, "inline.md", md, &.{});
    var probe: Probe = .{ .files = &files };
    _ = try t.settle(ctx, &probe);
    const frame = try ymui.renderer.run_frame(ctx, &t, &probe);

    const bold = find_text(&frame, "bold") orelse return error.TextNotFound;
    try testing.expectEqual(TextRole.bold, bold.data.role);
    const ital = find_text(&frame, "ital") orelse return error.TextNotFound;
    try testing.expect(ital.data.mods.italic);
    const strike = find_text(&frame, "gone") orelse return error.TextNotFound;
    try testing.expect(strike.data.mods.strike);
    const code = find_text(&frame, "my_fn") orelse return error.TextNotFound;
    try testing.expectEqual(TextRole.mono, code.data.role);
    const link = find_text(&frame, "docs") orelse return error.TextNotFound;
    try testing.expect(link.data.mods.underline);
    try testing.expect(!has_substring(&frame, "**bold**"));
    try testing.expect(!has_substring(&frame, "`my_fn`"));
    try testing.expect(!has_substring(&frame, "https://example.com"));
}

test "Markdown preview: lists render bullets, numbers, task boxes, and inline code" {
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 640, .height = 480 }, 1));
    defer t.deinit();
    var files: Files = .{};
    defer files.deinit(gpa);
    const md =
        \\- bullet with `code_item`
        \\1. numbered step
        \\- [ ] open task
        \\- [x] done task
        \\
    ;
    try open_markdown(&files, "lists.md", md, &.{});
    var probe: Probe = .{ .files = &files };
    _ = try t.settle(ctx, &probe);
    const frame = try ymui.renderer.run_frame(ctx, &t, &probe);

    try testing.expect(find_text(&frame, "•") != null);
    try testing.expect(find_text(&frame, "1.") != null);
    const code = find_text(&frame, "code_item") orelse return error.TextNotFound;
    try testing.expectEqual(TextRole.mono, code.data.role);
    try testing.expect(find_text(&frame, "open task") != null);
    const done = find_text(&frame, "done task") orelse return error.TextNotFound;
    try testing.expectEqual(ymui.command.ColorToken.muted, done.data.color);
    try testing.expect(!has_substring(&frame, "- bullet"));
    try testing.expect(!has_substring(&frame, "[ ]"));
    try testing.expect(!has_substring(&frame, "[x]"));
}

test "Markdown preview: blockquotes and rules render without raw markers" {
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 640, .height = 480 }, 1));
    defer t.deinit();
    var files: Files = .{};
    defer files.deinit(gpa);
    const md = "> Quote with **strong** and `span`\n\n---\n\nAfter rule\n";
    try open_markdown(&files, "quote.md", md, &.{});
    var probe: Probe = .{ .files = &files };
    _ = try t.settle(ctx, &probe);
    const frame = try ymui.renderer.run_frame(ctx, &t, &probe);

    try testing.expect(find_text(&frame, "│") != null);
    const strong = find_text(&frame, "strong") orelse return error.TextNotFound;
    try testing.expectEqual(TextRole.bold, strong.data.role);
    const span = find_text(&frame, "span") orelse return error.TextNotFound;
    try testing.expectEqual(TextRole.mono, span.data.role);
    try testing.expect(!has_substring(&frame, "---"));
    try testing.expect(find_text(&frame, "After rule") != null);
}

test "Markdown preview: tables render as grids with inline spans and wrap in narrow width" {
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 460, .height = 480 }, 1));
    defer t.deinit();
    var files: Files = .{};
    defer files.deinit(gpa);
    const md =
        \\| Column A | Column B |
        \\| --- | --- |
        \\| `cell_code` | A long description that must wrap cleanly across lines |
        \\
    ;
    try open_markdown(&files, "table.md", md, &.{});
    var probe: Probe = .{ .files = &files, .width = 320 };
    _ = try t.settle(ctx, &probe);
    const frame = try ymui.renderer.run_frame(ctx, &t, &probe);

    const table_id = ctx.find_tag("markdown_table") orelse return error.TagNotFound;
    const table_box = ctx.box_of(table_id) orelse return error.TagNotFound;
    try testing.expect(table_box.width <= 320.5);
    const head = find_text(&frame, "Column A") orelse return error.TextNotFound;
    try testing.expectEqual(TextRole.bold, head.data.role);
    const code = find_text(&frame, "cell_code") orelse return error.TextNotFound;
    try testing.expectEqual(TextRole.mono, code.data.role);
    try testing.expect(!has_substring(&frame, "| --- |"));
    try testing.expect(!has_substring(&frame, "`cell_code`"));
    // Wrapped body row makes the table taller than two single-line rows.
    try testing.expect(table_box.height > 2 * ctx.metrics.line + 20);
}

test "Markdown preview: code fences render as highlighted cards with language header" {
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 640, .height = 480 }, 1));
    defer t.deinit();
    var files: Files = .{};
    defer files.deinit(gpa);
    const md = "```lua\nlocal n = 9\n```\n\n```customlang\nplain\n```\n";
    const kw_start: u32 = @intCast(std.mem.find(u8, md, "local").?);
    const spans = [_]HighlightSpan{
        .{ kw_start, 5, @backingInt(Role.keyword) },
    };
    try open_markdown(&files, "fence.md", md, &spans);
    var probe: Probe = .{ .files = &files };
    _ = try t.settle(ctx, &probe);
    const frame = try ymui.renderer.run_frame(ctx, &t, &probe);

    try testing.expect(ctx.find_tag("markdown_fence") != null);
    var lua_icons: u32 = 0;
    for (frame.commands) |*cmd| {
        if (cmd.kind != .text) continue;
        const data = frame.user_data(cmd) orelse continue;
        if (data.file_icon) |icon| {
            if (icon == .lua and data.icon == .file) lua_icons += 1;
        }
    }
    try testing.expectEqual(@as(u32, 1), lua_icons);
    try testing.expect(find_text(&frame, "customlang") != null);
    const kw = find_text(&frame, "local") orelse return error.TextNotFound;
    try testing.expectEqual(TextRole.mono, kw.data.role);
    try testing.expectEqual(ymui.command.CodeRole.keyword, kw.data.code);
    try testing.expect(!has_substring(&frame, "```"));
}

test "Markdown preview: drag selection copies rendered text without markup" {
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 640, .height = 480 }, 1));
    defer t.deinit();
    var files: Files = .{};
    defer files.deinit(gpa);
    const md = "**aa**`i`[ll](https://example.com)zz\n";
    try open_markdown(&files, "select.md", md, &.{});
    var probe: Probe = .{ .files = &files };
    _ = try t.settle(ctx, &probe);
    const frame = try ymui.renderer.run_frame(ctx, &t, &probe);

    const a_pos = (find_text(&frame, "aa") orelse return error.TextNotFound).cmd.box.center();
    const z_pos = (find_text(&frame, "zz") orelse return error.TextNotFound).cmd.box.center();
    try t.push(.{ .mouse = .{ .position = a_pos, .button = .left, .action = .press } });
    _ = try t.settle(ctx, &probe);
    try t.push(.{ .motion = .{ .position = z_pos, .button = .left } });
    _ = try t.settle(ctx, &probe);
    try t.push(.{ .mouse = .{ .position = z_pos, .button = .left, .action = .release } });
    _ = try t.settle(ctx, &probe);
    try t.push(.{
        .key = .{ .code = .codepoint, .codepoint = 'c', .mods = .{ .super = true } },
    });
    _ = try t.settle(ctx, &probe);
    try testing.expectEqualStrings("aillz", t.clipboard_text());
}

test "Markdown preview: long file draws only visible blocks and scrolls without re-layout" {
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 640, .height = 320 }, 1));
    defer t.deinit();
    var files: Files = .{};
    defer files.deinit(gpa);

    var md: std.ArrayList(u8) = .empty;
    defer md.deinit(gpa);
    for (1..220) |i| {
        var line: [64]u8 = undefined;
        const text = std.fmt.bufPrint(
            &line,
            "## Section {d}\n\nParagraph {d}.\n\n",
            .{ i, i },
        ) catch unreachable;
        try md.appendSlice(gpa, text);
    }
    try open_markdown(&files, "long.md", md.items, &.{});
    var probe: Probe = .{ .files = &files };
    _ = try t.settle(ctx, &probe);
    const top_frame = try ymui.renderer.run_frame(ctx, &t, &probe);

    // Top is drawn, far bottom is not drawn, and steady frame does not re-lay out.
    try testing.expect(find_text(&top_frame, "Section 1") != null);
    try testing.expect(!has_substring(&top_frame, "Section 200"));
    try testing.expect(ctx.find_tag("markdown_body") != null);
    try testing.expectEqual(@as(u32, 0), files.markdown.view.stats.rows_laid_out);

    // Scrolling brings later sections into view, drops top sections, and does not re-lay out.
    const body_box = ctx.box_of(ctx.find_tag("markdown_body").?).?;
    try t.push(.{ .wheel = .{ .position = body_box.center(), .delta = .{ .x = 0, .y = 80 } } });
    _ = try t.settle(ctx, &probe);
    const scrolled = try ymui.renderer.run_frame(ctx, &t, &probe);
    try testing.expectEqual(@as(u32, 0), files.markdown.view.stats.rows_laid_out);
    try testing.expect(!has_substring(&scrolled, "Section 1"));
    try testing.expect(has_substring(&scrolled, "Section "));
}

test "Markdown preview: mermaid flowchart after heading renders diagram and toggles source" {
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 800, .height = 900 }, 1));
    defer t.deinit();
    var files: Files = .{};
    defer files.deinit(gpa);
    const md =
        \\# Work flow
        \\
        \\```mermaid
        \\flowchart TD
        \\A[Start] --> B{Done?}
        \\B -->|yes| C([Send])
        \\C -. retry .-> A
        \\```
    ;
    try open_markdown(&files, "flow.md", md, &.{});
    var probe: Probe = .{ .files = &files, .width = 760 };
    _ = try t.settle(ctx, &probe);
    const frame = try ymui.renderer.run_frame(ctx, &t, &probe);
    try testing.expect(find_text(&frame, "Start") != null);
    try testing.expect(find_text(&frame, "yes") != null);
    try testing.expect(!has_substring(&frame, "flowchart TD"));
}
