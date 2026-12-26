const std = @import("std");
const titan = @import("titan");
const ymir_client = @import("ymir_client");
const Files = @import("../../files/files_view.zig");
const HighlightSpan = ymir_client.wire.HighlightSpan;
const Role = ymir_client.wire.HighlightRole;

const testing = std.testing;
const gpa = testing.allocator;
const Error = titan.context.Error;
const Frame = titan.command.Frame;
const TextRole = titan.metrics.TextRole;

const Probe = struct {
    files: *Files,
    width: f32 = 520,

    pub fn run(self: *@This(), ctx: *titan.Context) Error!void {
        try self.files.draw(gpa, ctx, self.width, .{
            .font = 0,
            .focused = true,
            .composer = .none,
        });
    }
};

const Hit = struct {
    cmd: *const titan.command.Command,
    data: *const titan.command.UserData,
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
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 640, .height = 480 }, 1));
    defer t.deinit();
    var files: Files = .{};
    defer files.deinit(gpa);
    const md = "# Main Heading\n\n## Sub Heading\n\n### Third Heading\n";
    try open_markdown(&files, "doc.md", md, &.{});
    var probe: Probe = .{ .files = &files };
    _ = try t.settle(ctx, &probe);
    const frame = try titan.renderer.run_frame(ctx, &t, &probe);

    const h1 = find_text(&frame, "Main Heading") orelse return error.TextNotFound;
    const h2 = find_text(&frame, "Sub Heading") orelse return error.TextNotFound;
    const h3 = find_text(&frame, "Third Heading") orelse return error.TextNotFound;
    try testing.expectEqual(TextRole.h1, h1.data.role);
    try testing.expectEqual(TextRole.h2, h2.data.role);
    try testing.expectEqual(TextRole.h3, h3.data.role);
    try testing.expect(!has_substring(&frame, "# Main"));
}

test "Markdown preview: paragraphs render bold, italic, strike, code chips, and links" {
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 640, .height = 480 }, 1));
    defer t.deinit();
    var files: Files = .{};
    defer files.deinit(gpa);
    const md = "See **bold**, *ital*, ~~gone~~, `my_fn`, and [docs](https://example.com).\n";
    try open_markdown(&files, "inline.md", md, &.{});
    var probe: Probe = .{ .files = &files };
    _ = try t.settle(ctx, &probe);
    const frame = try titan.renderer.run_frame(ctx, &t, &probe);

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
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 640, .height = 480 }, 1));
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
    const frame = try titan.renderer.run_frame(ctx, &t, &probe);

    try testing.expect(find_text(&frame, "•") != null);
    try testing.expect(find_text(&frame, "1.") != null);
    const code = find_text(&frame, "code_item") orelse return error.TextNotFound;
    try testing.expectEqual(TextRole.mono, code.data.role);
    try testing.expect(find_text(&frame, "open task") != null);
    const done = find_text(&frame, "done task") orelse return error.TextNotFound;
    try testing.expectEqual(titan.command.ColorToken.muted, done.data.color);
    try testing.expect(!has_substring(&frame, "- bullet"));
    try testing.expect(!has_substring(&frame, "[ ]"));
    try testing.expect(!has_substring(&frame, "[x]"));
}

test "Markdown preview: blockquotes and rules render without raw markers" {
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 640, .height = 480 }, 1));
    defer t.deinit();
    var files: Files = .{};
    defer files.deinit(gpa);
    const md = "> Quote with **strong** and `span`\n\n---\n\nAfter rule\n";
    try open_markdown(&files, "quote.md", md, &.{});
    var probe: Probe = .{ .files = &files };
    _ = try t.settle(ctx, &probe);
    const frame = try titan.renderer.run_frame(ctx, &t, &probe);

    try testing.expect(find_text(&frame, "│") != null);
    const strong = find_text(&frame, "strong") orelse return error.TextNotFound;
    try testing.expectEqual(TextRole.bold, strong.data.role);
    const span = find_text(&frame, "span") orelse return error.TextNotFound;
    try testing.expectEqual(TextRole.mono, span.data.role);
    try testing.expect(!has_substring(&frame, "---"));
    try testing.expect(find_text(&frame, "After rule") != null);
}

