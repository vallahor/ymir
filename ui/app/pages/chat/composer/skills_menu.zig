//! The skills popover of the window. The status row's "Skills (N)" button opens it above the
//! composer. Its rows: the skills
//! loaded in the session, then "Available skills (N)", whose submenu lists the others, and
//! "Manage skills…". Up and Down move and wrap, Home and End go to the ends. Right or Enter on
//! "Available skills" opens the submenu with its first row lit; Left or Escape closes it. Enter
//! on a skill puts `/skill:NAME ` at the start of the prompt. Escape closes the popover. The
//! skills are the palette's entries (`commands/list`): in the window they are not `/` rows.

const std = @import("std");
const titan = @import("titan");
const palette_file = @import("../../../layouts/overlays/palette.zig");
const sidebar = @import("../../../layouts/sidebar/sidebar.zig");

const Context = titan.Context;
const elements = titan.elements;
const div = elements.div;
const Error = titan.context.Error || std.mem.Allocator.Error;
const Palette = palette_file.Palette;
const assert = std.debug.assert;

pub const LOADED_NONE_TEXT = "No skills loaded in this session";
pub const AVAILABLE_NONE_TEXT = "Every skill is loaded";
pub const MANAGE_TEXT = "Manage skills…";
pub const REMOVE_TEXT = "Remove";
const INJECT_TEXT = "Inject";
/// The width of the popover and of its submenu, in characters of the `ui` role (cells).
const WIDTH_CHARS = 34;
/// In pixels (logical, at scale 1), as the reference: a row, the separator between the
/// loaded skills and "Available skills", and the widths the menus fit their names in.
const ROW_HEIGHT = 28;
const SEPARATOR_HEIGHT = 9;
const WIDTH_MIN = 200;
const WIDTH_MAX = 310;
const SUB_WIDTH_MAX = 340;
pub const SKILL_CARD_W: f32 = 280;
pub const SKILL_DESC_MAX: f32 = 200;
pub const SKILL_SUB_GRACE_MS: u64 = 400;
pub const SKILL_TIP_GRACE_MS: u64 = 250;
pub const SKILL_TIP_SWITCH_MS: u64 = 300;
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
    /// The available skill at this palette entry enters the session: `skills/set` on.
    inject: u32,
};

/// A key of the popover.
const MenuKey = enum { up, down, home, end, left, right, enter, escape };

