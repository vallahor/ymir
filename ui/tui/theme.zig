//! Self-contained TUI color theme: Targino default with all 40 HighlightRole syntax colors,
//! a plain ANSI-16 `terminal` fallback, and SGR emission through `diff.resolve` for truecolor,
//! 256-color, 16-color, and NO_COLOR terminals.

const std = @import("std");
const ymir_client = @import("ymir_client");
const wire = ymir_client.wire;
const cells = @import("cells.zig");
const diff = @import("diff.zig");

const Color = cells.Color;
const Style = cells.Style;
const Writer = std.Io.Writer;

/// Danger percentage mixed over muted text for failed tool output bodies (decision 2026-12-02).
pub const DANGER_TEXT_PERCENT: u8 = 40;

pub const Preset = enum(u8) {
    targino,
    terminal,

    const names: std.StaticStringMap(Preset) = .initComptime(.{
        .{ "targino", .targino },
        .{ "terminal", .terminal },
    });

    pub fn parse(name: []const u8) Preset {
        return names.get(name) orelse .targino;
    }
};

pub const CodePalette = std.EnumArray(wire.HighlightRole, Color);

pub const Palette = struct {
    /// Raised surface for cards, code blocks, popups, notices, and the footer (`#191319`).
    surface: Color,
    /// Canvas background token (`#121112`; assistant prose keeps terminal default bg).
    canvas: Color,
    /// Unfocused rule / frame border (`#382536`).
    border: Color,
    /// Focused editor rule / frame border (`#715569`).
    border_focus: Color,
    /// Body text (`#a98d92`).
    text: Color,
    /// Strong / heading / user card text (`#c2adb0`).
    strong: Color,
    /// Secondary / metadata text (`#7e706c`).
    muted: Color,
    /// Faint / disabled / language label text (`#5d595d`).
    faint: Color,
    /// Primary accent: user card bar, links, bullets, branch (`#995464`).
    accent: Color,
    /// Tool verb & inline code warm amber ink (`#c58d5d`).
    tool: Color,
    /// Success icon & exit 0 badge (`#82af5f`).
    success: Color,
    /// Warning notice, pending icon, >70% context (`#af7c55`).
    warning: Color,
    /// Error icon, exit N badge, >90% context (`#d98592`).
    danger: Color,
    /// Failed tool output body: 40% mix of danger over muted (`#a2787b` in Targino).
    danger_text: Color,
    /// Foreground-only inline code tint (never reverse video).
    inline_code: Color,
    /// Unified diff added line background (`#14221d`).
    diff_add_bg: Color,
    /// Unified diff added gutter sign (`#1a563f`).
    diff_add_gutter: Color,
    /// Unified diff removed line background (`#2e151b`).
    diff_remove_bg: Color,
    /// Unified diff removed gutter sign (`#9d2640`).
    diff_remove_gutter: Color,
    /// Diff line numbers (`#493441`).
    line_number: Color,
    /// Active selection background (`#291c28`).
    selection: Color,
    /// All 40 wire syntax highlight roles.
    code: CodePalette,
};

fn hex_nibble(ch: u8) u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        'A'...'F' => ch - 'A' + 10,
        else => unreachable,
    };
}

pub fn hex(comptime value: *const [7]u8) Color {
    comptime {
        std.debug.assert(value[0] == '#');
        return .rgb(
            (hex_nibble(value[1]) << 4) | hex_nibble(value[2]),
            (hex_nibble(value[3]) << 4) | hex_nibble(value[4]),
            (hex_nibble(value[5]) << 4) | hex_nibble(value[6]),
        );
    }
}

/// Mix `top` at `percent` over `base`, rounded to nearest channel value.
pub fn mix(base: Color, top: Color, percent: u8) Color {
    std.debug.assert(percent <= 100);
    std.debug.assert(base.kind == .rgb and top.kind == .rgb);
    const parts = [3][2]u8{ .{ base.r, top.r }, .{ base.g, top.g }, .{ base.b, top.b } };
    var out: [3]u8 = undefined;
    for (parts, &out) |part, *channel| {
        const sum = @as(u32, part[1]) * percent + @as(u32, part[0]) * (100 - percent);
        channel.* = @intCast(@divFloor(sum + 50, 100));
    }
    return .rgb(out[0], out[1], out[2]);
}

