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
    rose_pine,
    rose_pine_moon,
    rose_pine_dawn,
    nord,
    dracula,
    kanagawa_wave,
    everforest_dark,
    one_dark,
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
    .rose_pine = rose_pine(ROSE_PINE_MAIN, "Rosé Pine", .dark),
    .rose_pine_moon = rose_pine(ROSE_PINE_MOON, "Rosé Pine Moon", .dark),
    .rose_pine_dawn = rose_pine(ROSE_PINE_DAWN, "Rosé Pine Dawn", .light),
    .nord = NORD,
    .dracula = DRACULA,
    .kanagawa_wave = KANAGAWA_WAVE,
    .everforest_dark = EVERFOREST_DARK,
    .one_dark = ONE_DARK,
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

/// The colors of one Rosé Pine variant, by their names in the source.
pub const RosePinePalette = struct {
    base: Rgba,
    surface: Rgba,
    overlay: Rgba,
    muted: Rgba,
    subtle: Rgba,
    text: Rgba,
    love: Rgba,
    gold: Rgba,
    rose: Rgba,
    pine: Rgba,
    foam: Rgba,
    iris: Rgba,
    highlight_low: Rgba,
    highlight_med: Rgba,
};

/// Rosé Pine (MIT): https://github.com/rose-pine/neovim/blob/
/// ff483051a47e27d84bdef47703538df1ed9f4a47/lua/rose-pine/palette.lua, the variants main,
/// moon and dawn.
const ROSE_PINE_MAIN: RosePinePalette = .{
    .base = hex("#191724"),
    .surface = hex("#1f1d2e"),
    .overlay = hex("#26233a"),
    .muted = hex("#6e6a86"),
    .subtle = hex("#908caa"),
    .text = hex("#e0def4"),
    .love = hex("#eb6f92"),
    .gold = hex("#f6c177"),
    .rose = hex("#ebbcba"),
    .pine = hex("#31748f"),
    .foam = hex("#9ccfd8"),
    .iris = hex("#c4a7e7"),
    .highlight_low = hex("#21202e"),
    .highlight_med = hex("#403d52"),
};

const ROSE_PINE_MOON: RosePinePalette = .{
    .base = hex("#232136"),
    .surface = hex("#2a273f"),
    .overlay = hex("#393552"),
    .muted = hex("#6e6a86"),
    .subtle = hex("#908caa"),
    .text = hex("#e0def4"),
    .love = hex("#eb6f92"),
    .gold = hex("#f6c177"),
    .rose = hex("#ea9a97"),
    .pine = hex("#3e8fb0"),
    .foam = hex("#9ccfd8"),
    .iris = hex("#c4a7e7"),
    .highlight_low = hex("#2a283e"),
    .highlight_med = hex("#44415a"),
};

const ROSE_PINE_DAWN: RosePinePalette = .{
    .base = hex("#faf4ed"),
    .surface = hex("#fffaf3"),
    .overlay = hex("#f2e9e1"),
    .muted = hex("#9893a5"),
    .subtle = hex("#797593"),
    .text = hex("#464261"),
    .love = hex("#b4637a"),
    .gold = hex("#ea9d34"),
    .rose = hex("#d7827e"),
    .pine = hex("#286983"),
    .foam = hex("#56949f"),
    .iris = hex("#907aa9"),
    .highlight_low = hex("#f4ede8"),
    .highlight_med = hex("#dfdad9"),
};

