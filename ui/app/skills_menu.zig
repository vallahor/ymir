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
/// The width of the popover and of its submenu, in characters of the `ui` role.
const WIDTH_CHARS = 34;
/// The rows of a list in view.
pub const ROWS_SHOWN = 10;

/// What a row does.
pub const Choice = union(enum) {
    /// The skill at this palette entry goes into the prompt.
    insert: u32,
    /// "Manage skills…".
    manage,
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

    /// Opens the popover with its first row lit.
    pub fn open(menu: *SkillsMenu) void {
        menu.* = .{ .shown = true };
    }

    pub fn close(menu: *SkillsMenu) void {
        menu.* = .{};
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
        const width = ctx.text_size(.ui, "x").width * WIDTH_CHARS;
        var choice: ?Choice = null;
        _ = try ymui.row_begin(ctx, @src(), .{ .tag = "skills_body", .gap = .sm });
        _ = try ymui.column_begin(
            ctx,
            @src(),
            .{ .tag = "skills_main", .width = .{ .fixed = width } },
        );
        if (loaded == 0) {
            _ = try ymui.label(
                ctx,
                @src(),
                LOADED_NONE_TEXT,
                .{ .role = .small, .color = .faint, .wrap = .none },
            );
        }
        if (try skill_rows(
            ctx,
            palette,
            true,
            menu.cursor,
            !menu.sub_shown,
        )) |entry| choice = .{ .insert = entry };
        var available_buffer: [48]u8 = undefined;
        const available_text = if (available > 0)
            std.mem.print(
                &available_buffer,
                "Available skills ({d})  ›",
                .{available},
            ) catch "Available skills"
        else
            AVAILABLE_NONE_TEXT;
        const available_lit = menu.cursor == loaded or menu.sub_shown;
        if (try ymui.list_item(ctx, @src(), available_text, .{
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
            .tag = if (manage_lit) "skills_manage_selected" else "skills_manage",
            .selected = manage_lit,
        })) choice = .manage;
        ymui.column_end(ctx);
        if (menu.sub_shown) {
            _ = try ymui.column_begin(
                ctx,
                @src(),
                .{ .tag = "skills_sub", .width = .{ .fixed = width } },
            );
            if (try skill_rows(
                ctx,
                palette,
                false,
                menu.sub_cursor,
                true,
            )) |entry| choice = .{ .insert = entry };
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

/// A row per skill with `on` (loaded) of the palette, in view around `cursor`. Returns the
/// entry of a clicked row.
fn skill_rows(ctx: *Context, palette: *const Palette, on: bool, cursor: u32, lit: bool) Error!?u32 {
    const count = skill_count(palette, on);
    const first = if (cursor >= ROWS_SHOWN) cursor + 1 - ROWS_SHOWN else 0;
    var clicked: ?u32 = null;
    var position: u32 = 0;
    for (palette.entries.items, 0..) |entry, index| {
        if (entry.kind != .skill or entry.on != on) continue;
        defer position += 1;
        if (position < first or position >= first + ROWS_SHOWN) continue;
        assert(position < count);
        const selected = lit and position == cursor;
        const name = skill_name(palette.text(entry.name));
        if (try ymui.list_item(ctx, @src(), name, .{
            .key = .{ .number = @intCast(index) },
            .tag = if (selected) "skill_selected" else "skill",
            .selected = selected,
        })) clicked = @intCast(index);
    }
    return clicked;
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
            .{ .name = "odin", .description = "Odin language help", .on = true },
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
        "odin",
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