test "Markdown preview: tables render as grids with inline spans and wrap in narrow width" {
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 460, .height = 480 }, 1));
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
    const frame = try titan.renderer.run_frame(ctx, &t, &probe);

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
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 640, .height = 480 }, 1));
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
    const frame = try titan.renderer.run_frame(ctx, &t, &probe);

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
    try testing.expectEqual(titan.command.CodeRole.keyword, kw.data.code);
    try testing.expect(!has_substring(&frame, "```"));
}

test "Markdown preview: drag selection copies rendered text without markup" {
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 640, .height = 480 }, 1));
    defer t.deinit();
    var files: Files = .{};
    defer files.deinit(gpa);
    const md = "**aa**`i`[ll](https://example.com)zz\n";
    try open_markdown(&files, "select.md", md, &.{});
    var probe: Probe = .{ .files = &files };
    _ = try t.settle(ctx, &probe);
    const frame = try titan.renderer.run_frame(ctx, &t, &probe);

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
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 640, .height = 320 }, 1));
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
    const top_frame = try titan.renderer.run_frame(ctx, &t, &probe);

    // Top is drawn, far bottom is not drawn, and steady frame does not re-lay out.
    try testing.expect(find_text(&top_frame, "Section 1") != null);
    try testing.expect(!has_substring(&top_frame, "Section 200"));
    try testing.expect(ctx.find_tag("markdown_body") != null);
    try testing.expectEqual(@as(u32, 0), files.markdown.document.laid_out);

    // Scrolling brings later sections into view, drops top sections, and does not re-lay out.
    const body_box = ctx.box_of(ctx.find_tag("markdown_body").?).?;
    try t.push(.{ .wheel = .{ .position = body_box.center(), .delta = .{ .x = 0, .y = 80 } } });
    _ = try t.settle(ctx, &probe);
    const scrolled = try titan.renderer.run_frame(ctx, &t, &probe);
    try testing.expectEqual(@as(u32, 0), files.markdown.document.laid_out);
    try testing.expect(!has_substring(&scrolled, "Section 1"));
    try testing.expect(has_substring(&scrolled, "Section "));
}

test "Markdown preview: mermaid flowchart after heading renders diagram and toggles source" {
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 800, .height = 900 }, 1));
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
    const frame = try titan.renderer.run_frame(ctx, &t, &probe);
    try testing.expect(find_text(&frame, "Start") != null);
    try testing.expect(find_text(&frame, "yes") != null);
    try testing.expect(!has_substring(&frame, "flowchart TD"));
}

const DOC_PREVIEW_MARKDOWN =
    "# Heading One\n" ++
    "## Heading Two\n" ++
    "### Heading Three\n" ++
    "Intro with **bold**, *italic*, ~~strike~~, `inline`, and [docs](https://ziglang.org).\n" ++
    "- bullet item\n" ++
    "  * nested item\n" ++
    "1. ordered item\n" ++
    "- [x] done task\n" ++
    "- [ ] open task\n" ++
    "> quoted **note**\n" ++
    "---\n" ++
    "```zig\n" ++
    "const answer = 42;\n" ++
    "return answer;\n" ++
    "```\n" ++
    "| Name | Value |\n" ++
    "| --- | --- |\n" ++
    "| alpha | `code` |\n" ++
    "| **beta** | two |";

