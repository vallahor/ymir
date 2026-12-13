//! The cell buffer and the diff: the width rules, the wide-cell rules, golden ANSI bytes, and
//! the terminal model test. That test feeds our bytes to the libghostty-vt Terminal and
//! compares its grid (codepoints, width, style, link per cell) with the back buffer.

const std = @import("std");
const vt = @import("ghostty-vt");
const cells = @import("cells.zig");
const diff = @import("diff.zig");

const Buffer = cells.Buffer;
const Style = cells.Style;
const Color = cells.Color;
const Depth = diff.Depth;
const WidthMethod = cells.WidthMethod;
const gpa = std.testing.allocator;
const expectEqual = std.testing.expectEqual;

fn segment(text: []const u8, method: WidthMethod, out: [][]const u8, widths: []u2, storage: []cells.Grapheme) !usize {
    var segmenter: cells.Segmenter = .{ .text = text, .method = method };
    var count: usize = 0;
    while (segmenter.next()) |grapheme| {
        try std.testing.expect(count < out.len);
        storage[count] = grapheme;
        out[count] = storage[count].slice();
        widths[count] = grapheme.width;
        count += 1;
    }
    return count;
}

fn expect_graphemes(text: []const u8, method: WidthMethod, expected: []const []const u8, expected_widths: []const u2) !void {
    var out: [8][]const u8 = undefined;
    var widths: [8]u2 = undefined;
    var storage: [8]cells.Grapheme = undefined;
    const count = try segment(text, method, &out, &widths, &storage);
    try expectEqual(expected.len, count);
    for (expected, expected_widths, 0..) |bytes, width, index| {
        try std.testing.expectEqualStrings(bytes, out[index]);
        try expectEqual(width, widths[index]);
    }
}

test "tui cells: width classifies ASCII, wide, emoji, VS16, flags, controls and bad UTF-8" {
    const family = "\u{1f469}\u{200d}\u{1f4bb}";
    const heart = "\u{2764}\u{fe0f}";
    const flag = "\u{1f1ef}\u{1f1f5}";
    const keycap = "1\u{fe0f}\u{20e3}";
    const thumb = "\u{1f44d}\u{1f3fd}";
    const england = "\u{1f3f4}\u{e0067}\u{e0062}\u{e0065}\u{e006e}\u{e0067}\u{e007f}";
    const flags = "\u{1f1ef}\u{1f1f5}\u{1f1fa}\u{1f1f8}";
    const Case = struct {
        input: []const u8,
        method: cells.WidthMethod,
        out: []const []const u8,
        widths: []const u2,
    };
    const cases = [_]Case{
        .{
            .input = "a日e\u{301}",
            .method = .grapheme_cluster,
            .out = &.{ "a", "日", "e\u{301}" },
            .widths = &.{ 1, 2, 1 },
        },
        .{
            .input = "a日e\u{301}",
            .method = .wcwidth,
            .out = &.{ "a", "日", "e\u{301}" },
            .widths = &.{ 1, 2, 1 },
        },
        .{ .input = family, .method = .grapheme_cluster, .out = &.{family}, .widths = &.{2} },
        .{ .input = family, .method = .explicit, .out = &.{family}, .widths = &.{2} },
        .{ .input = family, .method = .wcwidth, .out = &.{"\u{1f469}"}, .widths = &.{2} },
        .{ .input = heart, .method = .grapheme_cluster, .out = &.{heart}, .widths = &.{2} },
        .{ .input = heart, .method = .wcwidth, .out = &.{heart}, .widths = &.{1} },
        .{ .input = flag, .method = .grapheme_cluster, .out = &.{flag}, .widths = &.{2} },
        .{ .input = flag, .method = .wcwidth, .out = &.{"\u{1f1ef}"}, .widths = &.{2} },
        .{ .input = keycap, .method = .grapheme_cluster, .out = &.{keycap}, .widths = &.{2} },
        .{ .input = thumb, .method = .grapheme_cluster, .out = &.{thumb}, .widths = &.{2} },
        .{ .input = england, .method = .grapheme_cluster, .out = &.{england}, .widths = &.{2} },
        .{
            .input = flags,
            .method = .grapheme_cluster,
            .out = &.{ flags[0..8], flags[8..] },
            .widths = &.{ 2, 2 },
        },
        .{
            .input = "a\x1b[31mb\n",
            .method = .grapheme_cluster,
            .out = &.{ "a", "[", "3", "1", "m", "b" },
            .widths = &.{ 1, 1, 1, 1, 1, 1 },
        },
        .{ .input = "\u{301}x", .method = .grapheme_cluster, .out = &.{"x"}, .widths = &.{1} },
        .{
            .input = "\xffz",
            .method = .grapheme_cluster,
            .out = &.{ "\u{fffd}", "z" },
            .widths = &.{ 1, 1 },
        },
        .{ .input = "\x7f\u{85}", .method = .wcwidth, .out = &.{}, .widths = &.{} },
    };
    for (cases) |case| {
        try expect_graphemes(case.input, case.method, case.out, case.widths);
    }
}

