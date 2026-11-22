//! The built-in themes: an id per preset and a table of palettes, all comptime data. A preset
//! gives each UI color (`ColorToken`) and each code color (`CodeRole`) its RGBA. The id of the
//! chosen preset is the `theme` setting; a front end converts its text to an id where it comes
//! in (`parse`) and keeps the id.
//!
//! A palette from another project maps to the roles by the rule of its family, which comes
//! from the project's own style guide; the comment of each family states it. The licences are
//! in licenses/ and THIRD_PARTY.md.

const std = @import("std");
const command = @import("command.zig");

const Rgba = command.Rgba;
const ColorToken = command.ColorToken;
const CodeRole = command.CodeRole;
const Theme = command.Theme;

pub const Colors = std.EnumArray(ColorToken, Rgba);
pub const Code = std.EnumArray(CodeRole, Rgba);

/// The presets, in the order a list shows them.
pub const ThemeId = enum(u8) {
    terminal,
    targino,
    catppuccin_mocha,
    catppuccin_macchiato,
    catppuccin_frappe,
    catppuccin_latte,
};

/// A dark theme has light text on a dark canvas; a light theme the reverse.
pub const Tone = enum(u8) { dark, light };

/// The front ends that list a preset: `terminal_only` uses the terminal's own colors, which a
/// window does not have.
pub const Reach = enum(u8) { all, terminal_only };

/// The kind of front end that shows a theme.
pub const Host = enum(u8) { terminal, window };

/// The preset a front end shows when the setting names none, or one it does not list.
pub fn default_of(host: Host) ThemeId {
    return switch (host) {
        .terminal => .terminal,
        .window => .catppuccin_mocha,
    };
}

/// A front end of `host` lists the preset `id`.
pub fn listed(id: ThemeId, host: Host) bool {
    return switch (preset(id).reach) {
        .all => true,
        .terminal_only => host == .terminal,
    };
}

pub const Preset = struct {
    name: []const u8,
    tone: Tone,
    reach: Reach = .all,
    source: command.ColorSource = .rgb,
    colors: Colors,
    code: Code,
};

/// The 16 ANSI colors as most terminals set them (xterm defaults). The `terminal` preset names
/// a terminal color by its value here; a terminal shows it as its index.
pub const ANSI_16 = [16]Rgba{
    rgb(0, 0, 0),       rgb(205, 0, 0),   rgb(0, 205, 0),   rgb(205, 205, 0),
    rgb(0, 0, 238),     rgb(205, 0, 205), rgb(0, 205, 205), rgb(229, 229, 229),
    rgb(127, 127, 127), rgb(255, 0, 0),   rgb(0, 255, 0),   rgb(255, 255, 0),
    rgb(92, 92, 255),   rgb(255, 0, 255), rgb(0, 255, 255), rgb(255, 255, 255),
};

/// The terminal's default color (SGR 39 and 49). Alpha 1, not 0: the layout keeps a fill of
/// this color, so a popup still covers what is under it.
const TERMINAL_DEFAULT: Rgba = .{ .a = 1 };

pub const PRESETS: std.EnumArray(ThemeId, Preset) = .init(.{
    .terminal = TERMINAL,
    .targino = TARGINO,
    .catppuccin_mocha = catppuccin(CATPPUCCIN_MOCHA, "Catppuccin Mocha", .dark),
    .catppuccin_macchiato = catppuccin(CATPPUCCIN_MACCHIATO, "Catppuccin Macchiato", .dark),
    .catppuccin_frappe = catppuccin(CATPPUCCIN_FRAPPE, "Catppuccin Frappé", .dark),
    .catppuccin_latte = catppuccin(CATPPUCCIN_LATTE, "Catppuccin Latte", .light),
});

pub fn preset(id: ThemeId) *const Preset {
    return PRESETS.getPtrConst(id);
}

/// The theme of a preset, with the default styles.
pub fn theme(id: ThemeId) Theme {
    const chosen = preset(id);
    return .{ .colors = chosen.colors, .code = chosen.code, .source = chosen.source };
}

/// The id of a setting's text; null: no preset has that id.
pub fn parse(text: []const u8) ?ThemeId {
    return std.meta.stringToEnum(ThemeId, text);
}

