//! Tests of the built-in themes: Targino against the values of its sources, the contrast of
//! each preset, and the ids of the `theme` setting.

const std = @import("std");
const TextField = @import("../controls/text_field.zig");
const tokens = @import("../tokens/tokens.zig");
const themes = @import("ymui").themes;
const command = @import("ymui").command;
const context = @import("ymui").context;
const renderer = @import("ymui").renderer;
const style = @import("ymui").style;
const text_input = TextField;
const Testing = @import("ymui").testing.Testing;

const testing = std.testing;
const Rgba = command.Rgba;
const ColorToken = command.ColorToken;
const CodeRole = command.CodeRole;

/// The least contrast of the text on the canvas (WCAG AA for body text).
const TEXT_CONTRAST_MIN = 4.5;
/// The least contrast of an icon and of the dim text (`muted`) on the canvas.
const DIM_CONTRAST_MIN = 3.0;
/// The least difference of one channel between the selection fill and the focus or hover fill.
const FILL_CHANNEL_DIFFERENCE_MIN = 8;

fn parse_hex(text: []const u8) !Rgba {
    if (text.len != 7 or text[0] != '#') return error.NotHex;
    const value = try std.fmt.parseInt(u24, text[1..], 16);
    return .{
        .r = @truncate(value >> 16),
        .g = @truncate(value >> 8),
        .b = @truncate(value),
        .a = 0xff,
    };
}

fn channel_linear(value: u8) f64 {
    const v = @as(f64, @floatFromInt(value)) / 255.0;
    return if (v <= 0.04045) v / 12.92 else std.math.pow(f64, (v + 0.055) / 1.055, 2.4);
}

/// The relative luminance of WCAG 2.
fn luminance(color: Rgba) f64 {
    return 0.2126 * channel_linear(color.r) + 0.7152 * channel_linear(color.g) +
        0.0722 * channel_linear(color.b);
}

/// The contrast ratio of WCAG 2: 1 to 21.
fn contrast(a: Rgba, b: Rgba) f64 {
    const high = @max(luminance(a), luminance(b));
    const low = @min(luminance(a), luminance(b));
    return (high + 0.05) / (low + 0.05);
}

fn channel_difference(a: Rgba, b: Rgba) u8 {
    const pairs = [3][2]u8{ .{ a.r, b.r }, .{ a.g, b.g }, .{ a.b, b.b } };
    var most: u8 = 0;
    for (pairs) |pair| most = @max(most, @max(pair[0], pair[1]) - @min(pair[0], pair[1]));
    return most;
}

// no reference test: user decision 12-02 (docs/lessons/decisions/
// a-failed-tool-s-output-body-is-danger-text-not-danger.md); the reference has no such color.
test "themes: each theme has a danger_text of muted with danger, apart from danger" {
    for (std.enums.values(themes.ThemeId)) |id| {
        errdefer std.debug.print("theme {t}\n", .{id});
        const theme = themes.theme(id);
        const danger = theme.rgba(.danger);
        const danger_text = theme.rgba(.danger_text);
        switch (theme.source) {
            // A terminal color is an ANSI index: a mix has no index, so the token keeps danger.
            .terminal => try testing.expectEqual(danger, danger_text),
            .rgb => {
                const muted = theme.rgba(.muted);
                const percent = themes.DANGER_TEXT_PERCENT;
                try testing.expectEqual(themes.mix(muted, danger, percent), danger_text);
                try testing.expect(!std.meta.eql(danger, danger_text));
            },
        }
    }
}

// User decision 12-22 (docs/lessons/decisions/targino-readable-ink-option-a.md).
test "themes: canonical themes name explicit accent roles; others repeat accent, strong and focus" {
    for (std.enums.values(themes.ThemeId)) |id| {
        errdefer std.debug.print("theme {t}\n", .{id});
        const theme = themes.theme(id);
        switch (id) {
            .targino => {
                try testing.expectEqual(try parse_hex("#c07585"), theme.rgba(.accent_text));
                try testing.expectEqual(try parse_hex("#ffffff"), theme.rgba(.accent_ink));
                try testing.expectEqual(try parse_hex("#7d4351"), theme.rgba(.accent_active));
                try testing.expect(!std.meta.eql(theme.rgba(.focus), theme.rgba(.accent_active)));
                // Recorded user decision 2026-12-22 & GUI goldens.
                try testing.expectEqual(try parse_hex("#8d817e"), theme.rgba(.muted));
                try testing.expectEqual(try parse_hex("#5d595d"), theme.rgba(.faint));
                try testing.expectEqual(try parse_hex("#af7c55"), theme.rgba(.warning));
            },
            else => {
                try testing.expectEqual(theme.rgba(.accent), theme.rgba(.accent_text));
                try testing.expectEqual(theme.rgba(.strong), theme.rgba(.accent_ink));
                try testing.expectEqual(theme.rgba(.focus), theme.rgba(.accent_active));
            },
        }
    }
    const classic = themes.canonical_theme(.classic_dark);
    try testing.expectEqual(try parse_hex("#6ca0e0"), classic.rgba(.accent_text));
    try testing.expectEqual(try parse_hex("#ffffff"), classic.rgba(.accent_ink));
    try testing.expectEqual(try parse_hex("#3a5b82"), classic.rgba(.accent_active));
    const light = themes.canonical_theme(.ymir_light);
    try testing.expectEqual(try parse_hex("#2560a8"), light.rgba(.accent_text));
    try testing.expectEqual(try parse_hex("#ffffff"), light.rgba(.accent_ink));
    try testing.expectEqual(try parse_hex("#205494"), light.rgba(.accent_active));
}