test "tui cells: width, a cluster longer than a cell holds becomes a blank of its width" {
    // "a" and 15 combining marks of 3 bytes each.
    const long = "a" ++ "\u{20d0}" ++ "\u{20d0}" ++ "\u{20d0}" ++ "\u{20d0}" ++ "\u{20d0}" ++
        "\u{20d0}" ++ "\u{20d0}" ++ "\u{20d0}" ++ "\u{20d0}" ++ "\u{20d0}" ++
        "\u{20d0}" ++ "\u{20d0}" ++ "\u{20d0}" ++ "\u{20d0}" ++ "\u{20d0}";
    var segmenter: cells.Segmenter = .{ .text = long, .method = .grapheme_cluster };
    const grapheme = segmenter.next().?;
    try std.testing.expect(grapheme.too_long);
    try expectEqual(1, grapheme.width);
    try expectEqual(null, segmenter.next());
    var buffer: Buffer = try .init(gpa, 4, 1);
    defer buffer.deinit(gpa);
    buffer.put_grapheme(0, 0, &grapheme, .{});
    try expectEqual(cells.Text.blank, buffer.cell(0, 0).text);
    // The longest emoji ZWJ sequences fit.
    const kiss = "\u{1f468}\u{1f3fb}\u{200d}\u{2764}\u{fe0f}\u{200d}\u{1f48b}\u{200d}\u{1f468}\u{1f3fc}";
    try expectEqual(cells.GRAPHEME_BYTES_MAX, kiss.len);
    try expect_graphemes(kiss, .grapheme_cluster, &.{kiss}, &.{2});
}

test "tui cells: a cluster goes once into the shared store; a codepoint stays in the cell" {
    var buffer: Buffer = try .init(gpa, 6, 1);
    defer buffer.deinit(gpa);
    _ = buffer.write_text(0, 0, "ae\u{301}日", .{}, .grapheme_cluster);
    try expectEqual(cells.Text.codepoint('a'), buffer.cell(0, 0).text);
    const cluster = buffer.cell(1, 0).text;
    try std.testing.expect(cluster.is_cluster());
    try std.testing.expectEqualStrings("e\u{301}", buffer.cluster_bytes(cluster));
    try expectEqual(1 + "e\u{301}".len, buffer.graphemes.items.len);
    try expectEqual(cells.Text.codepoint('日'), buffer.cell(2, 0).text);
    try expectEqual(@as(u8, 0), buffer.cell(3, 0).width);
    try expectEqual(@as(usize, 16), @sizeOf(Style));
    try expectEqual(@as(usize, 4), @sizeOf(cells.Text));
}

test "tui cells: a full shared store gives blanks of the cluster's width" {
    var buffer: Buffer = try .init(gpa, 4, 1);
    defer buffer.deinit(gpa);
    buffer.graphemes.items.len = buffer.graphemes.capacity;
    _ = buffer.write_text(0, 0, "\u{1f469}\u{200d}\u{1f4bb}", .{}, .grapheme_cluster);
    try expectEqual(cells.Text.blank, buffer.cell(0, 0).text);
    try expectEqual(cells.Text.blank, buffer.cell(1, 0).text);
    try expectEqual(@as(u8, 1), buffer.cell(1, 0).width);
}

fn row_text(buffer: *const Buffer, y: u16, out: []u8) []const u8 {
    var len: usize = 0;
    for (0..buffer.cols) |x| {
        const item = buffer.cell(@intCast(x), y);
        if (item.text == .tail) {
            out[len] = '>';
            len += 1;
            continue;
        }
        var scratch: [4]u8 = undefined;
        const bytes = buffer.text_bytes(item.text, &scratch);
        @memcpy(out[len..][0..bytes.len], bytes);
        len += bytes.len;
    }
    return out[0..len];
}