pub const SkillsMenu = struct {
    shown: bool = false,
    /// The lit row: a loaded skill, then "Available skills", then "Manage skills…".
    cursor: u32 = 0,
    sub_shown: bool = false,
    /// `open` ran and no frame or key has seen the list yet.
    opened: bool = false,
    /// `open` showed the submenu, so the keys still move in the main list.
    peek: bool = false,
    /// The lit row of the submenu.
    sub_cursor: u32 = 0,
    /// The server serves `skills/set`: a loaded skill gets a "Remove" button. It outlives
    /// `open` and `close`.
    removable: bool = false,
    card: titan.Id = .none,
    sub_card: titan.Id = .none,
    detail_card: titan.Id = .none,
    sub_grace_deadline: u64 = 0,
    tip_grace_deadline: u64 = 0,
    tip_switch_deadline: u64 = 0,
    tip_skill: ?u32 = null,
    /// The row and the menu card of the skill that has the hover card.
    tip_row: titan.Id = .none,
    tip_column: titan.Id = .none,
    /// The lit row follows the keys until the pointer moves; then the hovered row is lit.
    keyboard: bool = false,
    /// The pointer's x of the last frame: a pointer on its way to the card keeps it.
    pointer_x: f32 = 0,

    /// Opens the popover with its first row lit; with no loaded skill, the available ones show.
    pub fn open(menu: *SkillsMenu) void {
        menu.* = .{ .shown = true, .removable = menu.removable, .opened = true };
    }

    /// The first look at the list after `open`.
    fn land(menu: *SkillsMenu, palette: *const Palette) void {
        if (!menu.opened) return;
        menu.opened = false;
        menu.peek = skill_count(palette, true) == 0;
        menu.sub_shown = menu.peek;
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
            menu.keyboard = true;
            if (menu.press(menu_key, palette)) |choice| return choice;
            if (!menu.shown) return null;
        }
        return null;
    }

    fn press(menu: *SkillsMenu, menu_key: MenuKey, palette: *const Palette) ?Choice {
        const loaded = skill_count(palette, true);
        const available = skill_count(palette, false);
        menu.land(palette);
        if (available == 0) menu.sub_shown = false;
        if (menu.sub_shown and !menu.peek) {
            menu.sub_cursor = @min(menu.sub_cursor, available - 1);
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
                        menu.peek = false;
                        menu.sub_cursor = 0;
                    }
                } else if (menu_key == .enter) {
                    return .manage;
                }
            },
        }
        if (menu.peek and menu.cursor != loaded) {
            menu.peek = false;
            menu.sub_shown = false;
        }
        return null;
    }

    /// Draw outside the prompt flow, above the status row and aligned to its Skills chip.
    pub fn draw_anchored(
        menu: *SkillsMenu,
        ctx: *Context,
        palette: *const Palette,
        chip: titan.metrics.Rect,
        status: titan.metrics.Rect,
    ) Error!?Choice {
        var buffer: [48]u8 = undefined;
        const available = skill_count(palette, false);
        const text = available_label(&buffer, available, false);
        const loaded = skill_count(palette, true);
        const pad = ctx.metrics.gap(.menu_hover_inset);
        const row = scaled(ctx, ROW_HEIGHT);
        const row_gap = ctx.metrics.gap(.menu_row_gap);
        const pitch = row + row_gap;
        const gap = scaled(ctx, 4);
        const separator_height = scaled(ctx, SEPARATOR_HEIGHT);
        const room = status.y - scaled(ctx, 40) - 2 * row - 2 * pad -
            separator_height - 2 * row_gap;
        const limit: u32 = @intFromFloat(@min(ROWS_SHOWN, @max(1, @floor(room / pitch))));
        const list = @min(@max(loaded, 1), limit);
        const gaps: f32 = @floatFromInt(list + 2);
        const height = row * @as(f32, @floatFromInt(list + 2)) +
            separator_height + gaps * row_gap + 2 * pad;
        const width = @min(status.width, main_width(ctx, palette, loaded, text, menu.removable));
        if (width <= 2 * pad or status.y < height + gap) return null;
        const right = chip.x + chip.width;
        const box: titan.metrics.Rect = .{
            .x = std.math.clamp(right - width, status.x, status.x + status.width - width),
            .y = status.y - gap - height,
            .width = width,
            .height = height,
        };
        for (ctx.frame_events()) |event| {
            if (event.data == .motion) menu.keyboard = false;
        }
        var hot: ?Hot = null;
        menu.card = try popup_begin(ctx, "skills", box);
        var tree = elements.open(ctx);
        const body = try tree.begin_free(ctx, div().at(@src()).tag("skills_body").w(.grow));
        const choice = try menu.draw_main(ctx, palette, text, .{
            .width = width - 2 * pad,
            .limit = limit,
            .pixel = true,
        }, &hot);
        body.end(ctx);
        titan.Overlay.end(ctx);
        if (hot) |*found| found.column = menu.card;
        menu.sub_card = .none;
        if (choice) |picked| return picked;
        var sub_choice: ?Choice = null;
        if (menu.sub_shown) {
            var sub_hot: ?Hot = null;
            sub_choice = try menu.draw_sub_popup(ctx, palette, box, available, &sub_hot);
            if (sub_hot) |*found| {
                found.column = menu.sub_card;
                hot = found.*;
            }
        }
        try menu.draw_card(ctx, palette, hot, status.y);
        return sub_choice;
    }

    /// The card of the hovered skill (or the lit one, after a key) beside its menu. It stays
    /// while the pointer is on it or crosses the gap to it; another row on the way to the
    /// card takes it only when the pointer rests there (src/gui/app_queue.odin:687-708).
    fn draw_card(
        menu: *SkillsMenu,
        ctx: *Context,
        palette: *const Palette,
        hot: ?Hot,
        top: f32,
    ) Error!void {
        const card = ctx.box_of(menu.detail_card);
        // The card follows each move toward it, not only the moves over a row.
        const pointer = ctx.pointer_any();
        var toward = false;
        if (card) |box| {
            const center = box.x + box.width / 2;
            const left = center < pointer.x and pointer.x < menu.pointer_x;
            toward = left or (center > pointer.x and pointer.x > menu.pointer_x);
        }
        menu.pointer_x = pointer.x;
        if (hot) |row| {
            menu.tip_grace_deadline = 0;
            if (menu.tip_skill == row.index) {
                menu.tip_switch_deadline = 0;
            } else if (menu.tip_skill == null or
                !(toward or menu.tip_switch_deadline != 0) or
                wait(ctx, &menu.tip_switch_deadline, SKILL_TIP_SWITCH_MS))
            {
                menu.tip_skill = row.index;
                menu.tip_row = row.row;
                menu.tip_column = row.column;
                menu.tip_switch_deadline = 0;
                ctx.refresh(@src());
            }
        } else if (menu.tip_skill != null and card != null and card.?.contains(pointer)) {
            menu.tip_grace_deadline = 0;
        } else if (menu.tip_skill != null) {
            if (wait(ctx, &menu.tip_grace_deadline, SKILL_TIP_GRACE_MS)) menu.tip_skill = null;
        }
        menu.detail_card = .none;
        const index = menu.tip_skill orelse return;
        const entries = palette.entries.items;
        if (index >= entries.len or entries[index].kind != .skill) {
            menu.tip_skill = null;
            return;
        }
        const row = ctx.box_of(menu.tip_row) orelse return;
        const column = ctx.box_of(menu.tip_column) orelse return;
        const other_id = if (menu.tip_column == menu.card) menu.sub_card else menu.card;
        const height = if (card) |box| box.height else 0;
        if (card == null) ctx.refresh(@src());
        const scale = ctx.metrics.line / 20;
        const viewport = ctx.metrics.size.width;
        const other = ctx.box_of(other_id);
        const box = skill_card_rect(row, column, other, viewport, top, height, scale);
        menu.detail_card = try draw_skill_card(ctx, .{
            .name = skill_name(palette.text(entries[index].name)),
            .description = palette.text(entries[index].detail),
            .available = !entries[index].on,
        }, box);
    }

    fn draw_sub_popup(
        menu: *SkillsMenu,
        ctx: *Context,
        palette: *const Palette,
        main: titan.metrics.Rect,
        available: u32,
        hot: *?Hot,
    ) Error!?Choice {
        const pad = ctx.metrics.gap(.menu_hover_inset);
        const row = scaled(ctx, ROW_HEIGHT);
        const row_gap = ctx.metrics.gap(.menu_row_gap);
        const pitch = row + row_gap;
        const gap = scaled(ctx, 4);
        const edge = scaled(ctx, 8);
        const right = main.x + main.width + gap;
        const right_room = ctx.metrics.size.width - edge - right;
        const left_room = main.x - gap - edge;
        const wanted = fit_width(ctx, palette, false, 0, SUB_WIDTH_MAX, true);
        const right_side = right_room >= wanted or right_room >= left_room;
        const width = @min(wanted, if (right_side) right_room else left_room);
        const bottom = main.y + main.height - row;
        const room = @floor((bottom - edge - 2 * pad + row_gap) / pitch);
        const limit: u32 = @intFromFloat(@min(ROWS_SHOWN, @max(0, room)));
        if (width <= 2 * pad or limit == 0) return null;
        const shown = @min(available, limit);
        const gaps: f32 = @floatFromInt(shown -| 1);
        const height = 2 * pad + row * @as(f32, @floatFromInt(shown)) + gaps * row_gap;
        menu.sub_card = try popup_begin(ctx, "skills_sub", .{
            .x = if (right_side) right else main.x - gap - width,
            .y = bottom - height,
            .width = width,
            .height = height,
        });
        defer titan.Overlay.end(ctx);
        // Inject on every available row: without `skills/set` it inserts the skill.
        return skill_rows(ctx, palette, false, menu.sub_cursor, .{
            .lit = true,
            .button = true,
            .card = true,
            .keyboard = menu.keyboard,
            .limit = limit,
            .width = width - 2 * pad,
        }, hot);
    }

    /// The flow form keeps both lists in the same inline card.
    pub fn draw(menu: *SkillsMenu, ctx: *Context, palette: *const Palette) Error!?Choice {
        var buffer: [48]u8 = undefined;
        const pixel = ctx.metrics.unit == .pixel;
        const text = available_label(&buffer, skill_count(palette, false), !pixel);
        const width = if (pixel)
            main_width(ctx, palette, skill_count(palette, true), text, menu.removable)
        else
            ctx.text_size(.ui, "x").width * WIDTH_CHARS;
        var tree = elements.open(ctx);
        const body = try tree.begin_free(ctx, div().at(@src()).tag("skills_body").gap(.sm));
        defer body.end(ctx);
        var hot: ?Hot = null;
        const choice = try menu.draw_main(ctx, palette, text, .{
            .width = width,
            .limit = ROWS_SHOWN,
            .pixel = pixel,
        }, &hot);
        if (choice) |picked| return picked;
        if (!menu.sub_shown) return null;
        var sub_tree = elements.open(ctx);
        const sub = try sub_tree.begin_free(ctx, div().at(@src()).flex_col().tag("skills_sub")
            .gap(.menu_row_gap).w(.{ .fixed = width }));
        defer sub.end(ctx);
        return skill_rows(ctx, palette, false, menu.sub_cursor, .{
            .lit = true,
            .limit = ROWS_SHOWN,
            .width = width,
        }, &hot);
    }

    const Main = struct { width: f32, limit: u32, pixel: bool };

    fn draw_main(
        menu: *SkillsMenu,
        ctx: *Context,
        palette: *const Palette,
        text: []const u8,
        main: Main,
        hot: *?Hot,
    ) Error!?Choice {
        const loaded = skill_count(palette, true);
        const available = skill_count(palette, false);
        menu.cursor = @min(menu.cursor, loaded + 1);
        menu.land(palette);
        if (available == 0) menu.sub_shown = false;
        if (available > 0) menu.sub_cursor = @min(menu.sub_cursor, available - 1);
        var tree = elements.open(ctx);
        const main_column = div().at(@src()).flex_col().tag("skills_main")
            .gap(.menu_row_gap).w(.{ .fixed = main.width });
        const column = try tree.begin_free(ctx, if (main.pixel)
            main_column.overflow_x_hidden()
        else
            main_column);
        defer column.end(ctx);
        if (loaded == 0) {
            var none_tree = elements.open(ctx);
            defer none_tree.close();
            try none_tree.lower(ctx, div().at(@src()).w(.grow)
                .h(if (main.pixel) .{ .fixed = scaled(ctx, ROW_HEIGHT) } else .fit)
                .px(if (main.pixel) .md else .none).items_center()
                .child(elements.text(LOADED_NONE_TEXT).text_role(.small).text_color(.faint)
                .whitespace_nowrap()));
        }
        const picked = try skill_rows(ctx, palette, true, menu.cursor, .{
            .lit = !menu.sub_shown,
            .button = main.pixel and menu.removable,
            .card = main.pixel,
            .keyboard = menu.keyboard,
            .limit = main.limit,
            .width = main.width,
        }, hot);
        if (main.pixel) try separator(ctx);
        const available_lit = menu.cursor == loaded or menu.sub_shown;
        if (try available_row(ctx, text, .{
            .height = ROW_HEIGHT,
            .tag = if (available_lit) "skills_available_selected" else "skills_available",
            .selected = available_lit,
            .disabled = available == 0,
        })) {
            menu.sub_shown = !menu.sub_shown;
            menu.peek = false;
            menu.sub_cursor = 0;
            menu.cursor = loaded;
            ctx.refresh(@src());
        }
        const manage_lit = menu.cursor == loaded + 1 and !menu.sub_shown;
        if (try titan.list_item(ctx, @src(), MANAGE_TEXT, .{
            .height = ROW_HEIGHT,
            .tag = if (manage_lit) "skills_manage_selected" else "skills_manage",
            .selected = manage_lit,
            .icon = if (main.pixel) .layers else .none,
        })) return .manage;
        return picked;
    }

    /// The lines of the popover in the frame flow (the inline style): its rows and the border.
    pub fn frame_lines(menu: *const SkillsMenu, palette: *const Palette) u16 {
        const loaded = skill_count(palette, true);
        const main_lines = @max(loaded, 1) + 2;
        const sub_lines = if (menu.sub_shown) skill_count(palette, false) else 0;
        return @intCast(@min(@max(main_lines, sub_lines), ROWS_SHOWN + 2) + 2);
    }
};