test "themes: 3 canonical themes enforce spec 1.1 color policy and WCAG AA contrast" {
    for (std.enums.values(themes.CanonicalTheme)) |id| {
        errdefer std.debug.print("canonical theme {t}\n", .{id});
        const built = themes.canonical_theme(id);
        const sem = themes.canonical_tokens(id);
        try testing.expectEqualDeep(sem, themes.tokens_of(&built));

        // 1. No green active toggles: track is plum-slate / blue-slate (never green-dominant).
        const green_dom = sem.toggle_on_bg.g > sem.toggle_on_bg.r and
            sem.toggle_on_bg.g > sem.toggle_on_bg.b;
        try testing.expect(!green_dom);
        try testing.expect(contrast(sem.toggle_on_knob, sem.toggle_on_bg) >= TEXT_CONTRAST_MIN);

        // 2. No bright/neon pink on danger or structure (#id is calm slate-blue).
        try testing.expect(sem.danger.r > sem.danger.g and sem.danger.r > sem.danger.b);
        try testing.expect(sem.danger.g >= sem.danger.b);
        try testing.expect(sem.badge_danger_fg.r > sem.badge_danger_fg.g);
        try testing.expect(sem.badge_danger_fg.g >= sem.badge_danger_fg.b);
        try testing.expect(sem.ink_id.b > sem.ink_id.r);

        // 3. High-contrast primary button shortcut badge token (pure white on Ymir Light).
        const kbd_cr = contrast(sem.btn_primary_kbd_fg, sem.btn_primary_kbd_bg);
        try testing.expect(kbd_cr >= TEXT_CONTRAST_MIN);
        if (id == .ymir_light) {
            try testing.expectEqual(try parse_hex("#ffffff"), sem.btn_primary_kbd_fg);
        }

        // 4. Theme-scoped tool_soft / tool_border match the theme's own tool RGB.
        try testing.expectEqual(sem.tool.r, sem.tool_soft.r);
        try testing.expectEqual(sem.tool.g, sem.tool_soft.g);
        try testing.expectEqual(sem.tool.b, sem.tool_soft.b);
        try testing.expectEqual(sem.tool.r, sem.tool_border.r);
        try testing.expectEqual(sem.tool.g, sem.tool_border.g);
        try testing.expectEqual(sem.tool.b, sem.tool_border.b);

        // 5. Strict 4-step ink hierarchy and WCAG AA (>= 4.5:1) across all surfaces & soft pills.
        if (built.tone == .dark) {
            try testing.expect(luminance(sem.strong) > luminance(sem.text));
            try testing.expect(luminance(sem.text) > luminance(sem.muted));
            try testing.expect(luminance(sem.muted) > luminance(sem.faint));
        } else {
            try testing.expect(luminance(sem.strong) < luminance(sem.text));
            try testing.expect(luminance(sem.text) < luminance(sem.muted));
            try testing.expect(luminance(sem.muted) < luminance(sem.faint));
        }
        const primary_surfaces = [_]Rgba{ sem.canvas, sem.surface_2, sem.raised };
        const all_surfaces = [_]Rgba{
            sem.canvas, sem.surface_2, sem.raised, sem.bubble, sem.hover, sem.selection,
        };
        for (all_surfaces) |surface| {
            try testing.expect(contrast(sem.strong, surface) >= TEXT_CONTRAST_MIN);
            try testing.expect(contrast(sem.text, surface) >= TEXT_CONTRAST_MIN);
        }
        // Muted passes WCAG AA across primary surfaces (and selection on Classic Dark / Light;
        // Targino #8d817e is locked by user decision 2026-12-22 at 5.00:1 on canvas, 4.68:1 raised).
        for (primary_surfaces) |surface| {
            try testing.expect(contrast(sem.muted, surface) >= TEXT_CONTRAST_MIN);
        }
        if (id != .targino) {
            try testing.expect(contrast(sem.muted, sem.selection) >= TEXT_CONTRAST_MIN);
            for (primary_surfaces) |surface| {
                try testing.expect(contrast(sem.faint, surface) >= TEXT_CONTRAST_MIN);
            }
        } else {
            // Targino semantic faint (#7d757c from tokens.css:92) stays distinct below #8d817e.
            try testing.expectEqual(try parse_hex("#7d757c"), sem.faint);
            try testing.expect(contrast(sem.faint, sem.canvas) >= 4.2);
        }
        const soft_pills = [_]struct { Rgba, Rgba }{
            .{ sem.accent, sem.accent_soft },
            .{ sem.tool, sem.tool_soft },
            .{ sem.success, sem.success_soft },
            .{ sem.warning, sem.warning_soft },
            .{ sem.danger, sem.danger_soft },
            .{ sem.purple, sem.purple_soft },
            .{ sem.img_chip_fg, sem.img_chip_bg },
            .{ sem.img_chip_fg, sem.img_chip_hover_bg },
        };
        for (soft_pills) |pill| {
            const bg = if (pill[1].a < 255)
                composite(pill[1], pill[1].a, sem.canvas)
            else
                pill[1];
            try testing.expect(contrast(pill[0], bg) >= TEXT_CONTRAST_MIN);
        }
        const pairs = [_]struct { Rgba, Rgba }{
            .{ sem.ink_id, sem.canvas },
            .{ sem.danger, sem.canvas },
            .{ sem.badge_neutral_fg, sem.badge_neutral_bg },
            .{ sem.badge_accent_fg, sem.badge_accent_bg },
            .{ sem.badge_success_fg, sem.badge_success_bg },
            .{ sem.badge_warn_fg, sem.badge_warn_bg },
            .{ sem.badge_danger_fg, sem.badge_danger_bg },
            .{ sem.btn_primary_fg, sem.btn_primary_bg },
            .{ sem.btn_primary_hover_fg, sem.btn_primary_hover_bg },
            .{ sem.btn_danger_fg, sem.btn_danger_bg },
            .{ sem.btn_danger_hover_fg, sem.btn_danger_hover_bg },
            .{ sem.btn_warn_fg, sem.btn_warn_bg },
            .{ sem.btn_warn_hover_fg, sem.btn_warn_hover_bg },
        };
        for (pairs) |pair| {
            try testing.expect(contrast(pair[0], pair[1]) >= TEXT_CONTRAST_MIN);
        }
    }

    // 6. Titan token sources compile in pixel/cell units and satisfy WCAG AA on every recipe pair.
    const sources = [_]struct { source: tokens.ThemeSource, mode: tokens.ThemeMode }{
        .{ .source = tokens.targino_dark_source(), .mode = .dark },
        .{ .source = tokens.classic_dark_source(), .mode = .dark },
        .{ .source = tokens.ymir_light_source(), .mode = .light },
    };
    const recipe_pairs = [_]struct { tokens.ColorRole, tokens.ColorRole }{
        .{ .ink_on_accent, .accent_bg },
        .{ .ink_on_accent, .accent_bg_hover },
        .{ .ink_on_accent, .accent_bg_active },
        .{ .ink_on_accent, .danger_bg },
        .{ .ink_on_accent, .danger_bg_hover },
        .{ .ink_on_accent, .success_bg },
        .{ .canvas, .warning_bg },
        .{ .ink, .neutral_bg },
        .{ .ink_muted, .neutral_bg },
        .{ .toggle_on_knob, .toggle_on_bg },
        .{ .btn_primary_kbd_fg, .btn_primary_kbd_bg },
    };
    for (sources) |entry| {
        for ([_]tokens.Unit{ .pixel, .cell }) |unit| {
            const compiled = try tokens.CompiledTheme.compile(&entry.source, .{
                .mode = entry.mode,
                .unit = unit,
            });
            try testing.expect(compiled.color(.toggle_on_bg).a == 255);
            try testing.expect(compiled.color(.btn_primary_kbd_fg).a == 255);
            for (recipe_pairs) |pair| {
                const fg = compiled.color(pair[0]);
                const bg = compiled.color(pair[1]);
                try testing.expect(contrast(fg, bg) >= TEXT_CONTRAST_MIN);
            }
        }
    }
}