/// The text of an id in the `theme` setting.
pub fn id_name(id: ThemeId) []const u8 {
    return @tagName(id);
}

fn rgb(r: u8, g: u8, b: u8) Rgba {
    return .{ .r = r, .g = g, .b = b, .a = 0xff };
}

/// An opaque color from `#rrggbb`.
pub fn hex(comptime text: []const u8) Rgba {
    comptime {
        @setEvalBranchQuota(100_000);
        if (text.len != 7 or text[0] != '#') @compileError("not #rrggbb: " ++ text);
        const value = std.fmt.parseInt(u24, text[1..], 16) catch @compileError("not hex: " ++ text);
        return rgb(@truncate(value >> 16), @truncate(value >> 8), @truncate(value));
    }
}

/// `top` at `percent` over `base`, opaque, rounded to the nearest.
pub fn mix(base: Rgba, top: Rgba, percent: u8) Rgba {
    std.debug.assert(percent <= 100);
    const parts = [3][2]u8{ .{ base.r, top.r }, .{ base.g, top.g }, .{ base.b, top.b } };
    var out: [3]u8 = undefined;
    for (parts, &out) |part, *channel| {
        const sum = @as(u32, part[1]) * percent + @as(u32, part[0]) * (100 - percent);
        channel.* = @intCast(@divFloor(sum + 50, 100));
    }
    return rgb(out[0], out[1], out[2]);
}

fn with_alpha(color: Rgba, alpha: u8) Rgba {
    var result = color;
    result.a = alpha;
    return result;
}

/// The terminal's own colors: the canvas, the text and the surfaces are the terminal's
/// default; the accents, the diff fills and the code are ANSI colors; a selection is a fill
/// that a terminal shows in reverse video, and the focus fill (`hover`) has no color, which a
/// terminal shows as an underline.
const TERMINAL: Preset = .{
    .name = "Terminal",
    .tone = .dark,
    .reach = .terminal_only,
    .source = .terminal,
    .colors = .init(.{
        .none = .{},
        .background = TERMINAL_DEFAULT,
        .surface = TERMINAL_DEFAULT,
        .raised = TERMINAL_DEFAULT,
        .border = ANSI_16[8],
        .text = TERMINAL_DEFAULT,
        .muted = ANSI_16[8],
        .accent = ANSI_16[4],
        .focus = ANSI_16[6],
        .danger = ANSI_16[1],
        .success = ANSI_16[2],
        .warning = ANSI_16[3],
        .selection = ANSI_16[7],
        .text_selection = ANSI_16[4],
        .diff_add = ANSI_16[2],
        .diff_remove = ANSI_16[1],
        .hover = TERMINAL_DEFAULT,
        .strong = TERMINAL_DEFAULT,
        .faint = ANSI_16[8],
        .scrim = TERMINAL_DEFAULT,
    }),
    .code = .init(.{
        .none = .{},
        .plain = TERMINAL_DEFAULT,
        .keyword = ANSI_16[5],
        .keyword_control = ANSI_16[5],
        .type = ANSI_16[3],
        .function = ANSI_16[4],
        .string = ANSI_16[2],
        .number = ANSI_16[3],
        .constant = ANSI_16[3],
        .comment = ANSI_16[8],
        .punctuation = TERMINAL_DEFAULT,
    }),
};