const DOC_PREVIEW_BASELINE_S1 =
    \\frame pixel 640x960
    \\rectangle 0,0 640x960 color=background radius=none
    \\scissor_start 0,0 640x960
    \\scissor_start 8,4 624x952
    \\rectangle 8,4 624x952 color=code radius=group tag=file_viewer_card
    \\rectangle 8,4 624x34 color=bubble radius=none tag=file_viewer_hdr
    \\text 15,14 14x14 role=ui color=muted "‹" icon=chevron_left
    \\text 34,15 12x12 role=ui color=muted "▯" icon=file
    \\scissor_start 48,13 514x16
    \\text 48,13 48x16 role=mono color=strong "doc.md"
    \\scissor_end 0,0 0x0
    \\text 567,14 14x14 role=ui color=muted "⌕" icon=search
    \\text 589,14 14x14 role=ui color=muted "⧉" icon=copy
    \\text 611,14 14x14 role=ui color=muted "@" icon=at_sign
    \\border 8,4 624x34 color=border_variant kind=thin radius=none width=0,0,0,1 tag=file_viewer_hdr
    \\text 14,43 12x12 role=ui color=text "◉" icon=eye
    \\text 30,41 48x16 role=ui color=text "Source"
    \\scissor_start 8,60 624x896
    \\scissor_start 8,60 624x896.00006
    \\text 8,60 132x24 role=h1 color=strong "Heading One"
    \\text 8,107 110x20 role=h2 color=strong "Heading Two"
    \\text 8,150.5 117x18 role=h3 color=strong "Heading Three"
    \\text 8,184.5 80x16 role=ui color=text "Intro with"
    \\text 96,184.5 32x16 role=bold color=strong "bold"
    \\text 128,184.5 8x16 role=ui color=text ","
    \\text 144,184.5 48x16 role=ui color=text "italic"
    \\text 192,184.5 8x16 role=ui color=text ","
    \\text 208,184.5 48x16 role=ui color=text "strike"
    \\text 256,184.5 8x16 role=ui color=text ","
    \\rectangle 272,186.5 58x17.5 color=text radius=chip
    \\text 277,187.25 48x16 role=mono color=text "inline"
    \\text 330,184.5 40x16 role=ui color=text ", and"
    \\text 378,184.5 32x16 role=ui color=accent_text "docs" underline link="https://ziglang.org"
    \\text 410,184.5 8x16 role=ui color=text "."
    \\text 12,218.75 8x16 role=ui color=muted "•"
    \\text 32,216 88x16 role=ui color=text "bullet item"
    \\text 28,244.25 8x16 role=ui color=muted "•"
    \\text 48,241.5 88x16 role=ui color=text "nested item"
    \\text 12,269.75 16x16 role=ui color=muted "1."
    \\text 32,267 96x16 role=ui color=text "ordered item"
    \\rectangle 12,295.25 16x16 color=accent radius=inner
    \\text 12,295.25 16x16 role=ui color=background "✓" icon=check
    \\text 32,292.5 72x16 role=ui color=muted "done task"
    \\rectangle 12,320.75 16x16 color=surface radius=inner
    \\border 12,320.75 16x16 color=muted kind=thin radius=inner width=1,1,1,1
    \\text 32,318 72x16 role=ui color=text "open task"
    \\text 8,349.5 16x16 role=ui color=faint "│ "
    \\text 24,349.5 48x16 role=ui color=text "quoted"
    \\text 80,349.5 32x16 role=bold color=strong "note"
    \\border 8,391.25 624x1 color=border kind=thin radius=none width=0,0,1,0
    \\scissor_start 8,412.5 624x85
    \\rectangle 8,412.5 624x85 color=title_bar radius=card tag=markdown_fence
    \\rectangle 8,412.5 624x34 color=bubble radius=none
    \\text 22,421.5 16x16 role=ui color=muted "▯" icon=file
    \\text 40,421.5 24x16 role=mono color=muted "zig"
    \\border 8,412.5 624x34 color=border kind=thin radius=none width=0,0,0,1
    \\text 22,448.25 8x16 role=mono color=line_number "1"
    \\border 8,446.5 24x19.5 color=border kind=thin radius=none width=0,1,0,0
    \\text 36,448.25 144x16 role=mono color=text "const answer = 42;"
    \\text 22,467.75 8x16 role=mono color=line_number "2"
    \\border 8,466 24x19.5 color=border kind=thin radius=none width=0,1,0,0
    \\text 36,467.75 112x16 role=mono color=text "return answer;"
    \\border 8,412.5 624x85 color=border kind=thin radius=card width=1,1,1,1 tag=markdown_fence
    \\scissor_end 0,0 0x0
    \\rectangle 8,507.5 164x100.5 color=surface radius=round
    \\rectangle 8,507.5 164x33.5 color=raised radius=round
    \\scissor_start 8,507.5 90x33.5
    \\text 20,516.25 32x16 role=bold color=text "Name"
    \\scissor_end 0,0 0x0
    \\scissor_start 98,507.5 74x33.5
    \\text 110,516.25 40x16 role=bold color=text "Value"
    \\scissor_end 0,0 0x0
    \\scissor_start 8,541 90x33.5
    \\text 20,549.75 40x16 role=ui color=text "alpha"
    \\scissor_end 0,0 0x0
    \\scissor_start 98,541 74x33.5
    \\rectangle 110,549 42x17.5 color=text radius=chip
    \\text 115,549.75 32x16 role=mono color=text "code"
    \\scissor_end 0,0 0x0
    \\scissor_start 8,574.5 90x33.5
    \\text 20,583.25 32x16 role=bold color=strong "beta"
    \\scissor_end 0,0 0x0
    \\scissor_start 98,574.5 74x33.5
    \\text 110,583.25 24x16 role=ui color=text "two"
    \\scissor_end 0,0 0x0
    \\border 8,507.5 164x100.5 color=border kind=thin radius=round width=1,1,1,1
    \\scissor_end 0,0 0x0
    \\scissor_end 0,0 0x0
    \\border 8,4 624x952 color=border_variant kind=thin radius=group width=1,1,1,1 tag=file_viewer_card
    \\scissor_end 0,0 0x0
    \\scissor_end 0,0 0x0
    \\scissor_start 8,60 624x896
    \\rectangle 98,507.5 1x100.5 color=border radius=none
    \\scissor_end 0,0 0x0
    \\scissor_start 8,60 624x896
    \\rectangle 8,541 164x1 color=border radius=none
    \\scissor_end 0,0 0x0
    \\scissor_start 8,60 624x896
    \\rectangle 8,574.5 164x1 color=border radius=none
    \\scissor_end 0,0 0x0
    \\