/// The Rosé Pine rule, from the groups of rose-pine/neovim at the same commit
/// (lua/rose-pine/config.lua and lua/rose-pine.lua): the canvas is `base` (Normal), panels
/// `surface` (groups.panel), raised elements `overlay` (PmenuSel), the border `muted`
/// (groups.border), the text `text`, the dim text `subtle` (Pmenu, StatusLine), the faint
/// text `muted` (NonText), the link `iris` (groups.link), errors `love`, warnings `gold`,
/// success and additions `foam` (groups.git_add), the selection `iris` at 15 % (Visual), the
/// hover `highlight_low`, the selected text of an input `highlight_med`, the diff fills
/// `foam` and `love` at 20 % (DiffAdd, DiffDelete). The code: keywords and control keywords
/// `pine`, types `foam`, functions `rose`, strings, numbers and constants `gold`, comments and
/// punctuation `subtle`. The sources have no focus ring or strong text: they are `rose` and
/// `text`; the scrim is `base`, dimmed.
fn rose_pine(palette: RosePinePalette, name: []const u8, tone: Tone) Preset {
    return .{
        .name = name,
        .tone = tone,
        .colors = .init(.{
            .none = .{},
            .background = palette.base,
            .surface = palette.surface,
            .raised = palette.overlay,
            .border = palette.muted,
            .text = palette.text,
            .muted = palette.subtle,
            .accent = palette.iris,
            .focus = palette.rose,
            .danger = palette.love,
            .success = palette.foam,
            .warning = palette.gold,
            .selection = mix(palette.base, palette.iris, 15),
            .text_selection = palette.highlight_med,
            .diff_add = mix(palette.base, palette.foam, 20),
            .diff_remove = mix(palette.base, palette.love, 20),
            .hover = palette.highlight_low,
            .strong = palette.text,
            .faint = palette.muted,
            .scrim = with_alpha(palette.base, 0xa0),
        }),
        .code = .init(.{
            .none = .{},
            .plain = palette.text,
            .keyword = palette.pine,
            .keyword_control = palette.pine,
            .type = palette.foam,
            .function = palette.rose,
            .string = palette.gold,
            .number = palette.gold,
            .constant = palette.gold,
            .comment = palette.subtle,
            .punctuation = palette.subtle,
        }),
    };
}

/// Nord (MIT): https://github.com/nordtheme/nord/blob/
/// 1cef71605416a222e57225b544540ce0fcec18d4/src/nord.css. The rule is the use that the
/// comment of each color states there: `nord0` the canvas, `nord1` UI elements such as status
/// bars, `nord2` the selection and line highlight, `nord3` comments and disabled elements,
/// `nord4` the text, variables and constants, `nord6` the brightest text, `nord7` types,
/// `nord8` the accent, primary UI elements and functions, `nord9` keywords, operators and
/// punctuation, `nord11` errors and deletions, `nord13` warnings, `nord14` strings, success
/// and additions, `nord15` numbers. Nord has no color for dim text that `nord0` keeps
/// readable (`nord3` is too dark): it is `nord4` at 60 % over `nord0`. The hover is `nord1`,
/// the selected text of an input `nord3`, the diff fills `nord14` and `nord11` at 15 %, the
/// scrim `nord0`, dimmed.
const NORD: Preset = nord: {
    const nord0 = hex("#2e3440");
    const nord1 = hex("#3b4252");
    const nord2 = hex("#434c5e");
    const nord3 = hex("#4c566a");
    const nord4 = hex("#d8dee9");
    const nord6 = hex("#eceff4");
    const nord7 = hex("#8fbcbb");
    const nord8 = hex("#88c0d0");
    const nord9 = hex("#81a1c1");
    const nord11 = hex("#bf616a");
    const nord13 = hex("#ebcb8b");
    const nord14 = hex("#a3be8c");
    const nord15 = hex("#b48ead");
    break :nord .{
        .name = "Nord",
        .tone = .dark,
        .colors = .init(.{
            .none = .{},
            .background = nord0,
            .surface = nord1,
            .raised = nord2,
            .border = nord3,
            .text = nord4,
            .muted = mix(nord0, nord4, 60),
            .accent = nord8,
            .focus = nord8,
            .danger = nord11,
            .success = nord14,
            .warning = nord13,
            .selection = nord2,
            .text_selection = nord3,
            .diff_add = mix(nord0, nord14, 15),
            .diff_remove = mix(nord0, nord11, 15),
            .hover = nord1,
            .strong = nord6,
            .faint = nord3,
            .scrim = with_alpha(nord0, 0xa0),
        }),
        .code = .init(.{
            .none = .{},
            .plain = nord4,
            .keyword = nord9,
            .keyword_control = nord9,
            .type = nord7,
            .function = nord8,
            .string = nord14,
            .number = nord15,
            .constant = nord4,
            .comment = nord3,
            .punctuation = nord9,
        }),
    };
};

