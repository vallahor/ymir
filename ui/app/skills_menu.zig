//! The skills popover of the window. The status row's "Skills (N)" button opens it above the
//! composer. Its rows: the skills
//! loaded in the session, then "Available skills (N)", whose submenu lists the others, and
//! "Manage skills…". Up and Down move and wrap, Home and End go to the ends. Right or Enter on
//! "Available skills" opens the submenu with its first row lit; Left or Escape closes it. Enter
//! on a skill puts `/skill:NAME ` at the start of the prompt. Escape closes the popover. The
//! skills are the palette's entries (`commands/list`): in the window they are not `/` rows.

const std = @import("std");
const ymui = @import("ymui");
const palette_file = @import("palette.zig");

const Context = ymui.Context;
const Error = ymui.context.Error || std.mem.Allocator.Error;
const Palette = palette_file.Palette;
const assert = std.debug.assert;

pub const LOADED_NONE_TEXT = "No skills loaded in this session";
pub const AVAILABLE_NONE_TEXT = "Every skill is loaded";
pub const MANAGE_TEXT = "Manage skills…";
pub const REMOVE_TEXT = "Remove";
/// The width of the popover and of its submenu, in characters of the `ui` role (cells).
const WIDTH_CHARS = 34;
/// In pixels (logical, at scale 1), as the reference: a row, the separator between the
/// loaded skills and "Available skills", and the widths the menus fit their names in.
const ROW_HEIGHT = 28;
const SEPARATOR_HEIGHT = 9;
const WIDTH_MIN = 200;
const WIDTH_MAX = 310;
const SUB_WIDTH_MAX = 340;
/// The rows of a list in view.
pub const ROWS_SHOWN = 10;

/// What a row does.
pub const Choice = union(enum) {
    /// The skill at this palette entry goes into the prompt.
    insert: u32,
    /// "Manage skills…".
    manage,
    /// The loaded skill at this palette entry leaves the session: `skills/set` off.
    remove: u32,
};

/// A key of the popover.
const MenuKey = enum { up, down, home, end, left, right, enter, escape };