/// Targino, the owner's theme (no third-party licence applies). The code colors are the
/// tree-sitter groups of targino.nvim (https://github.com/vallahor/targino.nvim,
/// lua/targino/init.lua at de5677577bc006752afd2ad83eaa8237bd09a18a); the UI colors are the
/// keys of the owner's Zed theme "Targino Dark Theme". The comment of each value names its
/// source key. The danger, success, warning and diff colors have no source key: they are the
/// theme's own adaptation. The scrim has no value in the sources: it is the canvas, dimmed.
/// The comment and control keyword colors are dark on purpose and stay as the source has them.
const TARGINO: Preset = .{
    .name = "Targino",
    .tone = .dark,
    .colors = .init(.{
        .none = .{},
        .background = hex("#121112"), // zed background, panel.background, editor.background
        .surface = hex("#191319"), // zed elevated_surface.background
        .raised = hex("#3f303f"), // zed tab.active_background
        .border = hex("#382536"), // zed border
        .text = hex("#a98d92"), // zed text
        .muted = hex("#7e706c"), // zed text.muted
        .accent = hex("#995464"), // zed text.accent
        .focus = hex("#a98d92"), // zed text: a focus ring (border.focused is too faint)
        .danger = hex("#d98592"),
        .success = hex("#82af5f"),
        .warning = hex("#af7c55"),
        .selection = hex("#291c28"), // zed element.selected
        .text_selection = hex("#2d1524"), // zed element.selection_background
        .diff_add = hex("#141a15"),
        .diff_remove = hex("#1c1519"),
        .hover = hex("#20151f"), // zed element.hover
        .strong = hex("#c2adb0"), // zed terminal.bright_foreground
        .faint = hex("#5d595d"), // zed icon.disabled, text.disabled
        .scrim = with_alpha(hex("#121112"), 0xa0),
    }),
    .code = .init(.{
        .none = .{},
        .plain = hex("#a98d92"), // nvim Normal
        .keyword = hex("#a1495c"), // nvim @keyword
        .keyword_control = hex("#794966"), // nvim @keyword.return, .conditional, .repeat
        .type = hex("#806292"), // nvim @type
        .function = hex("#c58d5d"), // nvim @function, @function.call, @function.builtin
        .string = hex("#b16d8a"), // nvim @string
        .number = hex("#d16d8a"), // nvim @number
        .constant = hex("#a8899c"), // nvim @constant
        .comment = hex("#445544"), // nvim @comment
        .punctuation = hex("#794966"), // nvim @punctuation.delimiter, @operator
    }),
};

/// The colors of one Catppuccin flavor, by their names in palette.json.
pub const CatppuccinPalette = struct {
    rosewater: Rgba,
    mauve: Rgba,
    red: Rgba,
    peach: Rgba,
    yellow: Rgba,
    green: Rgba,
    blue: Rgba,
    lavender: Rgba,
    text: Rgba,
    subtext0: Rgba,
    overlay2: Rgba,
    overlay1: Rgba,
    overlay0: Rgba,
    surface1: Rgba,
    base: Rgba,
    mantle: Rgba,
    crust: Rgba,
};

/// Catppuccin (MIT): https://github.com/catppuccin/palette/blob/
/// 07d02aa110ef9eb7e7427afca5c73ba9cf7f8ebd/palette.json (v1.8.0), the four flavors.
const CATPPUCCIN_MOCHA: CatppuccinPalette = .{
    .rosewater = hex("#f5e0dc"),
    .mauve = hex("#cba6f7"),
    .red = hex("#f38ba8"),
    .peach = hex("#fab387"),
    .yellow = hex("#f9e2af"),
    .green = hex("#a6e3a1"),
    .blue = hex("#89b4fa"),
    .lavender = hex("#b4befe"),
    .text = hex("#cdd6f4"),
    .subtext0 = hex("#a6adc8"),
    .overlay2 = hex("#9399b2"),
    .overlay1 = hex("#7f849c"),
    .overlay0 = hex("#6c7086"),
    .surface1 = hex("#45475a"),
    .base = hex("#1e1e2e"),
    .mantle = hex("#181825"),
    .crust = hex("#11111b"),
};

const CATPPUCCIN_MACCHIATO: CatppuccinPalette = .{
    .rosewater = hex("#f4dbd6"),
    .mauve = hex("#c6a0f6"),
    .red = hex("#ed8796"),
    .peach = hex("#f5a97f"),
    .yellow = hex("#eed49f"),
    .green = hex("#a6da95"),
    .blue = hex("#8aadf4"),
    .lavender = hex("#b7bdf8"),
    .text = hex("#cad3f5"),
    .subtext0 = hex("#a5adcb"),
    .overlay2 = hex("#939ab7"),
    .overlay1 = hex("#8087a2"),
    .overlay0 = hex("#6e738d"),
    .surface1 = hex("#494d64"),
    .base = hex("#24273a"),
    .mantle = hex("#1e2030"),
    .crust = hex("#181926"),
};