fn available_label(buffer: *[48]u8, count: u32, chevron: bool) []const u8 {
    if (count == 0) return AVAILABLE_NONE_TEXT;
    const suffix = if (chevron) "  ›" else "";
    // The buffer fits the prefix, ten decimal digits and the optional chevron.
    return std.mem.print(buffer, "Available skills ({d}){s}", .{ count, suffix }) catch
        unreachable;
}

fn popup_begin(ctx: *Context, tag: []const u8, box: titan.metrics.Rect) Error!titan.Id {
    return titan.Overlay.new()
        .origin(.{ .x = box.x, .y = box.y })
        .card(.{
            .key = .{ .text = tag },
            .tag = tag,
            .direction = .column,
            .width = .{ .fixed = box.width },
            .height = .{ .fixed = box.height },
            .padding = .menu_hover_inset,
            .gap = .menu_row_gap,
            .fill = .surface,
            .border = .thin,
            .border_color = .border_focus,
            .overlay_border = true,
            .radius = .card,
            .clip_x = true,
        })
        .begin(ctx, @src());
}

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
    const label = if (on) REMOVE_TEXT else INJECT_TEXT;
    const button = if (remove) ctx.text_size(.small, label).width + scaled(ctx, 24) else 0;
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
    var tree = elements.open(ctx);
    const box = try tree.begin_free(ctx, div().at(@src()).flex_col().tag("skills_separator")
        .w(.grow).h(.{ .fixed = scaled(ctx, SEPARATOR_HEIGHT) }).px(.sm).pt(.sm));
    try titan.components.Rule.put_h(ctx, @src(), @max(1, @round(scaled(ctx, 1))));
    box.end(ctx);
}