pub fn expect_row(buffer: *const Buffer, y: u16, expected: []const u8) !void {
    var out: [256]u8 = undefined;
    try std.testing.expectEqualStrings(expected, row_text(buffer, y, &out));
}

test "tui cells: a write over either half of a wide grapheme blanks the other half" {
    var buffer: Buffer = try .init(gpa, 6, 1);
    defer buffer.deinit(gpa);
    _ = buffer.write_text(0, 0, "日本", .{}, .grapheme_cluster);
    try expect_row(&buffer, 0, "日>本>  ");
    // Over the head of 日 and the tail of 本.
    _ = buffer.write_text(0, 0, "a", .{}, .grapheme_cluster);
    _ = buffer.write_text(3, 0, "b", .{}, .grapheme_cluster);
    try expect_row(&buffer, 0, "a  b  ");
    // A wide grapheme over two halves of two wide ones blanks both outer halves.
    _ = buffer.write_text(0, 0, "日本", .{}, .grapheme_cluster);
    _ = buffer.write_text(1, 0, "中", .{}, .grapheme_cluster);
    try expect_row(&buffer, 0, " 中>   ");
}

test "tui cells: the other half is blanked also outside the clip" {
    var buffer: Buffer = try .init(gpa, 6, 1);
    defer buffer.deinit(gpa);
    _ = buffer.write_text(0, 0, "日本", .{}, .grapheme_cluster);
    buffer.set_clip(.{ .left = 1, .right = 3, .bottom = 1 });
    _ = buffer.write_text(1, 0, "ab", .{}, .grapheme_cluster);
    try expect_row(&buffer, 0, " ab   ");
}

test "tui cells: rule 4, a wide grapheme cut by the clip or the screen edge is a blank" {
    var buffer: Buffer = try .init(gpa, 5, 1);
    defer buffer.deinit(gpa);
    const red: Style = .{ .bg = .rgb(255, 0, 0) };
    // The right clip edge: the head is in, the tail is out.
    buffer.set_clip(.{ .right = 2, .bottom = 1 });
    try expectEqual(3, buffer.write_text(0, 0, "a日", red, .grapheme_cluster));
    try expect_row(&buffer, 0, "a    ");
    try std.testing.expect(buffer.cell(1, 0).style.eql(red));
    try std.testing.expect(buffer.cell(2, 0).style.eql(.{}));
    // The left clip edge: the head is out, the tail is in.
    buffer.clear();
    buffer.set_clip(.{ .left = 1, .right = 5, .bottom = 1 });
    _ = buffer.write_text(0, 0, "日x", red, .grapheme_cluster);
    try expect_row(&buffer, 0, "  x  ");
    try std.testing.expect(buffer.cell(1, 0).style.eql(red));
    try std.testing.expect(buffer.cell(0, 0).style.eql(.{}));
    // The screen edge.
    buffer.clear();
    _ = buffer.write_text(4, 0, "日", red, .grapheme_cluster);
    try expect_row(&buffer, 0, "     ");
    try std.testing.expect(buffer.cell(4, 0).style.eql(red));
}

test "tui cells: links, one id per URL; bytes outside 0x20 to 0x7e give no link" {
    var buffer: Buffer = try .init(gpa, 4, 1);
    defer buffer.deinit(gpa);
    const a = buffer.add_link("https://example.com/a");
    try std.testing.expect(a != .none);
    try expectEqual(a, buffer.add_link("https://example.com/a"));
    try std.testing.expect(a != buffer.add_link("https://example.com/b"));
    try expectEqual(cells.LinkId.none, buffer.add_link("https://example.com/\x1b"));
    try expectEqual(cells.LinkId.none, buffer.add_link("https://example.com/é"));
    try expectEqual(cells.LinkId.none, buffer.add_link(""));
    try std.testing.expectEqualStrings("https://example.com/a", buffer.link_url(a).?);
    // The OSC 8 id is the 32-bit FNV-1a of the URL.
    try expectEqual(@as(u32, 0xe40c292c), diff.link_hash("a"));
}