const CATPPUCCIN_FRAPPE: CatppuccinPalette = .{
    .rosewater = hex("#f2d5cf"),
    .mauve = hex("#ca9ee6"),
    .red = hex("#e78284"),
    .peach = hex("#ef9f76"),
    .yellow = hex("#e5c890"),
    .green = hex("#a6d189"),
    .blue = hex("#8caaee"),
    .lavender = hex("#babbf1"),
    .text = hex("#c6d0f5"),
    .subtext0 = hex("#a5adce"),
    .overlay2 = hex("#949cbb"),
    .overlay1 = hex("#838ba7"),
    .overlay0 = hex("#737994"),
    .surface1 = hex("#51576d"),
    .base = hex("#303446"),
    .mantle = hex("#292c3c"),
    .crust = hex("#232634"),
};

const CATPPUCCIN_LATTE: CatppuccinPalette = .{
    .rosewater = hex("#dc8a78"),
    .mauve = hex("#8839ef"),
    .red = hex("#d20f39"),
    .peach = hex("#fe640b"),
    .yellow = hex("#df8e1d"),
    .green = hex("#40a02b"),
    .blue = hex("#1e66f5"),
    .lavender = hex("#7287fd"),
    .text = hex("#4c4f69"),
    .subtext0 = hex("#6c6f85"),
    .overlay2 = hex("#7c7f93"),
    .overlay1 = hex("#8c8fa1"),
    .overlay0 = hex("#9ca0b0"),
    .surface1 = hex("#bcc0cc"),
    .base = hex("#eff1f5"),
    .mantle = hex("#e6e9ef"),
    .crust = hex("#dce0e8"),
};

/// The Catppuccin rule, from its style guide (docs/style-guide.md of catppuccin/catppuccin):
/// the canvas is `base`, panes `mantle`, surface elements `surface0` and `surface1`, the
/// inactive border `overlay0`, the body text `text`, labels `subtext0`, links `blue`, the
/// active border `lavender`, the cursor `rosewater`, success `green`, warnings `yellow`,
/// errors `red`, the selection `overlay2` at 25 % (the guide: 20 to 30 %), the scrim
/// `crust`. The code: keywords `mauve`, strings `green`, numbers and constants `peach`, types
/// `yellow`, functions `blue`, comments and punctuation `overlay2`. The guide has no value for
/// the hover fill, the selected text of an input and the diff fills: they are `overlay2` at
/// 10 % (below the selection, so the two stay apart in Latte too), `overlay2` at 40 %, and
/// `green` and `red` at 15 %.
fn catppuccin(palette: CatppuccinPalette, name: []const u8, tone: Tone) Preset {
    return .{
        .name = name,
        .tone = tone,
        .colors = .init(.{
            .none = .{},
            .background = palette.base,
            .surface = palette.mantle,
            .raised = palette.surface1,
            .border = palette.overlay0,
            .text = palette.text,
            .muted = palette.subtext0,
            .accent = palette.blue,
            .focus = palette.lavender,
            .danger = palette.red,
            .success = palette.green,
            .warning = palette.yellow,
            .selection = mix(palette.base, palette.overlay2, 25),
            .text_selection = mix(palette.base, palette.overlay2, 40),
            .diff_add = mix(palette.base, palette.green, 15),
            .diff_remove = mix(palette.base, palette.red, 15),
            .hover = mix(palette.base, palette.overlay2, 10),
            .strong = palette.rosewater,
            .faint = palette.overlay1,
            .scrim = with_alpha(palette.crust, 0xa0),
        }),
        .code = .init(.{
            .none = .{},
            .plain = palette.text,
            .keyword = palette.mauve,
            .keyword_control = palette.mauve,
            .type = palette.yellow,
            .function = palette.blue,
            .string = palette.green,
            .number = palette.peach,
            .constant = palette.peach,
            .comment = palette.overlay2,
            .punctuation = palette.overlay2,
        }),
    };
}

comptime {
    std.debug.assert(@typeInfo(ThemeId).@"enum".field_names.len <= std.math.maxInt(u8));
}