test "themes: tokens_of reflects contrast adjustments and user color overrides" {
    for (std.enums.values(themes.CanonicalTheme)) |id| {
        const base = themes.canonical_theme(id);
        const base_sem = themes.tokens_of(&base);

        // Contrast changes text/muted/faint/border while leaving background and accent intact.
        const high = themes.canonical_theme_at_contrast(id, 150);
        const high_sem = themes.tokens_of(&high);
        try testing.expectEqual(high.rgba(.text), high_sem.text);
        try testing.expectEqual(high.rgba(.muted), high_sem.muted);
        try testing.expectEqual(high.rgba(.faint), high_sem.faint);
        try testing.expectEqual(high.rgba(.border), high_sem.border);
        try testing.expectEqual(high.rgba(.muted), high_sem.badge_neutral_fg);
        try testing.expectEqual(high.rgba(.muted), high_sem.toggle_off_knob);
        try testing.expect(!std.meta.eql(base_sem.muted, high_sem.muted));

        // User overrides to text/danger (without touching background or accent) also propagate.
        var custom = base;
        const custom_danger = try parse_hex("#e04020");
        const custom_muted = try parse_hex("#b0b8c0");
        custom.colors.set(.danger, custom_danger);
        custom.colors.set(.muted, custom_muted);
        const custom_sem = themes.tokens_of(&custom);
        try testing.expectEqual(custom_danger, custom_sem.danger);
        try testing.expectEqual(custom_danger, custom_sem.badge_danger_fg);
        try testing.expectEqual(custom_muted, custom_sem.muted);
        try testing.expectEqual(custom_muted, custom_sem.badge_neutral_fg);
    }
}