pub const SkillsMenu = struct {
    shown: bool = false,
    /// The lit row: a loaded skill, then "Available skills", then "Manage skills…".
    cursor: u32 = 0,
    sub_shown: bool = false,
    /// The lit row of the submenu.
    sub_cursor: u32 = 0,
    /// The server serves `skills/set`: a loaded skill gets a "Remove" button. It outlives
    /// `open` and `close`.
    removable: bool = false,

    /// Opens the popover with its first row lit.
    pub fn open(menu: *SkillsMenu) void {
        menu.* = .{ .shown = true, .removable = menu.removable };
    }

    pub fn close(menu: *SkillsMenu) void {
        menu.* = .{ .removable = menu.removable };
    }

    /// The popover's keys; the others go on to the prompt.
    pub fn take_keys(menu: *SkillsMenu, ctx: *Context, palette: *const Palette) ?Choice {
        assert(menu.shown);
        for (ctx.frame_events()) |*event| {
            if (event.handled) continue;
            const key = switch (event.data) {
                .key => |key| key,
                else => continue,
            };
            if (!key.mods.is_none()) continue;
            const menu_key = menu_key_of(key.code) orelse continue;
            ctx.handle(event, @src());
            if (menu.press(menu_key, palette)) |choice| return choice;
            if (!menu.shown) return null;
        }
        return null;
    }

    fn press(menu: *SkillsMenu, menu_key: MenuKey, palette: *const Palette) ?Choice {
        const loaded = skill_count(palette, true);
        const available = skill_count(palette, false);
        if (menu.sub_shown) {
            assert(available > 0);
            switch (menu_key) {
                .up, .down => menu.sub_cursor = palette_file.step_cursor(
                    menu.sub_cursor,
                    available,
                    menu_key == .up,
                ),
                .home => menu.sub_cursor = 0,
                .end => menu.sub_cursor = available - 1,
                .left, .escape => menu.sub_shown = false,
                .right => {},
                .enter => return .{ .insert = nth_skill(palette, false, menu.sub_cursor).? },
            }
            return null;
        }
        const count = loaded + 2;
        switch (menu_key) {
            .up, .down => menu.cursor = palette_file.step_cursor(
                menu.cursor,
                count,
                menu_key == .up,
            ),
            .home => menu.cursor = 0,
            .end => menu.cursor = count - 1,
            .left => {},
            .escape => menu.close(),
            .right, .enter => {
                if (menu.cursor < loaded) {
                    if (menu_key == .enter) return .{
                        .insert = nth_skill(palette, true, menu.cursor).?,
                    };
                } else if (menu.cursor == loaded) {
                    if (available > 0) {
                        menu.sub_shown = true;
                        menu.sub_cursor = 0;
                    }
                } else if (menu_key == .enter) {
                    return .manage;
                }
            },
        }
        return null;
    }

    /// The popover and, when it shows, the submenu beside it. Returns the choice of a click.
    pub fn draw(menu: *SkillsMenu, ctx: *Context, palette: *const Palette) Error!?Choice {
        const loaded = skill_count(palette, true);
        const available = skill_count(palette, false);
        menu.cursor = @min(menu.cursor, loaded + 1);
        if (available == 0) menu.sub_shown = false;
        if (available > 0) menu.sub_cursor = @min(menu.sub_cursor, available - 1);
        const pixel = ctx.metrics.unit == .pixel;
        var available_buffer: [48]u8 = undefined;
        // The window draws the submenu's chevron as an icon; the terminal as text.
        const available_text = if (available == 0)
            AVAILABLE_NONE_TEXT
        else if (pixel)
            std.mem.print(&available_buffer, "Available skills ({d})", .{available}) catch
                "Available skills"
        else
            std.mem.print(&available_buffer, "Available skills ({d})  ›", .{available}) catch
                "Available skills";
        // The reference shows the button only in the window.
        const remove = pixel and menu.removable;
        const width = if (pixel)
            main_width(ctx, palette, loaded, available_text, remove)
        else
            ctx.text_size(.ui, "x").width * WIDTH_CHARS;
        var choice: ?Choice = null;
        _ = try ymui.row_begin(ctx, @src(), .{ .tag = "skills_body", .gap = .sm });
        _ = try ymui.column_begin(
            ctx,
            @src(),
            .{ .tag = "skills_main", .width = .{ .fixed = width } },
        );
        if (loaded == 0) {
            // In the window: a row's height, the text where a row's text starts.
            _ = try ymui.row_begin(ctx, @src(), .{
                .width = .grow,
                .height = if (pixel) .{ .fixed = scaled(ctx, ROW_HEIGHT) } else .fit,
                .padding_x = if (pixel) .md else .none,
                .align_y = .center,
            });
            _ = try ymui.label(
                ctx,
                @src(),
                LOADED_NONE_TEXT,
                .{ .role = .small, .color = .faint, .wrap = .none },
            );
            ymui.row_end(ctx);
        }
        if (try skill_rows(
            ctx,
            palette,
            true,
            menu.cursor,
            !menu.sub_shown,
            remove,
        )) |picked| choice = picked;
        if (pixel) try separator(ctx);
        const available_lit = menu.cursor == loaded or menu.sub_shown;
        if (try available_row(ctx, available_text, .{
            .height = ROW_HEIGHT,
            .tag = if (available_lit) "skills_available_selected" else "skills_available",
            .selected = available_lit,
            .disabled = available == 0,
        })) {
            menu.sub_shown = !menu.sub_shown;
            menu.sub_cursor = 0;
            menu.cursor = loaded;
        }
        const manage_lit = menu.cursor == loaded + 1 and !menu.sub_shown;
        if (try ymui.list_item(ctx, @src(), MANAGE_TEXT, .{
            .height = ROW_HEIGHT,
            .tag = if (manage_lit) "skills_manage_selected" else "skills_manage",
            .selected = manage_lit,
            .icon = if (pixel) .layers else .none,
        })) choice = .manage;
        ymui.column_end(ctx);
        if (menu.sub_shown) {
            const sub_width = if (pixel)
                fit_width(ctx, palette, false, 0, SUB_WIDTH_MAX, false)
            else
                width;
            _ = try ymui.column_begin(
                ctx,
                @src(),
                .{ .tag = "skills_sub", .width = .{ .fixed = sub_width } },
            );
            if (try skill_rows(
                ctx,
                palette,
                false,
                menu.sub_cursor,
                true,
                false,
            )) |picked| choice = picked;
            ymui.column_end(ctx);
        }
        ymui.row_end(ctx);
        return choice;
    }

    /// The lines of the popover in the frame flow (the inline style): its rows and the border.
    pub fn frame_lines(menu: *const SkillsMenu, palette: *const Palette) u16 {
        const loaded = skill_count(palette, true);
        const main_lines = @max(loaded, 1) + 2;
        const sub_lines = if (menu.sub_shown) skill_count(palette, false) else 0;
        return @intCast(@min(@max(main_lines, sub_lines), ROWS_SHOWN + 2) + 2);
    }
};