/// "Available skills (N)" with the chevron of its submenu at the right end: a list row of
/// the kit with a trailing icon. In cells the text carries the chevron.
fn available_row(
    ctx: *Context,
    text: []const u8,
    options: titan.component.ListItemOptions,
) Error!bool {
    if (ctx.metrics.unit != .pixel) return titan.list_item(ctx, @src(), text, options);
    const id = try ctx.make_id(@src(), options.key);
    const hit = try titan.element.interact(ctx, @src(), id, .{ .disabled = options.disabled });
    const states = hit.states(options.selected, options.disabled);
    const resolved = try titan.element.resolve_hover(ctx, @src(), id, .list, states);
    try titan.element.styled_open(ctx, id, resolved, .{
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
    _ = try titan.label(ctx, @src(), text, .{ .color = resolved.text(), .wrap = .none });
    if (!options.disabled) {
        try titan.spacer(ctx, @src(), .none);
        const chevron: titan.command.Icon = .chevron_right;
        _ = try titan.label(ctx, @src(), chevron.glyph(), .{
            .icon = chevron,
            .color = resolved.text(),
            .wrap = .none,
        });
    }
    titan.box_end(ctx);
    return hit.fired();
}

/// A row's label without its action is null: the row has no button.
const RowAction = struct { label: ?[]const u8, tag: []const u8, width: f32 };
/// A press on the row (`insert`) or on its button, and whether the pointer is on it.
const RowHit = struct { row: titan.Id, insert: bool = false, button: bool = false, hovered: bool };

/// A row with a separate outlined action at its right edge.
fn action_row(
    ctx: *Context,
    name: []const u8,
    options: titan.component.ListItemOptions,
    action: RowAction,
) Error!RowHit {
    const id = try ctx.make_id(@src(), options.key);
    // The first to ask takes the press: the button, inside the row, asks before it.
    const button_id = try ctx.make_id(@src(), options.key);
    const button = try titan.element.interact(ctx, @src(), button_id, .{});
    const hit = try titan.element.interact(ctx, @src(), id, .{});
    const states = hit.states(options.selected, false);
    const resolved = try titan.element.resolve_hover(ctx, @src(), id, .list, states);
    try titan.element.styled_open(ctx, id, resolved, .{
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
    var buffer: [sidebar.TEXT_BYTES_MAX]u8 = undefined;
    const budget = if (action.label) |text|
        action.width - ctx.text_size(.small, text).width - scaled(ctx, 40)
    else
        action.width - scaled(ctx, 16);
    const label = sidebar.fit_text(ctx, .ui, name, @max(0, budget), &buffer);
    _ = try titan.label(ctx, @src(), label, .{ .color = resolved.text(), .wrap = .none });
    const text = action.label orelse {
        titan.box_end(ctx);
        return .{ .row = id, .insert = hit.fired(), .hovered = hit.hovered };
    };
    try titan.spacer(ctx, @src(), .none);
    try titan.element.box_open(ctx, button_id, .{
        .tag = action.tag,
        .semantic = .button,
        .accessible_label = text,
        .height = .{ .fixed = scaled(ctx, 20) },
        .padding_x = .md,
        .align_y = .center,
        .fill = if (button.hovered) .accent else .surface,
        .border = .thin,
        .border_color = if (button.hovered) .accent else .border_focus,
        .radius = .inner,
        .overlay_border = true,
    });
    _ = try titan.label(ctx, @src(), text, .{
        .role = .small,
        .color = if (button.hovered) .strong else .muted,
        .wrap = .none,
    });
    titan.box_end(ctx);
    titan.box_end(ctx);
    const hovered = hit.hovered or button.hovered;
    if (button.fired()) return .{ .row = id, .button = true, .hovered = hovered };
    return .{ .row = id, .insert = hit.fired(), .hovered = hovered };
}

/// `card`: the rows of the anchored popover, whose hovered (or lit, after a key) row gives
/// `hot`, the skill of the hover card. `button`: the row has its Remove or Inject.
const Rows = struct {
    lit: bool,
    button: bool = false,
    card: bool = false,
    keyboard: bool = false,
    limit: u32,
    width: f32,
};

/// The row of a skill that the hover card is for; `column` is the card of its menu.
const Hot = struct { index: u32, row: titan.Id, column: titan.Id = .none };

/// Draw the bounded visible range. Its row and the trailing button have distinct actions.
fn skill_rows(
    ctx: *Context,
    palette: *const Palette,
    on: bool,
    cursor: u32,
    view: Rows,
    hot: *?Hot,
) Error!?Choice {
    const count = skill_count(palette, on);
    const first = @min(cursor + 1 -| view.limit, count -| view.limit);
    var clicked: ?Choice = null;
    var position: u32 = 0;
    for (palette.entries.items, 0..) |entry, index| {
        if (entry.kind != .skill or entry.on != on) continue;
        defer position += 1;
        if (position < first or position >= first + view.limit) continue;
        const selected = view.lit and position == cursor;
        const name = skill_name(palette.text(entry.name));
        const options: titan.component.ListItemOptions = .{
            .height = ROW_HEIGHT,
            .key = .{ .number = @intCast(index) },
            .tag = if (selected) "skill_selected" else "skill",
            .selected = selected,
        };
        if (view.button or view.card) {
            const action: ?[]const u8 = if (!view.button) null else if (on)
                REMOVE_TEXT
            else
                INJECT_TEXT;
            const row = try action_row(ctx, name, options, .{
                .label = action,
                .tag = if (on) "skill_remove" else "skill_inject",
                .width = view.width,
            });
            if (row.insert) clicked = .{ .insert = @intCast(index) };
            if (row.button) clicked = if (on)
                .{ .remove = @intCast(index) }
            else
                .{ .inject = @intCast(index) };
            // reference: src/gui/app_queue.odin:695 (menu_lit and, by the pointer, hovered).
            const lit = if (view.keyboard) selected else row.hovered;
            if (view.card and lit) hot.* = .{ .index = @intCast(index), .row = row.row };
        } else {
            var buffer: [sidebar.TEXT_BYTES_MAX]u8 = undefined;
            const label = if (ctx.metrics.unit == .pixel)
                sidebar.fit_text(ctx, .ui, name, @max(0, view.width - scaled(ctx, 16)), &buffer)
            else
                name;
            if (try titan.list_item(ctx, @src(), label, options)) {
                clicked = .{ .insert = @intCast(index) };
            }
        }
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

fn menu_key_of(code: titan.event.KeyCode) ?MenuKey {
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

test "skills menu: with no loaded skill it opens on the available ones" {
    const gpa = testing.allocator;
    var palette: Palette = .{};
    defer palette.deinit(gpa);
    try palette.fill(gpa, .{ .skills = &.{.{ .name = "pdf" }} }, .{}, &.{});
    var menu: SkillsMenu = .{};
    menu.open();
    try testing.expectEqual(null, menu.press(.home, &palette));
    try testing.expect(menu.sub_shown);
    // The keys still start in the main list.
    try testing.expectEqual(null, menu.press(.enter, &palette));
    const picked = menu.press(.enter, &palette).?;
    try testing.expectEqualStrings(
        "pdf",
        skill_name(palette.text(palette.entries.items[picked.insert].name)),
    );
}

/// Counts down a grace deadline while the caller's condition holds: returns true once elapsed
/// and resets `deadline` to 0.
/// reference: src/gui/app_queue.odin:708 (grace).
/// `grace` at the frame's time; the frame wakes at the deadline while it waits.
fn wait(ctx: *Context, deadline: *u64, duration_ms: u64) bool {
    if (grace(deadline, ctx.now_ms, duration_ms)) return true;
    ctx.wake_at(deadline.*, @src());
    return false;
}

pub fn grace(deadline: *u64, now_ms: u64, duration_ms: u64) bool {
    if (deadline.* == 0) deadline.* = now_ms + duration_ms;
    if (now_ms >= deadline.*) {
        deadline.* = 0;
        return true;
    }
    return false;
}

pub const SkillCardInfo = struct {
    name: []const u8,
    description: []const u8 = "",
    path: []const u8 = "",
    home: []const u8 = "",
    available: bool = true,
    pending_removed: bool = false,
};

/// Computes the skill hover card rect beside `col`, avoiding `other` and clamping to viewport.
/// reference: src/gui/app_queue.odin:832 (skill_card).
pub fn skill_card_rect(
    row: titan.metrics.Rect,
    col: titan.metrics.Rect,
    other: ?titan.metrics.Rect,
    viewport_w: f32,
    top_limit: f32,
    card_h: f32,
    scale: f32,
) titan.metrics.Rect {
    const w = SKILL_CARD_W * scale;
    const gap = 4 * scale;
    const edge = 8 * scale;
    const pad = 12 * scale;
    var left = col.x;
    var right = col.x + col.width;
    if (other) |o| {
        if (o.width > 0) {
            left = @min(left, o.x);
            right = @max(right, o.x + o.width);
        }
    }
    var x = col.x + col.width + gap;
    const other_right = if (other) |o| o.width > 0 and o.x > col.x else false;
    if (other_right or x + w > viewport_w - edge) x = left - w - gap;
    if (x < edge) x = right + gap;
    const max_y = @max(top_limit - gap - card_h, edge);
    const y = std.math.clamp(row.y - pad, edge, max_y);
    return .{ .x = x, .y = y, .width = w, .height = card_h };
}

/// Formats the contextual hint shown at the bottom of a skill card.
/// reference: src/gui/app_queue.odin:841 (skill_card).
pub fn skill_card_hint(buf: []u8, info: SkillCardInfo) []const u8 {
    if (info.available and info.pending_removed) {
        return "Removed: the model disregards it, but its text stays in the payload until the " ++
            "next cache rewrite (cold cache, fold or model change), then it is dropped. " ++
            "Inject now brings it back with a short note.";
    }
    if (!info.available) {
        return "In the context of this session. Click to insert it in the prompt again.";
    }
    return std.mem.print(
        buf,
        "Click to insert /skill:{s} in the prompt. Inject puts it in the context now, with " ++
            "nothing posted in the chat.",
        .{info.name},
    ) catch "Click to insert in the prompt.";
}

/// Renders a hovered skill's detail card beside its menu.
/// reference: src/gui/app_queue.odin:832 (skill_card).
pub fn draw_skill_card(
    ctx: *Context,
    info: SkillCardInfo,
    box: titan.metrics.Rect,
) Error!titan.Id {
    // As high as its text: the caller places it with the height of the last frame.
    const id = try titan.Overlay.new()
        .origin(.{ .x = box.x, .y = box.y })
        .card(.{
            .key = .{ .text = "skill_card" },
            .tag = "skill_card",
            .direction = .column,
            .width = .{ .fixed = box.width },
            .height = .fit,
            .padding = .sm,
            .fill = .surface,
            .border = .thin,
            .border_color = .border_focus,
            .overlay_border = true,
            .radius = .card,
            .clip_x = true,
        })
        .begin(ctx, @src());
    defer titan.Overlay.end(ctx);
    _ = try titan.label(
        ctx,
        @src(),
        info.name,
        .{ .role = .bold, .color = .strong, .wrap = .none },
    );
    _ = try titan.label(ctx, @src(), "Skill", .{ .role = .small, .color = .muted, .wrap = .none });
    const desc = std.mem.trim(u8, info.description, " \t\r\n");
    _ = try titan.label(ctx, @src(), if (desc.len > 0) desc else "No description.", .{
        .role = .small,
    });
    if (info.path.len > 0) {
        var path_buf: [256]u8 = undefined;
        const short = @import("../../settings/settings_about.zig").home_short(
            &path_buf,
            info.path,
            info.home,
        );
        _ = try titan.label(ctx, @src(), short, .{ .role = .small, .color = .muted });
    }
    var hint_buf: [256]u8 = undefined;
    _ = try titan.label(ctx, @src(), skill_card_hint(&hint_buf, info), .{
        .role = .small,
        .color = .muted,
    });
    return id;
}

// reference: src/gui/app_queue.odin:708
test "skills menu: grace deadline waits duration and resets on expiry" {
    var deadline: u64 = 0;
    try testing.expect(!grace(&deadline, 1000, SKILL_SUB_GRACE_MS));
    try testing.expectEqual(@as(u64, 1400), deadline);
    try testing.expect(!grace(&deadline, 1399, SKILL_SUB_GRACE_MS));
    try testing.expect(grace(&deadline, 1400, SKILL_SUB_GRACE_MS));
    try testing.expectEqual(@as(u64, 0), deadline);
}

// reference: src/gui/app_queue.odin:832
test "skills menu: skill_card avoids other menu, clamps to viewport, and formats pending hint" {
    const col: titan.metrics.Rect = .{ .x = 500, .y = 200, .width = 240, .height = 200 };
    const other: titan.metrics.Rect = .{ .x = 744, .y = 220, .width = 220, .height = 180 };
    const row: titan.metrics.Rect = .{ .x = 504, .y = 240, .width = 232, .height = 28 };
    const rect = skill_card_rect(row, col, other, 1200, 450, 160, 1.0);
    // Since `other` is on the right of `col`, card opens to the left of `col`.
    try testing.expect(rect.x + rect.width <= col.x);
    try testing.expect(rect.y >= 8);

    var hint_buf: [256]u8 = undefined;
    const h_av = skill_card_hint(&hint_buf, .{ .name = "zig-lang", .available = true });
    try testing.expect(std.mem.find(u8, h_av, "/skill:zig-lang") != null);
    const h_pend = skill_card_hint(&hint_buf, .{
        .name = "zig-lang",
        .available = true,
        .pending_removed = true,
    });
    try testing.expect(std.mem.find(u8, h_pend, "cache rewrite") != null);
}