test "themes: each enabled style state of Targino has readable ink on its composited fill" {
    const theme = themes.theme(.targino);
    const states = [_]style.States{
        .{},
        .{ .hover = true },
        .{ .hover = true, .active = true },
        .{ .active = true },
        .{ .focus = true },
        .{ .on = true },
        .{ .on = true, .hover = true, .active = true },
        .{ .invalid = true },
    };
    for (std.enums.values(style.StyleId)) |id| {
        if (style.paints_knob(id)) continue;
        for (states) |state| {
            const look = theme.style_of(id).resolve(state);
            if (look.text == .none) continue;
            for ([_]ColorToken{ .background, .surface, .raised }) |canvas| {
                errdefer std.debug.print("{t} {any} on {t}\n", .{ id, state, canvas });
                const below = theme.rgba(canvas);
                const fill = if (look.fill == .none)
                    below
                else
                    composite(theme.rgba(look.fill), look.fill_opacity, below);
                try testing.expect(contrast(theme.rgba(look.text), fill) >= TEXT_CONTRAST_MIN);
            }
        }
    }
}

test "themes: a danger button and a segment of Targino have distinct rest, hover and press fills" {
    const theme = themes.theme(.targino);
    const states = [_]style.States{ .{}, .{ .hover = true }, .{ .hover = true, .active = true } };
    // A segment stands on the input fill of its group.
    const rows = [_]struct { style.StyleId, ColorToken }{
        .{ .danger, .background }, .{ .danger, .raised }, .{ .segment, .input },
    };
    for (rows) |row| {
        const id, const canvas = row;
        errdefer std.debug.print("{t} on {t}\n", .{ id, canvas });
        const below = theme.rgba(canvas);
        var fills: [states.len]Rgba = undefined;
        for (&fills, states) |*fill, state| {
            const look = theme.style_of(id).resolve(state);
            fill.* = if (look.fill == .none)
                below
            else
                composite(theme.rgba(look.fill), look.fill_opacity, below);
        }
        for ([_][2]usize{ .{ 0, 1 }, .{ 1, 2 }, .{ 0, 2 } }) |pair| {
            const difference = channel_difference(fills[pair[0]], fills[pair[1]]);
            try testing.expect(difference >= FILL_CHANNEL_DIFFERENCE_MIN);
        }
    }
}

test "themes: accent text and icons of Targino are readable on the fills of a row" {
    const theme = themes.theme(.targino);
    for ([_]ColorToken{ .background, .surface, .raised, .hover, .selection }) |fill| {
        errdefer std.debug.print("{t}\n", .{fill});
        const below = theme.rgba(fill);
        try testing.expect(contrast(theme.rgba(.accent_text), below) >= TEXT_CONTRAST_MIN);
        // A selected row takes the accent text color for its icons also.
        if (fill == .selection) continue;
        try testing.expect(contrast(theme.rgba(.accent), below) >= DIM_CONTRAST_MIN);
    }
}

fn composite(over: Rgba, opacity: u8, below: Rgba) Rgba {
    return .{
        .r = blend(over.r, opacity, below.r),
        .g = blend(over.g, opacity, below.g),
        .b = blend(over.b, opacity, below.b),
        .a = 255,
    };
}

fn blend(over: u8, opacity: u8, below: u8) u8 {
    const sum = @as(u32, over) * opacity + @as(u32, below) * (255 - opacity);
    return @intCast(@divFloor(sum + 127, 255));
}

test "themes: each preset has a tool ink distinct from muted" {
    for (std.enums.values(themes.ThemeId)) |id| {
        errdefer std.debug.print("{t}\n", .{id});
        const theme = themes.theme(id);
        const tool = theme.rgba(.tool);
        const muted = theme.rgba(.muted);
        try testing.expectEqual(@as(u8, 0xff), tool.a);
        try testing.expect(!std.meta.eql(tool, muted));
        if (theme.source == .rgb) {
            const canvas = theme.rgba(.background);
            try testing.expect(contrast(tool, canvas) >= DIM_CONTRAST_MIN);
        }
    }
}