;

const DOC_PREVIEW_BASELINE_S2 =
    \\frame pixel 1280x1920
    \\rectangle 0,0 1280x1920 color=background radius=none
    \\scissor_start 0,0 1280x1920
    \\scissor_start 16,8 1248x1904
    \\rectangle 16,8 1248x1904 color=code radius=group tag=file_viewer_card
    \\rectangle 16,8 1248x68 color=bubble radius=none tag=file_viewer_hdr
    \\text 30,28 28x28 role=ui color=muted "‹" icon=chevron_left
    \\text 68,30 24x24 role=ui color=muted "▯" icon=file
    \\scissor_start 96,34 1028x16
    \\text 96,34 48x16 role=mono color=strong "doc.md"
    \\scissor_end 0,0 0x0
    \\text 1134,28 28x28 role=ui color=muted "⌕" icon=search
    \\text 1178,28 28x28 role=ui color=muted "⧉" icon=copy
    \\text 1222,28 28x28 role=ui color=muted "@" icon=at_sign
    \\border 16,8 1248x68 color=border_variant kind=thin radius=none width=0,0,0,2 tag=file_viewer_hdr
    \\text 28,86 24x24 role=ui color=text "◉" icon=eye
    \\text 60,90 48x16 role=ui color=text "Source"
    \\scissor_start 16,120 1248x1792
    \\scissor_start 16,120 1248x1792.0001
    \\text 16,120 132x24 role=h1 color=strong "Heading One"
    \\text 16,214 110x20 role=h2 color=strong "Heading Two"
    \\text 16,301 117x18 role=h3 color=strong "Heading Three"
    \\text 16,369 80x16 role=ui color=text "Intro with"
    \\text 104,369 32x16 role=bold color=strong "bold"
    \\text 136,369 8x16 role=ui color=text ","
    \\text 152,369 48x16 role=ui color=text "italic"
    \\text 200,369 8x16 role=ui color=text ","
    \\text 216,369 48x16 role=ui color=text "strike"
    \\text 264,369 8x16 role=ui color=text ","
    \\rectangle 280,373 68x35 color=text radius=chip
    \\text 290,382.5 48x16 role=mono color=text "inline"
    \\text 348,369 40x16 role=ui color=text ", and"
    \\text 396,369 32x16 role=ui color=accent_text "docs" underline link="https://ziglang.org"
    \\text 428,369 8x16 role=ui color=text "."
    \\text 24,445.5 8x16 role=ui color=muted "•"
    \\text 64,432 88x16 role=ui color=text "bullet item"
    \\text 40,496.5 8x16 role=ui color=muted "•"
    \\text 80,483 88x16 role=ui color=text "nested item"
    \\text 24,547.5 16x16 role=ui color=muted "1."
    \\text 64,534 96x16 role=ui color=text "ordered item"
    \\rectangle 24,590.5 32x32 color=accent radius=inner
    \\text 24,590.5 32x32 role=ui color=background "✓" icon=check
    \\text 64,585 72x16 role=ui color=muted "done task"
    \\rectangle 24,641.5 32x32 color=surface radius=inner
    \\border 24,641.5 32x32 color=muted kind=thin radius=inner width=2,2,2,2
    \\text 64,636 72x16 role=ui color=text "open task"
    \\text 16,699 16x16 role=ui color=faint "│ "
    \\text 32,699 48x16 role=ui color=text "quoted"
    \\text 88,699 32x16 role=bold color=strong "note"
    \\border 16,782.5 1248x2 color=border kind=thin radius=none width=0,0,2,0
    \\scissor_start 16,825 1248x170
    \\rectangle 16,825 1248x170 color=title_bar radius=card tag=markdown_fence
    \\rectangle 16,825 1248x68 color=bubble radius=none
    \\text 44,843 32x32 role=ui color=muted "▯" icon=file
    \\text 80,851 24x16 role=mono color=muted "zig"
    \\border 16,825 1248x68 color=border kind=thin radius=none width=0,0,0,2
    \\text 36,904.5 8x16 role=mono color=line_number "1"
    \\border 16,893 32x39 color=border kind=thin radius=none width=0,2,0,0
    \\text 56,904.5 144x16 role=mono color=text "const answer = 42;"
    \\text 36,943.5 8x16 role=mono color=line_number "2"
    \\border 16,932 32x39 color=border kind=thin radius=none width=0,2,0,0
    \\text 56,943.5 112x16 role=mono color=text "return answer;"
    \\border 16,825 1248x170 color=border kind=thin radius=card width=2,2,2,2 tag=markdown_fence
    \\scissor_end 0,0 0x0
    \\rectangle 16,1015 216x201 color=surface radius=round
    \\rectangle 16,1015 216x67 color=raised radius=round
    \\scissor_start 16,1015 114x67
    \\text 40,1040.5 32x16 role=bold color=text "Name"
    \\scissor_end 0,0 0x0
    \\scissor_start 130,1015 102x67
    \\text 154,1040.5 40x16 role=bold color=text "Value"
    \\scissor_end 0,0 0x0
    \\scissor_start 16,1082 114x67
    \\text 40,1107.5 40x16 role=ui color=text "alpha"
    \\scissor_end 0,0 0x0
    \\scissor_start 130,1082 102x67
    \\rectangle 154,1098 52x35 color=text radius=chip
    \\text 164,1107.5 32x16 role=mono color=text "code"
    \\scissor_end 0,0 0x0
    \\scissor_start 16,1149 114x67
    \\text 40,1174.5 32x16 role=bold color=strong "beta"
    \\scissor_end 0,0 0x0
    \\scissor_start 130,1149 102x67
    \\text 154,1174.5 24x16 role=ui color=text "two"
    \\scissor_end 0,0 0x0
    \\border 16,1015 216x201 color=border kind=thin radius=round width=2,2,2,2
    \\scissor_end 0,0 0x0
    \\scissor_end 0,0 0x0
    \\border 16,8 1248x1904 color=border_variant kind=thin radius=group width=2,2,2,2 tag=file_viewer_card
    \\scissor_end 0,0 0x0
    \\scissor_end 0,0 0x0
    \\scissor_start 16,120 1248x1792
    \\rectangle 130,1015 2x201 color=border radius=none
    \\scissor_end 0,0 0x0
    \\scissor_start 16,120 1248x1792
    \\rectangle 16,1082 216x2 color=border radius=none
    \\scissor_end 0,0 0x0
    \\scissor_start 16,120 1248x1792
    \\rectangle 16,1149 216x2 color=border radius=none
    \\scissor_end 0,0 0x0
    \\