fn scaled(ctx: *const Context, pixels: f32) f32 {
    return pixels * ctx.metrics.line / 20;
}

/// The popover's width, as the reference: its widest row, the names of the loaded skills
/// included, plus the paddings, within WIDTH_MIN and WIDTH_MAX.
fn main_width(
    ctx: *Context,
    palette: *const Palette,
    loaded: u32,
    available: []const u8,
    remove: bool,
) f32 {
    var fixed = @max(
        ctx.text_size(.ui, available).width + scaled(ctx, 32),
        ctx.text_size(.ui, MANAGE_TEXT).width + scaled(ctx, 24),
    );
    if (loaded == 0) fixed = @max(fixed, ctx.text_size(.small, LOADED_NONE_TEXT).width);
    return fit_width(ctx, palette, true, fixed, WIDTH_MAX, remove);
}

/// The width of a menu of the skills with `on`: the widest name (with the "Remove" button
/// beside it) or `fixed`, plus the rows' and the menu's paddings on both sides, within
/// WIDTH_MIN and `max`.
fn fit_width(
    ctx: *Context,
    palette: *const Palette,
    on: bool,
    fixed: f32,
    max: f32,
    remove: bool,
) f32 {
    const button = if (remove) ctx.text_size(.small, REMOVE_TEXT).width + scaled(ctx, 24) else 0;
    var width = fixed;
    for (palette.entries.items) |entry| {
        if (entry.kind != .skill or entry.on != on) continue;
        const name = skill_name(palette.text(entry.name));
        width = @max(width, ctx.text_size(.ui, name).width + 2 + button);
    }
    return std.math.clamp(width + scaled(ctx, 24), scaled(ctx, WIDTH_MIN), scaled(ctx, max));
}

/// The line between the loaded skills and "Available skills", inset from the rows' ends.
fn separator(ctx: *Context) Error!void {
    _ = try ymui.column_begin(ctx, @src(), .{
        .tag = "skills_separator",
        .width = .grow,
        .height = .{ .fixed = scaled(ctx, SEPARATOR_HEIGHT) },
        .padding_x = .sm,
        .padding_top = .sm,
    });
    _ = try ymui.box_begin(ctx, @src(), .{
        .width = .grow,
        .height = .{ .fixed = @max(1, @round(scaled(ctx, 1))) },
        .fill = .border,
    });
    ymui.box_end(ctx);
    ymui.column_end(ctx);
}

/// "Available skills (N)" with the chevron of its submenu at the right end: a list row of
/// the kit with a trailing icon. In cells the text carries the chevron.
fn available_row(
    ctx: *Context,
    text: []const u8,
    options: ymui.component.ListItemOptions,
) Error!bool {
    if (ctx.metrics.unit != .pixel) return ymui.list_item(ctx, @src(), text, options);
    const id = try ctx.make_id(@src(), options.key);
    const hit = try ymui.element.interact(ctx, @src(), id, .{ .disabled = options.disabled });
    const states = hit.states(options.selected, options.disabled);
    const resolved = try ymui.element.resolve_hover(ctx, @src(), id, .list, states);
    try ymui.element.styled_open(ctx, id, resolved, .{
        .height = .{ .fixed = scaled(ctx, options.height) },
        .align_y = .center,
        .overlay_border = true,
        .padding_left = .md,
        .padding_right = .md,
        .gap = .md,
        .width = .grow,
        .tag = options.tag,
        .semantic = .list_item,
        .accessible_label = text,
    });
    _ = try ymui.label(ctx, @src(), text, .{ .color = resolved.text(), .wrap = .none });
    if (!options.disabled) {
        try ymui.spacer(ctx, @src(), .none);
        const chevron: ymui.command.Icon = .chevron_right;
        _ = try ymui.label(ctx, @src(), chevron.glyph(), .{
            .icon = chevron,
            .color = resolved.text(),
            .wrap = .none,
        });
    }
    ymui.box_end(ctx);
    return hit.fired();
}