test "tui diff: color depth from the environment and the downsample" {
    try expectEqual(Depth.none, diff.depth_from_environment("1", "truecolor", null, null));
    try expectEqual(Depth.truecolor, diff.depth_from_environment(null, "24bit", "xterm", null));
    try expectEqual(Depth.truecolor, diff.depth_from_environment("", null, "xterm", "ghostty"));
    try expectEqual(Depth.palette_256, diff.depth_from_environment(null, null, "xterm-256color", null));
    try expectEqual(Depth.palette_16, diff.depth_from_environment(null, null, "xterm", null));
    // GNU screen falls back to 256 colors unless COLORTERM explicitly requests truecolor, even
    // when an outer terminal's TERM_PROGRAM is inherited.
    try expectEqual(Depth.palette_256, diff.depth_from_environment(null, null, "screen", null));
    try expectEqual(
        Depth.palette_256,
        diff.depth_from_environment(null, null, "screen", "ghostty"),
    );
    try expectEqual(
        Depth.palette_256,
        diff.depth_from_environment(null, null, "screen.xterm-256color", "WezTerm"),
    );
    try expectEqual(
        Depth.palette_256,
        diff.depth_from_environment(null, null, "screen-256color", "iTerm.app"),
    );
    try expectEqual(
        Depth.truecolor,
        diff.depth_from_environment(null, "truecolor", "screen-256color", null),
    );
    try expectEqual(Depth.none, diff.depth_from_environment("1", "truecolor", "screen", null));
    // The setting forces a depth; an unknown value is null, and the caller refuses it.
    try expectEqual(@as(?Depth, .truecolor), diff.depth_from_setting("truecolor"));
    try expectEqual(@as(?Depth, .palette_256), diff.depth_from_setting("256"));
    try expectEqual(@as(?Depth, .palette_16), diff.depth_from_setting("16"));
    try expectEqual(@as(?Depth, .none), diff.depth_from_setting("none"));
    try expectEqual(@as(?Depth, null), diff.depth_from_setting("24bit"));
    const red: Color = .rgb(255, 0, 0);
    try expectEqual(Color.palette(196), diff.resolve_color(red, .palette_256));
    try expectEqual(Color.palette(9), diff.resolve_color(red, .palette_16));
    try expectEqual(Color.default, diff.resolve_color(red, .none));
    try expectEqual(Color.palette(244), diff.resolve_color(.rgb(128, 128, 128), .palette_256));
    try expectEqual(Color.palette(8), diff.resolve_color(.palette(244), .palette_16));
    // A dark hue keeps its hue: the diff fills are red and green, not gray.
    const diff_remove: Color = .rgb(0x4a, 0x22, 0x26);
    const diff_add: Color = .rgb(0x1f, 0x3d, 0x2a);
    try expectEqual(Color.palette(52), diff.resolve_color(diff_remove, .palette_256));
    try expectEqual(Color.palette(22), diff.resolve_color(diff_add, .palette_256));
    try expectEqual(Color.palette(1), diff.resolve_color(diff_remove, .palette_16));
    try expectEqual(Color.palette(2), diff.resolve_color(diff_add, .palette_16));
    // A bright hue gets the bright base color; a near gray gets a gray.
    try expectEqual(Color.palette(12), diff.resolve_color(.rgb(0x5f, 0x9e, 0xf5), .palette_16));
    try expectEqual(Color.palette(11), diff.resolve_color(.rgb(0xe5, 0xb8, 0x5c), .palette_16));
    try expectEqual(Color.palette(10), diff.resolve_color(.rgb(0x7c, 0xc4, 0x7f), .palette_16));
    try expectEqual(Color.palette(0), diff.resolve_color(.rgb(0x16, 0x18, 0x1d), .palette_16));
    try expectEqual(Color.palette(7), diff.resolve_color(.rgb(0xd8, 0xdc, 0xe3), .palette_16));
    // The underline color counts only while underlined.
    const plain = diff.resolve(.{ .underline_color = red }, .truecolor);
    try expectEqual(Color.default, plain.underline_color);
}

fn render(front: *const Buffer, back: *const Buffer, options: diff.Options) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    _ = try diff.diff(front, back, &out.writer, options);
    return out.toOwnedSlice();
}

fn expect_bytes(front: *const Buffer, back: *const Buffer, options: diff.Options, expected: []const u8) !void {
    const bytes = try render(front, back, options);
    defer gpa.free(bytes);
    try std.testing.expectEqualStrings(expected, bytes);
}