/// Dracula (MIT): https://github.com/dracula/visual-studio-code/blob/
/// b50e62e320906d5f57a8bf05fd6ddf23b890d6dd/src/dracula.yml. The rule is the keys of that
/// file: the canvas is BG (editor.background), panels BGDark (sideBar.background), raised
/// elements BGLight (dropdown.background), the border SELECTION (editor.lineHighlightBorder),
/// the focus ring COMMENT (focusBorder), the text FG, the dim and faint text COMMENT
/// (editorLineNumber.foreground), the accent PURPLE (panel.border), errors RED
/// (errorForeground), warnings CYAN (editorWarning.foreground), the selection SELECTION
/// (list.activeSelectionBackground), the hover LineHighlight #44475A75 over BG, 46 %
/// (list.hoverBackground), the diff fills GREEN at 0x20 and RED at 0x50 over BG, 13 % and
/// 31 % (diffEditor.insertedTextBackground, removedTextBackground), the strong text WHITE.
/// The code: keywords, storage and operators PINK, types CYAN, functions GREEN, strings
/// YELLOW, numbers and constants PURPLE, comments COMMENT. The source has no success color and
/// no selected text of an input apart from the selection: they are GREEN and COMMENT at 50 %
/// over BG. The scrim is BGDarker, dimmed.
const DRACULA: Preset = dracula: {
    const bg = hex("#282a36");
    const fg = hex("#f8f8f2");
    const selection = hex("#44475a");
    const comment = hex("#6272a4");
    const cyan = hex("#8be9fd");
    const green = hex("#50fa7b");
    const pink = hex("#ff79c6");
    const purple = hex("#bd93f9");
    const red = hex("#ff5555");
    const yellow = hex("#f1fa8c");
    const white = hex("#ffffff");
    const bg_light = hex("#343746");
    const bg_dark = hex("#21222c");
    const bg_darker = hex("#191a21");
    break :dracula .{
        .name = "Dracula",
        .tone = .dark,
        .colors = .init(.{
            .none = .{},
            .background = bg,
            .surface = bg_dark,
            .raised = bg_light,
            .border = selection,
            .text = fg,
            .muted = comment,
            .accent = purple,
            .focus = comment,
            .danger = red,
            .success = green,
            .warning = cyan,
            .selection = selection,
            .text_selection = mix(bg, comment, 50),
            .diff_add = mix(bg, green, 13),
            .diff_remove = mix(bg, red, 31),
            .hover = mix(bg, selection, 46),
            .strong = white,
            .faint = comment,
            .scrim = with_alpha(bg_darker, 0xa0),
        }),
        .code = .init(.{
            .none = .{},
            .plain = fg,
            .keyword = pink,
            .keyword_control = pink,
            .type = cyan,
            .function = green,
            .string = yellow,
            .number = purple,
            .constant = purple,
            .comment = comment,
            .punctuation = pink,
        }),
    };
};