/// A loaded skill with its "Remove" button at the right end, as the reference: an outlined
/// 20 px button, filled with the accent under the pointer. Its press is its own.
fn removable_row(
    ctx: *Context,
    name: []const u8,
    options: ymui.component.ListItemOptions,
) Error!?bool {
    const id = try ctx.make_id(@src(), options.key);
    // The first to ask takes the press: the button, inside the row, asks before it.
    const button_id = try ctx.make_id(@src(), options.key);
    const button = try ymui.element.interact(ctx, @src(), button_id, .{});
    const hit = try ymui.element.interact(ctx, @src(), id, .{});
    const states = hit.states(options.selected, false);
    const resolved = try ymui.element.resolve_hover(ctx, @src(), id, .list, states);
    try ymui.element.styled_open(ctx, id, resolved, .{
        .height = .{ .fixed = scaled(ctx, options.height) },
        .align_y = .center,
        .overlay_border = true,
        .padding_left = .md,
        .padding_right = .md,
        .gap = .md,
        .width = .grow,
        .tag = options.tag,
        .semantic = .list_item,
        .accessible_label = name,
    });
    _ = try ymui.label(ctx, @src(), name, .{ .color = resolved.text(), .wrap = .none });
    try ymui.spacer(ctx, @src(), .none);
    try ymui.element.box_open(ctx, button_id, .{
        .tag = "skill_remove",
        .semantic = .button,
        .accessible_label = REMOVE_TEXT,
        .height = .{ .fixed = scaled(ctx, 20) },
        .padding_x = .md,
        .align_y = .center,
        .fill = if (button.hovered) .accent else .surface,
        .border = .thin,
        .border_color = if (button.hovered) .accent else .border_focus,
        .radius = .inner,
        .overlay_border = true,
    });
    _ = try ymui.label(ctx, @src(), REMOVE_TEXT, .{
        .role = .small,
        .color = if (button.hovered) .strong else .muted,
        .wrap = .none,
    });
    ymui.box_end(ctx);
    ymui.box_end(ctx);
    if (button.fired()) return false;
    if (hit.fired()) return true;
    return null;
}

/// A row per skill with `on` (loaded) of the palette, in view around `cursor`. Returns the
/// choice of a clicked row or of its "Remove" button (`remove`: loaded rows have one).
fn skill_rows(
    ctx: *Context,
    palette: *const Palette,
    on: bool,
    cursor: u32,
    lit: bool,
    remove: bool,
) Error!?Choice {
    const count = skill_count(palette, on);
    const first = if (cursor >= ROWS_SHOWN) cursor + 1 - ROWS_SHOWN else 0;
    var clicked: ?Choice = null;
    var position: u32 = 0;
    for (palette.entries.items, 0..) |entry, index| {
        if (entry.kind != .skill or entry.on != on) continue;
        defer position += 1;
        if (position < first or position >= first + ROWS_SHOWN) continue;
        assert(position < count);
        const selected = lit and position == cursor;
        const name = skill_name(palette.text(entry.name));
        const options: ymui.component.ListItemOptions = .{
            .height = ROW_HEIGHT,
            .key = .{ .number = @intCast(index) },
            .tag = if (selected) "skill_selected" else "skill",
            .selected = selected,
        };
        if (remove and on) {
            if (try removable_row(ctx, name, options)) |row| clicked = if (row)
                .{ .insert = @intCast(index) }
            else
                .{ .remove = @intCast(index) };
        } else {
            const picked = if (!on and ctx.metrics.unit == .pixel)
                try submenu_row(ctx, name, options)
            else
                try ymui.list_item(ctx, @src(), name, options);
            if (picked) clicked = .{ .insert = @intCast(index) };
        }
    }
    return clicked;
}

/// Center the name's ink without moving the selection fill or its hit box.
fn submenu_row(
    ctx: *Context,
    name: []const u8,
    options: ymui.component.ListItemOptions,
) Error!bool {
    const id = try ctx.make_id(@src(), options.key);
    const hit = try ymui.element.interact(ctx, @src(), id, .{ .tab_index = options.tab_index });
    const resolved = try ymui.element.resolve_hover(
        ctx,
        @src(),
        id,
        .list,
        hit.states(options.selected, false),
    );
    // Reserve room for descenders when half the overhang is at least one device pixel.
    const overhang = ctx.metrics.gap(.label_overhang) * ctx.metrics.density;
    try ymui.element.styled_open(ctx, id, resolved, .{
        .height = .{ .fixed = scaled(ctx, options.height) },
        .width = .grow,
        .align_y = .center,
        .padding_x = .md,
        .padding_bottom = if (overhang >= 2) .label_overhang else null,
        .overlay_border = true,
        .tag = options.tag,
        .semantic = .list_item,
        .accessible_label = name,
    });
    _ = try ymui.label(ctx, @src(), name, .{
        .color = resolved.text(),
        .mods = resolved.focus_mark(&ctx.metrics),
        .wrap = .none,
    });
    ymui.box_end(ctx);
    return hit.fired();
}