test "tui diff: golden bytes, equal buffers write nothing" {
    var front: Buffer = try .init(gpa, 4, 2);
    defer front.deinit(gpa);
    var back: Buffer = try .init(gpa, 4, 2);
    defer back.deinit(gpa);
    try expect_bytes(&front, &back, .{}, "");
    try expect_bytes(&front, &back, .{ .clear = true }, "\x1b[?2026h\x1b[0m\x1b[2J\x1b[?2026l");
}

test "tui diff: golden bytes, a frame pair with changes only" {
    var front: Buffer = try .init(gpa, 8, 2);
    defer front.deinit(gpa);
    var back: Buffer = try .init(gpa, 8, 2);
    defer back.deinit(gpa);
    const bold_red: Style = .{ .fg = .rgb(255, 0, 0), .mods = .{ .bold = true } };
    _ = back.write_text(0, 0, "ab", bold_red, .grapheme_cluster);
    _ = back.write_text(5, 0, "c", .{}, .grapheme_cluster);
    _ = back.write_text(1, 1, "d", .{}, .grapheme_cluster);
    try expect_bytes(&front, &back, .{}, "\x1b[?2026h\x1b[H\x1b[1;38;2;255;0;0mab" ++
        "\x1b[3C\x1b[0mc" ++ "\x1b[2;2Hd" ++ "\x1b[?2026l");
    // The next frame: b loses bold (22, nothing to add back), c goes, d stays.
    var next: Buffer = try .init(gpa, 8, 2);
    defer next.deinit(gpa);
    _ = next.write_text(0, 0, "a", bold_red, .grapheme_cluster);
    _ = next.write_text(1, 0, "b", .{ .fg = .rgb(255, 0, 0) }, .grapheme_cluster);
    _ = next.write_text(1, 1, "d", .{}, .grapheme_cluster);
    try expect_bytes(&back, &next, .{}, "\x1b[?2026h\x1b[1;2H\x1b[38;2;255;0;0mb" ++
        "\x1b[3C\x1b[0m " ++ "\x1b[?2026l");
}

test "tui diff: golden bytes, 22 removes bold and dim, then adds back the one that stays" {
    var front: Buffer = try .init(gpa, 2, 1);
    defer front.deinit(gpa);
    var back: Buffer = try .init(gpa, 2, 1);
    defer back.deinit(gpa);
    _ = back.write_text(0, 0, "a", .{ .mods = .{ .bold = true, .dim = true, .italic = true } }, .grapheme_cluster);
    _ = back.write_text(1, 0, "b", .{ .mods = .{ .dim = true, .italic = true } }, .grapheme_cluster);
    // "22;2" is shorter than "0;2;3".
    try expect_bytes(&front, &back, .{}, "\x1b[?2026h\x1b[H\x1b[1;2;3ma\x1b[22;2mb\x1b[0m\x1b[?2026l");
}

test "tui diff: golden bytes, a link opens with its FNV-1a id and closes at the end" {
    var front: Buffer = try .init(gpa, 4, 1);
    defer front.deinit(gpa);
    var back: Buffer = try .init(gpa, 4, 1);
    defer back.deinit(gpa);
    const link = back.add_link("a");
    _ = back.write_text(0, 0, "ok", .{ .link = link }, .grapheme_cluster);
    try expect_bytes(&front, &back, .{}, "\x1b[?2026h\x1b[H\x1b]8;id=e40c292c;a\x1b\\ok\x1b]8;;\x1b\\\x1b[?2026l");
}

test "tui diff: golden bytes, a wide grapheme of the last frame is drawn again" {
    var front: Buffer = try .init(gpa, 4, 1);
    defer front.deinit(gpa);
    var back: Buffer = try .init(gpa, 4, 1);
    defer back.deinit(gpa);
    _ = front.write_text(0, 0, "日x", .{}, .grapheme_cluster);
    _ = back.write_text(0, 0, "abx", .{}, .grapheme_cluster);
    try expect_bytes(&front, &back, .{}, "\x1b[?2026h\x1b[Hab\x1b[?2026l");
    // The explicit width method wraps wide graphemes in OSC 66.
    try expect_bytes(&back, &front, .{ .method = .explicit }, "\x1b[?2026h\x1b[H\x1b]66;w=2;日\x1b\\\x1b[?2026l");
}