test "themes: Targino has the values of its source table" {
    const targino = themes.preset(.targino);
    // The role, then the value of the source table (Zed keys for the UI; the keys of the
    // theme's own adaptation for danger, success, warning and the diff fills).
    const ui_rows = [_]struct { ColorToken, []const u8 }{
        .{ .background, "#121112" }, // background, panel.background, editor.background
        .{ .surface, "#121112" }, // panel.background (user decision: Option A theme)
        .{ .raised, "#191319" }, // elevated_surface.background
        .{ .title_bar, "#191319" }, // title_bar.background
        .{ .tab_bar, "#191319" }, // tab_bar.background
        .{ .tab_active, "#121112" }, // panel.background: the content (user decision 12-02)
        .{ .border, "#382536" }, // border
        .{ .text, "#a98d92" }, // text
        .{ .focus, "#a98d92" }, // text (the focus ring)
        .{ .muted, "#8d817e" }, // user 12-22: 5.0:1 on canvas (zed text.muted is 3.97:1)
        .{ .faint, "#5d595d" }, // zed icon.disabled, text.disabled
        .{ .strong, "#c2adb0" }, // terminal.bright_foreground
        .{ .hover, "#20151f" }, // element.hover
        .{ .selection, "#291c28" }, // element.selected
        .{ .text_selection, "#2d1524" }, // element.selection_background
        .{ .accent, "#995464" }, // text.accent
        .{ .danger, "#e2786e" }, // warm coral-red danger (spec 1.1)
        .{ .success, "#82af5f" }, // add
        .{ .warning, "#af7c55" }, // warn
        .{ .diff_add, "#14221d" }, // editor.diff_hunk.added.background over the editor
        .{ .diff_remove, "#2e151b" }, // editor.diff_hunk.deleted.background over the editor
        .{ .line_number, "#493441" }, // targino.nvim LineNr (init.lua:42-44)
        .{ .line_number_active, "#a1495c" }, // targino.nvim CursorLineNr fg (init.lua:45)
        .{ .line_active_bg, "#291c28" }, // targino.nvim CursorLine, CursorLineNr bg (27,45)
    };
    for (ui_rows) |row| {
        errdefer std.debug.print("{t}\n", .{row[0]});
        try testing.expectEqual(try parse_hex(row[1]), targino.colors.get(row[0]));
    }
    // no reference test: user decision (lesson 164) docs/lessons/decisions/
    // targino-syntax-and-line-number-colours-come-from-targino-nvi.md (targino.nvim init.lua:77)
    try testing.expectEqual(try parse_hex("#2d1524"), targino.diff_selection_bg.?);
    try testing.expect(themes.theme(.nord).diff_selection_bg == null);
    // The active tab and the content pane under it are one surface (user decision 12-02).
    const theme = themes.theme(.targino);
    try testing.expectEqual(theme.rgba(theme.panel_fill), theme.rgba(.tab_active));
    // no reference test: user decision (lesson 164) docs/lessons/decisions/
    // targino-syntax-and-line-number-colours-come-from-targino-nvi.md (targino.nvim init.lua:200)
    // The tree-sitter groups of targino.nvim: a row for each role.
    const code_rows = [_]struct { CodeRole, []const u8 }{
        .{ .plain, "#a98d92" }, // Normal, @variable (init.lua:14,214)
        .{ .keyword, "#a1495c" }, // @keyword (init.lua:208)
        .{ .keyword_control, "#794966" }, // @keyword.return, .conditional, .repeat (210,250-253)
        .{ .keyword_import, "#96674e" }, // @keyword.import (init.lua:201)
        .{ .type, "#806292" }, // @type (init.lua:225)
        .{ .function, "#c58d5d" }, // @function, @function.call, @function.builtin (230,264-265)
        .{ .constant, "#a8899c" }, // @constant (init.lua:243)
        .{ .constant_builtin, "#9b668f" }, // @constant.builtin (init.lua:244)
        .{ .string, "#b16d8a" }, // @string (init.lua:204)
        .{ .string_escape, "#794966" }, // @string.escape (init.lua:206)
        .{ .number, "#d16d8a" }, // @number (init.lua:240)
        .{ .boolean, "#d16d8a" }, // @boolean (init.lua:242)
        .{ .comment, "#445544" }, // @comment (init.lua:263)
        .{ .punctuation, "#794966" }, // @punctuation.delimiter, .special (init.lua:246,248)
        .{ .punct_bracket, "#95667c" }, // @punctuation.bracket (init.lua:247)
        .{ .variable_builtin, "#806292" }, // @variable.builtin (init.lua:215)
        .{ .property, "#926c83" }, // @property, @variable.member (init.lua:236-237)
        .{ .attribute, "#a8899c" }, // @attribute (init.lua:219)
        .{ .operator, "#794966" }, // @operator (init.lua:249)
        .{ .keyword_operator, "#794966" }, // @keyword.operator (init.lua:212)
        .{ .keyword_directive, "#95667c" }, // @keyword.directive (init.lua:213)
        .{ .punct_delimiter, "#794966" }, // @punctuation.delimiter (init.lua:246)
        .{ .punct_special, "#794966" }, // @punctuation.special (init.lua:248)
        .{ .string_special, "#95667c" }, // @string.special (init.lua:207)
        .{ .function_macro, "#9b668f" }, // @function.macro (init.lua:231)
        .{ .namespace, "#8f5e7b" }, // @namespace (init.lua:224)
        .{ .module, "#806292" }, // @module (init.lua:226)
        .{ .label, "#96516e" }, // @label (init.lua:256)
        .{ .macro, "#926c83" }, // @macro (init.lua:257)
        .{ .todo, "#af655a" }, // @todo (init.lua:258)
        .{ .debug, "#794966" }, // @debug (init.lua:260)
        .{ .lifetime, "#9b668f" }, // @storageclass.lifetime (init.lua:262)
        .{ .text_literal, "#9f8d8c" }, // @text.literal (init.lua:267)
        .{ .text_uri, "#b16d8a" }, // @text.uri (init.lua:223)
        .{ .parameter, "#a98d92" }, // @variable.parameter (init.lua:238)
        .{ .parameter_reference, "#9f8d8c" }, // @variable.parameter.reference (init.lua:239)
        .{ .tag, "#a1495c" }, // @tag, @tag.builtin (init.lua:270-271)
        .{ .tag_delimiter, "#95667c" }, // @tag.delimiter (init.lua:217)
        .{ .tag_attribute, "#926c83" }, // @tag.attribute (init.lua:273)
        .{ .tag_tsx, "#c58d5d" }, // @tag.tsx (init.lua:272)
    };
    try testing.expectEqual(@typeInfo(CodeRole).@"enum".field_names.len - 1, code_rows.len);
    for (code_rows) |row| {
        errdefer std.debug.print("{t}\n", .{row[0]});
        try testing.expectEqual(try parse_hex(row[1]), targino.code.get(row[0]));
    }
    // No readability floor changes the dark code colors.
    const comment: Rgba = .{ .r = 0x44, .g = 0x55, .b = 0x44, .a = 0xff };
    try testing.expectEqual(comment, targino.code.get(.comment));
    const keyword_control: Rgba = .{ .r = 0x79, .g = 0x49, .b = 0x66, .a = 0xff };
    try testing.expectEqual(keyword_control, targino.code.get(.keyword_control));
}