/// A skill's name without its `skill:` prefix.
pub fn skill_name(label: []const u8) []const u8 {
    if (std.mem.startsWith(
        u8,
        label,
        palette_file.SKILL_PREFIX,
    )) return label[palette_file.SKILL_PREFIX.len..];
    return label;
}

/// The skills of the palette that are loaded (`on`) or not.
pub fn skill_count(palette: *const Palette, on: bool) u32 {
    var count: u32 = 0;
    for (palette.entries.items) |entry| {
        if (entry.kind == .skill and entry.on == on) count += 1;
    }
    return count;
}

/// The palette entry of the `position`th skill that is loaded (`on`) or not.
fn nth_skill(palette: *const Palette, on: bool, position: u32) ?u32 {
    var seen: u32 = 0;
    for (palette.entries.items, 0..) |entry, index| {
        if (entry.kind != .skill or entry.on != on) continue;
        if (seen == position) return @intCast(index);
        seen += 1;
    }
    return null;
}

fn menu_key_of(code: ymui.event.KeyCode) ?MenuKey {
    return switch (code) {
        .up => .up,
        .down => .down,
        .home => .home,
        .end => .end,
        .left => .left,
        .right => .right,
        .enter => .enter,
        .escape => .escape,
        else => null,
    };
}

const testing = std.testing;

fn test_palette(gpa: std.mem.Allocator) !Palette {
    var palette: Palette = .{};
    errdefer palette.deinit(gpa);
    const commands: palette_file.wire.CommandsListResult = .{
        .commands = &.{.{ .name = "compact" }},
        .skills = &.{
            .{ .name = "pdf", .description = "Read PDF files" },
            .{ .name = "lint", .description = "Check source files", .on = true },
        },
    };
    try palette.fill(gpa, commands, .{}, &.{});
    return palette;
}

test "skills menu: the loaded skills, Available opens the others, Left closes, Enter picks" {
    const gpa = testing.allocator;
    var palette = try test_palette(gpa);
    defer palette.deinit(gpa);
    try testing.expectEqual(1, skill_count(&palette, true));
    try testing.expectEqual(1, skill_count(&palette, false));
    var menu: SkillsMenu = .{};
    menu.open();
    try testing.expectEqual(null, menu.press(.down, &palette));
    try testing.expectEqual(null, menu.press(.right, &palette));
    try testing.expect(menu.sub_shown);
    try testing.expectEqual(null, menu.press(.left, &palette));
    try testing.expect(!menu.sub_shown);
    try testing.expectEqual(null, menu.press(.right, &palette));
    const picked = menu.press(.enter, &palette).?;
    try testing.expectEqualStrings(
        "pdf",
        skill_name(palette.text(palette.entries.items[picked.insert].name)),
    );
}

test "skills menu: Enter on a loaded skill, End and Enter manage, Escape closes the submenu first" {
    const gpa = testing.allocator;
    var palette = try test_palette(gpa);
    defer palette.deinit(gpa);
    var menu: SkillsMenu = .{};
    menu.open();
    const loaded = menu.press(.enter, &palette).?;
    try testing.expectEqualStrings(
        "lint",
        skill_name(palette.text(palette.entries.items[loaded.insert].name)),
    );
    try testing.expectEqual(null, menu.press(.end, &palette));
    try testing.expectEqual(Choice.manage, menu.press(.enter, &palette).?);
    menu.open();
    _ = menu.press(.down, &palette);
    _ = menu.press(.enter, &palette);
    try testing.expect(menu.sub_shown);
    _ = menu.press(.escape, &palette);
    try testing.expect(!menu.sub_shown);
    try testing.expect(menu.shown);
    _ = menu.press(.escape, &palette);
    try testing.expect(!menu.shown);
}