test "tui diff: golden bytes, the palette depths" {
    var front: Buffer = try .init(gpa, 2, 1);
    defer front.deinit(gpa);
    var back: Buffer = try .init(gpa, 2, 1);
    defer back.deinit(gpa);
    _ = back.write_text(0, 0, "a", .{ .fg = .rgb(255, 0, 0), .bg = .rgb(0, 0, 0) }, .grapheme_cluster);
    try expect_bytes(&front, &back, .{ .depth = .palette_256 }, "\x1b[?2026h\x1b[H\x1b[38;5;196;48;5;16ma\x1b[0m\x1b[?2026l");
    try expect_bytes(&front, &back, .{ .depth = .palette_16 }, "\x1b[?2026h\x1b[H\x1b[91;40ma\x1b[0m\x1b[?2026l");
    try expect_bytes(&front, &back, .{ .depth = .none }, "\x1b[?2026h\x1b[Ha\x1b[?2026l");
}

// The terminal model.

pub fn feed(terminal: *vt.Terminal, bytes: []const u8) void {
    var stream = terminal.vtStream();
    defer stream.deinit();
    stream.nextSlice(bytes);
}

fn model_color(color: vt.Style.Color) Color {
    return switch (color.value()) {
        .none => .default,
        .palette => |index| .palette(index),
        .rgb => |rgb| .rgb(rgb.r, rgb.g, rgb.b),
    };
}

fn model_underline(underline: vt.sgr.Attribute.Underline) cells.Underline {
    return switch (underline) {
        .none => .none,
        .single => .single,
        .double => .double,
        .curly => .curly,
        .dotted => .dotted,
        .dashed => .dashed,
    };
}

fn decode_all(bytes: []const u8, out: []u21) ![]const u21 {
    var view = try std.unicode.Utf8View.init(bytes);
    var iterator = view.iterator();
    var count: usize = 0;
    while (iterator.nextCodepoint()) |cp| {
        out[count] = cp;
        count += 1;
    }
    return out[0..count];
}

/// The grid of the terminal equals the buffer: width, codepoints, style and link per cell.
pub fn expect_model(terminal: *vt.Terminal, buffer: *const Buffer, depth: Depth) !void {
    const pages = &terminal.screens.active.pages;
    for (0..buffer.rows) |row| {
        for (0..buffer.cols) |column| {
            errdefer std.debug.print("at x {d}, y {d}\n", .{ column, row });
            const x: u16 = @intCast(column);
            const y: u16 = @intCast(row);
            const got = pages.getCell(.{ .active = .{ .x = x, .y = y } }).?;
            const ours = buffer.cell(x, y);
            const wide: vt.Cell.Wide = switch (ours.width) {
                0 => .spacer_tail,
                1 => .narrow,
                2 => .wide,
                else => unreachable,
            };
            try expectEqual(wide, got.cell.wide);
            if (ours.width == 0) continue;
            try std.testing.expect(got.cell.content_tag == .codepoint or got.cell.content_tag == .codepoint_grapheme);
            var scratch: [4]u8 = undefined;
            var expected_buffer: [cells.GRAPHEME_BYTES_MAX]u21 = undefined;
            const expected = try decode_all(buffer.text_bytes(ours.text, &scratch), &expected_buffer);
            var got_buffer: [cells.GRAPHEME_BYTES_MAX]u21 = undefined;
            got_buffer[0] = got.cell.content.codepoint.data;
            var got_count: usize = 1;
            if (got.cell.hasGrapheme()) {
                const rest = got.node.page().lookupGrapheme(got.cell).?;
                @memcpy(got_buffer[1..][0..rest.len], rest);
                got_count += rest.len;
            }
            // An erased cell holds codepoint 0; ours holds a space.
            if (got_count == 1 and got_buffer[0] == 0) got_buffer[0] = ' ';
            try std.testing.expectEqualSlices(u21, expected, got_buffer[0..got_count]);

            const want = diff.resolve(ours.style, depth);
            const style = got.style();
            const flags = style.flags;
            const mods: cells.Mods = .{
                .bold = flags.bold,
                .dim = flags.faint,
                .italic = flags.italic,
                .blink = flags.blink,
                .reverse = flags.inverse,
                .invisible = flags.invisible,
                .strike = flags.strikethrough,
                .overline = flags.overline,
                .underline = model_underline(flags.underline),
            };
            try expectEqual(want.mods, mods);
            try expectEqual(want.fg, model_color(style.fg_color));
            try expectEqual(want.bg, model_color(style.bg_color));
            try expectEqual(want.underline_color, model_color(style.underline_color));

            const want_url = buffer.link_url(ours.style.link);
            if (got.cell.hyperlink) {
                const page = got.node.page();
                const id = page.lookupHyperlink(got.cell).?;
                const entry = page.hyperlink_set.get(page.memory, id);
                try std.testing.expectEqualStrings(want_url.?, entry.uri.slice(page.memory));
            } else {
                try expectEqual(null, want_url);
            }
        }
    }
}