pub const TARGINO: Palette = .{
    .surface = hex("#191319"),
    .canvas = hex("#121112"),
    .border = hex("#382536"),
    .border_focus = hex("#715569"),
    .text = hex("#a98d92"),
    .strong = hex("#c2adb0"),
    .muted = hex("#7e706c"),
    .faint = hex("#5d595d"),
    .accent = hex("#995464"),
    .tool = hex("#c58d5d"),
    .success = hex("#82af5f"),
    .warning = hex("#af7c55"),
    .danger = hex("#d98592"),
    .danger_text = mix(hex("#7e706c"), hex("#d98592"), DANGER_TEXT_PERCENT),
    .inline_code = hex("#c58d5d"),
    .diff_add_bg = hex("#14221d"),
    .diff_add_gutter = hex("#1a563f"),
    .diff_remove_bg = hex("#2e151b"),
    .diff_remove_gutter = hex("#9d2640"),
    .line_number = hex("#493441"),
    .selection = hex("#291c28"),
    .code = CodePalette.init(.{
        .plain = hex("#a98d92"),
        .keyword = hex("#a1495c"),
        .keyword_control = hex("#794966"),
        .keyword_import = hex("#96674e"),
        .type = hex("#806292"),
        .function = hex("#c58d5d"),
        .constant = hex("#a8899c"),
        .constant_builtin = hex("#9b668f"),
        .string = hex("#b16d8a"),
        .string_escape = hex("#794966"),
        .number = hex("#d16d8a"),
        .boolean = hex("#d16d8a"),
        .comment = hex("#445544"),
        .punctuation = hex("#794966"),
        .punct_bracket = hex("#95667c"),
        .variable_builtin = hex("#806292"),
        .property = hex("#926c83"),
        .attribute = hex("#a8899c"),
        .operator = hex("#794966"),
        .keyword_operator = hex("#794966"),
        .keyword_directive = hex("#95667c"),
        .punct_delimiter = hex("#794966"),
        .punct_special = hex("#794966"),
        .string_special = hex("#95667c"),
        .function_macro = hex("#9b668f"),
        .namespace = hex("#8f5e7b"),
        .module = hex("#806292"),
        .label = hex("#96516e"),
        .macro = hex("#926c83"),
        .todo = hex("#af655a"),
        .debug = hex("#794966"),
        .lifetime = hex("#9b668f"),
        .text_literal = hex("#9f8d8c"),
        .text_uri = hex("#b16d8a"),
        .parameter = hex("#a98d92"),
        .parameter_reference = hex("#9f8d8c"),
        .tag = hex("#a1495c"),
        .tag_delimiter = hex("#95667c"),
        .tag_attribute = hex("#926c83"),
        .tag_tsx = hex("#c58d5d"),
    }),
};