/// Kanagawa Wave (MIT): https://github.com/rebelot/kanagawa.nvim/blob/
/// bb85e4bfc8d89b0e62c8fa53ccdd13d12e2f77b3/lua/kanagawa/colors.lua for the colors and
/// lua/kanagawa/themes.lua (`wave`) for the rule: the canvas is ui.bg, panels ui.bg_dim,
/// raised elements ui.bg_p1, the border ui.float.fg_border, the text ui.fg, the dim text
/// ui.fg_dim, the faint text ui.nontext, the accent syn.fun, the focus ring ui.special, errors
/// diag.error, success diag.ok, warnings diag.warning, the selection ui.bg_visual, the
/// selected text of an input ui.bg_search, the hover ui.bg_p2, the diff fills diff.add and
/// diff.delete, the scrim ui.float.bg. The code: keywords syn.keyword, control keywords
/// syn.statement, types syn.type, functions syn.fun, strings syn.string, numbers syn.number,
/// constants syn.constant, comments syn.comment, punctuation syn.punct. The theme has no
/// strong text apart from ui.fg: it is ui.fg.
const KANAGAWA_WAVE: Preset = kanagawa: {
    const sumi_ink0 = hex("#16161d");
    const sumi_ink1 = hex("#181820");
    const sumi_ink3 = hex("#1f1f28");
    const sumi_ink4 = hex("#2a2a37");
    const sumi_ink5 = hex("#363646");
    const sumi_ink6 = hex("#54546d");
    const wave_blue1 = hex("#223249");
    const wave_blue2 = hex("#2d4f67");
    const winter_green = hex("#2b3328");
    const winter_red = hex("#43242b");
    const samurai_red = hex("#e82424");
    const ronin_yellow = hex("#ff9e3b");
    const old_white = hex("#c8c093");
    const fuji_white = hex("#dcd7ba");
    const fuji_gray = hex("#727169");
    const oni_violet = hex("#957fb8");
    const crystal_blue = hex("#7e9cd8");
    const spring_violet1 = hex("#938aa9");
    const spring_violet2 = hex("#9cabca");
    const wave_aqua2 = hex("#7aa89f");
    const spring_green = hex("#98bb6c");
    const sakura_pink = hex("#d27e99");
    const surimi_orange = hex("#ffa066");
    break :kanagawa .{
        .name = "Kanagawa Wave",
        .tone = .dark,
        .colors = .init(.{
            .none = .{},
            .background = sumi_ink3,
            .surface = sumi_ink1,
            .raised = sumi_ink4,
            .border = sumi_ink6,
            .text = fuji_white,
            .muted = old_white,
            .accent = crystal_blue,
            .focus = spring_violet1,
            .danger = samurai_red,
            .success = spring_green,
            .warning = ronin_yellow,
            .selection = wave_blue1,
            .text_selection = wave_blue2,
            .diff_add = winter_green,
            .diff_remove = winter_red,
            .hover = sumi_ink5,
            .strong = fuji_white,
            .faint = sumi_ink6,
            .scrim = with_alpha(sumi_ink0, 0xa0),
        }),
        .code = .init(.{
            .none = .{},
            .plain = fuji_white,
            .keyword = oni_violet,
            .keyword_control = oni_violet,
            .type = wave_aqua2,
            .function = crystal_blue,
            .string = spring_green,
            .number = sakura_pink,
            .constant = surimi_orange,
            .comment = fuji_gray,
            .punctuation = spring_violet2,
        }),
    };
};

/// Everforest dark, medium contrast (MIT): https://github.com/sainnhe/everforest/blob/
/// 85a86eb62409e3ec88713bff3d1b9d7374e112e4/autoload/everforest.vim for the colors and
/// colors/everforest.vim for the rule: the canvas is bg0 (Normal), panels bg_dim
/// (NormalFloat), raised elements bg2 (Pmenu), the border bg4 (VertSplit), the text fg, the
/// dim text grey1 (StatusLine), the faint text grey0 (LineNr), the accent blue (Identifier),
/// the focus ring green (PmenuSel, TabLineSel), errors red (ErrorMsg), warnings yellow
/// (WarningMsg), success green, the selection bg_visual (Visual), the selected text of an
/// input bg3, the hover bg1 (CursorLine), the diff fills bg_green and bg_red (DiffAdd,
/// DiffDelete), the scrim bg_dim. The code: keywords and control keywords red (Keyword,
/// Conditional), types yellow, functions and strings green, numbers purple, constants aqua,
/// comments grey1, punctuation orange (Operator). The strong text is fg.
const EVERFOREST_DARK: Preset = everforest: {
    const bg_dim = hex("#232a2e");
    const bg0 = hex("#2d353b");
    const bg1 = hex("#343f44");
    const bg2 = hex("#3d484d");
    const bg3 = hex("#475258");
    const bg4 = hex("#4f585e");
    const bg_visual = hex("#543a48");
    const bg_red = hex("#514045");
    const bg_green = hex("#425047");
    const fg = hex("#d3c6aa");
    const red = hex("#e67e80");
    const orange = hex("#e69875");
    const yellow = hex("#dbbc7f");
    const green = hex("#a7c080");
    const aqua = hex("#83c092");
    const blue = hex("#7fbbb3");
    const purple = hex("#d699b6");
    const grey0 = hex("#7a8478");
    const grey1 = hex("#859289");
    break :everforest .{
        .name = "Everforest Dark",
        .tone = .dark,
        .colors = .init(.{
            .none = .{},
            .background = bg0,
            .surface = bg_dim,
            .raised = bg2,
            .border = bg4,
            .text = fg,
            .muted = grey1,
            .accent = blue,
            .focus = green,
            .danger = red,
            .success = green,
            .warning = yellow,
            .selection = bg_visual,
            .text_selection = bg3,
            .diff_add = bg_green,
            .diff_remove = bg_red,
            .hover = bg1,
            .strong = fg,
            .faint = grey0,
            .scrim = with_alpha(bg_dim, 0xa0),
        }),
        .code = .init(.{
            .none = .{},
            .plain = fg,
            .keyword = red,
            .keyword_control = red,
            .type = yellow,
            .function = green,
            .string = green,
            .number = purple,
            .constant = aqua,
            .comment = grey1,
            .punctuation = orange,
        }),
    };
};

