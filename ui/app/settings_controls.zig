//! Shared Settings page helpers: note text and field sizing constants. The controls (Button,
//! NumberInput, Select, Toggle) and layout (PageColumn, SectionHeader, SettingsRow) live in the
//! ymui kit.

const std = @import("std");
const ymui = @import("ymui");

const Context = ymui.Context;
const Error = ymui.context.Error;
const Key = ymui.id.Key;
const Source = std.lang.SourceLocation;

pub const PAGE_WIDTH_MAX = ymui.components.SettingsRow.PAGE_WIDTH_MAX;
/// The width of a value field (fonts, voice model, subagent profiles, skills).
pub const VALUE_FIELD_WIDTH: f32 = 240;
/// Minimum width of a value field on a narrow page.
pub const VALUE_FIELD_WIDTH_MIN: f32 = 80;
/// The width of a select field.
pub const SELECT_WIDTH: f32 = 150;
/// Duration a jumped-to settings row stays highlighted after search navigation.
pub const FLASH_MS: u64 = 1600;

/// Fit a value field to the available page width (reference: src/gui/app_settings.odin:36).
pub fn field_width(ctx: *const Context, page_width: f32) f32 {
    const scale = if (ctx.metrics.unit == .pixel) ctx.metrics.line / 20 else 1;
    const min_w = if (ctx.metrics.unit == .pixel) VALUE_FIELD_WIDTH_MIN * scale else 12;
    const target_w = if (ctx.metrics.unit == .pixel) VALUE_FIELD_WIDTH * scale else 24;
    return @max(@min(target_w, page_width), min_w);
}

/// A length in logical pixels in the frame's unit; `cells`: the length in a cell frame.
pub fn px(ctx: *const Context, pixels: f32, cells: f32) f32 {
    return ctx.metrics.px(pixels, cells);
}

/// Available inner width of the active Settings content column (0 in cell mode).
/// Available inner width of the active Settings content column (0 in cell mode).
pub fn column_width(ctx: *const Context) f32 {
    if (ctx.metrics.unit != .pixel) return 0;
    const scale = ctx.metrics.line / 20;
    const min_w = VALUE_FIELD_WIDTH_MIN * scale;
    const rail_and_pad = (52 + 64) * scale;
    const viewport_cap = @max(min_w, @floor(ctx.metrics.size.width - rail_and_pad));
    if (ctx.find_tag("settings_column")) |col_id| {
        if (ctx.box_of(col_id)) |box| {
            if (box.width > 0) return @min(viewport_cap, @max(min_w, @floor(box.width)));
        }
    }
    return viewport_cap;
}
pub fn capped_px(ctx: *const Context, pixels: f32, cells: f32) f32 {
    const wanted = ctx.metrics.px(pixels, cells);
    if (ctx.metrics.unit != .pixel) return wanted;
    return @min(wanted, column_width(ctx));
}
pub const NoteOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    color: ymui.command.ColorToken = .muted,
    indent: f32 = 0,
    gap_bottom: f32 = 6,
};

/// Small wrapped text across the settings page (reference: src/gui/app_settings.odin:135).
pub fn note(ctx: *Context, src: Source, text: []const u8, options: NoteOptions) Error!void {
    const id = try ctx.make_id(src, options.key);
    try ymui.element.box_open_exact(ctx, id, .{
        .tag = options.tag,
        .width = .grow,
    }, .{
        .left = ctx.metrics.px_u16(options.indent, options.indent),
        .top = ctx.metrics.px_u16(4, 0),
        .bottom = ctx.metrics.px_u16(options.gap_bottom, 0),
    });
    _ = try ymui.label(ctx, @src(), text, .{
        .role = .small,
        .color = options.color,
    });
    ctx.close();
}

// reference: src/gui/app_settings.odin:36, :108 (set_field_w, set_word_cut)
test "settings controls: word_cut preserves path ends and field_width clamps to page width" {
    const word_cut = ymui.components.SettingsRow.word_cut;
    const testing = std.testing;
    const gpa = testing.allocator;
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var screen: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 800, .height = 600 }, 1));
    defer screen.deinit();

    const Probe = struct {
        checked: bool = false,
        pub fn run(p: *@This(), c: *Context) Error!void {
            std.debug.assert(field_width(c, 400) == VALUE_FIELD_WIDTH);
            std.debug.assert(field_width(c, 160) == 160);
            std.debug.assert(field_width(c, 40) == VALUE_FIELD_WIDTH_MIN);

            var buf: [64]u8 = undefined;
            const spaced = word_cut(c, .ui, "two words here", 20, &buf);
            std.debug.assert(!spaced.cut and std.mem.eql(u8, spaced.text, "two words here"));

            const path = "/Users/developer/projects/ymir/ui/app/SettingsPages.zig";
            const cut_path = word_cut(c, .ui, path, 160, &buf);
            std.debug.assert(cut_path.cut);
            std.debug.assert(std.mem.startsWith(u8, cut_path.text, "…"));
            std.debug.assert(std.mem.endsWith(u8, cut_path.text, "SettingsPages.zig"));
            std.debug.assert(std.unicode.utf8ValidateSlice(cut_path.text));

            const long_word = "supercalifragilisticexpialidocious";
            const cut_word = word_cut(c, .ui, long_word, 90, &buf);
            std.debug.assert(cut_word.cut);
            std.debug.assert(std.mem.endsWith(u8, cut_word.text, "…"));
            std.debug.assert(std.mem.startsWith(u8, cut_word.text, "super"));
            std.debug.assert(std.unicode.utf8ValidateSlice(cut_word.text));
            p.checked = true;
        }
    };
    var probe: Probe = .{};
    _ = try screen.settle(ctx, &probe);
    try testing.expect(probe.checked);
}