pub const TERMINAL: Palette = .{
    .surface = .default,
    .canvas = .default,
    .border = .palette(8),
    .border_focus = .palette(6),
    .text = .default,
    .strong = .default,
    .muted = .palette(8),
    .faint = .palette(8),
    .accent = .palette(4),
    .tool = .palette(6),
    .success = .palette(2),
    .warning = .palette(3),
    .danger = .palette(1),
    // Terminal theme has no blended ANSI index; failed output body keeps ANSI red.
    .danger_text = .palette(1),
    .inline_code = .palette(6),
    .diff_add_bg = .default,
    .diff_add_gutter = .palette(2),
    .diff_remove_bg = .default,
    .diff_remove_gutter = .palette(1),
    .line_number = .palette(8),
    .selection = .default,
    .code = CodePalette.init(.{
        .plain = .default,
        .keyword = .palette(5),
        .keyword_control = .palette(5),
        .keyword_import = .palette(5),
        .type = .palette(3),
        .function = .palette(4),
        .constant = .palette(3),
        .constant_builtin = .palette(3),
        .string = .palette(2),
        .string_escape = .palette(6),
        .number = .palette(3),
        .boolean = .palette(3),
        .comment = .palette(8),
        .punctuation = .default,
        .punct_bracket = .default,
        .variable_builtin = .palette(6),
        .property = .default,
        .attribute = .palette(6),
        .operator = .default,
        .keyword_operator = .palette(5),
        .keyword_directive = .palette(5),
        .punct_delimiter = .default,
        .punct_special = .palette(6),
        .string_special = .palette(6),
        .function_macro = .palette(4),
        .namespace = .palette(3),
        .module = .palette(3),
        .label = .palette(5),
        .macro = .palette(4),
        .todo = .palette(3),
        .debug = .palette(1),
        .lifetime = .palette(6),
        .text_literal = .palette(2),
        .text_uri = .palette(4),
        .parameter = .default,
        .parameter_reference = .default,
        .tag = .palette(5),
        .tag_delimiter = .palette(8),
        .tag_attribute = .palette(6),
        .tag_tsx = .palette(4),
    }),
};

pub fn palette(preset: Preset) Palette {
    return switch (preset) {
        .targino => TARGINO,
        .terminal => TERMINAL,
    };
}

/// Resolve `raw_target` for `depth` via `diff.resolve` and emit SGR bytes only when it differs
/// from `current`. Returns the new resolved active style.
pub fn write_sgr(
    w: *Writer,
    current: Style,
    raw_target: Style,
    depth: diff.Depth,
) Writer.Error!Style {
    const target = diff.resolve(raw_target, depth);
    if (target.eql(current)) return current;
    if (target.eql(.{})) {
        try w.writeAll(diff.SGR_RESET);
        return target;
    }
    try w.writeAll("\x1b[0");
    if (target.mods.bold) try w.writeAll(";1");
    if (target.mods.dim) try w.writeAll(";2");
    if (target.mods.italic) try w.writeAll(";3");
    switch (target.mods.underline) {
        .none => {},
        .single => try w.writeAll(";4"),
        .double => try w.writeAll(";4:2"),
        .curly => try w.writeAll(";4:3"),
        .dotted => try w.writeAll(";4:4"),
        .dashed => try w.writeAll(";4:5"),
    }
    if (target.mods.reverse) try w.writeAll(";7");
    if (target.mods.strike) try w.writeAll(";9");
    try write_color(w, target.fg, .fg);
    try write_color(w, target.bg, .bg);
    try w.writeByte('m');
    return target;
}

const Slot = enum { fg, bg };

fn write_color(w: *Writer, color: Color, slot: Slot) Writer.Error!void {
    const base: u8 = switch (slot) {
        .fg => 30,
        .bg => 40,
    };
    switch (color.kind) {
        .default => {},
        .palette => {
            if (color.r < 8) {
                try w.print(";{d}", .{base + color.r});
            } else if (color.r < 16) {
                try w.print(";{d}", .{base + 60 + (color.r - 8)});
            } else {
                try w.print(";{d};5;{d}", .{ base + 8, color.r });
            }
        },
        .rgb => try w.print(";{d};2;{d};{d};{d}", .{ base + 8, color.r, color.g, color.b }),
    }
}

pub fn write_link_open(w: *Writer, url: []const u8) Writer.Error!void {
    try w.writeAll("\x1b]8;;");
    try w.writeAll(url);
    try w.writeAll("\x1b\\");
}

pub fn write_link_close(w: *Writer) Writer.Error!void {
    try w.writeAll("\x1b]8;;\x1b\\");
}