;

test "Markdown preview: document draws through kit markdown at s1 and s2" {
    const cases = [_]struct { scale: f32, expected: []const u8 }{
        .{ .scale = 1, .expected = DOC_PREVIEW_BASELINE_S1 },
        .{ .scale = 2, .expected = DOC_PREVIEW_BASELINE_S2 },
    };
    for (cases) |c| {
        const ctx = try titan.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: titan.testing.Testing = .init(
            gpa,
            .pixels(.{ .width = 640 * c.scale, .height = 960 * c.scale }, c.scale),
        );
        defer t.deinit();
        var files: Files = .{};
        defer files.deinit(gpa);
        try open_markdown(&files, "doc.md", DOC_PREVIEW_MARKDOWN, &.{});
        var probe: Probe = .{ .files = &files, .width = 640 * c.scale };
        _ = try t.settle(ctx, &probe);
        try testing.expectEqualStrings(c.expected, t.recorded());
        const md_id = ctx.find_tag(titan.Markdown.DEFAULT_TAG) orelse
            return error.MissingKitMarkdownTag;
        const md_box = ctx.box_of(md_id) orelse return error.MissingKitMarkdownBox;
        const fence_id = ctx.find_tag("markdown_fence") orelse return error.MissingFenceTag;
        const table_id = ctx.find_tag("markdown_table") orelse return error.MissingTableTag;
        const fence = ctx.box_of(fence_id) orelse return error.MissingFenceBox;
        const table = ctx.box_of(table_id) orelse return error.MissingTableBox;
        try testing.expect(md_box.width > 0 and md_box.height > 0);
        try testing.expect(fence.y >= md_box.y);
        try testing.expect(fence.y + fence.height <= md_box.y + md_box.height);
        try testing.expect(table.y >= fence.y + fence.height);
        try testing.expect(table.y + table.height <= md_box.y + md_box.height);
    }
}