// no reference test: user 12-01, the diff colors of the owner's Zed theme (targino.json:
// editor.diff_hunk.added.background #1a563f40, deleted.background #9d264033 over
// editor.background #121112; version_control.added #1a563f, version_control.deleted #9d2640)
test "themes: Targino diff lines take the hunk colors of its Zed theme" {
    const targino = themes.theme(.targino);
    try testing.expectEqual(try parse_hex("#14221d"), targino.colors.get(.diff_add));
    try testing.expectEqual(try parse_hex("#2e151b"), targino.colors.get(.diff_remove));
    try testing.expectEqual(try parse_hex("#1a563f"), targino.diff_add_ink.?);
    try testing.expectEqual(try parse_hex("#9d2640"), targino.diff_remove_ink.?);
    // The other presets keep the mixed fill and the success and danger inks.
    const mocha = themes.theme(.catppuccin_mocha);
    try testing.expectEqual(null, mocha.diff_add_ink);
    try testing.expectEqual(null, mocha.diff_remove_ink);
}

test "themes: only Targino overrides the success notice border" {
    for (std.enums.values(themes.ThemeId)) |id| {
        const chosen = themes.theme(id);
        if (id == .targino) {
            try testing.expectEqual(try parse_hex("#887589"), chosen.notice_success_border.?);
            try testing.expectEqual(try parse_hex("#82af5f"), chosen.rgba(.success));
        } else {
            try testing.expectEqual(null, chosen.notice_success_border);
        }
    }
}

test "themes: presets have readable text, dim text, and distinct selection" {
    for (std.enums.values(themes.ThemeId)) |id| {
        const chosen = themes.preset(id);
        // The terminal's own colors are the terminal's: the TUI tests check their attributes.
        if (chosen.source == .terminal) continue;
        errdefer std.debug.print("{t}\n", .{id});
        const canvas = chosen.colors.get(.background);
        // UI text roles only: code colors keep the values of their sources.
        try testing.expect(contrast(chosen.colors.get(.text), canvas) >= TEXT_CONTRAST_MIN);
        try testing.expect(contrast(chosen.colors.get(.muted), canvas) >= DIM_CONTRAST_MIN);
        switch (id) {
            .alduin,
            .asciinema,
            .aurora_light,
            .ayu_dark,
            .ayu_light,
            .everforest_light,
            .fahrenheit,
            .flexoki_dark,
            .flexoki_light,
            .harper,
            .hybrid_dark,
            .hybrid_light,
            .jellybeans,
            .macos_classic_dark,
            .macos_classic_light,
            .mellifluous_dark,
            .mellifluous_light,
            .molokai_dark,
            .molokai_light,
            .spaceduck,
            .tokyo_moon,
            .twilight,
            => {
                for ([_]ColorToken{ .background, .surface, .raised, .input, .bubble, .code }) |t| {
                    errdefer std.debug.print("Surface {t}\n", .{t});
                    const fill = chosen.colors.get(t);
                    try testing.expect(
                        contrast(chosen.colors.get(.text), fill) >= TEXT_CONTRAST_MIN,
                    );
                    try testing.expect(
                        contrast(chosen.colors.get(.faint_text), fill) >= TEXT_CONTRAST_MIN,
                    );
                    try testing.expect(
                        contrast(chosen.colors.get(.muted), fill) >= DIM_CONTRAST_MIN,
                    );
                }
            },
            else => {},
        }
        const selection = chosen.colors.get(.selection);
        for ([_]ColorToken{ .hover, .focus }) |token| {
            const other = chosen.colors.get(token);
            try testing.expect(channel_difference(selection, other) >= FILL_CHANNEL_DIFFERENCE_MIN);
        }
    }
}

test "themes: presets have opaque code colors and ANSI 16 terminal colors" {
    for (std.enums.values(themes.ThemeId)) |id| {
        const chosen = themes.preset(id);
        errdefer std.debug.print("{t}\n", .{id});
        for (std.enums.values(CodeRole)) |role| {
            if (role == .none) continue;
            errdefer std.debug.print("{t}\n", .{role});
            const color = chosen.code.get(role);
            if (chosen.source == .terminal) {
                var ansi = color.a == 1;
                for (themes.ANSI_16) |entry| {
                    if (std.meta.eql(entry, color)) ansi = true;
                }
                try testing.expect(ansi);
            } else {
                try testing.expectEqual(0xff, color.a);
            }
        }
    }
}

test "themes: an id parses from its name in the setting; another name is no id" {
    for (std.enums.values(themes.ThemeId)) |id| {
        try testing.expectEqual(id, themes.parse(themes.id_name(id)).?);
    }
    try testing.expectEqual(null, themes.parse("Targino"));
    try testing.expectEqual(null, themes.parse(""));
    try testing.expectEqual(null, themes.parse("no_such_theme"));
}