const Model = struct {
    terminal: vt.Terminal,
    front: Buffer,
    back: Buffer,
    options: diff.Options,

    fn init(model: *Model, cols: u16, rows: u16, options: diff.Options) !void {
        model.options = options;
        model.terminal = try .init(std.testing.io, gpa, .{ .cols = cols, .rows = rows });
        errdefer model.terminal.deinit(gpa);
        model.front = try .init(gpa, cols, rows);
        errdefer model.front.deinit(gpa);
        model.back = try .init(gpa, cols, rows);
        if (options.method == .grapheme_cluster) feed(&model.terminal, "\x1b[?2027h");
    }

    fn deinit(model: *Model) void {
        model.back.deinit(gpa);
        model.front.deinit(gpa);
        model.terminal.deinit(gpa);
    }

    /// Draws the back buffer, checks the terminal, swaps, and clears the new back buffer.
    fn frame(model: *Model) !void {
        const bytes = try render(&model.front, &model.back, model.options);
        defer gpa.free(bytes);
        feed(&model.terminal, bytes);
        try expect_model(&model.terminal, &model.back, model.options.depth);
        std.mem.swap(Buffer, &model.front, &model.back);
        model.back.clear();
        model.options.clear = false;
    }
};

const STYLES = [_]Style{
    .{},
    .{ .mods = .{ .bold = true } },
    .{ .mods = .{ .dim = true } },
    .{ .mods = .{ .bold = true, .dim = true, .italic = true } },
    .{ .mods = .{ .blink = true, .reverse = true, .invisible = true } },
    .{ .mods = .{ .strike = true, .overline = true } },
    .{ .mods = .{ .underline = .single }, .underline_color = .rgb(1, 2, 3) },
    .{ .mods = .{ .underline = .double } },
    .{ .mods = .{ .underline = .curly }, .underline_color = .palette(5) },
    .{ .mods = .{ .underline = .dotted } },
    .{ .mods = .{ .underline = .dashed }, .underline_color = .palette(200) },
    .{ .fg = .rgb(255, 0, 0), .bg = .rgb(0, 0, 64) },
    .{ .fg = .palette(3), .bg = .palette(12) },
    .{ .fg = .palette(130), .bg = .rgb(200, 200, 200), .mods = .{ .bold = true } },
    .{ .underline_color = .rgb(9, 9, 9) },
};

fn every_style_change(depth: Depth) !void {
    const count = STYLES.len;
    var model: Model = undefined;
    try model.init(count, count, .{ .depth = depth });
    defer model.deinit();
    for (0..count) |from| {
        for (0..count) |to| {
            _ = model.back.write_text(@intCast(to), @intCast(from), "x", STYLES[from], .grapheme_cluster);
        }
    }
    try model.frame();
    for (0..count) |from| {
        for (0..count) |to| {
            _ = model.back.write_text(@intCast(to), @intCast(from), "y", STYLES[to], .grapheme_cluster);
        }
    }
    try model.frame();
}

test "tui model: the model sees a cell that the bytes did not draw" {
    var model: Model = undefined;
    try model.init(4, 1, .{});
    defer model.deinit();
    // Read the grid without `expect_model`, so the passing test prints nothing.
    const got = model.terminal.screens.active.pages.getCell(.{ .active = .{ .x = 0, .y = 0 } }).?;
    _ = model.back.write_text(0, 0, "a", .{}, .grapheme_cluster);
    try std.testing.expect(got.cell.content.codepoint.data != model.back.cell(0, 0).text.as_codepoint());
    _ = model.back.write_text(0, 0, " ", .{ .mods = .{ .bold = true } }, .grapheme_cluster);
    try std.testing.expect(got.style().flags.bold != model.back.cell(0, 0).style.mods.bold);
    // The same grid passes once the bytes draw the buffer.
    try model.frame();
}