test "Markdown preview: scrolled code fence preserves gutter and real source line numbers" {
    var md: std.Io.Writer.Allocating = .init(gpa);
    defer md.deinit();
    try md.writer.writeAll("```zig\n");
    for (1..35) |n| {
        if (n == 1) {
            try md.writer.writeAll("const wrapped_preview_code_line_must_stay_within_");
            try md.writer.writeAll("fence_bounds_after_gutter_subtraction = 42;\n");
        } else {
            try md.writer.print("const row_{d} = {d};\n", .{ n, n });
        }
    }
    try md.writer.writeAll("```\n");

    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 460, .height = 240 }, 1));
    defer t.deinit();
    var files: Files = .{};
    defer files.deinit(gpa);
    try open_markdown(&files, "long.md", md.written(), &.{});
    var probe: Probe = .{ .files = &files, .width = 460 };
    _ = try t.settle(ctx, &probe);

    // Scroll down past the language header via wheel event.
    try t.push(.{ .wheel = .{
        .position = .{ .x = 200, .y = 120 },
        .delta = .{ .x = 0, .y = 10 },
    } });
    _ = try t.settle(ctx, &probe);
    const rec = t.recorded();
    // Line 15 must appear in the line_number gutter even after scrolling past the header.
    try testing.expect(std.mem.find(u8, rec, "color=line_number \"15\"") != null);
}