test "themes: the window default is Targino; Catppuccin Mocha keeps its palette values" {
    try testing.expectEqual(themes.ThemeId.targino, themes.default_of(.window));
    try testing.expectEqualDeep(themes.theme(.targino), command.Theme.default);
    const mocha = themes.theme(.catppuccin_mocha);
    try testing.expectEqual(try parse_hex("#1e1e2e"), mocha.rgba(.background)); // base
    try testing.expectEqual(try parse_hex("#cdd6f4"), mocha.rgba(.text)); // text
    try testing.expectEqual(try parse_hex("#a6adc8"), mocha.rgba(.muted)); // subtext0
    try testing.expectEqual(try parse_hex("#cba6f7"), mocha.code.get(.keyword)); // mauve
    try testing.expectEqual(command.ColorSource.rgb, mocha.source);
}

const FocusedField = struct {
    buffer: *text_input.TextBuffer,

    pub fn run(screen: FocusedField, ctx: *context.Context) context.Error!void {
        _ = try TextField.new(.none).value(screen.buffer)
            .focus(true)
            .show(ctx, @src());
    }
};

/// The caret color of a frame with a focused input on the theme `id`.
fn caret_color_of(id: themes.ThemeId) !Rgba {
    const gpa = testing.allocator;
    const ctx = try context.Context.create(gpa, .{ .theme = themes.theme(id) });
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(20, 3));
    defer t.deinit();
    var bytes: [16]u8 = undefined;
    var buffer: text_input.TextBuffer = .init(&bytes);
    try buffer.set("hi");
    const screen: FocusedField = .{ .buffer = &buffer };
    _ = try t.settle(ctx, screen);
    const frame = try renderer.run_frame(ctx, &t, screen);
    try testing.expect(frame.extras.caret != null);
    return frame.caret_color;
}

test "themes: the caret takes the text color of the theme in force, on Targino #a98d92" {
    // The reference draws the caret of a text input and of the composer in the theme's text
    // color; Targino's text is #a98d92 (zed text).
    try testing.expectEqual(try parse_hex("#a98d92"), try caret_color_of(.targino));
    // Not the default theme's text: another theme gives its own.
    try testing.expectEqual(try parse_hex("#cdd6f4"), try caret_color_of(.catppuccin_mocha));
}

test "themes: Tokyo Night and Gruvbox keep the values of their sources" {
    const rows = [_]struct { themes.ThemeId, ColorToken, []const u8 }{
        .{ .tokyo_night, .background, "#1a1b26" }, // bg
        .{ .tokyo_night_storm, .background, "#24283b" },
        .{ .tokyo_night_day, .background, "#e1e2e7" },
        .{ .tokyo_night_day, .text, "#3760bf" }, // fg
        .{ .gruvbox_dark, .background, "#282828" }, // dark0
        .{ .gruvbox_dark, .text, "#ebdbb2" }, // light1
        .{ .gruvbox_light, .background, "#fbf1c7" }, // light0
        .{ .gruvbox_light, .text, "#3c3836" }, // dark1
    };
    for (rows) |row| {
        try testing.expectEqual(try parse_hex(row[2]), themes.preset(row[0]).colors.get(row[1]));
    }
    const code_rows = [_]struct { themes.ThemeId, CodeRole, []const u8 }{
        .{ .tokyo_night, .keyword, "#9d7cd8" }, // @keyword: purple
        .{ .tokyo_night_storm, .string, "#9ece6a" }, // String: green
        .{ .tokyo_night_day, .function, "#2e7de9" }, // Function: blue
        .{ .gruvbox_dark, .keyword, "#fb4934" }, // Keyword: bright_red
        .{ .gruvbox_light, .type, "#b57614" }, // Type: faded_yellow
    };
    for (code_rows) |row| {
        try testing.expectEqual(try parse_hex(row[2]), themes.preset(row[0]).code.get(row[1]));
    }
}

test "themes: the window renderer separates ink, edges and fills on Mocha" {
    const theme = &themes.theme(.catppuccin_mocha);
    const rows = [_]struct { ColorToken, []const u8 }{
        .{ .input, "#151520" },          .{ .bubble, "#232331" },
        .{ .border, "#282938" },         .{ .border_focus, "#424455" },
        .{ .focus, "#5c76a5" },          .{ .faint_text, "#9399b2" },
        .{ .off, "#7d8299" },            .{ .splitter, "#4b4d5f" },
        .{ .code, "#1f202d" },           .{ .tab_hover, "#1d1e2b" },
        .{ .text_selection, "#4d4f63" },
    };
    for (rows) |row| try testing.expectEqual(try parse_hex(row[1]), theme.rgba(row[0]));
    for ([_]ColorToken{ .background, .input, .surface }) |fill| {
        try testing.expect(contrast(theme.rgba(.focus), theme.rgba(fill)) >= 3);
    }
    for ([_]ColorToken{ .background, .input, .surface, .code, .bubble }) |fill| {
        try testing.expect(contrast(theme.rgba(.faint_text), theme.rgba(fill)) >= 4.5);
    }
    try testing.expect(contrast(theme.rgba(.border), theme.rgba(.surface)) <= 1.252);
    try testing.expect(luminance(theme.rgba(.border_focus)) > luminance(theme.rgba(.border)));
    try testing.expect(luminance(theme.rgba(.focus)) > luminance(theme.rgba(.border_focus)));
}