/// One Dark (MIT): https://github.com/joshdick/onedark.vim/blob/
/// 47bec7a6196a843dad195d2666c3ac84c6e80c78/autoload/onedark.vim for the colors and
/// colors/onedark.vim for the rule: the canvas is background (Normal), panels cursor_grey
/// (StatusLine), raised elements menu_grey (Pmenu), the border vertsplit, the text
/// foreground, the faint text comment_grey (Folded), the accent and the focus ring blue
/// (PmenuSel), errors red, warnings yellow, success green, the selection visual_grey
/// (Visual), the hover cursor_grey (CursorLine), the scrim black. The code: keywords,
/// control keywords and operators purple, types yellow, functions blue, strings green,
/// numbers dark_yellow, constants cyan, comments comment_grey. The theme has no dim text that
/// the canvas keeps readable (comment_grey is too dark): it is foreground at 70 % over
/// background. Its diff fills are full colors with black text: the fills here are green and
/// red at 15 %, the selected text of an input blue at 25 %. The strong text is foreground.
const ONE_DARK: Preset = one_dark: {
    const red = hex("#e06c75");
    const green = hex("#98c379");
    const yellow = hex("#e5c07b");
    const dark_yellow = hex("#d19a66");
    const blue = hex("#61afef");
    const purple = hex("#c678dd");
    const cyan = hex("#56b6c2");
    const black = hex("#282c34");
    const foreground = hex("#abb2bf");
    const background = hex("#282c34");
    const comment_grey = hex("#5c6370");
    const cursor_grey = hex("#2c323c");
    const visual_grey = hex("#3e4452");
    const menu_grey = hex("#3e4452");
    const vertsplit = hex("#3e4452");
    break :one_dark .{
        .name = "One Dark",
        .tone = .dark,
        .colors = .init(.{
            .none = .{},
            .background = background,
            .surface = cursor_grey,
            .raised = menu_grey,
            .border = vertsplit,
            .text = foreground,
            .muted = mix(background, foreground, 70),
            .accent = blue,
            .focus = blue,
            .danger = red,
            .success = green,
            .warning = yellow,
            .selection = visual_grey,
            .text_selection = mix(background, blue, 25),
            .diff_add = mix(background, green, 15),
            .diff_remove = mix(background, red, 15),
            .hover = cursor_grey,
            .strong = foreground,
            .faint = comment_grey,
            .scrim = with_alpha(black, 0xa0),
        }),
        .code = .init(.{
            .none = .{},
            .plain = foreground,
            .keyword = purple,
            .keyword_control = purple,
            .type = yellow,
            .function = blue,
            .string = green,
            .number = dark_yellow,
            .constant = cyan,
            .comment = comment_grey,
            .punctuation = purple,
        }),
    };
};

comptime {
    std.debug.assert(@typeInfo(ThemeId).@"enum".field_names.len <= std.math.maxInt(u8));
}