test "tui u2 theme: Targino palette has all 40 highlight roles and derived danger_text" {
    const testing = std.testing;
    const p = palette(.targino);
    try testing.expectEqual(Color.rgb(0x19, 0x13, 0x19), p.surface);
    try testing.expectEqual(Color.rgb(0x38, 0x25, 0x36), p.border);
    try testing.expectEqual(Color.rgb(0x71, 0x55, 0x69), p.border_focus);
    try testing.expectEqual(Color.rgb(0x99, 0x54, 0x64), p.accent);
    try testing.expectEqual(Color.rgb(0xc5, 0x8d, 0x5d), p.tool);
    try testing.expectEqual(Color.rgb(0x82, 0xaf, 0x5f), p.success);
    try testing.expectEqual(Color.rgb(0xaf, 0x7c, 0x55), p.warning);
    try testing.expectEqual(Color.rgb(0xd9, 0x85, 0x92), p.danger);
    // 40% mix of #d98592 over #7e706c -> rgb(162, 120, 123).
    try testing.expectEqual(Color.rgb(162, 120, 123), p.danger_text);
    try testing.expect(!std.meta.eql(p.danger, p.danger_text));
    try testing.expectEqual(Color.rgb(0x14, 0x22, 0x1d), p.diff_add_bg);
    try testing.expectEqual(Color.rgb(0x1a, 0x56, 0x3f), p.diff_add_gutter);
    try testing.expectEqual(Color.rgb(0x2e, 0x15, 0x1b), p.diff_remove_bg);
    try testing.expectEqual(Color.rgb(0x9d, 0x26, 0x40), p.diff_remove_gutter);
    try testing.expectEqual(Color.rgb(0x49, 0x34, 0x41), p.line_number);

    // Every one of the 40 HighlightRoles is mapped to a truecolor RGB in Targino.
    const roles = std.enums.values(wire.HighlightRole);
    try testing.expectEqual(@as(usize, 40), roles.len);
    for (roles) |role| {
        try testing.expectEqual(Color.Kind.rgb, p.code.get(role).kind);
    }
    try testing.expectEqual(Color.rgb(0xa1, 0x49, 0x5c), p.code.get(.keyword));
    try testing.expectEqual(Color.rgb(0xb1, 0x6d, 0x8a), p.code.get(.string));
    try testing.expectEqual(Color.rgb(0xd1, 0x6d, 0x8a), p.code.get(.number));
    try testing.expectEqual(Color.rgb(0xc5, 0x8d, 0x5d), p.code.get(.tag_tsx));

    // Terminal fallback uses only default or ANSI-16 palette indices.
    const term = palette(.terminal);
    try testing.expectEqual(Color.default, term.surface);
    try testing.expectEqual(Color.palette(2), term.success);
    for (roles) |role| {
        const col = term.code.get(role);
        try testing.expect(col.kind == .default or (col.kind == .palette and col.r < 16));
    }

    // Preset parsing defaults to targino and recognizes terminal.
    try testing.expectEqual(Preset.targino, Preset.parse("targino"));
    try testing.expectEqual(Preset.targino, Preset.parse(""));
    try testing.expectEqual(Preset.terminal, Preset.parse("terminal"));
}

test "tui u2 theme: write_sgr respects truecolor, palette_256, palette_16, and NO_COLOR" {
    const testing = std.testing;
    const style: Style = .{
        .fg = TARGINO.accent,
        .bg = TARGINO.surface,
        .mods = .{ .bold = true },
    };

    var buf: [128]u8 = undefined;
    var w: Writer = .fixed(&buf);
    _ = try write_sgr(&w, .{}, style, .truecolor);
    try testing.expectEqualStrings("\x1b[0;1;38;2;153;84;100;48;2;25;19;25m", w.buffered());

    w = .fixed(&buf);
    _ = try write_sgr(&w, .{}, style, .none);
    try testing.expectEqualStrings("\x1b[0;1m", w.buffered());

    w = .fixed(&buf);
    const active = try write_sgr(&w, .{}, style, .palette_16);
    try testing.expect(active.fg.kind == .palette and active.fg.r < 16);
    try testing.expect(active.bg.kind == .palette and active.bg.r < 16);
}