// no reference test: user decision 2026-11-29, docs/lessons/decision/
// gui-diff-colors-light-red-green-tint-solid-sign-bar-syntax-c.md (approved difference from the
// reference): the line fill is the theme's green or red at 10 % over the panel fill, and every
// syntax color keeps a WCAG ratio of 4.5 or more on both fills.
// no reference test: git grep -i 'mocha\|catppuccin' a0301b53d
// -- '*_test.odin' finds none.
test "themes: Mocha diff lines are a light tint that keeps every syntax color readable" {
    const theme = themes.theme(.catppuccin_mocha);
    const panel = theme.rgba(theme.panel_fill);
    const fills = [_]struct { ColorToken, ColorToken }{
        .{ .diff_add, .success },
        .{ .diff_remove, .danger },
    };
    for (fills) |pair| {
        const fill = theme.rgba(pair[0]);
        try testing.expectEqual(themes.mix(panel, theme.rgba(pair[1]), 10), fill);
        for (std.enums.values(CodeRole)) |role| {
            if (role == .none) continue;
            errdefer std.debug.print("{t} on {t}\n", .{ role, pair[0] });
            try testing.expect(contrast(theme.code.get(role), fill) >= TEXT_CONTRAST_MIN);
        }
    }
}

// no reference test: the chrome roles (title_bar, tab_bar, tab_active, tab_outline) are user
// decisions (lessons 166 and 170, docs/lessons/decisions/), not reference behavior.
test "themes: all presets supply chrome roles and contrast keeps unset edges and fills" {
    for (std.enums.values(themes.ThemeId)) |id| {
        const base = themes.theme(id);
        try testing.expectEqualDeep(base, themes.theme_at_contrast(id, 100));
        for (std.enums.values(ColorToken)) |token| switch (token) {
            .clear, .none, .pane_border => try testing.expectEqual(0, base.rgba(token).a),
            // Only macOS Classic Dark turns the tab outline on.
            .tab_outline => {
                const on = base.rgba(token).a != 0;
                try testing.expectEqual(id == .macos_classic_dark, on);
            },
            else => try testing.expect(base.rgba(token).a != 0),
        };
        const half = themes.theme_at_contrast(id, 50);
        try testing.expectEqual(base.rgba(.input), half.rgba(.input));
        try testing.expectEqual(base.rgba(.pane_border), half.rgba(.pane_border));
        if (base.source == .terminal) {
            try testing.expectEqualDeep(base, half);
        } else {
            const mid = themes.mix(base.rgba(.surface), base.rgba(.text), 50);
            try testing.expectEqual(mid, half.text_rgba(.text, .none));
        }
    }
    const boosted = themes.theme_at_contrast(.catppuccin_mocha, 150);
    try testing.expectEqual(try parse_hex("#ffffff"), boosted.rgba(.text));
    try testing.expectEqual(try parse_hex("#65687c"), boosted.rgba(.splitter));
}

test "themes: mix rounds to the nearest" {
    const black: Rgba = .{ .a = 0xff };
    const white: Rgba = .{ .r = 255, .g = 255, .b = 255, .a = 0xff };
    const quarter: Rgba = .{ .r = 64, .g = 64, .b = 64, .a = 0xff };
    try testing.expectEqual(quarter, themes.mix(black, white, 25));
    try testing.expectEqual(white, themes.mix(black, white, 100));
    try testing.expectEqual(black, themes.mix(black, white, 0));
}

test "ymui themes: the gallery shows preset swatches and switches the preview" {
    const GalleryKit = @import("gallery_kit.zig");
    const Metrics = @import("ymui").metrics.Metrics;
    const modes = [_]Metrics{ .cells(112, 32), .pixels(.{ .width = 1120, .height = 720 }, 1) };
    for (modes) |mode| {
        const gpa = testing.allocator;
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var view: Testing = .init(gpa, mode);
        defer view.deinit();
        var kit: GalleryKit = .{ .page = .themes };
        try testing.expectEqual(themes.ThemeId.targino, kit.themes_active);
        _ = try view.settle(ctx, &kit);
        const frame = try renderer.run_frame(ctx, &view, &kit);
        const mocha = themes.theme(.catppuccin_mocha);
        const chip_color = mocha.rgba(.background);
        try testing.expect(!std.meta.eql(chip_color, ctx.options.theme.rgba(.background)));
        try testing.expect(frame.commands.len <= ctx.options.commands_max);
        var found_chip = false;
        for (frame.commands) |command_item| {
            if (command_item.kind != .rectangle) continue;
            if (!std.meta.eql(command_item.kind.rectangle.color, chip_color)) continue;
            try testing.expect(command_item.box.width > 0);
            try testing.expectEqual(mode.line, command_item.box.height);
            found_chip = true;
            break;
        }
        try testing.expect(found_chip);
        try view.click_tag(ctx, "catppuccin_mocha");
        _ = try view.settle(ctx, &kit);
        try testing.expectEqual(themes.ThemeId.catppuccin_mocha, kit.themes_active);
        try testing.expectEqualDeep(mocha, ctx.options.theme);
        const active_label = "\"Catppuccin Mocha\" tag=theme_active";
        try testing.expect(std.mem.find(u8, view.recorded(), active_label) != null);
    }
}