test "tui model: every SGR change, at each color depth" {
    try every_style_change(.truecolor);
    try every_style_change(.palette_256);
    try every_style_change(.palette_16);
    try every_style_change(.none);
}

fn wide_and_links(method: WidthMethod) !void {
    var model: Model = undefined;
    try model.init(12, 4, .{ .method = method, .clear = true });
    defer model.deinit();
    const blue: Style = .{ .fg = .rgb(90, 140, 250) };
    const back = &model.back;
    _ = back.write_text(0, 0, "a日e\u{301}\u{1f469}\u{200d}\u{1f4bb}b", .{}, method);
    _ = back.write_text(0, 1, "\u{1f1ef}\u{1f1f5}本x", blue, method);
    var link = back.add_link("https://example.com/a");
    _ = back.write_text(2, 2, "see 日", .{ .link = link, .mods = .{ .underline = .single } }, method);
    _ = back.write_text(10, 3, "中", .{}, method);
    try model.frame();
    // Narrow over wide halves, wide over narrow, the link moves and changes its URL.
    _ = back.write_text(0, 0, "xy日日", .{}, method);
    _ = back.write_text(1, 1, "ab", blue, method);
    link = back.add_link("https://example.com/b");
    _ = back.write_text(3, 2, "see", .{ .link = link }, method);
    _ = back.write_text(11, 3, "z", .{}, method);
    try model.frame();
    // Back to a blank screen.
    try model.frame();
}

test "tui model: wide graphemes and links with mode 2027 on and off" {
    for ([_]cells.WidthMethod{ .grapheme_cluster, .wcwidth }) |method| {
        try wide_and_links(method);
    }
}

test "tui model: rule 4 at the clip edge and the last column" {
    var model: Model = undefined;
    try model.init(6, 2, .{});
    defer model.deinit();
    model.back.set_clip(.{ .left = 1, .right = 4, .bottom = 2 });
    _ = model.back.write_text(0, 0, "日日日", .{ .bg = .palette(4) }, .grapheme_cluster);
    model.back.set_clip(model.back.screen());
    _ = model.back.write_text(5, 1, "日", .{}, .grapheme_cluster);
    _ = model.back.write_text(4, 0, "日", .{}, .grapheme_cluster);
    try model.frame();
    _ = model.back.write_text(5, 0, "x", .{}, .grapheme_cluster);
    try model.frame();
}

test "tui cells: ASCII display-width fast-path matches segmenter and handles capped widths" {
    try std.testing.expect(cells.is_printable_ascii(""));
    try std.testing.expect(cells.is_printable_ascii("hello, world! ~09"));
    try std.testing.expect(!cells.is_printable_ascii("hello\n"));
    try std.testing.expect(!cells.is_printable_ascii("a\x1bb"));
    try std.testing.expect(!cells.is_printable_ascii("café"));

    const samples = [_][]const u8{
        "",
        "hello world",
        "path/to/file_01.zig:42",
        "a日e\u{301}b",
        "hi\x1b[31mred\n",
        "\u{1f469}\u{200d}\u{1f4bb} ok",
    };
    for ([_]WidthMethod{ .grapheme_cluster, .wcwidth, .explicit }) |method| {
        for (samples) |sample| {
            var seg: cells.Segmenter = .{ .text = sample, .method = method };
            var expected: u32 = 0;
            while (seg.next()) |g| expected += g.width;
            try expectEqual(expected, cells.display_width(sample, method));
            try expectEqual(expected, cells.display_width_capped(sample, method, 80));
        }
    }
    // Capped width stops once width > cap on pure ASCII and mixed text alike.
    try expectEqual(@as(u32, 6), cells.display_width_capped("abcdefghij", .grapheme_cluster, 5));
    try expectEqual(@as(u32, 5), cells.display_width_capped("abcde", .grapheme_cluster, 5));
    try expectEqual(
        @as(u32, 6),
        cells.display_width_capped("abcde\u{301}xyz", .grapheme_cluster, 5),
    );
    try expectEqual(@as(u32, 5), cells.display_width_capped("abcde\u{301}", .grapheme_cluster, 5));
}
